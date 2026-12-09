# Cell evaluation + rich-output capture (§7). Dependency-light (Base only) and
# self-contained so the *same* implementation runs both in-process (the default
# kernel) and inside a per-notebook gate worker — no duplicate capture code.
#
# `run_capture` returns a **wire-form** NamedTuple of primitives (String, byte
# vectors, Dicts). That matters for the gate worker: a NamedTuple of primitives
# serializes across the gate and reconstructs on the server without the two
# processes needing to share `MimeChunk`/`CellOutput` struct identity. The server
# wraps the wire form into `CellOutput` (see `_eval_capture` in eval.jl).
#
# The mechanism is Base-only: a display pushed onto the stack records the richest
# MIME of anything `display()`'d during a cell, and the return value is captured
# the same way. What a captured object can `show` as (e.g. a CairoMakie figure →
# image/png) is orthogonal — that lives in the worker's own project env.

import REPL       # for `REPL.softscope` — REPL-style cell eval (stdlib; always available)
import Logging    # to capture a cell's `@warn`/`@info` onto the redirected stderr (stdlib)
import Markdown   # `_markdown_source` prints an `MD` value (stdlib; always available)

# The Slate display MIMEs (SlateExtensionsBase) lead the priority list, so a value with a `slate_render`
# method is captured as a component descriptor / HTML fragment IN PREFERENCE to text/html or text/plain —
# the richest representation wins, exactly like VS Code's `DISPLAYABLE_MIMES` scan. A plain value isn't
# `showable` for them (its `slate_render` returns nothing), so it falls through to the standard MIMEs.
# `text/markdown` comes last: a value that has nothing richer to show is prose, which renders through
# the markdown pipeline (in a code cell's output, and spliced into a markdown cell by `{{ }}`) and so
# reaches a PDF as typeset text rather than as a screenshot of HTML.
const _RICH_MIMES = ("application/vnd.kaimonslate.component+json", "application/vnd.kaimonslate.html+html",
                     "image/svg+xml", "image/png", "text/html", "text/latex", "text/markdown")

# ── Output size caps ─────────────────────────────────────────────────────────
# A cell that accidentally produces a giant result (a printed 10⁷-element loop, the text repr of a
# huge array, a multi-MB HTML dump) otherwise ships megabytes back over the gate and renders them
# into the page — bloating /state and freezing the tab. We cap each text stream at the worker, before
# any of it travels, with a clear truncation notice. The full value still lives in the namespace.
const _MAX_OUT_CHARS = 100_000      # per text stream: stdout, stderr, value repr (RENDERED to page)
const _MAX_HTML_BYTES = 4_000_000   # per text/html | text/latex output chunk (RENDERED to page) —
                                    # generous so rich HTML (dashboards, custom pages with inline images)
                                    # renders inline; modern browsers handle a few MB fine.
# Hard ceiling on the FULL result we keep on disk for "open the full output" (new tab / editor /
# download). Configurable from the UI (server pushes the user's setting into this Ref). Beyond it,
# even the saved file is clipped — guards against a pathological multi-GB repr eating the disk.
const _MAX_KEEP_BYTES = Ref(50_000_000)

# Session-bound (live) return values retained per cell so a browser (re)connect can re-render them fresh —
# the way a Bonito server serves a fresh session per page load. Keyed by cell id; an extension opts a value
# in via `SlateExtensionsBase.slate_live_render` (e.g. a WGLMakie figure, whose scene + interaction live in
# a worker session, not in the captured HTML). Process-global — one worker serves one notebook. Read by the
# `__slate_rerender_live` worker tool; the value is the ORIGINAL object so `show` re-renders it live.
const _LIVE_OUTPUTS = Dict{String,Any}()
# Cells evaluate concurrently on worker threads while `__slate_rerender_live` arrives on its own task,
# so the store and the re-render snapshot race. Held only across the Dict access, never across a
# `run_capture` (which takes it again to record its own result).
const _LIVE_OUTPUTS_LOCK = ReentrantLock()

# Hard character ceiling for a single text blob (used by tests; the live value-capping path uses
# `_cap_keep!`). Truncates with a "… ⚠ truncated — N more characters." marker.
_cap_text(s::AbstractString, limit::Int = _MAX_OUT_CHARS) =
    (str = String(s); length(str) <= limit ? str :
     string(first(str, limit), "\n\n… truncated — ", length(str) - limit, " more characters."))

# Persist an oversized result so the UI can offer the full thing. Writes (up to _MAX_KEEP_BYTES) to a
# content-addressed temp file; returns (path, bytes_kept, clipped) or nothing on failure. Same dir on
# every machine since worker + server share the filesystem (the server serves/links the path).
# Under $HOME (not tempdir()): the gate worker is spawned with a controlled env and may resolve a
# DIFFERENT tempdir() than the server, which would then fail to find the file. $HOME is shared.
_overflow_dir() = (d = joinpath(SlateHome.cache_home(), "overflow"); mkpath(d); d)
function _write_overflow(content::AbstractString, ext::AbstractString)
    try
        data = codeunits(String(content))
        cap = _MAX_KEEP_BYTES[]
        clipped = length(data) > cap
        kept = clipped ? data[1:cap] : data
        path = joinpath(_overflow_dir(), string(string(hash(kept); base = 16), ".", ext))
        isfile(path) || write(path, kept)
        return (path, length(kept), clipped)
    catch
        return nothing
    end
end
# Cap a text stream for display AND record an overflow file (for full access) when it's over-limit.
function _cap_keep!(overflow::Vector, kind::AbstractString, full::AbstractString, ext::AbstractString = "txt")
    s = String(full)
    length(s) <= _MAX_OUT_CHARS && return s
    info = _write_overflow(s, ext)
    info === nothing || push!(overflow, (kind = kind, path = info[1], bytes = info[2], clipped = info[3]))
    return string(first(s, _MAX_OUT_CHARS), "\n\n… truncated for display — full result available below.")
end

# Evaluate a cell's `source` the way the REPL does, NOT like a file `include_string`:
# `REPL.softscope` rewrites top-level soft-scope assignments so a `for`/`while` can update an
# existing global without `local`/`global` (matching the REPL / IJulia / Pluto — the behaviour
# users expect from a notebook). `parseall` → a `:toplevel` block, so each statement runs in its
# own world (a `using`/`struct`/macro def is visible to later statements in the same cell), and
# `Core.eval` returns the last statement's value. `softscope` descends through the `@trace`
# wrapper too, so a traced loop works without `local` exactly like an untraced one. Parse errors
# surface as a catchable `ParseError`. `filename` becomes the backtrace location: the engine passes
# `"cell:<id>"` so a frame reads `cell:<id>:N` (→ cross-cell error jump); defaults to `"string"`.
# Per-statement attribution for the cell-effects channel (see `_slate_effect`): set the task-local
# "which top-level statement is executing" so a `slate_effect(…)` call made from inside statement `i`
# (e.g. the `register_op!` a `@defop` expands to) is attributed to THAT statement — whose deparsed
# source becomes the replay unit in the durable effect store. A trivial inert call; never errors.
_slate_mark_stmt(i::Int) = (task_local_storage(:slate_stmt, i); nothing)

# Evaluate a cell's `source` the way the REPL does — ONE `Core.eval` of the parsed `:toplevel` block so
# world-advancement + softscope + last-value semantics are exactly today's — but with a `_slate_mark_stmt`
# marker spliced before each real top-level statement (original `LineNumberNode`s kept, so backtraces are
# unchanged; markers inherit the preceding line). The per-statement deparsed sources are stashed in
# `:slate_stmt_srcs` for the harvest to resolve each declared effect's statement index → its source text.
function _eval_cell_source(mod::Module, source::AbstractString, filename::AbstractString = "string")
    ast = Meta.parseall(String(source); filename = String(filename))
    (ast isa Expr && ast.head === :toplevel) ||
        return Core.eval(mod, REPL.softscope(ast))   # a single-expr / non-toplevel parse: no per-statement marking
    srcs = String[]
    marked = Any[]
    # A profiled run compiles each statement instead of interpreting it: an interpreted statement
    # leaves no frame in the samples, so the profile could not say which line of the cell the time
    # went to. Definitions are left to the interpreter, which is where they belong.
    compiled = get(task_local_storage(), :slate_profiling, false) === true
    lnn = nothing
    for a in ast.args
        if a isa LineNumberNode
            push!(marked, a); lnn = a
        else
            push!(srcs, string(a))                                   # deparsed statement source (replay unit)
            push!(marked, Expr(:call, _slate_mark_stmt, length(srcs)))   # mark before running it
            compiled && push!(marked, Expr(:call, _prof_mark, lnn === nothing ? 0 : lnn.line))
            push!(marked, (compiled && !_toplevel_only(a)) ?
                          Expr(:block, something(lnn, LineNumberNode(0)), Expr(:meta, :force_compile), a) : a)
        end
    end
    task_local_storage(:slate_stmt_srcs, srcs)
    # Keep the statement sources under this cell's filename too. A method defined by this cell
    # records that same string in `Method.file`, so a function value can be traced back to the text
    # that defined it — which is how a sweep ships a helper the notebook declared (sweep.jl
    # `_helper_defs`). Only for real cells, and only where the namespace provides the registry.
    #
    # VERBATIM slices, not the deparsed `srcs` above: this text is re-parsed and executed somewhere
    # else, and a deparse does not round-trip (see `stmt_texts`). `srcs` stays as it is — the effect
    # store wants a normalised replay unit, which is the opposite requirement.
    if startswith(filename, "cell:") && _ns_defined(mod, :__slate_cell_stmts)
        _ns_read(mod, :__slate_cell_stmts)[String(filename)] = stmt_texts(source, ast)
    end
    return Core.eval(mod, REPL.softscope(Expr(:toplevel, marked...)))
end

# A raster figure's vector form, for publication PDF export (fonts embedded, scales crisply). Only
# the exporter wants it, and rendering it can cost far more than the figure itself — a large heatmap
# becomes millions of vector rectangles — so it is rendered when an export asks (`figure_vector`),
# from the figure the cell showed, not on every run.
const _EXPORT_VEC_MIME = "application/pdf"

struct _CaptureDisplay <: AbstractDisplay
    chunks::Vector{Tuple{String,Vector{UInt8}}}
end

function _mime_bytes(m::MIME, x)
    io = IOBuffer()
    show(io, m, x)
    return take!(io)
end

# Capture the richest available representation of `x`; true if anything captured.
#
# `showable`/`show` go through `invokelatest`: a cell can `using SomePkg` (or define
# a method) and then return a value rendered by a method that package just added —
# all in one eval. Those methods land in a world newer than this frame, so a direct
# `showable`/`show` would miss them and yield an empty chunk (notably on a cell's
# first run). `invokelatest` pins the dispatch to the latest world.
#
# A value that shows as an image, or whose type has a figure hook, is kept for the export
# (`_figure_remember!`). A value with a hook also gets a marker chunk after its display, so that the
# hub knows which outputs to ask the hook for, also when the notebook opens from stored outputs.
function _rich_scan!(chunks::Vector{Tuple{String,Vector{UInt8}}}, x)
    # Lazily load this type's front-end, the display counterpart of the `@bind` path's call in
    # `_do_bind`. Without it `required_assets` only ever fires for a BOUND value, so a type that is
    # merely RETURNED — a `slate_render` component, or a markdown fence's value — emits a mount
    # placeholder for a kind whose module was never registered, and renders nothing at all, silently.
    # Once per type per process (a set lookup after the first), and a no-op for any type without a
    # `required_assets` method — which is every built-in and every plain value.
    try
        SlateExtensionsBase.ensure_widget_assets!(typeof(x))
    catch
    end
    for m in _RICH_MIMES
        if Base.invokelatest(showable, m, x)
            bytes = Base.invokelatest(_mime_bytes, MIME(m), x)
            m == "text/html" && (bytes = _fix_at_refs(bytes))
            push!(chunks, (m, bytes))
            image = startswith(m, "image/")
            hook = _has_figure_hook(x)
            (image || hook) && _figure_remember!(x; hook)
            image || _capture_export_markdown!(chunks, x)
            hook && push!(chunks, (_FIGURE_HOOK_MIME, Vector{UInt8}(first(string(typeof(x)), 200))))
            return true
        end
    end
    return false
end

