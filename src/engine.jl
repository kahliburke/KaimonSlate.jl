"""
    ReportEngine

Session-side engine for the notebook-like report builder (see
`PLAN-report-builder.md`). This is the **engine** half of the engine/renderer
split (§15.1): it owns the cell/document model, parsing the Literate-style `.jl`
source, and (later) isolated-module evaluation + dependency inference. It runs
*inside the warm gate session* and depends only on light, session-safe packages.

This first slice implements just the model + parse/serialize round-trip — no
evaluation yet — so it is testable with `Base` alone.
"""
module ReportEngine
# Base.expanduser is a no-op on Windows; this defines a working one for this module.
include(joinpath(@__DIR__, "expanduser_fix.jl"))


import JSON   # durable `using`-export cache file (deps.jl)
import Pkg    # in-process package add/remove (eval.jl)
# Observables backs `bind_observable` and is imported by widgets.jl itself, not here — that file is
# shared with the worker, which cannot always resolve the package, so the import lives with the code
# that needs it and is allowed to fail (see the note there). The Project.toml dependency stays even
# though nothing in this module imports it: it is what makes the package resolvable in THIS process,
# so standalone Slate's in-process kernel can always answer a `bind_observable` call. A worker
# resolves it from the notebook's own manifest instead.
import Serialization   # decode base64'd slate_emit values off the gate stream (gate_kernel.jl)
import Base64
# Path homes and the ssh prompt bridge. Provided by the parent when loaded as part of KaimonSlate;
# included directly when this file is loaded on its own, as the tests do. Neither depends on
# anything else.
for (name, file) in ((:SlateHome, "slate_home.jl"), (:SshAuth, "sshauth.jl"),
                     (:SshTransport, "sshtransport.jl"))
    if isdefined(parentmodule(@__MODULE__), name)
        Core.eval(@__MODULE__, :(import ..$name))
    else
        Base.include(@__MODULE__, joinpath(@__DIR__, file))
    end
end

export Cell, CellOutput, MimeChunk, BindSpec, Report, CellKind, CellState
export SlateTable, slate_table, SlatePagedTable, slate_query
export MARKDOWN, CODE, WEB, TOOL, JOB, FOREIGN, FRESH, STALE, RUNNING, ERRORED, BLOCKED, STOPPED
export Run, is_running, shown_state
# Kind predicates, exported alongside the kinds themselves: sibling modules (`ReportRender`,
# `NotebookServer`) reach the enum by `using ..ReportEngine`, so a helper that is not exported is
# invisible to exactly the code that classifies cells.
export KindInfo, kind_info, kind_name, kind_from_name, kind_table, is_prose, interpolates, evaluates,
       runs_automatically, in_dependency_graph, refines_analysis, memoizes, exports_figures, exports_source,
       profilable, debuggable, takes_run_tags, editable, renders, cell_attrs
export parse_report, serialize_report, serialize_cells, source_text, cell_definitions
export standalone!

# ── Model ────────────────────────────────────────────────────────────────────

# A web cell's `source` IS a runnable `@web(html"…", css"…", js"…")` skin — so it EVALUATES
# exactly like a code cell (→ a `WebPage`, captured as HTML). The distinct kind only drives the
# 3-pane HTML/CSS/JS editor and the `#%% web` serialization token; body handling is verbatim (code).
# TOOL is a CODE cell in every respect that concerns evaluation — its source is a runnable `@tool`
# call, it participates in the dependency graph, and it produces a value. What the kind buys is the
# two things a tool call needs and code does not: distinct chrome (the rendered panel IS the
# interface, so the editor is secondary), and exclusion from automatic runs. A tool call has side
# effects out in the world — it starts a job, writes a file, spends money — so reopening a notebook must not fire
# it. It runs when someone, or some agent, asks for it.
#
# JOB is the same shape again: its source is a runnable call (`@sweep`, `@campaign`), it participates
# in the dependency graph, and it produces a value. What it buys is a LIFECYCLE that CODE cannot
# express. A code cell's contract is "runs, produces a value, done"; a job's work is decomposed into
# units that execute elsewhere or in the background and over time, so its value arrives
# progressively and may be permanently partial (some units failed, and that is a finished outcome,
# not a broken one).
#
# Unlike TOOL it is NOT excluded from automatic runs, because evaluating a job cell RECONCILES rather
# than recomputes: it reads what the work has produced and reports what is there. That is what makes
# reopening a notebook safe while still letting it pick the monitor back up on work in flight.
# FOREIGN is a cell whose kind this Slate does not know, written by a newer one. It is shown and saved
# exactly as written, and never run or analysed (see `KIND_INFO`).
@enum CellKind MARKDOWN CODE WEB TOOL JOB FOREIGN
# BLOCKED is a WAIT, not a failure: the cell cannot run yet for a reason outside it — a scheduler
# queue that has not granted a node, a host nobody has signed in to. It is separate from ERRORED
# because the two need opposite handling. An error is the cell's own, is worth showing in red, and is
# retried by running it again; a wait is somebody else's, belongs in the header rather than the
# output, and is cleared by the thing it is waiting for (which re-runs the cell itself).
#
# A cell's state is the scheduling verdict: what the cell needs. Whether it is computing right now is a
# separate fact, its `Run` (below). RUNNING is never stored; it is what `shown_state` reports while a run
# exists, so a cell restaled mid-run is STALE with a run in flight rather than a RUNNING that lies.
#
# STOPPED is a run someone stopped. The cell keeps what the run printed, cells reading it wait, and
# nothing reruns it on its own (an upstream change, a worker restart): only a run asked for it does.
@enum CellState FRESH STALE RUNNING ERRORED BLOCKED STOPPED   # never-run ≡ STALE

"""
One computation of one cell, from the runner picking the cell up to its result being merged.

`phase` is `:preparing` until the cell is handed to a worker (a region's bring-up, the namespace
prime and the input transfer all happen first) and `:dispatched` after. A pure `using` cell's run
is then `:mirroring` while the import is replayed on the notebook's other sides. A result is accepted only
from the run that is still the cell's (`cell.run === run`), so a restart, a replaced worker or a
superseded edit drops the late answer instead of overwriting newer state.

`rerun` records that an input changed while the run was in flight: the result is kept and shown, and
the cell is left STALE so it runs again. `stop_at` is when Stop was asked of this run (0 = not asked).
"""
mutable struct Run
    id::String
    src_hash::UInt64          # the source this run computes
    side::String              # "" = the main kernel, else the region; set when the cell is routed
    routed::Bool              # whether `side` has been set
    phase::Symbol             # :preparing | :dispatched | :mirroring
    rerun::Bool
    stop_at::Float64
    started::Float64
    dispatched::Float64       # when it was handed to a worker (0 while preparing)
    kernel::Any               # the kernel it was dispatched to, and that kernel's namespace generation
    gen::Int                  # then: a result from a replaced worker is not this run's
    misses::Int               # consecutive liveness answers that did not list it (orphan detection)
end

"One representation of a cell's output (MIME-generic display bundle, §7)."
struct MimeChunk
    mime::String                  # "text/html" | "image/png" | "image/svg+xml" | "text/plain"
    data::Vector{UInt8}           # text encoded UTF-8
end

"A reactive input widget bound to a variable (`@bind name Slider(0:100)`, §Layer 3)."
mutable struct BindSpec
    name::Symbol                  # the bound variable
    widget::String                # "slider" | "number" | "checkbox" | "text" | "select"
    params::Dict{String,Any}      # min/max/step/options …
    value::Any                    # current value (assigned into the module)
end

"Captured result of evaluating a code cell."
struct CellOutput
    stdout::String
    display::Vector{MimeChunk}    # richest first
    echarts::Vector{Any}          # raw ECharts option dicts (JSON-encoded server-side)
    tables::Vector{Any}           # raw interactive-table specs (JSON-encoded server-side)
    binds::Vector{BindSpec}       # `@bind` controls this cell declared on its last run
    value_repr::String            # text/plain fallback of the return value
    exception::Union{String,Nothing}
    backtrace::Union{String,Nothing}
    duration_ms::Float64          # wall-clock eval time
    trace::Vector{Any}            # `@trace` rows ({line,name,value}); empty unless cell is traced
    stderr::String                # captured stderr / `@warn` output (shown as a warnings block)
    overflow::Vector{Any}         # full results saved to disk when an output was truncated (kind,path,bytes,clipped)
    animations::Vector{Any}       # animate(…) payloads (manifest + frame/LUT bytes); blob'd server-side
    memo::String                  # durable-cache outcome of this run: "" | "restored" | "stored" | "handle" | "uncacheable"
    memo_why::String              # human reason for a non-caching outcome (handle/uncacheable); "" otherwise
    effects::Vector{Any}          # cell-DECLARED effects harvested this run — (; kind, names, stmt_src, data) per
                                  # `slate_effect(...)` call; drives everywhere classification + the durable effect store
    assets::Vector{Any}           # `save_asset(…)` payloads (name, mime, bytes); blob'd server-side + inlined/
                                  # published in a static export — the write-side dual of `@asset` (see assets.jl)
    live::Bool                    # SESSION-BOUND output: the captured HTML is a view onto state that lives in the
                                  # WORKER (a scene, a socket), not a self-contained artifact, so it only works for
                                  # the browser session it was rendered for. Set when the value opted in via
                                  # `SlateExtensionsBase.slate_live_render` (see capture.jl `_LIVE_OUTPUTS`).
                                  # Extension-agnostic: core never inspects the HTML to decide this.
