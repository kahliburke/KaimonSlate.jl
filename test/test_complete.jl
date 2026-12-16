# Cell-local completion: the binding extractor that augments REPLCompletions with
# identifiers a cell binds before it has run. Loads the package (NotebookServer
# needs HTTP/JSON), so it runs under `Pkg.test`.
using ReTest
using KaimonSlate
import REPL
import Logging   # `@test_logs min_level=` in the run-location testset below
const NS = KaimonSlate.NotebookServer
const RE = KaimonSlate.ReportEngine   # completion.jl (`_comp_text`/`slate_completions`) is shared engine+worker → it lives here

# Insert-text for a LaTeX/emoji completion of `s` (mirrors the /complete path):
# the unique symbol when `s` is an exact sequence, else the candidate names.
function _latex(s)
    comps, _, _ = REPL.REPLCompletions.completions(s, lastindex(s), Main)
    filter(!isempty, String[RE._comp_text(c) for c in comps])
end

@testset "ACP agent model discovery" begin
    codex = only(filter(src -> src.agent == "codex", NS._ACP_MODEL_SOURCES))
    @test codex.exe == "codex-acp"
    @test NS._acp_model_ids([codex]; which = _ -> nothing) == String[]
    @test NS._acp_model_ids([codex]; which = _ -> "/tools/codex-acp") == ["acp:codex"]

    # A missing executable must not trigger model enumeration (or start an agent).
    absent = (agent = "absent", exe = "absent", list = () -> error("must not run"))
    @test NS._acp_model_ids([absent]; which = _ -> nothing) == String[]

    # Preserve another adapter's explicit ids, including separators inside the model half.
    other = (agent = "other", exe = "other-acp", list = () -> ["provider/model:variant"])
    @test NS._acp_model_ids([codex, other]; which = identity) ==
          ["acp:codex", "acp:other:provider/model:variant"]
    @test NS._acp_model_ids([codex, other]; which = exe -> exe == "codex-acp" ? nothing : exe) ==
          ["acp:other:provider/model:variant"]
end

@testset "cell-local completion" begin
    L(code) = sort(String[String(s) for s in NS._cell_locals(code)])

    @testset "binding forms" begin
        @test "data" in L("data = load()\nresult = 1")
        @test issubset(["acc", "i"], L("acc = 0\nfor i in 1:10\n  acc += i\nend"))
        @test "f" in L("function f(x, y)\n  x + y\nend")
        @test issubset(["f", "x", "y"], L("f(x, y) = x + y"))
        @test issubset(["w", "z"], L("z = [w for w in 1:3]"))
        @test "a" in L("let a = 1\n  a\nend")
        @test issubset(["p", "q"], L("(p, q) = (1, 2)"))     # tuple destructuring
    end

    @testset "robust to the line being typed" begin
        # An incomplete trailing statement must not lose earlier bindings.
        @test "data" in L("data = 1\nresult = process(da")
        @test isempty(L("process(da"))                       # nothing complete yet
    end

    @testset "identifier prefix + field-access detection" begin
        @test NS._id_prefix("foob", 4) == (0, "foob", false)
        @test NS._id_prefix("foo.ba", 6) == (4, "ba", true)  # after a dot ⇒ field access
        @test NS._id_prefix("x = ab", 6) == (4, "ab", false)
    end

    @testset "LaTeX / unicode completion (\\pi → π)" begin
        # completion_text throws on BslashCompletion (Julia ≥1.12); _comp_text must
        # still yield the symbol — else `\pi` completes to nothing.
        @test _latex("\\pi") == ["π"]
        @test _latex("\\alpha") == ["α"]
        @test _latex("\\sqrt") == ["√"]
        @test _latex("x\\_2") == ["₂"]            # subscript
        # Partial prefix offers the names to extend to (REPL two-step behaviour).
        @test "\\alpha" in _latex("\\al")
    end

    # Favor the reader's own names over library symbols. slate_completions tags a DATA variable
    # owned by the namespace "notebook"; a function (user or injected) and imported names are left
    # general — so injected Slate helpers don't get promoted.
    @testset "favor the reader's own variables (kind tagging)" begin
        m = Module(:CompFavor)
        Core.eval(m, :(results = [1, 2, 3]))     # a data variable → owned → "notebook"
        Core.eval(m, :(myproc(x) = x))           # a function → owned but NOT promoted (stays general)
        k(mod, code) = Dict(RE.slate_completions(mod, code, lastindex(code)).items)
        kr = k(m, "res")
        @test get(kr, "results", "") == "notebook"          # the reader's variable is promoted
        @test "reshape" in keys(kr) && get(kr, "reshape", "") != "notebook"   # Base name stays general
        @test get(k(m, "myproc"), "myproc", "") == "function"   # a function isn't promoted (keeps helpers out)
    end

    # The popup order: current-cell binding first, then other-cell notebook variable, then the
    # library names — the three tiers the ranker enforces.
    @testset "three-tier completion ranking" begin
        items = Tuple{String,String}[("reshape", "function"), ("results", "notebook"),
                                     ("resA", "local"), ("Result", "type")]
        ranked = first.(NS._rank_completions(items, "res"))
        @test ranked[1] == "resA"                            # current-cell local, tier 0
        @test ranked[2] == "results"                         # other-cell notebook variable, tier 1
        @test findfirst(==("reshape"), ranked) > 2           # general library names sink below both
    end
