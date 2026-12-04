# Part of the NotebookServer submodule — included by server.jl (which holds the module
# header: imports/exports, the LiveNotebook struct). Names here resolve in NotebookServer.

# ── Cell-local completion ─────────────────────────────────────────────────────
# `REPLCompletions` only sees the live module, so identifiers a cell BINDS before
# it has run (assignments, `for`/`let`/`function`/generator vars, params) don't
# complete. We parse the cell's complete leading statements and union their bound
# names in — an over-approximation (ignores nested-scope visibility), which is fine
# for completion. Only for bare identifiers; field access (after `.`) is left to
# REPLCompletions.
_isidcu(b::UInt8) = (UInt8('a') <= b <= UInt8('z')) || (UInt8('A') <= b <= UInt8('Z')) ||
                    (UInt8('0') <= b <= UInt8('9')) || b == UInt8('_') || b == UInt8('!')

# (token-start-0based, typed-prefix, is-field-access) for the identifier at `pos`.
function _id_prefix(code::String, pos::Int)
    cu = codeunits(code)
    i = pos
    while i > 0 && _isidcu(cu[i]); i -= 1; end
    dotted = i >= 1 && cu[i] == UInt8('.')
    return (i, String(cu[(i + 1):pos]), dotted)
end

# Stable re-rank for the popup. Three tiers of the reader's own names float to the top, above
# general library symbols, and keywords sink; names of the same kind keep REPLCompletions'
# (alphabetical) order. `prefix` is the typed token — an exact match (you've already typed the whole
# name) drops to the bottom. Tiers: `local` = a binding in the CURRENT cell; `notebook` = a variable
# defined in ANOTHER cell (owned by the namespace, not imported); then general Base/package names.
const _KIND_RANK = Dict("local" => 0, "notebook" => 1, "field" => 2, "kwarg" => 2,
                        "var" => 3, "function" => 3, "type" => 3, "const" => 3, "module" => 3,
                        "method" => 3, "key" => 3, "path" => 3, "text" => 4, "latex" => 4,
                        "keyword" => 5)
function _rank_completions(items::Vector{Tuple{String,String}}, prefix::AbstractString)
    length(items) <= 1 && return items
    order = collect(enumerate(items))
    sort!(order; by = p -> (p[2][1] == prefix ? 1 : 0, get(_KIND_RANK, p[2][2], 3), p[1]))
    return [it for (_, it) in order]
end

# Names introduced at a binding site (LHS of `=`, params, `f(a,b)` def, `x::T`, …).
function _bind_names!(out::Set{Symbol}, x)
    if x isa Symbol
        x === :_ || push!(out, x)
    elseif x isa Expr
        h = x.head
        if h === :(::) || h === :(<:) || h === :kw || h === :(=) || h === :(...) || h === :curly
            isempty(x.args) || _bind_names!(out, x.args[1])
        elseif h === :tuple || h === :parameters || h === :call   # destructuring / def LHS+params
            for a in x.args
                _bind_names!(out, a)
            end
        end
    end
end

function _collect_binds!(out::Set{Symbol}, ex)
    ex isa Expr || return
    h = ex.head
    if h === :(=)
        _bind_names!(out, ex.args[1]); _collect_binds!(out, ex.args[2])
    elseif h === :function || h === :(->)
        _bind_names!(out, ex.args[1])
        for i in 2:length(ex.args); _collect_binds!(out, ex.args[i]); end
    elseif h === :for
        spec = ex.args[1]
        for b in (spec isa Expr && spec.head === :block ? spec.args : (spec,))
            b isa Expr && b.head === :(=) && _bind_names!(out, b.args[1])
        end
        for i in 2:length(ex.args); _collect_binds!(out, ex.args[i]); end
    elseif h === :generator || h === :comprehension || h === :flatten
        for a in ex.args
            (a isa Expr && a.head === :(=)) ? _bind_names!(out, a.args[1]) : _collect_binds!(out, a)
        end
    elseif h === :let
        binds = ex.args[1]
        for b in (binds isa Expr && binds.head === :block ? binds.args : (binds,))
            b isa Symbol ? push!(out, b) : (b isa Expr && b.head === :(=) && _bind_names!(out, b.args[1]))
        end
        for i in 2:length(ex.args); _collect_binds!(out, ex.args[i]); end
    elseif h === :local || h === :global
        for a in ex.args; _bind_names!(out, a); end
    else
        for a in ex.args; _collect_binds!(out, a); end
    end
end

# All names bound by the cell's complete leading statements (stops at the first
# incomplete/erroring statement — typically the line being typed).
function _cell_locals(code::AbstractString)
    out = Set{Symbol}()
    s = String(code); n = ncodeunits(s); idx = 1
    while idx <= n
        ex, nxt = try
            Meta.parse(s, idx; raise = false)
        catch
            break
        end
        ex === nothing && break
        (ex isa Expr && (ex.head === :incomplete || ex.head === :error)) && break
        _collect_binds!(out, ex)
        nxt <= idx && break
        idx = nxt
    end
    return out
end

# Stop. Every run in flight is asked to stop, and the runner starts nothing new until a run is asked
# for (▶, run all, an edit). A run still being prepared (a region coming up) ends before it is
# dispatched. A dispatched run is asked on the worker it was handed to, by its run id, and ends at its
# next checkpoint, progress report or log record, or where it waits; the namespace and every finished
# result stay. Nothing is restarted here: a run that does not stop shows as still running, with its
# worker's restart beside it. `cancel(kernel, run ids)` asks one kernel and returns how many of them it
# had running, or -1 for no answer.
function cancel_run!(nb::LiveNotebook; cancel = (k, ids) -> _cancel_kernel(k, nb.report, ids))
    targets = lock(nb.lock) do
        nb.halted = true
        t = time()
        runs = [c.run for c in nb.report.cells if c.run !== nothing]
        for r in runs; r.stop_at == 0 && (r.stop_at = t); end
        _run_kernels(runs)
    end
    acked = [(k, cancel(k, ids)) for (k, ids) in targets]
    n = sum((c for (_, c) in acked if c >= 0); init = 0)
    missed = count(a -> a[2] < 0, acked)
    isempty(targets) || @info "slate: asked running cells to stop (namespace preserved)" notebook = nb.id cells = n unanswered = missed
    try; facts_changed!(); catch; end
    try; _broadcast(nb, "cancelled:$n"); catch; end
    return nb
end

# A worker still starting has nothing running yet. Its runs show as stopping, and as still running if
# they start before the stop can reach them.
_cancel_kernel(k, report, ids) = (k = _resolved_kernel(k);
    k isa ReportEngine.GateKernel ? ReportEngine.cancel_cells(k, report, ids) :
    k isa ReportEngine.InProcessKernel ? ReportEngine.request_stop!(ids) : -1)

# The stop asked of this side's runs that they have not yet honoured: (when it was asked, the cells
# still running), or nothing.
function _stop_pending(nb::LiveNotebook, side::AbstractString)
    lock(nb.lock) do
        still = [c for c in nb.report.cells if c.run !== nothing && c.run.stop_at > 0 && c.run.side == side]
        isempty(still) ? nothing : (minimum(c.run.stop_at for c in still), String[c.id for c in still])
    end
end

# Interrupt whatever is evaluating RIGHT NOW, without restarting or clearing the namespace — used just
# before we tear the kernel down for a run-location / worker switch, so `shutdown!` doesn't wait behind
# the current cell. No restart fallback (unlike a full restart) — the caller re-picks the kernel next.
# Must be called OUTSIDE nb.lock (it does a gate round-trip). Returns the number of cells interrupted.
function _interrupt_inflight!(nb::LiveNotebook)
    k = nb.kernel
    hasrunning = lock(nb.lock) do; any(is_running, nb.report.cells); end
    (k isa ReportEngine.GateKernel && hasrunning) || return 0
    n = ReportEngine.cancel_eval(k)
    return n < 0 ? 0 : n
end

# Let a boot in progress finish before replacing or resetting the kernel. The boot installs its kernel
# under `nb.lock`, so a kernel op on the placeholder made while holding that lock would wait on it for
# good; and a kernel swapped in meanwhile would be overwritten when the boot lands. Off the lock.
function _settle_boot!(nb::LiveNotebook)
    k = nb.kernel
    k isa ReportEngine.PendingKernel && try; ReportEngine._await_real(k); catch; end   # a failed boot is fine too
    return nothing
end

# Restart a notebook's kernel: kill its worker (a gate worker is a real subprocess;
# no-op in-process), then re-evaluate from a fresh namespace. The gate kernel
# respawns a worker on the next `prepare!`.
function restart_kernel!(nb::LiveNotebook)
    # Tear down + reset synchronously (fast), mark a background re-run underway, and RETURN — the
    # full re-eval (which respawns the worker on prepare! and streams cells back) runs async, so the
    # user gets control back immediately instead of blocking until everything re-renders. Same
    # "open instantly" pattern as load_notebook.
    # An explicit restart must yield a FRESH worker — with a detached (still-warm) remote, prepare!'s
    # reattach-first would re-adopt the same process and the restart would no-op. The worker teardown is
    # a BLOCKING round-trip, so it runs OFF `nb.lock` (protocol: never hold nb.lock across a kernel call).
    # Interrupt any in-flight eval first so `shutdown!` doesn't block behind it (the deadlock this fixes:
    # holding nb.lock across `shutdown!` while the runner needs nb.lock to finish → hub wedges).
    _settle_boot!(nb)
    _interrupt_inflight!(nb)
    try; stop_debug!(nb; serialize = false, force = true); catch; end   # the frame lives in the worker about to die
    try; ReportEngine.shutdown!(nb.kernel; kill_remote = true); catch; end
    _teardown_region!(nb; kill = true)       # region kernels restart fresh too (+ sync state reset)
    with_report(nb) do report                # lock only for the report reset/mutate (no round-trip)
        _drop_runs!(nb)                      # a late answer from the worker that is going is nobody's
        _live_clear!(nb)                     # the reset ends every run without a finish broadcast
        nb.halted = false                    # a restart is a run asked for
        ReportEngine.reset!(nb.kernel, report)
        build_dependencies!(report)
        report.meta["hydrating"] = true
        # A restart is not a ▶ on any cell. A ▶ still waiting to be served would make the re-run below
        # compute a locked cell nobody just asked for.
        delete!(_FORCE_RUN, nb.id)
        delete!(report.meta, "hydrate_error")   # a new bring-up owns the failure state
        nb.version += 1
    end
    _broadcast(nb, "restart")
    @async begin
        try
            # Locked cells restore first, AHEAD of the sequential full run below — a `reset!` restart
            # wipes every cell to STALE (including locked ones), and without this a locked cell would
            # sit STALE behind however many slow unlocked cells precede it in document order, despite
            # its own restore costing nothing. `_drain!`'s document-order sweep below just skips them
            # once they're FRESH again.
            _self_heal_locked!(nb)
            _drain!(nb)            # respawns the worker + streams cells; WAIT for full completion so the
            lock(nb.lock) do       # hydrating banner stays up for the whole re-run
                delete!(nb.report.meta, "hydrating")
                nb.version += 1
            end
        catch e
            lock(nb.lock) do
                nb.report.meta["hydrate_error"] = sprint(showerror, e)
                delete!(nb.report.meta, "hydrating")
                nb.version += 1
            end
            @warn "KaimonSlate: worker-restart re-run failed" exception = (e, catch_backtrace())
        end
        try; _broadcast(nb, string(nb.version)); catch; end   # nudge the browser to pull the now-live cells
    end
    return nb
end

# Switch this notebook onto (or off) a remote worker. `spec` = "port,stream_port" reachable at
# 127.0.0.1 (e.g. forwarded over an SSH tunnel; see attach_gate_kernel); "" ⇒ back to a local worker.
# Tears down the current kernel, RE-PICKS the kernel type (remote attach vs local) via _select_kernel,
# and re-runs — async, same "instant" pattern as restart_kernel!. Runtime-only (not written to the .jl).
function set_remote_worker!(nb::LiveNotebook, spec::AbstractString)
    _settle_boot!(nb)
    _interrupt_inflight!(nb)   # switching workers stops the current evaluation immediately (don't drain)
    try; ReportEngine.shutdown!(nb.kernel); catch; end         # blocking teardown — OFF nb.lock (local killed; remote detached, idles warm)
    with_report(nb) do report
        s = strip(String(spec))
        isempty(s) ? delete!(report.meta, "remoteworker") : (report.meta["remoteworker"] = String(s))
        nb.kernel = _select_kernel(nb.path, report)            # remote attach vs local, per the meta
        build_dependencies!(report)
        # New worker → empty namespace → re-run every cell (this is what drives prepare!→attach). Cells
        # left FRESH would give the runner nothing to do and the worker would never be reached. See reset!.
        _drop_runs!(nb)
        ReportEngine.reset_all!(report)
        report.meta["hydrating"] = true
        delete!(report.meta, "hydrate_error")
        nb.version += 1
    end
    _broadcast(nb, "restart")
    @async begin
        try
            _self_heal_locked!(nb)                              # see restart_kernel!'s comment: same wipe pattern
            _drain!(nb)                                        # first eval → prepare! attaches to the worker
        catch e
            @warn "KaimonSlate: remote-worker switch re-run failed" exception = (e, catch_backtrace())
        finally
            lock(nb.lock) do; delete!(nb.report.meta, "hydrating"); nb.version += 1; end
            try; _broadcast(nb, string(nb.version)); catch; end
        end
    end
    return nb
end

# Move this notebook's worker onto (or off) an SSH host, PROVISIONING + spawning there and connecting
# over CURVE/tunnel. `spec` = "ssh_host[,transport]" (transport = tunnel|direct); "" ⇒ local.
# `scope` picks which run-location LAYER this sets (see `_effective_runon`):
#   :session  (default) — runtime-only override, wins for this session, never written to the `.jl`.
#   :notebook           — DURABLE override, persisted in the Slate.config footer (and clears any session temp).
#   :clear              — drop BOTH the session and notebook overrides → fall back to the global default / local.
# Either way: tear down the old kernel → re-pick via `_select_kernel` → stale all cells → async re-run
# (which drives prepare!→provision+spawn on the new host).
function set_run_on!(nb::LiveNotebook, spec::AbstractString; scope::Symbol = :session)
    remotehost = ""
    # Phase 1 (locked): apply the layer change and decide switch vs no-op. We do NOT tear the kernel down
    # here — a switch first interrupts the in-flight run OUTSIDE the lock (a gate round-trip mustn't hold
    # nb.lock), so changing where the notebook runs stops the current evaluation immediately.
    unchanged = lock(nb.lock) do
        before = strip(String(_effective_runon(nb.report)))   # where it runs NOW
        s = strip(String(spec))
        if scope === :clear
            delete!(nb.report.meta, "runon_session"); delete!(nb.report.meta, "runon")
        elseif scope === :notebook
            isempty(s) ? delete!(nb.report.meta, "runon") : (nb.report.meta["runon"] = String(s))
            delete!(nb.report.meta, "runon_session")       # a durable choice supersedes a session temp
        else  # :session
            isempty(s) ? delete!(nb.report.meta, "runon_session") : (nb.report.meta["runon_session"] = String(s))
        end
        # If the EFFECTIVE destination is identical (e.g. "save the current remote to the notebook" — only
        # the layer that owns the choice changed), the worker stays exactly as-is: no teardown, no re-run.
        # Just bump the version so the source badge refreshes; the footer persist happens below.
        if strip(String(_effective_runon(nb.report))) == before
            nb.version += 1
            return true
        end
        return false
    end
    scope === :session ||     # notebook/clear change the durable footer → write the .jl
        _persist!(nb; label = (scope === :clear || isempty(strip(String(spec)))) ? "run local" : "run on · $(strip(String(spec)))")
    if unchanged
        try; _broadcast(nb, string(nb.version)); catch; end    # refresh state (source badge) — worker untouched
        return nb
    end
    # Actually switching → stop the current evaluation NOW (don't drain it), then tear down + re-pick.
    _interrupt_inflight!(nb)
    try; ReportEngine.shutdown!(nb.kernel); catch; end         # blocking teardown — OFF nb.lock (local killed; remote detached)
    with_report(nb) do report
        nb.kernel = _select_kernel(nb.path, report)
        remotehost = (nb.kernel isa ReportEngine.GateKernel && nb.kernel.target isa ReportEngine.RemoteTarget) ?
                     nb.kernel.target.ssh_host : ""
        build_dependencies!(report)
        # The new worker has an EMPTY namespace → every cell must re-run on it. Invalidate all cells so
        # `_drain!` re-evaluates them; mirrors ReportEngine.reset!.
        _drop_runs!(nb)
        ReportEngine.reset_all!(report)
        delete!(report.meta, "hydrate_error")
        report.meta["hydrating"] = true
        # Tell the banner this is a remote bring-up (provision + connect can take minutes) rather than a
        # plain re-run — so the UI stops implying it's "running cells" while the worker isn't even up yet.
        isempty(remotehost) ? delete!(report.meta, "hydratingKind") :
            (report.meta["hydratingKind"] = "remote"; report.meta["hydratingHost"] = remotehost)
        nb.version += 1
    end
    _broadcast(nb, "restart")
    @async begin
        try
            # For a remote target, bring the worker up ONCE up front (provision → spawn → connect). This is
            # the interception point: a spawn/provision failure becomes a SINGLE notebook-level error
            # (the hydrate-error banner) instead of the identical error stamped onto every cell. Only once
            # the worker is really connected do we run the cells.
            _self_heal_locked!(nb)                              # see restart_kernel!'s comment: same wipe pattern
            isempty(remotehost) || ReportEngine.prepare!(nb.kernel, nb.report)
            # Worker is connected now — the "provisioning & connecting…" bring-up is DONE, so drop that
            # banner before the cells run (it otherwise lingers through the whole run, still implying we're
            # spinning the host up). The normal k/N run pill takes over as cells stream in.
            if !isempty(remotehost)
                lock(nb.lock) do
                    delete!(nb.report.meta, "hydrating")
                    delete!(nb.report.meta, "hydratingKind")
                    delete!(nb.report.meta, "hydratingHost")
                    nb.version += 1
                end
                try; _broadcast(nb, string(nb.version)); catch; end
            end
            _drain!(nb)
        catch e
            msg = sprint(showerror, e)
            lock(nb.lock) do
                nb.report.meta["hydrate_error"] = msg
                _drop_runs!(nb)
                for c in nb.report.cells; c.output = nothing; end  # nothing ran → no per-cell errors
            end
            @warn "KaimonSlate: run-on bring-up failed" host = remotehost exception = (e, catch_backtrace())
        finally
            lock(nb.lock) do
                delete!(nb.report.meta, "hydrating"); delete!(nb.report.meta, "hydratingKind"); delete!(nb.report.meta, "hydratingHost")
                nb.version += 1
            end
            try; _broadcast(nb, string(nb.version)); catch; end
        end
    end
    return nb
end

# The version of `name` in the user's GLOBAL default env (~/.julia/environments/v#.#) — where a notebook
# resolves a package it doesn't carry itself. "" if absent. Line-scans the Manifest (no TOML dep).
function _global_pkg_version(name::AbstractString)
    mf = joinpath(first(Base.DEPOT_PATH), "environments", "v$(VERSION.major).$(VERSION.minor)", "Manifest.toml")
    isfile(mf) || return ""
    cur = ""
    for line in eachline(mf)
        m = match(r"^\[\[deps\.(.+?)\]\]\s*$", line)
        if m !== nothing; cur = String(m.captures[1]); continue; end
        startswith(strip(line), "[") && (cur = "")
        cur == String(name) || continue
        vm = match(r"^\s*version\s*=\s*\"(.*)\"\s*$", line)
        vm === nothing || return String(vm.captures[1])
    end
    return ""
end

# The gate worker's stdout/stderr log (eval output, prints, errors, package loads)
# — the debugging surface for "what is the worker doing". In-process kernels have
# no separate log (cells eval in the extension process).
function worker_log(nb::LiveNotebook; maxbytes::Int = 100_000)
    if nb.kernel isa GateKernel && nb.kernel.target isa ReportEngine.RemoteTarget
        # Remote worker: the raw log lives on the SSH host. Show the LOCAL orchestration log
        # (provision/spawn/connect steps + failures) followed by the ssh-fetched remote worker log,
        # so "what happened" is answerable from one place even when the remote never came up.
        io = IOBuffer()
        println(io, "═══ local orchestration log (", ReportEngine._remote_log_path(), ") ═══")
        println(io, ReportEngine.remote_log(; maxbytes = maxbytes ÷ 2))
        println(io, "\n═══ remote worker log (", nb.kernel.target.ssh_host, ") ═══")
        println(io, ReportEngine.fetch_remote_worker_log(nb.kernel; maxbytes = maxbytes ÷ 2))
        return String(take!(io))
    elseif nb.kernel isa GateKernel                      # real subprocess → tail its raw log
        path = nb.kernel.logpath
        (isempty(path) || !isfile(path)) && return "(worker not started yet)"
        s = read(path, String)
        return ncodeunits(s) > maxbytes ? "…(truncated; last $(maxbytes ÷ 1000)KB)…\n" * String(last(s, maxbytes)) : s
    end
    # In-process kernel: no separate log file, so synthesize an eval console from the
    # cells' captured output (state · duration · stdout · error).
    io = IOBuffer()
    println(io, "# in-process kernel — this notebook isn't in a Julia project, so cells eval in")
    println(io, "# the extension. Open it inside a project dir for a separate gate worker + raw log.\n")
    ran = false
    for c in nb.report.cells
        evaluates(c.kind) || continue
        o = c.output; o === nothing && continue
        ran = true
        println(io, "[$(c.id)]  $(lowercase(string(shown_state(c))))  ·  $(round(o.duration_ms; digits = 1))ms")
        st = rstrip(o.stdout)
        isempty(st) || println(io, "  " * replace(st, "\n" => "\n  "))
        o.exception === nothing || println(io, "  ERROR: " * replace(o.exception, "\n" => "\n  "))
        println(io)
    end
    ran || println(io, "(no code cells have run yet)")
    return String(take!(io))
end

# Locally-served models for the Settings dropdown, via an Ollama-compatible `/api/tags`.
# Both Ollama and vmlx (the MLX inference server for Apple Silicon) speak this protocol —
# Kaimon's OllamaBackend drives either, routed by an `ollama:` / `vmlx:` model prefix.
# Proxied through the server so the browser dodges cross-origin issues; best-effort —
# returns [] if that server isn't running.
function _tags_models(host::AbstractString)
    startswith(host, "http") || (host = "http://" * host)
    try
        r = HTTP.get(rstrip(host, '/') * "/api/tags"; connect_timeout = 2, request_timeout = 4, retry = false)
        d = JSON.parse(String(r.body))
        names = String[String(get(m, "name", "")) for m in get(d, "models", Any[])]
        # Drop embedding-only models — they can't run /api/chat, so they're useless as agents.
        return filter(n -> !isempty(n) && !occursin(r"embed"i, n), names)
    catch
        return String[]
    end
end
_ollama_models() = _tags_models(get(ENV, "OLLAMA_HOST", "http://127.0.0.1:11434"))
_vmlx_models()   = _tags_models(get(ENV, "VMLX_HOST", "http://127.0.0.1:8000"))

"Run a command for its stdout, giving up after `secs` rather than blocking a request handler."
function _capture(cmd::Cmd, secs::Real)
    out = Ref("")
    t = @async try; out[] = read(cmd, String); catch; end
    timedwait(() -> istaskdone(t), float(secs)) === :ok ? out[] : ""
end

# Models reachable through an ACP agent, for the same Settings dropdown. Kaimon's
# ACPClientBackend routes an `acp:<agent>:<model>` id to anything speaking the
# Agent Client Protocol, so these ids are returned ready to use rather than
# needing the browser to know the scheme. Listing shells out and the dropdown
# asks every time it opens, hence the cache; best-effort, [] if not installed.
const _ACP_MODEL_CACHE = Ref{Tuple{Float64,Vector{String}}}((0.0, String[]))
const _ACP_MODEL_TTL = 300.0

"""
Per-agent model enumeration: the ACP agent name, the executable that has to be on PATH, and how
to list its models.

`list` returns bare ids; an empty id selects the agent's configured default model. `_acp_models`
adds the `acp:<agent>[:<model>]` prefix. Agents differ in whether
they can be asked: opencode prints its catalogue, while `claude-agent-acp` only offers a list
inside a live session, so its ids are named here. `agent` must match Kaimon's `ACP_AGENTS`.

The claude ids are the `value` fields of the `model` entry in that agent's `configOptions`, and
nothing else is accepted — `default` is its name for the most capable model, not a placeholder to
be replaced with `opus`.
"""
const _ACP_MODEL_SOURCES = [
    (agent = "opencode", exe = "opencode",
     list = () -> (String(strip(l)) for l in split(_capture(`opencode models`, 8), '\n') if !isempty(strip(l)))),
    (agent = "claude", exe = "claude-agent-acp",
     list = () -> ["default", "sonnet", "haiku"]),
    # Codex publishes its catalogue inside a live session. Leave model selection to its own
    # configuration instead of hard-coding ids or starting an agent just to open Settings.
    (agent = "codex", exe = "codex-acp", list = () -> [""]),
]

function _acp_model_ids(sources = _ACP_MODEL_SOURCES; which = Sys.which)
    models = String[]
    for src in sources
        which(src.exe) === nothing && continue
        for id in src.list()
            push!(models, isempty(id) ? "acp:$(src.agent)" : "acp:$(src.agent):$id")
        end
    end
    models
end

function _acp_models()
    at, cached = _ACP_MODEL_CACHE[]
    (time() - at) < _ACP_MODEL_TTL && return cached
    models = _acp_model_ids()
    _ACP_MODEL_CACHE[] = (time(), models)
    models
end

include("export_typst.jl")   # export_pdf(nb) — publication-quality PDF via Typst (uses types defined above)
include("bib_remote.jl")     # a bibliography named by its address: fetched, cached, revalidated
include("collab.jl")         # writing a notebook together: a ticket to its room at a knowledge base
include("collab_source.jl")  # the repository a room's notebook is in, which a joined copy checks out
include("kb_data.jl")         # a notebook reading its knowledge base's data, through the hub
include("people_hub.jl")     # who each page is, for `slate_caller`, `slate_people` and `slate_emit(…; to)`
include("collab_keys.jl")    # whose hub a CURVE key is: the knowledge base vouches
include("collab_hub.jl")     # the hub in the room: direct channels to the other participants' hubs
include("collab_peer.jl")    # running a cell on another participant's worker, as its owner allows
include("memostore.jl")      # MemoStore (server-side copy — stateless, root passed explicitly): pack/unpack
include("export_bundle.jl")  # export_standalone(nb) / expand(jl) — self-contained single-source .jl

# Splice a notebook's `@use` entries into the shell's single `<script type="importmap">` (right
# after `"imports": {`), so front-end JS can `import` them. Values are JSON-encoded (safe for URLs /
# quotes). No-op when empty. Merged into the shell's own map rather than emitted as a second one; the
# base preact/htm/signals entries follow the injected ones, so on a key clash with those the base wins
# (duplicate JSON keys resolve last-wins). Entries that only become known after the page is served — a
# package's `provide_import!` from a `using` in this session — reach the open page as an appended map
# instead (see `state_json`, view.js `applyPackageImports`).
function _inject_imports(html::AbstractString, imports)
    (imports === nothing || isempty(imports)) && return String(html)
    entries = join(("  " * JSON.json(String(k)) * ": " * JSON.json(String(v)) * "," for (k, v) in imports), "\n  ")
    return replace(String(html), "\"imports\": {" => "\"imports\": {\n  " * entries; count = 1)
end

# Serve the front page with the last-known ledger (sites+targets, from the LOCAL cache — no gist round-
# trip) inlined, so the Sites section paints in the first frame instead of popping in a second later
# after the async /api/publish/ledger fetch. `null` on a fresh machine → the client falls back to fetch.
function _index_html()
    html = _with_settings(read(_INDEX_ASSET, String))
    # The ledger enriches the front page; it is not a precondition for serving it. Build AND
    # serialise inside the guard, so a bad entry costs the ledger rather than the page.
    js = try
        v = publish_ledger_view_cached()
        v === nothing ? "null" : replace(JSON.json(v), "</" => "<\\/")   # </script>-in-string guard
    catch e
        @warn "Kaimon Slate: front page served without the publish ledger" exception = (e, catch_backtrace())
        "null"
    end
    html = replace(html, "window.__SLATE_LEDGER__=null;" => "window.__SLATE_LEDGER__=" * js * ";"; count = 1)
    # The running version, read from the loaded package rather than written down anywhere — a string
    # baked into an asset goes stale the release after someone forgets it. Injected the same way as
    # the ledger so it paints in the first frame, and so the page needs no extra request to say what
    # it is. This is the first thing to ask for in a bug report, and until now nothing displayed it.
    ver = try; string(pkgversion(@__MODULE__)); catch; ""; end
    return replace(html, "window.__SLATE_VERSION__=null;" =>
                   "window.__SLATE_VERSION__=" * JSON.json(ver) * ";"; count = 1)
end

# Which Slate is answering on this port, and from where. The `slate` TUI attaches to whatever hub is
# already up — usually Kaimon's extension, which is a DIFFERENT install from the one the app was
# launched from. When an update moves the extension and Kaimon goes on running the copy it started
# with, the two disagree, and until this the disagreement was invisible from both ends.
_version_json() = Dict("version" => (try; string(pkgversion(@__MODULE__)); catch; ""; end),
                       "project" => something(pkgdir(@__MODULE__), ""))

# What the front page's version panel shows: this hub as a running thing. What is running (versions,
# where it was loaded from, whether that copy changed since), how it was started (by Kaimon as an
# extension, or on its own), and what it is running on. Each probe is guarded on its own, so one
# that fails costs its line and not the panel.
function _hub_info_json(h)
    tryget(f, dflt = "") = try; f(); catch; dflt; end
    loaded(name) = (for m in values(Base.loaded_modules); nameof(m) === Symbol(name) && return m; end; nothing)
    pkgver(name) = (m = loaded(name); m === nothing ? "" : tryget(() -> string(pkgversion(m))))
    dir = something(pkgdir(@__MODULE__), "")
    git(args...) = tryget(() -> readchomp(pipeline(`git -C $dir $args`; stderr = devnull)))
    checkout = !isempty(dir) && ispath(joinpath(dir, ".git"))   # a worktree's .git is a file
    ext = get(ENV, "KAIMON_EXTENSION", "")
    rv = tryget(revise_status, Dict{String,Any}())
    started = _HUB_STARTED[]
    return Dict{String,Any}(
        "slate" => Dict{String,Any}(
            "version" => tryget(() -> string(pkgversion(@__MODULE__))),
            "path" => dir,
            "checkout" => checkout,
            "commit" => checkout ? git("rev-parse", "--short", "HEAD") : "",
            "branch" => checkout ? git("rev-parse", "--abbrev-ref", "HEAD") : "",
            "modified" => checkout ? count(!isempty, split(git("status", "--porcelain", "--untracked-files=no"), '\n')) : 0,
            "sourceChanged" => tryget(_hub_src_stale, false),
            "revise" => get(rv, "active", false),
            "extensionsBase" => pkgver("SlateExtensionsBase")),
        "mode" => Dict{String,Any}(
            "extension" => !isempty(ext),
            "namespace" => ext,
            "agent" => tryget(_agent_available, false),
            "kaimon" => pkgver("Kaimon"),
            "kaimonGate" => pkgver("KaimonGate")),
        "hub" => Dict{String,Any}(
            "url" => _hub_url(h),
            "bind" => h.host,
            "port" => h.port,
            "pid" => getpid(),
            "started" => started,
            "uptimeSec" => started == 0 ? 0.0 : round(time() - started; digits = 1),
            "notebooks" => tryget(() -> length(h.notebooks), 0),
            "config" => tryget(SlateHome.config_home),
            "data" => tryget(SlateHome.data_home),
            "cache" => tryget(SlateHome.cache_home)),
        "system" => Dict{String,Any}(
            "julia" => string(VERSION),
            "threads" => "$(Threads.nthreads(:default)) + $(Threads.nthreads(:interactive)) interactive",
            "os" => string(Sys.KERNEL, " ", Sys.ARCH),
            "cpus" => Sys.CPU_THREADS,
            "memoryGB" => round(Sys.total_memory() / 2^30; digits = 1),
            "freeGB" => round(Sys.free_memory() / 2^30; digits = 1),
            "host" => gethostname()))
end

# ── Project source browser (the Files tab) ────────────────────────────────────────────────────────
# The notebook develops its OWN package: `project/src` + `project/notebooks`. These helpers back the
# Files tab — browse + edit text source under the notebook's project root, path-guarded. A save just
# writes to disk; the worker's Revise hot-reload watcher picks it up exactly like an external edit.
const _TREE_SKIP_DIRS = Set{String}([".git", ".julia", "node_modules", "compiled", "build",
                                     ".cache", "__pycache__", ".vscode", ".claude", ".ipynb_checkpoints"])
# Never worth showing, even when hidden files are revealed — OS/editor droppings, not project content.
const _TREE_SKIP_FILES = Set{String}([".DS_Store", "Thumbs.db", ".gitkeep"])
# Extensions that open in the built-in CM6 text editor. Source, config, and the web assets a
# notebook pulls in (`.js`/`.css`/`.html`/`.json`/…) — the whole point of the browser is to edit
# the files a notebook references, not just its Julia source.
const _TREE_TEXT_EXTS = Set{String}([
    ".jl", ".toml", ".md", ".markdown", ".txt", ".text", ".r", ".py", ".qmd", ".csv", ".tsv",
    ".js", ".mjs", ".cjs", ".jsx", ".ts", ".tsx", ".css", ".scss", ".less", ".html", ".htm",
    ".json", ".jsonl", ".ndjson", ".xml", ".yaml", ".yml", ".ini", ".cfg", ".conf", ".properties",
    ".sh", ".bash", ".zsh", ".fish", ".glsl", ".wgsl", ".frag", ".vert", ".comp",
    ".c", ".h", ".hpp", ".cc", ".cpp", ".rs", ".go", ".lua", ".sql", ".tex", ".typ", ".log",
])
# Text files with no usable extension — a dotfile IS its name (`splitext(".gitignore")` yields no
# extension), and the conventional extensionless project files are text too. Everything else without
# an extension stays "binary" (the read route still guards on UTF-8, so a mistake is recoverable).
const _TREE_TEXT_NAMES = Set{String}([
    ".gitignore", ".gitattributes", ".gitmodules", ".dockerignore", ".editorconfig", ".env",
    ".npmrc", ".prettierrc", ".eslintrc", ".babelrc",
    ".slateignore",                     # ours, and the same shape as the `.gitignore` beside it
    "Dockerfile", "Makefile", "LICENSE", "README", "CITATION", "Procfile", "Justfile",
])
# Media that render inline via the notebook's `/n/{id}/asset/**` byte route (no base64-through-JSON).
const _TREE_IMG_EXTS   = Set{String}([".png", ".jpg", ".jpeg", ".gif", ".webp", ".svg", ".ico", ".bmp", ".avif"])
const _TREE_AUDIO_EXTS = Set{String}([".mp3", ".wav", ".ogg", ".oga", ".flac", ".m4a", ".aac", ".opus"])
const _TREE_VIDEO_EXTS = Set{String}([".mp4", ".webm", ".mov", ".m4v", ".ogv"])
# Largest file we'll inline into the JSON editor payload; media/binary stream via the asset route instead.
const _TREE_TEXT_MAX = 4_000_000

# Classify a file by extension for the Files tab: "image"/"audio"/"video" preview inline, "text"
# opens in the editor, "binary" gets a guarded info card. `.svg` counts as an image (preview by
# default) but is still text — the client's "open as text" reads it through `?as=text`.
function _file_kind(name::AbstractString)
    name in _TREE_TEXT_NAMES && return "text"
    e = lowercase(splitext(name)[2])
    e in _TREE_IMG_EXTS   && return "image"
    e in _TREE_AUDIO_EXTS && return "audio"
    e in _TREE_VIDEO_EXTS && return "video"
    e in _TREE_TEXT_EXTS  && return "text"
    return "binary"
end

# Is this `.jl` a Slate notebook (rather than module/script source)? The Files tree marks those so
# they can be OPENED as notebooks instead of only text-edited, and the open box routes a plain script
# to "new notebook" instead. A notebook's cells start with a column-0 `#%%` (the parser's own header
# rule, after the preamble at worst) and a self-contained bundle carries the `# ╔═╡ Slate.` footer, so
# a bounded head + tail read decides it without re-reading every module file on each tree load.
const _NB_SNIFF_HEAD = 64 * 1024
const _NB_SNIFF_TAIL = 8 * 1024
function _is_notebook_file(path::AbstractString)
    lowercase(splitext(path)[2]) == ".jl" || return false
    try
        sz = filesize(path)
        open(path, "r") do io
            head = String(read(io, min(sz, _NB_SNIFF_HEAD)))
            (startswith(head, "#%%") || occursin("\n#%%", head)) && return true
            # Line-anchored as the parser reads footers, so a docstring that mentions the marker is not one.
            footer(txt) = startswith(txt, "# ╔═╡ Slate.") || occursin("\n# ╔═╡ Slate.", txt)
            if sz > _NB_SNIFF_TAIL
                seek(io, sz - _NB_SNIFF_TAIL)
                return footer(String(read(io)))
            end
            return footer(head)
        end
    catch
        false
    end
end

# The notebook's project root (its parent project dir — the `@asset` base). "" ⇒ in-process / no project.
_proj_root(nb::LiveNotebook) = String(get(nb.report.meta, "assetbase", ""))

# Resolve `rel` under `root` and confine it there: the result must BE `root` or sit beneath it.
# Returns the normalized absolute path, or `nothing` if it escapes.
#
# The single implementation of the containment rule. It had been hand-inlined at six call sites in
# three variants, and three of those tested `startswith(p, root * "/")` with a hard-coded forward
# slash — on Windows `normpath` emits backslashes, so that comparison is false for every path inside
# the root and the guard rejects everything (or, written the other way round, admits everything).
# Comparing against `path_separator` is what makes it hold on both.
function _confined_path(root::AbstractString, rel::AbstractString)
    isempty(root) && return nothing
    rp = normpath(String(root))
    r = strip(String(rel), ['/', '\\'])
    # `joinpath(rp, "")` keeps a trailing separator, so an empty `rel` would hand back `root/` where
    # every other input yields a clean path. Return the root itself.
    ap = isempty(r) ? rp : normpath(joinpath(rp, r))
    sep = Base.Filesystem.path_separator
    (ap == rp || startswith(ap, endswith(rp, sep) ? rp : rp * sep)) || return nothing
    return ap
end

# Confine a client-supplied RELATIVE path to `root`: reject absolute paths and any `..` escape.
# Returns the normalized absolute path, or "" if the root is unset or the path escapes.
function _safe_proj_path(root::AbstractString, rel::AbstractString)
    (isempty(root) || isempty(rel) || isabspath(rel)) && return ""
    return something(_confined_path(root, rel), "")
end

