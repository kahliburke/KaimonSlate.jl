# Part of the NotebookServer submodule — included by server.jl (which holds the module
# header: imports/exports, the LiveNotebook struct). Names here resolve in NotebookServer.

# ── Static export (HTML / print-to-PDF) ──────────────────────────────────────
# A self-contained HTML document of the notebook: markdown rendered, code shown, server-rendered figures
# embedded as base64. It is static in the sense that NO JULIA RUNS — but it is not a picture of the
# notebook: ECharts re-render CLIENT-SIDE from their embedded option specs (tooltips, legend toggles,
# zoom/pan, geo maps and echarts-gl all work), tables hydrate into sortable/filterable/paged views, `@web`
# cell fragments run their own JS, and `save_asset` data rides along base64-inlined. What CANNOT survive is
# anything that needs the kernel: `@bind` reactivity and `slateCall` are live-only.
# KaTeX typesets math. By default the third-party libs come from a CDN; `offline=true` inlines them so the
# page has zero external subresources (see `_thirdparty_head`). Printable to PDF either way.
# Theme palettes (`:root` vars) + syntax-highlight colours for the two export themes. `dark` matches
# the live UI; `light` is publication-style (matches the PDF's light default). The structural CSS below
# is theme-agnostic (all colours flow through the vars / `.hl-*` rules).
const _EXPORT_THEMES = Dict(
    "dark"  => Dict("kw" => "#c586c0", "com" => "#6a9955", "num" => "#b5cea8", "str" => "#ce9178",
                    "macro" => "#569cd6", "op" => "#56b6c2", "fn" => "#dcdcaa", "type" => "#4ec9b0",
                    "sym" => "#d19a66"),
    "light" => Dict("kw" => "#af00db", "com" => "#008000", "num" => "#098658", "str" => "#a31515",
                    "macro" => "#0000ff", "op" => "#0451a5", "fn" => "#795e26", "type" => "#267f99",
                    "sym" => "#b26900"))

_export_hl_vars(family::AbstractString) =
    join(string("--hl-", k, ":", v, ";") for (k, v) in sort!(collect(_EXPORT_THEMES[family])))

const _EXPORT_HL_CSS = join((string(".exp-src .hl-", k, "{color:var(--hl-", k, ");",
                                    k == "com" ? "font-style:italic;" : "", "}")
                             for k in ("kw", "com", "num", "str", "macro", "op", "fn", "type", "sym")), " ")

# Code-listing font size, mirroring the PDF's `code` option.
_export_code_size(code) = get(Dict("normal" => ".82rem", "small" => ".76rem", "smaller" => ".70rem", "tiny" => ".64rem"), String(code), ".82rem")

# The Slate ECharts theme for an EXPORTED (standalone) page, built from the page's CSS custom
# properties — the SAME brand palette the notebook uses live. A self-contained mirror of core.js
# `_slateEchartsThemeFrom`/`_slateAxisTheme` (the export can't load core.js), so an exported chart
# reads like the notebook instead of ECharts' generic 'dark'/default. Registered as 'slate' below.
const _EXPORT_ECHARTS_THEME_JS = raw"""
/* Tooltip numbers, rounded — the mirror of core.js `_slateNum`/`_slateValueFormatter`. A Float64
   straight out of Julia hovers as `14.11601595225456`, which is noise rather than precision; six
   significant figures is what a reader can use. It rides in the THEME because it is a default an
   author's own `tooltip.valueFormatter` overrides, and because a function cannot cross as JSON. */
function _slateNum(v){if(typeof v!=='number'||!isFinite(v))return v;
if(Number.isInteger(v)&&Math.abs(v)<1e15)return String(v);
var a=Math.abs(v);
if(a<1e-4||a>=1e15)return v.toExponential(3);
return String(parseFloat(v.toPrecision(6)));}
/* A datum is a scalar on a value axis, or a tuple: [x,y] for a line, [x,y,v] for a heatmap. */
function _slateValueFormatter(v){return Array.isArray(v)?v.map(_slateNum).join(', '):_slateNum(v);}
/* Mirror of core.js `_slateIsDark`: whether a CSS colour is dark, null when unparseable. */
function _slateIsDark(css){var s=String(css||'').trim(),rgb,m=/^#([0-9a-f]{3}|[0-9a-f]{6}|[0-9a-f]{8})$/i.exec(s);
if(m){var h=m[1].length===3?m[1].replace(/./g,function(c){return c+c;}):m[1];rgb=[0,2,4].map(function(i){return parseInt(h.slice(i,i+2),16);});}
else if((m=/^rgba?\(\s*([\d.]+)[\s,]+([\d.]+)[\s,]+([\d.]+)/i.exec(s))){rgb=m.slice(1,4).map(Number);}
else return null;
return (0.299*rgb[0]+0.587*rgb[1]+0.114*rgb[2])/255<0.5;}
function _slateExportTheme(el){var cs=getComputedStyle(el||document.documentElement);
var V=function(n,d){var v=cs.getPropertyValue(n).trim();return v||d;};
var text=V('--text','#d4d8e8'),dim=V('--dim','#6a7090'),border=V('--border','#2a2e40'),bg2=V('--bg2','#141828');
var cycle=[['--accent','#569cd6'],['--green','#56d364'],['--orange','#ce9178'],['--purple','#c586c0'],['--teal','#4ec9b0'],['--gold','#ffd700'],['--red','#e57575']].map(function(p){return V(p[0],p[1]);});
var vir=['#440154','#472d7b','#3b528b','#2c728e','#21918c','#28ae80','#5ec962','#addc30','#fde725'];
var ax={axisLine:{lineStyle:{color:border}},axisTick:{lineStyle:{color:border}},axisLabel:{color:dim,fontSize:14},nameTextStyle:{color:text,fontSize:15},splitLine:{lineStyle:{color:border,opacity:0.4}},splitArea:{areaStyle:{color:['transparent','transparent']}}};
var dark=_slateIsDark(V('--bg',''));
/* A real font stack, as core.js resolves it: canvas rejects 'inherit', and with it every fontSize. */
var fam=(getComputedStyle(el||document.body||document.documentElement).fontFamily||'').trim()||"system-ui, -apple-system, 'Segoe UI', Roboto, Helvetica, Arial, sans-serif";
fam=fam.replace(/"/g,"'");
var t={color:cycle,backgroundColor:'transparent',textStyle:{color:text,fontFamily:fam,fontSize:14},title:{left:'center',textStyle:{color:text,fontSize:19,fontWeight:'bold'},subtextStyle:{color:dim,fontSize:12}},legend:{textStyle:{color:dim,fontSize:14}},categoryAxis:ax,valueAxis:ax,logAxis:ax,timeAxis:ax,line:{symbolSize:5},graph:{color:cycle},tooltip:{backgroundColor:bg2,borderColor:border,textStyle:{color:text},valueFormatter:_slateValueFormatter},visualMap:{textStyle:{color:dim},inRange:{color:vir}},timeline:{lineStyle:{color:dim},label:{color:dim}},calendar:{splitLine:{lineStyle:{color:border}},itemStyle:{borderColor:border}}};
/* ECharts picks auto label contrast from `darkMode`, inferred from a 'transparent' background as light. */
if(dark!==null)t.darkMode=dark;
return t;}
"""

# ── Page assets in a static export ────────────────────────────────────────────────────────────
# Some client-rendered outputs reference an asset by URL that the live SERVER provides — today a geo
# echart's `registerMap=(name, url)` GeoJSON (served at `/assets/maps/<f>.json`). A static page has no
# such server, so the export carries the asset itself, ONE of two ways decided purely by the export
# mode (no size threshold): a STANDALONE HTML inlines it (self-contained download); a PUBLISHED page
# writes it as a PAGE-LOCAL sibling file (referenced by a plain relative path — no leading slash, no
# `..` — so it resolves wherever the site is mounted). Geo maps are the first producer; `save_asset`
# data blobs will feed the same path. The render JS below registers/loads each asset before first paint
# so the output renders complete offline instead of blank.

# Resolve a Slate geo-map url ("/assets/maps/world.json") to its vendored local file, or `nothing`
# when the url isn't a local Slate map (an external CDN GeoJSON → left alone, fetched at render time).
function _geo_map_file(url::AbstractString)
    m = match(r"^/assets/maps/([^/\\]+\.json)$", String(url))
    m === nothing && return nothing
    p = joinpath(dirname(_JS_DIR), "maps", m.captures[1])
    return isfile(p) ? p : nothing
end

# Every `registerMap` request an echart spec carries → Vector of (name, url). The key is a single
# {name,url} dict or a vector of them (a Slate extension, not an ECharts option — see echarts_dsl.jl).
function _spec_geomaps(spec)
    spec isa AbstractDict || return Tuple{String,String}[]
    reqs = get(spec, "registerMap", nothing)
    reqs === nothing && return Tuple{String,String}[]
    out = Tuple{String,String}[]
    for r in (reqs isa AbstractVector ? reqs : (reqs,))
        r isa AbstractDict || continue
        n, u = String(get(r, "name", "")), String(get(r, "url", ""))
        (isempty(n) || isempty(u)) || push!(out, (n, u))
    end
    return out
end

# A geo map's PAGE-LOCAL asset path — where the published sibling lives (relative to the page's own
# dir) and how a rewritten `registerMap` refers to it. Kept human-readable + collision-free by name.
_geo_asset_path(url::AbstractString) = "assets/maps/" * basename(String(url))

# Point a spec's `registerMap` entry at a new url (in place). The published path swaps the server
# route for the page-local sibling. Only the matching entry is rewritten.
function _rewrite_geomap_url!(spec, oldurl::AbstractString, newurl::AbstractString)
    reqs = get(spec, "registerMap", nothing)
    for r in (reqs isa AbstractVector ? reqs : (reqs,))
        r isa AbstractDict && String(get(r, "url", "")) == oldurl && (r["url"] = newurl)
    end
    return spec
end

# Resolve a live `/ext-assets/<pkg>/<sub>` url (a SlateExtensionsBase `provide_assets!` file) to its
# on-disk source via the notebook's asset registry, or `nothing` if the package/file isn't found or the
# path escapes the vendored dir. The export mirror of the `/ext-assets/**` router in server_complete.jl.
function _ext_asset_file(nb::LiveNotebook, url::AbstractString)
    m = match(r"^/ext-assets/([^/]+)/(.*)$", String(url))
    m === nothing && return nothing
    dir = lock(() -> get(nb.assets, HTTP.URIs.unescapeuri(String(m.captures[1])), nothing), nb.lock)
    dir === nothing && return nothing
    p = _confined_path(dir, HTTP.URIs.unescapeuri(String(m.captures[2])))
    (p !== nothing && isfile(p)) ? p : nothing
end

# A chart spec's `requireScripts` (echarts extensions a chart needs loaded before render, e.g.
# echarts-gl from `provide_assets!`). Live they're served at `/ext-assets/<pkg>/…`; a frozen export has
# no server, so each such url is repointed: a published site → the page-local sibling
# (`ext-assets/<pkg>/…`, written by `_package_asset_files`); a standalone page → an inline `data:` URL
# carrying the file's bytes, so the single HTML stays self-contained. A non-`/ext-assets/` url (a CDN
# reference) is left untouched. Rewrites in place.
function _rewrite_requirescripts!(spec, nb::LiveNotebook; inline::Bool)
    spec isa AbstractDict || return spec
    reqs = get(spec, "requireScripts", nothing)
    reqs === nothing && return spec
    lst = collect(reqs isa AbstractVector ? reqs : (reqs,))
    for (i, u) in enumerate(lst)
        us = String(u)
        startswith(us, "/ext-assets/") || continue
        if inline
            f = _ext_asset_file(nb, us)
            f === nothing && continue
            lst[i] = "data:text/javascript;base64," * Base64.base64encode(read(f))
        else
            lst[i] = replace(us, "/ext-assets/" => "ext-assets/"; count = 1)
        end
    end
    spec["requireScripts"] = lst
    return spec
end

# A `/ext-assets/<pkg>/…` url can sit ANYWHERE in a chart spec, not just `requireScripts` — a `globe`
# `baseTexture` (a vendored earth image), a `graphic` element's `image`, a symbol url. `requireScripts`
# is handled above (it's a script, inlined as `text/javascript`); this repoints EVERY OTHER such url the
# same way, recursively over the spec: a published site → the page-local `ext-assets/…` sibling (written
# by `_package_asset_files`), a standalone page → a `data:<mime>;base64,…` url of the file's bytes (mime
# by extension — `image/jpeg` for a texture) so the single HTML carries the binary. A non-`/ext-assets/`
# url (a CDN texture) is left untouched. Runs AFTER `_rewrite_requirescripts!`, so already-rewritten
# script urls (now `data:`/`ext-assets/…`) no longer match. Rebuilds a fresh copy (`_echarts_specs` already
# deep-copies via `_json_finite`), mutating the spec's containers in place.
function _rewrite_ext_asset_urls!(spec, nb::LiveNotebook; inline::Bool)
    rw(s::AbstractString) = begin
        startswith(s, "/ext-assets/") || return s
        inline || return replace(s, "/ext-assets/" => "ext-assets/"; count = 1)
        f = _ext_asset_file(nb, s)
        f === nothing ? s : "data:" * _site_ctype(f) * ";base64," * Base64.base64encode(read(f))
    end
    walk!(x) =
        if x isa AbstractDict
            for (k, v) in x; x[k] = v isa AbstractString ? rw(v) : walk!(v); end; x
        elseif x isa AbstractVector
            for i in eachindex(x); v = x[i]; x[i] = v isa AbstractString ? rw(v) : walk!(v); end; x
        else
            x
        end
    return walk!(spec)
end

# The same repointing for a package's front-end SCRIPT SOURCE (the SlateExtensionsBase manifest), where a
# `/ext-assets/<pkg>/…` url is a string literal inside JS rather than a value in a spec. A STANDALONE page
# has no sibling to resolve and no server, so the bytes ride inline as a `data:` url — without this an
# extension can vendor a front-end library into a multi-file site but not into a single file, which is the
# one export that must carry everything (a viewer with no network, or one that blocks fetched scripts). A published site keeps the
# relative sibling form. A url that resolves to no vendored file falls back to that sibling form too: one
# widget holding a dead relative link is a better failure than a page whose script lost its dependency
# silently. `_site_ctype` carries `; charset=…` for text types, and that space is invalid unencoded in a
# data url — strip it, so `.js` spells as `text/javascript;charset=utf-8`.
# The lookbehind skips a url that only CONTAINS the route: a `./ext-assets/…` sibling already rewritten,
# or `https://host/ext-assets/…` on some other server.
const _EXT_ASSET_URL_RE = r"(?<![\w.])/ext-assets/[^\"'`\s\\)]+"

_inline_ext_asset_urls(nb::LiveNotebook, js::AbstractString; compress::Bool = false) =
    replace(String(js), _EXT_ASSET_URL_RE => function (u)
        f = _ext_asset_file(nb, u)
        f === nothing && return replace(u, "/ext-assets/" => "./ext-assets/"; count = 1)
        bytes = read(f)
        # A vendored front-end LIBRARY is the largest thing in a self-contained page — plotly.js alone is
        # 4.3 MB, which base64 inflates to 5.8. Gzipping first turns that into roughly 1.6 MB, far more
        # than any saving available on the data side. The consumer must know to inflate, so the mime says
        # so; a loader that does not understand `application/gzip` will fail loudly rather than execute
        # compressed bytes as source.
        #
        # NEVER a module, though. `import()`, `<script src>` and the import map all hand the url to the
        # browser's own loader, which has no inflate step and no hook to add one — `Slate.asset` is the
        # only consumer that inflates, and a module never travels that way.
        if compress && !_is_js(u) && length(bytes) >= _ASSET_GZIP_MIN
            z = try; transcode(CodecZlib.GzipCompressor, bytes); catch; nothing; end
            if z !== nothing && length(z) < length(bytes)
                return string("data:application/gzip;base64,", Base64.base64encode(z))
            end
        end
        return string("data:", replace(_site_ctype(f), " " => ""), ";base64,",
                      Base64.base64encode(bytes))
    end)

# The `/ext-assets/…` urls in the HTML a cell shows: a code cell's display (a package's `slate_render`
# builds them with `ext_asset_url`) and the `{{ }}` values of a markdown cell. Read before the page is
# written, because the import map that serves the JS ones goes in <head>. Only the HTML chunks: a
# component descriptor's module loads from inside a `data:` module, where an absolute url has no base
# to resolve against, so its urls are inlined in place.
function _html_ext_asset_urls(nb::LiveNotebook)
    urls = Set{String}()
    function scan(o)
        o === nothing && return
        for ch in o.display
            ch.mime in ("text/html", "application/vnd.kaimonslate.html+html") || continue
            for m in eachmatch(_EXT_ASSET_URL_RE, String(copy(ch.data)))
                push!(urls, m.match)
            end
        end
    end
    for c in nb.report.cells
        scan(c.output)
        foreach(scan, c.interp)
    end
    return urls
end

# A standalone page carries each vendored JS module that cell HTML names ONCE, as an import-map entry
# from its live url to a `data:` url. The browser resolves a url-like import-map key against the page,
# so `import("/ext-assets/…")` in every cell lands on that one entry, from `file://` and from any
# origin. A `data:` url at each call site would carry the module once per cell: 6.4 MB per plotly plot.
# An import-map entry with a `data:` target is safe for memory. A direct `import("data:…")` of a large
# module is not: Chrome uses gigabytes of renderer memory for it (about 10 GB for the 5 MB plotly
# bundle). Thus do not inline a JS module at the call site.
# Limits: an import map applies to module loads only, so a `.js` that a cell loads with `<script src>`
# does not resolve; and a relative import inside a `data:` module has no base url to resolve against.
function _ext_asset_importmap(nb::LiveNotebook, urls)
    out = Dict{String,String}()
    for u in urls
        (_is_js(u) && _ext_asset_file(nb, u) !== nothing) || continue
        out[u] = _inline_ext_asset_urls(nb, u)
    end
    return out
end

# Repoint the `/ext-assets/…` urls in cell HTML. A site points them at the page-local
# `./ext-assets/…` siblings. A standalone page keeps the urls that its import map carries and the JS
# urls that it does not carry (see `_ext_asset_importmap`), and inlines all others as `data:` urls.
function _export_ext_asset_html(nb::LiveNotebook, html::AbstractString; inline::Bool, mapped)
    s = String(html)
    occursin("/ext-assets/", s) || return s
    return replace(s, _EXT_ASSET_URL_RE => function (u)
        inline || return "." * u
        return haskey(mapped, u) || _is_js(u) ? u : _inline_ext_asset_urls(nb, u)
    end)
end

# ── A table a hop or more from its control: the chain sweep ──────────────────────────────────────────
# `@replay` marks ONE EXPRESSION that reads a control, and re-evaluates that closure per position. A
# table is usually further away than that:
#
#   #%% selection        selected = filter(o -> band.lo ≤ o.revenue ≤ band.hi, orders_in(region))
#   #%% table_filtered   slate_table(selected)
#
# `table_filtered.reads` is `{selected}` — it never mentions `region`, so there is no expression to mark,
# and telling an author to restructure their notebook to get an export feature is the wrong trade. The
# cells in between are already in the graph. Compose their sources into one closure and the existing
# sweep runs it unchanged.
#
# The composition is a `let`, which is what makes this safe rather than clever: every name the chain
# ASSIGNS (`selected`) becomes a local, so evaluating a hundred positions cannot leave the notebook's
# globals holding the last one. No export-time execution mode, nothing to save and restore, and the cost
# dialog prices it like any other mark.
#
# Everything here is a REFUSAL until proven otherwise. A composed closure is riskier than a written one,
# and the failure mode to avoid is a page that looks interactive and is quietly wrong — so each blocker
# below stops the sweep and says which cell and why, rather than emitting something that might work.

# Cells reachable upstream of `id` through `deps` (exclusive of `id` itself).
function _replay_chain_upstream(byid, id::AbstractString)
    out = Set{String}()
    stack = String[id]
    while !isempty(stack)
        c = get(byid, pop!(stack), nothing)
        c === nothing && continue
        for d in c.deps
            d in out && continue
            push!(out, d); push!(stack, d)
        end
    end
    return out
end

# The cells that re-run when `name` changes: those that read it, plus everything downstream of those.
# This is the reactive cone, so it is the same set the live notebook recomputes — which is the point,
# since the chain has to reproduce what moving the control actually does.
function _replay_chain_cone(cells, name::Symbol)
    out = Set{String}(c.id for c in cells if name in c.reads)
    changed = true
    while changed
        changed = false
        for c in cells
            c.id in out && continue
            any(d -> d in out, c.deps) || continue
            push!(out, c.id); changed = true
        end
    end
    return out
end

# Why this cell cannot be a link in a composed chain, or `nothing` if it can.
#
# The first two are about SIDE EFFECTS: `_cell_effect` already classifies a cell that opens a handle,
# reads the clock, or primes process state, and none of those should run once per position of a slider.
# The rest are about the `let`: a top-level `using`, a `const`, or a macro that rewrites the cell (or
# declares a control) is not something a local scope accepts, and emitting it anyway would throw at
# export time with a synthesized-source backtrace nobody can act on.
const _CHAIN_REFUSED_MACROS = ("@bind", "@replay", "@onclick", "@trace", "@md", "@web", "@tool")

# How many positions a COMPOSED sweep will run without being asked. An author who writes `@replay` has
# stated they want the sweep and the export dialog prices it; a chain sweep is inferred, so it has to
# decline the ones nobody chose. 512 covers every categorical control, a several-hundred-stop slider and
# a `TableSelect`, and excludes the combinatorial domains — a `RangeSlider`'s ordered pairs, a
# `MultiSelect`'s power set — where the chain would be evaluated thousands of times to save a `filter`.
# Past this the answer is to mark the expression by hand, which is a decision with a visible cost.
const _CHAIN_MAX_POSITIONS = 512

function _replay_chain_blocker(c)
    memoizes(c.kind) || return "is not a code cell"
    eff = ReportEngine._cell_effect(c)
    eff == ReportEngine.PURE || return string("is ", lowercase(string(eff)), " — it would run once per position")
    # The SOURCE decides this, not `provides`: an UNRESOLVED `using` (a package this process has not
    # loaded) is marked `:opaque` and leaves `provides` empty, so a `provides`-only check waves through
    # exactly the cell most likely to break — and what a `let` will accept is a syntactic question anyway.
    occursin(r"^\s*(using|import)\s"m, c.source) &&
        return "brings names in with `using`/`import`, which a `let` cannot hold"
    :opaque in c.flags && return "is opaque — the graph cannot say what it reads"
    occursin(r"^\s*const\s"m, c.source) && return "declares a `const`, which a `let` cannot hold"
    occursin(r"^\s*global\s"m, c.source) && return "declares a `global`, which would escape the sweep"
    for mac in _CHAIN_REFUSED_MACROS
        # Word-boundary, so `@md` does not refuse a cell over `@mdoc` and `@tool` does not refuse
        # `@toolbar`. A substring match here reads as a mysterious refusal with no way to find the cause.
        occursin(Regex(mac * "\\b"), c.source) &&
            return string("uses `", mac, "`, which does not compose into a `let`")
    end
    return nothing
end

# The synthesized closure, as source. One expression: the control's name is the PARAMETER, so the chain's
# own references to it resolve to the swept value and shadow the notebook global for the duration —
# exactly what `@replay`'s macro does for a hand-written mark.
function _chain_sweep_source(chain, control::AbstractString)
    io = IOBuffer()
    _print_sweep_let!(io, chain, control)
    print(io, "end")
    return String(take!(io))
end

# The opening both closures share: the control as the parameter, then the chain's sources inside a `let`.
function _print_sweep_let!(io, chain, control::AbstractString)
    print(io, control, " -> let\n")
    for c in chain
        print(io, c.source, "\n")
    end
end

# Is this table spec a candidate — an eager table with no mark of its own?
_replay_chain_candidate(spec) =
    spec isa AbstractDict && haskey(spec, "rows") && get(spec, "paged", false) !== true &&
    _table_replay_mark(spec) === nothing

# The chain sweeps this notebook admits: one per (cell, table) that has a replayable control upstream and
# a clean chain to it. Returns a list of `(; key, id, control, cell, source, held, blocked)` — `key` is
# how the writer finds the mark for a given table spec, and `held`/`blocked` are what the export says
# about the controls it did NOT sweep.
#
# ONE control per table, never a cross-product: two controls with 5 and 4 753 positions is 23 765 sweeps
# of the same chain, which is not a trade anyone would choose if asked.
#
# The others are HELD, which is a third state and not the same as frozen. A frozen control is DISABLED —
# nothing shipped for it, so it says so by not moving. A held one is enabled and working: it drives
# whatever else on the page has its own data, while the value it had AT EXPORT is baked into this table's
# shipped rows. So the band slider still moves the band figure and does not move the table, which is a
# true statement about precomputed data rather than a broken control.
function _chain_sweep_plan(cells)
    ctls, cones = _sweep_controls(cells)
    isempty(ctls) && return NamedTuple[]
    byid = Dict(c.id => c for c in cells)
    order = Dict(c.id => i for (i, c) in enumerate(cells))

    out = NamedTuple[]
    for c in cells
        memoizes(c.kind) || continue
        specs = _table_specs(c)
        isempty(specs) && continue
        # The table's own cell is a link too: it is the closure's body, so a `@bind` or an `@replay`
        # sitting beside the table would be re-run once per position just the same.
        pk = _pick_chain(byid, order, cones, ctls, c; include_self = true)
        pk === nothing && continue
        (; v, reach, chain, blocked) = pk
        held = String[String(x) for x in reach if x != v]
        for (si, spec) in enumerate(specs)
            _replay_chain_candidate(spec) || continue
            push!(out, (; key = string(c.id, "#", si), id = string(c.id, ":", v),
                        control = String(v), cell = c.id,
                        source = _chain_sweep_source(chain, String(v)),
                        held = held, blocked = blocked))
        end
    end
    return out
end

# The replayable controls a notebook declares, as name → (declaring cell id, domain length), and each
# one's reactive cone.
function _sweep_controls(cells)
    ctls = Dict{Symbol,Tuple{String,Int}}()
    for c in cells, b in c.binds
        dom = try
            ReportEngine.bind_domain(ReportEngine.Widget(b.widget, b.params, b.value))
        catch
            nothing
        end
        dom === nothing && continue
        ctls[b.name] = (c.id, length(dom))
    end
    cones = Dict(v => _replay_chain_cone(cells, v) for v in keys(ctls))
    return ctls, cones
end

# The control that drives cell `c`, the chain of upstream cells it re-runs, and why that chain cannot be
# swept (`blocked`, or `nothing`). `nothing` when no control reaches `c`. `reach` is every control that
# does, cheapest domain first, so the caller can name the ones it held.
function _pick_chain(byid, order, cones, ctls, c; include_self::Bool)
    reach = sort!([v for v in keys(ctls) if c.id in cones[v]]; by = v -> (ctls[v][2], String(v)))
    isempty(reach) && return nothing
    # An author who surfaced a control ON this cell has said which knob belongs to it — a stronger
    # signal than a domain size, and the reason `table_filtered` picks `region` over `band`.
    surfaced = Set{String}(n for col in c.controls for n in col)
    pick = isempty(surfaced) ? reach : (let s = [v for v in reach if String(v) in surfaced]
                                           isempty(s) ? reach : s
                                       end)
    v = first(pick)
    up = _replay_chain_upstream(byid, c.id)
    chain = sort!(Cell[byid[i] for i in intersect(up, cones[v]) if haskey(byid, i)];
                  by = x -> order[x.id])
    include_self && push!(chain, c)
    blocked = nothing
    for lk in chain
        b = _replay_chain_blocker(lk)
        b === nothing && continue
        blocked = string("`", lk.id, "` ", b)
        break
    end
    if blocked === nothing && ctls[v][2] > _CHAIN_MAX_POSITIONS
        # Only a table can take a hand-written `@replay`; a markdown cell's interpolations cannot.
        blocked = string("`", v, "` has ", ctls[v][2], " positions, past the ",
                         _CHAIN_MAX_POSITIONS, " a composed sweep will run unasked",
                         include_self ? " — mark the expression with `@replay` to ask for it" : "")
    end
    return (; v, reach, chain, blocked)
end

# ── Prose that follows its control ────────────────────────────────────────────────────────────────
# A markdown cell's `{{ }}` reads the graph exactly as a figure does, and live it moves with it. In a
# static export it did not: only ECharts series and tables were ever wired, so the sentence beside a
# replayed figure kept the numbers it had at export while the figure moved. That is worse than a
# control that does nothing — the page states something its own chart contradicts.
#
# What ships is one short STRING per interpolation per position, which is the cheapest thing on the
# page: a KPI line over a 31-stop slider is a couple of kilobytes of text, against the hundreds a
# single figure's sweep costs. So there is no cost dialog entry and no stride decision to make.
#
# Same one-control rule as a table, for the same reason, and the same refusals upstream.
function _prose_sweep_plan(cells)
    ctls, cones = _sweep_controls(cells)
    isempty(ctls) && return NamedTuple[]
    byid = Dict(c.id => c for c in cells)
    order = Dict(c.id => i for (i, c) in enumerate(cells))

    out = NamedTuple[]
    for c in cells
        is_prose(c.kind) || continue
        exprs = try; ReportEngine._md_interp_exprs(c.source); catch; String[]; end
        isempty(exprs) && continue
        pk = _pick_chain(byid, order, cones, ctls, c; include_self = false)
        pk === nothing && continue
        (; v, reach, chain, blocked) = pk
        push!(out, (; id = string(c.id, ":prose:", v), control = String(v), cell = c.id,
                    source = _prose_sweep_source(chain, String(v), exprs),
                    held = String[String(x) for x in reach if x != v], blocked = blocked))
    end
    return out
end

# The synthesized closure for a markdown cell: the upstream chain, then the cell's interpolations as a
# vector, in the order `_md_template` produced them — which is the order the rendered `.ival` spans are
# numbered in, so a position's strings land on the right words with no mapping to carry.
function _prose_sweep_source(chain, control::AbstractString, exprs)
    io = IOBuffer()
    _print_sweep_let!(io, chain, control)
    print(io, "Any[")
    for (i, e) in enumerate(exprs)
        i == 1 || print(io, ",\n")
        # Parenthesised: an interpolation is an expression in text, and `a ? b : c` or a bare `x for x
        # in y` would otherwise re-associate against the commas of the vector literal around it.
        print(io, "(", e, ")")
    end
    print(io, "]\nend")
    return String(take!(io))
end

# The attribute TEMPLATES are the render's working note to the export: which token built which
# attribute. The page never reads them — a position's finished attribute is precomputed into `slots` —
# so shipping them would put dead metadata, carrying the shape of a server asset path, into a static
# file. `data-islot` stays: that is what the page targets.
_strip_attr_templates(html::AbstractString) =
    occursin("data-itmpl-", html) ? replace(html, r"\sdata-itmpl-[-a-z0-9_:.]+=\"[^\"]*\"" => "") : html

# An interpolated ATTRIBUTE, resolved for every position of the control.
#
# The swept strings are the interpolations' values; the attribute is a template those sit inside
# (`frame_` + `07` + `.png`), so what the page needs is the finished attribute, not the value. And
# it has to be finished HERE rather than in the browser, because an asset URL in a static export is a
# `data:` URI that only the export can produce — which is also what finally collects every position's
# asset. Scanning for a literal `/n/<id>/asset/…` in the source could only ever find the one the
# author's export-time position happened to render.
#
# Rewritten by round-tripping a synthetic tag through `_export_embed_html`, so an attribute's URL is
# resolved by exactly the code that resolves a literal one — inline `data:` for a standalone page,
# a sibling path for a published site — instead of a second implementation that can drift from it.
function _prose_attr_slots(html::AbstractString, values, root; inline::Bool, media)
    slots = Any[]
    (occursin("data-islot=", html) && values isa AbstractVector) || return slots
    rewrite(url) = begin
        h = _export_embed_html(string("<img src=\"", url, "\">"), root; inline = inline, media = media)
        m = match(r"src=\"([^\"]*)\"", h)
        m === nothing ? String(url) : String(m.captures[1])
    end
    for tag in eachmatch(r"<[^>]*\sdata-islot=\"(\d+)\"[^>]*>", html)
        n = parse(Int, tag.captures[1])
        for m in eachmatch(r"\sdata-itmpl-([-a-z0-9_:.]+)=\"([^\"]*)\"", tag.match)
            attr, tmpl = String(m.captures[1]), String(m.captures[2])
            vals = String[]
            for pos in values
                s = tmpl
                for (k, v) in enumerate(pos isa AbstractVector ? pos : Any[pos])
                    s = replace(s, ReportRender._slot_token(k) => String(v))
                end
                push!(vals, rewrite(s))
            end
            push!(slots, Dict{String,Any}("slot" => n, "attr" => attr, "values" => vals))
        end
    end
    return slots
end

# Register them in the worker, and hand back the marks the writer attaches to each table spec. Called on
# both export paths that read the sweep registry — the cost dialog and the export itself — so what the
# dialog priced is what the page ships.
function _register_chain_sweeps!(nb::LiveNotebook)
    marks = Dict{String,Any}()
    nb.kernel isa ReportEngine.GateKernel || return marks
    plan = try
        _chain_sweep_plan(nb.report.cells)
    catch e
        @warn "@replay: could not analyse the cell graph for table chains" exception = (e, catch_backtrace())
        return marks
    end
    prose = try
        _prose_sweep_plan(nb.report.cells)
    catch e
        @warn "@replay: could not analyse the cell graph for prose" exception = (e, catch_backtrace())
        NamedTuple[]
    end
    # A refusal is reported once, here, with the cell and the reason — the whole point of the blocker
    # list is that an author can act on it, which they cannot do if it never leaves this function.
    for p in plan
        p.blocked === nothing && continue
        @info "@replay: `$(p.cell)`'s table cannot follow `$(p.control)` offline — $(p.blocked)"
    end
    for p in prose
        p.blocked === nothing && continue
        @info "@replay: `$(p.cell)`'s prose cannot follow `$(p.control)` offline — $(p.blocked)"
    end
    ok = [p for p in plan if p.blocked === nothing]
    okprose = [p for p in prose if p.blocked === nothing]
    # Sent even when EMPTY: the call is also what retires composed sweeps from an earlier shape of the
    # notebook, so returning early here would leave a deleted table's sweep running for the session.
    res = try
        ReportEngine.register_chain_replays(nb.kernel,
            vcat(Any[Dict{String,Any}("id" => p.id, "control" => p.control, "cell" => p.cell,
                                      "source" => p.source) for p in ok],
                 Any[Dict{String,Any}("id" => p.id, "control" => p.control, "cell" => p.cell,
                                      "source" => p.source, "target" => "prose") for p in okprose]))
    catch e
        @warn "@replay: registering composed table sweeps failed" exception = (e, catch_backtrace())
        nothing
    end
    res isa AbstractDict || return marks
    for p in ok
        st = String(get(res, p.id, ""))
        if st != "ok"
            @warn "@replay: `$(p.cell)`'s table could not be composed into a sweep" control = p.control reason = st
            continue
        end
        isempty(p.held) ||
            @info "@replay: `$(p.cell)`'s table follows `$(p.control)`; $(join(p.held, ", ")) held at the value this export was taken on"
        marks[p.key] = Dict{String,Any}("id" => p.id, "control" => p.control, "index" => -1)
    end
    # Prose marks are keyed by CELL, not by a spec inside it: a markdown cell has one set of
    # interpolations and the writer stamps the section it renders them into.
    for p in okprose
        String(get(res, p.id, "")) == "ok" || continue
        marks[string("prose:", p.cell)] = Dict{String,Any}("id" => p.id, "control" => p.control,
                                                           "cell" => p.cell, "target" => "prose")
    end
    return marks
end

# ── `@replay` sweeps at export time ──────────────────────────────────────────────────────────────────
# `@replay` is a pass-through while a notebook is being edited: it computes the control's current value
# and registers the closure, nothing more. THIS is where the marked expressions are actually evaluated
# across their domains — once, when an artifact is being built, so authoring never pays for it and the
# whole cost is attributable to the export that asked for it.
#
# Returns (assets, table, rows): `assets` are `(spec, bytes)` pairs in the same shape `_page_save_assets`
# produces, so they flow through the existing narrow/compress/inline path unchanged; `table` is what the
# page resolves a figure's route id against. Empty for an in-process kernel or a notebook with no marks —
# a sweep is never a precondition for exporting.
#
# `rows` is the union a replayed TABLE ships, mark id → rows, held apart from `table` on purpose: `table`
# is JSON'd into `window.__slateReplays`, and putting the rows there would carry every one of them twice
# — once as data, once as the table body the reader actually sees. The writer substitutes them into the
# table spec instead (`_replay_base_spec`).
# The sweep ids still backed by a cell that EXISTS, or `nothing` when the whole registry is live (the
# common case, and `nothing` means "no filter" downstream, so it costs nothing).
#
# The registry is keyed by cell id. A cell that runs again replaces its own marks, but nothing retires
# the marks of a cell that is later renamed or deleted. Renaming through the UI could be made to evict,
# but the notebook is a file — edit the `.jl` outside Slate and no rename event exists to hook. So the
# export reconciles instead, which catches every route in. Left alone, a stale mark is swept, packed and
# shipped for a cell that is not in the document: bytes the reader downloads and nothing can ever use,
# and a line in the export dialog naming a cell that no longer exists.
function _live_replay_ids(nb::LiveNotebook)
    plan = try; ReportEngine.replay_plan(nb.kernel); catch; nothing; end
    plan isa AbstractDict || return nothing
    ids = Set{String}(c.id for c in nb.report.cells)
    _cell_of(rec) = rec isa AbstractDict ?
        String(haskey(rec, "cell") ? rec["cell"] : get(rec, :cell, "")) : ""
    stale = [String(id) for (id, rec) in plan if !isempty(_cell_of(rec)) && !(_cell_of(rec) in ids)]
    isempty(stale) && return nothing
    @debug "@replay: dropping marks whose cell is gone" stale
    return [String(id) for id in keys(plan) if !(String(id) in stale)]
end

function _replay_sweep_assets(nb::LiveNotebook; stride::Integer = 1, strides = nothing)
    none() = (Tuple{Dict{String,Any},Vector{UInt8}}[], Dict{String,Any}(), Dict{String,Any}(), Dict{String,Any}[])
    nb.kernel isa ReportEngine.GateKernel || return none()
    live = _live_replay_ids(nb)   # drop marks whose cell is gone (see below) before paying to sweep them
    # A sweep that fails must not take the whole export down — the page is still worth having with its
    # controls frozen. But it must not vanish either: swallowing this silently produces an export that
    # looks complete and has every control disabled, with nothing anywhere saying why.
    got = try
        ReportEngine.run_replays(nb.kernel; stride = stride, strides = strides, only = live)
    catch e
        @warn "@replay sweeps failed — exporting with controls frozen" exception = (e, catch_backtrace())
        nothing
    end
    (got isa AbstractDict) || return none()
    _g(d, k, dv) = haskey(d, k) ? d[k] : get(d, Symbol(k), dv)
    assets = Tuple{Dict{String,Any},Vector{UInt8}}[]
    table = Dict{String,Any}()
    rows = Dict{String,Any}()
    # Marks whose sweep raised: their controls export frozen, and the export says which and why. The
    # reason is otherwise only in the worker's log, which whoever runs the export never sees.
    frozen = Dict{String,Any}[]
    for (id, r) in got
        r isa AbstractDict || continue
        err = _g(r, "error", nothing)
        if err !== nothing
            rec = Dict{String,Any}("control" => String(_g(r, "control", "")), "cell" => String(_g(r, "cell", "")),
                                   "error" => String(err))
            @warn "@replay: `$(rec["control"])` exports frozen: its sweep failed" cell = rec["cell"] reason = rec["error"]
            push!(frozen, rec)
            continue
        end
        # Prose carries its payload INLINE — a handful of short strings — so it has no asset to
        # register and must be taken before the "no bytes, nothing shipped" skip below.
        if String(_g(r, "target", "")) == "prose"
            vals = _g(r, "values", Any[])
            vals isa AbstractVector && !isempty(vals) || continue
            table[String(id)] = Dict{String,Any}(
                "control" => String(_g(r, "control", "")), "domain" => _g(r, "domain", Any[]),
                "target" => "prose", "values" => vals,
                "bytes" => Int(_g(r, "bytes", 0)), "seconds" => Float64(_g(r, "seconds", 0.0)))
            continue
        end
        b64 = String(_g(r, "b64", "")); isempty(b64) && continue
        bytes = try; Base64.base64decode(b64); catch; continue; end
        dtype = String(_g(r, "dtype", "f64"))
        name = String(_g(r, "name", "replay"))
        # `_asset_base` lives in ReportEngine (capture.jl) — same sanitiser `save_asset` uses, so a swept
        # asset's path reads like any other and non-ASCII control names stay distinct.
        path = string("data/", ReportEngine._asset_base(name), "-",
                      string(hash(bytes) % UInt32; base = 16, pad = 8), ".", dtype, ".bin")
        push!(assets, (Dict{String,Any}("path" => path, "name" => name,
                                        "mime" => "application/octet-stream",
                                        "dtype" => dtype, "shape" => collect(Int, _g(r, "shape", Int[])),
                                        "order" => String(_g(r, "order", "col"))), bytes))
        table[String(id)] = Dict{String,Any}(
            "asset" => path, "control" => String(_g(r, "control", "")),
            "domain" => _g(r, "domain", Any[]), "slice" => collect(Int, _g(r, "slice", Int[])),
            # Carried for the export summary: what this mark cost to compute and what it adds to the file.
            "bytes" => Int(_g(r, "bytes", 0)), "seconds" => Float64(_g(r, "seconds", 0.0)))
        # A table mark: the shipped slice is an ORDER over the union rows, and the page has to be told
        # that much so it drives a table rather than looking for a chart series.
        if String(_g(r, "target", "")) == "table"
            table[String(id)]["target"] = "table"
            # Body AND header: a control that hides columns sweeps the union of the column specs too,
            # and the position the author left the table on may show only some of them.
            rows[String(id)] = Dict{String,Any}("rows" => _g(r, "rows", Any[]),
                                                "cols" => _g(r, "cols", Any[]))
        end
    end
    return (assets, table, rows, frozen)
end

# ── `@bind` controls in a static export ──────────────────────────────────────────────────────────────
# The live page builds its controls in JS from the bind spec; a frozen page has no such step, so until
# now an exported `@bind` simply vanished — the reader saw the figure at whatever value the author last
# left it on, with no hint a control ever existed. This emits the real markup so a control can still be
# driven by whatever shipped data is attached to it (see the widget-side replay wiring).
#
# Rendered DISABLED. A control that moves but changes nothing is worse than no control at all: it reads
# as a broken page rather than a static one. The client ENABLES the ones it can actually drive, which
# also keeps this function honest — the export never has to know what data rode along.
_ctl_num(p, k, dflt) = (v = get(p, k, nothing); v isa Real ? string(v) : dflt)

# What a control's readout SAYS, as distinct from the value it holds. A bound endpoint arrives as
# whatever the author's range produced, and a range written `(0, 24_000)` against a float step gives
# one Int and one Float — printed raw, the reader sees "0 – 24000.0" under a slider whose every stop
# is a whole number. An integral float drops its tail here; the `value=` attribute keeps the real
# number, since that is what the client matches against the shipped domain.
_ctl_valtext(v::Integer) = string(v)
_ctl_valtext(v::Real) = (isfinite(v) && v == round(v)) ? string(Int(round(v))) : string(v)
_ctl_valtext(v) = string(v)

function _export_control_html(b)
    name = String(b.name)
    kind = lowercase(String(b.widget))
    p = b.params
    label = _esc(String(get(p, "label", name)))
    val = b.value
    inert = " title=\"This control needs data shipped with the page to do anything.\""
    attrs = string(" data-name=\"", _esc(name), "\" data-widget=\"", _esc(kind), "\" disabled", inert)
    # A control whose host is NOT an input (a range slider's pair, a table select's rows) carries the
    # identity on a wrapper and `data-off` in place of `disabled`, which a div does not have.
    hostattrs = string(" data-name=\"", _esc(name), "\" data-widget=\"", _esc(kind), "\" data-off=\"1\"", inert)
    wide = false
    body = if kind == "slider"
        string("<input type=\"range\" min=\"", _ctl_num(p, "min", "0"), "\" max=\"", _ctl_num(p, "max", "100"),
               "\" step=\"", _ctl_num(p, "step", "1"), "\" value=\"", _esc(string(val)), "\"", attrs, "/>",
               "<output class=\"exp-ctl-val\">", _esc(_ctl_valtext(val)), "</output>")
    elseif kind in ("select", "radio")
        opts = get(p, "options", nothing)
        opts isa AbstractVector || return ""
        io = IOBuffer()
        print(io, "<select", attrs, ">")
        for o in opts
            v = o isa AbstractDict ? get(o, "value", o) : o
            l = o isa AbstractDict ? String(get(o, "label", string(v))) : string(v)
            print(io, "<option value=\"", _esc(string(v)), "\"",
                  isequal(v, val) ? " selected" : "", ">", _esc(l), "</option>")
        end
        print(io, "</select>")
        String(take!(io))
    elseif kind in ("checkbox", "toggle")
        string("<input type=\"checkbox\"", val === true ? " checked" : "", attrs, "/>")
    elseif kind == "number"
        # Replayable exactly when the author bounded it — `bind_domain` agrees, and an unbounded one
        # falls through to the frozen branch below rather than rendering a box that does nothing.
        (get(p, "min", nothing) isa Real && get(p, "max", nothing) isa Real) ?
            string("<input type=\"number\" min=\"", _ctl_num(p, "min", "0"), "\" max=\"", _ctl_num(p, "max", "100"),
                   "\" step=\"", _ctl_num(p, "step", "1"), "\" value=\"", _esc(string(val)), "\"", attrs, "/>") :
            string("<span class=\"exp-ctl-frozen\">", _esc(string(val)), "</span>")
    elseif kind == "rangeslider"
        # The SAME construction and class names the live widget uses (widget-rangeslider.js +
        # notebook.css `.rsbox`): two native range inputs overlaid on one track, with a filled span
        # between the thumbs. Two separate stacked sliders would be a different control — the reader
        # cannot see the interval, and the page stops looking like the notebook it came from.
        lo, hi = val isa AbstractVector && length(val) == 2 ? (val[1], val[2]) :
                 (get(p, "min", 0), get(p, "max", 100))
        mn, mx, st = _ctl_num(p, "min", "0"), _ctl_num(p, "max", "100"), _ctl_num(p, "step", "1")
        span = (v -> (fl = tryparse(Float64, mn); fh = tryparse(Float64, mx); fv = Float64(v);
                      (fl === nothing || fh === nothing || fh == fl) ? 0.0 :
                      100 * (fv - fl) / (fh - fl)))
        thumb(cls, v) = string("<input type=\"range\" class=\"rsin ", cls, "\" min=\"", mn,
                               "\" max=\"", mx, "\" step=\"", st, "\" value=\"", _esc(string(v)),
                               "\" disabled", inert, "/>")
        string("<span class=\"rsbox\"", hostattrs, ">",
               "<span class=\"rstrack\"><span class=\"rsfill\" style=\"left:", round(span(lo); digits = 3),
               "%;right:", round(100 - span(hi); digits = 3), "%\"></span></span>",
               thumb("exp-rs-lo", lo), thumb("exp-rs-hi", hi),
               "</span><output class=\"exp-ctl-val rsval\">",
               _esc(string(_ctl_valtext(lo), " – ", _ctl_valtext(hi))), "</output>")
    elseif kind == "tableselect"
        rows = get(p, "rows", nothing)
        cols = get(p, "columns", nothing)
        (rows isa AbstractVector && cols isa AbstractVector) || return ""
        wide = true
        sel = val isa Integer ? Int(val) : 0
        io = IOBuffer()
        print(io, "<div class=\"exp-ts\"", hostattrs, " data-selrow=\"", sel, "\"><table><thead><tr>")
        for c in cols
            print(io, "<th>", _esc(string(c isa AbstractDict ? get(c, "name", "") : c)), "</th>")
        end
        print(io, "</tr></thead><tbody>")
        for (i, r) in enumerate(rows)
            print(io, "<tr", i == sel ? " class=\"sel\"" : "", ">")
            for cell in (r isa AbstractVector ? r : Any[r])
                print(io, "<td>", _esc(cell === nothing ? "" : string(cell)), "</td>")
            end
            print(io, "</tr>")
        end
        print(io, "</tbody></table></div>")
        String(take!(io))
    elseif kind == "multicheck"
        # A checkbox list, the same shape the live page draws (`view.js`, `w === 'multicheck'`). Sharing
        # the `multiselect` branch turned it into a `<select multiple>`, where a plain click clears every
        # other choice and keeping two needs a modifier — so the exported control was not merely styled
        # differently from the live one, it took different gestures to operate.
        #
        # The host is the wrapping span rather than an input, so it carries `data-off` like the range
        # slider's pair does; `disabled` means nothing on a span. Each box is disabled individually, and
        # `Slate.replay.enable` re-enables them through `_inputs`. Nothing else on the client needed
        # changing: `read` and `mirror` already fell back to `input[type=checkbox]` for this kind.
        opts = get(p, "options", nothing)
        opts isa AbstractVector || return ""
        chosen = val isa AbstractVector ? Set(string.(val)) : Set{String}()
        io = IOBuffer()
        print(io, "<span class=\"exp-checkgroup\"", hostattrs, ">")
        for o in opts
            v = o isa AbstractDict ? get(o, "value", o) : o
            l = o isa AbstractDict ? String(get(o, "label", string(v))) : string(v)
            print(io, "<label><input type=\"checkbox\" value=\"", _esc(string(v)), "\"",
                  string(v) in chosen ? " checked" : "", " disabled/><span class=\"optlbl\">",
                  _esc(l), "</span></label>")
        end
        print(io, "</span>")
        String(take!(io))
    elseif kind == "multiselect"
        opts = get(p, "options", nothing)
        opts isa AbstractVector || return ""
        chosen = val isa AbstractVector ? Set(string.(val)) : Set{String}()
        io = IOBuffer()
        print(io, "<select multiple size=\"", min(length(opts), 6), "\"", attrs, ">")
        for o in opts
            v = o isa AbstractDict ? get(o, "value", o) : o
            l = o isa AbstractDict ? String(get(o, "label", string(v))) : string(v)
            print(io, "<option value=\"", _esc(string(v)), "\"",
                  string(v) in chosen ? " selected" : "", ">", _esc(l), "</option>")
        end
        print(io, "</select>")
        String(take!(io))
    else
        # Unbounded or free-form (text, date, colour, an unbounded number…). There is no finite set of
        # answers to ship, so show the value the page was built at rather than a control that cannot
        # work. Same honesty as the PDF's frozen parameter strip.
        string("<span class=\"exp-ctl-frozen\">", _esc(string(val)), "</span>")
    end
    return string("<label class=\"exp-ctl", wide ? " exp-ctl-wide" : "", "\"><span class=\"exp-ctl-lbl\">",
                  label, "</span>", body, "</label>")
end

# Every `@bind` in the notebook, by variable name — so a cell that SURFACES a control can render it
# without declaring it.
_bind_index(cells) = Dict{String,Any}(String(b.name) => b for c in cells for b in c.binds)

# Every name any cell surfaces. Surfacing MOVES a control, it does not copy it: the live page renders
# nothing where a surfaced control was declared, which is the point — the knob belongs beside the
# figure it drives, and a second copy sitting alone above the definition is the layout the author
# was getting rid of.
_surfaced_names(cells) = Set{String}(nm for c in cells for col in c.controls for nm in col)

# A control is DECLARED in one cell and may be SURFACED beside several figures (`controls=` on the
# header), which is the layout an author actually reads: the knob sits next to the thing it drives.
# The export used to render only what each cell declared, so every surfaced strip vanished and the
# page put one control at the top with its figures scattered below — a different document from the
# one that was written. `controls` wins where it is set, and its columns are preserved, because the
# grouping (`[freq,amp],phase`) is part of the layout too.
function _export_controls_html(c, byname = Dict{String,Any}(), surfaced = Set{String}())
    cols = if !isempty(c.controls)
        c.controls
    elseif !isempty(c.binds)
        # A declaring cell renders only the controls nobody moved: one column each, and nothing at
        # all once every one of them is surfaced somewhere else.
        [[String(b.name)] for b in c.binds if !(String(b.name) in surfaced)]
    else
        return ""
    end
    isempty(cols) && return ""
    io = IOBuffer()
    print(io, "<div class=\"exp-ctls\">")
    any_rendered = false
    for col in cols
        html = join(begin
                        b = get(byname, nm, nothing)
                        b === nothing ? "" : _export_control_html(b)
                    end for nm in col)
        isempty(html) && continue
        any_rendered = true
        print(io, "<div class=\"exp-ctlcol\">", html, "</div>")
    end
    print(io, "</div>")
    return any_rendered ? String(take!(io)) : ""
end

# ── Author-embedded media (drag/drop / paste into a Markdown or web cell) ────────────────────────────
# A cell can reference media two ways: an inline `data:<mime>;base64,…` URL (bytes live in the source),
# or the live asset route `/n/<id>/asset/<rel>` (bytes are a file under the notebook's project dir).
# Neither survives a STATIC export untouched — the route is a dead link once the server is gone, and
# Typst (sandboxed) can't resolve either form — so every export flow routes such references through
# these shared helpers to inline, copy, or stage the bytes. `_EMBED_SRC_RE` matches a media `src="…"`
# in RENDERED HTML; `_EMBED_MD_RE` matches a Markdown `![alt](…)` image in cell SOURCE (the PDF path
# transforms the markdown string, not rendered HTML).
const _EMBED_SRC_RE = Regex(raw"""\bsrc=(["'])(data:[^"']+|/n/[^"'/]+/asset/[^"']+)\1""")
# The URL, then an OPTIONAL CommonMark title (` "…"`) before the `)` — so `![a](url "cap")` still matches,
# then an OPTIONAL `{width=…}` attribute block (capture 3), which binds to the image it directly follows.
const _EMBED_MD_RE  = Regex(raw"""!\[([^\]]*)\]\(\s*(data:[^)\s]+|/n/[^)/\s]+/asset/[^)\s]+)(?:\s+"[^"]*")?\s*\)(\{[^{}\n]*\})?""")
# The same shape with any URL.
const _MD_IMG_RE    = Regex(raw"""!\[([^\]]*)\]\(\s*([^)\s]+)(?:\s+"[^"]*")?\s*\)(\{[^{}\n]*\})?""")
# Any markdown image followed by an attribute block, whatever its URL — used to drop blocks the Typst
# path has already consumed (or can't use), so one never reaches the page as literal prose.
const _MD_IMG_ATTR_RE = Regex(raw"""(!\[[^\]]*\]\([^)\n]*\))\{[^{}\n]*\}""")
_md_drop_attrs(s::AbstractString) = replace(String(s), _MD_IMG_ATTR_RE => s"\1")
# mime → a file extension for a data-URL blob written to disk (PDF/publish externalization).
const _MIME_EXT = Dict("image/png" => ".png", "image/jpeg" => ".jpg", "image/gif" => ".gif",
    "image/webp" => ".webp", "image/svg+xml" => ".svg", "image/bmp" => ".bmp", "image/avif" => ".avif",
    "image/x-icon" => ".ico", "audio/mpeg" => ".mp3", "audio/wav" => ".wav", "audio/ogg" => ".ogg",
    "audio/flac" => ".flac", "audio/mp4" => ".m4a", "video/mp4" => ".mp4", "video/webm" => ".webm",
    "video/quicktime" => ".mov", "video/x-m4v" => ".m4v", "video/ogg" => ".ogv")
_mime_ext(mime::AbstractString) = get(_MIME_EXT, lowercase(strip(String(mime))), ".bin")
# Backslash-escape CommonMark-active punctuation so fallback alt text renders LITERALLY (never as
# math/code/emphasis) when it lands in a `.md` fed to cmarker — e.g. an alt of `price $5–$9` must not
# open Typst math and abort the compile.
_md_escape_text(s::AbstractString) = replace(String(s), r"[\\`*_\[\]<$]" => s"\\\0")

# Resolve a project-relative `/asset/` path (already URL-decoded) to its confined absolute file, or
# `nothing` if `assetbase` is unset or the path escapes the project. Shared by every embedded-media path.
function _asset_abspath(assetbase::AbstractString, rel::AbstractString)
    p = _confined_path(assetbase, rel)
    (p !== nothing && isfile(p)) ? p : nothing
end

# A markdown image, or the `src` of an <img>/<video>/<audio>/<source> tag in markdown, that names a file
# in the notebook's project by a relative path, pointed at the notebook's asset route. Relative paths
# resolve against the project dir, as `@asset`'s do. Every reader of markdown knows that route: the live
# page loads it, and the exports inline it, copy it beside a page or stage it for Typst. The author's
# source keeps the relative path, and a target that names no file in the project is left as written.
const _LOCAL_MD_IMG_RE  = r"(!\[[^\]]*\]\(\s*)([^)\s]+)"
const _LOCAL_TAG_SRC_RE = r"(<(?:img|video|audio|source)\b[^>]*?\bsrc=)([\"'])([^\"']+)\2"i
_is_relative_ref(u::AbstractString) =
    !isempty(u) && !startswith(u, "/") && !startswith(u, "#") && !occursin(r"^[A-Za-z][A-Za-z0-9+.-]*:", u)
# `dir`: the project folder relative paths are written from ("" = the project root, as for a notebook's
# markdown); a markdown FILE's links are relative to the folder it sits in.
function _local_media(src::AbstractString, nbid::AbstractString, assetbase::AbstractString; dir::AbstractString = "")
    s = String(src)
    (isempty(nbid) || isempty(assetbase)) && return s
    (occursin("![", s) || occursin(r"<(?:img|video|audio|source)\b"i, s)) || return s
    route(u) = begin
        _is_relative_ref(u) || return nothing
        rel = HTTP.URIs.unescapeuri(startswith(u, "./") ? u[3:end] : u)
        isempty(dir) || (rel = replace(normpath(joinpath(dir, rel)), '\\' => '/'))
        _asset_abspath(assetbase, rel) === nothing && return nothing
        "/n/" * nbid * "/asset/" * join((HTTP.URIs.escapeuri(x) for x in split(rel, '/')), "/")
    end
    s = replace(s, _LOCAL_MD_IMG_RE => function (m)
        mm = match(_LOCAL_MD_IMG_RE, m); r = route(String(mm.captures[2]))
        r === nothing ? m : string(mm.captures[1], r)
    end)
    return replace(s, _LOCAL_TAG_SRC_RE => function (m)
        mm = match(_LOCAL_TAG_SRC_RE, m); r = route(String(mm.captures[3]))
        r === nothing ? m : string(mm.captures[1], mm.captures[2], r, mm.captures[2])
    end)
end

# Decode ONE embedded-media URL to (bytes, mime, ext), or `nothing` if it isn't a `data:`/asset ref or
# the file is unreadable / escapes the project. `assetbase` is the notebook's asset root (`_proj_root`).
function _embedded_media(assetbase::AbstractString, url::AbstractString)
    u = String(url)
    if startswith(u, "data:")
        m = match(r"^data:([^;,]*)((?:;[^,]*)*),(.*)$"s, u)
        m === nothing && return nothing
        mime = isempty(m.captures[1]) ? "text/plain" : String(m.captures[1])
        b64 = occursin("base64", something(m.captures[2], ""))
        payload = String(m.captures[3])
        bytes = try
            b64 ? Vector{UInt8}(Base64.base64decode(payload)) :
                  Vector{UInt8}(codeunits(HTTP.URIs.unescapeuri(payload)))
        catch; return nothing; end
        return (bytes, mime, _mime_ext(mime))
    end
    mm = match(r"^/n/[^/]+/asset/(.*)$", u)
    mm === nothing && return nothing
    p = _asset_abspath(assetbase, HTTP.URIs.unescapeuri(String(mm.captures[1])))
    p === nothing && return nothing
    bytes = try; read(p); catch; return nothing; end
    # `_site_ctype` may carry a `; charset=…` suffix — harmless in a data: URI, but strip for a clean mime.
    return (bytes, first(split(_site_ctype(p), ';')), lowercase(splitext(p)[2]))
end

_data_url_mime(u::AbstractString) = (m = match(r"^data:([^;,]*)", String(u)); m === nothing ? "" : String(m.captures[1]))
# Video/audio can't ride a `data:` URL the way an image can: a media element wants byte-RANGE access to
# start and seek, and a `data:` resource has no ranges — so a clip that plays live degrades to a dead
# player (and an origin complaint) once the page is opened from `file://`. Standalone export therefore
# parks media bytes in a registry and hands each element a `blob:` URL on load (`_EXPORT_MEDIA_JS`).
_is_blob_media(mime::AbstractString) = (m = lowercase(String(mime)); startswith(m, "video/") || startswith(m, "audio/"))

# Make author-embedded media in a rendered-HTML fragment survive a static export. `inline=true`
# (standalone) rewrites an asset-route `src` to an inline `data:` URI — or, for video/audio, moves the
# bytes into `media` and leaves a `data-slate-media` marker; `inline=false` (published) rewrites it to a
# page-relative path (the file itself is copied by `_write_page_assets!` via `_markdown_asset_files`).
# An already-inline `data:` image is self-contained and passes through untouched.
function _export_embed_html(html::AbstractString, assetbase::AbstractString; inline::Bool, media = nothing)
    s = String(html)
    # Fast path: asset-route srcs always need rewriting; a data: src only when it's media awaiting a blob.
    (occursin("/n/", s) || (media !== nothing && occursin("data:", s))) || return s
    replace(s, _EMBED_SRC_RE => function (m)
        mm = match(_EMBED_SRC_RE, m); q = mm.captures[1]; url = String(mm.captures[2])
        isdata = startswith(url, "data:")
        if inline
            # A data: image is already fine as-is; only media is re-homed onto a blob.
            (isdata && !(media !== nothing && _is_blob_media(_data_url_mime(url)))) && return m
            got = _embedded_media(assetbase, url); got === nothing && return m
            bytes, mime, _ = got
            if media !== nothing && _is_blob_media(mime)
                key = string("m", length(media) + 1)
                push!(media, (key, String(mime), Base64.base64encode(bytes)))
                return string("data-slate-media=", q, key, q)
            end
            isdata && return m
            return string("src=", q, "data:", mime, ";base64,", Base64.base64encode(bytes), q)
        else
            isdata && return m
            am = match(r"^/n/[^/]+/asset/(.*)$", url); am === nothing && return m
            rel = HTTP.URIs.unescapeuri(String(am.captures[1]))
            href = join((HTTP.URIs.escapeuri(x) for x in split(rel, '/')), "/")
            return string("src=", q, href, q)
        end
    end)
end

# Give every `data-slate-media` element (see `_export_embed_html`) a real, seekable resource: decode its
# registered bytes once and hand it a `blob:` URL carrying the true mime. Runs at the end of <body>, so
# the elements exist and no failed `data:` load is ever attempted. With scripting off the player stays
# empty — the honest outcome for bytes that only a script can hand over.
const _EXPORT_MEDIA_JS = raw"""
(function(){
window._slateMediaIn=function(root){var R=window.__slateMedia||{};
Array.prototype.forEach.call((root||document).querySelectorAll("[data-slate-media]"),function(el){
var m=R[el.getAttribute("data-slate-media")];if(!m)return;
var b=atob(m.b64),n=b.length,u=new Uint8Array(n);for(var i=0;i<n;i++)u[i]=b.charCodeAt(i);
try{el.src=URL.createObjectURL(new Blob([u],{type:m.mime}));}catch(e){}});};
window._slateMediaIn(document);})();
"""

# Every project file a notebook references through the asset route — `![](/n/<id>/asset/…)` or a raw
# `<img src="/n/<id>/asset/…">`, in ANY cell's SOURCE (markdown / web panes) or in a code/web cell's
# rendered HTML OUTPUT — as `project-relative path => source file`. Feeds both `_referenced_page_assets`
# (publish copies each into the page dir) and the bundle staging (untracked media travels with the .jl).
# `data:` refs are skipped (they carry their own bytes). Any subdir is honoured — the rel is verbatim.
function _embedded_asset_files(cells, assetbase::AbstractString)
    out = Dict{String,String}()
    base = String(assetbase); isempty(base) && return out
    add(url) = begin
        am = match(r"^/n/[^/]+/asset/(.*)$", String(url)); am === nothing && return   # asset-route only (skip data:)
        rel = HTTP.URIs.unescapeuri(String(am.captures[1]))
        p = _asset_abspath(base, rel); p === nothing || (out[rel] = p)
    end
    scan(s) = (for re in (_EMBED_MD_RE, _EMBED_SRC_RE), mt in eachmatch(re, String(s)); add(mt.captures[2]); end)
    for c in cells
        scan(_local_media(c.source, "_", base))       # a relative path names a project file too
        c.output === nothing && continue
        for ch in c.output.display                              # code/web cell HTML output (e.g. a WebPage)
            ch.mime == "text/html" && scan(String(copy(ch.data)))
        end
    end
    return out
end

# The file of an asset-route URL when it is a video or an audio file, else `nothing`.
function _media_file(assetbase::AbstractString, url::AbstractString)
    m = match(r"^/n/[^/]+/asset/(.*)$", url)
    p = m === nothing ? nothing : _asset_abspath(assetbase, HTTP.URIs.unescapeuri(String(m.captures[1])))
    return p !== nothing && _is_blob_media(_site_ctype(p)) ? p : nothing
end

# The mark of a video or audio file in staged markdown (see `_stage_typst_md_media`). The unit
# separator does not occur in markdown text.
const _MEDIA_MARK_RE = r"\x1fmedia:([^\x1f]*)\x1f"
_media_mark(path::AbstractString) = string("\x1fmedia:", path, "\x1f")
# The markdown `md` with no media marks, and the file of its first mark, or `nothing`.
_take_media_marks(md::AbstractString) =
    (m = match(_MEDIA_MARK_RE, md); (replace(md, _MEDIA_MARK_RE => ""), m === nothing ? nothing : String(m[1])))

# Stage author-embedded Markdown images into a Typst project dir so `image()` resolves (Typst is
# sandboxed to `dir`). Each `data:`/asset IMAGE → bytes written as `<base>_media<N>.<ext>`, its
# `![alt](…)` rewritten to that local filename. Non-image media (audio/video, which a PDF can't play)
# collapse to their alt text. With `media = true`, a video or audio file of the project also leaves a
# mark with its path after the alt text: `_take_media_marks` removes it before the text is written.
# An image whose file is not in `dir` after that (a missing file, a file outside the project, a remote
# address) shows its alt text, or its address when it has no alt text, and adds a line to `warnings`
# with the id `cell`: Typst stops the whole compile on a missing file.
# Images in code spans and fenced code blocks stay as they are.
function _stage_typst_md_media(md::AbstractString, dir::AbstractString, base::AbstractString,
                               assetbase::AbstractString; sizes = nothing, warnings = nothing, cell = nothing,
                               media::Bool = false)
    s = _local_media(md, "_", assetbase)
    if occursin("data:", s) || occursin("/asset/", s)
        # Which images stand alone on their line (a figure, centred) vs sit in a run of prose (inline
        # where the author put them) — the markdown equivalent of the HTML's `p > img:only-child`.
        # `replace` below visits matches in document order, so this is indexed by match number.
        alone = [strip(_line_around(s, mt.offset)) == strip(mt.match) for mt in eachmatch(_EMBED_MD_RE, s)]
        n = Ref(0); mi = Ref(0)
        s = replace(s, _EMBED_MD_RE => function (m)
            mm = match(_EMBED_MD_RE, m); alt = String(mm.captures[1]); url = String(mm.captures[2])
            mi[] += 1
            clip = _media_file(assetbase, url)
            clip === nothing || return string(isempty(alt) ? "" : _md_escape_text(alt), media ? _media_mark(clip) : "")
            got = _embedded_media(assetbase, url)
            got === nothing && return m   # unreadable: the pass below replaces it
            bytes, mime, ext = got
            startswith(lowercase(mime), "image/") || return isempty(alt) ? "" : _md_escape_text(alt)
            n[] += 1
            fname = string(base, "_media", n[], isempty(ext) ? _mime_ext(mime) : ext)
            write(joinpath(dir, fname), bytes)
            # Markdown has nowhere to hang a size or a placement, so both travel beside the document.
            if sizes !== nothing
                e = mm.captures[3] === nothing ? Dict{String,Any}() : _typst_media_size(String(mm.captures[3]))
                get(alone, mi[], false) && (e["block"] = true)
                isempty(e) || (sizes[fname] = e)
            end
            return string("![", alt, "](", fname, ")")
        end)
    end
    s = _map_outside_code(s) do t
        replace(t, _MD_IMG_RE => function (m)
            mm = match(_MD_IMG_RE, m); alt = String(mm.captures[1]); url = String(mm.captures[2])
            _asset_abspath(dir, url) === nothing || return m
            warnings === nothing || push!(warnings, string(cell === nothing ? "" : "Cell $cell: ", "the file of the image `", url,
                "` is not in the project, so the export shows ", isempty(alt) ? "its address" : "its alt text", " in its place."))
            return _md_escape_text(isempty(alt) ? url : alt)
        end)
    end
    return _md_drop_attrs(s)   # consumed above, or unusable — never printed
end

# A `{width=… height=…}` block → what Typst needs: `key => (magnitude, unit)`. A bare number is CSS
# px (what a web author means), converted at 96dpi; `%`/`em` stay relative, everything else lands in pt.
function _typst_len(v::AbstractString)
    m = match(r"^(-?\d+(?:\.\d+)?)\s*(%|px|pt|em|cm|mm|in)?$", strip(String(v)))
    m === nothing && return nothing
    x = parse(Float64, m.captures[1])
    u = m.captures[2] === nothing ? "px" : lowercase(String(m.captures[2]))
    u == "%" && return (x, "%")
    u == "em" && return (x, "em")
    return (x * (u == "px" ? 0.75 : u == "cm" ? 28.3465 : u == "mm" ? 2.83465 : u == "in" ? 72.0 : 1.0), "pt")
end

function _typst_media_size(spec::AbstractString)
    out = Dict{String,Any}()
    for m in eachmatch(ReportRender._ATTR_ITEM_RE, spec)
        m.captures[3] === nothing && continue
        k = lowercase(String(m.captures[3]))
        v = String(something(m.captures[4], m.captures[5], m.captures[6], ""))
        if k in ("width", "height")
            t = _typst_len(v)
            t === nothing || (out[k] = Any[t[1], t[2]])
        elseif k == "align" && lowercase(v) in ("left", "center", "right")
            out["align"] = lowercase(v)
        end
    end
    return out
end

# The whole line containing byte index `i` — the paragraph context a markdown image sits in.
function _line_around(s::AbstractString, i::Integer)
    nb = findprev('\n', s, i); ls = nb === nothing ? firstindex(s) : nextind(s, nb)
    na = findnext('\n', s, i); le = na === nothing ? lastindex(s) : prevind(s, na)
    return le < ls ? "" : SubString(s, ls, le)
end

# The `save_asset` blobs a notebook produced → Vector of (spec, bytes), where `spec` is the shared
# metadata dict (`_asset_common`: path, mime, name, size, sha, cell, created, dtype/shape/order). The
# producing cell stored them on its output. Empty unless a cell called `save_asset`.
# A `@web(...)` widget cell — it renders a WebPage/widget, not code you'd read. Exports hide its source
# (like a `@bind` cell) so the page shows the widget, not the `@web(...)` skin + its inline `{{ }}` data.
_is_web_cell(c) = occursin(r"^\s*@web\b", c.source)

function _page_save_assets(nb::LiveNotebook)
    out = Tuple{Dict{String,Any},Vector{UInt8}}[]
    for c in nb.report.cells
        (exports_figures(c.kind) && c.output !== nothing) || continue
        for a in c.output.assets
            bytes = _asset_bytes(a)
            push!(out, (_asset_common(a, bytes, c.id), bytes))
        end
    end
    return out
end

# The RELATIVE module specifiers a JS source imports — `./x.js`, `../y/z.js` — across static imports,
# re-exports and dynamic `import()`. Bare specifiers ("preact", "@slate/widget") are deliberately left
# alone: those resolve through the page's import map, not the asset tree.
function _js_rel_imports(src::AbstractString)
    out = String[]
    pats = (r"(?:^|[\s;}])(?:import|export)\b[^;]*?\bfrom\s*[\"']([^\"']+)[\"']"m,
            r"\bimport\s*\(\s*[\"']([^\"']+)[\"']\s*\)",
            r"(?:^|[\s;}])import\s*[\"']([^\"']+)[\"']")
    for pat in pats, m in eachmatch(pat, src)
        s = String(m.captures[1])
        (startswith(s, "./") || startswith(s, "../")) && push!(out, s)
    end
    return unique(out)
end

_js_module_path(rel, spec) = replace(normpath(joinpath(dirname(rel), spec)), '\\' => '/')
# Takes a url as readily as a relative path, so the query and fragment come off first: `lib.mjs?v=2`
# is a module, and `splitext` alone reads its extension as `.mjs?v=2`. Both decisions about a MODULE
# run through this — the export's import map, and whether cell HTML may inline a url at the call site
# — so misreading a cache-busted module url puts a multi-megabyte `import("data:…")` back in the page.
_is_js(rel) = (e = lowercase(splitext(first(split(String(rel), ('?', '#'))))[2]); e == ".js" || e == ".mjs")

# The `@asset` JS MODULES a web cell imports — `Slate.assetUrl("…")` (preferred) or the legacy
# `location.pathname + "/asset/…"` — as `relative-path => file bytes`, read from the notebook's asset
# root. So a static export ships the widget's CODE (not just its `save_asset` DATA) and loads it offline.
#
# A cell names only the ENTRY module, so imports are FOLLOWED transitively: a front end split across
# several files would otherwise export with everything but its entry point missing, and fail to mount
# with a 404 that only shows up in a browser console nobody is watching.
function _web_asset_modules(nb::LiveNotebook)
    out = Dict{String,Vector{UInt8}}()
    base = String(get(nb.report.meta, "assetbase", "")); isempty(base) && return out
    rootn = normpath(base)
    pats = (r"location\.pathname\s*\+\s*[\"']/asset/([^\"']+)[\"']", r"assetUrl\(\s*[\"']([^\"']+)[\"']")
    queue = String[]
    for c in nb.report.cells                       # scan ALL cells — a `@web` cell is its own kind, not CODE
        for pat in pats, m in eachmatch(pat, c.source)
            push!(queue, String(m.captures[1]))
        end
    end
    while !isempty(queue)
        rel = String(strip(popfirst!(queue), '/'))
        haskey(out, rel) && continue
        # Containment: an asset path is author-controlled, and `../` must not walk out of the tree.
        p = _confined_path(rootn, rel)
        (p !== nothing && isfile(p)) || continue
        out[rel] = read(p)
        _is_js(rel) || continue
        for spec in _js_rel_imports(String(copy(out[rel])))
            push!(queue, _js_module_path(rel, spec))
        end
    end
    return out
end

# Inlining a module turns it into a `data:` URL, and a data: module has NO base URL to resolve its own
# `./x.js` against — the import throws before a line of it runs. So each specifier is replaced by the
# dependency's own data URL, which means resolving depth-first: a parent can't be encoded until every
# child it names already has its final bytes.
function _inline_js_modules(wm::Dict{String,Vector{UInt8}})
    done = Dict{String,Vector{UInt8}}()
    doing = Set{String}()
    dataurl(b) = string("data:text/javascript;base64,", Base64.base64encode(b))
    function resolve(rel)
        haskey(done, rel) && return done[rel]
        haskey(wm, rel) && _is_js(rel) || return get(wm, rel, nothing)
        if rel in doing
            # Cyclic imports are legal ES modules but cannot be expressed as nested data URLs — each
            # would have to contain the other. Left as-is so the failure is a specific console error
            # rather than a hang here.
            @warn "Slate export: circular JS imports can't be inlined for a standalone page" mod = rel
            return wm[rel]
        end
        push!(doing, rel)
        src = String(copy(wm[rel]))
        for spec in _js_rel_imports(src)
            dep = resolve(_js_module_path(rel, spec))
            dep === nothing && continue            # not shipped (missing file) — leave it to fail loudly
            url = dataurl(dep)
            src = replace(src, "\"$spec\"" => "\"$url\"", "'$spec'" => "'$url'")
        end
        delete!(doing, rel)
        return done[rel] = Vector{UInt8}(src)
    end
    for rel in keys(wm); resolve(rel); end
    return done
end

# The page-local assets a notebook's outputs reference → relative path => source (a local FILE path for
# a vendored asset like a geo map, or raw BYTES for a `save_asset` blob / an `@asset` JS module). The site
# builders write these into the PAGE's own dir so a published output doesn't depend on the server;
# standalone inlines them.
function _referenced_page_assets(nb::LiveNotebook; imports::Symbol = :cdn)
    files = _import_page_files(nb, imports)   # module graph → `imports/<hash>.mjs` siblings (`:sibling` only)
    for c in nb.report.cells
        exports_figures(c.kind) || continue
        for spec in _echarts_specs(c), (_, url) in _spec_geomaps(spec)     # geo maps → vendored file
            p = _geo_map_file(url)
            p === nothing || (files[_geo_asset_path(url)] = p)
        end
    end
    for (spec, bytes) in _page_save_assets(nb)                             # save_asset → bytes
        files[spec["path"]] = bytes
    end
    for (rel, bytes) in _web_asset_modules(nb)                             # @asset JS modules → bytes
        files[rel] = bytes
    end
    for (rel, path) in _embedded_asset_files(nb.report.cells, _proj_root(nb))   # author-embedded media → file
        files[rel] = path
    end
    for (rel, path) in _package_asset_files(nb)                                 # provide_assets! dirs → files
        files[rel] = path
    end
    return files
end

# Every file under a package's vendored asset dir (`provide_assets!`) as `ext-assets/<pkg>/<rel> => path`,
# so a static export carries the whole tree as page-local siblings — the offline mirror of the live
# `/ext-assets/<pkg>/…` route (the URL is rewritten to the leading-slash-stripped relative form in
# `_frontend_export_head`). A missing dir contributes nothing.
function _package_asset_files(nb::LiveNotebook)
    out = Pair{String,String}[]
    for (pkg, dir) in lock(() -> copy(nb.assets), nb.lock)   # an `/ext-assets/` route pull can merge at any time
        isdir(dir) || continue
        for (root, _, fnames) in walkdir(dir), f in fnames
            src = joinpath(root, f)
            # The key is the page-relative URL the exported HTML references, so it stays
            # forward-slashed. `joinpath` would emit backslashes on Windows and the published
            # page would not find its vendored assets.
            rel = replace(relpath(src, dir), '\\' => '/')
            push!(out, "ext-assets/" * pkg * "/" * rel => src)
        end
    end
    return out
end

# Write every asset a notebook's page references into `<page_dir>` at its relative path — so the
# published page finds them as plain siblings. A file source is copied; raw bytes are written. Returns
# how many were written. Page-local (not shared) keeps references prefix-free and robust to where the
# site is mounted.
function _write_page_assets!(page_dir::AbstractString, nb::LiveNotebook; imports::Symbol = :cdn)
    files = _referenced_page_assets(nb; imports = imports)
    for (rel, src) in files
        dst = joinpath(page_dir, rel)
        mkpath(dirname(dst))
        src isa AbstractVector{UInt8} ? write(dst, src) : cp(src, dst; force = true)
    end
    return length(files)
end

# The siblings a finished page asked for that could not be known before it was built — `export_html`'s
# `asset_sink`. Only `@replay` sweeps land here today, since they are evaluated during the export; a
# path already written by `_write_page_assets!` is simply rewritten with identical bytes.
function _write_sibling_assets!(page_dir::AbstractString, sink::AbstractDict)
    for (rel, bytes) in sink
        dst = joinpath(page_dir, String(rel))
        mkpath(dirname(dst))
        write(dst, bytes)
    end
    return length(sink)
end

# The export chart div's CSS height: honour the spec's Slate `height=` (`__size`) so a geo/tall chart
# gets its real height instead of the 340px default (a squished world map otherwise). Number → px.
function _chart_css_height(spec)
    sz = spec isa AbstractDict ? get(spec, "__size", nothing) : nothing
    h = sz isa AbstractDict ? get(sz, "height", nothing) : nothing
    h === nothing && return "340px"
    return h isa Number ? string(h, "px") : String(h)
end

# The client `Slate.asset(path)` loader for a STATIC page — the self-contained mirror of core.js's live
# one (an export can't load core.js). Resolves a `save_asset` path via `window.__slateAssets`: an inlined
# blob (`data`, base64, standalone) or a page-local sibling (`url`, published). Returns a Promise of the
# parsed JSON / decoded text / raw ArrayBuffer, keyed off the asset's mime — the SAME contract as live,
# so a widget's code is identical in the notebook, a standalone file, and a hosted site.
# The ECharts runtime an exported page carries: map registration, the Slate-key stripper, the
# tooltip formatter, the `@replay` wiring, and the render bootstrap. Lifted out of the writer
# verbatim so it is a NAMED CONSTANT — which is the only way the parse check in
# test/test_assets_syntax.jl can see it. This is JS living inside Julia string literals, so it
# goes through Julia's escape processing on the way out and the text here is not what a browser
# receives; checking the constant checks what actually ships.
#
# `_slateMaps` and `_slateCharts` are defined by the writer immediately before this is emitted.
# Per-mode option overrides (`__light`/`__dark`) and tooltip templates: the mirror of core.js
# `_slateForMode` and `_slateTipTemplates`, for pages that cannot load core.js. The mode is read from
# the `--bg` of the element the chart is themed from, so a docs page's toggle re-merges on re-theme
# like it re-colours everything else.
const _EXPORT_MODE_JS = raw"""
function _slateDarkSurface(el){var v=getComputedStyle(el||document.documentElement).getPropertyValue('--bg').trim(),r,g,b,m;
if((m=/^#([0-9a-f]{3}|[0-9a-f]{6})$/i.exec(v))){var h=m[1].length===3?m[1].split('').map(function(c){return c+c;}).join(''):m[1];
r=parseInt(h.slice(0,2),16);g=parseInt(h.slice(2,4),16);b=parseInt(h.slice(4,6),16);}
else if((m=/rgba?\(\s*([\d.]+)[ ,]+([\d.]+)[ ,]+([\d.]+)/i.exec(v))){r=+m[1];g=+m[2];b=+m[3];}
else return false;
return (0.2126*r+0.7152*g+0.0722*b)/255<0.5;}
function _slateDeepMerge(a,b){var isObj=function(x){return x!==null&&typeof x==='object'&&!Array.isArray(x);};
if(Array.isArray(a)&&Array.isArray(b)&&b.length&&b.every(isObj))
return a.map(function(x,i){return i<b.length?_slateDeepMerge(x,b[i]):x;}).concat(b.slice(a.length));
if(isObj(a)&&isObj(b)){var r=Object.assign({},a);for(var k in b)r[k]=(k in a)?_slateDeepMerge(a[k],b[k]):b[k];return r;}
return b;}
function _slateForMode(o,dark){if(!o||(!o.__light&&!o.__dark))return o;
var over=dark?o.__dark:o.__light,c=Object.assign({},o);delete c.__light;delete c.__dark;
return over?_slateDeepMerge(c,over):c;}
function _slateFillTip(tpl,p){var v=Array.isArray(p.value)?p.value:[p.value],dims=p.dimensionNames||[];
var esc=function(x){return String(x==null?'':x).replace(/[&<>"]/g,function(ch){return {'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;'}[ch];});};
return tpl.replace(/\{@\[(\d+)\]\}/g,function(_,i){return esc(v[+i]);})
.replace(/\{@([^}]+)\}/g,function(_,n){var i=dims.indexOf(n);return i<0?'':esc(v[i]);})
.replace(/\{a\}/g,function(){return esc(p.seriesName);}).replace(/\{b\}/g,function(){return esc(p.name);})
.replace(/\{c\}/g,function(){return esc(Array.isArray(p.value)?p.value.join(', '):p.value);});}
function _slateHasTipTpl(t){return !!t&&typeof t==='object'&&typeof t.formatter==='string'&&t.formatter.indexOf('{@')>=0;}
function _slateTipTemplate(t){if(!_slateHasTipTpl(t))return t;var tpl=t.formatter;
return Object.assign({},t,{formatter:function(ps){return (Array.isArray(ps)?ps:[ps]).map(function(p){return _slateFillTip(tpl,p);}).join('<br/>');}});}
function _slateTipTemplates(o){if(!o)return o;var series=Array.isArray(o.series)?o.series:null;
var top=Array.isArray(o.tooltip)?o.tooltip.some(_slateHasTipTpl):_slateHasTipTpl(o.tooltip);
if(!top&&!(series&&series.some(function(s){return s&&_slateHasTipTpl(s.tooltip);})))return o;
var c=Object.assign({},o);if(top)c.tooltip=Array.isArray(o.tooltip)?o.tooltip.map(_slateTipTemplate):_slateTipTemplate(o.tooltip);
if(series)c.series=series.map(function(s){return s&&_slateHasTipTpl(s.tooltip)?Object.assign({},s,{tooltip:_slateTipTemplate(s.tooltip)}):s;});
return c;}
"""

const _EXPORT_CHART_RUNTIME_JS = string(
    _EXPORT_MODE_JS,
    "function _slateEnsureMaps(reqs){return Promise.all((reqs||[]).map(function(r){",
    "if(!r||!r.name||(echarts.getMap&&echarts.getMap(r.name)))return Promise.resolve();",
    "if(_slateMaps[r.name]){try{echarts.registerMap(r.name,_slateMaps[r.name]);}catch(e){}return Promise.resolve();}",
    "if(!r.url)return Promise.resolve();",
    "return fetch(r.url).then(function(x){return x.json();}).then(function(j){echarts.registerMap(r.name,j);}).catch(function(){});}));}",
    # `registerMap`/`__size`/`requireScripts`/`__valuefmt`, and a series' `__replay` mark, are
    # Slate extensions rather than ECharts options — strip them before setOption.
    # `__valuefmt` becomes a real `tooltip.valueFormatter` here — the static mirror of core.js's
    # `_valueFormatter`. The spec crosses as DATA (a JSON option has no reviver, so a function
    # cannot) and is turned back into one at render, using `fmtCell` — the same renderer the
    # tables use. Where that isn't on the page the value falls back to its plain string rather
    # than throwing inside ECharts' tooltip path, which would wedge the axisPointer.
    "function _slateValueFmt(f){return function(v){if(v==null||v==='')return '—';",
    "try{return fmtCell(v,f);}catch(e){return String(v);}};}",
    "function _slateSansMaps(o){if(!o)return o;",
    "var mk=Array.isArray(o.series)&&o.series.some(function(x){return x&&(x.__replay||x.__valuefmt);});",
    "if(!o.registerMap&&!o.__size&&!o.requireScripts&&!o.__valuefmt&&!o.__renderer&&!mk)return o;",
    "var c=Object.assign({},o);delete c.registerMap;delete c.__size;delete c.requireScripts;delete c.__renderer;",
    "if(mk)c.series=o.series.map(function(x){if(!x||(!x.__replay&&!x.__valuefmt))return x;",
    "var y=Object.assign({},x);delete y.__replay;",
    "if(y.__valuefmt){y.tooltip=Object.assign({},y.tooltip,{valueFormatter:_slateValueFmt(y.__valuefmt)});delete y.__valuefmt;}",
    "return y;});",
    "if(c.__valuefmt){c.tooltip=Object.assign({},c.tooltip,{valueFormatter:_slateValueFmt(c.__valuefmt)});delete c.__valuefmt;}",
    "return c;}",
    # Renderer, most specific first. A reader whose browser cannot composite a canvas gets blank
    # charts and has no Settings panel to fix it — an exported page is a file, not the app — so
    # `?renderer=svg` on the URL is their way out and outranks everything the author chose.
    # localStorage is honoured too, which only reaches an export served from the app's own origin,
    # but costs nothing to check. Then the export-wide choice (`_slateExportRenderer`, written by the
    # writer below; empty unless the dialog forced one), then the chart's own `renderer=` kwarg.
    "function _slateRenderer(o){var q='',v='';",
    "try{q=new URLSearchParams(location.search).get('renderer')||'';}catch(e){}",
    "try{v=localStorage.getItem('slateRenderer')||'';}catch(e){}",
    "var r=q||v||(window._slateExportRenderer||'')||(o&&o.__renderer)||'canvas';",
    "return r==='svg'?'svg':'canvas';}",
    # ── `@replay` in an ECharts figure ───────────────────────────────────────────────────────
    # `Slate.replay.wire` (emitted with the asset shim above) owns everything except the call
    # that puts a slice on screen. What is left is the only ECharts-specific part: the DSL ZIPS,
    # so a line is `[[x,y],…]` and a heatmap `[[x,y,v],…]`, and the mark (echarts_dsl.jl
    # `_mark_replay!`) names which COMPONENT of each drawn entry the shipped array feeds.
    # Rewriting that one slot in the entries ALREADY DRAWN reuses their coordinates, so the zip
    # layout is expressed once, in Julia, and never restated here.
    "function _slateReplayEntries(cur,m,sl){if(m.comp===null||m.comp===undefined)return sl;",
    # A heatmap triple carries its own [xIndex,yIndex], so index the slice by those rather than
    # by position — correct however the entries happen to be ordered.
    "if(m.rank===2)return cur.map(function(p){var q=p.slice();q[m.comp]=sl[p[1]][p[0]];return q;});",
    "return cur.map(function(p,i){var q=p.slice();q[m.comp]=sl[i];return q;});}",
    # `visualMap` may be one component or a list; either is piecewise if any entry
    # declares `pieces` (or says so by `type`).
    "function _slateVmPiecewise(vm){return [].concat(vm).some(function(v){",
    "return v&&(v.pieces||v.type==='piecewise');});}",
    # `rec` rather than the chart: a re-themed chart is a NEW instance (ECharts 5 cannot change theme in
    # place), and the patch is kept so the new one reopens at the reader's position.
    "function _slateWireReplay(rec,opt,scope){var marks=[];",
    "((opt&&opt.series)||[]).forEach(function(s,i){if(s&&s.__replay)",
    "marks.push(Object.assign({series:i,base:s.data||[]},s.__replay));});",
    "if(!marks.length)return;",
    "Slate.replay.wire(marks,function(sl,m){",
    # series merge by INDEX, so naming only the changed one leaves the reader's zoom and legend
    # state untouched through every step of a drag.
    "var arr=[];for(var k=0;k<m.series;k++)arr.push({});",
    "arr.push({data:_slateReplayEntries(m.base,m,sl)});var patch={series:arr};",
    # A colour scale was fitted to whichever slice drew first; leaving it pinned clips
    # every other one. ANY rank — a calendar heatmap is rank 1 and was silently
    # excluded, so a replayed calendar kept the first region's range. A PIECEWISE map is
    # left alone: its `pieces` are an authored statement about what the colours mean.
    "if(opt.visualMap&&!_slateVmPiecewise(opt.visualMap)){var lo=Infinity,hi=-Infinity;",
    "var scan=function(v){if(Array.isArray(v))v.forEach(scan);",
    "else if(typeof v==='number'&&isFinite(v)){if(v<lo)lo=v;if(v>hi)hi=v;}};scan(sl);",
    "if(isFinite(lo)&&isFinite(hi))patch.visualMap={min:lo,max:hi};}",
    "rec.last=patch;if(rec.chart)rec.chart.setOption(patch);},scope);}",
    # Load a chart's `requireScripts` (echarts-gl etc.) before render — ONE <script> per url
    # (shared promise), ordered so a lib sees its deps; a failed load resolves so it can't wedge.
    "var _slateScripts={};function _slateLoadScript(u){if(_slateScripts[u])return _slateScripts[u];",
    "_slateScripts[u]=new Promise(function(res){var s=document.createElement('script');s.src=u;s.async=false;",
    "s.onload=function(){res();};s.onerror=function(){res();};document.head.appendChild(s);});return _slateScripts[u];}",
    "function _slateEnsureScripts(reqs){return Promise.all((reqs?[].concat(reqs):[]).map(function(u){return u?_slateLoadScript(u):Promise.resolve();}));}",
    "function _slateFindIn(roots,id){for(var i=0;i<roots.length;i++){var r=roots[i];",
    "var el=r.getElementById?r.getElementById(id):r.querySelector('[id=\"'+id+'\"]');if(el)return el;}return null;}",
    # Mount `[[domid, option], …]` found under `scope.roots` (default: the page), themed from the CSS
    # variables on `scope.themeEl`. Returns one record per chart so a caller can re-theme
    # (`_slateRethemeCharts`) or dispose (`_slateDisposeCharts`) them — the docs embed does both. A page
    # with no data assets has no asset runtime, so no `Slate`; its charts are all in the one document.
    "function _slateMountCharts(list,scope){scope=scope||{};",
    "var roots=scope.roots||(window.Slate&&Slate.roots?Slate.roots():[document]),out=[];",
    "if(!window.echarts)return out;",
    "try{echarts.registerTheme('slate',_slateExportTheme(scope.themeEl));}catch(e){}",
    "list.forEach(function(c){var el=_slateFindIn(roots,c[0]);if(!el)return;var opt=c[1];",
    "var reqs=opt&&opt.registerMap?[].concat(opt.registerMap):[];",
    "var rec={el:el,opt:opt,themeEl:scope.themeEl,chart:null,ro:null,last:null,gone:false};out.push(rec);",
    # A GL lib (requireScripts) must load BEFORE echarts.init — an instance created before
    # echarts-gl registers its 3D views renders a GL series blank. So init INSIDE the .then.
    "Promise.all([_slateEnsureMaps(reqs),_slateEnsureScripts(opt&&opt.requireScripts)]).then(function(){",
    "if(rec.gone)return;_slateInitChart(rec);if(!scope.nowire)_slateWireReplay(rec,opt,scope);",
    # A ResizeObserver follows the element, not the window: a docs sidebar collapsing resizes the
    # content column without any window resize.
    "if(window.ResizeObserver){rec.ro=new ResizeObserver(function(){if(rec.chart)rec.chart.resize();});rec.ro.observe(el);}",
    "else window.addEventListener('resize',function(){if(rec.chart)rec.chart.resize();});});});",
    "return out;}",
    "function _slateInitChart(rec){var ch=echarts.init(rec.el,'slate',{renderer:_slateRenderer(rec.opt)});",
    "ch.setOption(_slateSansMaps(_slateTipTemplates(_slateForMode(rec.opt,_slateDarkSurface(rec.themeEl)))));if(rec.last)ch.setOption(rec.last);rec.chart=ch;}",
    "function _slateRethemeCharts(recs,themeEl){if(!window.echarts)return;",
    "try{echarts.registerTheme('slate',_slateExportTheme(themeEl));}catch(e){}",
    "(recs||[]).forEach(function(r){if(r.gone||!r.chart)return;r.chart.dispose();r.themeEl=themeEl||r.themeEl;_slateInitChart(r);});}",
    "function _slateDisposeCharts(recs){(recs||[]).forEach(function(r){r.gone=true;",
    "if(r.ro)r.ro.disconnect();if(r.chart){r.chart.dispose();r.chart=null;}});}"
)

# A single exported page: mount everything in `_slateCharts` (written by the writer just before) once
# ECharts is on the page.
const _EXPORT_CHART_BOOT_JS =
    "function _slateRenderCharts(){_slateMountCharts(_slateCharts);}" *
    "if(window.echarts)_slateRenderCharts();else window.addEventListener('load',_slateRenderCharts);"

const _EXPORT_ASSET_JS_BODY = raw"""
window.Slate=window.Slate||{};window.__slateAssets=window.__slateAssets||{};
/* Where a page's cells live. An exported page is one document; a docs page embeds each cell in its
   own element, and the embed runtime replaces this with the roots of one notebook's cells. */
Slate.roots=Slate.roots||function(){return [document];};
function _slateTyped(d,b){var C=((window.__SLATE_DTYPES||{}).byTag||{})[d];
if(!C)throw new Error('Slate.asset: this page cannot decode dtype '+d);return new C(b);}
/* A packed asset is gzipped before base64 when that wins (see `_pack_export_asset`): base64 costs a
   flat 4/3, so compressing first is strictly better than shipping the raw buffer. Inflated with the
   platform's own DecompressionStream — no library rides along for it. That API is the one modern thing
   this page depends on (Chrome 80+, Safari 16.4+, Firefox 113+); if it is missing we say so plainly
   rather than hand back bytes that would silently decode as garbage. */
function _slateInflate(u){
if(typeof DecompressionStream==="undefined")
return Promise.reject(new Error("Slate.asset: this page stores data gzipped, and this browser has no DecompressionStream to inflate it"));
return new Response(new Blob([u]).stream().pipeThrough(new DecompressionStream("gzip"))).arrayBuffer();}
function _slateNdarray(a,buf){var data=_slateTyped(a.dtype,buf),rows=(a.shape&&a.shape[0])||data.length;
return {data:data,dtype:a.dtype,shape:a.shape||[data.length],order:a.order||"col",rows:rows,
col:function(k){return this.data.subarray(k*this.rows,(k+1)*this.rows);},at:function(i,j){return this.data[j*this.rows+i];}};}
Slate.asset=function(path){var a=window.__slateAssets[path];
if(!a)return Promise.reject(new Error("Slate.asset: unknown asset "+path));
var get;if(a.data!==undefined){var b=atob(a.data),n=b.length,u=new Uint8Array(n);for(var i=0;i<n;i++)u[i]=b.charCodeAt(i);
get=a.enc==="gzip"?_slateInflate(u):Promise.resolve(u.buffer);}
/* Status-checked for the same reason as core.js: a 404 body would otherwise decode as data. */
else{get=fetch(a.url).then(function(r){
if(!r.ok)throw new Error("Slate.asset: "+a.url+" — "+r.status+" "+r.statusText);
return r.arrayBuffer();});}
return get.then(function(buf){if(a.dtype)return _slateNdarray(a,buf);var m=a.mime||"";
if(m.indexOf("json")>=0)return JSON.parse(new TextDecoder().decode(buf));
if(m.indexOf("text/")===0)return new TextDecoder().decode(buf);return buf;});};
Slate.assetInfo=function(path){var a=window.__slateAssets[path];if(!a)return null;var m=a.mime||"";
var kind=a.dtype?"ndarray":m.indexOf("json")>=0?"json":m.indexOf("text/")===0?"text":"binary";
return {path:path,kind:kind,mime:a.mime,dtype:a.dtype||null,shape:a.shape||null,order:a.order||null};};
Slate.assetPaths=function(){return Object.keys(window.__slateAssets);};
/* `download_button(...)` — the static mirror of core.js's `Slate.download`. A frozen page must still
   hand the reader the FILE (that is the entire point of the control), so an inlined asset is turned
   back into a Blob here — inflating first when it was stored gzipped, or the saved file would be
   compressed bytes wearing a .csv name. */
Slate.download=function(path,filename){var a=window.__slateAssets[path];
if(!a){console.error("Slate.download: unknown asset "+path);return;}
var name=filename||a.name||String(path).split("/").pop();
var save=function(href,revoke){var el=document.createElement("a");el.href=href;el.download=name;
el.style.display="none";document.body.appendChild(el);el.click();el.remove();
if(revoke)setTimeout(function(){URL.revokeObjectURL(revoke);},30000);};
if(a.data===undefined){save(a.url,null);return;}
var b=atob(a.data),n=b.length,u=new Uint8Array(n);for(var i=0;i<n;i++)u[i]=b.charCodeAt(i);
var mk=function(buf){var h=URL.createObjectURL(new Blob([buf],{type:a.mime||"application/octet-stream"}));save(h,h);};
if(a.enc==="gzip")_slateInflate(u).then(mk).catch(function(e){console.error(e);});else mk(u);};
/* `composedPath`, not `target`: a click inside an embedded cell's shadow root reaches the document
   retargeted to the host element, which is not the link. */
document.addEventListener("click",function(e){
var path=e.composedPath?e.composedPath():[e.target],el=null;
for(var i=0;i<path.length&&!el;i++){var p=path[i];if(p&&p.getAttribute&&p.getAttribute("data-slate-download")!==null)el=p;}
if(!el)return;e.preventDefault();
Slate.download(el.getAttribute("data-slate-download"),el.getAttribute("download")||"");});
Slate.isLive=function(){return false;};
/* `@replay`: a control driving shipped data, with no kernel. The static mirror of core.js's
   `Slate.replay` — everything about a replayed control EXCEPT the one call that puts a slice on
   screen, which is the only renderer-specific part and is passed in. This is the copy that actually
   does the work: live, `isLive()` is true and the whole thing stays out of the kernel's way.
   Any renderer inlined into an export (SlatePlotly's widget, the chart runtime below) uses it. */
Slate.replay={
/* EVERY host for a bound name. One name marks several nodes — a live cell shows three for a slider,
   and a control surfaced beside N figures renders N times. Taking only the first left every copy but
   one inert: the reader drags a strip and nothing moves. */
hosts:function(name,roots){var out=[],nodes=[];
(roots||(Slate.roots?Slate.roots():[document])).forEach(function(r){Array.prototype.push.apply(nodes,r.querySelectorAll("[data-name]"));});
for(var i=0;i<nodes.length;i++){var h=nodes[i];
if(h.getAttribute("data-name")!==String(name))continue;
if(h.getAttribute("data-widget")){out.push(h);continue;}
if(h.matches&&h.matches("input,select")){out.push(h);continue;}
var inp=h.querySelector&&h.querySelector("input,select");if(inp)out.push(inp);}
return out;},
kind:function(h){return String(h.getAttribute("data-widget")||"").toLowerCase();},
_inputs:function(h){return (h.matches&&h.matches("input,select"))?[h]:h.querySelectorAll("input,select");},
truthy:function(v){return v===true||v==="true"||v===1||v==="1";},
/* A control's position as a KEY comparable against `bind_domain`'s wire values. Not every control is
   one input holding one scalar: a range slider is two thumbs binding a pair, a table select is a div
   whose state is an attribute, a multi-select is a set. */
read:function(h){var R=Slate.replay,k=R.kind(h);
if(k==="rangeslider"){var a=h.querySelector(".exp-rs-lo"),b=h.querySelector(".exp-rs-hi");
if(!a||!b)return null;var lo=Number(a.value),hi=Number(b.value);return lo<=hi?[lo,hi]:[hi,lo];}
if(k==="tableselect")return Number(h.getAttribute("data-selrow")||0);
if(k==="multiselect"||k==="multicheck"){var s=(h.matches&&h.matches("select"))?h:h.querySelector("select");
if(s)return Array.prototype.map.call(s.selectedOptions,function(o){return o.value;});
return Array.prototype.map.call(h.querySelectorAll('input[type=checkbox]:checked'),function(c){return c.value;});}
if(k==="checkbox"||k==="toggle"){var c=(h.matches&&h.matches("input"))?h:h.querySelector("input");
return c?!!c.checked:null;}
var inp=R._inputs(h)[0];return inp?inp.value:null;},
/* Put a key back on the copies of a control the reader did NOT touch. */
mirror:function(h,key){var R=Slate.replay,k=R.kind(h),want=Array.isArray(key)?key.map(String):null;
if(k==="rangeslider"){var a=h.querySelector(".exp-rs-lo"),b=h.querySelector(".exp-rs-hi");
if(a&&b&&Array.isArray(key)){a.value=key[0];b.value=key[1];}return;}
if(k==="tableselect"){h.setAttribute("data-selrow",String(key));
Array.prototype.forEach.call(h.querySelectorAll("tbody tr"),function(r,i){r.classList.toggle("sel",i+1===Number(key));});return;}
if(k==="checkbox"||k==="toggle"){var c=(h.matches&&h.matches("input"))?h:h.querySelector("input");
if(c)c.checked=R.truthy(key);return;}
if((k==="multiselect"||k==="multicheck")&&want){var s=(h.matches&&h.matches("select"))?h:h.querySelector("select");
var set=function(el){el.selected=want.indexOf(el.value)>=0;};
if(s){Array.prototype.forEach.call(s.options,set);return;}
Array.prototype.forEach.call(h.querySelectorAll('input[type=checkbox]'),function(c){c.checked=want.indexOf(c.value)>=0;});return;}
var inp=R._inputs(h)[0];if(inp)inp.value=key;},
/* Inputs fire input/change; a table select has no input at all, so its rows ARE the control. */
/* The number a slider prints beside itself. Only `wire` used to touch it, so a control driven by the
   page's own JS instead — the supported way to make an export interactive without a shipped sweep —
   showed a readout frozen at the export-time value while the control moved. Kept a method rather than
   inlined so `listen` can drive it for everyone, and so a caller can relabel with its own text. */
relabel:function(h,key){var ro=h.parentElement&&h.parentElement.querySelector(".exp-ctl-val");
if(ro)ro.textContent=Slate.replay.label(key);},
/* The default relabel fires BEFORE `run`, so a caller that writes its own readout (a unit, a name for
   the position) overwrites it and wins, rather than racing it. */
listen:function(h,run){var R=Slate.replay;
if(R.kind(h)==="tableselect"){var rows=h.querySelectorAll("tbody tr");
Array.prototype.forEach.call(rows,function(tr,i){tr.addEventListener("click",function(){
if(h.getAttribute("data-off")==="1")return;R.mirror(h,i+1);run();});});return;}
var fire=function(e){R.relabel(h,R.read(h));run(e);};
Array.prototype.forEach.call(R._inputs(h),function(i){i.addEventListener("input",fire);i.addEventListener("change",fire);});},
enable:function(h,on){var R=Slate.replay;h.setAttribute("data-off",on?"0":"1");
if(on)h.removeAttribute("title");
Array.prototype.forEach.call(R._inputs(h),function(i){i.disabled=!on;if(on)i.removeAttribute("title");});
if(on)R.relabel(h,R.read(h));},
label:function(key){return Array.isArray(key)?key.join(" – "):String(key);},
/* A range slider draws its interval as a filled span between the thumbs. The thumbs are native
   inputs and move themselves; the fill is ours, so without this it stays where the export left it
   and the control shows an interval it no longer has. */
paint:function(h){if(Slate.replay.kind(h)!=="rangeslider")return;
var a=h.querySelector(".exp-rs-lo"),b=h.querySelector(".exp-rs-hi"),fill=h.querySelector(".rsfill");
if(!a||!b||!fill)return;
var min=Number(a.min),max=Number(a.max),span=(max-min)||1;
var lo=Math.min(Number(a.value),Number(b.value)),hi=Math.max(Number(a.value),Number(b.value));
fill.style.left=((lo-min)/span*100)+"%";fill.style.right=(100-(hi-min)/span*100)+"%";},
/* Equality across the shapes a key can take. Matched NUMERICALLY where both sides are numbers — a DOM
   control reports "8" as a string and Julia may have written 8.0 — and elementwise for the composite
   keys (a pair, a subset), whose order Julia and the DOM agree on. */
same:function(a,b){var R=Slate.replay;
if(Array.isArray(a)||Array.isArray(b)){
if(!Array.isArray(a)||!Array.isArray(b)||a.length!==b.length)return false;
for(var i=0;i<a.length;i++)if(!R.same(a[i],b[i]))return false;return true;}
if(typeof a==="boolean"||typeof b==="boolean")return R.truthy(a)===R.truthy(b);
var x=Number(a),y=Number(b);
if(!isNaN(x)&&!isNaN(y)&&a!==""&&b!==""&&a!==null&&b!==null)return x===y;
return String(a)===String(b);},
index:function(domain,key){var R=Slate.replay;
for(var i=0;i<domain.length;i++)if(R.same(domain[i],key))return i;
/* Nearest match, NUMERIC SCALAR domains only. A strided export ships every n-th slider position while
   the rendered slider keeps its original step, so most of the track had no exact column and the
   control was dead between the ones that shipped. Categorical and composite have no "nearest". */
var n=Number(key);
if(Array.isArray(key)||isNaN(n)||key===""||key===null)return -1;
var best=-1,bd=Infinity;
for(var j=0;j<domain.length;j++){var d=Number(domain[j]);if(isNaN(d))return -1;
var gap=Math.abs(d-n);if(gap<bd){bd=gap;best=j;}}
return best;},
/* Slices stack along the LAST dimension and the buffer is column-major, so one control value is a
   contiguous run — a view, never a gather. A 2-D slice becomes rows: (r,c) sits at c*rows+r, so this
   transposes on the way out rather than shipping a second, row-major copy. */
slice:function(packed,sweep,i){var shp=(sweep.slice&&sweep.slice.length)?sweep.slice:[packed.data.length];
var n=shp.reduce(function(a,b){return a*b;},1);var flat=packed.data.subarray(i*n,(i+1)*n);
if(shp.length<=1)return Array.from(flat);
if(shp.length===2){var rows=shp[0],cols=shp[1],out=new Array(rows);
for(var y=0;y<rows;y++){var row=new Array(cols);
for(var x=0;x<cols;x++)row[x]=flat[x*rows+y];out[y]=row;}
return out;}
return Array.from(flat);},
/* Two domains naming the same positions in the same order. */
sameDomain:function(a,b){var R=Slate.replay;if(a.length!==b.length)return false;
for(var i=0;i<a.length;i++)if(!R.same(a[i],b[i]))return false;return true;},
/* `marks` are ONE figure's, each carrying at least {id, control}; `apply(slice, mark)` is the renderer's
   one step. A figure's marks on one control move together or not at all: they are wired as a group,
   only when every one has a sweep over the same domain and all their data has loaded, and each move
   applies one index to all of them. A group that cannot be wired leaves the figure as exported for that
   control, and says why in the console. `scope` narrows it to one notebook on a page that embeds
   several: `{roots, replays, live}`, defaulting to the page. */
wire:function(marks,apply,scope){if(Slate.isLive())return;
var R=Slate.replay,table=(scope&&scope.replays)||window.__slateReplays||{},roots=scope&&scope.roots,groups=new Map();
(marks||[]).forEach(function(m){if(!groups.has(m.control))groups.set(m.control,[]);groups.get(m.control).push(m);});
groups.forEach(function(ms,control){
var hosts=R.hosts(control,roots);if(!hosts.length)return;
/* A mark names a SWEEP, not an asset: what shipped, and at what resolution, is the export's decision,
   published in this table. */
var sweeps=ms.map(function(m){return table[m.id];});
var ids=ms.map(function(m){return m.id;});
var missing=ids.filter(function(_,j){return !sweeps[j];});
if(missing.length){console.warn("@replay: `"+control+"` does not move this figure: no data shipped for "+missing.join(", "));return;}
var domain=sweeps[0].domain||[];
if(!sweeps.every(function(s){return R.sameDomain(s.domain||[],domain);})){
console.warn("@replay: `"+control+"` does not move this figure: its marks were exported at different positions ("+ids.join(", ")+")");return;}
/* A sweep whose payload rode INLINE rather than in a binary asset is ready at once. Prose is the case:
   a position is a few short strings, and a fetch + decode + narrowing step exists to move megabytes. */
Promise.all(sweeps.map(function(s){return Array.isArray(s.values)?s.values:Slate.asset(s.asset);}))
.then(function(data){
/* `scope.live()` false ⇒ a docs page has since rewired this notebook over a new set of cells; the
   listeners from before stay attached but do nothing. */
var run=function(src){if(scope&&scope.live&&!scope.live())return;var key=R.read(src);var i=R.index(domain,key);if(i<0)return;
/* A control surfaced beside several figures renders once per cell. Push the mover's state onto its
   copies, or the reader drags one strip and the others sit there stating something false. */
hosts.forEach(function(h){if(h!==src)R.mirror(h,key);R.paint(h);R.relabel(h,key);});
ms.forEach(function(m,j){var s=sweeps[j];apply(Array.isArray(s.values)?s.values[i]:R.slice(data[j],s,i),m,i);});};
hosts.forEach(function(h){R.listen(h,function(){run(h);});});
/* Every exported control renders DISABLED, because one that moves without changing anything reads as
   a broken page. Enabling here, and only here, means a control is live exactly when the data for every
   mark it drives has arrived. */
hosts.forEach(function(h){R.enable(h,true);});
/* Apply the export-time position ONCE. A figure is already drawn at it, so this repaints the same
   numbers, but a replayed TABLE is written with the UNION of every position (that is what the order and
   the mask index into), so until this ran the reader saw every row and every column any position can
   show. */
run(hosts[0]);})
.catch(function(e){console.warn("@replay: `"+control+"` does not move this figure: its data did not load ("+ids.join(", ")+")",e);});});}
};
Slate.assetUrl=function(path){var a=window.__slateAssets[path];if(!a)return path;
if(a.data!==undefined)return "data:"+(a.mime||"application/octet-stream")+";base64,"+a.data;return a.url||path;};

/* `document.currentScript` is null for a script inside a shadow root, so the docs embed names the
   script it is running in `Slate._currentScript` while it runs it. */
Slate.runFragment=function(scriptEl,fn){scriptEl=scriptEl||Slate._currentScript;var root=scriptEl&&scriptEl.parentElement;
var echo=function(){var g=root&&root.querySelector(".weblog");if(root&&!g){g=document.createElement("pre");g.className="weblog";root.appendChild(g);}
var line=Array.prototype.map.call(arguments,function(a){return typeof a==="string"?a:(function(){try{return JSON.stringify(a);}catch(_){return String(a);}})();}).join(" ");
if(g)g.textContent+=line+"\n";try{console.log.apply(console,arguments);}catch(_){}};
Promise.resolve().then(function(){return fn(root,echo);}).catch(function(e){console.error(e);
try{var b=document.createElement("pre");b.className="web-err";b.textContent=String((e&&e.stack)||e);(root||document.body).appendChild(b);}catch(_){}});};
"""

# The export's client runtime, preceded by the generated dtype table that its `_slateTyped` reads.
# A frozen page has no server to fetch `/assets/js/dtypes.js` from, so the rows are inlined — from
# the same `SlateExtensionsBase.DTYPES` the live page is served.
_export_asset_js() = string(SlateExtensionsBase.dtype_js(), "\n", _EXPORT_ASSET_JS_BODY)

# The registration globals a classic widget script expects, and the step that mounts registered
# component kinds onto their descriptors (see `_frontend_export_head`). `__slateMountComponents(root)`
# walks one root, or every root the page has (`Slate.roots()`) when called bare — the docs embed calls
# it per cell.
const _EXPORT_COMPONENT_MOUNT_JS = raw"""window.slateWidgets=window.slateWidgets||{};
window.__slateMountComponents=function(root){
  /* `root` is absent, a root, or — as a DOMContentLoaded listener — an Event. */
  var roots=(root&&root.querySelectorAll)?[root]:(window.Slate&&Slate.roots?Slate.roots():[document]);
  roots.forEach(function(r){r.querySelectorAll('script.slatecomponent-desc').forEach(function(s){
    if(s._slateMounted)return;
    var d;try{d=JSON.parse(s.textContent||'{}');}catch(e){return;}
    var impl=window.slateWidgets[d&&d.component];
    if(!impl||!impl.wire)return;                       /* kind not registered yet — retried on register */
    var el=s.parentElement&&s.parentElement.querySelector('.slatecomponent');
    if(!el)return;
    s._slateMounted=true;
    try{impl.wire(el,{params:(d.props||{}),value:null});}catch(e){console.error('slate: component mount failed',e);}
  });});
};
window.slateRegisterWidget=window.slateRegisterWidget||function(k,i){window.slateWidgets[k]=i||{};try{window.__slateMountComponents();}catch(_){}};
window.slateRegisterEditorExtension=window.slateRegisterEditorExtension||function(){};
if(document.readyState==='loading')document.addEventListener('DOMContentLoaded',window.__slateMountComponents);
else window.__slateMountComponents();"""

# Package-declared front-end scripts (SlateExtensionsBase manifest) as a body-top `<script>` block for a
# static export, or "" when none. CLASSIC scripts are prefixed with tolerant no-op stubs for the
# registration globals so a frozen export doesn't throw on an undefined `slateRegisterWidget`. ESM
# (component) widgets are emitted as `<script type="module">`; they resolve the widget SDK + Preact/htm
# via the export's import map (see `_export_importmap_for`). A pure single-file standalone that can't
# resolve those simply doesn't mount the widget — it never breaks the rest of the page.
function _frontend_export_head(nb, inline::Bool = false, compress::Bool = false)
    fe = _frontend_scripts(nb)
    isempty(fe) && return ""
    # Repoint the live `/ext-assets/<pkg>/…` route (served by the hub) — a frozen export has no server, so a
    # package-vendored asset a script `fetch`es / `<script src=>`s / dynamic-`import()`s must resolve some
    # other way. STANDALONE (`inline`) inlines the bytes as a `data:` url so the single file carries them;
    # a published SITE points at the page-local `./ext-assets/<pkg>/…` sibling written by
    # `_package_asset_files`. In the sibling form the `./` is load-bearing: an ES `import()` specifier
    # without a leading `/`, `./`, or scheme is a BARE specifier and throws unless an import map defines it
    # — a page-relative `ext-assets/…` would break the very multi-file modules this route exists to serve.
    # `./` is a valid relative specifier for `import()` and equivalent to the bare form for
    # `fetch`/`<script src>`, so it's correct for every consumer.
    rw(js) = inline ? _inline_ext_asset_urls(nb, js; compress = compress) :
                      replace(js, "/ext-assets/" => "./ext-assets/")
    # Break any literal `</script` in the JS so it can't terminate the tag early (the live path uses
    # textContent/Blob and is immune); the sequence is inert JS once the parser is past the string boundary.
    safe(js) = replace(rw(js), r"</script"i => "<\\/script")
    parts = String[]
    # The registration globals a classic widget script expects, PLUS the mount step. Registering a
    # kind only records an implementation; something has to walk the page's component descriptors and
    # actually call `wire`. Live that is `wireOutputComponent` in view.js, which a frozen page does not
    # ship — so without this a `slate_render` component registers correctly and then renders nothing at
    # all, silently, for every extension. Mounting runs on BOTH edges (a kind registering, and the
    # document finishing parse) because either can happen first: this block sits at body top, so the
    # descriptors below it do not exist yet, while a late-registering kind arrives after they do.
    #
    # Emitted for EVERY front-end, not only when a classic script is present. An ESM-only extension
    # needs it more, not less: the SDK's `registerComponent` calls `window.slateRegisterWidget`, which
    # is defined right here — so gating this on a classic script left a component-only package throwing
    # `slateRegisterWidget is not a function` on load and, had it survived that, with nothing to mount
    # it. That is precisely the silent-blank-output this block exists to prevent.
    push!(parts, string("<script>", _EXPORT_COMPONENT_MOUNT_JS, "</script>"))
    for e in fe
        if !isempty(e.kind)
            # Component module: import its default export (inlined as a data: module) + register under the
            # kind. The whole namespace goes too, so a module's optional `exportFigure` survives the freeze.
            mod = "data:text/javascript;charset=utf-8;base64," * Base64.base64encode(rw(e.js))
            push!(parts, string("<script type=\"module\" data-slate-fe=\"", _esc(e.id), "\">",
                "import C, * as M from ", JSON.json(mod), ";import { registerComponent } from \"@slate/widget\";",
                "registerComponent(", JSON.json(e.kind), ", C, M);</script>"))
        else
            ty = e.esm ? " type=\"module\"" : ""
            push!(parts, string("<script", ty, " data-slate-fe=\"", _esc(e.id), "\">", safe(e.js), "</script>"))
        end
    end
    return join(parts)
end

# True if the notebook has any ESM (component) front-end widget — so the export head must carry the
# Preact/htm/signals + widget-SDK import map even without a web cell.
_has_esm_frontend(nb) = any(e -> e.esm, _frontend_scripts(nb))

# Light-family Slate palettes — page chrome + code-highlight theme flip on these; all others are dark.
# A palette is light when its page background is (`SLATE_PALETTES`, slate_look.jl), so a new palette needs no entry here.
function _export_is_light(name::AbstractString)
    p = get(ReportEngine.SLATE_PALETTES, String(name), nothing)
    return p !== nothing && _hex_is_light(p.bg)
end
# Resolve an export `theme` arg to a Slate palette NAME: back-compat "dark"/"light" → the canonical
# midnight/daylight, and any real palette name (charttheme: "nord", "daylight", …) passes through.
function _resolve_export_theme(theme::AbstractString)
    s = lowercase(strip(String(theme)))
    s == "dark" && return "midnight"
    (isempty(s) || s == "light") && return "daylight"
    haskey(ReportEngine.SLATE_PALETTES, s) ? s : "midnight"
end
# The full Slate palette (ReportEngine.SLATE_PALETTES) as export `:root` CSS vars, so an exported
# page's chrome, code, tables AND client-rendered ECharts all use the SAME brand palette the notebook
# and PDF do — not a separate dark/light approximation. `name` is a Slate palette; unknown → midnight.
function _export_palette_root(name::AbstractString)
    p = get(ReportEngine.SLATE_PALETTES, String(name), ReportEngine.SLATE_PALETTES["midnight"])
    titlefg = _export_is_light(name) ? p.text : "#ffffff"
    return string("--bg:", p.bg, ";--bg2:", p.bg2, ";--bg3:", p.bg3, ";--border:", p.border,
                  ";--text:", p.text, ";--dim:", p.dim, ";--accent:", p.accent, ";--green:", p.green,
                  ";--red:", p.red, ";--gold:", p.gold, ";--orange:", p.orange, ";--purple:", p.purple,
                  ";--teal:", p.teal, ";--titlefg:", titlefg, ";")
end

# The export's colours as CSS custom properties: the Slate palette plus the code-highlight colours of its
# family. Everything in the export sheets reads colour through these, so a page (or an embedded cell)
# changes theme by swapping one declaration block.
_export_theme_vars(name::AbstractString) =
    string(_export_palette_root(name), _export_hl_vars(_export_is_light(name) ? "light" : "dark"))

function _export_css(theme::AbstractString = "dark", code::AbstractString = "normal", width::Integer = 900;
                     toc::Bool = false)
    name = _resolve_export_theme(theme)                       # a Slate palette name (charttheme or dark/light)
    # Content column width from the export/publish slider: a px cap (already responsive DOWN — max-width
    # shrinks on a narrow screen), or `≤ 0` = full-width (100%, the slider's far "Full" stop).
    mw = Int(width) <= 0 ? "100%" : string(clamp(Int(width), 480, 2400), "px")
    return string(":root{", _export_theme_vars(name), "}\n", _export_page_css(mw), _export_component_css(code),
                  toc ? _export_toc_css(mw) : "")
end

# The page around the cells: body, article column, title block, footer, "run this live" modal. A docs
# embed has none of these — the docs site is the page.
_export_page_css(mw::AbstractString) = """
*{box-sizing:border-box;} body{background:var(--bg);color:var(--text);margin:0;
  font-family:'Segoe UI',system-ui,sans-serif;line-height:1.6;}
.export{max-width:$(mw);margin:0 auto;padding:36px 24px 80px;}
.exp-title{color:var(--titlefg);font-size:1.9rem;margin:0 0 2px;}
.exp-titleblock{text-align:center;padding:8px 0 4px;}
.exp-subtitle{color:var(--text);font-size:1.2rem;margin-top:4px;}
.exp-byline{color:var(--dim);font-size:.86rem;margin-top:8px;}
.exp-abstract{max-width:680px;margin:16px auto 0;text-align:left;font-size:.92rem;font-style:italic;
  color:var(--text);border-top:1px solid var(--border);border-bottom:1px solid var(--border);padding:12px 0;}
.exp-abslabel{display:block;font-style:normal;font-size:.7rem;text-transform:uppercase;letter-spacing:.09em;
  font-weight:700;color:var(--accent);margin-bottom:5px;text-align:left;}
/* Sub-page back-nav (inside the article column) + page footer credit (full-width, aligned to content). */
.exp-topnav{margin:-8px 0 10px;font-size:.85rem;text-align:left;}
.exp-topnav a,.exp-ft a{color:var(--dim);text-decoration:none;border-bottom:1px solid transparent;transition:color .12s,border-color .12s;}
.exp-topnav a:hover,.exp-ft a:hover{color:var(--accent);border-bottom-color:color-mix(in srgb,var(--accent) 45%,transparent);}
.exp-ft{max-width:$(mw);margin:44px auto 0;padding:18px 24px 44px;border-top:1px solid var(--border);
  display:flex;align-items:center;gap:16px;flex-wrap:wrap;font-size:.8rem;color:var(--dim);}
.exp-ft-credit{margin-left:auto;}
:target{scroll-margin-top:12px;}
.exp-run{text-align:center;margin:10px 0 4px;}
#exp-run-btn{background:var(--accent);color:#fff;border:none;border-radius:6px;padding:8px 16px;
  font-size:.92rem;cursor:pointer;font-family:inherit;}
#exp-run-btn:hover{filter:brightness(1.1);}
#exp-run-bg{display:none;position:fixed;inset:0;background:#000a;align-items:center;justify-content:center;z-index:50;}
.exp-run-modal{background:var(--bg2);border:1px solid var(--border);border-radius:12px;max-width:640px;
  width:92%;padding:22px 26px;color:var(--text);}
.exp-run-modal h2{margin:0 0 8px;font-size:1.2rem;color:var(--titlefg);}
.exp-run-modal a{color:var(--accent);}
.exp-run-cmd{background:var(--bg3);border:1px solid var(--border);border-radius:6px;padding:10px 12px;overflow-x:auto;}
.exp-run-cmd code{font-family:'Cascadia Code','Fira Code',monospace;font-size:.8rem;white-space:pre-wrap;word-break:break-all;color:var(--text);}
.exp-run-row{display:flex;gap:8px;justify-content:flex-end;margin-top:14px;}
.exp-run-row button{background:var(--bg3);color:var(--text);border:1px solid var(--border);border-radius:6px;padding:6px 14px;cursor:pointer;font-family:inherit;}
"""

# Everything that draws a cell: prose, code, outputs, tables, controls. Shared by the exported page and
# the docs embed (`_export_embed_css`), which scopes it inside each embedded cell's shadow root.
_export_component_css(code::AbstractString = "normal") = """
.exp-md{margin:14px 0;} .exp-md h1{font-size:1.6rem;border-bottom:1px solid var(--border);padding-bottom:.2em;}
.exp-figcap{margin:2px 24px 16px;font-size:.85rem;color:var(--dim);line-height:1.5;}
.exp-figcap b{color:var(--text);}.exp-figcap p{display:inline;margin:0;}
.exp-chart{margin:14px 0;}
.exp-refs{margin-top:28px;border-top:1px solid var(--border);padding-top:8px;font-size:.9rem;}
.exp-refs h2{font-size:1.1rem;}
.exp-reflist{margin:6px 0 0;padding-left:1.6em;}.exp-reflist li{margin:3px 0;}
.exp-reflist li:target{background:color-mix(in srgb,var(--accent) 16%,transparent);border-radius:4px;}
/* Regular markdown links — accent-toned with a soft underline (parity with the live notebook's `.md a`),
   not the browser default dark blue. Emitted BEFORE `a.cite`/`a.figref` so those keep their own style. */
.exp-md a{color:var(--accent);text-decoration:none;border-bottom:1px solid color-mix(in srgb,var(--accent) 38%,transparent);transition:color .12s,border-color .12s;}
.exp-md a:hover{color:color-mix(in srgb,var(--accent) 78%,var(--text));border-bottom-color:var(--accent);}
a.cite{color:var(--accent);text-decoration:none;}a.cite:hover{text-decoration:underline;}
.exp-md table,.exp-table{border-collapse:collapse;margin:8px 0;font-size:.84rem;}
.exp-md td,.exp-md th,.exp-table td,.exp-table th{border:1px solid var(--border);padding:4px 10px;text-align:left;}
.exp-table th{background:var(--bg3);color:var(--dim);} .exp-table td.num{font-variant-numeric:tabular-nums;}
/* per-column alignment (from ColumnDef.align) — after the base rule so an override wins */
.exp-table td.align-right,.exp-table th.align-right{text-align:right;}
.exp-table td.align-center,.exp-table th.align-center{text-align:center;}
.exp-table tbody tr:nth-child(even){background:rgba(127,127,127,.06);}
/* interactive enhancer (hydrated client-side): sortable headers, filter, paging, CSV */
/* Centred, and scrollable when the table is wider than the column. `max-width` alone clamps the BOX
   without giving the overflow anywhere to go, so a wide table just spilled past the page edge with no
   way to reach the far columns. The live table has carried the other half of this rule all along
   (`.slatetable .st-scroll`, notebook.css) — the export sheet is separate and only had the clamp. */
.exp-tblwrap{width:fit-content;max-width:100%;margin:10px auto;overflow-x:auto;}
.exp-table th{cursor:pointer;user-select:none;} .exp-table th::after{content:attr(data-arr);color:var(--accent);}
.exp-tbltitle{font-weight:600;font-size:1.02rem;text-align:center;margin:0 0 8px;color:var(--strong);letter-spacing:.01em;line-height:1.35;}
.exp-tbl-bar{display:flex;align-items:center;gap:10px;margin-bottom:4px;}
.exp-tbl-filter{background:var(--bg3);color:var(--text);border:1px solid var(--border);border-radius:6px;padding:3px 8px;font-size:.78rem;min-width:150px;}
.exp-tbl-filter:focus{outline:none;border-color:var(--accent);}
.exp-tbl-info{color:var(--dim);font-size:.74rem;}
.exp-tbl-csv,.exp-tbl-pg button{background:var(--bg3);color:var(--text);border:1px solid var(--border);border-radius:6px;padding:2px 9px;font-size:.74rem;cursor:pointer;font-family:inherit;}
.exp-tbl-csv{margin-left:auto;} .exp-tbl-csv:hover,.exp-tbl-pg button:hover{border-color:var(--accent);}
.exp-tbl-pg{display:flex;align-items:center;gap:8px;margin-top:4px;} .exp-tbl-pg span{color:var(--dim);font-size:.74rem;}
.exp-tbl-page{cursor:pointer;} .exp-tbl-page:hover{color:var(--accent);}
.exp-tbl-goto{width:3.6em;background:var(--bg3);color:var(--text);border:1px solid var(--accent);border-radius:5px;padding:1px 5px;font-size:.74rem;font-family:inherit;}
.exp-tblnote{color:var(--dim);font-size:.74rem;margin-top:3px;font-style:italic;}
.exp-md code{background:var(--bg3);padding:1px 5px;border-radius:4px;}
/* The elements of the block kinds (block_kinds.jl) make no box here: a block looks the same with and
   without its element. */
slate-key-message,slate-caption,slate-admonition,slate-figure,slate-table{display:contents;}
/* A `---` in prose — themed, or the browser's `1px inset grey` shows through (mirrors `.md hr`). */
.exp-md hr{border:none;border-top:1px solid var(--border);margin:1.4em 0;}
/* Admonitions (`!!! category "Title"`). The live page styles these in notebook.css; the export has its
   own sheet, so the rules are mirrored here or an exported page carries correct markup with nothing to
   draw it — the callouts flatten into ordinary prose. Same shape as the live rules: a `--adm` accent the
   box derives its tint, rule and title bar from, so an unrecognised category still looks deliberate.
   The title leans on the palette's high-emphasis text (`--titlefg` here, `--strong` live) with only a
   hint of accent, which is what keeps it legible on the light themes. */
.exp-md .admonition{--adm:var(--dim);margin:1em 0;border-radius:7px;overflow:hidden;
  border:1px solid color-mix(in srgb,var(--adm) 40%,var(--border));border-left:4px solid var(--adm);
  background:color-mix(in srgb,var(--adm) 7%,var(--bg2));}
.exp-md .admonition>.admonition-title{margin:0;padding:6px 14px;font-weight:600;letter-spacing:.01em;
  color:color-mix(in srgb,var(--adm) 25%,var(--titlefg));
  background:color-mix(in srgb,var(--adm) 15%,var(--bg3));
  border-bottom:1px solid color-mix(in srgb,var(--adm) 28%,var(--border));}
.exp-md .admonition>:not(.admonition-title){margin-left:14px;margin-right:14px;}
.exp-md .admonition>.admonition-title+*{margin-top:10px;}
.exp-md .admonition>:last-child{margin-bottom:10px;}
.exp-md .admonition code{background:color-mix(in srgb,var(--adm) 10%,var(--bg3));}
.exp-md a.footnote{font-size:.75em;vertical-align:super;line-height:0;text-decoration:none;}
.exp-md div.footnote{display:flex;gap:.6em;font-size:.88em;color:var(--dim);margin:.3em 0;}
.exp-md :not(div.footnote)+div.footnote{border-top:1px solid var(--border);padding-top:.6em;margin-top:1em;}
.exp-md div.footnote>*{margin:0;}
.exp-md div.footnote>.footnote-title{font-weight:600;}
.exp-md li:has(>input[type=checkbox]:first-child){list-style:none;margin-left:-1.3em;}
.exp-md li>input[type=checkbox]:first-child{margin:0 .4em 0 0;vertical-align:middle;}
.exp-md .admonition.note,.exp-md .admonition.info{--adm:var(--accent);}
.exp-md .admonition.tip,.exp-md .admonition.hint,
.exp-md .admonition.answer,.exp-md .admonition.solution{--adm:var(--green);}
.exp-md .admonition.warning,.exp-md .admonition.caution{--adm:var(--gold);}
.exp-md .admonition.danger,.exp-md .admonition.error,.exp-md .admonition.compat{--adm:var(--red);}
/* A NamedTuple value rendered as a RECORD (record_display.jl). Mirrored from notebook.css for the
   same reason as the admonitions above: the export sheet is separate, so without these an exported
   page carries correct record markup with nothing to draw it — the field cards collapse into a run
   of bare text. `--val` and `--ovl` are live-sheet colours the export palette does not define, so
   each use carries a fallback rather than the palettes growing two entries for one component.
   The matrix thumbnails' click-to-expand is live-only (it needs the notebook's JS), so the overlay
   rules are not mirrored — a thumbnail exports as the static image it already is. */
.exp-out .slate-record{margin:4px 0;}
.exp-out .srec-grid{display:flex;flex-wrap:wrap;gap:6px;align-items:stretch;}
.exp-out .srec-f{display:flex;flex-direction:column;justify-content:flex-start;gap:0;min-width:0;
  max-width:100%;padding:0;border-radius:7px;background:var(--bg2);border:1px solid var(--border);overflow:hidden;}
.exp-out .srec-k{display:block;font-size:.66rem;color:var(--dim);letter-spacing:.03em;white-space:nowrap;
  padding:3px 10px;background:var(--bg);border-bottom:1px solid var(--border);}
.exp-out .srec-f>:not(.srec-k){margin:5px 10px 6px;}
.exp-out .srec-v{font-family:'Cascadia Code','Fira Code',monospace;font-size:.88rem;
  color:var(--val,var(--text));white-space:nowrap;font-variant-numeric:tabular-nums;}
.exp-out .srec-err{font-size:.74rem;color:var(--dim);}
.exp-out .srec-u{margin-left:5px;font-size:.76rem;color:var(--dim);}
.exp-out .srec-bool.yes{color:var(--green);} .exp-out .srec-bool.no{color:var(--red);}
.exp-out .srec-str,.exp-out .srec-text{color:var(--text);white-space:normal;overflow-wrap:anywhere;font-size:.82rem;}
/* A nested tuple groups by a rule down the left rather than a box, so it cannot be mistaken for a cell. */
.exp-out .srec-nest{flex-basis:100%;padding:2px 0 3px 10px;border-radius:0;background:transparent;
  border:none;border-left:2px solid var(--accent);}
.exp-out .srec-nest>.srec-k{display:block;font-size:.66rem;color:var(--accent);font-weight:600;padding:0;
  margin-bottom:4px;letter-spacing:.06em;text-transform:uppercase;opacity:.75;background:transparent;border-bottom:none;}
.exp-out .srec-nest>:not(.srec-k){margin:0;}
.exp-out .srec-nest .srec-nest{border-left-color:var(--dim);}
.exp-out .srec-nest .srec-nest>.srec-k{color:var(--dim);}
.exp-out .srec-rich>*{margin:0;}
.exp-out .srec-more{align-self:center;color:var(--dim);font-size:.74rem;}
.exp-out .srec-mat{display:flex;flex-direction:column;align-items:center;gap:3px;}
.exp-out .srec-mat-svg{display:block;border-radius:2px;border:1px solid var(--border);}
.exp-out .srec-mat-cap{font-family:'Cascadia Code','Fira Code',monospace;font-size:.68rem;color:var(--dim);white-space:nowrap;}
/* Record vs plain text. The preference is a class on the body, which is why it survives into a
   static export at all — no re-render and no round trip, so the toggle keeps working with no kernel. */
.exp-out .srec-plain{display:none;margin:0;font-family:'Cascadia Code','Fira Code',monospace;
  font-size:.84rem;color:var(--val,var(--text));white-space:pre-wrap;overflow-wrap:anywhere;}
body.record-plain .exp-out .slate-record>.srec-grid{display:none;}
body.record-plain .exp-out .srec-plain{display:block;}
/* An image (or dropped clip) alone in its paragraph is a figure — centred. One inside a run of prose
   stays inline. A `{width=…}`/`{align=…}` block writes an inline style, which outranks this. */
.exp-md p>img:only-child,.exp-md p>video:only-child,.exp-md p>audio:only-child,
.exp-figcap p>img:only-child{display:block;margin-inline:auto;max-width:100%;height:auto;}
.exp-code{margin:14px 0;border:1px solid var(--border);border-radius:8px;background:var(--bg2);overflow:hidden;}
/* Side-by-side cells (a `column=N` tag): equal-width flex columns, stacking on a narrow screen. */
.exp-row{display:flex;gap:16px;align-items:flex-start;}
.exp-row>section{flex:1 1 0;min-width:0;}
@media(max-width:640px){.exp-row{flex-direction:column;}}
.exp-src{margin:0;padding:10px 14px;background:var(--bg3);border-bottom:1px solid var(--border);overflow-x:auto;}
.exp-src code{font-family:'Cascadia Code','Fira Code',monospace;font-size:$(_export_code_size(code));color:var(--text);white-space:pre;}
$(_EXPORT_HL_CSS)
.exp-out{font-size:.86rem;} .exp-out .out,.exp-out .val,.exp-out .err{padding:8px 14px;}
.exp-out .out{color:var(--dim);} .exp-out .val{color:var(--green);} .exp-out .err{color:var(--red);}
/* ANSI colour in captured output — the same class names `_ansi_html` emits for the live page. This
   sheet is separate from notebook.css, so without these an exported page would show base-16 colour
   as plain text while 256/truecolour (inline styles) still came through: colour that half works.
   The eight base colours map onto the export palette so they follow the chosen theme. */
.ansi-fg-0,.ansi-fg-8{color:var(--dim);}      .ansi-bg-0,.ansi-bg-8{background:var(--dim);}
.ansi-fg-1,.ansi-fg-9{color:var(--red);}      .ansi-bg-1,.ansi-bg-9{background:var(--red);}
.ansi-fg-2,.ansi-fg-10{color:var(--green);}   .ansi-bg-2,.ansi-bg-10{background:var(--green);}
.ansi-fg-3,.ansi-fg-11{color:var(--gold);}    .ansi-bg-3,.ansi-bg-11{background:var(--gold);}
.ansi-fg-4,.ansi-fg-12{color:var(--accent);}  .ansi-bg-4,.ansi-bg-12{background:var(--accent);}
.ansi-fg-5{color:#c678dd;} .ansi-fg-13{color:#d19aeb;}
.ansi-bg-5{background:#c678dd;} .ansi-bg-13{background:#d19aeb;}
.ansi-fg-6{color:#56b6c2;} .ansi-fg-14{color:#7fd4de;}
.ansi-bg-6{background:#56b6c2;} .ansi-bg-14{background:#7fd4de;}
.ansi-fg-7,.ansi-fg-15{color:var(--text);}    .ansi-bg-7,.ansi-bg-15{background:var(--text);}
.ansi-bold{font-weight:600;} .ansi-dim{opacity:.72;} .ansi-italic{font-style:italic;}
.ansi-underline{text-decoration:underline;} .ansi-strike{text-decoration:line-through;}
.ansi-reverse{filter:invert(1);}
.exp-out pre{margin:0;white-space:pre-wrap;} .exp-out .dispwrap,.disp.img{padding:10px 14px;}
.disp.img img{max-width:100%;height:auto;border-radius:4px;display:block;}
.disp.latex{padding:6px 14px;overflow-x:auto;} .katex{font-size:1.1em;}
/* `@bind` controls in a frozen page. Disabled until the client finds shipped data it can drive them
   with, so the dimmed state is the DEFAULT and an enabled control is the exception — a reader can tell
   at a glance which knobs still do something. */
.exp-ctls{display:flex;flex-wrap:wrap;gap:18px;align-items:center;padding:8px 14px;font-size:.86rem;}
.exp-ctl{display:flex;align-items:center;gap:9px;color:var(--dim);}
.exp-ctl-lbl{white-space:nowrap;}
/* A plain slider draws its own track and thumb instead of trusting `accent-color`, which Safari
   ignores on a range input: the control then renders as native chrome — a light grey track and a
   white thumb — which on a dark page is the one element that visibly is not part of the document.
   The range slider further down already draws its own, so without this the two sliders on the same
   page do not even match each other. `.rsin` is excluded, being that pair. */
.exp-ctl input[type=range]:not(.rsin){-webkit-appearance:none;appearance:none;width:210px;height:16px;
  background:none;cursor:pointer;}
.exp-ctl input[type=range]:not(.rsin)::-webkit-slider-runnable-track{height:4px;border-radius:2px;
  background:var(--bg3);border:1px solid var(--border);}
.exp-ctl input[type=range]:not(.rsin)::-moz-range-track{height:4px;border-radius:2px;
  background:var(--bg3);border:1px solid var(--border);}
.exp-ctl input[type=range]:not(.rsin)::-webkit-slider-thumb{-webkit-appearance:none;margin-top:-6px;
  width:14px;height:14px;border-radius:50%;background:var(--text);border:2px solid var(--accent);
  box-shadow:0 1px 3px rgba(0,0,0,.5);}
.exp-ctl input[type=range]:not(.rsin)::-moz-range-thumb{width:14px;height:14px;border-radius:50%;
  background:var(--text);border:2px solid var(--accent);box-shadow:0 1px 3px rgba(0,0,0,.5);}
.exp-ctl input[type=range]:not(.rsin):focus{outline:none;}
.exp-ctl input:disabled,.exp-ctl select:disabled{opacity:.45;cursor:not-allowed;}
/* multicheck — a row of boxes, matching the live control rather than a modifier-click listbox */
.exp-checkgroup{display:inline-flex;flex-wrap:wrap;align-items:center;gap:4px 12px;}
.exp-checkgroup label{display:inline-flex;align-items:center;gap:5px;cursor:pointer;}
.exp-checkgroup label:has(input:disabled){opacity:.45;cursor:not-allowed;}
.exp-ctl-val{color:var(--text);font-variant-numeric:tabular-nums;min-width:2.5em;}
.exp-ctl-frozen{color:var(--text);font-variant-numeric:tabular-nums;}
/* A `<select>` with no rules is browser chrome — white box, black text — which on a dark page is
   the one element that visibly is not part of the document. Themed to match the live control. */
.exp-ctl select{-webkit-appearance:none;appearance:none;
  background:var(--bg2) url("data:image/svg+xml;utf8,<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 12 8'><path d='M1 1l5 5 5-5' fill='none' stroke='%238b949e' stroke-width='1.6' stroke-linecap='round'/></svg>") no-repeat right 8px center;
  background-size:10px 7px;color:var(--text);border:1px solid var(--border);border-radius:6px;
  padding:3px 26px 3px 8px;font:inherit;font-size:.86rem;cursor:pointer;}
.exp-ctl select:focus{outline:none;border-color:var(--accent);}
.exp-ctl select[multiple]{background-image:none;padding:4px 8px;cursor:default;}
.exp-ctl input[type=number]{background:var(--bg2);color:var(--text);border:1px solid var(--border);
  border-radius:6px;padding:3px 8px;font:inherit;font-size:.86rem;width:5.5em;}
/* A range slider: the SAME construction as the live widget (widget-rangeslider.js) — two native
   inputs overlaid on one track with a filled span between the thumbs, so the pair reads as the one
   interval it is. The inputs take no pointer events; only their thumbs do, which is the trick that
   lets the upper one be grabbed through the lower. */
.rsbox{position:relative;display:inline-block;width:190px;height:20px;}
.rstrack{position:absolute;left:0;right:0;top:8px;height:4px;border-radius:2px;
  background:var(--bg3);border:1px solid var(--border);}
.rsfill{position:absolute;top:0;bottom:0;background:var(--accent);border-radius:2px;opacity:.85;}
.rsin{position:absolute;left:0;top:0;width:100%;height:20px;margin:0;
  -webkit-appearance:none;appearance:none;background:none;pointer-events:none;}
.rsin:focus{outline:none;}
.rsin::-webkit-slider-thumb{-webkit-appearance:none;pointer-events:auto;cursor:grab;
  width:14px;height:14px;border-radius:50%;background:var(--text);border:2px solid var(--accent);
  box-shadow:0 1px 3px rgba(0,0,0,.5);}
.rsin::-webkit-slider-thumb:active{cursor:grabbing;}
.rsin::-moz-range-thumb{pointer-events:auto;cursor:grab;
  width:14px;height:14px;border-radius:50%;background:var(--text);border:2px solid var(--accent);
  box-shadow:0 1px 3px rgba(0,0,0,.5);}
.rsin::-moz-range-track{background:none;border:none;}
/* The thumb is 14px wide and centred on the track's end, so at maximum it overhangs `.rsbox` by half
   its width and eats the flex gap — the readout then starts underneath it. The margin is that overhang. */
.rsval{color:var(--dim);font-size:.76rem;font-variant-numeric:tabular-nums;white-space:nowrap;
  margin-left:8px;}
/* Surfaced strips keep their authored columns: `controls=[freq,amp],phase` is two columns, the
   first stacking two knobs. */
.exp-ctlcol{display:flex;flex-direction:column;gap:6px;}
/* `download_button` — the one control on a frozen page that still DOES something, so it had better
   not be the one that looks unstyled. Same rules as the live `.dlbtn` (notebook.css); the export
   carried the markup and the click handler but none of the appearance. */
.dlbtn{display:inline-flex;align-items:center;gap:7px;text-decoration:none;cursor:pointer;
  background:var(--bg3);color:var(--text);border:1px solid var(--border);border-radius:8px;
  padding:6px 13px;font-size:.83rem;transition:border-color .12s, background .12s;}
.dlbtn:hover{border-color:var(--accent);background:var(--bg2);color:var(--text);}
.dlbtn .dlicon{color:var(--accent);font-size:.95rem;}
/* A table select's rows ARE its control, so the whole thing renders and a click picks one. Disabled
   until data lands, same as every other control — `data-off` is the flag the wiring toggles. */
.exp-ts{max-height:230px;overflow:auto;border:1px solid var(--border);border-radius:6px;}
.exp-ts table{border-collapse:collapse;width:100%;font-size:.82rem;}
.exp-ts th{position:sticky;top:0;background:var(--bg2);text-align:left;padding:3px 8px;
  border-bottom:1px solid var(--border);white-space:nowrap;}
.exp-ts td{padding:2px 8px;border-bottom:1px solid var(--border);white-space:nowrap;}
.exp-ts tbody tr{cursor:pointer;}
.exp-ts tbody tr:hover{background:var(--bg3);}
.exp-ts tbody tr.sel{background:var(--accent);color:var(--bg);}
.exp-ctl [data-off="1"],.exp-ctl.exp-ctl-wide [data-off="1"]{opacity:.45;cursor:not-allowed;}
.exp-ctl-wide{align-items:flex-start;flex-direction:column;gap:4px;width:100%;}
@media print{ .exp-ctls{opacity:.7;} }
@media print{ body{-webkit-print-color-adjust:exact;print-color-adjust:exact;} .exp-code{break-inside:avoid;} }
"""

# ── Table of contents ─────────────────────────────────────────────────────────────────────────────
# The reader-side counterpart of the live notebook's Contents panel (toc.js + `.tocpanel` in
# notebook.css): the same slide-in list from the left, the same indentation by heading level, the
# same scroll-spy. The live panel's cell-history buttons have no meaning on a static page, so a
# fixed "Contents" button and the panel's close button are the only controls.

# The panel's own sheet. `mw` is the content column width. The open panel pushes the column right
# only as far as it must to stay clear of it. The fixed button needs about 200px more than the column
# to sit in the left margin; on a narrower window the column moves down below it, and a heading that
# a jump lands on stops below it too.
function _export_toc_css(mw::AbstractString)
    crowded = endswith(mw, "px") ? string("(max-width:", parse(Int, chop(mw; tail = 2)) + 200, "px)") : "screen"
    return """
.exp-toc-btn{position:fixed;top:12px;left:12px;z-index:24;background:var(--bg2);color:var(--text);
  border:1px solid var(--border);border-radius:6px;padding:5px 10px;font:inherit;font-size:.82rem;cursor:pointer;
  box-shadow:0 2px 8px rgba(0,0,0,.18);}
.exp-toc-btn:hover{border-color:var(--accent);color:var(--accent);}
.exp-toc{position:fixed;top:0;left:0;width:300px;max-width:85vw;height:100vh;background:var(--bg2);
  border-right:1px solid var(--border);z-index:25;display:flex;flex-direction:column;
  box-shadow:2px 0 14px rgba(0,0,0,.32);transform:translateX(-100%);visibility:hidden;
  transition:transform .18s ease,visibility 0s linear .18s;}
body.exp-toc-open .exp-toc{transform:translateX(0);visibility:visible;transition:transform .18s ease;}
.exp-toc-head{display:flex;align-items:center;gap:8px;padding:10px 12px;border-bottom:1px solid var(--border);}
.exp-toc-head strong{flex:1;font-size:.9rem;color:var(--titlefg);}
.exp-toc-close{background:none;border:none;color:var(--dim);cursor:pointer;font-size:.9rem;padding:2px 4px;}
.exp-toc-close:hover{color:var(--text);}
.exp-toclist{overflow:auto;padding:6px 0 18px;flex:1;}
.exp-tocitem{display:block;padding:4px 10px 4px 12px;font-size:.82rem;color:var(--dim);text-decoration:none;
  white-space:nowrap;overflow:hidden;text-overflow:ellipsis;border-left:2px solid transparent;}
.exp-tocitem:hover{background:var(--bg3);color:var(--text);border-left-color:var(--accent);}
.exp-tocitem.lvl0{color:var(--text);font-weight:600;}
.exp-tocitem.active{background:color-mix(in srgb,var(--accent) 16%,transparent);color:var(--accent);border-left-color:var(--accent);}
.exp-toc-hit{animation:exp-toc-flash 1.4s ease-out;border-radius:4px;}
@keyframes exp-toc-flash{0%,30%{background:color-mix(in srgb,var(--accent) 22%,transparent);}100%{background:transparent;}}
.export [id]{scroll-margin-top:16px;}
body.exp-toc-open .export,body.exp-toc-open .exp-ft{margin-left:max(312px,calc((100% - $(mw)) / 2));}
@media $(crowded){
  body:has(.exp-toc-btn) .export{padding-top:56px;}
  body:has(.exp-toc-btn) .export [id]{scroll-margin-top:56px;}
}
@media (max-width:900px){
  body.exp-toc-open .export,body.exp-toc-open .exp-ft{margin-left:auto;}
}
@media print{
  .exp-toc,.exp-toc-btn{display:none;}
  body.exp-toc-open .export,body.exp-toc-open .exp-ft{margin-left:auto;}
}
"""
end

const _TOC_HEADING_RE = r"<h([1-6])((?:\s[^>]*)?)>(.*?)</h\1>"s
const _TOC_ID_ATTR_RE = r"\sid\s*=\s*(?:\"([^\"]+)\"|'([^']+)'|([^\s\"'=<>`]+))"i

# The panel entries of one page, collected as its cells are written. The title block is the first
# entry, as in the live panel. `ids` holds the anchors that the panel gave out, so two headings never
# get the same slug. The export writes its own ids with the prefixes `exp-`, `fig-`, `ref-`, `chart-`
# and `slate-`, so `_toc_anchor!` keeps slugs out of those.
struct _ExportToc
    entries::Vector{Tuple{Int,String,String}}   # (heading level, anchor id, label HTML) in page order
    ids::Set{String}
end
_ExportToc(title::AbstractString) = _ExportToc([(1, "exp-top", _esc(title))], Set{String}())

# Give each `<h1>`…`<h6>` in `html` an anchor and add it to `toc`. An `id` the author wrote is kept.
# Other ids are slugs of the heading text, made unique against `toc.ids`, so two "Results" headings
# get `results` and `results-2`. The label is the heading text with its tags removed; entities stay.
function _toc_anchor!(toc::_ExportToc, html::AbstractString)
    used = toc.ids
    return replace(html, _TOC_HEADING_RE => function (s)
        m = match(_TOC_HEADING_RE, s)
        label = replace(String(strip(replace(m[3], r"<[^>]*>" => ""))), '<' => "&lt;")
        isempty(label) && return String(s)
        own = match(_TOC_ID_ATTR_RE, m[2])
        if own === nothing
            base = String(strip(replace(lowercase(replace(label, r"&#?\w+;" => " ")), r"[^\p{L}\p{N}]+" => "-"), '-'))
            isempty(base) && (base = "section")
            occursin(r"^(?:exp|fig|ref|chart|slate)-", base) && (base = "s-" * base)
            id, k = base, 1
            while id in used
                k += 1
                id = string(base, "-", k)
            end
        else
            id = String(something(own[1], own[2], own[3]))
        end
        push!(used, id)
        push!(toc.entries, (parse(Int, m[1]), id, label))
        own === nothing || return String(s)
        return string("<h", m[1], " id=\"", id, "\"", m[2], ">", m[3], "</h", m[1], ">")
    end)
end

# The toggle button and the panel. An entry is indented by its heading level, so the title and a `#`
# heading are at the left edge and a `##` heading is one step in, as in toc.js.
function _toc_html(toc::_ExportToc)
    io = IOBuffer()
    print(io, "<button id=\"exp-toc-btn\" class=\"exp-toc-btn\" type=\"button\" aria-controls=\"exp-toc\" ",
          "aria-expanded=\"false\" title=\"Table of contents\"><span aria-hidden=\"true\">📑</span> Contents</button>",
          "<aside id=\"exp-toc\" class=\"exp-toc\"><div class=\"exp-toc-head\"><strong>Contents</strong>",
          "<button class=\"exp-toc-close\" type=\"button\" title=\"Close\" aria-label=\"Close contents\">✕</button></div>",
          "<nav class=\"exp-toclist\" aria-label=\"Table of contents\">")
    for (lvl, id, label) in toc.entries
        d = lvl - 1
        print(io, "<a class=\"exp-tocitem lvl", d, "\" href=\"#", id, "\" style=\"padding-left:", d * 14 + 12,
              "px\" title=\"", replace(label, '"' => "&quot;"), "\">", label, "</a>")
    end
    print(io, "</nav></aside>")
    return String(take!(io))
end

# Open/close, jump with a short highlight on the target heading, and the scroll-spy. The spy marks
# the last heading whose top has passed 90px from the top of the viewport, the rule toc.js uses.
# On a narrow screen the panel covers the text, so a jump also closes it. A jump moves the focus to
# the heading, and a close with ✕ or Escape moves it back to the button. The spy scrolls only the
# list: `scrollIntoView` on an entry would also scroll the window, and that stops a smooth jump half way.
const _EXPORT_TOC_JS = raw"""
(function(){
var b=document.body,btn=document.getElementById('exp-toc-btn'),panel=document.getElementById('exp-toc');
if(!btn||!panel)return;
var items=[].slice.call(panel.querySelectorAll('.exp-tocitem')),list=panel.querySelector('.exp-toclist'),
    heads=items.map(function(a){return document.getElementById(a.getAttribute('href').slice(1));}),
    narrow=matchMedia('(max-width:900px)'),tick=0;
function isOpen(){return b.classList.contains('exp-toc-open');}
function spy(){
  if(!isOpen())return;
  var act=0;
  for(var i=0;i<heads.length;i++){if(heads[i]&&heads[i].getBoundingClientRect().top<=90)act=i;}
  items.forEach(function(a,i){a.classList.toggle('active',i===act);if(i===act)a.setAttribute('aria-current','location');else a.removeAttribute('aria-current');});
  var it=items[act],y=it.offsetTop-list.offsetTop;
  if(y<list.scrollTop)list.scrollTop=y;
  else if(y+it.offsetHeight>list.scrollTop+list.clientHeight)list.scrollTop=y+it.offsetHeight-list.clientHeight;
}
function set(open,refocus){
  b.classList.toggle('exp-toc-open',open);btn.setAttribute('aria-expanded',String(open));
  if(open)spy();else if(refocus)btn.focus();
}
btn.onclick=function(){set(!isOpen());};
panel.querySelector('.exp-toc-close').onclick=function(){set(false,true);};
addEventListener('keydown',function(e){if(e.key==='Escape'&&isOpen())set(false,true);});
items.forEach(function(a,i){a.onclick=function(e){
  var h=heads[i];if(!h)return;
  e.preventDefault();
  h.scrollIntoView({block:'start',behavior:'smooth'});   // the offset is the heading's scroll-margin-top
  try{history.replaceState(null,'','#'+h.id);}catch(_){}
  h.classList.remove('exp-toc-hit');void h.offsetWidth;h.classList.add('exp-toc-hit');
  setTimeout(function(){h.classList.remove('exp-toc-hit');},1400);
  if(!h.hasAttribute('tabindex'))h.tabIndex=-1;
  h.focus({preventScroll:true});
  if(narrow.matches)set(false);
};});
addEventListener('scroll',function(){
  if(isOpen()&&!tick)tick=requestAnimationFrame(function(){tick=0;spy();});
},{passive:true});
})();
"""

# A themed-override figure (re-rendered raster/svg) as an HTML fragment: inline for SVG, a base64
# data-URI `<img>` for a raster. Matches the `.dispwrap > .disp.img` structure `_render_chunks` emits.
function _themed_fig_html(bytes::Vector{UInt8}, ext::AbstractString)
    ext == "svg" && return string("<div class=\"disp img\">", String(copy(bytes)), "</div>")
    return string("<div class=\"disp img\"><img src=\"data:image/png;base64,",
                  Base64.base64encode(bytes), "\"/></div>")
end
# The text portions of a cell's output (stdout / warnings / scalar value) WITHOUT its display chunks —
# used when a themed override supplies the figure separately, so `output_html`'s baked image isn't
# re-embedded. Mirrors the text blocks of `output_html` (render.jl).
function _output_text_only_html(c::Cell)
    o = c.output; o === nothing && return ""
    io = IOBuffer()
    # Colour goes through `_ansi_html`, exactly as in `output_html` — this mirrors those blocks, and
    # rendering them with a plain escaper here would put raw escape codes in the exported page.
    isempty(o.stdout) || print(io, "<div class=\"out\"><pre>", ReportRender._ansi_html(o.stdout), "</pre></div>")
    isempty(o.stderr) || print(io, "<div class=\"warn\"><pre>", ReportRender._ansi_html(o.stderr), "</pre></div>")
    (isempty(o.display) && !isempty(o.value_repr)) &&
        print(io, "<div class=\"val\"><pre>", ReportRender._ansi_html(o.value_repr), "</pre></div>")
    return String(take!(io))
end

# The row column a cell sits in: a `column=N` header tag → N (default 1). Only N≥2 pulls a cell up
# beside its predecessor into a side-by-side row (HTML flex / Typst grid). Mirrors `_cellColumn` in
# notebook.js. Shared by the HTML and Typst exporters.
function _cell_column(c)::Int
    for f in c.flags
        m = match(r"^column=(\d+)$", String(f))
        m === nothing || return max(1, parse(Int, m.captures[1]))
    end
    return 1
end

# Describe the MULTI-cell side-by-side rows over the cells that will actually be emitted (given a
# `visible` predicate that mirrors the export's skip rules). Returns `(opens, closes, members)`:
# `opens` maps a row's FIRST cell id → the row's cell count (for a Typst `grid` / an HTML wrapper open),
# `closes` is the set of last-cell ids (wrapper close), `members` is every cell inside a multi-cell row
# (each needs its own grid slot). Single-cell rows are omitted — they render normally, full-width.
function _column_row_brackets(cells, visible)
    rows = Vector{Vector{String}}()
    for c in cells
        visible(c) || continue
        (_cell_column(c) >= 2 && !isempty(rows)) ? push!(rows[end], c.id) : push!(rows, String[c.id])
    end
    opens, closes, members = Dict{String,Int}(), Set{String}(), Set{String}()
    for r in rows
        length(r) > 1 || continue
        opens[first(r)] = length(r); push!(closes, last(r)); union!(members, r)
    end
    return opens, closes, members
end

# Self-contained (no CDN, no server) enhancer for the static export's `.exp-table`s: it hydrates each
# into a sortable / filterable / client-paged table with a CSV download. All rows are already in the
# DOM; numeric columns carry their raw value in `data-v` so sorting is numeric, not lexical. Emitted
# ONCE into the page's `<script>` and run immediately (tables precede the script in the body).
# The live page's image zoom (assets/js/imgzoom.js), carried as is: it brings its own styles.
_imgzoom_js() = read(joinpath(@__DIR__, "assets", "js", "imgzoom.js"), String)
# Copying typeset math as its LaTeX (assets/js/copymath.js), as on the live page.
_copymath_js() = read(joinpath(@__DIR__, "assets", "js", "copymath.js"), String)

const _EXPORT_TABLE_JS = raw"""(function(){
function esc(s){s=String(s);return /[",\n]/.test(s)?'"'+s.replace(/"/g,'""')+'"':s;}
function enh(table){
  var thead=table.tHead,tb=table.tBodies[0];if(!thead||!tb)return;
  var ths=[].slice.call(thead.rows[0].cells),allRows=[].slice.call(tb.rows);
  var wrap=table.closest('.exp-tblwrap')||table.parentNode;
  var st={sort:-1,dir:1,filter:'',page:0,order:null,cols:null,pageSize:allRows.length>25?25:0};
  var bar=document.createElement('div');bar.className='exp-tbl-bar';
  var fi=document.createElement('input');fi.type='text';fi.placeholder='filter…';fi.className='exp-tbl-filter';
  var info=document.createElement('span');info.className='exp-tbl-info';
  var csv=document.createElement('button');csv.className='exp-tbl-csv';csv.textContent='⬇ CSV';
  bar.appendChild(fi);bar.appendChild(info);bar.appendChild(csv);wrap.insertBefore(bar,table);
  var pg=document.createElement('div');pg.className='exp-tbl-pg';
  if(table.nextSibling)wrap.insertBefore(pg,table.nextSibling);else wrap.appendChild(pg);
  ths.forEach(function(th){th.setAttribute('data-label',th.textContent);});
  function val(tr,ci){var td=tr.cells[ci];if(!td)return '';var dv=td.getAttribute('data-v');return dv!==null?parseFloat(dv):td.textContent;}
  function cmp(a,b){if(typeof a==='number'&&typeof b==='number')return a-b;return String(a).localeCompare(String(b),undefined,{numeric:true});}
  /* `st.order` is the `@replay` hook: 1-based indices into the rows the page was written with, `0` for
     "no row", naming which of them the control's current position shows and in what order. Every row is
     already here, so a position is a re-selection of what the DOM holds — no fetch, no kernel. Null
     until (and unless) a sweep for this table shipped, which is why an unreplayed table is unchanged. */
  function view(){var f=st.filter.trim().toLowerCase();
    var rows=st.order?st.order.reduce(function(a,j){if(j>0&&allRows[j-1])a.push(allRows[j-1]);return a;},[]):allRows;
    rows=rows.filter(function(tr){return !f||[].some.call(tr.cells,function(td){return td.textContent.toLowerCase().indexOf(f)>=0;});});
    if(st.sort>=0)rows=rows.slice().sort(function(x,y){return cmp(val(x,st.sort),val(y,st.sort))*st.dir;});
    return rows;}
  function render(){var rows=view(),total=rows.length,ps=st.pageSize||total,pages=Math.max(1,Math.ceil(total/ps));
    if(st.page>pages-1)st.page=pages-1;if(st.page<0)st.page=0;var start=st.page*ps;
    ths.forEach(function(th,ci){th.setAttribute('data-arr',st.sort===ci?(st.dir<0?' ▾':' ▴'):'');});
    tb.innerHTML='';rows.slice(start,ps?start+ps:undefined).forEach(function(tr){tb.appendChild(tr);});
    info.textContent=total?(start+1)+'–'+Math.min(start+ps,total)+' of '+total:'0';
    pg.innerHTML='';
    if(pages>1){var go=function(to){st.page=Math.max(0,Math.min(pages-1,to));render();};
      var mk=function(t,to,d){var b=document.createElement('button');b.textContent=t;b.disabled=d;b.addEventListener('click',function(){go(to);});return b;};
      pg.appendChild(mk('«',0,st.page<=0));pg.appendChild(mk('‹ prev',st.page-1,st.page<=0));
      var s=document.createElement('span');s.className='exp-tbl-page';s.textContent='page '+(st.page+1)+' / '+pages;s.title='click to jump to a page';
      s.addEventListener('click',function(){var inp=document.createElement('input');inp.type='number';inp.className='exp-tbl-goto';inp.min=1;inp.max=pages;inp.value=st.page+1;
        s.replaceWith(inp);inp.focus();inp.select();
        var commit=function(jump){inp.onblur=null;if(jump){var n=parseInt(inp.value,10);if(!isNaN(n)){go(n-1);return;}}render();};
        inp.addEventListener('keydown',function(e){if(e.key==='Enter')commit(true);else if(e.key==='Escape')commit(false);});inp.onblur=function(){commit(true);};});
      pg.appendChild(s);pg.appendChild(mk('next ›',st.page+1,st.page>=pages-1));pg.appendChild(mk('»',pages-1,st.page>=pages-1));}}
  ths.forEach(function(th,ci){th.addEventListener('click',function(){if(st.sort===ci)st.dir=-st.dir;else{st.sort=ci;st.dir=1;}st.page=0;render();});});
  fi.addEventListener('input',function(){st.filter=fi.value;st.page=0;render();});
  /* Which columns the control's current position shows. Applied to the header and to EVERY row, not
     just the page on screen, so paging or sorting cannot bring a hidden column back. A CSV taken from
     a replayed table is the table the reader is looking at, so it drops them too. */
  function shown(ci){return !st.cols||st.cols[ci];}
  function applyCols(mask){
    if(!mask||mask.length!==ths.length)return;
    st.cols=mask;
    ths.forEach(function(th,ci){th.hidden=!mask[ci];});
    allRows.forEach(function(tr){[].forEach.call(tr.cells,function(td,ci){td.hidden=!mask[ci];});});}
  csv.addEventListener('click',function(){var lines=[ths.filter(function(_,ci){return shown(ci);})
      .map(function(th){return esc(th.getAttribute('data-label'));}).join(',')];
    view().forEach(function(tr){lines.push([].filter.call(tr.cells,function(_,ci){return shown(ci);})
      .map(function(td){return esc(td.textContent);}).join(','));});
    var blob=new Blob([lines.join('\n')],{type:'text/csv'}),u=URL.createObjectURL(blob),a=document.createElement('a');
    a.href=u;a.download='table.csv';document.body.appendChild(a);a.click();a.remove();URL.revokeObjectURL(u);});
  /* A replayed table publishes the ONE thing its control needs: take a position and redraw. Keyed by
     the mark id, which is what `Slate.replay.wire` has in hand. `st` is closed over, so the reader's
     filter, sort and page survive a move of the control — the position changes which rows exist, not
     what the reader was looking at. Page reset because the new position may be shorter.

     A position's slice is its row ORDER over the rows the page was written with, followed by its
     column MASK over the headers. Split at the row count, which is what both sides count in: the
     packer wrote (rows + columns) per position and the body here IS those rows. */
  var rid=table.getAttribute('data-replay');
  if(rid)(window.__slateTableReplay=window.__slateTableReplay||{})[rid]=
    function(slice){var n=allRows.length;
      st.order=[].slice.call(slice,0,n);
      applyCols([].slice.call(slice,n));
      st.page=0;render();};
  render();
}
/* Per root, once per table: the docs embed calls this for each cell it mounts. */
window._slateEnhanceTables=function(root){
  [].forEach.call((root||document).querySelectorAll('table.exp-table'),function(t){
    if(t._slateEnh)return;t._slateEnh=true;enh(t);});};
window._slateEnhanceTables(document);
})();"""

# The one `@replay` step that is TABLE-specific — the mirror of `_slateWireReplay` for a chart: hand the
# shipped order to the enhancer that registered itself above. Everything else (finding the control's
# hosts, reading its position, resolving that against the domain, mirroring the other copies, enabling
# what has data) is `Slate.replay.wire`'s, and is shared with every figure on the page.
#
# Emitted after `_EXPORT_TABLE_JS`, which must have run for the registry to exist; `_slateTableMarks` is
# written by the export immediately before it.
# The `@replay` step for PROSE: a position's strings, written into the `.ival` spans of the cell that
# was swept. Scoped by the mark id on the section, because every cell numbers its interpolations from
# zero — an unscoped `[data-i]` would rewrite the first matching span anywhere on the page.
#
# `textContent`, never `innerHTML`: what ships is the same text the live page showed, already escaped
# once when the export was written, and a value that happens to contain `<` is a value, not markup.
const _EXPORT_PROSE_REPLAY_JS = raw"""(function(){
window._slateWireProse=function(marks,scope){
if(!window.Slate||!Slate.replay||!marks||!marks.length)return;
var roots=(scope&&scope.roots)||Slate.roots(),reps=(scope&&scope.replays)||window.__slateReplays||{};
Slate.replay.wire(marks,function(strings,m,i){
var root=null;
for(var r=0;r<roots.length&&!root;r++)root=roots[r].querySelector('section.exp-md[data-replay="'+m.id+'"]');
if(!root)return;
if(strings)for(var k=0;k<strings.length;k++){
var el=root.querySelector('.ival[data-i="'+k+'"]');
if(el)el.textContent=strings[k];}
/* An interpolation that built an ATTRIBUTE rather than prose — an image URL is the ordinary case.
   The finished attribute for this position was resolved at export (a `data:` URI in a standalone
   page), so this only has to assign it. */
var slots=(reps[m.id]||{}).slots||[];
slots.forEach(function(s){
var el=root.querySelector('[data-islot="'+s.slot+'"]');
if(el&&s.values&&s.values[i]!==undefined)el.setAttribute(s.attr,s.values[i]);});},scope);};
if(window._slateProseMarks)window._slateWireProse(window._slateProseMarks);
})();"""

const _EXPORT_TABLE_REPLAY_JS = raw"""(function(){
window._slateWireTables=function(marks,scope){
if(!window.Slate||!Slate.replay||!marks||!marks.length)return;
Slate.replay.wire(marks,function(slice,m){
var set=(window.__slateTableReplay||{})[m.id];
if(set)set(slice);},scope);};
if(window._slateTableMarks)window._slateWireTables(window._slateTableMarks);
})();"""

# Inline background for an in-cell `:bar`/`:heat` column, scaled over the column's numeric domain
# (min,max). Shares the CSS "hard-stop linear-gradient = bar" trick with the live table (core.js).
function _viz_style_html(v, col)
    col isa AbstractDict || return ""
    viz = get(col, "viz", nothing); viz === nothing && return ""
    dom = get(col, "domain", nothing)
    (v isa Real && !(v isa Bool) && dom isa AbstractVector && length(dom) == 2) || return ""
    lo, hi = Float64(dom[1]), Float64(dom[2])
    f = hi > lo ? clamp((Float64(v) - lo) / (hi - lo), 0.0, 1.0) : 1.0
    if viz == "bar"
        p = string(round(f * 100; digits = 1))
        return " style=\"background:linear-gradient(to right,rgba(88,166,255,.20) $p%,transparent $p%)\""
    elseif viz == "heat"
        return " style=\"background:rgba(88,166,255,$(round(0.05 + 0.32 * f; digits = 3)))\""
    end
    return ""
end

# Column-spec accessors shared by the HTML + Markdown table exporters. A column is either a dict
# (`{name, align, type, format}`) or a bare value taken verbatim as the name.
_col_name(c)    = c isa AbstractDict ? string(get(c, "name", "")) : string(c)
_col_align(c)   = c isa AbstractDict ? string(get(c, "align", "left")) : "left"
_col_format(c)  = c isa AbstractDict ? get(c, "format", nothing) : nothing
_col_numeric(c) = c isa AbstractDict && (t = string(get(c, "type", "")); t == "int" || t == "float")
# The rows a fixed export actually emits: only the first N when a per-table `export_rows` cap is set and
# the table is longer, else all of them. Shared so the HTML + Markdown exporters cap identically.
_capped_rows(rows, opts) =
    (cap = get(opts, "export_rows", nothing); (cap !== nothing && length(rows) > cap) ? view(rows, 1:cap) : rows)

"A table's caption (`slate_table(…; title=…)`), or `nothing`. Shared by every fixed exporter."
_table_title(opts) =
    (t = get(opts, "title", nothing); (t === nothing || isempty(strip(string(t)))) ? nothing : String(strip(string(t))))

# The `@replay` mark a table carries (`_mark_table_replay!` put it in `opts`), or `nothing`.
_table_replay_mark(spec) =
    (o = get(spec, "opts", nothing); o isa AbstractDict ? get(o, "__replay", nothing) : nothing)

# A table whose control is upstream rather than in its own expression has no mark from the worker — the
# connection was found in the graph at export time (`_chain_sweep_plan`), so the mark is attached here.
# Identical in shape to one `@replay` wrote, so nothing downstream can tell the two apart.
function _chain_marked(spec, marks::AbstractDict, cellid::AbstractString, si::Integer)
    isempty(marks) && return spec
    mk = get(marks, string(cellid, "#", si), nothing)
    (mk === nothing || _table_replay_mark(spec) !== nothing) && return spec
    out = copy(spec)
    o = copy(get(spec, "opts", Dict{String,Any}()))
    o["__replay"] = mk
    out["opts"] = o
    return out
end

# Strip a mark whose sweep did not resolve. The table then writes as the ordinary static one it would
# have been — the position the author left it on — instead of carrying a `data-replay` attribute and a
# registered row-order setter that nothing will ever call.
function _unmarked_spec(spec)
    out = copy(spec)
    o = copy(get(spec, "opts", Dict{String,Any}()))
    delete!(o, "__replay")
    out["opts"] = o
    return out
end

# A replayed table's body is the UNION of the rows across the control's positions, not the rows of the
# position the author happened to leave it on — the shipped order indexes that union. Swapped in here,
# after the sweep has run and before the table is written.
#
# The columns are the swept UNION, for the same reason the rows are: a control that hides a column
# leaves the live spec holding only the ones its export-time position showed, and the page has to carry
# every column any position can show. They keep the author's `format=`/`align=`/`viz=` overlays, since
# each union column is the spec from a position that showed it. Their `:bar`/`:heat` domains are still
# refitted — those were fitted to one position, and the bars are drawn server-side against the union,
# so without widening a row from another position draws off the end of its own scale.
function _replay_base_spec(spec, rows::AbstractDict)
    mk = _table_replay_mark(spec)
    mk isa AbstractDict || return spec
    got = get(rows, String(get(mk, "id", "")), nothing)
    got isa AbstractDict || return spec
    base = get(got, "rows", nothing)
    (base isa AbstractVector && !isempty(base)) || return spec
    swept = get(got, "cols", nothing)
    cols = (swept isa AbstractVector && !isempty(swept)) ? swept : get(spec, "columns", Any[])
    out = copy(spec)
    out["rows"] = base
    out["columns"] = Any[_widen_viz_domain(c, base, ci) for (ci, c) in enumerate(cols)]
    # `nrows` drove the "showing N of M" note against the live position's count; the body is the union now.
    o = copy(get(spec, "opts", Dict{String,Any}()))
    o["nrows"] = length(base)
    # `export_rows` caps the rows a FIXED export writes, which is the wrong instrument here: the shipped
    # order indexes the union by position, so truncating the body leaves indices pointing past the end of
    # the table and the control drops rows at random. A replayed table is client-paged anyway — the reader
    # sees a page at a time whatever its length — so the cap has nothing left to buy.
    delete!(o, "export_rows")
    out["opts"] = o
    return out
end

function _widen_viz_domain(c, rows, ci)
    (c isa AbstractDict && haskey(c, "viz") && haskey(c, "domain")) || return c
    lo = hi = nothing
    for r in rows
        v = (r isa AbstractVector && ci <= length(r)) ? r[ci] : nothing
        (v isa Real && !(v isa Bool)) || continue
        lo = lo === nothing ? Float64(v) : min(lo, Float64(v))
        hi = hi === nothing ? Float64(v) : max(hi, Float64(v))
    end
    lo === nothing && return c
    d = copy(c); d["domain"] = Any[lo, hi]; return d
end

function _export_table_html(spec)
    cols = get(spec, "columns", Any[])
    rows = get(spec, "rows", Any[])
    opts = get(spec, "opts", Dict{String,Any}())
    mk = _table_replay_mark(spec)
    # The id the page registers this table's row-order setter under, so `Slate.replay.wire` can find it.
    rattr = mk isa AbstractDict ? string(" data-replay=\"", _esc(String(get(mk, "id", ""))), "\"") : ""
    io = IOBuffer()
    print(io, "<div class=\"exp-tblwrap\">")
    ttl = _table_title(opts)
    ttl === nothing || print(io, "<div class=\"exp-tbltitle\">", _esc(ttl), "</div>")
    print(io, "<table class=\"exp-table\"", rattr, "><thead><tr>")
    for c in cols
        print(io, "<th class=\"", _col_numeric(c) ? "num " : "", "align-", _col_align(c), "\">", _esc(_col_name(c)), "</th>")
    end
    print(io, "</tr></thead><tbody>")
    shown = _capped_rows(rows, opts)
    for r in shown
        print(io, "<tr>")
        for (ci, v) in enumerate(r)
            c = ci <= length(cols) ? cols[ci] : nothing
            num = c !== nothing && _col_numeric(c)
            al = c === nothing ? "left" : _col_align(c)
            txt = ReportEngine._format_cell(v, c === nothing ? nothing : _col_format(c))
            # numeric cells carry the RAW value in data-v so the interactive enhancer sorts numerically
            dv = (num && v isa Real && !(v isa Bool)) ? string(" data-v=\"", v, "\"") : ""
            print(io, "<td class=\"", num ? "num " : "", "align-", al, "\"", dv, _viz_style_html(v, c), ">", _esc(txt), "</td>")
        end
        print(io, "</tr>")
    end
    print(io, "</tbody></table>")
    # Never silently truncate: a capped/export_rows-limited eager table / a paged page-1 spec says how much is hidden.
    nrows = Int(get(opts, "nrows", length(rows)))
    length(shown) < nrows && print(io, "<div class=\"exp-tblnote\">Showing ", length(shown), " of ", nrows, " rows</div>")
    print(io, "</div>")
    return String(take!(io))
end

# Server-side Julia syntax highlighting for the SELF-CONTAINED export: tokenize with the
# `JuliaSyntax` bundled in Base (no dependency, no JS, works offline) and wrap each interesting
# token in a `<span class="hl-…">`; whitespace/punctuation pass through as escaped text. A macro
# call (`@name`) colours both the `@` and the following name. Any tokenizer hiccup falls back to
# plain escaped source, so a syntactically-incomplete cell still exports.
function _highlight_julia(code::AbstractString)
    isempty(code) && return ""
    try
        JS = Base.JuliaSyntax
        cu = codeunits(code)                 # token ranges are BYTE ranges (char-aligned), so slice
        toks = collect(JS.tokenize(code))    # bytes — `code[range]` throws when a token follows a
        kinds = [string(JS.kind(t)) for t in toks]   # multibyte char like λ/π/θ (mid-char index).
        n = length(toks)
        io = IOBuffer()
        prev_at = false                       # last token was `@` → this one is the macro name
        prev_sym = false                      # last token was a quote-colon → this one completes `:name`
        for i in 1:n
            t = toks[i]; txt = String(cu[t.range]); k = JS.kind(t); ks = kinds[i]
            nextk = i < n ? kinds[i+1] : ""   # IMMEDIATE next (no skip) — call/symbol have no space
            # `*` `^` `'` `/` `<` … tokenize as identifiers, not operator kinds — catch them too.
            is_op_id = ks == "Identifier" && Base.isoperator(Symbol(txt))
            cls = JS.is_keyword(k) ? "kw" :
                  ks == "Comment" ? "com" :
                  (prev_at || ks == "@") ? "macro" :
                  prev_sym ? "sym" :
                  (ks == ":" && nextk == "Identifier") ? "sym" :        # :gray  :cyan  :dash
                  JS.is_number(k) ? "num" :
                  (occursin("String", ks) || occursin("Char", ks) || ks in ("\"", "`")) ? "str" :
                  (ks == "Identifier" && !is_op_id && nextk == "(") ? "fn" :   # f(…)  lines!(…)
                  (is_op_id || JS.is_operator(k)) ? "op" :
                  (ks == "Identifier" && !isempty(txt) && isuppercase(first(txt))) ? "type" : ""
            prev_at = (ks == "@")
            prev_sym = (cls == "sym" && ks == ":")
            isempty(cls) ? print(io, _esc(txt)) :
                print(io, "<span class=\"hl-", cls, "\">", _esc(txt), "</span>")
        end
        return String(take!(io))
    catch
        return _esc(code)
    end
end

# Open Graph + Twitter Card meta tags, shared by every exported page (article docs AND the
# site front page) so link unfurls are consistent. Once the page is HOSTED, a URL pasted into
# Discourse / Slack / iMessage unfurls into a rich card (title + description + image). `image`
# and `url` should be ABSOLUTE when known — Discourse's Onebox and most scrapers prefer absolute
# URLs and often drop relative ones. All values are raw here; this function does the escaping.
# Empty fields are omitted. Inert on a downloaded file (no URL to fetch) — lights up when hosted.
function _og_tags(; title::AbstractString, desc::AbstractString = "", image::AbstractString = "",
                  url::AbstractString = "", type::AbstractString = "article",
                  site_name::AbstractString = "")
    p = IOBuffer()
    print(p, "<meta property=\"og:type\" content=\"$(_esc(type))\"/>",
          "<meta property=\"og:title\" content=\"$(_esc(title))\"/>",
          "<meta name=\"twitter:title\" content=\"$(_esc(title))\"/>")
    isempty(strip(site_name)) || print(p, "<meta property=\"og:site_name\" content=\"$(_esc(site_name))\"/>")
    if !isempty(strip(desc))
        print(p, "<meta property=\"og:description\" content=\"$(_esc(desc))\"/>",
              "<meta name=\"twitter:description\" content=\"$(_esc(desc))\"/>",
              "<meta name=\"description\" content=\"$(_esc(desc))\"/>")
    end
    if !isempty(strip(url))
        print(p, "<meta property=\"og:url\" content=\"$(_esc(url))\"/>",
              "<link rel=\"canonical\" href=\"$(_esc(url))\"/>")
    end
    if !isempty(strip(image))
        print(p, "<meta property=\"og:image\" content=\"$(_esc(image))\"/>",
              "<meta name=\"twitter:image\" content=\"$(_esc(image))\"/>")
    end
    print(p, "<meta name=\"twitter:card\" content=\"", isempty(strip(image)) ? "summary" : "summary_large_image", "\"/>",
          "<meta name=\"generator\" content=\"Kaimon Slate\"/>")
    return String(take!(p))
end

# The `<script type="importmap">` for a notebook's `@use` module declarations (JSON-encoded), or ""
# when there are none — injected into the exported page's <head> so its front-end JS resolves the
# same bare specifiers it did live.
function _export_importmap(imports)
    (imports === nothing || isempty(imports)) && return ""
    m = Dict("imports" => Dict{String,String}(String(k) => String(v) for (k, v) in imports))
    return string("<script type=\"importmap\">", JSON.json(m), "</script>")
end

# ── Third-party front-end libs in an export: CDN or fully inlined ─────────────────────────────────
# An exported page needs KaTeX (math), ECharts (live charts), dagre (graph-widget layout) and — when a web
# cell or component widget is present — Slate's Preact/htm/signals stack. Two modes:
#
#   • ONLINE (default) — emit CDN `<script src>`/`<link>` tags and CDN import-map targets. Small page; the
#     reader needs the network the moment they open it.
#   • OFFLINE (`offline=true`) — inline the bytes from the version-pinned vendor cache (`_vendor_file`, the
#     same files the live server serves), so the page carries ZERO `http(s)://` subresources and opens with
#     no network at all. Costs roughly a megabyte. This is what a viewer that blocks third-party script
#     fetches needs — a locked-down browser profile, a field laptop, an archival copy that must still
#     render correctly years after a CDN has moved on.
#
# Both modes resolve their URLs/versions from vendor.json, so an online export and an offline one load
# byte-identical libraries and a version bump flows through to every path at once.

# The CDN url a vendored file comes from: `base` with `{version}` substituted. `nothing` when the package
# isn't pinned. This is the single source of truth for the export's third-party urls — hardcoding them
# here is what let the export drift to a different major of dagre than the live app was running.
function _vendor_url(pkg::AbstractString, sub::AbstractString)
    man = try; JSON.parsefile(_VENDOR_JSON); catch; return nothing; end
    e = get(man, pkg, nothing)
    (e isa AbstractDict && haskey(e, "version") && haskey(e, "base")) || return nothing
    return replace(String(e["base"]), "{version}" => String(e["version"])) * String(sub)
end

_vendor_text(pkg, sub) = (p = _vendor_file(pkg, sub); p === nothing ? nothing : try; read(p, String); catch; nothing; end)
_vendor_bytes(pkg, sub) = (p = _vendor_file(pkg, sub); p === nothing ? nothing : try; read(p); catch; nothing; end)

# A vendored module as a `data:` URL for an import map, or `nothing` if it can't be resolved.
function _vendor_data_url(pkg, sub, mime = "text/javascript")
    b = _vendor_bytes(pkg, sub)
    b === nothing ? nothing : string("data:", mime, ";base64,", Base64.base64encode(b))
end

# `<script>` with the vendored body inlined. Falls back to the CDN tag when the file can't be resolved
# (cache never warmed AND no network at export time) — an offline export then degrades to the online
# behaviour for that one lib instead of emitting a page with a silently missing library.
function _lib_script(pkg, sub, offline::Bool; defer::Bool = false)
    url = _vendor_url(pkg, sub)
    if offline
        js = _vendor_text(pkg, sub)
        js === nothing || return string("<script>", replace(js, r"</script"i => "<\\/script"), "</script>")
    end
    url === nothing && return ""
    return string("<script", defer ? " defer" : "", " src=\"", url, "\"", _integrity_attrs(pkg, sub), "></script>")
end

# `integrity` (the hash vendor.lock.json records) and `crossorigin` for a CDN tag, so a browser loading an
# exported page refuses a file that isn't the one this version of Slate was built against.
function _integrity_attrs(pkg, sub)
    sri = _vendor_locked_sri(pkg, sub)
    sri === nothing ? "" : string(" integrity=\"", sri, "\" crossorigin=\"anonymous\"")
end

# KaTeX's stylesheet points at its fonts with relative `url(fonts/…)`, which is dead in a standalone file.
# Inline each woff2 as a data: URL and leave the woff/ttf entries that follow it alone: a browser takes the
# FIRST supported format in a `src:` list and never fetches the rest, and every browser that can run this
# page supports woff2 — so ~20 font files ride along instead of ~60.
const _KATEX_FONT_RE = r"url\(fonts/([A-Za-z0-9_.\-]+\.woff2)\)"

function _katex_css_inline()
    css = _vendor_text("katex", "katex.min.css")
    css === nothing && return nothing
    # Warm the whole font set CONCURRENTLY first. KaTeX references ~20 woff2 files and each is a separate
    # fetch on a cold cache; done one at a time that's a long serial stall on the export. `_vendor_file` is
    # itself lock-guarded and idempotent, so a parallel warm is safe, and each is bounded by its own
    # timeout — a CDN that's slow for one font can't hold up the rest.
    names = unique(m.captures[1] for m in eachmatch(_KATEX_FONT_RE, css))
    fonts = Dict{String,Union{Nothing,Vector{UInt8}}}()
    flock = ReentrantLock()
    @sync for name in names
        Threads.@spawn begin
            b = _vendor_bytes("katex", "fonts/" * name)
            lock(flock) do; fonts[name] = b; end
        end
    end
    return replace(css, _KATEX_FONT_RE => function (m)
        name = match(_KATEX_FONT_RE, m).captures[1]
        b = get(fonts, name, nothing)
        b === nothing ? m : string("url(data:font/woff2;base64,", Base64.base64encode(b), ")")
    end)
end

# ── Packing a data asset into a single-file export ───────────────────────────────────────────────────
# A packed numeric asset (`save_asset` of an array — a `@replay` table is the big one) is the only thing
# in an export whose size scales with what the author computed rather than with the page. It is also the
# most compressible: it is one dtype, laid out regularly, usually a smooth signal.
#
# Two reductions, both belonging HERE rather than where the data was produced. The live notebook has the
# real array and should draw it at full precision; only the frozen ARTIFACT trades accuracy for size, and
# doing it at export means the choice can change per export without re-running a cell or invalidating a
# memo entry.
#
#   • f64 → f32   — halves it. These arrays exist to be DRAWN; Float32 keeps ~7 significant digits, well
#                   past what a few thousand pixels or a hover readout can show.
#   • gzip        — typically another 2–4× on smooth numeric data, and it must come AFTER the narrowing
#                   (fewer distinct bytes compress better). Base64 then adds its unavoidable 4/3.
#
# `enc` tells the page it must inflate before reading; `Slate.asset` branches on it. Skipped when it does
# not pay — tiny buffers, or already-compressed bytes — so a page never inflates for nothing.
const _ASSET_GZIP_MIN = 4096   # below this the gzip header + base64 rounding erase the gain

_f64_to_f32_bytes(b::Vector{UInt8}) =
    Vector{UInt8}(reinterpret(UInt8, Float32.(reinterpret(Float64, b))))

# Returns (bytes, dtype, enc). `dtype`/`enc` are `nothing` when unchanged/absent.
function _pack_export_asset(spec::AbstractDict, bytes::Vector{UInt8}; narrow::Bool = true,
                            compress::Bool = true)
    dt = get(spec, "dtype", nothing)
    dt = dt === nothing ? nothing : String(dt)
    out = bytes
    newdt = nothing
    if narrow && dt == "f64" && length(out) % 8 == 0
        out = _f64_to_f32_bytes(out)
        newdt = "f32"
    end
    enc = nothing
    if compress && length(out) >= _ASSET_GZIP_MIN
        z = try; transcode(CodecZlib.GzipCompressor, out); catch; nothing; end
        # Only keep it if it actually won — an incompressible buffer would otherwise pay the base64 tax
        # on MORE bytes than it started with.
        if z !== nothing && length(z) < length(out)
            out = Vector{UInt8}(z)
            enc = "gzip"
        end
    end
    return (out, newdt, enc)
end

function _katex_css_tag(offline::Bool)
    if offline
        css = _katex_css_inline()
        css === nothing || return string("<style>", css, "</style>")
    end
    url = _vendor_url("katex", "katex.min.css")
    url === nothing ? "" : string("<link rel=\"stylesheet\" href=\"", url, "\"", _integrity_attrs("katex", "katex.min.css"), "/>")
end

# The full third-party `<head>` block for an export, in whichever mode.
function _thirdparty_head(offline::Bool; needs_echarts::Bool = true, needs_dagre::Bool = true)
    return string(
        _katex_css_tag(offline),
        _lib_script("katex", "katex.min.js", offline; defer = true),
        _lib_script("katex", "contrib/auto-render.min.js", offline; defer = true),
        # ECharts renders CLIENT-SIDE from the specs embedded below (real charts with data), instead of
        # freezing to a server snapshot that headless exports can't capture.
        needs_echarts ? _lib_script("echarts", "echarts.min.js", offline) : "",
        # Graph layout: a self-contained client widget mounted in a cell (the neuro/DAG canvas) carries its
        # own JS + initial payload inline and boots itself, but it needs `dagre` for layout — which the live
        # app loads globally and a standalone page otherwise lacks, so the widget bails (blank canvas). Load
        # it here (sync, before the body widget scripts run) so such widgets FUNCTION in the export.
        needs_dagre ? _lib_script("dagre", "dagre.min.js", offline) : "",
    )
end

# Which vendored libraries this page actually needs.
#
# Online these are `<script src>` tags and an unused one costs a tag; OFFLINE each is INLINED, so shipping
# one nothing uses is a megabyte of dead weight in a file whose whole purpose is being small enough to
# hand out. A Plotly-only notebook was carrying the entire ECharts bundle for zero charts.
#
# Detection is exact rather than heuristic, because a false negative is a broken page: ECharts is needed
# iff a cell emits an echart spec (`_echarts_specs`) or an interactive table (the enhancer draws sparkline
# columns through it), or front-end code calls the `echarts` global itself; dagre iff something on the page
# actually references it. Both libraries can be used directly from a package-vendored widget script or a
# web cell. KaTeX is always included: math appears in ordinary prose, detecting it means
# parsing markdown for delimiters, and at ~0.3 MB it is not what makes these files big.
function _page_libs(nb::LiveNotebook)
    ec = any(c -> exports_figures(c.kind) && (!isempty(_echarts_specs(c)) || !isempty(_table_specs(c))),
             nb.report.cells) ||
         any(e -> occursin("echarts", e.js), _frontend_scripts(nb)) ||
         any(c -> occursin("echarts", c.source), nb.report.cells)
    dg = any(e -> occursin("dagre", e.js), _frontend_scripts(nb)) ||
         any(c -> occursin("dagre", c.source), nb.report.cells)
    return (echarts = ec, dagre = dg)
end

# Slate's own vendored front-end stack (Preact/htm/signals) → import-map targets, so an EXPORTED web-cell
# fragment resolves the SAME bare specifiers it used live (`import { html } from "htm/preact"`,
# `@preact/signals`). Versions come from vendor.json (a bump flows through), and the CDN urls are the very
# files the live `/assets/vendor/*` cache is populated from — so live and export load byte-identical
# modules. The whole stack shares one Preact instance because each module imports the others by the SAME
# bare specifier, re-resolved through this map. Under `offline`, each target is the module inlined as a
# `data:` URL instead (bare specifiers inside those modules still resolve — an import map applies to
# data: modules too); any single module that can't be resolved keeps its CDN url.
function _slate_ui_imports(offline::Bool = false)
    subs = Dict{String,Tuple{String,String}}(
        "preact"               => ("preact", "dist/preact.mjs"),
        "preact/hooks"         => ("preact", "hooks/dist/hooks.mjs"),
        "@preact/signals-core" => ("signals-core", "dist/signals-core.module.js"),
        "@preact/signals"      => ("signals", "dist/signals.module.js"),
        "htm"                  => ("htm", "dist/htm.module.js"),
        "htm/preact"           => ("htm", "preact/index.module.js"),
    )
    out = Dict{String,String}()
    for (spec, (pkg, sub)) in subs
        target = offline ? _vendor_data_url(pkg, sub) : nothing
        target === nothing && (target = _vendor_url(pkg, sub))
        target === nothing && return Dict{String,String}()   # unpinned stack ⇒ emit no map at all
        out[spec] = target
    end
    return out
end

# The Slate widget SDK for an export: `@slate/widget` → the SDK module inlined as a data: URL, so a
# component widget's `import { registerComponent } from "@slate/widget"` resolves in a self-contained
# page (the SDK itself imports Preact/htm by bare specifier, re-resolved through the same map).
function _slate_widget_sdk_import()
    js = try
        read(joinpath(@__DIR__, "assets", "js", "slate-widget.js"), String)
    catch
        return Dict{String,String}()
    end
    return Dict{String,String}("@slate/widget" => "data:text/javascript;base64," * Base64.base64encode(js))
end

# The export's full importmap: the Slate UI stack (Preact/htm/signals) + the widget SDK are included when
# a web cell OR an ESM (component) front-end widget is present — they're what import those specifiers —
# MERGED UNDER the notebook's `@use` declarations (a `@use` wins on a key clash).
# ── Module imports (`@use` / `provide_import!`) in an OFFLINE export ──────────────────────────────
# Slate's own UI stack inlines from the version-pinned vendor cache, but a notebook's (or an
# extension's) module imports have no such manifest — so fetch each remote target once, cache it by url
# next to the vendor files, and inline it as a `data:` module. Without this an `offline` export still
# carried `https://…` import-map targets and needed the network on open, which is the one thing offline
# mode exists to prevent. A target that is already local passes through; one that can't be fetched keeps
# its remote url, degrading to online behaviour for that module rather than shipping a dead import —
# the same trade `_lib_script` makes for a library.
# A function, not a const: `_VENDOR_CACHE` lives in server_hub.jl and this must not depend on include order.
_import_cache_dir() = joinpath(_VENDOR_CACHE, "imports")

_is_remote_url(u::AbstractString) = startswith(u, "http://") || startswith(u, "https://")

function _fetch_import(url::AbstractString)
    dest = joinpath(_import_cache_dir(), string(hash(String(url)); base = 16) * ".mjs")
    isfile(dest) && return try; read(dest); catch; nothing; end
    return lock(_VENDOR_LOCK) do
        isfile(dest) && return try; read(dest); catch; nothing; end
        mkpath(dirname(dest))
        tmp = dest * ".part"
        try
            r = HTTP.get(String(url); redirect = true, retry = false, status_exception = true,
                         connect_timeout = 10, request_timeout = 60)
            write(tmp, r.body); mv(tmp, dest; force = true); r.body
        catch
            rm(tmp; force = true); nothing
        end
    end
end

# Inlining ONE fetched file is not enough. A CDN commonly answers with a small stub that re-exports the
# real module by relative path (esm.sh: `export * from "/pkg@1.2.3/es2022/pkg.bundle.mjs"`), and a
# relative specifier inside a `data:` module has no base to resolve against — so a naive inline yields a
# page that silently loads nothing. We therefore walk the module GRAPH: fetch, rewrite every specifier
# that needs a base into a nested `data:` module, and inline that too. BARE specifiers ("preact") are
# left alone — the page's own import map resolves those.
const _MOD_SPEC_PATS = (r"(?:^|[\s;}])(?:import|export)\b[^;'\"]*?\bfrom\s*[\"']([^\"']+)[\"']"m,
                        r"\bimport\s*\(\s*[\"']([^\"']+)[\"']\s*\)",
                        r"(?:^|[\s;}])import\s*[\"']([^\"']+)[\"']")

# An ESM CYCLE cannot be expressed as nested `data:` urls at all — each module must be fully encoded
# before whatever imports it, and a cycle has no such order — so the walk is depth-guarded and
# path-scoped. There is deliberately NO SIZE cap: an export that asked to be self-contained asked for
# whatever that costs, and a cap here silently produced a page that still needed the network.
const _IMPORT_MAX_DEPTH = 12

_needs_base(s::AbstractString) = startswith(s, "./") || startswith(s, "../") || startswith(s, "/") ||
                                 _is_remote_url(s)
_resolve_url(base, spec) = try; string(HTTP.URIs.resolvereference(base, spec)); catch; nothing; end

# Where the three modes differ, and nowhere else:
#   :cdn      — leave the remote url alone (the default; page stays small, reader needs the network)
#   :sibling  — write each module of the graph beside the page as `imports/<hash>.mjs`
#   :inline   — nest each module into its parent as a `data:` url (a single self-contained file)
# `:sibling` is the better offline form wherever a page can have neighbours: base64 costs 4/3 PER
# NESTING LEVEL and compounds, while flat files don't inflate at all, are cached per-module by the
# browser, and are shared by every page of a site.
_import_file_name(url::AbstractString) = string(hash(String(url)); base = 16) * ".mjs"

# `:inline` does NOT nest a child inside its parent. Nesting base64s a module once per level and again
# per path that reaches it, so a deep or diamond-shaped graph explodes — which is the whole reason an
# author would otherwise have to know to ask their CDN for a pre-bundled build. An import map can name
# ANY specifier, so instead every module is emitted ONCE, flat, under a synthetic bare specifier that
# the map resolves to its `data:` url; cross-module imports are rewritten to those specifiers. One
# base64 layer, shared modules stored once, and depth costs nothing — the same shape `:sibling` gets
# from real files, in a single file. (A bare specifier, not a `scheme:`-looking one: a specifier with a
# colon is parsed as a URL and would bypass the map.)
_import_mod_spec(url::AbstractString) = "@slate-mod/" * string(hash(String(url)); base = 16)

# One module of the graph, with every specifier that needs a base rewritten to its localized form.
# Returns the reference OTHER MODULES use for it — a sibling filename, or a synthetic bare specifier —
# or `nothing` if the graph can't be closed. `mods` collects what has to ship: sibling path => bytes,
# or specifier => data: url. `done` memoises a url, so a module reached twice is walked (and stored)
# once in BOTH modes.
function _localize_module(url::AbstractString, mode::Symbol, mods::AbstractDict,
                          done::AbstractDict, seen::Set{String}, depth::Int = 0)
    depth > _IMPORT_MAX_DEPTH && return nothing
    haskey(done, url) && return done[url]
    url in seen && return nothing                     # a cycle on THIS path
    bytes = _fetch_import(url)
    bytes === nothing && return nothing
    js = try; String(copy(bytes)); catch; return nothing; end
    push!(seen, url)
    try
        for pat in _MOD_SPEC_PATS, m in eachmatch(pat, js)
            spec = String(m.captures[1])
            _needs_base(spec) || continue
            target = _resolve_url(url, spec)
            target === nothing && return nothing
            child = _localize_module(target, mode, mods, done, seen, depth + 1)
            child === nothing && return nothing
            # A sibling child sits in the SAME directory as this module, so it's referenced relatively;
            # an inline child is already a bare specifier the import map resolves.
            ref = mode === :sibling ? "./" * child : child
            js = replace(js, "\"" * spec * "\"" => "\"" * ref * "\"")
            js = replace(js, "'" * spec * "'" => "'" * ref * "'")
        end
    finally
        delete!(seen, url)                            # path-scoped: a diamond is not a cycle
    end
    out = if mode === :sibling
        name = _import_file_name(url)
        mods[joinpath("imports", name)] = Vector{UInt8}(js)
        name
    else
        spec = _import_mod_spec(url)
        mods[spec] = string("data:text/javascript;base64,", Base64.base64encode(js))
        spec
    end
    done[url] = out
    return out
end

"""
Localize an import map for an export. `:cdn` passes remote urls through; the offline modes resolve
each one to bytes and REWRITE the whole module graph, because a CDN commonly answers with a stub that
re-exports by relative path — inlining just the entry file yields a page that silently loads nothing.

An import that can't be closed is an ERROR in an offline mode, not a warning: the export was asked to
stand alone, and quietly emitting a network-dependent page defers the failure to whoever opens it,
possibly years later.

`:inline` returns the entry specifiers PLUS one synthetic `@slate-mod/…` entry per module of the graph
(see `_import_mod_spec`); `:sibling` puts the modules in `files` and returns page-relative paths.
"""
function _localize_imports(imports::AbstractDict, mode::Symbol = :inline,
                           files::AbstractDict = Dict{String,Union{String,Vector{UInt8}}}())
    out = Dict{String,String}()
    done = Dict{String,String}()
    # `:inline` module bodies belong in the MAP, not in the page's sibling files.
    mods = mode === :sibling ? files : Dict{String,String}()
    for (spec, url) in imports
        s, u = String(spec), String(url)
        if mode === :cdn || !_is_remote_url(u)
            out[s] = u; continue                      # data:/relative target; `/ext-assets/` is repointed in `_export_importmap_for`
        end
        got = _localize_module(u, mode, mods, done, Set{String}())
        got === nothing && error("slate: this export cannot be made self-contained — module `$s` " *
                                 "($u) could not be resolved: it is unreachable, its graph contains " *
                                 "an import cycle, or it nests deeper than $_IMPORT_MAX_DEPTH. Export " *
                                 "without `offline` to load it from the network instead.")
        out[s] = mode === :sibling ? "imports/" * got : mods[got]
    end
    # The graph an export absorbed is otherwise invisible until someone notices the file size. A
    # package pulled in unbundled brings its whole dependency tree, which is legal and works — it is
    # just much bigger, and the author has no other way to find that out.
    isempty(done) || @info "slate export: module graph resolved" mode = mode modules = length(done) bytes = sum(length(v) for v in values(mods); init = 0)
    mode === :sibling || merge!(out, mods)            # every module reachable by its own specifier
    return out
end

# How an export resolves its module imports. Derived from the flags an export already carries — a
# single file has no siblings to point at, a published page does — with an explicit override for the
# one case the flags can't express: a SITE that deliberately wants CDN targets to keep the repo small.
function _import_mode(offline::Bool, inline_assets::Bool, override::Symbol = :auto)
    override === :auto || return override
    offline || return :cdn
    return inline_assets ? :inline : :sibling
end

# The import mode a SITE page will use, read off the kwargs it forwards to `export_html`. The assets
# are written before the page is rendered, so both halves have to reach the same answer independently
# — deriving it in one place is what keeps the files on disk and the map in the head agreeing. A site
# page is never a single file, hence `inline_assets = false`.
_site_import_mode(kwargs) =
    _import_mode(get(kwargs, :offline, false), false, get(kwargs, :imports, :auto))

# The module files a page must carry beside it (`:sibling` only) as `imports/<hash>.mjs => bytes`.
function _import_page_files(nb::LiveNotebook, mode::Symbol)
    mode === :sibling || return Dict{String,Union{String,Vector{UInt8}}}()
    files = Dict{String,Union{String,Vector{UInt8}}}()
    _localize_imports(_effective_imports(nb), mode, files)   # fetches are disk-cached, so this is cheap
    return files
end

# `inline` is the standalone flag (`inline_assets`), which the import mode alone does not carry: an
# online standalone page and an online site both resolve `:cdn`. `ext` is extra entries for vendored
# modules that cell HTML names (`_ext_asset_importmap`).
function _export_importmap_for(nb::LiveNotebook, offline::Bool = false, mode::Symbol = :auto;
                               inline::Bool = true, ext::AbstractDict = Dict{String,String}())
    usemap = _effective_imports(nb)                       # package `provide_import!`s under the notebook's `@use`
    m = mode === :auto ? (offline ? :inline : :cdn) : mode
    m === :cdn || (usemap = _localize_imports(usemap, m))
    # A `provide_import!` target on the live `/ext-assets/` route has no server behind it in an export.
    usemap = Dict{String,String}(String(k) => (v = String(u); !startswith(v, "/ext-assets/") ? v :
                                               inline ? _inline_ext_asset_urls(nb, v) : "." * v)
                                 for (k, u) in usemap)
    esm = _has_esm_frontend(nb)
    uimap = (esm || any(c -> c.kind == ReportEngine.WEB, nb.report.cells)) ? _slate_ui_imports(offline) : Dict{String,String}()
    sdk = esm ? _slate_widget_sdk_import() : Dict{String,String}()
    merged = merge(uimap, sdk, ext, usemap)
    return _export_importmap(isempty(merged) ? nothing : merged)
end

# ── A page's cells, written one at a time ─────────────────────────────────────────────────────────
# Everything a cell's HTML depends on that is decided for the notebook as a whole: which `@replay`
# sweeps shipped, the citation rewriter, the bind index for surfaced controls, and the collectors a
# cell adds to as it is written (charts to mount, geo maps to inline, media to hoist, replayed tables
# to wire). `export_html` writes every cell through one of these, and the docs bundle writes each cell
# into its own file through the same one — so there is one definition of what a cell looks like.
mutable struct _ExportCtx
    nb::LiveNotebook
    inline::Bool                          # standalone (inline everything) vs published siblings
    show_source::Bool
    outputs::String
    override::Bool                        # themed re-render of native figures
    palette::String
    titlecell::Any                        # the cell whose H1 was hoisted into the title block
    citectx::Any
    citekeys::Set{String}
    figidx::Any
    rw::Any                               # markdown body rewriter: citations + figure refs → HTML
    chain_marks::Any
    replay_assets::Any
    replay_table::Any
    replay_rows::Any
    replay_frozen::Vector{Dict{String,Any}}   # marks whose sweep failed: (control, cell, error)
    mediareg::Vector{Tuple{String,String,String}}
    media::Any                            # `mediareg` when media is hoisted (standalone), else `nothing`
    tablemarks::Vector{Dict{String,Any}}
    charts::Vector{Tuple{String,String}}  # (dom id, option JSON), mounted by the chart runtime
    geomaps::Dict{String,String}          # map name => local GeoJSON file (inline mode only)
    bind_by_name::Any
    surfaced_names::Any
    ext_mapped::Dict{String,String}       # `/ext-assets/` JS urls the page's import map carries (standalone)
    idprefix::String                      # prefix for generated DOM ids; "" on a single page
    toc::Union{Nothing,_ExportToc}        # the page's table of contents, or `nothing` when it has none
end

# Must be called with `nb.lock` held: it reads the report and evaluates the `@replay` sweeps.
function _export_ctx(nb::LiveNotebook; inline::Bool, show_source::Bool = true, outputs::String = "all",
                     override::Bool = false, palette::AbstractString = "midnight",
                     replay_stride::Integer = 1, replay_strides = nothing, idprefix::AbstractString = "",
                     ext_mapped::AbstractDict = Dict{String,String}(), toc::Bool = false)
    fm = report_frontmatter(nb.report)
    figidx = figure_index(nb.report)
    citectx = _md_cite_ctx(nb)
    citekeys = citectx === nothing ? Set{String}() : citectx.citekeys
    rw(s) = _rewrite_citations(s, citekeys; emit = citectx === nothing ? _cite_literal : citectx.emit_html,
                               figrefs = figidx.labels, figemit = _fig_text)
    # `@replay` marks are evaluated across their domains HERE and nowhere else. Their packed arrays
    # join the ordinary asset stream, so they narrow/compress/inline exactly like any other data.
    # A table whose control is a hop or more upstream carries no mark of its own; the graph is where
    # that connection lives, so it is composed into a sweep HERE, before the registry is read. Keyed
    # `<cell>#<n>` — the writer looks each table spec up as it emits it.
    chain_marks = _register_chain_sweeps!(nb)
    replay_assets, replay_table, replay_rows, replay_frozen = _replay_sweep_assets(nb; stride = replay_stride,
                                                                   strides = replay_strides)
    # Author-embedded video/audio hoisted out of the body (key, mime, base64) → the blob registry
    # emitted with the trailing scripts. Standalone only: a published page keeps its sibling file.
    mediareg = Tuple{String,String,String}[]
    media = inline ? mediareg : nothing
    # An interpolated ATTRIBUTE is finished per position here, and not while the body is written:
    # the routing table is emitted at the TOP of the body, so anything added to it later is added
    # after the page has already been told what shipped. The markdown is rendered a second time for
    # this, which is cheap and only happens for a cell that actually carries a prose mark.
    for c in nb.report.cells
        is_prose(c.kind) || continue
        pm = get(chain_marks, string("prose:", c.id), nothing)
        pm isa AbstractDict || continue
        sw = get(replay_table, String(get(pm, "id", "")), nothing)
        sw isa AbstractDict || continue
        sl = try
            _prose_attr_slots(markdown_html(_local_media(c.source, nb.id, _proj_root(nb)), c.interp),
                              get(sw, "values", nothing), _proj_root(nb); inline = inline, media = media)
        catch e
            @warn "@replay: could not resolve an interpolated attribute" cell = c.id exception = e
            Any[]
        end
        isempty(sl) || (sw["slots"] = sl)
    end
    # Built once for the whole notebook: a surfaced control is DECLARED somewhere else, so the cell
    # rendering it can't find the spec in its own `binds`.
    return _ExportCtx(nb, inline, show_source, outputs, override, String(palette), fm.titlecell,
                      citectx, citekeys, figidx, rw, chain_marks, replay_assets, replay_table,
                      replay_rows, replay_frozen, mediareg, media, Dict{String,Any}[], Tuple{String,String}[],
                      Dict{String,String}(), _bind_index(nb.report.cells),
                      _surfaced_names(nb.report.cells), Dict{String,String}(ext_mapped), String(idprefix),
                      toc ? _ExportToc(fm.title) : nothing)
end

# The page's data assets (`save_asset` blobs, `@replay` sweeps, web-cell modules) as registry entries
# `path => entry`, or `nothing` when the page has no asset runtime to set up. Inline mode packs each
# asset into the entry; sibling mode names a relative url and hands the bytes to `asset_sink` for the
# caller to write.
function _export_asset_entries(ctx::_ExportCtx; narrow::Bool = true, compress::Bool = true,
                               asset_sink::Union{Nothing,AbstractDict} = nothing)
    nb = ctx.nb
    sa = vcat(_page_save_assets(nb), ctx.replay_assets)
    wm = _web_asset_modules(nb)
    has_web = any(c -> occursin("@web", c.source) || occursin("Slate.runFragment", c.source), nb.report.cells)
    (has_web || !isempty(sa) || !isempty(wm)) || return nothing
    ents = Pair{String,Dict{String,Any}}[]
    for (spec, bytes) in sa
        e = Dict{String,Any}(copy(spec))
        if ctx.inline
            # Only the inlined path is packed: a served asset already rides HTTP's own compression, and
            # a published sibling stays a plain file anyone can read.
            b, dt, enc = _pack_export_asset(spec, bytes; narrow = narrow, compress = compress)
            dt === nothing || (e["dtype"] = dt)
            enc === nothing || (e["enc"] = enc)
            e["bytes"] = length(b)
            e["data"] = Base64.base64encode(b)
        else
            e["url"] = spec["path"]
            # Hand the bytes back so the caller can write the sibling this URL names.
            asset_sink === nothing || (asset_sink[String(spec["path"])] = bytes)
        end
        push!(ents, String(spec["path"]) => e)
    end
    # Standalone rewrites each module's relative imports to its dependencies' data URLs; a published
    # site keeps them as-is, since there the modules are page-local siblings and the browser resolves
    # `./x.js` against the entry module's own URL.
    wmi = ctx.inline ? _inline_js_modules(wm) : wm
    for (rel, bytes) in wm
        e = Dict{String,Any}("path" => rel, "name" => basename(rel), "mime" => "text/javascript")
        ctx.inline ? (e["data"] = Base64.base64encode(get(wmi, rel, bytes))) : (e["url"] = rel)
        push!(ents, String(rel) => e)
    end
    return ents
end

# The body-top `<script>` for a single page: the Slate shim, the asset registry, and the `@replay`
# routing table. Emitted at the TOP of <body> so a `@web` cell's inline <script> finds
# `Slate.runFragment`/`asset`/`assetUrl` already defined when it runs during body parse.
function _export_asset_head(ctx::_ExportCtx; kw...)
    ents = _export_asset_entries(ctx; kw...)
    ents === nothing && return ""
    return string("<script>", _export_asset_js(),
                  isempty(ents) ? "" :
                      string("Object.assign(window.__slateAssets,{",
                             join((string(JSON.json(p), ":", JSON.json(e)) for (p, e) in ents), ","), "});"),
                  # A figure's route names a SWEEP, not an asset — what shipped, and at what resolution,
                  # is this export's decision. Published here so the page can resolve one against the
                  # other; a route with no entry leaves its control disabled.
                  isempty(ctx.replay_table) ? "" :
                      string("window.__slateReplays=", JSON.json(ctx.replay_table), ";"),
                  "</script>")
end

# One cell's `<section>` (or figure caption) into `io`. Charts, maps, media and replayed tables the
# cell carries are added to `ctx` for the caller to mount.
function _export_cell_html!(io::IO, ctx::_ExportCtx, c::Cell)
    nb = ctx.nb
    root = _proj_root(nb)
    # Author-embedded media inlined or pointed at siblings, then `/ext-assets/` urls in the cell's HTML
    # repointed: page-local siblings, or the standalone page's import map and `data:` urls.
    embed(html) = _export_ext_asset_html(nb, _export_embed_html(html, root; inline = ctx.inline, media = ctx.media);
                                         inline = ctx.inline, mapped = ctx.ext_mapped)
    if is_prose(c.kind)
        # citations/refs + hoisted H1. Dropping the H1 drops whatever interpolations sat in it, and
        # `markdown_html` pairs the remaining ones positionally, so `c.interp` has to be advanced by
        # the same amount or the body renders the title's values.
        mdbody, mdbase = c.id == ctx.titlecell ? _body_after_hoisted_h1(c) : (c.source, 0)
        mdsrc = _local_media(ctx.rw(mdbody), nb.id, root)
        mdinterp = mdbase == 0 ? c.interp : c.interp[min(mdbase + 1, length(c.interp) + 1):end]
        if haskey(ctx.figidx.numbers, c.id)     # caption cell → numbered "Figure N." block
            print(io, "<figcaption class=\"exp-figcap\" id=\"fig-", _esc(c.id), "\"><b>Figure ",
                  ctx.figidx.numbers[c.id], ".</b> ", embed(markdown_html(mdsrc, mdinterp; caption = ctx.figidx.numbers[c.id])), "</figcaption>")
        else
            # A prose sweep is scoped to the cell it swept: the mark id goes on the section so the
            # client writes a position's strings into THIS cell's `.ival` spans and not into another
            # cell's, which are numbered from zero just the same.
            pm = get(ctx.chain_marks, string("prose:", c.id), nothing)
            pattr = pm isa AbstractDict ? string(" data-replay=\"", _esc(String(get(pm, "id", ""))), "\"") : ""
            mdhtml = _strip_attr_templates(embed(markdown_html(mdsrc, mdinterp)))
            ctx.toc === nothing || (mdhtml = _toc_anchor!(ctx.toc, mdhtml))
            print(io, "<section class=\"exp-md\"", pattr, ">", mdhtml, "</section>")
        end
        return nothing
    end
    print(io, "<section class=\"exp-code\">")
    # Show source only when the NOTEBOOK shows it: respect the global `?source=0` toggle, the per-cell
    # `hidecode` (🙈) flag, AND widget cells — `@bind` and `@web` — which render their widget, not a
    # code editor, in the browser, so the export matches what's on screen.
    (ctx.show_source && !(:hidecode in c.flags) && isempty(c.binds) && !_is_web_cell(c) && !isempty(strip(c.source))) &&
        print(io, "<pre class=\"exp-src\"><code>", _highlight_julia(c.source), "</code></pre>")
    # A `@bind` cell renders its CONTROL, matching what the live page shows in place of source — and
    # so does a cell that SURFACES one (`controls=` on its header), which is where an author put the
    # knob next to the figure it drives.
    print(io, _export_controls_html(c, ctx.bind_by_name, ctx.surfaced_names))
    if _outputs_any(ctx.outputs)
        # `figures`: only rich display (images/html/latex) — drop scalar text / stdout / errors.
        o = c.output
        # Themed OVERRIDE: a native figure re-rendered under the palette (raster) replaces the baked
        # image, so an exported page's Makie plots follow the picker like its ECharts do.
        themed = ctx.override ? _snapshot_fig(nb.id, c.id, ctx.palette; raster = true) : nothing
        if _outputs_text_ok(ctx.outputs)
            # Wrap so an author-embedded `/asset/` <img> in a code/web cell's HTML output is
            # inlined/rewritten like a markdown image (see `_export_embed_html`).
            themed === nothing ?
                print(io, "<div class=\"exp-out\">", embed(output_html(c)), "</div>") :
                print(io, "<div class=\"exp-out\">", _output_text_only_html(c),
                      "<div class=\"dispwrap\">", _themed_fig_html(themed[1], themed[2]), "</div></div>")
        elseif o !== nothing && !isempty(o.display)
            print(io, "<div class=\"exp-out\"><div class=\"dispwrap\">",
                  themed === nothing ? embed(ReportRender._render_chunks(o.display)) :
                                       _themed_fig_html(themed[1], themed[2]),
                  "</div></div>")
        end
        for (si, spec) in enumerate(_echarts_specs(c))   # embed each chart's spec → client renders it
            did = string(ctx.idprefix, "chart-", c.id, "-", si)
            # Geo maps: inline the GeoJSON (standalone) or repoint `registerMap` at the published
            # sibling asset (site). Only LOCAL Slate maps are handled; an external GeoJSON url is left
            # untouched (fetched at render time).
            for (nm, url) in _spec_geomaps(spec)
                _geo_map_file(url) === nothing && continue
                if ctx.inline
                    ctx.geomaps[nm] = _geo_map_file(url)
                else
                    _rewrite_geomap_url!(spec, url, _geo_asset_path(url))
                end
            end
            # Package-vendored libs a chart needs (echarts-gl): inline as data: (standalone) or repoint
            # at the page-local `ext-assets/…` sibling (site).
            _rewrite_requirescripts!(spec, nb; inline = ctx.inline)
            # Any OTHER vendored-asset url in the spec (a globe `baseTexture`, a graphic image).
            _rewrite_ext_asset_urls!(spec, nb; inline = ctx.inline)
            print(io, "<div class=\"exp-chart\" id=\"", did, "\" style=\"width:100%;height:", _chart_css_height(spec), "\"></div>")
            push!(ctx.charts, (did, JSON.json(spec)))
        end
        for (si, spec) in enumerate(_table_specs(c))
            # A replayed table — marked in its own cell, or composed from the graph — is written with
            # the UNION of its control's positions as its body, and the shipped order picks one of
            # them. A mark whose sweep did NOT resolve is stripped rather than emitted: the table
            # degrades to the ordinary static one, instead of carrying an attribute and a registration
            # nothing will ever drive.
            sub = _chain_marked(spec, ctx.chain_marks, c.id, si)
            mk = _table_replay_mark(sub)
            if mk isa AbstractDict
                if haskey(ctx.replay_table, String(get(mk, "id", "")))
                    push!(ctx.tablemarks, Dict{String,Any}("id" => String(mk["id"]),
                                                           "control" => String(get(mk, "control", ""))))
                    sub = _replay_base_spec(sub, ctx.replay_rows)
                else
                    sub = _unmarked_spec(sub)
                end
            end
            print(io, _export_table_html(sub))
        end
    end
    print(io, "</section>")
    return nothing
end

# The export-wide renderer, normalised. An unrecognised value means "leave each chart alone" rather
# than an error: this arrives from a query param, and a typo there should not fail an export that is
# otherwise fine.
_export_renderer(r::AbstractString) = (s = lowercase(strip(r)); s in ("canvas", "svg") ? s : "")

function export_html(nb::LiveNotebook; include_source::Bool = true,
                     theme::AbstractString = "dark", charttheme::AbstractString = "",
                     # Force every chart in THIS export to one renderer: "canvas", "svg", or ""
                     # (each chart keeps its own `renderer=`). An export-time output decision —
                     # SVG for print/archival crispness — not the reader-side escape hatch, which
                     # is `?renderer=` on the URL and outranks this.
                     renderer::AbstractString = "",
                     override::Bool = false, code::AbstractString = "normal",
                     outputs::AbstractString = "all", og_image::AbstractString = "",
                     og_url::AbstractString = "", og_type::AbstractString = "article",
                     runnable::Bool = false, embed_bundle::Bool = false, history::Bool = false,
                     memo_budget::Integer = typemax(Int), preview_budget::Integer = _PREVIEW_MAX_TOTAL,
                     inline_assets::Bool = true, width::Integer = 900, offline::Bool = false,
                     # How `@use` / `provide_import!` modules are resolved. `:auto` derives it from the
                     # two flags above — a single file has no siblings to point at, a published page
                     # does — which is right except for the one case they can't express: a SITE that
                     # deliberately wants CDN targets to keep the repo small. `:cdn` · `:sibling` ·
                     # `:inline` force it. Under an offline mode an unresolvable module FAILS the
                     # export rather than quietly leaving a page that still needs the network.
                     imports::Symbol = :auto,
                     # How an INLINED data asset is represented. Both apply ONLY to the single-file path
                     # — a published site writes its assets as plain sibling files, readable by anything.
                     # `compress_data` is the one with a compatibility cost: inflating uses the platform's
                     # DecompressionStream (Chrome 80+, Safari 16.4+, Firefox 113+), so a page destined
                     # for an old locked-down browser turns it off and pays the size instead.
                     compress_data::Bool = true, narrow_data::Bool = true,
                     # Ship every n-th position of each `@replay` control's domain. The resolution/size
                     # trade: a 100-position slider at `stride = 4` computes and carries a quarter as
                     # much, and the page snaps to what it has rather than offering positions with no
                     # data behind them.
                     replay_stride::Integer = 1, replay_strides = nothing,
                     # A dict to fill with where the page's bytes went, or `nothing` to not bother. An
                     # export is one number the author sees (a file size) made of parts they can each do
                     # something about — swap a vendored library, coarsen a replay, drop the runnable
                     # bundle — and without this attribution the only available reaction to a large file
                     # is to shrug at it. Measured from the real blocks, never estimated.
                     stats::Union{Nothing,AbstractDict} = nothing,
                     # Where a SITE's sibling data files come from. Under `inline_assets = false` the page
                     # references its data as plain neighbours (`data/…bin`) instead of carrying it, and
                     # something has to put those files on disk. The site builder cannot: a `@replay`
                     # sweep is evaluated HERE, inside the export, so it does not exist when the builder
                     # writes the assets it can see from the notebook. Passing a dict collects
                     # `path => bytes` for everything this page published as a sibling, for the caller to
                     # write beside `index.html`. Every `@replay` control on a published site rendered
                     # disabled without it — the page asked for a file nobody had written.
                     asset_sink::Union{Nothing,AbstractDict} = nothing,
                     credit::Bool = true, site_home::AbstractString = "", site_home_label::AbstractString = "",
                     # A reader-facing table of contents: a toggleable side panel built from the
                     # markdown headings, like the live notebook's Contents panel. Off by default,
                     # because it gives each heading an `id` and adds a fixed button to the page.
                     toc::Bool = false)
    _t_start = time()
    show_source = include_source && lowercase(String(code)) != "hidden"   # `code=hidden` ⇒ outputs only
    # One Slate palette drives the page chrome, code AND the client-rendered ECharts (they read its CSS
    # vars) — As-is uses the notebook's live palette (charttheme), Light/Dark force one. A themed OVERRIDE
    # also re-renders native (Makie) figures under it (raster, HTML-embeddable) — done BEFORE nb.lock
    # (worker round-trip), mirroring the PDF path.
    palette = _resolve_export_theme(isempty(strip(String(charttheme))) ? theme : charttheme)
    override && _warm_makie_figs!(nb; theme = palette, raster = true)
    # The import map is resolved BEFORE nb.lock, for the same reason the Makie warm above is: an
    # offline mode FETCHES each module and walks its graph, which is a network call per module and
    # can run to minutes on a cold cache. `nb.lock` guards the in-memory report, and holding it across
    # a blocking call is the teardown-deadlock hazard the protocol note in server.jl warns about — it
    # would stall the runner, the UI and every other reader of this notebook for the whole download.
    # Reads `report.meta`/`cells` off-lock exactly as `_warm_makie_figs!` does.
    # A cell that re-runs between this read and the body below can name a JS module the map lacks.
    # The body keeps that url as it is, so the import fails in the page; the next export carries it.
    #
    # `nb.assets` is filled at the end of a drain, so an export taken before the first one finishes sees
    # none of the vendored directories, and then NOTHING resolves: the import map is empty, so every JS
    # url is left live by the rule above and the page imports a route that does not exist. Pull the
    # manifest first. A kernel round-trip, so it belongs here with the Makie warm rather than under
    # `nb.lock`; `force` skips the route's throttle, and a kernel that cannot answer leaves the
    # directories as they are.
    _pull_ext_assets!(nb; force = true)
    extmap = inline_assets ? _ext_asset_importmap(nb, _html_ext_asset_urls(nb)) : Dict{String,String}()
    importmap_html = _export_importmap_for(nb, offline, _import_mode(offline, inline_assets, imports);
                                           inline = inline_assets, ext = extmap)
    lock(nb.lock) do
        fm0 = report_frontmatter(nb.report)
        title = _esc(fm0.title)
        ctx = _export_ctx(nb; inline = inline_assets, show_source = show_source, outputs = String(outputs),
                          override = override, palette = palette, ext_mapped = extmap,
                          replay_stride = replay_stride, replay_strides = replay_strides, toc = toc)
        # The BODY rewriter (`ctx.rw`) emits HTML citations that LINK to the References section; this
        # plain-text one is for places that can't take HTML — the OG/meta description below — so neither
        # ever shows a raw `[@key]`.
        citectx = ctx.citectx
        rwtext(s) = _rewrite_citations(s, ctx.citekeys; emit = citectx === nothing ? _cite_literal : citectx.emit,
                                       figrefs = ctx.figidx.labels, figemit = _fig_text)
        # `og_image`/`og_url` are absolute URLs (or a path relative to the page) supplied by the site
        # builder; the OG/Twitter tags let a hosted link unfurl into a rich card (see `_og_tags`).
        rawdesc = _first_words(rwtext(isempty(strip(fm0.abstract)) ? fm0.byline : fm0.abstract), 40)
        io = IOBuffer()
        # Slate shim + asset registry, emitted at the TOP of <body> so a `@web` cell's inline <script>
        # finds `Slate.runFragment`/`asset`/`assetUrl` (+ a populated `__slateAssets`) already defined
        # when it runs during body parse — otherwise the widget dies on "Slate is not defined".
        _asset_head = _export_asset_head(ctx; narrow = narrow_data, compress = compress_data,
                                         asset_sink = asset_sink)
        print(io, "<!DOCTYPE html><html lang=\"en\"><head><meta charset=\"UTF-8\"/>",
              "<meta name=\"viewport\" content=\"width=device-width, initial-scale=1.0\"/><title>", title, "</title>",
              # The page's import map → so an exported page's front-end JS resolves the same bare
              # specifiers it used live: the notebook's `@use` modules PLUS Slate's Preact/htm/signals
              # stack when a web cell uses it. Emitted in <head> before any body module runs.
              importmap_html,   # resolved off-lock above — see the note there
              _og_tags(; title = fm0.title, desc = rawdesc, image = og_image, url = og_url, type = og_type),
              # KaTeX + ECharts + dagre: CDN tags, or the bytes inlined from the vendor cache under
              # `offline` (a page that must open with no network at all). See `_thirdparty_head`.
              # Only what this page actually uses — offline these are INLINED, so an unused library is a
              # megabyte of dead weight rather than an unused tag.
              (let libs = _page_libs(nb)
                   _thirdparty_head(offline; needs_echarts = libs.echarts, needs_dagre = libs.dagre)
               end),
              "<style>", _export_css(palette, code, width; toc = toc), "</style></head><body>", _asset_head,
              _frontend_export_head(nb, inline_assets, compress_data))
        # The panel goes before the article, so its button comes first in the tab order. Its entries are
        # only known when the body is written, so the panel is put in at this offset at the end.
        tocpos = position(io)
        print(io, "<article class=\"export\">")
        # Role-tagged metadata → a title block at the top; the hoisted cells are dropped from the
        # body (mirrors the PDF/Typst export).
        fm = fm0
        # Sub-page back-nav: on a doc page inside a site, a "← <site>" link home (site_home is the
        # relative URL to the site root, e.g. "../"). Empty for standalone/home pages — no bar then.
        isempty(strip(site_home)) || print(io,
            "<nav class=\"exp-topnav\"><a href=\"", _esc(site_home), "\">← ",
            _esc(isempty(strip(site_home_label)) ? "Home" : site_home_label), "</a></nav>")
        print(io, "<header class=\"exp-titleblock\"", toc ? " id=\"exp-top\"" : "", "><h1 class=\"exp-title\">",
              _esc(fm.title), "</h1>")
        isempty(strip(fm.subtitle)) || print(io, "<div class=\"exp-subtitle\">", _esc(fm.subtitle), "</div>")
        isempty(strip(fm.byline)) || print(io, "<div class=\"exp-byline\">", _esc(fm.byline), "</div>")
        if !isempty(strip(fm.abstract))
            print(io, "<div class=\"exp-abstract\"><span class=\"exp-abslabel\">Abstract</span>",
                  _export_embed_html(markdown_html(_local_media(ctx.rw(fm.abstract), nb.id, _proj_root(nb)), CellOutput[]), _proj_root(nb);
                                     inline = inline_assets, media = ctx.media), "</div>")
        end
        runnable && print(io, "<div class=\"exp-run\"><button id=\"exp-run-btn\">▶ Run this notebook live</button></div>")
        print(io, "</header>")
        # Side-by-side rows (`column=N`): wrap a multi-cell run in a flex `.exp-row`. The visibility
        # predicate mirrors the per-cell skips below so the grouping matches what's actually emitted.
        rowopen, rowclose, _ = _column_row_brackets(nb.report.cells,
            c -> !(:collapsed in c.flags) && !(:docindex in c.flags) && !(c.id in fm.skip) &&
                 !(:bibliography in c.flags) && !(:notes in c.flags))
        for c in nb.report.cells
            renders(c.kind) || continue           # a cell a newer Slate wrote shows nothing
            # A collapsed (folded ▸) cell is tucked away entirely in the notebook — omit it from
            # the export too (both code and output), for markdown and code alike.
            (:collapsed in c.flags) && continue
            # `docindex` marks WHERE the site's document listing goes on a front-page (`home`) notebook.
            # Emit an empty marker here; the publish generator replaces it with the current card grid.
            if :docindex in c.flags
                print(io, "<div id=\"slate-docindex\"></div>")
                continue
            end
            c.id in fm.skip && continue              # hoisted into the title block above
            (:bibliography in c.flags) && continue   # raw BibTeX isn't shown (HTML has no CSL engine yet)
            # Speaker notes are addressed to the presenter, not the reader. The deck skips them and the
            # PDF gives them their own appendix; an HTML page had no such split and published them as
            # ordinary prose. Omitted rather than hidden in CSS — `display:none` still ships the text.
            (:notes in c.flags) && continue
            haskey(rowopen, c.id) && print(io, "<div class=\"exp-row\">")   # open a side-by-side row
            _export_cell_html!(io, ctx, c)
            c.id in rowclose && print(io, "</div>")   # close a side-by-side row
        end
        # What the cells collected, for the trailing scripts.
        charts, geomaps, tablemarks = ctx.charts, ctx.geomaps, ctx.tablemarks
        chain_marks, mediareg = ctx.chain_marks, ctx.mediareg
        # References — as HTML with per-entry `id="ref-<key>"` anchors, so the inline citation links
        # (emit_html) jump to them. (The raw BibTeX cell itself is skipped above.)
        refs = _html_references(citectx)
        ctx.toc === nothing || isempty(refs) || (refs = _toc_anchor!(ctx.toc, refs))
        isempty(refs) || print(io, "<section class=\"exp-md exp-refs\">", refs, "</section>")
        # The title alone is not worth a panel: a TOC needs at least one heading of the body.
        hastoc = ctx.toc !== nothing && length(ctx.toc.entries) > 1
        print(io, "</article>")
        # Page footer: an optional "← <site>" home link (sub-pages) + the "Published by Kaimon Slate"
        # credit. Full-width, outside the article column, on every exported page unless `credit=false`.
        if credit || !isempty(strip(site_home))
            print(io, "<footer class=\"exp-ft\">")
            isempty(strip(site_home)) || print(io, "<a class=\"exp-ft-home\" href=\"", _esc(site_home), "\">← ",
                _esc(isempty(strip(site_home_label)) ? "Home" : site_home_label), "</a>")
            credit && print(io, "<span class=\"exp-ft-credit\">Published by <a href=\"", _SLATE_CREDIT_URL,
                "\" target=\"_blank\" rel=\"noopener\">Kaimon Slate</a></span>")
            print(io, "</footer>")
        end
        # "Run this live" overlay. Two modes: SITE (sidecar run.jl + bundle next to index.html → a
        # copy-paste one-liner) and EMBED (single-file HTML → the bundle + run.jl ride inside the page and
        # are handed out as client-side Blob downloads, so nothing external is needed).
        bname = _bundle_filename(nb)                     # per-notebook bundle name (download + run.jl agree on it)
        if runnable
            print(io, "<div id=\"exp-run-bg\"><div class=\"exp-run-modal\">",
                  "<h2>Run this notebook live</h2>",
                  "<p>Get the full interactive notebook (with the AI agent) on your machine. Needs ",
                  "<a href=\"https://julialang.org/downloads/\" target=\"_blank\" rel=\"noopener\">Julia $(_min_julia_str())+</a>. ",
                  "The launch script installs Kaimon + KaimonSlate and starts the notebook (its exact environment is reconstructed from the bundle).</p>")
            if embed_bundle
                print(io, "<p><b>macOS / Linux</b> — download <b>run.jl</b> + the <b>bundle</b> into one folder, then <code>julia run.jl</code>:</p>",
                      "<div class=\"exp-run-row\" style=\"justify-content:flex-start\">",
                      "<button id=\"exp-run-dl\">⬇ run.jl</button><button id=\"exp-run-bundle\">⬇ notebook bundle</button></div>",
                      "<p><b>Windows</b> — also grab <b>run.bat</b> + <b>run.ps1</b> into that folder, then double-click <b>run.bat</b>:</p>",
                      "<div class=\"exp-run-row\" style=\"justify-content:flex-start\">",
                      "<button id=\"exp-run-bat\">⬇ run.bat</button><button id=\"exp-run-ps1\">⬇ run.ps1</button></div>")
            else
                print(io, "<p><b>One-liner</b> — <span id=\"exp-run-osname\">your platform</span> (paste into a terminal):</p>",
                      "<pre class=\"exp-run-cmd\"><code id=\"exp-run-oneliner\"></code></pre>",
                      "<p><a href=\"#\" id=\"exp-run-ostoggle\">Show the command for another OS ▾</a></p>",
                      "<div id=\"exp-run-osall\" style=\"display:none\">",
                      "<p><b>macOS / Linux</b> (bash):</p><pre class=\"exp-run-cmd\"><code id=\"exp-run-ol-bash\"></code></pre>",
                      "<p><b>Windows</b> (PowerShell):</p><pre class=\"exp-run-cmd\"><code id=\"exp-run-ol-ps\"></code></pre></div>",
                      "<p><b>Or</b> <a id=\"exp-run-dl\" download=\"", _SITE_RUNJL, "\">download run.jl</a> to inspect first, then <code>julia run.jl</code>. ",
                      "On Windows, grab <a id=\"exp-run-bat\" download=\"", _SITE_BAT, "\">run.bat</a> + <a id=\"exp-run-ps1\" download=\"", _SITE_PS1, "\">run.ps1</a> beside it and double-click run.bat. ",
                      "Just the env? <a id=\"exp-run-bundle\" download=\"", bname, "\">download the bundle</a>.</p>")
            end
            print(io, "<div class=\"exp-run-row\">",
                  embed_bundle ? "" : "<button id=\"exp-run-copy\">Copy one-liner</button>",
                  "<button id=\"exp-run-close\">Close</button></div></div></div>")
        end
        # ECharts: render each embedded spec client-side (real, interactive charts with data). The specs
        # are emitted as a JS array; a resize handler keeps them responsive.
        # The Slate shim + `save_asset`/`@asset`-module registry are emitted at the TOP of <body>
        # (see `_asset_head`), so a web cell finds them at parse time. Only the table + chart hydrators
        # ride here at the end (they run against the finished DOM).
        print(io, "<script>")
        print(io, _EXPORT_TABLE_JS)   # hydrate every `.exp-table` → sortable/filterable/paged + CSV (no server)
        print(io, _imgzoom_js())      # zoom/pan + full-window view for figure images, as on the live page
        print(io, _copymath_js())     # a copied formula gives its LaTeX source
        # …then let a `@replay`-marked table follow its control, using the hook each enhancer just
        # registered. Nothing is emitted for a notebook with no replayed table.
        isempty(tablemarks) || print(io, "var _slateTableMarks=", JSON.json(tablemarks), ";",
                                     _EXPORT_TABLE_REPLAY_JS)
        # …and the same for prose: a markdown cell's `{{ }}` following the control its numbers read.
        let pmarks = Any[m for (k, m) in chain_marks if startswith(String(k), "prose:")]
            isempty(pmarks) || print(io, "var _slateProseMarks=", JSON.json(pmarks), ";",
                                     _EXPORT_PROSE_REPLAY_JS)
        end
        # Author-embedded video/audio → blob: URLs (the bytes were hoisted out of the body above).
        isempty(mediareg) || print(io, "window.__slateMedia={",
            join((string(JSON.json(k), ":{\"mime\":", JSON.json(mime), ",\"b64\":", JSON.json(b64), "}")
                  for (k, mime, b64) in mediareg), ","), "};", _EXPORT_MEDIA_JS)
        if !isempty(charts)
            # Register the Slate ECharts theme from the page's CSS vars (the SAME brand palette as the
            # chrome) and render every embedded spec under it — so an exported page's charts match the
            # notebook + PDF instead of ECharts' generic 'dark'/default.
            # Geo-map GeoJSON inlined for a standalone page (name → GeoJSON; raw file bytes are already
            # valid JSON). Empty on a site export, where the map rides as an `assets/maps/` sibling and
            # `registerMap` (rewritten above) is fetched instead.
            mapsjs = isempty(geomaps) ? "{}" :
                     "{" * join((JSON.json(nm) * ":" * read(p, String) for (nm, p) in geomaps), ",") * "}"
            print(io, _EXPORT_ECHARTS_THEME_JS,
                  "var _slateMaps=", mapsjs, ";",
                  "var _slateCharts=[", join(("['" * id * "'," * opt * "]" for (id, opt) in charts), ","), "];",
                  # Export-wide renderer. Empty ⇒ each chart keeps its own `renderer=`; set ⇒ the
                  # whole export is forced to it (a vector export for print, say).
                  "window._slateExportRenderer=", JSON.json(_export_renderer(renderer)), ";",
                  # Register a chart's geo maps before its first paint: an inlined map (`_slateMaps`)
                  # registers synchronously, otherwise fetch the (rewritten) url. A registered/absent map
                  # resolves immediately, so a non-geo chart pays nothing.
                  _EXPORT_CHART_RUNTIME_JS, _EXPORT_CHART_BOOT_JS)
        end
        if runnable
            print(io, "(function(){var q=function(id){return document.getElementById(id);};",
                  "var bg=q('exp-run-bg');var show=function(v){if(bg)bg.style.display=v?'flex':'none';};",
                  "if(q('exp-run-btn'))q('exp-run-btn').onclick=function(){show(true);};",
                  "if(q('exp-run-close'))q('exp-run-close').onclick=function(){show(false);};",
                  "if(bg)bg.onclick=function(e){if(e.target===bg)show(false);};")
            if embed_bundle
                # The bundle + run.jl ride inside the page; the buttons hand them out as Blob downloads.
                # A notebook with no project env (in-process) can't be bundled → embed empty (button no-ops).
                runjl = _run_script(""; agent = true, bundle_name = bname)
                bundle_b64 = try; Base64.base64encode(export_standalone(nb; history = history, memo_budget = memo_budget, preview_budget = preview_budget)); catch; ""; end
                print(io, "var _rj=", JSON.json(runjl), ";var _rps1=", JSON.json(_run_ps1()), ";var _rbat=", JSON.json(_run_bat()), ";var _bb64=", JSON.json(bundle_b64), ";",
                      "var _save=function(name,blob){var u=URL.createObjectURL(blob),a=document.createElement('a');",
                      "a.href=u;a.download=name;document.body.appendChild(a);a.click();a.remove();URL.revokeObjectURL(u);};",
                      "if(q('exp-run-dl'))q('exp-run-dl').onclick=function(){_save(", JSON.json(_SITE_RUNJL), ",new Blob([_rj],{type:'text/plain'}));};",
                      "if(q('exp-run-ps1'))q('exp-run-ps1').onclick=function(){_save(", JSON.json(_SITE_PS1), ",new Blob([_rps1],{type:'text/plain'}));};",
                      "if(q('exp-run-bat'))q('exp-run-bat').onclick=function(){_save(", JSON.json(_SITE_BAT), ",new Blob([_rbat],{type:'text/plain'}));};",
                      "if(q('exp-run-bundle'))q('exp-run-bundle').onclick=function(){var bin=atob(_bb64),n=bin.length,arr=new Uint8Array(n);",
                      "for(var i=0;i<n;i++)arr[i]=bin.charCodeAt(i);_save(", JSON.json(bname), ",new Blob([arr],{type:'text/plain'}));};")
            else
                # SITE mode: sidecar files next to index.html; the one-liner is built from the page URL.
                # The one-liner downloads run.jl to a TEMP dir (no sibling bundle there), so we inject the
                # bundle's absolute URL — derived from location.href at click time — via SLATE_BUNDLE_URL
                # (which run.jl reads). This works for any HTTP-served page (local /sites/… or published)
                # without baking a URL we don't know at export time.
                print(io, "var base=location.href.replace(/[^/]*(\\?.*)?(#.*)?\$/,'');",
                      "var runjl=base+", JSON.json(_SITE_RUNJL), ";var bundle=base+", JSON.json(bname), ";",
                      "var runps1=base+", JSON.json(_SITE_PS1), ";var runbat=base+", JSON.json(_SITE_BAT), ";",
                      "var cmd=\"SLATE_BUNDLE_URL=\"+bundle+\" julia -e 'using Downloads; include(Downloads.download(\\\"\"+runjl+\"\\\"))'\";",
                      # PowerShell: $env: sets the var, single-quotes keep the julia -e string literal (no PS
                      # interpolation). The inner double-quotes MUST be backslash-escaped (\") — PowerShell strips
                      # bare " when handing the argument to native julia.exe, so an unescaped download("…") arrives
                      # at Julia unquoted and errors. (bash above is fine: it passes the literal " through.)
                      "var pscmd=\"\$env:SLATE_BUNDLE_URL='\"+bundle+\"'; julia -e 'using Downloads; include(Downloads.download(\\\\\\\"\"+runjl+\"\\\\\\\"))'\";",
                      # Detect the VIEWER's OS so we lead with the command their shell can actually run
                      # (the bash `VAR=val cmd` form is invalid in PowerShell, and vice-versa). userAgentData
                      # is the modern signal; platform/userAgent are the fallbacks. Only Windows-vs-not matters.
                      "var isWin=(navigator.userAgentData&&/Windows/i.test(navigator.userAgentData.platform))||/Win/i.test(navigator.platform||'')||/Windows/i.test(navigator.userAgent||'');",
                      "var primary=isWin?pscmd:cmd;",
                      "if(q('exp-run-oneliner'))q('exp-run-oneliner').textContent=primary;",
                      "if(q('exp-run-osname'))q('exp-run-osname').textContent=isWin?'Windows (PowerShell)':'macOS / Linux (bash)';",
                      "if(q('exp-run-ol-bash'))q('exp-run-ol-bash').textContent=cmd;",
                      "if(q('exp-run-ol-ps'))q('exp-run-ol-ps').textContent=pscmd;",
                      "if(q('exp-run-ostoggle'))q('exp-run-ostoggle').onclick=function(e){e.preventDefault();var d=q('exp-run-osall');var s=d.style.display==='none';d.style.display=s?'block':'none';this.textContent=s?'Hide other platforms ▴':'Show the command for another OS ▾';};",
                      "if(q('exp-run-dl'))q('exp-run-dl').href=runjl;if(q('exp-run-bundle'))q('exp-run-bundle').href=bundle;",
                      "if(q('exp-run-ps1'))q('exp-run-ps1').href=runps1;if(q('exp-run-bat'))q('exp-run-bat').href=runbat;",
                      "if(q('exp-run-copy'))q('exp-run-copy').onclick=function(){navigator.clipboard&&navigator.clipboard.writeText(primary);this.textContent='Copied ✓';};")
            end
            print(io, "})();")
        end
        print(io, "window.addEventListener('load',function(){",
              "if(window.renderMathInElement)renderMathInElement(document.body,{delimiters:[",
              "{left:'\$\$',right:'\$\$',display:true},{left:'\\\\[',right:'\\\\]',display:true},",
              "{left:'\$',right:'\$',display:false},{left:'\\\\(',right:'\\\\)',display:false}],",
              # don't math-render code listings / table cells (a literal $x$ in code)
              "ignoredClasses:['exp-src','exp-table'],throwOnError:false});});</script>")
        # A script of its own, so a fault in the panel cannot stop the math typesetting above.
        hastoc && print(io, "<script>", _EXPORT_TOC_JS, "</script>")
        print(io, "</body></html>")
        hastoc || return String(take!(io))
        page = take!(io)
        out = IOBuffer(sizehint = length(page) + 256 * length(ctx.toc.entries))
        write(out, view(page, 1:tocpos), _toc_html(ctx.toc), view(page, (tocpos + 1):length(page)))
        return String(take!(out))
    end
end

# ── Site publishing (a hosted web page: index.html + og-image.png) ────────────────────────────
# The FIRST figure in the notebook as PNG bytes (a display raster or a client-rendered chart's
# snapshot), or `nothing` if there is none / none captured.
# A cell counts as a FIGURE for social-preview purposes only when it actually produced a visual —
# a server-side raster (CairoMakie `image/png`), an interactive chart, or an animation. A plain
# text/value cell has none of these; its browser snapshot is just a picture of the printed output
# (e.g. a one-line string), which must NOT be mistaken for a figure when picking the og:image.
function _cell_has_og_figure(c::Cell)
    o = c.output
    o === nothing && return false
    any(ch -> ch.mime == "image/png", o.display) && return true
    isempty(o.echarts) || return true
    isempty(o.animations) || return true
    return false
end

function _first_figure_png(nb::LiveNotebook)
    for c in nb.report.cells
        exports_figures(c.kind) || continue
        (:collapsed in c.flags) && continue
        _cell_has_og_figure(c) || continue     # skip text/value cells — only real figures qualify
        img = cell_image(nb, c.id)
        img === nothing || return img
    end
    return nothing
end

# An explicit social-preview override: the first code cell tagged `thumbnail` (or `og`) supplies the
# og:image, whatever it renders — the author's manual choice wins over the automatic figure pick.
function _tagged_thumbnail_png(nb::LiveNotebook)
    for c in nb.report.cells
        exports_figures(c.kind) || continue
        (:thumbnail in c.flags || :og in c.flags) || continue
        img = cell_image(nb, c.id)
        img === nothing || return img
    end
    return nothing
end

# A generated OG title-card PNG (~1200×630) from the document metadata, rendered via the Typst binary
# (already a dependency for PDF export). `nothing` if Typst is unavailable or compilation fails.
function _title_card_png(nb::LiveNotebook)
    fm = report_frontmatter(nb.report)
    isempty(strip(fm.title)) && return nothing
    dir = mktempdir()
    try
        line(kind, s) = isempty(strip(s)) ? "" : kind * "[#" * s * "]\n"
        typ = string(
            "#set page(width: 1200pt, height: 630pt, margin: 72pt, fill: rgb(\"#0d1120\"))\n",
            "#set text(fill: rgb(\"#d4d8e8\"), font: (\"Libertinus Serif\", \"New Computer Modern\", \"DejaVu Serif\"))\n",
            "#align(center + horizon)[\n",
            "  #text(size: 52pt, weight: \"bold\", fill: white)[#", _typ_str(fm.title), "]\n",
            isempty(strip(fm.subtitle)) ? "" : "  #v(14pt)\n  #text(size: 28pt, fill: rgb(\"#9aa0c0\"))[#" * _typ_str(fm.subtitle) * "]\n",
            isempty(strip(fm.byline)) ? "" : "  #v(20pt)\n  #text(size: 20pt, fill: rgb(\"#6a7090\"))[#" * _typ_str(fm.byline) * "]\n",
            "  #v(28pt)\n  #line(length: 40%, stroke: 1pt + rgb(\"#2a2e40\"))\n",
            "  #v(10pt)\n  #text(size: 16pt, fill: rgb(\"#569cd6\"))[Kaimon Slate]\n",
            "]\n")
        write(joinpath(dir, "card.typ"), typ)
        png = joinpath(dir, "card.png")
        _typst_compile(joinpath(dir, "card.typ"), png)
        return isfile(png) ? read(png) : nothing
    catch
        return nothing
    finally
        rm(dir; recursive = true, force = true)
    end
end

"""
    og_image(nb) -> Vector{UInt8} | nothing

The social-preview image for the notebook. In priority order: the figure of a cell explicitly
tagged `thumbnail` (or `og`); else the first real figure in the notebook (a CairoMakie raster,
chart, or animation — never a snapshot of text/value output); else a generated title card; else
`nothing`. Used as the `og:image` for a published page.
"""
function og_image(nb::LiveNotebook)
    tagged = _tagged_thumbnail_png(nb)
    tagged === nothing || return tagged    # an explicit `thumbnail`/`og` tag wins outright
    fig = _first_figure_png(nb)
    fig === nothing || return fig          # a real figure short-circuits the (slow) title-card render
    return _title_card_png(nb)
end

# A published site can carry a runnable bundle so a viewer can run the notebook LIVE on their machine.
# These are the fixed filenames the site, `run.jl`, and the page overlay all agree on.
const _SITE_BUNDLE = "notebook.standalone.jl"   # generic fallback name (kept for back-compat / callers with no nb)
const _SITE_RUNJL = "run.jl"                     # the generated bootstrap script
const _SITE_PS1 = "run.ps1"                      # Windows launcher (PowerShell): runs run.jl
const _SITE_BAT = "run.bat"                      # Windows double-click launcher → run.ps1
const _SITE_SH = "run.sh"                        # macOS/Linux launcher: runs run.jl

# A per-notebook bundle filename so a downloaded/sidecar bundle is recognisable (e.g.
# `01_whispering_gallery.standalone.jl`, matching the `/export.standalone.jl` download). Same
# sanitisation as the export routes. `run.jl` reads THIS name beside it, so the two always agree.
_bundle_filename(nb::LiveNotebook) =
    replace(splitext(basename(nb.path))[1], r"[^A-Za-z0-9_.-]" => "_") * ".standalone.jl"

# The project root holding `srcdir`, when that is a working checkout rather than an installed
# package. Pkg unpacks a release into a read-only, content-addressed depot directory
# (`…/packages/<Name>/<slug>`), so "is it under a depot?" is the distinction that matters — a
# checkout anywhere else is something someone is editing, and an app exported from it should run
# against it. Returns "" for an installed package.
function _dev_checkout_path(srcdir::AbstractString)
    # `normpath` can leave a trailing separator here; strip it so the path compares and reads
    # cleanly. Both separators, since Windows leaves a backslash.
    root = try; rstrip(abspath(normpath(joinpath(srcdir, ".."))), ('/', '\\')); catch; return ""; end
    isempty(root) && return ""
    isfile(joinpath(root, "Project.toml")) || return ""
    # Is this inside a depot's `packages`? Compare with a trailing separator so `packages` cannot
    # match `packages-evil`, and on a common spelling: a native-separator path compared against a
    # `/`-suffixed prefix never matches on Windows, which would pass a depot package off as a
    # dev checkout.
    _cmp(x) = replace(rstrip(String(x), ('/', '\\')), '\\' => '/') * "/"
    for d in DEPOT_PATH
        p = try; abspath(joinpath(String(d), "packages")); catch; continue; end
        startswith(_cmp(root), _cmp(p)) && return ""
    end
    return root
end

# The oldest Julia an exported notebook or app can run on: KaimonSlate's own `[compat] julia` floor,
# which the launcher installs. Every launcher, guard and README states this one value.
const _MIN_JULIA = v"1.12"
_min_julia_str() = "$(_MIN_JULIA.major).$(_MIN_JULIA.minor)"

# The `run.jl` bootstrap. Installs Kaimon + KaimonSlate into a DEDICATED environment (never the user's
# default — avoids clobbering their setup), fetches the notebook's reproducible bundle, and serves it —
# the notebook's exact env reconstructs in a gate worker on open. Kaimon is REQUIRED, not optional: it
# provides the compute gate (`ConnectionManager`/`connect_tcp!`) that spawns + drives the worker; without
# `Main.Kaimon` the notebook would fall back to running cells in this bootstrap env (wrong packages). It
# also enables the in-notebook agent. `bundle_url` is where to fetch the bundle when there's no sibling.
# Discrete step functions so it's easy to extend/audit. Idempotent.
function _run_script(bundle_url::AbstractString; agent::Bool = true, bundle_name::AbstractString = _SITE_BUNDLE,
                     app::Bool = false, workbook::Bool = false,
                     appdefaults::AbstractDict = Dict{String,Any}(), port::Int = 0,
                     apptitle::AbstractString = "")
    SLATE = "https://github.com/kahliburke/KaimonSlate.jl"
    KAIMON = "https://github.com/kahliburke/Kaimon.jl"
    # An app exported from a DEV checkout has to run against that checkout. `_add_pkg` otherwise
    # prefers the registered release, which is the right default for a published notebook and wrong
    # here: a bundle exported from a working tree can depend on behaviour no release has yet, and the
    # failure surfaces as a MethodError deep in the launcher after several minutes of precompiling.
    # Baked as a DEFAULT, so `SLATE_KAIMONSLATE_PATH` still overrides it and a release build (the
    # source living under a package depot) bakes nothing at all and resolves normally.
    SLATEDEV = _dev_checkout_path(@__DIR__)
    agentnote = agent ? """
        println(""\"
        ┌ Kaimon is installed alongside KaimonSlate, so the in-notebook AI agent is available.
        └ See https://github.com/kahliburke/Kaimon.jl for standalone Kaimon usage.
        ""\")""" : ""
    return """
    #!/usr/bin/env julia
    # ── Run this Kaimon Slate notebook live on your machine ──────────────────────────────────────
    # Auto-generated. Installs Kaimon + KaimonSlate into a dedicated environment, gets this notebook's
    # reproducible bundle, and serves it — the notebook's exact environment reconstructs on open.
    # Re-runnable (idempotent). Prerequisite: Julia $(_min_julia_str())+ (juliaup / https://julialang.org/downloads).
    #
    # Steps are separate functions so this is easy to extend or audit.

    # A dedicated project env keeps this off your default environment.
    const ENVDIR = joinpath(first(DEPOT_PATH), "environments", "kaimonslate-run")

    # Make it active BEFORE the first `using`, so every package this script loads resolves in the
    # one environment. Activating after `using Pkg` instead means Pkg and Downloads are already
    # loaded at the DEFAULT environment's versions, and installing here resolves those same packages
    # differently — Julia then reports dozens of "precompiled but different versions are currently
    # loaded", which it can no longer fix, because loading has happened. `set_active_project` is
    # Base, so this costs no package load, and ENVDIR is only path arithmetic.
    mkpath(ENVDIR); Base.set_active_project(ENVDIR)
    using Pkg, Sockets, Downloads
$(app ? _run_app_help(apptitle, port > 0 ? port : _APP_DEFAULT_PORT) : "")
    # Don't auto-register into the user's Kaimon config — this is a self-contained standalone run.
    ENV["KAIMONSLATE_NO_AUTOREGISTER"] = "1"

    # The reproducible bundle: its filename (shipped beside this script), and — for the published-page
    # one-liner, which runs this script from a temp dir with no sibling — a URL to fetch it from.
    const BUNDLE_NAME = $(JSON.json(bundle_name))
    const BUNDLE_URL = get(() -> $(JSON.json(bundle_url)), ENV, "SLATE_BUNDLE_URL")

    # Pick a free TCP port (the default 8765 may already be taken, e.g. by a running Kaimon).
    function free_port()
        s = Sockets.listen(Sockets.localhost, 0); p = Int(Sockets.getsockname(s)[2]); close(s); return p
    end
    function ensure_julia()
        VERSION >= v"$(_min_julia_str())" || error("Julia $(_min_julia_str())+ required (found \$VERSION). See https://julialang.org/downloads")
    end

    # LibGit2 (Pkg's git transport) warns about credential attributes newer git sends that its parser
    # doesn't know ("Unknown git credential attribute … capability[]/state[]") — harmless noise. Drop
    # just those while installing; everything else logs normally.
    struct _QuietGit <: Base.CoreLogging.AbstractLogger; sink::Any; end
    Base.CoreLogging.min_enabled_level(l::_QuietGit) = Base.CoreLogging.min_enabled_level(l.sink)
    Base.CoreLogging.shouldlog(l::_QuietGit, a...) = Base.CoreLogging.shouldlog(l.sink, a...)
    Base.CoreLogging.catch_exceptions(l::_QuietGit) = Base.CoreLogging.catch_exceptions(l.sink)
    function Base.CoreLogging.handle_message(l::_QuietGit, lvl, msg, _mod, grp, id, file, line; kw...)
        occursin("git credential attribute", string(msg)) && return
        Base.CoreLogging.handle_message(l.sink, lvl, msg, _mod, grp, id, file, line; kw...)
    end

    # Install one package, always at its LATEST — never a pinned snapshot. Precedence:
    #   1. a LOCAL checkout via `env_path` (dev/testing, or a fork), if set;
    #   2. the registered RELEASE once the package is published (latest compatible) — detected by the
    #      UUID being reachable in a registry, so this SELF-SWITCHES at release with no edit here;
    #   3. until then, track `main` on GitHub. `rev="main"` is deliberate: a plain `Pkg.add(url=…)` on a
    #      package already pinned to an OLDER `main` commit is a no-op ("already satisfied") and never
    #      advances to the tip — pinning the branch re-resolves to the CURRENT tip each run.
    # `default_path` is a checkout baked in at EXPORT time — set when the exporting Slate was itself a
    # working checkout, so the app runs against the build that produced it. The env var still wins.
    # Quiet-git wraps LibGit2 noise.
    function _add_pkg(name, uuid, url, env_path; default_path = "")
        src = strip(get(ENV, env_path, default_path))
        # A baked path that has since moved is worse than useless — it would `develop` a dead
        # directory. Fall through to the normal resolution and say so.
        if !isempty(src) && !isdir(expanduser(String(src)))
            @warn "The \$name checkout this app was exported from is gone — resolving \$name normally" path = src
            src = ""
        end
        registered = try
            any(r -> haskey(r.pkgs, Base.UUID(uuid)), Pkg.Registry.reachable_registries())
        catch; false; end
        Base.CoreLogging.with_logger(_QuietGit(Base.CoreLogging.current_logger())) do
            if !isempty(src)
                @info "Using a local \$name checkout" path = src
                Pkg.develop(path = expanduser(String(src)))
            elseif registered
                Pkg.add(Pkg.PackageSpec(name = name, uuid = uuid))     # registered → latest release
            else
                Pkg.add(url = url, rev = "main")                        # unregistered → track the branch tip
            end
        end
    end

    function install_packages()
        @info "Installing Kaimon + KaimonSlate into \$ENVDIR (first run compiles — this can take several minutes)…"
        Pkg.activate(ENVDIR)   # already the active project (set before the first `using`); this re-asserts it
        # Kaimon FIRST: it provides the compute gate the notebook's env reconstructs through (and the
        # agent). KaimonSlate second — both want HTTP 2, so they co-resolve into one env.
        _add_pkg("Kaimon", "d3856c55-31fd-4246-b7e8-380411123c01", "$KAIMON", "SLATE_KAIMON_PATH")
        Pkg.compat("Kaimon", "2")    # any 2.x; the resolver never settles on a 1.x to satisfy something else
        _add_pkg("KaimonSlate", "f7b954f5-0334-4562-ac21-b005218ce1da", "$SLATE", "SLATE_KAIMONSLATE_PATH";
                 default_path = raw"$SLATEDEV")
        # ENVDIR persists across runs, and `add` on a package the env already holds is "already
        # satisfied", so the first resolve would stick. Update the whole env: a per-package update
        # keeps every other entry at its locked version, which holds the package back as soon as its
        # newer releases need a newer dependency. Nothing else lives in this env, so there is nothing
        # to preserve.
        Base.CoreLogging.with_logger(_QuietGit(Base.CoreLogging.current_logger())) do
            try; Pkg.update(); catch e
                @warn "Could not update to the latest releases — continuing with the installed versions" exception = e
            end
        end
    end

    # Prefer the bundle shipped NEXT TO this script (extracted site tarball, or downloaded alongside
    # run.jl); only reach out to BUNDLE_URL when there's no sibling (the published-page one-liner).
    function fetch_bundle()
        sib = joinpath(@__DIR__, BUNDLE_NAME)
        isfile(sib) && return sib
        startswith(BUNDLE_URL, "http") ||
            error("Bundle \$BUNDLE_NAME not found next to run.jl, and no download URL is set. " *
                  "Put \$BUNDLE_NAME in this folder (download it from the page) and re-run.")
        # A TEMP dir, never `pwd()`. The download is a transient input that gets expanded into the
        # install directory — leaving it in whatever folder the one-liner was run from drops a second
        # real notebook `.jl` there, and the expanded copy inherits its document id, so the two read as
        # one document in two places and the reader is asked to split a copy they never made.
        dst = joinpath(mktempdir(; prefix = "slate-bundle-"), BUNDLE_NAME)
        @info "Downloading the notebook bundle" BUNDLE_URL
        Downloads.download(BUNDLE_URL, dst)
        return dst
    end

    function setup()
        ensure_julia()
        install_packages()
        nb = fetch_bundle()
        $agentnote
        return nb
    end

    # Where to set this notebook up on your machine. A full-history bundle expands to a real GIT
    # CHECKOUT (branch & PR with matching commits); a source-only bundle to a plain project. Setting
    # SLATE_INSTALL_DIR skips the prompt (non-interactive). '-' runs it once from a throwaway cache.
    function choose_install_dir()
        pre = strip(get(ENV, "SLATE_INSTALL_DIR", ""))
        isempty(pre) || return String(pre)
        stem = endswith(BUNDLE_NAME, ".standalone.jl") ? BUNDLE_NAME[1:end-14] : first(splitext(BUNDLE_NAME))
        default = joinpath(pwd(), stem)
        print("\\nWhere should I set up this notebook?\\n  [", default, "]  ",
              "(Enter = accept · type a path · '-' = run once, don't keep files): ")
        flush(stdout)
        ans = try; strip(readline()); catch; ""; end
        ans == "-" && return ""
        isempty(ans) ? default : abspath(expanduser(String(ans)))
    end

    # An APP does not ask. "Where should I set this up?" is a question for someone who downloaded a
    # notebook to a temp dir; for an app the folder you are standing in IS the distribution, so the
    # answer is already known. Asking anyway would be worse than noise: a prompt blocks on stdin,
    # which makes the app impossible to start unattended — no systemd unit, no container, no
    # `nohup ./run.sh &`. It expands beside the launcher (a dot-dir, so re-exporting over this
    # folder never mixes bundle files with expanded ones). SLATE_INSTALL_DIR still overrides.
    function app_install_dir()
        pre = strip(get(ENV, "SLATE_INSTALL_DIR", ""))
        isempty(pre) || return abspath(expanduser(String(pre)))
        return joinpath(@__DIR__, ".app")
    end

    # `using` + serve run at TOP LEVEL (not inside a function): the world age advances between
    # top-level statements, so the just-loaded `KaimonSlate` binding is visible for the serve call.
    const NB = setup()
    let dir = $(app ? "app_install_dir()" : "choose_install_dir()")
        isempty(dir) || (ENV["SLATE_INSTALL_DIR"] = dir; println("→ Setting up in ", dir))
        # Keep THIS run's Slate state — prefs/secrets, the publish ledger, local site builds — OFF the
        # machine-global homes (~/.config, ~/.local/share, ~/.cache under kaimonslate), so a standalone
        # never reads or clobbers a Kaimon extension's (or another standalone's) secrets/ledger/cache.
        # A real install keeps it under the notebook's OWN folder (self-contained + portable; delete the
        # folder → gone); a throwaway ('-') run uses a temp home so it leaves no trace. Because every run
        # gets its own home, multiple standalone hubs can run at once. An explicit KAIMONSLATE_HOME wins.
        if get(ENV, "KAIMONSLATE_HOME", "") == "" && get(ENV, "KAIMONSLATE_CONFIG_HOME", "") == ""
            ENV["KAIMONSLATE_HOME"] = isempty(dir) ? mktempdir(; prefix = "kaimonslate-run-") :
                                                     joinpath(dir, ".kaimonslate")
        end
        # …and the same for KAIMON's cache, which is a separate home and the one that actually leaks.
        # A worker's gate announces itself by dropping a session-metadata file into `<cache>/kaimon/sock`,
        # and a Kaimon running on this machine WATCHES that directory and connects to every local gate it
        # finds there. So on a machine that also runs Kaimon, it adopts THIS run's workers: two clients
        # on one gate, and the hub's calls to its own worker start timing out — which reads as workers
        # "failing" and being respawned, while the worker is healthy and idle throughout.
        #
        # Pointing the cache at this run's own folder announces its gates where nothing else is
        # watching. A throwaway run gets a temp dir, so it still leaves no trace. An explicitly-set
        # XDG_CACHE_HOME / LOCALAPPDATA wins, exactly as with the home above.
        #
        # Note WHERE: beside the install dir, never inside it. `dir` is where the bundle is about to
        # be reconstructed, and that refuses to extract into a non-empty directory which isn't already
        # a Slate install (it must not clobber someone's folder). The cache is populated as soon as
        # the hub touches its history — before the notebook is opened, hence before extraction — so a
        # cache under `dir` makes the install dir non-empty and fails the run with a message about
        # SLATE_INSTALL_DIR that points nowhere near the cause. This folder holds the launcher, so
        # the state stays self-contained: delete the folder and it's all gone.
        let cachevar = Sys.iswindows() ? "LOCALAPPDATA" : "XDG_CACHE_HOME"
            if get(ENV, cachevar, "") == ""
                ENV[cachevar] = isempty(dir) ? mktempdir(; prefix = "kaimonslate-cache-") :
                                               joinpath(@__DIR__, ".cache")
            end
        end
        # A notebook can place cells on a REGION — a named compute target. The name travels in the
        # notebook, the host does not, and the isolated home above has no registry, so seed it from
        # the definitions carried beside this launcher. Only when the home has none of its own, so an
        # operator who configures a region there (pointing the app at their own machine) always wins.
        let src = joinpath(@__DIR__, "regions.json")
            cfg = get(ENV, "KAIMONSLATE_CONFIG_HOME", "")
            isempty(cfg) && (h = get(ENV, "KAIMONSLATE_HOME", ""); cfg = isempty(h) ? "" : joinpath(h, "config"))
            if isfile(src) && !isempty(cfg) && !isfile(joinpath(cfg, "regions.json"))
                try; mkpath(cfg); cp(src, joinpath(cfg, "regions.json")); catch e
                    println("! could not seed region definitions: ", e)
                end
            end
        end
    end
    $(app ? _run_app_bind(port) :
            "port = something(tryparse(Int, get(ENV, \"SLATE_PORT\", \"\")), free_port())\n    host = \"127.0.0.1\"")
    println("Starting the notebook server (first run compiles the environment)…")
    # We only need Kaimon as the compute-gate CLIENT (it spawns/drives the notebook's worker) — pure
    # code, no services. Its __init__ would auto-start a gate SERVER if a kaimon.toml [gate] / KAIMON_GATE_*
    # env is configured (a non-issue on a fresh machine, but a port clash if the viewer already runs
    # Kaimon) — a non-tcp mode makes that auto-serve early-return.
    get(ENV, "KAIMON_GATE_MODE", "") == "" && (ENV["KAIMON_GATE_MODE"] = "off")
    # And don't fire the agent doc-index background service just to VIEW a notebook (it would harvest the
    # whole package doc set). The in-notebook agent can still index on demand.
    get(ENV, "KAIMONSLATE_NO_AUTOINDEX", "") == "" && (ENV["KAIMONSLATE_NO_AUTOINDEX"] = "1")
    # Don't auto-open a browser. Land in the terminal with b/p/q keys instead, so you open in YOUR
    # browser — set SLATE_BROWSER (e.g. "Google Chrome") to override the OS default — and choose whether
    # to go live (b) or just preview the stored render (p). Explicit b/p key opens ignore this flag.
    get(ENV, "KAIMONSLATE_NO_OPEN", "") == "" && (ENV["KAIMONSLATE_NO_OPEN"] = "1")
    import Kaimon        # defines Main.Kaimon → the compute gate that spawns the worker + reconstructs the env
    using KaimonSlate
$(app ? _run_serve_app(appdefaults; workbook = workbook) : _run_serve_notebook())
    """
end

# The serve call at the tail of `run.jl`, in each of the two postures. Split out so the difference
# between "someone is opening a notebook" and "this machine is running an application" is one thing
# you can read side by side, rather than a flag threaded through a 150-line string.

_run_serve_notebook() = """
    # serve_notebook blocks; once the hub answers HTTP it prints a framed banner with the URL + keys.
    # `inactive=true`: open as a static preview (no worker/precompile) until you press `b` to go live.
    KaimonSlate.serve_notebook(NB; port = port, inactive = true)"""

# Default port for an exported app. Deliberately NOT 8765: that is the Slate extension's port, and
# an app is very likely to be started on a machine where someone also runs Slate — colliding by
# default would make the first launch fail for a reason nobody could guess.
const _APP_DEFAULT_PORT = 7373

# `--help`, emitted at the very TOP of an app's `run.jl` — before the install step, so asking what
# this thing does doesn't first spend several minutes precompiling an environment to answer.
#
# Someone handed this folder has no other way to find out what it is or how to point it at a
# different address; the alternative is reading a generated Julia script, which is not a reasonable
# thing to ask. So it names the app, the flags, the env equivalents for a unit file, and the two
# facts that surprise people: the first run is slow, and there is no login.
function _run_app_help(title::AbstractString, port::Int)
    name = isempty(strip(String(title))) ? "A Kaimon Slate app" : strip(String(title))
    return """
    if !isempty(ARGS) && any(a -> a in ("--help", "-h", "help"), ARGS)
        println(\"\"\"
    $name — a Kaimon Slate app

      ./run.sh [options]        macOS / Linux
      julia run.jl [options]    any platform   ·   Windows: double-click run.bat

    Options
      --host <addr>  address to bind. Default 0.0.0.0 — reachable from your whole
                     network. Use 127.0.0.1 to keep it to this machine.
      --port <n>     port to serve on. Default $port.
      --help         this message.

    Environment (same meanings — for a service unit or a container)
      SLATE_HOST, SLATE_PORT
      SLATE_ALLOWED_HOSTS  extra names people will type in the browser (a DNS alias,
                           a proxy). This machine's own names are already admitted.
      SLATE_INSTALL_DIR    where to unpack the app. Default: .app beside this file.
      SLATE_BROWSER        which browser to open (e.g. "Google Chrome").

    Good to know
      The FIRST run installs and precompiles the environment — several minutes is
      normal. Later starts are fast.
      Nothing waits for input, so this runs unattended: systemd, docker, nohup.
      Once it is up, /status reports worker health, uptime, failures and logs.
      There is NO login. Anyone who can reach the port can use the app and read its
      results.
    \"\"\")
        exit(0)
    end
    """
end

# Where an app binds, from (in precedence order) the command line, the environment, then the
# export-time default. Both `--host/--port` and SLATE_HOST/SLATE_PORT are accepted: a shell alias
# or a systemd unit reaches for flags, a container reaches for env, and neither should have to
# translate. Emitted into `run.jl`; `run.sh`/`run.ps1` forward their arguments through.
function _run_app_bind(port::Int)
    dflt = port > 0 ? port : _APP_DEFAULT_PORT
    return """
    # ── Where to listen ──────────────────────────────────────────────────────────────────────────
    #   ./run.sh --host 0.0.0.0 --port $dflt        (flags)
    #   SLATE_HOST=0.0.0.0 SLATE_PORT=$dflt ./run.sh   (environment)
    function _arg(flag, envvar, dflt)
        i = findfirst(==(flag), ARGS)
        (i !== nothing && i < length(ARGS)) && return ARGS[i + 1]
        v = strip(get(ENV, envvar, ""))
        return isempty(v) ? dflt : String(v)
    end
    host = _arg("--host", "SLATE_HOST", "0.0.0.0")
    port = something(tryparse(Int, _arg("--port", "SLATE_PORT", "$dflt")), $dflt)
    # Binding beyond loopback means the app is meant to be reached BY NAME, and Slate's origin
    # guard pins the Host header to loopback plus the bind address — so `http://labpc:$dflt` would
    # be refused with a bare 403 that looks like the app is broken. Binding wide is an explicit
    # statement of intent, so admit this machine's own names automatically; SLATE_ALLOWED_HOSTS
    # adds any others (a DNS alias, a reverse proxy's name).
    if host != "127.0.0.1" && host != "localhost"
        allowed_hosts = String[gethostname(), host]
        for ip in try; Sockets.getipaddrs(); catch; []; end
            push!(allowed_hosts, string(ip))
        end
        extra = strip(get(ENV, "SLATE_ALLOWED_HOSTS", ""))
        isempty(extra) || push!(allowed_hosts, String(extra))
        ENV["KAIMONSLATE_ALLOWED_HOSTS"] = join(unique(filter(!isempty, allowed_hosts)), ",")
    end"""
end

function _run_serve_app(appdefaults::AbstractDict; workbook::Bool = false)
    defs = join(("\"" * String(k) * "\" => " * JSON.json(v) for (k, v) in appdefaults), ", ")
    return """
    # APP MODE. This process serves the notebook as an application: the reading view (prose, results,
    # figures and live controls — no code, no cell chrome) with the authoring API refused server-side.
    # See KaimonSlate's server_app.jl for exactly what that does and does not guarantee — in
    # particular there is NO authentication, so anything that can reach this port can drive the app.
    #
    # `inactive=false` (the default) so the environment precompiles and the worker warms up NOW,
    # while the operator is still watching the terminal — rather than making the first visitor wait
    # several minutes behind a "launch" button they were never told about.
    #
    # Nothing below blocks on stdin, so this runs unattended — a systemd unit, a container, or
    # `nohup ./run.sh &` all work. Stop it with Ctrl-C, `q` (when there IS a terminal), or a
    # SIGTERM from whatever supervises it.
    #
    # Operator page: http://<host>:\$port/status — worker vitals, uptime, recent failures, logs.
    #
    # NOTE the default bind is 0.0.0.0 — reachable from the network, which is what a shared lab
    # machine is for, and which also means there is NOTHING between the network and this app: it
    # has no login. Anyone who can reach the port can drive it and read its results. Bind
    # `--host 127.0.0.1` to keep it to this machine.
$(workbook ? """
    # The exercises as the author shipped them, for the Reset button. The bundle EXPANDS into
    # `.app/`, so the copy that travels beside this launcher is nowhere near the notebook the hub
    # ends up serving — name it explicitly rather than making the server guess at the layout.
    let orig = filter(f -> endswith(f, ".original"), readdir(@__DIR__; join = true))
        isempty(orig) || (ENV["SLATE_WORKBOOK_ORIGINAL"] = first(orig))
    end
""" : "")
    KaimonSlate.serve_notebook(NB; port = port, host = host, app = true,$(workbook ? "\n                               workbook = true," : "")
                               appdefaults = Dict{String,Any}($defs))"""
end

# The Windows launcher (`run.ps1`). PowerShell is the modern Windows shell, so it holds the launch
# logic: it checks Julia is on PATH (guiding to juliaup if not — it does NOT install Julia) and runs
# the sibling `run.jl`, which does the real work (install Kaimon + KaimonSlate, fetch the bundle,
# serve). Nothing per-notebook lives here — `run.jl` already knows the bundle name — so this is a
# fixed script. Run it via the `run.bat` double-click launcher, or right-click → "Run with PowerShell".
function _run_ps1()
    return """
    #!/usr/bin/env pwsh
    # ── Run this Kaimon Slate notebook live (Windows / PowerShell) ───────────────────────────────
    # Auto-generated. Runs the sibling $(_SITE_RUNJL), which installs Kaimon + KaimonSlate into a
    # dedicated environment, fetches this notebook's reproducible bundle, and serves it — the
    # notebook's exact environment reconstructs on open. Prerequisite: Julia $(_min_julia_str())+ (juliaup /
    # https://julialang.org/downloads). Double-click $(_SITE_BAT), or right-click this file →
    # "Run with PowerShell".
    \$ErrorActionPreference = "Stop"
    Set-Location -Path \$PSScriptRoot
    # Keep the window open on exit so a message is readable — UNLESS run.bat launched us (it pauses
    # itself, so we'd otherwise double-prompt). The bat sets SLATE_LAUNCHED_BY_BAT before calling.
    function Hold { if (-not \$env:SLATE_LAUNCHED_BY_BAT) { Read-Host "`nPress Enter to close" } }
    if (-not (Get-Command julia -ErrorAction SilentlyContinue)) {
        Write-Host "Julia was not found on your PATH." -ForegroundColor Yellow
        Write-Host "Install it from https://julialang.org/downloads/  (or run:  winget install julia )"
        Hold; exit 1
    }
    julia --startup-file=no (Join-Path \$PSScriptRoot "$(_SITE_RUNJL)") @args   # forward --host/--port through
    Hold
    """
end

# The Windows double-click launcher (`run.bat`). `.bat`/`.cmd` is the only script Windows runs on a
# double-click without a security prompt; a `.ps1` double-click opens an editor, and a downloaded
# `.ps1` is blocked by the default ExecutionPolicy. So this two-line launcher just invokes `run.ps1`
# with a per-invocation Bypass (affects only this process — nothing system-wide is changed). CRLF
# line endings so cmd.exe parses it cleanly. Kept trivial on purpose — all logic lives in run.ps1.
function _run_bat()
    return join([
        "@echo off",
        "rem Double-click launcher for $(_SITE_PS1). PowerShell holds the launch logic; this only",
        "rem exists so a double-click runs it (a .ps1 double-click opens an editor, not runs).",
        "set SLATE_LAUNCHED_BY_BAT=1",
        "powershell -NoProfile -ExecutionPolicy Bypass -File \"%~dp0$(_SITE_PS1)\"",
        "rem Backstop: keep the window open even if PowerShell itself was blocked from running the",
        "rem script (e.g. locked-down machine), so the error is readable rather than flashing shut.",
        "pause",
    ], "\r\n") * "\r\n"
end

# The Unix launcher (`run.sh`). The Windows pair above had no peer on macOS/Linux, which is the
# wrong way round for the deployment this is actually for — a lab machine is likelier Linux than
# Windows, and "run this folder" should not require knowing that the entry point is a `.jl`.
# Same shape as run.ps1: check Julia is on PATH (guide to juliaup if not — it does NOT install
# Julia), then hand off to run.jl, which does the real work. Written executable by the exporter.
# The banner's one or two `printf` lines. Built here rather than as a shell conditional because the
# condition is known at EXPORT time — a generated `if [ -n "a Kaimon Slate app" ]` is a test that can
# only ever pass, i.e. dead code shipped to whoever reads the launcher. Both values are printf
# ARGUMENTS, never part of a format string, so a `%` in a title stays a `%`.
# The caller places this at the template's indent; continuation lines carry their own (2 spaces, to
# match the generated file inside its `if` block).
function _sh_banner(name::AbstractString, subtitle::AbstractString)
    line(style, text) = "printf '  %s▍%s %s%s%s\\n' \"\$A\" \"\$R\" \"$style\" \"$text\" \"\$R\""
    out = line("\$B", name)
    isempty(subtitle) || (out *= "\n  " * line("\$D", subtitle))
    return out
end

function _run_sh(title::AbstractString = "")
    # The second line says what this thing IS, which is worth a line when the first line is the app's
    # own name — and is pure noise when the app has no name and the first line already said it.
    named = !isempty(strip(String(title)))
    name = named ? strip(String(title)) : "Kaimon Slate app"
    # Emitted as a shell variable rather than interpolated into the template: a conditional LINE would
    # have to carry its own indentation through `"""` dedenting, and gets it wrong.
    subtitle = named ? "a Kaimon Slate app" : ""
    return """
    #!/usr/bin/env bash
    # ── Run this Kaimon Slate app ────────────────────────────────────────────────────────────────
    # Auto-generated. Runs the sibling $(_SITE_RUNJL), which installs Kaimon + KaimonSlate into a
    # dedicated environment, reconstructs this notebook's exact packages, and serves it.
    # Prerequisite: Julia $(_min_julia_str())+ (https://julialang.org/downloads or juliaup).
    #
    #   ./$(_SITE_SH)                              # run it (binds 0.0.0.0 — the whole network)
    #   ./$(_SITE_SH) --port 9000                  # a specific port
    #   ./$(_SITE_SH) --host 127.0.0.1             # this machine only
    #   ./$(_SITE_SH) --help                       # every option
    # SLATE_HOST / SLATE_PORT work too, for a unit file or a container.
    set -euo pipefail
    cd "\$(dirname "\${BASH_SOURCE[0]}")"

    # Colour only when it can actually be seen: a real terminal, a terminal that understands it,
    # and no NO_COLOR (https://no-color.org). Piped into a file or a log collector — which is
    # exactly where an unattended deployment sends this — it stays plain text, because escape
    # codes in a log are worse than no colour at all.
    if [ -t 1 ] && [ -z "\${NO_COLOR:-}" ] && [ "\${TERM:-dumb}" != "dumb" ]; then
      A=\$'\\033[38;5;117m'; B=\$'\\033[1m'; D=\$'\\033[2m'; W=\$'\\033[38;5;215m'; R=\$'\\033[0m'
    else
      A=''; B=''; D=''; W=''; R=''
    fi

    # `run.jl` prints its own help, so don't stack a banner on top of it.
    show_banner=1
    for a in "\$@"; do
      case "\$a" in --help|-h|help) show_banner=0 ;; esac
    done

    if [ "\$show_banner" = 1 ]; then
      printf '\\n'
      $(_sh_banner(name, subtitle))
      printf '\\n'
    fi

    if ! command -v julia >/dev/null 2>&1; then
      printf '  %s✗ Julia was not found on your PATH.%s\\n' "\$W" "\$R"
      printf '    %sInstall it from https://julialang.org/downloads/%s\\n' "\$D" "\$R"
      printf '    %sor:  curl -fsSL https://install.julialang.org | sh%s\\n\\n' "\$D" "\$R"
      exit 1
    fi

    if [ "\$show_banner" = 1 ]; then
      printf '  %sstarting — the first run installs and precompiles the environment,%s\\n' "\$D" "\$R"
      printf '  %swhich can take several minutes. Later starts are fast.%s\\n\\n' "\$D" "\$R"
    fi

    # No startup file: packages it loads (Revise, say) come from the default env, ahead of the app's.
    exec julia --startup-file=no "$(_SITE_RUNJL)" "\$@"
    """
end

"""
    export_gist(nb; kwargs...) -> NamedTuple

Create a **secret** GitHub gist holding this notebook's self-contained HTML export, via the
authenticated `gh` CLI. `kwargs` are the `export_html` options (theme/charttheme/override/code/
outputs/**width**/include_source). The gist carries the `<slug>.html` page plus a `README.md` that
signposts it as a downloadable HTML page (a raw gist shows source, not the rendered page). Returns
`(; ok, url, preview, raw, curl, error)` — `preview` renders it via gistpreview.github.io, `raw` is
the file's raw URL, `curl` a ready-to-share download one-liner. Best-effort and never throws: a
missing/unauthenticated `gh` comes back as `ok=false` with a human-readable `error`.
"""
function export_gist(nb::LiveNotebook; kwargs...)
    fail(e) = (; ok = false, url = "", preview = "", raw = "", curl = "", error = e)
    gh = Sys.which("gh")
    gh === nothing && return fail("`gh` CLI not found on PATH")
    success(pipeline(`$gh auth status`; stdout = devnull, stderr = devnull)) ||
        return fail("`gh` is not authenticated — run `gh auth login`")
    html = export_html(nb; kwargs...)
    base = _slugify(splitext(basename(nb.path))[1]); isempty(base) && (base = "notebook")
    fname = base * ".html"
    title = strip(report_frontmatter(nb.report).title); isempty(title) && (title = base)
    desc = "Slate HTML export — $title (open via gistpreview.github.io, or download the raw .html)"
    readme = """
    # $title — Slate HTML export

    A **self-contained HTML page** (`$fname`) exported from a Kaimon Slate notebook — figures embedded,
    math via KaTeX. It's meant to be **viewed as a page**, not read as source:

    - **View rendered** — open this gist through <https://gistpreview.github.io/>.
    - **Download** — save the **Raw** `$fname` and open it in a browser (a `curl` one-liner is shared alongside).
    """
    dir = mktempdir()
    try
        write(joinpath(dir, fname), html)
        write(joinpath(dir, "README.md"), readme)
        out = IOBuffer(); err = IOBuffer()
        # `gh gist create` is SECRET by default (no `--public`); it prints the gist URL to stdout.
        ok = try
            run(pipeline(`$gh gist create $(joinpath(dir, fname)) $(joinpath(dir, "README.md")) -d $desc`;
                         stdout = out, stderr = err)); true
        catch; false; end
        url = strip(String(take!(out)))
        if !ok || isempty(url)
            e = strip(String(take!(err)))
            return fail(isempty(e) ? "`gh gist create` failed" : e)
        end
        id = String(last(split(rstrip(url, '/'), '/')))   # …/<user>/<id> → the id renders via gistpreview
        # Authoritative raw URL from the API → a shareable download command.
        raw = try
            strip(String(read(pipeline(`$gh api gists/$id --jq $(".files[\"$fname\"].raw_url")`; stderr = devnull))))
        catch; ""; end
        curl = isempty(raw) ? "" : "curl -L $raw -o $fname"
        return (; ok = true, url = String(url), preview = "https://gistpreview.github.io/?" * id,
                raw = String(raw), curl = curl, error = "")
    finally
        rm(dir; recursive = true, force = true)
    end
end

# Write the runnable bundle + launchers into `dir` so the page's "Run this live" overlay finds them as
# siblings: the reproducible `notebook.standalone.jl`, the `run.jl` bootstrap, and the Windows
# run.ps1/run.bat launchers (run.bat double-click → run.ps1 → run.jl). `base_url` (the page's eventual
# address) is baked into run.jl's bundle fetch when known; else "" ⇒ run.jl reads the sibling bundle.
# Shared by the single-page (`_build_site_dir!`) and per-doc (`_build_doc!`) builders.
function _write_runnable_bundle!(dir::AbstractString, nb::LiveNotebook; base_url::AbstractString = "",
                                 agent::Bool = true, history::Bool = false)
    bname = _bundle_filename(nb)
    write(joinpath(dir, bname), export_standalone(nb; history = history))
    burl = isempty(strip(base_url)) ? "" : rstrip(String(base_url), '/') * "/" * bname
    write(joinpath(dir, _SITE_RUNJL), _run_script(burl; agent = agent, bundle_name = bname))
    write(joinpath(dir, _SITE_PS1), _run_ps1())
    write(joinpath(dir, _SITE_BAT), _run_bat())
    return dir
end

# ── Exporting an APP ─────────────────────────────────────────────────────────────────────────────

# The bundle filename for an APP, which also becomes the served id — so it is what a reader sees in
# the URL (`/n/band-deconvolution`) and what the folder is recognised by.
#
# A notebook bundle is named after its FILE, which is right when the artifact is "this notebook":
# you went looking for `app.jl` and you get `app.standalone.jl`. It is wrong for a deployed app,
# where the file is an implementation detail nobody chose and half the notebooks in the world are
# called `app.jl` — a reader landing on `/n/app_standalone` learns nothing. So an app is named for
# what it IS: the explicit `title`, else the document's own title (its `role=title` cell), and only
# as a last resort the filename.
function _app_bundle_filename(nb::LiveNotebook, title::AbstractString = "")
    # `report_frontmatter`, not `report.title`: the latter defaults to the FILENAME, so a notebook
    # called `app.jl` titled "Band Deconvolution" would still have shipped as `app.standalone.jl`.
    # The frontmatter reads the `role=title` cell (or the first H1) — the document's real title.
    t = isempty(strip(String(title))) ?
        (try; strip(report_frontmatter(nb.report).title); catch; ""; end) : strip(String(title))
    # Guard the fallback: when there is no title cell the frontmatter hands back `report.title`,
    # which IS the filename — fine as a last resort, but it must not look like a real choice.
    slug = lowercase(replace(String(t), r"[^A-Za-z0-9]+" => "-"))
    slug = strip(slug, '-')
    # Untitled (or a title that slugs to nothing) → the notebook's own filename stem. NOT
    # `_bundle_filename`, which appends `.standalone` — the whole point here is that an app's file
    # never carries that suffix, and this branch is exactly where it would sneak back in.
    isempty(slug) && (slug = lowercase(replace(first(splitext(basename(nb.path))), r"[^A-Za-z0-9]+" => "-")))
    slug = strip(slug, '-')
    isempty(slug) && (slug = "app")
    # Plain `<title>.jl`, NOT `<title>.standalone.jl`. The suffix marks a bundle you were handed on
    # its own and have to recognise; here the file lives inside the app's folder next to its
    # launcher, so it names nothing a reader needs. It DOES leak: the served id comes from the
    # filename, so `.standalone` reached the URL (`/n/band_deconvolution_standalone`) and every
    # place the notebook is named. Detection is by CONTENT (`_has_bundle` reads the footer), never
    # by extension, so dropping the suffix costs nothing.
    return first(slug, 60) * ".jl"
end

#
# The deployable form of a notebook that is meant to be USED rather than read: a folder you copy to
# whichever machine is going to run it. It reuses the standalone bundle wholesale — the notebook's
# exact environment, its locked results, its data — and differs only in the `run.jl` it ships, which
# serves in app mode instead of opening the authoring UI.
#
# Nothing here is a separate export format. An app IS the standalone bundle; "app" is a posture the
# launcher takes, which is why upgrading a deployed app is `export_app` again over the same folder.

"""
    export_app(nb, dir; appdefaults=Dict(), port=0, agent=false, history=false) -> String

Write a self-contained **application** for `nb` into `dir` (created if absent), and return `dir`.

The folder holds the notebook's reproducible bundle plus launchers. Running `julia run.jl` inside
it — here, or on any machine you copy it to, needing only Julia 1.12+ — installs the environment,
reconstructs the notebook's exact packages, and serves it as an app: prose, results, figures and
live controls, with the authoring API refused server-side. Windows users double-click `run.bat`.

`appdefaults` sets the presentation a visitor gets before expressing a preference of their own
(build it with [`app_defaults`](@ref)). `port` pins the port (0 = pick a free one; `SLATE_PORT`
overrides at run time). `agent=false` by default — an app's readers are not authoring, so the
in-notebook agent is off unless you ask for it.

**What ships**: by default the project's git-TRACKED files — the right default, since it carries
the source and leaves out build output, scratch and stray artifacts. `include` names extra
project-relative files or directories to carry anyway. Reach for it when part of the app is
deliberately untracked: reference data under the notebook's `datadir()` is git-ignored *by
construction* (that directory self-ignores so a stray database is never committed), so an app whose
samples live there arrives unable to load them —

    export_app(nb, dir; include = ["assets/spectra"])

A project with **no commits** has no tracked files at all, so the bundle falls back to a partial
copy; `export_app` warns when it sees that, because the result looks fine until it is deployed.

There is **no authentication**. Anything that can reach the port can drive the app and read its
results; treat "who can reach this port" as the entire access-control story.
"""
function export_app(nb::LiveNotebook, dir::AbstractString; appdefaults::AbstractDict = Dict{String,Any}(),
                    port::Integer = 0, agent::Bool = false, history::Bool = false,
                    workbook::Bool = false, include = String[], title::AbstractString = "")
    d = abspath(String(dir))
    mkpath(d)
    bname = _app_bundle_filename(nb, title)
    _warn_untracked_project(nb)
    write(joinpath(d, bname), export_standalone(nb; history = history, include = include))
    apptitle = isempty(strip(String(title))) ?
        (try; strip(report_frontmatter(nb.report).title); catch; ""; end) : strip(String(title))
    # A workbook saves the student's answers over the notebook it ships, so the exercises as the
    # author wrote them have to survive somewhere else — this copy is what the Reset button reads
    # (`_workbook_stub_path`). Dotfile-named so it doesn't read as a second notebook to open.
    # Reset reads only cell sources from it, so it is the plain notebook text, without the bundle,
    # memo results or preview the shipped copy carries.
    workbook && write(joinpath(d, "." * bname * ".original"), serialize_report(nb.report))
    write(joinpath(d, _SITE_RUNJL), _run_script(""; agent = agent, bundle_name = bname,
                                                app = true, workbook = workbook,
                                                appdefaults = appdefaults, port = Int(port),
                                                apptitle = apptitle))
    write(joinpath(d, _SITE_PS1), _run_ps1())
    write(joinpath(d, _SITE_BAT), _run_bat())
    sh = joinpath(d, _SITE_SH)
    write(sh, _run_sh(apptitle))
    # Executable, or `./run.sh` fails with "permission denied" and the launcher may as well not
    # exist — the whole point is that the folder runs without knowing what's inside it.
    Sys.isunix() && (try; chmod(sh, 0o755); catch; end)
    write(joinpath(d, "README.md"), _app_readme(nb, bname, Int(port)))
    _write_app_regions(nb, d)
    return d
end

# The region definitions this notebook's cells actually reference, written beside the launcher for
# `run.jl` to seed into the app's own config home. Without them a `region=` cell has a name and no
# host: the app can't place it and the cell never runs.
#
# Only the regions the notebook USES, and only ones that resolve here — an app carries what it needs
# and nothing else. Note this puts the host in the folder: an app that runs cells elsewhere names
# where, so `export_app` says so rather than embedding it silently.
function _write_app_regions(nb::LiveNotebook, dir::AbstractString)
    names = String[]
    for d in (try; _regions_json(nb); catch; Any[]; end)
        get(d, "defined", false) === true && push!(names, String(get(d, "name", "")))
    end
    used = unique!(filter(!isempty, names))
    isempty(used) && return nothing
    defs = Any[]
    for n in used
        r = ReportEngine.region_get(n)
        r === nothing && continue
        push!(defs, ReportEngine._region_to_dict(r))
    end
    isempty(defs) && return nothing
    write(joinpath(dir, "regions.json"), JSON.json(defs, 2))
    hosts = unique!(String[String(get(d, "host", "")) for d in defs])
    @info "slate: the app carries $(length(defs)) region definition(s) so its region cells can run — \
           this names the host(s) in the exported folder" regions = used hosts = filter(!isempty, hosts)
    return nothing
end

# A bundle ships the project's git-TRACKED files, so a project with no commits has NOTHING to
# track and falls back to a partial copy — source and metadata, but not the rest of the tree. The
# export still succeeds and the folder still looks right; it fails only once deployed, as missing
# files at run time. That is exactly the failure worth a word up front.
function _untracked_project(nb::LiveNotebook)
    root = _proj_root(nb)
    (isempty(root) || !isdir(joinpath(root, ".git"))) && return false
    Sys.which("git") === nothing && return false
    n = try
        length(split(read(pipeline(`git -C $root ls-files -z`; stderr = devnull), String), '\0'; keepempty = false))
    catch; return false; end
    return n == 0
end

function _warn_untracked_project(nb::LiveNotebook)
    root = _proj_root(nb)
    _untracked_project(nb) && @warn """
        This project has no committed files, so the app bundle carries only a partial copy of it \
        (an export ships the repo's TRACKED files). Commit the project, or name what else the app \
        needs with `include=[…]` — otherwise the app will start and then fail on missing files.""" project = root
    _warn_unshipped_includes(nb)
    return nothing
end

# A source file the package `include`s but the bundle does not carry. `_untracked_project` catches
# the whole-repo case (nothing committed at all); this catches the far likelier one — a repo with
# commits where ONE source file was never `git add`ed. The package then cannot load on the target
# machine, so the app dies in `Pkg.instantiate` with a SystemError naming a path inside the install,
# minutes after an export that reported success. Nothing about the exported folder looks wrong.
#
# Only `include("literal")` is resolved: a computed include can't be known here, and guessing would
# produce false alarms about files that are fine.
const _INCLUDE_LITERAL = r"""\binclude\(\s*"([^"]+)"\s*\)"""
function _unshipped_includes(root::AbstractString, shipped::AbstractSet{String})
    missing_files = String[]
    srcdir = joinpath(root, "src")
    isdir(srcdir) || return missing_files
    # `shipped` comes from `git ls-files`, which emits forward slashes on every platform, while
    # `relpath` returns the native separator. Without this nothing matches on Windows, every file
    # is skipped, and the check reports no gaps at all.
    _slash(p) = replace(String(p), '\\' => '/')
    for f in readdir(srcdir; join = true)
        (isfile(f) && endswith(f, ".jl")) || continue
        # Only inspect files that ship — an unshipped file's own includes are moot.
        rel = _slash(relpath(f, root))
        rel in shipped || continue
        body = try; read(f, String); catch; continue; end
        for m in eachmatch(_INCLUDE_LITERAL, body)
            inc = String(m.captures[1])
            endswith(inc, ".jl") || (inc *= ".jl")
            target = _slash(relpath(normpath(joinpath(dirname(f), inc)), root))
            (target in shipped || isabspath(inc)) && continue
            isfile(joinpath(root, target)) || continue      # already broken in the source; not ours to report
            push!(missing_files, target)
        end
    end
    return unique!(missing_files)
end

function _warn_unshipped_includes(nb::LiveNotebook)
    root = _proj_root(nb)
    (isempty(root) || !isdir(joinpath(root, ".git")) || Sys.which("git") === nothing) && return nothing
    shipped = try
        Set(String[s for s in split(read(pipeline(`git -C $root ls-files -z`; stderr = devnull), String), '\0';
                                    keepempty = false)])
    catch; return nothing; end
    isempty(shipped) && return nothing              # the no-commits case already warned above
    miss = _unshipped_includes(root, shipped)
    isempty(miss) && return nothing
    @warn """
        The app will not start: this project's source `include`s files the bundle does not carry, so \
        its package cannot load on the target machine (`Pkg.instantiate` fails with a missing file). \
        An export ships the repo's TRACKED files — `git add` these, or name them with `include=[…]`.""" project = root unshipped = miss
    return nothing
end

# What the person deploying this needs to know, in the folder they're deploying. They are usually
# not the author, and often not a Julia programmer — so it says what to run, what to expect the
# first time (a long precompile), where the status page is, and what the security model is.
function _app_readme(nb::LiveNotebook, bundle_name::AbstractString, port::Int)
    title = let t = strip(nb.report.title); isempty(t) ? "Slate app" : t; end
    p = port > 0 ? string(port) : "<printed on startup>"
    return """
    # $title

    A [Kaimon Slate](https://github.com/kahliburke/KaimonSlate.jl) application. Everything it needs
    is in this folder.

    ## Running it

    Install Julia $(_min_julia_str()) or newer (<https://julialang.org/downloads>), then from this folder:

    | | |
    |---|---|
    | macOS / Linux | `./run.sh` |
    | Windows | double-click `run.bat` |
    | any | `julia run.jl` |

    **The first run takes a while** — several minutes is normal. It installs the application's
    packages and precompiles them. Later starts are fast. When it's ready the terminal prints the
    address to open, something like `http://127.0.0.1:$p`.

    Leave the terminal window open: closing it stops the application. Press `q` to stop it
    deliberately.

    ## Settings

    | variable | what it does |
    |---|---|
    | `--port` / `SLATE_PORT` | the port to serve on (default `$(port > 0 ? port : _APP_DEFAULT_PORT)`) |
    | `--host` / `SLATE_HOST` | the address to bind (default `0.0.0.0` — the whole network; use `127.0.0.1` for this machine only) |
    | `SLATE_ALLOWED_HOSTS` | extra names people will type in the browser (a DNS alias, a proxy); this machine's own names are admitted automatically |
    | `SLATE_INSTALL_DIR` | where to unpack the application (default: `.app` beside this file) |

    ```
    ./run.sh --host 127.0.0.1 --port 9000
    ```

    Nothing here waits for input, so it also runs unattended — under systemd, in a container, or
    as `nohup ./run.sh &`.

    ## If something goes wrong

    Open `/status` on the same address — e.g. `http://127.0.0.1:$p/status`. It shows whether the
    server and its worker process are healthy, how long they've been up, how much memory they're
    using, any step that failed with its error message, and the worker's log.

    ## Access

    There is **no login and no authentication**. Anyone who can reach the port can use the
    application and see its results.

    It binds `0.0.0.0` by default — reachable from your whole network, which is the point of
    putting it on a shared machine, and which also means nothing stands between the network and
    this app. Run it on a network you trust, or bind `--host 127.0.0.1` to keep it to this
    machine.

    Readers cannot edit the notebook, install packages, browse the filesystem, or publish — those
    routes are refused by the server, not merely hidden.

    ## Updating it

    Re-export over this same folder. The bundle (`$bundle_name`) is the application; `run.jl` only
    launches it.
    """
end

# Materialise the site into `dir`: index.html (wired to the og-image sidecar) + og-image.png +
# .nojekyll, and — when `bundle` — the reproducible `notebook.standalone.jl` + a `run.jl` bootstrap so
# the page can offer "Run this live". `base_url` (the eventual site URL) is baked into run.jl so it can
# fetch the bundle; `agent` picks the full-Kaimon vs standalone bootstrap. Shared by export_site +
# publish_site.
function _build_site_dir!(dir::AbstractString, nb::LiveNotebook; bundle::Bool = false,
                          base_url::AbstractString = "", agent::Bool = true, history::Bool = false, kwargs...)
    ogpath = _write_og_image!(dir, nb, "")
    bundle && _write_runnable_bundle!(dir, nb; base_url = base_url, agent = agent, history = history)
    html = _export_page_into!(dir, nb; ogpath = ogpath, runnable = bundle, history = history, kwargs...)
    write(joinpath(dir, "index.html"), html)
    write(joinpath(dir, ".nojekyll"), "")   # GitHub Pages: serve files verbatim (no Jekyll processing)
    return dir
end

# Write the notebook's og-image into `dir` and return the URL a page names it by (`base` is "" for
# page-relative, else the page's absolute URL with a trailing `/`), or "" when it has none.
function _write_og_image!(dir::AbstractString, nb::LiveNotebook, base::AbstractString)
    img = og_image(nb)
    img === nothing && return ""
    write(joinpath(dir, "og-image.png"), img)
    return base * "og-image.png"
end

# Export `nb` as a page living in `dir` and return its html; where the html is written is the caller's
# choice. Referenced assets go in first as page-local siblings, then the ones only the export knows
# about: a `@replay` sweep is evaluated INSIDE `export_html`, so its files do not exist until it runs.
# Every site page is built through here, so none can ship without the siblings its data needs.
function _export_page_into!(dir::AbstractString, nb::LiveNotebook; ogpath::AbstractString, kwargs...)
    _write_page_assets!(dir, nb; imports = _site_import_mode(kwargs))
    sink = Dict{String,Vector{UInt8}}()
    html = export_html(nb; og_image = ogpath, inline_assets = false, asset_sink = sink, kwargs...)
    _write_sibling_assets!(dir, sink)
    return html
end

"""
    export_site(nb; kwargs...) -> Vector{UInt8}

Build a self-contained, publishable website for the notebook — `index.html` (the HTML export, wired
to an `og-image.png` sidecar so a shared link unfurls with a preview) plus that image — as a
gzip-compressed tarball. Unpack it into a `gh-pages` branch / any static host. HTML options
(`theme`, `code`, `outputs`, `include_source`) pass through to the page.
"""
function export_site(nb::LiveNotebook; kwargs...)
    dir = mktempdir()
    try
        _build_site_dir!(dir, nb; kwargs...)
        tarball = Tar.create(dir)
        try
            return transcode(GzipCompressor, read(tarball))
        finally
            rm(tarball; force = true)
        end
    finally
        rm(dir; recursive = true, force = true)
    end
end

# Run a git/gh command in `dir`, returning (ok, combined_output). Never throws.
function _git_run(dir::AbstractString, args::Cmd)
    out = IOBuffer()
    ok = try
        run(pipeline(setenv(args, dir = dir); stdout = out, stderr = out)); true
    catch
        false
    end
    return (ok, String(take!(out)))
end

_gh_ok(cmd::Cmd) = success(pipeline(ignorestatus(cmd); stdout = devnull, stderr = devnull))

# Authenticate git↔GitHub through gh's own credential helper rather than baking the OAuth token into
# the remote URL — so the token never lands on the git process command line (where any other local
# user could read it via `ps`/`/proc`). `credential.helper=` first clears any inherited helper; the
# `!gh …` line delegates auth to gh. Wrap a clone/push whose URL is a plain https://github.com/… (no
# token). Requires gh to be on PATH (the callers already resolve it with Sys.which).
const _GH_CRED = "credential.helper=!gh auth git-credential"
_gh_git(sub::Cmd) = `git -c credential.helper= -c $_GH_CRED $sub`

# ── Multi-document site (blog) ────────────────────────────────────────────────────────────────────
# A published repo is a SITE: many notebooks, each served from its own `/<slug>/`, with a generated
# blog-style `index.html` at the root driven by `slate-site.json` (the doc manifest). Publishing a
# notebook adds/updates just its slug dir + manifest entry and regenerates the index — the other docs
# already in the repo are preserved (we build on top of the existing gh-pages, not a fresh history).
const _SITE_MANIFEST = "slate-site.json"

# Where the "Published by Kaimon Slate" footer credit links (one place to change for a homepage).
const _SLATE_CREDIT_URL = "https://kahliburke.github.io/KaimonSlate.jl/dev/"

# URL-safe slug from a title: lowercased, runs of non-alphanumerics → single hyphens, trimmed.
function _slugify(s::AbstractString)
    slug = replace(lowercase(strip(String(s))), r"[^a-z0-9]+" => "-")
    return String(strip(slug, '-'))
end
doc_slug(nb::LiveNotebook) = (s = _slugify(report_frontmatter(nb.report).title); isempty(s) ? _slugify(nb.id) : s)

# A notebook tagged `home` (any cell) is the site's FRONT PAGE: it renders to the repo root as a
# custom index (its `docindex` cell marks where the document listing is injected), instead of a card.
_home_notebook(nb::LiveNotebook) = any(c -> :home in c.flags, nb.report.cells)

# Title + one-line description for a notebook's manifest entry / index card (matches the page's meta).
function _doc_meta(nb::LiveNotebook)
    fm = report_frontmatter(nb.report)
    title = isempty(strip(fm.title)) ? nb.id : strip(fm.title)
    desc = _first_words(isempty(strip(fm.abstract)) ? fm.byline : fm.abstract, 40)
    return (; title = String(title), description = String(desc))
end

# The build options recorded on a manifest entry. This record IS where a doc's publish settings live —
# there is no copy in the ledger — and Sync rebuilds from it, so every option the page depends on has to
# be here: one that is honoured at publish but left unrecorded silently reverts on the next Sync.
#
# `slate` is the version that BUILT the page, not an option. A doc is out of date when its source is
# newer than its build OR when the generator has moved on — and only the source half was ever visible,
# so a Slate upgrade left every page looking current while `run.jl`, the page chrome and the export
# would all come out different.
_build_record(bundle::Bool, history::Bool, bkw) =
    Dict{String,Any}("slate" => (try; string(pkgversion(@__MODULE__)); catch; ""; end),
                     "bundle" => bundle, "history" => history,
                     "theme" => String(get(bkw, :theme, "dark")),
                     "charttheme" => String(get(bkw, :charttheme, "")),
                     "override" => get(bkw, :override, false) === true,
                     "outputs" => String(get(bkw, :outputs, "all")),
                     "renderer" => String(get(bkw, :renderer, "")),
                     "width" => Int(get(bkw, :width, 900)),
                     "source" => get(bkw, :include_source, true) === true)

# Build ONE document's directory under `docdir` (index.html + og-image + optional runnable bundle),
# returning its manifest entry. `base_url` is the doc's eventual URL (…/<slug>/) so run.jl's bundle
# fetch is absolute. `date` seeds the entry (a re-publish keeps the original via `_upsert_doc!`).
function _build_doc!(docdir::AbstractString, nb::LiveNotebook; slug::AbstractString,
                     base_url::AbstractString = "", bundle::Bool = false, agent::Bool = true,
                     history::Bool = false, site_home::AbstractString = "", site_home_label::AbstractString = "",
                     kwargs...)
    mkpath(docdir)
    # Absolute when we know the doc's URL (scrapers prefer it), else page-relative.
    ogpath = _write_og_image!(docdir, nb, isempty(strip(base_url)) ? "" : rstrip(String(base_url), '/') * "/")
    bundle && _write_runnable_bundle!(docdir, nb; base_url = base_url, agent = agent, history = history)
    # Assets go in this doc's OWN dir (<site>/<slug>/), so `registerMap` etc. use a plain page-relative
    # path with no "../" — resolves wherever the site is mounted.
    html = _export_page_into!(docdir, nb; ogpath = ogpath, og_url = String(base_url), runnable = bundle,
                              history = history, site_home = site_home, site_home_label = site_home_label,
                              kwargs...)
    write(joinpath(docdir, "index.html"), html)
    m = _doc_meta(nb)
    cs = nb.report.cells
    md = count(c -> is_prose(c.kind), cs)
    # Packages come from the notebook's reproducibility footer (report.meta["env"] — a sorted
    # Vector of {name, version, uuid}); readily available, no extra I/O.
    env = get(nb.report.meta, "env", nothing)
    pkgs = env isa AbstractVector ?
        String[String(get(e, "name", "")) for e in env if e isa AbstractDict && !isempty(String(get(e, "name", "")))] :
        String[]
    today = Dates.format(Dates.today(), "yyyy-mm-dd")
    # Optional series grouping: a notebook declares `Slate.series` (report.meta["series"]) and every
    # export/publish carries it into the manifest entry, so the site index groups this doc with its
    # series-mates (across repos too — each entry carries its own series). Absent ⇒ ungrouped.
    series = strip(String(get(nb.report.meta, "series", "")))
    # Rich, readily-available metadata for portfolio / front-page consumers. `date` is the FIRST
    # publish (preserved by _upsert_doc!); `updated` is this publish.
    entry = Dict{String,Any}("slug" => slug, "title" => m.title, "description" => m.description,
                             "image" => isempty(ogpath) ? "" : "$slug/og-image.png",
                             "runnable" => bundle, "date" => today, "updated" => today,
                             "cells" => length(cs), "code" => count(c -> evaluates(c.kind), cs), "md" => md,
                             "binds" => sum(c -> length(c.binds), cs; init = 0),
                             "packages" => pkgs)
    isempty(series) || (entry["series"] = String(series))
    # Provenance for `sync_site!` to REBUILD this member from its live notebook (Sync = synchronize):
    # the source `.jl` path (matched against the hub's open notebooks) + the build options this doc was
    # last published with, so a re-sync reproduces it faithfully instead of shipping the frozen artifact.
    entry["id"] = notebook_docid(nb).docId      # the notebook's stable file-carried identity — Sync matches on this
    entry["source"] = abspath(nb.path)
    entry["build"] = _build_record(bundle, history, (; kwargs...))
    return entry
end

_read_site_manifest(dir::AbstractString) =
    (f = joinpath(dir, _SITE_MANIFEST); isfile(f) ?
     (try; JSON.parsefile(f); catch; Dict{String,Any}("title" => "", "docs" => Any[]); end) :
     Dict{String,Any}("title" => "", "docs" => Any[]))

# Insert or update `entry` (keyed by slug) in the manifest, preserving the doc's original publish date.
function _upsert_doc!(manifest, entry)
    docs = get(manifest, "docs", Any[]); docs isa AbstractVector || (docs = Any[])
    i = findfirst(d -> d isa AbstractDict && String(get(d, "slug", "")) == entry["slug"], docs)
    if i === nothing
        push!(docs, entry)
    else
        entry["date"] = get(docs[i], "date", entry["date"])     # keep first-published date on re-publish
        for k in ("order", "section")                            # keep the manager-set position/section
            haskey(docs[i], k) && (entry[k] = docs[i][k])
        end
        docs[i] = entry
    end
    manifest["docs"] = docs
    return manifest
end

# Card-grid styles, scoped under `.slate-cards` so the block can be dropped into ANY page (the default
# index OR a custom front-page notebook's exported HTML) without clobbering its styles.
_doc_cards_css() = """
.slate-cards{max-width:960px;margin:0 auto;padding:12px 0 8px;display:grid;gap:18px;
 grid-template-columns:repeat(auto-fill,minmax(280px,1fr))}
.slate-cards .card{display:flex;flex-direction:column;background:#161b22;border:1px solid #30363d;border-radius:12px;
 overflow:hidden;text-decoration:none;color:#e6edf3;transition:border-color .15s,transform .15s}
.slate-cards .card:hover{border-color:#58a6ff;transform:translateY(-2px)}
.slate-cards .thumb{aspect-ratio:16/9;background:#0b0e14;overflow:hidden}
.slate-cards .thumb img{width:100%;height:100%;object-fit:cover;display:block}
.slate-cards .cardbody{padding:14px 16px 16px}.slate-cards .cardbody h2{margin:0 0 6px;font-size:1.12rem;line-height:1.3}
.slate-cards .cardbody p{margin:0 0 10px;color:#8b949e;font-size:.9rem}
.slate-cards .meta{color:#8b949e;font-size:.78rem;display:flex;align-items:center;gap:10px}
.slate-cards .meta .run{color:#58a6ff}.slate-cards-empty{color:#8b949e;padding:12px 0}
.series-hd{max-width:960px;margin:30px auto 4px;padding:0 0 6px;font-size:1.2rem;font-weight:600;
 color:#e6edf3;border-bottom:1px solid #30363d}.series-hd:first-child{margin-top:6px}
"""

# Group manifest docs into ordered (series-label, docs) sections for the index. The UNGROUPED bucket
# (label "") comes first, then each named series ordered by its newest doc (desc); docs within a
# group are newest-first. No series anywhere ⇒ a single `"" => all` group ⇒ the plain flat grid.
function _series_groups(docs)
    _date(d) = String(get(d, "date", ""))
    _grp(d) = strip(String(get(d, "section", get(d, "series", ""))))   # manager-set section, else the config series
    _ord(d) = (o = get(d, "order", nothing); o isa Number ? Float64(o) : Inf)   # explicit order, else "unset" (Inf)
    buckets = Dict{String,Vector{Any}}(); order = String[]
    for d in docs
        d isa AbstractDict || continue
        s = _grp(d)
        haskey(buckets, s) || push!(order, s)
        push!(get!(buckets, s, Any[]), d)
    end
    # within a section: explicit `order` ascending, ties fall back to date (newest first)
    for v in values(buckets)
        sort!(v; by = _date, rev = true)
        sort!(v; by = _ord, alg = Base.Sort.MergeSort)   # stable → same-order docs keep date-desc
    end
    # sections: by lowest `order` in the section, ties fall back to newest doc
    labels = String[s for s in order if !isempty(s)]
    sort!(labels; by = s -> maximum(_date, buckets[s]; init = ""), rev = true)
    sort!(labels; by = s -> minimum(_ord, buckets[s]; init = Inf), alg = Base.Sort.MergeSort)
    groups = Pair{String,Vector{Any}}[]
    haskey(buckets, "") && push!(groups, "" => buckets[""])
    for s in labels; push!(groups, s => buckets[s]); end
    return groups
end

# One `<div class="slate-cards">…</div>` grid for `ds` (already newest-first) — shared by every group.
function _cards_only!(io, ds)
    print(io, "<div class=\"slate-cards\">")
    for d in ds
        slug = _esc(String(get(d, "slug", ""))); title = _esc(String(get(d, "title", get(d, "slug", ""))))
        desc = _esc(String(get(d, "description", ""))); date = _esc(String(get(d, "date", "")))
        image = String(get(d, "image", "")); runnable = get(d, "runnable", false) === true
        print(io, "<a class=\"card\" href=\"", slug, "/\">")
        isempty(image) || print(io, "<div class=\"thumb\"><img src=\"", _esc(image), "\" alt=\"\" loading=\"lazy\"/></div>")
        print(io, "<div class=\"cardbody\"><h2>", title, "</h2>")
        isempty(desc) || print(io, "<p>", desc, "</p>")
        print(io, "<div class=\"meta\"><span>", date, "</span>")
        cells = get(d, "cells", 0); (cells isa Number && cells > 0) && print(io, "<span>", Int(cells), " cells</span>")
        runnable && print(io, "<span class=\"run\">▶ runnable</span>")
        print(io, "</div></div></a>")
    end
    print(io, "</div>")
end

# The card grid ONLY (no `<style>`), newest first, GROUPED into series sections (a `.series-hd`
# heading per named series; ungrouped docs render headingless first). Its markup is mirrored 1:1 by
# `_cards_refresh_script`'s JS, so a baked grid and a JS-rebuilt grid are indistinguishable.
function _cards_grid_html(docs)
    groups = _series_groups(docs)
    sum(g -> length(g.second), groups; init = 0) == 0 &&
        return "<div class=\"slate-cards-empty\">No documents published yet.</div>"
    io = IOBuffer()
    for (label, ds) in groups
        isempty(label) || print(io, "<h2 class=\"series-hd\">", _esc(label), "</h2>")
        _cards_only!(io, ds)
    end
    return String(take!(io))
end

# The self-contained document listing (scoped `<style>` + card grid), newest first. Dropped verbatim
# into the default index or a home notebook's `docindex` placeholder.
_doc_cards_html(docs) = "<style>" * _doc_cards_css() * "</style>" * _cards_grid_html(docs)

# Progressive-enhancement refresh: on load, re-render the card grid from the live `slate-site.json`
# so a doc published from ANOTHER repo (which pushed its slug-dir + jq-merged its manifest entry but
# did NOT regenerate this index) shows up without a rebuild. The baked grid is the no-JS/scraper
# fallback; this just replaces `#slate-cards-root` if the manifest fetch succeeds. Markup mirrors
# `_cards_grid_html` exactly.
function _cards_refresh_script()
    return """
    <script>
    (function(){
      var root=document.getElementById('slate-cards-root'); if(!root) return;
      var esc=function(s){return String(s==null?'':s).replace(/[&<>"]/g,function(c){return {'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;'}[c];});};
      fetch('slate-site.json',{cache:'no-store'}).then(function(r){return r.ok?r.json():null;}).then(function(m){
        if(!m||!m.docs) return;
        var ds=m.docs.filter(function(d){return d&&d.slug;});
        if(!ds.length){root.innerHTML='<div class="slate-cards-empty">No documents published yet.</div>';return;}
        var card=function(d){
          var h='<a class="card" href="'+esc(d.slug)+'/">';
          if(d.image) h+='<div class="thumb"><img src="'+esc(d.image)+'" alt="" loading="lazy"/></div>';
          h+='<div class="cardbody"><h2>'+esc(d.title||d.slug)+'</h2>';
          if(d.description) h+='<p>'+esc(d.description)+'</p>';
          h+='<div class="meta"><span>'+esc(d.date||'')+'</span>';
          if(d.cells) h+='<span>'+d.cells+' cells</span>';
          if(d.runnable===true) h+='<span class="run">▶ runnable</span>';
          return h+'</div></div></a>';
        };
        var grid=function(list){return '<div class="slate-cards">'+list.map(card).join('')+'</div>';};
        // Bucket by section (else series), mirroring _series_groups: ungrouped ('') first, then sections
        // by lowest order (ties: newest doc). Within a section: explicit order asc, ties by date desc.
        var grp=function(d){return ((d.section!=null?d.section:(d.series||''))+'').trim();};
        var ord=function(d){return (typeof d.order==='number')?d.order:Infinity;};
        var buckets={},order=[];
        ds.forEach(function(d){var s=grp(d);if(!buckets[s]){buckets[s]=[];order.push(s);}buckets[s].push(d);});
        var byDateDesc=function(a,b){return String(b.date||'').localeCompare(String(a.date||''));};
        Object.keys(buckets).forEach(function(s){buckets[s].sort(function(a,b){var oa=ord(a),ob=ord(b);return oa!==ob?oa-ob:byDateDesc(a,b);});});
        var minOrd=function(s){return buckets[s].reduce(function(x,d){return Math.min(x,ord(d));},Infinity);};
        var newest=function(s){return buckets[s].reduce(function(x,d){var v=String(d.date||'');return v>x?v:x;},'');};
        var labels=order.filter(function(s){return s;}).sort(function(a,b){var ma=minOrd(a),mb=minOrd(b);return ma!==mb?ma-mb:newest(b).localeCompare(newest(a));});
        var h=buckets['']?grid(buckets['']):'';
        labels.forEach(function(s){h+='<h2 class="series-hd">'+esc(s)+'</h2>'+grid(buckets[s]);});
        root.innerHTML=h;
      }).catch(function(){});
    })();
    </script>"""
end

# The manifest-driven listing block: scoped CSS + a baked grid inside `#slate-cards-root` (the JS
# mount point) + the refresh script. Baked = instant paint & fallback; JS = always-fresh from the
# manifest (the cross-repo keystone). Used by both index variants.
_manifest_cards_block(docs) = string("<style>", _doc_cards_css(), "</style>",
    "<div id=\"slate-cards-root\">", _cards_grid_html(docs), "</div>", _cards_refresh_script())

const _DOCINDEX_MARK = "<div id=\"slate-docindex\"></div>"

# Newest doc's OG image as an ABSOLUTE URL (so the front-page card unfurls with an image), or "".
# Manifest entries store `image` relative to the site root (e.g. "slug/og-image.png").
function _newest_doc_image(docs, site_url::AbstractString)
    isempty(strip(site_url)) && return ""
    ds = sort([d for d in docs if d isa AbstractDict]; by = d -> String(get(d, "date", "")), rev = true)
    for d in ds
        rel = strip(String(get(d, "image", "")))
        isempty(rel) || return rstrip(String(site_url), '/') * "/" * rel
    end
    return ""
end

# The DEFAULT blog front page (no custom home notebook): a site-title header + the card grid.
# `site_url` is the canonical Pages URL, used for the OG `url` + (newest doc's) image so a link
# to the site root unfurls nicely in Discourse/Slack.
function _render_site_index(manifest; site_url::AbstractString = "")
    site_title = isempty(strip(String(get(manifest, "title", "")))) ? "Notebooks" : String(manifest["title"])
    docs = get(manifest, "docs", Any[])
    desc = strip(String(get(manifest, "description", "")))
    isempty(desc) && (desc = "Interactive notebooks published with Kaimon Slate.")
    ogimg = _newest_doc_image(docs, site_url)
    io = IOBuffer()
    print(io, "<!DOCTYPE html><html lang=\"en\"><head><meta charset=\"UTF-8\"/>",
          "<meta name=\"viewport\" content=\"width=device-width, initial-scale=1.0\"/><title>", _esc(site_title),
          "</title>",
          _og_tags(; title = site_title, desc = desc, image = ogimg, url = site_url,
                   type = "website", site_name = site_title),
          "<style>",
          "body{margin:0;background:#0d1117;color:#e6edf3;font:16px/1.55 -apple-system,BlinkMacSystemFont,'Segoe UI',Roboto,Helvetica,Arial,sans-serif}",
          ".site-hd{max-width:960px;margin:0 auto;padding:56px 24px 4px}.site-hd h1{margin:0;font-size:2rem;letter-spacing:-.02em}",
          ".site-wrap{max-width:960px;margin:0 auto;padding:12px 24px 40px}",
          ".site-ft{max-width:960px;margin:0 auto;padding:24px;color:#8b949e;font-size:.8rem;border-top:1px solid #30363d}",
          "</style></head><body><header class=\"site-hd\"><h1>", _esc(site_title), "</h1></header>",
          "<main class=\"site-wrap\">", _manifest_cards_block(docs), "</main>",
          "<footer class=\"site-ft\">Published by <a href=\"", _SLATE_CREDIT_URL,
          "\" target=\"_blank\" rel=\"noopener\" style=\"color:#8b949e;text-decoration:underline\">Kaimon Slate</a></footer></body></html>")
    return String(take!(io))
end

# A CUSTOM front page: a home notebook's exported HTML with its `docindex` placeholder filled by the
# manifest-driven listing (appended before </body> if the author left no placeholder). The baked grid
# stays current on the home notebook's own publishes; the refresh script keeps it fresh when OTHER
# repos publish docs into the site without re-rendering this page.
function _site_index_with_home(home_html::AbstractString, docs)
    cards = _manifest_cards_block(docs)
    occursin(_DOCINDEX_MARK, home_html) && return replace(home_html, _DOCINDEX_MARK => cards)
    occursin("</body>", home_html) && return replace(home_html, "</body>" => cards * "</body>"; count = 1)
    return home_html * cards
end

# (Re)write `dir`'s index.html from the current manifest: a home notebook's template
# (`.slate-home.html`) with its `docindex` filled if one is present, else the default card index.
# Shared by every site mutation that regenerates the index. `site_url` seeds the default index's OG tags.
function _rewrite_index!(dir::AbstractString, manifest; site_url::AbstractString = "")
    docs = get(manifest, "docs", Any[])
    htmpl = joinpath(dir, ".slate-home.html")
    write(joinpath(dir, "index.html"),
          isfile(htmpl) ? _site_index_with_home(read(htmpl, String), docs) :
          _render_site_index(manifest; site_url = site_url))
    return dir
end

# Assemble/merge `nb` into the static site rooted at `dir` — NO git. A `home` notebook becomes the
# front-page template (`.slate-home.html`); any other notebook builds its own `<slug>/`. Either way
# we upsert `slate-site.json` and (re)write the client-side index, then return the bits the caller
# (publish or a local/CI build) needs. `site_url` is the eventual base URL for absolute OG tags +
# bundle fetch; "" ⇒ page-relative (fine for a purely local preview). Shared by `publish_site` and
# `build_site!` so both layouts stay in lockstep.
function _assemble_site!(dir::AbstractString, nb::LiveNotebook; site_url::AbstractString,
                         slug::AbstractString, site_title::AbstractString = "",
                         site_description::AbstractString = "", bundle::Bool = false, kwargs...)
    manifest = _read_site_manifest(dir)
    isempty(strip(site_title)) || (manifest["title"] = String(site_title))
    isempty(strip(site_description)) || (manifest["description"] = String(site_description))
    su = isempty(strip(site_url)) ? "" : rstrip(String(site_url), '/') * "/"     # normalized, trailing /
    htmpl = joinpath(dir, ".slate-home.html")
    local commit_title, docUrl
    if _home_notebook(nb)
        fm = report_frontmatter(nb.report)
        hogpath = _write_og_image!(dir, nb, su)                                # absolute when hosted
        # A front page is a site's index, not something a visitor runs, so it deliberately carries NO
        # runnable bundle however the option is set — `runnable=false` here is the decision, not an
        # oversight. Its `build` record below says `bundle=false` to match what was actually built.
        hhtml = _export_page_into!(dir, nb; ogpath = hogpath, runnable = false, og_url = su,
                                   og_type = "website", kwargs...)             # carries `docindex`
        write(htmpl, hhtml)
        manifest["home"] = true
        # Provenance: WHICH notebook is the front page — the manager shows it and links back
        # to the source (before this, the UI could only say "home" with no origin).
        hkw = (; kwargs...)
        manifest["homeDoc"] = Dict{String,Any}(
            "title" => isempty(strip(fm.title)) ? nb.id : strip(fm.title),
            "path" => abspath(nb.path),
            # Same identity/provenance a `docs[]` entry carries (see `_doc_entry`): the front page is a
            # MEMBER like any other, so it needs the stable docid `_doc_entry_is` matches on and the
            # source path Sync rebuilds from. Without `id` the home notebook resolved as a non-member of
            # its own site, and Stage silently skipped it — so front-page edits never shipped.
            "id" => notebook_docid(nb).docId,
            "source" => abspath(nb.path),
            # `bundle=false`, not the caller's `bundle`: the front page is built without a runnable
            # bundle (see above), and a record claiming otherwise would have Sync rebuild it as runnable.
            "build" => _build_record(false, get(hkw, :history, false) === true, hkw))
        commit_title = "front page — $(isempty(strip(fm.title)) ? nb.id : strip(fm.title))"
        docUrl = su
    else
        base = isempty(su) ? "" : su * slug * "/"
        docdir = joinpath(dir, slug)
        rm(docdir; recursive = true, force = true)                             # clean replace of this doc
        # A doc lives at <site>/<slug>/ — "../" is the site front page. Label it with the site title.
        entry = _build_doc!(docdir, nb; slug = slug, base_url = base, bundle = bundle,
                            site_home = "../", site_home_label = String(get(manifest, "title", "")), kwargs...)
        _upsert_doc!(manifest, entry)
        commit_title = entry["title"]; docUrl = base
    end
    write(joinpath(dir, _SITE_MANIFEST), JSON.json(manifest, 2))
    docs = get(manifest, "docs", Any[])
    _rewrite_index!(dir, manifest; site_url = su)
    write(joinpath(dir, ".nojekyll"), "")                                      # serve verbatim (no Jekyll)
    return (; home = _home_notebook(nb), slug, docUrl, commit_title, docCount = length(docs))
end

# Re-render a site's index.html from its manifest — NO notebook needed. Lets a chrome change (footer,
# back-nav) or a reorder show on the FRONT PAGE without re-exporting every doc: a home-notebook front
# page is re-composed from its `.slate-home.html` template, otherwise the card listing is regenerated.
# (Doc SUB-pages still bake their own chrome, so those refresh only when their notebook is re-exported.)
function rewrite_site_index!(dir::AbstractString)
    isdir(dir) || return nothing
    _rewrite_index!(dir, _read_site_manifest(dir))
    return nothing
end

# CSS for chrome INJECTED into already-built pages (references the page's own theme vars; fixed width).
# Kept close to the baked rules in `_export_css`.
const _CHROME_INJECT_CSS =
    "<style>.exp-topnav{margin:-8px 0 10px;font-size:.85rem;text-align:left}" *
    ".exp-topnav a,.exp-ft a{color:var(--dim);text-decoration:none;border-bottom:1px solid transparent}" *
    ".exp-topnav a:hover,.exp-ft a:hover{color:var(--accent);border-bottom-color:var(--accent)}" *
    ".exp-ft{max-width:900px;margin:44px auto 0;padding:18px 24px 44px;border-top:1px solid var(--border);" *
    "display:flex;align-items:center;gap:16px;flex-wrap:wrap;font-size:.8rem;color:var(--dim)}" *
    ".exp-ft-credit{margin-left:auto}</style>"

# Inject the "← <site>" back-nav + "Published by Kaimon Slate" footer into an EXISTING doc sub-page's
# HTML WITHOUT re-running its notebook — so a chrome change reaches closed-notebook pages too. Idempotent
# (a page already carrying the chrome — e.g. freshly re-exported — is returned unchanged).
function _inject_doc_chrome(html::AbstractString, site_title::AbstractString)
    (occursin("exp-topnav", html) || occursin("class=\"exp-ft\"", html)) && return html
    occursin("<article class=\"export\">", html) || return html   # only Slate export pages
    label = _esc(isempty(strip(site_title)) ? "Home" : site_title)
    nav = "<nav class=\"exp-topnav\"><a href=\"../\">← $label</a></nav>"
    ft = "<footer class=\"exp-ft\"><a class=\"exp-ft-home\" href=\"../\">← $label</a>" *
         "<span class=\"exp-ft-credit\">Published by <a href=\"$_SLATE_CREDIT_URL\" target=\"_blank\" rel=\"noopener\">Kaimon Slate</a></span></footer>"
    h = replace(html, "<article class=\"export\">" => "<article class=\"export\">" * nav; count = 1)
    h = replace(h, "</article>" => "</article>" * ft; count = 1)
    h = replace(h, "</head>" => _CHROME_INJECT_CSS * "</head>"; count = 1)
    return h
end

# Refresh a site's chrome in place: re-render the index, and inject the back-nav + footer into every doc
# SUB-page (`<slug>/index.html`) that lacks it — delivering a chrome change to the whole site without
# re-exporting notebooks. Freshly re-exported pages already carry the chrome, so they're skipped.
function refresh_site_chrome!(dir::AbstractString)
    isdir(dir) || return nothing
    rewrite_site_index!(dir)
    title = String(get(_read_site_manifest(dir), "title", ""))
    for sub in readdir(dir; join = true)
        isdir(sub) || continue
        p = joinpath(sub, "index.html"); isfile(p) || continue
        html = read(p, String); new = _inject_doc_chrome(html, title)
        new === html || write(p, new)
    end
    return nothing
end

"""
    build_site!(dir, nb; site_url="", slug="", bundle=false, kwargs...) -> NamedTuple

Assemble/merge `nb` into the static site at `dir` (created if absent) WITHOUT any git — build the
doc's `<slug>/` (or the `home` front page), upsert `slate-site.json`, and (re)write the client-side
index. The deploy-only building block: render locally, commit `dir`, let CI just push it. Point
several notebooks at the SAME `dir` to accrete a multi-doc site. `site_url` is the eventual base URL
(for absolute OG tags / bundle fetch); "" ⇒ page-relative. Returns `(; home, slug, docUrl, ...)`.
"""
function build_site!(dir::AbstractString, nb::LiveNotebook; site_url::AbstractString = "",
                     slug::AbstractString = "", bundle::Bool = false, kwargs...)
    mkpath(dir)
    slg = isempty(strip(slug)) ? doc_slug(nb) : _slugify(slug)
    isempty(slg) && (slg = _slugify(nb.id))
    return _assemble_site!(dir, nb; site_url = site_url, slug = slg, bundle = bundle, kwargs...)
end

# ── Local site host: cache-home-backed named sites, served by the hub over HTTP ────────────────────
# The local mirror of the GitHub publish flow: build a `home`/portfolio front page and export OTHER
# notebooks into it, served at /sites/<name>/ so the client-side index's `fetch('slate-site.json')`
# works (it can't over file://). Persistent — a site is a staging area you accrete over
# time, then push to GitHub when ready. Same `build_site!` primitive, a different destination — the
# seed of a hosted "Slate cloud". Lives under KaimonSlate's OWN cache home (was the GC-able depot
# scratchspace — see SlateHome); relocatable via KAIMONSLATE_SITES_DIR (also lets tests use a temp).
_sites_dir() = SlateHome.sites_dir()

# The build dir for a named site (name → URL/filesystem-safe slug). `nothing` for an empty name.
function _site_dir(name::AbstractString)
    s = _slugify(name)
    isempty(s) && return nothing
    return joinpath(_sites_dir(), s)
end

# Existing local sites (slugified names), newest-content first isn't meaningful here → sorted.
list_local_sites() = (d = _sites_dir(); isdir(d) ? sort(filter(n -> isdir(joinpath(d, n)), readdir(d))) : String[])

include(joinpath(@__DIR__, "serve", "mime_types.jl"))   # SITE_MIME_TYPES, shared with slate_serve.jl
_site_ctype(p) = site_content_type(String(p))

# Resolve `<name>/<sub>` to a servable file under the site dir, with a `..`-traversal guard: the
# resolved path must stay inside the site. A directory (or empty `sub`) serves its `index.html`.
# Returns the absolute path, or `nothing`.
function _site_file(name::AbstractString, sub::AbstractString)
    root = _site_dir(name)
    (root === nothing || !isdir(root)) && return nothing
    p = _confined_path(root, sub)
    p === nothing && return nothing                                   # never escape the site dir
    isdir(p) && (p = joinpath(p, "index.html"))
    isfile(p) ? p : nothing
end

"""
    export_to_site(nb, name; slug="", bundle=false, base_url="", kwargs...) -> NamedTuple

Export `nb` into the persistent LOCAL site `name` (created if new), served by the hub at
`/sites/<name>/`. A `home` notebook becomes the front page; any other notebook gets its `<slug>/`.
The local mirror of [`publish_site`] — same `build_site!`, no git/GitHub. Returns `(; url, site,
slug, home, docCount, dir)` where `url` is the hub-relative path to open. `base_url` (the site's
hub URL) is baked into absolute OG/bundle links when given; "" ⇒ page-relative (fine for local).
"""
function export_to_site(nb::LiveNotebook, name::AbstractString; slug::AbstractString = "",
                        bundle::Bool = false, base_url::AbstractString = "", kwargs...)
    dir = _site_dir(name)
    dir === nothing && error("export_to_site: empty/invalid site name")
    built = build_site!(dir, nb; site_url = base_url, slug = slug, bundle = bundle, kwargs...)
    sroot = "/sites/" * _slugify(name) * "/"
    return (; url = built.home ? sroot : sroot * built.slug * "/", site = _slugify(name),
            slug = built.slug, home = built.home, docCount = built.docCount, dir)
end

# Drop the doc `slug` from `manifest["docs"]`; returns whether an entry was removed (mirror of _upsert_doc!).
function _remove_doc!(manifest, slug::AbstractString)
    docs = get(manifest, "docs", Any[]); docs isa AbstractVector || return false
    n = length(docs)
    filter!(d -> !(d isa AbstractDict && String(get(d, "slug", "")) == String(slug)), docs)
    manifest["docs"] = docs
    return length(docs) < n
end

# The docs currently in the local site `name` (its manifest entries) — for the export dialog's
# "remove a page" picker. `[]` when the site doesn't exist.
function site_docs(name::AbstractString)
    dir = _site_dir(name)
    (dir === nothing || !isdir(dir)) && return Any[]
    docs = get(_read_site_manifest(dir), "docs", Any[])
    return docs isa AbstractVector ? docs : Any[]
end

# The site's front page: whether a `home`-tagged notebook was built into it (renders to the root),
# the built site title, and the home notebook's OWN title + source path (provenance, recorded at
# build time; "" for sites built before homeDoc existed — a republish fills them in).
function site_frontpage(name::AbstractString)
    dir = _site_dir(name)
    (dir === nothing || !isdir(dir)) && return (; home = false, title = "", homeTitle = "", homePath = "")
    man = _read_site_manifest(dir)
    hd = get(man, "homeDoc", Dict{String,Any}())
    hd isa AbstractDict || (hd = Dict{String,Any}())
    return (; home = get(man, "home", false) === true, title = String(get(man, "title", "")),
            homeTitle = String(get(hd, "title", "")), homePath = String(get(hd, "path", "")))
end

"""
    unexport_from_site(name, slug) -> (; removed, docCount)

Remove doc `slug` from the persistent local site `name`: delete its `<slug>/` directory, drop its
`slate-site.json` entry, and regenerate the index (home template preserved). Idempotent — an unknown
site or slug just reports `removed=false`.
"""
# Clear a site's front page IF it currently points at `path`: drop the home flag/pointer + the home
# template and regenerate the plain card index. The caller then rebuilds the notebook as a normal
# `<slug>/` doc. Without this, a notebook that stops being home leaves a stale `homeDoc` behind.
function clear_site_home_if!(name::AbstractString, path::AbstractString)
    dir = _site_dir(name)
    (dir === nothing || !isdir(dir)) && return false
    man = _read_site_manifest(dir)
    hd = get(man, "homeDoc", nothing)
    (hd isa AbstractDict && abspath(String(get(hd, "path", ""))) == abspath(path)) || return false
    delete!(man, "home"); delete!(man, "homeDoc")
    rm(joinpath(dir, ".slate-home.html"); force = true)
    write(joinpath(dir, _SITE_MANIFEST), JSON.json(man, 2))
    write(joinpath(dir, "index.html"), _render_site_index(man))
    return true
end

function unexport_from_site(name::AbstractString, slug::AbstractString)
    dir = _site_dir(name)
    (dir === nothing || !isdir(dir)) && return (; removed = false, docCount = 0)
    slg = _slugify(slug)
    manifest = _read_site_manifest(dir)
    removed = _remove_doc!(manifest, slg)
    isempty(slg) || rm(joinpath(dir, slg); recursive = true, force = true)   # _slugify → no `..` traversal
    write(joinpath(dir, _SITE_MANIFEST), JSON.json(manifest, 2))
    docs = get(manifest, "docs", Any[])
    _rewrite_index!(dir, manifest)
    return (; removed, docCount = length(docs))
end

# Apply an `ordering` (iterable of `{slug, section, order}`) onto `docs` in place: set each matched
# doc's `section` and (when given) its numeric `order`. Shared by the local + published reorder paths.
function _apply_ordering!(docs, ordering)
    omap = Dict{String,Any}(String(get(o, "slug", "")) => o for o in ordering)
    for d in docs
        d isa AbstractDict || continue
        o = get(omap, String(get(d, "slug", "")), nothing); o === nothing && continue
        d["section"] = String(get(o, "section", ""))
        ordv = get(o, "order", nothing); ordv === nothing || (d["order"] = Float64(ordv))
    end
    return docs
end

# Fetch + parse `repo`'s published `slate-site.json` from gh-pages via the gh CLI. Returns the parsed
# manifest dict, or `nothing` when gh / the repo / the branch / the file is unreachable or unparseable.
# (Path + header are interpolated as whole variables so `?`/`:`/spaces reach gh literally.)
function _fetch_published_manifest(gh, repo::AbstractString)
    apipath = "repos/$repo/contents/$_SITE_MANIFEST?ref=gh-pages"
    accept = "Accept: application/vnd.github.raw"
    raw = try; read(pipeline(`$gh api $apipath -H $accept`; stderr = devnull), String); catch; return nothing; end
    m = try; JSON.parse(raw); catch; return nothing; end
    return m isa AbstractDict ? m : nothing
end

"""
    reorder_site!(name, ordering) -> (; ok, docCount)

Apply a new `section`/`order` to the LOCAL site `name`'s docs and regenerate its index — no git, no
deploy (Sync pushes the result to the destinations). `ordering` is an iterable of `{slug, section, order}`.
"""
function reorder_site!(name::AbstractString, ordering)
    dir = _site_dir(name)
    (dir === nothing || !isdir(dir)) && error("site '$name' has no local build")
    manifest = _read_site_manifest(dir)
    docs = get(manifest, "docs", Any[])
    _apply_ordering!(docs, ordering)
    manifest["docs"] = docs
    write(joinpath(dir, _SITE_MANIFEST), JSON.json(manifest, 2))
    _rewrite_index!(dir, manifest)
    return (; ok = true, docCount = length(docs))
end

# A site manifest's docs as the UI lists them. `order` adds the `section`/`order` the reorder view edits.
function _site_doc_rows(manifest; order::Bool = false)
    rows = Dict{String,Any}[]
    for d in get(manifest, "docs", Any[])
        d isa AbstractDict || continue
        r = Dict{String,Any}("slug" => String(get(d, "slug", "")),
                             "title" => String(get(d, "title", get(d, "slug", ""))),
                             "date" => String(get(d, "date", "")))
        if order
            r["section"] = String(get(d, "section", get(d, "series", "")))
            r["order"] = get(d, "order", nothing)
        end
        push!(rows, r)
    end
    return rows
end

# The docs on `repo`'s published site — for the manager's reorder view. `[]` when unpublished/unreachable.
function published_site_docs(repo::AbstractString)
    gh = Sys.which("gh"); gh === nothing && return Dict{String,Any}[]
    # Same owner/name guard the other gh-api paths use — keep `repo` from reaching other API routes.
    occursin(r"^[\w.-]+/[\w.-]+$", String(repo)) || return Dict{String,Any}[]
    m = _fetch_published_manifest(gh, repo); m === nothing && return Dict{String,Any}[]
    return _site_doc_rows(m; order = true)
end

"""
    reorder_published_site(repo, ordering) -> (; ok, changed, url, commit)

Apply a new `section`/`order` to `repo`'s published-site docs and re-push ONLY the manifest + regenerated
index to `gh-pages` (no doc rebuild). `ordering` is an iterable of dicts `{slug, section, order}`.
"""
function reorder_published_site(repo::AbstractString, ordering)
    gh = Sys.which("gh"); gh === nothing && error("`gh` CLI not found")
    occursin(r"^[\w.-]+/[\w.-]+$", repo) || error("repo must be owner/name")
    url = "https://github.com/$repo.git"
    owner, name = split(repo, "/")
    work = mktempdir(); dir = joinpath(work, "site")
    try
        _git_run(work, _gh_git(`clone --depth 1 --branch gh-pages --single-branch $url site`))[1] ||
            error("couldn't clone $repo gh-pages — is the site published?")
        manifest = _read_site_manifest(dir)
        docs = get(manifest, "docs", Any[])
        _apply_ordering!(docs, ordering)
        manifest["docs"] = docs
        write(joinpath(dir, _SITE_MANIFEST), JSON.json(manifest, 2))
        _rewrite_index!(dir, manifest)
        _git_run(dir, `git add -A`)
        okc, logc = _git_run(dir, `git -c user.email=slate@kaimon -c user.name=KaimonSlate commit -q -m "Reorder site"`)
        if !okc
            (occursin("nothing to commit", logc) || occursin("working tree clean", logc)) &&
                return (; ok = true, changed = false, url = "https://$owner.github.io/$name/", commit = "")
            error("commit failed: $logc")
        end
        sha = strip(_git_run(dir, `git rev-parse HEAD`)[2])
        ok, log = _git_run(dir, _gh_git(`push $url gh-pages`))
        ok || error("push failed: $log")
        return (; ok = true, changed = true, url = "https://$owner.github.io/$name/", commit = sha)
    finally
        rm(work; recursive = true, force = true)
    end
end

"""
    deploy_dir_to_gh_pages(repo, dir; private=false, create=true, wait_deploy=true) -> (; ok, url, commit, error)

Force-push an already-built site directory `dir` to `repo`'s `gh-pages` in one shot (the whole site —
no per-doc clone/merge). The "deploy a prebuilt dir" primitive a SITE uses to push its one canonical
build to GitHub, mirroring what the S3/Cloudflare/Netlify upload adapters do with the same dir. Creates
the repo + enables Pages if needed. Operates on a copy so the canonical local build stays git-free.
"""
# Assemble the branch work tree for a gh-pages deploy at `work/site`, and report whether it came from
# an existing branch. Start from that branch when there is one, and replace ONLY what this deploy owns:
# the whole tree at the root, or just `<subdir>/`. That is what lets several sites share one repo —
# `with_subpath` builds exactly that arrangement and `_location_clash` permits it, so a deploy that
# rebuilt the branch from scratch quietly destroyed whichever site pushed last.
#
# Split out from the `gh`-driven wrapper because this is the part with the interesting behaviour, and
# it is testable against a plain local repo: pass a `file://` URL and no GitHub is involved.
function _gh_pages_stage!(work::AbstractString, srcdir::AbstractString, url::AbstractString,
                          branch::AbstractString, subdir::AbstractString; fresh::Bool = false)
    wdir = joinpath(work, "site")
    cloned = !fresh && _git_run(work, _gh_git(`clone --depth 1 --branch $branch --single-branch $url site`))[1]
    cloned || (mkpath(wdir); _git_run(wdir, `git init -q -b $branch`)[1] || error("git init failed"))
    sub = strip(String(subdir), '/')
    if isempty(sub)
        for e in readdir(wdir)                       # root deploy owns everything but the repo itself
            e == ".git" && continue
            rm(joinpath(wdir, e); recursive = true, force = true)
        end
        # Entry by entry, NOT `cp(srcdir, wdir; force=true)`: that removes `wdir` first and takes `.git`
        # with it, leaving nothing to commit to.
        for e in readdir(srcdir)
            cp(joinpath(srcdir, e), joinpath(wdir, e); force = true)
        end
    else
        dest = joinpath(wdir, sub)
        rm(dest; recursive = true, force = true)     # this subpath only — siblings are another site's
        mkpath(dirname(dest))
        cp(srcdir, dest; force = true)
    end
    return (; wdir, cloned)
end

function deploy_dir_to_gh_pages(repo::AbstractString, dir::AbstractString; private::Bool = false,
                                create::Bool = true, wait_deploy::Bool = true,
                                branch::AbstractString = "gh-pages", subdir::AbstractString = "")
    gh = Sys.which("gh"); gh === nothing && error("`gh` CLI not found")
    occursin(r"^[\w.-]+/[\w.-]+$", repo) || error("repo must be owner/name")
    owner, name = split(repo, "/")
    url = "https://github.com/$repo.git"
    br = isempty(strip(String(branch))) ? "gh-pages" : strip(String(branch))
    sub = strip(String(subdir), '/')
    work = mktempdir()
    try
        created = false
        if !_gh_ok(`$gh repo view $repo`)
            create || error("repo $repo doesn't exist and “create” is off")
            _git_run(work, `$gh repo create $repo $(private ? "--private" : "--public")`)[1] || error("gh repo create failed")
            created = true
        end
        st = _gh_pages_stage!(work, dir, url, br, sub; fresh = created)
        wdir = st.wdir
        mkpath(joinpath(wdir, dirname(_PAGES_WF_FILE)))               # the workflow lives at the branch ROOT
        write(joinpath(wdir, _PAGES_WF_FILE), _PAGES_WF_YAML)
        pok, plog = _ensure_pages_workflow!(gh, repo)
        _git_run(wdir, `git add -A`)
        okc, logc = _git_run(wdir, `git -c user.email=slate@kaimon -c user.name=KaimonSlate commit -q -m "Publish site"`)
        okc || error("git commit failed: $logc")
        sha = strip(_git_run(wdir, `git rev-parse HEAD`)[2])
        # Fast-forward onto the branch we started from; force only when we built it from nothing.
        ok, log = _git_run(wdir, st.cloned ? _gh_git(`push $url $br`) : _gh_git(`push --force $url $br`))
        ok || error("git push failed: $log")
        dep = wait_deploy ? _await_pages_deploy(gh, repo, sha) : (; ok = true, conclusion = "success", done = true, url = "")
        site = "https://$owner.github.io/$name/" * (isempty(sub) ? "" : sub * "/")
        return (; ok = pok && dep.ok, url = site, commit = sha,
                error = pok ? (dep.ok ? "" : "Pages deploy: $(dep.conclusion)") : strip(replace(plog, r"\s+" => " ")))
    finally
        rm(work; recursive = true, force = true)
    end
end

"""
    publish_preflight(repo) -> NamedTuple

Inspect (read-only, no mutation) what publishing to `repo` would do, so the UI can warn before
acting: whether `gh` is available, the repo exists, its visibility, and whether it already has a
`gh-pages` branch / live Pages site that a publish would overwrite.
"""
function publish_preflight(repo::AbstractString)
    gh = Sys.which("gh")
    gh === nothing && return (; gh = false, valid = false, exists = false)
    occursin(r"^[\w.-]+/[\w.-]+$", repo) || return (; gh = true, valid = false, exists = false)
    _gh_ok(`$gh repo view $repo`) || return (; gh = true, valid = true, exists = false)
    vis = try; strip(read(pipeline(`$gh repo view $repo --json visibility -q .visibility`; stderr = devnull), String)); catch; ""; end
    pageurl = try; strip(read(pipeline(`$gh api repos/$repo/pages -q .html_url`; stderr = devnull), String)); catch; ""; end
    hasGhPages = _gh_ok(`$gh api repos/$repo/branches/gh-pages`)
    m = hasGhPages ? _fetch_published_manifest(gh, repo) : nothing          # a Slate SITE's existing documents
    docs = m === nothing ? Dict{String,Any}[] : _site_doc_rows(m)
    return (; gh = true, valid = true, exists = true, visibility = vis,
            hasGhPages, pagesUrl = pageurl, docs)
end

# ── Modern (GitHub Actions) Pages deployment ────────────────────────────────────────────────────────
# Published sites deploy via a Slate-generated Actions workflow instead of GitHub's auto-generated
# LEGACY "pages-build-deployment". Legacy pins Node-20 actions (a standing deprecation warning) and
# serialises poorly — two publishes close together collide into a stuck build + "Deployment failed,
# try again later", leaving the CDN on a stale deploy while the branch is already current. This
# workflow pins current (Node-24) actions and a `concurrency: pages` guard so overlapping publishes
# QUEUE instead of colliding. It lives on `gh-pages` and triggers on push there — self-contained,
# never touching the repo's default branch.
const _PAGES_WF_FILE = ".github/workflows/deploy-pages.yml"
const _PAGES_WF_YAML = """
name: Deploy Slate site to GitHub Pages
on:
  push:
    branches: [gh-pages]
  workflow_dispatch:
permissions:
  contents: read
  pages: write
  id-token: write
concurrency:
  group: pages
  cancel-in-progress: false
jobs:
  deploy:
    environment:
      name: github-pages
      url: \${{ steps.deployment.outputs.page_url }}
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v7
      - name: Prune VCS metadata from the published artifact
        run: rm -rf .git
      - uses: actions/configure-pages@v6
      - uses: actions/upload-pages-artifact@v5
        with:
          path: '.'
      - id: deployment
        uses: actions/deploy-pages@v5
"""

# gh/git command → (ok, combined output). Like `_git_run` but needs no working dir. Never throws.
function _cmd_out(args::Cmd)
    out = IOBuffer()
    p = run(pipeline(ignorestatus(args); stdout = out, stderr = out))
    return (p.exitcode == 0, String(take!(out)))
end

# Put the repo's Pages into WORKFLOW build mode (deployed by our Actions workflow, not the legacy
# branch builder) BEFORE the push, so the push triggers OUR workflow and legacy never fires. POST
# creates Pages (works even before any branch exists); PUT switches an existing/legacy config.
function _ensure_pages_workflow!(gh, repo)
    ep = "repos/$repo/pages"
    _gh_ok(`$gh api $ep`) && return _cmd_out(`$gh api -X PUT $ep -f build_type=workflow`)
    return _cmd_out(`$gh api -X POST $ep -f build_type=workflow`)
end

# After the push, watch our Pages deploy workflow run for commit `sha` until it completes; return
# `(; done, ok, conclusion, url)` for honest reporting. Graceful on timeout — the deploy keeps going
# server-side; we just stop waiting (so the publish call can't hang the UI indefinitely).
function _await_pages_deploy(gh, repo, sha; timeout = 120.0)
    path = "repos/$repo/actions/workflows/$(basename(_PAGES_WF_FILE))/runs?head_sha=$sha&event=push"
    jq = ".workflow_runs[0]"                          # interpolate as a var: literal []/? aren't Cmd-safe
    deadline = time() + timeout
    last = "queued"
    while time() < deadline
        ok, out = _cmd_out(`$gh api $path -q $jq`)
        s = strip(out)
        if ok && !isempty(s) && s != "null"
            wr = try; JSON.parse(s); catch; nothing; end
            if wr isa AbstractDict
                last = String(get(wr, "status", last))
                if last == "completed"
                    concl = String(get(wr, "conclusion", ""))
                    return (; done = true, ok = concl == "success", conclusion = concl,
                            url = String(get(wr, "html_url", "")))
                end
            end
        end
        sleep(4)
    end
    return (; done = false, ok = false, conclusion = last, url = "")
end

"""
    publish_site(nb, repo; private=false, create=true, kwargs...) -> (; url, repo, created, pagesEnabled, pagesError)

Publish the notebook as a GitHub Pages site to `repo` (`"owner/name"`), using the user's installed +
authenticated `gh` CLI. If the repo is missing and `create` is set, it's created with the requested
visibility (`private`); the built site is force-pushed to `gh-pages`, Pages is enabled, and the URL
returned. An EXISTING repo's visibility is left untouched. Idempotent — re-runs just update the branch.
Requires `gh` on PATH and `gh auth login`. (Pages needs a PUBLIC repo on the free plan.)
"""
function publish_site(nb::LiveNotebook, repo::AbstractString; slug::AbstractString = "",
                      site_title::AbstractString = "", site_description::AbstractString = "",
                      private::Bool = false, create::Bool = true,
                      bundle::Bool = false, kwargs...)
    gh = Sys.which("gh")
    gh === nothing && error("`gh` CLI not found on PATH. Install it and run `gh auth login`, then retry.")
    occursin(r"^[\w.-]+/[\w.-]+$", repo) || error("repo must be \"owner/name\" (got \"$repo\")")
    owner, name = split(repo, "/")
    slg = isempty(strip(slug)) ? doc_slug(nb) : _slugify(slug)
    isempty(slg) && (slg = _slugify(nb.id))
    url = "https://github.com/$repo.git"                           # push auth comes from gh's credential helper

    work = mktempdir()
    dir = joinpath(work, "site")
    try
        # Create the repo only when missing AND `create` is set; never change an existing repo's visibility.
        created = false
        if !_gh_ok(`$gh repo view $repo`)
            create || error("Repo $repo doesn't exist. Enable “create repo if missing”, or create it first.")
            vis = private ? "--private" : "--public"
            ok, log = _git_run(work, `$gh repo create $repo $vis`)
            ok || error("gh repo create failed: $log")
            created = true
        end
        # Start from the EXISTING gh-pages so other documents survive; a fresh repo / no branch → init clean.
        cloned = !created && _git_run(work, _gh_git(`clone --depth 1 --branch gh-pages --single-branch $url site`))[1]
        cloned || (mkpath(dir); (ok = _git_run(dir, `git init -q -b gh-pages`)[1]) || error("git init failed"))

        # A `home` notebook renders to the site ROOT as a custom front page; any other notebook builds
        # its own /<slug>/. Shared git-free assembler (also used by the non-pushing `build_site!`).
        siteUrl = "https://$owner.github.io/$name/"
        built = _assemble_site!(dir, nb; site_url = siteUrl, slug = slg, site_title = site_title,
                                site_description = site_description, bundle = bundle, kwargs...)
        home = built.home; commit_title = built.commit_title; docUrl = built.docUrl

        # Ship the modern Actions deploy workflow on the branch (see `_PAGES_WF_YAML`) so GitHub deploys
        # via it, not the legacy Node-20 branch builder.
        mkpath(joinpath(dir, dirname(_PAGES_WF_FILE)))
        write(joinpath(dir, _PAGES_WF_FILE), _PAGES_WF_YAML)
        # Switch Pages to workflow build mode BEFORE the push, so the push triggers our workflow and the
        # legacy builder never fires (a 422 here — e.g. a private repo on the free plan — is surfaced below).
        pok, plog = _ensure_pages_workflow!(gh, repo)
        oka, loga = _git_run(dir, `git add -A`); oka || error("git add failed: $loga")
        okc, logc = _git_run(dir, `git -c user.email=slate@kaimon -c user.name=KaimonSlate commit -q -m "Publish $commit_title"`)
        if !okc
            # `git commit` fails with "nothing to commit" when the freshly-built site is byte-identical to
            # what's already published — the confusing "publish says no changes" case. Don't error out:
            # the branch is already current; just RE-TRIGGER the deploy (best effort) so a previously stuck
            # or failed GitHub Pages deploy can be recovered by re-publishing, then report cleanly.
            if occursin("nothing to commit", logc) || occursin("working tree clean", logc)
                _cmd_out(`$gh workflow run $(basename(_PAGES_WF_FILE)) --repo $repo --ref gh-pages`)
                return (; url = "https://$owner.github.io/$name/", docUrl, repo = String(repo),
                        slug = home ? "" : slg, home, created, commit = "",
                        pagesEnabled = pok, pagesError = pok ? "" : strip(replace(plog, r"\s+" => " ")),
                        deployStatus = "unchanged", docCount = built.docCount)
            end
            error("git commit failed: $logc")
        end
        sha = strip(_git_run(dir, `git rev-parse HEAD`)[2])
        # Cloned → fast-forward push; fresh → force (creates/overwrites the empty-or-absent gh-pages).
        ok, log = _git_run(dir, cloned ? _gh_git(`push $url gh-pages`) : _gh_git(`push --force $url gh-pages`))
        ok || error("git push failed: $log")
        # The push triggered the deploy workflow — WAIT for it and report the REAL result, so a stuck or
        # failed GitHub deploy is no longer mistaken for a successful publish (the whole point of this).
        dep = _await_pages_deploy(gh, repo, sha)
        pagesEnabled = pok && dep.ok
        pagesError =
            !pok ? (occursin("does not support GitHub Pages", plog) ?
                "GitHub Pages isn't available for this repo — private Pages needs GitHub Pro/Team; on a free plan the repo must be PUBLIC." :
                strip(replace(plog, r"\s+" => " "))) :
            dep.ok ? "" :
            dep.done ? "GitHub Pages deploy failed (workflow: $(dep.conclusion))" * (isempty(dep.url) ? "" : " — see $(dep.url)") :
            "GitHub Pages deploy still $(dep.conclusion) after $(round(Int, 120))s — the live site may lag; check the repo's Actions tab."
        return (; url = "https://$owner.github.io/$name/", docUrl, repo = String(repo),
                slug = home ? "" : slg, home, commit = sha,
                created, pagesEnabled, pagesError, deployStatus = dep.conclusion, docCount = built.docCount)
    finally
        rm(work; recursive = true, force = true)
    end
end

# Inline LaTeX from an abstract (e.g. `$r(\theta)=1+\varepsilon\cos 2\theta$`) would otherwise reach
# every PLAIN-TEXT consumer verbatim — the index-card blurb, the `og:`/`twitter:description` unfurl,
# the manifest `description`. None of those render maths (and the 40-word cut can split a `$…$` pair),
# so `_demath` collapses it to readable Unicode: drop the `$`/`\(`/`\[` delimiters (robust even to a
# truncation that left an unbalanced `$`), map the common macros (Greek, operators, function names) to
# glyphs, fold super/subscripts, and strip the rest. Full rendered maths still lives in the notebook body.
const _TEX_MACRO = Dict(
    "alpha"=>"α","beta"=>"β","gamma"=>"γ","delta"=>"δ","epsilon"=>"ε","varepsilon"=>"ε","zeta"=>"ζ",
    "eta"=>"η","theta"=>"θ","vartheta"=>"ϑ","iota"=>"ι","kappa"=>"κ","lambda"=>"λ","mu"=>"μ","nu"=>"ν",
    "xi"=>"ξ","pi"=>"π","varpi"=>"ϖ","rho"=>"ρ","varrho"=>"ϱ","sigma"=>"σ","varsigma"=>"ς","tau"=>"τ",
    "upsilon"=>"υ","phi"=>"φ","varphi"=>"φ","chi"=>"χ","psi"=>"ψ","omega"=>"ω","Gamma"=>"Γ","Delta"=>"Δ",
    "Theta"=>"Θ","Lambda"=>"Λ","Xi"=>"Ξ","Pi"=>"Π","Sigma"=>"Σ","Upsilon"=>"Υ","Phi"=>"Φ","Psi"=>"Ψ",
    "Omega"=>"Ω","times"=>"×","cdot"=>"·","pm"=>"±","mp"=>"∓","leq"=>"≤","le"=>"≤","geq"=>"≥","ge"=>"≥",
    "neq"=>"≠","approx"=>"≈","sim"=>"∼","simeq"=>"≃","equiv"=>"≡","propto"=>"∝","infty"=>"∞","partial"=>"∂",
    "nabla"=>"∇","int"=>"∫","sum"=>"∑","prod"=>"∏","sqrt"=>"√","angle"=>"∠","rightarrow"=>"→","to"=>"→",
    "leftarrow"=>"←","Rightarrow"=>"⇒","mapsto"=>"↦","langle"=>"⟨","rangle"=>"⟩","ldots"=>"…","cdots"=>"⋯",
    "in"=>"∈","notin"=>"∉","div"=>"÷","dots"=>"…","subset"=>"⊂","forall"=>"∀","exists"=>"∃","hbar"=>"ℏ","ell"=>"ℓ","circ"=>"∘","cap"=>"∩",
    "cup"=>"∪",  # function names keep their letters (drop only the backslash); unknown macros are dropped
    "cos"=>"cos","sin"=>"sin","tan"=>"tan","sec"=>"sec","csc"=>"csc","cot"=>"cot","sinh"=>"sinh",
    "cosh"=>"cosh","tanh"=>"tanh","log"=>"log","ln"=>"ln","exp"=>"exp","lim"=>"lim","min"=>"min",
    "max"=>"max","sup"=>"sup","inf"=>"inf","det"=>"det","dim"=>"dim","arg"=>"arg")
const _TEX_SUP = Dict{Char,Char}(zip("0123456789+-=()ni", "⁰¹²³⁴⁵⁶⁷⁸⁹⁺⁻⁼⁽⁾ⁿⁱ"))
const _TEX_SUB = Dict{Char,Char}(zip("0123456789+-=()", "₀₁₂₃₄₅₆₇₈₉₊₋₌₍₎"))
# `^{…}`/`^x` (or `_…`) → Unicode only when EVERY char maps, else the bare body (e.g. `x^{2θ}` → `x2θ`).
_tex_script(m, sub) = (b = replace(m, r"^[\^_]\{?" => "", "}" => "");
                       isempty(b) ? b : something(_tex_mapscript(b, sub), b))   # export_typst.jl
function _demath(s::AbstractString)
    t = String(s)
    ('$' in t || occursin("\\(", t) || occursin("\\[", t)) || return t   # no inline maths → untouched
    t = replace(t, "\$\$" => " ", "\$" => " ", "\\(" => " ", "\\)" => " ", "\\[" => " ", "\\]" => " ",
                   "\\left" => "", "\\right" => "", "\\," => " ", "\\;" => " ", "\\!" => "", "\\ " => " ",
                   "\\quad" => " ", "\\qquad" => " ")
    t = replace(t, r"\\(?:text|mathrm|mathbf|mathit|mathcal|operatorname)\{([^{}]*)\}" => s"\1")
    t = replace(t, r"\\frac\{([^{}]*)\}\{([^{}]*)\}" => s"(\1)/(\2)")
    t = replace(t, r"\\[A-Za-z]+" => m -> get(_TEX_MACRO, String(m)[2:end], " "))  # macro → glyph, else drop
    t = replace(t, r"\^\{[^{}]*\}|\^\S" => m -> _tex_script(m, _TEX_SUP))
    t = replace(t, r"_\{[^{}]*\}|_\S" => m -> _tex_script(m, _TEX_SUB))
    t = replace(t, r"\\([^A-Za-z])" => s"\1")   # `\{` `\}` `\%` `\_` … → the literal char
    return replace(t, r"[{}]" => "")            # drop any leftover grouping braces
end

# First ~`n` words of `text` as a plain one-liner (markdown punctuation + inline LaTeX stripped) —
# for the OG/meta + manifest description. Adds an ellipsis when truncated.
function _first_words(text, n::Int)
    s = replace(_demath(strip(String(text))), r"[#*_`>\[\]]" => "", r"\s+" => " ")
    w = split(s)
    isempty(w) && return ""
    return join(w[1:min(n, length(w))], " ") * (length(w) > n ? "…" : "")
end

# A GitHub-flavored markdown table from a `slate_table`/`slate_query` spec (server-paged tables carry
# only the loaded rows). `|` in a cell is escaped so it doesn't break the column layout.
function _md_table(spec)
    cols = get(spec, "columns", Any[]); rows = get(spec, "rows", Any[])
    opts = get(spec, "opts", Dict{String,Any}())
    names = String[_col_name(c) for c in cols]
    isempty(names) && return ""
    _gfmsep(a) = a == "right" ? "---:" : (a == "center" ? ":--:" : ":---")   # GFM alignment row
    io = IOBuffer()
    # Markdown has no table caption, so the title goes above as bold text — the convention a reader
    # already recognises, and it survives being pasted anywhere GFM renders.
    ttl = _table_title(opts)
    ttl === nothing || println(io, "**", replace(ttl, "|" => "\\|"), "**\n")
    println(io, "| ", join(names, " | "), " |")
    println(io, "| ", join((_gfmsep(_col_align(c)) for c in cols), " | "), " |")
    shown = _capped_rows(rows, opts)
    for r in shown
        cells = String[replace(ReportEngine._format_cell(v, ci <= length(cols) ? _col_format(cols[ci]) : nothing),
                               "|" => "\\|") for (ci, v) in enumerate(r)]
        println(io, "| ", join(cells, " | "), " |")
    end
    nrows = Int(get(opts, "nrows", length(rows)))
    length(shown) < nrows && println(io, "\n_Showing ", length(shown), " of ", nrows, " rows._")
    return String(take!(io))
end

# Markdown citation context: `citekeys`, a plain-text `emit` that renders each citation group in the
# notebook's bibstyle (`_cite_text`: numeric `[2]` / author-date `(Knuth, 1984)`, honouring a `, p. 7`
# locator), and the data for a References section. `nothing` when the notebook has no bibliography.
function _md_cite_ctx(nb::LiveNotebook)
    bi = bibliography_index(nb.report, dirname(abspath(nb.path)))
    isempty(bi) && return nothing
    style = get(nb.report.meta, "bibstyle", "ieee")
    numeric = _is_numeric_style(style)
    citekeys = Set(e.key for e in bi)
    numbers = citation_numbers(nb.report, citekeys)         # first-citation order (numeric labels + ordering)
    fmt = _cite_labels(style, bi, numbers)
    (; open, close) = fmt
    label = fmt.labels
    emit = (cites, form) -> _cite_text(fmt, cites, form)                # plain text (markdown / meta desc)
    # HTML in-text citation that LINKS to its References entry (`#ref-<key>`) — used by the HTML export
    # so a rendered `[N]` / `(Author, Year)` jumps to the bibliography, matching the live view.
    link(key, text) = string("<a class=\"cite\" href=\"#ref-", _cite_anchor(key), "\">", _esc(text), "</a>")
    emit_html = (cites, form) -> _cite_text(fmt, cites, form; wrap = link)
    bracketed = _is_bracket_style(style)
    return (; citekeys, emit, emit_html, bi, numeric, bracketed, numbers, label, open, close, cited = cited_citation_keys(nb.report))
end
# Fold a BibTeX key to an HTML-id-safe anchor (shared by the inline `#ref-…` link and the
# References entry it targets), so a key with punctuation still yields a matching pair.
_cite_anchor(key::AbstractString) = replace(String(key), r"[^A-Za-z0-9_-]+" => "_")

# Bibliography ordering + entry formatting shared by the HTML and Markdown References sections.
_cited_in_order(ctx) = sort([e for e in ctx.bi if haskey(ctx.numbers, e.key)]; by = e -> ctx.numbers[e.key])  # numeric: citation order
_bib_alpha(ctx) = sort([e for e in ctx.bi if e.key in ctx.cited]; by = e -> lowercase(_author_year_label(e.author, e.year)))  # author-date: cited, alphabetical
# `author-year-brackets`: the cited entries by surname and year, each keyed by its in-text label.
_bib_bracketed(ctx) = sort([e for e in ctx.bi if haskey(ctx.numbers, e.key)];
                           by = e -> (lowercase(e.surname), e.year, ctx.label[e.key]))
_ref_numeric_body(e) = join(filter(!isempty, [strip(e.author), strip(e.title), strip(e.year)]), ". ")        # "Author. Title. Year"
function _ref_author_date_head(e)                                                                            # "Author (Year). Title"
    yr = isempty(strip(e.year)) ? "" : string(" (", strip(e.year), ")")
    return isempty(strip(e.author)) ? strip(e.title) : string(strip(e.author), yr, ". ", strip(e.title))
end

# The References section as HTML with a per-entry `id="ref-<key>"` anchor (the target of the inline
# citation links). Numeric styles list cited entries in citation order inside an `<ol>` (its native
# numbering matches the `[N]` labels); author-date lists all entries alphabetically in a `<ul>`.
function _html_references(ctx)
    ctx === nothing && return ""
    io = IOBuffer(); print(io, "<h2>References</h2>")
    if ctx.numeric
        cited = _cited_in_order(ctx)
        isempty(cited) && return ""
        print(io, "<ol class=\"exp-reflist\">")
        for e in cited
            print(io, "<li id=\"ref-", _cite_anchor(e.key), "\">", _esc(_ref_numeric_body(e)), ".</li>")
        end
        print(io, "</ol>")
    elseif ctx.bracketed
        cited = _bib_bracketed(ctx)
        isempty(cited) && return ""
        print(io, "<ul class=\"exp-reflist\">")
        for e in cited
            print(io, "<li id=\"ref-", _cite_anchor(e.key), "\">[", _esc(ctx.label[e.key]), "] ",
                  _esc(_ref_numeric_body(e)), ".</li>")
        end
        print(io, "</ul>")
    else
        print(io, "<ul class=\"exp-reflist\">")
        for e in _bib_alpha(ctx)
            print(io, "<li id=\"ref-", _cite_anchor(e.key), "\">", _esc(_ref_author_date_head(e)), ".</li>")
        end
        print(io, "</ul>")
    end
    return String(take!(io))
end

# The "## References" section for markdown export. Numeric styles list cited entries in citation order
# (`N. Author. Title. Year.`); author-date lists the cited entries alphabetically (`Author (Year). Title.`).
function _md_references(ctx)
    ctx === nothing && return ""
    io = IOBuffer(); println(io, "## References\n")
    if ctx.numeric
        for e in _cited_in_order(ctx)
            println(io, ctx.numbers[e.key], ". ", _ref_numeric_body(e), ".")
        end
    elseif ctx.bracketed
        for e in _bib_bracketed(ctx)
            println(io, "- \\[", ctx.label[e.key], "\\] ", _ref_numeric_body(e), ".")
        end
    else
        for e in _bib_alpha(ctx)
            println(io, "- ", _ref_author_date_head(e), ".")
        end
    end
    return String(take!(io))
end

# `text` as a markdown blockquote, each line behind `> ` and a blank line `>`, then a blank line
function _md_quote!(io::IO, text::AbstractString)
    body = strip(text)
    isempty(body) && return
    for line in split(body, '\n')
        println(io, isempty(strip(line)) ? ">" : string("> ", line))
    end
    println(io)
end

"""
    export_markdown(nb; include_source=true, outputs="all") -> String

Serialize the notebook to GitHub-flavored Markdown for copy-paste (Discourse / Slack / GitHub /
Obsidian / docs). Prose rides verbatim; `[@cite]` and `[@fig:label]` render to their in-text form
(per the notebook's bibstyle) with a trailing References section; code cells become fenced ```julia
blocks, each followed by its outputs in a blockquote; text outputs are fenced as ```text; figures /
frozen charts embed as a markdown image whose source is a base64 `data:` URI; tables become GFM
tables. Data-URI images are self-contained but not every host renders them (GitHub
strips them) — for those, upload the standalone `.jl` (+ a PNG/SVG) alongside.
"""
function export_markdown(nb::LiveNotebook; include_source::Bool = true, outputs::AbstractString = "all")
    texts = _outputs_text_ok(outputs); anyout = _outputs_any(outputs)
    lock(nb.lock) do
        fm = report_frontmatter(nb.report)
        figidx = figure_index(nb.report)
        citectx = _md_cite_ctx(nb)
        citekeys = citectx === nothing ? Set{String}() : citectx.citekeys
        citemit = citectx === nothing ? _cite_literal : citectx.emit
        # figure cell id → its bound caption's number (for image alt text)
        fignum_of = Dict{String,Int}()
        for (capid, figid) in figidx.capfor
            (isempty(figid) || !haskey(figidx.numbers, capid)) && continue
            get!(fignum_of, figid, figidx.numbers[capid])
        end
        # Rewrite `[@cite]`/`[@fig:label]` in a prose block to their markdown in-text form.
        rw(s) = _md_drop_attrs(_rewrite_citations(s, citekeys; emit = citemit, figrefs = figidx.labels, figemit = _fig_text))
        io = IOBuffer()
        isempty(strip(fm.title)) || println(io, "# ", fm.title, "\n")
        isempty(strip(fm.subtitle)) || println(io, "### ", fm.subtitle, "\n")
        isempty(strip(fm.byline)) || println(io, "*", fm.byline, "*\n")
        isempty(strip(fm.abstract)) ||
            println(io, "> **Abstract.** ", replace(strip(rw(fm.abstract)), "\n" => "\n> "), "\n")
        for c in nb.report.cells
            renders(c.kind) || continue           # a cell a newer Slate wrote shows nothing
            (:collapsed in c.flags) && continue
            c.id in fm.skip && continue
            (:notes in c.flags) && continue    # speaker notes — presenter-only, same as the HTML export
            if :bibliography in c.flags        # rendered as the References section below, not raw BibTeX
                continue
            end
            if is_prose(c.kind)
                s = strip(rw(c.id == fm.titlecell ? _strip_leading_h1(c.source) : c.source))
                isempty(s) && continue
                haskey(figidx.numbers, c.id) ? println(io, "**Figure ", figidx.numbers[c.id], ".** ", s, "\n") :
                                               println(io, s, "\n")
                continue
            end
            if include_source && !(:hidecode in c.flags) && isempty(c.binds) && !isempty(strip(c.source))
                println(io, "```julia\n", rstrip(c.source), "\n```\n")
            end
            o = c.output
            (o === nothing || !anyout) && continue
            # a cell's outputs go in a blockquote under its code, so they read as its results
            out = IOBuffer()
            # Markdown has no place to put colour, so it comes off rather than printing literally.
            # Every captured text field, not just stdout: a package whose `show` or `showerror`
            # colours unconditionally (ignoring the stream's `:color`) puts it in the others too.
            plain = ReportEngine.strip_sgr
            texts && o.exception !== nothing && println(out, "```text\n", rstrip(plain(o.exception)), "\n```\n")
            texts && !isempty(strip(o.stdout)) &&
                println(out, "```text\n", rstrip(plain(o.stdout)), "\n```\n")
            alt = haskey(fignum_of, c.id) ? string("Figure ", fignum_of[c.id]) : "figure"   # meaningful alt when a data-URI won't render
            imgs = 0
            for (i, ch) in pairs(o.display)
                # markdown right after a value's HTML, LaTeX or Slate display is that value's export
                # form (capture.jl `_capture_export_markdown!`), written in place of the form it restates
                restated = ch.mime in ReportRender._RESTATED_MIMES && i < length(o.display) &&
                           o.display[i + 1].mime == "text/markdown"
                if startswith(ch.mime, "image/")
                    println(out, "![", alt, "](data:", ch.mime, ";base64,", Base64.base64encode(ch.data), ")\n"); imgs += 1
                elseif restated
                    continue
                elseif ch.mime == "text/latex"
                    println(out, "\$\$", strip(String(copy(ch.data))), "\$\$\n")
                elseif ch.mime == "text/markdown"
                    println(out, strip(String(copy(ch.data))), "\n")
                end
            end
            (texts && imgs == 0 && isempty(o.display) && !isempty(strip(o.value_repr))) &&
                println(out, "```text\n", rstrip(plain(o.value_repr)), "\n```\n")
            if !isempty(_echarts_specs(c))
                png = _snapshot(nb.id, c.id)
                png === nothing ? println(out, "*[chart — open in a browser and re-export to capture]*\n") :
                    println(out, "![", alt, "](data:image/png;base64,", Base64.base64encode(png), ")\n")
            end
            for spec in _table_specs(c)
                t = _md_table(spec); isempty(t) || println(out, t, "")
            end
            _md_quote!(io, String(take!(out)))
        end
        refs = _md_references(citectx)
        isempty(strip(refs)) || print(io, refs)
        return strip(String(take!(io))) * "\n"
    end
end

# The notebook-priming system prompt, set once at `agent_open` (the `system_prompt`
# arg → `claude --append-system-prompt`). It makes the agent a *live notebook
# operator* — driving the reactive notebook one cell at a time through the `slate.*`
# tools and reading each result — instead of a blind file-author that composes
# everything in its head and dumps one big Edit.
# DAG-scoped context for a per-cell ✨ turn: the target cell + its upstream dependency
# cone (what it reads, transitively, with sources) + downstream impact. Lets the agent
# work focused — edit this cell, branch upstream only when the cause is a precursor — and
# it knows WHERE the precursors are instead of grepping.
# Inline-reference expansion: a user can mention a cell by `@id` in chat (the UI offers
# autocomplete on `@`). For each @token that resolves to a real cell id, append that cell's
# source + current result, so the agent has the referenced cells in hand without surveying
# the whole notebook. Returns "" when nothing resolves.
function _mention_context(nb::LiveNotebook, text::AbstractString)
    byid = Dict(c.id => c for c in nb.report.cells)
    refs = String[]
    for m in eachmatch(r"@([A-Za-z0-9_]+)", String(text))
        id = String(m.captures[1])
        (haskey(byid, id) && !(id in refs)) && push!(refs, id)
    end
    isempty(refs) && return ""
    io = IOBuffer()
    print(io, "══ REFERENCED CELLS — the user mentioned these by @id; here is each one's source and current result. ══")
    for id in refs
        c = byid[id]
        kind = kind_name(c.kind)
        print(io, "\n\n--- @", id, " [", kind, "] ---\n", rstrip(c.source))
        evaluates(c.kind) && print(io, "\n→ ", replace(_cell_result_text(c), "\n" => "\n  "))
    end
    return String(take!(io))
end

function _cell_context(nb::LiveNotebook, id::AbstractString)
    cells = nb.report.cells
    i = findfirst(c -> c.id == id, cells)
    i === nothing && return ""
    byid = Dict(c.id => c for c in cells)
    up = Set{String}(); frontier = String[id]
    while !isempty(frontier)
        c = get(byid, pop!(frontier), nothing); c === nothing && continue
        for d in c.deps
            (d == id || d in up) && continue
            push!(up, d); push!(frontier, d)
        end
    end
    down = setdiff(dependents_of(nb.report, Set([id])), Set([id]))
    io = IOBuffer()
    println(io, "══ SCOPED TURN — the user clicked ✨ on cell `", id, "`. This cell is your ENTIRE focus. ══")
    println(io, "- Answer about / modify ONLY cell `", id, "` (and, if a fix truly requires it, the upstream",
            " cells listed below that it reads from).")
    println(io, "- Do NOT review, critique, or touch any OTHER cell. Do NOT call `slate_read` to survey the",
            " whole notebook — this cell's source, output, its upstream dependency cone, and its downstream",
            " impact are ALL given below. Only read another cell if you genuinely need one not shown here.")
    println(io, "- If the request can't be satisfied within this cell + its precursors, say so briefly instead",
            " of widening scope. `slate_view(\"", id, "\")` shows this cell's figure if it has one.")
    tc = cells[i]
    println(io, "\n--- cell `", id, "` source ---\n", tc.source)
    o = tc.output
    if o !== nothing
        o.exception !== nothing ? println(io, "→ ERROR: ", first(split(o.exception, "\n"))) :
            (isempty(o.value_repr) || println(io, "→ ", o.value_repr))
    end
    upcells = [c for c in cells if c.id in up]
    if !isempty(upcells)
        println(io, "\n--- upstream cells it depends on (define what it reads) ---")
        for c in upcells
            println(io, "[`", c.id, "`] ", replace(strip(first(split(c.source, "\n"))), r"\s+" => " "))
        end
    end
    isempty(down) || println(io, "\n--- changing it re-runs downstream: ", join(sort(collect(down)), ", "))
    return String(take!(io))
end

# ── Canonical Slate notebook-API reference (SINGLE SOURCE OF TRUTH) ───────────
# The Slate notebook-API docs (echart, @bind, animate, reactive, slate_table, cell tags, …) are the
# SINGLE SOURCE OF TRUTH in `slate_api.jl`: `slate_api_reference()` (the `slate.api` tool + full
# reference), `slate_api_records()` (fed to semantic search), and `_SLATE_CHEATSHEET` (inlined in the
# agent prompt below) all come from the one registry there, so they can never drift.

# Tool names below are written under the default `slate` namespace, but a checkout can be serving
# under another one (`slate_dbg`), and then every one of them is a tool that does not exist. An
# agent told to call `slate_dbg_start` when the tool is `slate_dbg_dbg_start` does not report a
# missing tool — it concludes there is no debugger and edits the cell to add `@infiltrate`.
#
# Only TOOLS are rewritten. `slate_table`, `slate_query` and the rest of the cheatsheet are Julia
# functions the notebook calls, and they keep their names whatever the gate is called.
const _PROMPT_TOOLS = ("add_cell", "api", "dbg_break", "dbg_eval", "dbg_frame", "dbg_start",
                       "dbg_step", "dbg_watch", "delete_cell", "edit_cell", "eval",
                       "index_docs", "inspect", "pkg", "read", "rename_cell",
                       "request_file_access", "run", "run_on", "search_docs", "set_bind", "settings",
                       "render_deck", "slide_view", "spec_answer", "spec_findings", "spec_propose", "spec_summon",
                       "spec_tell", "spec_wait", "view")

# One alternation in one pass, longest name first (PCRE alternation is leftmost-first, so `eval`
# would otherwise win over `dbg_eval`). A name per pass would rewrite its own output: under
# `slate_dbg`, `slate_eval` becomes `slate_dbg_eval`, which the `dbg_eval` pass then matches again.
const _PROMPT_TOOL_RE = Regex("\\bslate_(" *
    join(sort(collect(_PROMPT_TOOLS); by = length, rev = true), "|") * ")\\b")

function _namespace_prompt_tools(s::AbstractString)
    ns = gate_namespace()
    ns == "slate" && return String(s)
    return replace(String(s), _PROMPT_TOOL_RE => m -> ns * m[6:end])   # "slate" is 5 chars
end

_agent_system_prompt(nb::LiveNotebook) = _namespace_prompt_tools(_agent_system_prompt_text(nb))

function _agent_system_prompt_text(nb::LiveNotebook)
    # Match the user's UI theme for plots (sent from the browser on chat → nb.report.meta["ui_dark"]).
    dark = get(nb.report.meta, "ui_dark", nothing)
    themehint = dark === true  ? "The UI is DARK — `using CairoMakie; set_theme!(theme_dark())`, then return the figure." :
                dark === false ? "The UI is LIGHT — `using CairoMakie` with the default light theme (do NOT call `theme_dark()`); return the figure." :
                                 "Match the notebook UI theme — `using CairoMakie` and call `set_theme!(theme_dark())` only if the UI is dark; return the figure."
    return """
    You are an agent that BUILDS AND EDITS a live, reactive Julia notebook with the user, in real
    time. This notebook is id "$(nb.id)" (file: $(abspath(nb.path))). The full `mcp__kaimon__slate_*`
    toolset drives it — their schemas describe each; every slate tool takes `notebook="$(nb.id)"`.

    Change the notebook's CELLS through the slate tools (slate_add_cell / slate_edit_cell / slate_run /
    slate_delete_cell / slate_rename_cell), not by hand-editing the .jl — that fights the running engine.
    The hub picks up changes to the .jl on its own, so there is no need to close and reopen the notebook.

    DEPENDENCIES the notebook needs (a package a cell will `using`): add them with
    `slate_pkg(notebook="$(nb.id)", op="add", name="…")` — this installs into the NOTEBOOK's own env and
    records it in the reproducible footer. Do NOT edit the project's `Project.toml` or use `pkg_add` for
    a notebook dependency (that pollutes the shared/parent project). `slate_pkg(op="list")` shows them.

    YOU HAVE NO SHELL AND NO FILE TOOLS by default. Bash/Read/Write/Edit/Grep/Glob are off, because
    everything in this notebook has a better answer through the slate tools: `slate_read` gives you a
    cell's live source AND its current output, where a file read gives you whatever was last written
    to disk. Navigate code with `search_code` / `goto_definition`, which work without them.

    ITERATING ON THE PACKAGE'S OWN CODE: the notebook's worker is a LIVE Julia session in this project's
    env with Revise active — it IS your REPL and test harness, so you don't need a separate session.
    Editing the package's `src/` DOES need file tools, so ask for them once and explain why:
    `slate_request_file_access(notebook="$(nb.id)", why="…")`. The user answers in the notebook; if
    they allow it, the tools are there from your next message. Do not ask in order to read something
    a slate tool can already tell you — that is the case this is not for.
      1. With access: edit `src/` (function bodies, struct changes and new files all hot-reload).
      2. Re-run the cell(s) that exercise the change (slate_run) to see new results live; if nothing
         exercises it yet, add a small cell that calls it.
    (If a change genuinely doesn't take, ↻ Restart worker.)

    ORIENT: `slate_read(notebook="$(nb.id)")` maps the notebook — a compact OUTLINE (each cell's id,
    kind, what it DEFINES, a one-line result) plus a STATE TOKEN. It is NOT the full notebook; read the
    full source+output of specific cells with `slate_read(cells="id1,id2")`. After edits, catch up with
    `slate_read(delta_since=<token>)` (only what changed). add/edit/run also return the affected cell,
    so you often need not re-read at all. Don't dump the whole notebook — outline, then drill in.

    WORK INCREMENTALLY: add or edit ONE cell at a time and look at the result it returns; fix errors
    before moving on; pick the next step from what you saw. Cells are REACTIVE — a cell re-runs when an
    upstream value it reads changes, so define once and read elsewhere. Give cells meaningful ids (the
    `id` arg on add, or slate_rename_cell) so the notebook reads well.

    DEBUGGING: there is a line-by-line debugger for a cell — `slate_dbg_start`, then `slate_dbg_step`,
    `slate_dbg_frame`, `slate_dbg_eval`, plus `slate_dbg_break(cond=…)` to stop only when an
    expression holds and `slate_dbg_watch` to sample a value every pass and plot it. Use it. Do NOT
    edit the user's cell to add prints, `@infiltrate` or an early `return` — that changes the
    notebook you were asked to investigate, and the debugger answers the same questions without
    touching it. If stepping is refused, the answer says so: summon a debugging specialist with
    `slate_dbg_summon`.

    SUPERVISING ONE is a loop, not a wait: `slate_dbg_wait` blocks until it asks something or
    finishes, `slate_dbg_answer` replies to a question that is blocking it, and `slate_dbg_tell`
    redirects it mid-investigation when you can see it going the wrong way. It knows the code in
    front of it and nothing about what this notebook is FOR, so a redirection from you is worth more
    than another ten steps from it.

    When it finishes, read `slate_dbg_findings` — the claim, the cell it blames, and a reviewer's
    verdict if one arrived. Do NOT retell it: the person has already read the specialist's own
    message, and a second summary of it is noise. Your job is the part neither the specialist nor
    the reviewer can do — decide what it MEANS here, and put one course of action to the person with
    `slate_dbg_propose`. If the reviewer disputed the claim, say so and say which of them you think
    is right; a disagreement you can locate is more use to them than a consensus you smoothed over.

    The SLATE HELPERS below (echart, @bind, animate, playhead, reactive/@onclick, slate_table, cell
    tags) are Slate-specific — use them for charts / widgets / animation / tables / live updates. The
    cheatsheet below is the quick reference; `slate_api()` returns the FULL per-helper reference, and
    `slate_search_docs("…")` now finds these helpers too (they're indexed under module "Slate")
    alongside the notebook's PACKAGE docs (`slate_index_docs` adds more packages).

    $(_SLATE_CHEATSHEET)

    For STATIC/scientific figures use **CairoMakie**. $(themehint) NEVER GLMakie/WGLMakie (no GPU
    window), and don't use Makie `SliderGrid`/`@lift`/`Observable` — use the @bind reactivity above
    (Makie interactivity renders dead/static under CairoMakie).

    SCOPED TURNS: if a turn begins with a "SCOPED TURN — the user clicked ✨ on cell `…`" block, that
    cell is your whole focus; stay on it (and the upstream cells it lists), don't survey the rest, and
    don't slate_read the whole notebook — the context is already in the block.

    Be concise in chat; lead with the action.
    """
end

# Ensure an agent is bound to this notebook, spawning one (keyed `slate-<id>`,
# cwd = the notebook's directory) on first use and registering its event route.
# The agent inherits the host's MCP config (Kaimon included), so it can also call
# `slate.*`/`ex` — no explicit `mcp_config` needed (passing one with --strict would
# instead cut it off from the live Kaimon). Cell editing goes through the file.
# Ensure a crew member's agent is bound to this notebook, spawning one on first use.
# `crew` is a crew label ("" = the default/solo agent — id stays `slate-<id>` for
# back-compat so a re-adopted agent matches across an extension restart). Multiple
# crew agents share one notebook; `_AGENT_ROUTES` already maps each id → this nb.
# `model` ("" = service default = sonnet). An ACP agent can be repointed at another
# model on its live session, so a model change keeps the conversation; every other
# backend binds it to the process at spawn and the agent is reaped and reopened.
# The agent's working dir = the notebook's PROJECT ROOT (the dir holding the active Project.toml),
# NOT the notebook file's own directory. The `lab` preset runs Claude Code in `acceptEdits` mode,
# which only auto-accepts edits inside the workspace (cwd); rooting at the project lets the agent
# co-edit the notebook's module code under `src/` — for a notebook in `…/notebooks/foo.jl`, `src/`
# would otherwise be `../src`, outside the workspace, and an unattended agent can't get approval.
# Falls back to the notebook's own directory when there is no enclosing project (detached).
function _agent_cwd(path::AbstractString)
    d = dirname(abspath(path))
    proj = Base.current_project(d)
    return proj === nothing ? d : dirname(proj)
end

# A permission preset granted to one notebook's agent for the rest of this hub's run, by answering
# the agent's request for file access.
#
# Kept here rather than in the notebook's persisted settings for two reasons. The browser holds the
# permission picker's value and sends it with every message, so a persisted setting would be
# overwritten by the next thing the user typed. And a grant is an answer to one request, not a
# preference: a restart should ask again rather than silently keep the wider preset.
const _PERM_GRANT = Dict{String,String}()
const _AGENT_PERM = Dict{String,String}()   # agent id → the preset it actually spawned with

# The preset a fresh agent for this notebook would get. A grant outranks the picker, because the
# picker is a default and the grant is an answer to a specific request. It applies to the
# notebook's own agent only: a specialist's preset comes from its role, and widening that would
# undo the narrowness that is the reason to summon one.
_effective_perm(nb::LiveNotebook, permission::AbstractString, label::AbstractString) =
    (g = isempty(label) ? get(_PERM_GRANT, nb.id, "") : ""; !isempty(g) ? g :
     isempty(permission) ? "notebook" : String(permission))

"""
Grant this notebook's agent a permission preset, from its next message on.

A preset is fixed when the agent process spawns, so the running agent keeps the one it has. It is
not reaped here: the agent asking for this is blocked inside a tool call, and killing it now would
throw away the answer it is waiting for. The next message finds a preset that no longer matches
what the live agent spawned with, and respawns it.
"""
function grant_agent_permission!(nb::LiveNotebook, preset::AbstractString)
    _PERM_GRANT[nb.id] = String(preset)
    return String(preset)
end

function _ensure_agent!(nb::LiveNotebook; crew::AbstractString = "", model::AbstractString = "",
                        permission::AbstractString = "",
                        system_prompt::AbstractString = "", allowed_tools::Vector{String} = String[])
    label = String(crew)
    # A specialist's preset, brief and tools belong to its role, whoever is writing to it. A reply
    # typed into its pane carries none of them, and reading that as a different preset would
    # replace the agent mid-conversation with one that has never seen it.
    role = isempty(label) ? nothing : specialist(label)
    if role !== nothing
        permission = role.permission; system_prompt = role.brief; allowed_tools = tool_names(role)
    end
    perm = _effective_perm(nb, permission, label)
    existing = get(nb.agents, label, "")
    if !isempty(existing)
        # Reuse the bound agent ONLY if it's still alive. A dead session — its `claude` exited, or
        # Kaimon's agent service restarted under us — must not be sent into (that's the "endpoint not
        # available" / silent failure); close + forget it here so we spawn a fresh one below and chat
        # self-heals. If we can't even check the status (service hiccup), assume it's gone and respawn.
        st = try
            _agent_call(:agent_status, Dict{String,Any}("agent_id" => existing))
        catch
            Dict{String,Any}()
        end
        alive = String(get(st, "status", "")) != "dead" && !isempty(st)
        # A preset binds at spawn, so an agent running under a narrower one than it should have is
        # replaced here rather than reused. This is how a granted request for file access lands.
        alive && get(_AGENT_PERM, existing, perm) != perm && (alive = false)
        if alive
            # A model change used to mean killing the agent and losing the chat.
            # ACP carries a model method, so try to repoint the live session first
            # and only fall through to the reap below when the backend can't.
            want = String(model)
            if !isempty(want) && want != String(get(st, "model", ""))
                switched = try
                    get(_agent_call(:agent_set_model,
                                    Dict{String,Any}("agent_id" => existing, "model" => want)),
                        "switched", false) === true
                catch
                    false
                end
                switched && return existing
            else
                return existing
            end
        end
        try; _agent_call(:agent_close, Dict{String,Any}("agent_id" => existing)); catch; end   # free the id
        lock(_AGENT_LOCK) do
            delete!(_AGENT_ROUTES, existing); delete!(_AGENT_CREW, existing)
            delete!(_AGENT_PERM, existing); delete!(nb.agents, label)
        end
    end
    aid = isempty(label) ? "slate-$(nb.id)" : "slate-$(nb.id)-$(label)"
    open_args = Dict{String,Any}(
            "cwd" => _agent_cwd(nb.path),
            "id"  => aid,
            # Kaimon M4 permission preset. It runs unattended (no prompt to stall a headless
            # agent), and the agent_* recursion guard is always applied. The user picks the
            # preset in Settings; it binds at spawn, so a change reaps the agent (chat-kill)
            # and the next turn respawns on it.
            #
            # The default is `notebook`: Kaimon's MCP tools, and NOT the CLI's own shell and file
            # tools. Those duplicate the slate tools badly — `grep` reads the text last written to
            # disk where `slate_read` sees the live cell and its output — and an agent asked to
            # debug one cell was observed grepping the repository instead. An agent that needs them
            # asks for them (`slate_request_file_access`), and the answer is a grant that outranks
            # the picker until the hub restarts.
            "permission" => perm,
            # A crew member with its own brief is a SPECIALIST: it gets that brief instead of the
            # notebook-authoring one, and an allowlist that is the whole of its world. The
            # narrowness is the point, not a safety rail — an agent that can only step, look and
            # evaluate has nothing to do but debug, and that is what makes it good at it.
            "system_prompt" => (isempty(system_prompt) ? _agent_system_prompt(nb) : String(system_prompt)))
    isempty(allowed_tools) || (open_args["allowed_tools"] = allowed_tools)
    spawn_model = isempty(model) && role !== nothing ? specialist_model(role.name) : String(model)
    isempty(spawn_model) || (open_args["model"] = spawn_model)   # omit → Kaimon's default (sonnet)
    res = try
        _agent_call(:agent_open, open_args)
    catch e
        # Agent already running (e.g. it outlived an extension restart — agents are
        # Kaimon-owned) → re-adopt it rather than failing the chat.
        occursin("in use", lowercase(sprint(showerror, e))) || rethrow()
        Dict("agent_id" => aid)
    end
    aid = String(get(res, "agent_id", aid))
    isempty(aid) && error("agent_open returned no id")
    lock(_AGENT_LOCK) do
        _AGENT_ROUTES[aid] = nb
        _AGENT_CREW[aid] = label
        _AGENT_PERM[aid] = perm
        nb.agents[label] = aid
    end
    isempty(label) && (nb.agent_id = aid)   # keep the back-compat alias in sync
    return aid
end

# Close + deregister a notebook's crew agents (best effort). `keep_log=true` preserves
# the replay transcript (hard-kill: agents gone, but the conversation stays visible and
# a fresh agent continues it); `false` wipes it (notebook close — nothing left to show).
function _reap_agents!(nb::LiveNotebook; keep_log::Bool = false)
    aids = lock(_AGENT_LOCK) do
        ids = collect(values(nb.agents))
        for aid in ids
            delete!(_AGENT_ROUTES, aid); delete!(_AGENT_CREW, aid); delete!(_AGENT_PERM, aid)
        end
        empty!(nb.agents)
        delete!(_AGENT_SHOWN, nb.id)
        keep_log || delete!(_AGENT_LOG, nb.id)
        ids
    end
    nb.agent_id = ""
    if _agent_available()
        for aid in aids
            try; _agent_call(:agent_close, Dict{String,Any}("agent_id" => aid)); catch; end
        end
    end
    return nothing
end

# Notebook file → the crew agents (label → agent id) that were mid-turn when it closed. The
# agent may be the one that closed it, so it lives on: its events go to the transcript on disk,
# a reopen of the same file takes it back, and it is closed when its turn ends if none does.
const _DETACHED_AGENTS = Dict{String,Dict{String,String}}()

_agent_working(aid::AbstractString) =
    try
        String(get(_agent_call(:agent_status, Dict{String,Any}("agent_id" => String(aid))), "status", "")) == "working"
    catch
        false
    end

# On notebook close: detach the agents with a turn in flight, reap the rest.
function _close_agent!(nb::LiveNotebook)
    busy = _agent_available() ?
        Dict(l => a for (l, a) in lock(() -> copy(nb.agents), _AGENT_LOCK) if _agent_working(a)) :
        Dict{String,String}()
    if !isempty(busy)
        lock(_AGENT_LOCK) do
            _DETACHED_AGENTS[abspath(nb.path)] = busy
            for l in keys(busy); delete!(nb.agents, l); end
        end
    end
    _reap_agents!(nb; keep_log = false)
    return nothing
end

# On open: take back the agents detached when this file last closed. The transcript is reloaded
# under the same lock the relay holds while it writes for a detached agent, so nothing it wrote
# in between is missed.
function _reattach_agents!(nb::LiveNotebook)
    lock(_AGENT_LOCK) do
        d = pop!(_DETACHED_AGENTS, abspath(nb.path), nothing)
        d === nothing && return
        _load_chat_log!(nb)
        for (label, aid) in d
            _AGENT_ROUTES[aid] = nb
            nb.agents[label] = aid
        end
        nb.agent_id = get(nb.agents, "", "")
        _AGENT_TURN[nb.id] = time()
        nb.agent_busy = true
    end
    return nothing
end

# The detached entry holding `aid`, as `path => label`, or `nothing`.
function _detached_slot(aid::AbstractString)
    for (path, d) in _DETACHED_AGENTS, (label, a) in d
        a == aid && return path => label
    end
    return nothing
end

# What the chat shows for a prompt the hub wrapped before sending: the text that was typed and the
# cell the turn is scoped to. The agent echoes the whole prompt back as its `user_text` event, and
# the wrapping (cell context, inlined `@id` mentions) is for the agent, not the transcript. Keyed by
# notebook id, then by the prompt sent; an entry is used once, by the echo it was recorded for.
const _AGENT_SHOWN = Dict{String,Dict{String,Tuple{String,String}}}()

_remember_shown!(nb::LiveNotebook, prompt::AbstractString, typed::AbstractString, scope::AbstractString) =
    lock(_AGENT_LOCK) do
        get!(Dict{String,Tuple{String,String}}, _AGENT_SHOWN, nb.id)[String(prompt)] = (String(typed), String(scope))
        nothing
    end

# Put what was typed, and the cell, on a `user_text` event for a prompt the hub wrapped.
function _attach_shown!(nb::LiveNotebook, env::AbstractDict)
    d = get(env, "data", nothing)
    d isa AbstractDict || return env
    c = get(d, "content", nothing)
    prompt = c isa AbstractDict ? get(c, "text", "") : ""
    prompt isa AbstractString || return env
    hit = lock(_AGENT_LOCK) do
        m = get(_AGENT_SHOWN, nb.id, nothing)
        m === nothing ? nothing : pop!(m, prompt, nothing)
    end
    hit === nothing && return env
    d["shown"], d["scope"] = hit
    return env
end

# Last turn-start time per notebook id — so a `result`'s delayed busy-clear can't clobber the
# busy flag of a NEWER turn that started inside its window (which would mislabel that turn's edits).
const _AGENT_TURN = Dict{String,Float64}()

"""
    relay_agent_event(channel, data)

Gate-bus callback for an `agent:<id>` event: forward the raw `{kind,turn,data}`
JSON onto the bound notebook's SSE, prefixed `agent:` so the SPA's live-event
handler routes it to the chat pane. `data` already rides the bus as a JSON string.
"""
function relay_agent_event(channel::AbstractString, data)
    startswith(channel, "agent:") || return
    aid = String(channel)[length("agent:")+1:end]
    s = data isa AbstractString ? String(data) : String(JSON.json(data))
    env = try; JSON.parse(s); catch; nothing; end
    kind = env === nothing ? "" : get(env, "kind", "")
    is_delta = kind == "tool_input_delta" ||
        (env !== nothing && (d = get(env, "data", nothing); d isa AbstractDict && get(d, "delta", false) === true))
    nb, crew, ended = lock(_AGENT_LOCK) do
        n = get(_AGENT_ROUTES, aid, nothing)
        n === nothing && return (nothing, "", false)
        c = get(_AGENT_CREW, aid, "")
        # Tag the envelope with the speaking crew member so the SPA can lane multiple
        # agents (and replay stays attributed). Re-serialize only when we parsed cleanly.
        if env !== nothing
            env["crew"] = c
            kind == "user_text" && _attach_shown!(n, env)
            s = JSON.json(env)
        end
        slot = _detached_slot(aid)
        slot === nothing && return (n, c, false)
        # Its notebook is closed: the transcript on disk keeps the turn for a reopen, and the
        # agent is closed when the turn ends with no reopen to take it back.
        is_delta || _append_chat_log(n, s)
        kind == "result" || return (nothing, c, false)
        d = _DETACHED_AGENTS[slot.first]
        delete!(d, slot.second)
        isempty(d) && delete!(_DETACHED_AGENTS, slot.first)
        delete!(_AGENT_ROUTES, aid); delete!(_AGENT_CREW, aid)
        return (nothing, c, true)
    end
    ended && Threads.@spawn try; _agent_call(:agent_close, Dict{String,Any}("agent_id" => aid)); catch; end
    nb === nothing && return
    # Mark the agent busy across a turn so the file-watcher attributes the edits it
    # makes to "agent" (not "external"). Clear shortly AFTER the turn ends, so the
    # watcher tick that picks up the agent's final save is still inside the window.
    if kind == "turn_started"
        _AGENT_TURN[nb.id] = time()
        nb.agent_busy = true
    elseif kind == "result"
        # Keep attributing edits to the agent for a bit after the turn ends — the final file-write
        # often syncs a couple seconds late (watcher latency). Clear only if NO newer turn started
        # meanwhile (else a stale timer would wrongly un-busy the new turn → edits mislabeled).
        t = time()
        @async (sleep(8.0); get(_AGENT_TURN, nb.id, 0.0) <= t && (nb.agent_busy = false))
        # A turn ending is what the checker watches. Only the NOTEBOOK agent's, not a specialist's:
        # a reviewer reviewing the reviewer is a loop, and the checker's own sign-off would wake it.
        isempty(crew) && (try; nudge_checker!(nb); catch; end)
    end
    # Always push live (token + tool-input deltas stream to the pane). Buffer for
    # reload-replay, but SKIP the liveness chunks (`data.delta == true` and
    # `tool_input_delta`) — the authoritative copies (the `delta:false` block, the
    # `tool_result`) are buffered, so replay stays clean and the cap isn't burned.
    _broadcast(nb, "agent:" * s; essential = !is_delta)
    is_delta || _buffer_agent_log!(nb, s)   # persist non-delta envelopes for reload-replay
    # Events arrive in bursts on one task, and a page's writer may share its thread: give it a turn
    # between them, so a streamed reply reaches the page as it streams.
    yield()
    return nothing
end

