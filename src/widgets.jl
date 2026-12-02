# Reactive input widgets (`@bind`) as REAL Julia — the SINGLE shared definition of
# a notebook's execution-namespace contract, included into BOTH the in-process
# kernel (ReportEngine, via eval.jl) and the per-notebook gate worker (SlateWorker,
# via worker.jl). Because both call `_populate_notebook_ns!`, the two namespaces are
# identical by construction — no drift (the bug class that left `@bind` undefined on
# workers).
#
# `@bind name W(args…)` expands to `name = __slate_bind(:name, W(args…))`. `W(args…)`
# is ORDINARY Julia evaluated in the live namespace, so dynamic args work:
# `Slider(1:0.5:fmax)`, `Select(sort(keys(d)))`, etc. `__slate_bind` reconciles the
# value against a per-notebook registry (preserve across re-runs unless the widget
# or its domain changed) and records the spec so the host can render the control.
#
# The @bind CONTRACT (Widget/Choice/Selection/WebPage + the per-kind value-lifecycle registry) lives
# in the lean SlateExtensionsBase SDK, so an external package can build controls against it without
# depending on KaimonSlate. This file supplies the built-in widget CONSTRUCTORS + `@bind` macro and
# registers the built-in kinds through the SAME `register_kind!` seam a third party uses. SEB reaches
# both namespaces: the engine via KaimonSlate's Project.toml dep, the standalone worker via the
# slate-owned worker_infra env on LOAD_PATH.
import Markdown # stdlib — `@md` renders a standalone-run markdown cell (see `_populate_notebook_ns!`)
import Base64   # stdlib — a replay sweep hands its packed bytes back to the export base64'd
import Dates    # stdlib: a date option value reaches the page as its text (see `_plain_option`)
using SlateExtensionsBase: SlateExtensionsBase, Widget, Choice, Selection, UploadedFile, indices, WebPage,
                           to_widget, register_kind!, coerce_bind, reconcile_bind, wrap_value,
                           # `@replay`: a control's finite domain, and data computed across it
                           bind_domain, ReplayArray, replay_stack

# The SlateExtensionsBase extension manifest for THIS process — the front-end scripts (and, in time,
# other package registrations) that the loaded packages declared, for the hub to mirror into the page.
# Defined here because widgets.jl is included into both ReportEngine (the in-process kernel reads it
# directly) and the standalone SlateWorker (the `__slate_extension_manifest` gate tool returns it).
#
# `ns` is the notebook namespace (`_NS[]` in a worker, `report_module(nb.report)` in-process): reading the
# manifest is also when Slate fires each loaded package's PACKAGE-GLOBAL front-end hook
# (`M.__slate_frontend(slate_on)` — editor extensions + JS→Julia handlers with no bind to trigger them),
# handing it that namespace's injected `slate_on`. So a package's editor-ext + handlers register lazily
# from the manifest pull (at the end of each drain, and on an `/ext-assets/` miss, which can be during a
# drain), no `__init__` and no boot cell. Idempotent (see the hook).
function inprocess_extension_manifest(ns::Union{Module,Nothing} = nothing)
    if ns !== nothing && Base.invokelatest(isdefined, ns, :slate_on)
        try
            # `invokelatest`: `slate_on` is `Core.eval`'d into `ns`, possibly in a newer world than
            # here — reading it directly warns under Julia 1.12's global world-age rules.
            SlateExtensionsBase.ensure_module_frontends!(Base.invokelatest(getglobal, ns, :slate_on))
        catch
        end
    end
    return SlateExtensionsBase.extension_manifest()
end

# slate_fingerprint + memo-store introspection — shared notebook helpers injected below
# (one include here serves both namespaces, mirroring how this file itself is shared).
include(joinpath(@__DIR__, "fingerprint.jl"))

# Markdown variable interpolation: `{{ expr }}` blocks are captured (rich) and spliced into the
# rendered prose; the md cell reads their free variables so it re-renders reactively. The scan is
# brace-balanced and string-aware, so the closing `}}` is never confused with braces inside the
# expression — e.g. `Dict(:a=>1)`, `NamedTuple{(:a,)}(…)`, or a LaTeXString `L"\frac{a}{b}"`.
# `_md_template` (template-with-tokens + exprs) is shared by deps (reads), the renderer
# (substitution), AND the injected `@md` macro (standalone rendering) — so captures line up
# positionally. Lives HERE, not in engine.jl, because widgets.jl is included into BOTH ReportEngine
# and the standalone SlateWorker; the `@md` macro built in `_populate_notebook_ns!` needs it in both.
_interp_token(i::Int) = "xslateinterpx" * string(i; pad = 5) * "x"

# A string value's text/plain repr is quoted (`"c"`), but inside `{{ }}` interpolation — a
# presentation context, like Julia's `$(…)` — we want the bare content (`c`). Strip one layer of
# surrounding double-quotes and undo the basic `show` escapes; non-string reprs (numbers, symbols,
# arrays) have no enclosing quotes and pass through untouched.
function _interp_scalar(s::AbstractString)
    (ncodeunits(s) >= 2 && startswith(s, '"') && endswith(s, '"')) || return s
    inner = s[nextind(s, firstindex(s)):prevind(s, lastindex(s))]
    return replace(inner, "\\\"" => "\"", "\\\$" => "\$", "\\\\" => "\\", "\\n" => "\n", "\\t" => "\t")
end

# The text one `{{ }}` renders to, from its VALUE. The live page gets there via the capture's
# `value_repr`; a replayed position has no capture, so the same two steps are done here — same `show`
# call, same context, same unquoting — or a swept position would print a number the live page never
# would (`"3.0"` for `3.0` where the reader saw `3.0`, a quoted string where they saw bare text).
function _prose_text(v)
    v === nothing && return ""
    s = try
        sprint(show, MIME("text/plain"), v; context = (:limit => true, :displaysize => (40, 160)))
    catch
        return ""
    end
    return _interp_scalar(s)
end

# ── Fenced code blocks → interpolations ───────────────────────────────────────────────────────────
# A fenced block carrying a language (```mermaid) is rewritten into a `{{ slate_render_fence(…) }}`
# interpolation, so a package that CLAIMED that language (SEB `register_fence_renderer!`) renders the
# block as its own value — through the very capture/splice path `{{ }}` already uses, which is why this
# needs no new transport, no front-end code and no export path of its own.
#
# EVERY tagged fence is rewritten, not just the claimed ones. The claim registry lives in the WORKER
# and this runs on the SERVER, so an unconditional rewrite is what keeps token positions identical
# across the five callers that share `_md_template` (deps' reads-analysis, the renderer, Typst export,
# the standalone `@md`, and eval). A language nobody claimed answers `nothing` and `_md_html` emits the
# ordinary code block, so the cost of the uniformity is one cheap call per fenced block.
const _FENCE_OPEN = r"^( {0,3})(`{3,}|~{3,})[ \t]*(\S[^\n]*)?$"

# Strip up to `n` leading spaces from each line — a fence indented inside a list carries that indent
# into its body, and the renderer must see the block as authored, not shifted right.
function _fence_dedent(body::AbstractString, n::Int)
    n <= 0 && return String(body)
    strip1(l) = (k = 0; for c in l; (c == ' ' && k < n) || break; k += 1; end; l[(k + 1):end])
    return join((strip1(l) for l in split(String(body), '\n'; keepempty = true)), '\n')
end

function _desugar_fences(src::AbstractString)
    s = String(src)
    (occursin("```", s) || occursin("~~~", s)) || return s
    lines = split(s, '\n'; keepempty = true)
    out = String[]; i = 1
    while i <= length(lines)
        m = match(_FENCE_OPEN, lines[i])
        if m === nothing
            push!(out, String(lines[i])); i += 1; continue
        end
        indent, marker = m[1], m[2]
        info = m[3] === nothing ? "" : String(strip(m[3]))
        # The closing fence: same character, at least as long, nothing but whitespace after it.
        close = Regex("^ {0,3}\\" * marker[1:1] * "{" * string(length(marker)) * ",}[ \t]*\$")
        j = i + 1
        while j <= length(lines) && match(close, lines[j]) === nothing
            j += 1
        end
        lang = isempty(info) ? "" : lowercase(first(split(info)))
        # Untagged → leave it to CommonMark. A ```math fence is display math (Documenter's spelling),
        # which the math scan in `_md_segments` reads.
        if isempty(lang) || lang == "math"
            append!(out, String.(lines[i:min(j, length(lines))]))
        else
            body = j > i + 1 ? join(lines[(i + 1):(j - 1)], '\n') : ""
            push!(out, string(indent, "{{ slate_render_fence(", repr(lang), ", ",
                              repr(_fence_dedent(body, length(indent))), ", ", repr(info), ") }}"))
        end
        i = j + 1
    end
    return join(out, '\n')
end

# The (lang, body, info) a desugared fence carries, or `nothing` for an ordinary `{{ expr }}` — how the
# renderer recovers the block it must fall back to when no extension claimed the language.
function _fence_call(expr::AbstractString)
    startswith(expr, "slate_render_fence(") || return nothing
    ast = try; Meta.parse(expr); catch; nothing; end
    (ast isa Expr && ast.head === :call && length(ast.args) == 4 &&
     all(a -> a isa String, ast.args[2:4])) || return nothing
    return (lang = ast.args[2]::String, body = ast.args[3]::String, info = ast.args[4]::String)
end

# Re-emit a fence as a literal code block, with a backtick run long enough to survive a body that
# contains one of its own. Lives beside `_fence_call` because every renderer needs the same fallback:
# an unclaimed language must come out indistinguishable from a fence that was never rewritten.
function _md_fence_block(lang::AbstractString, body::AbstractString)
    b = rstrip(String(body), '\n')
    ticks = "`"^max(3, maximum((length(m.match) for m in eachmatch(r"`+", b)); init = 2) + 1)
    return string("\n\n", ticks, lang, "\n", b, "\n", ticks, "\n\n")
end

function _md_template(src::AbstractString)
    s = _desugar_fences(src); out = IOBuffer(); exprs = String[]
    i = firstindex(s); n = lastindex(s)
    while i <= n
        c = s[i]
        if c == '{' && (i2 = nextind(s, i)) <= n && s[i2] == '{'
            k = nextind(s, i2); depth = 0; instr = false; closeat = 0
            while k <= n
                ck = s[k]
                if instr
                    if ck == '\\'
                        k = nextind(s, k); k <= n && (k = nextind(s, k)); continue
                    end
                    ck == '"' && (instr = false)
                    k = nextind(s, k)
                elseif ck == '"'
                    instr = true; k = nextind(s, k)
                elseif ck == '{'
                    depth += 1; k = nextind(s, k)
                elseif ck == '}'
                    if depth > 0
                        depth -= 1; k = nextind(s, k)
                    else
                        nk = nextind(s, k)
                        (nk <= n && s[nk] == '}') ? (closeat = k; break) : (k = nextind(s, k))
                    end
                else
                    k = nextind(s, k)
                end
            end
            if closeat > 0
                push!(exprs, String(strip(s[nextind(s, i2):prevind(s, closeat)])))
                print(out, _interp_token(length(exprs)))
                i = nextind(s, nextind(s, closeat))
                continue
            end
        end
        print(out, c); i = nextind(s, i)
    end
    return String(take!(out)), exprs
end

_md_interp_exprs(src::AbstractString) = _md_template(src)[2]

# What a desugared fence evaluates to, in the notebook namespace (injected by `_populate_notebook_ns!`).
# Guarded the way `with_render_memo` is in capture.jl: a notebook project pinning an older SEB shadows
# the slate-owned infra env, and an unguarded call would raise `UndefVarError` inside the interpolation
# capture — turning every fenced block in the notebook into an error span. Absent the seam, every fence
# is simply unclaimed, which is exactly the pre-existing behaviour.
const _FENCE_SEAM_OK = isdefined(SlateExtensionsBase, :render_fence)
_slate_render_fence(lang, body, info = lang) =
    _FENCE_SEAM_OK ? SlateExtensionsBase.render_fence(String(lang), String(body), String(info)) : nothing

# ── Web cell: `{{ }}` interpolation, per-section escaping, and the `@web` skin ──────────────────
# A web cell is authored as tagged sections — `html"…"`, `css"…"`, `js"…"` — whose PREFIX names the
# language (the editor keys its CM6 mode off it). Notebook data reaches them ONLY through `{{ expr }}`
# (the same brace-balanced scanner markdown uses, so `$`/`${}` stay literal for JS), and the engine
# escapes each interpolated value for the section's language so a value can never break out of its
# context: HTML → entity-escaped text; CSS → a validated token; JS → a JSON literal. Values that
# "stringify easily" (String/Real/Bool/nothing, and Vector/Tuple/Dict/NamedTuple of those) round-trip
# faithfully; anything else falls back to its `string(...)` form as a safe JS/HTML string (the binary /
# large-array path is `save_asset`, not this). `_slate_json` is a tiny stdlib-only encoder (no JSON dep)
# so it works identically in the engine AND the Base+stdlib standalone worker, and it escapes `<`/`>`/
# U+2028/9 so a value is safe to embed inside a `<script>`.

function _slate_json_string(io::IO, s::AbstractString)
    print(io, '"')
    for c in s
        if c == '"';       print(io, "\\\"")
        elseif c == '\\';  print(io, "\\\\")
        elseif c == '\n';  print(io, "\\n")
        elseif c == '\r';  print(io, "\\r")
        elseif c == '\t';  print(io, "\\t")
        elseif c == '<';   print(io, "\\u003c")   # so a value can't spell `</script>` and break out
        elseif c == '>';   print(io, "\\u003e")
        elseif UInt32(c) == 0x2028 || UInt32(c) == 0x2029   # JS line terminators — invalid raw in a JS string
            print(io, "\\u", string(UInt32(c); base = 16, pad = 4))
        elseif c < ' '
            print(io, "\\u", string(UInt16(c); base = 16, pad = 4))
        else               print(io, c)
        end
    end
    print(io, '"')
end

function _slate_json_to(io::IO, x)
    if x === nothing || x === missing
        print(io, "null")
    elseif x isa Bool                       # before Real — Bool <: Integer
        print(io, x ? "true" : "false")
    elseif x isa Integer
        print(io, x)
    elseif x isa Real
        isfinite(x) ? print(io, Float64(x)) : print(io, "null")   # NaN/Inf aren't valid JSON
    elseif x isa AbstractString
        _slate_json_string(io, x)
    elseif x isa Symbol
        _slate_json_string(io, string(x))
    elseif x isa NamedTuple
        print(io, '{')
        first = true
        for k in keys(x)
            first || print(io, ','); first = false
            _slate_json_string(io, string(k)); print(io, ':'); _slate_json_to(io, x[k])
        end
        print(io, '}')
    elseif x isa AbstractDict
        print(io, '{')
        first = true
        for (k, v) in x
            first || print(io, ','); first = false
            _slate_json_string(io, string(k)); print(io, ':'); _slate_json_to(io, v)
        end
        print(io, '}')
    elseif x isa Union{AbstractVector,Tuple,AbstractSet}
        print(io, '[')
        first = true
        for v in x
            first || print(io, ','); first = false
            _slate_json_to(io, v)
        end
        print(io, ']')
    else
        _slate_json_string(io, string(x))   # not JSON-shaped → its string form, as a safe JS/HTML string
    end
end

"Minimal stdlib-only JSON encoding of a `{{ }}` value, safe to embed inside a `<script>`."
_slate_json(x)::String = (io = IOBuffer(); _slate_json_to(io, x); String(take!(io)))

# Per-section escapers — chosen by the section's language so an interpolated value stays confined.
_web_esc_html(x)::String =
    replace(string(x), '&' => "&amp;", '<' => "&lt;", '>' => "&gt;", '"' => "&quot;", '\'' => "&#39;")
_web_esc_js(x)::String = _slate_json(x)
# CSS has no string-literal quoting for a bare value; keep numbers verbatim and drop the characters that
# could close a declaration/rule/comment so a value can't inject a new rule.
_web_esc_css(x)::String = x isa Real ? string(x) : replace(string(x), r"[{}();:<>\"'\\@]" => "")

const _WEB_SECTION_MACROS = (Symbol("@html_str") => :html,
                             Symbol("@css_str")  => :css,
                             Symbol("@js_str")   => :js)
_web_section_lang(nm) = (for (m, l) in _WEB_SECTION_MACROS; nm === m && return l; end; nothing)

# The tagged sections `(lang => raw)` of a `@web(...)` macrocall AST, in order — the shared reader for
# BOTH the editor (split into panes) and dependency analysis (harvest `{{ }}` reads). Returns `nothing`
# for anything that isn't a `@web` call. Tolerates a `:block`/`:toplevel` wrapper (parsed source).
function _web_macrocall_sections(ex)
    if ex isa Expr && ex.head in (:block, :toplevel)
        for a in ex.args
            s = _web_macrocall_sections(a)
            s === nothing || return s
        end
        return nothing
    end
    (ex isa Expr && ex.head === :macrocall && ex.args[1] === Symbol("@web")) || return nothing
    out = Tuple{Symbol,String}[]
    for a in ex.args[2:end]
        a isa LineNumberNode && continue
        (a isa Expr && a.head === :macrocall) || continue
        lang = _web_section_lang(a.args[1])
        raw = a.args[end]
        (lang === nothing || !(raw isa AbstractString)) && continue
        push!(out, (lang, String(raw)))
    end
    return out
end

# Every `{{ expr }}` string across a web cell's sections — used to compute the cell's reads (deps).
function _web_interp_exprs(src::AbstractString)
    ex = try; Base.Meta.parse(String(src)); catch; nothing; end
    secs = ex === nothing ? nothing : _web_macrocall_sections(ex)
    secs === nothing && return String[]
    exprs = String[]
    for (_, raw) in secs; append!(exprs, _md_interp_exprs(raw)); end
    return exprs
end

# Split a web cell's `@web(...)` source into its three panes for the editor. RAW text extraction (not
# `Base.Meta.parse`, which would triple-quote-DEDENT the sections) using the same regex + strip-one-
# leading/trailing-newline convention as `_web_skin` and the browser's `_webSkin`/`_webSections`, so the
# panes reassemble to the exact stored source — otherwise the reassembly drifts and the cell reads as
# spuriously "edited". Non-`@web` source (e.g. a freshly-converted code cell) falls back to the HTML pane.
function _web_sections(src::AbstractString)
    s = String(src)
    grab(tag) = begin
        m = match(Regex(tag * "\"\"\"([\\s\\S]*?)\"\"\""), s)
        m === nothing ? "" : replace(replace(String(m.captures[1]), r"^\n" => ""), r"\n$" => "")
    end
    html, css, js = grab("html"), grab("css"), grab("js")
    # No tagged sections at all → treat the whole body as HTML (the convert-to-web landing pane).
    (isempty(html) && isempty(css) && isempty(js) && !occursin("\"\"\"", s)) && (html = s)
    return (html = html, css = css, js = js)
end

# Assemble a runnable `@web(...)` skin from editor panes — the on-disk source of a web cell. Parenthesized
# and comma-separated so the sections (triple-quoted, multi-line) parse as one expression. Only non-empty
# sections are emitted; an entirely empty cell keeps an empty html section so it still parses.
function _web_skin(; html::AbstractString = "", css::AbstractString = "", js::AbstractString = "")
    secs = String[]
    for (tag, body) in (("html", html), ("css", css), ("js", js))
        isempty(strip(String(body))) && continue
        push!(secs, string(tag, "\"\"\"\n", body, "\n\"\"\""))
    end
    isempty(secs) && push!(secs, "html\"\"\"\"\"\"")
    return string("@web(", join(secs, ",\n"), ")")
end

# Inverse of `_web_skin`, for a kind change OUT of a web cell. The browser hands `set_kind!` the
# reassembled `@web(...)` skin as the new source; a plain code/markdown cell shouldn't carry that
# wrapper. A skin with a SINGLE section — the code↔web round-trip, where converted code lands in one
# pane (HTML by `_web_sections`) — unwraps to that pane's body, so `code → web → code` returns the
# original text. A genuine multi-pane web cell has no clean plain-text form, so it keeps its runnable
# `@web(...)` intact. Non-skin source (already plain) round-trips through the single-section branch.
function _web_unwrap(src::AbstractString)
    s = _web_sections(src)
    nonempty = filter(!isempty, [s.html, s.css, s.js])
    return length(nonempty) == 1 ? nonempty[1] : String(src)