# Project tree under `root`: dirs (that contain something) before files, alphabetical, skipping
# VCS/build noise. Each node carries a `kind` (text/image/audio/video/binary) so the client can route
# the click (edit vs preview vs download). Each node: {name, path (root-relative), dir}; files add
# {kind, bytes, mtime}, dirs carry `children`; a dotfile/dotdir adds `hidden`.
# `hidden = true` reveals dotfiles and dot-dirs — `.gitignore`, `.JuliaFormatter.toml`,
# `.github/workflows/*` are real, editable project files. `_TREE_SKIP_DIRS` (`.git`, caches) is
# skipped either way: those aren't hand-edited and would swamp the tree.
function _proj_tree(root::AbstractString, dir::AbstractString; depth::Int = 0, hidden::Bool = false)
    nodes = Any[]
    depth > 10 && return nodes
    entries = try; sort!(readdir(dir)); catch; return nodes; end
    _skip(name) = isempty(name) || (!hidden && startswith(name, "."))
    for name in entries                                    # directories first
        (_skip(name) || name in _TREE_SKIP_DIRS) && continue
        p = joinpath(dir, name); isdir(p) || continue
        kids = _proj_tree(root, p; depth = depth + 1, hidden = hidden)
        isempty(kids) && continue                          # prune dirs with nothing visible inside
        n = Dict{String,Any}("name" => name, "path" => relpath(p, root), "dir" => true, "children" => kids)
        startswith(name, ".") && (n["hidden"] = true)
        push!(nodes, n)
    end
    for name in entries                                    # then files, tagged by kind
        (_skip(name) || name in _TREE_SKIP_FILES) && continue
        p = joinpath(dir, name); isfile(p) || continue
        n = Dict{String,Any}("name" => name, "path" => relpath(p, root), "dir" => false,
                             "kind" => _file_kind(name),
                             "bytes" => (try; filesize(p); catch; 0; end),
                             "mtime" => (try; mtime(p); catch; 0.0; end))
        startswith(name, ".") && (n["hidden"] = true)
        _is_notebook_file(p) && (n["notebook"] = true)     # openable as a notebook, not just editable
        push!(nodes, n)
    end
    return nodes
end

# True when the file on disk has moved since the client read it — the lost-update guard for a save.
# `base` is the mtime the client was handed by GET /api/file; a missing/zero base opts out.
_mtime_conflict(ap::AbstractString, base) =
    isfile(ap) && base isa Real && base > 0 && abs(mtime(ap) - Float64(base)) > 1e-6

# Structural file operation inside a project root: rename/move, duplicate, delete, mkdir. Returns
# `(status, payload)` — 200 with a Dict for the route to serialise, or an error status with a
# message. Every path is confined to `root` by `_safe_proj_path`, and `selfpath` (the notebook's own
# source, absolute) is refused: renaming or deleting it would cut the running session loose.
# Deleting a directory needs `recursive` (the client confirms against a counted preview).
function _file_op(root::AbstractString, selfpath::AbstractString, op::AbstractString;
                  path::AbstractString = "", to::AbstractString = "", recursive::Bool = false)
    isempty(root) && return (409, "notebook has no project root")
    ap = _safe_proj_path(root, path)
    isempty(ap) && return (400, "bad or out-of-project path")
    isself(p) = !isempty(selfpath) && normpath(p) == normpath(selfpath)
    dest() = isempty(to) ? "" : _safe_proj_path(root, to)
    if op == "rename"
        isself(ap) && return (409, "can't rename the notebook's own file from here")
        ispath(ap) || return (404, "no such file or directory")
        dst = dest()
        isempty(dst) && return (400, "bad or out-of-project destination")
        ispath(dst) && return (409, "destination already exists")
        try; mkpath(dirname(dst)); mv(ap, dst); catch e
            return (500, "rename failed: " * first(sprint(showerror, e), 200)); end
        return (200, Dict{String,Any}("ok" => true, "path" => relpath(dst, root)))
    elseif op == "duplicate"
        isfile(ap) || return (400, "only files can be duplicated")
        dst = dest()
        if isempty(dst)                                  # auto-name: name-copy.ext, uniquified
            stem, ext = splitext(ap); dst = stem * "-copy" * ext; i = 1
            while ispath(dst); i += 1; dst = stem * "-copy$(i)" * ext; end
        end
        ispath(dst) && return (409, "destination already exists")
        try; mkpath(dirname(dst)); cp(ap, dst); catch e
            return (500, "duplicate failed: " * first(sprint(showerror, e), 200)); end
        return (200, Dict{String,Any}("ok" => true, "path" => relpath(dst, root)))
    elseif op == "delete"
        isself(ap) && return (409, "can't delete the notebook's own file from here")
        ispath(ap) || return (404, "no such file or directory")
        isdir(ap) || return _rm_ok(ap, root, false)
        recursive || return (409, "deleting a directory needs recursive:true")
        # A directory holding the notebook's own source would take it with it.
        for (d, _, names) in walkdir(ap), n in names
            isself(joinpath(d, n)) && return (409, "that directory holds the notebook's own file")
        end
        return _rm_ok(ap, root, true)
    elseif op == "mkdir"
        ispath(ap) && return (409, "path already exists")
        try; mkpath(ap); catch e
            return (500, "mkdir failed: " * first(sprint(showerror, e), 200)); end
        return (200, Dict{String,Any}("ok" => true, "path" => relpath(ap, root), "dir" => true))
    end
    return (400, "unknown op (expected rename/duplicate/delete/mkdir)")
end
function _rm_ok(ap, root, recursive)
    try; rm(ap; recursive = recursive, force = false); catch e
        return (500, "delete failed: " * first(sprint(showerror, e), 200)); end
    return (200, Dict{String,Any}("ok" => true, "path" => relpath(ap, root), "deleted" => true))
end

# ── Portable data-dir transport: sync `datadir()` to a remote worker ────────────────────────────────
# When a cell runs on a REMOTE worker, its `@sfile`/`datadir()` files must be present there. We
# content-address each datadir file into the local CAS (`MemoStore.put_blob`) and ship it over the SAME
# dedup-aware blob data channel the memo/boundary transport uses (`push_blob!`); the worker copies each
# into its own `datadir()` (`__slate_materialize_datadir`). Once per (nb, remote kernel), skipped when
# unchanged (a manifest signature) and when the dst shares our filesystem (local / localhost region);
# mtime-cached so an unchanged multi-GB file is never re-hashed. Reuses the transport, adds no socket.
const _DATADIR_LOCK = ReentrantLock()
const _DATADIR_SYNCED = Dict{Tuple{String,UInt},UInt}()             # (nb id, dst objectid) → last manifest sig
const _DATADIR_SHACACHE = Dict{Tuple{String,Float64,Int},String}()  # (path, mtime, size) → sha (skip re-hash)
function _sync_datadir_to!(nb::LiveNotebook, dst_k; cell_id::AbstractString = "")
    (dst_k isa ReportEngine.GateKernel && dst_k.target isa ReportEngine.RemoteTarget) || return nothing
    # A localhost region shares our filesystem — its `datadir()` resolves to the SAME path, so the
    # files are already there. Skip the pointless (and slow) content-address + push.
    host = String(dst_k.target.ssh_host)
    (isempty(host) || host in ("localhost", "127.0.0.1", "::1") || host == gethostname()) && return nothing
    # Only a LIVE, connected region kernel — never hash the datadir or dial a dead host for a region
    # that was merely DECLARED (regionon footer) but isn't actually up.
    (try; dst_k.conn !== nothing; catch; false; end) || return nothing
    root = _proj_root(nb); (isempty(root) || !isdir(joinpath(root, "data"))) && return nothing
    ddir = joinpath(root, "data")
    cas = joinpath(ReportEngine._slate_cache_dir(), "memo")
    # Drive the running cell's progress bar (SSE) — a multi-GB DuckDB push is otherwise a silent
    # multi-minute stall with no indication of what's happening. Off (cell_id empty) ⇒ no reporting.
    pid = "datadir-" * String(cell_id)
    prog(frac, msg, done) = isempty(cell_id) ? nothing :
        (try; ReportEngine._do_userprog(nb.report.id, cell_id, pid, Float64(frac), msg, done); catch; end; nothing)
    files = Any[]; fbytes = Int[]
    for (dir, _, names) in walkdir(ddir), name in names
        p = joinpath(dir, name)
        st = try; stat(p); catch; continue; end
        (st.size == 0 || islink(p)) && continue
        ckey = (p, st.mtime, Int(st.size))
        h = lock(_DATADIR_LOCK) do; get(_DATADIR_SHACACHE, ckey, ""); end
        if isempty(h)
            # First sight of a (possibly large) file — content-addressing reads the whole thing, so a
            # 166 MB DuckDB is minutes right here. Say so; the sha is mtime-cached, so re-runs are instant.
            prog(0.0, "⇄ data: hashing $(relpath(p, ddir)) ($(round(Int, st.size / 2^20)) MB)…", false)
            h = try; String(MemoStore.put_blob(io -> open(f -> write(io, f), p), cas)[1]); catch; ""; end
            isempty(h) && continue
            lock(_DATADIR_LOCK) do; _DATADIR_SHACACHE[ckey] = h; end
        end
        push!(files, Dict{String,Any}("rel" => relpath(p, ddir), "hash" => h)); push!(fbytes, Int(st.size))
    end
    isempty(files) && return nothing
    sig = hash(sort!([String(f["hash"]) for f in files]))
    skey = (nb.id, _worker_key(dst_k))   # ns_gen-folded: a swapped worker's empty datadir re-materialises
    lock(_DATADIR_LOCK) do; get(_DATADIR_SYNCED, skey, UInt(0)); end == sig && return nothing
    ep = try; ReportEngine._data_endpoint!(dst_k.target, dst_k); catch; return nothing; end
    total = max(sum(fbytes), 1); moved = 0
    for (i, f) in enumerate(files)
        prog(moved / total, "⇄ data → $host: $(f["rel"]) [$i/$(length(files))] " *
             "($(round(Int, moved / 2^20))/$(round(Int, total / 2^20)) MB)", false)
        try; ReportEngine.push_blob!(ep.ip, ep.port, String(f["hash"]); server_key = ep.server_key); catch; end
        moved += fbytes[i]
    end
    prog(1.0, "⇄ data → $host: placing $(length(files)) file(s)…", false)
    try
        ReportEngine._tool(dst_k, "__slate_materialize_datadir", Dict{String,Any}("files" => files); timeout = 600.0)
    catch e
        prog(1.0, "⇄ data sync to $host failed", true)
        ReportEngine._rlog("datadir sync: materialize failed on $host — $(first(sprint(showerror, e), 160))")
        return nothing
    end
    prog(1.0, "", true)   # clear the bar
    lock(_DATADIR_LOCK) do; _DATADIR_SYNCED[skey] = sig; end
    ReportEngine._rlog("datadir sync → $host: $(length(files)) file(s)")
    return nothing
end

# Sanitized download filename for an export: notebook base name with unsafe chars folded to `_`,
# plus the given extension (which INCLUDES the leading dot, e.g. ".html", ".typ.tar.gz").
_download_name(nb, ext) = replace(splitext(basename(nb.path))[1], r"[^A-Za-z0-9_.-]" => "_") * ext

# Read an MB-valued query param (`key`) and convert to a byte budget: absent or unparseable ⇒ `default`.
_mb_budget(qp, key, default) = begin
    s = get(qp, key, "")
    isempty(s) ? default : (v = tryparse(Float64, s); v === nothing ? default : round(Int, v * 1024^2))
end

# Content column width in px from the `width` query param: "full" ⇒ 0 (100%), unset/bad ⇒ 900.
_width_px(qp) = begin
    wq = get(qp, "width", "")
    wq == "full" ? 0 : (v = tryparse(Int, wq); v === nothing ? 900 : v)
end

# Region display names the DAG actually shows (declared footer ∪ cell-tagged), deduped and non-empty.
_nb_display_regions(nb) = begin
    names = unique(String[String(get(d, "name", "")) for d in _regions_json(nb)])
    filter!(!isempty, names)
    names
end

# Shared PDF/Typst export options extracted from the query params (both call sites are identical).
_pdf_export_opts(qp, nb) = begin
    _lay = get(qp, "layout", "article")
    (; include_source = get(qp, "source", _lay == "slides" ? "0" : "1") != "0",
       style = get(qp, "style", "article"),
       columns = something(tryparse(Int, get(qp, "columns", "1")), 1),
       theme = get(qp, "theme", "light"),
       charttheme = get(qp, "charttheme", ""),
       override = get(qp, "override", "0") == "1",
       code = get(qp, "code", "normal"),
       body = get(qp, "body", ""),
       include_params = get(qp, "params", "0") == "1",
       layout = _lay, notes = get(qp, "notes", "0") == "1",
       level = get(nb.report.meta, "slidelevel", 2),
       outputs = get(qp, "outputs", "all"))
end

# Telemetry history for one of the hub's OWN workers, by port. The ring is keyed by connection name
# (a notebook's main and region kernels each get their own series), so the port — which is what the
# monitor UI carries — has to be resolved back to a live kernel first. `[]` if it's gone or never
# streamed a sample. Mirrors `ReportEngine.worker_stats_history` for the remote case.
# The telemetry of a notebook's worker for `side` ("" the main kernel), whichever process that is now. A
# restart puts a new worker on another port, so a view that names the side keeps following it; the
# answer says where it runs now, and whether it is connected yet.
function _side_telemetry(h::Hub, nbid::AbstractString, side::AbstractString, since::Real)
    nb, k = _side_kernel(h, nbid, side)
    nb === nothing && return Dict("ok" => false, "error" => "the notebook is not open")
    k === nothing && return Dict("ok" => false, "error" => "no worker for this side")
    conn = k.conn
    cn = conn === nothing ? "" : (try; String(conn.name); catch; ""; end)
    st = isempty(cn) ? nothing : ReportEngine.kernel_stats(cn)
    hist = st === nothing ? Any[] : st.history
    runs = _runs_since(nb.id, isempty(side) ? "local" : side, since)
    return Dict("ok" => true, "connected" => conn !== nothing, "port" => k.port,
                "host" => k.target isa ReportEngine.RemoteTarget ? k.target.ssh_host : "local",
                "samples" => [_sample_full(s) for s in hist if s.rcv > since],
                "runs" => [_run_json(r) for r in runs])
end

# A notebook and its worker for `side` ("" the main kernel); `nothing` for whichever is not there.
function _side_kernel(h::Hub, nbid::AbstractString, side::AbstractString)
    nb = lock(h.lock) do; get(h.notebooks, String(nbid), nothing); end
    nb === nothing && return nothing, nothing
    k = isempty(side) ? nb.kernel : lock(_REGION_LOCK) do; get(_REGION_KERNELS, (nb.id, String(side)), nothing); end
    return nb, k isa ReportEngine.GateKernel ? k : nothing
end

# The cell runs that ended after `since` on the worker at `host`:`port`, from the open notebook whose
# kernel it is. `host` is "local" for this machine, else the host the worker runs on or is reached
# through.
function _worker_runs(h::Hub, host::AbstractString, port::Int, since::Real)
    nbs = lock(h.lock) do; collect(values(h.notebooks)); end
    for nb in nbs, k in _nb_kernels(nb)
        (k isa ReportEngine.GateKernel && k.port == port) || continue
        t = k.target
        if host == "local"
            t isa ReportEngine.RemoteTarget && continue
        else
            t isa ReportEngine.RemoteTarget || continue
            (t.ssh_host == host || (v = ReportEngine.via(t.ssh_host); v !== nothing && v.host == host)) || continue
        end
        return _runs_since(nb.id, _kernel_side_label(nb, k), since)
    end
    return Any[]
end

# Stop the worker process an open notebook's kernel spawned on this machine. The kernel stays: its
# next run finds the process gone and starts a new one with every cell stale, the same recovery as a
# worker that crashed. Kills only a process this hub spawned, found by its gate port.
function _reap_local_worker!(h::Hub, port::Int)
    nbs = lock(h.lock) do; collect(values(h.notebooks)); end
    for nb in nbs, k in _nb_kernels(nb)
        (k isa ReportEngine.GateKernel && k.port == port && !(k.target isa ReportEngine.RemoteTarget)) || continue
        p = k.proc
        (p === nothing || !process_running(p)) && return false
        kill(p)
        return true
    end
    return false
end

function _local_kernel_history(h::Hub, port::Int)
    nbs = lock(h.lock) do; collect(values(h.notebooks)); end
    for nb in nbs, k in _nb_kernels(nb)
        (k isa ReportEngine.GateKernel && k.port == port && k.conn !== nothing) || continue
        cn = try; String(k.conn.name); catch; ""; end
        isempty(cn) && continue
        st = ReportEngine.kernel_stats(cn)
        st === nothing || return st.history
    end
    return Any[]
end

# A region's worker state changed: the facts are refreshed, and `f`, when given, runs for each notebook
# with a cell on that region (an event its page shows, beside the facts).
#
# Off the request, because it takes each notebook's lock and the caller must not wait on that. At
# module scope rather than inside `_make_router`, where every handler closes over one shared scope
# and a loop variable would be an assignment they all see. `done`, when given, runs once every
# notebook has been told. Returns the task that tells them, or `nothing` when there is nothing to run.
function _announce_region_change!(h, name::AbstractString, f = nothing; done = nothing)
    facts_changed!()
    (f === nothing && done === nothing) && return nothing
    return Threads.@spawn try
        if f !== nothing
            for anb in lock(h.lock) do; collect(values(h.notebooks)); end
                uses = lock(anb.lock) do; any(c -> _cell_region(c) == name, anb.report.cells); end
                uses && (try; f(anb); catch; end)
            end
        end
    catch e
        ReportEngine._rlog("region[$name]: announcing the change failed — " *
                           first(sprint(showerror, e), 120))
    finally
        done === nothing || (try; done(); catch; end)
    end
end

# Whether a cell of an open notebook waits in the queue of region `name`. A rejected submission
# leaves such cells with no placement task running, so this is the request a release withdraws.
_region_waits(h, name::AbstractString) =
    any(lock(h.lock) do; collect(values(h.notebooks)); end) do nb
        lock(nb.lock) do
            any(c -> c.state == BLOCKED && c.blocked == WAIT_QUEUED && c.blocked_region == name,
                nb.report.cells)
        end
    end

# Restart a region's idle clock because someone is still using it. Every page that uses the region
# is told, so an idle notice still open on another page closes.
function _keep_region!(h, name::AbstractString)
    _region_used!(name)
    _announce_region_change!(h, name, nb -> _push_alloc_event!([nb], name, "kept"))
    return nothing
end

"""
    _release_region!(h, r) -> (; ok, left, told)

Release the allocation of region `r` on request from a page or an agent. `ok` says whether the
scheduler confirmed the release; when it did not, `left` is what it lists under the job name
afterwards (`nothing` when it could not be asked). `told` is the task that tells the pages, or
`nothing` without a hub.

The request is gone when the release succeeds or the scheduler lists nothing, and the cells waiting
in its queue then wait for a run in every notebook that uses the region. A withdrawal can arrive
before the placement task has submitted the job, so the withdrawal stamp tells that task to release
whatever it submits. The stamp is set again once the cells have stopped waiting, so a task the
supervisor started for them during the release counts as withdrawn too. When the scheduler still
lists the job, the request stands: the stamp is undone and the task in flight keeps serving it.
"""
function _release_region!(h, r)
    t = time()
    prev = _stamp_withdraw!(r.name, t)
    ok = ReportEngine.region_release!(r; why = "released on request")
    left = ok ? nothing : ReportEngine.region_allocation(r)
    gone = ok || (left !== nothing && left.state === :none)
    gone || lock(_PLACING_LOCK) do
        get(_WITHDRAWN_AT, r.name, nothing) == t || return
        prev === nothing ? delete!(_WITHDRAWN_AT, r.name) : (_WITHDRAWN_AT[r.name] = prev)
    end
    h === nothing && return (; ok, left, told = nothing)
    told = gone ? _announce_region_change!(h, r.name, nb -> begin
                      _withdraw_region_waits!(nb, r.name)
                      _push_alloc_event!([nb], r.name, "released"; reason = "manual")
                  end; done = () -> _stamp_withdraw!(r.name)) :
                  _announce_region_change!(h, r.name)
    return (; ok, left, told)
end

# What the scheduler-use dashboard shows for one host: the counts held in memory (last minute, last ten,
# since the hub started) and, from the history file, one bar per minute over the last `hours` with what
# those minutes held by command and by the function that sent it.
function _sched_calls_view(host::AbstractString, hours::Real)
    SW = ReportEngine.Sweep
    live = something(findfirst(c -> c.host == host, SW.sched_calls()), 0)
    c = live == 0 ? nothing : SW.sched_calls()[live]
    from = floor(Int, (time() - hours * 3600) / 60)
    perminute = Dict{Int,Int}(); by = Dict{String,Int}()
    add!(m, d) = for (k, n) in d
        perminute[m] = get(perminute, m, 0) + n; by[k] = get(by, k, 0) + n
    end
    p = SW._sched_history_path()
    if isfile(p)
        for line in eachline(p)
            occursin(host, line) || continue
            r = try; JSON.parse(line); catch; continue; end
            get(r, "host", "") == host || continue
            m = try; floor(Int, Dates.datetime2unix(Dates.DateTime(chop(String(r["minute"])))) / 60); catch; continue; end
            m >= from && add!(m, Dict{String,Int}(String(k) => Int(v) for (k, v) in get(r, "by", Dict())))
        end
    end
    um, ud = SW.sched_unflushed(host)
    um >= from && add!(um, ud)
    split2(k) = (i = findfirst(' ', k); i === nothing ? (k, "?") : (k[1:prevind(k, i)], k[nextind(k, i):end]))
    rows = [Dict("command" => split2(k)[1], "caller" => split2(k)[2], "n" => n)
            for (k, n) in sort!(collect(by); by = last, rev = true)]
    peak = isempty(perminute) ? 0 : maximum(values(perminute))
    return Dict("ok" => true, "host" => String(host), "budget" => SW.sched_budget(), "hours" => hours,
                "last_minute" => c === nothing ? 0 : c.last_minute, "last_10" => c === nothing ? 0 : c.window,
                "since_start" => c === nothing ? 0 : c.total, "in_window" => sum(values(perminute); init = 0),
                "peak" => peak, "over" => count(>(SW.sched_budget()), values(perminute)),
                "series" => [[m * 60_000, n] for (m, n) in sort!(collect(perminute); by = first)],
                "by" => rows)
end

# Everything the hub holds between requests, handed to SlateDiag as callbacks so it needs no
# knowledge of these names and nothing breaks when one is added or renamed.
function _register_diag_gauges!(h)
    RE = ReportEngine
    reg(n, f) = SlateDiag.diag_gauge!(n, f)
    reg("notebooks",        () -> length(h.notebooks))
    reg("sched_calls_1m",   () -> sum((c.last_minute for c in RE.Sweep.sched_calls()); init = 0))
    reg("region_kernels",   () -> length(_REGION_KERNELS))
    reg("region_last_used", () -> length(_REGION_LAST_USED))
    reg("walltime_warned",  () -> length(_WALLTIME_WARNED))
    reg("release_warned",   () -> length(_REGION_RELEASE_WARNED))
    reg("reader_rearmed",   () -> length(_READER_REARMED))
    reg("released_notice",  () -> length(_RELEASED_NOTICE))
    reg("force_run",        () -> length(_FORCE_RUN))
    reg("placing",          () -> length(_PLACING))
    reg("kernel_stats",     () -> length(RE._KERNEL_STATS))
    reg("kernel_samples",   () -> sum(length(v) for v in values(RE._KERNEL_STATS); init = 0))
    reg("clock_tracks",     () -> length(RE.ClockTrack._TRACKS))
    reg("syncers",          () -> length(RE._SYNC_SOURCES))
    reg("via_routes",       () -> length(RE._VIA))
    reg("routed_ever",      () -> length(RE._ROUTED_EVER))
    reg("data_tunnels",     () -> length(RE._DATA_TUNNELS))
    reg("region_place",     () -> length(RE._REGION_PLACE))
    reg("pending_kills",    () -> length(RE._PENDING_KILLS))
    reg("gate_sessions",    () -> length(RE._GATE_SESSION))
    reg("revise_pkgs",      () -> (try; length(getfield(getfield(Main, :Revise), :pkgdatas)); catch; 0; end))
    return nothing
end

# A notebook asset, honouring a single `Range: bytes=a-b` request. A media element seeks by asking for
# byte ranges, and Safari will not play a clip at all from a server that answers them with the whole
# file. Reads only the requested slice, so seeking in a large clip does not read all of it each time.
function _asset_response(req, p::AbstractString)
    hdrs = ["Content-Type" => _site_ctype(p), "Cache-Control" => "no-store", "Accept-Ranges" => "bytes"]
    return _ranged(req, hdrs, filesize(p), () -> read(p),
                   (lo, hi) -> open(io -> (seek(io, lo); read(io, hi - lo + 1)), p))
end

# The byte range a `Range: bytes=a-b` header asks of `n` bytes: `nothing` for the whole body, `:bad`
# for a range past the end.
function _byte_range(req, n::Integer)
    m = match(r"^bytes=(\d*)-(\d*)$", strip(HTTP.header(req, "Range", "")))
    m === nothing && return nothing
    a, b = m.captures
    lo, hi = if isempty(a)                      # `bytes=-k`: the last k bytes
        isempty(b) && return nothing
        (max(0, n - parse(Int, b)), n - 1)
    else
        (parse(Int, a), isempty(b) ? n - 1 : min(parse(Int, b), n - 1))
    end
    return (lo > hi || lo >= n) ? :bad : (lo, hi)
end

function _ranged(req, hdrs, n::Integer, whole, slice)
    r = _byte_range(req, n)
    r === nothing && return HTTP.Response(200, hdrs, whole())
    r === :bad && return HTTP.Response(416, ["Content-Range" => "bytes */$n"])
    lo, hi = r
    return HTTP.Response(206, vcat(hdrs, ["Content-Range" => "bytes $lo-$hi/$n"]), slice(lo, hi))
end

# The routes values take to and from people's workers, by zone pair, from the last that went each way:
# `kind = "room"`, through the room's channel by way of this hub.
function _room_routes(zones::Set{String})
    last = Dict{Tuple{String,String},Any}()
    for t in ReportEngine.xfer_traces()
        (t.via == "room" && isempty(t.err) && (t.src in zones || t.dst in zones)) || continue
        last[(t.src, t.dst)] = t
    end
    return [Dict("src" => src == "local" ? "" : src, "dst" => dst == "local" ? "" : dst, "kind" => "room",
                 "mbps" => (t.finished > t.started && t.total > 0) ? round(t.total / (t.finished - t.started) / 1e6; digits = 1) : 0.0,
                 "age_s" => round(Int, time() - t.finished))
            for ((src, dst), t) in last]
end