end

# Every route handler in `_make_router` is a closure over the same `h::Hub`. Julia boxes a
# captured variable that is assigned ANYWHERE in the defining scope, and all the closures then
# share that one box — so a handler that uses `h` as a scratch local silently replaces the hub
# for every other route, and the whole server starts answering with `Nothing has no field lock`.
# The rule is that a handler may read the enclosing scope but never assign to it.
@testset "no route handler shadows the hub" begin
    src = read(joinpath(@__DIR__, "..", "src", "server_complete.jl"), String)
    fn = nothing
    for ex in Meta.parseall(src).args
        ex isa Expr && ex.head === :function && ex.args[1] isa Expr &&
            ex.args[1].args[1] === :_make_router && (fn = ex)
    end
    @test fn !== nothing

    body = fn.args[2]
    bound = Set{Symbol}()                                  # names owned by _make_router's own scope
    for a in fn.args[1].args[2:end]
        a isa Symbol && push!(bound, a)
        a isa Expr && a.head === :(::) && a.args[1] isa Symbol && push!(bound, a.args[1])
    end
    for st in body.args
        st isa Expr && st.head === :(=) && st.args[1] isa Symbol && push!(bound, st.args[1])
    end
    @test :h in bound && :router in bound                  # the guard is looking at the right names

    clobbers, line = Tuple{Symbol,Int}[], Ref(0)
    walk(x, depth) = begin
        x isa LineNumberNode && (line[] = x.line)
        x isa Expr || return
        depth > 0 && x.head in (:(=), :(+=), :(-=)) && x.args[1] isa Symbol &&
            x.args[1] in bound && push!(clobbers, (x.args[1], line[]))
        for a in x.args; walk(a, depth + 1); end
    end
    for st in body.args; walk(st, 0); end
    @test isempty(clobbers)
end