# `with_render_memo` needs SlateExtensionsBase 0.9.1. Treat it as OPTIONAL: a notebook project that
# declares an older SEB shadows the slate-owned infra env,
# because it comes first on LOAD_PATH. Calling a missing function here raises `UndefVarError` inside
# the caller's `catch`, which drops EVERY rich output to its text repr with nothing logged.
const _RENDER_MEMO_OK = isdefined(SlateExtensionsBase, :with_render_memo)
_RENDER_MEMO_OK ||
    @warn "slate: SlateExtensionsBase $(pkgversion(SlateExtensionsBase)) predates `with_render_memo` — a rich render runs 2-3 times per display (upgrade to 0.9.1)"

# The scan asks the two Slate MIMEs before the rest, and SEB answers `showable` for them by RUNNING
# `slate_render`. `with_render_memo` marks this scan as one display, so those probes and the `show`
# that follows share ONE render (see SEB `render.jl`) — an extension whose render is expensive, or
# opens a session, does the work once. The memo covers only this call and is cleared on the way out,
# so a value shown twice, or changed between two displays, renders again.
_capture_rich!(chunks::Vector{Tuple{String,Vector{UInt8}}}, x) =
    _RENDER_MEMO_OK ? SlateExtensionsBase.with_render_memo(() -> _rich_scan!(chunks, x)) :
                      _rich_scan!(chunks, x)

# Documenter `[foo](@ref)` cross-references render (via Markdown/CommonMark, e.g. a cell's `@doc name`
# output) as `<a href="@ref">…</a>`, whose relative href resolves to `/n/@ref` → 404. Rewrite each to an
# inert `<span class="docref" data-name="…">`: the LIVE notebook wires a click on it to open the docs
# dock for that symbol (see outputs.js), while a static EXPORT — no such handler, no `#nb` styling —
# degrades it to plain text. Either way, no broken link. Guarded on the literal `@ref`, so it's a no-op
# on any other HTML and only ever touches rendered docstrings.
const _ATREF_RE = r"<a href=\"@ref([^\"]*)\">(.*?)</a>"s
_attr_esc(s) = replace(String(s), '&' => "&amp;", '"' => "&quot;", '<' => "&lt;", '>' => "&gt;")
# Decode the HTML entities Markdown emits inside a symbol name (`assign&#33;` → `assign!`, `f&#40;x&#41;`
# → `f(x)`) so `data-name` is the real identifier `openDocsFor()` looks up, not its escaped form.
function _html_unescape(s::AbstractString)
    s = replace(s, r"&#(\d+);" => m -> string(Char(parse(Int, SubString(m, 3, lastindex(m) - 1)))))
    return replace(s, "&amp;" => "&", "&lt;" => "<", "&gt;" => ">", "&quot;" => "\"")
end
function _atref_span(matched::AbstractString)
    m = match(_ATREF_RE, matched)
    tgt = strip(replace(String(m.captures[1]), "%20" => " "))          # explicit `@ref target`, if any
    inner = m.captures[2]                                              # the link's rendered content
    sym = isempty(tgt) ? strip(replace(inner, r"<[^>]*>" => "")) : tgt  # else the symbol it displays
    return string("<span class=\"docref\" data-name=\"", _attr_esc(_html_unescape(sym)), "\">", inner, "</span>")
end
function _fix_at_refs(bytes::Vector{UInt8})
    s = String(copy(bytes))
    occursin("\"@ref", s) || return bytes
    return Vector{UInt8}(replace(s, _ATREF_RE => _atref_span))
end

# A returned collection of figures — every element's richest form an image — is captured as a GALLERY: a
# marker chunk carrying the count, then each figure's own chunks (its image, and its PDF for export). The
# renderer lays the images following the marker out as a grid; anything that reads image chunks one by one
# (snapshots, export) still finds them. Bounded so a long vector of images is not rendered wholesale.
const _GALLERY_MIME = "application/vnd.kaimonslate.gallery"
const _GALLERY_MAX = 64
function _richest_mime(x)
    for m in _RICH_MIMES
        Base.invokelatest(showable, m, x) && return m
    end
    return ""
end
function _capture_gallery!(chunks::Vector{Tuple{String,Vector{UInt8}}}, value)
    (value isa AbstractVector || value isa Tuple) && 2 <= length(value) <= _GALLERY_MAX || return false
    all(x -> startswith(_richest_mime(x), "image/"), value) || return false
    push!(chunks, (_GALLERY_MIME, Vector{UInt8}(string(length(value)))))
    foreach(x -> _capture_rich!(chunks, x), value)
    return true
end

# The figure values that the cells showed, kept for the export. The key is `(cell id, slot)`: slot 0
# is the output of a code cell, slot `i` the `i`-th `{{ }}` or fence value of a markdown cell. The
# first figure of an output is kept, since the export takes one figure for each output. A run of a cell
# replaces all its entries (`run_capture`, `__slate_interp`), and the delete of a cell removes them
# (`__slate_cleanup_cells`).
#
# A value whose type has a figure hook (`slate_export_figure`) stays until then: the export calls the
# hook on it. Any other value (a figure that showed as an image) is kept only for its vector PDF
# (`figure_vector`). Those entries have a bound, because a figure holds its data: the oldest goes when
# there are more than `_FIGURE_KEEP`, and an export that finds none uses the raster that the cell has.
const _FIGURE_KEEP = 32
const _FIGURE_CACHE = Dict{Tuple{String,Int},Any}()
const _FIGURE_ORDER = Tuple{String,Int}[]   # the keys of the entries with no hook, oldest first
const _FIGURE_LOCK = ReentrantLock()

# The marker chunk of an output whose value has a figure hook. Its bytes are the name of the type.
const _FIGURE_HOOK_MIME = "application/vnd.kaimonslate.figure-hook"
# A notebook project can pin a SlateExtensionsBase that has no figure hook: then no value has one.
const _FIGURE_HOOK_OK = isdefined(SlateExtensionsBase, :slate_export_figure)

# True when the type of `x` has a `slate_export_figure` method of its own, for any MIME. The default
# method, which declines, does not count.
function _has_figure_hook(x)
    _FIGURE_HOOK_OK || return false
    f = SlateExtensionsBase.slate_export_figure
    dflt = which(f, Tuple{IO,MIME,Any,Any})
    return any(m -> m !== dflt, Base.invokelatest(methods, f, Tuple{IO,Any,typeof(x),Any}))
end

function _figure_put!(key::Tuple{String,Int}, x, hook::Bool)
    lock(_FIGURE_LOCK) do
        haskey(_FIGURE_CACHE, key) && return
        _FIGURE_CACHE[key] = x
        hook && return
        push!(_FIGURE_ORDER, key)
        while length(_FIGURE_ORDER) > _FIGURE_KEEP
            delete!(_FIGURE_CACHE, popfirst!(_FIGURE_ORDER))
        end
    end
    return nothing
end

# Keep `x` under the figure key of the eval in progress (`run_capture` sets it). An eval with no key
# (not a run of a cell) keeps nothing.
function _figure_remember!(x; hook::Bool = _has_figure_hook(x))
    key = get(task_local_storage(), :slate_figure_key, nothing)
    key === nothing || _figure_put!(key, x, hook)
    return nothing
end

# Remove every entry of cell `cellid`.
_figure_forget!(cellid::AbstractString) = lock(_FIGURE_LOCK) do
    id = String(cellid)
    filter!(e -> e.first[1] != id, _FIGURE_CACHE)
    filter!(k -> k[1] != id, _FIGURE_ORDER)
    return nothing
end

_figure_held(cellid::AbstractString, slot::Integer = 0) =
    lock(() -> get(_FIGURE_CACHE, (String(cellid), Int(slot)), nothing), _FIGURE_LOCK)

# Put back what `_figure_held` returned for the output of code cell `cellid`, for a caller that ran the
# cell again for some other purpose.
function _figure_restore!(cellid::AbstractString, x)
    _figure_forget!(cellid)
    x === nothing || _figure_put!((String(cellid), 0), x, _has_figure_hook(x))
    return nothing
end

"""
    figure_export(cellid, slot, mimes, ctx) -> NamedTuple

The picture of the figure that output `slot` of cell `cellid` showed, from its figure hook
(`slate_export_figure`). The hook gets each MIME of `mimes` in order; the first form that it writes
wins: `(; held = true, mime, bytes)`. The result always has the fields `(; held, mime, bytes, error, type)`;
a field that does not apply is empty. `held` is false when no value is kept for the output, and `mime`
is empty when the value has no hook or each call declines. A call that throws stops the search: `mime`
is empty, `error` is the first line of the error and `type` is the type of the value.
"""
function figure_export(cellid::AbstractString, slot::Integer, mimes, ctx)
    res(held; mime = "", bytes = UInt8[], error = "", type = "") = (; held, mime, bytes, error, type)
    x = _figure_held(cellid, slot)
    x === nothing && return res(false)
    _has_figure_hook(x) || return res(true)
    for m in mimes
        io = IOBuffer()
        ok = try
            Base.invokelatest(SlateExtensionsBase.slate_export_figure, io, MIME(m), x, ctx) === true
        catch e
            msg = strip(sprint(showerror, e))
            return res(true; error = String(first(split(msg, '\n'))), type = string(typeof(x)))
        end
        ok && return res(true; mime = String(m), bytes = take!(io))
    end
    return res(true)
end

"""The picture of the figure that output `slot` of `cell` showed, from its figure hook (`figure_export`):
`(; held, mime, b64, error, type)`. The context fields are those of `SlateExtensionsBase.FigureContext`;
`max_height` 0 means none (a document). `held` is false when the worker keeps no value for the output;
`mime` is empty when the hook declines or throws (`error` then holds the first line of the error)."""
function __slate_export_figure(; cell::String = "", slot::Int = 0, mimes::Vector = Any[], width::Float64 = 0.0,
                               max_height::Float64 = 0.0, scale::Float64 = 2.0, slate_palette::String = "",
                               dark::Bool = false, text_size::Real = 0.0, roles = Dict{String,String}())
    _FIGURE_HOOK_OK || return (; held = false, mime = "", b64 = "", error = "", type = "")
    ctx = SlateExtensionsBase.FigureContext(; width, max_height = max_height > 0 ? max_height : nothing, scale,
                                            slate_palette, dark, text_size = Float64(text_size),
                                            roles = Dict{String,String}(String(k) => String(v) for (k, v) in roles))
    r = figure_export(cell, slot, String[String(m) for m in mimes], ctx)
    return (; r.held, r.mime, b64 = Base64.base64encode(r.bytes), r.error, r.type)
end

# A layer with this many elements goes into the PDF as an image (at twice its size) rather than as
# vector shapes: a heatmap is one rectangle per cell, and a few million of them make a PDF of tens of
# megabytes that takes most of a minute to write. Axes, ticks and text stay vector. A layer the cell
# set `rasterize` on itself is left as it is.
const _RASTERIZE_ABOVE = 20_000

_latest_prop(p, k) = Base.invokelatest(getproperty, p, k)
_plot_size(p) = maximum((a = try; Base.invokelatest(getindex, Base.invokelatest(getindex, p, i)); catch; nothing; end;
                         a isa AbstractArray ? length(a) : 0) for i in 1:3; init = 0)

function _dense_layers(x)
    M = _loaded_makie()
    M === nothing && return Any[]
    sc = try; Base.invokelatest(M.get_scene, x); catch; return Any[]; end
    plots = try; Base.invokelatest(M.collect_atomic_plots, sc); catch; return Any[]; end
    # Unset is `false` or `0`, depending on the Makie version.
    return Any[(p, r) for p in plots
               for r in (try; Base.invokelatest(getindex, _latest_prop(p, :rasterize)); catch; nothing; end,)
               if (r === false || r === 0) && _plot_size(p) > _RASTERIZE_ABOVE]
end

# The PDF of `x`, its dense layers drawn as images for the length of the render.
function _vector_bytes(x)
    dense = _dense_layers(x)
    try
        for (p, _) in dense; Base.invokelatest(setproperty!, p, :rasterize, 2); end
        return Base.invokelatest(_mime_bytes, MIME(_EXPORT_VEC_MIME), x)
    finally
        for (p, r) in dense; try; Base.invokelatest(setproperty!, p, :rasterize, r); catch; end; end
    end
end