end

# `Widget` (kind/params/default), `Choice`, `Selection` and `WebPage` are defined in
# SlateExtensionsBase (imported above) — the shared contract. The built-in constructors below build
# `Widget`s at runtime (no syntactic parsing, no `Slider`-name matching); the value lifecycle for
# each built-in kind is registered via `register_kind!` further down.

_wparams(label) = label === nothing ? Dict{String,Any}() : Dict{String,Any}("label" => String(label))

# ── Constructors (real functions; args are runtime values) ────────────────────
function Slider(r::AbstractRange; default = first(r), label = nothing)
    p = _wparams(label)
    p["min"] = first(r); p["max"] = last(r); p["step"] = step(r)
    return Widget("slider", p, default)
end
function Slider(lo::Real, hi::Real, default::Real = lo; step::Real = 1, label = nothing)
    p = _wparams(label); p["min"] = lo; p["max"] = hi; p["step"] = step
    return Widget("slider", p, default)
end
function NumberField(default::Real = 0; min = nothing, max = nothing, label = nothing)
    p = _wparams(label)
    min === nothing || (p["min"] = min); max === nothing || (p["max"] = max)
    return Widget("number", p, default)
end
NumberField(lo::Real, hi::Real, default::Real = lo; label = nothing) =
    Widget("number", merge(_wparams(label), Dict{String,Any}("min" => lo, "max" => hi)), default)
Checkbox(default::Bool = false; label = nothing) = Widget("checkbox", _wparams(label), default)
# `on`/`off` are the text shown for each state (e.g. `Toggle(false; on="Live", off="Paused")`);
# omit them to show the plain true/false value. `label` (like every widget) sets the display name.
function Toggle(default::Bool = false; label = nothing, on = nothing, off = nothing)
    p = _wparams(label)
    on  === nothing || (p["on"]  = String(on))
    off === nothing || (p["off"] = String(off))
    return Widget("toggle", p, default)
end
TextField(default::AbstractString = ""; label = nothing) = Widget("text", _wparams(label), String(default))
TextArea(default::AbstractString = ""; rows::Int = 3, label = nothing) =
    Widget("textarea", merge(_wparams(label), Dict{String,Any}("rows" => rows)), String(default))
# Options for Radio/Select/MultiSelect. Each entry is a bare value (shown as its string) OR a
# `value => label` pair — the bound variable takes `value`, while `label` is what's displayed (and
# may carry `$math$`/markdown, rendered for Radio). Stored as `[{value,label}]`; the value keeps
# its real Julia type so reconcile/coerce match on values, not the (possibly rich) labels.
# Returns (specs, labeled, values): specs is `[{value,label}]`; labeled is true if ANY option was a
# `value => label` pair (→ the widget binds a `Choice` so the label is reachable).
#
# The page sends back only the TEXT of an option value. That text names the value only when the
# widget is PLAIN: every value is a string, symbol, Bool, char, date or finite number, and no two
# values have the same text. Any other option list makes a KEYED widget. Option `i` then holds the
# key `"#opt:i"` in place of its value and a `digest` of it, and `values` holds the values
# (`nothing` for a plain widget). `wrap` gives the cell the value of a key. The values stay in the
# worker (`_wire_params`), because the hub cannot read a type that the notebook defines.
function _norm_options(options)
    specs = Dict{String,Any}[]; vals = Any[]; labeled = false
    for o in options
        if o isa Pair
            labeled = true
            push!(specs, Dict{String,Any}("value" => o.first, "label" => string(o.second)))
        else
            push!(specs, Dict{String,Any}("value" => o, "label" => string(o)))
        end
        push!(vals, specs[end]["value"])
    end
    all(_plain_option, vals) && allunique(map(_browser_text, vals)) && return specs, labeled, nothing
    # A key names the option's position, which a new worker gives the same option: a key made from
    # the value would change with it for a struct or a function the notebook defines.
    for (i, s) in enumerate(specs)
        s["digest"] = _option_digest(s["value"])
        s["value"] = "#opt:$i"
    end
    return specs, labeled, vals
end
# What a keyed option's value is, for the hub's memo key, which reads the digest in place of the key
# (`_memo_bind_value`): the content fingerprint the hub gives every value, else the hash, which may
# change with the worker and then costs a recompute.
_option_digest(v) = try; slate_fingerprint(v); catch; "h" * string(hash(v); base = 62); end
# A plain option value: JSON writes it as a string or a number (see `_norm_options`).
_plain_option(v) = v isa Union{AbstractString,Symbol,Bool,Char,Dates.TimeType} ||
                   (v isa Union{Integer,AbstractFloat} && isfinite(v))
# The text of a plain option value in the page. Pairs that `_same_option` confuses, such as 1 and
# "1", 1 and 1.0, :a and "a", or "01" and 1, get the same text here.
_browser_text(v) = (n = v isa Real && !(v isa Bool) ? float(v) : tryparse(Float64, string(v));
                    n === nothing ? string(v) : string(n))
_opt_values(opts) = Any[o isa AbstractDict ? o["value"] : o for o in opts]
_opt_default(default, vals) = default === nothing ? (isempty(vals) ? nothing : first(vals)) :
                              (default isa Pair ? default.first : default)
_opt_params(label, specs, labeled, vals) = begin
    p = merge(_wparams(label), Dict{String,Any}("options" => specs))
    labeled && (p["labeled"] = true)   # bind a Choice (value + label) rather than the bare value
    vals === nothing || (p["values"] = vals)   # a keyed widget (see `_norm_options`)
    p
end
function Select(options, default = nothing; label = nothing)
    specs, labeled, vals = _norm_options(options)
    p = _opt_params(label, specs, labeled, vals)
    return Widget("select", p, _key_of(p, _opt_default(default, something(vals, _opt_values(specs)))))
end
function Radio(options, default = nothing; label = nothing)
    specs, labeled, vals = _norm_options(options)
    p = _opt_params(label, specs, labeled, vals)
    return Widget("radio", p, _key_of(p, _opt_default(default, something(vals, _opt_values(specs)))))
end
function MultiSelect(options, default = Any[]; label = nothing)   # compact multi-select dropdown (long lists)
    specs, labeled, vals = _norm_options(options)
    p = _opt_params(label, specs, labeled, vals)
    return Widget("multiselect", p, Any[_key_of(p, d isa Pair ? d.first : d) for d in default])
end
function MultiCheckBox(options, default = Any[]; label = nothing)  # checkbox list (small discrete sets)
    specs, labeled, vals = _norm_options(options)
    p = _opt_params(label, specs, labeled, vals)
    return Widget("multicheck", p, Any[_key_of(p, d isa Pair ? d.first : d) for d in default])
end
ColorPicker(default::AbstractString = "#3aa0ff"; label = nothing) = Widget("color", _wparams(label), String(default))
DateField(default = ""; label = nothing) = Widget("date", _wparams(label), string(default))
TimeField(default = ""; label = nothing) = Widget("time", _wparams(label), string(default))
Button(label::AbstractString = "Click") = Widget("button", Dict{String,Any}("label" => String(label)), 0)

# The build step of a presented slide, as a value: `@bind k SlideSteps(3)` is 0 when the slide comes
# up and counts to 3 as the presenter clicks through it, in step with the slide's `::: step` blocks, so
# a figure can build up from computed state rather than from copies of itself. Outside the deck it is
# an ordinary slider, which is how the author scrubs through the build while writing.
function SlideSteps(n::Integer; label = nothing)
    n >= 1 || throw(ArgumentError("SlideSteps needs at least one step, got $n"))
    p = _wparams(label)
    p["min"] = 0; p["max"] = Int(n); p["step"] = 1; p["slidesteps"] = true
    return Widget("slider", p, 0)
end

"""
    RangeSlider(range; default=nothing, label=nothing) -> Widget
    RangeSlider(min, max; step=1, default=nothing, label=nothing) -> Widget

A slider with two thumbs, binding an interval as a `(lo, hi)` NamedTuple.

For choosing a span — a region of a signal, a date window, an axis limit pair — where the two
ends are one decision. Two separate sliders make the reader hold "lo must stay below hi" in their
head and let them cross; one control with two thumbs cannot be put into that state.

```julia
@bind span RangeSlider(400:4000; default = (1500, 1800), label = "region")

lo, hi = span          # destructures
span.lo, span.hi       # or by name
```
"""
function RangeSlider(r::AbstractRange; default = nothing, label = nothing)
    lo, hi, st = float(first(r)), float(last(r)), float(step(r))
    return _rangeslider(lo, hi, st, default, label)
end
RangeSlider(lo::Real, hi::Real; step::Real = 1, default = nothing, label = nothing) =
    _rangeslider(float(lo), float(hi), float(step), default, label)

function _rangeslider(lo, hi, st, default, label)
    lo, hi = minmax(lo, hi)
    d = default === nothing ? (lo, hi) : default
    a, b = d isa NamedTuple ? (d.lo, d.hi) : (first(d), last(d))
    a, b = minmax(clamp(float(a), lo, hi), clamp(float(b), lo, hi))
    p = merge(_wparams(label), Dict{String,Any}("min" => lo, "max" => hi, "step" => st))
    # The wire value is a plain 2-element vector — JSON-native, and what the browser sends back.
    # `wrap` is what turns it into the NamedTuple cells see.
    return Widget("rangeslider", p, Any[a, b])
end

# ── Forms ─────────────────────────────────────────────────────────────────────
"""
    Form(; submit = "Apply", label = nothing, fields...) -> Widget

Several controls that change together, applied at once. Moving a field changes nothing until the
form is applied: the cells reading the form run once, with every field's new value, instead of
running again for each control as it moves. That suits settings that feed an expensive cell (a
campaign, a long simulation), where a reader sets a few of them and then wants one run.

Binds a NamedTuple of the fields' values, each as its own control would bind it (a `Choice` for a
labeled `Select`, `(lo, hi)` for a `RangeSlider`).

```julia
@bind costs Form(horizon = Slider(1:10; default = 5, label = "years"),
                 pump_price = Slider(5_000:5_000:200_000; default = 45_000),
                 spread = Slider(0.1:0.05:1.0; default = 0.5))

costs.horizon * 8760     # a field by name
horizon, price = costs   # or in order
```

A field may be any control that holds a value; a `Button`, a `FileUpload`, a figure pick, a
playhead and another `Form` cannot be fields. `set_bind(:costs, (; horizon = 3, …))` applies values
from a cell, a field left out taking its default.
"""
function Form(; submit::AbstractString = "Apply", label = nothing, fields...)
    isempty(fields) && throw(ArgumentError("Form needs at least one field: Form(name = Slider(…), …)"))
    specs = Any[]
    for (k, w0) in fields
        w = to_widget(w0)
        w.kind in _FORM_EXCLUDED && throw(ArgumentError("Form: field `$k` is a $(w.kind) control, which holds no value a form can apply"))
        push!(specs, Dict{String,Any}("name" => String(k), "kind" => w.kind, "params" => w.params, "default" => w.default))
    end
    p = merge(_wparams(label), Dict{String,Any}("fields" => specs, "submit" => String(submit)))
    return Widget("form", p, Dict{String,Any}(f["name"] => f["default"] for f in specs))
end
const _FORM_EXCLUDED = ("form", "button", "file", "pick", "playhead")
_form_fields(w::Widget) = get(w.params, "fields", Any[])
_form_field(f) = Widget(String(f["kind"]), f["params"], f["default"])
# A form's value as it arrives: a Dict from the browser, a NamedTuple from a cell.
_form_source(v::AbstractDict) = Dict{String,Any}(String(k) => x for (k, x) in v)
_form_source(v::NamedTuple) = Dict{String,Any}(String(k) => x for (k, x) in pairs(v))
_form_source(v) = nothing

# ── Picking on a figure ───────────────────────────────────────────────────────
# A pick control reads its coordinates off a Makie axis: the reader clicks the rendered figure and
# the value arrives in DATA coordinates. The three modes share one kind — the pixel→data mapping,
# the overlay and the throttled commit are identical, and only the pointer gesture and the shape of
# the value differ, so splitting them into three kinds would triplicate the part that is hard.
#
# The control CANNOT be constructed from the figure. A figure that draws the pick (a marker at the
# chosen point, say) reads the bind, so `PickPoint(fig, ax)` would make the bind depend on a figure
# that depends on the bind. The calibration therefore arrives afterwards, from `pick_on!`, and a
# control with none yet is simply uncalibrated: it holds its value and renders inert.

# Wire values are JSON-native flat vectors; `wrap` gives cells the named form.
_pick_xy(d, fallback) =
    d === nothing ? fallback :
    d isa NamedTuple ? Any[float(d.x), float(d.y)] :
    Any[float(first(d)), float(last(d))]

# The candidate set as the wire carries it. Built once for both constructors that take one, so a
# point and a path cannot disagree about the shape the coercion reads.
function _snapto_params(snapto)
    snapto === nothing && return Dict{String,Any}()
    out = Any[]
    for (i, q) in enumerate(snapto)
        # Checked HERE, where the author is, and named by position. `_pick_targets` skips a
        # malformed candidate because it reads whatever the wire sent; a list written in a cell is
        # different — a typo'd station that quietly vanished from the set is found out about much
        # later, by which time the missing choice looks like a bug in picking.
        ok = try; length(q) == 2 && all(x -> x isa Number && isfinite(x), (q[1], q[2])); catch; false; end
        ok || throw(ArgumentError(
            "snapto[$i] is $(repr(q)); each candidate must be two finite numbers, e.g. (x, y)."))
        push!(out, Any[float(q[1]), float(q[2])])
    end
    isempty(out) && throw(ArgumentError("snapto is empty — give at least one candidate, or omit it."))
    return Dict{String,Any}("snapto" => out)
end

function _pick(mode::AbstractString, default, snap, label, extra)
    p = merge(_wparams(label), Dict{String,Any}("mode" => mode, "snap" => float(snap)), extra)
    return Widget("pick", p, default)
end

"""
    PickPoint(; default=(0,0), snap=0, snapto=nothing, label=nothing) -> Widget

Pick a point by clicking (or dragging) on a figure, binding `(x, y)` in DATA coordinates.

`snap` and `snapto` answer different questions. `snap` quantises to a lattice, for a continuous
quantity read to a given precision. `snapto` names the points that may be chosen and takes the
NEAREST one, so a click always lands on a real candidate instead of on whichever lattice point
happens to be closest. Given both, `snapto` wins, being the more specific statement of the choice.

    @bind sensor PickPoint(; snapto = [(s.x, s.y) for s in stations])

Attach it to an axis with [`pick_on!`](@ref) from the cell that builds the figure — the control is
declared first and calibrated after, because a figure that draws the pick reads the bind:

```julia
@bind p PickPoint(; default = (-0.6, -0.9), snap = 0.05)

fig = Figure(); ax = Axis(fig[1, 1]); heatmap!(ax, xs, ys, Z)
scatter!(ax, [p.x], [p.y])          # the marker follows the bind
pick_on!(:p, fig, ax)               # …and the click target follows the axis
fig
```

`snap` is not cosmetic. A continuous pick has no finite domain, so a static export can render the
control but nothing downstream can react to it. Snapping makes the domain a grid, which `@replay`
can enumerate and precompute — so a snapped pick keeps working with no kernel.
"""
PickPoint(; default = (0.0, 0.0), snap = 0, snapto = nothing, label = nothing) =
    _pick("point", _pick_xy(default, Any[0.0, 0.0]), snap, label, _snapto_params(snapto))

"""
    PickRegion(; default=nothing, snap=0, label=nothing) -> Widget

Drag out a box on a figure, binding `(xlo, xhi, ylo, yhi)` in DATA coordinates.

The corners are normalised in coercion, so the value never depends on which way the reader dragged.
Attach it with [`pick_on!`](@ref). A region's domain is not enumerable, so it is a live-only control.
"""
PickRegion(; default = nothing, snap = 0, label = nothing) =
    _pick("region", default === nothing ? nothing :
          Any[float(default[1]), float(default[2]), float(default[3]), float(default[4])],
          snap, label, Dict{String,Any}())

"""
    PickPath(; n=3, default=nothing, snap=0, label=nothing) -> Widget

Click `n` points on a figure, binding them as a `Vector` of `(x, y)` in DATA coordinates.

The length is FIXED at `n`: the reader's clicks fill the path and the next one starts it over. A
variable-length path would be a value whose shape changes under the reader, which neither the
coercion contract nor a static export's domain can express. Attach it with [`pick_on!`](@ref).
"""
PickPath(; n::Integer = 3, default = nothing, snap = 0, snapto = nothing, label = nothing) =
    _pick("path", default === nothing ? Any[] : Any[Any[float(q[1]), float(q[2])] for q in default],
          snap, label, merge(Dict{String,Any}("n" => Int(n)), _snapto_params(snapto)))

# Makie's scale functions, as names the browser can invert. An unrecognised scale is an ERROR
# rather than a silent fallback to linear: a mis-mapped axis returns plausible wrong coordinates,
# which is far worse than refusing to calibrate.
const _PICK_SCALES = Dict{Any,String}()
_pick_scale_name(f) = get(_PICK_SCALES, f) do
    s = string(f)
    s == "identity" ? "linear" :
    s == "log10" ? "log10" : s == "log" ? "ln" : s == "log2" ? "log2" : s == "sqrt" ? "sqrt" :
    error("pick_on!: unsupported axis scale $(s). Supported: identity, log10, log, log2, sqrt.")
end

"""
    axis_calibration(figure, axis) -> Dict

The mapping from a rendered figure's pixels to ONE axis's data coordinates: where the axis sits in
the image, what data range it spans, and how each coordinate is scaled.

Duck-typed on the axis rather than typed against Makie, so this file keeps no plotting dependency.
Everything comes from the axis itself, so the mapping is exact rather than assumed — in particular
`scene.viewport` is the PLOTTED area, so an `aspect = DataAspect()` axis that letterboxes inside
its layout cell is already accounted for. An axis with no `finallimits` (a `PolarAxis`, an `Axis3`)
cannot be mapped by a rectangle and is refused.
"""
function axis_calibration(figure, axis)
    hasproperty(axis, :finallimits) ||
        error("pick_on!: this axis has no rectangular data mapping (got $(typeof(axis))). " *
              "Picking works on a Cartesian `Axis`.")
    vp   = axis.scene.viewport[]
    lims = axis.finallimits[]
    # An `Axis3` HAS `finallimits` — three-dimensional ones. Taking the first two would map a
    # rotated projection as if it were flat: plausible coordinates, quietly wrong, with nothing to
    # notice. A click on a 3-D scene is a ray, not a point, so refuse it outright.
    length(lims.origin) == 2 ||
        error("pick_on!: this axis is $(length(lims.origin))-dimensional (got $(typeof(axis))). " *
              "Picking needs a flat pixel→data rectangle, so it works on a 2-D Cartesian `Axis`.")
    # The figure's own pixel size, read through the SAME accessor as the axis rather than `size`,
    # so the two rectangles cannot come from different conventions.
    W, H = float.(figure.scene.viewport[].widths)
    ox, oy = float.(vp.origin); wx, wy = float.(vp.widths)
    (wx > 0 && wy > 0 && W > 0 && H > 0) || error("pick_on!: the axis has no area yet — " *
        "call `pick_on!` after the figure is built, with the axis already populated.")
    x0, y0 = float(lims.origin[1]), float(lims.origin[2])
    xlo, xhi = x0, x0 + float(lims.widths[1])
    ylo, yhi = y0, y0 + float(lims.widths[2])
    # A REVERSED axis draws the same limits mirrored, and `finallimits` does not say so: it still
    # reads low-to-high while the pixels run the other way. Reporting the limits in drawing order
    # is what keeps the mapping a plain interpolation; taking them at face value would put every
    # click on the wrong side of the axis while still returning a number in range.
    rev(sym) = hasproperty(axis, sym) && getproperty(axis, sym)[] === true
    rev(:xreversed) && ((xlo, xhi) = (xhi, xlo))
    rev(:yreversed) && ((ylo, yhi) = (yhi, ylo))
    # CSS-ready: the browser positions an overlay on the <img>, whose origin is TOP-left while
    # Makie's viewport origin is bottom-left.
    return Dict{String,Any}(
        "rect"   => Dict{String,Any}("left" => ox / W, "top" => 1 - (oy + wy) / H,
                                     "width" => wx / W, "height" => wy / H),
        "xlim"   => Any[xlo, xhi],
        "ylim"   => Any[ylo, yhi],
        "xscale" => _pick_scale_name(axis.xscale[]),
        "yscale" => _pick_scale_name(axis.yscale[]),
    )