@testset "output image externalization" begin
    import Base64
    # A real PNG header (8-byte sig + IHDR with width=640, height=480) so _png_dims reads dimensions.
    pngbytes = UInt8[0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a,
                     0x00, 0x00, 0x00, 0x0d, 0x49, 0x48, 0x44, 0x52,
                     0x00, 0x00, 0x02, 0x80, 0x00, 0x00, 0x01, 0xe0]   # 640 × 480
    png = Base64.base64encode(pngbytes)
    html = "<div class=\"disp img\"><img alt=\"output\" src=\"data:image/png;base64,$png\"/></div>"
    out = NS._externalize_blobs("nbX", html)
    @test occursin("/api/nbX/blob/", out)          # data-URI replaced with a cached blob URL
    @test !occursin("data:image", out)
    @test occursin("width=\"640\"", out) && occursin("height=\"480\"", out)   # dims reserved → no layout shift
    @test occursin(" data-slate-dims", out)        # marked, so the stylesheet keeps the ratio under a CSS width
    # A CSS width in `style` is not a dimension attribute: the natural size is still reserved, marked.
    styled = NS._externalize_blobs("nbX", "<img src=\"data:image/png;base64,$png\" style=\"width:240px;float:right\" />")
    @test occursin("width=\"640\"", styled) && occursin(" data-slate-dims", styled)
    # The author's own width/height attributes are theirs: nothing is added over them.
    for tag in ("<img width=\"200\" src=\"data:image/png;base64,$png\">",
                "<img src=\"data:image/png;base64,$png\" height=\"50\">")
        authored = NS._externalize_blobs("nbX", tag)
        @test occursin("/api/nbX/blob/", authored)
        @test !occursin("data-slate-dims", authored) && !occursin("\"640\"", authored) && !occursin("\"480\"", authored)
    end
    m = match(r"/api/nbX/blob/([0-9a-f]+)", out)
    @test m !== nothing
    b = NS.blob_get("nbX/" * m.captures[1])
    @test b !== nothing && b[1] == "image/png" && b[2] == pngbytes
    @test NS._png_dims(pngbytes) == (640, 480)
    @test NS._externalize_blobs("", html) == html   # empty nbid → unchanged (export path keeps inline base64)
    @test NS._externalize_blobs("nbX", "<p>no images</p>") == "<p>no images</p>"
    # a raster is not marked vector; an SVG is, so the full-window view can scale it up
    @test !occursin("data-vector", out)
    svg = Base64.base64encode("<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"900\" height=\"620\"/>")
    svgout = NS._externalize_blobs("nbX", "<div class=\"disp img\"><img alt=\"output\" src=\"data:image/svg+xml;base64,$svg\"/></div>")
    @test occursin("/api/nbX/blob/", svgout) && occursin(" data-vector", svgout)
end

@testset "a package shipped beside the notebook is found for the missing-package prompt" begin
    dir = mktempdir()
    mkpath(joinpath(dir, "local", "Shipped"))
    write(joinpath(dir, "local", "Shipped", "Project.toml"), "name = \"Shipped\"\n")
    mkpath(joinpath(dir, "local", "Misnamed"))
    write(joinpath(dir, "local", "Misnamed", "Project.toml"), "name = \"Other\"\n")
    nb = (kernel = nothing, path = joinpath(dir, "nb.jl"), report = (meta = Dict{String,Any}(),))
    @test NS._bundled_pkg_dir(nb, "Shipped") == joinpath(dir, "local", "Shipped")
    @test NS._bundled_pkg_dir(nb, "Misnamed") == ""     # the directory must be the package it is named for
    @test NS._bundled_pkg_dir(nb, "Absent") == ""
    # Found through the asset base too, when the notebook file sits elsewhere.
    elsewhere = (kernel = nothing, path = joinpath(mktempdir(), "nb.jl"), report = (meta = Dict{String,Any}("assetbase" => dir),))
    @test NS._bundled_pkg_dir(elsewhere, "Shipped") == joinpath(dir, "local", "Shipped")
end

# `Mod.<tab>` enumerates `names(M; all=true, imported=true)`, which also returns everything M
# reached through its own `using Base` — roughly eleven hundred names for a module that defines two.
# The module's own bindings sort in behind every Base operator, so they are ordered first instead.
module _ApiFixture
export shown
shown() = 1
hidden() = 2
end