function _make_router(h::Hub)
    router = HTTP.Router()
    # Front page + inlined last-known ledger (see `_index_html`). An APP hub has no front page: the
    # notebook-switcher is authoring chrome, and a visitor who lands on `/` wants the application.
    HTTP.register!(router, "GET", "/", _ -> begin
        if h.app
            t = _app_root_target(h)
            # `no-store`, because WHERE this redirect points is mutable state — which notebook the app
            # currently serves. A bare 302 is the case browsers cache most inconsistently, and a port
            # picked as "any free one" gets REUSED by a different app later: a browser replaying the
            # cached hop lands on an id this hub doesn't have, `/n/{id}` sends it back here, and the two
            # ping-pong until the browser gives up (Safari renders that as `about:blank`; Chrome, with
            # no cached entry, follows the live redirect and looks fine — so it fails for one reader and
            # not another, on the app's FRONT DOOR).
            return t === nothing ? HTTP.Response(503, "No notebook is open yet.") :
                                   HTTP.Response(302, ["Location" => t, "Cache-Control" => "no-store"])
        end
        # HTTP.jl turns a throw here into a 500 without logging it. Record the cause, then re-throw.
        try
            _html(_index_html())
        catch e
            @error "Kaimon Slate: front page failed" exception = (e, catch_backtrace())
            rethrow()
        end
    end)
    # Operator status — vitals for the hub process and its worker(s), plus the worker log. Served in
    # BOTH postures: it's just as useful when developing the app as when running it.
    HTTP.register!(router, "GET", "/status", _ -> _html(_status_html()))
    _register_recording_routes!(router, h)
    HTTP.register!(router, "GET", "/api/status", _ -> _json(_status_json(h)))
    HTTP.register!(router, "GET", "/api/status/log", req -> begin
        q = HTTP.queryparams(HTTP.URI(req.target))
        _json(_status_log(h, get(q, "doc", ""),
                          clamp(something(tryparse(Int, get(q, "lines", "300")), 300), 1, 5000);
                          side = get(q, "side", "")))
    end)
    # ── Answering an ssh prompt ──────────────────────────────────────────────────────────────
    # Hub-level, not per notebook: a connection belongs to a HOST, and one prompt may be what
    # several notebooks are waiting on. `id` is the prompt's, from its `sshauth/<id>` fact.
    HTTP.register!(router, "POST", "/api/sshauth", req -> begin
        b = try; JSON.parse(String(req.body)); catch; nothing; end
        b isa AbstractDict || return _json(Dict("ok" => false, "error" => "bad request"))
        id = String(get(b, "id", ""))
        isempty(id) && return _json(Dict("ok" => false, "error" => "no prompt id"))
        if get(b, "cancel", false) === true
            SshAuth.cancel!(id)          # ssh gives up rather than hanging on a dialog nobody answered
            return _json(Dict("ok" => true, "cancelled" => true))
        end
        ok = SshAuth.answer!(id, String(get(b, "answer", "")))
        return _json(Dict("ok" => ok))
    end)

    HTTP.register!(router, "GET", "/assets/notebook.css",
                   _ -> _asset(read(_CSS_ASSET, String) * "\n" * read(_ANSI_CSS_ASSET, String),
                               "text/css; charset=utf-8"))
    HTTP.register!(router, "GET", "/assets/ansi.css",
                   _ -> _asset(read(_ANSI_CSS_ASSET, String), "text/css; charset=utf-8"))
    HTTP.register!(router, "GET", "/assets/shared.css", _ -> _asset(read(_SHARED_CSS, String), "text/css; charset=utf-8"))
    HTTP.register!(router, "GET", "/assets/theme.css", _ -> _asset(read(_THEME_CSS, String), "text/css; charset=utf-8"))
    # Vendored third-party assets (server_vendor.jl). Greedy `**` so nested paths work (KaTeX fonts).
    HTTP.register!(router, "GET", "/assets/vendor/**", req -> begin
        rel = replace(HTTP.URI(req.target).path, r"^/assets/vendor/" => "")
        parts = split(rel, '/'; limit = 2)
        (length(parts) == 2 && !isempty(parts[2])) || return HTTP.Response(404)
        # `<pkg>@<version>` (see `_vendor_versioned`) or a bare `<pkg>`; either serves the pinned version
        pkg, ver = occursin('@', parts[1]) ? split(parts[1], '@'; limit = 2) : (parts[1], "")
        _vendor_response(req, String(pkg), String(ver), String(parts[2]))
    end)
    HTTP.register!(router, "GET", "/assets/js/{file}", req -> begin
        f = HTTP.getparam(req, "file")
        # path-safety: a bare `name.js` only — no separators, no traversal.
        (occursin('/', f) || occursin('\\', f) || occursin("..", f) || !endswith(f, ".js")) && return HTTP.Response(404)
        # Generated, not on disk: the dtype table, so the page's decoders are built from the same
        # rows Julia encodes with.
        f == "dtypes.js" &&
            return _asset(SlateExtensionsBase.dtype_js(), "application/javascript; charset=utf-8")
        p = joinpath(_JS_DIR, f)
        isfile(p) ? _asset(read(p, String), "application/javascript; charset=utf-8") : HTTP.Response(404)
    end)
    # Package-vendored asset directories (SlateExtensionsBase `provide_assets!`): serve a loaded package's
    # front-end asset tree (echarts-gl, Cesium's Workers/Assets, …) from disk at `/ext-assets/<pkg>/<sub>`.
    # `<pkg>` is package-scoped (the manifest maps it to an absolute dir on THIS host — the worker is
    # co-located with the hub); the dir is identical across notebooks, so the first notebook that declared
    # `<pkg>` resolves it. ETag-revalidated (the path is mutable — see below); the same `**`-greedy +
    # `..`-traversal discipline as the sibling asset routes. A static export rewrites these URLs to
    # page-local siblings (see `_frontend_export_head`).
    HTTP.register!(router, "GET", "/ext-assets/**", req -> begin
        m = match(r"^/ext-assets/([^/]+)/(.*)$", HTTP.URI(req.target).path)
        m === nothing && return HTTP.Response(404)
        pkg = HTTP.URIs.unescapeuri(String(m.captures[1]))
        sub = HTTP.URIs.unescapeuri(String(m.captures[2]))
        # `nb.assets` under `nb.lock`: an `/ext-assets/` route pull can merge into it at any time.
        root = nothing
        for nb in lock(() -> collect(values(h.notebooks)), h.lock)
            root = lock(() -> get(nb.assets, pkg, nothing), nb.lock)
            root === nothing || break
        end
        root === nothing && (root = _await_ext_asset_dir(h, req, pkg))
        root === nothing && return HTTP.Response(404, "no such package asset dir (package loaded?)")
        p = _confined_path(root, sub)             # stay inside the vendored dir
        p === nothing && return HTTP.Response(404)
        isfile(p) || return HTTP.Response(404, "no such asset")
        bytes = read(p)
        # `provide_assets!` serves a STABLE but MUTABLE path — the file on disk changes when the package is
        # updated (or edited during front-end development). So it must NOT be `immutable`-cached like a
        # content-addressed URL would be: that pins a stale copy in the browser for a year and no reload or
        # worker restart can dislodge it. Use validator-based caching instead — a content ETag with
        # `no-cache` (cache, but revalidate every load): unchanged files come back as a cheap 304, and the
        # moment the file changes the browser fetches the new bytes.
        etag = string('"', string(hash(bytes); base = 16), '"')
        if HTTP.header(req, "If-None-Match") == etag
            return HTTP.Response(304, ["ETag" => etag, "Cache-Control" => "no-cache"])
        end
        # `nosniff`: these files are same-origin, so pin the declared type — a mislabelled or author-crafted
        # asset can't be content-sniffed into an executable type (proposal security item #3).
        HTTP.Response(200, ["Content-Type" => _site_ctype(p),
                            "X-Content-Type-Options" => "nosniff",
                            "ETag" => etag,
                            "Cache-Control" => "no-cache"], bytes)
    end)
    # Vendored map GeoJSON for echarts `registerMap` (e.g. /assets/maps/world.json) — served
    # immutable; the front-end fetches + registers a map once per page.
    HTTP.register!(router, "GET", "/assets/maps/{file}", req -> begin
        f = HTTP.getparam(req, "file")
        (occursin('/', f) || occursin('\\', f) || occursin("..", f) || !endswith(f, ".json")) && return HTTP.Response(404)
        p = joinpath(dirname(_JS_DIR), "maps", f)
        isfile(p) ? HTTP.Response(200, ["Content-Type" => "application/json",
                                        "Cache-Control" => "public, max-age=31536000, immutable"], read(p)) :
                    HTTP.Response(404)
    end)
    # Local site host: serve a persistent named site (export_to_site) over HTTP so its client-side
    # index — which `fetch`es slate-site.json (blocked on file://) — works. Greedy `**` for nested
    # slug dirs; `_site_file` resolves + guards against `..` traversal outside the site dir.
    HTTP.register!(router, "GET", "/sites/**", req -> begin
        rel = replace(HTTP.URI(req.target).path, r"^/sites/" => "")
        parts = split(rel, '/'; limit = 2)
        (isempty(parts) || isempty(parts[1])) && return HTTP.Response(404)
        f = _site_file(String(parts[1]), length(parts) == 2 ? String(parts[2]) : "")
        f === nothing && return HTTP.Response(404, "no such site file")
        HTTP.Response(200, ["Content-Type" => _site_ctype(f)], read(f))
    end)
    # Serve a notebook's sibling assets (the files it reads via `@asset`) by real URL, so the live
    # page can reference `<script src="asset/portfolio.js">` (cacheable, debuggable, source-mapped)
    # instead of inlining. Rooted at the notebook's project dir (`assetbase`), with a `..`-traversal
    # guard that keeps every request inside it. `no-store` so an edit shows on the next fetch.
    HTTP.register!(router, "GET", "/n/{id}/asset/**", req -> begin
        id = HTTP.getparam(req, "id")
        m = match(r"^/n/[^/]+/asset/(.*)$", HTTP.URI(req.target).path)
        # Percent-DECODE before the traversal guard — a filename may legitimately contain spaces or
        # unicode (the Files-tab preview/download URL-encodes each segment), and decoding first also
        # stops an encoded `..` (`%2E%2E`) from slipping past the guard below.
        sub = m === nothing ? "" : HTTP.URIs.unescapeuri(String(m.captures[1]))
        nb = lock(h.lock) do; get(h.notebooks, id, nothing); end
        nb === nothing && return HTTP.Response(404, "no such notebook")
        base = String(get(nb.report.meta, "assetbase", ""))
        isempty(base) && return HTTP.Response(404, "notebook has no asset root")
        p = _confined_path(base, sub)            # stay inside the project dir
        p === nothing && return HTTP.Response(404)
        isfile(p) || return HTTP.Response(404, "no such asset")
        _asset_response(req, p)
    end)
    # Serve an extension-registered byte asset (`SlateExtensionsBase.provide_served_asset!`) at a stable,
    # content-addressed, IMMUTABLE URL — fetched lazily from the notebook's worker by hash the first time a
    # browser requests it, then cached. Lets a page load a large shared runtime (e.g. the Bonito JS bundle)
    # exactly ONCE per page instead of re-inlining it into every figure. The hash pins the bytes, so the
    # browser caches it across the page's lifetime and every reload.
    HTTP.register!(router, "GET", "/n/{id}/served/{hash}", req -> begin
        id = HTTP.getparam(req, "id"); hash = HTTP.getparam(req, "hash")
        key = string(id, "/", hash)
        got = served_module_get(key)
        if got === nothing
            nb = lock(h.lock) do; get(h.notebooks, id, nothing); end
            nb === nothing && return HTTP.Response(404, "no such notebook")
            got = try; ReportEngine.get_served_asset(nb.kernel, nb.report, hash); catch; nothing; end
            got === nothing && return HTTP.Response(404, "no such served asset")
            _served_module_put!(key, got[1], got[2])
        end
        HTTP.Response(200, ["Content-Type" => got[1],
                            "Cache-Control" => "public, max-age=31536000, immutable",
                            "Access-Control-Allow-Origin" => "*"], got[2])
    end)
    HTTP.register!(router, "GET", "/api/notebooks", _ -> _json(_notebooks_json(h)))
    HTTP.register!(router, "GET", "/api/version", _ -> _json(_version_json()))
    HTTP.register!(router, "GET", "/api/hub-info", _ -> _json(_hub_info_json(h)))
    # The user's keyboard shortcuts (see server_keymap.jl). Hub-level, not per notebook: a keymap is a
    # property of the person, and a shortcut that changed when you switched tabs would be unusable.
    # GET is served in app mode too — a reader's own bindings should follow them into an app — while
    # PUT is not on the app allowlist, so an app-mode reader's changes stay in their browser.
    HTTP.register!(router, "GET", "/api/keymap", _ -> _json(keymap_config()))
    HTTP.register!(router, "PUT", "/api/keymap", req -> _json(keymap_config!(_body(req))))
    # Open/close a notebook by path over HTTP — lets the index page (and any
    # caller) bring up a notebook without the `slate.*` MCP tools. Mirrors
    # `KaimonSlate.create_tools`'s open: creates the file if it doesn't exist.
    HTTP.register!(router, "POST", "/api/open", req -> begin
        b = _body(req)
        path = expanduser(strip(String(get(b, "path", ""))))   # resolve ~ (tab-complete emits ~ paths)
        isempty(path) && return HTTP.Response(400, "missing path")
        hosted_allows(path) || return HTTP.Response(403, "On this hub, notebooks are opened from its project's folder")
        ReportEngine.ensure_notebook_file!(path)
        # Optional run-location chosen in the open/new-notebook picker ("host[,transport]"); "" = follow
        # the file's own choice / the global default. Only applied when the notebook isn't already open.
        # `autorun=false` opens WITHOUT the initial run (cells land STALE) — e.g. to tag a cell `locked`
        # or otherwise edit before anything runs. Also only applied on a fresh open.
        # `inactive=true` opens DORMANT: show the embedded frozen render, spawn no worker, and wait for a
        # click on the "Inactive — click to launch" pill (`/api/launch`). The default for downloaded/
        # uploaded standalones (see run.jl); the author's own files open live.
        # `update=true`: the notebook is in an older file format and the person opening it agreed to
        # the update (a copy of the original is kept beside it). Without it such a notebook is
        # refused with 409 and what the update would change, for the page to ask.
        id = try
            open_notebook!(h, path; runon = strip(String(get(b, "runon", ""))),
                           autorun = get(b, "autorun", true) !== false,
                           inactive = get(b, "inactive", false) === true,
                           update = get(b, "update", false) === true)
        catch e
            e isa NotebookNeedsUpdate || rethrow()
            return HTTP.Response(409, ["Content-Type" => "application/json"], JSON.json(_needs_update_json(e)))
        end
        _json(Dict("id" => id, "url" => "/n/$id", "path" => abspath(path)))
    end)
    # Follow a link from a notebook's markdown to another notebook: `[text](other.jl)` or
    # `other.jl#heading`, relative to the notebook the link is in, the way it would be written in a
    # docs page. Opens the target in this hub and returns its URL; the page scrolls to the heading.
    # Body: {href}. Only `.jl` files, resolved against the linking notebook's own directory.
    HTTP.register!(router, "POST", "/api/{id}/open-link", req -> _withnb(h, req, nb -> begin
        href = strip(String(get(_body(req), "href", "")))
        target = String(first(split(href, '#'; limit = 2)))
        (endswith(lowercase(target), ".jl") && !isabspath(target) && !occursin(r"^[a-zA-Z][a-zA-Z0-9+.-]*:", target)) ||
            return HTTP.Response(400, "not a relative notebook link: $href")
        path = normpath(joinpath(dirname(abspath(nb.path)), HTTP.URIs.unescapeuri(target)))
        hosted_allows(path) || return HTTP.Response(403, "On this hub, notebooks are opened from its project's folder")
        isfile(path) || return HTTP.Response(404, "no notebook at $path")
        id = open_notebook!(h, path)
        _json(Dict("id" => id, "url" => "/n/$id"))
    end))
    # Launch an INACTIVE (dormant) notebook: flip it to hydrating and kick off the standard standalone
    # bring-up (`_hydrate_standalone!` — reconstruct env, spawn worker, restore locked/memo results, run).
    # This is what the grey "Inactive — click to launch" pill hits. Idempotent + no-op once active.
    HTTP.register!(router, "POST", "/api/{id}/launch", req -> _withnb(h, req, nb -> begin
        launch_notebook!(nb) || return _json(Dict("ok" => false, "note" => "already active"))
        _json(Dict("ok" => true))
    end))
    # Upload a file from the browser (the viewing machine) → save it under a persistent uploads dir and
    # return its server path; the front end then classifies + opens it via the normal open/import flow.
    # Accepts a `.jl` (notebook or self-contained bundle) OR a runnable `.html` export (whose embedded
    # bundle we extract on open) — the extension is preserved so classification can tell them apart.
    # Body: {name, content}.
    HTTP.register!(router, "POST", "/api/upload", req -> begin
        b = _body(req)
        content = String(get(b, "content", ""))
        isempty(strip(content)) && return HTTP.Response(400, "empty upload")
        name = basename(replace(String(get(b, "name", "notebook.jl")), r"[^\w.\-]" => "_"))
        isempty(name) && (name = "notebook.jl")
        stem, ext = splitext(name); ext = lowercase(ext)
        ext in (".jl", ".html", ".htm") || return HTTP.Response(400,
            "Unsupported file type “$(isempty(ext) ? "?" : ext)”. Upload a .jl notebook or bundle, or a runnable .html export.")
        dir = uploads_dir()
        path = joinpath(dir, name); i = 1
        while ispath(path); i += 1; path = joinpath(dir, "$(stem)-$(i)$(ext)"); end   # never overwrite an existing file
        write(path, content)
        _json(Dict("path" => abspath(path)))
    end)
    # Extract the embedded standalone bundle from a RUNNABLE HTML export into a real `.jl` under the
    # uploads dir, returning its path — the front end then routes it through the standalone import flow,
    # exactly like a downloaded `.jl` bundle. Body: {path}.
    HTTP.register!(router, "POST", "/api/extract-html-bundle", req -> begin
        p = expanduser(strip(String(get(_body(req), "path", ""))))
        hosted_allows(p) || return HTTP.Response(403, "On this hub, notebooks are opened from its project's folder")
        src = _html_bundle_source(p)
        src === nothing && return HTTP.Response(422,
            "This HTML has no embedded runnable bundle (it's a static export). Re-export with the “Runnable” option to get a launchable notebook.")
        dir = uploads_dir()
        stem = replace(splitext(basename(p))[1], r"[^\w.\-]" => "_"); isempty(stem) && (stem = "notebook")
        out = joinpath(dir, "$(stem).jl"); i = 1
        while ispath(out); i += 1; out = joinpath(dir, "$(stem)-$(i).jl"); end
        write(out, src)
        _json(Dict("path" => abspath(out), "import_target" => import_target(out)))
    end)
    # Create a NEW notebook from a plain Julia script (no Slate structure), leaving the original
    # untouched: copy it beside the source as `<stem>-notebook.jl` (falling back to the uploads dir if
    # that directory isn't writable). The copy opens as an ordinary notebook — `parse_report` turns a
    # plain script into cells, and the first save rewrites it in canonical `#%%` form. Body: {path}.
    HTTP.register!(router, "POST", "/api/notebook-from-script", req -> begin
        p = expanduser(strip(String(get(_body(req), "path", ""))))
        hosted_allows(p) || return HTTP.Response(403, "On this hub, notebooks are opened from its project's folder")
        isfile(p) || return HTTP.Response(404, "no such file: $p")
        content = read(p, String)
        stem = splitext(basename(p))[1]; isempty(stem) && (stem = "notebook")
        _dest(base) = begin
            o = joinpath(base, "$(stem)-notebook.jl"); i = 1
            while ispath(o); i += 1; o = joinpath(base, "$(stem)-notebook-$(i).jl"); end
            o
        end
        # On a hosted hub the new notebook goes in the project's folder, where its people see it.
        out = _dest(isempty(hosted_dir()) ? dirname(abspath(p)) : hosted_dir())
        try
            write(out, content)
        catch
            dir = uploads_dir()
            out = _dest(dir); write(out, content)
        end
        _json(Dict("path" => abspath(out)))
    end)
    HTTP.register!(router, "POST", "/api/close", req -> begin
        file = abspath(expanduser(strip(String(get(_body(req), "path", "")))))
        id = lock(h.lock) do
            for nb in values(h.notebooks)
                abspath(nb.path) == file && return nb.id
            end
            return nothing
        end
        id === nothing ? HTTP.Response(404, "not open") : (close_notebook!(h, id); _json(Dict("closed" => file)))
    end)
    HTTP.register!(router, "GET", "/api/path-complete", req -> begin
        q = get(HTTP.queryparams(HTTP.URI(req.target)), "q", "")
        hosted_allows(isempty(q) ? "/" : q) || return _json(Dict("completions" => String[], "truncated" => false))
        r = _path_completions(q)
        _json(Dict("completions" => r.items, "truncated" => r.truncated))
    end)
    # Stat a path (with ~ expansion) so the open box can decide: open file / show
    # subpaths for a directory / confirm-create for a new path.
    HTTP.register!(router, "GET", "/api/path-info", req -> begin
        p = expanduser(strip(String(get(HTTP.queryparams(HTTP.URI(req.target)), "q", ""))))
        hosted_allows(p) || return HTTP.Response(403, "On this hub, notebooks are opened from its project's folder")
        # `standalone`: a self-contained `.jl` (Slate.bundle footer) → the open box offers the
        # import-into-a-project helper instead of opening it bare. `kind` is the fuller classification
        # (bundle / notebook / plain / html-bundle / html-static / foreign) that the open box routes on.
        _json(Dict("path" => p, "exists" => ispath(p), "isdir" => isdir(p), "isfile" => isfile(p),
                   "standalone" => isfile(p) && _has_bundle_footer(p),
                   "kind" => _source_kind(p), "import_target" => import_target(p)))
    end)
    # Close a notebook by id (the index's per-session shutdown button).
    HTTP.register!(router, "POST", "/api/{id}/shutdown", req -> begin
        id = HTTP.getparam(req, "id")
        close_notebook!(h, id) ? _json(Dict("closed" => id)) : HTTP.Response(404, "no such notebook")
    end)
    # ── Run-location: host list, global default, preflight, remote-worker registry ──────────────────
    # Candidate ssh hosts (~/.ssh/config Host aliases) + the current machine global default → the picker.
    HTTP.register!(router, "GET", "/api/ssh-hosts", _ ->
        _json(Dict("hosts" => ReportEngine.ssh_config_hosts(), "global" => RUNON_DEFAULT[])))
    # Set the machine GLOBAL run-location default (where new notebooks run). Body {host:"..."}. Persisted
    # to slate.json via the hook KaimonSlate installed. "" ⇒ new notebooks run local by default.
    HTTP.register!(router, "POST", "/api/run-on-default", req ->
        _json(Dict("global" => set_runon_default!(String(get(_body(req), "host", ""))))))
    # Data-transfer knobs for the Settings panel: the memo data-channel chunk size (MB/round-trip)
    # and the boot-carry per-entry ceiling (s). 0 = unset (env / built-in default applies); the
    # effective values are reported alongside so the UI can show what "default" currently means.
    _xfer_json() = _json(Dict(
        "chunk_mb" => ReportEngine.BLOB_CHUNK_MB[], "carry_max_s" => ReportEngine.CARRY_MAX_S[],
        "confirm_s" => ReportEngine.XFER_CONFIRM_S[],
        "effective_chunk_mb" => round(ReportEngine._blob_chunk() / 2^20; digits = 2),
        "effective_carry_max_s" => ReportEngine._carry_ceiling_s(),
        "effective_confirm_s" => ReportEngine._xfer_confirm_s()))
    HTTP.register!(router, "GET", "/api/transfer-settings", _ -> _xfer_json())
    HTTP.register!(router, "POST", "/api/transfer-settings", req -> begin
        b = _body(req)
        chunk = max(0.0, something(tryparse(Float64, string(get(b, "chunk_mb", ""))), 0.0))
        carry = max(0.0, something(tryparse(Float64, string(get(b, "carry_max_s", ""))), 0.0))
        # confirm: -1 = unset (default applies); 0 = explicitly disabled — the sentinel matters
        confirm = something(tryparse(Float64, string(get(b, "confirm_s", "-1"))), -1.0)
        p = _XFER_PERSIST[]
        if p !== nothing
            try; p(chunk, carry, confirm); catch e; @warn "slate: could not persist transfer settings" exception = e; end
        else                                             # standalone hub: live-only, no slate.json
            ReportEngine.BLOB_CHUNK_MB[] = chunk; ReportEngine.CARRY_MAX_S[] = carry
            ReportEngine.XFER_CONFIRM_S[] = confirm
        end
        _xfer_json()
    end)
    # Test + prime a host: the full reported dry-run (ssh, julia, provision, KaimonGate, CURVE, spawn+
    # connect+eval+teardown). Body {host, transport:"tunnel"|"direct"}. Slow on a cold host (provision).
    HTTP.register!(router, "POST", "/api/preflight", req -> begin
        b = _body(req)
        host = strip(String(get(b, "host", "")))
        isempty(host) && return _json(Dict("ok" => false, "error" => "no host"))
        tr = Symbol(strip(String(get(b, "transport", "tunnel"))))
        tr in (:tunnel, :direct) || (tr = :tunnel)
        _json(ReportEngine.preflight_remote(host; transport = tr))
    end)
    # Remote-worker registry for a host: list workers (which notebook, last activity, reconnectable?,
    # possibly-abandoned?) so a human can clean up. Body/query {host}. Reaping is POST /api/reap-worker.
    HTTP.register!(router, "GET", "/api/remote-workers", req -> begin
        host = strip(String(get(HTTP.queryparams(HTTP.URI(req.target)), "host", "")))
        isempty(host) && return _json(Dict("host" => "", "workers" => []))
        _json(Dict("host" => host, "workers" => ReportEngine.list_remote_workers(host)))
    end)
    # The region registry as pages read it: the same records the facts carry (`_region_entry`), with the
    # reconcile outcome's age worked out for a caller that is not keeping time.
    HTTP.register!(router, "GET", "/api/regions", _ -> _json(Dict(
        "regions" => [begin
            d = _region_entry(r)
            st = d["status"]
            st === nothing || (d["status"] = merge(st, Dict("age" => round(Int, time() - st["ts"]))))
            d
        end for r in ReportEngine.regions()],
        "parked" => [begin
            d = _parked_entry(p)
            d["idle_s"] = round(Int, time() - d["since"])
            d
        end for p in ReportEngine.parked_wires()])))
    # ── What gets sent to a remote ───────────────────────────────────────────────────────────
    # Scoped to the PROJECT, and written INTO it. `.slateignore` sits beside `Project.toml`, so it
    # is version-controlled, every notebook in that project obeys it, and a collaborator who clones
    # the repo inherits it. A region only chooses which `[region:…]` section applies.
    #
    # A notebook is how the editor is REACHED, never what the rules belong to — several notebooks
    # share one project, and rules that differed between them would be one directory described two
    # ways. So the anchor is `assetbase`, the notebook's project dir, and NOT its per-notebook fork
    # env: that lives under the Julia depot, is generated, and could not be committed.
    #
    # Resolved server-side rather than taken as a parameter, because the POST writes a file and a
    # path from the browser would be an arbitrary write.
    _project_of(nb) = String(get(nb.report.meta, "assetbase", ""))
    HTTP.register!(router, "GET", "/api/{id}/transfer-rules", req -> _withnb(h, req, nb -> begin
        q = HTTP.queryparams(HTTP.URI(req.target))
        region = get(q, "region", "")
        dir = _project_of(nb)
        isempty(dir) || isdir(dir) || (dir = "")
        f = isempty(dir) ? "" : joinpath(dir, ReportEngine.Sweep._SLATEIGNORE)
        SWp = ReportEngine.Sweep
        # ONE LEVEL of the tree, for the directory `path` (relative, "" = the project root). Lazy,
        # because a project tree can be enormous and the decision is nearly always made a few levels
        # down at most — walking all of it to draw a row nobody expands is work for nothing.
        #
        # Each row carries its RECURSIVE size, since that is what the decision turns on: the reason
        # to prune `assets/` is what is under it, not the directory entry itself.
        #
        # WHY something is held matters as much as whether. A `.gitignore` decision is not this
        # dialog's to reverse, so those rows are reported as settled rather than offered a toggle
        # that would silently do nothing.
        base = get(q, "path", "")
        entries = Vector{Dict{String,Any}}()
        here = isempty(dir) ? "" : normpath(joinpath(dir, base))
        # Never above the project: `path` comes from the browser and joins into a filesystem walk.
        (isempty(here) || !startswith(here, normpath(dir)) || !isdir(here)) && (here = "")
        if !isempty(here)
            try
                gitkept = SWp._git_kept(dir)
                rules = SWp._slateignore_rules(dir, region)
                keep = SWp.transfer_keep(dir; region, excludes = ["Manifest.toml", ".git", "*.cov"])
                for name in sort!(readdir(here))
                    (name == ".git" || name == SWp._SLATEIGNORE) && continue
                    p = joinpath(here, name)
                    rel0 = replace(relpath(p, dir), '\\' => '/')
                    bytes = sent = 0; files = nsent = 0; githeld = 0
                    for (root, _, fls) in (isdir(p) ? walkdir(p) : [(here, String[], [name])]), fl in fls
                        rel = replace(relpath(joinpath(root, fl), dir), '\\' => '/')
                        sz = try; Int(filesize(joinpath(root, fl))); catch; 0; end
                        bytes += sz; files += 1
                        if keep(rel); sent += sz; nsent += 1
                        elseif gitkept !== nothing && !(rel in gitkept); githeld += 1
                        end
                    end
                    files == 0 && continue
                    ruled = any(r -> !r.negated && SWp._rule_hits(r, rel0; isdir = isdir(p)), rules)
                    push!(entries, Dict{String,Any}(
                        "name" => name, "path" => rel0, "dir" => isdir(p),
                        "bytes" => bytes, "files" => files,
                        "sent_bytes" => sent, "sent_files" => nsent,
                        "state" => nsent == 0 && githeld == files ? "gitignored" :
                                   nsent == 0 ? "held" : nsent == files ? "sent" : "partial",
                        "ruled" => ruled))
                end
            catch
            end
        end
        sort!(entries; by = e -> e["bytes"], rev = true)
        # The headline totals describe the WHOLE PROJECT, whatever level is being browsed. They are
        # the number someone came here for ("what does a provision cost"), and a figure that changed
        # as you opened a directory would be measuring the view rather than the transfer.
        tot_bytes = tot_sent = tot_files = tot_nsent = 0
        if !isempty(dir)
            try
                keep = SWp.transfer_keep(dir; region, excludes = ["Manifest.toml", ".git", "*.cov"])
                for (root, _, fls) in walkdir(dir), fl in fls
                    rel = replace(relpath(joinpath(root, fl), dir), '\\' => '/')
                    startswith(rel, ".git/") && continue
                    sz = try; Int(filesize(joinpath(root, fl))); catch; 0; end
                    tot_bytes += sz; tot_files += 1
                    keep(rel) && (tot_sent += sz; tot_nsent += 1)
                end
            catch
            end
        end
        # What the last provision ACTUALLY sent, beside what one would send now. The first is
        # evidence and the second a prediction, and a difference between them is the useful signal:
        # the rules changed since, or nothing has shipped yet under the rules on screen.
        lt = ReportEngine.last_transfer(region)
        return _json(Dict("region" => region, "dir" => dir,
                          # The browser decides whether to interrupt; the THRESHOLD is a setting and
                          # is only stored in one place, so it travels with the answer.
                          "warn_mb" => ReportEngine.TRANSFER_WARN_MB[],
                          "file" => f, "exists" => !isempty(f) && isfile(f),
                          "last" => lt === nothing ? nothing :
                                    Dict("files" => lt.files, "bytes" => lt.bytes,
                                         "ago" => round(Int, time() - lt.at),
                                         "dir" => basename(rstrip(lt.dir, '/'))),
                          "text" => (isempty(f) || !isfile(f)) ? "" : (try; read(f, String); catch; ""; end),
                          "path" => base, "entries" => entries,
                          "sent" => Dict("files" => tot_nsent, "bytes" => tot_sent),
                          "held" => Dict("files" => tot_files - tot_nsent, "bytes" => tot_bytes - tot_sent)))
    end))
    HTTP.register!(router, "POST", "/api/{id}/transfer-rules", req -> _withnb(h, req, nb -> begin
        d = try; JSON.parse(String(req.body)); catch; Dict{String,Any}(); end
        dir = _project_of(nb)
        (isempty(dir) || !isdir(dir)) &&
            return _json(Dict("ok" => false, "error" => "this notebook has no project directory to write rules into"))
        f = joinpath(dir, ReportEngine.Sweep._SLATEIGNORE)
        region = String(get(d, "region", ""))
        try
            # Two ways in. `text` is the escape hatch for patterns a list of directories cannot say
            # (`*.h5`, a negation). `hold` is what the toggles send: the entry names to keep back for
            # this section, and the file is REWRITTEN from them — so unticking something removes its
            # line instead of leaving the user to find and delete it.
            txt = if haskey(d, "text")
                String(d["text"])
            else
                cur = isfile(f) ? (try; read(f, String); catch; ""; end) : ""
                ReportEngine.Sweep.apply_holds(cur, region,
                                               String[String(x) for x in get(d, "hold", [])],
                                               String[String(x) for x in get(d, "known", [])])
            end
            # An empty result means different things depending on who is asking. From the TOGGLES
            # it is a decision — "I looked, all of this is meant to travel" — and it has to be
            # recorded, or the size gate stops the next run and asks again. Only an explicit
            # `text: ""` means "there are no rules here", which removes the file.
            if isempty(strip(txt))
                haskey(d, "text") ? rm(f; force = true) :
                    write(f, "# Reviewed: everything in this project is meant to travel to a region.\n" *
                             "# Delete this file to be asked again, or list paths below to hold them back.\n")
            else
                write(f, endswith(txt, "\n") ? txt : txt * "\n")
            end
            return _json(Dict("ok" => true, "file" => f))
        catch e
            return _json(Dict("ok" => false, "error" => sprint(showerror, e)))
        end
    end))
    # What a scheduler region is HOLDING, asked of the scheduler itself. Separate from /api/regions
    # because it costs a round trip to the login node, and because an allocation bills for the time
    # it is held — so it wants to be visible on its own and lettable-go on demand.
    #
    # This is also the hub's RECONCILIATION. Everything else reads the cached placement, which is a
    # belief; the scheduler is the fact. When the two disagree the belief is wrong, so it is dropped
    # here and every open page is told — otherwise a node killed from the cluster side goes on
    # showing a walltime and a Release button until something else happens to notice.
    #
    # Only ever DROPS a belief the scheduler contradicts. It never asks for a node and never gives
    # one back, so refreshing a panel cannot cost or free an allocation.
    HTTP.register!(router, "GET", "/api/allocation", req -> begin
        name = get(HTTP.queryparams(HTTP.URI(req.target)), "region", "")
        r = ReportEngine.region_get(name)
        r === nothing && return _json(Dict("ok" => false, "error" => "no region `$name`"))
        r.scheduler === :none && return _json(Dict("ok" => true, "scheduler" => "none"))
        a = ReportEngine.region_allocation(r)
        (a === nothing || a.state === :unreachable) &&
            return _json(Dict("ok" => false, "error" => "cannot reach $(r.host)"))
        # `ok` means the scheduler could be ASKED. It said nothing about whether anything is held,
        # which readers took it for — so `held` is answered here, by the same rule the rest of the
        # hub uses, rather than re-derived from `state` by each caller.
        held = !ReportEngine.Sweep.settled(a)
        if !held && ReportEngine._region_holds_node(r)
            ReportEngine.region_forget_placement!(r)
            ReportEngine._rlog("region[$(r.name)]: the scheduler holds nothing — dropped the stale placement")
            _announce_region_change!(h, r.name)
        end
        _json(Dict("ok" => true, "scheduler" => String(r.scheduler), "job_name" => a.name,
                   "id" => a.id, "state" => String(a.state), "node" => a.node,
                   "held" => held, "allocState" => String(a.state),
                   "timeleft" => a.timeleft, "via" => r.host))
    end)
    # How busy the cluster is, for a cell that is waiting on it. "Queued" says nothing about whether
    # the answer is a minute or tomorrow; free cpus and the length of the queue do. Asked on hover,
    # never on a timer — it is a round trip to the login node, and nobody is watching most of the time.
    HTTP.register!(router, "GET", "/api/region-load", req -> begin
        name = get(HTTP.queryparams(HTTP.URI(req.target)), "region", "")
        r = ReportEngine.region_get(name)
        r === nothing && return _json(Dict("ok" => false, "error" => "no region `$name`"))
        kind = try; ReportEngine.region_scheduler(r); catch; :none; end
        kind === :none && return _json(Dict("ok" => true, "scheduler" => "none", "queues" => []))
        qs = isempty(r.partition) ? String[] : [r.partition]
        rows = try
            ReportEngine.Sweep.SchedulerDetect.load(s -> ReportEngine._run_on(r.host, s), kind, qs;
                                                    job = ReportEngine.region_alloc_name(r))
        catch
            ReportEngine.Sweep.SchedulerDetect.QueueLoad[]
        end
        # What this region asks for, returned here rather than pushed with the notebook state: the
        # state goes out on every change and nothing else needs these, while this is asked once, by
        # someone looking at a cell that is waiting for exactly this request to be satisfiable.
        ask = join(filter(!isempty, [r.cpus > 0 ? "$(r.cpus) cpu" * (r.cpus == 1 ? "" : "s") : "",
                                     r.mem, isempty(r.gpus) ? "" : "$(r.gpus) gpu",
                                     r.walltime, r.partition]), " · ")
        _json(Dict("ok" => true, "scheduler" => String(kind), "host" => r.host, "ask" => ask,
                   "gpus" => r.gpus, "partition" => r.partition,
                   "queues" => [Dict("name" => q.name, "nodes_free" => q.nodes_free,
                                     "nodes_total" => q.nodes_total, "cpus_free" => q.cpus_free,
                                     "cpus_total" => q.cpus_total, "queued" => q.queued,
                                     "down" => q.down, "eta" => q.eta) for q in rows]))
    end)
    # Ask the scheduler for more time on a region's allocation. Reports the outcome as a code plus
    # whatever the scheduler said; the popup words it.
    HTTP.register!(router, "POST", "/api/allocation/extend", req -> begin
        b = _body(req)
        r = ReportEngine.region_get(strip(String(get(b, "region", ""))))
        r === nothing && return _json(Dict("ok" => false, "error" => "no_region"))
        add = ReportEngine.Sweep.parse_duration(get(b, "by", "30m"))
        add > 0 || return _json(Dict("ok" => false, "error" => "bad_duration"))
        res = try
            ReportEngine.Sweep.extend_allocation!(ReportEngine.region_scheduler(r), r.host,
                                                  ReportEngine.region_alloc_name(r), add)
        catch e
            (; ok = false, reason = :unreachable, said = first(sprint(showerror, e), 200), added_s = 0)
        end
        # A longer job is a longer lease: the cached placement decides when the hub stops trusting
        # the node, so it has to learn about the extension or it expires the region early.
        res.ok && ReportEngine.region_extend_lease!(r, res.added_s)
        _json(Dict("ok" => res.ok === true, "error" => String(res.reason),
                   "said" => res.said, "added_s" => res.added_s))
    end)
    # "I am still here" — the idle clock restarts and any pending release is dropped.
    HTTP.register!(router, "POST", "/api/allocation/keep", req -> begin
        name = strip(String(get(_body(req), "region", "")))
        isempty(name) && return _json(Dict("ok" => false, "error" => "no_region"))
        # The clock the page is showing just moved, and nothing else would say so until the next
        # state push — which for an idle notebook is exactly what there isn't.
        _keep_region!(h, name)
        _json(Dict("ok" => true, "region" => name))
    end)
    HTTP.register!(router, "POST", "/api/allocation/release", req -> begin
        name = strip(String(get(_body(req), "region", "")))
        r = ReportEngine.region_get(name)
        r === nothing && return _json(Dict("ok" => false, "error" => "no region `$name`"))
        # Say so. The node is gone the moment this returns, and a panel still showing its walltime
        # reads as one that is still held.
        ok = _release_region!(h, r).ok
        _json(Dict("ok" => ok, "region" => r.name))
    end)
    # Create/update a named region and reconcile toward its warm count. The form sends every field it
    # shows; what it does not show (cache_root, curve, peer) keeps its stored value. The def is
    # persisted synchronously (fast, durable); the reconcile — which may provision a cold host for minutes —
    # runs in the background so the request returns at once. Re-runnable: it reconciles toward `warm`.
    HTTP.register!(router, "POST", "/api/regions", req -> begin
        b = _body(req)
        name = strip(String(get(b, "name", "")))
        isempty(name) && return _json(Dict("ok" => false, "error" => "need a region name"))
        host = strip(String(get(b, "host", "")))
        tr = Symbol(strip(String(get(b, "transport", "tunnel")))); tr in (:tunnel, :direct) || (tr = :tunnel)
        base_port = something(tryparse(Int, string(get(b, "base_port", "0"))), 0)
        (base_port == 0 || 1024 <= base_port <= 65533) ||
            return _json(Dict("ok" => false, "error" => "base_port must be 0 (auto) or 1024–65533"))
        warm = something(tryparse(Int, string(get(b, "warm", "0"))), 0); warm < 0 && (warm = 0)
        preload = strip(String(get(b, "preload", "")))
        (isempty(preload) || isdir(expanduser(preload))) ||
            return _json(Dict("ok" => false, "error" => "preload project dir not found: $preload"))
        data_root = strip(String(get(b, "data_root", "")))   # workers' data dir ON THE HOST (remote path) — verbatim
        threads = strip(String(get(b, "threads", "")))
        sysimage = string(get(b, "sysimage", "false")) in ("true", "1", "on", "yes")
        do_reconcile = string(get(b, "reconcile", "true")) != "false"
        # When the host fronts a scheduler, these say WHAT to ask it for. `:none` (the default, and
        # what every region written before this existed means) keeps the old behaviour exactly: run
        # on `host` itself.
        sched = Symbol(let x = strip(String(get(b, "scheduler", "none"))); isempty(x) ? "none" : x end)
        sched in (:none, :auto, :slurm, :pbs) ||
            return _json(Dict("ok" => false, "error" => "scheduler must be none, auto, slurm or pbs"))
        walltime = strip(String(get(b, "walltime", "")))
        # Idle release, written as a person says it ("30m", "1h", "1d"). A warning that lands after
        # the release cannot be answered, so it is refused. An idle timeout longer than the walltime
        # only means the job ends first, which is the site's business, so it is reported and allowed.
        #
        # Both come back as codes with the values that produced them; the form does the wording.
        SW = ReportEngine.Sweep
        idle_s = round(Int, SW.parse_duration(get(b, "idle_release", 0)))
        warn_s = round(Int, SW.parse_duration(get(b, "idle_warn", 0)))
        (idle_s > 0 && warn_s >= idle_s) &&
            return _json(Dict("ok" => false, "error" => "warn_not_shorter",
                              "idle_release" => SW.format_duration(idle_s),
                              "idle_warn" => SW.format_duration(warn_s)))
        notes = Any[]
        if idle_s > 0 && !isempty(walltime)
            wt = SW.sched_seconds(walltime)
            isfinite(wt) && wt <= idle_s &&
                push!(notes, Dict("code" => "idle_outlives_walltime", "walltime" => walltime,
                                  "idle_release" => SW.format_duration(idle_s)))
        end
        r = ReportEngine.region_set!(name; host = host, transport = tr, base_port = base_port,
                                     preload = isempty(preload) ? "" : abspath(expanduser(preload)),
                                     data_root = data_root, warm = warm, threads = threads, sysimage = sysimage,
                                     scheduler = sched, partition = strip(String(get(b, "partition", ""))),
                                     walltime = walltime,
                                     cpus = something(tryparse(Int, string(get(b, "cpus", "0"))), 0),
                                     mem = strip(String(get(b, "mem", ""))),
                                     gpus = strip(String(get(b, "gpus", ""))),
                                     account = strip(String(get(b, "account", ""))),
                                     alloc_name = strip(String(get(b, "alloc_name", ""))),
                                     submit = strip(String(get(b, "submit", ""))),
                                     idle_release = idle_s, idle_warn = warn_s,
                                     # A name with no value is a switch (`--exclusive`), so an empty value is kept. Only a
                                     # NAMELESS entry is dropped, which is what a half-typed row in the editor is.
                                     options = let o = get(b, "options", nothing)
                                         o isa AbstractDict ?
                                             Dict{String,String}(strip(String(k)) => (v === nothing ? "" : string(v))
                                                                 for (k, v) in o if !isempty(strip(String(k)))) :
                                             Dict{String,String}()
                                     end,
                                     prologue = strip(String(get(b, "prologue", ""))),
                                     machine = strip(String(get(b, "machine", ""))),
                                     liveness_grace = round(Int, SW.parse_duration(get(b, "liveness_grace", 0))))
        do_reconcile && Threads.@spawn try
            ReportEngine.region_reconcile!(r.name)   # no-op when warm==0 except draining excess
        catch e
            @warn "slate: region reconcile failed" region = r.name exception = (e, catch_backtrace())
        end
        _json(Dict("ok" => true, "name" => r.name, "notes" => notes,
                   "idle_release" => SW.format_duration(r.idle_release),
                   "idle_warn" => SW.format_duration(r.idle_warn)))
    end)
    # Delete a region: drain its warm workers first (best-effort), then drop the definition.
    # ── Named compute targets ────────────────────────────────────────────────────────────────
    # Machine-level, like regions: a cluster definition describes a MACHINE, and every notebook that
    # references it by name reads the same one. (They used to live in each notebook's footer, which
    # meant two notebooks against one cluster held two copies that drifted.)
    # `local_procs` rides along so the editor's placeholder can say what a target that sets nothing
    # will actually get, rather than the word "auto".
    HTTP.register!(router, "GET", "/api/clusters", _ ->
        # Each with its scheduler options as one map, whatever form the entry wrote them in.
        _json(Dict("clusters" => [merge(Dict{String,Any}(c), Dict{String,Any}("options" => ReportEngine.machine_options(c)))
                                  for c in ReportEngine.clusters_all()],
                   "local_procs" => ReportEngine.Sweep.local_procs())))
    HTTP.register!(router, "POST", "/api/clusters", req -> begin
        b = _body(req)
        name = strip(String(get(b, "name", "")))
        isempty(name) && return _json(Dict("ok" => false, "error" => "need a cluster name"))
        c = try; ReportEngine.cluster_set!(b); catch e
            return _json(Dict("ok" => false, "error" => first(sprint(showerror, e), 200)))
        end
        _json(Dict("ok" => true, "name" => String(get(c, "name", name))))
    end)
    # The scheduler options a job cell's editor suggests. A catalogue, not a permitted set — the
    # editor warns outside it and forwards the name anyway. Served rather than duplicated in JS so
    # what the UI offers and what Slate types cannot drift.
    # Machine-wide, so deliberately NOT `/api/sweep-options`: the page's `api()` helper rewrites any
    # `/api/…` into `/api/<notebook>/…`, and the two would collide on the per-cell route below.
    HTTP.register!(router, "GET", "/api/sched-options", _ -> _json(Dict("options" =>
        [Dict("key" => o.key, "flag" => o.flag, "pbs" => o.pbs,
              "hint" => o.hint, "count" => o.count)
         for o in ReportEngine.Sweep.sched_options()])))
    HTTP.register!(router, "POST", "/api/clusters/delete", req -> begin
        name = strip(String(get(_body(req), "name", "")))
        isempty(name) && return _json(Dict("ok" => false, "error" => "need a cluster name"))
        _json(Dict("ok" => ReportEngine.cluster_delete!(name), "name" => name))
    end)

    # ── Signing in to the hosts this machine actually uses ───────────────────────────────────
    # One list, keyed by HOST rather than by cluster or region (`_session_hosts`, server_facts.jl).
    # Sessions live in this process (see remotestore.jl), so this is machine-wide — one sign-in
    # covers every notebook, its sweeps and its regions. Pages read it from the facts; this route
    # answers the same thing for a caller that asks.
    # Brought up to date first: a page asks after changing something, and wants the result of it.
    HTTP.register!(router, "GET", "/api/facts", req -> (facts_refresh!(); _json(_json_finite(facts_snapshot()))))
    HTTP.register!(router, "GET", "/api/sessions", req -> begin
        doc = strip(String(get(HTTP.queryparams(HTTP.URI(req.target)), "doc", "")))
        nb = isempty(doc) ? nothing : lock(h.lock) do; get(h.notebooks, doc, nothing); end
        _json(Dict("sessions" =>
            [begin
                # `remembered_prompts` is what this host ASKED last time — better evidence than any
                # probe, and free. Absent that, the panel says "unknown" until someone probes.
                asked = try; ReportEngine.Sweep.SshTransport.remembered_prompts(hh); catch; []; end
                Dict("host" => hh, "used_by" => sort(uses),
                     "connected" => ReportEngine.Sweep.connected(hh),
                     "auth" => isempty(asked) ? "unknown" : "interactive",
                     "asks" => [first(p) for p in asked])
             end for (hh, uses) in sort(collect(_session_hosts(nb)); by = first)]))
    end)

    # What a host will ask for, WITHOUT authenticating — the server names its methods right after
    # the handshake. On demand, never on page load: this is a TCP connect and a key exchange per
    # host, and on a gated host every connection is a line in someone's auth log.
    HTTP.register!(router, "POST", "/api/sessions/probe", req -> begin
        host = strip(String(get(_body(req), "host", "")))
        isempty(host) && return _json(Dict("ok" => false, "error" => "need a host"))
        p = try; ReportEngine.Sweep.SshTransport.probe(host)
        catch e; return _json(Dict("ok" => false, "error" => first(sprint(showerror, e), 200))); end
        ms = String[String(m) for m in p.methods]
        auth = !p.reachable ? "unreachable" : ("already-authenticated" in ms) ? "connected" :
               ("publickey" in ms) ? "key" : ("keyboard-interactive" in ms) ? "interactive" : "unknown"
        auth == "connected" || session_probed!(host, auth, something(p.error, ""))
        _json(Dict("ok" => p.reachable, "host" => host, "methods" => ms, "error" => p.error, "auth" => auth))
    end)

    # ── Logging in to a host ─────────────────────────────────────────────────────────────────
    # On a cluster that refuses keys, authenticating is a thing a PERSON does — so nothing else
    # may start it. Opening a notebook, reconciling a sweep and polling a roster all run against a
    # session that already exists and report "not signed in" otherwise; this route is the one place
    # that may prompt, because a button was pressed to reach it.
    HTTP.register!(router, "GET", "/api/host-session", req -> begin
        q = HTTP.queryparams(HTTP.URI(req.target))
        host = strip(String(get(q, "host", "")))
        _json(Dict("host" => host, "connected" => !isempty(host) && ReportEngine.Sweep.connected(host)))
    end)
    HTTP.register!(router, "POST", "/api/host-session", req -> begin
        b = _body(req)
        host = strip(String(get(b, "host", "")))
        isempty(host) && return _json(Dict("ok" => false, "error" => "need a host"))
        if get(b, "logout", false) === true
            ReportEngine.Sweep.disconnect!(host)
            return _json(Dict("ok" => true, "connected" => ReportEngine.Sweep.connected(host)))
        end
        # The prompts land in the browser that asked, so this call is as long as the person takes to
        # answer them. Off the request task would mean answering a dialog whose result nothing reads.
        ok = try; ReportEngine.Sweep.connect!(host; interactive = true)
        catch e; return _json(Dict("ok" => false, "error" => first(sprint(showerror, e), 200))); end
        why = ok ? "" : ReportEngine.Sweep.last_connect_failure(host)
        _json(Dict("ok" => ok, "connected" => ReportEngine.Sweep.connected(host),
                   "error" => ok ? "" : isempty(why) ? "could not authenticate to $host" : why))
    end)

    # What scheduler(s) a host has, so the region form knows whether to ask for a walltime and a
    # partition — and can offer the queues as a MENU rather than a blank box. Cached per host: it is
    # a round trip, and the answer rarely moves.
    HTTP.register!(router, "GET", "/api/scheduler", req -> begin
        host = get(HTTP.queryparams(HTTP.URI(req.target)), "host", "")
        isempty(host) && return _json(Dict("kinds" => String[]))
        det = try; ReportEngine.Sweep.detect_scheduler(host); catch; nothing; end
        det === nothing && return _json(Dict("kinds" => String[], "error" => "could not ask $host"))
        SD = ReportEngine.Sweep.SchedulerDetect
        _json(Dict(
            "kinds" => String[String(s.kind) for s in det.found],
            "suggested" => String(SD.suggested(det)),
            "versions" => Dict(String(s.kind) => s.version for s in det.found),
            "partitions" => Dict(String(s.kind) =>
                [Dict("name" => p.name, "gpus" => p.gpus, "maxtime" => p.maxtime, "up" => p.up)
                 for p in s.partitions] for s in det.found)))
    end)

    # Prepare a region (`prepare_region!`): started in the background, followed by polling the GET.
    # Body {name, node?: true|false}; `node` absent runs the node stage on a first prepare only.
    HTTP.register!(router, "POST", "/api/regions/prepare", req -> begin
        b = _body(req)
        r = ReportEngine.region_get(strip(String(get(b, "name", ""))))
        r === nothing && return _json(Dict("ok" => false, "error" => "no such region"))
        n = get(b, "node", nothing)
        node = n isa Bool ? n : nothing
        project = strip(String(get(b, "project", "")))
        try; ReportEngine._reference_env(isempty(project) ? r.preload : project)
        catch e; return _json(Dict("ok" => false, "error" => sprint(showerror, e))); end
        # An open notebook's prepare goes through it, which queues behind another environment's prepare.
        nb = node === false ? nothing : _open_notebook_at(h, project)
        if nb !== nothing
            ReportEngine.prepare_running(r.name; env = _nb_origin_env(nb)) || _prepare_for_notebook!(nb, r.name)
            return _json(Dict("ok" => true, "notebook" => nb.id))
        end
        st = ReportEngine.preparing(r.name)
        (st !== nothing && st["running"] === true) && return _json(Dict("ok" => true, "preparing" => st))
        Threads.@spawn try
            ReportEngine.prepare_region!(r.name; node = node, project = project)
        catch e
            ReportEngine.prepare_failed_to_start!(r.name, e)
        end
        _json(Dict("ok" => true))
    end)
    # From a notebook: prepare the region for THIS notebook's project, keep the node for its worker,
    # and re-run the cells that waited. Body {region}.
    HTTP.register!(router, "POST", "/api/{id}/prepare-region", req -> _withnb(h, req, nb -> begin
        r = ReportEngine.region_get(strip(String(get(_body(req), "region", ""))))
        r === nothing && return _json(Dict("ok" => false, "error" => "no such region"))
        # Queued behind a prepare for another environment, rather than dropped (`_prepare_for_notebook!`).
        ReportEngine.prepare_running(r.name; env = _nb_origin_env(nb)) || _prepare_for_notebook!(nb, r.name)
        _json(Dict("ok" => true))
    end))
    # A machine: what preparing it found, what has passed a test task there, and preparing it.
    # The scheduler commands this hub has sent `host`: live counts, and per-minute history over the last
    # `hours` from the history file (`Sweep.note_sched_calls!`). Read locally; asks the cluster nothing.
    HTTP.register!(router, "GET", "/api/sched-calls", req -> begin
        q = HTTP.queryparams(HTTP.URI(req.target))
        host = String(get(q, "host", ""))
        hours = clamp(something(tryparse(Float64, get(q, "hours", "24")), 24.0), 0.25, 24 * 31)
        _json(_sched_calls_view(host, hours))
    end)
    HTTP.register!(router, "GET", "/api/machines/view", req -> begin
        q = HTTP.queryparams(HTTP.URI(req.target))
        _json(ReportEngine.machine_view(String(get(q, "name", ""))))
    end)
    HTTP.register!(router, "POST", "/api/machines/prepare", req -> begin
        name = strip(String(get(_body(req), "name", "")))
        ReportEngine.cluster_get(name) === nothing && return _json(Dict("ok" => false, "error" => "no machine `$name`"))
        key = ReportEngine._machine_key(name)
        st = ReportEngine.preparing(key)
        (st !== nothing && st["running"] === true) && return _json(Dict("ok" => true, "key" => key))
        Threads.@spawn try
            ReportEngine.prepare_machine!(name)
        catch e
            ReportEngine.prepare_failed_to_start!(key, e)
        end
        _json(Dict("ok" => true, "key" => key))
    end)
    # A sweep card's Prepare: test the notebook's environment on the machine its job cell names, with
    # the cell's node type. The cell runs again when it ends, so the card picks up the result.
    HTTP.register!(router, "POST", "/api/{id}/prepare-batch", req -> _withnb(h, req, nb -> begin
        b = _body(req)
        machine = strip(String(get(b, "machine", "")))
        ReportEngine.cluster_get(machine) === nothing &&
            return _json(Dict("ok" => false, "error" => "no machine `$machine`"))
        key = ReportEngine._batch_key(machine)
        st = ReportEngine.preparing(key)
        (st !== nothing && st["running"] === true) && return _json(Dict("ok" => true, "key" => key))
        cid = String(get(b, "cell", ""))
        cell = lock(nb.lock) do; findfirst(c -> c.id == cid, nb.report.cells); end
        attrs = cell === nothing ? Dict{String,String}() : ReportEngine.cell_attrs(nb.report.cells[cell])
        res = something(ReportEngine.Sweep.attr_resources(attrs), NamedTuple())
        Threads.@spawn try
            ReportEngine.prepare_batch!(machine; project = nb.path, resources = res)
            again = lock(nb.lock) do
                i = findfirst(c -> c.id == cid, nb.report.cells)
                i !== nothing && ReportEngine.restale!(nb.report.cells[i])
            end
            again === true && _ensure_runner!(nb)
        catch e
            ReportEngine.prepare_failed_to_start!(key, e)
        end
        _json(Dict("ok" => true, "key" => key))
    end))
    # Every prepare a region has had, newest first, and one of them in full. Kept, never rewritten.
    HTTP.register!(router, "GET", "/api/regions/prepare/reports", req -> begin
        q = HTTP.queryparams(HTTP.URI(req.target))
        _json(Dict("ok" => true, "reports" => ReportEngine.prepare_reports(get(q, "name", ""))))
    end)
    HTTP.register!(router, "GET", "/api/regions/prepare/report", req -> begin
        q = HTTP.queryparams(HTTP.URI(req.target))
        rep = ReportEngine.prepare_report(get(q, "name", ""), get(q, "id", ""))
        rep === nothing ? _json(Dict("ok" => false, "error" => "no such report")) :
                          _json(Dict("ok" => true, "report" => rep))
    end)
    HTTP.register!(router, "GET", "/api/regions/prepare", req -> begin
        q = HTTP.queryparams(HTTP.URI(req.target))
        name = String(get(q, "name", ""))
        r = ReportEngine.region_get(name)
        if r === nothing && (startswith(name, "batch_") || startswith(name, "machine_"))
            # A machine, alone or prepared for batch work, has no region record; its latest report stands in.
            st = ReportEngine.preparing(name)
            reps = ReportEngine.prepare_reports(name)
            last = isempty(reps) ? nothing : ReportEngine.prepare_report(name, String(reps[1]["id"]))
            rec = last === nothing ? Dict{String,Any}() : get(last, "record", Dict{String,Any}())
            return _json(Dict("ok" => true, "preparing" => st, "readiness" => rec,
                              "last_log" => (last === nothing || (st !== nothing && st["running"] === true)) ?
                                            Any[] : get(last, "log", Any[])))
        end
        r === nothing && return _json(Dict("ok" => false, "error" => "no such region"))
        st = ReportEngine.preparing(r.name)
        # Not running: the latest report's whole log, for the Activity view of a finished prepare.
        last = (st !== nothing && st["running"] === true) ? nothing :
               ReportEngine.prepare_report(r.name, String(get(r.readiness, "report", "")))
        # Why the asking notebook needs the region prepared again ("" when it does not), so the dialog
        # says so however it was opened. Read from what the hub holds; nothing is asked of the host.
        nb = lock(h.lock) do; get(h.notebooks, String(get(q, "nb", "")), nothing); end
        why = nb === nothing ? "" : try; _prepare_reason(r, _nb_origin_env(nb)); catch; ""; end
        _json(Dict("ok" => true, "preparing" => st, "readiness" => ReportEngine.readiness_view(r),
                   "reason" => why, "last_log" => last === nothing ? Any[] : get(last, "log", Any[])))
    end)
    HTTP.register!(router, "POST", "/api/regions/delete", req -> begin
        b = _body(req)
        name = strip(String(get(b, "name", "")))
        isempty(name) && return _json(Dict("ok" => false, "error" => "need a region name"))
        # Drop the RECORD before answering, and reap its workers after. Deleting the record is a file
        # write; reaping is ssh to a host that may be slow or gone — so the whole thing used to be
        # spawned, and the browser's refresh then read a registry the delete had not reached yet.
        # The region reappeared until a manual reload, which reads as "delete does not work".
        rec = try; ReportEngine.region_get(name); catch; nothing; end   # captured: the reap needs its host
        try; ReportEngine.region_delete!(name); catch e
            @warn "slate: region delete failed" region = name exception = (e, catch_backtrace())
            return _json(Dict("ok" => false, "error" => "could not delete `$name`"))
        end
        # A machine's own region outlives this: what was dropped is only what had been changed in it,
        # and its workers and node stay.
        ReportEngine.region_get(name) === nothing ||
            return _json(Dict("ok" => true, "name" => name, "reset" => true))
        Threads.@spawn try; ReportEngine.region_reap!(rec, name); catch e
            @warn "slate: region teardown failed" region = name exception = (e, catch_backtrace())
        end
        _json(Dict("ok" => true, "name" => name))
    end)
    # The emit channel on or off for every local worker (docs/_emit-channel.md): off sends every
    # `slate_emit` over the gate stream, for comparing the two on the same notebook.
    for (path, on) in (("/api/_emit_channel/on", true), ("/api/_emit_channel/off", false))
        HTTP.register!(router, "POST", path, _ -> begin
            nbs = lock(() -> collect(values(h.notebooks)), h.lock)
            ks = reduce(vcat, (_nb_kernels(nb) for nb in nbs); init = Any[])
            _json(Dict("on" => ReportEngine.set_emit_channel!(on, ks)))
        end)
    end
    # Instrumentation, off unless asked for. See `SlateDiag`.
    HTTP.register!(router, "GET", "/api/_diag", _ -> _json(SlateDiag.diag_snapshot()))
    HTTP.register!(router, "POST", "/api/_diag/on", _ -> _json(Dict("enabled" => SlateDiag.diag_enable!(true))))
    HTTP.register!(router, "POST", "/api/_diag/off", _ -> _json(Dict("enabled" => SlateDiag.diag_enable!(false))))
    HTTP.register!(router, "GET", "/api/_diag/allocs", req -> begin
        q = HTTP.queryparams(HTTP.URI(req.target))
        _json(SlateDiag.alloc_sites(
            seconds   = something(tryparse(Float64, get(q, "seconds", "5")), 5.0),
            rate      = something(tryparse(Float64, get(q, "rate", "0.0005")), 0.0005),
            limit     = something(tryparse(Int, get(q, "limit", "25")), 25),
            by        = get(q, "by", "count") == "bytes" ? :bytes : :count,
            min_bytes = something(tryparse(Int, get(q, "min_bytes", "0")), 0),
            depth     = clamp(something(tryparse(Int, get(q, "depth", "1")), 1), 1, 12)))
    end)
    # Manually reap a specific remote worker (kill process + remove its manifest). Body {host, port}.
    # Never automatic — the user decides, so a worker with useful results is never killed out from under them.
    HTTP.register!(router, "POST", "/api/reap-worker", req -> begin
        b = _body(req)
        host = strip(String(get(b, "host", "")))
        port = tryparse(Int, string(get(b, "port", "")))
        (isempty(host) || port === nothing) && return _json(Dict("ok" => false, "error" => "need host + port"))
        host == "local" && return _json(Dict("ok" => _reap_local_worker!(h, port)))
        try; _drop_kernels_for_worker!(h, host, port); catch; end   # wake any eval bound to this worker before it dies
        _json(Dict("ok" => ReportEngine.reap_remote_worker(host, port)))
    end)
    # Restart ONE worker, named as the roster names it. Distinct from reap: reap leaves the notebook
    # worker-less until someone runs it, which is right when you meant to remove it and wrong when you
    # meant to repair it — the usual case on a cluster node that has gone strange.
    HTTP.register!(router, "POST", "/api/restart-worker", req -> begin
        b = _body(req)
        host = strip(String(get(b, "host", "")))
        port = tryparse(Int, string(get(b, "port", "")))
        (isempty(host) || port === nothing) && return _json(Dict("ok" => false, "error" => "need host + port"))
        n, msg = restart_worker!(h, host, port)
        _json(Dict("ok" => true, "restarted" => n, "message" => msg))
    end)
    # Recorded telemetry history for a worker on a host — the hub's ring for its live kernel connection,
    # for the worker-detail popup's CPU/memory history chart. Query {host, port}. Empty `samples` when the
    # hub isn't connected to that worker (only its point-in-time `.stats` is then available via the roster).
    HTTP.register!(router, "GET", "/api/worker-stats", req -> begin
        q = HTTP.queryparams(HTTP.URI(req.target))
        # A notebook's worker named by its side follows that side through restarts.
        haskey(q, "nb") && return _json(_json_finite(_side_telemetry(h, String(q["nb"]), String(get(q, "side", "")),
            something(tryparse(Float64, String(get(q, "since", ""))), -Inf))))
        host = strip(String(get(q, "host", ""))); port = tryparse(Int, String(get(q, "port", "")))
        (isempty(host) || port === nothing) && return _json(Dict("ok" => false, "error" => "need host + port"))
        # host="local" is the hub's own machine (see /api/local-workers): its telemetry ring is keyed by
        # connection name, not host:port, so resolve the port back to its kernel's conn first.
        hist = host == "local" ? _local_kernel_history(h, port) : ReportEngine.worker_stats_history(host, port)
        # `full=1`: every field of every sample, for the telemetry view; with `since=<t>`, only the
        # samples after hub time `t`, so the open view adds what is new instead of refetching an hour.
        if get(q, "full", "") == "1"
            since = something(tryparse(Float64, String(get(q, "since", ""))), -Inf)
            runs = [_run_json(r) for r in _worker_runs(h, host, port, since)]
            return _json(_json_finite(Dict("ok" => true, "host" => host, "port" => port,
                                           "samples" => [_sample_full(s) for s in hist if s.rcv > since],
                                           "runs" => runs)))
        end
        _json(Dict("ok" => true, "host" => host, "port" => port,
                   "samples" => [Dict("t" => round(s.rcv), "cpu" => s.cpu, "rss" => s.rss, "memo" => s.memo,
                                      "sys_cpu" => s.sys_cpu, "load1" => s.load1,
                                      "gpu" => _gpu_util(s), "gpu_mem" => _gpu_mem(s)) for s in hist]))
    end)
    # A collection run now on a notebook's worker, for the telemetry view: {nb, side, full}.
    HTTP.register!(router, "POST", "/api/worker-gc", req -> begin
        body = try; JSON.parse(String(req.body)); catch; Dict{String,Any}(); end
        _, k = _side_kernel(h, String(get(body, "nb", "")), String(get(body, "side", "")))
        (k === nothing || k.conn === nothing) && return _json(Dict("ok" => false, "error" => "no worker connected"))
        r = try
            ReportEngine._tool(k, "__slate_gc", Dict{String,Any}("full" => get(body, "full", false) === true); timeout = 120.0)
        catch e
            return _json(Dict("ok" => false, "error" => sprint(showerror, e)))
        end
        _json(Dict("ok" => true, "result" => r))
    end)
    # Sysimage build state for a region's env — one ssh to the host: is it built (key/size/age), building
    # now, is there a compiler. Feeds the Regions UI sysimage panel. Query {region}.
    HTTP.register!(router, "GET", "/api/sysimage", req -> begin
        name = strip(String(get(HTTP.queryparams(HTTP.URI(req.target)), "region", "")))
        isempty(name) && return _json(Dict("ok" => false, "error" => "need a region"))
        r = ReportEngine.region_get(name)
        r === nothing && return _json(Dict("ok" => false, "error" => "no region '$name'"))
        _json(ReportEngine.sysimage_view(r))
    end)
    HTTP.register!(router, "GET", "/n/{id}", req -> begin
        id = HTTP.getparam(req, "id")
        nb = lock(h.lock) do; get(h.notebooks, id, nothing); end
        # Not open → home, so a stale link lands somewhere useful. EXCEPT in an app, where `/` is
        # itself a redirect BACK to the current notebook: bouncing an unknown id there can only ever
        # close a loop, never resolve. An app has no notebook switcher to send anyone to anyway, so
        # the honest answer is that this document isn't here.
        if nb === nothing
            return h.app ? HTTP.Response(404, ["Cache-Control" => "no-store"],
                                         "No such notebook in this app.") :
                           HTTP.Response(302, ["Location" => "/"])
        end
        # Merge the notebook's `@use` import-map entries into the shell's single importmap (so
        # front-end JS can `import` them); verbatim shell when there are none. Then stamp the app
        # posture + presentation defaults into the shell, so the page knows which UI to build
        # before its first paint (a page that painted the authoring chrome and then tore it down
        # would flash every control app mode exists to hide).
        _html(_inject_hosted(_inject_kinds(_inject_app(_inject_imports(_with_settings(read(_ASSET, String)), _effective_imports(nb)), h, nb;
                                                       preview = _app_preview(req.target))), req, nb))
    end)
    # A job cell's scheduler options, read and written as a MAP rather than as header tags: half of
    # what a scheduler accepts cannot survive a header (`--licenses=ansys@srv` loses its `=` to the
    # tag sanitiser), and an option a cell cannot express is a batch script a notebook cannot
    # replace. Stored in the `Slate.job` footer, merged over the header attrs when the cell runs.
    # Body {cell, options: {k: v}}; a key with an empty value is removed.
    HTTP.register!(router, "POST", "/api/{id}/sweep-options", req -> _withnb(h, req, nb -> begin
        b = _body(req)
        cid = strip(String(get(b, "cell", "")))
        isempty(cid) && return _json(Dict("ok" => false, "error" => "need a cell"))
        opts = get(b, "options", Dict{String,Any}())
        clean = Dict{String,String}()
        for (k, v) in (opts isa AbstractDict ? opts : Dict{String,Any}())
            ks, vs = strip(String(k)), strip(String(v))
            # The footer is JSON, so escaping is the format's problem and a value may contain
            # anything. Only an empty key or value is dropped — that is how a row is REMOVED.
            (isempty(ks) || isempty(vs)) && continue
            clean[ks] = vs
        end
        lock(nb.lock) do
            all = Dict{String,Dict{String,String}}(get(nb.report.meta, "jobopts", Dict{String,Dict{String,String}}()))
            isempty(clean) ? delete!(all, cid) : (all[cid] = clean)
            isempty(all) ? delete!(nb.report.meta, "jobopts") : (nb.report.meta["jobopts"] = all)
        end
        _persist!(nb; label = "sweep options · $cid")
        _json(Dict("ok" => true, "cell" => cid, "options" => clean))
    end))
    HTTP.register!(router, "GET", "/api/{id}/sweep-options", req -> _withnb(h, req, nb -> begin
        cid = strip(String(get(HTTP.queryparams(HTTP.URI(req.target)), "cell", "")))
        all = lock(nb.lock) do; get(nb.report.meta, "jobopts", Dict{String,Dict{String,String}}()); end
        _json(Dict("ok" => true, "options" => isempty(cid) ? all : get(all, cid, Dict{String,String}())))
    end))
    HTTP.register!(router, "GET", "/api/{id}/state", req -> _withnb(h, req, nb -> (sync_from_file!(nb); _refresh_extensions_for_page!(nb); _json(state_json(nb)))))
    # A worker's log tail + status for the worker dock. `?side=` selects the
    # worker (""=main, else a region); local reads the log file, remote ssh-tails it. Polled while open.
    HTTP.register!(router, "POST", "/api/{id}/worker-log-io", req -> _withnb(h, req, nb -> begin
        b = _body(req)
        opts = (; (Symbol(k) => v for (k, v) in b)...)
        _json(_worker_log_io(nb, String(get(b, "side", "")), String(get(b, "action", "")), opts))
    end))
    HTTP.register!(router, "GET", "/api/{id}/worker-log", req -> _withnb(h, req, nb -> begin
        q = HTTP.queryparams(HTTP.URI(req.target))
        side = get(q, "side", "")
        lines = clamp(something(tryparse(Int, get(q, "lines", "300")), 300), 1, 5000)
        _json(_worker_log(nb, side, lines))
    end))
    # Content-addressed output image (see server_history.jl `_externalize_blobs`): immutable, so the
    # browser caches it forever — a reload re-uses the cached image instead of re-downloading it.
    # Not on a hosted hub (`_output_cache`).
    HTTP.register!(router, "GET", "/api/{id}/blob/{hash}", req -> begin
        # memory tier (plot rasters) → durable disk tier (animation stacks); the latter may be gzip'd.
        b = blob_lookup(string(HTTP.getparam(req, "id"), "/", HTTP.getparam(req, "hash")))
        b === nothing && return HTTP.Response(404, "no such blob")
        hdrs = ["Content-Type" => b[1], "Cache-Control" => _output_cache()]
        isempty(b[3]) || (push!(hdrs, "Content-Encoding" => b[3]); return HTTP.Response(200, hdrs, b[2]))
        # A clip (a slide figure's step) is seeked by byte range: answered with the whole body, the
        # browser cannot seek it at all.
        push!(hdrs, "Accept-Ranges" => "bytes")
        _ranged(req, hdrs, length(b[2]), () -> b[2], (lo, hi) -> b[2][lo+1:hi+1])
    end)
    # Full result for a truncated output — only serves temp files WE registered (no path traversal).
    HTTP.register!(router, "GET", "/api/{id}/output/{name}", req -> begin
        id, name = HTTP.getparam(req, "id"), HTTP.getparam(req, "name")
        path = outfile_get(string(id, "/", name))
        path === nothing && return HTTP.Response(404, "no such output")
        isfile(path) || (path = _fetch_overflow!(h, id, name))
        path === nothing && return HTTP.Response(404, "The full output is no longer on the machine that produced it.")
        mime = endswith(path, ".html") ? "text/html; charset=utf-8" : "text/plain; charset=utf-8"
        HTTP.Response(200, ["Content-Type" => mime, "Cache-Control" => _output_cache()], read(path))
    end)
    # The workbook scratchpad: run a throwaway snippet in the notebook's kernel without adding a
    # cell. A reader can't add cells, so without this the only place to try something is inside an
    # exercise they then have to put back. Same machinery the agent's `slate.eval` uses, so the
    # result lands in the scratch panel that already exists and nothing new renders it.
    #
    # No per-cell check here because there is no cell: a workbook reader can already run their own
    # code in the worker (that IS the exercise), so this grants nothing app mode was withholding.
    HTTP.register!(router, "POST", "/api/{id}/scratch-eval", req -> _withnb(h, req, nb -> begin
        h.workbook || return _app_denied(req.target)
        src = String(get(_body(req), "source", ""))
        isempty(strip(src)) && return _json(Dict("ok" => false, "error" => "nothing to run"))
        r = agent_scratch_eval_bg!(nb, src)
        _json(Dict("ok" => true, "done" => r.done, "job" => r.jobid, "text" => r.text))
    end))
    # The exercise as the author shipped it, for the Reset button. Only for a cell the reader is
    # allowed to edit in the first place: otherwise this would hand out the author's source for
    # every cell in an app, which is precisely what the reading view is not showing them.
    HTTP.register!(router, "GET", "/api/{id}/workbook-stub/{cid}", req -> _withnb(h, req, nb -> begin
        cid = HTTP.getparam(req, "cid")
        (h.workbook && _workbook_cell_allowed(nb, cid)) || return _app_denied(req.target)
        src = _workbook_stub_source(nb, cid)
        src === nothing && return _json(Dict("ok" => false, "error" => "no original on file for this cell"))
        _json(Dict("ok" => true, "source" => src))
    end))
    HTTP.register!(router, "POST", "/api/{id}/cell/{cid}", req -> _withnb(h, req, nb -> begin
        b = _body(req)
        cid = HTTP.getparam(req, "cid")
        # In a workbook the route is served, but only for the cells the document marks `editable`.
        # The refusal belongs here rather than in the UI: the allowlist can only see the path.
        if h.workbook && !_workbook_cell_allowed(nb, cid)
            return _app_denied(req.target)
        end
        edit_cell!(nb, cid, get(b, "source", ""); force = get(b, "force", false) === true)
        # The receipt, not the notebook. The result of this run already reaches the browser over the
        # live `celldone:` push, so answering with full state sends every cell's output a second time
        # — the dominant cost of a run on a large document. `revs` lets the client notice a push that
        # never arrived and pull `/state` once (see `applyAck`), which is the cover the full reply
        # used to give for free. Same trade the bind route already makes.
        _json(_ack_json(nb))
    end))
    HTTP.register!(router, "POST", "/api/{id}/complete", req -> _withnb(h, req, nb -> begin
        body = _body(req)
        code = String(get(body, "code", ""))
        # `Int(...)` throws InexactError on a JSON float (`pos: 3.5`); round + tryparse defensively.
        n = ncodeunits(code)
        pos = clamp(round(Int, something(tryparse(Float64, string(get(body, "pos", n))), Float64(n))), 0, n)
        pstart, prefix, dotted = _id_prefix(code, pos)
        # Completion resolves WHERE the cells eval (the worker, for a gate kernel), so
        # `using`'d packages and evaluated bindings complete — not just server-side globals.
        items, from, to = (Tuple{String,String}[], pstart, pos)
        try
            r = ReportEngine.complete(nb.kernel, nb.report, code, pos)
            items = Tuple{String,String}[(String(t), String(k)) for (t, k) in r.items]
            from = Int(r.from); to = Int(r.to)
        catch
        end
        if !dotted                          # union in cell-local bindings (skip field access)
            have = Set(first.(items))
            lset = Set(String(s) for s in (try; _cell_locals(code); catch; Set{Symbol}(); end))
            # A CURRENT-cell binding is the top tier ("local") — even one already evaluated (so the
            # worker returned it as "notebook"): re-tag those, then prepend the not-yet-run ones.
            isempty(lset) || (items = Tuple{String,String}[(t, t in lset ? "local" : k) for (t, k) in items])
            extra = sort!(String[n for n in lset if startswith(n, prefix) && !(n in have)])
            isempty(extra) || (items = vcat(Tuple{String,String}[(n, "local") for n in extra], items))
        end
        items = _rank_completions(items, prefix)
        # `@bind` vars expand to consts, so the completer tags them "const" — relabel them "bind"
        # for a clearer icon (a control, not a constant).
        bindnames = Set(String(b.name) for c in nb.report.cells for b in c.binds)
        isempty(bindnames) || (items = Tuple{String,String}[(t, t in bindnames ? "bind" : k) for (t, k) in items])
        # latex/emoji: a partial query returns the NAME (`\alpha`); attach the resolved symbol as
        # `apply` so the UI shows the name (filterable) but inserts the character in one step.
        comps = map(items) do (t, k)
            d = Dict{String,Any}("text" => t, "kind" => k)
            if k == "latex" && startswith(t, "\\")
                sym = ReportEngine.latex_symbol(t)
                isempty(sym) || (d["apply"] = sym)
            end
            d
        end
        _json(Dict("completions" => comps, "from" => from, "to" => to))
    end))
    HTTP.register!(router, "POST", "/api/{id}/cell-add", req -> _withnb(h, req, nb -> begin
        b = _body(req)
        add_cell!(nb, get(b, "after", ""), get(b, "kind", "code"); before = get(b, "before", false) === true)
        _json(state_json(nb))
    end))
    HTTP.register!(router, "POST", "/api/{id}/cell-rename/{cid}", req -> _withnb(h, req, nb -> begin
        ok, msg = rename_cell!(nb, HTTP.getparam(req, "cid"), get(_body(req), "newid", ""))
        ok ? _json(state_json(nb)) : HTTP.Response(400, msg)
    end))
    HTTP.register!(router, "POST", "/api/{id}/cell-split/{cid}", req -> _withnb(h, req, nb -> begin
        b = _body(req); split_cell!(nb, HTTP.getparam(req, "cid"), get(b, "before", ""), get(b, "after", "")); _json(state_json(nb))
    end))
    HTTP.register!(router, "POST", "/api/{id}/cell-merge/{cid}", req -> _withnb(h, req, nb -> begin
        merge_cell!(nb, HTTP.getparam(req, "cid"), get(_body(req), "source", "")); _json(state_json(nb))
    end))
    HTTP.register!(router, "POST", "/api/{id}/cell-delete/{cid}", req -> _withnb(h, req, nb ->
        (delete_cell!(nb, HTTP.getparam(req, "cid")); _json(state_json(nb)))))
    HTTP.register!(router, "POST", "/api/{id}/cells-delete", req -> _withnb(h, req, nb -> begin
        b = _body(req); delete_cells!(nb, get(b, "ids", String[]); verb = get(b, "verb", "delete")); _json(state_json(nb))
    end))
    HTTP.register!(router, "POST", "/api/{id}/cells-paste", req -> _withnb(h, req, nb -> begin
        b = _body(req); paste_cells!(nb, get(b, "after", ""), get(b, "cells", Any[])); _json(state_json(nb))
    end))
    HTTP.register!(router, "POST", "/api/{id}/cell-move/{cid}", req -> _withnb(h, req, nb -> begin
        b = _body(req); cid = HTTP.getparam(req, "cid")
        haskey(b, "target") ? move_cell_rel!(nb, cid, b["target"], get(b, "before", true) === true) :
                              move_cell!(nb, cid, get(b, "dir", "up"))
        _json(state_json(nb))
    end))
    HTTP.register!(router, "POST", "/api/{id}/cell-type/{cid}", req -> _withnb(h, req, nb -> begin
        b = _body(req)
        set_kind!(nb, HTTP.getparam(req, "cid"), get(b, "kind", "code"); source = get(b, "source", nothing)); _json(state_json(nb))
    end))
    HTTP.register!(router, "POST", "/api/{id}/controls", req -> _withnb(h, req, nb -> begin
        set_controls_map!(nb, get(_body(req), "map", Dict{String,Any}())); _json(state_json(nb))
    end))
    # Rewrite many cells' sources in ONE operation — notebook-wide find-and-replace. Body
    # {edits: {cellId: newSource, …}, label}. The browser sends each cell's COMPLETE new text (taken
    # from its editor, so unsaved edits are carried in) rather than a find/replace instruction, the
    # same way `cell-type` sends `source`. One undo entry + one history checkpoint for the whole
    # rewrite, so ⌘Z reverses it as the single action the user asked for; `label` is what the undo
    # toast and the timeline entry say. Cells land STALE — a text substitution shouldn't start a run.
    HTTP.register!(router, "POST", "/api/{id}/cells-replace", req -> _withnb(h, req, nb -> begin
        b = _body(req); e = get(b, "edits", nothing)
        e isa AbstractDict || return _json(Dict("ok" => false, "changed" => 0))
        n = replace_cells!(nb, e; label = String(get(b, "label", "replace")))
        j = state_json(nb); j["changed"] = n; _json(j)
    end))
    # Format code-cell texts (server_codeformat.jl) without changing the notebook: the page applies
    # the result, through `cells-replace` when authoring and into the editors in a workbook. Body
    # {sources: {cellId: text, …}, formatted?}; `formatted` carries a browser-side formatter's output
    # for the hub to check. Answers {formatted, failed, formatter}.
    HTTP.register!(router, "POST", "/api/{id}/format", req -> _withnb(h, req, nb -> begin
        b = _body(req); s = get(b, "sources", nothing); f = get(b, "formatted", nothing)
        s isa AbstractDict || return _json(Dict("ok" => false, "message" => "no sources"))
        r = format_texts(nb, s; formatted = f isa AbstractDict ? f : nothing)
        _json(Dict{String,Any}("ok" => true, "formatted" => r.formatted, "failed" => r.failed,
                               "formatter" => r.formatter))
    end))
    # The formatter this notebook uses, and the global default the Settings panel edits.
    HTTP.register!(router, "GET", "/api/{id}/formatter", req -> _withnb(h, req, nb ->
        _json(merge(notebook_formatter(nb), Dict{String,Any}("default" => formatter_default())))))
    # The global default formatter: a setting of this installation, so reachable without a notebook
    # too (the front page's Settings), under the bare path as well as the notebook-scoped one.
    fmt_default_post = req -> begin
        n = String(get(_body(req), "name", ""))
        n in FORMATTERS || return _json(Dict("ok" => false, "message" => "unknown formatter"))
        set_formatter_default!(n)
        _json(Dict{String,Any}("ok" => true, "default" => formatter_default()))
    end
    HTTP.register!(router, "POST", "/api/{id}/formatter-default", fmt_default_post)
    HTTP.register!(router, "POST", "/api/formatter-default", fmt_default_post)
    HTTP.register!(router, "GET", "/api/formatter-default", _ ->
        _json(Dict{String,Any}("default" => formatter_default())))
    # Set/clear a cell behavior flag (collapsed / hidecode / trace / cache / …) across one or many cells
    # in ONE persist → one history entry. Body {flag, value, cells?}: `cells` (a list of ids) targets
    # just those, omitted ⇒ every applicable cell. An eval-affecting flag (trace/cache/…) restales and
    # re-runs in the same round-trip so its effect (e.g. the trace table) appears at once.
    HTTP.register!(router, "POST", "/api/{id}/cell-flag", req -> _withnb(h, req, nb -> begin
        b = _body(req); cs = get(b, "cells", nothing)
        flag = Symbol(String(get(b, "flag", "")))
        changed = set_cell_flag!(nb, flag, get(b, "value", true) === true;
                                 ids = cs isa AbstractVector ? cs : nothing)
        (changed && flag_reruns(flag)) && _eval!(nb)
        _json(state_json(nb))
    end))
    # Set a cell's full tag set from the tag editor (known behaviour tags + free-form). Re-runs stale
    # cells so a `trace` toggle takes effect in one round-trip.
    HTTP.register!(router, "POST", "/api/{id}/tags/{cid}", req -> _withnb(h, req, nb -> begin
        tags = get(_body(req), "tags", String[])
        before = _mesh_group_sig(_nb_defined_regions(nb))
        set_cell_tags!(nb, HTTP.getparam(req, "cid"), tags isa AbstractVector ? tags : String[])
        _eval!(nb)
        _mesh_group_sig(_nb_defined_regions(nb)) == before || _mesh_consent_check!(nb)  # tag added a region (§5.1)
        _json(state_json(nb))
    end))
    # Set which named regions this notebook uses — a comma-separated list of names from the global
    # registry. Tears down the old region kernels, persists the `regions` footer, echoes the new state.
    # Empty clears all. Cells are then tagged into a region via /api/{id}/tags (`region=<name>`).
    HTTP.register!(router, "POST", "/api/{id}/regions", req -> _withnb(h, req, nb -> begin
        set_notebook_regions!(nb, strip(String(get(_body(req), "regions", ""))))
        _json(state_json(nb))
    end))
    # What a named cluster is DOING — its sweeps, what the scheduler says is live, how much output
    # is sitting in its store and how much has been read back. The hub owns the definition; the
    # WORKER owns the store view and the transfer ledger (cells read there), so this hands the spec
    # across and returns what comes back. Read-only, and off `nb.lock` like every kernel round trip.
    HTTP.register!(router, "GET", "/api/{id}/cluster-status", req -> _withnb(h, req, nb -> begin
        name = get(HTTP.queryparams(HTTP.URI(req.target)), "name", "")
        spec = ReportEngine.cluster_get_resolved(name)
        spec === nothing &&
            return _json(Dict("error" => "no compute target named `$name` on this machine"))
        # A worker that is starting or being reprovisioned is not a failure, and saying so in the
        # transport's own words — naming a gate tool and a kernel label — tells the reader nothing
        # they can act on. This panel is read-only, so "not yet" is an honest answer.
        ReportEngine.kernel_connected(nb.kernel) ||
            return _json(Dict("error" =>
                "The cluster view is read from this notebook's worker, which is not connected " *
                "right now. It fills in once the worker is up.", "waiting" => true))
        r = try
            ReportEngine._tool(nb.kernel, "__slate_cluster_status",
                               Dict{String,Any}("name" => name, "spec" => spec,
                                                "notebook" => notebook_docid(nb).docId))
        catch e
            return _json(Dict("error" => first(sprint(showerror, e), 200)))
        end
        return _json(r isa AbstractDict ? r : Dict("error" => "unexpected reply"))
    end))
    # Release one sweep's results. The only WRITE this panel has, and it is destructive: the units,
    # their blobs and the run's own descriptors go. Deliberately not in the app-mode allowlist — a
    # reader of a published notebook has no business emptying its store, and the allowlist refuses
    # anything it does not name, so leaving it out is the whole control.
    HTTP.register!(router, "POST", "/api/{id}/cluster-forget", req -> _withnb(h, req, nb -> begin
        b = _body(req)
        name = String(get(b, "name", "")); sweep = String(get(b, "sweep", ""))
        spec = ReportEngine.cluster_get_resolved(name)
        spec === nothing &&
            return _json(Dict("error" => "no compute target named `$name` on this machine"))
        ReportEngine.kernel_connected(nb.kernel) ||
            return _json(Dict("error" => "this notebook's worker is not connected right now"))
        r = try
            ReportEngine._tool(nb.kernel, "__slate_cluster_forget",
                               Dict{String,Any}("name" => name, "sweep" => sweep, "spec" => spec))
        catch e
            return _json(Dict("error" => first(sprint(showerror, e), 200)))
        end
        return _json(r isa AbstractDict ? r : Dict("error" => "unexpected reply"))
    end))
    # ── Consent-gated region introduction (PEER_TUNNEL_PLAN §5.1) ──────────────────────────────────
    # GET the pending mesh consent (a fresh tab checks this on load; live tabs also get an SSE
    # `mesh-consent:` push). POST introduce ARMS the whole-group mesh (installs SSH keys/grants — the one
    # place that touches ~/.ssh, only on the user's explicit grant). POST dismiss records "not now" so the
    # popup won't re-nag until the region set changes again.
    HTTP.register!(router, "GET", "/api/{id}/mesh-consent", req -> _withnb(h, req, nb -> begin
        # ?force=1 (the DAG "⇄ connect" action) recomputes the consent status FRESH — bypassing both the
        # pending stash AND the "not now" dismissal — so the user can summon the popup back on demand after
        # declining (the popup's own "connect later from the peer routing plan" promise). A plain GET (a
        # fresh tab checking on load) returns only a genuinely-pending payload, so it never re-nags on its own.
        if get(HTTP.queryparams(HTTP.URI(req.target)), "force", "0") == "1"
            st = try
                ReportEngine.mesh_consent_status(_nb_defined_regions(nb))
            catch e
                Dict("connected" => true, "pairs" => Any[], "error" => first(sprint(showerror, e), 200))
            end
            return _json(merge(Dict("pending" => !get(st, "connected", true)), st))
        end
        p = _mesh_pending(nb.id)
        _json(p === nothing ? Dict("pending" => false) : merge(Dict("pending" => true), p))
    end))
    # Shut a worker down without restarting it, and release a scheduler region's node — the two verbs
    # `/api/{id}/restart` has no answer for. Kept notebook-scoped and addressed by SIDE, like restart,
    # so the page never has to know a worker's host and port to act on it.
    #
    # What "shut down" means depends on what the worker is, and that is the server's business rather
    # than the page's: an interactive region has no allocation, so stopping its process is the whole
    # of it, while a scheduler region's node was queued for and is handed back separately.
    HTTP.register!(router, "POST", "/api/{id}/worker-action", req -> _withnb(h, req, nb -> begin
        b = _body(req)
        side = strip(String(get(b, "side", "")))
        act  = strip(String(get(b, "action", "")))
        act in ("shutdown", "release", "start") || return _json(Dict("ok" => false, "error" => "bad_action"))
        if act == "start"
            ReportEngine.region_get(side) === nothing && return _json(Dict("ok" => false, "error" => "no_region"))
            Threads.@spawn _start_region_worker!(nb, String(side))
            return _json(Dict("ok" => true, "did" => "starting"))
        end
        if act == "release"
            r = isempty(side) ? nothing : ReportEngine.region_get(side)
            (r === nothing || r.scheduler === :none) &&
                return _json(Dict("ok" => false, "error" => "no_allocation"))
            ok = _release_region!(h, r).ok     # reaps the workers on it, then gives the node back
            return _json(Dict("ok" => ok, "did" => "released"))
        end
        k = isempty(side) ? nb.kernel :
            lock(_REGION_LOCK) do; get(_REGION_KERNELS, (nb.id, String(side)), nothing); end
        k isa ReportEngine.GateKernel ||
            return _json(Dict("ok" => false, "error" => "no_worker"))
        ok = if k.target isa ReportEngine.RemoteTarget
            host = String(k.target.ssh_host); port = Int(k.port)
            try; _drop_kernels_for_worker!(h, host, port); catch; end   # wake anything bound to it first
            isempty(side) || _forget_region_kernel!(nb, side)
            ReportEngine.reap_remote_worker(host, port)
        else
            ReportEngine.shutdown!(k)
            true
        end
        try; facts_changed!(); catch; end
        _json(Dict("ok" => ok, "did" => "shut down"))
    end))
    # A release this notebook has not been shown yet. Asked on load, because the release happened
    # while nothing was listening.
    HTTP.register!(router, "GET", "/api/{id}/alloc-notice", req -> _withnb(h, req, nb -> begin
        p = pending_released_notice(nb.id)
        _json(p === nothing ? Dict("pending" => false) : merge(Dict("pending" => true), p))
    end))
    HTTP.register!(router, "POST", "/api/{id}/alloc-notice/ack", req -> _withnb(h, req, nb -> begin
        clear_released_notice!(nb.id)
        _json(Dict("ok" => true))
    end))
    HTTP.register!(router, "POST", "/api/{id}/mesh-introduce", req -> _withnb(h, req, nb -> begin
        names = _nb_defined_regions(nb)
        prog(d) = _broadcast(nb, "mesh-build:" * JSON.json(d))    # per-pair "i/n" progress → the consent popup
        r = try
            installed = ReportEngine.introduce_group!(names;     # idempotent; whole group (§5.1)
                on_progress = (i, n, src, pul) -> prog(Dict("phase" => "run", "i" => i, "n" => n, "src" => src, "puller" => pul)))
            prog(Dict("phase" => "complete", "n" => length(installed)))
            _mesh_resolve!(nb.id); _mesh_broadcast_clear!(nb)
            Dict("ok" => true, "installed" => length(installed), "plan" => ReportEngine.peer_plan_data(names))
        catch e
            prog(Dict("phase" => "error"))
            Dict("ok" => false, "error" => first(sprint(showerror, e), 300))
        end
        _json(r)
    end))
    HTTP.register!(router, "POST", "/api/{id}/mesh-dismiss", req -> _withnb(h, req, nb -> begin
        _mesh_dismiss!(nb)
        _mesh_broadcast_clear!(nb)
        _json(Dict("ok" => true))
    end))
    # REVOKE the mesh (the inverse of introduce): drop the region('s) slate ed25519 key, its scoped
    # authorized_keys grants on every peer, and its host-key pins — the UUID-tagged artifacts, nothing a
    # human added — then forget the cached route verdicts so transfers re-probe (→ relay). `?region=<name>`
    # revokes just that one; no param revokes the whole notebook group. Reversible: introduce re-installs.
    HTTP.register!(router, "POST", "/api/{id}/mesh-teardown", req -> _withnb(h, req, nb -> begin
        one = get(HTTP.queryparams(HTTP.URI(req.target)), "region", "")
        names = isempty(one) ? _nb_defined_regions(nb) : String[one]
        r = try
            for n in names; ReportEngine.teardown_region_mesh!(n); end
            _mesh_broadcast_clear!(nb)
            Dict("ok" => true, "torn_down" => names, "plan" => ReportEngine.peer_plan_data(_nb_defined_regions(nb)))
        catch e
            Dict("ok" => false, "error" => first(sprint(showerror, e), 300))
        end
        _json(r)
    end))
    # Peer-mesh plan for the DAG region-map view: the cached route verdict per cross-region pair, the
    # on-host mesh artifacts, and the exact `ssh -N -L` each cross-host pull would run (PEER_TUNNEL_PLAN
    # §6.2). `?refresh=1` first clears the cached verdicts so the next transfer re-probes (the DAG
    # "recalculate" action — a fresh verdict lands on the next transfer, since probing needs live workers).
    HTTP.register!(router, "GET", "/api/{id}/peer-plan", req -> _withnb(h, req, nb -> begin
        # The region set the DAG actually shows = declared footer ∪ cell-tagged (a cell can be tagged into a
        # region the footer never listed). Mirror `_regions_json` so the plan matches the zones on screen.
        names = _nb_display_regions(nb)
        # The people whose workers run its cells: zones of their own, whose values go through the room.
        people = unique!(["@" * string(get(p, "name", "")) for p in values(runs_on(nb))])
        ref = get(HTTP.queryparams(HTTP.URI(req.target)), "refresh", "0") == "1"
        isempty(names) && isempty(people) && return _json(Dict("regions" => String[], "routes" => [], "hosts" => [], "refreshed" => ref))
        data = isempty(names) ? Dict{String,Any}("regions" => String[], "routes" => Any[], "hosts" => Any[]) :
               try; ReportEngine.peer_plan_data(names; refresh = ref)
               catch e; Dict("regions" => names, "routes" => [], "hosts" => [],
                             "error" => first(sprint(showerror, e), 200)); end
        # LIVE transfers touching this notebook's zones (active first, then recent) — drives the DAG's
        # animated region edges. Off the gate; this reads the hub's orchestration view.
        rset = Set(vcat(names, people)); now = time()
        data["transfers"] = [begin
            el = (v.finished > 0 ? v.finished : now) - v.started
            Dict("src" => v.src, "dst" => v.dst, "name" => v.name, "via" => v.via,
                 "done" => v.done, "total" => v.total, "active" => (v.finished == 0.0), "err" => v.err,
                 "mbps" => (el > 0 && v.done > 0) ? round(v.done / el / 1e6; digits = 1) : 0.0)
        end for v in ReportEngine.xfer_views() if (v.src in rset || v.dst in rset)]
        # A person's zone is reached through the room, this hub carrying the value: its route is that,
        # measured by the last value that went.
        isempty(people) || append!(data["routes"], _room_routes(rset))
        _json(data)
    end))
    # On-demand transfer PROBE (the DAG "recalculate" action): for every ordered cross-region pair, run a
    # throwaway measured transfer (random bytes, never memo-cached) so the route verdict + throughput are
    # measured NOW instead of waiting for a cell to drive one. Reuses the region kernels + the peer transport;
    # results also land in the peer-rate memory and the live `transfers` view. Returns per-pair kind/bytes/mbps.
    HTTP.register!(router, "POST", "/api/{id}/probe", req -> _withnb(h, req, nb -> begin
        names = _nb_display_regions(nb)
        # Every ordered cross-region pair, counted up front so we can PUSH "i/n" progress over the notebook's
        # SSE channel (same `_broadcast` bus as `mesh-consent:`) as each probe runs — a probe is a real test
        # transfer that takes seconds, so a single blocking POST would otherwise show no step-by-step feedback.
        pairs = [(a, b) for a in names for b in names if a != b]
        n = length(pairs)
        prog(d) = _broadcast(nb, "probe-progress:" * JSON.json(d))
        results = Any[]
        for (i, (a, b)) in enumerate(pairs)
            prog(Dict("phase" => "run", "i" => i, "n" => n, "src" => a, "dst" => b))
            ka = try; _region_kernel!(nb, a); catch; nothing; end
            kb = try; _region_kernel!(nb, b); catch; nothing; end
            (ka === nothing || kb === nothing) && continue
            r = try; ReportEngine.probe_transfer!(ka, kb)
                catch e; (; kind = :error, bytes = 0, seconds = 0.0, mbps = 0.0, err = first(sprint(showerror, e), 160)); end
            String(r.kind) == "local" && continue          # same host with no wire — nothing to measure
            res = Dict("src" => a, "dst" => b, "kind" => String(r.kind), "bytes" => r.bytes,
                       "mbps" => round(r.mbps; digits = 1), "err" => hasproperty(r, :err) ? String(r.err) : "")
            push!(results, res)
            prog(merge(Dict("phase" => "done", "i" => i, "n" => n), res))
        end
        prog(Dict("phase" => "complete", "n" => n))
        _json(Dict("probed" => results))
    end))
    # Retained transfer TRACES for the summary dashboard: each recent region→region transfer with its
    # per-poll (t, cumulative-bytes) series → the frontend derives instantaneous throughput, timelines, the
    # peer-to-peer grid, and the distribution. Filtered to the notebook's regions; `now` anchors relative time.
    HTTP.register!(router, "GET", "/api/{id}/transfer-stats", req -> _withnb(h, req, nb -> begin
        names = _nb_display_regions(nb); rset = Set(names)
        traces = [Dict("src" => t.src, "dst" => t.dst, "name" => t.name, "via" => t.via,
                       "started" => t.started, "finished" => t.finished, "total" => t.total, "err" => t.err,
                       "ts" => t.ts, "bs" => t.bs)
                  for t in ReportEngine.xfer_traces() if (t.src in rset || t.dst in rset)]
        _json(Dict("traces" => traces, "now" => time()))
    end))
    # Doc bundles (server_docbundle.jl). GET → where one would go by default and the name a docs page
    # refers to it by; POST {dir?, light?, dark?} → write it and return the manifest plus `dir`/`name`.
    # A relative `dir` resolves against the notebook's project, like the app export. The POST blocks
    # while `@replay` sweeps are evaluated, which is why a docs build drives it with a long timeout.
    HTTP.register!(router, "GET", "/api/{id}/docbundle", req -> _withnb(h, req, nb ->
        _json(Dict("dir" => doc_bundle_default_dir(nb), "name" => doc_bundle_name(nb)))))
    HTTP.register!(router, "POST", "/api/{id}/docbundle", req -> _withnb(h, req, nb -> begin
        b = _body(req)
        dir = expanduser(strip(String(get(b, "dir", ""))))
        dest = if isempty(dir)
            doc_bundle_default_dir(nb)
        elseif isabspath(dir)
            dir
        else
            root = _proj_root(nb)
            joinpath(isempty(root) ? dirname(abspath(nb.path)) : root, dir)
        end
        man = try
            export_doc_bundle(nb, normpath(dest); light = String(get(b, "light", "daylight")),
                              dark = String(get(b, "dark", "midnight")),
                              render_info = Dict{String,Any}("via" => "hub"))
        catch e
            return _json(Dict("ok" => false, "error" => sprint(showerror, e)))
        end
        _json(merge(man, Dict{String,Any}("ok" => true, "dir" => normpath(dest), "name" => basename(normpath(dest)))))
    end))
    # Static export: a self-contained HTML document of the notebook. `?dl=1` downloads; `?source=0`
    # hides code; `?theme=light|dark`; `?code=normal|small|smaller|tiny|hidden` sizes/hides listings;
    # `?toc=1` adds a table of contents panel.
    # No scripts/server needed; KaTeX (CDN) typesets math, figures are embedded.
    HTTP.register!(router, "GET", "/api/{id}/export.html", req -> _withnb(h, req, nb -> begin
        qp = HTTP.queryparams(HTTP.URI(req.target))
        _run = get(qp, "bundle", "0") == "1"   # embed the reproducible bundle + a "Run live" launcher
        budget = _mb_budget(qp, "memo", typemax(Int))       # precomputed-results budget (MB) for the embedded bundle
        pbudget = _mb_budget(qp, "preview", _PREVIEW_MAX_TOTAL)  # interim-render budget (MB) for the embedded bundle's preview
        pw = _width_px(qp)                          # content column width: px, "full" (=100%), or unset ⇒ default
        html = export_html(nb; include_source = get(qp, "source", "1") != "0",
                           theme = get(qp, "theme", "dark"), charttheme = get(qp, "charttheme", ""),
                           renderer = get(qp, "renderer", ""),
                           override = get(qp, "override", "0") == "1", code = get(qp, "code", "normal"),
                           outputs = get(qp, "outputs", "all"), runnable = _run, embed_bundle = _run,
                           history = get(qp, "history", "0") == "1",   # source-only by default (public page)
                           # `offline=1` inlines KaTeX/ECharts/dagre + the Preact stack instead of linking a
                           # CDN — for a viewer that blocks fetched scripts, has no network, or an archival
                           # copy that must outlive the CDN.
                           offline = get(qp, "offline", "0") == "1",
                           # `compress=0` ships inlined data assets uncompressed. Inflating needs the
                           # platform's DecompressionStream (Chrome 80+, Safari 16.4+, Firefox 113+), so
                           # a page bound for an OLD locked-down browser — an exam machine — trades the
                           # size back for reach. Narrowing f64→f32 carries no such cost and stays on.
                           compress_data = get(qp, "compress", "1") != "0",
                           narrow_data = get(qp, "narrow", "1") != "0",
                           # `replay=n` ships every n-th position of each control's domain — the
                           # resolution/size trade, which divides the sweep's WORK as well as its bytes.
                           replay_stride = something(tryparse(Int, get(qp, "replay", "1")), 1),
                           # `replays=<id>:<n>,<id>:<n>` — per-mark resolution. A notebook mixes a
                           # 4-option Select with a 500-position slider, and the useful decision is
                           # almost always about ONE of them, so this overrides the blanket `replay=`.
                           replay_strides = _parse_replay_strides(get(qp, "replays", "")),
                           memo_budget = budget, preview_budget = pbudget, width = pw,
                           toc = get(qp, "toc", "0") == "1")   # reader-side table of contents panel
        headers = Pair{String,String}["Content-Type" => "text/html; charset=utf-8"]
        if get(qp, "dl", "0") == "1"
            fn = _download_name(nb, ".html")
            push!(headers, "Content-Disposition" => "attachment; filename=\"$fn\"")
        end
        HTTP.Response(200, headers, html)
    end))
    # `<id>:<n>,<id>:<n>` → id => n. A mark id contains a colon (`<cell>:<control>`), so the SPLIT IS ON
    # THE LAST one — splitting on the first would cut the id in half and silently apply the stride to
    # nothing. Malformed pairs are skipped rather than failing the export; the worst case is a mark
    # exported at full resolution, which is correct, just larger.
    function _parse_replay_strides(s::AbstractString)
        out = Dict{String,Int}()
        for part in split(String(s), ','; keepempty = false)
            i = findlast(':', part)
            i === nothing && continue
            id = String(strip(part[1:prevind(part, i)]))
            n = tryparse(Int, strip(part[nextind(part, i):end]))
            (isempty(id) || n === nothing || n < 1) && continue
            out[id] = n
        end
        return isempty(out) ? nothing : out
    end

    # What this notebook's `@replay` marks WOULD cost, without computing any of them: id => {control,
    # cell, values}. The macro is a pass-through during a run, so the sweep happens only at export —
    # meaning an author would otherwise commit to it blind. This is what the export dialog reads to show
    # which controls need computing and how many values each holds, and to offer a resolution, before
    # anything is paid for. Cheap: it reads a registry, it does not evaluate.
    HTTP.register!(router, "GET", "/api/{id}/replay-plan", req -> _withnb(h, req, nb -> begin
        # Compose the graph-derived marks FIRST (a table whose control is a hop upstream), or the dialog
        # would price a smaller export than the one it is about to build.
        try; _register_chain_sweeps!(nb); catch; end
        plan = nb.kernel isa ReportEngine.GateKernel ?
               (try; ReportEngine.replay_plan(nb.kernel); catch; nothing; end) : nothing
        # Hide marks the export itself will drop (`_live_replay_ids`), or the dialog prices — and asks
        # the reader to choose a resolution for — a cell that is no longer in the document.
        if plan isa AbstractDict
            keep = try; _live_replay_ids(nb); catch; nothing; end
            keep === nothing || (plan = filter(p -> String(first(p)) in Set(keep), plan))
        end
        _json(Dict{String,Any}("replays" => plan === nothing ? Dict{String,Any}() : plan))
    end))
    # Secret GitHub gist of the HTML export (via the `gh` CLI). Same page options as export.html
    # (theme/charttheme/override/code/outputs/width/source); returns {ok,url,preview,error} as JSON.
    HTTP.register!(router, "POST", "/api/{id}/export.gist", req -> _withnb(h, req, nb -> begin
        qp = HTTP.queryparams(HTTP.URI(req.target))
        pw = _width_px(qp)
        r = export_gist(nb; include_source = get(qp, "source", "1") != "0",
                        theme = get(qp, "theme", "dark"), charttheme = get(qp, "charttheme", ""),
                        renderer = get(qp, "renderer", ""),
                        override = get(qp, "override", "0") == "1", code = get(qp, "code", "normal"),
                        outputs = get(qp, "outputs", "all"), width = pw, toc = get(qp, "toc", "0") == "1")
        _json(Dict{String,Any}("ok" => r.ok, "url" => r.url, "preview" => r.preview,
                               "raw" => r.raw, "curl" => r.curl, "error" => r.error))
    end))
    # GitHub-flavored Markdown for copy-paste (Discourse / Slack / GitHub / Obsidian). `?source=0`
    # omits code cells. Figures/charts embed as data-URI images; tables as GFM tables.
    HTTP.register!(router, "GET", "/api/{id}/export.md", req -> _withnb(h, req, nb -> begin
        qp = HTTP.queryparams(HTTP.URI(req.target))
        md = export_markdown(nb; include_source = get(qp, "source", "1") != "0",
                             outputs = get(qp, "outputs", "all"))
        headers = Pair{String,String}["Content-Type" => "text/markdown; charset=utf-8"]
        if get(qp, "dl", "0") == "1"
            fn = _download_name(nb, ".md")
            push!(headers, "Content-Disposition" => "attachment; filename=\"$fn\"")
        end
        HTTP.Response(200, headers, md)
    end))
    # Publication-quality PDF via Typst (server-side). `?source=0` hides code listings;
    # `?params=1` shows the @bind parameter strip (hidden by default — a PDF is a snapshot).
    # Serve a notebook's external bibliography file (the "view" link on the references card). Scoped
    # to .bib files resolved against the notebook's directory; no path traversal outside it.
    HTTP.register!(router, "GET", "/api/{id}/bibfile", req -> _withnb(h, req, nb -> begin
        name = get(HTTP.queryparams(HTTP.URI(req.target)), "name", "")
        (isempty(name) || !endswith(lowercase(name), ".bib")) && return HTTP.Response(400, "expected a .bib name")
        nbdir = dirname(abspath(nb.path))
        path = normpath(isabspath(name) ? String(name) : joinpath(nbdir, name))
        # Only serve a .bib the notebook actually DECLARES in a bibliography cell — resolved the
        # same way bibliography_index does. Prevents this route reading an arbitrary file off disk
        # while still honoring a legitimately-declared absolute bib path.
        declared = Set{String}()
        for c in nb.report.cells
            (:bibliography in c.flags) || continue
            occursin(r"@\w+\s*\{", c.source) && continue
            for ln in split(c.source, '\n')
                p = strip(ln); isempty(p) && continue
                push!(declared, normpath(isabspath(p) ? String(p) : joinpath(nbdir, p)))
            end
        end
        (path in declared && isfile(path)) || return HTTP.Response(404, "not found")
        HTTP.Response(200, ["Content-Type" => "text/plain; charset=utf-8"], read(path))
    end))
    # `[@` completion (`bib_key_matches`). The library can hold thousands of entries, so the page
    # asks for the few it shows rather than holding them all.
    HTTP.register!(router, "GET", "/api/{id}/bibkeys", req -> _withnb(h, req, nb -> begin
        qp = HTTP.queryparams(HTTP.URI(req.target))
        n = clamp(something(tryparse(Int, get(qp, "n", "50")), 50), 1, 500)
        es = bib_key_matches(bibliography_index(nb.report, dirname(abspath(nb.path)); nb), get(qp, "q", ""), n)
        _json([Dict("key" => e.key, "label" => strip(join(filter(!isempty, [e.author, e.title]), " · "))) for e in es])
    end))
    # A bibliography address's token (body {url, token}; an empty token removes it) and a fetch on
    # demand (body {url}). Only an address the notebook names is accepted.
    _bib_declared(nb, url) = any(c -> :bibliography in c.flags &&
        any(s -> s.kind == :url && s.remote.url == url, bib_sources(c, dirname(abspath(nb.path)))), nb.report.cells)
    HTTP.register!(router, "POST", "/api/{id}/bib/token", req -> _withnb(h, req, nb -> begin
        b = _body(req); url = String(get(b, "url", ""))
        _bib_declared(nb, url) || return HTTP.Response(404, "not a bibliography address of this notebook")
        bib_token_set!(url, String(get(b, "token", "")))
        _json(Dict("ok" => true))
    end))
    # Signing in to a site that offers it (see bib_remote.jl): the address of its approval page, for the
    # page to open; the site sends the browser back to the hub's callback below, at the address the
    # browser reaches the hub by.
    HTTP.register!(router, "POST", "/api/{id}/bib/signin", req -> _withnb(h, req, nb -> begin
        url = String(get(_body(req), "url", ""))
        _bib_declared(nb, url) || return HTTP.Response(404, "not a bibliography address of this notebook")
        callback = "http://" * HTTP.header(req, "Host", "127.0.0.1") * "/bib/signin/callback"
        to = try bib_signin_start(url, callback) catch e
            return HTTP.Response(400, ["Content-Type" => "application/json"], JSON.json(Dict("error" => sprint(showerror, e))))
        end
        _json(Dict("to" => to))
    end))
    # Writing the notebook together (collab.jl): a ticket to its room at a knowledge base (body {kb,
    # project}), and signing in there for it, with the scope contributing to a project needs.
    HTTP.register!(router, "POST", "/api/{id}/collab/ticket", req -> _withnb(h, req, nb -> begin
        b = _body(req)
        ms = get(b, "members", nothing)
        kb, project, members = String(get(b, "kb", "")), String(get(b, "project", "")), ms isa AbstractVector ? ms : nothing
        t = collab_ticket(nb, kb, project; members)
        t.ok && try collab_hub_join!(nb, t; renew = () -> collab_ticket(nb, kb, project)) catch e
            @warn "slate collab: the hub could not join the room" exception = e
        end
        t.ok && try collab_shared!(nb, t.origin, t.project) catch e
            @warn "slate collab: could not record the notebook's room" exception = e
        end
        # A joined copy checks out the repository its room's notebook is in (collab_source.jl).
        t.ok && collab_joined_copy(nb) && t.source isa AbstractDict && @async try
            collab_follow_source!(nb, t.source; hub = h)
        catch e
            @warn "slate collab: could not follow the room's repository" exception = (e, catch_backtrace())
        end
        _json(t)
    end))
    # A knowledge base that does not offer signing in is given an API token (body {kb, token}; empty
    # removes it), kept with the hub's secrets for that site as a bibliography's is.
    HTTP.register!(router, "POST", "/api/{id}/collab/token", req -> _withnb(h, req, nb -> begin
        b = _body(req)
        kb = _bib_origin(String(strip(get(b, "kb", ""))))
        isempty(kb) && return HTTP.Response(400, ["Content-Type" => "application/json"], JSON.json(Dict("error" => "No knowledge base address")))
        publish_secret_set!(bib_token_ref(kb), String(strip(get(b, "token", ""))))
        _json(Dict("ok" => true))
    end))
    # The others' changes to the notebook (body {ops}, see `collab_apply!`), applied without running
    # anything; and a markdown cell's text rendered without committing it (body {id, source}).
    HTTP.register!(router, "POST", "/api/{id}/collab/apply", req -> _withnb(h, req, nb -> begin
        ops = get(_body(req), "ops", Any[])
        n = ops isa AbstractVector ? collab_apply!(nb, ops) : 0
        j = state_json(nb); j["applied"] = n; _json(j)
    end))
    HTTP.register!(router, "POST", "/api/{id}/collab/render", req -> _withnb(h, req, nb -> begin
        b = _body(req)
        _json(Dict("html" => collab_render(nb, String(get(b, "id", "")), String(get(b, "source", "")))))
    end))
    # The hubs this one has met in the room and how each is reached; a probe of a channel's speed
    # (body {peer, bytes}); and leaving the room.
    HTTP.register!(router, "GET", "/api/{id}/collab/hubs", req -> _withnb(h, req, nb -> _json(collab_hubs(nb))))
    # The notebook's card at its knowledge base: its own choices (body {show, drop_in}, sent again too
    # when the page asks with no body), and its latest figure (an image body) (collab.jl).
    HTTP.register!(router, "POST", "/api/{id}/collab/card", req -> _withnb(h, req, nb -> begin
        b = _body(req)
        _collab_json(() -> haskey(b, "show") || haskey(b, "drop_in") ?
            collab_set_card!(nb; show = String(get(b, "show", get(nb.report.meta, "collab_show", ""))),
                                 drop_in = String(get(b, "drop_in", get(nb.report.meta, "collab_drop_in", "")))) :
            collab_push_card(nb; hub = h))
    end))
    # What a joined copy follows of its room's repository, and what it could not bring (collab_source.jl).
    HTTP.register!(router, "GET", "/api/{id}/collab/source", req -> _withnb(h, req, nb -> _json(collab_source_state(nb))))
    HTTP.register!(router, "GET", "/api/{id}/collab/card", req -> _withnb(h, req, nb ->
        _json(Dict("show" => get(nb.report.meta, "collab_show", ""), "drop_in" => get(nb.report.meta, "collab_drop_in", "")))))
    HTTP.register!(router, "POST", "/api/{id}/collab/shot", req -> _withnb(h, req, nb ->
        _collab_json(() -> collab_push_shot(nb, Vector{UInt8}(req.body), HTTP.header(req, "Content-Type", "")))))
    # Joining a notebook's room from a knowledge base's link: the page saying what it means, and the press
    # on it that opens this hub's copy (collab.jl).
    HTTP.register!(router, "GET", "/collab/join", req -> _html(collab_join_page(h, HTTP.queryparams(HTTP.URI(req.target)))))
    HTTP.register!(router, "POST", "/collab/join", req -> begin
        q = HTTP.queryparams(String(req.body))
        try
            HTTP.Response(303, ["Location" => collab_join!(h, q)])
        catch e
            _html("<p>" * _esc(sprint(showerror, e)) * "</p>")
        end
    end)
    HTTP.register!(router, "POST", "/api/{id}/collab/probe", req -> _withnb(h, req, nb -> begin
        b = _body(req)
        r = try
            collab_probe(nb, String(get(b, "peer", "")), clamp(Int(get(b, "bytes", 1_000_000)), 0, 1_000_000_000))
        catch e
            return HTTP.Response(400, ["Content-Type" => "application/json"], JSON.json(Dict("error" => sprint(showerror, e))))
        end
        _json(r)
    end))
    # Running a cell on another participant's worker, answering their asks to run on this one's, taking
    # back what someone was allowed, where this hub's person runs each cell, and who added each cell
    # (collab_peer.jl). Bodies {cell, peer, source}, {peer, cell, answer}, {key}, {cell, key, name}, {cells}.
    _collab_json(f) = try _json(f()) catch e
        HTTP.Response(400, ["Content-Type" => "application/json"], JSON.json(Dict("error" => sprint(showerror, e))))
    end
    HTTP.register!(router, "POST", "/api/{id}/collab/answer", req -> _withnb(h, req, nb -> begin
        b = _body(req)
        _collab_json(() -> collab_answer!(nb, String(get(b, "peer", "")), String(get(b, "cell", "")), String(get(b, "answer", ""));
                                          who = String(get(b, "who", ""))))
    end))
    HTTP.register!(router, "POST", "/api/{id}/collab/disallow", req -> _withnb(h, req, nb ->
        (b = _body(req); _collab_json(() -> collab_disallow!(nb, String(get(b, "key", "")); who = String(get(b, "who", "")))))))
    # This hub's person takes the room's code as it is now: the held cells run (collab.jl).
    HTTP.register!(router, "POST", "/api/{id}/collab/run-held", req -> _withnb(h, req, nb -> (collab_run_held!(nb); _json(state_json(nb)))))
    HTTP.register!(router, "GET", "/api/{id}/collab/runs-on", req -> _withnb(h, req, nb -> _json(runs_on(nb))))
    HTTP.register!(router, "GET", "/api/{id}/collab/provenance", req -> _withnb(h, req, nb -> _json(provenance(nb))))
    HTTP.register!(router, "POST", "/api/{id}/collab/provenance", req -> _withnb(h, req, nb -> begin
        c = get(_body(req), "cells", nothing)
        _collab_json(() -> provenance!(nb, c isa AbstractDict ? c : Dict{String,Any}()))
    end))
    HTTP.register!(router, "POST", "/api/{id}/collab/runs-on", req -> _withnb(h, req, nb -> begin
        b = _body(req)
        _collab_json(() -> runs_on!(nb, String(get(b, "cell", "")), String(get(b, "key", "")), String(get(b, "name", ""))))
    end))
    HTTP.register!(router, "POST", "/api/{id}/collab/leave", req -> _withnb(h, req, nb -> (collab_hub_leave!(nb); collab_left!(nb); _json(Dict("ok" => true)))))
    HTTP.register!(router, "GET", "/api/{id}/collab/record", req -> _withnb(h, req, nb -> _json(collab_record(nb))))
    HTTP.register!(router, "POST", "/api/{id}/collab/trust", req -> _withnb(h, req, nb ->
        _json(Dict("trust" => collab_trust!(nb, get(_body(req), "on", false) === true)))))
    # A hosted hub's knowledge base, saying whose access to its project ended (collab.jl).
    HTTP.register!(router, "POST", "/api/collab/access-ended", collab_access_ended)
    HTTP.register!(router, "POST", "/api/{id}/collab/signin", req -> _withnb(h, req, nb -> begin
        kb = _bib_origin(String(strip(get(_body(req), "kb", ""))))
        callback = "http://" * HTTP.header(req, "Host", "127.0.0.1") * "/bib/signin/callback"
        to = try bib_signin_start(kb, callback; scope = COLLAB_SCOPE) catch e
            return HTTP.Response(400, ["Content-Type" => "application/json"], JSON.json(Dict("error" => sprint(showerror, e))))
        end
        _json(Dict("to" => to))
    end))
    # This hub's knowledge bases (collab.jl): the list, adding and taking one off, and signing in.
    HTTP.register!(router, "GET", "/api/kbs", _ -> _json(Dict("kbs" => kbs_status())))
    HTTP.register!(router, "POST", "/api/kbs", req -> begin
        b = _body(req)
        _collab_json(() -> (haskey(b, "add") ? kb_add!(String(b["add"])) :
                            haskey(b, "remove") ? kb_remove!(String(b["remove"])) : error("add or remove a knowledge base");
                            Dict("kbs" => kbs_status())))
    end)
    # A hosted hub's project notebooks, and a new one from a title (collab.jl).
    HTTP.register!(router, "GET", "/api/hosted/notebooks", req ->
        _json(Dict("hosted" => collab_hosted(), "project" => HTTP.header(req, "X-Zemi-Project", ""), "notebooks" => hosted_notebooks(h),
                   "busy" => hosted_busy(h))))
    # A notebook tool run for an agent, from the hub's knowledge base (collab.jl).
    HTTP.register!(router, "POST", "/api/hosted/tool", req -> hosted_tool_response(h, req))
    HTTP.register!(router, "GET", "/api/hosted/tools", req -> hosted_tools_response(h, req))
    # The events of an agent the knowledge base runs for the Agent panel (collab.jl).
    HTTP.register!(router, "POST", "/api/hosted/agent-events", req -> hosted_agent_events_response(req))
    # A hosted notebook opened by its file's name, as the knowledge base's project page links to it.
    HTTP.register!(router, "GET", "/hosted/open", req -> begin
        collab_hosted() || return HTTP.Response(404)
        p = hosted_notebook_path(String(get(HTTP.queryparams(HTTP.URI(req.target)), "name", "")))
        p === nothing && return HTTP.Response(404, "no such notebook")
        HTTP.Response(303, ["Location" => "/n/" * open_notebook!(h, p)])
    end)
    HTTP.register!(router, "POST", "/api/hosted/new", req -> begin
        collab_hosted() || return HTTP.Response(404)
        p = try hosted_new_notebook!(String(get(_body(req), "title", ""))) catch e
            return HTTP.Response(400, ["Content-Type" => "application/json"], JSON.json(Dict("error" => sprint(showerror, e))))
        end
        id = open_notebook!(h, p)
        _json(Dict("id" => id, "url" => "/n/$id", "path" => p))
    end)
    HTTP.register!(router, "GET", "/api/kbs/working", req -> begin
        cards = get(HTTP.queryparams(HTTP.URI(req.target)), "cards", "") == "1"
        kbs = kbs_working(; cards)
        # A notebook already open here is opened, not joined again.
        if cards
            open = Dict(String(get(nb.report.meta, "docid", "")) => nb.id for nb in lock(() -> collect(values(h.notebooks)), h.lock))
            for k in kbs, c in get(k, "cards", Any[])
                c isa AbstractDict && (c["here"] = get(open, string(get(c, "document", "")), ""))
            end
        end
        _json(Dict("kbs" => kbs))
    end)
    HTTP.register!(router, "POST", "/api/kbs/knock", req -> begin
        b = _body(req)
        _json(kb_knock(String(get(b, "kb", "")), String(get(b, "project", "")), String(get(b, "document", ""))))
    end)
    HTTP.register!(router, "GET", "/api/kbs/knock", req -> begin
        q = HTTP.queryparams(HTTP.URI(req.target))
        _json(Dict("answer" => kb_knock_answer(get(q, "kb", ""), get(q, "id", ""))))
    end)
    HTTP.register!(router, "GET", "/api/{id}/collab/projects", req -> _withnb(h, req, nb -> _json(collab_projects_here(nb))))
    HTTP.register!(router, "GET", "/api/kbs/projects", _ -> _json(kbs_projects()))
    HTTP.register!(router, "GET", "/api/{id}/collab/members", req -> _withnb(h, req, nb -> _json(collab_members(nb))))
    HTTP.register!(router, "POST", "/api/{id}/collab/members", req -> _withnb(h, req, nb -> begin
        ms = get(_body(req), "members", Any[])
        _json(ms isa AbstractVector ? collab_members!(nb, ms) : Dict("error" => "members is a list of account ids"))
    end))
    HTTP.register!(router, "POST", "/api/kbs/signin", req -> begin
        kb = _bib_origin(String(strip(get(_body(req), "kb", ""))))
        callback = "http://" * HTTP.header(req, "Host", "127.0.0.1") * "/bib/signin/callback"
        to = try bib_signin_start(kb, callback; scope = COLLAB_SCOPE) catch e
            return HTTP.Response(400, ["Content-Type" => "application/json"], JSON.json(Dict("error" => sprint(showerror, e))))
        end
        _json(Dict("to" => to))
    end)
    HTTP.register!(router, "GET", "/bib/signin/callback", req -> begin
        q = HTTP.queryparams(HTTP.URI(req.target))
        title, text = if haskey(q, "error")
            "Not signed in", get(q, "error", "") == "access_denied" ? "You denied it." : "The site refused it: $(q["error"])."
        else
            try
                url = bib_signin_finish(get(q, "state", ""), get(q, "code", ""))
                "Signed in", "This hub is signed in to $(_bib_origin(url)) now. You can close this tab."
            catch e
                "Not signed in", sprint(showerror, e)
            end
        end
        # Slate's dark palette, as its pages are; light only where the system asks for it.
        _html("<!doctype html><meta charset=\"utf-8\"><meta name=\"color-scheme\" content=\"dark light\"><title>$(_esc(title))</title>" *
              "<style>body{font-family:system-ui,sans-serif;max-width:34rem;margin:4rem auto;padding:0 1rem;line-height:1.5;" *
              "background:#0d1120;color:#d4d8e8}h1{font-size:1.3rem;color:#fff}" *
              "@media (prefers-color-scheme: light){body{background:#fff;color:#1f2330}h1{color:#000}}</style>" *
              "<body><h1>$(_esc(title))</h1><p>$(_esc(text))</p></body>")
    end)
    HTTP.register!(router, "POST", "/api/{id}/bib/refresh", req -> _withnb(h, req, nb -> begin
        url = String(get(_body(req), "url", ""))
        _bib_declared(nb, url) || return HTTP.Response(404, "not a bibliography address of this notebook")
        bib_remote(url; nb, refresh = true)
        _agent_push!(nb)
        _json(Dict("ok" => true))
    end))
    HTTP.register!(router, "GET", "/api/{id}/export.pdf", req -> _withnb(h, req, nb -> begin
        qp = HTTP.queryparams(HTTP.URI(req.target))
        pdf = try
            # `layout=present`: the live deck printed in headless Chrome (server_deckshot.jl), not
            # Typst, in Slate palette `slatetheme` (the headless browser has no saved one).
            get(qp, "layout", "") == "present" ?
                deck_pdf(deck_print_url(_hub_url(h), nb.id; theme = get(qp, "slatetheme", ""), steps = get(qp, "steps", ""))) :
            export_pdf(nb; _pdf_export_opts(qp, nb)...)
        catch e
            return HTTP.Response(500, "PDF export failed: " * sprint(showerror, e))
        end
        fn = _download_name(nb, ".pdf")
        HTTP.Response(200, ["Content-Type" => "application/pdf",
                            "Content-Disposition" => "attachment; filename=\"$fn\""], pdf)
    end))
    # The editable Typst PROJECT (doc.typ + assets) as a .tar.gz, so the layout can be tweaked and
    # recompiled (`typst compile doc.typ`). Same options as export.pdf.
    HTTP.register!(router, "GET", "/api/{id}/export.typ", req -> _withnb(h, req, nb -> begin
        qp = HTTP.queryparams(HTTP.URI(req.target))
        data = try
            export_typst_bundle(nb; _pdf_export_opts(qp, nb)...)
        catch e
            return HTTP.Response(500, "Typst export failed: " * sprint(showerror, e))
        end
        fn = _download_name(nb, ".typ.tar.gz")
        HTTP.Response(200, ["Content-Type" => "application/gzip",
                            "Content-Disposition" => "attachment; filename=\"$fn\""], data)
    end))
    # Publishable website (index.html + og-image.png) as a .tar.gz — drop into a gh-pages branch or any
    # static host. Same HTML options as export.html (theme/code/outputs/source).
    HTTP.register!(router, "GET", "/api/{id}/export.site", req -> _withnb(h, req, nb -> begin
        qp = HTTP.queryparams(HTTP.URI(req.target))
        data = try
            export_site(nb; include_source = get(qp, "source", "1") != "0",
                        theme = get(qp, "theme", "dark"), code = get(qp, "code", "normal"),
                        outputs = get(qp, "outputs", "all"), bundle = get(qp, "bundle", "0") == "1",
                        history = get(qp, "history", "0") == "1")   # source-only by default (public page)
        catch e
            return HTTP.Response(500, "Site export failed: " * sprint(showerror, e))
        end
        fn = _download_name(nb, ".site.tar.gz")
        HTTP.Response(200, ["Content-Type" => "application/gzip",
                            "Content-Disposition" => "attachment; filename=\"$fn\""], data)
    end))
    # Export a notebook INTO a persistent local site (the local mirror of publish). Body:
    # {name, slug?, bundle?, theme?, outputs?, source?}. Returns the hub-relative URL to open.
    HTTP.register!(router, "POST", "/api/{id}/export-to-site", req -> _withnb(h, req, nb -> begin
        b = _body(req)
        name = strip(String(get(b, "name", "")))
        isempty(name) && return HTTP.Response(400, "missing site \"name\"")
        try
            r = export_to_site(nb, String(name); slug = String(get(b, "slug", "")),
                               bundle = get(b, "bundle", false) === true, theme = get(b, "theme", "dark"),
                               outputs = get(b, "outputs", "all"), include_source = get(b, "source", "1") != "0",
                               history = get(b, "history", false) === true)
            return _json(Dict("url" => r.url, "site" => r.site, "slug" => r.slug,
                              "home" => r.home, "docCount" => r.docCount))
        catch e
            return HTTP.Response(500, "Export to site failed: " * sprint(showerror, e))
        end
    end))
    # Existing local sites (names), for the export dialog's picker.
    HTTP.register!(router, "GET", "/api/sites", _ -> _json(Dict("sites" => list_local_sites())))
    # The docs in one local site (?name=…), for the export dialog's "remove a page" picker.
    HTTP.register!(router, "GET", "/api/site-docs", req -> begin
        name = get(HTTP.queryparams(HTTP.URI(req.target)), "name", "")
        _json(Dict("docs" => site_docs(String(name))))
    end)
    # Unexport (remove) a subpage from a local site. Body: {name, slug}. Deletes its dir + manifest
    # entry and regenerates the index.
    HTTP.register!(router, "POST", "/api/site-unexport", req -> begin
        b = _body(req)
        name = strip(String(get(b, "name", ""))); slug = strip(String(get(b, "slug", "")))
        (isempty(name) || isempty(slug)) && return HTTP.Response(400, "missing site \"name\" or \"slug\"")
        r = unexport_from_site(String(name), String(slug))
        _json(Dict("removed" => r.removed, "docCount" => r.docCount))
    end)
    # Preflight (read-only): what would publishing to this repo do? Body: {repo}. Drives the confirm UI.
    HTTP.register!(router, "POST", "/api/{id}/publish-check", req -> _withnb(h, req, nb -> begin
        repo = strip(get(_body(req), "repo", ""))
        _json(Dict(pairs(publish_preflight(String(repo)))))
    end))
    # Publish the site to GitHub Pages via the user's `gh` CLI. Body: {repo:"owner/name", private, theme}.
    # Creates the repo if missing, pushes the built site to gh-pages, enables Pages, returns the URL.
    HTTP.register!(router, "POST", "/api/{id}/publish", req -> _withnb(h, req, nb -> begin
        b = _body(req)
        repo = strip(get(b, "repo", ""))
        isempty(repo) && return HTTP.Response(400, "missing \"repo\" (owner/name)")
        try
            r = publish_site(nb, String(repo); slug = String(get(b, "slug", "")),
                             site_title = String(get(b, "siteTitle", "")),
                             site_description = String(get(b, "siteDescription", "")),
                             private = get(b, "private", false) === true,
                             create = get(b, "create", true) === true, theme = get(b, "theme", "dark"),
                             outputs = get(b, "outputs", "all"), include_source = get(b, "source", "1") != "0",
                             bundle = get(b, "bundle", false) === true, history = get(b, "history", false) === true)
            # Remember WHERE this notebook publishes so the dialog pre-fills next time (and a CI
            # action can read the target). Authored intent → travels in the Slate.config footer.
            with_report(nb) do report
                report.meta["publishrepo"] = String(repo)
                report.meta["publishslug"] = r.home ? "" : String(r.slug)
                _persist!(nb)
            end
            record_publish_site!(nb, String(repo), r)   # keep the publish ledger (history + doc↔target) in sync
            return _json(Dict("url" => r.url, "docUrl" => r.docUrl, "slug" => r.slug, "repo" => r.repo,
                              "created" => r.created, "docCount" => r.docCount, "home" => r.home,
                              "pagesEnabled" => r.pagesEnabled, "pagesError" => r.pagesError,
                              "deployStatus" => get(r, :deployStatus, "")))
        catch e
            return HTTP.Response(500, "Publish failed: " * sprint(showerror, e))
        end
    end))
    # Self-contained single-source .jl: cells + full Project/Manifest + local source (+ a
    # shallow git bundle when the project is a repo). Reinflate with `KaimonSlate.expand`.
    HTTP.register!(router, "GET", "/api/{id}/export.standalone.jl", req -> _withnb(h, req, nb -> begin
        qp = HTTP.queryparams(HTTP.URI(req.target))
        # `memo` = byte budget for embedded precomputed results (MB in the query, → bytes):
        # ""/absent = all memoizable results; "0" = none. Entries chosen by compute-saved-per-byte.
        budget = _mb_budget(qp, "memo", typemax(Int))
        # `preview` = byte budget for the embedded interim render (MB → bytes): ""/absent = the
        # default cap; "0" = omit the frozen preview entirely (smaller file, cells show un-run on open).
        pbudget = _mb_budget(qp, "preview", _PREVIEW_MAX_TOTAL)
        jl = try
            export_standalone(nb; history = get(qp, "history", "1") != "0",   # full git history by default (deliberate share)
                              memo_budget = budget, preview_budget = pbudget)
        catch e
            return HTTP.Response(500, "Standalone export failed: " * sprint(showerror, e))
        end
        fn = _download_name(nb, ".standalone.jl")
        HTTP.Response(200, ["Content-Type" => "text/x-julia; charset=utf-8",
                            "Content-Disposition" => "attachment; filename=\"$fn\""], jl)
    end))
    # The app export: a deployable FOLDER (launchers + bundle + README), written on this machine.
    # Unlike every other export it returns no artifact — there is nothing for the browser to download
    # — so it answers with the path it wrote and what landed there. A relative `dir` resolves against
    # the notebook's own project, which is what "dist/my-app" means to whoever typed it.
    HTTP.register!(router, "POST", "/api/{id}/export-app", req -> _withnb(h, req, nb -> begin
        body = try; JSON.parse(String(req.body)); catch; Dict{String,Any}(); end
        # No folder given → `dist/<notebook>`, the conventional place for build output with a
        # per-notebook subfolder so a second export doesn't land on top of the first. Defaulted HERE
        # as well as in the dialog so every caller agrees — the route is reachable without it.
        dir = strip(String(get(body, "dir", "")))
        isempty(dir) && (dir = joinpath("dist", _slugify(nb.id)))
        root = _proj_root(nb)
        dest = isabspath(dir) ? dir : joinpath(isempty(root) ? dirname(abspath(nb.path)) : root, dir)
        kw = Dict{Symbol,Any}()
        th = strip(String(get(body, "theme", "")));      isempty(th) || (kw[:theme] = th)
        pw = strip(String(get(body, "pagewidth", "")));  isempty(pw) || (kw[:pagewidth] = pw)
        extra = String[strip(s) for s in split(String(get(body, "include", "")), ','; keepempty = false)
                       if !isempty(strip(s))]
        out = try
            export_app(nb, dest; appdefaults = app_defaults(; kw...),
                       port = something(tryparse(Int, strip(String(get(body, "port", "")))), 0),
                       agent = false, include = extra,
                       workbook = get(body, "workbook", false) === true,
                       title = strip(String(get(body, "title", ""))))
        catch e
            return _json(Dict("ok" => false, "error" => sprint(showerror, e)))
        end
        # A project with no commits has no git-tracked files, so the bundle is a partial copy. That
        # looks fine here and fails on the target machine — say so where the person can still act.
        warning = _untracked_project(nb) ?
            "This project has no commits, so nothing is git-tracked and the bundle is a partial copy. Commit it, or list what it needs under “Also ship”." : ""
        _json(Dict("ok" => true, "dir" => out, "files" => sort(readdir(out)), "warning" => warning))
    end))
    # Precomputed-results catalog for the export dialog's size/quality slider: this notebook's
    # embeddable memo entries ranked by compute-saved-per-byte (densest first), with totals.
    # Snapshots current values into the store as a side effect (idempotent), so the numbers are exact.
    HTTP.register!(router, "GET", "/api/{id}/memo-catalog", req -> _withnb(h, req, nb -> begin
        cat = try
            memo_catalog(nb)
        catch e
            Dict{String,Any}("entries" => Any[], "total_bytes" => 0, "total_ms" => 0.0,
                             "error" => sprint(showerror, e))
        end
        _json(cat)
    end))
    # ── Files tab: browse + edit the notebook's own project source ─────────────
    # `assetbase` is the project root; the tree is `src/`, `notebooks/`, Project.toml, etc. A write
    # goes straight to disk — the worker's Revise watcher reloads it like any external edit (no rerun
    # here; the existing hot-reload notice + memo `_src_digest` invalidation do the rest).
    HTTP.register!(router, "GET", "/api/{id}/tree", req -> _withnb(h, req, nb -> begin
        root = _proj_root(nb)
        isempty(root) && return _json(Dict("root" => "", "detached" => true, "tree" => Any[]))
        hidden = get(HTTP.queryparams(HTTP.URI(req.target)), "hidden", "0") == "1"
        # The notebook's own file, so the client can mark it and refuse to delete/rename it out
        # from under the running session.
        self = try; relpath(abspath(nb.path), normpath(root)); catch; ""; end
        startswith(self, "..") && (self = "")               # notebook lives outside its project root
        _json(Dict("root" => root, "name" => basename(normpath(root)), "self" => self,
                   "detached" => false, "tree" => _proj_tree(root, root; hidden = hidden)))
    end))
    HTTP.register!(router, "GET", "/api/{id}/file", req -> _withnb(h, req, nb -> begin
        qp = HTTP.queryparams(HTTP.URI(req.target))
        rel = String(get(qp, "path", ""))
        ap = _safe_proj_path(_proj_root(nb), rel)
        isempty(ap) && return HTTP.Response(400, "bad or out-of-project path")
        isfile(ap) || return HTTP.Response(404, "no such file")
        sz = filesize(ap)
        # Media/binary don't ride in the JSON payload — the client previews or downloads them through
        # the raw `/n/{id}/asset/**` byte route. `?as=text` forces a binary open in the editor (used by
        # the "open as text anyway" affordance), guarded on size + a UTF-8 validity check.
        kind = get(qp, "as", "") == "text" ? "text" : _file_kind(basename(ap))
        kind == "text" || return _json(Dict("path" => rel, "kind" => kind, "bytes" => sz))
        sz > _TREE_TEXT_MAX && return HTTP.Response(413, "file too large to edit here ($(sz) bytes)")
        bytes = read(ap)
        isvalid(String, bytes) || return HTTP.Response(415, "not a text file (invalid UTF-8)")
        # `mtime` is the concurrency token: the client echoes it back on save and we refuse a write
        # that would clobber an edit made elsewhere (an external editor, a `git checkout`) meanwhile.
        _json(Dict("path" => rel, "kind" => "text", "content" => String(bytes), "bytes" => sz,
                   "mtime" => mtime(ap)))
    end))
    # A markdown file rendered the way a markdown cell is, for the Files tab's preview. Its relative image
    # and media paths resolve against the folder the file sits in, as they do wherever else it is read.
    HTTP.register!(router, "GET", "/api/{id}/file-md", req -> _withnb(h, req, nb -> begin
        code, body = _md_file_html(nb, String(get(HTTP.queryparams(HTTP.URI(req.target)), "path", "")))
        code == 200 || return HTTP.Response(code, body)
        HTTP.Response(200, ["Content-Type" => "text/html; charset=utf-8", "Cache-Control" => "no-store"], body)
    end))
    HTTP.register!(router, "POST", "/api/{id}/file", req -> _withnb(h, req, nb -> begin
        body = try; JSON.parse(String(req.body)); catch; Dict{String,Any}(); end
        rel = String(get(body, "path", "")); content = String(get(body, "content", ""))
        create = get(body, "create", false) === true
        ap = _safe_proj_path(_proj_root(nb), rel)
        isempty(ap) && return HTTP.Response(400, "bad or out-of-project path")
        if !isfile(ap)
            # A save only touches existing files; creating one is an explicit `create:true` request
            # (the "New file" affordance), which may need to `mkpath` an intermediate dir.
            create || return HTTP.Response(404, "no such file (pass create:true to make a new one)")
            ispath(ap) && return HTTP.Response(409, "path already exists")
            try; mkpath(dirname(ap)); catch e
                return HTTP.Response(500, "could not create parent dir: " * first(sprint(showerror, e), 200)); end
        else
            # Lost-update guard: the client sends the mtime it opened the file at. If disk moved on
            # since (external editor, git operation, another browser tab), refuse and hand back the
            # current bytes so the client can offer reload-vs-overwrite. `force:true` skips the check.
            if get(body, "force", false) !== true && _mtime_conflict(ap, get(body, "mtime", nothing))
                raw = try; read(ap); catch; UInt8[]; end
                return HTTP.Response(409, ["Content-Type" => "application/json"],
                    JSON.json(Dict("conflict" => true, "path" => rel, "mtime" => mtime(ap),
                                   "content" => (isvalid(String, raw) ? String(raw) : ""))))
            end
        end
        try
            write(ap, content)
        catch e
            return HTTP.Response(500, "write failed: " * first(sprint(showerror, e), 200))
        end
        # The write lands on disk; the worker's Revise hot-reload watcher picks it up (restaling the
        # affected cells) AND kicks a background `Pkg.precompile()` in the warm worker to refresh the
        # now-stale on-disk cache — see `_kick_bg_precompile!` in worker.jl (logs to the worker log).
        _json(Dict("ok" => true, "path" => rel, "bytes" => sizeof(content), "mtime" => mtime(ap)))
    end))
    # Structural file operations on the notebook's project — rename/move, duplicate, delete, mkdir.
    # Body: {op, path, to?, recursive?}. The work (and every guard) is in `_file_op`.
    HTTP.register!(router, "POST", "/api/{id}/file-op", req -> _withnb(h, req, nb -> begin
        b = _body(req)
        selfpath = try; String(abspath(nb.path)); catch; ""; end
        status, payload = _file_op(_proj_root(nb), selfpath, String(get(b, "op", ""));
                                   path = String(get(b, "path", "")), to = String(get(b, "to", "")),
                                   recursive = get(b, "recursive", false) === true)
        status == 200 ? _json(payload) : HTTP.Response(status, String(payload))
    end))
    # Attach a dropped/pasted media file into the notebook's project so a cell can reference it by
    # URL. Bytes land in `<project>/assets/` (content-deduped: an identical file is reused, a name
    # clash with different bytes is uniquified), and we return the root-relative path + the served
    # `/n/{id}/asset/**` URL. The front end inserts a Markdown/HTML reference to that URL. A detached
    # (in-process) notebook has no project root — the client inlines a data URL instead. Body:
    # {name, contentB64, subdir?} (subdir defaults to "assets").
    HTTP.register!(router, "POST", "/api/{id}/attach", req -> _withnb(h, req, nb -> begin
        root = _proj_root(nb)
        isempty(root) && return HTTP.Response(409, "notebook has no project root to attach into")
        body = try; JSON.parse(String(req.body)); catch; Dict{String,Any}(); end
        raw = basename(String(get(body, "name", "")))
        name = replace(raw, r"[^\w.\-]" => "_"); isempty(name) && (name = "file")
        startswith(name, ".") && (name = "_" * name)            # never an accidental dotfile
        # A subdir may be any project-relative directory (a drop onto a folder in the Files tree sends
        # that folder's path). Containment is enforced by `_safe_proj_path` below — no `..`, no
        # absolute path — so the name itself needn't be mangled; only an empty one is defaulted.
        subdir = String(get(body, "subdir", "assets"))
        isempty(strip(subdir, ['/', ' '])) && (subdir = "assets")
        bytes = try
            Vector{UInt8}(Base64.base64decode(String(get(body, "contentB64", ""))))
        catch
            return HTTP.Response(400, "bad base64 payload")
        end
        isempty(bytes) && return HTTP.Response(400, "empty file")
        length(bytes) > 64_000_000 && return HTTP.Response(413, "file too large to attach ($(length(bytes)) bytes)")
        reldir = _safe_proj_path(root, subdir)
        isempty(reldir) && return HTTP.Response(400, "bad subdir")
        try; mkpath(reldir); catch e
            return HTTP.Response(500, "could not create assets dir: " * first(sprint(showerror, e), 200)); end
        stem, ext = splitext(name)
        # Content dedup: reuse an existing identical file; otherwise uniquify the stem past any clash.
        cand = joinpath(reldir, name); i = 1
        while isfile(cand)
            (filesize(cand) == length(bytes) && read(cand) == bytes) && break   # identical → reuse
            i += 1; cand = joinpath(reldir, "$(stem)-$(i)$(ext)")
        end
        if !isfile(cand)
            try; write(cand, bytes); catch e
                return HTTP.Response(500, "write failed: " * first(sprint(showerror, e), 200)); end
        end
        rel = relpath(cand, root)
        url = "/n/$(nb.id)/asset/" * join(HTTP.URIs.escapeuri.(split(rel, ('/', '\\'))), "/")
        _json(Dict("ok" => true, "path" => rel, "url" => url, "name" => basename(cand), "bytes" => length(bytes)))
    end))
    # ── Notebook packages ─────────────────────────────────────────────────────
    # Show the environment with provenance: `notebook` deps (the notebook's own forked env,
    # where adds land — removable) and `parent` deps (inherited from the enclosing project,
    # which the forked env extends — read-only). `detached` is true when there's no parent
    # (the notebook env IS everything). `manageable` is false for an in-process kernel.
    # Package-name completion for the Add box (matches reachable registries).
    HTTP.register!(router, "GET", "/api/{id}/pkg-complete", req -> _withnb(h, req, _ -> begin
        q = get(HTTP.queryparams(HTTP.URI(req.target)), "q", "")
        _json(Dict("names" => _pkg_complete(String(q))))
    end))
    # ── A region's sysimage, as a notebook's Prepare chooses it ─────────────────────────────────────
    # What the region lists, what this notebook could add (its registered packages and its project's,
    # each at the version it resolves), Slate's packages every image holds, and what the image built
    # now holds. Query {region}.
    HTTP.register!(router, "GET", "/api/{id}/sysimage-packages", req -> _withnb(h, req, nb -> begin
        name = strip(String(get(HTTP.queryparams(HTTP.URI(req.target)), "region", "")))
        r = ReportEngine.region_get(name)
        r === nothing && return _json(Dict("ok" => false, "error" => "no region '$name'"))
        _json(Dict("ok" => true, "region" => r.name, "on" => r.sysimage, "listed" => r.sysimage_pkgs,
                   "candidates" => ReportEngine.sysimage_candidates(_nb_origin_env(nb); project = _nb_project(nb)),
                   "always" => collect(ReportEngine._SYSIMAGE_INFRA),
                   "image" => ReportEngine.sysimage_status(r, let k = get(_REGION_KERNELS, (nb.id, r.name), nothing)
                       (k isa GateKernel && k.target isa ReportEngine.RemoteTarget) ? k.target.project : ""
                   end)))
    end))
    # Keep a region's sysimage list. Body {region, packages: [{name, uuid, version, path}]}.
    HTTP.register!(router, "POST", "/api/{id}/sysimage-packages", req -> _withnb(h, req, _ -> begin
        b = _body(req)
        name = strip(String(get(b, "region", "")))
        ReportEngine.region_get(name) === nothing && return _json(Dict("ok" => false, "error" => "no region '$name'"))
        pk = get(b, "packages", Any[])
        pk isa AbstractVector || return _json(Dict("ok" => false, "error" => "packages must be a list"))
        r = ReportEngine.region_set!(name; sysimage_pkgs = ReportEngine._sysimage_pkgs_of(pk))
        _json(Dict("ok" => true, "listed" => r.sysimage_pkgs))
    end))
    # A package at a path on a region's machine, read from its Project.toml there: its name, uuid and
    # version, or why it is not one. Query {region, path}.
    HTTP.register!(router, "GET", "/api/{id}/sysimage-path", req -> _withnb(h, req, _ -> begin
        q = HTTP.queryparams(HTTP.URI(req.target))
        r = ReportEngine.region_get(strip(String(get(q, "region", ""))))
        r === nothing && return _json(Dict("ok" => false, "error" => "no such region"))
        path = strip(String(get(q, "path", "")))
        isempty(path) && return _json(Dict("ok" => false, "error" => "no path"))
        _json(ReportEngine.sysimage_path_package(r, path))
    end))
    # The releases of a registered package, newest first, for choosing one. Query {name}.
    HTTP.register!(router, "GET", "/api/{id}/pkg-versions", req -> _withnb(h, req, _ -> begin
        name = strip(String(get(HTTP.queryparams(HTTP.URI(req.target)), "name", "")))
        _json(_pkg_versions(String(name)))
    end))
    # What version of a package the user's GLOBAL default env has — the version a notebook that resolves
    # the package from the global env is actually using. Lets the missing-package prompt SHOW it and
    # install THAT version (not blindly latest, which could break the notebook).
    HTTP.register!(router, "GET", "/api/{id}/pkg-info", req -> _withnb(h, req, _ -> begin
        name = strip(String(get(HTTP.queryparams(HTTP.URI(req.target)), "name", "")))
        _json(Dict("name" => name, "globalVersion" => isempty(name) ? "" : _global_pkg_version(name)))
    end))
    HTTP.register!(router, "GET", "/api/{id}/packages", req -> _withnb(h, req, nb -> begin
        e = _notebook_adds(nb)
        _json(Dict("notebook" => e.adds,
                   "parent" => e.parent,
                   "parentPath" => e.parentpath,
                   "detached" => e.detached,
                   "manageable" => _pkg_manageable(nb.kernel),
                   "sysimages" => _nb_sysimages(nb)))
    end))
    HTTP.register!(router, "POST", "/api/{id}/package", req -> _withnb(h, req, nb -> begin
        b = _body(req)
        tgt = String(get(b, "target", "notebook")); tgt in ("notebook", "project") || (tgt = "notebook")
        _json(notebook_pkg_op!(nb, String(get(b, "op", "")), String(get(b, "name", "")); target = tgt))
    end))
    # Open one matrix field of a record in its REAL rendering. The grid a NamedTuple cell draws
    # carries thumbnails; this asks the kernel that holds the value to run `slate_matrix` on the
    # named field, so the popup gets the same ECharts heatmap or KaTeX a bare matrix would produce.
    # Kernel-side by necessity: the value lives where the cell ran, and the hub never had it.
    HTTP.register!(router, "POST", "/api/{id}/matrix", req -> _withnb(h, req, nb -> begin
        b = _body(req)
        cell, field = String(get(b, "cell", "")), String(get(b, "field", ""))
        k = nb.kernel
        if k isa ReportEngine.GateKernel
            r = try
                ReportEngine._tool(k, "__slate_matrix_render",
                                   Dict{String,Any}("cell" => cell, "field" => field); timeout = 30.0)
            catch e
                return _json(Dict("error" => first(sprint(showerror, e), 200)))
            end
            return _json(Dict("kind" => string(_gf(r, :kind, "")), "option" => _gf(r, :option, nothing),
                              "tex" => string(_gf(r, :tex, "")), "label" => string(_gf(r, :label, "")),
                              "error" => string(_gf(r, :error, ""))))
        end
        # In-process: the record cache is in THIS process, so call straight through.
        out = try
            Base.invokelatest(ReportEngine.record_matrix_render, cell, field)
        catch e
            Dict{String,Any}("error" => first(sprint(showerror, e), 200))
        end
        return _json(out)
    end))
    # Where a record field came from, so clicking it can point at the source that produced it. The
    # hub answers from the cell's own text — no kernel, because this is a question about source.
    HTTP.register!(router, "POST", "/api/{id}/recordspan", req -> _withnb(h, req, nb -> begin
        b = _body(req)
        cell, field = String(get(b, "cell", "")), String(get(b, "field", ""))
        i = findfirst(c -> c.id == cell, nb.report.cells)
        i === nothing && return _json(Dict("found" => false))
        r = try
            ReportEngine.record_field_range(nb.report.cells[i].source, field)
        catch
            nothing
        end
        r === nothing && return _json(Dict("found" => false))
        return _json(Dict("found" => true, "from" => r[1], "to" => r[2]))
    end))
    # ── Extension catalog ─────────────────────────────────────────────────────
    # The gallery's data: catalog entries annotated with this notebook's install state. `refresh=1`
    # bypasses the cache TTL (the "check for new extensions" action) — an ordinary open should not
    # hit the network. Never fails: the payload's `meta.source` says whether it came from the
    # published artifact, the cache, or the local registry clone.
    HTTP.register!(router, "GET", "/api/{id}/catalog", req -> _withnb(h, req, nb -> begin
        force = get(HTTP.queryparams(HTTP.URI(req.target)), "refresh", "") in ("1", "true")
        _json(catalog_view(nb; force))
    end))
    # Install an extension. Adds the registry first if it's missing — consented separately in the
    # UI, but carried out here so the user isn't left with an unexplainable "package not found".
    HTTP.register!(router, "POST", "/api/{id}/catalog/install", req -> _withnb(h, req, nb -> begin
        b = _body(req)
        tgt = String(get(b, "target", "notebook")); tgt in ("notebook", "project") || (tgt = "notebook")
        _json(catalog_install!(nb, String(get(b, "name", "")); target = tgt))
    end))
    # Upgrade an installed extension the registry has moved past.
    HTTP.register!(router, "POST", "/api/{id}/catalog/update", req -> _withnb(h, req, nb -> begin
        b = _body(req)
        tgt = String(get(b, "target", "notebook")); tgt in ("notebook", "project") || (tgt = "notebook")
        _json(catalog_update!(nb, String(get(b, "name", "")); target = tgt))
    end))
    # Add the extension registry on its own (depot-global, so it has its own consent + action).
    HTTP.register!(router, "POST", "/api/{id}/catalog/registry", req ->
        _withnb(h, req, nb -> _json(catalog_add_registry!(nb))))
    # Watchdog health: stall/runaway alerts the 5s supervisor sweep classified (also rides state meta).
    HTTP.register!(router, "GET", "/api/{id}/health", req -> _withnb(h, req, nb -> _json(_health_json(nb))))
    # A control change answers with an ACK, not the notebook.
    #
    # This is the hot path — it fires on every slider nudge, every click — and it used to answer with
    # `state_json`, i.e. every cell's output including every chart spec: measured at 278 KB on a real
    # notebook, 198 KB of it two charts, shipped and re-rendered to deliver what the live push was
    # already delivering. The cost scaled with the size of the notebook rather than with what changed.
    #
    # What the caller actually needs is proof the write landed and a way to notice a push that never
    # arrived — `celldone` is best-effort by construction (see `_broadcast_progress`). So: the version,
    # and every cell's revision. The client applies pushes as they come and, if a revision named here
    # hasn't shown up shortly after, pulls `/state` once. Dropping a push costs one late fetch instead
    # of a silently stale page.
    #
    # STRUCTURAL routes (split/merge/delete/paste/reorder) deliberately keep answering with full
    # state: they're rare, and they change what the cells ARE, which is exactly what a snapshot is for.
    HTTP.register!(router, "POST", "/api/{id}/bind/{cid}", req -> _withnb(h, req, nb -> begin
        body = _body(req)
        set_bind!(nb, HTTP.getparam(req, "cid"), get(body, "name", ""), get(body, "value", nothing))
        _json(_ack_json(nb))
    end))
    # `FileUpload`: raw bytes in the body, the filename + target bind in headers (a scalar-JSON bind
    # POST can't carry a 40 MB file without base64-inflating it by a third). Stores the file under
    # the notebook's datadir, then hands off to the SAME `set_bind!` every other control uses.
    HTTP.register!(router, "POST", "/api/{id}/upload-file", req -> _withnb(h, req, nb -> begin
        cid  = String(HTTP.header(req, "X-Slate-Cell", ""))
        name = String(HTTP.header(req, "X-Slate-Bind", ""))
        # Percent-decoded: HTTP header values are latin-1, and a reader's filename routinely isn't
        # (accents, CJK), so the browser sends it encoded rather than mangled.
        fname = try; HTTP.URIs.unescapeuri(String(HTTP.header(req, "X-Slate-Filename", ""))); catch; ""; end
        (isempty(cid) || isempty(name)) &&
            return HTTP.Response(400, "upload needs X-Slate-Cell and X-Slate-Bind")
        bytes = Vector{UInt8}(req.body)
        # The cap is the widget's own `maxbytes` when it set one. Enforced here as well as in the
        # browser: the browser check is a courtesy to the reader, this one is the actual limit.
        lim = _UPLOAD_MAX_DEFAULT
        for c in nb.report.cells, b in c.binds
            String(b.name) == name || continue
            m = get(b.params, "maxbytes", 0)
            m isa Number && m > 0 && (lim = Int(m))
        end
        length(bytes) > lim &&
            return HTTP.Response(413, "that file is larger than this control accepts ($(lim) bytes)")
        rec = try
            _store_upload!(nb, isempty(fname) ? "upload" : fname, bytes,
                           String(HTTP.header(req, "Content-Type", "application/octet-stream")))
        catch e
            return HTTP.Response(500, "could not store the upload: " * first(sprint(showerror, e), 200))
        end
        set_bind!(nb, cid, name, rec)
        _json(state_json(nb))
    end))
    HTTP.register!(router, "POST", "/api/{id}/table-page", req -> _withnb(h, req, nb -> begin
        b = _body(req)
        tid = String(get(b, "table_id", ""))
        # `table_page` is a shared-gate round-trip — serialize it vs eval on the notebook's eval mutex
        # (as the runner does), NOT nb.lock, which a concurrent teardown needs (protocol).
        res = lock(_eval_mutex(nb)) do
            # A region-produced table's provider lives on that region's kernel — route there.
            k = _side_kernel!(nb, _table_side(nb, tid))
            ReportEngine.table_page(k, nb.report, tid, b)
        end
        _json(Dict("rows" => res.rows, "total" => res.total))
    end))
    HTTP.register!(router, "POST", "/api/{id}/undo", req -> _withnb(h, req, nb -> begin
        lbl = undo!(nb); j = state_json(nb); j["undid"] = lbl; _json(j)
    end))
    HTTP.register!(router, "POST", "/api/{id}/redo", req -> _withnb(h, req, nb -> begin
        lbl = redo!(nb); j = state_json(nb); j["redid"] = lbl; _json(j)
    end))
    HTTP.register!(router, "POST", "/api/{id}/run", req -> _withnb(h, req, nb -> (release_held!(nb); _restale_blocked!(nb); _eval!(nb); _json(state_json(nb)))))
    # Clear the in-memory scratchpad (slate.eval cells) — the panel's Clear button.
    HTTP.register!(router, "POST", "/api/{id}/scratch/clear", req -> _withnb(h, req, nb -> (clear_scratch!(nb); _json(Dict("ok" => true)))))
    # Re-run the WHOLE notebook (every cell in order, keeping the namespace) — the "safe"
    # option after a /src hot-reload when our guess at affected cells may be incomplete.
    HTTP.register!(router, "POST", "/api/{id}/rerun-all", req -> _withnb(h, req, nb -> begin
        release_held!(nb)
        lock(nb.lock) do
            for c in nb.report.cells; ReportEngine.force_stale!(c); end
            _eval!(nb)
        end
        _json(state_json(nb))
    end))
    # The graph's draft cells: each cell's links as they would be with the texts the page has not yet
    # committed (an editor's text, or the room's) in place. Nothing is saved and nothing runs.
    HTTP.register!(router, "POST", "/api/{id}/dag/drafts", req -> _withnb(h, req, nb -> begin
        raw = get(_body(req), "drafts", nothing)
        drafts = raw isa AbstractDict ? Dict{String,String}(String(k) => String(v) for (k, v) in raw if v isa AbstractString) : Dict{String,String}()
        links = ReportEngine.draft_dependencies(nb.report, drafts)
        _json(Dict("cells" => Dict(id => Dict("deps" => l.deps, "defs" => l.defs, "opaque" => l.opaque) for (id, l) in links)))
    end))
    HTTP.register!(router, "POST", "/api/{id}/update-slate", req -> _withnb(h, req, nb -> _json(update_slate_env!(nb))))
    # Restart the worker. Body {side:"<region>"} restarts JUST that region's worker (leaving the main
    # kernel + other regions up); no side / "" restarts the main kernel (and tears regions down).
    HTTP.register!(router, "POST", "/api/{id}/restart", req -> _withnb(h, req, nb -> begin
        side = String(get(_body(req), "side", ""))
        isempty(side) ? restart_kernel!(nb) : restart_region!(nb, side)
        _json(state_json(nb))
    end))
    # Run this notebook on a remote worker. Body {ports:"port,stream_port"} (127.0.0.1, e.g. an SSH
    # tunnel) attaches; {ports:""} switches back to a local worker. Runtime-only (not saved to the .jl).
    HTTP.register!(router, "POST", "/api/{id}/remote-worker", req -> _withnb(h, req, nb -> begin
        set_remote_worker!(nb, String(get(_body(req), "ports", "")))
        _json(state_json(nb))
    end))
    # Set this notebook's run-location. Body {host:"ssh_host[,transport]", scope:"session"|"notebook"|"clear"}.
    # host="" + scope="session"/"notebook" → local for that layer; scope="clear" drops both overrides.
    HTTP.register!(router, "POST", "/api/{id}/run-on", req -> _withnb(h, req, nb -> begin
        b = _body(req)
        sc = Symbol(strip(String(get(b, "scope", "session"))))
        sc in (:session, :notebook, :clear) || (sc = :session)
        set_run_on!(nb, String(get(b, "host", "")); scope = sc)
        _json(state_json(nb))
    end))
    HTTP.register!(router, "POST", "/api/{id}/cancel", req -> _withnb(h, req, nb -> (cancel_run!(nb); _json(state_json(nb)))))
    # Agent chat: forward the turn to Kaimon's agent service (spawning a session
    # bound to this notebook on first use); the agent's `{kind,turn,data}` events
    # arrive async on the gate bus and are relayed to this notebook's SSE by
    # `relay_agent_event` (wired via KaimonSlate.on_event). See AGENT_SESSION_*.md.
    HTTP.register!(router, "POST", "/api/{id}/chat", req -> _withnb(h, req, nb -> begin
        text = String(get(_body(req), "text", ""))
        isempty(strip(text)) && return _json(Dict("ok" => false, "error" => "empty message"))
        _agent_available() ||
            return _json(Dict("ok" => false, "error" => "agent service unavailable (run inside Kaimon, with a logged-in `claude` CLI)"))
        tgt = String(get(_body(req), "target", ""))   # per-cell ✨: scope the turn to a cell + its dep cone
        crew = String(get(_body(req), "crew", ""))     # crew label → route to that crew member's agent ("" = solo)
        model = String(get(_body(req), "model", ""))   # agent model ("" = service default = sonnet); binds at spawn
        perm = String(get(_body(req), "permission", "")) # preset (notebook/lab/auto/default/bypass); binds at spawn
        typed = text
        ment = _mention_context(nb, text)              # @id cell references → inline those cells' context
        isempty(ment) || (text = ment * "\n\n" * text)
        isempty(tgt) || (text = _cell_context(nb, tgt) * "\n\nUSER REQUEST:\n" * text)
        text == typed || _remember_shown!(nb, text, typed, tgt)
        let d = get(_body(req), "dark", nothing)       # browser's UI theme → plot-theme hint in the system prompt
            d === nothing || (nb.report.meta["ui_dark"] = d === true)
        end
        try
            aid = _ensure_agent!(nb; crew = crew, model = model, permission = perm)
            res = _agent_call(:agent_send, Dict{String,Any}("agent_id" => aid, "text" => text))
            _json(Dict("ok" => true, "agent_id" => aid, "crew" => crew, "turn" => get(res, "turn", nothing)))
        catch e
            _json(Dict("ok" => false, "error" => sprint(showerror, e)))
        end
    end))
    # Replay the conversation after a page reload (buffered as relayed, crew-tagged,
    # in arrival order across ALL crew agents on this notebook).
    HTTP.register!(router, "GET", "/api/{id}/agent-log", req -> _withnb(h, req, nb -> begin
        log = lock(_AGENT_LOCK) do; copy(get(_AGENT_LOG, nb.id, String[])); end
        _json(Dict("events" => log, "agents" => copy(nb.agents)))
    end))
    # Interrupt EVERY crew agent's in-flight turn (best effort, graceful), or just `crew`'s.
    HTTP.register!(router, "POST", "/api/{id}/chat-interrupt", req -> _withnb(h, req, nb -> begin
        (_agent_available() && !isempty(nb.agents)) || return _json(Dict("ok" => false))
        crew = String(get(_body(req), "crew", ""))
        any_int = false
        for aid in (isempty(crew) ? collect(values(nb.agents)) : [a for (c, a) in nb.agents if c == crew])
            r = try; _agent_call(:agent_interrupt, Dict{String,Any}("agent_id" => aid)); catch; Dict("interrupted" => false); end
            get(r, "interrupted", false) === true && (any_int = true)
        end
        _json(Dict("ok" => true, "interrupted" => any_int))
    end))
    # Hard stop: interrupt AND close (terminate) every crew agent — for a wedged agent
    # that `agent_interrupt` alone can't stop (it only cancels an in-flight LLM turn).
    # Reaps the whole crew so the next chat message spawns fresh.
    HTTP.register!(router, "POST", "/api/{id}/chat-kill", req -> _withnb(h, req, nb -> begin
        (_agent_available() && !isempty(nb.agents)) || return _json(Dict("ok" => false))
        for aid in collect(values(nb.agents))
            try; _agent_call(:agent_interrupt, Dict{String,Any}("agent_id" => aid)); catch; end
        end
        _reap_agents!(nb; keep_log = true)   # agents gone, transcript stays visible
        _json(Dict("ok" => true, "killed" => true))
    end))
    # Clear the conversation entirely: interrupt + reap every agent, then wipe the
    # transcript from memory AND disk. The next message starts a clean chat.
    HTTP.register!(router, "POST", "/api/{id}/chat-clear", req -> _withnb(h, req, nb -> begin
        if _agent_available() && !isempty(nb.agents)
            for aid in collect(values(nb.agents))
                try; _agent_call(:agent_interrupt, Dict{String,Any}("agent_id" => aid)); catch; end
            end
        end
        _reap_agents!(nb; keep_log = false)   # agents gone + in-memory log dropped
        _clear_chat_log!(nb)                  # and the on-disk transcript
        _json(Dict("ok" => true, "cleared" => true))
    end))
    # Locally-served models → the Settings model dropdown (ollama:<name> / vmlx:<name>).
    HTTP.register!(router, "GET", "/api/{id}/ollama-models", req -> _withnb(h, req, _ ->
        _json(Dict("models" => _ollama_models()))))
    HTTP.register!(router, "GET", "/api/{id}/vmlx-models", req -> _withnb(h, req, _ ->
        _json(Dict("models" => _vmlx_models()))))
    # ACP agents (opencode, …) — ids arrive fully prefixed, ready for agent_open.
    HTTP.register!(router, "GET", "/api/{id}/acp-models", req -> _withnb(h, req, _ ->
        _json(Dict("models" => _acp_models()))))
    # The same three model lists without a notebook, for the front page's Settings.
    HTTP.register!(router, "GET", "/api/ollama-models", _ -> _json(Dict("models" => _ollama_models())))
    HTTP.register!(router, "GET", "/api/vmlx-models", _ -> _json(Dict("models" => _vmlx_models())))
    HTTP.register!(router, "GET", "/api/acp-models", _ -> _json(Dict("models" => _acp_models())))
    # Semantic docs search (docs v2) — for the UI palette; the agent uses slate.search_docs.
    HTTP.register!(router, "GET", "/api/{id}/docsearch", req -> _withnb(h, req, nb -> begin
        q = strip(get(HTTP.queryparams(HTTP.URI(req.target)), "q", ""))
        results = isempty(q) ? Dict{String,Any}[] : search_docs(String(q); modules = _inscope_modules(nb))
        for r in results; r["docHtml"] = _doc_html(get(r, "doc", "")); end   # rendered markdown for the detail pane
        _json(Dict("results" => results))
    end))
    # Live help lookup (?Module / cross-reference link) — doc + (for a module) its exports.
    HTTP.register!(router, "GET", "/api/{id}/help", req -> _withnb(h, req, nb -> begin
        name = strip(get(HTTP.queryparams(HTTP.URI(req.target)), "name", ""))
        _json(isempty(name) ? Dict{String,Any}() : help_lookup(nb, String(name)))
    end))
    # Client-rendered figure snapshot (ECharts canvas → PNG) — feeds slate_view + PDF.
    HTTP.register!(router, "POST", "/api/{id}/snapshot", req -> _withnb(h, req, nb -> begin
        b = _body(req); cell = String(get(b, "cell", "")); img = String(get(b, "image", ""))
        (isempty(cell) || isempty(img)) && return _json(Dict("ok" => false))
        try; set_snapshot!(nb.id, cell, Vector{UInt8}(Base64.base64decode(img))); catch; return _json(Dict("ok" => false)); end
        _json(Dict("ok" => true))
    end))
    # Live cell inspect: the open tab POSTs a cell's captured DOM + console + raster in answer to an
    # `inspect:` SSE request (assets/js/inspect.js), routed back to the waiting slate.inspect call.
    HTTP.register!(router, "POST", "/api/{id}/inspect-result", req -> _withnb(h, req, nb -> begin
        b = _body(req); reqid = String(get(b, "reqid", ""))
        # Store FIRST, and accept a post with no reqid at all. A batch capture (`inspectmany:`)
        # posts one raster per cell store-only and then a single reply to release the waiter, so
        # N cells cost one round-trip instead of N — refusing a reqid-less post here would mean
        # either N waits or squeezing every raster into one body.
        cell = String(get(b, "cell", "")); png = String(get(b, "png", ""))   # raster → snapshot store (slate.view)
        (isempty(cell) || isempty(png)) || (try; set_snapshot!(nb.id, cell, Vector{UInt8}(Base64.base64decode(png))); catch; end)
        isempty(reqid) && return _json(Dict("ok" => true, "stored" => !isempty(png)))
        _json(Dict("ok" => deliver_live!(nb.id, reqid, b)))
    end))
    # PDF export: the open tab POSTs one mounted component's figure (SVG, or a base64 PNG) in answer
    # to a `compfig:` SSE request (assets/js/inspect.js `_slateComponentFig`), routed back to the
    # waiting `_warm_component_figs!` round-trip. Its own route rather than a ride on `eval-result`
    # because a real SVG runs well past the 20 KB cap `_slateEvalJs` puts on an eval reply.
    HTTP.register!(router, "POST", "/api/{id}/compfig-result", req -> _withnb(h, req, nb -> begin
        b = _body(req); reqid = String(get(b, "reqid", ""))
        isempty(reqid) && return _json(Dict("ok" => false))
        _json(Dict("ok" => deliver_live!(nb.id, reqid, b)))
    end))
    # slate.eval_js: the open tab POSTs the result of running agent-supplied JS (assets/js/inspect.js
    # `_slateEvalJs`), in answer to a `js:` SSE request, routed back to the waiting eval call.
    HTTP.register!(router, "POST", "/api/{id}/eval-result", req -> _withnb(h, req, nb -> begin
        b = _body(req); reqid = String(get(b, "reqid", ""))
        isempty(reqid) && return _json(Dict("ok" => false))
        _json(Dict("ok" => deliver_live!(nb.id, reqid, b)))
    end))
    # Browser diagnostics push (console errors / failed requests / unhandled rejections) →
    # read back by the slate.diag MCP tool. See assets/js/diag.js.
    HTTP.register!(router, "POST", "/api/{id}/diag", req -> _withnb(h, req, nb -> begin
        set_diag!(nb.id, _body(req)); _json(Dict("ok" => true))
    end))
    # Unified per-notebook config (the "Notebook config" panel). GET returns every durable setting
    # with its effective value + source (override vs global/default); POST sets or clears one override
    # ({key, value} — or {key, clear:true} / an empty value to follow the global). Registry-driven, so
    # it stays in lockstep with the Slate.config footer whitelist.
    HTTP.register!(router, "GET", "/api/{id}/config", req -> _withnb(h, req, nb ->
        _json(notebook_config_payload(nb))))
    HTTP.register!(router, "POST", "/api/{id}/config", req -> _withnb(h, req, nb -> begin
        b = _body(req); key = String(get(b, "key", ""))
        res = set_notebook_config!(nb, key, get(b, "value", ""); clear = get(b, "clear", false) === true)
        get(res, "ok", false) === true || return _json(res)
        j = state_json(nb); j["config"] = notebook_config_payload(nb); _json(j)
    end))
    # Per-notebook slide-deck presentation prefs (heading level / transition / theme / PDF ratio).
    # Stored in report meta; persisted to the Slate.config footer. No worker restart — purely
    # presentation. Body keys: level (int), transition, theme, ratio (any subset).
    HTTP.register!(router, "POST", "/api/{id}/slideconfig", req -> _withnb(h, req, nb -> begin
        b = _body(req)
        # Rehearsed timings from the deck: `<slide's first cell id>:<step>=<seconds>`, comma-separated.
        haskey(b, "timings") && !occursin(r"^([A-Za-z0-9_]+:\d+=\d+(\.\d+)?,?)*$", String(b["timings"])) &&
            return HTTP.Response(400, "malformed timings")
        with_report(nb) do report
            haskey(b, "level") && (report.meta["slidelevel"] = something(tryparse(Int, string(b["level"])), 2))
            haskey(b, "transition") && (report.meta["slidetransition"] = String(b["transition"]))
            haskey(b, "theme") && (report.meta["slidetheme"] = String(b["theme"]))
            haskey(b, "ratio") && (report.meta["slideratio"] = String(b["ratio"]))
            haskey(b, "bibstyle") && (report.meta["bibstyle"] = String(b["bibstyle"]))
            if haskey(b, "timings")
                t = String(b["timings"])
                isempty(t) ? delete!(report.meta, "slidetimings") : (report.meta["slidetimings"] = t)
            end
            _persist!(nb)
        end
        _json(state_json(nb))
    end))
    HTTP.register!(router, "POST", "/api/{id}/reset", req -> _withnb(h, req, nb -> begin
        _settle_boot!(nb)
        with_report(nb) do report; ReportEngine.reset!(nb.kernel, report); build_dependencies!(report); end
        _eval!(nb); _json(state_json(nb))
    end))
    # Split this notebook off from a copy it shares a document (and therefore history, chat and
    # preview) with. Copies the stores rather than resetting them, so neither side loses anything.
    HTTP.register!(router, "POST", "/api/{id}/fork-doc", req -> _withnb(h, req, nb -> begin
        id = fork_doc!(nb)
        _json(Dict("ok" => true, "docid" => id))
    end))
    # Or keep sharing, and stop being told about it. Recorded against THIS path, so the other copy
    # still gets told — its answer to the same question is its own.
    HTTP.register!(router, "POST", "/api/{id}/share-quiet", req -> _withnb(h, req, nb ->
        _json(Dict("ok" => (try; SlateHistory.silence!(nbdoc(nb)); catch; false; end)))))
    # ── Time machine: durable edit history ───────────────────────────────────
    # List checkpoints (newest data is appended last); `current` marks the live state.
    HTTP.register!(router, "GET", "/api/{id}/history", req -> _withnb(h, req, nb ->
        _json(Dict("entries" => SlateHistory.entries(nbdoc(nb)),   # the log is a compact delta — cheap to read whole
                   "current" => SlateHistory.latest_hash(nbdoc(nb))))))
    # Per-cell version timeline (newest first) for the editor's undo-through-history: the
    # distinct past SOURCES of one cell, each with its age + diff-label. Sources are pulled
    # from the snapshot objects (parsed once per snapshot, memoized across the list).
    HTTP.register!(router, "GET", "/api/{id}/cell-history/{cid}", req -> _withnb(h, req, nb -> begin
        cid = HTTP.getparam(req, "cid")
        reports = Dict{String,Any}()
        out = Dict{String,Any}[]
        for v in SlateHistory.cell_versions(nbdoc(nb), cid)
            hash = String(v["hash"])
            rep = get!(reports, hash) do
                src = SlateHistory.content(nbdoc(nb), hash)
                src === nothing ? nothing : (try; parse_report(src); catch; nothing; end)
            end
            rep === nothing && continue
            idx = findfirst(c -> c.id == cid, rep.cells)
            idx === nothing && continue
            push!(out, Dict("seq" => v["seq"], "ts" => v["ts"],
                            "label" => v["label"], "source" => rep.cells[idx].source))
        end
        _json(Dict("cell" => cid, "versions" => out))
    end))
    # Full serialized source of one recorded state (for preview / diff / replay).
    HTTP.register!(router, "GET", "/api/{id}/history/{hash}", req -> _withnb(h, req, nb -> begin
        hash = HTTP.getparam(req, "hash")
        src = SlateHistory.content(nbdoc(nb), hash)
        src === nothing ? HTTP.Response(404, "no such snapshot") :
            _json(Dict("hash" => hash, "source" => src))
    end))
    # Restore a recorded state (non-destructive: recorded as a new checkpoint).
    HTTP.register!(router, "POST", "/api/{id}/history/restore", req -> _withnb(h, req, nb -> begin
        hash = String(get(_body(req), "hash", ""))
        restore_history!(nb, hash) ? _json(state_json(nb)) : HTTP.Response(404, "no such snapshot")
    end))
    # Publishing manager: ledger view, target/secret config, per-notebook doc info (see server_publish.jl).
    _register_publish_routes!(router, h)
    # Cell debugger: start/step/frame/eval/stop, routed to the cell's own kernel (see server_debug.jl).
    _register_debug_routes!(router, h)
    # Cell profiler: prepare, run, last result and source, on the cell's own kernel (server_profile.jl).
    _register_profile_routes!(router, h)
    return router