end

"""
    pick_on!(name::Symbol, figure, axis)

Point the pick control `name` at `axis` of `figure`: from here on, a click inside that axis sets
the bind, in data coordinates.

Call it from the cell that BUILDS the figure, which is also the cell that reads the bind — the
control is declared without a figure precisely so this can happen afterwards. It declares a cell
effect rather than setting anything, so the calibration rides out with the figure it describes and
cannot get out of step with it: re-run the cell, change the limits, resize, and the next
calibration replaces the last. Outside a harvesting eval (a plain `julia notebook.jl`) it is a
no-op, so a notebook still runs as a script.

```julia
@bind p PickPoint(; snap = 0.05)

fig = Figure(); ax = Axis(fig[1, 1]); heatmap!(ax, xs, ys, Z)
scatter!(ax, [p.x], [p.y])
pick_on!(:p, fig, ax)
fig
```

CALL IT LAST. It measures where the axis IS, so anything that changes the layout afterwards — a
title, an axis label, a legend, another plot in the figure — moves the axis out from under that
measurement, and every click then lands offset by however far it shifted. That failure is silent:
the control still returns coordinates in range, they are just the wrong ones. A title that reports
the picked value is the trap worth naming, because it changes the layout on every pick; put that
readout in a markdown cell below the figure instead.
"""
function pick_on!(name::Symbol, figure, axis)
    _slate_effect(:pick; names = [name], calibration = axis_calibration(figure, axis))
    return nothing
end
pick_on!(name::AbstractString, figure, axis) = pick_on!(Symbol(name), figure, axis)

"""
    FileUpload(; accept="", label=nothing, maxbytes=0) -> Widget

A file the READER supplies. The browser sends the bytes to the server, which stores them under the
notebook's `datadir()` and binds an [`UploadedFile`](@ref) — so downstream cells get a real path
and recompute exactly as they would for a moved slider. Before anything is uploaded the value is
`nothing`.

`accept` is the file-picker filter, in the HTML `accept` vocabulary (`".csv"`, `".csv,.txt"`,
`"text/*"`); it is a convenience for the reader, not a guarantee — validate what you actually got.
`maxbytes` rejects anything larger (0 = the server default).

```julia
@bind datafile FileUpload(; accept = ".csv", label = "Data")

if datafile === nothing
    md"Upload a file to begin."
else
    CSV.read(datafile.path, DataFrame)
end
```
"""
function FileUpload(; accept::AbstractString = "", label = nothing, maxbytes::Integer = 0)
    p = _wparams(label)
    isempty(accept) || (p["accept"] = String(accept))
    maxbytes > 0 && (p["maxbytes"] = Int(maxbytes))
    return Widget("fileupload", p, nothing)
end
# A DRIVEN control: an animation player pushes its current 1-based frame index here (browser→Julia,
# throttled), so `@bind t playhead(anim)` lets other cells react to playback. It has no input of its
# own — the player IS the control. Links to its animation by the manifest's animId.
function playhead(anim; label = nothing)
    p = _wparams(label)
    p["animId"] = hasproperty(anim, :manifest) ? String(get(anim.manifest, "animId", "")) : ""
    return Widget("playhead", p, 1)
end

# A CLICKABLE table: renders `data` (a DataFrame / any Tables.jl source / columns+rows — anything
# `slate_table` accepts) and binds the CLICKED ROW as a NamedTuple with a field per column, so
# `@bind sel TableSelect(df)` gives `sel.colname` downstream. The wire/registry value is the 1-based
# row index (0 = nothing selected); the user-facing variable is the row NamedTuple, built in
# `_wrap_choice` (mirrors how a labeled Select stores the bare value but hands the user a `Choice`).
# `maxrows` caps the rendered/selectable rows so a huge frame stays snappy (truncation is flagged);
# `default` is an optional 1-based initial row.
function TableSelect(data; default = nothing, label = nothing, maxrows::Integer = 200)
    st = slate_table(data)   # accepts anything slate_table does (Tables.jl source, Vector{NamedTuple}, …)
    n = min(length(st.rows), Int(maxrows))
    p = _wparams(label)
    p["columns"] = Any[_col_wire(c) for c in st.columns]   # object-form columns (name/type/align/format)
    p["rows"] = st.rows[1:n]
    o = Dict{String,Any}("nrows" => get(st.opts, "nrows", length(st.rows)), "ncols" => length(st.columns))
    length(st.rows) > n && (o["truncated"] = true)
    p["opts"] = o
    return Widget("tableselect", p, default === nothing ? 0 : clamp(Int(default), 0, n))
end
# The clicked row of a TableSelect as a NamedTuple (field per column). `idx` is 1-based; 0 or
# out-of-range → `nothing` (no selection). Column names become the field Symbols (dot access works
# for identifier-like names); values are the JSON-safe cell values captured at construction.
function _row_namedtuple(w::Widget, idx::Integer)
    rows = get(w.params, "rows", Vector{Any}[])
    (idx < 1 || idx > length(rows)) && return nothing
    cols = get(w.params, "columns", Any[])
    row = rows[idx]
    _cname(c) = c isa AbstractDict ? String(get(c, "name", "")) : string(c)   # object-form columns → name
    names = Tuple(Symbol(_cname(c)) for c in cols)
    vals = Tuple(i <= length(row) ? row[i] : nothing for i in eachindex(cols))
    return NamedTuple{names}(vals)
end

# A generic widget of a THIRD-PARTY kind — the Julia half of the widget extension point.
# Pair it with a front-end `slateRegisterWidget("<kind>", …)` (assets/js/view.js) that renders
# and wires the control in the browser. `params` cross to the browser as the spec's params; the
# value round-trips through `coerce_bind`'s identity default (unknown kinds pass through), so a
# string-valued custom widget needs no server-side coercion. Example:
#   @bind ans custom_widget("mathfield"; label = "your answer")
custom_widget(kind::AbstractString, default = ""; kwargs...) =
    Widget(String(kind), Dict{String,Any}(String(k) => v for (k, v) in kwargs), default)

const _WIDGET_CTORS = (:Slider, :NumberField, :Checkbox, :Toggle, :TextField, :TextArea,
                       :Select, :Radio, :MultiSelect, :MultiCheckBox, :ColorPicker, :DateField,
                       :TimeField, :Button, :SlideSteps, :FileUpload, :RangeSlider, :playhead, :TableSelect,
                       :PickPoint, :PickRegion, :PickPath, :Form,
                       :custom_widget,
                       # Not a widget but a modifier over one — injected alongside so
                       # `@bind x hidden(Slider(…))` needs no import.
                       :hidden)

# ── Value lifecycle ───────────────────────────────────────────────────────────
# `coerce_bind` (browser value → Julia value), `reconcile_bind` (persistence across a bind-cell
# re-run) and `wrap_value` (registry value → user-facing value) are SlateExtensionsBase's per-kind
# registry (imported above). The built-in kinds register their hooks in `_register_builtin_kinds!()`
# below (after the option/label helpers), through the SAME `register_kind!` seam a third party uses —
# so a built-in widget is not privileged over an extension one.

# ── Per-notebook bind runtime ─────────────────────────────────────────────────
# `reg` is the notebook's registry (name => (widget, value)); `sink` collects the
# binds DECLARED during the current eval so `run_capture` can report them to the
# host. Both are created per-notebook in `_populate_notebook_ns!` and closed over,
# so each notebook is isolated and a module reset starts fresh (→ defaults).
# (label, 1-based index) for value `v` in an option widget's specs (label falls back to v's string).
function _lookup_option(w::Widget, v)
    for (i, o) in enumerate(get(w.params, "options", ()))
        if o isa AbstractDict
            # `_same_option`, not `isequal`: the value may still be the browser's string form, and
            # a labeled option that failed to match here silently lost its LABEL (the `Choice`
            # fell back to the raw value's string, so `pick.label` showed "10000000" instead of
            # "very stiff").
            _same_option(get(o, "value", nothing), v) && return (String(o["label"]), i)
        elseif _same_option(o, v)
            return (string(o), i)
        end
    end
    return (string(v), 0)
end
_choice(w::Widget, v) = (li = _lookup_option(w, v); Choice(_unkey(w, v), li[1], li[2]))

# Does a browser-returned option value name this option? An `<option>` carries its value as TEXT,
# so what comes back is a String and has to be matched against the real Julia value.
#
# A plain `string(v0) == string(v)` is not enough, because the two ends stringify numbers
# differently: Julia writes `1.0e7`, JavaScript writes `10000000`, and `10000.0` vs `10000`. So a
# `Select` whose options were NUMBERS silently failed to round-trip — the bind kept the raw String,
# and a cell doing arithmetic on it got a `TypeError` naming a type the author never chose. (It
# looked fine until the reader first CHANGED the dropdown, because the default never makes the
# round trip.)
#
# Compare numerically when both sides can be read as numbers, and fall back to the string form
# otherwise — so `1e7` matches `"10000000"`, while string options keep matching exactly.
# Decimal places implied by a step — 1 → 0, 0.05 → 2. Used to round a snapped value back to the
# precision the step describes; mirrors `precision()` in js/widget-rangeslider.js, which decides
# how the same value is DISPLAYED, so the shown and stored forms agree.
function _step_digits(st::Real)
    (st <= 0 || st >= 1 || !isfinite(st)) && return 0
    return clamp(ceil(Int, -log10(st)) + 1, 0, 10)
end

# A vector matches a tuple element by element, because JSON from an agent has no tuples:
# `["dog", 2]` names `("dog", 2)`.
function _same_option(v0, v)
    if v0 isa Union{Tuple,AbstractVector} && v isa Union{Tuple,AbstractVector}
        return length(v0) == length(v) && all(((a, b),) -> _same_option(a, b), zip(v0, v))
    end
    string(v0) == string(v) && return true
    n0 = v0 isa Number ? float(v0) : tryparse(Float64, string(v0))
    n1 = v isa Number ? float(v) : tryparse(Float64, string(v))
    return n0 !== nothing && n1 !== nothing && n0 == n1
end

# ── Keyed option widgets (see `_norm_options`) ───────────────────────────────
# The position of the option value `v` in `vals`, or 0. The first pass that finds an option wins:
# `===`, so that `1.0` finds the option `1.0` before the option `1`; then `isequal`; then
# `_same_option`, so that a vector from JSON finds a tuple option.
function _value_index(vals, v)
    i = findfirst(x -> x === v, vals)
    i === nothing && (i = findfirst(x -> isequal(x, v), vals))
    i === nothing && (i = findfirst(x -> _same_option(x, v), vals))
    return something(i, 0)
end
# The registry value for the option value `v`: its key on a keyed widget with params `p`, else `v`.
_key_of(p, v) = (vals = get(p, "values", nothing); i = vals === nothing ? 0 : _value_index(vals, v);
                 i == 0 ? v : p["options"][i]["value"])
# The option value of the key `k` on a keyed widget, else `k`.
function _unkey(w::Widget, k)
    vals = get(w.params, "values", nothing)
    vals === nothing && return k
    i = findfirst(o -> isequal(o["value"], k), w.params["options"])
    return i === nothing ? k : vals[i]
end
# The registry value of the option that `v` names, else `nothing`. The page names an option by its
# text (a key is text too). A cell, an agent or an extension can also give the value of an option
# of a keyed widget. A plain option value is never `nothing`, and a key is a string.
function _find_option(w::Widget, v)
    for v0 in _opt_values(get(w.params, "options", ()))
        _same_option(v0, v) && return v0
    end
    i = haskey(w.params, "values") ? _value_index(w.params["values"], v) : 0
    return i == 0 ? nothing : w.params["options"][i]["value"]
end
function _coerce_option(w::Widget, v)
    o = _find_option(w, v)
    o === nothing || return o
    # A key of no option comes from a page that shows an old option list.
    return haskey(w.params, "values") && v isa AbstractString && startswith(v, "#opt:") ? w.default : v
end
# The registry value in the new widget `nw` for the old registry value `ov` of `ow`, else `nothing`
# when the new list does not have the option. The old option value finds its place in the new list,
# also between a plain and a keyed widget. Never by the key: a key is a position, and the option at
# that position may now be another one.
function _carry_option(ow::Widget, ov, nw::Widget)
    keep = _opt_values(get(nw.params, "options", ()))
    k = _key_of(nw.params, _unkey(ow, ov))
    return k in keep ? k : nothing
end
const _OPTION_KINDS = ("select", "radio", "multiselect", "multicheck")
# The params that leave the worker: the option values of a keyed widget stay here, a form's fields'
# among them.
function _wire_params(w::Widget)
    w.kind in _OPTION_KINDS && haskey(w.params, "values") && return delete!(copy(w.params), "values")
    if w.kind == "form"
        p = copy(w.params)
        p["fields"] = Any[merge(f, Dict{String,Any}("params" => _wire_params(_form_field(f)))) for f in _form_fields(w)]
        return p
    end
    return w.params
end