end
# Back-compat constructors (callers that omit trailing fields — trace/stderr through assets — get empty defaults).
CellOutput(stdout, display, echarts, tables, binds, value_repr, exception, backtrace, duration_ms) =
    CellOutput(stdout, display, echarts, tables, binds, value_repr, exception, backtrace, duration_ms, Any[], "", Any[], Any[], "", "", Any[], Any[])
CellOutput(stdout, display, echarts, tables, binds, value_repr, exception, backtrace, duration_ms, trace, stderr) =
    CellOutput(stdout, display, echarts, tables, binds, value_repr, exception, backtrace, duration_ms, trace, stderr, Any[], Any[], "", "", Any[], Any[])
CellOutput(stdout, display, echarts, tables, binds, value_repr, exception, backtrace, duration_ms, trace, stderr, overflow) =
    CellOutput(stdout, display, echarts, tables, binds, value_repr, exception, backtrace, duration_ms, trace, stderr, overflow, Any[], "", "", Any[], Any[])
CellOutput(stdout, display, echarts, tables, binds, value_repr, exception, backtrace, duration_ms, trace, stderr, overflow, animations) =
    CellOutput(stdout, display, echarts, tables, binds, value_repr, exception, backtrace, duration_ms, trace, stderr, overflow, animations, "", "", Any[], Any[])
CellOutput(stdout, display, echarts, tables, binds, value_repr, exception, backtrace, duration_ms, trace, stderr, overflow, animations, memo) =
    CellOutput(stdout, display, echarts, tables, binds, value_repr, exception, backtrace, duration_ms, trace, stderr, overflow, animations, memo, "", Any[], Any[])
CellOutput(stdout, display, echarts, tables, binds, value_repr, exception, backtrace, duration_ms, trace, stderr, overflow, animations, memo, memo_why) =
    CellOutput(stdout, display, echarts, tables, binds, value_repr, exception, backtrace, duration_ms, trace, stderr, overflow, animations, memo, memo_why, Any[], Any[])
# …, effects (no assets) — the wire reconstruction shape before generated assets existed.
CellOutput(stdout, display, echarts, tables, binds, value_repr, exception, backtrace, duration_ms, trace, stderr, overflow, animations, memo, memo_why, effects) =
    CellOutput(stdout, display, echarts, tables, binds, value_repr, exception, backtrace, duration_ms, trace, stderr, overflow, animations, memo, memo_why, effects, Any[])
# …, assets (no `live`) — the shape before session-bound outputs were modelled. Every shorter rung above
# delegates to THIS one, so a single default keeps the whole ladder working: an output is not live unless
# the capture explicitly says so.
CellOutput(stdout, display, echarts, tables, binds, value_repr, exception, backtrace, duration_ms, trace, stderr, overflow, animations, memo, memo_why, effects, assets) =
    CellOutput(stdout, display, echarts, tables, binds, value_repr, exception, backtrace, duration_ms, trace, stderr, overflow, animations, memo, memo_why, effects, assets, false)

"""
What one notebook function does when it is CALLED, as seen in its body: the globals it reads
(`refs`), assigns through `global` (`writes`) and mutates (`mut_g`), which positional parameters it
mutates (`mut_p`), and the calls it makes with each argument's base name (`calls`). A cell that calls
the function takes these on (`build_dependencies!`); the cell that defines it does not, since
defining a function runs none of its body.
"""
mutable struct FuncSummary
    params::Vector{Union{Symbol,Nothing}}
    refs::Set{Symbol}
    writes::Set{Symbol}
    mut_g::Set{Symbol}
    mut_p::Set{Int}
    calls::Vector{Tuple{Symbol,Vector{Union{Symbol,Nothing}}}}
end
FuncSummary(params) = FuncSummary(params, Set{Symbol}(), Set{Symbol}(), Set{Symbol}(), Set{Int}(),
                                  Tuple{Symbol,Vector{Union{Symbol,Nothing}}}[])
Base.copy(f::FuncSummary) = FuncSummary(copy(f.params), copy(f.refs), copy(f.writes), copy(f.mut_g),
                                        copy(f.mut_p), copy(f.calls))

"""
A single report cell. `id` is the persistent identity (survives edits/moves);
`src_hash` answers "did the source change". Inference/eval fields are populated
later by the dependency + eval passes.
"""
mutable struct Cell
    id::String
    kind::CellKind
    source::String
    src_hash::UInt64
    reads::Set{Symbol}
    reads_now::Set{Symbol}        # the subset of `reads` made at TOP LEVEL (not deferred into a
                                  # function/macro body) — feeds the `backref` ordering diagnostic;
                                  # never used for edges, so under-approximation is harmless
    observes::Set{Symbol}         # the controls this cell names in a literal `bind_observable(:name)`.
                                  # The cell consumes such a control as an Observable and does not read
                                  # the variable, so these names are not in `reads` and make no edge.
                                  # They only let the cell header offer the control (`binduses`).
    writes::Set{Symbol}           # rebindings/definitions ∪ in-place mutations — the full write-set used for
                                  # ordering (most-recent-writer), parallel write-conflicts, and reactive self-trigger
    mutates::Set{Symbol}          # the subset of `writes` reached ONLY via in-place mutation here (x[]=…, x.f=…,
                                  # x .= …, f!(x)) and NOT defined in this cell — excluded from the multi-def
                                  # collision check and the "defines" label (a mutator is not a definer)
    deps::Set{String}             # upstream cell ids (most-recent-writer, §6)
    inputs::Vector{String}        # external-input fingerprints (files)
    state::CellState
    output::Union{CellOutput,Nothing}
    flags::Set{Symbol}            # :volatile :pinned :track :opaque …
    binds::Vector{BindSpec}       # the `@bind` widgets this cell defines (a *control group* if >1)
    controls::Vector{Vector{String}}  # control strip as columns of stacked var names (§Layer 3 UX)
    interp::Vector{CellOutput}    # captured outputs of a markdown cell's `{{ }}` interpolations
    provides::Set{Symbol}         # names brought in by `using`/`import` (⊆ writes) — availability for the
                                  # dep graph, NOT a definition: excluded from the multi-def collision check
    rev::Int                      # bumped on every change worth pushing — see `bump_rev!`. The browser
                                  # receives the same cell over two transports (the live `celldone:`
                                  # push and the full state a mutating request answers with) and, with
                                  # no way to tell new from old, applies whichever lands last. This is
                                  # how it tells.
    blocked::String               # why a BLOCKED cell cannot run yet, in one line. NOT an error message:
                                  # it belongs in the header beside the state, and it is cleared the
                                  # moment the cell runs. "" whenever `state != BLOCKED`.
    blocked_at::Float64           # when the wait started (unix). Kept across a re-block for the same
                                  # reason, so "waiting 6m" counts from the first attempt rather than
                                  # restarting each time the runner looks. 0.0 when not blocked.
    blocked_host::String          # the host `blocked` is about, for the page to name.
                                  # For the LOG (see `showerror` on RegionWaiting) — the UI shows the
                                  # status and the facts behind it, never a sentence.
    blocked_region::String        # the region the wait is for. Not necessarily the cell's own: a cell
                                  # whose input is waiting waits for the region that input runs on.
    run::Union{Run,Nothing}       # the computation in flight, if any — see `Run`
    header::String                # a FOREIGN cell's `#%%` header after the marker, kept verbatim to write back
    funcs::Dict{Symbol,FuncSummary}   # the notebook functions this cell defines, by name (see FuncSummary)
    topcalls::Vector{Tuple{Symbol,Vector{Union{Symbol,Nothing}}}}   # calls its top-level code makes,
                                  # with each positional argument's base name (mutated-parameter mapping)
    soft_assigns::Set{Symbol}     # names assigned inside a top-level loop or `try` (soft scope): an update
                                  # of the global when an earlier cell defines it (`build_dependencies!`)
    observed::Set{Symbol}         # globals a run of this source was SEEN to bind that the analysis didn't
                                  # predict (`note_defines!`), kept for the source they were seen with
    observed_complete::Bool       # a clean run of this source was observed, so `writes ∪ observed` is all it
                                  # binds: an `eval` cell then stops being a barrier for the cells below
    methods::Dict{Symbol,Set{UInt64}}   # for each name this cell defines only by method definitions, the
                                  # signature hashes of those methods. Several cells adding methods with
                                  # different signatures is multiple dispatch, not a collision.
end