end

const _EVENTS_RE = r"^/api/([^/]+)/events$"
const _WS_RE = r"^/api/([^/]+)/ws(?:\?[^/]*)?$"   # per-page WebSocket for JS→Julia calls (window.slateCall); `?as=` see people_hub.jl
const _PUBLISH_RE = r"^/api/([^/]+)/publish-run\b"
const _SITE_PUBLISH_RE = r"^/api/([^/]+)/site-publish\b"
# Anchored to `?`/end so it matches the SSE endpoint `/api/publish/site-sync[?…]` but NOT its sibling
# `/api/publish/site-sync-plan` (a JSON route) — a bare `\b` also matched the `-plan` path, hijacking
# the plan request into the SSE stream handler (client then failed to JSON-parse `event: log…`).
const _SITE_SYNC_RE = r"^/api/publish/site-sync(?:\?|$)"

# ── Cross-origin defense (CSRF / DNS-rebinding) ───────────────────────────────
# The API evaluates arbitrary Julia by design, so a browser page from ANY origin
# must not be able to drive it. Two header checks (mirroring Jupyter's model):
#   • Host allowlist — the `Host` a rebinding attacker's page carries is their own
#     domain, not a loopback name, so pinning Host defeats DNS rebinding.
#   • Origin allowlist — a cross-site fetch carries the attacker's Origin; reject it.
# Loopback names pass by default; add LAN/tunnel names via KAIMONSLATE_ALLOWED_HOSTS
# (comma-separated host or host:port). No Origin (a top-level navigation) is fine.
function _allowed_hosts(h::Hub)
    hosts = Set{String}(["127.0.0.1", "localhost", "::1"])
    push!(hosts, h.host)
    for x in split(get(ENV, "KAIMONSLATE_ALLOWED_HOSTS", ""), ','; keepempty = false)
        s = _hostonly(strip(x))
        isempty(s) || push!(hosts, s)
    end
    return hosts