# Register the value lifecycle for each built-in kind through SlateExtensionsBase's `register_kind!`
# — the SAME seam a third-party widget uses. Hooks: coerce(w, v) (browser value → Julia value),
# reconcile(ow, ov, nw) (bind-cell re-run, SAME kind — the kind-changed reset is generic, in
# `reconcile_bind`), wrap(w, v) (registry value → user-facing value). Runs once at module load.
function _register_builtin_kinds!()
    # Slider / Number — numeric. Key the int-vs-float coercion on the widget's DEFAULT type, not
    # `step`: a Float64 slider (`Slider(0.0, 10.0)`) defaults step to 1 (Integer), which would else
    # truncate its values to Int. Reconcile keeps the value while still within [min,max].
    numcoerce(w, v) = v isa Number ? ((w.default isa Integer && isinteger(v)) ? Int(round(v)) : float(v)) : v
    function numrecon(ow, ov, nw)
        lo = get(nw.params, "min", -Inf); hi = get(nw.params, "max", Inf)
        (ov isa Number && lo <= ov <= hi) ? ov : nw.default
    end
    for k in ("slider", "number")
        register_kind!(k; coerce = numcoerce, reconcile = numrecon)
    end
    # Checkbox / Toggle — boolean (reconcile keeps the value: the default).
    for k in ("checkbox", "toggle")
        register_kind!(k; coerce = (w, v) -> v === true || v == 1)
    end
    # Button / playhead — an integer counter / frame index.
    for k in ("button", "playhead")
        register_kind!(k; coerce = (w, v) -> v isa Number ? Int(round(v)) : v)
    end
    # A COMPOSITE control's wire value is a flat vector, but what a cell READS is the wrapped form:
    # `(lo, hi)` for a range slider, `(x, y)` for a pick. Writing that value straight back —
    # `set_bind(:span, span)`, or passing it on from another control — has to mean what it says, so
    # a Tuple or NamedTuple is flattened to the wire shape before any of the checks below. Without
    # this the value a cell was just handed fails its own control's shape test and coerces to the
    # DEFAULT, which moves the control instead of leaving it where it was.
    _wire_seq(v) = (v isa Tuple || v isa NamedTuple) ? Any[v...] : v

    # RangeSlider — two numbers that are one decision. Coercion is where the invariant lives: the
    # pair is always sorted and inside the widget's own bounds, so a cell reading `span.lo` can
    # never see it above `span.hi` no matter what the browser sent.
    function _rs_pair(w, v)
        lo = float(get(w.params, "min", 0)); hi = float(get(w.params, "max", 1))
        st = float(get(w.params, "step", 1))
        d = w.default isa AbstractVector && length(w.default) == 2 ? w.default : Any[lo, hi]
        v = _wire_seq(v)
        (v isa AbstractVector && length(v) == 2 && all(x -> x isa Number, v)) || return d
        # SNAP to the control's own step. The thumb can only ever sit on a step, but another input
        # device can hand over anything — an `echart(…; select = …)` brush posts raw axis
        # coordinates, so a drag produced values like `733.206106870229`. Left unsnapped that is
        # meaningless precision the reader never asked for, it leaks into every axis label and
        # readout downstream, and the slider thumb cannot actually represent it, so the two inputs
        # disagree by up to a step. Snapping here — in the ONE place a value enters the bind —
        # keeps every writer honest instead of asking each one to round.
        # `lo + n*st` reintroduces the very noise the snap exists to remove (a 0.05 step lands on
        # 0.30000000000000004), so the result is rounded to the step's own precision.
        dg = _step_digits(st)
        snap(x) = st > 0 ? round(lo + round((clamp(float(x), lo, hi) - lo) / st) * st; digits = dg) :
                           clamp(float(x), lo, hi)
        a, b = minmax(clamp(snap(v[1]), lo, hi), clamp(snap(v[2]), lo, hi))
        return Any[a, b]
    end
    register_kind!("rangeslider";
        coerce = _rs_pair,
        # A re-run of the bind cell keeps the reader's span when it still fits the (possibly new)
        # bounds — the same rule the single Slider uses.
        reconcile = function (ow, ov, nw)
            lo = float(get(nw.params, "min", 0)); hi = float(get(nw.params, "max", 1))
            (ov isa AbstractVector && length(ov) == 2 &&
             all(x -> x isa Number && lo <= x <= hi, ov)) ? ov : nw.default
        end,
        wrap = (w, v) -> begin
            p = v isa AbstractVector && length(v) == 2 ? v : w.default
            (; lo = float(p[1]), hi = float(p[2]))
        end)
    # Pick — a point, box or path read off a figure. As with the RangeSlider, coercion is where the
    # invariants live: a value is clamped into the axis's own data limits, a box has its corners
    # normalised so the drag direction cannot show through, and a path is trimmed to its declared
    # length. Doing it here means the browser, `set_bind` from a cell and the agent tool all land on
    # the same guarantees, and a cell reading `r.xlo` can never see it above `r.xhi`.
    #
    # An UNCALIBRATED control (no `pick_on!` yet) has no limits to clamp to, so it passes values
    # through untouched rather than inventing a range.
    _pick_lim(w, ax) = begin
        l = get(w.params, ax, nothing)
        (l isa AbstractVector && length(l) == 2 && all(x -> x isa Number, l)) ?
            (float(l[1]), float(l[2])) : nothing
    end
    _pick_snap(w, v, lim) = begin
        st = float(get(w.params, "snap", 0))
        x = float(v)
        lim !== nothing && (x = clamp(x, min(lim...), max(lim...)))
        st <= 0 && return x
        # Anchor the grid at the axis floor, so it stays put as limits move, and round to the
        # step's own precision — `lo + n*st` reintroduces the noise the snap exists to remove
        # (a 0.05 step lands on 0.30000000000000004). Same rule the RangeSlider snaps by.
        lo = lim === nothing ? 0.0 : min(lim...)
        round(lo + round((x - lo) / st) * st; digits = _step_digits(st))
    end
    # `_wire_seq` here too, so a path's individual points may be `(x, y)` or `(x = …, y = …)` —
    # the shape `wrap` hands back for each point of a path.
    # NaN is the one number with no sensible clamp: it survives both `clamp` and `round`, so it
    # would reach a cell as a coordinate and break whatever it is plotted into, far from here.
    # `Inf` needs no special case — it clamps to the axis edge like any out-of-range value.
    _pick_num(x) = x isa Number && !isnan(x)
    # The candidate set for `snapto`, as `[[x, y], …]`, or `nothing` when the control has none.
    _pick_targets(w) = begin
        t = get(w.params, "snapto", nothing)
        (t isa AbstractVector && !isempty(t)) || return nothing
        out = Any[]
        for q in t
            p = _wire_seq(q)
            (p isa AbstractVector && length(p) == 2 && all(_pick_num, p)) || continue
            push!(out, Any[float(p[1]), float(p[2])])
        end
        isempty(out) ? nothing : out
    end
    # `snap` quantises to a lattice; `snapto` chooses the NEAREST of a given set. They answer
    # different questions — "anywhere, to this precision" against "one of these" — and the second
    # has no radius to miss, so a click always resolves to a real candidate. Given both, the
    # candidate set wins: it is the more specific statement of what the reader may choose.
    #
    # "Nearest" is measured ACROSS THE AXIS, not in data units. Raw `(x-tx)² + (y-ty)²` is
    # meaningless when the two axes carry different quantities: on the log section of the pick
    # example, x spans 1…10000 against y's 0…1, so the x term swamps the y term entirely and the
    # candidate chosen is not the one under the cursor. Both coordinates go through the axis's own
    # scale first and are then divided by its span, which is the position the reader is looking at.
    # The browser's hover highlight computes the same fraction, so the lit candidate and the
    # committed one cannot disagree.
    _pick_fwd(scale, v) = begin
        s = String(scale)
        s == "log10" ? (v > 0 ? log10(v) : -Inf) :
        s == "ln"    ? (v > 0 ? log(v)   : -Inf) :
        s == "log2"  ? (v > 0 ? log2(v)  : -Inf) :
        s == "sqrt"  ? (v >= 0 ? sqrt(v) : -Inf) : float(v)
    end
    # Position across one axis, 0..1. No calibration yet (or a degenerate span) ⇒ the raw value, so
    # an uncalibrated control still picks something sensible instead of dividing by zero.
    _pick_frac(w, v, key, scalekey) = begin
        lim = _pick_lim(w, key)
        lim === nothing && return float(v)
        sc = get(w.params, scalekey, "linear")
        a, b = _pick_fwd(sc, lim[1]), _pick_fwd(sc, lim[2])
        (isfinite(a) && isfinite(b) && b != a) || return float(v)
        f = _pick_fwd(sc, float(v))
        isfinite(f) ? (f - a) / (b - a) : 0.0
    end
    _pick_nearest(w, ts, x, y) = begin
        fx, fy = _pick_frac(w, x, "xlim", "xscale"), _pick_frac(w, y, "ylim", "yscale")
        ts[argmin([(fx - _pick_frac(w, t[1], "xlim", "xscale"))^2 +
                   (fy - _pick_frac(w, t[2], "ylim", "yscale"))^2 for t in ts])]
    end
    _pick_pt(w, q) = begin
        q = _wire_seq(q)
        (q isa AbstractVector && length(q) == 2 && all(_pick_num, q)) || return nothing
        ts = _pick_targets(w)
        # A candidate is returned AS GIVEN, without the axis clamp the other paths apply. The
        # author named this point, so moving it to the axis edge would hand back a coordinate that
        # is in no sense what they listed. A candidate outside the current limits is simply one the
        # reader cannot reach by clicking, which is the author's business, not a value to rewrite.
        ts === nothing ||
            return copy(_pick_nearest(w, ts, float(q[1]), float(q[2])))
        Any[_pick_snap(w, q[1], _pick_lim(w, "xlim")), _pick_snap(w, q[2], _pick_lim(w, "ylim"))]
    end
    function _pick_coerce(w, v)
        mode = String(get(w.params, "mode", "point"))
        v = _wire_seq(v)
        if mode == "point"
            p = _pick_pt(w, v)
            return p === nothing ? w.default : p
        elseif mode == "region"
            # The wire order is [xlo, xhi, ylo, yhi] — BOTH x's, then both y's — matching `wrap`
            # and the constructor's `default`. Reading it as two corner points instead silently
            # transposes the box, which still type-checks and still looks like a box.
            (v isa AbstractVector && length(v) == 4 && all(_pick_num, v)) || return w.default
            xl, yl = _pick_lim(w, "xlim"), _pick_lim(w, "ylim")
            xlo, xhi = minmax(_pick_snap(w, v[1], xl), _pick_snap(w, v[2], xl))
            ylo, yhi = minmax(_pick_snap(w, v[3], yl), _pick_snap(w, v[4], yl))
            return Any[xlo, xhi, ylo, yhi]
        else # path — fixed length, so a short list is still in progress and a long one is trimmed
            v isa AbstractVector || return w.default
            pts = Any[]
            for q in v
                p = _pick_pt(w, q)
                p === nothing || push!(pts, p)
            end
            n = Int(get(w.params, "n", 0))
            n > 0 && length(pts) > n && (pts = pts[1:n])
            return pts
        end
    end
    # A pick on a figure is CONTINUOUS unless the author snapped it, and only a snapped one can be
    # exported: `snap` turns the axis into a grid small enough to precompute, so a reader clicking an
    # offline page lands on a point the export already has an answer for. The grid is built from the
    # SAME `_pick_snap` the coercion uses, because the page matches a live value to a precomputed
    # column with `isequal` — two roundings that merely agree would eventually not.
    _pick_axis_grid(w, key, st) = begin
        lim = _pick_lim(w, key)
        lim === nothing && return nothing
        lo, hi = min(lim...), max(lim...)
        hi > lo || return nothing
        Any[_pick_snap(w, lo + i * st, lim) for i in 0:floor(Int, (hi - lo) / st + 1e-9)]
    end
    function _pick_domain(w)
        String(get(w.params, "mode", "point")) == "point" || return nothing
        # A candidate set IS the domain — exactly, with no grid to build and no cap to check
        # against, which is the other reason to prefer it when the choices are known.
        ts = _pick_targets(w)
        ts === nothing || return length(ts) > SlateExtensionsBase.REPLAY_DOMAIN_CAP ? nothing :
                                 Any[copy(t) for t in ts]
        st = get(w.params, "snap", 0)
        (st isa Real && st > 0) || return nothing
        gx = _pick_axis_grid(w, "xlim", float(st)); gy = _pick_axis_grid(w, "ylim", float(st))
        (gx === nothing || gy === nothing) && return nothing
        length(gx) * length(gy) > SlateExtensionsBase.REPLAY_DOMAIN_CAP && return nothing
        # Row-major, so dragging horizontally sweeps a contiguous run of the domain.
        return Any[Any[x, y] for y in gy for x in gx]
    end
    register_kind!("pick";
        domain = _pick_domain,
        coerce = _pick_coerce,
        # Re-running the bind cell must not throw away where the reader clicked. Recalibration is
        # not a bind-cell re-run — it goes through `pick_on!` — so the only thing arriving here is a
        # genuine redeclaration, and the reader's pick survives it if it is still well-formed.
        reconcile = function (ow, ov, nw)
            ov === nothing && return nw.default
            c = _pick_coerce(nw, ov)
            c === nw.default && ov != nw.default ? nw.default : c
        end,
        wrap = (w, v) -> begin
            mode = String(get(w.params, "mode", "point"))
            if mode == "point"
                p = v isa AbstractVector && length(v) == 2 ? v : Any[0.0, 0.0]
                (; x = float(p[1]), y = float(p[2]))
            elseif mode == "region"
                v isa AbstractVector && length(v) == 4 || return nothing
                (; xlo = float(v[1]), xhi = float(v[2]), ylo = float(v[3]), yhi = float(v[4]))
            else
                v isa AbstractVector || return NamedTuple{(:x, :y),Tuple{Float64,Float64}}[]
                [(; x = float(q[1]), y = float(q[2])) for q in v
                 if q isa AbstractVector && length(q) == 2]
            end
        end)
    # FileUpload — the SERVER sets this one, not the browser: the upload route stores the bytes and
    # binds the resulting record (a plain Dict, so it survives the wire and the notebook footer).
    # `wrap` turns it into the `UploadedFile` cells actually see. Reconcile keeps an uploaded file
    # across a re-run of its bind cell — re-running the cell that declares the control must not
    # silently discard the reader's file and leave the app looking like it never happened.
    _uploaded(v) = v isa AbstractDict && !isempty(String(get(v, "path", ""))) ?
        UploadedFile(String(get(v, "name", "")), String(get(v, "path", "")),
                     Int(get(v, "size", 0)), String(get(v, "mime", "")),
                     Float64(get(v, "uploaded", 0.0))) : nothing
    register_kind!("fileupload";
        coerce = (w, v) -> v isa AbstractDict ? v : nothing,
        reconcile = (ow, ov, nw) -> ov isa AbstractDict ? ov : nw.default,
        wrap = (w, v) -> _uploaded(v))
    # TableSelect — the browser sends the clicked row's 1-based index; clamp to the known rows
    # (0 = none). The user-facing value is that row as a NamedTuple.
    register_kind!("tableselect";
        coerce = function (w, v)
            n = length(get(w.params, "rows", ()))
            i = v isa Number ? Int(round(v)) : 0
            (1 <= i <= n) ? i : 0
        end,
        reconcile = function (ow, ov, nw)
            n = length(get(nw.params, "rows", ()))
            (ov isa Integer && 1 <= ov <= n) ? ov : nw.default
        end,
        wrap = (w, v) -> _row_namedtuple(w, v isa Integer ? v : 0))
    # Select / Radio — the browser sends the option's stringified value; map it back to the real
    # value. A labeled option binds a `Choice` (value + label); a bare option stays its value. A
    # keyed widget (see `_norm_options`) holds the key of the option, and `wrap` gives its value.
    for k in ("select", "radio")
        register_kind!(k;
            coerce = _coerce_option,
            reconcile = (ow, ov, nw) -> (o = _carry_option(ow, ov, nw); o === nothing ? nw.default : o),
            wrap = (w, v) -> get(w.params, "labeled", false) === true ? _choice(w, v) : _unkey(w, v))
    end
    # MultiSelect / MultiCheckBox — a set of stringified values; keep those still in the option set.
    # Labeled → a `Selection` (value+label dict); bare → the value vector.
    for k in ("multiselect", "multicheck")
        register_kind!(k;
            coerce = function (w, v)
                vals = _opt_values(get(w.params, "options", ()))
                sel = v isa AbstractVector ? v : (v === nothing ? Any[] : Any[v])
                haskey(w.params, "values") && (sel = Any[_find_option(w, s) for s in sel])   # keyed: each key
                Any[v0 for v0 in vals if any(s -> _same_option(v0, s), sel)]
            end,
            reconcile = function (ow, ov, nw)
                ov isa AbstractVector || return nw.default
                [o for o in (_carry_option(ow, v, nw) for v in ov) if o !== nothing]
            end,
            wrap = (w, v) -> get(w.params, "labeled", false) === true ? Selection(Choice[_choice(w, x) for x in v]) :
                             haskey(w.params, "values") ? Any[_unkey(w, x) for x in v] : v)
    end
    # Form — each field's value through its own kind's hooks. The registry value is a Dict by field
    # name (what the browser sends on Apply); a cell reads a NamedTuple in the fields' order. A
    # field the value leaves out takes its default, and a re-run of the bind cell keeps each field
    # that is still there, as its own control would.
    register_kind!("form";
        coerce = function (w, v)
            src = _form_source(v)
            Dict{String,Any}(String(f["name"]) => (src !== nothing && haskey(src, f["name"]) ? coerce_bind(_form_field(f), src[f["name"]]) : f["default"])
                             for f in _form_fields(w))
        end,
        reconcile = function (ow, ov, nw)
            old = Dict(String(f["name"]) => f for f in _form_fields(ow))
            Dict{String,Any}(String(f["name"]) => (haskey(old, f["name"]) && ov isa AbstractDict && haskey(ov, f["name"]) ?
                                                   reconcile_bind(_form_field(old[f["name"]]), ov[f["name"]], _form_field(f)) : f["default"])
                             for f in _form_fields(nw))
        end,
        wrap = function (w, v)
            fs = _form_fields(w)
            vals = Tuple(wrap_value(_form_field(f), v isa AbstractDict && haskey(v, f["name"]) ? v[f["name"]] : f["default"]) for f in fs)
            NamedTuple{Tuple(Symbol(f["name"]) for f in fs)}(vals)
        end)
    return nothing
end
_register_builtin_kinds!()

# The per-eval `@bind` sink is TASK-LOCAL, so cells evaluated CONCURRENTLY (the parallel batch) each
# collect their own controls instead of racing on one shared vector. `run_capture` seeds/reads it.
const _BIND_SINK_KEY = :__slate_binds

function _do_bind(reg::Dict{Symbol,Tuple{Widget,Any}}, reglock::ReentrantLock, name::Symbol, w0)
    # Lazily load this widget type's front-end the first time it's bound (dispatch on the type — a
    # package needs no `__init__`; a no-op for built-ins and any type with no `required_assets` method).
    SlateExtensionsBase.ensure_widget_assets!(typeof(w0))
    w = to_widget(w0)   # accept a Widget OR any value with a `to_widget` method (the extension seam)
    # The registry PERSISTS across evals and is shared, so a concurrent bind batch would resize the
    # Dict from two tasks at once — guard it. (The sink below is task-local, so it needs no lock.)
    val = lock(reglock) do
        prev = get(reg, name, nothing)
        v = if prev === nothing
            w.default
        elseif prev[1].kind == "?"
            # `"?"` is the placeholder `_do_set_bind` fabricates when the browser sets a value for a
            # name the registry doesn't know yet (a control-change race before this cell's first run).
            # Not a real "type changed" — coerce the pending value against the REAL widget.
            coerce_bind(w, prev[2])
        else
            reconcile_bind(prev[1], prev[2], w)   # keeps the value unless the new spec rejects it
        end
        reg[name] = (w, v)
        v
    end
    s = get(task_local_storage(), _BIND_SINK_KEY, nothing)
    s === nothing || push!(s, (name = name, kind = w.kind, params = _wire_params(w), value = val))
    return wrap_value(w, val)        # user gets a Choice for labeled option widgets; bare value otherwise
end

# Host sets a control's value (browser change). Updates the registry so a later
# re-run of the bind cell preserves it; coerces against the known widget. Locked — a browser change
# can land while a parallel eval batch is mutating the same registry.
function _do_set_bind(reg::Dict{Symbol,Tuple{Widget,Any}}, reglock::ReentrantLock, name::Symbol, value)
    lock(reglock) do
        prev = get(reg, name, nothing)
        if prev === nothing
            reg[name] = (Widget("?", Dict{String,Any}(), value), value)
            return value
        end
        w = prev[1]
        # A VALUELESS set on a button is a "click": increment its count server-side. A button's
        # value IS its click count, so this lets a caller (an agent / a script) press the button
        # without knowing — or racing — the current count. The browser always sends an explicit
        # value, so its path is unchanged.
        cv = value === nothing && w.kind == "button" ?
             (prev[2] isa Integer ? prev[2] : 0) + 1 :
             coerce_bind(w, value)
        reg[name] = (w, cv)
        return cv
    end
end

# The value that a cell's `set_bind` sends to the host. On a keyed option control that this worker
# holds, an option value goes as its key, because the hub cannot read a type that the notebook defines.
function _cell_bind_value(reg::Dict{Symbol,Tuple{Widget,Any}}, reglock::ReentrantLock, name, value)
    w = lock(reglock) do
        e = get(reg, Symbol(name), nothing)
        e === nothing ? nothing : e[1]
    end
    return w !== nothing && w.kind in _OPTION_KINDS && haskey(w.params, "values") ? coerce_bind(w, value) : value
end

# ── Drawing a control somewhere other than the notebook ───────────────────────

"""
    hidden(w::Widget) -> Widget

Mark a control as drawn ELSEWHERE, so Slate renders no chrome for it — no row in its `@bind`
cell, no entry in a surfaced control strip. The control is otherwise completely normal: it holds
a value, coerces it, fires `@onchange`, feeds `bind_observable`, and appears in a static export's
parameters. Only the notebook's own widget is suppressed.

This exists for a control rendered natively inside a figure — a Bonito widget in a WGLMakie
scene, say — where a second copy in the notebook would be a confusing duplicate that can drift
from the one the reader is actually dragging.

It wraps the widget rather than being a keyword on each constructor, so it works for every widget
kind, including third-party ones registered by an extension:

```julia
@bind decay hidden(Slider(0.0:0.05:1.5))
```

Marking it at BIND time is deliberate: the widget's params travel to the browser when the `@bind`
cell runs, so a later call could not retract chrome that has already been drawn.
"""
hidden(w::Widget) = Widget(w.kind, merge(w.params, Dict{String,Any}("display" => "none")), w.default)

"Is this control drawn outside the notebook (see [`hidden`](@ref))?"
is_hidden_bind(params) = String(get(params, "display", "")) == "none"

# ── Bind VALUE listeners, and a control as a live Observable ──────────────────
#
# Distinct from the `@onclick`/`@onchange` handler slot in two ways that both matter. A handler is
# ONE per control, fired on its own task and cancelled by the next change — right for a user body
# that might run a simulation. A listener is one of MANY, fired INLINE by `__slate_set_bind` in the
# same turn the global is assigned — right for propagating a value, which is a pointer write that
# must not be dropped by a fast drag and must not disagree with the global a sibling cell reads.

"""
    _do_on_bind(listeners, name, f) -> unregister

Register `f` to run with the control's new value on every change. Returns a thunk that removes it.
"""
function _do_on_bind(listeners::Dict{Symbol,Vector{Any}}, name::Symbol, f)
    push!(get!(Vector{Any}, listeners, name), f)
    # `!==` has no curried form, so compare in a closure rather than `filter!(!==(f), v)`.
    return () -> (v = get(listeners, name, nothing);
                  v === nothing || filter!(g -> g !== f, v); nothing)
end

# Observables — imported here, conditionally, because this file has two homes.
#
# widgets.jl is included into `ReportEngine` (the in-process kernel) and into the worker's
# `SlateWorker`, and an `import` written in one of them does nothing for the other. Only the engine
# had it, so `bind_observable` worked standalone and threw `UndefVarError` on the gate worker, which
# is where notebooks actually run (issue #34).
#
# It cannot be an unconditional import either. The worker's LOAD_PATH is the KaimonGate env, the
# NOTEBOOK's own project, and the slate infra env — Slate's own environment is not on it. A plain
# `import Observables` there fails to resolve and takes worker STARTUP down with it, for every
# notebook rather than only the ones using this.
#
# Nor can it be loaded on demand. Loading a package mid-cell puts its methods in a newer world than
# the cell that triggered the load, so that cell cannot use the Observable it just asked for —
# `invokelatest` fixes the construction here and the caller's own `obs[]` fails instead.
#
# So: resolve it once, at include time, and let it be absent. The notebook's manifest is what
# decides, which costs nothing to a notebook that doesn't have it and is always satisfied for the
# readers this feature is FOR — it exists to drive a Makie figure, and Makie brings Observables.
#
# By UUID rather than `import`, because `import` only sees a project's DIRECT dependencies. A
# notebook that has Makie has Observables in its manifest without naming it, and that notebook
# should work; `Base.require` resolves it, `import` would tell them to add a package they already
# have. The cell that later builds the Observable is unaffected either way, since this runs at
# worker boot rather than mid-cell.
const _OBSERVABLES = Ref{Any}(nothing)   # the module — or the error that explains its absence
try
    _OBSERVABLES[] = Base.require(
        Base.PkgId(Base.UUID("510215fc-4207-5dde-b226-833fc4488ee2"), "Observables"))
catch e
    _OBSERVABLES[] = e                   # absent is fine; `bind_observable` is what reports it
end
_observables() =
    _OBSERVABLES[] isa Module ? _OBSERVABLES[]::Module :
    error("bind_observable needs the Observables package, which this notebook's environment " *
          "cannot resolve. Add it to the notebook (the Packages panel, or `Pkg.add(\"Observables\")`) " *
          "and run the cell again.\n  (resolving it reported: " *
          sprint(showerror, _OBSERVABLES[]) * ")")

"""
    _do_bind_observable(reg, reglock, listeners, cleanup, name) -> Observable

A control's value as an `Observable`, for a cell that wants to CONSUME the control reactively
rather than be recomputed by it — a Makie figure that should update in place instead of being
rebuilt on every drag.

The Observable is deliberately **cell-local**: a fresh one per run, seeded from the registry and
fed by a listener that `slate_on_cleanup` drops when the cell re-runs. That is what makes the
usual `lift`/`map` on top of it safe. A notebook-lifetime Observable would keep every derived
value its readers ever attached — and a session-bound figure cell re-runs on every browser
connect, so those accumulate without bound, holding a whole Figure and its GPU buffers each time.
Handing back something that dies with the cell makes that leak unwritable rather than documented.
"""
function _do_bind_observable(reg::Dict{Symbol,Tuple{Widget,Any}}, reglock::ReentrantLock,
                             listeners::Dict{Symbol,Vector{Any}}, cleanup, name::Symbol)
    haskey(reg, name) ||
        error("bind_observable(:$name): no such control — declare it first with `@bind $name …`")
    w, cv = lock(reglock) do; reg[name]; end
    o = _observables().Observable{Any}(wrap_value(w, cv))
    unregister = _do_on_bind(listeners, name, v -> (o[] = v; nothing))
    cleanup(unregister)
    return o
