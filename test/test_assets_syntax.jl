# Every shipped front-end script must PARSE.
#
# This exists because a stray backtick inside a comment in `extensions.js`'s CSS block — which is a
# template literal — terminated the string, so the rest of the stylesheet was parsed as JavaScript
# and the whole module failed to load. Nothing in the suite noticed: the Julia tests don't execute
# the front-end, and the browser only reports it once a user opens the page.
#
# A parse check is cheap and catches that entire class (unbalanced backticks, quotes, braces) at the
# only point where it's still free to fix. It does NOT run the code or check behaviour.
using ReTest
using KaimonSlate                       # the export-embedded constants are module state, not files

const JSDIR = normpath(joinpath(@__DIR__, "..", "src", "assets", "js"))

# Generated/vendored bundles aren't ours to fix and are slow to parse; everything else is.
const SKIP = ("cm6.bundle.js",)

"""
    parses(node, path) -> (ok, output)

Does `path` parse, as the kind of script it actually is?

`src/assets/js` holds both classic scripts and ES modules, so the kind is decided from the source
(a top-level `import`/`export` means a module) and checked as ONLY that kind. Accepting "parses as
either" instead looks safer and is useless: node's sloppy-mode check waved through the very
template-literal breakage this file exists to catch, because it only failed under module rules.
"""
function parses(node, path)
    src = read(path, String)
    esm = occursin(r"^\s*(import|export)\s"m, src)
    tmp = joinpath(mktempdir(), "check" * (esm ? ".mjs" : ".js"))
    cp(path, tmp; force = true)
    io = IOBuffer()
    ok = success(pipeline(`$node --check $tmp`; stdout = io, stderr = io))
    return (ok, String(take!(io)))
end

@testset "front-end assets parse" begin
    node = Sys.which("node")
    if node === nothing
        @info "node not found — skipping the front-end parse check"
        @test true
    else
        files = sort!(filter(f -> endswith(f, ".js") && f ∉ SKIP, readdir(JSDIR)))
        @test !isempty(files)
        # One assertion over the whole set, naming the offenders and printing node's message — a
        # per-file @test in a loop would bury which file broke in a wall of passes.
        bad = String[]
        for f in files
            ok, out = parses(node, joinpath(JSDIR, f))
            ok || (push!(bad, f); @error "front-end script failed to parse" file = f output = out)
        end
        @test isempty(bad)
    end
end

# The same check, for the front-end code that does NOT live in a `.js` file.
#
# A static export cannot load `src/assets/js`, so parts of the runtime are mirrored into Julia string
# constants and written straight into the page. Those strings go through Julia's own escape
# processing on the way out, which means the JavaScript that reaches a browser is not the text in the
# source file: a `\"` written to escape a quote for JS is consumed by Julia and emitted as a bare
# one. That shipped `querySelectorAll("input[type="checkbox"]")`, a SyntaxError that took the entire
# shim down — so every control on the page rendered disabled and nothing was logged anywhere.
#
# Checking the CONSTANTS (not the source text) is the point: it is the only way to see what the page
# actually gets.
@testset "export-embedded front-end constants parse" begin
    node = Sys.which("node")
    if node === nothing
        @info "node not found — skipping the export-constant parse check"
        @test true
    else
        NS = KaimonSlate.NotebookServer
        # Each is a complete script the export writes into a <script> tag of its own.
        blobs = [(name, getfield(NS, name)) for name in
                 (:_EXPORT_TABLE_JS, :_EXPORT_TABLE_REPLAY_JS, :_EXPORT_PROSE_REPLAY_JS, :_EXPORT_MEDIA_JS,
                  :_EXPORT_ECHARTS_THEME_JS, :_EXPORT_CHART_RUNTIME_JS, :_EXPORT_CHART_BOOT_JS,
                  :_EXPORT_COMPONENT_MOUNT_JS, :_EXPORT_TOC_JS)
                 if isdefined(NS, name)]
        # The asset runtime is composed (generated dtype table + body), so check what actually ships:
        # this also proves the emitted `window.__SLATE_DTYPES` is syntactically valid JS.
        push!(blobs, (:_export_asset_js, NS._export_asset_js()))
        # The docs embed runtime is assembled from all of the above plus `slate-embed.js` inside one
        # closure; a name the element relies on that only existed as a page global breaks it here.
        push!(blobs, (:_embed_runtime_js, NS._embed_runtime_js()))
        @test length(blobs) == 11         # a renamed constant must fail loudly, not silently skip
        bad = String[]
        dir = mktempdir()
        for (name, src) in blobs
            src isa AbstractString || (push!(bad, "$name is not a String"); continue)
            tmp = joinpath(dir, string(name, ".js"))
            write(tmp, src)
            io = IOBuffer()
            if !success(pipeline(`$node --check $tmp`; stdout = io, stderr = io))
                push!(bad, String(name))
                @error "export-embedded script failed to parse" constant = name output = String(take!(io))
            end
        end
        @test isempty(bad)
    end