"""
    figure_vector(cellid) -> Union{Vector{UInt8},Nothing}

The PDF of the figure cell `cellid` last showed, rendered now. `nothing` when no figure is held for
it or the figure has no PDF form. `show` is called directly rather than gated on `showable`:
CairoMakie answers `showable` for its active output type only (png by default), yet renders a PDF.
"""
function figure_vector(cellid::AbstractString)
    x = _figure_held(cellid)
    x === nothing && return nothing
    bytes = try; _vector_bytes(x); catch; return nothing; end
    return isempty(bytes) ? nothing : bytes
end

# A value shown as HTML, LaTeX or a Slate display MIME (`slate_render`) that can also show itself as
# markdown (a table of formulas, a derivation with notes) is captured in that form too. Typst can't
# typeset HTML, and LaTeX built for KaTeX can lean on commands mitex lacks; markdown with `$…$` math
# goes through cmarker and mitex like a markdown cell, so it prints as text and formulas rather than
# a screenshot. The chunk follows the form it restates, which is how `_render_chunks` knows to leave
# it out.
const _EXPORT_MD_MIME = "text/markdown"

# `Markdown.plain`, which is what `show` with `text/markdown` calls for an `MD`, prints text as it is.
# A literal `*`, `_`, `$`, `\`, or a line that starts with `#`, `-` or `1.` reads back as markup. So
# `_\* note_` becomes `** note*`. The export reads this form with a CommonMark parser, so the text
# nodes of a copy of the tree get backslash escapes before `plain` prints it. `Markdown.plain` and
# `plaininline` stay as they are. These stay as they are: `Code`, `LaTeX`, `HorizontalRule`, a link
# target, a value that is not a string, a string at block level (`plain` prints it quoted, with
# `show`), the title of an `Admonition` (it sits in quotes) and the id of a `Footnote`. A string that
# a cell interpolates into a paragraph is text, so it gets the escapes.
#
# Where the text can start markup, the character gets a backslash: `\`, `` ` ``, `*`, `_`, `]`, `$`
# and `~` everywhere, `<` before a tag and `&` before an entity, and `#`, `>`, `+`, `-`, `=`, `!`
# and `1.` (a number, a dot and a space) at the start of a line. So "non-linear" and "3.14" stay
# readable, except at the start of a line or a table cell. A `|` after a line break gets one too: a
# line of `|` cells before a delimiter row makes a table. A `|` inside a table cell is escaped by
# `plain` itself, and a cell has no line break.
#
# A `[` gets no backslash. The PDF path reads `\[…\]` as display math (`_md_segments`), and an escaped
# `]` already stops a link, an image, a footnote and a `[@ref]`. Two cases need the `[` as an entity
# (`&#91;`, which CommonMark and cmarker read as `[`): inside the text of a link or an image, where
# it pairs with the `]` of that node, and after a backslash (`\\[`), where `_md_segments` would read
# `\[` as the start of display math. `(` after a backslash gets the same treatment for `\(`.
#
# `before_link` is true for the text that comes just before a link: a `!` at its end would make the
# link an image.
function _md_escape(s::AbstractString; before_link::Bool = false)
    # Any one of `\`, `` ` ``, `*`, `_`, `]`, `$`, `~`; a `<` before a letter, `/`, `!` or `?` (the
    # start of an HTML tag or comment); a `&` before `name;` or `#123;` (an entity).
    s = replace(s, r"[\\`*_\]$~]|<(?=[A-Za-z/!?])|&(?=#?\w+;)" => c -> "\\" * c)
    # A `!` at the very end of the text: with the link after it, `![…](…)` is an image.
    before_link && (s = replace(s, r"!\z" => "\\!"))
    # At the start of each line, after up to 3 spaces: `#` (heading), `>` (quote), `+`/`-` (list
    # item, rule), `=` (setext underline) or `!` (`!!!` admonition).
    s = replace(s, r"^([ ]{0,3})([#>+\-=!])"m => s"\1\\\2")
    # A `|` after a line break and up to 3 spaces: a row of table cells. `(?<=\n)` and not `^`, so
    # the first line of the text is left to `_md_paragraph`, and a table cell (no line break) is
    # left to `plain`.
    s = replace(s, r"(?<=\n)([ ]{0,3})\|" => s"\1\\|")
    # At the start of each line, after up to 3 spaces: digits, then `.` or `)`, then a space, a tab
    # or the end of the line (an ordered list item). "3.14" has no space after the dot, so it stays.
    s = replace(s, r"^([ ]{0,3}\d+)([.)])(?=[ \t]|$)"m => s"\1\\\2")
    # A `[` or `(` just after a backslash: `\[` and `\(` would open a formula in `_md_segments`.
    # The backslash stays; the bracket becomes an entity.
    return replace(s, r"(?<=\\)[\[(]" => c -> c == "[" ? "&#91;" : "&#40;")
end

# The closing `#` run of a heading (`# Use #`) is markup, and so is a heading text that is only `#`s.
# The pattern: one or more `#` at the end of the text, then only spaces or tabs, with a space, a tab
# or the start of the text before them (`(?<![^ \t])`). So the `#` of "C#" stays.
_md_closing_hash(s::AbstractString) = replace(s, r"(?<![^ \t])#+[ \t]*\z" => m -> "\\" * m)

# A hard line break. `Markdown.plain` prints a `LineBreak` as a bare newline, which a reader takes
# as a soft break.
struct _MdHardBreak end
Markdown.plaininline(io::IO, ::_MdHardBreak) = print(io, "\\\n")

# A vector of inline content is one run of text. The parser splits the text at an escaped character
# (`1\. a` is "1" then ". a", `&\*` is "&" then "*"), so the neighbouring strings join first. Then
# the `<` and `&` rules and the line-start rules see the whole text. The join writes into one buffer, so it takes linear time.
function _md_inline(xs::AbstractVector)
    out, buf = Any[], IOBuffer()
    flush!(before_link) = position(buf) > 0 && push!(out, _md_escape(String(take!(buf)); before_link))
    for x in xs
        if x isa AbstractString
            print(buf, x)
        else
            flush!(x isa Markdown.Link)
            push!(out, _md_escape_tree(x))
        end
    end
    flush!(false)
    return out
end
_md_inline(s::AbstractString) = _md_escape(s)
_md_inline(x) = _md_escape_tree(x)

function _md_header_text(text)
    out = _md_inline(text)
    out isa AbstractString && return _md_closing_hash(out)
    out isa AbstractVector && !isempty(out) && out[end] isa AbstractString &&
        (out[end] = _md_closing_hash(out[end]))
    return out
end

# In the text of a link or an image, a `[` pairs with the `]` of that node. An entity does not.
_md_nobracket(s::AbstractString) = replace(s, "[" => "&#91;")
_md_nobracket(xs::AbstractVector) = Any[_md_nobracket(x) for x in xs]
_md_nobracket(x::Union{Markdown.Bold, Markdown.Italic}) = typeof(x)(_md_nobracket(x.text))
_md_nobracket(x) = x

# The content of a paragraph. A hard break with nothing after it means nothing, and `plain` would
# print a stray backslash for it. A `|` at the start of the paragraph needs the escape that
# `_md_escape` gives only after a line break.
function _md_paragraph(content)
    content isa AbstractVector || return _md_inline(content)
    n = findlast(x -> !(x isa Markdown.LineBreak), content)
    out = _md_inline(n === nothing ? empty(content) : content[1:n])
    # A `|` at the start of the first string, after up to 3 spaces: the first line of a table row.
    !isempty(out) && out[1] isa AbstractString && (out[1] = replace(out[1], r"^([ ]{0,3})\|" => s"\1\\|"))
    return out
end

# The copy of a node with its text escaped. A vector here holds blocks, the items of a list or the
# rows of a table. A vector of inline content goes through `_md_inline`.
_md_escape_tree(xs::AbstractVector) = Any[_md_escape_tree(x) for x in xs]
_md_escape_tree(x) = x
_md_escape_tree(md::Markdown.MD) = Markdown.MD(_md_escape_tree(md.content), md.meta)
_md_escape_tree(x::Markdown.Paragraph) = Markdown.Paragraph(_md_paragraph(x.content))
_md_escape_tree(x::Markdown.Header{N}) where {N} = Markdown.Header{N}(_md_header_text(x.text))
_md_escape_tree(x::Markdown.Bold) = Markdown.Bold(_md_inline(x.text))
_md_escape_tree(x::Markdown.Italic) = Markdown.Italic(_md_inline(x.text))
_md_escape_tree(x::Markdown.Link) = Markdown.Link(_md_nobracket(_md_inline(x.text)), x.url)
_md_escape_tree(x::Markdown.Image) = Markdown.Image(x.url, _md_nobracket(_md_escape(x.alt)))
_md_escape_tree(x::Markdown.List) = Markdown.List(_md_escape_tree(x.items), x.ordered, x.loose)
_md_escape_tree(x::Markdown.BlockQuote) = Markdown.BlockQuote(_md_escape_tree(x.content))
_md_escape_tree(x::Markdown.Admonition) = Markdown.Admonition(x.category, x.title, _md_escape_tree(x.content))
_md_escape_tree(x::Markdown.Footnote) = Markdown.Footnote(x.id, _md_escape_tree(x.text))
_md_escape_tree(x::Markdown.Table) =
    Markdown.Table(Vector{Any}[Any[_md_inline(c) for c in row] for row in x.rows], x.align)
_md_escape_tree(::Markdown.LineBreak) = _MdHardBreak()

"""
The markdown text of `md`, with the escapes that keep its text literal for a CommonMark reader.
Constructs that CommonMark does not read (a footnote) print as `Markdown.plain` prints them.
"""
_markdown_source(md::Markdown.MD) = Markdown.plain(_md_escape_tree(md))

function _capture_export_markdown!(chunks::Vector{Tuple{String,Vector{UInt8}}}, x)
    any(c -> c[1] == _EXPORT_MD_MIME, chunks) && return
    try
        Base.invokelatest(showable, MIME(_EXPORT_MD_MIME), x) || return
        bytes = x isa Markdown.MD ? Vector{UInt8}(_markdown_source(x)) :
                Base.invokelatest(_mime_bytes, MIME(_EXPORT_MD_MIME), x)
        isempty(bytes) || push!(chunks, (_EXPORT_MD_MIME, bytes))
    catch
    end
    return
end

function Base.display(d::_CaptureDisplay, x)
    _capture_rich!(d.chunks, x) && return nothing
    throw(MethodError(display, (d, x)))   # let the stack fall through to text
end

# A task-local capture display for the worker's PARALLEL evaluators. One instance is pushed onto the
# display stack ONCE (at worker start); each `display(x)` routes to the CURRENT task's chunk vector
# (set in task-local storage by DemuxCapture), so concurrent cells don't cross-capture. Non-cell tasks
# (no `:slate_chunks`) fall through to the rest of the stack.
struct _DemuxDisplay <: AbstractDisplay end
function Base.display(d::_DemuxDisplay, x)
    chunks = get(task_local_storage(), :slate_chunks, nothing)
    (chunks !== nothing && _capture_rich!(chunks, x)) && return nothing
    throw(MethodError(display, (d, x)))
end

# ── Output-capture strategy (pluggable) ─────────────────────────────────────────────────────────
# `run_capture` redirects a cell's stdout/stderr/display while it evals. That's PROCESS-GLOBAL, fine
# for the one-at-a-time in-process kernel — but the gate worker runs a POOL of cells at once, so it
# needs TASK-LOCAL capture instead. Both implement the same 3-step contract; run_capture is otherwise
# identical, so all the value/MIME/binds/trace/overflow logic is shared.
abstract type OutputCapture end

# A capture buffer that can be READ WHILE IT IS BEING WRITTEN. Cell output used to reach the page
# only when the cell finished, so a loop printing a progress bar showed nothing until it was over —
# precisely when the progress stopped being useful. `run_capture` samples these on a timer to stream
# a live frame, and the cell's own `print` runs on a different task, so both sides take the lock.
# Uncontended that is tens of nanoseconds against the cost of the print itself.
mutable struct StreamBuf <: IO
    buf::IOBuffer
    lk::ReentrantLock
end
StreamBuf() = StreamBuf(IOBuffer(), ReentrantLock())

Base.unsafe_write(s::StreamBuf, p::Ptr{UInt8}, n::UInt) = lock(() -> unsafe_write(s.buf, p, n), s.lk)
Base.write(s::StreamBuf, b::UInt8) = lock(() -> write(s.buf, b), s.lk)
Base.flush(::StreamBuf) = nothing
Base.isopen(::StreamBuf) = true
Base.iswritable(::StreamBuf) = true
Base.isreadable(::StreamBuf) = false
Base.displaysize(::StreamBuf) = (24, 80)