end

# ── `@replay`: marking an expression as answerable without a kernel ───────────
# Live, moving a `@bind` re-runs the reader cell in Julia. A static export has no kernel, so the control
# renders but nothing reacts. `@replay` closes that gap WITHOUT asking the author to write JavaScript.
#
# What the macro fundamentally IS: a declaration that this expression, over this control's domain, is
# eligible to be answered client-side. Precomputing every value is the strategy available TODAY — the
# only one that needs no new compiler and has a boundary that can be stated in a sentence (finite domain,
# numeric result). It is not the only strategy the marker admits. A centred moving average over a slider
# is exactly the shape a Julia→JS transpiler, or a compiled WASM kernel, could evaluate directly in the
# browser — turning a shipped table into a shipped function, and lifting the finite-domain restriction
# entirely.
#
# That is why the marker is worth more than its current implementation. Trying to make ALL Julia run in a
# browser is an unbounded problem; marking the small, well-behaved regions where it WOULD be tractable is
# not. Everything downstream — the sweep, the packing, the routing, the export's resolution controls —
# hangs off the mark, not off precomputation, so a future backend can be swapped in behind it without
# touching a notebook that already uses it.
#
# Today, then: evaluate the marked expression once per value the control can take, pack the results, and
# return the slice for the CURRENT value — so live behaviour is exactly plain Julia.
#
# The domain comes from the CONTROL, never from the author. Restating it is the one thing guaranteed to
# rot: change `Slider(1:2:15)` to `Slider(1:1:15)` and a hand-written domain silently disagrees.
#
# A value outside the domain is a WARNING, not an error. This runs during live editing — precisely when
# a slider's range is being changed — and breaking the cell there would be hostile; the live result is
# still correct, only the shipped coverage is stale.
#
# `val` is the expression's value, computed in the cell where the mark stands; the live run never
# calls `f`. Each run of a cell makes a new closure type for each `@replay`, so calling it would
# compile its body again on every run (about 5 ms per mark). For the same reason `f` and `val` are
# `@nospecialize`: a specialized method would compile this whole function again on each run.
function _do_replay(reg::Dict{Symbol,Tuple{Widget,Any}}, reglock::ReentrantLock,
                    sweeps::Dict{String,Any}, name::Symbol, @nospecialize(f), @nospecialize(val))
    entry = lock(reglock) do; get(reg, name, nothing); end
    entry === nothing && error("@replay: `" * String(name) * "` is not a @bind control in this notebook " *
                               "(declare it with `@bind " * String(name) * " Slider(…)` first)")
    w, cur = entry
    dom = bind_domain(w)
    # Checked HERE, cheaply, even though nothing is swept yet: an author who used an unbounded control
    # should learn while writing the cell, not from an export that quietly shipped an inert knob.
    dom === nothing && error("@replay: `" * String(name) * "` is a `" * String(w.kind) * "` control, " *
                             "whose domain is not finite (or is combinatorially too large — a range " *
                             "slider past ~200 stops, a multi-select past ~14 options). Bound it, " *
                             "coarsen its step, or use a Slider, Select, Radio, Checkbox, Toggle, " *
                             "RangeSlider, TableSelect, MultiSelect or a bounded NumberField.")
    # LIVE THIS IS A PASS-THROUGH. Only the current value is computed, so the cell costs exactly what the
    # bare expression costs — a hundred-position control does not re-sweep every time the author edits
    # something. What it leaves behind is METADATA: the closure and the control, registered under an id
    # the export can find. The sweep belongs to the export, which is where the artifact is decided, where
    # the time can be shown, and where an author can trade resolution against size.
    #
    cell = get(task_local_storage(), :slate_cell, "")
    # Keyed by cell + control so a re-run REPLACES its own entry rather than accumulating — but a cell
    # may hold SEVERAL marks on ONE control, which is how a stacked chart or a dual-axis figure gets
    # both of its series replayed. Those must not collide: the first keeps the bare key (so an id
    # already written into an exported page still resolves), and each later one is suffixed by its
    # order of appearance. `:slate_replay_seq` restarts with every eval, so the numbering a chart spec
    # embeds during this run is the numbering the export's sweeps are registered under.
    base = string(cell, ":", name)
    seq = get(task_local_storage(), :slate_replay_seq, nothing)
    id = if seq isa AbstractDict
        n = get(seq, base, 0)
        seq[base] = n + 1
        n == 0 ? base : string(base, "#", n)
    else
        base
    end
    dom_any = Any[d for d in dom]
    # The domain holds WIRE values, because that is what has to ship and what the page can compare a
    # control's state against. The author's expression is written against the value a CELL sees — a
    # `Choice` for a labeled Select, a row NamedTuple for a TableSelect, `(lo, hi)` for a RangeSlider —
    # so the sweep wraps on the way in, through the same `wrap_value` the live bind uses. Without this
    # `@replay(sel, f(sel.product))` would sweep integers and fail on the first field access.
    wrap = v -> wrap_value(w, v)
    # Under `reglock`, because INDEPENDENT CELLS EVALUATE IN PARALLEL and every marked figure writes
    # here. An unguarded `setindex!` from several tasks can catch the Dict mid-rehash and leave a slot
    # holding an undefined reference — after which the whole registry throws `UndefRefError` on the
    # next iteration. The export catches that and ships a page with NO sweeps at all: every control
    # renders disabled, nothing is logged, and the notebook looks like it simply has no `@replay`.
    lock(reglock) do
        sweeps[id] = (; name = String(name), f = f, wrap = wrap, domain = dom_any,
                        cell = String(cell), kind = String(w.kind))
    end
    i = findfirst(isequal(cur), dom)
    if i === nothing
        # The control sits outside what its widget now reports (its range was edited between runs). The
        # live value is still exactly right — warn about EXPORT COVERAGE, and never break the cell, since
        # this happens precisely while someone is adjusting a slider's range.
        @warn "@replay: `$(name)` is currently $(cur), which is not in its control's domain — the live " *
              "value is correct, but an export would have no data for this position" domain = dom
    end
    pos = i === nothing ? 0 : i
    # A TABLE is replayable too, and it is not an array of numbers — so it carries its mark in its own
    # spec rather than in a `ReplayArray`, which could neither hold it nor be handed on to the things
    # that consume a `SlateTable`. What actually ships for it is decided in `_table_replay_pack`.
    val isa SlateTable && return _mark_table_replay!(val, id, String(name), pos)
    nameof(typeof(val)) === :SlatePagedTable && error(
        "@replay: `" * String(name) * "` drives a server-paged table (`slate_table(…; paged=true)`), " *
        "whose rows are fetched from the kernel one page at a time — there is nothing to ship. Build " *
        "an eager table over the rows this control selects instead.")
    return ReplayArray(collect(val), id, String(name), pos, dom_any)
end

# Register a sweep whose closure the EXPORT synthesized rather than an author writing it — the cells
# between a control and a table, composed into one `let` (see `_chain_sweep_source`). `@replay` marks one
# expression that reads a control; a table is usually further away than that, and the graph already knows
# what sits in between.
#
# Everything after this point is shared with `@replay`, deliberately: the domain comes from the CONTROL
# (never restated), the wrap from its kind, and the entry lands in the same dict — so the plan, the cost
# dialog, striding and the sweep itself treat a composed closure exactly like a written one.
function _register_chain_replay(reg::Dict{Symbol,Tuple{Widget,Any}}, reglock::ReentrantLock,
                                sweeps::Dict{String,Any}, id::AbstractString, name::Symbol, f,
                                cell::AbstractString; target::AbstractString = "")
    entry = lock(reglock) do; get(reg, name, nothing); end
    entry === nothing && error("replay: `" * String(name) * "` is not a @bind control in this notebook")
    w, _ = entry
    dom = bind_domain(w)
    dom === nothing && error("replay: `" * String(name) * "` is a `" * String(w.kind) *
                             "` control, whose domain is not finite")
    lock(reglock) do
        sweeps[String(id)] = (; name = String(name), f = f, wrap = v -> wrap_value(w, v),
                                domain = Any[d for d in dom], cell = String(cell), kind = String(w.kind),
                                target = String(target),
                                # Tagged, so the next pass can retire it — see `_register_chain_replays!`.
                                chain = true)
    end
    return String(id)
end

# Register a whole pass of composed sweeps and RETIRE the ones it did not ask for. The graph is re-derived
# on every export, so a table that was deleted, given a mark of its own, or had its chain broken by an
# edit must stop being swept — otherwise the notebook keeps paying for a route the page cannot resolve,
# and it would keep paying for the rest of the session because this dict outlives every run.
#
# Only entries this mechanism created are ever removed. An author's `@replay` is theirs.
function _register_chain_replays!(reg::Dict{Symbol,Tuple{Widget,Any}}, reglock::ReentrantLock,
                                  sweeps::Dict{String,Any}, entries)
    out = Dict{String,Any}()
    keep = Set{String}()
    for e in entries
        id = String(e.id)
        out[id] = try
            _register_chain_replay(reg, reglock, sweeps, id, e.name, e.f, e.cell;
                                   target = hasproperty(e, :target) ? String(e.target) : "")
            push!(keep, id)
            "ok"
        catch err
            string("failed: ", sprint(showerror, err))
        end
    end
    lock(reglock) do
        for (k, s) in collect(sweeps)
            (get(s, :chain, false) === true && !(k in keep)) && delete!(sweeps, k)
        end
    end
    return out
end

# ── A replayed TABLE ─────────────────────────────────────────────────────────────────────────────────
# A figure's replay ships numbers and the page redraws them. A table cannot work that way: its value is
# ROWS, and shipping a whole copy of the table per position of the control is what made this look
# impossible.
#
# What ships instead is the UNION of the rows across every position — written into the page once, as an
# ordinary export table — plus, per position, the ORDER: which of those rows that position shows and in
# what order, as 1-based indices into the union with `0` for "no row". Fixed shape (one entry per union
# row), `Int16` (`_MAX_TABLE_ROWS` caps a table far below 32 767), so it packs, narrows and compresses
# through the same path as any other sweep.
#
# An ORDER rather than a present/absent mask, which is the cheaper thing and was the first design. Two
# cases a per-row flag cannot express, and both are ordinary: a control that REORDERS its table (a sort
# key) is no stranger than one that filters it, and a table may hold DUPLICATE rows, which a flag can
# only say "present" about and cannot count. Two bytes per row per position instead of one buys both,
# and against the union rows themselves — which are where a replayed table's size actually goes — the
# difference does not register.
#
# The union is bounded. A control whose positions select disjoint row sets multiplies the rows the page
# carries, and past some point shipping the notebook is the wrong artifact; that is refused with the
# number, not silently truncated into a table that looks complete.
const _REPLAY_TABLE_MAX_ROWS = 20_000

function _mark_table_replay!(t::SlateTable, id::AbstractString, control::AbstractString, index::Int)
    t.opts["__replay"] = Dict{String,Any}("id" => String(id), "control" => String(control),
                                          "index" => index - 1)   # 0-based, like a series' mark
    return t
end

# Column identity for the union below is the NAME and nothing else. Not the column spec: its `:bar`/
# `:heat` domain is fitted to the rows of the position it came from, so the same column at two
# positions is two different specs — keying on that would make every position's columns distinct and
# the union the product of them.
_replay_col_name(c) = c isa AbstractDict ? string(get(c, "name", "")) :
                      c isa ColumnDef ? c.name : string(c)

# The rows a control's positions select, unioned. Row identity is the whole row VECTOR, paired with
# which occurrence of it this is, so a table holding duplicate rows keeps them distinct.
function _replay_row_union(slices::AbstractVector)
    base = Vector{Any}[]
    at = Dict{Tuple{Vector{Any},Int},Int}()   # (row, which occurrence of it) → its place in `base`
    seen = Dict{Vector{Any},Int}()            # occurrences of each row SO FAR in the current position
    idxs = Vector{Vector{Int}}(undef, length(slices))
    for (si, t) in enumerate(slices)
        empty!(seen)
        idx = Int[]
        for r in t.rows
            n = get(seen, r, 0) + 1
            seen[r] = n
            k = (r, n)
            j = get(at, k, 0)
            if j == 0
                length(base) < _REPLAY_TABLE_MAX_ROWS || error(
                    "replay: the control's values select more than " * string(_REPLAY_TABLE_MAX_ROWS) *
                    " distinct rows between them. A replayed table carries the union of every " *
                    "position's rows, so this would write that whole union into the page. Filter " *
                    "further, coarsen the control, or page the table instead of replaying it.")
                push!(base, r); j = length(base); at[k] = j
            end
            push!(idx, j)
        end
        idxs[si] = idx
    end
    return base, idxs
end

# The other axis: a control that changes WHICH COLUMNS are shown. The page writes one header, so what
# ships is the union of the column names plus, per position, which of them that position shows — the
# same shape as the row order, and the client hides the rest.
#
# Only one axis at a time. Doing both would need a row identity that survives a row losing a field,
# and there is no honest one: the same record with a column hidden is a different vector, so every
# position's rows would land in the union separately and the page would carry the product of the two
# axes instead of their union. Refused with the reason rather than packed into something misleading.
## The union's column ORDER, merged from the positions rather than taken in the order columns are first
# seen. Appending on first sight puts a group that only appears at a later position at the END, and then
# every position that interleaves it with the always-present columns reads as a permutation — which is
# the shape a control selecting column GROUPS produces on its very first move.
#
# So: `b` follows `a` in the union whenever it follows it in ANY position, and the union is the topological
# order of that. Positions that genuinely disagree about two columns leave a cycle, which is the real
# permutation this cannot express and is reported as one.
function _merge_col_order(colnames::AbstractVector)
    allc = String[]
    preds = Dict{String,Set{String}}()
    for ns in colnames, (i, n) in enumerate(ns)
        n in allc || push!(allc, n)
        s = get!(preds, n, Set{String}())
        for j in 1:(i-1)
            push!(s, ns[j])
        end
    end
    out = String[]; placed = Set{String}()
    while length(out) < length(allc)
        nxt = nothing
        for n in allc                                   # first-seen order breaks ties deterministically
            (n in placed) && continue
            all(p -> p in placed, preds[n]) || continue
            nxt = n; break
        end
        nxt === nothing && error("replay: the control's positions disagree about the ORDER of the " *
            "table's columns, so there is no single header that shows each position as a subset of " *
            "it. A replayed table writes one header and hides what a position does not show, which " *
            "cannot reorder what remains.")
        push!(out, nxt); push!(placed, nxt)
    end
    return out
end

function _replay_col_union(slices::AbstractVector, colnames::AbstractVector)
    npos = length(slices)
    unames = _merge_col_order(colnames)
    where = Dict(n => j for (j, n) in enumerate(unames))
    # Each column's SPEC comes from the first position that shows it — the author's `format=`/`align=`/
    # `viz=` overlay for that column, which every position that has it agrees on.
    ucols = Any[nothing for _ in unames]
    for (si, ns) in enumerate(colnames), (ci, n) in enumerate(ns)
        j = where[n]
        ucols[j] === nothing && (ucols[j] = slices[si].columns[ci])
    end
    nc = length(ucols)

    nr = length(first(slices).rows)
    all(length(t.rows) == nr for t in slices) || error("replay: the control changes both which " *
        "COLUMNS the table shows and how many ROWS it has. A replayed table can follow one axis or " *
        "the other, because a row with a column hidden is not the same row to match against — so " *
        "the two together would write the product of the positions into the page instead of their " *
        "union. Drive the columns from one control and the rows from another, or select the columns " *
        "in the browser instead of in Julia.")
    nr <= _REPLAY_TABLE_MAX_ROWS || error("replay: the table has more than " *
        string(_REPLAY_TABLE_MAX_ROWS) * " rows, which is the whole body this would write into the page.")

    # Every position must now be a SUBSEQUENCE of the merged union — which is what the merge produced,
    # so this holds by construction and a failure means the two disagree. Kept as a check rather than
    # trusted, because what it protects against is a page whose cells sit under the wrong headers, and
    # that is silent: the table renders, the numbers are real, and they are in the wrong columns.
    for (si, ns) in enumerate(colnames)
        issorted(where[n] for n in ns) || error("replay: at one of the control's positions the " *
            "table's columns come back in an order the shipped header cannot show as a subset (" *
            join(ns, ", ") * ").")
    end

    base = [Vector{Any}(nothing, nc) for _ in 1:nr]
    filled = falses(nc)
    for (si, t) in enumerate(slices), (ci, n) in enumerate(colnames[si])
        j = where[n]
        if filled[j]
            for k in 1:nr
                isequal(base[k][j], t.rows[k][ci]) || error("replay: column `" * n * "` holds " *
                    "different values at different positions of the control. A replayed table writes " *
                    "ONE body into the page and hides columns from it, so a column that also CHANGES " *
                    "with the control has nowhere to put its other values.")
            end
        else
            for k in 1:nr
                base[k][j] = t.rows[k][ci]
            end
            filled[j] = true
        end
    end
    idxs = [collect(1:nr) for _ in 1:npos]
    masks = [(have = Set(colnames[si]); BitVector([n in have for n in unames])) for si in 1:npos]
    return base, ucols, idxs, masks
end

# Returns (union rows, union columns, packed matrix). The matrix is ((rows + columns) × positions) so
# one position is a contiguous column — the layout `Slate.replay.slice` already reads. A position's
# slice is its row ORDER over the union rows followed by its column MASK over the union columns; the
# page splits the two at the number of rows it was written with.
function _table_replay_pack(slices::AbstractVector)
    npos = length(slices)
    colnames = [[_replay_col_name(c) for c in t.columns] for t in slices]
    if all(==(first(colnames)), colnames)
        base, idxs = _replay_row_union(slices)
        ucols = first(slices).columns
        masks = [trues(length(ucols)) for _ in 1:npos]
    else
        base, ucols, idxs, masks = _replay_col_union(slices, colnames)
    end
    nr, nc = length(base), length(ucols)
    A = zeros(Int16, nr + nc, npos)
    for si in 1:npos
        for (k, j) in enumerate(idxs[si])
            A[k, si] = Int16(j)
        end
        for j in 1:nc
            A[nr+j, si] = Int16(masks[si][j])
        end
    end
    # Wired, not the `ColumnDef`s themselves: this crosses the gate as part of the sweep result, and
    # it is the same shape `_table_wire` hands the writer for an ordinary table.
    return base, Any[c isa ColumnDef ? _col_wire(c) : c for c in ucols], A
end

# Run the registered sweeps and pack each into an asset. Called at EXPORT time (never during an ordinary
# run), so this is the one place the full cost is paid — and the only place with the standing to report
# it. `only` narrows to specific ids; `stride` ships every n-th position of a control's domain, the
# resolution/size trade an export offers. `progress(id, i, n)` is invoked per value so a UI can show
# which variable is computing and how far along it is.
#
# Returns `id => (asset, domain, slice, bytes, seconds)`: everything the page needs to resolve a route,
# plus the numbers an export summary reports.
# What each mark would cost, for an export deciding whether (and at what resolution) to pay it.
#
# The value count is free — it is the control's domain. The SIZE is not knowable without computing
# something, so this evaluates exactly ONE slice per mark and reports its footprint. That is the same
# single evaluation the cell already performs on every run, so opening an export dialog costs about what
# touching the cell costs; and an estimate built from a real slice beats a guess, which for a decision
# about whether to ship megabytes is the difference between useful and misleading.
#
# Nothing here throws: a mark whose expression fails simply reports no estimate rather than blocking the
# dialog — the export will surface the real error if the author goes ahead.
# `stride` is the export's resolution control: ship every n-th position and let the page offer only
# those. It applies to the controls whose domain is an ordered sweep of ONE NUMBER, where dropping
# intermediate positions costs resolution and nothing else — and where the page can snap a control to
# the nearest position that did ship (`Slate.replay.index`), so the track stays continuous.
#
# Everything else is refused, for two different reasons. A Select, Radio, Checkbox or TableSelect is
# CATEGORICAL: every value is a distinct thing the reader can ask for, so striding would silently
# delete choices rather than coarsen a scale. A RangeSlider or MultiSelect is COMPOSITE: its key is a
# pair or a subset, and there is no "nearest" pair to snap to, so a strided domain would leave real
# positions of the control dead. Those bound their cost through the control itself — a coarser `step`,
# fewer options — which is a decision with a visible consequence rather than an invisible one.
_replay_strideable(kind) = lowercase(String(kind)) in ("slider", "number")

