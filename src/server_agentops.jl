# Part of the NotebookServer submodule — included by server.jl (which holds the module
# header: imports/exports, the LiveNotebook struct). Names here resolve in NotebookServer.

# ── Structural ops (add / delete / move / change type) ───────────────────────

function _gen_id(report::Report)
    existing = Set(c.id for c in report.cells)
    while true
        id = string(hash(time_ns()) % 0xffffff; base = 16, pad = 6)
        id in existing || return id
    end
end

# Push a cell's CURRENT (pre-eval) state to the browser as a targeted `cellpre:` upsert, so an
# agent add/edit is VISIBLE — the new source, marked stale — BEFORE its (possibly long) eval
# finishes. Without it the browser only learns the change from the post-eval version bump
# (`celldone:`/`patchCells` can only UPDATE an existing cell, never insert one; and an edit's
# new source isn't shown until the run ends). A targeted event — not a version bump — is used on
# purpose: a mid-eval `GET /api/state` runs `sync_from_file!`, and the change isn't on disk yet,
# so it would roll back. The browser inserts (add) or replaces in place (edit) by cell id.
function _announce_cell!(nb::LiveNotebook, idx::Int)
    (1 <= idx <= length(nb.report.cells)) || return nb
    try
        bindref, hostednames = _bind_index(nb.report)
        bibctx = _bib_link_ctx(nb)
        figidx = figure_index(nb.report)
        _broadcast(nb, "cellpre:" * JSON.json(Dict(
            "index" => idx - 1,                         # browser cells[] is 0-based
            "cell" => cell_json(nb.report.cells[idx], bindref, hostednames; nbid = nb.id, bibctx = bibctx, figidx = figidx, report = nb.report))))
    catch
    end
    return nb
end

# A structural change at index `idx` reorders state, so conservatively restale everything from
# there on, recompute, and persist. `announce` shows the cell at `idx` (stale) before eval.
function _commit_structure!(nb::LiveNotebook, idx::Int; announce::Bool = false, run::Bool = true)
    # Hold nb.lock around deps + restale + persist: with async eval the runner / set_bind! hold the
    # lock intermittently, so this must serialize against them (else the persist races and is lost,
    # like the edit_cell! bug). Reentrant — the agent structural paths already hold nb.lock.
    lock(nb.lock) do
        build_dependencies!(nb.report)
        for (i, c) in enumerate(nb.report.cells)
            i >= idx && ReportEngine.restale!(c)
        end
        announce && _announce_cell!(nb, idx)
        run && _eval!(nb)                # kick the async runner (non-blocking; safe inside the lock)
        _persist!(nb)
        _autoindex!(nb)                  # added/edited cell may introduce a new `using`
    end
    return nb
end

# Structural commit for reorder / add / delete. Rebuilds the dependency graph (cheap — the per-cell
# analysis is memoized) and re-evaluates ONLY the cells whose dependency set actually CHANGED, plus
# their transitive dependents. For a pure move, an empty-cell insert, or a leaf delete nothing
# changes → no re-evaluation at all (instant). This replaces the old `_commit_structure!` path that
# restaled everything by POSITION and re-ran the whole notebook on every click.
function _commit_reorder!(nb::LiveNotebook)
    lock(nb.lock) do                     # serialize deps + restale + persist vs the async runner (reentrant)
        old = Dict{String,Set{String}}(c.id => copy(c.deps) for c in nb.report.cells)
        build_dependencies!(nb.report)
        changed = Set{String}(c.id for c in nb.report.cells if get(old, c.id, nothing) != c.deps)
        if !isempty(changed)
            restale = dependents_of(nb.report, changed)   # the changed cells + everything downstream
            for c in nb.report.cells
                c.id in restale && ReportEngine.restale!(c)
            end
            _eval!(nb)                   # kick the async runner (non-blocking; safe inside the lock)
            _autoindex!(nb)
        end
        _persist!(nb)
    end
    return nb
end

_index_of(cells, id) = findfirst(c -> c.id == id, cells)

# A kind word from a tool or the page ("md", "web", "tool", "job", "code") → CellKind; code when unrecognised.
_cellkind(k::AbstractString) = something(kind_from_name(k), CODE)

# A new cell starts empty, except where the KIND itself implies a shape. A job cell's whole point
# is the `@sweep` call — starting it blank would make the reader work out the skeleton from docs
# before they can do anything, and there is exactly one right skeleton.
_new_cell_source(k::CellKind) = k === JOB ? """
    # Where this runs: pick a cluster with ⎈ above (or pass a target as the second argument).
    @sweep(paramgrid(x = 1:10)) do p
        p.x^2
    end""" : ""

function add_cell!(nb::LiveNotebook, after_id::AbstractString, kind::AbstractString; before::Bool = false)
    nid = _gen_id(nb.report)                          # generated up front so the undo label can name it
    _snapshot!(nb; label = "add $nid")
    cells = nb.report.cells
    i = isempty(after_id) ? length(cells) : something(_index_of(cells, after_id), length(cells))
    cell = Cell(nid, _cellkind(kind), _new_cell_source(_cellkind(kind)))
    ReportEngine.mark_fresh!(cell)                    # empty cell: nothing to run (don't show it stale)
    pos = before ? max(1, i) : i + 1                 # insert above (at `i`) or below the reference
    insert!(cells, pos, cell)
    _commit_reorder!(nb)                             # empty cell defines nothing → no restale/re-eval
    return cell.id
end

# ── Build-floor + version-CAS (multi-agent write safety) ─────────────────────
# The safety layer Slate owns so several agents can drive ONE notebook without
# clobbering each other (MULTIAGENT.md §3). Two composable mechanisms, both opt-in
# so the solo-agent path is completely unaffected (it never takes the floor):
#
#   • Build-floor: a notebook-scoped lease keyed by the holder's CALLER SESSION ID
#     (KaimonGate.current_caller — the invoking agent's Mcp-Session-Id). While held,
#     only that same caller may commit; every edit carries the caller implicitly, so
#     the model threads NO token and can't lock itself out. "One voice at a time" for
#     ANY agent. Auto-expires after FLOOR_TTL idle so a crashed holder can't deadlock.
#   • Version-CAS: when NO floor is held, a mutation may carry the `nb.version` it was
#     decided against; we reject if the notebook has moved since (lost-update guard).
#
# Floor state lives in a module-level map (not an AgentSession/LiveNotebook field) so
# it's Revise-friendly. Lock order is always nb.lock → _FLOOR_LOCK (never inverted).
mutable struct FloorLease
    holder::String          # the holder's caller session id (KaimonGate.current_caller / Mcp-Session-Id)
    acquired_at::Float64
    renewed_at::Float64
end
const _NB_FLOOR = Dict{String,FloorLease}()   # notebook id → current lease
const _FLOOR_LOCK = ReentrantLock()
const FLOOR_TTL = 180.0                        # seconds of idleness before a lease is reclaimable

# Current live lease for `nb`, or nothing (reclaiming an expired one in passing).
function _live_floor(nb::LiveNotebook)
    lock(_FLOOR_LOCK) do
        l = get(_NB_FLOOR, nb.id, nothing)
        l === nothing && return nothing
        if time() - l.renewed_at > FLOOR_TTL
            delete!(_NB_FLOOR, nb.id)
            return nothing
        end
        return l
    end
end

# Grant (or re-grant to the same caller) the floor → (true, ""), or (false, why). The
# holder IS the caller's session id, so no token is minted/threaded — the same caller's
# later edits match implicitly.
function acquire_floor!(nb::LiveNotebook, holder::AbstractString)
    isempty(holder) && return (false, "no agent session — the floor can't be claimed by an unidentified caller")
    lock(_FLOOR_LOCK) do
        l = get(_NB_FLOOR, nb.id, nothing)
        if l !== nothing && time() - l.renewed_at <= FLOOR_TTL && l.holder != String(holder)
            return (false, "held by '$(l.holder)' (≈$(round(Int, time() - l.acquired_at))s ago)")
        end
        _NB_FLOOR[nb.id] = FloorLease(String(holder), time(), time())
        return (true, "")
    end
end

# Keep a held lease alive across a multi-op transaction (called after each commit by its holder).
function _renew_floor!(nb::LiveNotebook, caller::AbstractString)
    isempty(caller) && return
    lock(_FLOOR_LOCK) do
        l = get(_NB_FLOOR, nb.id, nothing)
        l !== nothing && l.holder == String(caller) && (l.renewed_at = time())
    end
end

# Release a held lease (only its holder can). Returns true if released.
function release_floor!(nb::LiveNotebook, caller::AbstractString)
    isempty(caller) && return false
    lock(_FLOOR_LOCK) do
        l = get(_NB_FLOOR, nb.id, nothing)
        (l !== nothing && l.holder == String(caller)) || return false
        delete!(_NB_FLOOR, nb.id)
        return true
    end
end

# Human-readable floor state for the read digest.
function floor_status(nb::LiveNotebook)
    l = _live_floor(nb)
    l === nothing ? "free" : "🔒 held by '$(l.holder)' (≈$(round(Int, time() - l.acquired_at))s)"
end

# Gate one agent commit. Returns nothing to proceed, or a rejection string (the op
# must NOT mutate). Call inside `nb.lock`. `caller` is the invoking agent's session id
# (KaimonGate.current_caller). If the floor is held by ANOTHER caller the op is rejected;
# its own holder (or a free floor) proceeds. A floor holder skips version-CAS (exclusivity
# guarantees freshness); a free floor still honors the optional version check, which catches
# a lost update against an external (or sessionless) commit.
function _guard_commit(nb::LiveNotebook; caller::AbstractString = "", expected_version::Int = -1)
    l = _live_floor(nb)
    if l !== nothing
        (!isempty(caller) && l.holder == String(caller)) && return nothing      # you hold the floor
        return "⛔ build-floor held by another agent ('$(l.holder)') — your change was NOT applied. Wait for it to release / expire, or coordinate."
    end
    if expected_version >= 0 && expected_version != nb.version
        return "⚠ stale write REJECTED — you decided against v$(expected_version) but the notebook is now at v$(nb.version). Nothing was applied; re-read (slate.read) and retry.\n\n" * notebook_digest(nb)
    end
    return nothing