"""
Bytes appended since offset `from`, as `(text, new_offset)`, WITHOUT consuming them (the cell keeps
writing after this returns). Slicing at a byte offset can split a multi-byte character; that is safe
here because the only consumer is `feed!`, which holds a partial character back until it completes.
"""
function _since(s::StreamBuf, from::Int)
    lock(s.lk) do
        n = s.buf.size
        n <= from && return ("", from)
        return (String(s.buf.data[(from + 1):n]), n)
    end
end
"The final contents, consumed."
_takeall!(s::StreamBuf) = lock(() -> String(take!(s.buf)), s.lk)

# Drain `io` into `sb` until it closes. Replaces a single blocking `read(io, String)`, which by
# definition couldn't hand anything over until the cell was done.
function _pump!(io, sb::StreamBuf)
    try
        while !eof(io)
            chunk = readavailable(io)
            isempty(chunk) || lock(() -> write(sb.buf, chunk), sb.lk)
        end
    catch                                     # the pipe closing under us is the normal exit
    end
    return nothing
end

# Process-global redirect + pushdisplay — one cell at a time (in-process kernel, and the worker's
# serial lane). Exactly the original behaviour.
mutable struct RedirectCapture <: OutputCapture
    disp::Any; orig_out::Any; rd::Any; wr::Any; reader::Any; orig_err::Any; rde::Any; wre::Any; ereader::Any
    sout::StreamBuf; serr::StreamBuf
    RedirectCapture() = new(ntuple(_ -> nothing, 9)..., StreamBuf(), StreamBuf())
end
function _begin_capture!(c::RedirectCapture, chunks)
    c.disp = _CaptureDisplay(chunks); pushdisplay(c.disp)
    c.orig_out = stdout; (c.rd, c.wr) = redirect_stdout(); c.reader = @async _pump!(c.rd, c.sout)
    c.orig_err = stderr; (c.rde, c.wre) = redirect_stderr(); c.ereader = @async _pump!(c.rde, c.serr)
    return nothing
end
# The (now redirected) stderr, declared colour-capable so `@warn`/`@info` come through styled. The
# wrapper is needed because `redirect_stderr` binds a raw Pipe, which answers `:color => false`.
# Only the LOGGER can be wrapped this way: `printstyled` from cell code consults `Base.stdout`
# itself, and making that report colour means rebinding it — which demux.jl does once at worker
# startup, and which would be far too expensive to do per capture. So on this (in-process) strategy
# logging is coloured and `printstyled` is not; the gate worker, where notebooks actually run, gets
# both via DemuxIO.
_logio(c::RedirectCapture) = IOContext(stderr, :color => true)
function _finish_capture!(c::RedirectCapture)
    redirect_stdout(c.orig_out); redirect_stderr(c.orig_err)
    close(c.wr); close(c.wre)
    try; popdisplay(c.disp); catch; end
    wait(c.reader); wait(c.ereader)           # let the pumps drain what's left in the pipes
    return (_takeall!(c.sout), _takeall!(c.serr))
end

# Task-local capture via the worker's installed DemuxIO + _DemuxDisplay (see demux.jl). Concurrency-
# safe: every key lives in THIS task's storage, so parallel evaluators never share a buffer. Requires
# the demux to be installed as Base.stdout/stderr and a `_DemuxDisplay` on the stack (worker start).
mutable struct DemuxCapture <: OutputCapture
    out::StreamBuf; err::StreamBuf
    DemuxCapture() = new(StreamBuf(), StreamBuf())
end
function _begin_capture!(c::DemuxCapture, chunks)
    tls = task_local_storage()
    tls[:slate_out] = c.out; tls[:slate_err] = c.err; tls[:slate_chunks] = chunks
    return nothing
end
_logio(::DemuxCapture) = stderr            # stderr IS the demux → routes to this task's :slate_err
function _finish_capture!(c::DemuxCapture)
    tls = task_local_storage()
    for k in (:slate_out, :slate_err, :slate_chunks); haskey(tls, k) && delete!(tls, k); end
    return (_takeall!(c.out), _takeall!(c.err))
end

# Drop a trailing `# …` line comment, ignoring `#` inside a "…" string (so
# `foo("#");` keeps its `;`). Only `"` strings are tracked — `'` is left alone to
# avoid confusing adjoint (`a'`) with a char literal.
function _strip_trailing_comment(line::AbstractString)
    instr = false; i = firstindex(line)
    while i <= lastindex(line)
        c = line[i]
        if instr
            c == '"' && (instr = false)
            c == '\\' && i < lastindex(line) && (i = nextind(line, i))
        elseif c == '"'
            instr = true
        elseif c == '#'
            return rstrip(line[1:prevind(line, i)])
        end
        i = nextind(line, i)
    end
    return rstrip(line)
end

# True if a cell is "quiet" — its last non-blank, non-comment line ends in `;`
# (like the REPL / Jupyter, where a trailing `;` suppresses the value's display).
function _is_quiet_cell(source::AbstractString)
    for raw in Iterators.reverse(split(String(source), '\n'))
        code = _strip_trailing_comment(raw)
        isempty(code) && continue                    # blank/comment-only → look further up
        return endswith(code, ';')
    end
    return false
end

# ── The cell's logger ────────────────────────────────────────────────────────
# Wraps the ConsoleLogger a cell's `@info`/`@warn` print through, to do two things the console
# can't. Everything it doesn't claim passes to the parent untouched.
#
# 1. PROGRESS. Julia's de-facto progress standard (ProgressLogging.jl, consumed by Pluto / VS Code /
#    Juno / TerminalLoggers) is a LOG RECORD carrying a `progress` value (a Float 0..1, `nothing`,
#    or "done") at `LogLevel(-1)`, identified by its log `id`. Those records are funnelled into the
#    SAME sink as a manual `slate_progress(frac; msg)` call — so a plain `@progress for …` loop, or
#    any library that speaks the protocol, drives the cell meter with ZERO extra work. No dep on
#    ProgressLogging: we match the `:progress` kwarg, which IS the wire protocol.
#
# 2. RE-RUN NOISE. A warning that only fires because a cell ran twice is not telling the reader
#    anything — re-running is the normal operation here, not a mistake. See `_rerun_noise`.
#
# A `SlateExtensionsBase.HookLogger` rather than a logger type of its own: a worker booted from a
# sysimage has package compilers in it (GPUCompiler) that ask the current logger for its level from
# the world the image was built in, where a type defined here does not exist yet.
# `sink` is (id, frac::Float64, msg::String, done::Bool) -> Any, the cell's progress channel.
_CellLogger(parent::Logging.AbstractLogger, sink) =
    SlateExtensionsBase.HookLogger(parent, (inner, args...; kwargs...) -> _cell_log(inner, sink, args...; kwargs...);
        min_level = min(Logging.LogLevel(-1), Logging.min_enabled_level(parent)),
        shouldlog = (_...) -> true)                                     # filter in `_cell_log`

# The cell that progress reported from the current task belongs to. Set around the cell's evaluation,
# and a task the cell spawns inherits it, so a `Threads.@spawn`ed loop calling `slate_progress` is
# attributed to the cell that started it. "" outside a cell eval.
const _CELL_ID = Base.ScopedValues.ScopedValue("")
function _current_cell_id()
    c = _CELL_ID[]
    isempty(c) || return c
    return String(get(task_local_storage(), :slate_cell, ""))
end

_progress_frac(p) = p === nothing                  ? 0.0 :
                    p isa AbstractString           ? (p == "done" ? 1.0 : 0.0) :
                    p isa Real                     ? (isnan(p) ? 0.0 : clamp(Float64(p), 0.0, 1.0)) : 0.0

# Warnings that a notebook provokes by construction, not by anything the reader did wrong.
#
# `@doc` warns when a docstring lands on a signature that already has one. A cell that defines a
# documented function does exactly that on every re-run, so the warning fires on the ordinary case
# and there is no version of the cell that avoids it. The one thing it could genuinely flag — the
# SAME function documented in two different cells — the cell header already reports, as the
# `dupdefs` badge, where the reader can see both cells rather than a message about neither.
#
# Matched on the message rather than the log `id`, which is a hash of the source position and so
# changes between Julia versions. If Base rewords it the warning comes back, which is the right way
# for this to fail: noise returns, nothing gets hidden that shouldn't be.
_rerun_noise(_module, message) =
    _module === Base.Docs && startswith(string(message), "Replacing docs for")

function _cell_log(parent, sink, level, message, _module, group, id, file, line; kwargs...)
    # A stopped cell ends at its next log record. Julia's logging macros catch what a logger throws
    # and log it as an error record, so the stop is thrown again from that record, and reaches the cell.
    slate_checkpoint()
    if haskey(kwargs, :progress)                                            # a progress record → cell meter
        p = kwargs[:progress]
        # The log `id` keys the bar — each `@withprogress` scope (nested loops, parallel tasks) has
        # its own, so they render as separate bars. `progress="done"` ends a scope → remove its bar
        # (else each new nested scope's fresh id would pile up).
        bid = id === nothing ? "" : string(id)
        try; sink(bid, _progress_frac(p), message === nothing ? "" : string(message), p === "done"); catch; end
        return nothing                                                      # consume (don't echo to stderr)
    end
    _rerun_noise(_module, message) && return nothing
    Logging.shouldlog(parent, level, _module, group, id) &&
        Logging.handle_message(parent, level, message, _module, group, id, file, line; kwargs...)
    return nothing
end

# ── Live output streaming ────────────────────────────────────────────────────
# A cell's stdout/stderr only ever reached the page when the cell FINISHED, so a loop printing a
# progress bar showed nothing for its whole run and then dumped the result — useless exactly while
# the progress mattered. A watchdog task samples the capture buffers on a timer, cooks them
# (termcook.jl) and pushes a frame when the text CHANGED.
#
# Sampling rather than write-triggered notification is the point: a cell printing in a tight loop
# produces frames at its own rate, not the browser's, and cooking already collapses a thousand
# redraws into one line. So the cost is fixed per second regardless of how noisy the cell is. Frames
# are advisory — the authoritative output still rides with the cell result, so dropping one costs
# nothing and no acknowledgement is needed.
const _CELLOUT_HZ = 10                  # frames/second: reads as live, too cheap to notice
const _CELLOUT_MAX = 20_000             # chars per stream per frame — a live view only needs the tail
const _CELLOUT_ROWS = 400               # ...and only the last few hundred LINES of it (see below)

_stream_bufs(c::DemuxCapture) = (c.out, c.err)
_stream_bufs(c::RedirectCapture) = (c.sout, c.serr)
_stream_bufs(::OutputCapture) = nothing          # a strategy that can't be sampled simply doesn't stream

_stream_tail(s::AbstractString) =
    length(s) <= _CELLOUT_MAX ? s : string("…\n", last(s, _CELLOUT_MAX))

# Start sampling; returns a handle to stop it (or `nothing` when there's nowhere to send frames).
function _start_cellout(capture::OutputCapture, sink, cid::AbstractString)
    (sink === nothing || isempty(cid)) && return nothing
    bufs = _stream_bufs(capture)
    bufs === nothing && return nothing
    stop = Threads.Atomic{Bool}(false)
    task = @async begin
        # ONE screen per stream, fed only the bytes that are new since the last tick. Re-cooking the
        # whole buffer every frame would be quadratic over a chatty cell; `feed!` is incremental and
        # carries a split escape sequence or character across the tick boundary, so this is both
        # cheaper and exactly the path the chunk-splitting tests cover.
        screens = (TermScreen(), TermScreen())
        offs = [0, 0]
        prev_out = ""; prev_err = ""
        try
            while !stop[]
                sleep(1 / _CELLOUT_HZ)
                stop[] && break
                fresh = false
                for i in 1:2
                    (text, off) = _since(bufs[i], offs[i])
                    isempty(text) && continue
                    offs[i] = off
                    feed!(screens[i], text)
                    fresh = true
                end
                fresh || continue
                # Only the tail is rendered. `feed!` is incremental but `screen_text` walks the grid,
                # so asking for the whole transcript ten times a second would grow with the output
                # and undo what the incremental feed just bought.
                o = _stream_tail(screen_text(screens[1]; last_rows = _CELLOUT_ROWS))
                e = _stream_tail(screen_text(screens[2]; last_rows = _CELLOUT_ROWS))
                if o != prev_out || e != prev_err
                    prev_out = o; prev_err = e
                    sink(cid, o, e)
                end
            end
        catch                              # a sampling failure must never touch the cell's own run
        end
    end
    return (stop, task)