function _replay_plan(sweeps::Dict{String,Any}, lk::ReentrantLock = ReentrantLock())
    out = Dict{String,Any}()
    for (id, s) in lock(() -> copy(sweeps), lk)   # snapshot: a cell may be registering as we read
        n = length(s.domain)
        rec = Dict{String,Any}("control" => s.name, "cell" => s.cell, "values" => n,
                               # Which marks a resolution setting actually affects: only a slider is
                               # coarsened; a categorical control keeps every option.
                               "kind" => s.kind, "strideable" => _replay_strideable(s.kind))
        try
            t0 = time()
            one = s.f(get(s, :wrap, identity)(first(s.domain)))
            rec["seconds_per_value"] = time() - t0
            if one isa SlateTable
                # A table's per-position cost is its ORDER plus its column MASK (two bytes each).
                # Measured from one real position, so it is a floor: the union across positions can only
                # be longer on both axes, and the union rows — carried once, not per position — are the
                # size that dominates. Reporting the union would mean sweeping the whole domain, which
                # is the work this dialog exists to let someone decline.
                rec["bytes_per_value"] = 2 * (length(one.rows) + length(one.columns))
                rec["slice"] = Int[length(one.rows) + length(one.columns)]
                rec["target"] = "table"
            else
                A = replay_stack([one])
                rec["bytes_per_value"] = length(A) * sizeof(eltype(A))
                rec["slice"] = collect(Int, size(A)[1:end-1])
            end
        catch
            # No estimate — the dialog shows the count alone rather than a number it cannot stand behind.
        end
        out[id] = rec
    end
    return out
end

# `strides` is per-mark (id → n), not one global setting: a notebook mixes a 4-option Select with a
# 500-position slider, and the useful decision is almost always about ONE of them. A missing id means
# stride 1.
# A series written as points, `[[x, y], …]`, is a list of equal-length coordinate vectors. Each
# position becomes a points × coordinates matrix, which stacks like any other numeric array, and the
# page reads a two-dimensional slice back as rows: the same list of points.
function _replay_points_matrix(s)
    (s isa AbstractVector && !isempty(s) && all(p -> (p isa AbstractVector || p isa Tuple) && !isempty(p), s)) ||
        return s
    for p in s, x in p
        x isa Real || throw(ArgumentError(
            "a point in a `@replay` series has a $(typeof(x)) coordinate ($(repr(x))), and a sweep can " *
            "only ship numbers. Against a category axis, give the category's index, or give the values " *
            "alone in the axis's order; against a time axis, give milliseconds since 1970."))
    end
    n = length(first(s))
    all(p -> length(p) == n, s) || return s
    return [s[i][j] for i in eachindex(s), j in 1:n]
end

function _run_replay_sweeps(sweeps::Dict{String,Any}, lk::ReentrantLock = ReentrantLock();
                            only = nothing,
                            strides::AbstractDict = Dict{String,Int}(), stride::Int = 1,
                            progress = (id, i, n) -> nothing)
    out = Dict{String,Any}()
    for (id, s) in lock(() -> copy(sweeps), lk)   # snapshot: sweeping is long, and cells keep running
        (only === nothing || id in only) || continue
        # ONE mark's failure costs that mark, not the export. Previously anything thrown in here escaped
        # to the caller, which caught it and shipped a page with NO sweeps at all — every control on
        # every figure disabled because one expression didn't like one position of one control. The
        # export skips an entry that carries no bytes, so recording the reason here is enough to leave
        # exactly the offending control frozen; the warning is what stops that being silent.
        try
        strideable = _replay_strideable(get(s, :kind, ""))
        st = max(1, Int(get(strides, id, stride)))
        dom = (st > 1 && strideable) ? s.domain[1:st:end] : s.domain
        n = length(dom)
        t0 = time()
        wrap = get(s, :wrap, identity)
        slices = Vector{Any}(undef, n)
        for (i, v) in enumerate(dom)
            slices[i] = s.f(wrap(v))
            progress(id, i, n)
        end
        # A PROSE sweep is the one shape that is not numbers: what a markdown cell's `{{ }}` render to,
        # one short string per interpolation per position. Those ride INLINE in the routing table rather
        # than as a binary asset — a few hundred bytes of text next to a fetch, a decode and a narrowing
        # step that all exist to move megabytes of floats. So it returns here instead of packing.
        if String(get(s, :target, "")) == "prose"
            vals = Any[Any[_prose_text(v) for v in (sl isa AbstractVector ? sl : Any[sl])] for sl in slices]
            out[id] = Dict{String,Any}(
                "name" => s.name * "_replay", "control" => s.name, "cell" => s.cell,
                "domain" => dom, "target" => "prose", "values" => vals,
                "bytes" => sum(sum(sizeof, v; init = 0) for v in vals; init = 0),
                "seconds" => time() - t0)
            continue
        end
        # A table sweep packs to the same SHAPE as an array sweep — one contiguous slice per position —
        # so everything downstream of here (the asset, the narrowing, the routing table, the page's
        # `slice()`) is shared. What it adds is `rows`: the union the page writes as its table body.
        A, extra = if !isempty(slices) && first(slices) isa SlateTable
            rows, cols, M = _table_replay_pack(slices)
            (M, Dict{String,Any}("target" => "table", "rows" => rows, "cols" => cols))
        else
            (replay_stack(map(_replay_points_matrix, slices)), Dict{String,Any}())
        end
        # Bytes are handed BACK rather than pushed through `save_asset`. That writes into a task-local
        # sink seeded by a running cell, and an export-time sweep has no cell running — the record would
        # be dropped and the page would resolve nothing. Returning them lets the export register the
        # asset itself, which is also where it decides how to represent it (narrow / compress).
        out[id] = merge(Dict{String,Any}(
            "name" => s.name * "_replay", "control" => s.name, "cell" => s.cell,
            "domain" => dom, "slice" => collect(Int, size(A)[1:end-1]),
            "dtype" => _replay_dtype(eltype(A)),
            "shape" => collect(Int, size(A)), "order" => "col",
            "bytes" => length(A) * sizeof(eltype(A)), "seconds" => time() - t0,
            "b64" => Base64.base64encode(reinterpret(UInt8, vec(A)))), extra)
        catch e
            msg = sprint(showerror, e)
            @warn "@replay: sweeping `$(get(s, :name, id))` failed — the figure holding this mark stays as exported when the control moves" id msg
            out[id] = Dict{String,Any}("control" => String(get(s, :name, "")),
                                       "cell" => String(get(s, :cell, "")), "error" => msg)
        end
    end
    return out
end

# The compact dtype tag the page maps to a TypedArray — the same vocabulary `save_asset` uses.
_replay_dtype(::Type{Float32}) = "f32"
_replay_dtype(::Type{Float64}) = "f64"
_replay_dtype(::Type{Int32})   = "i32"
_replay_dtype(::Type{Int16})   = "i16"
_replay_dtype(::Type{UInt8})   = "u8"
_replay_dtype(::Type)          = "f64"

# `WebPage` (compose a self-contained HTML page from CSS/HTML/JS, rendering to ONE `text/html`
# output that works live and in a static export) is defined in SlateExtensionsBase and imported
# above — so an extension package can build one from its own module. It's injected into the notebook
# namespace by `_populate_notebook_ns!` below.

# Normalize call args to NAMED-TUPLE shape so a handler reads `args.n` (not `args["n"]`): a JSON object
# → NamedTuple (Symbol keys), arrays stay Vectors (recursing into elements so nested objects convert
# too), scalars pass through. Applied at BOTH handler boundaries (the WS `__slate_call` and `slate_call`),
# so a handler written against `args.field` works from JS and from Julia alike. `get(args, :n, default)`
# and `haskey` work as usual; a non-identifier JSON key lands as `var"my-key"` (reach it via
# `getproperty(args, Symbol("my-key"))`). Type-unstable by construction — fine for the fixed arg shapes
# a given call uses (the field names ARE the type); don't route huge dynamic key-sets through it.
_slate_args(x::AbstractDict) = NamedTuple{Tuple(Symbol.(keys(x)))}(Tuple(_slate_args(v) for v in values(x)))
_slate_args(x::AbstractVector) = Any[_slate_args(v) for v in x]
# A raw byte buffer (a `slateCall` binary buffer, delivered as `args.__slate_buffers`) is already a plain
# Base type — pass it through WHOLE. Without this it would hit the `AbstractVector` clause above and explode
# into a boxed `Vector{Any}` of `UInt8`, defeating the point of the binary transport.
_slate_args(x::Vector{UInt8}) = x
_slate_args(x) = x

# Invoke a `slate_on` handler with the (NamedTuple-shaped) call args. A 2-parameter handler
# `(args, progress) -> …` ALSO receives a `progress` closure it calls to stream progress frames back to
# the JS caller (framework-side, correlated to THIS call — the handler never sees a token or channel); a
# 1-parameter handler `args -> …` is called with just the args, so the 1-arg form keeps working. Arity is
# read from the handler's first method (an anonymous handler has exactly one).
_slate_handler_nparams(f) = try; first(methods(f)).nargs - 1; catch; 1; end
_invoke_slate_handler(f, sargs, progress) =
    _slate_handler_nparams(f) >= 2 ? Base.invokelatest(f, sargs, progress) : Base.invokelatest(f, sargs)

# ── Who is calling, and who is here ──────────────────────────────────────────────────────────────
# A notebook open in several browsers is used by several people. The hub knows whose page each socket
# is (on a hosted hub, the account the knowledge base named; otherwise the hub's own user), and passes
# it with each call from that page and to the notebook whenever someone comes or goes. Nothing of it
# comes from the page itself.

const SlatePerson = NamedTuple{(:id, :name),Tuple{String,String}}
_person(p::SlatePerson) = p
_person(::Nothing) = nothing
_person(d::AbstractDict) = (; id = String(get(d, "id", "")), name = String(get(d, "name", "")))

"The channel the hub calls with the people in the notebook whenever someone comes or goes."
const PEOPLE_CHANNEL = "slate:people"

"The channel the hub calls with the people whose access to a hosted hub's project ended, after closing their pages."
const ACCESS_ENDED_CHANNEL = "slate:access_ended"

# Who is in each notebook, as the hub last said: keyed by notebook id in the hub's own process, and
# by "" in a worker, which serves one notebook.
const _SLATE_PEOPLE = Dict{String,Vector{SlatePerson}}()
const _SLATE_PEOPLE_LOCK = ReentrantLock()
_set_people!(notebook::AbstractString, people) =
    lock(() -> (_SLATE_PEOPLE[String(notebook)] = SlatePerson[_person(p) for p in people]), _SLATE_PEOPLE_LOCK)
_people(notebook::AbstractString = "") = lock(() -> copy(get(_SLATE_PEOPLE, String(notebook), SlatePerson[])), _SLATE_PEOPLE_LOCK)

"""
    slate_caller() -> Union{NamedTuple{(:id, :name)}, Nothing}

Who the `slate_on` handler running now was called by: the person whose page made the call, as
`(; id, name)`. On a hosted hub that is the account the knowledge base signed in; on a hub of one's
own, its user (`id = "local"`). `nothing` outside a handler, as in a cell.
"""
slate_caller() = get(task_local_storage(), :slate_caller, nothing)

# A targeted emit travels as its channel and the person's id apart by the record separator, which no
# channel name contains, so a worker sends it on the paths an emit already takes.
const EMIT_TO_SEP = '\x1e'
_person_id(p::AbstractString) = String(p)
_person_id(p) = String(p.id)
_emit_channel(channel, to) = to === nothing ? string(channel) : string(channel, EMIT_TO_SEP, _person_id(to))

# A JS→Julia call on namespace `m`: find the `slate_on` handler a cell registered for `channel` and run it
# with the execution context set, so a handler that streams (`slate_emit`) works as it does in a cell.
# `found` is false only when `m` has no such handler; a handler that throws was found. `progress` carries a
# 2-arg handler's frames back to the caller, and how it does that differs between the hub and a worker.
# `caller` is the person whose page called (`slate_caller`), and `people` who is in the notebook now.
function _call_slate_handler(m::Module, channel, args, progress; notebook::AbstractString = "", caller = nothing,
                             people = nothing)
    people === nothing || _set_people!(notebook, people)
    hs = try; Base.invokelatest(getglobal, m, :__slate_handlers); catch; nothing; end
    hs isa AbstractDict || return (; found = false, ok = false, value = nothing, error = "call handlers unavailable")
    f = get(hs, String(channel), nothing)
    # The hub tells every notebook who is in it, and whose access ended; one that does not listen has still been told.
    f === nothing && String(channel) in (PEOPLE_CHANNEL, ACCESS_ENDED_CHANNEL) && return (; found = true, ok = true, value = nothing, error = "")
    f === nothing && return (; found = false, ok = false, value = nothing,
                             error = "no slate_on handler registered for channel '$channel'")
    try
        ctx = _build_slate_ctx(m, notebook, "", String[])
        v = task_local_storage(:slate_ctx, ctx) do
            task_local_storage(:slate_caller, _person(caller)) do
                _invoke_slate_handler(f, _slate_args(args), progress)   # Dict → NamedTuple: the handler reads `args.field`
            end
        end
        return (; found = true, ok = true, value = v, error = "")
    catch e
        return (; found = true, ok = false, value = nothing, error = first(sprint(showerror, e), 400))
    end
end

# ── The namespace contract ────────────────────────────────────────────────────
# Inject the COMPLETE, identical set of notebook-namespace names into module `m`.
# Context-specific helper *implementations* (echart/tables/refresh) are passed in;
# the SET of names, the widget constructors, and the `@bind` macro are defined here
# once. The per-eval `@bind` sink is task-local (run_capture seeds it); returns the populated module.
# ── A registry two tasks may touch at once ───────────────────────────────────────────────────
# The notebook namespace holds registries that are WRITTEN while a cell evaluates and READ from the
# WebSocket dispatch task at the same time: `slate_on` registers a handler while the browser calls
# one, a sweep registers its status channel while the card polls it. A plain `Dict` is not safe
# under that, and the way it fails is not a nice error — a concurrent write during a rehash leaves a
# slot marked full whose key is undefined, and the next lookup throws `UndefRefError` from inside
# `ht_keyindex2_shorthash!`, nowhere near the code that caused it.
#
# `AbstractDict` so every existing call site (`get`, `setindex!`, `delete!`, `haskey`, `keys`) keeps
# working unchanged, including the ones that only know they were handed "some dict".
mutable struct SyncDict{V} <: AbstractDict{String,V}
    d::Dict{String,V}
    lk::ReentrantLock
end
SyncDict{V}() where {V} = SyncDict{V}(Dict{String,V}(), ReentrantLock())

Base.getindex(s::SyncDict, k) = lock(s.lk) do; s.d[String(k)]; end
Base.setindex!(s::SyncDict, v, k) = (lock(s.lk) do; s.d[String(k)] = v; end; s)
Base.get(s::SyncDict, k, d) = lock(s.lk) do; get(s.d, String(k), d); end
Base.get!(f::Function, s::SyncDict, k) = lock(s.lk) do; get!(f, s.d, String(k)); end
Base.get!(s::SyncDict, k, d) = lock(s.lk) do; get!(s.d, String(k), d); end
Base.pop!(s::SyncDict, k, d) = lock(s.lk) do; pop!(s.d, String(k), d); end
Base.delete!(s::SyncDict, k) = (lock(s.lk) do; delete!(s.d, String(k)); end; s)
Base.haskey(s::SyncDict, k) = lock(s.lk) do; haskey(s.d, String(k)); end
Base.length(s::SyncDict) = lock(s.lk) do; length(s.d); end
Base.isempty(s::SyncDict) = lock(s.lk) do; isempty(s.d); end
Base.empty!(s::SyncDict) = (lock(s.lk) do; empty!(s.d); end; s)
# Iteration and `keys` hand back a SNAPSHOT. A lock cannot be held across a caller's loop body, and
# a loop over live storage is the race this type exists to remove.
Base.keys(s::SyncDict) = lock(s.lk) do; collect(keys(s.d)); end
Base.values(s::SyncDict) = lock(s.lk) do; collect(values(s.d)); end
Base.iterate(s::SyncDict, st...) = iterate(lock(s.lk) do; collect(s.d); end, st...)

"""
    _kb_follow(ask, query, version, cleanup)

Follow the knowledge base's listing `query` (see `slate_kb_follow`) for the cell running now: once it
is no longer `version`, the hub marks the cell stale. Ends when the cell runs again or goes (`cleanup`).
"""
function _kb_follow(ask, query::String, version::String, cleanup)
    cell = String(get(task_local_storage(), :slate_cell, ""))
    isempty(cell) && error("slate_kb_follow follows what the cell calling it read")
    live = Threads.Atomic{Bool}(true)
    errormonitor(@async while live[]
        r = try
            ask(:kb_wait, (; query, since = version))
        catch
            live[] && sleep(15)                     # the knowledge base or the hub away: ask again later
            continue
        end
        live[] || break
        r.version == version && continue
        ask(:kb_changed, (; cell))
        break
    end)
    cleanup(() -> (live[] = false))
    return nothing
end