end

# ── Agent cell operations (the incremental-build tool surface) ───────────────
# Cell-level ops the agent drives via `slate.*`: each mutates the live notebook,
# runs the affected cell, pushes the change to open browser tabs, and returns a
# compact TEXT result so the agent works in a tight read→add→run→observe loop —
# the cure for "compose everything in the head, then dump one big Edit."

# A compact fixed-width TEXT rendering of a captured interactive table (its wire dict form —
# "columns"/"rows"/"opts"), so an agent that VIEWS a table cell sees the actual data instead of a
# bare "[rendered: table]". The browser still gets the full sortable table; this caps the rows/cols
# it prints and notes what was elided (never a silent cap).
function _table_text(t; maxrows::Int = 20, maxcols::Int = 20, maxcolw::Int = 28)
    t isa AbstractDict || return "[rendered: table]"
    cols = String[c isa AbstractDict ? string(get(c, "name", "")) : string(c) for c in get(t, "columns", Any[])]
    rows = get(t, "rows", Any[])
    opts = get(t, "opts", Dict{String,Any}())
    (isempty(cols) && isempty(rows)) && return "(empty table)"
    nrows_total = Int(get(opts, "nrows", length(rows)))
    ncols_total = Int(get(opts, "ncols", length(cols)))
    showcols = length(cols) > maxcols ? cols[1:maxcols] : cols
    elidedcols = length(cols) - length(showcols)
    trunc1(x) = (s = x === nothing ? "" : string(x); textwidth(s) > maxcolw ? first(s, maxcolw - 1) * "…" : s)
    header = String[showcols...]; elidedcols > 0 && push!(header, "…")
    grid = Vector{Vector{String}}([header])
    for r in rows[1:min(maxrows, length(rows))]
        vals = String[trunc1(i <= length(r) ? r[i] : nothing) for i in 1:length(showcols)]
        elidedcols > 0 && push!(vals, "…")
        push!(grid, vals)
    end
    ncol = length(header)
    w = Int[maximum(row -> textwidth(row[j]), grid) for j in 1:ncol]
    line(row) = rstrip(join((rpad(row[j], w[j]) for j in 1:ncol), "  "))
    io = IOBuffer()
    println(io, line(grid[1]))
    println(io, join(("─"^w[j] for j in 1:ncol), "  "))
    for i in 2:length(grid); println(io, line(grid[i])); end
    shown = length(grid) - 1
    notes = String[]
    shown < nrows_total  && push!(notes, "$(shown) of $(nrows_total) rows")
    elidedcols > 0       && push!(notes, "$(length(showcols)) of $(ncols_total) cols")
    isempty(notes) || println(io, "… showing ", join(notes, ", "))
    return rstrip(String(take!(io)))
end

# Compact text of a cell's result for the agent: the value/stdout, or the error,
# plus a note that rich output (image/chart) rendered (the agent can't see the
# pixels here, but knows it worked); tables are rendered as text so their data IS visible.
#
# A waiting cell has no result yet, whatever an earlier run left in its output, so the text says
# what it waits for.
# The words match the page's (`BLOCKED_TEXT` in view.js).
const _WAIT_TEXT = Dict(WAIT_QUEUED => "queued for a node", WAIT_NOT_SIGNED_IN => "waiting for a sign-in",
                        WAIT_CONNECTING => "connecting", WAIT_NOT_REQUESTED => "run it to request a node",
                        WAIT_NEEDS_PREPARE => "the region needs a prepare", WAIT_PREPARING => "preparing the region")
# Why a region has no kernel to give yet, for a tool that wanted one.
_region_wait_text(e::RegionWaiting) =
    "the $(e.region) region's worker is not ready: " * get(_WAIT_TEXT, e.why, replace(e.why, '_' => ' ')) *
    (isempty(e.host) ? "" : " ($(e.host))")

function _cell_result_text(c::Cell)
    if c.state == BLOCKED
        # A locked wait names a cell, not a machine: the locked cell whose ▶ ends it.
        c.blocked == WAIT_LOCKED &&
            return (isempty(c.blocked_host) || c.blocked_host == c.id) ? "(locked; run it to compute)" :
                   "(waits on locked cell $(c.blocked_host); `run_locked=true` computes it too)"
        c.blocked == WAIT_UPSTREAM_STOPPED &&
            return "(waits on $(c.blocked_host), which was stopped; running $(c.blocked_host) runs this too)"
        why = get(_WAIT_TEXT, c.blocked, replace(c.blocked, '_' => ' '))
        return "(" * why * (isempty(c.blocked_host) ? "" : " on " * c.blocked_host) * ")"
    end
    o = c.output
    return o === nothing ? "(not run)" : _output_result_text(o)
end
# The agent-facing text for a captured eval result — shared by cells and out-of-band (scratch) evals.
#
# Colour is STRIPPED here and only here. Captured output carries SGR now (the page renders it as
# spans), but an agent reading a tool result gets nothing from `\e[1;31m` except tokens spent on it —
# and a coloured stacktrace is markedly harder to read as plain text. Escape codes never survive into
# an agent's view; the browser's copy is untouched.
function _output_result_text(o)
    o.exception === nothing ||
        return ReportEngine.strip_sgr("ERROR: " * o.exception *
                                      (o.backtrace === nothing ? "" : "\n" * first(o.backtrace, 800)))
    parts = String[]
    isempty(rstrip(o.stdout)) || push!(parts, rstrip(o.stdout))
    isempty(o.value_repr) || push!(parts, o.value_repr)
    rich = String[]
    isempty(o.display) || push!(rich, join(unique(ch.mime for ch in o.display), "+"))
    isempty(o.echarts) || push!(rich, "echart")
    isempty(rich) || push!(parts, "[rendered: " * join(rich, ", ") * "]")
    for t in o.tables      # a table's DATA is text-renderable — show it (the agent can't see the widget)
        push!(parts, _table_text(t))
    end
    txt = rstrip(ReportEngine.strip_sgr(join(parts, "\n")))
    return isempty(txt) ? "(ok — no value)" : txt
end

# The notebook as the agent should see it: each cell's id, kind, state, source,
# and (for code) its result.
# ── Read tokens for delta reads ──────────────────────────────────────────────
# Each digest returns a short STATE TOKEN and remembers the per-cell content hashes behind it, so a
# later read with `delta_since=<token>` reports only what changed (added / edited / removed) instead
# of the whole notebook. In-memory + bounded; an unknown/evicted token falls back to a full read.
const _READTOK = Dict{String,Tuple{Vector{String},Dict{String,String}}}()   # "nbid|token" → (cell order, id→hash)
const _READTOK_LOCK = ReentrantLock()
# A cell's content hash for delta detection — source AND result/state, so a re-run (new output) counts.
_cell_state_hash(c::Cell) = string(hash((c.kind, c.source,
                                         evaluates(c.kind) ? _cell_result_text(c) : "", shown_state(c))); base = 16)
function _read_token!(nbid, order, hashes)
    tok = string(hash(join((string(id, ':', hashes[id]) for id in order), '\n')); base = 16)[1:12]
    lock(_READTOK_LOCK) do
        length(_READTOK) > 400 && empty!(_READTOK)
        _READTOK[string(nbid, '|', tok)] = (copy(order), copy(hashes))
    end
    return tok
end
_read_token_get(nbid, tok) = lock(_READTOK_LOCK) do; get(_READTOK, string(nbid, '|', String(tok)), nothing); end

_trunc(s, n::Int) = (t = String(s); length(t) <= n ? t : first(t, n) * "…")

# FULL content of a cell — source + result.
function _print_cell!(io::IO, c::Cell)
    print(io, "\n\n### id=", c.id, "  [", kind_name(c.kind), ", ",
          lowercase(string(shown_state(c))), "]\n")
    print(io, rstrip(c.source))
    evaluates(c.kind) &&
        print(io, "\n→ ", replace(_cell_result_text(c), "\n" => "\n  "))
end

# ONE compact line per cell — the high-signal map (id, kind, state, defined names, a 1-line result /
# the md heading). Keeps a big notebook's read small; the agent drills into specific cells from here.
function _outline_cell!(io::IO, c::Cell)
    print(io, "\nid=", rpad(c.id, 16), " [", kind_name(c.kind), ",",
          lowercase(string(shown_state(c))), "]")
    tags = sort!(String[string(f) for f in c.flags if f !== :opaque])   # user tags (not the inferred :opaque)
    isempty(tags) || print(io, " {", join(tags, " "), "}")
    if is_prose(c.kind)
        # The heading (first non-blank line) plus, when that's a heading, the first body sentence —
        # a touch more context than a bare title.
        head = ""; body = ""
        for ln in split(c.source, '\n')
            s = strip(ln); isempty(s) && continue
            if isempty(head)
                head = s; startswith(head, "#") || break        # prose cell → just its first line
            elseif !startswith(s, "#")
                body = s; break
            end
        end
        isempty(head) || print(io, "  ", _trunc(head, 80))
        isempty(body) || print(io, " — ", _trunc(body, 70))
    else
        defs = sort!(String[string(w) for w in cell_definitions(c)])
        isempty(defs) || print(io, "  defines: ", _trunc(join(defs, ", "), 70))
        print(io, "  (", count(==('\n'), c.source) + 1, "L)")
        r = strip(_cell_result_text(c))
        isempty(r) || print(io, "  → ", _trunc(replace(r, "\n" => " "), 80))
    end
end