"Construct a fresh cell, hashing its source and marking it stale (never-run)."
function Cell(id::AbstractString, kind::CellKind, source::AbstractString)
    src = String(source)
    return Cell(String(id), kind, src, hash(src),
                Set{Symbol}(), Set{Symbol}(), Set{Symbol}(), Set{Symbol}(), Set{Symbol}(), Set{String}(), String[],
                STALE, nothing, Set{Symbol}(), BindSpec[], Vector{String}[], CellOutput[], Set{Symbol}(), 0, "", 0.0, "", "",
                nothing, "",
                Dict{Symbol,FuncSummary}(), Tuple{Symbol,Vector{Union{Symbol,Nothing}}}[], Set{Symbol}(), Set{Symbol}(), false,
                Dict{Symbol,Set{UInt64}}())
end

# The names a cell DEFINES — its full write-set minus the names it only mutates in place. A mutation
# (`prog[] = …`, `push!(v, …)`) is a write for ordering/reactive purposes but not a definition, so it's
# excluded from the "defines" label and the multi-def collision check. A name both defined AND mutated
# here stays a definition (it isn't in `mutates`). Returns a fresh Set.
cell_definitions(c::Cell) = setdiff(c.writes, c.mutates)

"""
    ensure_notebook_file!(path) -> path

The file a notebook is opened from, created if it isn't there yet — **including the directories
leading to it**.

Opening a path that doesn't exist has always meant "make me this notebook", and every entry point
(the `slate.open` tool, the CLI, the `/api/open` route) agreed on that for the FILE while failing on
a missing parent. Callers reach for `notebooks/<name>.jl` in a project that has no `notebooks/` yet,
and refusing over the directory when we were about to create the file inside it anyway is a
distinction without a difference to whoever is on the other end. One definition here so those three
can't drift apart on what "open a new path" means.
"""
function ensure_notebook_file!(path::AbstractString)
    isfile(path) && return String(path)
    d = dirname(abspath(path))
    # "Create it" is right for a path nobody has opened before. It is the WRONG reading when this
    # exact path has a history: the document existed, its file is now gone, and silently handing
    # back a blank makes a vanished notebook look like a new one. The blank then gets saved with a
    # fresh docid, which detaches it from its own history and hides the loss. Say it instead — the
    # history holds the content, and the recovery is only possible if someone knows to look.
    if _NB_MISSING_HOOK[] !== nothing
        try; Base.invokelatest(_NB_MISSING_HOOK[], String(path)); catch; end
    end
    isempty(d) || mkpath(d)
    write(path, "#%% md id=intro\n# New Notebook\n")
    return String(path)
end

# Called with a path that is about to be created blank. Installed by the server layer, which is
# where the history store lives (ReportEngine cannot see it). `nothing` = nobody is listening.
const _NB_MISSING_HOOK = Ref{Any}(nothing)

# Markdown `{{ expr }}` interpolation helpers (`_interp_token` / `_md_template` / `_md_interp_exprs`)
# live in `widgets.jl` — the file shared by BOTH ReportEngine (this module) and the standalone
# SlateWorker — because the injected `@md` macro needs them there too. widgets.jl is included below,
# so ReportEngine sees them at call time (all uses are inside function bodies).

mutable struct Report
    id::String
    title::String
    cells::Vector{Cell}
    meta::Dict{String,Any}
    mod::Union{Module,Nothing}    # per-report execution namespace (created on eval)
    # Derived indexes, rebuilt ONLY by `build_dependencies!` (runtime-only, never serialized).
    # Empty ⟺ `deps` are empty too (both are populated by the same pass), so readers stay
    # consistent even on a freshly-parsed report.
    byid::Dict{String,Cell}                  # id → cell
    dependents::Dict{String,Vector{String}}  # transpose of `deps`: id → cells that list it upstream
end

Report(id::AbstractString, title::AbstractString) =
    Report(String(id), String(title), Cell[], Dict{String,Any}(), nothing,
           Dict{String,Cell}(), Dict{String,Vector{String}}())

# ── Source format ────────────────────────────────────────────────────────────
#
# Literate-inspired "percent cells". Each cell is introduced by a header line:
#
#     #%% code id=load        ← a code cell with persistent id `load`
#     using Statistics
#     data = [1, 2, 3]
#
#     #%% md id=intro         ← a markdown cell
#     # My Report
#     Narrative **markdown** here.
#
# Header grammar:  `#%%` [ `code` | `md` | `markdown` ] [ `id=<id>` ] [ `controls=<layout>` ]
# - kind defaults to `code` when omitted
# - id is optional; auto-assigned (deterministically, from content) when absent
# - controls is optional and lays out a code cell's control strip as COLUMNS of
#   stacked bound-variable widgets (presentation only). Grammar: top-level commas
#   separate columns (left→right); a `[a,b,…]` group stacks those controls in one
#   column (top→bottom); a bare name is a single-control column. So
#   `controls=[freq,amp],phase` ⇒ col1 stacks freq/amp, col2 is phase. A plain
#   `controls=a,b,c` (no brackets) is three single-control columns — i.e. a row.
# - the cell body is every line until the next header (or EOF)
# - any non-blank content before the first header becomes a leading markdown cell

const _HEADER = r"^#%%(.*)$"

# ── Runnable-notebook skin ─────────────────────────────────────────────────────
# A Slate `.jl` opens with this preamble so `julia notebook.jl` / `include` injects the notebook
# namespace contract (`@bind`, widgets, `echart`, `slate_table`, …) and runs as plain Julia,
# Pluto-style — see `standalone!` (widgets.jl). The Slate engine injects the same contract itself,
# so `parse_report` DROPS a leading preamble line (running it as a cell would double-inject) and
# `standalone!` also self-guards, making a stray re-run a harmless no-op.
#
# The `import` is wrapped so a run in an environment WITHOUT the KaimonSlate package fails with an
# actionable message (how to get the runtime) instead of a bare `Package … not found`. It's its own
# top-level `try` statement, so the world age advances before `standalone!` is called in the next
# statement — the freshly-imported module's methods are visible (the reason `import X; X.f()` works
# at top level but not inside one function).
const _PREAMBLE = "try; import KaimonSlate; catch; error(\"This is a Kaimon Slate notebook — running it as plain Julia needs the KaimonSlate runtime in this environment. Add it with `import Pkg; Pkg.add(\\\"KaimonSlate\\\")`, or open it in Kaimon Slate.\"); end; KaimonSlate.standalone!(@__MODULE__; dir=@__DIR__)"
_is_preamble_line(l::AbstractString) = occursin("KaimonSlate", l) && occursin(r"\bstandalone!\s*\(", l)

# A markdown cell serializes its body inside `@md\"\"\"…\"\"\"` so a bare `julia notebook.jl` renders it
# (the injected `@md` macro parses the markdown and evaluates `{{ }}`) instead of choking on prose.
# The engine stores the INNER markdown as `cell.source` and drives its own `{{ }}`/CommonMark pipeline;
# the wrapper is purely the on-disk runnable skin. Old bare-prose markdown cells still read (unwrap is
# a no-op on them). Non-greedy, `.`-matches-newline, tolerant of one wrapper newline on each side.
# The `raw` variant is the same skin over a raw literal — see `_md_needs_raw`.
const _MD_WRAP_RE = r"^@md(?: raw)?\"\"\"\n?(.*?)\n?\"\"\"$"s

# Unwrap `@md\"\"\"…\"\"\"` (or its `raw` variant) back to bare markdown; any other body is returned
# unchanged. Both forms carry the markdown VERBATIM, so unwrapping is the same either way.
function _unwrap_md(src::AbstractString)
    m = match(_MD_WRAP_RE, String(src))
    return m === nothing ? String(src) : String(m.captures[1])
end

# Julia validates escape sequences inside a `"…"` literal even where it does not process them, so
# prose carrying LaTeX can make the saved `.jl` unparseable as a script: `\frac` is accepted (`\f`
# is an escape letter) while `\sum` is a syntax error. Which commands trip it is pure accident.
# A body with such a sequence gets a `raw` literal instead, which accepts any backslash.
#
# Only that body — the ordinary cell keeps the plain skin byte-for-byte, so existing notebooks and
# their diffs are untouched, and `_unwrap_md` reads both.
const _JULIA_ESCAPE_CHARS = Set{Char}("\\\"'nrtbfvae0123456789xuUN\n")
_md_needs_raw(body::AbstractString) =
    any(m -> !(m.captures[1][1] in _JULIA_ESCAPE_CHARS), eachmatch(r"\\(.)"s, String(body)))

# Parse a `controls=` value into columns of names, respecting `[ ]` groups.
function _parse_controls(s::AbstractString)
    cols = Vector{String}[]
    depth = 0
    buf = IOBuffer()
    toks = String[]
    for ch in s                            # split top-level commas, keeping bracket groups intact
        if ch == '['
            depth += 1
        elseif ch == ']'
            depth -= 1
        elseif ch == ',' && depth == 0
            push!(toks, String(take!(buf))); continue
        end
        print(buf, ch)
    end
    push!(toks, String(take!(buf)))
    for t in toks
        t = strip(t)
        isempty(t) && continue
        if startswith(t, "[") && endswith(t, "]")
            # `chop`, not `t[2:end-1]`: byte indexing lands mid-character when the group's last
            # name ends in a non-ASCII character, so a bind named `sb_ρ` threw StringIndexError.
            inner = chop(t; head = 1, tail = 1)
            names = String[String(strip(n)) for n in split(inner, ',') if !isempty(strip(n))]
            isempty(names) || push!(cols, names)
        else
            push!(cols, String[t])
        end
    end
    return cols