function _populate_notebook_ns!(m::Module; echart, EChart, slate_table, SlateTable,
                                slate_query, slate_refresh, slate_progress = (frac; msg = "", id = "", done = false) -> nothing,
                                slate_emit = (channel, data) -> nothing,
                                slate_cellout = (cid, out, err) -> nothing,
                                set_bind = (name, value) -> nothing,
                                assetbase = () -> "",
                                notebookdir = () -> "",
                                people = () -> _people(""),
                                kb_ask = (op, args) -> error("This notebook has no hub to reach a knowledge base through"))
    Core.eval(m, :(const echart = $echart))
    Core.eval(m, :(const EChart = $EChart))
    Core.eval(m, :(const WebPage = $WebPage))     # compose a self-contained HTML page (CSS/HTML/JS)
    Core.eval(m, :(const series = $series))       # ECharts DSL series builder (echarts_dsl.jl)
    Core.eval(m, :(const slate_theme = $slate_theme))             # shared ECharts/Makie look → a Makie Theme (slate_look.jl)
    Core.eval(m, :(const use_slate_theme! = $use_slate_theme!))   # apply it globally (needs Makie loaded)
    Core.eval(m, :(const slide_figure = $slide_figure))           # a Makie figure that builds on a slide (slide_figure.jl)
    Core.eval(m, :(const callout! = $callout!))
    Core.eval(m, :(const trace! = $trace!))
    Core.eval(m, :(const slate_color = $slate_color))
    Core.eval(m, :(const animate = $animate))     # animate(frames;…) → Animation (animation.jl)
    Core.eval(m, :(const slate_table = $slate_table))
    Core.eval(m, :(const SlateTable = $SlateTable))
    Core.eval(m, :(const slate_matrix = $slate_matrix))   # explicit override — bare Matrix returns auto-render (capture.jl)
    Core.eval(m, :(const slate_render_fence = $_slate_render_fence))   # ```lang fence → the claiming extension's value
    Core.eval(m, :(const slate_query = $slate_query))
    Core.eval(m, :(const slate_refresh = $slate_refresh))
    # slate_progress(frac; msg) → live cell progress; a cell asked to stop ends at its next report.
    progress = (frac; kw...) -> (slate_checkpoint(); slate_progress(frac; kw...))
    Core.eval(m, :(const slate_progress = $progress))
    Core.eval(m, :(const slate_checkpoint = $slate_checkpoint))   # a stop point for a long loop
    # slate_emit(channel, data; to) → live push to a cell's custom JS; with `to` (a person, or their id),
    # to that person's pages only.
    emit = function (channel, data; to = nothing)
        to !== nothing && nameof(typeof(data)) === :SlateBinary &&
            throw(ArgumentError("slate_emit: a binary value cannot yet be sent to one person"))
        return slate_emit(_emit_channel(channel, to), data)
    end
    Core.eval(m, :(const slate_emit = $emit))
    Core.eval(m, :(const slate_caller = $slate_caller))       # who called the slate_on handler running now
    Core.eval(m, :(const slate_people = $people))             # who is in the notebook now: [(; id, name)]
    # INTERNAL (underscored — not part of the authoring surface): capture.jl's output-streaming
    # watchdog pushes a cooked frame of what the running cell has printed so far through here.
    Core.eval(m, :(const __slate_cellout = $slate_cellout))
    # code→Slate cell-effects channel: a cell (or a package it calls) DECLARES an effect, attributed to the
    # executing statement, harvested into the wire (`CellOutput.effects`). `slate_effect` is transport-free
    # (task-local push, same impl everywhere — unlike slate_emit). Ergonomic sugar `slate_everywhere(names…)`
    # marks the current statement's registration as an `:everywhere` effect — the notebook/region analogue
    # of `Distributed.@everywhere` (Slate re-establishes it on every worker). Call it from INSIDE the
    # registering statement so the attribution lands there (a package's registrar self-declaring is the
    # zero-overhead path). No `@everywhere` MACRO is injected — it would clash with `Distributed.@everywhere`.
    Core.eval(m, :(const slate_effect = $_slate_effect))      # slate_effect(kind; names=…, data...) → declare a cell effect
    # `pick_on!(:name, fig, ax)` — aim a pick control at an axis. A `:pick` effect on top of the
    # same channel, so the calibration travels with the figure cell that produced it.
    Core.eval(m, :(const pick_on! = $pick_on!))
    Core.eval(m, :(const axis_calibration = $axis_calibration))
    Core.eval(m, :(const save_asset = $_save_asset))          # save_asset(name, data) → AssetRef (write-side dual of @asset)
    Core.eval(m, :(const download_button = $_download_button))  # download_button(name, data) → a button that saves it to the reader's disk
    Core.eval(m, :(slate_everywhere(names::Symbol...) = slate_effect(:everywhere; names = collect(names))))
    # JS→Julia CALLS — the request/response counterpart to `slate_emit`'s push. A cell registers
    # `slate_on("channel", args -> result)`; browser JS calls `await window.slateCall("channel", args)`.
    # The `__slate_call` worker tool (dispatched off the page WebSocket on the interactive thread) looks
    # the handler up in this per-namespace registry and invokes it. Fresh dict per namespace, so a
    # rebuild drops stale closures; a cell re-run just replaces its channel's handler.
    slate_handlers = SyncDict{Any}()      # hoisted: `slate_tool` registers its Invoke channel here
    Core.eval(m, :(const __slate_handlers = $slate_handlers))
    # Accepts BOTH argument orders. The documented spelling is a do-block —
    #
    #     slate_on("stats") do args … end
    #
    # — which passes the function FIRST, so a strictly `(channel, f)` version registers the pair
    # reversed: `__slate_handlers[string(f)] = channel`. The channel is then permanently
    # unreachable and neither side reports anything; the browser simply says "no slate_on handler
    # registered" for a channel the notebook is certain it registered.
    Core.eval(m, :(const slate_on = (a, b) -> begin
        channel, f = a isa Function ? (b, a) : (a, b)
        __slate_handlers[string(channel)] = f
        nothing
    end))
    # Drop a JS→Julia handler — the symmetric counterpart to `slate_on`. A package that wires a
    # TRANSIENT per-cell handler (e.g. a Bonito session's inbox feed, keyed by its session id) removes
    # it here on teardown so a re-run/close doesn't leak dead closures. A no-op for an absent channel.
    Core.eval(m, :(const slate_off = (channel) -> (delete!(__slate_handlers, string(channel)); nothing)))
    # Per-cell CLEANUP callbacks (cell id => [fns]). A cell — or a package it calls — registers
    # `slate_on_cleanup(f)` to release a LIVE per-cell resource (a Bonito `Session`, a subscription, a
    # spawned task) it set up during eval. Slate runs + clears a cell's callbacks BEFORE it re-evaluates
    # (run_capture), when it is DELETED (the server broadcasts removed ids), and before a namespace
    # rebuild — so re-running or dropping a cell doesn't leak what the last run allocated. Keyed by the
    # executing cell (task-local `:slate_cell`, seeded by run_capture); a rebuild drops the whole dict.
    Core.eval(m, :(const __slate_cleanups = $(SyncDict{Vector{Any}}())))
    # Each cell's top-level statements, as SOURCE, keyed by the filename it was evaluated under
    # (`cell:<id>`) — which is also what a method defined there records in `Method.file`. That pair
    # is what lets a sweep find the text of a helper the notebook defined: the function value knows
    # which cell it came from, and this knows what that cell said. Written by `_eval_cell_source`;
    # a namespace rebuild drops it with everything else.
    Core.eval(m, :(const __slate_cell_stmts = $(SyncDict{Vector{String}}())))
    Core.eval(m, :(const slate_on_cleanup = (f) -> (push!(get!($(Vector{Any}), __slate_cleanups,
        get(task_local_storage(), :slate_cell, "")), f); nothing)))
    # The knowledge base's data, through the hub, which holds what reaching it takes (kb_data.jl).
    Core.eval(m, :(const slate_kb_get = $(path -> kb_ask(:kb_get, (; path = String(path))))))
    follow = (query, version) -> _kb_follow(kb_ask, String(query), String(version),
                                            f -> Base.invokelatest(getfield(m, :slate_on_cleanup), f))
    Core.eval(m, :(const slate_kb_follow = $follow))
    # Invoke a `slate_on` handler FROM Julia (same as `window.slateCall` does from JS, but in-process —
    # no round-trip). For testing a handler in a cell, or wiring one to a control:
    # `@onclick go slate_call("compute", (n = n_slider,))`. Errors if the channel isn't registered.
    Core.eval(m, :(function slate_call(channel, args = nothing)
        f = get(__slate_handlers, string(channel), nothing)
        f === nothing && error("no slate_on handler registered for channel '" * string(channel) * "'")
        # NamedTuple-shape args (same as the JS call path — `args.field`); a 2-arg handler gets a no-op
        # progress here (in-process test invoke has no browser to stream to).
        return $(_invoke_slate_handler)(f, $(_slate_args)(args), (p) -> nothing)
    end))
    # ── The batch fabric ──────────────────────────────────────────────────────
    # `@sweep` fans a parameter grid out to a scheduler (SLURM today, local processes without one)
    # and renders a live card. Injected rather than `using`-ed so a notebook needs no import to run
    # one, and kept to FOUR names plus the module: an injected binding shadows whatever the author's
    # own packages export, silently, because a definition beats a `using`. Everything a sweep can be
    # asked is a property of its result (`r.state`, `r.results`, `r.eta`); everything it can be told
    # is `Sweep.cancel!(r)` and friends.
    #
    # Absent when the fabric failed to load (a worker with no memo store has nowhere to put a
    # shard). `@sweep` is then simply undefined, which reports itself.
    if isdefined(@__MODULE__, :Sweep)
        _sw = getfield(@__MODULE__, :Sweep)
        Core.eval(m, :(const Sweep = $_sw))
        for nm in (:paramgrid, :SweepTarget, :LocalTarget, :ClusterTarget, :SlurmTarget, :PbsTarget)
            Core.eval(m, :(const $nm = $(getfield(_sw, nm))))
        end
        # A forwarding macro, not `using`: `@sweep` reads its caller's module to collect the body's
        # captures, and forwarding through a `GlobalRef` macrocall keeps that caller `m`. `esc` so
        # the outer macro's hygiene pass leaves the user's own expression alone — the inner macro
        # does its own escaping.
        Core.eval(m, :(macro sweep(args...)
            esc(Expr(:macrocall, $(GlobalRef(_sw, Symbol("@sweep"))), __source__, args...))
        end))
        # `adopt(path)` in a cell stores the file in a dataset store beside the data, under
        # `datadir()` (a region's scratch on a region), and returns the Dataset. A relative path is
        # under `datadir()` too. A sweep body's `adopt` is its shard's own, stored by the unit's runner.
        Core.eval(m, :(adopt(paths...; label::AbstractString = "") = $(_sw).adopt_in(datadir(), paths...; label)))
    end

    Core.eval(m, :(const slate_fingerprint = $slate_fingerprint))   # canonical value hash (fingerprint.jl)
    Core.eval(m, :(const slate_memo_stats = $slate_memo_stats))     # durable memo store: shape
    Core.eval(m, :(const slate_memo_entries = $slate_memo_entries)) # durable memo store: entry listing
    Core.eval(m, :(const Widget = $Widget))
    Core.eval(m, :(const Choice = $Choice))
    Core.eval(m, :(const Selection = $Selection))
    Core.eval(m, :(const indices = $indices))
    for nm in _WIDGET_CTORS
        Core.eval(m, :(const $nm = $(getfield(@__MODULE__, nm))))
    end
    # Per-notebook bind state, closed over by the injected helpers. `reglock` serializes registry
    # mutation across concurrently-evaluated cells (the parallel batch); the per-eval sink is
    # task-local (seeded by run_capture), so it needs no lock.
    reg = Dict{Symbol,Tuple{Widget,Any}}()
    reglock = ReentrantLock()
    # `set_bind(:name, value)` — the notebook driving one of its OWN controls. Takes the same path a
    # browser change takes (coerce → restale readers → sync the widget → persist), so a value set
    # from a cell is indistinguishable from one the reader typed. Without it a control can be left
    # contradicting what the app is showing, with no way to correct it. Inert on a standalone run.
    # Defined after `reg`: a keyed option control sends the key (see `_cell_bind_value`).
    Core.eval(m, :(const set_bind = $((name, value) -> set_bind(name, _cell_bind_value(reg, reglock, name, value)))))
    handlers = Dict{Symbol,Any}()                 # @onclick: button name → handler closure (event model)
    tokens = Dict{Symbol,Base.RefValue{Bool}}()   # button name → running handler's cancel token
    # The Slate execution context a fired @onclick/@onchange handler runs under, so it can STREAM
    # (`slate_emit`/`afm_emit`) just like a cell or a `slate_on` handler — same shape as `_build_slate_ctx`.
    # The fire path (`__slate_set_bind` → `__on_fire!`) runs on a server task with no context; this supplies it.
    # `invokelatest`: `slate_on` was just `Core.eval`'d into `m` above, i.e. bound in a NEWER world than
    # this running method — reading it directly warns under Julia 1.12's global world-age rules.
    bind_ctx = (; region = nothing, notebook = "", side = "", emit = slate_emit,
                  regions = Symbol[], effect = _slate_effect,
                  on = Base.invokelatest(getfield, m, :slate_on))
    # Value LISTENERS — a second, deliberately different dispatch from `handlers` above.
    #
    # `handlers` holds ONE @onclick/@onchange body per control and fires it through `__on_fire!`:
    # spawned on its own task and cooperatively cancelled by the next change. That is right for a
    # user body, which may run a simulation and should be superseded by a fresher drag.
    #
    # It is wrong for propagating a VALUE. Pushing a number into an Observable is a pointer write:
    # it must land in the same turn the global is assigned, so a cell reading the Observable and a
    # cell reading the global never disagree, and it must not be cancellable, or a fast drag can
    # silently drop the update that was meant to be final. Hence a plain list, dispatched INLINE.
    # Many listeners per control, so a control can drive several figures at once and still carry a
    # user's @onchange.
    bind_listeners = Dict{Symbol,Vector{Any}}()
    Core.eval(m, :(const __slate_bind_listeners = $bind_listeners))
    Core.eval(m, :(const __slate_on_bind = $((name::Symbol, f) -> _do_on_bind(bind_listeners, name, f))))
    # A control as a live Observable, for a cell that consumes it reactively instead of being
    # recomputed by it. `slate_on_cleanup` is read LAZILY (it is `Core.eval`'d into `m` above, i.e.
    # bound in a newer world than this method — reading it eagerly trips Julia 1.12's global
    # world-age warning, the same reason `bind_ctx` defers `slate_on`).
    Core.eval(m, :(const bind_observable = $((name::Symbol) -> _do_bind_observable(
        reg, reglock, bind_listeners,
        f -> Base.invokelatest(getfield(m, :slate_on_cleanup), f),
        name))))

    Core.eval(m, :(const __slate_bind_registry = $reg))
    Core.eval(m, :(const __slate_bind = $((name, w) -> _do_bind(reg, reglock, name, w))))
    # Browser value change: coerce + update registry, set the global so readers see it, then
    # DISPATCH to any registered @onclick handler (so a button is an event — the handler fires
    # here, NOT by recomputing a cell that reads the button). Returns the coerced value for the host.
    Core.eval(m, :(const __slate_set_bind = $((name, value) -> begin
        cv = _do_set_bind(reg, reglock, name, value)
        w = lock(reglock) do; reg[name][1]; end
        wv = wrap_value(w, cv)
        Core.eval(m, Expr(:(=), name, wv))                    # user var is a Choice (labeled); host gets bare cv
        # Inline, before the async handler: a listener must observe the same value the global just
        # took, in the same turn. A throwing listener must not strand the rest or the handler, so
        # each is isolated — one bad figure cannot wedge the control.
        for f in get(bind_listeners, name, ())
            try
                Base.invokelatest(f, wv)
            catch e
                @warn "bind listener failed" control = name exception = (e, catch_backtrace())
            end
        end
        h = get(handlers, name, nothing)
        h === nothing || __on_fire!(tokens, name, h, wv, bind_ctx)   # dispatch @onclick/@onchange (streaming-capable)
        cv
    end)))
    # `@bind name W(args…)` → assign the reconciled value, then return `nothing` so a
    # bind cell shows no output (the assignment value isn't displayed).
    Core.eval(m, :(macro bind(name, widget)
        esc(Expr(:block, Expr(:(=), name, Expr(:call, :__slate_bind, QuoteNode(name), widget)), nothing))
    end))
    # `@replay ctl expr` — compute `expr` for every value `ctl` can take, ship the results, return the
    # slice for the current one. The body becomes a one-argument closure whose PARAMETER is the control's
    # own name, so the expression is untouched: `movavg(infl, w)` reads the `w` being swept, shadowing the
    # notebook global for the duration. The domain is read from the control, so there is nothing to keep
    # in sync (see `_do_replay`).
    # Registered sweeps, keyed `<cell>:<control>`. Lives for the notebook's lifetime because the EXPORT
    # reads it long after the cells ran. `run_capture` calls `__slate_replay_forget` before each eval,
    # so a cell's entries are always the marks of its last run.
    replay_sweeps = Dict{String,Any}()
    Core.eval(m, :(const __slate_replay_sweeps = $replay_sweeps))
    Core.eval(m, :(const __slate_replay = $((name, @nospecialize(f), @nospecialize(val)) ->
        _do_replay(reg, reglock, replay_sweeps, name, f, val))))
    # Remove the `@replay` marks of cell `cid`. Without this, a mark that the new source of the cell does
    # not have stays in the registry, and the export sweeps and ships data that no output reads. The
    # composed chain sweeps stay: `_register_chain_replays!` removes them on each pass.
    Core.eval(m, :(const __slate_replay_forget = $(cid -> lock(reglock) do
        filter!(p -> !(last(p).cell == cid && !get(last(p), :chain, false)), replay_sweeps)
    end)))
    # The export's way in for a sweep NO cell declared: a table two hops from its control, whose closure
    # is composed from the graph rather than written by hand (see `_register_chain_replay`). Registering
    # rather than running keeps the one expensive step in one place — the sweep below.
    Core.eval(m, :(const __slate_replay_chain =
        $(entries -> _register_chain_replays!(reg, reglock, replay_sweeps, entries))))
    # The export's entry point: run the registered sweeps and pack them. Deliberately NOT called by any
    # ordinary run — the whole point of the split is that authoring never pays for it.
    Core.eval(m, :(const __slate_run_replays = $((; only = nothing, stride = 1,
                                                    strides = Dict{String,Int}(),
                                                    progress = (id, i, n) -> nothing) ->
        _run_replay_sweeps(replay_sweeps, reglock; only = only, stride = stride, strides = strides,
                           progress = progress))))
    # What an export needs BEFORE committing to a sweep: which controls are replayable, how many values
    # each would compute, and where they live — so a size/time estimate can be shown, and skipped or
    # strided, without running anything.
    Core.eval(m, :(const __slate_replay_plan = $(() -> _replay_plan(replay_sweeps, reglock))))
    # The expression appears twice: as the closure the export sweeps, and in place for the live value.
    # The closure is made but not called live, so its body does not compile on each run.
    Core.eval(m, :(macro replay(ctl, body)
        ctl isa Symbol || error("@replay expects a control name first: `@replay w expr`")
        esc(Expr(:call, :__slate_replay, QuoteNode(ctl), Expr(:->, ctl, body), body))
    end))
    # `@trace begin … end` — rewrite the block to record each assignment into `__slate_trace_sink`
    # while the cell STILL RETURNS ITS REAL LAST VALUE (so the output is normal; the trace shows in
    # the inspector popup). `run_capture` reads the sink into the wire `trace` field. The sink is
    # per-notebook (like `__slate_bind_sink`); `_trace_transform` is spliced as an object (trace.jl).
    trace_sink = Ref{Any}(nothing)
    Core.eval(m, :(const __slate_trace_sink = $trace_sink))
    Core.eval(m, :(macro trace(blk)
        esc($(_trace_transform)(blk))
    end))
    # ── Session tool calls (tools.jl) ────────────────────────────────────────────
    # The gate tools an AGENT can call are callable from a cell too, since they run in this same
    # process. `@tool` is call syntax over `slate_tool`, so an action taken by an agent can be
    # written down as a cell instead of happening off-page.
    # The `ToolCall` TYPE is deliberately not injected: a cell needs to call a tool and see the
    # result, not to name or dispatch on the value's type. The injected `slate_tool` closes over
    # THIS namespace's JS→Julia handler registry, so the rendered panel's Invoke button can re-fire
    # the call without re-running the cell (and everything downstream of it).
    Core.eval(m, :(const slate_tool = $((nm, args = Pair{String,Any}[]; kwargs...) ->
        slate_tool(nm, isempty(args) ? _kw_pairs(kwargs) : args; handlers = slate_handlers))))
    Core.eval(m, :(const slate_tools = $slate_tools))
    Core.eval(m, :(const tool_handle = $tool_handle))
    Core.eval(m, :(macro tool(ex)
        $(_tool_expand)(ex)     # escapes the VALUES only — see `_tool_expand`
    end))
    # `@agent_tool function f(…) … end` — offer `f` to agents as a tool (agent_tools.jl).
    Core.eval(m, :(const __slate_offer_tool = $_offer_agent_tool))
    Core.eval(m, :(macro agent_tool(args...)
        $(_agent_tool_expand)(args...)
    end))
    # ── Reactive async primitives (reactive.jl) ──────────────────────────────────
    Core.eval(m, :(const Reactive = $Reactive))
    Core.eval(m, :(const pause = $pause))
    # `reactive(:name, init)` — a live value bound to THIS notebook's slate_refresh, reached through
    # the notifier registry rather than captured in the value, so a reactive can cross to a region
    # worker like any other binding (see `_REFRESH_REGISTRY`). The id is per-MODULE: an in-process hub
    # runs several notebooks in one process and a write in one must not wake another's cells.
    _nsid = register_refresh_ns!(string(nameof(m), "-", objectid(m)), slate_refresh)
    Core.eval(m, :(const reactive = $((nm, init) -> Reactive(nm, init, _nsid))))
    # `@reactive name = init` — sugar for `name = reactive(:name, init)`. Derives the reactive's NAME
    # from the binding, so the name (which routes the refresh to the cells that read `name`) can never
    # drift from the variable — removing the `reactive(:name, …)` double-spell footgun.
    Core.eval(m, :(macro reactive(ex)
        (ex isa Expr && ex.head === :(=) && ex.args[1] isa Symbol) ||
            error("@reactive expects `name = init` (e.g. `@reactive level = 0`)")
        nm = ex.args[1]
        esc(Expr(:(=), nm, Expr(:call, :reactive, QuoteNode(nm), ex.args[2])))
    end))
    # `@onclick`/`@onchange` REGISTER `body` as the handler for a control (they do NOT read the
    # control, so a change doesn't recompute this cell — see __slate_set_bind for the dispatch).
    # Re-running the cell just re-registers (capturing the latest closure); it never fires.
    Core.eval(m, :(const __on_register = $((nm, f) -> (handlers[nm] = f; nothing))))
    # `cancel(:ctrl)` — stop the running handler for a control (e.g. from a Stop button).
    Core.eval(m, :(const cancel = $((nm::Symbol) -> __on_cancel!(tokens, nm))))
    # …and the exception a cancelled handler unwinds with, so its own `catch` can TELL a cancellation
    # from a genuine failure:
    #
    #     catch e
    #         msg[] = e isa Cancelled ? "Stopped." : "It didn't finish: " * sprint(showerror, e)
    #     end
    #
    # Without it the two are indistinguishable from inside a notebook, and a reader who pressed Stop
    # gets shown an error for having done so.
    Core.eval(m, :(const Cancelled = $_Cancelled))
    # `@onclick btn body` — fire `body` on a click (the click count value is ignored).
    Core.eval(m, :(macro onclick(btn, body)
        esc(Expr(:call, :__on_register, QuoteNode(btn), Expr(:(->), Expr(:tuple, :_), body)))
    end))
    # `@onchange ctrl body` — fire `body` whenever `ctrl` changes; inside the body `ctrl` is the NEW
    # value (a handler parameter, so the cell doesn't read the global → no recompute on change).
    Core.eval(m, :(macro onchange(ctrl, body)
        esc(Expr(:call, :__on_register, QuoteNode(ctrl), Expr(:(->), Expr(:tuple, ctrl), body)))
    end))
    # ── Asset inclusion (`@asset` / `readfile`) ───────────────────────────────────
    # `@asset "portfolio.js"` reads a file (resolved relative to the notebook's PROJECT dir via
    # `assetbase`, else the notebook's own dir, or an absolute path) and returns its contents.
    # Because the path is a source LITERAL, the dependency analyzer records it statically (deps.jl
    # `_collect_asset_paths!`), so editing the file invalidates the cell's memo entry (and, with the
    # watcher, re-runs the cell).
    # `@asset bytes "logo.png"` → `Vector{UInt8}`. `readfile(path)` is the runtime escape hatch for a
    # COMPUTED path — not statically tracked (the documented dynamic caveat).
    Core.eval(m, :(const __slate_assetbase = $assetbase))
    Core.eval(m, :(const __slate_nbdir = $notebookdir))
    # Where a relative read path resolves. Primary: the asset base (the notebook's project dir).
    # Fallback: the directory the `.jl` itself sits in, used only when the primary has no such file.
    # A DETACHED notebook (no enclosing project) takes its asset base from the per-notebook env dir,
    # which is where pasted media lands and what a region worker can also resolve — but a file the
    # author put NEXT TO the notebook is the one they mean, and it is where the same notebook run as
    # a plain script (`standalone!`) would look. The hub resolves cell inputs by the same two-step
    # rule (`resolve_input_path`), so what a cell reads is what gets watched and hashed.
    Core.eval(m, :(function __slate_read_path(p::AbstractString)
        isabspath(p) && return expanduser(String(p))
        base = __slate_assetbase()
        # a remote worker's asset base is `~/.cache/…` (tilde) — `read`/`open` don't expand it
        ap = expanduser(joinpath(isempty(base) ? pwd() : base, String(p)))
        isfile(ap) && return ap
        nb = __slate_nbdir()
        isempty(nb) && return ap
        alt = expanduser(joinpath(nb, String(p)))
        return isfile(alt) ? alt : ap     # neither exists ⇒ report the primary path in the error
    end))
    Core.eval(m, :(function __slate_readfile(p::AbstractString; bytes::Bool = false)
        ap = __slate_read_path(p)
        return bytes ? read(ap) : read(ap, String)
    end))
    Core.eval(m, :(const readfile = __slate_readfile))
    Core.eval(m, :(macro asset(args...)
        bytes = false; path = nothing
        for a in args
            a === :bytes ? (bytes = true) : (path = a)
        end
        path === nothing && error("@asset needs a path, e.g. @asset \"file.js\" (or @asset bytes \"logo.png\")")
        return esc(:(__slate_readfile($(path); bytes = $(bytes))))
    end))
    # ── `include` / `eval` ────────────────────────────────────────────────────────
    # A cell namespace is a `Module(:NB)` built at RUNTIME, and Julia only auto-defines `include`/
    # `eval` for a module written with the `module` keyword — `using Base` brings neither (Main gets
    # them from `Base.MainInclude`). So without these, `include("helpers.jl")` in a cell throws
    # `UndefVarError: include not defined in Main.NB`, and the obvious workaround (`Main.include`)
    # silently evaluates the file into `Main`, where no cell can see what it defined.
    # Path resolution mirrors `@asset`: relative to the notebook's project dir — except while a file
    # is being included, where it's relative to THAT file's directory, so a helper's own nested
    # `include` behaves as it would anywhere else in Julia. The including file comes from OUR OWN
    # stack, kept in task-local storage (task-local because cells can run concurrently, and a stack
    # because includes nest). Base's ambient `SOURCE_PATH` is the wrong signal here: a notebook
    # evaluated from inside some other file's `include` would inherit THAT file's directory.
    # A literal path is statically tracked (deps.jl), so editing the file re-runs the cell, and the
    # file's definitions are recovered as the cell's writes via the expansion pass (macroexpand.jl) —
    # the include joins the reactive graph. Both are skipped when the module already has them
    # (`standalone!(Main)`), where Base's bindings already resolve against the running script and
    # cannot be redefined anyway.
    if !isdefined(m, :include)
        Core.eval(m, :(__slate_include_stack() = get(task_local_storage(), :__slate_includes, String[])))
        Core.eval(m, :(function __slate_include_path(p::AbstractString)
            isabspath(p) && return expanduser(String(p))
            st = __slate_include_stack()
            # Inside an included file, a path is relative to THAT file and nothing else; at cell level
            # it takes the same base (and notebook-dir fallback) as `@asset`.
            isempty(st) || return expanduser(joinpath(dirname(st[end]), String(p)))
            return __slate_read_path(p)
        end))
        Core.eval(m, :(function __slate_include(mapexpr, p::AbstractString)
            ap = __slate_include_path(p)
            task_local_storage(:__slate_includes, push!(copy(__slate_include_stack()), ap)) do
                mapexpr === nothing ? Base.include(@__MODULE__, ap) :
                                      Base.include(mapexpr, @__MODULE__, ap)
            end
        end))
        Core.eval(m, :(include(p::AbstractString) = __slate_include(nothing, p)))
        Core.eval(m, :(include(mapexpr::Function, p::AbstractString) = __slate_include(mapexpr, p)))
    end
    isdefined(m, :eval) || Core.eval(m, :(eval(x) = Core.eval(@__MODULE__, x)))
    # ── Portable data storage (`datadir()` / `@sfile`) ────────────────────────────
    # `datadir()` is the notebook's canonical DATA directory — `<project>/data`, created on demand.
    # A stable place to read AND write data files without hardcoding a machine path, so the notebook
    # stays portable between machines. `@sfile "data.csv"` returns a PATH under it — contrast
    # `@asset`, which reads a file's CONTENTS; `@sfile` is big-file / read-write friendly:
    # `CSV.read(@sfile("data.csv"), DataFrame)` · `CSV.write(@sfile("out.csv"), result)`.
    # (v2: a referenced blob transfers content-addressed over the data channel to remote workers.)
    Core.eval(m, :(function datadir()
        # A region/worker can PIN its data root via `KAIMONSLATE_DATADIR` (a fast scratch disk, a
        # shared mount that already holds the data, …); otherwise it's `<project>/data`. Resolves
        # PER SITE, which is what lets `@sfile` follow the compute across a region boundary.
        r = strip(get(ENV, "KAIMONSLATE_DATADIR", ""))
        b = __slate_assetbase()
        d = !isempty(r) ? String(r) : (isempty(b) ? joinpath(pwd(), "data") : joinpath(b, "data"))
        try
            mkpath(d)
            gi = joinpath(d, ".gitignore")
            isfile(gi) || write(gi, "*\n")   # a data dir isn't source — self-ignore so a DB never gets tracked
        catch
        end
        return d
    end))
    # Resolve a name (which MAY contain subdirs, `joinpath`-style: `@sfile("raw/2025/x.duckdb")`)
    # under `datadir()`, ensuring the parent dir exists so a WRITE target is usable immediately. This
    # is the portable way to build paths — anchor on `datadir()`, never `homedir()`/an absolute path,
    # which resolve differently (or not at all) on a remote site.
    Core.eval(m, :(function __slate_dpath(name::AbstractString)
        p = joinpath(datadir(), String(name))
        try; mkpath(dirname(p)); catch; end
        return p
    end))
    Core.eval(m, :(macro sfile(parts...)
        # `@sfile "a" "b" "c.csv"` OR `@sfile "a/b/c.csv"` — join the parts, then resolve under datadir.
        return esc(:(__slate_dpath(joinpath($(parts...)))))
    end))
    # `@use "d3" => "https://esm.sh/d3@7"` — DECLARE a browser ES-module import at the NOTEBOOK level.
    # A runtime no-op: it's a declaration, statically extracted by the engine (deps.jl `_scan_imports!`)
    # and merged into the page's `<script type="importmap">` in the shell `<head>` (live) and the export
    # `<head>` — so notebook front-end JS can `import * as d3 from "d3"`. The import map is fixed at
    # document load, so adding/changing a `@use` needs a page reload to take effect (editing JS content
    # stays instant). Literal string args so the declaration is visible without running the cell.
    Core.eval(m, :(macro use(args...)
        return :(nothing)
    end))
    # `@md\"\"\"…\"\"\"` — render a markdown cell on a STANDALONE run (`julia notebook.jl`). Parses the
    # markdown (stdlib `Markdown`) and evaluates each `{{ expr }}` in the run scope, substituting its
    # string form back in — the SAME interpolation the engine does (`_md_template`), so a cell reads the
    # same live or standalone. In the Slate engine this macro is never reached: `parse_report` unwraps
    # the `@md` skin and the markdown pipeline handles the cell. Returns a `Markdown.MD` (renders in a
    # display context; the value is discarded — hence inert — in a plain `julia file.jl` script run).
    Core.eval(m, :(macro md(str)
        # A cell whose prose carries LaTeX is saved as `@md raw"…"` so the file stays valid Julia
        # (see `_md_needs_raw`); that arrives as an unexpanded `@raw_str` call, not a String.
        str isa Expr && str.head === :macrocall && str.args[1] === Symbol("@raw_str") &&
            (str = str.args[end])
        str isa AbstractString ||
            error("@md expects a string literal (e.g. @md\"\"\"# Title\"\"\")")
        tmpl, exprs = $(_md_template)(String(str))
        tokfn = $(_interp_token)
        mdparse = $(Markdown.parse)
        fencefn = $(_fence_call)
        fenceblk = $(_md_fence_block)
        blk = Expr(:block, :(local __md_s = $tmpl))
        for (i, e) in enumerate(exprs)
            tok = tokfn(i)
            # `_md_template` rewrites EVERY tagged fence into an interpolation, and an unclaimed
            # language answers `nothing`. Interpolating that gives the literal text "nothing" where a
            # ```julia block should be, so fall back to the block's own source — the same fallback the
            # live renderer and the Typst exporter make, so a standalone run reads identically.
            fc = fencefn(e)
            if fc === nothing
                push!(blk.args, :(__md_s = replace(__md_s, $tok => string($(esc(Base.Meta.parse(e)))))))
            else
                src = fenceblk(fc.lang, fc.body)
                push!(blk.args, :(local __md_v = $(esc(Base.Meta.parse(e)))))
                push!(blk.args, :(__md_s = replace(__md_s, $tok =>
                    (__md_v === nothing ? $src : string(__md_v)))))
            end
        end
        push!(blk.args, Expr(:call, $(_standalone_show_md), Expr(:call, mdparse, :__md_s)))
        blk
    end))
    # ── Web cell (`@web html"…" css"…" js"…"`) ────────────────────────────────────
    # A web cell's SOURCE is a `@web(...)` call, so it evaluates like any code cell → a `WebPage`
    # (captured as HTML), live and standalone alike. The section macros name the language (the editor's
    # CM6 mode reads the prefix); `@web` expands each section's `{{ expr }}` into a per-language-escaped
    # substitution — HTML entity-escaped, CSS token-validated, JS as a JSON literal — so an interpolated
    # value can't break out of its context. `$`/`${}` are untouched (only `{{ }}` interpolates). The
    # bare section macros return their raw text, so `html"…"` used alone is just the string.
    Core.eval(m, :(macro html_str(s); s; end))
    Core.eval(m, :(macro css_str(s);  s; end))
    Core.eval(m, :(macro js_str(s);   s; end))
    Core.eval(m, :(macro web(args...)
        tmplfn = $(_md_template)
        tokfn  = $(_interp_token)
        langfn = $(_web_section_lang)
        escs   = (html = $(_web_esc_html), css = $(_web_esc_css), js = $(_web_esc_js))
        parts = Tuple{Symbol,String}[]
        for a in args
            a isa LineNumberNode && continue
            (a isa Expr && a.head === :macrocall) ||
                error("@web sections must be tagged string literals — html\"\"\"…\"\"\", css\"\"\"…\"\"\", js\"\"\"…\"\"\"")
            lang = langfn(a.args[1])
            lang === nothing && error("@web: unknown section $(a.args[1]) — use html/css/js")
            raw = a.args[end]
            raw isa AbstractString || error("@web section must be a string literal")
            push!(parts, (lang, String(raw)))
        end
        # Build the string-valued expr for one language: concatenate its (possibly repeated) sections,
        # each with its `{{ }}` tokens replaced by the escaped, evaluated value.
        secexpr = function (lang)
            escfn = getfield(escs, lang)
            chunks = Any[]
            for (l, raw) in parts
                l === lang || continue
                tmpl, exprs = tmplfn(raw)
                blk = Expr(:block, :(local __w = $tmpl))
                for (i, e) in enumerate(exprs)
                    push!(blk.args, :(__w = replace(__w, $(tokfn(i)) => $(escfn)($(esc(Base.Meta.parse(e)))))))
                end
                push!(blk.args, :__w)
                push!(chunks, blk)
            end
            isempty(chunks) ? "" : length(chunks) == 1 ? chunks[1] : Expr(:call, :string, chunks...)
        end
        # Hand the JS off to the frontend runtime `Slate.runFragment` (core.js — the mirror lives in the
        # static export too). It gives the fragment its own `root` (the cell's output element), an
        # `echo(...)` printer, a private scope (so a top-level `const`/`let` can't collide across the
        # re-runs of a reactive render), top-level `await` (`await import(…)`, `await Slate.asset(…)`), and
        # renders any thrown/rejected error ONTO the cell. The macro emits just the CALL — the runtime is
        # real, maintainable JS, not a string blob. (A JS *syntax* error can't be caught — the script never
        # parses — so it stays a console error.)
        jsx = secexpr(:js)
        jsx = (jsx isa AbstractString && isempty(jsx)) ? "" :
              Expr(:call, :string,
                   "Slate.runFragment(document.currentScript, async function(root, echo){\n", jsx, "\n});")
        Expr(:call, :WebPage, Expr(:parameters,
            Expr(:kw, :html, secexpr(:html)),
            Expr(:kw, :css,  secexpr(:css)),
            Expr(:kw, :js,   jsx)))
    end))
    # The names the namespace is born with. They are not any cell's definitions, so removing what no
    # cell defines any more (`_unbind_globals!`) must leave them. `invokelatest`: the bindings above
    # are newer than this function's world, and `names` in it would not see them.
    Core.eval(m, :(const __slate_prelude = $(Set{Symbol}(Base.invokelatest(names, m; all = true)))))
    return m