# Three modes (one tool):
#   default        → compact OUTLINE (one line per cell) — token-cheap map of a big notebook.
#   cells="a,b"    → FULL source+output of just those cells.
#   delta_since=t  → only the cells added/edited/removed since token `t` (else a full read).
# Every read ends by handing back the CURRENT state token (for the next delta).
function notebook_digest(nb::LiveNotebook; delta_since::AbstractString = "", cells::AbstractString = "")
    lock(nb.lock) do
        allc = nb.report.cells
        order = String[c.id for c in allc]
        hashes = Dict{String,String}(c.id => _cell_state_hash(c) for c in allc)
        token = _read_token!(nb.id, order, hashes)
        io = IOBuffer()
        print(io, "Notebook '", nb.id, "' — ", abspath(nb.path), " — ", length(allc),
              " cell(s) — v", nb.version, " — state=", token, " — build-floor: ", floor_status(nb))
        # explicit cell list → full content of those cells
        wanted = String[strip(x) for x in split(cells, r"[,\s]+") if !isempty(strip(x))]
        if !isempty(wanted)
            print(io, "\nFull content of ", length(wanted), " cell(s):")
            for id in wanted
                i = _index_of(allc, id)
                i === nothing ? print(io, "\n\n### id=", id, "  (no such cell)") : _print_cell!(io, allc[i])
            end
            return String(take!(io))
        end
        # delta since a prior token → only the changed cells (full)
        prev = isempty(delta_since) ? nothing : _read_token_get(nb.id, delta_since)
        if prev !== nothing
            porder, phash = prev
            cset = Set(order); changed = 0
            removed = String[id for id in porder if !(id in cset)]
            print(io, "\nChanges since ", delta_since, ":")
            for c in allc
                old = get(phash, c.id, nothing)
                status = old === nothing ? "ADDED" : (old != hashes[c.id] ? "CHANGED" : "")
                isempty(status) && continue
                changed += 1
                print(io, "\n\n[", status, "]")
                _print_cell!(io, c)
            end
            isempty(removed) || print(io, "\n\n[REMOVED] ", join(removed, ", "))
            (changed == 0 && isempty(removed)) && print(io, "\n\n(no changes since ", delta_since, ")")
            return String(take!(io))
        end
        # default → compact outline
        isempty(delta_since) || print(io, "\n(delta token unknown/expired — full outline)")
        print(io, "\nOUTLINE (one line per cell). Full source+output: slate_read(cells=\"id1,id2\"). ",
              "Catch up after edits: slate_read(delta_since=\"", token, "\").")
        for c in allc
            _outline_cell!(io, c)
        end
        return String(take!(io))
    end
end

# Push an agent-driven change to open browser tabs (the watcher won't — our own
# file write is canonical, so it doesn't echo back as an external change).
_agent_push!(nb::LiveNotebook) = (nb.version += 1; _broadcast(nb, string(nb.version)))

_cell_exists(nb, id) = _index_of(nb.report.cells, id) !== nothing
_cell_editable(nb, id) = (i = _index_of(nb.report.cells, id); i === nothing || editable(nb.report.cells[i].kind))

# Coarse relative age for a history timestamp (no Dates dep).
function _ago(ts)
    s = max(0, round(Int, time() - Float64(ts)))
    s < 60 ? "$(s)s ago" : s < 3600 ? "$(s ÷ 60)m ago" : s < 86400 ? "$(s ÷ 3600)h ago" : "$(s ÷ 86400)d ago"
end

# Per-cell edit history from the time machine: each recorded version where THIS cell's source
# changed, newest first (version / age / origin / diff-label). Cheap — the per-entry delta IS
# the per-cell change index (an entry lists the cell only when it changed), so no full-source
# retrieval. `[]` if history is unavailable.
function _cell_history(doc::SlateHistory.Doc, cellid::AbstractString; limit::Int = 12)
    es = try; SlateHistory.entries(doc); catch; return String[]; end
    out = String[]; present = false
    for e in es
        touched = any(cd -> string(get(cd, "id", "")) == cellid, get(e, "chg", Any[]))
        gone = !touched && any(id -> string(id) == cellid, get(e, "del", Any[]))
        (touched || gone) || continue
        status = gone ? "absent" : (present ? "edited" : "created")
        lbl = string(get(e, "label", "")); src = string(get(e, "source", ""))
        push!(out, string("v", get(e, "seq", "?"), "  ", _ago(get(e, "ts", time())), "  ", status,
                          isempty(src) ? "" : "  [$src]", isempty(lbl) ? "" : "  ($lbl)"))
        present = !gone
    end
    return first(reverse(out), limit)
end

"""
    cell_inspect(nb, cellid) -> String

Everything about one cell for the agent's build loop: state (kind/state/deps/reads/writes/
duration/flags), source, the canonical result, and the cell's edit history. The live rendered
DOM + optional raster come from the open browser via a separate path (see `slate.inspect`).
"""
function cell_inspect(nb::LiveNotebook, cellid::AbstractString)
    # Build the canonical text under the lock; do the (blocking) live-browser capture OUTSIDE it.
    text = lock(nb.lock) do
        idx = _index_of(nb.report.cells, cellid)
        idx === nothing && return nothing
        c = nb.report.cells[idx]
        io = IOBuffer()
        println(io, "Cell '", c.id, "' in '", nb.id, "' — ", kind_name(c.kind), ", ",
                lowercase(string(shown_state(c))),
                " — position ", idx, "/", length(nb.report.cells), " — v", nb.version)
        if in_dependency_graph(c.kind)
            isempty(c.reads)  || println(io, "reads:    ", join(sort(string.(collect(c.reads))), ", "))
            let defs = cell_definitions(c)
                isempty(defs)      || println(io, "writes:   ", join(sort(string.(collect(defs))), ", "))
            end
            isempty(c.mutates) || println(io, "mutates:  ", join(sort(string.(collect(c.mutates))), ", "))
            isempty(c.deps)   || println(io, "deps:     ", join(sort(collect(c.deps)), ", "))
            o = c.output
            (o !== nothing && o.duration_ms > 0) && println(io, "duration: ", round(o.duration_ms; digits = 2), " ms")
        end
        isempty(c.flags) || println(io, "flags:    ", join(sort(string.(collect(c.flags))), ", "))
        println(io, "\n--- source ---\n", rstrip(c.source))
        evaluates(c.kind) && println(io, "\n--- result ---\n", _cell_result_text(c))
        h = _cell_history(nbdoc(nb), cellid)
        isempty(h) || println(io, "\n--- history (newest first) ---\n", join(h, "\n"))
        return String(take!(io))
    end
    text === nothing && return "No cell '$cellid' in '$(nb.id)'. Use slate.read to list cells."
    # Live capture from the open browser (rendered DOM + console + raster), best-effort: appends
    # nothing when no tab is open or it doesn't answer in time, so this never blocks the build loop.
    cap = request_live_inspect(nb, cellid)
    cap === nothing || (text *= _format_live_capture(cap))
    # Point the agent at the image tool whenever the cell has a viewable figure — a native ECharts
    # canvas / CairoMakie raster, or a DOM raster for a figureless cell (all via cell_image).
    cell_image(nb, cellid) === nothing || (text *= "\n(this cell renders a figure — see it with slate.view)")
    return text
end
function _result_of(nb, id)
    i = _index_of(nb.report.cells, id)
    i === nothing ? "(cell $id not found)" : _cell_result_text(nb.report.cells[i])
end

"""
    agent_scratch_eval!(nb, source; ephemeral=false, memo_key="", memo_names=(), memo_threshold=0)

Run `source` in the notebook's LIVE kernel and return its captured output as agent text —
WITHOUT creating a cell or writing the `.jl`. A throwaway diagnostic scratchpad: one-off checks
against the notebook's state that would only litter the notebook as cells. It shares the kernel
namespace (a bare `x = …` leaks, like a REPL), so `ephemeral=true` wraps the code in a `let`
(a child scope whose bindings are discarded) for pure read-only pokes. Serialised with cell runs
via the notebook's eval mutex, so it never races a parallel batch. `memo_*` mirror the cell memo
options for parity with the low-level worker eval.
"""
# ── Scratchpad cells ────────────────────────────────────────────────────────────────────────────
# slate.eval runs surface as VISIBLE, in-memory scratch cells (never in report.cells, so never in the
# dep graph, the `.jl`, or an export). A bounded ring keeps the most recent N; each run pushes the cell
# RUNNING, then updates it FRESH/ERRORED — streamed to the browser's Scratchpad panel over SSE.
const _SCRATCH_MAX = 24
const _SCRATCH_CELL_SEQ = Threads.Atomic{Int}(0)
_scratch_id() = "scratch:" * string(Threads.atomic_add!(_SCRATCH_CELL_SEQ, 1) + 1)
# When each scratch run started, epoch milliseconds, keyed by scratch cell id. The panel shows it as
# "2m ago", which needs a real instant rather than the browser's arrival time: a reader who reloads
# would otherwise see a panel full of evals that all claim to have just happened. Kept beside the ring
# rather than on `Cell`, which is the DOCUMENT model and has no business carrying panel chrome.
const _SCRATCH_TS = Dict{String,Float64}()
scratch_started_at(id::AbstractString) = get(_SCRATCH_TS, String(id), 0.0)
# `cell_json` + the timestamp, for both paths that put a scratch row on screen (the live stream and
# the seed in `state_json`), so a reloaded panel reads the same as a live one.
function scratch_cell_json(cell::Cell)
    d = cell_json(cell)
    ts = scratch_started_at(cell.id)
    ts > 0 && (d["ranAt"] = ts)
    return d
end
_broadcast_scratch(nb::LiveNotebook, cell::Cell) =
    (try; _broadcast(nb, "scratch:" * JSON.json(scratch_cell_json(cell))); catch; end; nothing)