end

# Flags Slate manages internally (never written to / read from the header). `:opaque` and
# `:macrocall` are re-derived every eval by dependency inference; `:everywhere_declared` is a runtime
# effect classification re-established each session (from a run or the durable EffectStore), so
# none of them are author tags and must never be serialized to the header. It is deliberately a
# DIFFERENT symbol from the `everywhere` author tag below: sharing one would round-trip a runtime
# classification back out as a tag the author never wrote.
const _INTERNAL_FLAGS = Set{Symbol}([:opaque, :macrocall, :using_redundant, :import_scaffold,
                                     :everywhere_declared, :volatile_declared])
# Header tags Slate gives behaviour to (rendered as checkboxes in the UI tag editor). Any OTHER
# token is kept verbatim as a free-form tag — inert metadata that still round-trips.
const _KNOWN_TAGS = (:collapsed, :hidecode, :trace, :nocache, :cache, :resource, :slide, :notes,
                     :title, :abstract, :bibliography, :caption, :home, :docindex, :everywhere,
                     :workbook)

"Parse a header line's trailing tokens into (kind, id, controls, tags::Vector{Symbol}). Every token
that isn't `id=`/`controls=`/`code`/`md` becomes a tag flag (known ones drive behaviour; the rest are
free-form metadata that round-trips)."
function _parse_header(rest::AbstractString; format::Int = FORMAT, changes::Vector{String} = String[])
    kind = CODE
    id = nothing
    controls = Vector{String}[]
    tags = Symbol[]
    toks = split(strip(rest))
    # From format 2 the kind is the first token. One this Slate does not know makes a FOREIGN cell,
    # which keeps the whole header as written; only its id is read.
    if format >= 2 && !isempty(toks) && !occursin('=', toks[1]) && kind_from_name(toks[1]) === nothing
        for tok in toks; startswith(tok, "id=") && (id = tok[4:end]); end
        return FOREIGN, id, controls, tags
    end
    for tok in toks
        if startswith(tok, "id=")
            id = tok[4:end]
        elseif startswith(tok, "controls=")
            controls = _parse_controls(tok[10:end])
        elseif tok == "sweep" && format < 2
            # Format 1 called the job kind `sweep`.
            kind = JOB
            push!(changes, "sweep")
        elseif (k = kind_from_name(tok)) !== nothing
            kind = k
        else
            push!(tags, Symbol(tok))        # collapsed | hidecode | trace | nocache | <free-form>
        end
    end
    return kind, id, controls, tags
end

"""
    cell_attrs(cell) -> Dict{String,String}

A cell's `key=value` header tokens, read back as attributes.

`_parse_header` keeps any token it does not recognise as a free-form tag symbol, which is how one
round-trips through the `.jl` with no schema to maintain. Read as a dict they become the cell's
CONFIGURATION — the settings that belong to the cell rather than to its code:

    #%% job id=scan walltime=02:00:00 partition=gpu mem=16G

A batch sweep is the case that needs this. Walltime, memory and partition are the settings you
change WHILE a job is queued or after it was killed, and burying them in a Julia keyword argument
means editing source (and re-running the cell) to adjust a number that has nothing to do with the
computation. On the header they are editable from the notebook UI, and they are deliberately not
part of a sweep's key, so raising a walltime resumes the sweep rather than discarding it.
"""
function cell_attrs(cell::Cell)
    out = Dict{String,String}()
    for f in cell.flags
        s = String(f)
        i = findfirst(==('='), s)
        (i === nothing || i == firstindex(s)) && continue
        out[s[firstindex(s):prevind(s, i)]] = s[nextind(s, i):end]
    end
    return out
end

"Deterministic short id from a cell's content + position (used when none given)."
_auto_id(kind::CellKind, source::AbstractString, idx::Integer) =
    string(hash((kind, source, idx)) % 0xffffff; base = 16, pad = 6)

# `_auto_id` truncates to 24 bits — a birthday-bound collision becomes plausible around ~5000
# unnamed cells in one notebook. A silent duplicate id would corrupt every id-keyed lookup
# (dependency graph, history matching, the browser's cell map), so re-salt against `used` (every
# id already assigned in THIS parse, explicit or auto) until unique. The common case (no
# collision) costs one extra Set lookup; only an actual collision pays for a re-hash.
function _unique_auto_id(kind::CellKind, source::AbstractString, idx::Integer, used::AbstractSet{String})
    id = _auto_id(kind, source, idx)
    salt = idx
    while id in used
        salt += 1
        id = string(hash((kind, source, idx, salt)) % 0xffffff; base = 16, pad = 6)
    end
    return id
end

# An explicit id that is already taken (a cell copied in an editor, header and all) gets the first
# free `_2`, `_3`… suffix, so every id-keyed lookup still sees one cell per id. The next save writes
# the new id into the file.
function _unique_explicit_id(id::AbstractString, used::AbstractSet{String})
    id in used || return String(id)
    n = 2
    while string(id, "_", n) in used; n += 1; end
    new = string(id, "_", n)
    @warn "Two cells in this notebook have the id `$id`; the later one is now `$new`."
    return new
end

"Trim a leading and trailing run of blank lines, preserving interior blanks."
function _strip_blank_edges(lines::Vector{<:AbstractString})
    lo = firstindex(lines)
    hi = lastindex(lines)
    while lo <= hi && isempty(strip(lines[lo])); lo += 1; end
    while hi >= lo && isempty(strip(lines[hi])); hi -= 1; end
    return lines[lo:hi]
end

"True for a Literate-style markdown line: `#` alone or `# …` (hash + space)."
_is_md_line(l::AbstractString) = l == "#" || startswith(l, "# ")

"Strip the `# ` / `#` prefix from a Literate markdown line."
_strip_md(l::AbstractString) = l == "#" ? "" : String(l[3:end])

# A Literate comment line that reads as PROSE rather than an attached code comment: it carries a
# markdown heading (`# ##…`), a list item, a blockquote, or a horizontal rule. The outer `# ` is the
# Literate prefix; `_strip_md` drops it, leaving the markdown to inspect.
function _is_md_prose_marker(l::AbstractString)
    s = _strip_md(l)
    isempty(s) && return false
    startswith(s, "#") && return true                                  # ATX heading: `## Section`
    (startswith(s, "- ") || startswith(s, "* ") || startswith(s, "+ ")) && return true  # bullet list
    startswith(s, "> ") && return true                                 # blockquote
    (s == "---" || s == "***" || s == "___") && return true            # horizontal rule
    occursin(r"^\d+[.)]\s", s) && return true                          # ordered list: `1. ` / `1) `
    return false
end

# Parse the Literate-IMPLICIT region (everything before the first `#%%` header) into cells.
#
# A run of consecutive comment lines becomes a MARKDOWN cell only when it reads as prose — it carries
# a heading/list/rule marker, is set off from the following code by a blank line, or has no code after
# it. Otherwise the comment is "attached": it opens a CODE cell and the code beneath it joins that same
# cell, so ordinary source `# explain this` lines stay inline comments on their code instead of each
# exploding into its own markdown cell (which shattered adopted `.jl` files). A bare code run with no
# leading comment is its own CODE cell.
function _append_implicit_cells!(report::Report, lines, used_ids::Set{String})
    n = length(lines)
    emit! = function (kind::CellKind, body)
        trimmed = _strip_blank_edges(body)
        isempty(trimmed) && return
        src = join(trimmed, "\n")
        is_prose(kind) && (src = _unwrap_md(src))
        id_ = _unique_auto_id(kind, src, length(report.cells) + 1, used_ids)
        push!(used_ids, id_)
        push!(report.cells, Cell(id_, kind, src))
        return nothing
    end
    i = 1
    while i <= n
        while i <= n && isempty(strip(lines[i])); i += 1; end       # skip blank lines between cells
        i > n && break
        if _is_md_line(lines[i])
            j = i
            while j <= n && _is_md_line(lines[j]); j += 1; end       # maximal comment run: lines[i:j-1]
            k = j
            while k <= n && isempty(strip(lines[k])); k += 1; end    # peek past blanks to the next content
            blank_gap = k > j                                        # a blank line sets the comment off from code
            code_follows = k <= n                                    # the next non-blank can only be code here
            prose = blank_gap || !code_follows ||
                    any(t -> _is_md_prose_marker(lines[t]), i:(j - 1))
            if prose
                emit!(MARKDOWN, String[_strip_md(lines[t]) for t in i:(j - 1)])
                i = j
            else
                body = String[lines[t] for t in i:(j - 1)]           # attached comment opens a code cell…
                while j <= n && !_is_md_line(lines[j]); push!(body, String(lines[j])); j += 1; end  # …+ the code below it
                emit!(CODE, body)
                i = j
            end
        else
            body = String[]
            while i <= n && !_is_md_line(lines[i]); push!(body, String(lines[i])); i += 1; end
            emit!(CODE, body)
        end
    end
    return report
end