end

# ── Standalone runnability ────────────────────────────────────────────────────
# Standalone document output: on a non-interactive run (`julia notebook.jl`) a markdown cell's value
# is otherwise discarded, so print its rendered form to stdout — the notebook reads as a document, not
# just its code side-effects. In a REPL / `include` session the value displays normally, so skip (no
# double-render). `KAIMONSLATE_QUIET_MD=1` suppresses it entirely (code-only run). Only ever fires on a
# genuine standalone run — the Slate engine unwraps the `@md` skin at parse time and never calls it.
function _standalone_show_md(md)
    (isinteractive() || strip(get(ENV, "KAIMONSLATE_QUIET_MD", "")) in ("1", "true")) && return md
    try
        show(stdout, MIME("text/plain"), md)
        println(stdout)
    catch
    end
    return md
end

"""
    standalone!(m::Module = @__MODULE__; dir = nothing) -> Module

Inject the notebook-namespace contract into `m` so a Slate `.jl` runs as **plain Julia**
(`julia notebook.jl` / `include`), Pluto-style. This is the single lever that makes a
notebook runnable outside the Slate server: the same `_populate_notebook_ns!` contract is
installed, but the live-only features degrade to no-ops.

- `@bind x W(…)` → `x = W`'s default (empty registry, no browser wiring) — the real bind
  path, so it works with no special-casing.
- `echart` / `slate_table` / `slate_query` build their display objects as usual (pure
  constructors); they render via `show`/MIME if the run is display-capable, else are inert.
- `slate_refresh` / `slate_progress` / `slate_emit` / reactive fires → no-op.
- `@asset` / `readfile` / `datadir` / `@sfile` resolve against `dir` (the notebook file's
  directory), defaulting to `pwd()`.

Idempotent: a second call — or the Slate engine re-populating the same module — is a no-op
(guarded on the `__slate_standalone` marker), so the emitted preamble never double-injects.
"""
function standalone!(m::Module = Main; dir::Union{Nothing,AbstractString} = nothing)
    isdefined(m, :__slate_standalone) && return m
    base = dir === nothing ? "" : String(dir)
    _populate_notebook_ns!(m;
        echart = echart, EChart = EChart, slate_table = slate_table, SlateTable = SlateTable,
        slate_query = slate_query,
        slate_refresh = (vars...) -> nothing,        # reactive recompute is the engine's job — inert here
        assetbase = () -> base,                       # asset/data paths anchor on the notebook's dir
        notebookdir = () -> base)                     # same dir, so the read fallback is a no-op here
    Core.eval(m, :(const __slate_standalone = true))
    return m
end

# (name::Symbol, widget_expr) if `ex` is `@bind name W(…)`, else nothing. Pure AST,
# no evaluation — used by the engine's dependency analysis: the bound name is a
# write, the widget call's free variables are reads (so dynamic ranges like
# `Slider(1:step:hi)` make the bind cell depend on `step`/`hi`).
# (first::Symbol, second_expr) if `ex` is `@<name> first second` — LineNumberNodes stripped, ≥2 real
# args, first a Symbol — else nothing. The shared AST shape of the two-arg reactive macros below; each
# thin wrapper's own comment explains how its two args feed the dependency analysis.
function _two_arg_macrocall(ex, name::Symbol)
    (ex isa Expr && ex.head === :macrocall && ex.args[1] === name) || return nothing
    real = filter(a -> !(a isa LineNumberNode), ex.args[2:end])
    length(real) >= 2 || return nothing
    real[1] isa Symbol || return nothing
    return (real[1], real[2])
end

_bind_macrocall(ex) = _two_arg_macrocall(ex, Symbol("@bind"))

# (name::Symbol, init_expr) if `ex` is `@reactive name = init`, else nothing. Lets the dependency
# analysis see through the sugar: `name` is a WRITE (this cell DEFINES the reactive producer — readers
# depend on it and its refresh routes here by that name); `init`'s free vars are reads.
function _reactive_macrocall(ex)
    (ex isa Expr && ex.head === :macrocall && ex.args[1] === Symbol("@reactive")) || return nothing
    real = filter(a -> !(a isa LineNumberNode), ex.args[2:end])
    (length(real) == 1 && real[1] isa Expr && real[1].head === :(=) && real[1].args[1] isa Symbol) || return nothing
    return (real[1].args[1], real[1].args[2])
end

# (button::Symbol, body_expr) if `ex` is `@onclick btn body`, else nothing. Like `_bind_macrocall`,
# this lets the dependency analysis see through the macro: the button is a READ (so a click
# recomputes the handler cell) and the body is analysed normally (so `level[] = v` registers as a
# write of `level`, excluding the handler from its own refresh).
_onclick_macrocall(ex) = _two_arg_macrocall(ex, Symbol("@onclick"))

# (control::Symbol, body_expr) if `ex` is `@onchange ctrl body`, else nothing. The control is the
# handler PARAMETER (the new value), not a read of the global — so the cell doesn't recompute on
# change; only `body`'s OTHER free vars are reads, and `ctrl[]=`-style mutations are writes.
_onchange_macrocall(ex) = _two_arg_macrocall(ex, Symbol("@onchange"))