end

# Strip an optional `:port` (and IPv6 brackets) from a Host/authority, leaving the bare host.
function _hostonly(hp::AbstractString)
    s = strip(String(hp))
    isempty(s) && return ""
    if startswith(s, "[")                       # [::1] or [::1]:8765
        j = findfirst(']', s)
        return j === nothing ? s : s[2:prevind(s, j)]
    end
    i = findlast(':', s)
    (i !== nothing && i < lastindex(s) && all(isdigit, s[nextind(s, i):end])) && return s[1:prevind(s, i)]
    return s
end

# Allow the request iff its Host is loopback/allowlisted, its Origin (when present) resolves to an
# allowlisted host, and the browser does not say another site sent it. Returns false to reject with 403.
_request_allowed(h::Hub, msg) = _request_allowed(_allowed_hosts(h), msg)
function _request_allowed(allowed::AbstractSet{String}, msg)::Bool
    host = _hostonly(HTTP.header(msg, "Host", ""))
    (isempty(host) || host in allowed) || return false
    origin = strip(HTTP.header(msg, "Origin", ""))
    if !isempty(origin) && origin != "null"
        ohost = try; _hostonly(HTTP.URI(origin).host); catch; ""; end
        (ohost in allowed) || return false
    end
    # A browser marks every request with where it came from, including the ones that carry no
    # Origin: a GET from an <img>, a <script> or a link. So a page elsewhere cannot reach a route by
    # avoiding the Origin check. Another site may still link here: following a link is a GET that
    # shows a page.
    if lowercase(strip(HTTP.header(msg, "Sec-Fetch-Site", ""))) == "cross-site"
        (msg.method == "GET" && lowercase(strip(HTTP.header(msg, "Sec-Fetch-Mode", ""))) == "navigate") ||
            return false
    end
    return true