@testset "a module's own names lead its dotted completion" begin
    m = Module(:CompNB)
    # Bound directly rather than `using`: a relative import path inside a bare Module resolves
    # against Main, not the test module.
    Core.eval(m, :(const _ApiFixture = $(_ApiFixture)))
    code = "_ApiFixture."
    items = RE.slate_completions(m, code, ncodeunits(code)).items
    texts = first.(items)

    # Julia 1.13 narrowed REPLCompletions: completing `M.` offers only what M itself binds, where
    # 1.12 also enumerated everything M reaches through `using Base` (1120 items for a bare module
    # against 1). The demotion below exists to keep a module's own names ahead of that inherited
    # crowd, so it has work to do only on the versions that still produce a crowd — 1.13 does
    # upstream what it was compensating for. Both orderings are correct; assert the intent, and
    # check the demotion itself only where there is something to demote.
    inherited = "sin" in texts

    @testset "nothing is removed" begin
        @test "shown" in texts && "hidden" in texts
        # Base is reachable as `_ApiFixture.sin` and stays offered, just not in the way.
        if inherited
            @test length(items) > 100
        end
    end

    @testset "its own bindings come first" begin
        lead = texts[1:min(8, end)]
        @test "shown" in lead && "hidden" in lead     # exported and unexported alike: both are ITS names
        if inherited
            @test findfirst(==("shown"), texts) < findfirst(==("sin"), texts)
            @test findfirst(==("hidden"), texts) < findfirst(==("sin"), texts)
        end
    end

    @testset "a bare identifier is untouched" begin
        # No dot: the notebook namespace's inherited Base names are exactly what is wanted, so the
        # demotion must not apply. `sinc`/`sincos` are Base names reached through `using Base`.
        bare = first.(RE.slate_completions(m, "sinc", 4).items)
        @test "sincos" in bare
    end

    @testset "string macros are judged by their real binding" begin
        # `_comp_text` renders `@b_str` as `b"`; without normalizing that, every inherited string
        # macro looked unjudgeable and was treated as the module's own API.
        @test RE._module_api(_ApiFixture, "shown") == true
        @test RE._module_api(_ApiFixture, "b\"") == false      # inherited from Base
    end
end

# Every remote path (`remoteworker`, `runon`, region kernels) lives inside `gate_available()`, so a
# hub without a compute gate answered the request in the negative SILENTLY: the notebook ran locally,
# the toolbar went on showing the host it was not using, and the one log line that records the
# decision was itself inside the branch that never ran.
@testset "a run-location this hub cannot honour is reported, not swallowed" begin
    # The suite has no `Main.Kaimon`, which IS the standalone posture this is about.
    @test RE.gate_available() == false

    mknb = src -> begin
        dir = mktempdir(); path = joinpath(dir, "nb.jl"); write(path, src)
        (path, RE.parse_report(src))
    end
    # `_select_kernel` layers the notebook's env onto LOAD_PATH; keep the suite's own intact.
    withpath = f -> (was = copy(LOAD_PATH); try; f(); finally; empty!(LOAD_PATH); append!(LOAD_PATH, was); end)

    @testset "a durable runon warns, and still runs" begin
        path, r = mknb("#%% code id=a\n1\n")
        r.meta["runon"] = "studio"
        withpath() do
            k = @test_logs (:warn, r"asked to run elsewhere") match_mode = :any NS._select_kernel(path, r)
            @test k isa RE.InProcessKernel      # refused the destination, not the notebook
        end
    end

    @testset "an attach spec warns too" begin
        path, r = mknb("#%% code id=a\n1\n")
        r.meta["remoteworker"] = "9100,9101"
        withpath() do
            @test_logs (:warn, r"asked to run elsewhere") match_mode = :any NS._select_kernel(path, r)
        end
    end

    @testset "a local notebook says nothing" begin
        # The warning has to be about a REQUEST that cannot be met, not about lacking a gate — a
        # notebook that never asked for a remote is not in an unexpected state.
        path, r = mknb("#%% code id=a\n1\n")
        withpath() do
            @test_logs min_level = Logging.Warn NS._select_kernel(path, r)
        end
    end
end

@testset "a directory's path completion precedes its longer namesakes" begin
    mktempdir() do d
        mkdir(joinpath(d, "a.jl")); mkdir(joinpath(d, "a.jl-b")); touch(joinpath(d, "a.jl.txt"))
        p = d * "/"
        @test NS._path_completions(p * "a.jl").items == [p * "a.jl/", p * "a.jl-b/", p * "a.jl.txt"]
    end
end