end

function _stop_cellout(handle)
    handle === nothing && return nothing
    handle[1][] = true
    return nothing
end

# Where a streamed frame goes: the namespace's injected `__slate_cellout` (worker → PUB on the gate
# stream; in-process → straight to the server callback), or nowhere on a bare module (tests).
function _cellout_sink(mod::Module)
    _ns_defined(mod, :__slate_cellout) || return nothing
    f = _ns_read(mod, :__slate_cellout)
    return (cid, o, e) -> (try; Base.invokelatest(f, cid, o, e); catch; end)
end

# Read a notebook-namespace binding (`slate_emit`, `slate_on`, `slate_progress`, …) that was
# `Core.eval`'d into `mod`. On Julia 1.12 a global bound in a NEWER world than the running eval
# triggers a "access to binding … in a world prior to its definition world" warning on every cell;
# reading it via `invokelatest` (latest world) is the documented fix and keeps the same value.
_ns_read(mod::Module, name::Symbol) = Base.invokelatest(getfield, mod, name)

# `isdefined`'s world-age twin: on Julia 1.12 a plain `isdefined(mod, name)` for a global bound in a
# NEWER world than the running eval trips the SAME "access to binding … in a world prior to its
# definition world" warning as a direct read. Probe presence at the latest world so the guard is quiet.
_ns_defined(mod::Module, name::Symbol) = Base.invokelatest(isdefined, mod, name)

# The progress sink for `mod`: the namespace's injected `slate_progress` (in-process → live cell
# update; worker → PUB on the gate stream), or a no-op on a bare module (tests).
function _progress_sink(mod::Module)
    _ns_defined(mod, :slate_progress) || return (_i, _f, _m, _d) -> nothing
    sp = _ns_read(mod, :slate_progress)
    return (i, f, m, d) -> (try; Base.invokelatest(sp, f; msg = m, id = i, done = d); catch; end)
end

"""
    run_capture(mod, source) -> NamedTuple

Evaluate `source` in module `mod`, capturing stdout (async-read to avoid
deadlock), rich display output + the returned value's MIME (or an ECharts spec),
a text/plain repr fallback, eval duration, and any thrown error + backtrace.

Returns the wire form:
`(stdout::String, mime::Vector{Tuple{String,Vector{UInt8}}}, echarts::Vector{Any},
  tables::Vector{Any}, binds::Vector{NamedTuple}, value_repr::String,
  exception::Union{String,Nothing}, backtrace::Union{String,Nothing},
  duration_ms::Float64)`. `binds` are the `@bind` controls declared this eval
(`(name, kind, params, value)` each), for the host to render.
"""
# Slate's task-local EXECUTION CONTEXT, exposed to cell code as `task_local_storage()[:slate_ctx]` — a
# generic `(; region, notebook, side, emit, regions)` any package can read WITHOUT depending on
# KaimonSlate (a zero-dependency convention: e.g. a region-aware DSL that defaults its `region`/`emit`
# args from it). `emit` is the module's OWN `slate_emit` (worker → gate stream; in-process → SSE), so a
# value pushed through it lands on the right transport. `region` is the effective side as a Symbol
# (`nothing` on the main kernel), `side` its string spelling (`""` = main), `regions` the declared
# region names. Built on the eval side (only there is the module's live `slate_emit` known).
# The OUTBOUND half of the seam (code → Slate): a running cell / a package it calls DECLARES an effect
# ("establish this on every worker", "memoize me", …) which the hub harvests and acts on. Transport-free —
# just pushes to the task-local `:slate_effects` sink, attributed to the executing statement
# (`:slate_stmt`); `run_capture` resolves the statement index → source and returns the records in the wire.
# A no-op outside a harvesting eval (no sink), so a package can call it unconditionally.
function _slate_effect(kind::Symbol; names = Symbol[], data...)
    sink = get(task_local_storage(), :slate_effects, nothing)
    sink === nothing && return nothing
    push!(sink, (; kind = Symbol(kind),
                   names = Symbol[Symbol(n) for n in names],
                   stmt = Int(get(task_local_storage(), :slate_stmt, 0)),
                   data = NamedTuple(data)))
    return nothing
end

# ── Generated assets: `save_asset`, the write-side dual of `@asset` ────────────────────────────────
# `@asset "file"` pulls a tracked sibling FILE into a cell (an INPUT). `save_asset(name, data)` pushes
# GENERATED bytes OUT into the asset system: stored as a cell OUTPUT (rides with memo, blob'd + served
# live, inlined/published in a static export), referenced elsewhere — a client widget or a chart — by
# the returned handle. Transport-free like `slate_effect`: just a task-local push, harvested into the
# wire (`CellOutput.assets`); a no-op outside a harvesting eval.
struct AssetRef
    name::String
    path::String   # page-local logical path, e.g. "data/airports-1a2b3c4d.json" — stable across contexts
    mime::String
    nbytes::Int    # byte size (-1 until server-encoded, e.g. a JSON value)
    dtype::Union{String,Nothing}          # packed numeric array element type, else nothing
    shape::Union{Vector{Int},Nothing}     # array dimensions, else nothing
    created::Float64
end
AssetRef(name, path, mime) = AssetRef(name, path, mime, -1, nothing, nothing, time())
# Interpolates to its logical path, so `Slate.asset("$ref")` / a spec URL just uses the ref inline.
Base.print(io::IO, r::AssetRef) = print(io, r.path)
_asset_human_bytes(n) = n < 0 ? "—" : n < 1024 ? "$(n) B" :
    n < 1024^2 ? string(round(n/1024; digits=1), " KB") :
    n < 1024^3 ? string(round(n/1024^2; digits=1), " MB") : string(round(n/1024^3; digits=1), " GB")
# A returned `AssetRef` renders a compact summary (a cell that ends in `save_asset(…)` shows what it made).
function Base.show(io::IO, ::MIME"text/plain", r::AssetRef)
    print(io, "AssetRef  ", r.path)
    r.dtype === nothing || print(io, "\n  array   ", r.dtype, r.shape === nothing ? "" : "  " * join(r.shape, "×"))
    print(io, "\n  mime    ", r.mime, "   ", _asset_human_bytes(r.nbytes))
    print(io, "\n  load    Slate.asset(\"", r.path, "\")")
end
Base.show(io::IO, r::AssetRef) = print(io, "AssetRef(", repr(r.path), ")")

# An asset `name`'s extension: one in the name wins, otherwise it's derived from `mime` (defaulting to
# a raw blob). The filename-safe base is `_asset_base`, which this deliberately does not duplicate.
function _asset_ext(name::AbstractString, mime::AbstractString)
    _, dotext = splitext(String(name))
    return isempty(dotext) ? _asset_ext_for(mime) : lstrip(dotext, '.')
end
_asset_ext_for(mime::AbstractString) =
    occursin("json", mime) ? "json" : occursin("csv", mime) ? "csv" :
    startswith(mime, "text/") ? "txt" : "bin"
_asset_mime_for(ext::AbstractString) =
    ext == "json" ? "application/json" : ext == "csv" ? "text/csv" :
    ext in ("txt", "md") ? "text/plain" : ext == "bin" ? "application/octet-stream" :
    ext == "png" ? "image/png" : "application/octet-stream"

# Numeric eltype → a compact dtype tag the client maps to a TypedArray. `nothing` ⇒ not a packable
# array element (fall through to JSON). The table is `SlateExtensionsBase.DTYPES`.
_asset_dtype(::Type{T}) where {T} = SlateExtensionsBase.dtype_tag(T)

# A path-safe stem for an asset name. Julia names are routinely non-ASCII (`σ`, `θ`, `Δt`), and blanket
# substitution collapses them: `σ_replay` and `θ_replay` both become `__replay`. The content hash in the
# filename keeps those DISTINCT and correct, but the readable half becomes useless exactly when someone
# is trying to work out which asset is which. Keep the ASCII that survives, and when anything was
# replaced, append a short digest of the ORIGINAL name so the stem stays unique and stable per name.
function _asset_base(name::AbstractString)
    stem = first(splitext(String(name)))
    isempty(stem) && return "asset"
    safe = replace(stem, r"[^A-Za-z0-9._-]" => "_")
    safe == stem && return safe
    return string(safe, "-", string(hash(stem) % UInt16; base = 36))
end
# Short id → cache-bust + dedup. The id goes in the FILENAME of an exported asset, so it must be the
# same on every Julia version. `hash` is not: 1.12 and 1.13 disagree on the same bytes, which would
# rename every asset in a published site on a Julia upgrade and give two collaborators different
# names for identical content, which defeats the dedup.
# Bytes take a plain SHA-256: equal bytes give an equal id on every Julia. `slate_fingerprint` gives
# the same identity for bytes, but it writes a tag and a 64-bit value for each byte, so it hashes
# 9 times the data. Any other value takes `slate_fingerprint`, because `hash` also leaks the Dict
# iteration order that the JSON branch below passes in.
_asset_hash(x::AbstractVector{UInt8}) = bytes2hex(SHA.sha256(x))[1:8]
_asset_hash(x) = slate_fingerprint(x)[1:8]

function _asset_push!(rec)
    rec = merge(rec, (; created = time()))   # stamp when the cell produced it (survives memo restore)
    sink = get(task_local_storage(), :slate_assets, nothing)
    sink === nothing || push!(sink, rec)
    nbytes = hasproperty(rec, :bytes) ? length(rec.bytes) : -1   # a JSON value's size is known once encoded
    return AssetRef(rec.name, rec.path, rec.mime, nbytes,
                    hasproperty(rec, :dtype) ? rec.dtype : nothing,
                    hasproperty(rec, :shape) ? collect(Int, rec.shape) : nothing, rec.created)
end

"""
    save_asset(name, data; mime="", dtype=nothing) -> AssetRef

Register `data` as a named front-end asset produced by this cell — the write-side dual of `@asset`.
Returns an `AssetRef` that interpolates to a stable, page-local path; load it client-side with
`Slate.asset(ref)`. Handles Julia values by type:
- a **numeric array/matrix** → packed as raw column-major binary + `{dtype, shape, order}`, so a client
  reads it straight into a `Float32Array` (`Slate.asset` yields `{data, dtype, shape, order}`). `dtype=`
  downcasts (e.g. `dtype=Float32`);
- a **`String`** → raw text, a **`Vector{UInt8}`** → raw bytes (give `mime=`);
- **any other value** (Dict, NamedTuple, …) → JSON (encoded server-side; must be JSON-able).

The bytes ride with the cell's memo, are served live, and are inlined (standalone) or published as a
sibling (site) — so a widget/chart works live, offline, and hosted alike.
"""
function _save_asset(name::AbstractString, data; mime::AbstractString = "", dtype = nothing)
    # Numeric array (not a raw byte vector) → column-major binary + shape/dtype/order.
    if data isa AbstractArray && !(data isa AbstractVector{UInt8}) && eltype(data) <: Real
        A  = dtype === nothing ? data : dtype.(data)
        dt = _asset_dtype(eltype(A))
        if dt !== nothing
            bytes = Vector{UInt8}(reinterpret(UInt8, vec(collect(A))))
            m = isempty(mime) ? "application/octet-stream" : String(mime)
            path = string("data/", _asset_base(name), "-", _asset_hash(bytes), ".", dt, ".bin")
            return _asset_push!((; name = String(name), path, mime = m, bytes,
                                   dtype = dt, shape = collect(Int, size(A)), order = "col"))
        end
    end
    if data isa AbstractVector{UInt8} || data isa AbstractString
        bytes = data isa AbstractString ? Vector{UInt8}(codeunits(String(data))) : Vector{UInt8}(data)
        deft  = data isa AbstractString ? "text/plain" : "application/octet-stream"
        ext = _asset_ext(name, isempty(mime) ? deft : mime)
        m = isempty(mime) ? _asset_mime_for(ext) : String(mime)
        path = string("data/", _asset_base(name), "-", _asset_hash(bytes), ".", ext)
        return _asset_push!((; name = String(name), path, mime = m, bytes))
    end
    # A JSON-able Julia value — the worker has no JSON dep (like echarts/tables), so the bytes are
    # encoded server-side; `value` crosses on the output wire. Hash the value for a stable path.
    ext = _asset_ext(name, "application/json")
    path = string("data/", _asset_base(name), "-", _asset_hash(data), ".", ext)
    return _asset_push!((; name = String(name), path, mime = "application/json", value = data))