"""
    parse_report(text; id="r", title="") -> Report

Parse hybrid source into a `Report`. Two interchangeable conventions are
accepted — liberal in, canonical out (`serialize_report` always emits the
explicit `#%%` form):

- **Explicit percent cells:** a `#%% [code|md] [id=…]` header introduces a cell
  whose body runs verbatim until the next header.
- **Literate-style (implicit):** before any header, a run of comment lines becomes
  a markdown cell only when it reads as *prose* (a heading/list/rule marker, a
  blank line before the code, or no code after it); an ordinary comment that hugs
  the code below it stays an inline comment on that code cell. Bare code runs are
  code cells. See [`_append_implicit_cells!`].

Pure-Literate files, pure-percent files, and Literate-then-percent mixes all
parse. (Once a `#%%` header appears, subsequent cells should also use headers —
implicit content after a header is taken as that explicit cell's verbatim body.)
"""
function parse_report(text::AbstractString; id::AbstractString = "r", title::AbstractString = "")
    report = Report(id, title)
    # A CRLF file (a Windows checkout under `core.autocrlf`) reads as LF. A kept `\r` ends every line,
    # so the `@md` skin no longer unwraps and each cell's source differs from the editor's copy.
    text = replace(text, "\r\n" => "\n")
    # Lift out Slate's footer blocks (`# ╔═╡ Slate.<kind>` … `# ╚═╡`) before cell parsing, so their
    # comment lines aren't taken for a markdown cell. Slate writes them last, but each block is removed
    # wherever it sits and every other line is kept: an edit that appends a cell after them, by hand or
    # by a tool, would otherwise lose that cell without a word. The next save writes the footers last
    # again. An unclosed block runs to the end of the file.
    raw = split(text, '\n')
    body = empty(raw)
    footer = empty(raw)
    infooter = false
    for l in raw
        if !infooter && startswith(l, "# ╔═╡ Slate.")
            infooter = true
        end
        if infooter
            push!(footer, l)
            startswith(l, "# ╚═╡") && (infooter = false)
        else
            push!(body, l)
        end
    end
    lines = body
    # The file's format decides how its headers and footers read; what an update to the current
    # format would change is gathered as they are read (`format_changes`).
    format = _file_format(footer)
    report.meta["format"] = format
    changes = String[]
    if !isempty(footer)
        env = _parse_env_footer(footer)                # picks up the Slate.env block if present
        isempty(env) || (report.meta["env"] = env)
        fnd = _parse_findings_footer(footer)     # Slate.findings: shared conclusions
        isempty(fnd) || (report.meta["findings_incoming"] = fnd)
        for (k, v) in _parse_config_footer(footer)     # Slate.config: per-notebook settings
            report.meta[k] = v
        end
        sw = _parse_job_footer(footer; format)       # Slate.job: per-cell scheduler options
        isempty(sw) || (report.meta["jobopts"] = sw)
        ff = _foreign_footers(footer)               # blocks from a newer Slate, kept as written
        isempty(ff) || (report.meta["foreign_footers"] = ff)
        format < 2 && any(l -> startswith(l, _JOB_MARK_OPEN_V1), footer) && push!(changes, "footer")
    end

    # Drop the standalone preamble (a leading `KaimonSlate.standalone!(…)` line): the engine injects
    # the namespace contract itself, so parsing it as a cell would double-inject. Tolerate leading blanks.
    pi = findfirst(l -> !isempty(strip(l)), lines)
    if pi !== nothing && _is_preamble_line(lines[pi])
        lines = lines[(pi + 1):end]
    end

    used_ids = Set{String}()              # every id assigned so far this parse (explicit or auto)

    # Split at the first explicit `#%%` header: everything before it is Literate-implicit content
    # (grouped into cells by the prose/attached-comment heuristic), everything from the header on is
    # explicit — header-introduced cells whose bodies run verbatim.
    firsthdr = findfirst(l -> match(_HEADER, l) !== nothing, lines)
    implicit_end = firsthdr === nothing ? length(lines) : firsthdr - 1
    _append_implicit_cells!(report, view(lines, 1:implicit_end), used_ids)
    firsthdr === nothing && (_note_format_changes!(report, changes); return report)

    kind::CellKind = CODE
    cid::Union{String,Nothing} = nothing
    ctrls = Vector{String}[]              # `controls=` columns of the current explicit cell
    tags = Symbol[]                       # header tag flags of the current explicit cell
    rawhdr = ""                           # the current header after `#%%`, kept for a FOREIGN cell
    had_header = false                    # current cell came from an explicit header
    body = String[]
    function flush!()
        trimmed = _strip_blank_edges(body)
        if !isempty(trimmed) || had_header   # keep explicit cells even when empty
            idx = length(report.cells) + 1
            src = join(trimmed, "\n")
            is_prose(kind) && (src = _unwrap_md(src))   # strip the `@md\"\"\"…\"\"\"` runnable skin, if present
            # Format 1 ran a campaign in a code cell; it is a job, as a sweep is.
            if format < 2 && kind === CODE && occursin(r"@campaign\b", src)
                kind = JOB; push!(changes, "campaign")
            end
            id_ = cid === nothing ? _unique_auto_id(kind, src, idx, used_ids) : _unique_explicit_id(cid, used_ids)
            push!(used_ids, id_)
            cell = Cell(id_, kind, src)
            kind === FOREIGN && (cell.header = rawhdr)
            cell.controls = ctrls
            for t in tags; push!(cell.flags, t); end
            push!(report.cells, cell)
        end
        empty!(body)
        had_header = false
        ctrls = Vector{String}[]
        tags = Symbol[]
    end

    # Inside a prose cell's `@md"""…"""` skin every line is body, so prose that shows a `#%%` line (a
    # notebook's own syntax, in a code block) is not taken for a header. The skin never holds `"""`
    # (`_cell_source`), so its first `"""` line closes it.
    inskin = false
    for line in view(lines, firsthdr:length(lines))
        if inskin
            push!(body, line)
            line == "\"\"\"" && (inskin = false)
            continue
        end
        m = match(_HEADER, line)
        if m === nothing && is_prose(kind) && had_header && all(l -> isempty(strip(l)), body) &&
           occursin(r"^@md(?: raw)?\"\"\"$", line)
            push!(body, line)
            inskin = true
        elseif m !== nothing              # explicit header → start a new explicit cell
            flush!()
            kind, cid, ctrls, tags = _parse_header(m.captures[1]; format, changes)
            rawhdr = String(strip(m.captures[1]))
            had_header = true
        else                              # verbatim body of the current explicit cell
            push!(body, line)
        end
    end
    flush!()                              # close the final cell
    _note_format_changes!(report, changes)
    return report
end

# ── Reproducibility footer ───────────────────────────────────────────────────
#
# The notebook's *delta* — the packages it added beyond its parent project (or all of
# them when detached) — is embedded as an auto-maintained, human-readable footer at the
# end of the `.jl`, so the working file records exactly what extra environment it needs.
# It round-trips through `report.meta["env"]` (a sorted Vector of `{name, version, uuid}`);
# `serialize_report` re-emits it verbatim, so the canonical compare in `sync_from_file!`
# stays stable. The full Project+Manifest+source bundle is a separate on-demand export.
const _ENV_MARK_OPEN = "# ╔═╡ Slate.env"
const _ENV_MARK_CLOSE = "# ╚═╡"

function _render_env_footer(env)::String
    isempty(env) && return ""
    io = IOBuffer()
    println(io, _ENV_MARK_OPEN, " · notebook packages (auto-maintained — manage via the package panel)")
    for p in env
        nm = get(p, "name", ""); isempty(nm) && continue
        print(io, "#   ", nm, " ", get(p, "version", ""), " ", get(p, "uuid", ""))
        src = get(p, "source", ""); origin = get(p, "origin", "")
        src in ("path", "git") && !isempty(origin) && print(io, " ", src, "=", origin)
        println(io)
    end
    print(io, _ENV_MARK_CLOSE)
    return String(take!(io))
end

const _UUID_RE = r"^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$"i

# Parse the footer's body lines (`#   <name> <version> <uuid> [path=<dir> | git=<url#rev>]`) back
# into the sorted Vector of dicts. Tolerant of a missing version/uuid (older/edited footers).
function _parse_env_footer(lines)::Vector{Dict{String,Any}}
    out = Dict{String,Any}[]
    inenv = false                                       # only read entries inside the Slate.env block
    for l in lines
        startswith(l, _ENV_MARK_OPEN) && (inenv = true; continue)
        inenv || continue                               # a different Slate.* block (e.g. config) → skip
        startswith(l, _ENV_MARK_CLOSE) && break
        m = match(r"^#\s+(.*?)\s*$", l)
        m === nothing && continue
        body = m.captures[1]
        src = ""; origin = ""
        o = match(r"(?:^|\s)(path|git)=(.*)$", body)   # last: a path may contain spaces
        if o !== nothing
            src = o.captures[1]; origin = strip(o.captures[2])
            body = o.offset == 1 ? "" : body[1:prevind(body, o.offset)]
        end
        toks = split(body)
        isempty(toks) && continue
        ver = ""; uu = ""
        for t in toks[2:end]
            occursin(_UUID_RE, t) ? (uu = String(t)) : (ver = String(t))
        end
        d = Dict{String,Any}("name" => String(toks[1]), "version" => ver, "uuid" => uu)
        isempty(origin) || (d["source"] = src; d["origin"] = String(origin))
        push!(out, d)
    end
    return sort(out; by = p -> p["name"])