function _push_scratch!(nb::LiveNotebook, cell::Cell)
    lock(nb.lock) do
        get!(_SCRATCH_TS, cell.id, time() * 1000)   # first push wins: when the run STARTED, not when it finished
        push!(nb.scratch, cell)
        if length(nb.scratch) > _SCRATCH_MAX
            for c in nb.scratch[1:(length(nb.scratch) - _SCRATCH_MAX)]; delete!(_SCRATCH_TS, c.id); end
            deleteat!(nb.scratch, 1:(length(nb.scratch) - _SCRATCH_MAX))
        end
    end
    _broadcast_scratch(nb, cell)
    return cell
end
"Empty the notebook's scratchpad and tell the browser to clear its panel."
function clear_scratch!(nb::LiveNotebook)
    lock(nb.lock) do
        for c in nb.scratch; delete!(_SCRATCH_TS, c.id); end
        empty!(nb.scratch)
    end
    try; _broadcast(nb, "scratchclear:"); catch; end
    return nothing
end

function agent_scratch_eval!(nb::LiveNotebook, source::AbstractString;
                             ephemeral::Bool = false, region::AbstractString = "", memo_key::AbstractString = "",
                             memo_names = String[], memo_threshold::Real = 0.0)
    src = ephemeral ? "let\n" * String(source) * "\nend" : String(source)
    memo = isempty(memo_key) ? nothing :
        (; key = String(memo_key), names = collect(String, memo_names), threshold = Float64(memo_threshold))
    cell = Cell(_scratch_id(), CODE, String(source))   # display the ORIGINAL source, not the let-wrap
    run = ReportEngine.begin_run!(cell)                 # shown running in the panel until it settles
    _push_scratch!(nb, cell)                            # surface it immediately (running) in the panel
    out = try
        lock(_eval_mutex(nb)) do
            ReportEngine.eval_capture(_side_kernel!(nb, region), nb.report, src, "scratch", memo; region = region)
        end
    catch e
        why = e isa RegionWaiting ? _region_wait_text(e) : first(sprint(showerror, e), 300)
        ReportEngine.CellOutput("", ReportEngine.MimeChunk[], Any[], Any[], ReportEngine.BindSpec[], "", why, nothing, 0.0)
    end
    ReportEngine.end_run!(cell, run)
    ReportEngine.mark_result!(cell, out)
    _broadcast_scratch(nb, cell)                        # push the finished cell (result / error)
    return _output_result_text(out)
end

# ── Background scratch-eval jobs ─────────────────────────────────────────────────────────────────
# A slate.eval that outruns the grace window is promoted to a background JOB (mirrors the gate `ex`
# tool): the tool call returns a job id instead of blocking to the 300s session-tool cap, the eval
# keeps computing on the worker, and the agent polls `slate.check_eval`. In-memory only — jobs are
# lost on a worker/extension restart (scratch is throwaway by design).
struct ScratchJob
    id::String
    nb::String                            # notebook id (for future per-notebook listing)
    started::Float64
    kind::String                          # the tool that started it ("slate.eval", "slate.run", …)
    caller::String                        # the agent session told when it finishes ("" = nobody)
    task::Task
    result::Ref{Union{Nothing,String}}    # filled by the task when the work finishes
    done::Threads.Atomic{Bool}            # set after `result`, so a reader seeing it sees the result
    failed::Threads.Atomic{Bool}          # the work threw
    promoted::Threads.Atomic{Bool}        # handed back as a job id (finishing in the grace window isn't)
    noticed::Threads.Atomic{Bool}         # the caller has been told it finished
end
const _SCRATCH_JOBS = Dict{String,ScratchJob}()
const _SCRATCH_LOCK = ReentrantLock()
const _SCRATCH_SEQ = Threads.Atomic{Int}(0)
_new_scratch_id() = "sj" * string(Threads.atomic_add!(_SCRATCH_SEQ, 1) + 1)
# Grace window before a slow scratch eval is handed back as a job id (overridable). Well under the
# 300s session-tool cap that was truncating long evals.
_scratch_grace() = something(tryparse(Float64, get(ENV, "KAIMONSLATE_SCRATCH_GRACE", "")), 30.0)

# Telling an agent its job finished. The tool host sets this when its gate can deliver notices
# (`set_job_notices!`): `caller()` names the agent whose tool call is running ("" for none),
# `notify(caller, content; meta...)` delivers, and `notified()` says whether that agent receives
# notices. Unset, jobs are only collected by polling.
const _JOB_NOTICES = Ref{Any}(nothing)
set_job_notices!(caller::Function, notify::Function; notified::Function = () -> false) =
    (_JOB_NOTICES[] = (; caller, notify, notified); nothing)

"""Whether the agent whose tool call is running will be told when its job finishes."""
function _caller_notified()
    h = _JOB_NOTICES[]
    h === nothing && return false
    return try; h.notified() === true; catch; false; end
end

"""How a promoted job's result is collected, for the reply that hands back its id."""
_collect_hint(jid::AbstractString) = _caller_notified() ?
    "You'll get a kaimon-jobs notice when it finishes, so there is no need to poll; collect it " *
    "then with slate.check_eval(job=\"$jid\")." :
    "Collect it with slate.check_eval(job=\"$jid\"). Do NOT sleep or stall to pass the time — " *
    "waiting changes nothing about when it finishes."
function _job_caller()
    h = _JOB_NOTICES[]
    h === nothing && return ""
    c = try; h.caller(); catch; nothing; end
    return c === nothing ? "" : String(c)
end

"""
    _start_job(work, nb, kind, errprefix) -> ScratchJob

Register a job and start `work()` on a background task. Its result (or `errprefix` plus the
error) is kept for `scratch_check`. The caller is captured here, in the tool call's task: spawned
tasks don't inherit task-local storage.
"""
function _start_job(work::Function, nb::LiveNotebook, kind::AbstractString, errprefix::AbstractString)
    resultref = Ref{Union{Nothing,String}}(nothing)
    doneref, failedref = Threads.Atomic{Bool}(false), Threads.Atomic{Bool}(false)
    jid = _new_scratch_id()
    # Re-seed the gate request id that `progress` keys off, so in-run status lines
    # (`_note_run_progress`) still reach the caller during the grace window.
    rid = get(task_local_storage(), :gate_request_id, nothing)
    # Spawned, not @async: an @async task is pinned to the thread it was started on and waits
    # behind anything else running there, which can hold the job (and its notice) indefinitely.
    task = Threads.@spawn begin
        rid === nothing || task_local_storage(:gate_request_id, rid)
        r = try
            work()
        catch e
            failedref[] = true
            errprefix * sprint(showerror, e)
        end
        resultref[] = r
        doneref[] = true
        _notice_if_finished(jid)
        r
    end
    job = ScratchJob(jid, nb.id, time(), String(kind), _job_caller(), task, resultref, doneref, failedref,
                     Threads.Atomic{Bool}(false), Threads.Atomic{Bool}(false))
    lock(_SCRATCH_LOCK) do; _SCRATCH_JOBS[jid] = job; end
    return job
end

"""Wait up to `grace` seconds for `job`: finished → its result (and forget it); else mark it
promoted, so its caller is told when it finishes, and return `nothing`."""
function _await_or_promote!(job::ScratchJob, grace::Real; pollint::Real = 0.05)
    if grace > 0 && timedwait(() -> job.done[], Float64(grace); pollint = pollint) === :ok
        lock(_SCRATCH_LOCK) do; delete!(_SCRATCH_JOBS, job.id); end
        return something(job.result[], "(no result)")
    end
    job.promoted[] = true
    _notice_if_finished(job.id)      # it may have finished between the wait and the mark
    return nothing
end

"""Tell a promoted job's caller that it finished, once. A job that finished within its grace
window was returned in the tool call itself and gets no notice; a collected one is gone."""
function _notice_if_finished(jid::AbstractString)
    h = _JOB_NOTICES[]
    h === nothing && return false
    job = lock(_SCRATCH_LOCK) do; get(_SCRATCH_JOBS, String(jid), nothing); end
    job === nothing && return false
    (job.promoted[] && job.done[] && !isempty(job.caller)) || return false
    Threads.atomic_xchg!(job.noticed, true) && return false
    status = job.failed[] ? "error" : "ok"
    secs = round(time() - job.started; digits = 1)
    excerpt = strip(replace(something(job.result[], ""), r"\s*\n\s*" => " ⏎ "))
    length(excerpt) > 240 && (excerpt = first(excerpt, 240) * "…")
    body = "Background $(job.kind) job $(job.id) on notebook $(job.nb) " *
           (job.failed[] ? "failed" : "finished") * " after $(secs)s." *
           (isempty(excerpt) ? "" : " Result: $excerpt" * (endswith(excerpt, r"[.…!?]") ? "" : ".")) *
           " Collect it with slate.check_eval(notebook=\"$(job.nb)\", job=\"$(job.id)\")."
    try
        h.notify(job.caller, body; kind = job.kind, id = job.id, status = status)
        return true
    catch e
        @debug "Sending a job notice failed" job = job.id exception = e
        return false
    end
end

"""
    agent_scratch_eval_bg!(nb, source; ephemeral=false, grace=_scratch_grace(), memo_*…)
        -> (; done::Bool, jobid::String, text::String)

Non-blocking scratch eval. Runs `agent_scratch_eval!` on a background task and races it against
`grace` seconds: finishes in time → `(done=true, text=<result>)`; still running → `(done=false,
jobid=<id>, text=<hint>)`, the eval continuing on the worker (poll `slate.check_eval`). The tool
call thus never blocks past `grace`, so it can't hit the session-tool timeout.
"""
function agent_scratch_eval_bg!(nb::LiveNotebook, source::AbstractString;
                                ephemeral::Bool = false, region::AbstractString = "", grace::Real = _scratch_grace(),
                                memo_key::AbstractString = "", memo_names = String[],
                                memo_threshold::Real = 0.0)
    job = _start_job(nb, "slate.eval", "Scratch eval errored: ") do
        agent_scratch_eval!(nb, source; ephemeral = ephemeral, region = region, memo_key = memo_key,
                            memo_names = memo_names, memo_threshold = memo_threshold)
    end
    r = _await_or_promote!(job, grace; pollint = 0.1)
    r === nothing || return (; done = true, jobid = "", text = r)
    jid = job.id
    hint = "⏳ Still running after $(round(Int, grace))s — promoted to background job $jid. The eval keeps " *
           "computing on the worker and its result is kept for you. " * _collect_hint(jid) *
           " The notebook's cell runs stay paused until it does."
    return (; done = false, jobid = jid, text = hint)