end

"""
    download_button(name, data; label=nothing, mime="") -> HTML
    download_button(ref::AssetRef; label=nothing) -> HTML

A button that saves a generated result to the reader's disk. `name` is the filename they get.

Reading a table on screen is not the same as leaving with it. A notebook author can always tell
someone to copy the output, but an app's reader has no cell to run and no filesystem to look in —
so anything they are meant to keep needs an explicit way out. This is that way out: `data` goes
through `save_asset`, and the button hands the reader those exact bytes.

`data` is whatever `save_asset` accepts (a `String`, `Vector{UInt8}`, numeric array, or a JSON-able
value); pass `mime` when the extension doesn't imply it. Works live, in a standalone export, and on
a published page — the export inlines the bytes, so a frozen page still downloads.

```julia
io = IOBuffer(); CSV.write(io, results)
download_button("results.csv", String(take!(io)); label = "Download the results")
```
"""
function _download_button(ref::AssetRef; label = nothing)
    txt = label === nothing ? "Download " * ref.name : String(label)
    # A plain anchor carrying the asset's logical path. core.js (live) and the export shim both
    # delegate off `data-slate-download`, so the button needs no per-instance wiring and survives
    # any re-render. `href="#"` keeps it a real link for keyboard/middle-click affordances.
    return HTML(string(
        "<a class=\"dlbtn\" href=\"#\" data-slate-download=\"", _esc_attr(ref.path), "\"",
        " download=\"", _esc_attr(ref.name), "\"",
        " title=\"", _esc_attr(string(ref.name, "  ", _asset_human_bytes(ref.nbytes))), "\">",
        "<span class=\"dlicon\">⭳</span>", _esc_attr(txt), "</a>"))
end
_download_button(name::AbstractString, data; label = nothing, mime::AbstractString = "") =
    _download_button(_save_asset(name, data; mime = mime); label = label)

# Minimal attribute escaping — these strings are author-supplied (a filename, a label), so they are
# not hostile, but they routinely contain quotes and ampersands.
_esc_attr(s) = replace(String(s), '&' => "&amp;", '<' => "&lt;", '>' => "&gt;", '"' => "&quot;")

# Resolve the raw `:slate_effects` records (statement INDEX) against the deparsed statement sources into
# wire records (`stmt_src` — the replay unit), deduped by (kind, names, stmt_src). Empty when the cell
# declared nothing. Robust to an out-of-range index (→ "") so a bad marker can't error the harvest.
function _harvest_effects(raw, srcs::AbstractVector)
    (raw === nothing || isempty(raw)) && return Any[]
    out = Any[]; seen = Set{Tuple{Symbol,Vector{Symbol},String}}()
    for e in raw
        src = (1 <= e.stmt <= length(srcs)) ? String(srcs[e.stmt]) : ""
        key = (e.kind, e.names, src)
        key in seen && continue
        push!(seen, key)
        push!(out, (; kind = e.kind, names = e.names, stmt_src = src, data = e.data))
    end
    return out
end

# The globals a run bound, observed rather than predicted: every name that is new in the namespace or
# now holds a different object. `objectid` keeps no reference, so a value the cell replaces can still be
# collected while it runs. Compiler-generated names and Slate's own are left out. A name rebound to an
# identical value doesn't show; the hub merges each run's report with what it already knows.
function _ns_snapshot(mod::Module)
    snap = Dict{Symbol,UInt}()
    for n in names(mod; all = true, imported = false)
        _ns_observable(n) || continue
        isdefinedglobal(mod, n) || continue
        snap[n] = objectid(getglobal(mod, n))
    end
    return snap
end
function _ns_bound_since(mod::Module, snap::Dict{Symbol,UInt})
    out = Symbol[]
    for n in names(mod; all = true, imported = false)
        _ns_observable(n) || continue
        isdefinedglobal(mod, n) || continue
        get(snap, n, nothing) == objectid(getglobal(mod, n)) || push!(out, n)
    end
    return sort!(out)
end
_ns_observable(n::Symbol) = (s = String(n); !startswith(s, '#') && !startswith(s, "__slate") && !occursin("##", s) &&
                             !(n in (:eval, :include)))

# Run + clear the cleanup callbacks a cell registered (see the notebook namespace's `__slate_cleanups`).
# Clears FIRST so a callback that itself re-registers targets the imminent new run, and isolates each
# callback so one bad cleanup can't block the others (or the re-eval about to follow). Fired on re-eval
# (run_capture), on delete (server broadcast → `__slate_cleanup_cells`), and on namespace rebuild.
function _run_cell_cleanups!(reg::AbstractDict, cid::AbstractString)
    # TAKE, rather than read-then-remove. A cell can be torn down from more than one direction at
    # once — a re-run, a delete broadcast, a namespace rebuild — and with a gap between the read and
    # the delete both callers get the same callbacks and run them twice. Releasing a resource twice
    # is how a double-close or a double-free surfaces, far from here.
    cbs = pop!(reg, cid, nothing)
    cbs === nothing && return nothing
    for cb in cbs
        # `invokelatest`, not a bare `cb()`. A cleanup callback is a closure built while the CELL
        # ran — often inside a package method that Revise had just redefined — so its method can be
        # newer than the world this loop is running in. A direct call then throws
        # "MethodError … method may be too new", which the `catch` swallows into a warning: the
        # resource is never released, and the leak the callback exists to prevent happens anyway,
        # silently. Seen with a Bonito session teardown, which leaks a session, an inbox task and a
        # browser subscription per re-run.
        try
            Base.invokelatest(cb)
        catch e
            @warn "slate: cell cleanup failed" cell = cid exception = (e, catch_backtrace())
        end
    end
    return nothing
end

# Fire EVERY cell's cleanups (a namespace rebuild / worker reset discards the whole module — release all
# live per-cell resources it holds first). Order-independent; each is isolated by `_run_cell_cleanups!`.
function _run_all_cleanups!(mod::Module)
    _ns_defined(mod, :__slate_cleanups) || return nothing
    reg = _ns_read(mod, :__slate_cleanups)
    for cid in collect(keys(reg))
        _run_cell_cleanups!(reg, cid)
    end
    return nothing
end

function _build_slate_ctx(mod::Module, notebook::AbstractString, region::AbstractString,
                          regions::AbstractVector, attrs::AbstractVector = String[],
                          clusters::AbstractVector = String[], docid::AbstractString = "")
    emit = _ns_defined(mod, :slate_emit) ? _ns_read(mod, :slate_emit) : (channel, value) -> nothing
    # The notebook's injected `slate_on` (registers a JS→Julia handler into `__slate_handlers`), so package
    # code can wire an interactive widget's handlers via SEB's `slate_on` accessor — mirrors `emit`.
    on   = _ns_defined(mod, :slate_on) ? _ns_read(mod, :slate_on) : (channel, f) -> nothing
    off  = _ns_defined(mod, :slate_off) ? _ns_read(mod, :slate_off) : (channel) -> nothing
    # Register a per-cell cleanup callback (see the namespace's `__slate_cleanups`) — attributed to the
    # cell currently evaluating (task-local `:slate_cell`, seeded by run_capture).
    cleanup = _ns_defined(mod, :slate_on_cleanup) ? _ns_read(mod, :slate_on_cleanup) : (f) -> nothing
    # The `@bind` surface, for an extension that DRAWS a control itself — a Bonito widget inside a
    # WGLMakie figure, a custom canvas. It gets the capability, not the namespace: read a control's
    # declared spec and current value, observe changes, or take it as an Observable. Handing over
    # `__slate_bind_registry` would work equally well today and couple every extension to the
    # namespace's private names.
    reg = _ns_defined(mod, :__slate_bind_registry) ? _ns_read(mod, :__slate_bind_registry) : nothing
    _entry(name) = (reg === nothing || !haskey(reg, Symbol(name))) ? nothing : reg[Symbol(name)]
    return (; region   = isempty(region) ? nothing : Symbol(region),
              notebook = String(notebook),
              docid    = String(docid),
              # The notebook's directory and the cell being evaluated, read when asked: a package that
              # records where a result came from (an experiment tracker) needs both.
              dir      = () -> (_ns_defined(mod, :__slate_nbdir) ? String(_ns_read(mod, :__slate_nbdir)()) : ""),
              cell     = () -> String(get(task_local_storage(), :slate_cell, "")),
              side     = String(region),
              emit     = emit,
              regions  = Symbol[Symbol(r) for r in regions],
              effect   = _slate_effect,          # code→Slate declaration channel (zero-dep for packages)
              on       = on,
              off      = off,
              cleanup  = cleanup,
              # A control's declared widget (kind/params/default) and its current value.
              bind_widget = (name) -> (e = _entry(name); e === nothing ? nothing : e[1]),
              bind_value  = (name) -> (e = _entry(name); e === nothing ? nothing : e[2]),
              # Value listeners + the Observable view (see widgets.jl `_do_on_bind`).
              on_bind = _ns_defined(mod, :__slate_on_bind) ?
                        _ns_read(mod, :__slate_on_bind) : (name, f) -> (() -> nothing),
              bind_observable = _ns_defined(mod, :bind_observable) ?
                                _ns_read(mod, :bind_observable) : (name) -> nothing,
              bind_names = () -> (reg === nothing ? Symbol[] : sort!(collect(keys(reg)))),
              # This cell's own `key=value` header attributes (engine.jl `cell_attrs`): settings that
              # belong to the cell rather than to its code, and are therefore editable in the UI
              # without touching Julia source. A batch sweep reads its walltime/partition/memory
              # here. Empty for any cell that declares none.
              attrs    = _attr_dict(attrs),
              # This machine's named compute targets (clusters.jl's registry), referenced by name
              # from any number of job cells — so three cells on the same partition say so once,
              # and the notebook carries the name rather than the address.
              clusters = _cluster_dict(clusters),
              # Save bytes as an asset of the cell running now, for a package render that needs to put
              # bulk data beside its markup. See `_ctx_save_asset` for why it can answer `nothing`.
              save_asset = _ctx_save_asset)
end

# `"<cluster>.<key>=<value>"` lines → `name => Dict(key => value)`.
function _cluster_dict(lines::AbstractVector)
    out = Dict{String,Dict{String,String}}()
    for l in lines
        s = String(l)
        eq = findfirst(==('='), s)
        eq === nothing && continue
        lhs, val = s[firstindex(s):prevind(s, eq)], s[nextind(s, eq):end]
        dot = findfirst(==('.'), lhs)
        (dot === nothing || dot == firstindex(lhs)) && continue
        nm, key = lhs[firstindex(lhs):prevind(lhs, dot)], lhs[nextind(lhs, dot):end]
        get!(Dict{String,String}, out, nm)[key] = val
    end
    return out
end

function _attr_dict(attrs::AbstractVector)
    d = Dict{String,String}()
    for a in attrs
        s = String(a)
        i = findfirst(==('='), s)
        (i === nothing || i == firstindex(s)) && continue
        d[s[firstindex(s):prevind(s, i)]] = s[nextind(s, i):end]
    end
    return d
end

# The ctx `save_asset` capability: the saved asset's page path, or `nothing` where no asset sink is
# open. Slate also installs the context on paths that harvest nothing — a `__slate_call` handler, the
# reactive handler task, the in-process call path — and there `_save_asset` would take the bytes and
# hand back a path that 404s. Answering `nothing` instead lets a package fall back to inlining, which
# is the difference between a degraded render and a broken one.
_ctx_save_asset(name, data; mime = "", dtype = nothing) =
    haskey(task_local_storage(), :slate_assets) ?
        string(_save_asset(name, data; mime = mime, dtype = dtype)) : nothing

# ── Stopping a running cell ──────────────────────────────────────────────────
# Julia cannot interrupt a task that is running on another thread, so a stop is asked of the cell
# rather than forced on it. Each running cell has a stop flag, by run id: Stop sets it, and the cell
# ends at its next `slate_checkpoint()`, progress report or log record. The flag is a scoped value
# around the cell's run, so the tasks the cell starts (`@threads`, `@spawn`) see it too.
const _STOP_FLAG = Base.ScopedValues.ScopedValue{Union{Nothing,Threads.Atomic{Bool}}}(nothing)