end

# ── The notebook file format ──────────────────────────────────────────────────────────────────────
# A notebook file says which format it is written in (`format = N` in its Slate.config footer); a
# file that says nothing is format 1. The parser reads each format's grammar, and the serializer
# writes the current one, so updating a notebook is reading it and writing it again. What an update
# would change is recorded as the file is read (`format_changes`): when there is something, the
# notebook is not opened until someone agrees to the update, which keeps a copy of the original.
#
#   1  cells whose work arrives over time are `#%% sweep`, their scheduler options `Slate.sweep`
#   2  they are job cells (`#%% job`, `Slate.job`): a sweep and a campaign are both jobs
const FORMAT = 2

function _file_format(lines)::Int
    fi = findfirst(l -> startswith(l, "# ╔═╡ Slate."), lines)
    fi === nothing && return 1
    f = get(_parse_config_footer(@view lines[fi:end]), "format", nothing)
    return f isa Int && f >= 1 ? f : 1
end

# What an update to the current format changes in this notebook, in words for the dialog that asks.
function _note_format_changes!(report::Report, changes::Vector{String})
    out = String[]
    n = count(==("sweep"), changes)
    n > 0 && push!(out, "$(n) `sweep` cell$(n == 1 ? " becomes a `job` cell" : "s become `job` cells")")
    k = count(==("campaign"), changes)
    k > 0 && push!(out, "$(k) cell$(k == 1 ? " running a campaign becomes a `job` cell" : "s running a campaign become `job` cells")")
    "footer" in changes && push!(out, "the `Slate.sweep` scheduler options become `Slate.job`")
    isempty(out) || (report.meta["format_changes"] = out)
    return nothing
end

"""
    format_changes(report) -> Vector{String}

What updating the notebook to the current file format would change, in words; empty when there is
nothing to ask about (a current file, or an older one whose update only stamps the format).
"""
format_changes(report::Report) = get(report.meta, "format_changes", String[])

# ── Per-notebook config footer (Slate.config) ────────────────────────────────────────────────────
# Durable per-notebook settings (worker threads, parallel execution) travel with the `.jl` in a small
# human-readable footer — so they survive reopen/restart and move with the file, instead of living only
# in-memory. Round-trips through `report.meta`; `_select_kernel`/`_parallel_enabled` already read meta.
const _CFG_MARK_OPEN = "# ╔═╡ Slate.config"
# Whitelist of durable per-notebook settings, each with a value type so parsing coerces
# correctly (`:bool` | `:string` | `:int`). Slide-deck prefs live here too so a notebook
# carries its presentation style with it. `publishrepo`/`publishslug` remember WHERE this notebook
# was last published (owner/name + slug), so the dialog pre-fills and a CI action can read the
# target — authored intent that travels with the file (see the git-noise/sidecar discussion).
const _CONFIG_KEYS = ("sharefindings", "parallel", "threads", "hotreload", "macroexpand", "agentmodel", "runon",
                      "regions",
                      # `juliaflags` = extra flags for THIS notebook's worker process. Registered in
                      # the settings UI and pushed to a live kernel, so leaving it out here made it a
                      # setting that took effect and then vanished on the next open.
                      "juliaflags",
                      # `@replay` export resolution, as `<mark id>:<stride>` pairs. Authored intent —
                      # how much detail this document's controls need to carry — so it travels with the
                      # `.jl` rather than living in one person's browser.
                      "replaystrides",
                      "slidelevel", "slidetransition", "slideauto", "deckstyle", "slidetimings", "slidetheme", "slideratio", "bibstyle",
                      "publishrepo", "publishslug", "series", "docid",
                      # `format` = the notebook file format this file is written in (see `FORMAT`).
                      "format",
                      # `formatter` = the code formatter this notebook's cells are formatted with.
                      "formatter",
                      # Writing it together (collab.jl): the room it was shared into, at which knowledge
                      # base and in which project, so a copy's reader is offered that room; and how it may
                      # be seen and joined there when it says so itself.
                      "collab_kb", "collab_project", "collab_show", "collab_drop_in",
                      # `agenttoolsonly`: on a hosted hub, agents reach this notebook only through the
                      # tools it offers (`@agent_tool`), for a notebook whose worker holds secrets.
                      "agenttoolsonly")
const _CONFIG_TYPES = Dict("agenttoolsonly" => :bool, "sharefindings" => :bool, "parallel" => :bool, "threads" => :string, "hotreload" => :bool,
                           # `macroexpand` = macro-aware dependency analysis (expand unknown macros in
                           # the kernel to recover their true reads/writes). Off = conservative static
                           # analysis only, for the rare macro with expansion-time side effects.
                           "macroexpand" => :bool, "replaystrides" => :string, "formatter" => :string,
                           "agentmodel" => :string, "juliaflags" => :string,
                           # `runon` = this notebook's DURABLE run-location override ("host[,transport]"):
                           # a machine-specific ssh alias the author chose to bake in (the *session* and
                           # *global* run-location layers live in runtime meta / slate.json, never here).
                           "runon" => :string,
                           # `regions` = the comma-separated NAMES of global regions this notebook uses;
                           # `region=<name>`-tagged cells run on that region's worker while the main kernel
                           # stays put, boundary values crossing as CAS blobs. Defs live in the global registry.
                           "regions" => :string,
                           "slidelevel" => :int, "slidetransition" => :string, "slideauto" => :int,
                           "deckstyle" => :string, "slidetimings" => :string,
                           "slidetheme" => :string, "slideratio" => :string, "bibstyle" => :string,
                           "publishrepo" => :string, "publishslug" => :string, "series" => :string,
                           # `docid` = the notebook's STABLE publish-ledger identity, generated once and
                           # carried in the file so it never flips when the path/repo/origin changes.
                           "docid" => :string, "format" => :int,
                           "collab_kb" => :string, "collab_project" => :string, "collab_show" => :string, "collab_drop_in" => :string)


# ── findings footer ───────────────────────────────────────────────────────────────────────────────
#
# What past investigations established about this notebook, carried IN THE FILE so it reaches
# whoever opens it next — including someone on another machine, who has none of the local history.
#
# Off by default. A finding's evidence runs to paragraphs, and writing that into the document on
# every save is diff noise on a scale nobody asked for. Turned on (`sharefindings`) it becomes part
# of what the notebook is: "we established this, it was reviewed, here is what was decided".
#
# One JSON object per comment line. JSON escapes its own newlines, so a record cannot break out of
# its line, and the whole block is inert to Julia like the rest of the footer.
const _FIND_MARK_OPEN = "# ╔═╡ Slate.findings"

function _render_findings_footer(meta)::String
    get(meta, "sharefindings", false) === true || return ""
    fs = get(meta, "findings", nothing)
    (fs isa AbstractVector && !isempty(fs)) || return ""
    io = IOBuffer()
    println(io, _FIND_MARK_OPEN, " · what past investigations established")
    for f in fs
        line = try; JSON.json(f); catch; ""; end
        isempty(line) && continue
        println(io, "#   ", replace(line, "\n" => " "))
    end
    print(io, _ENV_MARK_CLOSE)
    return String(take!(io))
end

function _parse_findings_footer(lines)::Vector{Any}
    out = Any[]
    infind = false
    for l in lines
        startswith(l, _FIND_MARK_OPEN) && (infind = true; continue)
        infind || continue
        startswith(l, _ENV_MARK_CLOSE) && break
        m = match(r"^#\s+(\{.*\})\s*$", l)
        m === nothing && continue
        v = try; JSON.parse(String(m.captures[1])); catch; nothing; end
        v === nothing || push!(out, v)
    end
    return out
end

function _render_config_footer(meta)::String
    items = Tuple{String,String}[]
    for k in _CONFIG_KEYS
        # Written in the current format, whatever format it was read in.
        k == "format" && (push!(items, (k, string(FORMAT))); continue)
        haskey(meta, k) || continue
        v = meta[k]
        sv = v isa Bool ? string(v) : String(string(v))
        isempty(sv) && continue
        push!(items, (k, sv))
    end
    isempty(items) && return ""
    io = IOBuffer()
    println(io, _CFG_MARK_OPEN, " · per-notebook settings (Settings panel)")
    for (k, v) in items; println(io, "#   ", k, " = ", v); end
    print(io, _ENV_MARK_CLOSE)
    return String(take!(io))
end

function _parse_config_footer(lines)::Dict{String,Any}
    out = Dict{String,Any}()
    incfg = false
    for l in lines
        startswith(l, _CFG_MARK_OPEN) && (incfg = true; continue)
        incfg || continue
        startswith(l, _ENV_MARK_CLOSE) && break
        m = match(r"^#\s+(\w+)\s*=\s*(.+?)\s*$", l)
        m === nothing && continue
        k = m.captures[1]; (k in _CONFIG_KEYS) || continue
        v = strip(String(m.captures[2]))
        ty = get(_CONFIG_TYPES, k, :string)
        out[k] = ty === :bool ? (v == "true") :
                 ty === :int  ? something(tryparse(Int, v), nothing) :
                 String(v)
        out[k] === nothing && delete!(out, k)   # drop malformed ints rather than store junk
    end
    return out