end

# ── Other accounts on the same machine ────────────────────────────────────────
# The Host/Origin checks above stop a web page from driving the hub; they do nothing about another
# account on a shared machine (a cluster login node), which can open 127.0.0.1 directly and send any
# headers it likes. On Linux the kernel says who owns the far end of a loopback connection (see
# peer_owner.jl), so a loopback request is served only when that is the account running the hub.
# SSH forwards and VS Code's port forwarding connect as the logged-in user and pass. Under WSL, a
# browser on Windows reaches the hub through a relay running as root, or with no Linux socket at all,
# and is served; WSL is then as open as Windows, where the check does not run.
#
# Elsewhere the check is skipped: macOS and Windows have no equivalent lookup, and are rarely shared
# between accounts. A non-loopback peer is not a local account; the bind address governs those. An
# app-mode hub is public by design and is not checked. `KAIMONSLATE_ALLOW_OTHER_USERS=1` turns the
# check off.

_other_users_allowed() = lowercase(strip(get(ENV, "KAIMONSLATE_ALLOW_OTHER_USERS", ""))) in ("1", "true", "yes", "on")

const _PEER_CHECK_FAILED = Threads.Atomic{Bool}(false)   # log a broken lookup once, not per request

# The answer per connection: its owner cannot change, a browser sends a page's requests over a few
# kept-alive connections, and the lookup can cost tens of milliseconds (see peer_owner.jl). Keyed by
# HTTP's per-connection server record, weakly, so an entry goes with its connection.
const _PEER_SEEN = WeakKeyDict{Any,Bool}()
const _PEER_SEEN_LOCK = ReentrantLock()