end

"""
    _run_bg(work, nb, label; grace) -> (; done, jobid, text)

Race a blocking piece of agent work against `grace` seconds: finished in time → its result;
still going → a job id, with `work` continuing in the background (poll `slate.check_eval`).

Same machinery and registry as `agent_scratch_eval_bg!`, for the same reason: an agent must not
be held open — or cut off by a transport idle timeout — by a cell that turns out to be slow, and
it cannot reliably predict which cells those are. `grace <= 0` promotes immediately. `label`'s
first word names the tool ("run", "add_cell", …).

Note this races the RUN, not the structural edit: callers commit the cell (so its id and
existence are certain) and pass only the wait-and-format step here.
"""
function _run_bg(work::Function, nb::LiveNotebook, label::AbstractString; grace::Real)
    job = _start_job(work, nb, "slate." * first(split(label)), "⛔ $label errored: ")
    r = _await_or_promote!(job, grace)
    r === nothing || return (; done = true, jobid = "", text = r)
    jid = job.id
    hint = "⏳ still running$(grace > 0 ? " after $(round(Int, grace))s" : "") — promoted to " *
           "background job $jid. The run continues on the worker and its result is kept for you. " *
           _collect_hint(jid) * " Cell RUNS queue behind this one, but " *
           "reads (read/inspect/api/search_docs) and run=false edits work right now."
    return (; done = false, jobid = jid, text = hint)
end

"""What the notebook's cells last reported through `slate_progress`, as a short suffix (or "").

Once a run is PROMOTED the caller is no longer on the other end of a gate request, so in-run
progress has nowhere to stream to — the poll is where it can still reach them. Without this a
poll can only say how long it's been, which doesn't distinguish "70% through" from "wedged".
"""
function _userprog_note(nbid::AbstractString)
    up = _live_latest(nbid)
    up === nothing && return ""
    # Finished bars and finished cells are already gone; a reading that has stopped moving is
    # dropped too, rather than reported as this job's live state.
    time() - up[3] > 120.0 && return ""
    frac, msg = up[1], up[2]
    pct = (isfinite(frac) && 0.0 <= frac <= 1.0) ? "$(round(Int, 100 * frac))%" : ""
    detail = strip(join(filter(!isempty, [pct, strip(msg)]), " · "))
    return isempty(detail) ? "" : " — $detail"
end

"Poll a background scratch job: its result if finished (and forget it), else a still-running note."
function scratch_check(jobid::AbstractString)
    job = lock(_SCRATCH_LOCK) do; get(_SCRATCH_JOBS, String(jobid), nothing); end
    job === nothing && return "No such scratch job '$jobid' — it already finished and was collected, or never existed."
    if job.done[]
        lock(_SCRATCH_LOCK) do; delete!(_SCRATCH_JOBS, job.id); end
        return something(job.result[], "(no result)")
    end
    told = job.promoted[] && !isempty(job.caller) && job.caller == _job_caller() && _caller_notified()
    return "⏳ Scratch job $jobid still running ($(round(Int, time() - job.started))s elapsed)" *
           _userprog_note(job.nb) * (told ?
           ". You'll get a kaimon-jobs notice when it finishes; no need to poll." :
           ". Poll again with slate.check_eval once you've run out of other " *
           "work — sleeping between polls only spends your time, not the job's.")
end

"""What a `run=false` write left behind, for its return string.

An agent that never sees its debt doesn't pay it: `run=false` returns before anything evaluates,
so this string is the only place the outstanding work can surface. Report the whole stale set (the
edit's cascade plus anything already outstanding), not just the cell touched — the point is the
running total, which is what a caller deciding "reconcile now or keep editing" actually needs."""
function _stale_note(nb::LiveNotebook)
    ids = lock(nb.lock) do
        String[c.id for c in nb.report.cells if c.state == STALE]
    end
    isempty(ids) && return "nothing left stale"
    shown = length(ids) > 8 ? string(join(first(ids, 8), ", "), ", … (+$(length(ids) - 8) more)") : join(ids, ", ")
    return "$(length(ids)) cell$(length(ids) == 1 ? "" : "s") stale: $shown — reconcile with run(notebook, \"\")"
end

"Add a cell (default code) after `after` (end if empty) WITH `source`, run it,
return id + result. One file write (build the cell with its source up front) so the
async file-watcher can't race the intermediate empty-cell state.
`run=false` lands the cell STALE without evaluating (see `agent_edit_cell!` for when that is
actually wanted — it is the exception, not the cheap default)."
# `run_locked`: the caller says this run is deliberate, so the locked cells it reaches COMPUTE instead of
# only restoring, as each would on its own ▶. For `id` that is the cell and the locked cells upstream
# of it that hold no result; for "" it is every such locked cell. A locked cell that is FRESH keeps its
# result, except `id` itself when `self` (an edit asking to compute it). Called under `nb.lock`; the
# runner picks them up in order.
function _force_locked!(nb::LiveNotebook, id::AbstractString; self::Bool = false)
    frc = get!(Set{String}, _FORCE_RUN, nb.id)
    reach = isempty(id) ? Set{String}(c.id for c in nb.report.cells) :
                          push!(_upstream_closure(nb.report, String(id)), String(id))
    n = 0
    for c in nb.report.cells
        (c.id in reach && :locked in c.flags && !is_running(c)) || continue
        (c.state != FRESH || (self && c.id == id)) || continue
        ReportEngine.restale!(c)
        push!(frc, c.id)
        n += 1
    end
    return n
end

# Run `op` under the notebook lock once the build-floor guard admits `caller`. Returns the guard's
# refusal, or `nothing` with `op` done.
function _guarded!(op, nb::LiveNotebook; caller::AbstractString = "", expected_version::Int = -1)
    return lock(nb.lock) do
        r = _guard_commit(nb; caller = caller, expected_version = expected_version)
        r === nothing || return r
        op()
        return nothing
    end
end

# The end of a change an agent committed: renew its build floor and tell the browsers.
_agent_done!(nb::LiveNotebook, caller::AbstractString) = (_renew_floor!(nb, caller); _agent_push!(nb))

function agent_add_cell!(nb::LiveNotebook, source::AbstractString;
                         after::AbstractString = "", kind::AbstractString = "code",
                         id::AbstractString = "", tags::AbstractString = "",
                         caller::AbstractString = "", expected_version::Int = -1,
                         run::Bool = true, background::Bool = false, run_locked::Bool = false)
    errmsg = nothing; cid = ""
    rej = _guarded!(nb; caller = caller, expected_version = expected_version) do
        cells = nb.report.cells
        # An explicit id is sanitized to `#%%`-header-safe chars and MUST be unique; else auto-generate.
        nid = ""
        if !isempty(strip(String(id)))
            nid = replace(strip(String(id)), r"[^A-Za-z0-9_]+" => "_")
            isempty(nid)                      && (errmsg = "id cannot be empty"; return)
            any(c -> c.id == nid, cells)      && (errmsg = "id '$(nid)' is already in use"; return)
        else
            nid = _gen_id(nb.report)
        end
        i = isempty(after) ? length(cells) : something(_index_of(cells, after), length(cells))
        cell = Cell(nid, _cellkind(kind), String(source))
        union!(cell.flags, setdiff(_parse_tag_symbols(tags), ReportEngine._INTERNAL_FLAGS))   # optional user tags on the fresh cell
        _snapshot!(nb)
        insert!(cells, i + 1, cell)
        # announce=true → push the new cell to the browser BEFORE eval, so a long-running
        # added cell is visible (stale) immediately instead of only when its eval finishes.
        _commit_structure!(nb, i + 1; announce = true, run = run)
        (run && run_locked) && _force_locked!(nb, cell.id)
        cid = cell.id
    end
    rej === nothing || return rej
    errmsg === nothing || return "⛔ $errmsg"
    if !run
        _agent_done!(nb, caller)
        return "added id=$cid (NOT RUN) — $(_stale_note(nb))" * _parse_note(nb, cid)
    end
    # The cell is committed above, so its id is certain regardless of how the run goes — only the
    # WAIT is raced. A slow cell hands back a job id instead of holding the caller open.
    r = _run_bg(nb, "add_cell $cid"; grace = background ? 0 : _scratch_grace()) do
        _eval!(nb; wait_for = cid)       # wait OUTSIDE the lock — the agent wants the cell's result
        _agent_done!(nb, caller)
        "added id=$cid →\n$(_result_of(nb, cid))"
    end
    return r.done ? r.text : "added id=$cid (running)\n$(r.text)"
end

"""Replace a cell's source, run it, return its result.

`run=false` writes the source and leaves the cell (and its dependents) STALE without evaluating.
It is NOT the cheap version of an edit: it returns no result, so the caller learns nothing about
whether the new source even works, and the notebook is left in a state no one has verified. Two
cases genuinely want it — a BULK refactor (renaming a binding across ten cells, repointing cache
paths), where running after every edit means N reactive cascades and N chances for a caller on a
transport with an idle timeout to be cut off mid-cascade; and editing a notebook whose upstream
cells are mid-computation. Both end the same way: `agent_run!(nb)` to reconcile. Editing cells one
at a time is the DEFAULT, and wanting the result back sooner is not a reason to skip the run."""
# The parse error of cell `id`, as a line for a reply that did not run it; "" when it parses.
function _parse_note(nb::LiveNotebook, id::AbstractString)
    src = lock(nb.lock) do
        i = findfirst(c -> c.id == id, nb.report.cells)
        (i === nothing || !in_dependency_graph(nb.report.cells[i].kind)) ? "" : nb.report.cells[i].source
    end
    msg = isempty(src) ? "" : ReportEngine.parse_error_text(src)
    return isempty(msg) ? "" : "\n⚠ id=$id does not parse:\n$msg"