end

# The gzip path an exported page uses to unpack a `@replay` sweep: it must round-trip, and it must
# not drain the stream through `new Response(...)`. See test/js/asset_inflate.mjs for why the second
# one is a correctness requirement and not a style note.
@testset "export asset inflate (node, if available)" begin
    node = Sys.which("node")
    if node === nothing
        @info "node not found — skipping the export asset-inflate check"
        @test true
    else
        io = IOBuffer()
        script = joinpath(@__DIR__, "js", "asset_inflate.mjs")
        ok = success(pipeline(`$node $script`; stdout = io, stderr = io))
        ok || print(String(take!(io)))
        @test ok
    end
end

# Releasing a sweep's results is destructive and it asks first — through the APP's dialog, not the
# browser's. `window.confirm` cannot be themed, cannot separate the question from its small print,
# and announces the origin ("127.0.0.1:8901 says") above whatever you wrote. Slate has `confirmDark`
# for exactly this, and every other destructive action in the app already goes through it.
#
# A grep rather than a render, because what regresses here is someone reaching for the builtin, and
# that is visible in the source. Fallbacks behind `confirmDark ? … : …` are what the older callers
# do and are fine; this file simply has none.
@testset "the cluster panel asks with the app's own dialog" begin
    src = read(joinpath(@__DIR__, "..", "src", "assets", "js", "sweeps.js"), String)
    @test occursin("confirmDark", src)
    @test !occursin(r"(?<!Dark)\bwindow\.confirm\(", src)
    @test !occursin(r"(?<!Dark)\bwindow\.alert\(", src)
end

# A tooltip template's `{@[n]}` / `{@name}` are filled by the page, since ECharts leaves them as
# written in tooltips. Run through node against the export runtime that ships them.
@testset "tooltip templates fill a data item's dimensions" begin
    node = Sys.which("node")
    if node === nothing
        @info "node not found — skipping the tooltip template check"
        @test true
    else
        js = KaimonSlate.NotebookServer._EXPORT_MODE_JS * """
        var o = _slateTipTemplates({tooltip: {trigger: 'item', formatter: 'row {@[1]}, {@crop} <b>{a}</b>: {@[2]}'},
                                    series: [{name: 'Grape', data: []}]});
        var one = o.tooltip.formatter({value: ['3', '5', 1.5, 'wheat'], dimensionNames: ['x', 'y', 'v', 'crop'], seriesName: 'A<B'});
        var plain = _slateTipTemplates({tooltip: {formatter: '{a}: {c}'}});
        console.log(JSON.stringify([one, typeof plain.tooltip.formatter]));
        """
        tmp = joinpath(mktempdir(), "tip.js"); write(tmp, js)
        @test strip(read(`$node $tmp`, String)) == "[\"row 5, wheat <b>A&lt;B</b>: 1.5\",\"string\"]"
    end
end

# The Settings dialog lives in one file (settings.html) that the server puts into both pages at
# their `slate:settings` marker. A page that lost its marker would serve with no dialog, and
# settings.js would throw on load looking for it.
@testset "settings dialog reaches both pages" begin
    NS = KaimonSlate.NotebookServer
    for shell in (NS._ASSET, NS._INDEX_ASSET)
        html = NS._with_settings(read(shell, String))
        @test count("id=\"setbg\"", html) == 1 && !occursin("<!-- slate:settings -->", html)
    end
end