_addr_bytes(a) = collect(UInt8, a.ip)

"""
    _peer_is_owner(stream) -> Bool

Whether the account at the far end of this request's connection is the one running the hub. True
for non-loopback peers and off Linux; false when the owner cannot be established, since a check that
cannot answer must not let the request through.
"""
function _peer_is_owner(stream)::Bool
    Sys.islinux() || return true
    _other_users_allowed() && return true
    peer = HTTP.peeraddr(stream)
    peer === nothing && return false
    PeerOwner.is_loopback(_addr_bytes(peer)) || return true
    try
        # The far end's socket is named by both addresses. HTTP has no public accessor for this
        # connection's own address, so it is read from the tracked transport.
        tracked = stream.tracked
        known = lock(() -> get(_PEER_SEEN, tracked, nothing), _PEER_SEEN_LOCK)
        known === nothing || return known
        here = HTTP.TCP.local_addr(tracked.conn)
        uid = PeerOwner.owner_uid(_addr_bytes(peer), peer.port, _addr_bytes(here), here.port)
        ok = PeerOwner.accepts(uid, PeerOwner.my_uid(); wsl = PeerOwner.is_wsl())
        lock(() -> (_PEER_SEEN[tracked] = ok), _PEER_SEEN_LOCK)
        return ok
    catch e
        if !_PEER_CHECK_FAILED[]
            _PEER_CHECK_FAILED[] = true
            @error "Kaimon Slate: cannot tell which account opened a loopback connection, so the hub " *
                   "refuses them. Set KAIMONSLATE_ALLOW_OTHER_USERS=1 to serve every local account." exception = (e, catch_backtrace())
        end
        return false
    end
end

"""
    start_hub(; host="127.0.0.1", port=8765) -> Hub

Start the single notebook server with an empty registry. Add notebooks with
[`open_notebook!`](@ref). Non-blocking.
"""
# `JSON.parse` yields library types (`JSON.Object`, lazy strings) that a worker whose env lacks JSON.jl
# can't `deserialize` over the gate → "malformed request". Rebuild the call args as plain Base types
# (Dict/Vector/scalars) so a call is env-INDEPENDENT — no worker needs JSON to receive one.
_plainify(x::AbstractDict) = Dict{String,Any}(String(k) => _plainify(v) for (k, v) in x)
_plainify(x::AbstractVector) = Any[_plainify(v) for v in x]
_plainify(x::AbstractString) = String(x)
_plainify(x) = x

# Decode a browser→server binary buffer frame — the uplink twin of `SlateExtensionsBase.encode_binary_frame`,
# same self-describing layout. Its `channel` field carries the correlating call id and its `meta` the {i,n}
# buffer index/count; the payload is opaque bytes (dtype UInt8, rank 1 — shape is unused here). Meta is
# parsed with the hub's JSON (no SEB parser needed — decoding happens hub-side). Returns
# (callId, index, count, bytes). All integers little-endian (matches the encoder; every target is LE).
function _decode_uplink_frame(frame::AbstractVector{UInt8})
    io = IOBuffer(frame)
    read(io, UInt8) == 0x01 || return nothing
    cl = read(io, UInt16); ch = String(read(io, cl))
    ml = read(io, UInt16); meta = ml == 0 ? Dict{String,Any}() : JSON.parse(String(read(io, ml)))
    read(io, UInt8); rank = read(io, UInt8)          # dtype (UInt8) + rank
    for _ in 1:rank; read(io, UInt32); end           # dims — payload is opaque bytes, shape unused
    bytes = read(io)                                  # remaining = raw payload
    return (ch, Int(get(meta, "i", 0)), Int(get(meta, "n", 1)), bytes)
end

# Invoke a cell-registered `slate_on` handler on the notebook's kernel and normalize the outcome to a
# JSON-able reply Dict (`ok`/`value` or `ok=false`/`error`). Never throws — a dead kernel / missing
# channel / throwing handler all come back as a clean `error` so the browser Promise rejects cleanly.
function _do_slate_call(nb::LiveNotebook, channel::AbstractString, args, call_id::AbstractString = "";
                        buffers::Vector{Vector{UInt8}} = Vector{UInt8}[], caller = nothing)
    args = _plainify(args)   # strip JSON.jl types so ANY worker env can deserialize the request payload
    # A `slateCall` with binary buffers (browser→server binary WS frames, decoded in `_ws_calls`) delivers
    # them to the handler as `args.__slate_buffers::Vector{Vector{UInt8}}` — injected AFTER `_plainify` so
    # the raw bytes stay compact (not exploded into `Vector{Any}`) and cross to a worker via the gate's
    # Serialization like any other arg. `_plainify` must not see them.
    if !isempty(buffers)
        args = args isa AbstractDict ?
            merge(Dict{String,Any}(args), Dict{String,Any}("__slate_buffers" => buffers)) :
            Dict{String,Any}("value" => args, "__slate_buffers" => buffers)
    end
    # A `slate_on` handler lives in the namespace of the kernel its cell RAN ON — under a region that may
    # be a region worker, not the main one. Try the main kernel, then each active region kernel, and use
    # whichever actually has the channel registered: a "no handler here" moves on, a handler that RETURNS
    # or THROWS stops the search (its outcome is the answer).
    # A sweep card starting work: a region's driver looks at the queues at once rather than at its
    # next scheduled pass, so the card shows a node being asked for within seconds of the click.
    (endswith(channel, ":do") && args isa AbstractDict &&
     get(args, "action", "") in ("submit", "resume", "retry")) && _sweep_kick!()
    kernels = Any[nb.kernel]
    append!(kernels, lock(_REGION_LOCK) do
        Any[k for ((id, _side), k) in _REGION_KERNELS if id == nb.id]
    end)
    # Who called and who is here go with every call, so a worker that restarted knows them again at once.
    who = caller === nothing ? nothing : Dict{String,Any}("id" => caller.id, "name" => caller.name)
    people = people_json(nb)
    lasterr = "no slate_on handler registered for channel '$channel'"
    for k in kernels
        found, reply = _try_slate_call(nb, k, channel, args, call_id; caller = who, people)
        found && return reply
        lasterr = get(reply, "error", lasterr)
    end
    return Dict{String,Any}("ok" => false, "error" => lasterr)
end

# Attempt the call on ONE kernel. Returns (found, reply): found=true if this kernel owns the channel
# (the handler returned a value or threw — either way, that's the answer); found=false only for
# "no handler here" or an infra hiccup, so the caller tries the next kernel.
function _try_slate_call(nb::LiveNotebook, k, channel::AbstractString, args, call_id::AbstractString = "";
                         caller = nothing, people = nothing)
    _nohandler(e) = occursin("no slate_on handler", e) || occursin("handlers unavailable", e)
    try
        if k isa ReportEngine.GateKernel
            r = ReportEngine._tool(k, "__slate_call",
                    Dict{String,Any}("channel" => String(channel), "args" => args, "call_id" => String(call_id),
                                     "caller" => caller, "people" => people); timeout = 30.0)
            _gf(r, :ok, false) === true &&
                return (true, Dict{String,Any}("ok" => true, "value" => _gf(r, :value, nothing)))
            err = string(_gf(r, :error, "call failed"))
            return (!_nohandler(err), Dict{String,Any}("ok" => false, "error" => err))
        end
        # In-process kernel: the handler runs here, in the report's namespace module. Its progress frames go
        # out on the reserved `__slate_call_progress` emit channel, routed to the caller by call id.
        progress = isempty(call_id) ? (p -> nothing) :
            (p -> ReportEngine._do_emit(nb.report.id, "__slate_call_progress", (id = String(call_id), data = p)))
        r = ReportEngine._call_slate_handler(ReportEngine.report_module(nb.report), channel, args, progress;
                                             notebook = nb.report.id, caller, people)
        return (r.found, r.ok ? Dict{String,Any}("ok" => true, "value" => r.value) :
                                Dict{String,Any}("ok" => false, "error" => r.error))
    catch e
        return (false, Dict{String,Any}("ok" => false, "error" => first(sprint(showerror, e), 300)))
    end
end

# ── Per-page WebSocket: JS→Julia CALLS + server→browser STREAM (slate_emit) ──────────────────────
# The whole reverse-direction channel. Calls ride it (`{id,channel,args}` → `{t:"reply",id,ok,value}`),
# AND `slate_emit` now pushes here (`{t:"emit",channel,data}`) instead of SSE — SSE coalesces under
# backpressure (correct for idempotent cell patches, but LOSSY for a stream where each frame matters:
# it silently dropped ~93% of a 1k burst). Each connection owns a bounded outbound queue drained by its
# own task, so a slow client never blocks the poller/reactivity; on overflow we drop + emit an explicit
# `{t:"dropped",n}` marker rather than silently coalescing. (SSE keeps the idempotent cell patches.)
mutable struct _WSConn
    out::Channel{Union{String,Vector{UInt8}}}   # a String → text frame; Vector{UInt8} → binary frame (numeric stream)
    dropped::Threads.Atomic{Int}
    # The socket, so the drain task can be a plain function of the connection (and so a test can put
    # a stand-in here). One writer only — a WebSocket cannot interleave concurrent sends.
    ws::Any
    wlock::ReentrantLock
    # Serializes the "is there room?" check with the `put!` it authorizes. A bounded `Channel` has no
    # try-put: `put!` BLOCKS when full, and blocking here is the one thing this queue exists to
    # prevent. Held only across a put into a channel already known to have room, so it never waits on
    # the socket and can't itself become the stall.
    qlock::ReentrantLock
    # Bytes in the queue, and the most it may hold. A numeric stream's frames can be tens of megabytes
    # each, so a bound on the frame count alone lets a page that falls behind hold gigabytes here.
    queued::Threads.Atomic{Int}
    maxbytes::Int
    # Frames queued with a "sent" callback (`_ws_send!`'s `on_sent`), called once the frame has been
    # written to the socket, or when it can no longer be (dropped, or the page went away). Guarded by
    # `qlock`. This is how a frame's buffer and its sender's credit come back (`_ws_broadcast!`). The
    # callback is told whether the frame was written (`true`) or not.
    onsent::IdDict{Any,Any}
    # The write under way: when it started (0 when none is) and its size. A page that drops a frame
    # while one write has gone on too long for its size is no longer reading, and is closed
    # (`_ws_abandon!`). An idle page, or one still taking a large frame at a reasonable rate, is not.
    writing_since::Threads.Atomic{Float64}
    writing_bytes::Threads.Atomic{Int}
end
# The most a page's queue holds, in bytes. A frame larger than this still goes when the queue is empty.
const WS_QUEUE_BYTES = Ref(256 * 1024 * 1024)
# How long one write may take before its page counts as stalled: `WS_STALL_S`, plus its bytes at
# `WS_MIN_RATE` bytes per second, so a slow link taking a large frame is not mistaken for a dead one.
const WS_STALL_S = Ref(10.0)
const WS_MIN_RATE = Ref(1024.0 * 1024.0)
_wsconn(cap::Int; maxbytes::Integer = WS_QUEUE_BYTES[]) =
    _WSConn(Channel{Union{String,Vector{UInt8}}}(cap), Threads.Atomic{Int}(0), nothing,
            ReentrantLock(), ReentrantLock(), Threads.Atomic{Int}(0), Int(maxbytes), IdDict{Any,Any}(),
            Threads.Atomic{Float64}(0.0), Threads.Atomic{Int}(0))

# Whether `c`'s current write has gone on too long for its size.
function _ws_stalled(c::_WSConn)
    t = c.writing_since[]
    return t > 0 && time() - t > WS_STALL_S[] + c.writing_bytes[] / WS_MIN_RATE[]
end

# The one place bytes reach the socket. A named function rather than an inline call so the ordering
# rules below can be tested against a stand-in socket — they are concurrency invariants, and a real
# WebSocket is the one thing a test of them does not need.
_raw_send(ws, frame) = HTTP.WebSockets.send(ws, frame)
# Close the connection under the socket without the closing handshake, which would itself have to be
# written to a peer that is not reading. The read loop then ends and tears the page down.
_raw_abort(ws) = ws.close_transport!()

# Drain whatever is queued, in order, until the channel closes: one wake clears the whole backlog, so a
# burst costs one wakeup rather than one per frame. `wait` parks until something is queued WITHOUT
# removing it, so a frame only leaves the queue with the write lock held.
#
# This is now the ONLY writer — `_ws_send!` always goes through the queue, so ordering follows from the
# single drain task rather than from the lock. `wlock` is kept because these are concurrency invariants
# worth being able to test against a stand-in socket (see `_raw_send`).
function _ws_drain!(c::_WSConn)
    while true
        wait(c.out)
        lock(c.wlock) do
            while isready(c.out)
                f = take!(c.out)
                # Its callback leaves the table before the write, so a teardown while the write blocks
                # cannot hand back a buffer that is still being written.
                cb = _ws_take_cb!(c, f)
                t0 = time_ns()
                ok = false
                c.writing_bytes[] = sizeof(f); c.writing_since[] = time()
                try
                    _raw_send(c.ws, f)
                    ok = true
                finally
                    c.writing_since[] = 0.0
                    # With SlateDiag on: each socket write, by kind, as a route of its own, so the
                    # time a page's socket takes per frame shows beside the hub's requests.
                    SlateDiag.diag_enabled() &&
                        SlateDiag.diag_record!(f isa Vector{UInt8} ? "WS send binary" : "WS send text",
                                               time_ns() - t0, sizeof(f), ok)
                    Threads.atomic_sub!(c.queued, sizeof(f))
                    _ws_sent!(cb, ok)
                end
            end
        end
    end
end

# The "sent" callback of frame `f`, if it has one, taken out of the table.
_ws_take_cb!(c::_WSConn, f) = f isa Vector{UInt8} ?
    lock(c.qlock) do; isempty(c.onsent) ? nothing : pop!(c.onsent, f, nothing); end : nothing

# Run a frame's "sent" callback. `invokelatest`: the drain task lives as long as the page and stays in
# the world it started in, so a callback defined after that would not be callable from it.
_ws_sent!(cb, written::Bool) = (cb === nothing || (try; Base.invokelatest(cb, written); catch; end); nothing)

# A page that went away: whatever it still had queued will never be sent, so its callbacks run now.
function _ws_release_pending!(c::_WSConn)
    cbs = lock(c.qlock) do; v = collect(values(c.onsent)); empty!(c.onsent); v; end
    foreach(cb -> _ws_sent!(cb, false), cbs)
    return nothing
end

# Close a page that has stopped reading. Its queue is full and stays full, so every frame for it is
# dropped. A page that is still alive reconnects.
function _ws_abandon!(c::_WSConn)
    SlateDiag.diag_enabled() && SlateDiag.diag_record!("WS page abandoned", 0, c.queued[], false)
    close(c.out)
    c.ws === nothing || (try; _raw_abort(c.ws); catch; end)
    return nothing
end

const _WS_CONNS = Dict{String,Vector{_WSConn}}()   # nb id → live page sockets (slate_emit push targets)
const _WS_LOCK = ReentrantLock()
_ws_register!(nb::LiveNotebook, c::_WSConn) = lock(_WS_LOCK) do; push!(get!(_WS_CONNS, nb.id, _WSConn[]), c); end
_ws_unregister!(nb::LiveNotebook, c::_WSConn) = lock(_WS_LOCK) do
    v = get(_WS_CONNS, nb.id, nothing); v === nothing || filter!(d -> d !== c, v)
end

# Enqueue one frame to a connection, NON-blocking. Full queue ⇒ drop + count; the next successful
# enqueue is preceded by a `{t:"dropped",n}` marker so the client knows it fell behind. Thread-safe:
# emits arrive on the poller task, replies on per-call tasks — `put!` is safe, the count is atomic.
# `on_sent`, when given, is called once the frame has been written, or at once if it is dropped.
function _ws_send!(c::_WSConn, msg::Union{AbstractString,Vector{UInt8}}; on_sent = nothing)
    if !isopen(c.out)
        on_sent === nothing || on_sent(false)
        return nothing
    end
    frame = msg isa AbstractString ? String(msg) : msg
    # Check and enqueue under one lock. Two things made the un-synchronized version block the very
    # caller it promises never to block: a marker plus a frame is TWO puts behind a check that
    # reserved one slot, and two producers (an emit on the poller, a reply on its own task) could both
    # pass the check and then both put. Reserve what this call will actually use, while holding it.
    queued = lock(c.qlock) do
        d = c.dropped[]
        need = d > 0 ? 2 : 1                       # the `dropped` marker rides in front of the frame
        marker = d > 0 ? "{\"t\":\"dropped\",\"n\":$d}" : ""
        bytes = sizeof(frame) + sizeof(marker)
        q = c.queued[]
        if c.out.sz_max - Base.n_avail(c.out) < need || (q > 0 && q + bytes > c.maxbytes)
            Threads.atomic_add!(c.dropped, 1)
            SlateDiag.diag_enabled() && SlateDiag.diag_record!("WS drop", 0, bytes, false)
            _ws_stalled(c) && _ws_abandon!(c)
            return false
        end
        # Claimed only once there is room for it. Taking the count first and then failing to enqueue
        # is how a drop episode went unreported: the client is never told it fell behind.
        Threads.atomic_sub!(c.dropped, d)
        try
            # Counted before the put: the drain may take and send it before this task runs again.
            if d > 0
                Threads.atomic_add!(c.queued, sizeof(marker)); put!(c.out, marker)
            end
            # Always through the queue. Writing straight to the socket here would save a task wake per
            # frame, and it was tried: it blocks the CALLER for the duration of the write, so one slow
            # page stalls the poller — and with it every notebook's stream, not just the slow one's. A
            # test measured 2.6s to emit 50 frames at a 50ms client. The wake is worth paying; this
            # guarantee is not for sale.
            on_sent === nothing || (c.onsent[frame] = on_sent)   # before the put: the drain may send it at once
            Threads.atomic_add!(c.queued, sizeof(frame)); put!(c.out, frame)
        catch
            d > 0 && Threads.atomic_add!(c.dropped, d)   # closed mid-send — keep owing the report
            on_sent === nothing || delete!(c.onsent, frame)
            return false
        end
        return true
    end
    queued || on_sent === nothing || on_sent(false)
    return nothing
end

# Send a pre-built frame (a JSON text frame, or a raw binary numeric frame) to every live page socket of a
# notebook (no-op when none are connected). With `release`, it is called once every page has sent the
# frame (or dropped it, or gone away), and at once when no page is open; `grant`, once the first page
# has WRITTEN it. A drop does not grant: a page that has stopped reading drops every frame at once, and
# granting on that would let the sender run ahead of every page that is still reading.
function _ws_broadcast!(nb::LiveNotebook, frame::Union{AbstractString,Vector{UInt8}}; release = nothing,
                       grant = nothing)
    conns = lock(_WS_LOCK) do; v = get(_WS_CONNS, nb.id, nothing); v === nothing ? _WSConn[] : copy(v); end
    if release === nothing
        for c in conns; _ws_send!(c, frame); end
        return nothing
    end
    if isempty(conns)
        grant === nothing || grant()
        release(); return nothing
    end
    left = Threads.Atomic{Int}(length(conns))
    first_done = Threads.Atomic{Bool}(false)
    done = written -> begin
        grant === nothing || !written || Threads.atomic_xchg!(first_done, true) || grant()
        Threads.atomic_sub!(left, 1) == 1 && release()
        nothing
    end
    for c in conns; _ws_send!(c, frame; on_sent = done); end
    return nothing
end
# slate_emit_bin → forward the raw binary frame (SlateExtensionsBase.encode_binary_frame) to every page
# socket as a WebSocket BINARY frame, untouched. Channel + meta + dtype + shape are inside the frame.
_ws_broadcast_bin!(nb::LiveNotebook, frame::Vector{UInt8}; release = nothing, grant = nothing) =
    _ws_broadcast!(nb, frame; release, grant)

# slate_emit → push `{t:"emit",channel,data}` to every live page socket. `value` is a Julia value (the
# slate_emit unification); JSON-encoded once here on the hub.
function _ws_emit!(nb::LiveNotebook, channel, value)
    channel, to = emit_target(String(channel))      # `slate_emit(…; to)`: one person's pages only
    frame = try
        string("{\"t\":\"emit\",\"channel\":", JSON.json(channel), ",\"data\":", JSON.json(value), "}")
    catch
        return nothing
    end
    to === nothing ? _ws_broadcast!(nb, frame) : ws_send_to!(nb, frame, to)
end

# Watchdog health → push over the WS (`{t:"health",data}`), replacing the browser's periodic
# GET /api/health poll (which showed as constant network-tab traffic). Sent on each watchdog scan and
# once per socket on connect. The GET endpoint stays for a fresh page / non-WS clients.
_ws_health!(nb::LiveNotebook) = (try
    _ws_broadcast!(nb, string("{\"t\":\"health\",\"data\":", JSON.json(_health_json(nb)), "}"))
catch; end; nothing)

# ── Worker telemetry + log → per-page WebSocket push ──────────────────────────────────────────────────
# The gate-stream poller (gate_kernel.jl) records each worker's 2s telemetry sample and every log record,
# then fires the sinks below (ReportEngine._TELEMETRY_SINK / _LOG_SINK, installed by `_install_worker_push!`).
# These map the worker's stable gate `conn.name` back to its notebook + side and PUSH a frame to that
# notebook's open pages — so the worker pills/popup update from "just what the server sends", no polling.

# conn_name → (LiveNotebook, side) for the live worker owning that gate connection: the MAIN kernel is
# side "", a region kernel its region name. Matches the SAME kernels `_worker_entry` enumerates. Returns
# nothing when no open notebook owns the conn (reaped worker / race) — the push is then a silent no-op.
# Takes the two locks separately (never nested) to avoid a lock-order hazard with `_REGION_LOCK`.
function _worker_conn_owner(h, conn_name::AbstractString)
    isempty(conn_name) && return nothing
    nbs = try; lock(h.lock) do; collect(values(h.notebooks)); end; catch; return nothing; end
    for nb in nbs
        k = nb.kernel
        if k isa ReportEngine.GateKernel && k.conn !== nothing && k.conn.name == conn_name
            return (nb, "")
        end
    end
    reg = lock(_REGION_LOCK) do
        [(id, side, k) for ((id, side), k) in _REGION_KERNELS]
    end
    for (id, side, k) in reg
        if k isa ReportEngine.GateKernel && k.conn !== nothing && k.conn.name == conn_name
            nb = lock(h.lock) do; get(h.notebooks, id, nothing); end
            nb === nothing || return (nb, side)
        end
    end
    return nothing
end

# A sample's host / proc / job figures; empty for a sample recorded before they were.
_sample_part(s, k::Symbol) = hasproperty(s, k) ? getproperty(s, k) : Dict{String,Any}()

# Every field of a sample, for the telemetry view (the history endpoint keeps to what its charts plot).
function _sample_full(s)
    d = _sample_fields(s)
    gc = hasproperty(s, :gc) ? s.gc : nothing
    gc === nothing || (d["gc"] = [[round(e[1]; digits = 3), e[2], e[3], e[4]] for e in gc])
    return d
end
_sample_fields(s) = Dict{String,Any}(
    "t" => round(s.rcv; digits = 1), "cpu" => s.cpu, "rss" => s.rss, "gc_ms" => s.gc_ms, "evals" => s.evals,
    "running" => s.running, "memo" => s.memo, "sys_cpu" => s.sys_cpu, "load1" => s.load1,
    "sys_mem_total" => s.sys_mem_total, "sys_mem_free" => s.sys_mem_free,
    "gpus" => [Dict(pairs(g)) for g in _sample_gpus(s)],
    "host" => _sample_part(s, :host), "proc" => _sample_part(s, :proc), "job" => _sample_part(s, :job))