end

function agent_edit_cell!(nb::LiveNotebook, id::AbstractString, source::AbstractString;
                          tags::Union{Nothing,AbstractString} = nothing, caller::AbstractString = "",
                          expected_version::Int = -1,
                          run::Bool = true, background::Bool = false, run_locked::Bool = false)
    _cell_exists(nb, id) || return "(no cell id=$id)"
    _cell_editable(nb, id) || return "(cell id=$id was written by a newer Slate; it can be moved or deleted, not edited)"
    rej = _guarded!(nb; caller = caller, expected_version = expected_version) do
        # Tags FIRST: the edit below marks the cell stale and its eval can begin immediately, so
        # tags applied after it race the run — a freshly `cache`-tagged cell would evaluate once
        # more under its OLD flags (seen live: the tagged run didn't persist).
        #
        # OMITTED (`nothing`) = leave existing tags untouched, so an ordinary source edit never
        # silently wipes tags. An EXPLICIT `""` CLEARS them: those are different intents, and
        # collapsing both onto the empty string left no way to remove a tag at all (the caller
        # could add `nocache` but never take it back off).
        tags === nothing || set_cell_tags!(nb, id, tags)
        edit_cell!(nb, id, source; announce = true, run = run)   # show the edited source before its eval finishes
        (run && run_locked) && _force_locked!(nb, id; self = true)
    end
    rej === nothing || return rej
    if !run
        _agent_done!(nb, caller)
        return "edited id=$id (NOT RUN) — $(_stale_note(nb))" * _parse_note(nb, id)
    end
    r = _run_bg(nb, "edit_cell $id"; grace = background ? 0 : _scratch_grace()) do
        _eval!(nb; wait_for = id)        # wait OUTSIDE the lock — the agent wants the cell's result
        _agent_done!(nb, caller)
        "edited id=$id →\n$(_result_of(nb, id))"
    end
    return r.done ? r.text : "edited id=$id (running)\n$(r.text)"
end

"Rename a cell's id (its label). Ids must be unique + `#%%`-header-safe; returns a status string."
function agent_rename_cell!(nb::LiveNotebook, oldid::AbstractString, newid::AbstractString;
                            caller::AbstractString = "", expected_version::Int = -1)
    _cell_exists(nb, oldid) || return "(no cell id=$oldid)"
    ok = false; msg = ""
    rej = _guarded!(nb; caller = caller, expected_version = expected_version) do
        ok, msg = rename_cell!(nb, oldid, newid)
    end
    rej === nothing || return rej
    ok || return "⛔ rename failed: $msg"
    _agent_done!(nb, caller)
    return "renamed $oldid → $(replace(strip(String(newid)), r"[^A-Za-z0-9_]+" => "_"))"
end

"""
    _force_cell!(nb, id) -> Bool

Mark cell `id` to run as its ▶ does, under `nb.lock`: it runs whatever the memo holds, and its
dependents restale and run after it. Already running, it is left alone (the run in flight is the
answer) and this returns `false`.
"""
function _force_cell!(nb::LiveNotebook, id::AbstractString)
    i = findfirst(c -> c.id == id, nb.report.cells)
    (i === nothing || is_running(nb.report.cells[i])) && return false
    frc = get!(Set{String}, _FORCE_RUN, nb.id)
    for did in dependents_of(nb.report, Set([String(id)]))   # closure includes `id` itself
        j = findfirst(c -> c.id == did, nb.report.cells)
        j === nothing && continue
        c = nb.report.cells[j]
        # A locked dependent stays frozen against this cascade too — only its OWN
        # ▶ (did == id) may re-run it, so the played cell itself bypasses the guard.
        # One with nothing frozen yet is re-run unforced, so it only restores.
        ok = did == id ? ReportEngine.force_stale!(c) : ReportEngine.restale!(c)
        ok || continue
        (did == id || !(:locked in c.flags)) && push!(frc, String(did))
    end
    return true
end

# What a run of the whole notebook left behind: the cells still waiting and what on, and how many failed.
function _drain_text(nb::LiveNotebook)
    waiting, failed, stopped = lock(nb.lock) do
        ([(c.id, _cell_result_text(c)) for c in nb.report.cells if c.state == BLOCKED],
         [c.id for c in nb.report.cells if c.state == ERRORED],
         [c.id for c in nb.report.cells if c.state == STOPPED])
    end
    isempty(waiting) && isempty(failed) && isempty(stopped) && return "ran stale cells; notebook is up to date"
    out = "ran stale cells"
    isempty(failed) || (out *= "; $(length(failed)) failed: " * join(failed, ", "))
    isempty(stopped) || (out *= "; $(length(stopped)) stopped: " * join(stopped, ", "))
    isempty(waiting) || (out *= "; $(length(waiting)) waiting:\n" * join(("  $i $why" for (i, why) in waiting), "\n"))
    return out
end

"Run one cell (or recompute all stale if `id` empty); return the result(s)."
function agent_run!(nb::LiveNotebook, id::AbstractString = "";
                    caller::AbstractString = "", expected_version::Int = -1,
                    background::Bool = false, run_locked::Bool = false)
    rej = lock(nb.lock) do
        r = _guard_commit(nb; caller = caller, expected_version = expected_version)
        r === nothing || return r
        # A specific cell → force it STALE, exactly like the browser play button
        # (edit_cell! force=true). Otherwise eval_stale! only re-runs cells our
        # affected-cell detection already flagged — so a Revise'd src change that
        # we failed to map to this cell would return its cached (stale) result.
        # Like the play button, the force cascades: the re-run may change this cell's
        # outputs (or its side effects — the usual reason to force), so dependents
        # (dataflow AND manual `needs=` edges) restale and force too — a memo restore
        # against unchanged upstream sources would resurrect pre-re-run results.
        if !isempty(id)
            _force_cell!(nb, id)
        else
            _restale_blocked!(nb)   # a run of the notebook takes up the cells left waiting
        end
        run_locked && _force_locked!(nb, id)
        return nothing
    end
    rej === nothing || return rej
    # Eval OUTSIDE the lock via the async runner, but WAIT (the agent wants the result back) —
    # racing that wait so a slow cell, or a whole-notebook drain, hands back a job instead of
    # holding the caller. A bare `run` (drain) is the likeliest to be long: it is N cells.
    r = _run_bg(nb, isempty(id) ? "run (all stale)" : "run $id";
                grace = background ? 0 : _scratch_grace()) do
        isempty(id) ? _drain!(nb) : _eval!(nb; wait_for = id)
        _renew_floor!(nb, caller)
        _agent_push!(nb)
        isempty(id) ? _drain_text(nb) :
            (_cell_exists(nb, id) ? "id=$id →\n$(_result_of(nb, id))" : "(no cell id=$id)")
    end
    return r.text
end

"Delete a cell."
function agent_delete_cell!(nb::LiveNotebook, id::AbstractString;
                            caller::AbstractString = "", expected_version::Int = -1)
    _cell_exists(nb, id) || return "(no cell id=$id)"
    rej = _guarded!(() -> delete_cell!(nb, id), nb; caller = caller, expected_version = expected_version)
    rej === nothing || return rej
    _agent_done!(nb, caller)
    return "deleted id=$id"
end

# Delete SEVERAL cells in one guarded, atomic step (a single undo entry) — so an agent removing a
# run of cells makes one call, not one per id. `ids` is any iterable of cell ids; ids that don't
# exist are reported, not fatal (the rest still delete). Mirrors `agent_delete_cell!` for the
# build-floor guard / floor renewal / agent push, folding the whole batch into one commit.
function agent_delete_cells!(nb::LiveNotebook, ids;
                             caller::AbstractString = "", expected_version::Int = -1)
    want = String[strip(String(i)) for i in ids]
    want = String[i for i in want if !isempty(i)]
    isempty(want) && return "(no cell ids given)"
    present = String[id for id in want if _cell_exists(nb, id)]
    absent = String[id for id in want if !_cell_exists(nb, id)]
    isempty(present) && return "(no such cell$(length(want) == 1 ? "" : "s"): $(join(want, ", ")))"
    rej = _guarded!(() -> delete_cells!(nb, present), nb; caller = caller, expected_version = expected_version)
    rej === nothing || return rej
    _agent_done!(nb, caller)
    msg = "deleted $(_n_cells(length(present))): $(join(present, ", "))"
    isempty(absent) || (msg *= " · not found: $(join(absent, ", "))")
    return msg
end

# Find a live notebook by hub id or by (expanded, absolute) path. (`h` is a `Hub`;
# untyped because `Hub` is defined later in this file.)
function find_live(h, key::AbstractString)
    lock(h.lock) do
        haskey(h.notebooks, key) && return h.notebooks[key]
        f = abspath(expanduser(String(key)))
        for nb in values(h.notebooks)
            abspath(nb.path) == f && return nb
        end
        return nothing
    end
end

# Split a cell into two at the editor cursor (frontend sends the before/after text).
function split_cell!(nb::LiveNotebook, id::AbstractString, before::AbstractString, after::AbstractString)
    i = _index_of(nb.report.cells, id); i === nothing && return nb
    _snapshot!(nb)
    cells = nb.report.cells
    cells[i].source = String(before)
    insert!(cells, i + 1, Cell(_gen_id(nb.report), cells[i].kind, String(after)))
    _commit_structure!(nb, i)
    return nb
end

# Merge a cell with the one below it (frontend sends the already-combined source).
function merge_cell!(nb::LiveNotebook, id::AbstractString, source::AbstractString)
    i = _index_of(nb.report.cells, id)
    (i === nothing || i >= length(nb.report.cells)) && return nb
    _snapshot!(nb)
    cells = nb.report.cells
    cells[i].source = String(source)
    deleteat!(cells, i + 1)
    _commit_structure!(nb, i)
    return nb