end

# ── Per-cell scheduler options (Slate.job) ───────────────────────────────────────────────────────
# A job cell's scheduler options used to ride its header as `key=value` tags. That is a good place
# for a walltime — readable in a diff, editable in the UI — and an impossible one for half of what a
# scheduler accepts: header keys must be `[A-Za-z][A-Za-z0-9_]*` and values lose anything outside
# `[A-Za-z0-9_.:+/@-]` (the tag sanitiser), so `--licenses=ansys@srv` or a constraint expression
# cannot survive the round trip. Options a cell cannot express are options a notebook cannot replace
# a batch script with.
#
# So they live here instead, as JSON — one object per cell, one line each:
#
#     # ╔═╡ Slate.job
#     #   {"cell":"scan","options":{"constraint":"(avx512|avx2)&!gpu","licenses":"ansys@srv"}}
#     # ╚═╡
#
# JSON rather than a whitespace-delimited shorthand because the shorthand could not say where a key
# ended and a value began without a rule the reader had to know — and the values that forced this
# block into existence are exactly the awkward ones. Escaping is the format's problem, not ours, so
# a value may contain anything at all, newline included. Keys are emitted sorted so an unchanged
# notebook re-serialises byte-identically instead of churning on every save.
#
# One line per CELL: a cell's options are edited together, and this keeps a diff to the cell that
# changed. Header attrs still work — the footer is merged OVER them (`_attr_args`), so an existing
# notebook keeps behaving while the editor writes only here.
const _JOB_MARK_OPEN = "# ╔═╡ Slate.job"
const _JOB_MARK_OPEN_V1 = "# ╔═╡ Slate.sweep"             # format 1's name for the same block

# Sorted keys, so the bytes are a function of the content rather than of Dict iteration order.
_json_obj(d) = "{" * join([JSON.json(String(k)) * ":" * JSON.json(String(d[k]))
                           for k in sort!(collect(keys(d)))], ",") * "}"

function _render_job_footer(opts)::String
    (opts === nothing || isempty(opts)) && return ""
    lines = String[]
    for cid in sort!(collect(keys(opts)))
        o = Dict(String(k) => String(v) for (k, v) in opts[cid] if !isempty(String(v)))
        (isempty(strip(String(cid))) || isempty(o)) && continue
        push!(lines, string("#   {\"cell\":", JSON.json(String(cid)), ",\"options\":", _json_obj(o), "}"))
    end
    isempty(lines) && return ""
    io = IOBuffer()
    println(io, _JOB_MARK_OPEN, " · per-cell scheduler options (the ⎈ on a job cell)")
    for l in lines; println(io, l); end
    print(io, _ENV_MARK_CLOSE)
    return String(take!(io))
end

function _parse_job_footer(lines; format::Int = FORMAT)::Dict{String,Dict{String,String}}
    out = Dict{String,Dict{String,String}}()
    mark = format < 2 ? _JOB_MARK_OPEN_V1 : _JOB_MARK_OPEN
    insw = false
    for l in lines
        startswith(l, mark) && (insw = true; continue)
        insw || continue
        startswith(l, _ENV_MARK_CLOSE) && break
        m = match(r"^#\s+(\{.*\})\s*$", l)
        m === nothing && continue
        # A hand-edited line that is not valid JSON is skipped rather than thrown: a malformed
        # option must not stop the notebook opening.
        rec = try; JSON.parse(String(m.captures[1])); catch; nothing; end
        rec isa AbstractDict || continue
        cid = String(get(rec, "cell", "")); isempty(cid) && continue
        o = get(rec, "options", nothing)
        o isa AbstractDict || continue
        d = get!(Dict{String,String}, out, cid)
        for (k, v) in o
            (v === nothing || isempty(String(v))) && continue
            d[String(k)] = String(v)
        end
        isempty(d) && delete!(out, cid)
    end
    return out
end

# ── Serialization ────────────────────────────────────────────────────────────

# ── Cell kinds ──────────────────────────────────────────────────────────────────────────────────
# What each kind of cell does, in one place. Code asks a kind for a capability (`evaluates(k)`), never
# for its identity, so a kind's behaviour is its row here and a new kind is one more row. The page gets
# the same table (`kind_table`), so the browser asks the same questions.
struct KindInfo
    name::String              # its word in a `#%%` header, on the page and in the tools
    prose::Bool               # rendered as markdown
    interpolates::Bool        # `{{ }}` values join the graph and re-render
    evaluates::Bool           # Julia the engine runs: ▶, the run commands, a result, the checker
    runs_automatically::Bool  # brought up to date without being asked: on open, when restaled
    dependency_graph::Bool    # its source is analysed for reads and writes: a `needs=` target, a graph node
    refines_analysis::Bool    # `using`, macro and effect refinements of that analysis
    memoizes::Bool            # its results are cached, kept and lockable
    exports_figures::Bool     # its output counts as a figure, chart or asset in exports
    exports_source::Bool      # its source appears in exports as a code listing
    profilable::Bool
    debuggable::Bool
    run_tags::Bool            # takes `trace`, `nocache`, `volatile` and `resource`
    editable::Bool            # its source, tags and kind can be changed
end
_kind(name; prose = false, interpolates = false, evaluates = false, runs_automatically = false,
      dependency_graph = false, refines_analysis = false, memoizes = false, exports_figures = false,
      exports_source = false, profilable = false, debuggable = false, run_tags = false, editable = true) =
    KindInfo(name, prose, interpolates, evaluates, runs_automatically, dependency_graph, refines_analysis,
             memoizes, exports_figures, exports_source, profilable, debuggable, run_tags, editable)

# A tool cell's source is a recorded call that reaches outside the notebook, so it never runs on the
# reader's behalf and is not analysed: its bindings should not drive reactivity. A job cell reads and
# writes like a code cell, so it joins the graph, but its body runs once per unit, often on a cluster,
# so it is not memoized, profiled, debugged or tagged. A web cell's Julia is its `{{ }}` values.
const KIND_INFO = Dict{CellKind,KindInfo}(
    MARKDOWN => _kind("md"; prose = true, interpolates = true, runs_automatically = true),
    CODE     => _kind("code"; evaluates = true, runs_automatically = true, dependency_graph = true,
                      refines_analysis = true, memoizes = true, exports_figures = true, exports_source = true,
                      profilable = true, debuggable = true, run_tags = true),
    WEB      => _kind("web"; interpolates = true, evaluates = true, runs_automatically = true,
                      exports_figures = true),
    TOOL     => _kind("tool"; evaluates = true, exports_source = true, run_tags = true),
    JOB      => _kind("job"; evaluates = true, runs_automatically = true, dependency_graph = true,
                      exports_figures = true, exports_source = true),
    FOREIGN  => _kind("foreign"; editable = false),
)
# FOREIGN has no word of its own in a file: its header keeps the word the newer Slate wrote.
const _KIND_BY_NAME = Dict(info.name => k for (k, info) in KIND_INFO if k !== FOREIGN)

kind_info(k::CellKind) = KIND_INFO[k]
kind_name(k::CellKind) = KIND_INFO[k].name
"The kind a word names (`md`, `markdown`, `code`, …), or `nothing`."
kind_from_name(s::AbstractString) = s == "markdown" ? MARKDOWN : get(_KIND_BY_NAME, s, nothing)

is_prose(k::CellKind) = KIND_INFO[k].prose
interpolates(k::CellKind) = KIND_INFO[k].interpolates
evaluates(k::CellKind) = KIND_INFO[k].evaluates
runs_automatically(k::CellKind) = KIND_INFO[k].runs_automatically
in_dependency_graph(k::CellKind) = KIND_INFO[k].dependency_graph
refines_analysis(k::CellKind) = KIND_INFO[k].refines_analysis
memoizes(k::CellKind) = KIND_INFO[k].memoizes
exports_figures(k::CellKind) = KIND_INFO[k].exports_figures
exports_source(k::CellKind) = KIND_INFO[k].exports_source
profilable(k::CellKind) = KIND_INFO[k].profilable
debuggable(k::CellKind) = KIND_INFO[k].debuggable
takes_run_tags(k::CellKind) = KIND_INFO[k].run_tags
editable(k::CellKind) = KIND_INFO[k].editable
"Whether a cell of kind `k` shows anything: prose, or Julia that runs."
renders(k::CellKind) = is_prose(k) || evaluates(k)

"The kind table as the page reads it: kind name → its capabilities."
kind_table() = Dict(info.name => Dict(String(f) => getfield(info, f) for f in fieldnames(KindInfo) if f !== :name)
                    for info in values(KIND_INFO))

# Serialize control-strip columns back to the header grammar: single-control
# columns as bare names, multi-control columns as `[a,b,…]`, columns joined by `,`.
_controls_str(cols) = join((length(col) == 1 ? col[1] : "[" * join(col, ",") * "]" for col in cols), ",")