# A sample's GPU readings; none for a sample recorded before they were.
_sample_gpus(s) = hasproperty(s, :gpus) ? s.gpus : NamedTuple[]
# For the history charts: mean utilization over the GPUs, and memory used across them (-1 without GPUs).
_gpu_util(s) = (g = filter(x -> x.util >= 0, _sample_gpus(s)); isempty(g) ? -1 : round(sum(x.util for x in g) / length(g); digits = 1))
_gpu_mem(s) = (g = filter(x -> x.mem_used >= 0, _sample_gpus(s)); isempty(g) ? -1 : sum(x.mem_used for x in g))

# ── Telemetry log ──────────────────────────────────────────────────────────────────────────────
# Every sample a worker sends, kept per notebook and per day as JSON lines under
# `<cache>/telemetry/<notebook>/<yyyy-mm-dd>.jsonl`. Each sample names the cells running when it was
# taken, so what ran when, and what it used, can be read back (DuckDB reads these files as they are).
# A finished day is compressed with zstd; days older than `TELEMETRY_KEEP_DAYS` are removed. The cores
# are summarized (mean, max, how many are busy): every core of a large node is several hundred figures a
# sample, which the live view keeps and the log does not need.
const TELEMETRY_LOG = Ref(true)
const TELEMETRY_KEEP_DAYS = Ref(14)
const _TEL_LOG_LOCK = ReentrantLock()
const _TEL_LOG_DAY = Dict{String,String}()          # notebook's log dir → the day it last wrote

# A notebook's directory name under the cache home: its file's name, and a digest of its path that
# stays the same across Julia versions (`hash` does not).
_nb_cache_name(nb::LiveNotebook) = replace(splitext(basename(nb.path))[1], r"[^A-Za-z0-9_-]" => "_") * "-" *
    string(Base._crc32c(abspath(nb.path)); base = 16, pad = 8)

telemetry_dir(nb::LiveNotebook) = joinpath(SlateHome.cache_home(), "telemetry", _nb_cache_name(nb))

function _telemetry_line(side::AbstractString, sample)
    d = _sample_full(sample)
    host = Dict{String,Any}(d["host"])
    cores = pop!(host, "cores", nothing)
    if cores isa AbstractVector && !isempty(cores)
        host["cores_n"] = length(cores)
        host["cores_mean"] = round(sum(cores) / length(cores); digits = 1)
        host["cores_max"] = maximum(cores)
        host["cores_busy"] = count(>=(50), cores)
    end
    d["host"] = host; d["side"] = String(side)
    return JSON.json(_json_finite(d))
end

function _telemetry_log!(nb::LiveNotebook, side::AbstractString, sample)
    TELEMETRY_LOG[] || return nothing
    dir = telemetry_dir(nb)
    day = Dates.format(Dates.now(), "yyyy-mm-dd")
    line = _telemetry_line(side, sample)
    newday = lock(_TEL_LOG_LOCK) do
        mkpath(dir)
        open(io -> println(io, line), joinpath(dir, day * ".jsonl"), "a")
        prev = get(_TEL_LOG_DAY, dir, "")
        _TEL_LOG_DAY[dir] = day
        prev != day
    end
    newday && Threads.@spawn _telemetry_tidy!(dir, day)
    return nothing
end

# Compress the days before `today` and remove those past the retention.
function _telemetry_tidy!(dir::AbstractString, today::AbstractString)
    cutoff = Dates.Date(today) - Dates.Day(TELEMETRY_KEEP_DAYS[])
    for f in readdir(dir; join = true)
        m = match(r"^(\d{4}-\d{2}-\d{2})\.jsonl(\.zst)?$", basename(f))
        m === nothing && continue
        d = Dates.Date(m.captures[1])
        if d < cutoff
            rm(f; force = true)
        elseif m.captures[2] === nothing && m.captures[1] != today
            try
                open(f) do src
                    open(f * ".zst", "w") do dst
                        z = ZstdCompressorStream(dst); write(z, src); close(z)
                    end
                end
                rm(f)
            catch e
                @warn "slate: could not compress a telemetry log" file = f exception = e
            end
        end
    end
    return nothing
end

function _telemetry_push!(h, conn_name::AbstractString, sample)
    owner = _worker_conn_owner(h, conn_name)
    if owner === nothing
        # A worker no notebook holds (watched, or parked): relayed under the host and port the
        # host rosters list it by, for the rows and views that show it.
        m = match(r"^slate-(.+)-(\d+)$", String(conn_name))
        m === nothing && return nothing
        frame = try
            string("{\"t\":\"sample\",\"key\":", JSON.json("roster/" * m.captures[1] * ":" * m.captures[2]),
                   ",\"at\":", time(), ",\"stats\":", JSON.json(JSON.json(sample)), "}")
        catch; return nothing; end
        _facts_send(frame)
        return nothing
    end
    nb, side = owner
    try; _telemetry_log!(nb, side, sample); catch e; @debug "slate: telemetry log write failed" exception = e; end
    # A measurement, not a fact: relayed on the facts stream to every page (a notebook's and the home
    # page's alike) under its worker's key, and never kept as part of the facts.
    frame = try
        string("{\"t\":\"sample\",\"key\":", JSON.json("worker/" * nb.id * "/" * String(side)),
               ",\"at\":", time(), ",\"stats\":", JSON.json(JSON.json(sample)), "}")
    catch; return nothing; end
    _facts_send(frame)
    return nothing
end

# What the hub knows about a region's node: whether one is held, on what terms, and the idle policy
# that may end it before its walltime does. Every reader of a worker record gets this same answer —
# the page derives none of it. Empty for the main kernel and for a region with no scheduler, which is
# the one case absence still means something: the question does not apply.
function _region_alloc_facts(side::AbstractString)
    d = Dict{String,Any}()
    isempty(side) && return d
    try
        r = ReportEngine.region_get(side)
        (r === nothing || r.scheduler === :none) && return d
        # THREE states, said out loud, because the page cannot work them out from what is present.
        # Absence used to carry the meaning — no walltime meant no node — and every reader invented
        # its own test for it, which is how the same worker came to read as held in one panel and
        # free in another. `scheduler` says the question applies at all; `held` answers it; and
        # `allocState` says which KIND of held, since a queued request is withdrawn rather than
        # released. All three are local: a granted node is a placement, a queued one is `_region_queued`.
        d["scheduler"] = String(r.scheduler)
        p = ReportEngine.region_placement(r)
        queued = _region_queued(side)
        d["allocState"] = p !== nothing ? "running" : queued ? "pending" : "none"
        # Mirrors `Sweep.settled`: running or queued is something to give back, nothing else is.
        d["held"] = d["allocState"] != "none"
        p === nothing && return d
        # DURATIONS, not instants: the page is a third clock again, and only an age survives the
        # crossing. It anchors these to its own `Date.now()` on receipt and ticks from there.
        # A job with no time limit has no end to count down to, so it reports none.
        isfinite(p.until) && (d["walltimeLeft"] = max(0, round(Int, p.until - time())))
        if r.idle_release > 0
            d["idleRelease"] = r.idle_release
            d["idleWarn"] = r.idle_warn
            d["idleFor"] = round(Int, _region_idle_for(side; reg = r))
        end
    catch
    end
    return d
end

# Worker log line → `{t:"log",side,line}`. The browser appends it only if the popup for that side is open.
function _log_push!(h, conn_name::AbstractString, line::AbstractString)
    owner = _worker_conn_owner(h, conn_name); owner === nothing && return nothing
    nb, side = owner
    frame = try
        string("{\"t\":\"log\",\"side\":", JSON.json(String(side)), ",\"line\":", JSON.json(String(line)), "}")
    catch; return nothing; end
    _ws_broadcast!(nb, frame)
    return nothing
end

# Install the telemetry + log push sinks (ReportEngine → hub → WS). Mirrors the bring-up sink: re-registered
# on every `_hub()` access so a Revise reload re-wires without a full restart. Closures capture the live hub.
function _install_worker_push!(h)
    try; ReportEngine._TELEMETRY_SINK[] = (cn, sample) -> _telemetry_push!(h, cn, sample); catch; end
    try; ReportEngine._LOG_SINK[]       = (cn, line)   -> _log_push!(h, cn, line);         catch; end
    return nothing
end

# ── ssh wants an answer ──────────────────────────────────────────────────────────────────────
# A cluster that refuses keys asks for a password and a second factor. The ssh session hands each
# prompt to `SshAuth`, which parks it until a page answers. Waiting prompts are facts
# (`sshauth/<id>`), so every page — the home page and each notebook, including one opened after the
# prompt was raised — shows the dialog, and answering it anywhere clears it everywhere.

# What each host's login asks for, kept between runs. Learning it again costs a login that fails on
# purpose, and a cluster that issues its second factor with the prompt rather than on the answer
# charges the user a code for that failure — so a hub restart would otherwise mean two codes for the
# first connection to every host. Not secret: it is the text the cluster shows everyone who logs in.
# It does name hosts and accounts, hence 0600.
_ssh_prompts_file() = joinpath(SlateHome.config_home(), "ssh-prompts.json")

function _save_ssh_prompts(prompts)
    f = _ssh_prompts_file()
    mkpath(dirname(f))
    tmp = f * ".tmp"
    open(io -> JSON.print(io, Dict(h => Any[Any[t, e] for (t, e) in v] for (h, v) in prompts)),
         tmp, "w")
    chmod(tmp, 0o600)
    mv(tmp, f; force = true)
    return nothing
end

function _install_sshauth_watch!(h)
    ReportEngine.Sweep.SshTransport.set_prompt_store!(_save_ssh_prompts)
    try
        isfile(_ssh_prompts_file()) &&
            ReportEngine.Sweep.SshTransport.adopt_prompts!(JSON.parsefile(_ssh_prompts_file()))
    catch e
        @debug "kept ssh prompts unreadable; they will be learned again" exception = e
    end
    # How a login ended, to every page — the dialog is showing "working…" and has no other way to
    # learn. Reaches here from this process directly, or from a worker over the prompt relay.
    SshAuth.set_reporter!() do host, ok, err
        msg = "sshauth-result:" * JSON.json(Dict("host" => host, "ok" => ok, "error" => err))
        nbs = lock(h.lock) do; collect(values(h.notebooks)); end
        for nb in nbs
            try; _broadcast(nb, msg); catch; end
        end
        # Signing in is the event a waiting cell was blocked on, so it resumes here rather than
        # asking to be run again — the same recovery a granted node gets. A sweep needs nothing:
        # its card polls, and submission is gated on the session it just got.
        ok || return nothing
        # A wire dropped because this host was signed out is HELD, so that a reactive cascade cannot
        # silently re-dial a worker somebody may have deliberately walked away from. Signing in is
        # not a cascade — it is the explicit act the hold was waiting for — so release the kernels
        # that ride this host's session, or the re-arm below just re-errors on the hold it set.
        for nb in nbs, k in _nb_kernels(nb)
            k isa ReportEngine.GateKernel || continue
            ReportEngine.session_host(k) == String(host) || continue
            try; k.redial_hold = false; catch; end
        end
        for nb in nbs, r in (try; ReportEngine.regions(); catch; (); end)
            String(r.host) == String(host) || continue
            try; _restale_region_cells!(nb, r.name) > 0 && _ensure_runner!(nb); catch; end
        end
        for nb in nbs; try; facts_changed!(); catch; end; end   # pills leave "disconnected" at once
        return nothing
    end
    SshAuth.set_on_change!(facts_changed!)
    return nothing
end

function _ws_calls(stream, nb::LiveNotebook; app::Bool = false)
    if !HTTP.WebSockets.isupgrade(stream.message)
        HTTP.setstatus(stream, 426); HTTP.startwrite(stream); return nothing
    end
    # The hub has checked the page's Origin against its allowed hosts before routing (`_request_allowed`).
    # HTTP's own rule also wants the Origin's scheme and port to be the hub's, which a page served over
    # https by a web server in front of this hub never has.
    HTTP.WebSockets.upgrade(stream; check_origin = _ -> true) do ws
        c = _wsconn(1024)
        c.ws = ws                                # the drain task is a plain function of the connection
        _ws_register!(nb, c)
        collab_socket_person!(c, stream.message; nb = nb.id, live = nb)
        ws_person!(nb, c, stream.message)        # whose page this is, for `slate_caller` and `slate_emit(…; to)`
        # The backlog drain. Only frames that could NOT take the fast path arrive here — a burst, or a
        # client slow enough to have a queue. It takes the same lock as the fast path (a WS cannot
        # interleave sends) and empties everything currently queued before parking again, so a backlog
        # costs one wake rather than one per frame.
        # `@async`, which makes this STICKY to the thread that accepted the upgrade — deliberately NOT
        # the interactive thread the poller runs on, and deliberately not `@spawn`.
        #
        # Not interactive: that pool has one thread, and the poller does real per-message work on it
        # — routing, JSON encoding, dispatching recomputes. Sharing it would put every socket's writes
        # behind whatever the poller is doing, which for an audio stream is the one queue that must
        # not stall. A second interactive thread would separate them and costs three times the CPU.
        #
        # Not `@spawn`: a sticky task lives on its own thread's queue and never enters the multiqueue,
        # so waking it costs no scan. That is the cheap half of what the pool change bought, and it is
        # available here without giving up the isolation.
        writer = @async try; _ws_drain!(c); catch; end
        try; _ws_send!(c, string("{\"t\":\"health\",\"data\":", JSON.json(_health_json(nb)), "}")); catch; end   # initial health snapshot
        # Binary buffers a `slateCall` sends ride as native binary WS frames (first byte 0x01) that arrive
        # BEFORE their JSON call — accumulate them per call id here, then hand them to the dispatch when the
        # call arrives. Keyed by call id, so concurrent calls never mix buffers.
        upbuf = Dict{String,Vector{Vector{UInt8}}}()
        try
            for raw in ws
                if raw isa AbstractVector{UInt8} && !isempty(raw) && raw[1] == 0x01   # a binary buffer frame
                    dec = try; _decode_uplink_frame(raw); catch; nothing; end
                    dec === nothing && continue
                    id, i, n, bytes = dec
                    slots = get!(upbuf, id, Vector{Vector{UInt8}}(undef, n))
                    (length(slots) == n && 1 <= i + 1 <= n) && (slots[i + 1] = bytes)
                    continue
                end
                req = try; JSON.parse(raw isa String ? raw : String(raw)); catch; nothing; end
                (req isa AbstractDict) || continue
                if !app && get(req, "t", "") == "room"   # the page is in the notebook's room, or has left it (collab.jl)
                    page = string(get(req, "page", ""))
                    isempty(page) && continue
                    if get(req, "in", false) === true
                        now = collab_page_in!(nb, c, page)
                        _ws_send!(c, JSON.json(Dict("t" => "carrier", "page" => now.page, "pages" => now.pages)))
                        collab_hosted() && collab_hosted_join!(nb)   # a hosted hub is in the room too, as the project's server
                    else
                        collab_page_out!(nb, page)
                    end
                    continue
                end
                cid = get(req, "id", nothing)
                cid === nothing && continue      # no id ⇒ not a call
                ch = string(get(req, "channel", "")); args = get(req, "args", nothing)
                nbuf = get(req, "nbuf", 0)
                bufs = pop!(upbuf, string(cid), Vector{UInt8}[])   # buffers this call announced (empty if none)
                # Drop a call whose buffers didn't all arrive (undef slots) rather than dispatch a partial one.
                bufs = (nbuf isa Real && nbuf > 0 && length(bufs) == nbuf && all(isassigned(bufs, j) for j in 1:nbuf)) ?
                       bufs : Vector{UInt8}[]
                args = app ? _app_channel_args(ch, args) : args
                if app && !_app_channel_allowed(ch)
                    _ws_send!(c, JSON.json(Dict{String,Any}("t" => "reply", "id" => cid, "ok" => false,
                        "error" => "this control is not served in app mode")))
                    continue
                end
                @async begin
                    reply = _do_slate_call(nb, ch, args, string(cid); buffers = bufs, caller = ws_person_of(c))
                    reply["id"] = cid; reply["t"] = "reply"
                    payload = try
                        JSON.json(reply)
                    catch e    # non-JSON-serializable handler result → a clean error, not a client-side timeout
                        JSON.json(Dict{String,Any}("t" => "reply", "id" => cid, "ok" => false,
                            "error" => "result not JSON-serializable: " * first(sprint(showerror, e), 160)))
                    end
                    _ws_send!(c, payload)
                end
            end
        finally
            _ws_unregister!(nb, c)
            collab_conn_closed!(nb, c)           # its page, if in the room, is no longer
            collab_socket_gone!(c)
            ws_person_gone!(nb, c)
            close(c.out)                         # ends the writer task
            _ws_release_pending!(c)              # what it still held will not be sent
        end
    end
    return nothing
end

# A REMOTE provision streams raw `Pkg.instantiate()`/`Pkg.precompile()` output through here. Runs the
# SAME classifier the local worker uses, so the remote banner reads a structured "Precompiling k/N · Makie"
# headline instead of dumping resolver churn (`[hash] + Pkg v…`). Provisions are serialized in practice
# (one hydrating notebook at a time), so a single module-global tracker suffices; it resets on a terminal
# phase or when a fresh instantiate's `Updating` follows a precompile run.
const _REMOTE_PREP = Ref{Any}(nothing)   # (tracker, last-touch-time) | nothing
function _remote_prep_tracker(::AbstractString)
    prev = _REMOTE_PREP[]
    # A fresh run when: nothing yet; the previous run finished/errored (every provision path ends with an
    # `@@SLATE_PREP done` marker → phase "done"); or a long idle gap (an error-aborted provision leaves the
    # tracker mid-precompile — a later provision must not resume its counts). The gap is generous so a single
    # slow package (Makie can compile for minutes with no output) never false-resets mid-run.
    fresh = prev === nothing || prev[1].phase in ("done", "error") || (time() - prev[2] > 300)
    tr = fresh ? ReportEngine.PrepareTracker(time()) : prev[1]
    _REMOTE_PREP[] = (tr, time())
    return tr
end

# Push one remote bring-up line to every HYDRATING notebook's browser: the raw line as `bringup:` (the
# banner's collapsible detail log) AND, when it advances the classifier, a structured `prepare:` headline.
# Runs on the provisioner's thread, so it stays cheap and swallows errors — losing a line never disrupts a
# bring-up.
function _bringup_broadcast(h, line::AbstractString)
    s = strip(String(line)); isempty(s) && return nothing
    prepmsg = try
        tr = _remote_prep_tracker(s)
        (ReportEngine.prepare_feed!(tr, s) && ReportEngine.prepare_active(tr)) ?
            "prepare:" * ReportEngine.prepare_json(tr) : nothing
    catch; nothing; end
    # `@@SLATE_PREP …` control markers drive the structured banner ONLY — keep them out of the raw build log.
    raw = startswith(s, "@@SLATE_PREP") ? nothing : "bringup:" * first(s, 200)
    nbs = try; lock(h.lock) do; collect(values(h.notebooks)); end; catch; return nothing; end
    for nb in nbs
        # Was: hydrating notebooks only. That made a REGION's bring-up silent — and a region cold
        # start installs the notebook's whole environment on the far side, which is minutes of real
        # work behind the word "starting". The narration exists; it was being filtered out of the
        # one place that needed it most. A notebook with no bring-up in flight simply gets nothing.
        raw === nothing || (try; _broadcast(nb, raw); catch; end)
        prepmsg === nothing || (try; _broadcast(nb, prepmsg); catch; end)
    end
    return nothing
end

"""
    start_hub(; host = "127.0.0.1", port = 8765, app = false, appdefaults = Dict()) -> Hub

Start one HTTP server that hosts many notebooks, and return the `Hub`. Notebooks are added and
removed while it runs with [`open_notebook!`](@ref) and [`close_notebook!`](@ref); [`stop_hub`](@ref)
shuts it down. This is the layer the `slate` app itself runs on — reach for it when you are embedding
Slate in your own script rather than opening a single notebook with [`serve_notebook`](@ref).

`host` defaults to loopback, so the hub is reachable only from this machine; bind `"0.0.0.0"` to
serve a network. On Linux a loopback connection is served only when it comes from the account
running the hub (see `_peer_is_owner`), which keeps other users of a shared machine out. **There is
no authentication for network peers** — on a non-loopback bind, whatever can reach the port can
drive every notebook on it.

`app = true` serves in application mode: prose, results, figures and live controls, with the
authoring routes refused server-side rather than merely hidden. `appdefaults` (build it with
[`app_defaults`](@ref)) sets what a visitor sees before choosing for themselves.
"""
function start_hub(; host = "127.0.0.1", port = 8765, app::Bool = false,
                   workbook::Bool = false,
                   appdefaults::AbstractDict = Dict{String,Any}())
    # A workbook is an app whose `editable` cells a reader may rewrite, so it can't be served by a
    # hub that isn't otherwise locked down: without `app` the whole authoring API is already open and
    # the flag would only be misleading.
    workbook && !app && throw(ArgumentError("start_hub: workbook=true requires app=true"))
    # Stamp the payload SHA the running hub code was loaded from — `_hub_src_stale()` compares the live
    # on-disk SHA to this to flag "Slate src changed since this server started; restart to apply".
    _HUB_START_SHA[] = try; ReportEngine._src_sha(); catch; ""; end
    # Function-body edits land without a restart when Revise is reachable and this is a checkout.
    # No-op otherwise (an app, a depot install, no Revise) — see `_start_revise!`.
    app || (try; _start_revise!(); catch e; @debug "Revise setup failed" exception = e; end)
    app || collab_follow_sockets!()                 # a hosted hub asks again about its open page sockets
    _HUB_STARTED[] = time()                  # `/status` reports uptime from here
    _APP_PROCESS[] = app                     # process-wide app flag, for the paths with no hub in hand
    # Creating a blank notebook for a path that HAS history is the signature of a file that was
    # deleted out from under us. Report it rather than handing back an empty document that then
    # saves with a fresh docid and detaches from its own history. Installed here because the
    # history store is a server-layer concern; ReportEngine only knows it is about to create a file.
    ReportEngine._NB_MISSING_HOOK[] = function (p::String)
        n = try; length(SlateHistory.entries(SlateHistory.Doc(p))); catch; 0; end
        n == 0 && return nothing
        @warn """
              Creating a BLANK notebook at a path that already has history — the file is missing, \
              not new. $n recorded revision(s) exist and still hold its content; the blank about to \
              be written will save under a NEW docid and stop being connected to them.
              """ path = p revisions = n recover = "KaimonSlate.NotebookServer.SlateHistory"
        return nothing
    end
    try; SlateHistory.migrate_once!(); catch e   # one-time: compact legacy history logs + compress objects
        @warn "KaimonSlate: history migration failed" exception = (e, catch_backtrace())
    end
    h = Hub(Dict{String,LiveNotebook}(), nothing, host, port, ReentrantLock(),
            app, workbook, Dict{String,Any}(String(k) => v for (k, v) in appdefaults))
    # Surface a remote worker's live bring-up output (streamed instantiate/precompile) in the browser
    # hydrating banner, not just remote.log — the provisioner narrates each line through this sink hook.
    try; ReportEngine._BRINGUP_SINK[] = line -> _bringup_broadcast(h, line); catch; end
    _register_diag_gauges!(h)  # what the hub KEEPS — watched for unbounded growth (SlateDiag)
    _install_worker_push!(h)   # worker telemetry + log → per-page WebSocket push (no browser polling)
    # Claim the port HERE, before `HTTP.listen!` spawns the accept loop and returns. A port that is
    # already taken fails inside that task, and HTTP's own startup check races it — so `start_hub`
    # hands back a hub that looks started while nothing is listening, and every call into it blocks
    # with no error anywhere. Binding first makes a taken port an error from the caller that asked
    # for it. (Closed immediately: this is a probe, and `listen!` does the real bind.)
    try
        close(Sockets.listen(Sockets.getaddrinfo(String(host)), Int(port)))
    catch e
        error("KaimonSlate: cannot start a hub on $host:$port — $(sprint(showerror, e)). " *
              "Another hub or process is already using that port.")
    end
    _install_sshauth_watch!(h) # a cluster asking for a password / second factor → a dialog in the notebook
    _install_session_drop!(h)  # a session going away drops the worker wires it was carrying, at once
    _install_facts!(h)         # the one description of the hub's state every page renders from
    # A forked env behind its project is re-resolved before a worker starts in it (see `_refresh_fork_env!`).
    ReportEngine.FORK_REFRESH[] = (k, report) ->
        _refresh_fork_env!(k.envdir, k.parent, get(report.meta, "env", Dict{String,Any}[]))
    # Every vendored file of the pinned versions, fetched and checked in the background (server_vendor.jl)
    Threads.@spawn try; _vendor_warm!(); catch e; @debug "vendor warm failed" exception = e; end
    routed = _make_router(h)
    # Instrumentation sits on the request path permanently and costs a `Ref` read when off. Wrapping
    # the ROUTER rather than the dispatcher below on purpose: the raw-stream handlers (SSE, the
    # WebSocket) are long-lived, and timing a connection that stays open for an hour would say
    # nothing useful about a route.
    # Anything that changes the hub is a request that is not a GET, so after each one the facts are
    # refreshed: whatever it changed reaches every page, without each route having to say what that
    # was. A refresh that finds nothing changed sends nothing.
    routed_ = routed
    routed = req -> (r = routed_(req); req.method == "GET" || facts_changed!(); r)
    handle = HTTP.streamhandler(function (req)
        SlateDiag.diag_enabled() || return routed(req)
        t0 = time_ns(); b0 = Base.gc_bytes(); ok = true
        try
            r = routed(req)
            ok = !(r isa HTTP.Response) || r.status < 400
            return r
        catch
            ok = false; rethrow()
        finally
            SlateDiag.diag_record!(SlateDiag.diag_key(req.method, req.target),
                                   time_ns() - t0, Base.gc_bytes() - b0, ok)
        end
    end)
    server = HTTP.listen!(host, port) do stream::HTTP.Stream
        # Reject another account's connection, and cross-origin / rebinding requests, before ANY
        # handler (router, SSE, WebSocket) runs. An app is served to whoever visits; its own
        # lockdown below is what protects it.
        if !h.app && !_peer_is_owner(stream)
            HTTP.setstatus(stream, 403)
            HTTP.setheader(stream, "Content-Type" => "text/plain; charset=utf-8")
            HTTP.startwrite(stream)
            write(stream, "This Slate hub belongs to another account on this machine.\n")
            return
        end
        if !_request_allowed(h, stream.message)
            HTTP.setstatus(stream, 403); HTTP.startwrite(stream); return
        end
        # Between requests, never inside one: a revision that lands mid-eval leaves a half-updated
        # method table. Free when nothing changed (one atomic read).
        _apply_pending_revise!()
        target = stream.message.target
        # App mode's lockdown sits HERE rather than in the router because several endpoints — the SSE
        # streams, the per-page WebSocket, the publish/site-publish handlers — are dispatched below on
        # the raw stream and never reach a route table at all. A gate the router owned would leave
        # exactly those open, and `publish` is not something an app's visitor should be able to reach.
        if h.app && !_app_route_allowed(stream.message.method, target; workbook = h.workbook)
            r = _app_denied(target)
            HTTP.setstatus(stream, 403)
            for (k, v) in r.headers; HTTP.setheader(stream, k => v); end
            HTTP.startwrite(stream); write(stream, r.body); return
        end
        target == "/api/facts/events" && return _sse_facts(stream)
        m = match(_EVENTS_RE, target)
        if m !== nothing
            nb = lock(h.lock) do; get(h.notebooks, m.captures[1], nothing); end
            nb === nothing && (nb = _reopen_persisted!(h, m.captures[1]))   # re-register after a restart
            nb === nothing ? (HTTP.setstatus(stream, 404); HTTP.startwrite(stream)) : _sse(stream, nb)
        elseif (mw = match(_WS_RE, target)) !== nothing        # per-page WebSocket — JS→Julia calls
            nb = lock(h.lock) do; get(h.notebooks, mw.captures[1], nothing); end
            nb === nothing && (nb = _reopen_persisted!(h, mw.captures[1]))
            nb === nothing ? (HTTP.setstatus(stream, 404); HTTP.startwrite(stream)) : _ws_calls(stream, nb; app = h.app)
        elseif startswith(target, "/api/import-standalone")   # long-lived SSE; raw Stream, not router
            _sse_import(stream, h)
        elseif startswith(target, "/api/preflight-stream")     # streamed remote preflight (step-by-step)
            _sse_preflight(stream, h)
        elseif occursin(_PUBLISH_RE, target)                  # multi-target publish; per-target SSE progress
            _sse_publish(stream, h)
        elseif occursin(_SITE_PUBLISH_RE, target)             # build notebook into a site + sync all destinations
            _sse_site_publish(stream, h)
        elseif occursin(_SITE_SYNC_RE, target)                # re-sync a site's build to all destinations
            _sse_site_sync(stream, h)
        else
            t0 = time()
            # HTTP.jl answers a throwing handler with a bare 500 and logs nothing, so a broken route
            # is invisible from both ends. Log the exception with its stack, and tell the browser
            # which route it was.
            try
                handle(stream)
            catch e
                # Only OUR failures are worth a stack trace. If the stream is no longer writable the
                # client went away mid-response — there is nothing to report and nowhere to send it.
                if iswritable(stream)
                    @error "Kaimon Slate: request handler failed" method = stream.message.method target exception = (e, catch_backtrace())
                    HTTP.setstatus(stream, 500)
                    HTTP.setheader(stream, "Content-Type" => "text/plain; charset=utf-8")
                    HTTP.startwrite(stream)
                    write(stream, "Kaimon Slate: $(stream.message.method) $target failed — " *
                                  first(sprint(showerror, e), 400) * "\nThe hub log has the stack trace.")
                end
            end
            dt = time() - t0      # includes the body WRITE — surfaces slow transfers, not just slow compute
            # An `/ext-assets/` miss is held on purpose while the notebook can still declare the package.
            dt > 1.0 && !startswith(target, "/ext-assets/") &&
                @warn "Kaimon Slate: slow request" target round_ms = round(Int, dt * 1000)
        end
    end
    h.server = server
    _ensure_run_supervisor!(h)   # eval-level self-healing: reconcile orphaned RUNNING cells every 5s
    # Stamp the running version into the hub log's first line. A report arrives as a log excerpt far
    # more often than as a screenshot, and "which Slate is this?" was previously unanswerable from
    # one — including for the operator of an exported app, who is often not its author.
    @info "Kaimon Slate hub" url = _hub_url(h) version = try; string(pkgversion(@__MODULE__)); catch; "?"; end
    return h
end

"""
    open_notebook!(hub, path) -> id

Load the notebook at `path` into the hub (reusing the existing entry if already
open) and start its file watcher. Returns the hub id (its `/n/<id>` route).
"""
function open_notebook!(h::Hub, path::AbstractString; threads::AbstractString = "", runon::AbstractString = "",
                        autorun::Bool = true, inactive::Bool = false, update::Bool = false)
    file = abspath(path)
    id = lock(h.lock) do
        for nb in values(h.notebooks)
            abspath(nb.path) == file && return nb.id
        end
        id = _unique_id(h, file)
        nb = load_notebook(file; id = id, threads = threads, runon = runon, autorun = autorun, inactive = inactive, update = update)
        h.notebooks[id] = nb
        _reattach_agents!(nb)
        _start_watcher!(nb)
        return id
    end
    _persist_registry!(h)        # remember id→path so a restart can lazily re-open it
    nb = lock(h.lock) do; get(h.notebooks, id, nothing); end
    nb === nothing || _ensure_docid!(nb)     # silent lazy upgrade: stamp the stable `docid` if the file has none
    # Findings the FILE brought with it. After the docid, because the local store is keyed by it —
    # adopting first would file them under the wrong document.
    nb === nothing || (try; adopt_findings!(nb); catch e; @debug "slate: findings not adopted" exception = e; end)
    return id
end

# Per-notebook state that lives in module globals keyed by the notebook's id. An id is REUSED when the
# same file (or another with the same name) opens again, so all of it goes with the notebook:
#   - the ▶ force markers of cells still waiting would make the reopen look like a run someone asked
#     for, and its region cells would request their nodes (`_FORCE_RUN`, under `nb.lock`);
#   - session-state digests describe reactive values the reopened notebook no longer has (`_STATE_DIGESTS`);
#   - undo/redo labels would name actions the new, empty undo stack does not hold;
#   - cell timings, health and the liveness cache describe the closed notebook's runs.
# The generation counters (`_MAIN_GEN`, `_WORKER_GEN`) stay: they only grow, so a task left over from
# the closed notebook can never match the reopened one's generation.
function _forget_notebook_state!(nb::LiveNotebook)
    id = nb.id
    lock(nb.lock) do; delete!(_FORCE_RUN, id); end
    ReportEngine.forget_state_writes!(id)
    lock(_LBL_LOCK) do; delete!(_UNDO_LBL, id); delete!(_REDO_LBL, id); end
    lock(_CELL_STATS_LOCK) do; delete!(_CELL_STATS, id); end
    lock(_WD_LOCK) do
        delete!(_NB_HEALTH, id); delete!(_LAST_RUNNING, id)
        filter!(kv -> kv[1][1] != id, _UNHELD_RUNS)
    end
    lock(_REGION_LOCK) do; filter!(kv -> kv[1][1] != id, _SETUP_FAILED); end
    delete!(_AGENT_TURN, id)
    return nothing
end

# An overflow file a remote worker wrote: find the cell whose output names it and the kernel that ran
# that cell, copy the bytes here, and serve the copy from then on. Only a kernel that is already running
# is asked; an old output is not a reason to start one. The name is a hash of the contents, so the copy
# never goes stale.
function _fetch_overflow!(h::Hub, id::AbstractString, name::AbstractString)
    nb = lock(h.lock) do; get(h.notebooks, String(id), nothing); end
    nb === nothing && return nothing
    cell = findfirst(c -> c.output !== nothing &&
                          any(e -> basename(String(_ovget(e, :path, ""))) == name, c.output.overflow), nb.report.cells)
    cell === nothing && return nothing
    side = _cell_side(nb, nb.report.cells[cell])
    k = isempty(side) ? nb.kernel : lock(() -> get(_REGION_KERNELS, (nb.id, side), nothing), _REGION_LOCK)
    k === nothing && return nothing
    bytes = ReportEngine.get_overflow_file(k, nb.report, name)
    bytes === nothing && return nothing
    local_path = joinpath(ReportEngine._overflow_dir(), String(name))
    try; write(local_path, bytes); catch; return nothing; end
    _outfile_put!(id, name, local_path)
    return local_path
end

# A project markdown file as HTML, `(status, body)`. Rendered like a markdown cell, with relative image and
# media paths resolved against the folder the file sits in.
function _md_file_html(nb::LiveNotebook, rel::AbstractString)
    ap = _safe_proj_path(_proj_root(nb), rel)
    isempty(ap) && return (400, "bad or out-of-project path")
    isfile(ap) || return (404, "no such file")
    filesize(ap) > _TREE_TEXT_MAX && return (413, "file too large to preview")
    bytes = read(ap)
    isvalid(String, bytes) || return (415, "not a text file (invalid UTF-8)")
    dir = dirname(replace(String(rel), '\\' => '/'))
    return (200, markdown_html(_local_media(String(bytes), nb.id, _proj_root(nb); dir = dir)))
end

"Remove a notebook from the hub: drain its SSE connections and drop it."
function close_notebook!(h::Hub, id::AbstractString)
    # Remove from the hub under `h.lock` (so no new request routes to it), then tear the kernel down
    # OUTSIDE the lock — `shutdown!`/`_teardown_region!` are blocking worker round-trips and must not run
    # while `h.lock` is held (the teardown-deadlock hazard). Only this call touches the removed `nb`.
    nb = lock(h.lock) do
        n = get(h.notebooks, id, nothing)
        n === nothing && return nothing
        delete!(h.notebooks, id)
        return n
    end
    nb === nothing && return false
    nb.closed = true                       # background work for it stops creating things from here on
    # Tell open tabs the close is DELIBERATE before draining their SSE. Without this the client's
    # disconnect recovery reads the ensuing 404 as a crashed server and re-opens the notebook by path —
    # respawning it seconds after every close. The queued message still reaches each tab: a closed
    # Channel drains its buffered items first.
    _broadcast(nb, "closed:hub")
    try; _save_preview!(nb; force = true); catch; end   # final rendered state → next reopen's interim preview
    _close_listeners(nb)
    _stop_live_rerender!(nb)               # end this notebook's live-re-render debouncer task
    _stop_watchers!(nb)                    # end its file/@asset watchers, heartbeat and history net
    _close_agent!(nb)
    try; collab_hub_leave!(nb); catch; end   # its hub leaves the notebook's room (collab_hub.jl)
    _unwire_callbacks!(nb)
    # Signal any in-flight runner to stop — its `Threads.@spawn` task isn't otherwise interruptible, and a
    # reopen of this same path reuses this exact id, so an orphaned runner would block the reopened notebook.
    if lock(_RUNNER_LOCK) do; get(_RUNNERS, id, false); end
        ReportEngine._rlog("slate: closing $(id) with its runner still draining — signalling it to stop")
        lock(_RUNNER_LOCK) do; _RUNNER_CANCEL[id] = true; end
    end
    _forget_notebook_state!(nb)
    _interrupt_inflight!(nb)               # stop an in-flight eval so `shutdown!` doesn't block behind it
    # Before the region detaches: a warm worker outlives this notebook, and a live debug
    # session leaves its interpreter scoped to our modules for whoever adopts it next.
    try; stop_debug!(nb; serialize = false, force = true); catch; end
    forget_debug!(id); forget_specialists!(id); forget_findings!(id); forget_profiles!(id)   # ids are reused when the file reopens
    # Not waiting on a worker still starting: it is ended when it is up (`shutdown!`).
    try; shutdown!(nb.kernel; wait = false); catch; end
    _teardown_region!(nb; wait = false)    # detach — a remote region idles warm like the main kernel
    lock(_EVAL_MUTEX_LOCK) do; delete!(_EVAL_MUTEX, id); end
    lock(_PULL_LOCKS_LOCK) do; delete!(_PULL_LOCKS, id); delete!(_ROUTE_PULLED_AT, id); end
    _persist_registry!(h)                  # forget an explicitly-closed nb so a restart won't re-open it
    return true
end

"Stop the hub: drain every notebook's SSE connections, then close the server."
function stop_hub(h::Hub)
    _FACTS_HUB[] === h && (_FACTS_HUB[] = nothing)   # its facts tick ends with it
    # Snapshot + clear the notebooks under `h.lock`, then tear each down OFF the lock (blocking worker
    # round-trips must not run while `h.lock` is held — this is the outer half of the teardown deadlock).
    nbs = lock(h.lock) do
        v = collect(values(h.notebooks))
        empty!(h.notebooks)
        v
    end
    for nb in nbs
        nb.closed = true
        _close_listeners(nb); _stop_live_rerender!(nb); _stop_watchers!(nb); _unwire_callbacks!(nb)
        _interrupt_inflight!(nb)
        try; stop_debug!(nb; serialize = false, force = true); catch; end
        try; shutdown!(nb.kernel; wait = false); catch; end
        _teardown_region!(nb; wait = false)
    end
    try; ReportEngine.term_pending_exits!(); catch; end   # the reaper stops with the supervisor below
    _stop_run_supervisor!()          # its closure holds THIS hub — see `_ensure_run_supervisor!`
    h.server === nothing || close(h.server)
    return nothing
end