end

# Rename a cell's id (its "label"). Ids must be unique and `#%%`-header-safe
# (letters/digits/underscore). Dependencies are by id, so rebuild them after.
function rename_cell!(nb::LiveNotebook, oldid::AbstractString, newid::AbstractString)
    nid = replace(strip(String(newid)), r"[^A-Za-z0-9_]+" => "_")   # fold spaces/punctuation to _
    isempty(nid) && return (false, "id cannot be empty")
    i = _index_of(nb.report.cells, oldid)
    i === nothing && return (false, "no such cell")
    nid == oldid && return (true, "")
    any(c -> c.id == nid, nb.report.cells) && return (false, "id $(nid) is already in use")
    lock(nb.lock) do                     # serialize the mutation + persist vs the async runner (reentrant)
        _snapshot!(nb)
        nb.report.cells[i].id = String(nid)
        build_dependencies!(nb.report)
        _persist!(nb)
    end
    return (true, "")
end

function delete_cell!(nb::LiveNotebook, id::AbstractString)
    i = _index_of(nb.report.cells, id); i === nothing && return nb
    _snapshot!(nb; label = "delete $id")
    _preempt_superseded!(nb, (nb.report.cells[i],))   # deleting a RUNNING cell orphans its eval
    deleteat!(nb.report.cells, i)
    _commit_reorder!(nb)   # recomputes only the deleted cell's (now-broken) dependents, if any
end

_n_cells(n) = "$(n) cell$(n == 1 ? "" : "s")"
# Label for an op over cell ids: a lone cell is named directly ("cut a1b2c3"), several are counted.
_op_label(verb, ids) = length(ids) == 1 ? "$verb $(first(ids))" : "$verb $(_n_cells(length(ids)))"

# Delete several cells atomically (multi-select dd / cut) — one undo step. Restales from the
# first removed position so downstream cells that depended on them recompute. `verb` labels the
# undo entry ("cut"/"delete") so the UI can say "Undo cut 2 cells" / "Undo delete a1b2c3".
function delete_cells!(nb::LiveNotebook, ids; verb::AbstractString = "delete")
    cells = nb.report.cells
    idset = Set(String(i) for i in ids)
    idxs = sort!([i for (i, c) in enumerate(cells) if c.id in idset])
    isempty(idxs) && return nb
    _snapshot!(nb; label = _op_label(verb, [cells[i].id for i in idxs]))
    _preempt_superseded!(nb, [cells[i] for i in idxs])   # deleting RUNNING cells orphans their evals
    for i in Iterators.reverse(idxs)
        deleteat!(cells, i)
    end
    _commit_reorder!(nb)   # recomputes only the removed cells' (now-broken) dependents, if any
    return nb
end

# Insert a list of {kind, source} cells after `after_id` (end if empty) — paste. One undo step;
# like split/merge it runs the pasted cells (the reactive model keeps no cell lingering stale).
function paste_cells!(nb::LiveNotebook, after_id::AbstractString, specs)
    isempty(specs) && return nb
    n = length(specs)
    # A single paste names the new cell in its undo label ("paste a1b2c3"); generate that id up
    # front (one id → no collision) and reuse it. Multi-cell paste labels as "paste N cells".
    single_id = n == 1 ? _gen_id(nb.report) : ""
    _snapshot!(nb; label = n == 1 ? "paste $single_id" : "paste $(_n_cells(n))")
    cells = nb.report.cells
    i = isempty(after_id) ? length(cells) : something(_index_of(cells, after_id), length(cells))
    pos = i
    for spec in specs
        kind = _cellkind(String(get(spec, "kind", "code")))
        src  = String(get(spec, "source", ""))
        nid  = n == 1 ? single_id : _gen_id(nb.report)   # multi: _gen_id sees prior inserts → unique
        pos += 1
        insert!(cells, pos, Cell(nid, kind, src))
    end
    _commit_structure!(nb, i + 1)
    return nb
end

function move_cell!(nb::LiveNotebook, id::AbstractString, dir::AbstractString)
    cells = nb.report.cells
    i = _index_of(cells, id); i === nothing && return nb
    j = dir == "up" ? i - 1 : i + 1
    (j < 1 || j > length(cells)) && return nb
    _snapshot!(nb)
    cells[i], cells[j] = cells[j], cells[i]
    _commit_reorder!(nb)                             # reorder doesn't change reactive values
end

# Move `id` to just before/after `target_id` (drag-and-drop).
function move_cell_rel!(nb::LiveNotebook, id::AbstractString, target_id::AbstractString, before::Bool)
    cells = nb.report.cells
    i = _index_of(cells, id); i === nothing && return nb
    _snapshot!(nb)
    c = cells[i]; deleteat!(cells, i)
    j = _index_of(cells, target_id)
    p = j === nothing ? length(cells) + 1 : (before ? j : j + 1)
    insert!(cells, p, c)
    _commit_reorder!(nb)                             # reorder doesn't change reactive values
end

# Set the `controls=` layout of one or more cells (drag-to-host: add / move /
# reorder / remove / re-column). Presentation only — no re-eval; just rewrite the
# `.jl`. The caller sends each affected cell's *full desired* layout as columns of
# names (`[[a,b],[c]]`); empty columns are dropped.
function set_controls_map!(nb::LiveNotebook, map)
    isempty(map) && return nb
    lock(nb.lock) do                     # serialize the mutation + persist vs the async runner
        _snapshot!(nb)
        moved = Set{String}()            # bind names whose set of hosts changed
        for (id, cols) in map
            i = _index_of(nb.report.cells, id); i === nothing && continue
            cleaned = filter(!isempty, Vector{String}[String[String(n) for n in col] for col in cols])
            cell = nb.report.cells[i]
            cell.controls == cleaned && continue
            union!(moved, symdiff(Set{String}(Iterators.flatten(cell.controls)),
                                  Set{String}(Iterators.flatten(cleaned))))
            cell.controls = cleaned
            # The client carries a cell object forward across pushes when its `rev` is unchanged,
            # so a strip that moved without a bump is never re-rendered.
            ReportEngine.bump_rev!(cell)
        end
        # A bind renders as a live widget where it is declared, or as a chip naming its host, so
        # the DECLARING cell's payload changes whenever hosting does and needs its own bump.
        for name in moved
            owner = ReportEngine.bind_owner(nb.report, name)
            isempty(owner) && continue
            j = _index_of(nb.report.cells, owner)
            j === nothing || ReportEngine.bump_rev!(nb.report.cells[j])
        end
        _persist!(nb)
    end
    return nb
end

"""
    agent_surface_controls!(nb, id, controls; caller="")

Surface `@bind` controls onto cell `id`'s control strip — the agent-facing form of drag-to-host.
Presentation only (rewrites the `.jl`, no re-eval). `controls` uses the header layout grammar:
`a,b,c` = a row of single controls; `[a,b],c` = a stacked column `[a,b]` then a column `c`; `""`
clears the strip. Names must be `@bind` variables defined somewhere in the notebook (validated,
so a typo is rejected with the available names rather than silently dropped)."""
function agent_surface_controls!(nb::LiveNotebook, id::AbstractString, controls::AbstractString;
                                 caller::AbstractString = "")
    _cell_exists(nb, id) || return "(no cell id=$id)"
    cols = ReportEngine._parse_controls(String(controls))
    known = Set(string(b.name) for c in nb.report.cells for b in c.binds)
    unknown = unique(String[n for col in cols for n in col if !(n in known)])
    if !isempty(unknown)
        avail = sort(collect(known))
        return "⛔ unknown @bind control(s): $(join(unknown, ", ")). " *
               (isempty(avail) ? "This notebook defines no @bind widgets yet." : "Available: $(join(avail, ", ")).")
    end
    set_controls_map!(nb, Dict{String,Any}(String(id) => cols))
    _renew_floor!(nb, caller)
    _agent_push!(nb)          # the strip is presentation-only, so nothing else would repaint it
    total = sum(length, cols; init = 0)
    return total == 0 ? "cleared the control strip on id=$id" :
        "surfaced $total control(s) on id=$id: " * join((join(col, "+") for col in cols), ", ")
end

# ── Cell behavior flags ──────────────────────────────────────────────────────────────────────────
# A single primitive drives every behavior-flag toggle (collapse / hidecode / trace / cache / …) and
# their bulk forms, so there's ONE code path and ONE history entry per action (no per-cell flurry).
# Flags fall in two classes: VIEW/meta flags (`:collapsed` fold, `:hidecode` hide the editor) that
# just persist, and EVAL flags (`:trace`, `:cache`, `:nocache`, …) that change the run result — those
# restale the cell so it re-runs. `:collapsed` is the only flag that applies to markdown cells too.
const _EVAL_FLAGS = Set{Symbol}((:trace, :cache, :nocache, :resource, :volatile))
flag_reruns(flag::Symbol) = flag in _EVAL_FLAGS
# Which cell kinds a flag applies to: `:collapsed` folds any cell; `:hidecode` hides a CODE or WEB
# cell's editor (both have one — a web cell's is the 3-pane block); every other (eval) flag is
# code-only. Returns true when the flag should be SKIPPED for this kind.
function _flag_skips(flag::Symbol, kind::CellKind)
    flag === :collapsed && return false
    flag === :hidecode  && return !evaluates(kind)
    # `:workbook` marks a cell a reader may rewrite when the hub serves the document as a workbook
    # (see server_app.jl). It carries no meaning for a markdown cell, which has no code to run.
    flag === :workbook  && return !evaluates(kind)
    return !takes_run_tags(kind)
end