"Emit one cell as a header line plus its body."
function _cell_source(cell::Cell)
    if cell.kind === FOREIGN
        return isempty(cell.source) ? "#%% " * cell.header : "#%% " * cell.header * "\n" * cell.source
    end
    header = "#%% $(kind_name(cell.kind)) id=$(cell.id)"
    isempty(cell.controls) || (header *= " controls=" * _controls_str(cell.controls))
    # Known tags first (stable order), then any free-form ones (sorted); internal flags never emit.
    for t in _KNOWN_TAGS; (t in cell.flags) && (header *= " " * string(t)); end
    extra = sort!([string(f) for f in cell.flags if !(f in _INTERNAL_FLAGS) && !(f in _KNOWN_TAGS)])
    for t in extra; header *= " " * t; end
    isempty(cell.source) && return header
    body = cell.source
    # Markdown gets the runnable `@md\"\"\"…\"\"\"` skin, EXCEPT when the body itself contains `\"\"\"`
    # (which would break the triple-quoted literal) — that rare cell falls back to the bare form,
    # which still parses in the engine (just not standalone-runnable). `_unwrap_md` reads both.
    # Prose carrying LaTeX takes the `raw` variant so the file stays valid Julia (`_md_needs_raw`).
    if is_prose(cell.kind) && !occursin("\"\"\"", body)
        # A raw literal cannot END with a backslash — the trailing newline we add keeps it off the
        # closing quotes, so only a body that is entirely a backslash could still bite. Guard it.
        kw = (_md_needs_raw(body) && !endswith(body, '\\')) ? " raw" : ""
        body = "@md$(kw)\"\"\"\n" * body * "\n\"\"\""
    end
    return "$header\n$body"
end

"""
    serialize_report(report) -> String

Render a `Report` back to percent-cell source. Round-trips with `parse_report`:
`parse_report(serialize_report(r))` preserves each cell's id, kind, and source.
Cell *outputs* are deliberately not serialized (regenerated by eval) — clean diffs.
"""
# Just the cells (no footer) — the runnable notebook body, shared by `serialize_report`
# and the standalone-bundle export (which appends its own footer instead of the delta one).
serialize_cells(report::Report) =
    _PREAMBLE * "\n\n" * join((_cell_source(c) for c in report.cells), "\n\n") * "\n"

function serialize_report(report::Report)
    body = serialize_cells(report)
    # env footer FIRST (parse_env_footer breaks at the first close), then config, then the per-cell
    # scheduler options. Each parser scans from the first `Slate.` mark and stops at its own close,
    # so the order here only has to be stable — not any particular one.
    parts = filter(!isempty, [_render_env_footer(get(report.meta, "env", Dict{String,Any}[])),
                              _render_config_footer(report.meta),
                              _render_job_footer(get(report.meta, "jobopts", nothing)),
                              _render_findings_footer(report.meta)])
    append!(parts, get(report.meta, "foreign_footers", String[]))
    isempty(parts) && return body
    return body * "\n" * join(parts, "\n") * "\n"
end

# The footer blocks this Slate writes or carries. Any other `Slate.` block was written by a newer one:
# it is kept as written and goes back after the known footers when the notebook is saved.
const _KNOWN_FOOTERS = ("env", "config", "findings", "job", "sweep", "bundle", "preview", "memo")
function _foreign_footers(lines)
    out = String[]
    i = 1
    while i <= length(lines)
        m = match(r"^# ╔═╡ Slate\.([A-Za-z0-9_]+)", lines[i])
        if m !== nothing && !(m.captures[1] in _KNOWN_FOOTERS)
            j = something(findnext(l -> startswith(l, "# ╚═╡"), lines, i + 1), length(lines))
            push!(out, join(lines[i:j], "\n"))
            i = j + 1
        else
            i += 1
        end
    end
    return out
end

"Alias kept for callers that think in terms of a cell's raw text."
source_text(cell::Cell) = cell.source

include(joinpath(@__DIR__, "echarts.jl"))   # EChart (used by capture.jl)
include(joinpath(@__DIR__, "echarts_dsl.jl")) # echart(:line,…)/series DSL (shared with the worker)
include(joinpath(@__DIR__, "slate_look.jl")) # slate_theme()/use_slate_theme! — shared ECharts/Makie palette
include(joinpath(@__DIR__, "slide_figure.jl")) # slide_figure/callout!/slate_color — Makie figures that build on slides
include(joinpath(@__DIR__, "animation.jl")) # animate(frames;…) → Animation (used by capture.jl; shared)
include(joinpath(@__DIR__, "reactive.jl"))  # reactive/@onclick/pause async primitives (shared)
include(joinpath(@__DIR__, "worker_debug.jl")) # cell stepper (shared with the worker)
include(joinpath(@__DIR__, "profile.jl"))      # cell profiler (shared with the worker)
include(joinpath(@__DIR__, "tables.jl"))    # SlateTable / slate_table (used by capture.jl)
include(joinpath(@__DIR__, "tools.jl"))     # slate_tool / @tool / slate_tools — gate tool calls as cell values
include(joinpath(@__DIR__, "agent_tools.jl")) # @agent_tool — a function a notebook offers agents as a tool
include(joinpath(@__DIR__, "slate_matrix.jl")) # slate_matrix — auto-render for AbstractMatrix (used by capture.jl)
include(joinpath(@__DIR__, "trace.jl"))     # @trace / SlateTrace inline value tracing (engine + worker)
include(joinpath(@__DIR__, "paged.jl"))     # PagedProvider / SlatePagedTable / slate_query
include(joinpath(@__DIR__, "widgets.jl"))   # shared @bind widgets + namespace contract (engine + worker)
include(joinpath(@__DIR__, "docharvest.jl")) # shared docstring harvest for semantic docs search
include(joinpath(@__DIR__, "termcook.jl"))  # cook_terminal — replay \r/cursor redraws (used by capture.jl)
include(joinpath(@__DIR__, "record_display.jl")) # record_html — a NamedTuple value as a grid of fields (used by capture.jl)
include(joinpath(@__DIR__, "record_source.jl")) # record_field_range — where a record field came from in the cell source
include(joinpath(@__DIR__, "celldefs.jl"))  # what a cell defines, and taking it back (engine + worker)
include(joinpath(@__DIR__, "capture.jl"))   # shared run_capture (engine + worker)
include(joinpath(@__DIR__, "pkg_ops.jl"))   # shared package add/update/rm specs (engine + worker)
include(joinpath(@__DIR__, "format.jl"))    # _format_cell — server-side table cell renderer (JS mirror: fmtCell)
include(joinpath(@__DIR__, "completion.jl")) # shared REPLCompletions (engine + worker)
include(joinpath(@__DIR__, "macroexpand.jl")) # shared cell macro-expansion (engine + worker)
include(joinpath(@__DIR__, "graphics_detect.jl")) # Makie graphics/theme cell detection (deps + scheduler)
include(joinpath(@__DIR__, "prepare.jl"))   # PrepareTracker — classify precompile output (shared w/ worker; used by the remote bring-up banner)
# The batch fabric, so the in-process kernel's namespace matches the worker's. `_populate_notebook_ns!`
# injects `@sweep` from whichever of the two loaded it; the two namespaces are not allowed to drift.
include(joinpath(@__DIR__, "sweep.jl"))
include(joinpath(@__DIR__, "eval.jl"))
include(joinpath(@__DIR__, "deps.jl"))
include(joinpath(@__DIR__, "bind.jl"))
include(joinpath(@__DIR__, "defname.jl"))       # def-name extractor + source-tree digest (envprep's `env_source_fingerprint` needs it)
include(joinpath(@__DIR__, "envprep.jl"))       # shared notebook-env prep policy (seed/dev-path/staleness; engine + worker + remote)
include(joinpath(@__DIR__, "clocktrack.jl"))    # ClockTrack — worker↔hub clock delta, tracked not synced
include(joinpath(@__DIR__, "framepool.jl"))     # FramePool — reused buffers for received emit frames
include(joinpath(@__DIR__, "emitchannel.jl"))   # EmitClient — a worker's `slate_emit` on a socket pair of its own
include(joinpath(@__DIR__, "gate_kernel.jl"))   # GateKernel (used when Main.Kaimon present)
include(joinpath(@__DIR__, "remote.jl"))        # RunTarget + remote worker (provision/sync/CURVE); uses gate_kernel helpers
include(joinpath(@__DIR__, "region_prepare.jl"))  # preparing a region: site setup + node check, kept in Region.readiness
include(joinpath(@__DIR__, "clusters.jl"))      # named compute targets, kept with the machines (not per notebook); needs remote.jl's _slate_config_dir
include(joinpath(@__DIR__, "machines.jl"))      # a machine (a clusters.json entry) and what preparing found on its host
include(joinpath(@__DIR__, "batch_prepare.jl")) # preparing a machine for a project's sweeps: one test task first
include(joinpath(@__DIR__, "peer_mesh.jl"))     # friend-group SSH mesh (introduce/teardown/peer_plan) for the :ssh blob bridge

end # module ReportEngine