"""
    slate_checkpoint()

Throw `InterruptException` if the running cell has been asked to stop; otherwise do nothing. Call it
in a long loop that reports no progress, so the cell's Stop can end it. Outside a cell it does nothing.
"""
function slate_checkpoint()
    f = _STOP_FLAG[]
    f !== nothing && f[] && throw(InterruptException())
    return nothing
end

const _CELL_STOPS = Dict{String,Threads.Atomic{Bool}}()
const _CELL_STOPS_LOCK = ReentrantLock()

"Ask the runs `ids` (run ids; a cell id for an eval outside a run) to stop. Returns how many of them were running."
function request_stop!(ids)
    lock(_CELL_STOPS_LOCK) do
        n = 0
        for id in ids
            f = get(_CELL_STOPS, String(id), nothing)
            f === nothing || (f[] = true; n += 1)
        end
        n
    end
end

# An `InterruptException`, also as it reaches the cell through a task it waited on.
_is_interrupt(e) = e isa InterruptException ||
    (e isa TaskFailedException && _is_interrupt(e.task.exception)) ||
    (e isa CompositeException && !isempty(e.exceptions) && all(_is_interrupt, e.exceptions)) ||
    (e isa LoadError && _is_interrupt(e.error))

"The runs in flight now (those with a stop flag), by run id."
stoppable_cells() = lock(() -> collect(keys(_CELL_STOPS)), _CELL_STOPS_LOCK)

# Interrupt task `t` once it is waiting: parked on one wait queue (a sleep, a socket, a long GPU
# synchronize) for `steady` seconds straight, checked for up to `within`. Never while it runs: an
# exception scheduled into a running task is queued twice, which aborts the process. Julia gives no
# way to do this without a race (the task can wake between the check and the interrupt); a long
# steady wait makes it rare. A task that keeps waking (short waits between compute steps) is left to
# its stop flag.
function interrupt_when_parked!(t::Task; steady::Float64 = 0.2, within::Float64 = 10.0)
    return Threads.@spawn begin
        t0 = time()
        while !istaskdone(t) && time() - t0 < within
            q = t.queue
            if q !== nothing
                t1 = time()
                while t.queue === q && !istaskdone(t) && time() - t1 < steady
                    _gc_safe_sleep(0.001)
                end
                if t.queue === q && !istaskdone(t)
                    try; schedule(t, InterruptException(); error = true); catch; end
                    return true
                end
            end
            _gc_safe_sleep(0.005)
        end
        false
    end
end

# A short sleep that holds the thread without holding up a garbage collection, which `systemsleep`
# (a plain C call) does for its whole length.
_gc_safe_sleep(s::Real) = Sys.iswindows() ? Libc.systemsleep(s) :
    (@ccall gc_safe = true usleep(round(Cuint, 1e6 * s)::Cuint)::Cint; nothing)

# The head of a log record as a worker writes it, from the logger's own prefix (`Info:`) and a clock:
# `Info 18:47:51:`, level then clock. A sweep task's log has the same shape, so the log viewer's
# vocabulary (Sweep `_LOG_HEAD_SRC`) reads a worker's log and a task's alike.
log_record_prefix(pre::AbstractString, clock::AbstractString) = string(rstrip(pre, ':'), " ", clock, ":")

# A package is precompiled against the copies of its dependencies this process has already loaded.
# Julia keeps a bounded number of compiled caches per package, so when other environments recompile a
# loaded dependency, the cache file it was loaded from can be deleted. Nothing built on it can be
# precompiled in this process after that, and the cause is only in the precompile subprocess's own
# output. A precompile failure therefore names the loaded packages whose cache file is gone.
const STALE_CACHE_NOTE = "were loaded from compiled caches that have since been deleted"
function _stale_cache_hint(msg::AbstractString)
    occursin("Failed to precompile", msg) || return ""
    gone = String[]
    try
        for (id, o) in Base.pkgorigins
            cp = o.cachepath
            cp === nothing || isfile(cp) || push!(gone, id.name)
        end
    catch
    end
    isempty(gone) && return ""
    return "\n\n" * join(sort!(gone), ", ") * " " * STALE_CACHE_NOTE *
           ", so packages that depend on them cannot be precompiled in this session. Restart the worker."
end