# Set (`value=true`) or clear a single flag across one or many cells in ONE persist. `ids === nothing`
# ⇒ every applicable cell; a list ⇒ just those (e.g. "all plot cells"). Persisted in the `.jl` header
# token, so it travels with the notebook. Eval flags restale the cells they touch (the caller re-runs).
# Returns whether anything changed — the write + history entry only happen when it did.
# A human history label for a flag toggle — the source-diff can't derive it (flags aren't cell source):
# "hid code · daily_fig", "showed code (all cells)", "collapsed · 3 cells", …
function _flag_history_label(flag::Symbol, value::Bool, changed::Vector{String}, ids)
    verb = flag === :hidecode  ? (value ? "hid code"  : "showed code") :
           flag === :collapsed ? (value ? "collapsed" : "expanded")    :
           flag === :trace     ? (value ? "trace on"  : "trace off")   :
           string(value ? "set " : "cleared ", flag)
    ids === nothing      ? string(verb, " (all cells)") :
    length(changed) == 1 ? string(verb, " · ", changed[1]) :
                           string(verb, " · ", length(changed), " cells")
end

function set_cell_flag!(nb::LiveNotebook, flag::Symbol, value::Bool; ids::Union{Nothing,AbstractVector} = nothing)
    idset = ids === nothing ? nothing : Set(String(x) for x in ids)
    restale = flag_reruns(flag)
    return lock(nb.lock) do
        changed = String[]
        for c in nb.report.cells
            (idset === nothing || c.id in idset) || continue
            _flag_skips(flag, c.kind) && continue
            (flag in c.flags) == value && continue           # already in the wanted state → skip
            value ? push!(c.flags, flag) : delete!(c.flags, flag)
            restale && ReportEngine.force_stale!(c)
            push!(changed, c.id)
        end
        isempty(changed) && return false
        _persist!(nb; label = _flag_history_label(flag, value, changed, ids))
        return true
    end
end

# Parse a user tag spec into sanitized, header-safe tag Symbols. Accepts either a collection of
# strings (the editor UI) or a single comma/space-separated string (the add/edit tools). Empties are
# dropped; punctuation folds to underscores (mirrors id sanitization) — EXCEPT in `key=value` tags
# (`needs=up,db`): their structural `=` and value-commas are grammar, not noise (folding them silently
# severed every manual edge on the first tag round-trip), so sanitize the key and each value segment
# individually. In the STRING form a `key=value` token binds tighter than the comma separator
# (whitespace-split first), so `needs=a,b cache` is two tags.
function _parse_tag_symbols(tags)
    items = tags isa AbstractString ? split(tags, r"\s+") : tags
    want = Set{Symbol}()
    clean(s) = replace(s, r"[^A-Za-z0-9_]+" => "_")
    # How a VALUE is sanitized depends on what its key means. `needs=`/`mutates=`/`region=` name
    # Julia bindings and regions, so those fold to identifiers as before. Everything else is
    # configuration — a walltime (`00:10:00`), a size (`1.5G`), a path (`/scratch/cas`), a
    # hyphenated partition — where folding punctuation to `_` silently corrupts the value. A header
    # token only has to survive whitespace splitting; the comma stays a separator either way.
    ident_valued = ("needs", "mutates", "region")
    cleanval(s) = replace(s, r"[^A-Za-z0-9_.:+/@-]+" => "_")
    for t in items
        s = strip(String(t)); isempty(s) && continue
        m = match(r"^([A-Za-z][A-Za-z0-9_]*)=(.*)$", s)
        if m !== nothing
            cv = String(m.captures[1]) in ident_valued ? clean : cleanval
            vals = [cv(v) for v in eachsplit(m.captures[2], ',') if !isempty(v)]
            isempty(vals) || push!(want, Symbol(string(m.captures[1], "=", join(vals, ","))))
        else
            for p in eachsplit(s, ',')
                isempty(p) || push!(want, Symbol(clean(p)))
            end
        end
    end
    return want
end

# Replace a cell's user TAGS from the editor UI — the known behaviour tags (collapsed / hidecode /
# trace / nocache) plus any free-form metadata. The only internal flag, `:opaque`, is re-derived by
# dependency inference each eval, so it's preserved here. Toggling an eval flag (`trace`/`cache`/…)
# changes the run result, so re-stale the cell in that case (same policy as `set_cell_flag!`).
function set_cell_tags!(nb::LiveNotebook, id::AbstractString, tags)
    unpin = nothing   # (kernel, oldkey) — an unlock's memo_pin! release, done OUTSIDE the lock (a gate RPC)
    store_held = false   # store the cell's current result once the lock is released (a gate RPC too)
    lock(nb.lock) do
        i = _index_of(nb.report.cells, id); i === nothing && return nb
        c = nb.report.cells[i]
        editable(c.kind) || return nb             # its tags are part of a header kept as written
        had_cache = :cache in c.flags
        had_locked = :locked in c.flags
        had_needs = sort!(ReportEngine._manual_needs(c.flags))
        had_mut = sort!(ReportEngine._manual_mutates(c.flags))
        had_region = _cell_region(c)
        # The flags Slate derives (`_INTERNAL_FLAGS`) are not the author's to set or clear: kept as they are.
        want = setdiff(_parse_tag_symbols(tags), ReportEngine._INTERNAL_FLAGS)
        keep = Set(f for f in c.flags if f in ReportEngine._INTERNAL_FLAGS)
        empty!(c.flags); union!(c.flags, keep); union!(c.flags, want)
        # A tag says how the cell is treated from now on, so changing one does not run it: `trace`
        # shows on the next run, `nocache` stops the next run storing. A tag that asks for the result
        # to persist (`locked`, `cache`) stores the one the worker already holds (`_keep_result!`).
        # `region=` is the exception: the result lives on the worker of the side it left.
        # A `needs=` or `mutates=` change rewires the graph: rebuild deps now (the DAG view reads
        # them from the next state pull, not the next run). The result stands; the new edges decide
        # what re-runs it from here.
        if had_needs != sort!(ReportEngine._manual_needs(c.flags)) ||
           had_mut != sort!(ReportEngine._manual_mutates(c.flags))
            build_dependencies!(nb.report)
        end
        # A `region=` change moves where the cell runs, so its result belongs to the old place and
        # has to be recomputed in the new one. It also ends any WAIT it was in: that wait was for a
        # node in the region it just left, and left standing it reads as "local · queued".
        _cell_region(c) == had_region || ReportEngine.restale!(c)
        now_locked = :locked in c.flags
        # A STALE cell has nothing to store yet: a locked one computes on its own ▶, which stores and
        # pins the key it freezes on (`_eval_one!`).
        ((now_locked && !had_locked) || (:cache in c.flags && !had_cache)) && c.state == FRESH && (store_held = true)
        if !now_locked && had_locked
            old = ReportEngine._locked_key(c)
            ReportEngine._set_locked_key!(c, "")
            ReportEngine._set_frozen_stamp!(c, "")   # no longer frozen → drop the freeze identity too
            isempty(old) || (unpin = (_region_route(nb, c)[1], old))
        end
        _persist!(nb; label = "tags · $id")
    end
    unpin === nothing || ReportEngine.memo_pin!(unpin[1], nb.report, unpin[2], false)
    store_held && try
        _keep_result!(nb, String(id))
    catch e
        @warn "slate memo: storing a cell's result for its tag failed" cell = id exception = e
    end
    return nb
end

function set_kind!(nb::LiveNotebook, id::AbstractString, kind::AbstractString; source = nothing)
    cells = nb.report.cells
    i = _index_of(cells, id); i === nothing && return nb
    editable(cells[i].kind) || return nb  # converting would drop what the newer Slate wrote
    lock(nb.lock) do                     # serialize the mutation + persist vs the async runner (reentrant)
        _snapshot!(nb)
        old = cells[i]
        # Carry over the latest (possibly unsaved) editor text on the way through, so a convert never
        # discards edits. Convert + restale the cell and its dependents, but DON'T evaluate: changing a
        # cell's kind must not run the code (the user runs it when ready) — unlike _commit_structure!.
        src = source === nothing ? old.source : String(source)
        # Converting OUT of a web cell: the browser sends the reassembled `@web(...)` skin as `source`, and a
        # plain code/markdown cell shouldn't inherit that wrapper — unwrap it so `code → web → code` round-trips
        # back to the original text instead of accumulating a `@web(...)` skin.
        #
        # Converting IN is the mirror, and skipping it left the cell diverging from itself: the source stayed
        # plain text while the browser mounted a web editor whose panes reassemble a `@web(...)` skin, so
        # `edText` and the stored source disagreed from the moment of the convert. The cell then showed
        # `edited` with nothing typed, and the next external edit had an editor matching neither side. The
        # body goes to the HTML pane, which is where `_web_sections` folds untagged source anyway, so this
        # stores what the editor was going to reassemble regardless.
        newkind = _cellkind(kind)
        if old.kind == WEB && newkind != WEB
            src = ReportEngine._web_unwrap(src)
        elseif newkind == WEB && old.kind != WEB
            src = ReportEngine._web_skin(; html = src)
        end
        cells[i] = Cell(old.id, newkind, src)
        build_dependencies!(nb.report)
        stale = dependents_of(nb.report, [old.id])
        for c in nb.report.cells
            c.id in stale && ReportEngine.restale!(c)
        end
        _persist!(nb)
    end
    _autoindex!(nb)                      # the new source may introduce a `using` (spawns; off the lock)
    return nb
end

_json(x) = HTTP.Response(200, ["Content-Type" => "application/json"], JSON.json(x))

# HTTP 2.0: request body is a BytesBody wrapper; read it as a String.
function _body(req)
    s = String(req.body)
    isempty(s) && return Dict{String,Any}()
    # Tolerate malformed or non-object bodies: every handler does `get(body, key, …)`, so a bad
    # parse or a JSON array/scalar (`[1,2]`, `"x"`, `5`) must degrade to an empty dict, not 500.
    v = try; JSON.parse(s); catch; nothing; end
    return v isa AbstractDict ? v : Dict{String,Any}()
end