# `figure_key` is the key under which this eval keeps the figure it shows (`_figure_remember!`): the
# caller gives it for the `{{ }}` values of a markdown cell (`__slate_interp`). A run of a cell
# (`cell:<id>`, not a copy such as `cell:<id>#mirror`) keeps it under `(id, 0)`, and first removes the
# figures of the cell's last run.
function run_capture(mod::Module, source::AbstractString, filename::AbstractString = "string";
                     capture::OutputCapture = RedirectCapture(), slate_ctx = nothing,
                     stop_key::Union{Nothing,String} = nothing,
                     figure_key::Union{Nothing,Tuple{String,Int}} = nothing)
    chunks = Tuple{String,Vector{UInt8}}[]
    # Begin output capture (stdout/stderr + display) via the strategy: process-global redirect for the
    # in-process/serial kernel, or task-local demux for the worker's parallel evaluators. The strategy
    # captures the SAME `chunks` (display) + provides the stderr the logger writes to.
    _begin_capture!(capture, chunks)

    # Collect `@bind` controls declared during this eval into a TASK-LOCAL sink, so concurrently
    # evaluated cells (the parallel batch) never race on one shared vector. `__slate_bind` (widgets.jl)
    # pushes to `task_local_storage(:__slate_binds)`; bare modules that never bind just leave it empty.
    task_local_storage(:__slate_binds, NamedTuple[])

    # Slate's task-local execution context for THIS eval (see `_build_slate_ctx`). Set here and cleared
    # in the `finally` so it never leaks across cells that share a task (the parallel batch reuses tasks);
    # `nothing` ⇒ leave it unset (a plain `run_capture` with no notebook context, e.g. `__slate_interp`).
    slate_ctx === nothing || task_local_storage(:slate_ctx, slate_ctx)

    # This eval's cell id (from the `cell:<id>` filename) — seeds the per-cell CLEANUP key so a package's
    # `slate_on_cleanup(f)` attributes its callback to THIS cell, and lets us fire the PREVIOUS run's
    # cleanups now, before re-evaluating: releasing the resources the last run of this cell registered
    # (a Bonito `Session`, a subscription) so a re-run doesn't leak them. Cleared in the `finally`.
    cid = replace(filename, r"^cell:" => "")
    task_local_storage(:slate_cell, cid)
    if figure_key === nothing && startswith(filename, "cell:") && !occursin('#', cid)
        figure_key = (String(cid), 0)
        _figure_forget!(cid)
    end
    task_local_storage(:slate_figure_key, figure_key)
    _ns_defined(mod, :__slate_cleanups) && _run_cell_cleanups!(_ns_read(mod, :__slate_cleanups), cid)
    # …and take back the methods its last run defined, so an edited signature doesn't leave the old one.
    startswith(filename, "cell:") && _redefine_cell!(mod, cid, source)
    # Clear this cell's `@replay` marks, so that this run registers the full set again (see `_do_replay`).
    _ns_defined(mod, :__slate_replay_forget) && _ns_read(mod, :__slate_replay_forget)(cid)

    # Cell-effects sink (see `_slate_effect`): declarations a cell / a package it calls makes during eval,
    # attributed to the executing statement. Seeded here, harvested + cleared after the eval — like the
    # `@bind` sink. `:slate_stmt`/`:slate_stmt_srcs` are (re)set by `_eval_cell_source`'s statement markers.
    task_local_storage(:slate_effects, Any[])
    # Per-eval occurrence counter for `@replay` marks (see `_do_replay`). A sweep is keyed by cell +
    # control, so a cell holding TWO marks on ONE control — the ordinary way to replay a stacked chart
    # or a dual axis — had them collide, and every marked series silently drew the last one's data.
    # Seeded per eval so the numbering restarts with the cell and is identical on every run, which is
    # what lets the chart spec written during this eval name the sweep the export will register.
    task_local_storage(:slate_replay_seq, Dict{String,Int}())

    # Generated-asset sink (see `save_asset`): a cell registers bytes for the front-end here (out-of-band —
    # an `AssetRef` is USED inside another value, not returned), harvested into the output like `@bind`.
    task_local_storage(:slate_assets, Any[])

    # `@trace` publishes its row buffer here (one per traced cell). Reset before eval; read after.
    tracesink = _ns_defined(mod, :__slate_trace_sink) ? _ns_read(mod, :__slate_trace_sink) : nothing
    tracesink === nothing || (tracesink[] = nothing)

    # The return value renders INSIDE this eval's capture and execution context (`render_value!`, called
    # at the end of the eval below): a `show` that prints, logs or calls `display` lands in the cell's
    # own streams, and teardown it registers with `slate_on_cleanup` belongs to this cell.
    # A cell whose last code line ends in `;` is "quiet": its RETURN value is not displayed (as in the
    # REPL / Jupyter); stdout and explicit `display(…)` calls still show.
    quiet = _is_quiet_cell(source)
    echarts = Any[]
    tables = Any[]
    animations = Any[]
    assets = Any[]
    value_repr = ""
    overflow = NamedTuple[]                       # full results saved to disk for "open full output"
    function render_value!()
        # Capture the return value: an ECharts spec / a table are kept raw (reduced to
        # JSON-safe primitives here but JSON-*encoded* server-side, dodging JSON
        # world-age in the eval frame); otherwise the richest MIME. The table check
        # precedes rich MIME so a DataFrame renders as our interactive table rather
        # than its own `text/html` show method.
        # Generated assets the cell registered (`save_asset`), deduped by content path, are taken AFTER the
        # render, since a package's `show` / `slate_render` may save one. The `finally` takes them even when
        # the render throws: the task is reused, so the sink must not outlive this eval.
        if value !== nothing && !quiet
            try
                # A bare Matrix/SparseMatrixCSC/structured-LinearAlgebra return auto-renders via
                # slate_matrix (KaTeX / dotted notation / downsampled heatmap, picked by size and
                # type) instead of dumping the terminal grid below — replace, then fall through the
                # SAME dispatch (a heatmap comes back as an EChart; the KaTeX forms fall to the
                # generic rich-MIME branch below via their `show(io, MIME"text/latex", …)` method).
                # …EXCEPT when the matrix already knows how to typeset itself. A package whose
                # element type carries its own `show(io, MIME"text/latex", ::AbstractArray{T})`
                # (e.g. `Matrix{Sym}` from SymPy/SymPyCore) renders exact symbolic entries that
                # `_matrix_texnum` cannot format at all — hijacking it discards the better
                # rendering AND throws a MethodError from inside `show`, where the `try` above
                # can no longer help. Defer to the value's own LaTeX in that case.
                if value isa AbstractMatrix &&
                   !(try Base.invokelatest(showable, MIME"text/latex"(), value) catch; false end)
                    value = try; Base.invokelatest(slate_matrix, value); catch; value; end
                end
                if (try Base.invokelatest(_capture_gallery!, chunks, value) catch; false end)
                    # a collection of figures, laid out together
                elseif value isa EChart
                    push!(echarts, value.option)
                elseif value isa Animation
                    push!(animations, (manifest = value.manifest, frames = value.frames, lut = value.lut))
                elseif (st = (try Base.invokelatest(_as_slate_table, value) catch; nothing end)) !== nothing
                    push!(tables, _table_wire(st))
                elseif value isa NamedTuple && (rec = (try Base.invokelatest(record_html, value) catch; nothing end)) !== nothing
                    # A NamedTuple of results reads as a grid of fields (record_display.jl).
                    push!(chunks, (_RECORD_SLATE_HTML, Vector{UInt8}(rec)))
                    # Keep the value against this cell so a field can later be opened in its own right
                    # (a matrix in its real `slate_matrix` rendering). `filename` is "cell:<id>".
                    startswith(filename, "cell:") &&
                        (try Base.invokelatest(record_remember!, filename[6:end], value) catch; end)
                else
                    try
                        Base.invokelatest(_capture_rich!, chunks, value)
                    catch
                    end
                end
            finally
                assets = _harvest_assets(get(task_local_storage(), :slate_assets, nothing))
                delete!(task_local_storage(), :slate_assets)
            end
        else
            assets = _harvest_assets(get(task_local_storage(), :slate_assets, nothing))
            delete!(task_local_storage(), :slate_assets)
        end

        # text/plain repr — skipped when richer output exists (the renderer suppresses
        # it anyway), and `invokelatest`-guarded for the world-age reason. A NamedTuple keeps it beside
        # its record grid: the page shows the grid, and an agent reading the result gets the numbers.
        if value !== nothing && !quiet && (isempty(chunks) || value isa NamedTuple) && isempty(echarts) && isempty(tables) && isempty(animations)
            try
                # `:displaysize` bounds how much `show` even generates for big containers (≈40 rows),
                # then `_cap_keep!` is the hard ceiling for anything still huge (e.g. a giant String value).
                value_repr = Base.invokelatest(sprint, show, MIME("text/plain"), value;
                                               context = (:limit => true, :displaysize => (40, 160)))
                value_repr = _cap_keep!(overflow, "value", value_repr, "txt")
            catch
            end
        end
        # A markdown value keeps its text as the value too, whole: the paths that splice a `{{ }}` from
        # the value text (the PDF, a docs bundle) then get all of it, where `show` under `:limit` would
        # have shortened a long text to a "⋯ N bytes ⋯" stub.
        if isempty(value_repr) && (i = findfirst(ch -> ch[1] == "text/markdown", chunks)) !== nothing
            value_repr = _cap_keep!(overflow, "value", String(copy(chunks[i][2])), "md")
        end
    end

    value = nothing
    err = nothing
    btrace = nothing
    raw_out = ""; raw_err = ""
    # Stream what the cell prints while it prints it (see `_start_cellout`). Stopped in the `finally`
    # BEFORE the buffers are consumed, so the last thing the page sees is the real result, never a
    # half-sampled frame that arrived after it.
    outwatch = _start_cellout(capture, _cellout_sink(mod), cid)
    # The stop flag is registered under the run this eval belongs to (`:slate_run_id`, set by whoever
    # dispatched it), else under the cell. `stop_key = ""` registers none: a re-render of a live output
    # is not a run, and must not take over the flag of the cell's run in flight.
    skey = something(stop_key, String(get(task_local_storage(), :slate_run_id, cid)))
    stop = Threads.Atomic{Bool}(false)
    isempty(skey) || lock(() -> (_CELL_STOPS[skey] = stop), _CELL_STOPS_LOCK)
    # What the namespace holds before the cell runs, to report afterwards what the run bound (`:defines`).
    observing = startswith(filename, "cell:") && !occursin('#', cid)
    nssnap = observing ? Base.invokelatest(_ns_snapshot, mod) : nothing
    t0 = time_ns()
    try
        # ConsoleLogger on the captured stderr (`_logio`), so @warn/@info/@error land in this cell's
        # stream — coloured, since the stream reports `:color => true` and the renderer turns SGR into
        # spans. Wrapped so ProgressLogging `@progress` records drive the cell meter instead of printing.
        _logger = _CellLogger(Logging.ConsoleLogger(_logio(capture)), _progress_sink(mod))
        Logging.with_logger(_logger) do
            Base.ScopedValues.with(_STOP_FLAG => stop, _CELL_ID => String(cid)) do
                value = _profiled(() -> _eval_cell_source(mod, source, filename), cid; mod = mod)   # profile.jl: when armed
                render_value!()
            end
        end
    catch e
        err = e
        btrace = catch_backtrace()
    finally
        isempty(skey) || lock(() -> (get(_CELL_STOPS, skey, nothing) === stop && delete!(_CELL_STOPS, skey)), _CELL_STOPS_LOCK)
        _stop_cellout(outwatch)
        raw_out, raw_err = _finish_capture!(capture)
        slate_ctx === nothing || delete!(task_local_storage(), :slate_ctx)   # never outlive this eval
        delete!(task_local_storage(), :slate_cell)
        delete!(task_local_storage(), :slate_figure_key)
        delete!(task_local_storage(), :slate_replay_seq)
    end
    # An eval that threw never reached `render_value!`, whose `finally` takes the asset sink.
    haskey(task_local_storage(), :slate_assets) &&
        (assets = _harvest_assets(task_local_storage(:slate_assets)); delete!(task_local_storage(), :slate_assets))
    binds = copy(get(task_local_storage(), :__slate_binds, NamedTuple[]))
    delete!(task_local_storage(), :__slate_binds)
    # Harvest the cell-effect declarations: resolve each record's statement index → its deparsed source
    # (the replay unit), dedup by (kind, names, stmt_src). Then clear the eval-scoped task-local keys.
    effects = _harvest_effects(get(task_local_storage(), :slate_effects, nothing),
                               get(task_local_storage(), :slate_stmt_srcs, String[]))
    if nssnap !== nothing
        bound = Base.invokelatest(_ns_bound_since, mod, nssnap)
        isempty(bound) || push!(effects, (; kind = :defines, names = bound, stmt_src = "", data = nothing))
    end
    for k in (:slate_effects, :slate_stmt, :slate_stmt_srcs)
        haskey(task_local_storage(), k) && delete!(task_local_storage(), k)
    end
    # Trace rows the cell recorded (empty unless it was `@trace`-wrapped). JSON-safe Dicts, like `tables`.
    trace = (tracesink === nothing || tracesink[] === nothing) ? Any[] : _trace_wire(tracesink[])
    tracesink === nothing || (tracesink[] = nothing)
    # Replay in-place redraws (`\r`, backspace, cursor moves) BEFORE capping, so a progress bar reads
    # as the one line it was drawn as instead of a cascade of frames — and so those frames don't eat
    # the character budget. Cooking happens here, once, at the point the streams become the wire form,
    # which is what puts every consumer (live page, memo, export, PDF, the agent tools) on the cooked
    # text. Output that never redraws is returned unchanged. See termcook.jl.
    stdout_str = _cap_keep!(overflow, "stdout", cook_terminal(raw_out), "txt")
    stderr_str = _cap_keep!(overflow, "stderr", cook_terminal(raw_err), "txt")
    dur_ms = (time_ns() - t0) / 1e6

    # A cell's runtime error may still arrive wrapped in a LoadError (defensive — unwrap to the
    # REAL error: UndefVarError, DomainError, …). Parse errors arrive as `ParseError` directly.
    realerr = err isa LoadError ? err.error : err
    exc = realerr === nothing ? nothing : sprint(showerror, realerr)
    # Ended by its stop: that is the whole story, and a trace through the logger or a child task says
    # nothing more.
    stopped = stop[] && _is_interrupt(realerr)
    stopped && (exc = "Stopped"; btrace = nothing)
    exc === nothing || stopped || (exc *= _stale_cache_hint(exc))
    # Trim our eval machinery (the `Core.eval`/`_eval_cell_source` + capture/gate frames below it)
    # from the backtrace — user/package frames sit above it — so the trace shows where the error
    # actually is. `Core.eval` appears as `:eval` in boot.jl.
    bt = nothing
    if btrace !== nothing
        k = findfirst(ip -> any(f -> f.func === :_eval_cell_source ||
                                     (f.func === :eval && occursin("boot.jl", string(f.file))),
                                Base.StackTraces.lookup(ip)), btrace)
        tb = k === nothing ? btrace : btrace[1:max(1, k - 1)]
        bt = sprint((io, t) -> Base.show_backtrace(io, t), tb)
    end

    # Cap oversized text/html | text/latex chunks: truncating mid-markup would break the DOM, so an
    # over-limit chunk is replaced by a notice (the page can't render multi-MB HTML usefully anyway).
    for i in eachindex(chunks)
        (m, data) = chunks[i]
        if (m == "text/html" || m == "text/latex") && length(data) > _MAX_HTML_BYTES
            info = _write_overflow(String(copy(data)), "html")
            info === nothing || push!(overflow, (kind = "output", path = info[1], bytes = info[2], clipped = info[3]))
            kb = round(Int, length(data) / 1024)
            chunks[i] = ("text/html",
                Vector{UInt8}("<div class=\"disp html\"><em>Output too large to render ($(kb) KB) — full result available below.</em></div>"))
        end
    end

    # Retain a session-bound (live) cell so a browser (re)connect can re-render it fresh (see
    # `_LIVE_OUTPUTS`). Store the SOURCE, not the value: re-`show`ing the SAME `Figure` accumulates WGLMakie
    # screens and the second render's scene won't init (permanent spinner); re-running the source builds a
    # clean fresh figure every time. Clear the slot when the cell errors, is quiet, or stops being live.
    # `live` also RIDES THE WIRE (→ `CellOutput.live`): it is the one authoritative, extension-agnostic
    # answer to "is this output session-bound?", so no layer downstream has to sniff the rendered HTML for
    # an extension's marker class to find out.
    live = err === nothing && value !== nothing && !quiet &&
           (try Base.invokelatest(SlateExtensionsBase.slate_live_render, value) catch; false end) === true
    lock(_LIVE_OUTPUTS_LOCK) do
        if live
            _LIVE_OUTPUTS[cid] = (source = String(source), filename = String(filename))
        else
            delete!(_LIVE_OUTPUTS, cid)
        end
    end

    return (stdout = stdout_str, mime = chunks, echarts = echarts, tables = tables,
            binds = binds, value_repr = value_repr, exception = exc, backtrace = bt,
            duration_ms = dur_ms, trace = trace, stderr = stderr_str, overflow = overflow,
            animations = animations, effects = effects, assets = assets, live = live)
end

# Re-render every retained live output (see `_LIVE_OUTPUTS`) fresh, for a browser that just (re)connected —
# the way a Bonito server serves a fresh session per page load. First run the extensions' page-reset hooks
# (SEB `on_live_reset` — e.g. BonitoSlate drops its Bonito page-root so figures re-render as a fresh session
# tree), then RE-RUN each retained cell's source in `mod` (a clean fresh figure, no accumulated screens) and
# collect its wire. Returns `[(cid, chunks, assets), …]` (empty if nothing is live). Best-effort per cell.
#
# `assets` rides along because a re-render is a real eval: a cell that calls `save_asset` registers its
# bytes into this run's sink, and the markup it produces references them by path. Returning the chunks
# alone published markup whose asset paths nothing had registered, so every `Slate.asset` in a live
# output resolved to a 404 after a page reconnect.
# `running`: cells with a run in progress. Re-rendering one would replay the source of its LAST run and
# fire its cleanups underneath the run that is going, so it is left to that run's own result.
function rerender_live_outputs(mod::Module; running = Set{String}())
    try; Base.invokelatest(SlateExtensionsBase.run_live_resets); catch; end
    # A re-render must carry the SAME Slate execution context a normal cell eval gets. `run_capture` FIRES the
    # previous run's `slate_on_cleanup` callbacks regardless (it reads `__slate_cleanups` off the namespace),
    # but REGISTERING new ones goes through the context — so without it every live resource an extension
    # allocates during a connect re-render is orphaned: one leaked Bonito session, inbox task and subscription
    # per live cell per page load, growing without bound across reloads.
    #
    # The notebook/region metadata is not recoverable here and is not needed: `_build_slate_ctx` resolves
    # `emit`/`on`/`off`/`cleanup` from the namespace, and `__slate_call` passes empty strings for the same
    # reason.
    ctx = _build_slate_ctx(mod, "", "", String[])
    outs = Tuple{String,Vector{Tuple{String,Vector{UInt8}}},Vector{Any}}[]
    for (cid, spec) in lock(() -> collect(_LIVE_OUTPUTS), _LIVE_OUTPUTS_LOCK)
        String(cid) in running && continue
        w = try
            run_capture(mod, spec.source, spec.filename; capture = DemuxCapture(), slate_ctx = ctx, stop_key = "")
        catch
            nothing
        end
        (w !== nothing && !isempty(w.mime)) || continue
        push!(outs, (String(cid), collect(Tuple{String,Vector{UInt8}}, w.mime), collect(Any, w.assets)))
    end
    return outs
end

# The raw `:slate_assets` sink → wire records, deduped by content path (the same asset registered twice
# — e.g. a re-run helper — collapses to one). Each record is (; name, path, mime, bytes) from `save_asset`.
function _harvest_assets(raw)
    (raw === nothing || isempty(raw)) && return Any[]
    out = Any[]; seen = Set{String}()
    for a in raw
        p = String(getfield(a, :path))
        p in seen && continue
        push!(seen, p); push!(out, a)
    end
    return out
end
