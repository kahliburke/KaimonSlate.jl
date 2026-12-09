"""
    KaimonSlate

A warm-session, **reactive** Julia notebook served as a live browser UI — packaged
as a Kaimon extension.

Cells evaluate in isolated modules; edits and `@bind` widgets drive *pruned*
reactive recompute; Makie/MIME figures and interactive ECharts render inline; the
source round-trips to a plain `.jl` file so the agent and the browser share one
source of truth.

It runs **out-of-process on HTTP 2.0**, independent of Kaimon core's HTTP version —
the two talk over the Gate (ZMQ), never a shared HTTP stack.

Standalone use:

```julia
using KaimonSlate
serve_notebook("notebook.jl"; port = 8765)   # blocks
```

As a Kaimon extension, `create_tools` exposes `slate.open` / `slate.list` /
`slate.close` to the agent, and Kaimon manages the subprocess lifecycle.
"""
module KaimonSlate
# Base.expanduser is a no-op on Windows; this defines a working one for this module.
include(joinpath(@__DIR__, "expanduser_fix.jl"))


import JSON
import Dates   # when the embedded Kaimon host started, in its log
import SHA     # the hub's fallback ports, fixed per account
import Random  # the embedded Kaimon host's API key, from the OS random source
import TOML    # the specialist roles defined outside the code (`<config>/specialists.toml`)

# In dependency order; each depends on nothing but what precedes it. SlateHome is first because
# every other module resolves its paths through it.
include("slatediag.jl") # module SlateDiag — switchable request/alloc/registry instrumentation
include("slate_home.jl") # module SlateHome — KaimonSlate's own XDG config/data/cache homes
include("sshauth.jl")   # module SshAuth — ssh prompts (password / second factor) ↔ the notebook
include("sshtransport.jl") # module SshTransport — the libssh2 session every remote command rides
include("engine.jl")    # module ReportEngine (+ eval / deps / bind / echarts)
include("render.jl")    # module ReportRender
include("effectstore.jl") # module EffectStore — durable per-cell declared-effect records (sibling of MemoStore)
include("ledger.jl")    # module PublishLedger — the publish ledger + LedgerStore backends
include("server.jl")    # module NotebookServer (uses ..ReportEngine, ..ReportRender, ..SlateHome)

using .ReportEngine
using .ReportRender
using .NotebookServer: serve_notebook, start_server, LiveNotebook,
                      Hub, start_hub, open_notebook!, close_notebook!, stop_hub, set_run_on!,
                      find_live, notebook_digest,
                      agent_add_cell!, agent_edit_cell!, agent_run!, agent_delete_cell!, agent_delete_cells!, agent_rename_cell!, agent_scratch_eval!, agent_scratch_eval_bg!, scratch_check, agent_surface_controls!,
                      acquire_floor!, release_floor!, floor_status,
                      index_docs!, search_docs, cell_image, cell_image_fresh, cell_inspect, diag_report,
                      request_live_eval, export_standalone, export_pdf, expand,
    export_app, app_defaults, export_doc_bundle, render_doc_bundle_inprocess,
    doc_bundle_key, doc_bundle_inputs

export serve_notebook, LiveNotebook, expand, standalone!, register_extension
export export_app, app_defaults
export export_doc_bundle, render_doc_bundle, doc_bundle_key, doc_bundle_inputs

# ── Auto-registration as a Kaimon extension ───────────────────────────────────
# The intended path is zero-setup: install KaimonSlate, and if Kaimon is present on
# this machine it registers itself in Kaimon's extension list — then the user just
# launches Kaimon and opens the browser. No hand-editing of config, no manual
# `serve_notebook`. Detection is simply "Kaimon's config dir exists".

# Kaimon's config dir. A byte-for-byte mirror of Kaimon's own `kaimon_config_dir()`: `%APPDATA%\Kaimon`
# on Windows, `~/.config/kaimon` (respecting `XDG_CONFIG_HOME`) elsewhere. Kaimon's resolver checks OS
# FIRST and never consults `XDG_CONFIG_HOME` on Windows — so this must match that order exactly, not
# give `XDG_CONFIG_HOME` cross-platform precedence, or a Windows user who happens to have that var set
# (common with Git Bash/MSYS2/Cygwin) would have KaimonSlate look in the wrong place again. A function
# (not a const) so it re-reads ENV.
function _kaimon_dir()
    Sys.iswindows() &&
        return joinpath(get(ENV, "APPDATA", joinpath(homedir(), "AppData", "Roaming")), "Kaimon")
    return joinpath(get(ENV, "XDG_CONFIG_HOME", joinpath(homedir(), ".config")), "kaimon")
end

# Is `path` a KaimonSlate package checkout? Used to dedup extension entries by IDENTITY rather than
# by exact path, so a second checkout / git worktree / packaged copy doesn't add a duplicate hub.
function _is_slate_project(path::AbstractString)
    isempty(path) && return false
    f = joinpath(path, "Project.toml")
    isfile(f) || return false
    return occursin(r"(?m)^\s*name\s*=\s*\"KaimonSlate\"", read(f, String))
end

# Is `path` a Pkg-managed copy of this package — `<depot>/packages/KaimonSlate/<slug>`? The slug is
# derived from a version's tree hash, so a Pkg-installed KaimonSlate lands in a DIFFERENT directory
# on every upgrade. Matching on the depot layout is what separates "an install that moved" from "a
# second checkout the user is deliberately working in".
function _is_depot_copy(path::AbstractString)
    isempty(path) && return false
    p = normpath(abspath(String(path)))
    parent = basename(dirname(p))
    return parent == "KaimonSlate" && basename(dirname(dirname(p))) == "packages"
end

# Should the registered entry at `old` be replaced by the running package at `new`? Only where the
# answer is unambiguous, because the identity-dedup this feeds is deliberate — a git worktree must
# not be able to hijack the registration just by being loaded.
#
#   1. `old` is gone, or is no longer a KaimonSlate project. Nothing to protect; re-point.
#   2. Both are depot copies under different slugs. An upgrade moved the install, and the entry still
#      names the version that was replaced — which is worse than a dead path, because the old slug
#      usually still EXISTS (Pkg keeps it until a `gc`), so Kaimon goes on loading the OLD Slate with
#      nothing on screen to say the update did not take effect.
#
# Two genuine checkouts fall through to neither and are left alone.
function _stale_registration(old::AbstractString, new::AbstractString)
    _is_slate_project(old) || return true
    normpath(abspath(String(old))) == normpath(abspath(String(new))) && return false
    return _is_depot_copy(old) && _is_depot_copy(new)
end

"""
    register_extension(; auto_start=true, enabled=true, force=false, project_path=pkgdir(KaimonSlate)) -> Bool

Add this package to Kaimon's extension registry (`extensions.json` in Kaimon's config dir —
`%APPDATA%\\Kaimon` on Windows, `~/.config/kaimon` elsewhere) so Kaimon
loads the `slate.*` tools automatically — no hand-wiring. **Idempotent**: returns `false`
(nothing written) if Kaimon isn't installed here or the entry already exists, and `true` when an
entry is added. Registration is consented: the `slate` app prompts on first run (see app.jl), and
loads only self-register when spawned AS the extension (see `__init__`). Call it explicitly to
(re)register a specific `project_path` or to flip `auto_start`.
"""
function register_extension(; auto_start::Bool = true, enabled::Bool = true, force::Bool = false,
                            announce::Bool = true, project_path = pkgdir(@__MODULE__))
    kdir = _kaimon_dir()
    isdir(kdir) || return false                              # Kaimon not installed / no config dir here
    project_path === nothing && return false                 # can't locate ourselves (unusual)
    path = abspath(String(project_path))
    file = joinpath(kdir, "extensions.json")
    # Fail closed: a corrupt extensions.json must NOT read as empty — the identity-dedup below would then
    # see no existing entry and append a DUPLICATE hub registration (multiple hubs fighting over ports).
    # Only a MISSING file means "no registrations yet".
    data = if isfile(file)
        try
            JSON.parsefile(file)
        catch e
            @warn "KaimonSlate: extensions.json won't parse — aborting registration (fix or remove the file, then re-run register_extension)" file exception = (e, catch_backtrace())
            return false
        end
    else
        Dict{String,Any}()
    end
    exts = get(data, "extensions", nothing)
    exts isa AbstractVector || (exts = Any[])
    # Dedup by IDENTITY, not exact path: if a KaimonSlate is already registered (from any checkout,
    # git worktree, or the packaged install), don't add another — multiple entries spawn multiple
    # hubs that fight over ports. Just working in a worktree must not pollute the config. `force=true`
    # re-points to a specific checkout (drops other KaimonSlate entries first).
    # Any entry naming THIS package, live or stale. `_is_slate_project` alone can't see a registration
    # left behind by an upgrade: a Pkg install moves to a new `<slug>` directory each version, and the
    # old one usually still exists, so it still reads as a valid Slate project.
    slate_idx = findall(exts) do e
        e isa AbstractDict || return false
        p = String(get(e, "project_path", ""))
        _is_slate_project(p) || _is_depot_copy(p)            # `||`: a gc'd slug is a dead path, still ours
    end
    if !isempty(slate_idx)
        # Repair a registration the running package has outgrown — an install that moved, or a path
        # that no longer resolves. Anything else (a second checkout, a worktree) is left as it is:
        # merely loading from one must not repoint the config away from the user's chosen install.
        stale = all(i -> _stale_registration(String(get(exts[i], "project_path", "")), path), slate_idx)
        if !force && !stale
            return false                                     # a live, different registration — leave it be
        end
        if !force
            was = [String(get(exts[i], "project_path", "")) for i in slate_idx]
            @info "KaimonSlate: the registered extension path is stale (an update moved it) — re-pointing" from = was to = path
        end
        deleteat!(exts, slate_idx)                           # replace whatever was there
    end
    push!(exts, Dict("project_path" => path, "enabled" => enabled, "auto_start" => auto_start))
    data["extensions"] = exts
    write(file, JSON.json(data, 2))
    # `announce=false` for a repair, which says something different and would otherwise claim a
    # first-time registration the user has already made (see `repair_registration!`).
    announce &&
        @info "Registered KaimonSlate as a Kaimon extension — launch Kaimon and open the browser." file
    return true
end

# Auto-register on load ONLY when this process was spawned BY Kaimon as the extension
# (KAIMON_EXTENSION set — a no-op then, since being spawned proves the entry exists). Everything
# else goes through the `slate` app's consent prompt (app.jl): a bare `using KaimonSlate` never
# touches Kaimon's config, and a REMOVED extension entry stays removed (the app re-asks; nothing
# silently re-registers — even after a previous Yes). Best-effort and idempotent — never breaks
# loading; opt out with `ENV["KAIMONSLATE_NO_AUTOREGISTER"] = "1"`.
function __init__()
    # Re-register the built-in widget kinds' value lifecycle (coerce/reconcile/wrap).
    # widgets.jl also calls this at module load, which is what the WORKER relies on — but that call
    # runs during PRECOMPILATION here, and it mutates a dict owned by SlateExtensionsBase, so the
    # registrations do not survive into the loaded image: `widget_kinds()` came back empty in a
    # fresh process. Every hook then silently fell back to the generic path, which is a quiet wrong
    # answer rather than an error (a labeled Select handing back a bare value instead of a Choice,
    # a `fileupload` handing back a raw Dict instead of an `UploadedFile`). Registering here — at
    # RUNTIME, in every process that loads KaimonSlate — is the fix. Idempotent.
    ReportEngine._register_builtin_kinds!()
    ReportEngine._snapshot_inprocess_base_deps!()   # this process's own deps, before any notebook `pkg_op`
    # What rode an ssh session has to be discarded when that session goes. Wired at RUNTIME for the
    # same reason as the widget kinds: it mutates a Ref that a precompiled image would not carry.
    ReportEngine.install_session_hooks!()
    # Read the hub port at RUNTIME (skipped during precompilation), so a launcher/config UI can pin
    # it reliably — a top-level `const` would bake in whatever env produced the `.ji`. Precedence:
    # the `KAIMONSLATE_PORT` env var (a one-off / launcher override) > the persisted config value
    # (set via the TUI or `set_configured_port!`) > the 8765 default. Before the early returns below
    # so it always runs, even for a non-extension load (`slate --own`).
    _PORT[] = _resolve_boot_port(get(ENV, "KAIMONSLATE_PORT", ""), configured_port())
    get(ENV, "KAIMONSLATE_NO_AUTOREGISTER", "0") in ("1", "true") && return nothing
    haskey(ENV, "KAIMON_EXTENSION") || return nothing
    try
        register_extension()
    catch e
        @debug "KaimonSlate auto-registration skipped" exception = (e, catch_backtrace())
    end
    return nothing
end

"""
    repair_registration!() -> Bool

Re-point an extension registration that an UPDATE invalidated, returning whether it wrote anything.

A Pkg-installed KaimonSlate lives at `<depot>/packages/KaimonSlate/<slug>`, and the slug is derived
from the version's tree hash — so every upgrade lands in a NEW directory while `extensions.json` goes
on naming the old one. The old slug usually still exists (Pkg keeps it until a `gc`), so nothing
errors: Kaimon simply keeps loading the version that was replaced, and the update appears not to have
taken effect.

This is deliberately narrow. It only acts when EVERY entry naming this package is stale — the path is
gone, or it is a different slug of the same Pkg install — so a second checkout or a git worktree is
never repointed. `enabled`/`auto_start` are carried across, because repairing a path must not quietly
re-enable an extension the user turned off. A REMOVED entry is not damage but a choice, and is left
for the app's prompt.
"""
function repair_registration!(; project_path = pkgdir(@__MODULE__))
    file = joinpath(_kaimon_dir(), "extensions.json")
    isfile(file) || return false
    data = try; JSON.parsefile(file); catch; return false; end
    exts = get(data, "extensions", nothing)
    exts isa AbstractVector || return false
    me = project_path
    me === nothing && return false
    ours = [e for e in exts if e isa AbstractDict &&
            (_is_slate_project(String(get(e, "project_path", ""))) ||
             _is_depot_copy(String(get(e, "project_path", ""))))]
    isempty(ours) && return false                            # never registered → the app's prompt owns this
    all(e -> _stale_registration(String(get(e, "project_path", "")), me), ours) || return false
    prev = first(ours)                                       # carry the user's own settings across
    was = String(get(prev, "project_path", ""))
    ok = register_extension(; force = true, project_path = me, announce = false,
                            enabled = get(prev, "enabled", true) === true,
                            auto_start = get(prev, "auto_start", true) === true)
    ok && @info "KaimonSlate: the registered extension path was left behind by an update — " *
                "re-pointed it at this install. A running Kaimon reloads the extension within a " *
                "few seconds; an older Kaimon needs a restart." from = was to = me
    return ok
end

# Is a KaimonSlate checkout (any identity, see `_is_slate_project`) already in Kaimon's extension
# registry? Drives the app's first-run onboarding ("already wired in → don't ask").
function _slate_registered()
    file = joinpath(_kaimon_dir(), "extensions.json")
    isfile(file) || return false
    data = try; JSON.parsefile(file); catch; return false; end
    exts = get(data, "extensions", nothing)
    exts isa AbstractVector || return false
    return any(e -> e isa AbstractDict && _is_slate_project(String(get(e, "project_path", ""))), exts)
end

# ── Single-server hub ─────────────────────────────────────────────────────────
# The extension serves *all* notebooks from one HTTP 2.0 server on one port,
# routing per-notebook by id (`/n/<id>`, `/api/<id>/…`); `/` is a switcher index.
# The hub runs in the extension subprocess alongside the Gate loop.

# Port is configurable via the KAIMONSLATE_PORT env var (default 8765) so a
# config UI / launcher can pin it; the hub auto-starts at extension init. Held in a `Ref` and set
# from the env in `__init__` (RUNTIME) — a top-level `const` reading ENV would be frozen at precompile.
#
# That port is a PREFERENCE. On a shared machine another account may already hold it, so the hub takes
# the first free one of `_port_candidates` and records where it went (`_hub_record_path`); any other
# process that wants this hub — the `slate` TUI, the Kaimon panel — finds it through `_base()`.
const _PORT = Ref(8765)
const _HUB = Ref{Union{Hub,Nothing}}(nothing)
const _LOCK = ReentrantLock()
const _LIVE_PORT = Ref(0)      # where THIS process's hub listens; 0 ⇒ no hub here
const _LIVE_PREF = Ref(0)      # the preference it was started for, whose record it owns
const _PORT_SPAN = 100         # how many ports to try, the preference included
const _PORT_RANGE = 20000:32767   # fallbacks: above the worker ports, below Linux's ephemeral range

"""
    _port_candidates(pref; user) -> Vector{Int}

The ports the hub tries, in order: the preference, then a sequence in `_PORT_RANGE` fixed by the
account and the preference. One account lands on the same fallback port each time it starts on a
machine, so a browser tab or a port forward stays valid; different accounts spread over the range.
Derived with SHA-256 so the sequence does not change with the Julia version.
"""
function _port_candidates(pref::Integer; user::AbstractString = ReportEngine._slate_user_tag())
    out = Int[pref]
    i = 0
    while length(out) < _PORT_SPAN
        d = SHA.sha256("$user|$pref|$i"); i += 1
        p = first(_PORT_RANGE) + Int(mod(reinterpret(UInt32, d[1:4])[1], length(_PORT_RANGE)))
        p in out || push!(out, p)
    end
    return out
end

_base() = "http://127.0.0.1:$(_hub_port())"

"The port of the hub for this process's preferred port: our own, else a live recorded one, else the preference."
function _hub_port()::Int
    _LIVE_PORT[] > 0 && return _LIVE_PORT[]
    r = _read_hub_record(_PORT[])
    return r === nothing ? _PORT[] : r
end

# Per host, because the cache home is often on a filesystem many machines share (a cluster's login
# nodes) while a hub listens on one of them. Per preferred port, because two Slate installs side by
# side are told apart by their configured ports.
_hub_record_path(pref::Integer) = joinpath(SlateHome.cache_home(), "hubs", "$(gethostname())-$(pref).json")

function _write_hub_record!(pref::Integer, port::Integer)
    f = _hub_record_path(pref)
    mkpath(dirname(f))
    write(f, JSON.json(Dict("port" => port, "pid" => getpid(), "started" => round(Int, time()))))
    return f
end

_pid_alive(pid) = pid isa Integer && pid > 0 &&
                  (Sys.isunix() ? ccall(:kill, Cint, (Cint, Cint), pid, 0) == 0 : true)

"The port recorded for preference `pref` by a hub that is still running, or `nothing`."
function _read_hub_record(pref::Integer)::Union{Int,Nothing}
    f = _hub_record_path(pref)
    isfile(f) || return nothing
    d = try; JSON.parsefile(f); catch; return nothing; end
    port = get(d, "port", 0)
    (port isa Integer && 0 < port < 65536 && _pid_alive(get(d, "pid", 0))) || return nothing
    return Int(port)
end

# Only our own record: a later hub for the same preference may have replaced it.
function _clear_hub_record!(pref::Integer)
    f = _hub_record_path(pref)
    d = try; JSON.parsefile(f); catch; return nothing; end
    get(d, "pid", 0) == getpid() && rm(f; force = true)
    return nothing
end

# Start the hub on the first free candidate port. The probe and the bind can race with another
# process; losing that race fails loudly inside `start_hub`, which is the right outcome.
function _start_hub_on_free_port()
    pref = _PORT[]
    for p in _port_candidates(pref)
        ReportEngine._port_free(p) || continue
        h = start_hub(; port = p)
        _LIVE_PORT[] = p; _LIVE_PREF[] = pref
        p == pref || @info "KaimonSlate: port $pref is in use; the hub is on $p instead" url = "http://127.0.0.1:$p"
        try
            _write_hub_record!(pref, p)
        catch e
            @warn "KaimonSlate: could not record the hub's port; other processes will look for it on $pref" exception = e
        end
        return h
    end
    error("KaimonSlate: no free port for the hub: tried $pref and $(_PORT_SPAN - 1) others in " *
          "$(first(_PORT_RANGE))–$(last(_PORT_RANGE))")
end

"Stop this process's hub, if it has one, and withdraw its port record."
function _drop_hub!()
    h = _HUB[]
    h === nothing && return nothing
    try; stop_hub(h); catch; end
    _HUB[] = nothing
    try; _clear_hub_record!(_LIVE_PREF[]); catch; end
    _LIVE_PORT[] = 0
    return nothing
end

# The running hub (started lazily on first open).
function _hub()
    lock(_LOCK) do
        _HUB[] === nothing && (_HUB[] = _start_hub_on_free_port())
        # (Re)register the remote bring-up → browser-banner sink HERE too, not only in `start_hub`: this
        # runs on every hub access, so a Revise reload of the server picks it up WITHOUT a full restart
        # (start_hub only runs once, at boot). The closure reads `_HUB[]` at call time → always the live hub.
        try; ReportEngine._BRINGUP_SINK[] = line -> NotebookServer._bringup_broadcast(_HUB[], line); catch; end
        try; NotebookServer._install_worker_push!(_HUB[]); catch; end   # re-wire telemetry/log WS push on reload
        return _HUB[]::Hub
    end
end

# Cross-platform: PIDs of processes whose command line contains `needle`. Unix uses
# `pgrep -f` (which excludes its own PID); Windows queries Win32_Process via PowerShell,
# restricted to `julia` processes so the query's own PowerShell host — whose argv also
# contains `needle` — isn't matched. Never throws: a missing tool or no match ⇒ `Int[]`.
function _pids_matching(needle::AbstractString)::Vector{Int}
    pids = Int[]
    try
        toks = if Sys.iswindows()
            q = "Get-CimInstance Win32_Process -Filter \"Name LIKE 'julia%' AND CommandLine LIKE '%$needle%'\" | " *
                "ForEach-Object { \$_.ProcessId }"
            split(readchomp(`powershell -NoProfile -NonInteractive -Command $q`))
        else
            split(readchomp(`pgrep -f $needle`))
        end
        for t in toks
            p = tryparse(Int, strip(t))
            p === nothing || push!(pids, p)
        end
    catch  # tool absent / no matches — nothing to report
    end
    return pids
end

# Best-effort hard-kill by raw PID, cross-platform (`taskkill /F` on Windows, `kill -9`
# elsewhere). Never throws — a missing process or tool is ignored.
function _kill_pid(pid::Integer)
    try
        if Sys.iswindows()
            run(pipeline(`taskkill /F /PID $pid`; stdout = devnull, stderr = devnull); wait = false)
        else
            run(pipeline(`kill -9 $pid`; stderr = devnull); wait = false)
        end
    catch
    end
    return nothing
end

# Is this `create_tools` call Kaimon really hosting us, or someone inspecting the surface?
# `create_tools` already reaches the gate through `parentmodule(GateTool)`, so the module the tool
# type came from is the honest answer: KaimonGate means Kaimon is serving these tools, anything else
# (the drift test's stand-in) means the caller only wants the registry.
_hosted_by_kaimon(GateTool::Type) =
    (try; nameof(parentmodule(GateTool)); catch; :?; end) === :KaimonGate

# The PID that spawned `pid`, or 0 when it can't be determined. `ps` on unix; Win32_Process on
# Windows, where a PID is never reparented so the parent may simply no longer exist.
function _ppid(pid::Integer)
    try
        out = if Sys.iswindows()
            readchomp(`powershell -NoProfile -NonInteractive -Command "(Get-CimInstance Win32_Process -Filter \"ProcessId=$pid\").ParentProcessId"`)
        else
            readchomp(`ps -o ppid= -p $pid`)
        end
        return something(tryparse(Int, strip(out)), 0)
    catch
        return 0
    end
end

# Does this PID exist right now?
_pid_alive(pid::Integer) = pid > 0 && try
    Sys.iswindows() ? !isempty(strip(readchomp(`powershell -NoProfile -NonInteractive -Command "(Get-Process -Id $pid -ErrorAction SilentlyContinue).Id"`))) :
                      success(pipeline(`ps -p $pid`; stdout = devnull, stderr = devnull))
catch
    false
end

# Is this worker genuinely ORPHANED — its spawning hub gone — rather than serving a hub that is
# still running? A live hub is the worker's parent (`_spawn_worker!` runs it directly, no
# intervening shell), so a worker whose parent is alive belongs to someone. A worker whose parent
# died has been reparented to init on unix; on Windows the PID is left dangling instead.
#
# Unknown parentage counts as NOT orphaned. A worker that lingers is untidy; a worker killed out
# from under a running notebook destroys work in progress, so the uncertain case has to fail safe.
_is_orphan_worker(pid::Integer) = _orphaned_by(_ppid(pid))

# The decision, split from the lookup so the whole truth table is testable without choreographing
# real processes into being orphans (a shell's backgrounded child does not reliably outlive it).
_orphaned_by(pp::Integer) =
    pp == 0 ? false :                # couldn't tell → leave it alone
    pp == 1 ? true :                 # reparented to init: its hub is gone
    !_pid_alive(pp)                  # Windows leaves the PID dangling instead of reparenting

# Restart-reaping backstop: kill leftover worker subprocesses from a previous extension instance
# that exited non-gracefully (crash / hard kill), since that path skips `on_shutdown`. Each
# worker's boot script carries the `SlateWorker.start` marker in its argv, so a command-line match
# finds every Slate worker on the machine.
#
# Which is why the match alone is not the test. `pgrep` is machine-wide and these kills run as the
# user, so reaping every match takes down the workers of any OTHER live hub owned by the same
# person — a second checkout, a worktree, or `slate --ai` starting its own hub beside the one under
# their Kaimon. That is not a leftover, it is someone's running notebook. Only processes whose
# parent is actually gone are reaped.
# Two independent narrowings, because they answer different questions and each leaves a gap.
# WHOSE worker it is: the owner tag is stamped into every worker's argv by `_worker_script`, so a
# worktree hub beside the installed extension never matches the other's. WHETHER ITS HUB IS GONE:
# among this identity's own workers, a live parent means a running notebook rather than a leftover.
# Matching the bare marker killed every Slate worker on the box; killing every tag match would take
# down a live worker if two hubs ever shared an identity.
function _reap_orphan_workers!()
    for pid in _pids_matching(ReportEngine.worker_owner_tag())
        _is_orphan_worker(pid) && _kill_pid(pid)
    end
    return nothing
end

# ── Persistent extension settings (edited via the Kaimon TUI panel) ───────────
# A small JSON file alongside the extension registry. Currently holds the worker Julia-thread spec —
# more compute threads enable true multi-core CPU parallelism for independent cells. Read at init into
# ReportEngine.WORKER_THREADS[] (which `_spawn_worker!` consumes), and editable live from the panel.
_slate_config_path() = SlateHome.config_file()   # our OWN XDG config home (off Kaimon's dir; see SlateHome)

_slate_config() = (f = _slate_config_path(); isfile(f) ?
    (try; JSON.parsefile(f); catch; Dict{String,Any}(); end) : Dict{String,Any}())

# Persist the in-memory slate config `cfg` to disk (best-effort). Shared by every setter below — they
# all write the one config file, so a failure is the same regardless of which knob changed.
function _persist_slate_config!(cfg)
    try
        mkpath(SlateHome.config_home()); write(_slate_config_path(), JSON.json(cfg, 2))
    catch e
        @warn "slate: could not persist config" exception = e
    end
    return cfg
end

# Respawn every running notebook's worker so a just-changed spawn setting (threads/flags/memo cap)
# takes effect immediately. No-op when the hub isn't up.
function _respawn_running_workers!()
    _HUB[] === nothing && return
    nbs = lock(_HUB[].lock) do; collect(values(_HUB[].notebooks)); end
    for nb in nbs
        try; NotebookServer.restart_kernel!(nb); catch e; @warn "slate: worker respawn failed" notebook = nb.id exception = e; end
    end
    return nothing
end

"Current worker Julia-thread spec (\"<compute>,<interactive>\"); \"\" means the adaptive default (min(cores,8),2)."
worker_threads()::String = String(get(_slate_config(), "worker_threads", ""))

"""
    debug_specialist_only() -> Bool

May only the debugging specialist drive a session, or may any agent?

The point of a specialist is an agent that cannot wander: eight verbs and no way to read another
cell, refactor something on the way past, or decide the real problem is elsewhere. A generalist
holding the same verbs has the whole toolset too, so it does the work itself — reasonably, and
then keeps going.

On, a generalist that reaches for a stepping verb is told to summon one instead. Off, it drives
directly, which is fewer hops for a narrow bug. A setting rather than a rule because which is
better depends on the bug, and that is worth finding out by using both.
"""
debug_specialist_only()::Bool = NotebookServer.debug_specialist_only()

"Turn the specialist-only rule on or off, and remember it."
set_debug_specialist_only!(on::Bool) = NotebookServer.set_debug_specialist_only!(on)

"""
    set_worker_threads!(spec; respawn=true) -> String

Persist the worker Julia-thread spec (e.g. `"4,1"` or `"auto"`), apply it to future worker spawns,
and — by default — respawn every running notebook's worker so it takes effect immediately. Returns
the stored spec. Called by the Kaimon TUI panel via `ctx.eval`.
"""
function set_worker_threads!(spec::AbstractString; respawn::Bool = true)
    s = strip(String(spec))
    ReportEngine.WORKER_THREADS[] = s
    cfg = _slate_config(); cfg["worker_threads"] = s
    _persist_slate_config!(cfg)
    respawn && _respawn_running_workers!()
    @info "slate: worker threads set" spec = s respawned = respawn
    return s
end

"Current extra Julia flags appended to every spawned worker (e.g. \"--gcthreads=4,1\"); \"\" means none."
worker_extra_flags()::String = String(get(_slate_config(), "worker_extra_flags", ""))

"""
    set_worker_extra_flags!(spec; respawn=true) -> String

Persist extra Julia command-line flags appended to every spawned worker (e.g.
`"--gcthreads=4,1 --heap-size-hint=4G"`), apply it to future worker spawns, and — by default —
respawn every running notebook's worker so it takes effect immediately. Returns the stored spec.
Called by the Kaimon TUI panel via `ctx.eval`, same pattern as `set_worker_threads!`.
"""
function set_worker_extra_flags!(spec::AbstractString; respawn::Bool = true)
    s = strip(String(spec))
    ReportEngine.WORKER_EXTRA_FLAGS[] = s
    cfg = _slate_config(); cfg["worker_extra_flags"] = s
    _persist_slate_config!(cfg)
    respawn && _respawn_running_workers!()
    @info "slate: worker extra flags set" spec = s respawned = respawn
    return s
end

"Whether workers run their machinery on dedicated thread pools by default (persisted; default true)."
dedicated_threads_default()::Bool = get(_slate_config(), "dedicated_threads", true) === true

"""
    set_dedicated_threads_default!(on::Bool) -> Bool

Persist whether workers start their own thread pools for the control plane and UI work. Workers
spawned afterwards follow it; a notebook's own setting still overrides it.
"""
function set_dedicated_threads_default!(on::Bool)
    ReportEngine.WORKER_DEDICATED_THREADS[] = on
    cfg = _slate_config(); cfg["dedicated_threads"] = on
    _persist_slate_config!(cfg)
    return on
end

"Persisted hub port; 0 means unset — the `KAIMONSLATE_PORT` env var or the 8765 default applies."
configured_port()::Int = something(tryparse(Int, string(get(_slate_config(), "port", ""))), 0)

# Boot-time port precedence (pure, for `__init__` + tests): a valid `KAIMONSLATE_PORT` env value wins,
# else the persisted config value when set (>0), else the 8765 default.
function _resolve_boot_port(envval::AbstractString, cfgport::Integer)
    env = tryparse(Int, envval)
    env !== nothing ? env : (cfgport > 0 ? Int(cfgport) : 8765)
end

"""
    set_configured_port!(port) -> Int

Persist the hub port to the Slate config so it survives restarts (read at hub start by both `slate`
and the Kaimon extension subprocess). Does NOT rebind a running hub — the change applies on the next
launch or a hub restart. A value ≤ 0 clears the setting (revert to the env var / 8765 default).
Precedence at boot: `KAIMONSLATE_PORT` env > this persisted value > 8765.
"""
function set_configured_port!(port::Integer)
    p = Int(port)
    cfg = _slate_config()
    p > 0 ? (cfg["port"] = p) : delete!(cfg, "port")
    _persist_slate_config!(cfg)
    return p
end

"Configured durable memo-store cap in GB; 0.0 means unset (worker env / adaptive default applies)."
memo_cap_gb()::Float64 = something(tryparse(Float64, string(get(_slate_config(), "memo_cap_gb", ""))), 0.0)

"""
    set_memo_cap_gb!(gb; respawn=true) -> Float64

Persist the durable memo-store ceiling (GB) and apply it to future worker spawns; `respawn=true`
recycles running workers so it takes effect immediately. `0` clears the override back to the
adaptive default (a quarter of free disk, clamped 2–20 GB). Called by the Kaimon TUI panel.
"""
function set_memo_cap_gb!(gb::Real; respawn::Bool = true)
    v = max(0.0, Float64(gb))
    ReportEngine.MEMO_CAP_GB[] = v
    cfg = _slate_config(); v > 0 ? (cfg["memo_cap_gb"] = v) : delete!(cfg, "memo_cap_gb")
    _persist_slate_config!(cfg)
    respawn && _respawn_running_workers!()
    @info "slate: memo cap set" gb = v respawned = respawn
    return v
end

"""
Size at which a provision is worth interrupting someone over, in MB.

ONE number for both the loud hub-log line and the browser's offer to set up transfer rules before
the first run pays for them. Two constants for one idea drift apart, and had: they were 512 and 256.

GLOBAL, because it is a fact about the link rather than about a project or a region — the same
project is nothing over a LAN and painful over hotel wifi. 0 disables the warning entirely.
"""
transfer_warn_mb()::Float64 =
    something(tryparse(Float64, string(get(_slate_config(), "transfer_warn_mb", ""))), 100.0)

"""
    local_procs() -> Int

How many task processes a LOCAL sweep may run at once, for this machine.

Each task is a whole Julia loading the project, so what binds is memory rather than cores — which is
why the built-in default is far below the core count. A workstation with room to spare says so here
once, instead of every cluster definition repeating it. `0` means "work it out from this machine".

A local cluster definition's own `procs` outranks this, and that is the right order: the setting is a
fact about the machine, the definition is a fact about the work.
"""
local_procs()::Int =
    something(tryparse(Int, string(get(_slate_config(), "local_procs", ""))), 0)

"Persist how many processes a local sweep may run at once. `0` restores the machine default."
function set_local_procs!(n::Integer)
    v = max(0, Int(n))
    ReportEngine.Sweep.LOCAL_PROCS[] = v
    cfg = _slate_config()
    v == 0 ? delete!(cfg, "local_procs") : (cfg["local_procs"] = v)
    _persist_slate_config!(cfg)
    return v
end

"Persist the provisioning-size warning threshold (MB). `0` turns the warning off."
function set_transfer_warn_mb!(mb::Real)
    v = max(0.0, Float64(mb))
    ReportEngine.TRANSFER_WARN_MB[] = v
    cfg = _slate_config()
    v == 100.0 ? delete!(cfg, "transfer_warn_mb") : (cfg["transfer_warn_mb"] = v)
    _persist_slate_config!(cfg)
    return v
end

"Configured data-channel chunk size in MB; 0.0 = unset (env / 8 MiB default applies)."
blob_chunk_mb()::Float64 = something(tryparse(Float64, string(get(_slate_config(), "blob_chunk_mb", ""))), 0.0)

"""
    set_blob_chunk_mb!(mb) -> Float64

Persist the memo data-channel chunk size (MB per round-trip) and apply it live — no worker
respawn needed (the transfer runs hub-side). Smaller chunks keep a slow uplink responsive;
bigger ones amortize the RTT. `0` clears back to the env / 8 MiB default. Settings panel knob.
"""
function set_blob_chunk_mb!(mb::Real)
    v = max(0.0, Float64(mb))
    ReportEngine.BLOB_CHUNK_MB[] = v
    cfg = _slate_config(); v > 0 ? (cfg["blob_chunk_mb"] = v) : delete!(cfg, "blob_chunk_mb")
    _persist_slate_config!(cfg)
    return v
end

"Configured boot-carry per-entry ceiling in seconds; 0.0 = unset (env / 30s default applies)."
carry_max_s()::Float64 = something(tryparse(Float64, string(get(_slate_config(), "carry_max_s", ""))), 0.0)

"Configured transfer-preview threshold (s); -1 = unset (env / 60s default), 0 = previews off."
xfer_confirm_s()::Float64 = something(tryparse(Float64, string(get(_slate_config(), "xfer_confirm_s", ""))), -1.0)

"""
    remote_config() -> Dict{String,Any}

The optional `"remote"` object in slate.json — per-host overrides for SSH/connect/tunnel/transfer
timing (dial deadlines, ssh ConnectTimeout, tunnel keepalive, blob timeouts, …). Edited by hand;
installed into the engine at init. See the `_ssh_*`/`_dial_*`/… helpers in remote.jl for every key,
its `KAIMONSLATE_*` env equivalent, and its default. Empty ⇒ every timing keeps its built-in default.
"""
remote_config()::Dict{String,Any} =
    (r = get(_slate_config(), "remote", nothing); r isa AbstractDict ? Dict{String,Any}(r) : Dict{String,Any}())

"""
The optional `"catalog"` object in slate.json — where the Extensions gallery gets its data:
`{"catalog": {"url": "…/catalog.json", "registry": "SlateRegistry", "registry_url": "…"}}`. Edited
by hand; installed into the server at init. Point all three elsewhere to run a fork's or a mirror's
catalog. Empty ⇒ the built-in curated registry.
"""
catalog_config()::Dict{String,Any} =
    (c = get(_slate_config(), "catalog", nothing); c isa AbstractDict ? Dict{String,Any}(c) : Dict{String,Any}())

"Persist the transfer-preview threshold and apply it live. -1 clears to default; 0 disables."
function set_xfer_confirm_s!(s::Real)
    v = Float64(s) < 0 ? -1.0 : Float64(s)
    ReportEngine.XFER_CONFIRM_S[] = v
    cfg = _slate_config(); v >= 0 ? (cfg["xfer_confirm_s"] = v) : delete!(cfg, "xfer_confirm_s")
    _persist_slate_config!(cfg)
    return v
end

"""
    set_carry_max_s!(s) -> Float64

Persist the boot-window memo-carry ceiling (max seconds any single entry may spend transferring
before the cost gate skips it — the cell recomputes remotely instead) and apply it live. `0`
clears back to the env / 30s default. Settings panel knob.
"""
function set_carry_max_s!(s::Real)
    v = max(0.0, Float64(s))
    ReportEngine.CARRY_MAX_S[] = v
    cfg = _slate_config(); v > 0 ? (cfg["carry_max_s"] = v) : delete!(cfg, "carry_max_s")
    _persist_slate_config!(cfg)
    return v
end

"The user's onboarding answer for extension registration: \"yes\" | \"dismissed\" | \"\" (not asked)."
ext_prompt_choice()::String = String(get(_slate_config(), "ext_prompt", ""))

"Persist the onboarding answer (see `ext_prompt_choice`). Returns the stored choice."
function set_ext_prompt_choice!(choice::AbstractString)
    cfg = _slate_config(); cfg["ext_prompt"] = String(choice)
    _persist_slate_config!(cfg)
    return String(choice)
end

"Whether inter-cell parallel execution is on by default for notebooks (persisted; default true)."
parallel_default()::Bool = get(_slate_config(), "parallel", true) === true

"""
    set_parallel_default!(on::Bool) -> Bool

Persist whether new/re-opened notebooks run cells in parallel by default, and apply it live. The
per-notebook Settings toggle still overrides for a specific notebook.
"""
function set_parallel_default!(on::Bool)
    NotebookServer.PARALLEL_DEFAULT[] = on
    cfg = _slate_config(); cfg["parallel"] = on
    _persist_slate_config!(cfg)
    return on
end

"The machine's GLOBAL default run-location for new notebooks (\"host[,transport]\"; \"\" = local)."
run_location_default()::String = String(get(_slate_config(), "run_location", ""))

"""
    set_run_location_default!(spec) -> String

Persist the global default run-location (where new notebooks run) to slate.json and apply it live.
Per-notebook and per-session overrides still win. Returns the stored spec.
"""
set_run_location_default!(spec::AbstractString) = NotebookServer.set_runon_default!(spec)

# Load persisted settings into the engine BEFORE any worker spawns (called at init).
function _load_slate_config!()
    s = worker_threads()
    isempty(s) || (ReportEngine.WORKER_THREADS[] = s)
    ef = worker_extra_flags()
    isempty(ef) || (ReportEngine.WORKER_EXTRA_FLAGS[] = ef)
    ReportEngine.WORKER_DEDICATED_THREADS[] = dedicated_threads_default()
    ReportEngine.MEMO_CAP_GB[] = memo_cap_gb()
    ReportEngine.TRANSFER_WARN_MB[] = transfer_warn_mb()
    ReportEngine.Sweep.LOCAL_PROCS[] = local_procs()
    ReportEngine.BLOB_CHUNK_MB[] = blob_chunk_mb()
    ReportEngine.CARRY_MAX_S[] = carry_max_s()
    ReportEngine.XFER_CONFIRM_S[] = xfer_confirm_s()
    NotebookServer.PARALLEL_DEFAULT[] = parallel_default()
    NotebookServer.RUNON_DEFAULT[] = run_location_default()
    ReportEngine._REMOTE_CFG[] = remote_config()   # SSH/connect/tunnel/transfer timing overrides (slate.json "remote")
    NotebookServer._CATALOG_CFG[] = catalog_config()  # extension-catalog url/registry overrides (slate.json "catalog")
    # Persist hook for the browser Settings panel's transfer knobs (route in server_complete.jl —
    # NotebookServer has no JSON-config ownership, same pattern as _RUNON_PERSIST).
    NotebookServer._XFER_PERSIST[] = function (chunk_mb, carry_s, confirm_s)
        set_blob_chunk_mb!(chunk_mb); set_carry_max_s!(carry_s); set_xfer_confirm_s!(confirm_s)
        return nothing
    end
    # Install the persist hook so set_runon_default! (from the browser route / gate tool) writes slate.json.
    NotebookServer._RUNON_PERSIST[] = function (spec)
        cfg = _slate_config(); cfg["run_location"] = String(spec)
        _persist_slate_config!(cfg)
        return nothing
    end
    # Same shape for the specialist-only rule, and loaded here too: the ref is the live value and
    # the file is where it came from, so a restart has to put it back or the setting looks like it
    # did not stick.
    NotebookServer.DEBUG_SPECIALIST_ONLY[] = get(_slate_config(), "debug_specialist_only", false) === true
    let saved = get(_slate_config(), "specialist_models", Dict{String,Any}())
        saved isa AbstractDict && for (k, v) in saved
            NotebookServer.SPECIALIST_MODELS[String(k)] = String(v)
        end
    end
    NotebookServer._SPECIALIST_MODELS_PERSIST[] = function (models)
        cfg = _slate_config(); cfg["specialist_models"] = Dict{String,Any}(models)
        _persist_slate_config!(cfg)
        return nothing
    end
    NotebookServer.CHECKER_ON[] = get(_slate_config(), "checker_on", false) === true
    let f = get(_slate_config(), "formatter", "runic")
        f in NotebookServer.FORMATTERS && (NotebookServer.FORMATTER_DEFAULT[] = String(f))
    end
    NotebookServer._FORMATTER_PERSIST[] = function (name)
        cfg = _slate_config(); cfg["formatter"] = name
        _persist_slate_config!(cfg)
        return nothing
    end
    # Workers' telemetry kept on disk per notebook (slate.json "telemetry_log", "telemetry_keep_days").
    NotebookServer.TELEMETRY_LOG[] = get(_slate_config(), "telemetry_log", true) !== false
    let k = get(_slate_config(), "telemetry_keep_days", 14)
        k isa Integer && k > 0 && (NotebookServer.TELEMETRY_KEEP_DAYS[] = k)
    end
    NotebookServer._CHECKER_PERSIST[] = function (on)
        cfg = _slate_config(); cfg["checker_on"] = on
        _persist_slate_config!(cfg)
        @info "slate: the checker is now $(on ? "on" : "off")"
        return nothing
    end
    NotebookServer._DEBUG_SPECIALIST_ONLY_PERSIST[] = function (on)
        cfg = _slate_config(); cfg["debug_specialist_only"] = on
        _persist_slate_config!(cfg)
        @info "slate: debug driving is now $(on ? "specialist-only" : "open to any agent")"
        return nothing
    end
    return nothing
end

# ── Extension entrypoints ─────────────────────────────────────────────────────

# ── Rendering a debug frame for reading ──────────────────────────────────────────────────────
# Module level, not inside `create_tools`, because this is a pure function from the frame payload
# to text and the only way to test it otherwise is to stand up a hub, a worker and a live session.
function _dbg_asks(j::Dict{String,Any})::String
    as = get(j, "asks", [])
    isempty(as) && return ""
    io = IOBuffer()
    for a in as
        println(io, get(a, "kind", "question") == "consent" ? "🔔 " : "❓ ",
                get(a, "from", ""), " is WAITING — id ", get(a, "id", ""))
        println(io, "   ", get(a, "text", ""))
    end
    println(io, "   (answer with spec_answer)")
    return String(take!(io))
end

function _dbg_render(j::Dict{String,Any})::String
    pending = _dbg_asks(j)
    get(j, "session", true) === false &&
        return pending * (isempty(pending) ? "" : "\n") * "No debug session. Start one with dbg_start."
    err = get(j, "error", nothing)
    io = IOBuffer()
    isempty(pending) || print(io, pending)
    cell = get(j, "cell", "")
    if get(j, "finished", false) === true
        r = get(j, "result", nothing)
        println(io, err === nothing ? "✅ cell '$cell' ran to the end." : "⛔ cell '$cell' stopped: $err")
        r === nothing || println(io, "   result: ", get(r, "repr", ""), "  ::", get(r, "type", ""))
    else
        bp = get(j, "at_breakpoint", false) === true ? "  ● breakpoint" : ""
        println(io, "⏸ ", get(j, "scope", ""), "  ", get(j, "file", ""), ":", get(j, "line", 0), bp)
        println(io, "   on ", get(j, "where", "local"), " · step ", get(j, "steps", 0),
                " · owner ", get(j, "owner_label", get(j, "owner", "")))
        err === nothing || println(io, "   ⚠ ", err)
    end
    # A binding whose line hasn't run yet still holds the PREVIOUS run's value. Said plainly:
    # a reader who mistakes one for the current state debugs the wrong number for a while.
    show_vals(label, vs) = begin
        isempty(vs) && return
        println(io, label, ":")
        for v in vs
            t = get(v, "type", "")
            stale = !isempty(t) && get(v, "fresh", true) === false
            println(io, "   ", rpad(get(v, "name", ""), 14), " ",
                    isempty(t) ? "(not assigned yet)" :
                    t * get(v, "size", "") * "  " * get(v, "repr", "") *
                    (stale ? "   ← previous run; this line has not run yet" : ""))
        end
    end
    # THE CODE. The state carries it — fetched through CodeTracking on whichever machine the
    # frame is on, or filled from the notebook for a cell — and it used to be dropped right
    # here, leaving a specialist to reason about `kit:7` without ever seeing line 7. The human
    # looking at the same session had it on screen, which made the two of them unequal for no
    # reason. Windowed, because a method can be long and the lines around the stop are what
    # the question is about.
    src, first = String(get(j, "source", "")), Int(get(j, "srcfirst", 0))
    line = Int(get(j, "line", 0))
    if !isempty(src) && first > 0
        lines = split(src, '\n')
        lo = max(1, line - first + 1 - 8)
        hi = min(length(lines), line - first + 1 + 8)
        println(io, "source  ", get(j, "file", ""), " (", get(j, "scope", ""), "):")
        for k in lo:hi
            n = k + first - 1
            println(io, n == line ? " ▸ " : "   ", lpad(n, 4), "  ", lines[k])
        end
    end
    show_vals("locals", get(j, "locals", []))
    show_vals("cell bindings", get(j, "bindings", []))
    stk = get(j, "stack", [])
    length(stk) > 1 && println(io, "stack: ",
        join([string(get(f, "scope", ""), ":", get(f, "line", 0)) for f in reverse(stk)], "  ←  "))
    ms = get(j, "marks", [])
    isempty(ms) || println(io, "breakpoints: ", join(_dbg_mark.(ms), ", "))
    # What each watch has COLLECTED. The frame carried these all along and nothing printed
    # them, so a watch read as registered and inert: the tool that says it reports them showed
    # only the breakpoint beside it. The series itself goes to the chart; what belongs in a
    # tool result is enough to see whether a value turned, and where.
    for t in get(j, "traces", [])
        n = Int(get(t, "n", 0))
        print(io, "watch ", get(t, "expr", ""), ": ")
        if n == 0
            hits = Int(get(t, "hits", 0))
            ty = String(get(t, "type", ""))
            println(io, hits == 0 ? "no passes yet" :
                    string(hits, " pass", hits == 1 ? "" : "es", ", nothing kept",
                           isempty(ty) ? "" : " (it is a $ty, and a trace is a curve)"))
            continue
        end
        print(io, n, " sample", n == 1 ? "" : "s", "  ",
              _dbg_num(get(t, "first", 0.0)), " → ", _dbg_num(get(t, "last", 0.0)),
              "   (min ", _dbg_num(get(t, "min", 0.0)),
              ", max ", _dbg_num(get(t, "max", 0.0)), ")")
        # Passes that kept nothing are the difference between "it never ran" and "it ran and
        # the value was not a number", which look identical from a count alone.
        hits = Int(get(t, "hits", n))
        hits > n && print(io, "  [", hits - n, " pass", hits - n == 1 ? "" : "es",
                          " kept nothing]")
        println(io)
    end
    return String(take!(io))
end

# Compact enough to sit several to a line, and still readable across twenty orders of
# magnitude, which is the range a diverging trace covers on its way past. A sample that reached
# Inf or NaN arrives as `nothing`: JSON has neither, and the frame is sanitized before it is sent.
_dbg_num(::Nothing) = "non-finite"

"""
A yes/no tool argument, or `missing` for anything else. An unrecognized word is refused rather
than read as "no", since "no" clears a breakpoint.
"""
function _dbg_flag(v::AbstractString)
    s = lowercase(strip(v))
    s in ("1", "true", "on", "yes") && return true
    s in ("0", "false", "off", "no") && return false
    return missing
end

"One breakpoint as `file:line`, with its condition and whether it is switched off."
_dbg_mark(m) = string(get(m, "file", ""), ":", get(m, "line", 0),
                      isempty(String(get(m, "cond", ""))) ? "" : " when " * String(get(m, "cond", "")),
                      get(m, "enabled", true) === true ? "" : " (off)")
_dbg_num(x) = (v = Float64(x); isfinite(v) ?
    sprint(show, v; context = :compact => true) : string(v))

"""
    create_tools(GateTool) -> Vector{GateTool}

Tools exposed to the agent under the `slate.*` namespace. `GateTool` is passed in
so the extension needs no Kaimon dependency — handlers are plain typed functions,
reflected into MCP JSON Schema by Kaimon.
"""
function create_tools(GateTool::Type)
    # The invoking agent's identity (its MCP session id), or "" for a sessionless/self call.
    # Keys the build-floor implicitly, so the model never threads a token (and can't self-lock).
    _caller() = (c = parentmodule(GateTool).current_caller(); c === nothing ? "" : String(c))

    # The owning Kaimon agent's id for this call ("" for an external MCP client), via the
    # X-Kaimon-Agent-Id correlation Kaimon sets on a spawned agent's session. Companion to
    # `_caller()`: `_caller()` is the raw session id; this is which agent (if any) owns it.
    _agent_id() = (a = parentmodule(GateTool).current_agent_id(); a === nothing ? "" : String(a))

    # A job handed back as a job id tells the agent that started it when it finishes, on gates
    # that can deliver notices (KaimonGate.notify_caller).
    let G = parentmodule(GateTool)
        isdefined(G, :notify_caller) && NotebookServer.set_job_notices!(G.current_caller, G.notify_caller;
            notified = isdefined(G, :caller_gets_notices) ? G.caller_gets_notices : () -> false)
    end

    # Run a mutating tool, then surface it in the chat panel IF an outside driver made the
    # call (crew calls already stream in over the agent bus). Returns the tool's result so a
    # wrapper can `return _surfaced(...)`. A ⛔-prefixed result (e.g. a rejected floor commit)
    # renders as a failed row.
    _surfaced(nb, tool, args, res) =
        (NotebookServer.note_external_tool!(nb, _agent_id(), tool, args, res;
            ok = !startswith(lstrip(res), "⛔")); res)

    # ── Progress + cooperative cancellation for slow tools ────────────────────────────────────────
    # A site deploy is minutes of network work; without these it's a silent block that can also hit the
    # request timeout (`progress` defers it). All three key off the gate's task-local request id, so
    # they're no-ops outside a live tool call (tests, direct calls). Reached via `parentmodule(GateTool)`
    # — the same indirection `_agent_id` uses, so KaimonSlate still declares no KaimonGate dependency.
    _say(msg) = (try; parentmodule(GateTool).progress(String(msg)); catch; end; nothing)
    _cancelled() = (try; parentmodule(GateTool).is_cancelled() === true; catch; false; end)
    _keep(key, val) = (try; parentmodule(GateTool).stash(String(key), val); catch; end; nothing)

    """
        open(path::String; threads::String="", autorun::Bool=true) -> String

    Open a reactive notebook for the `.jl` file at `path` and start its live
    browser server (creating the file if it does not exist). Returns the URL.
    Opening the same file again returns the existing server.

    `threads` ("<compute>,<interactive>", e.g. "8,1") overrides the worker Julia
    thread count for THIS notebook only — useful for a CPU-heavy notebook. Empty →
    the global setting (Extensions panel / slate.json) / adaptive default.

    `autorun=false` opens WITHOUT the initial run — cells land STALE, untouched —
    so you (or the user) can inspect/edit first (e.g. tag a cell `locked`) before
    anything, possibly expensive, runs. Only applies on a fresh open.

    A notebook written in an older file format whose update changes something is not
    opened: the reply says what the update changes. Ask the user, and open it again
    with `update=true` to update it (a copy of the original is kept beside it).
    """
    function nb_open(path::String; threads::String = "", autorun::Bool = true, update::Bool = false)::String
        path = expanduser(path)
        ReportEngine.ensure_notebook_file!(path)   # creates the file AND the dirs leading to it
        h = _hub()
        id = try
            open_notebook!(h, path; threads = threads, autorun = autorun, update = update)
        catch e
            e isa NotebookServer.NotebookNeedsUpdate || rethrow()
            return "Not opened: " * sprint(showerror, e) * " (open(path; update=true) once the user agrees)"
        end
        return "Serving $(abspath(path)) at $(_base())/n/$id"
    end

    """
        list() -> String

    List the notebooks currently being served and their URLs (index: the base URL).
    """
    function nb_list()::String
        h = _HUB[]
        (h === nothing || isempty(h.notebooks)) && return "No notebooks open."
        lines = lock(h.lock) do
            ["$(_base())/n/$(nb.id)  ←  $(abspath(nb.path))" for nb in values(h.notebooks)]
        end
        return join(["Index: $(_base())"; lines], "\n")
    end

    """
        close(path::String) -> String

    Stop serving the notebook at `path` (the hub stays up for the others).
    """
    function nb_close(path::String)::String
        h = _HUB[]
        h === nothing && return "Not open: $(abspath(path))"
        file = abspath(expanduser(path))
        id = lock(h.lock) do
            for nb in values(h.notebooks)
                abspath(nb.path) == file && return nb.id
            end
            return nothing
        end
        id === nothing && return "Not open: $file"
        close_notebook!(h, id)
        return "Closed $file"
    end

    # ── Cell-level operations (the incremental-build loop) ────────────────────
    # These let the agent operate the LIVE notebook one cell at a time — add a
    # cell, run it, read the result, decide the next — instead of composing the
    # whole thing blind and dumping one big file Edit. `notebook` is the id (e.g.
    # "para") or the .jl path. All args are flat scalars (gate-reflection friendly).
    function _nb(notebook::String)
        h = _HUB[]
        h === nothing && return (nothing, "No notebooks are open.")
        nb = find_live(h, notebook)
        nb === nothing && return (nothing, "No open notebook '$notebook' (use slate.list).")
        return (nb, "")
    end

    # Write the bytes of an export to `path`, or to the per-user temp directory when `path` is empty.
    # The default directory is per user: a fixed name under the shared `tempdir()` belongs to whoever
    # creates it first, and everyone after gets EACCES. An explicit `path` is used as given.
    # Returns `(out, nothing)`, or `(out, message)` when the write fails; `what` starts the message.
    function _write_export(nb, path, bytes, ext, what)
        out = isempty(path) ?
            joinpath(tempdir(), "slate-export-" * ReportEngine._slate_user_tag(), NotebookServer._download_name(nb, ext)) :
            String(path)
        try
            mkpath(dirname(out)); write(out, bytes)
        catch e
            return out, "$what ($(length(bytes)) bytes) but writing to $out failed: " * sprint(showerror, e)
        end
        return out, nothing
    end

    """
        run_on(notebook::String, host::String, scope::String) -> String

    Choose WHERE this notebook's worker runs — per notebook. `host=""` runs it LOCALLY.
    `host="ssh_host"` — or the full spec `"ssh_host[,transport[,port,stream_port]]"` (transport =
    tunnel|direct, default tunnel; the optional ports PIN the worker's remote ports, needed for
    `direct` through a firewall where specific ports are opened) — PROVISIONS
    + spawns the worker on that SSH host and connects over an SSH tunnel or CURVE; the notebook then
    behaves exactly as if local (reactivity, hot-reload, streaming all transparent). The host must be an
    SSH target you've already set up (a `Host` in ~/.ssh/config with key auth). Different notebooks can
    target different hosts/envs independently. Switches a live notebook and re-runs.

    `scope` picks which layer this sets: `"session"` (default) = this session only, not saved;
    `"notebook"` = durable, saved in the .jl so it reopens there; `"clear"` = drop both overrides and
    fall back to the global default / local. Use `check_remote` first to validate + prime a new host.
    """
    function run_on(notebook::String, host::String;
                    # `scope` MUST be a keyword arg: the gate silently strips optional POSITIONALS
                    # (see _reflect_tool/_dispatch_tool_call notes) — as a positional this defaulted
                    # to "session" whatever the caller passed. Same on check_remote/publish_history.
                    scope::String = "session")::String
        nb, err = _nb(notebook); nb === nothing && return err
        sc = Symbol(strip(scope)); sc in (:session, :notebook, :clear) || (sc = :session)
        set_run_on!(nb, host; scope = sc)
        sc === :clear && return "✅ $(basename(nb.path)) → run-location cleared (follows global default / local)."
        isempty(strip(host)) && return "✅ $(basename(nb.path)) → LOCAL worker ($(sc))."
        return "✅ $(basename(nb.path)) → provisioning + spawning on '$host' ($(sc)); watch `slate.diag` or the worker log for progress."
    end

    """
        sync_memo(notebook::String) -> String

    Push this notebook's LOCAL durable-cache entries (manifests + content-addressed blobs) to its
    remote worker over the blob data channel — so the remote RESTORES cached
    results instead of recomputing them ("your session follows you"). Dedup-aware: blobs the
    remote already has don't move. Runs automatically in the boot window on every remote
    (re)attach; this tool is the MID-SESSION push. Both transports: `direct` dials the CURVE-
    encrypted data socket; `tunnel` rides a dedicated ssh forward (its own ssh process, so a
    big shipment never queues ahead of cell results). Arrow/raw-codec blobs land mmap-ready
    and duckdb/pyarrow-readable.
    """
    function sync_memo(notebook::String)::String
        nb, err = _nb(notebook); nb === nothing && return err
        k = nb.kernel
        (k isa ReportEngine.GateKernel && k.target isa ReportEngine.RemoteTarget) ||
            return "Notebook isn't on a remote worker — nothing to sync."
        k.port == 0 && return "Remote worker not up yet — run a cell first."
        r = ReportEngine.push_notebook_memo!(k, nb.report)
        dport = ReportEngine._blob_data_port_cached(String(k.target.ssh_host), k.port)
        return "✅ memo sync → $(k.target.ssh_host):$dport — $r"
    end

    """
        check_remote(host::String, transport::String) -> String

    Test + prime an SSH host for remote notebooks: a full reported dry-run — ssh reachability, Julia
    presence (+version), env provisioning, KaimonGate load, CURVE key (for `direct`), then a real
    spawn → connect → round-trip eval → clean teardown. `transport` = "tunnel" (default) | "direct".
    The checklist also names a scheduler the host can reach, with the GPUs and time limit of each
    partition.
    Returns a step-by-step checklist. Slow on a cold host (first-time provisioning). Run this before
    `run_on` to catch setup problems early; it also primes the host so the first real run is fast.
    """
    function check_remote(host::String; transport::String = "tunnel")::String
        h = strip(host); isempty(h) && return "Give an ssh host (a `Host` in ~/.ssh/config)."
        tr = Symbol(strip(transport)); tr in (:tunnel, :direct) || (tr = :tunnel)
        # Stream each step to the caller — a cold provision (juliaup install + first env build) is
        # minutes, so without this the tool call is a silent "evaluating…". `on_step` fires at each
        # step's START ("run") and completion; mirror that to KaimonGate.progress.
        on_step = function (s)
            mark = s.status == "run" ? "▸" : s.status == "ok" ? "✓" : s.status == "skip" ? "–" : "✗"
            detail = isempty(s.detail) ? "" : " — " * first(s.detail, 100)
            ReportEngine._gate_progress("$mark $(s.name)$detail")
        end
        r = ReportEngine.preflight_remote(h; transport = tr, on_step = on_step)
        io = IOBuffer()
        println(io, (r["ok"] ? "✅" : "❌"), " preflight '$h' ($(r["transport"])) — ", r["ok"] ? "ALL OK" : "FAILED")
        for s in r["steps"]
            mark = s["status"] == "ok" ? "✓" : s["status"] == "skip" ? "–" : "✗"
            println(io, "  $mark $(s["name"])  ($(s["ms"])ms)", isempty(s["detail"]) ? "" : "\n      $(s["detail"])")
        end
        return String(take!(io))
    end

    # This hub's own roster, so `list` means the same thing with or without a host — one notebook per
    # row with the worker serving it. A notebook running remotely says so and names the host, so the
    # local view is a complete picture rather than half of one.
    function _worker_list_local()::String
        nbs = try; lock(_HUB[].lock) do; collect(values(_HUB[].notebooks)); end; catch; nothing; end
        nbs === nothing && return "No hub is running."
        isempty(nbs) && return "No notebooks are open."
        io = IOBuffer(); println(io, "Workers on this hub:")
        for nb in sort(nbs; by = n -> n.id)
            k = nb.kernel
            if !(k isa ReportEngine.GateKernel)
                println(io, "  • $(nb.id)  ⚙ in-process (no worker)")
            elseif k.target isa ReportEngine.RemoteTarget
                println(io, "  • $(nb.id)  🌐 remote on '$(k.target.ssh_host)' port $(k.port)",
                        "  — worker(action=\"list\", host=\"$(k.target.ssh_host)\") for its telemetry")
            else
                alive = k.proc !== nothing && (try; Base.process_running(k.proc); catch; false; end)
                println(io, "  • $(nb.id)  ", alive ? "🟢 running" : "⚪ not started",
                        "  port $(k.port)", alive ? "  pid $(getpid(k.proc))" : " (spawns on next run)")
            end
        end
        println(io, "\nRestart one with worker(action=\"restart\", notebook=…); remove it with action=\"reap\".")
        return String(take!(io))
    end

    # `worker(action="list", host=…)` — the roster on another machine. Read-only.
    function _worker_list(host::String)::String
        h = strip(host)
        isempty(h) && return _worker_list_local()
        ws = ReportEngine.list_remote_workers(h)
        isempty(ws) && return "No Slate workers found on '$h' (or host unreachable)."
        io = IOBuffer(); println(io, "Workers on '$h':")
        for w in ws
            mf = w["manifest"]
            reg = ReportEngine._manifest_get(mf, "region")
            nbk = ReportEngine._manifest_get(mf, "notebook"); nbk = isempty(nbk) ? (isempty(reg) ? "?" : "warm·$reg") : nbk
            spawned = ReportEngine._manifest_get(mf, "spawned")
            la = w["lastActivity"]; age = la == 0 ? "never" : string(round(Int, (time() - la) / 60), "m ago")
            # lifecycle sidecar: attached (a hub is using it) / idle (detached, warm, adoptable)
            st = get(w, "state", "")
            badge = !w["alive"] ? "⚪ stopped" :
                    st == "idle" ? (isempty(reg) ? "🟡 idle (warm)" : "🔵 warm·$reg (adoptable)") :
                    st == "attached" ? "🟢 attached" : "🟢 running"
            println(io, "  • port $(w["port"])  $badge  notebook=$(nbk)  last activity: $age", isempty(spawned) ? "" : "  (spawned $spawned)")
            # latest telemetry sample (2s sampler → .stats sidecar); numbers are unquoted JSON
            stj = get(w, "stats", "")
            if !isempty(stj)
                g(key) = (m = match(Regex("\"" * key * "\":(-?[0-9.]+)"), stj); m === nothing ? nothing : m.captures[1])
                mb(v) = string(round(parse(Float64, v) / 2^20; digits = 1), "MB")
                hb(v) = (x = parse(Float64, v); x >= 2^30 ? string(round(x / 2^30; digits = 1), "GB") : mb(string(x)))
                cpu = g("cpu"); rss = g("rss"); memo = g("memo_bytes"); ev = g("evals")
                parts = String[]
                (cpu !== nothing && cpu != "-1.0") && push!(parts, "cpu $(cpu)%")
                rss === nothing || push!(parts, "rss $(mb(rss))")
                memo === nothing || push!(parts, "memo $(mb(memo))")
                ev === nothing || push!(parts, "$(ev) running")
                # System-wide (the whole HOST, not just this worker) — added for remote regions so the
                # box's overall load/memory is visible next to the process figures.
                scpu = g("sys_cpu"); load1 = g("load1"); smt = g("sys_mem_total"); smf = g("sys_mem_free")
                (scpu !== nothing && scpu != "-1.0") && push!(parts, "host-cpu $(scpu)%")
                (load1 !== nothing && load1 != "-1.0") && push!(parts, "load $(load1)")
                (smt !== nothing && smf !== nothing && smt != "0") &&
                    push!(parts, "host-mem $(hb(string(parse(Float64, smt) - parse(Float64, smf))))/$(hb(smt))")
                isempty(parts) || println(io, "      stats: ", join(parts, " · "))
                # The GPUs the worker's job can use (an array, so read as JSON rather than by pattern).
                gpus = try; get(JSON.parse(stj), "gpus", Any[]); catch; Any[]; end
                for gp in gpus
                    gp isa AbstractDict || continue
                    gb(x) = string(round(Float64(x) / 2^30; digits = 1))
                    line = "gpu$(get(gp, "i", 0)) $(get(gp, "name", ""))  $(get(gp, "util", -1))%"
                    get(gp, "mem_used", -1) >= 0 && (line *= " · $(gb(gp["mem_used"]))/$(gb(gp["mem_total"]))GB")
                    get(gp, "temp", -1) >= 0 && (line *= " · $(gp["temp"])°C")
                    get(gp, "power_w", -1) >= 0 && (line *= " · $(round(Int, gp["power_w"]))W")
                    get(gp, "proc_mem", -1) > 0 && (line *= " · this worker $(gb(gp["proc_mem"]))GB")
                    println(io, "      ", line)
                end
            end
        end
        println(io, "\nReap one with worker(action=\"reap\", host=…, port=…); restart a notebook's own worker with worker(action=\"restart\", notebook=…).")
        return String(take!(io))
    end

    """
        worker(; notebook="", host="", port=0, action="status", region="") -> String

    Inspect and control the worker PROCESS a notebook runs on — local or remote. One tool for the
    whole lifecycle so the right verb is always in reach:

    - `status` (default) — where `notebook` runs right now, its ports, env and connection state.
      Read-only.
    - `list` — the worker roster: this hub's own workers with no `host`, or that machine's with one.
      Which notebook each serves, whether it still runs, telemetry, whether it looks abandoned.
      Read-only.
    - `restart` — a fresh worker, and the cells that were using it re-run. Clears a wedged process
      or a polluted namespace; the notebook stays open. The usual repair. Give `notebook` to restart
      every worker it uses, or `host`+`port` from `list` for the ONE a roster row names — which is
      what you want for a single region worker, since the notebook's other cells are not in doubt.
    - `reap` — kill a worker and remove its files, leaving nothing behind. Identify it by
      `notebook`, or by `host`+`port` from `list`. Its notebook is left worker-less until the next
      run, so prefer `restart` unless you actually want it gone.

    Three actions take a `region` instead of a worker. `release` and `keep` act on the allocation
    of a scheduler region, and `log` works on any region:

    - `release` - return the allocation to the scheduler. A queued request is withdrawn, and the
      cells waiting on it wait to be run. A running job is cancelled after its workers are
      reaped, which stops the work of every notebook on its node. The region stays defined, and its
      next cell asks for a new allocation.
    - `keep` - restart the idle clock, which answers the idle-release warning: the idle release
      waits for another full period without use. A node with no live worker on it is still
      released at the next check of the hub, which runs every minute.
    - `log` - return the bring-up log of the region from this hub: queued, node granted,
      provisioning, spawn and connect. Read it when a region cell stays queued, connecting or
      disconnected.

    `status`, `list`, `restart` and `reap` take the same arguments for a local and a remote worker,
    so the caller does not need to know where a worker runs. Apart from the idle release of a
    scheduler region, no worker is reaped automatically, because a worker may hold results worth
    keeping.
    """
    function worker(; notebook::String = "", host::String = "", port::Int = 0,
                    action::String = "status", region::String = "")::String
        act = lowercase(strip(action))
        act in ("status", "list", "restart", "reap", "release", "keep", "log") ||
            return "Unknown action '$action'. Use status | list | restart | reap | release | keep | log."
        act in ("release", "keep", "log") && return _worker_region(act, region)
        act == "status" && return _worker_status(notebook)
        act == "list" && return _worker_list(host)
        act == "restart" && return _worker_restart(notebook, host, port)
        return _worker_reap(notebook, host, port)
    end

    # `release`, `keep` and `log` name a region, not a worker.
    function _worker_region(act::String, region::String)::String
        name = strip(region)
        isempty(name) && return "Give a region (see regions())."
        r = ReportEngine.region_get(name)
        r === nothing && return "No region '$name'. regions() lists them."
        act == "log" && return _region_log(r)
        r.scheduler === :none && return "'$(r.name)' has no scheduler, so it holds no allocation."
        return act == "keep" ? _region_keep(r) : _region_release(r)
    end

    function _region_log(r)::String
        t = ReportEngine.region_acquire_trace(r)
        isempty(t) && return "No bring-up of '$(r.name)' recorded since this hub started."
        return "Bring-up log of '$(r.name)', oldest line first:\n" * ReportEngine._strip_ansi(t)   # the colours are for the page
    end

    # Where a region asks its scheduler: its host, or this machine when it names none.
    _sched_at(r) = isempty(r.host) ? "this machine" : r.host

    function _region_keep(r)::String
        state = get(NotebookServer._region_alloc_facts(r.name), "allocState", "none")
        state == "pending" &&
            return "'$(r.name)' is queued for a node, and its idle clock starts when one is granted."
        state == "running" || return "'$(r.name)' holds no allocation, so there is nothing to keep."
        r.idle_release > 0 ||
            return "'$(r.name)' has no idle release, so its allocation is held until its job ends or " *
                   "is released."
        h = _HUB[]
        h === nothing ? NotebookServer._region_used!(r.name) : NotebookServer._keep_region!(h, r.name)
        return "✅ kept '$(r.name)': its idle clock restarts now, and the idle release waits for another " *
               "$(ReportEngine.Sweep.format_duration(r.idle_release)) without use."
    end

    # The scheduler is asked by job name, so `_region_release` also releases a job that a restarted
    # hub no longer holds. After a failed release, `_release_region!` reports what the scheduler
    # still lists, because holding nothing and not answering need different replies.
    function _region_release(r)::String
        h = _HUB[]
        queued = get(NotebookServer._region_alloc_facts(r.name), "allocState", "none") == "pending" ||
                 (h !== nothing && NotebookServer._region_waits(h, r.name))
        p = ReportEngine.region_placement(r)
        res = NotebookServer._release_region!(h, r)
        a, at = res.left, _sched_at(r)
        # A queued request counts as withdrawn when the scheduler does not list it either: a placement
        # task that is still submitting it releases what it submits, and cells that wait with no task
        # running stop all the same.
        queued && (res.ok || (a !== nothing && a.state === :none)) &&
            return "✅ withdrew the queued request of '$(r.name)' on $at. The cells that waited on it " *
                   "now wait to be run, and running one asks for a new allocation."
        if res.ok
            what = p !== nothing ? "job $(p.job) of '$(r.name)' on $(p.host)" :
                   "the allocation of '$(r.name)' on $at"
            return "✅ released $what. The region stays defined, and its next cell asks for a new allocation."
        end
        a === nothing &&
            return "❌ the allocation of '$(r.name)' was not released, because the scheduler on $at " *
                   "could not be identified."
        a.state === :none &&
            return "'$(r.name)' holds no allocation on $at, so there is nothing to release."
        a.state === :unreachable &&
            return "❌ the allocation of '$(r.name)' may still be held, because the scheduler on $at did " *
                   "not answer." * (isempty(r.host) ? "" :
                                    " Release it again once $(r.host) is reachable and signed in.")
        return "❌ the cancel request failed, and the scheduler on $at still lists job $(a.id) of " *
               "'$(r.name)' as $(a.state)."
    end

    # Restart by NOTEBOOK — every worker it uses — or by the host+port a roster row names, which is
    # one worker. The second matters on a cluster: a notebook with a wedged region worker should not
    # have to re-run the cells that were never in doubt to get that one node back.
    function _worker_restart(notebook::String, host::String, port::Int)::String
        if isempty(strip(notebook))
            h = strip(host)
            (isempty(h) || port <= 0) &&
                return "Give a notebook (id or .jl path), or a host and port from " *
                       "`worker(action=\"list\", host=…)`."
            n, msg = NotebookServer.restart_worker!(_HUB[], h, port)
            return (n > 0 ? "🔄 " : "✅ ") * msg
        end
        nb, err = _nb(notebook); nb === nothing && return err
        NotebookServer.restart_kernel!(nb)
        return "🔄 restarting '$(nb.id)' — fresh worker, namespace cleared, cells re-running now. " *
               "Poll with read() or worker(notebook=\"$(nb.id)\")."
    end

    # Reap by notebook, or by explicit host+port. The two kinds of worker are killed by different
    # machinery — a local one is a process this hub owns, a remote one is only reachable over ssh
    # and identified by its `worker-<port>.jl` script — but that is an implementation detail, and
    # the caller is told the same thing either way.
    function _worker_reap(notebook::String, host::String, port::Int)::String
        if !isempty(strip(notebook))
            nb, err = _nb(notebook); nb === nothing && return err
            k = nb.kernel
            k isa ReportEngine.GateKernel ||
                return "'$(nb.id)' has no worker process (in-process kernel) — nothing to reap."
            if !(k.target isa ReportEngine.RemoteTarget)
                ReportEngine.shutdown!(k)
                for ext in ("log", "json", "state", "stats")
                    try; rm(joinpath(ReportEngine._slate_logdir(), "worker-$(k.port).$ext"); force = true); catch; end
                end
                return "✅ reaped worker-$(k.port) for '$(nb.id)' (process killed, files removed). " *
                       "It has no worker until the next run — action=restart brings one straight back."
            end
            host = k.target.ssh_host; port = k.port
        end
        h = strip(host)
        isempty(h) && return "Give a notebook, or a host and port. `worker(action=\"list\")` shows what is there."
        port > 0 || return "Give the worker's port (see `worker(action=\"list\", host=\"$h\")`)."
        try; NotebookServer._drop_kernels_for_worker!(_HUB[], h, port); catch; end   # wake any eval bound to this worker before it dies
        ok = ReportEngine.reap_remote_worker(h, port)
        return ok ? "✅ reaped worker-$port on '$h' (process killed, files removed)." :
                    "❌ could not reap worker-$port on '$h' — no such worker, or the host is unreachable. " *
                    "`worker(action=\"list\", host=\"$h\")` shows what is actually there."
    end

    """
        region(name::String; host="", transport="", base_port="", preload="", data_root="", cache_root="", warm="", threads="", sysimage="", curve="", peer="", machine="", scheduler="", partition="", walltime="", cpus="", mem="", gpus="", account="", submit="", options="", prologue="", idle_release="", idle_warn="", liveness_grace="", clear="", delete="") -> String

    Define (or update) a named region — a global compute target: a `host` reached over `transport`
    (`tunnel`|`direct`), an optional `preload` (a LOCAL project dir replicated on the host so its
    packages load warm), a `data_root` (a REMOTE absolute path pinned as the workers' `datadir()`/`@sfile`),
    and `warm` (how many workers to keep booted and ready to adopt — 0 = cold spin on demand). Many
    regions may point at the same host with different config. Reconciles toward `warm` in the
    background. Notebooks reference a region by NAME via `region_on` + `region=<name>` cell tags.

    ONLY THE ARGUMENTS YOU PASS CHANGE: on an existing region, everything else keeps its value, so
    `region(name="gpu", base_port="9700")` moves the ports and leaves its scheduler alone. To reset a
    field to its default, name it in `clear` (`clear="partition,gpus"`).

    `base_port` is the base of a port stride (worker *i* → base_port+3i..+2): the range a `:direct`
    region opens in its firewall, and on either transport what keeps hosts that share a home
    directory from colliding. A taken port moves the worker to the next slot.
    `cache_root` (a REMOTE absolute path) pins the workers' `KAIMONSLATE_CACHE_HOME` — a SEPARATE
    content-addressed store per region, so co-located region workers don't share `~/.cache/kaimonslate/memo`
    (they otherwise dedup a cross-region blob to 0 bytes instead of moving it over the peer channel).

    A region whose host fronts a cluster asks its `scheduler` (`slurm`, `pbs`, `auto`, or `none` to
    run on the host itself) for a node: `partition`, `walltime` (`HH:MM:SS`), `cpus`, `mem` (`16G`),
    `gpus` (`1`, `a100:2`) and `account` say what to ask for; `mem="default"` sends no memory request,
    so the queue's own default applies. On SLURM, `submit` is how the node is asked for: `sbatch`
    (the default) or `salloc`, which an interactive QOS requires. Any other scheduler setting goes in
    `options`, as `key=value` entries separated by `;` (`options="constraint=gpu; qos=debug"`); a
    bare key is a switch (`exclusive`), and each is spelled for the region's scheduler when the node
    is requested. Passing `options` replaces the region's whole set. `prologue` is shell run on the
    granted node before the worker starts (`module load cudatoolkit`). `idle_release` (`10m`, `1h`)
    gives the node back after no region cell has run for that long; `idle_warn` asks the open page
    that long beforehand. `0` turns either off. `liveness_grace` (`3m`) is how long a worker here may
    go without answering before its connection is dropped; `0` takes what preparing the region
    measured, or the hub's default.

    Pass `delete=true` to REMOVE the named region from the registry (all other args ignored): its
    workers are reaped, attached ones included, and a scheduler region's allocation is released.

    `warm` is ignored on a SCHEDULER region: its node is an allocation rather than a host to keep
    workers on, and holding workers there holds the node.

    `sysimage="true"` gives the region's workers a sysimage of the notebook's packages, built by
    `region_prepare` on the node (on a scheduler region) and booted by every worker after it; a worker
    then loads its packages in a fraction of the time. `threads` is the workers' thread counts as
    `"<compute>,<interactive>"` (empty: the hub's default). `curve="false"` sends the region's data
    channel unencrypted. `peer` is the address other regions dial to reach this one, its public address
    when they are on different networks. `machine` names a machine from `machine(action="list")`, whose
    host, scheduler and default account the region then takes.
    """
    function region(name::String; host::String = "", transport::String = "", base_port::String = "",
                    preload::String = "", data_root::String = "", cache_root::String = "", warm::String = "",
                    threads::String = "", sysimage::String = "", curve::String = "", peer::String = "",
                    scheduler::String = "", partition::String = "", walltime::String = "",
                    cpus::String = "", mem::String = "", gpus::String = "", account::String = "",
                    submit::String = "", options::String = "", prologue::String = "",
                    idle_release::String = "", idle_warn::String = "", liveness_grace::String = "",
                    machine::String = "", clear::String = "", delete::String = "")::String
        nm = strip(name); isempty(nm) && return "Give a region name."
        # A string like every other argument here: the gate pairs keyword types by position.
        delete = lowercase(strip(delete)) in ("true", "1", "yes")
        (isempty(strip(machine)) || ReportEngine.cluster_get(strip(machine)) !== nothing) ||
            return "⛔ no machine '$(strip(machine))' — `machine(action=\"list\")` shows them"
        if delete
            ReportEngine.region_get(nm) === nothing && return "No region '$nm' to delete."
            ReportEngine.region_remove!(nm)   # reaps this region's workers, then drops the record
            return "🗑️ region '$nm' deleted (workers reaped; a scheduler region's node released too)."
        end
        kw = Dict{Symbol,Any}()
        D = ReportEngine.REGION_DEFAULTS
        for f in split(clear, ','; keepempty = false)
            k = Symbol(strip(f))
            (haskey(D, k) && k !== :uuid) || return "⛔ clear: '$(strip(f))' is not a region field"
            kw[k] = D[k]
        end
        given(v) = !isempty(strip(v))
        for (k, v) in ((:host, host), (:data_root, data_root), (:cache_root, cache_root),
                       (:threads, threads), (:peer, peer), (:partition, partition),
                       (:walltime, walltime), (:mem, mem), (:gpus, gpus), (:account, account),
                       (:prologue, prologue), (:machine, machine))
            given(v) && (kw[k] = String(strip(v)))
        end
        SW = ReportEngine.Sweep
        for (k, v) in ((:idle_release, idle_release), (:idle_warn, idle_warn), (:liveness_grace, liveness_grace))
            given(v) || continue
            SW.is_duration(v) || return "⛔ $k must be a duration like 10m or 1h, not '$v'"
            kw[k] = round(Int, SW.parse_duration(strip(v)))
        end
        if haskey(kw, :idle_release) || haskey(kw, :idle_warn)
            cur = ReportEngine.region_get(nm)
            rel = get(kw, :idle_release, cur === nothing ? 0 : cur.idle_release)
            wrn = get(kw, :idle_warn, cur === nothing ? 0 : cur.idle_warn)
            (rel > 0 && wrn >= rel) &&
                return "⛔ idle_warn ($(SW.format_duration(wrn))) must be shorter than idle_release ($(SW.format_duration(rel)))"
        end
        if given(options)
            kw[:options] = try
                ReportEngine.parse_region_options(options)
            catch e
                e isa ArgumentError || rethrow()
                return "⛔ options: $(e.msg)"
            end
        end
        for (k, v) in ((:base_port, base_port), (:warm, warm), (:cpus, cpus))
            given(v) || continue
            n = tryparse(Int, strip(v))
            (n === nothing || n < 0) && return "⛔ $k must be a non-negative whole number, not '$v'"
            kw[k] = n
        end
        for (k, v) in ((:sysimage, sysimage), (:curve, curve))
            given(v) || continue
            b = _dbg_flag(v)
            b === missing && return "⛔ $k must be true or false, not '$v'"
            kw[k] = b
        end
        if given(transport)
            tr = Symbol(strip(transport))
            tr in (:tunnel, :direct) || return "⛔ transport must be tunnel or direct, not '$transport'"
            kw[:transport] = tr
        end
        if given(scheduler)
            sc = Symbol(lowercase(strip(scheduler)))
            sc in (:none, :auto, :slurm, :pbs) || return "⛔ scheduler must be none, auto, slurm or pbs, not '$scheduler'"
            kw[:scheduler] = sc
        end
        if given(submit)
            sb = lowercase(strip(submit))
            sb in ("sbatch", "salloc") || return "⛔ submit must be sbatch or salloc, not '$submit'"
            kw[:submit] = sb
        end
        if given(preload)
            pl = strip(preload)
            isdir(expanduser(pl)) || return "preload project dir not found: $pl"
            kw[:preload] = abspath(expanduser(pl))
        end
        r = ReportEngine.region_set!(nm; kw...)
        r.warm > 0 && Threads.@spawn try; ReportEngine.region_reconcile!(r.name); catch; end
        return "✅ region '$(r.name)' → $(isempty(r.host) ? "(no host)" : r.host) ($(r.transport))" *
               (r.scheduler === :none ? "" :
                string(", ", r.scheduler, isempty(r.partition) ? "" : " partition=$(r.partition)",
                       isempty(r.walltime) ? "" : " walltime=$(r.walltime)",
                       isempty(r.gpus) ? "" : " gpus=$(r.gpus)",
                       isempty(r.account) ? "" : " account=$(r.account)",
                       isempty(r.submit) ? "" : " submit=$(r.submit)",
                       isempty(r.options) ? "" :
                           " options=" * join((isempty(v) ? k : "$k=$v" for (k, v) in sort!(collect(r.options))), "; "))) *
               (isempty(r.prologue) ? "" : ", prologue set") *
               (r.idle_release > 0 ? ", idle release $(SW.format_duration(r.idle_release))" *
                                     (r.idle_warn > 0 ? " (warn $(SW.format_duration(r.idle_warn)) before)" : "") : "") *
               (r.liveness_grace > 0 ? ", liveness grace $(SW.format_duration(r.liveness_grace))" : "") *
               (r.base_port > 0 ? ", base_port=$(r.base_port)" : "") *
               (r.warm > 0 ? ", warm=$(r.warm) (reconciling)" : "") *
               (r.sysimage ? ", sysimage=on" : "") *
               (r.curve ? "" : ", curve=off") *
               (isempty(r.peer) ? "" : ", peer=$(r.peer)") *
               (isempty(r.data_root) ? "" : ", data_root=$(r.data_root)") *
               (isempty(r.cache_root) ? "" : ", cache_root=$(r.cache_root)")
    end

    """
        peer_introduce(regions) -> String

    Arm the friend-group SSH mesh across the named regions (comma-separated), so a cross-region value can
    move worker→worker over an SSH-bridged CURVE pull when a blob port is firewalled (PEER_TUNNEL_PLAN §5).
    For every CROSS-HOST pair it generates an on-host ed25519 key, installs a least-privilege
    `authorized_keys` grant (`restrict` + `command="false"` + `permitopen` to the one blob port), and pins
    the source's host key in a slate-owned `known_hosts` — all UUID-tagged and removable. Idempotent.
    Directly-reachable pairs never use the bridge (the route resolver picks direct); this only ARMS it.
    """
    function peer_introduce(regions::String)::String
        names = String[strip(s) for s in split(regions, ',') if !isempty(strip(s))]
        length(names) < 2 && return "Give ≥2 region names (comma-separated)."
        for n in names; ReportEngine.region_get(n) === nothing && return "No region '$n'."; end
        installed = try; ReportEngine.introduce_group!(names)
        catch e; return "❌ introduce failed: " * first(sprint(showerror, e), 200); end
        isempty(installed) && return "No cross-host pairs to mesh among: $(join(names, ", "))."
        return "✅ mesh armed ($(length(installed)) grant(s)):\n" * join(
            ["  $(g.puller)←$(g.source)  permitopen 127.0.0.1:$(g.port)" *
             (g.placeholder ? " (placeholder — finalized at first transfer)" : "") for g in installed], "\n")
    end

    """
        peer_teardown(region) -> String

    Remove every peer-mesh artifact naming `region` — its keypair, its `authorized_keys` grants across
    peers, its host-key pins — all findable by the region's one UUID tag. Best-effort. Runs automatically
    on region delete; call this to tear a mesh down without deleting the region.
    """
    function peer_teardown(region::String)::String
        ReportEngine.region_get(region) === nothing && return "No region '$region'."
        try; ReportEngine.teardown_region_mesh!(region)
        catch e; return "❌ teardown failed: " * first(sprint(showerror, e), 200); end
        return "🧹 mesh artifacts for '$region' removed."
    end

    """
        peer_plan(regions) -> String

    Dry-run the peer mesh for the named regions (comma-separated): the last-cached route verdict per pair,
    the slate artifacts present on each host, and the exact `ssh -N -L` command each cross-host pull would
    run. The mesh audit / ownership-reconciliation view (PEER_TUNNEL_PLAN §6.2). `refresh="1"` first clears
    the cached route verdicts so the next transfer re-probes (the DAG "recalculate" action).
    """
    function peer_plan_tool(regions::String; refresh::String = "0")::String
        names = String[strip(s) for s in split(regions, ',') if !isempty(strip(s))]
        isempty(names) && return "Give region names (comma-separated)."
        ref = lowercase(strip(refresh)) in ("1", "true", "yes", "on")
        try; return ReportEngine.peer_plan(names; refresh = ref)
        catch e; return "❌ peer_plan failed: " * first(sprint(showerror, e), 200); end
    end

    """
        prune_envs(; apply = "0", unmatched = "0", roots = "") -> String

    Notebooks' own package environments (under ~/.julia/environments/kaimonslate) that no notebook
    needs any more: those whose notebook is gone, and those holding only an empty Project.toml, which
    opening the notebook recreates. An environment with no record of its notebook is matched against
    the notebooks under `roots` (comma-separated directories, default your home) and kept when found;
    one that matches none is reported, and removed only with `unmatched="1"`. An environment holding
    anything besides environment files (a project-less notebook's assets) is always kept. Reports what
    it would do; `apply="1"` removes. Run `Pkg.gc()` afterwards to free the package versions only
    those environments used.
    """
    function prune_envs(; apply::String = "0", unmatched::String = "0", roots::String = "")::String
        yes(x) = lowercase(strip(x)) in ("1", "true", "yes", "on")
        rs = String[expanduser(strip(r)) for r in split(roots, ',') if !isempty(strip(r))]
        rows = ReportEngine.prune_notebook_envs(; apply = yes(apply), unmatched = yes(unmatched),
                                                  roots = isempty(rs) ? [homedir()] : rs)
        isempty(rows) && return "No notebook environments under $(ReportEngine.notebook_envs_root())."
        hum(b) = b < 2^20 ? "$(round(b / 1024; digits = 1)) KB" : "$(round(b / 2^20; digits = 1)) MB"
        io = IOBuffer()
        println(io, (yes(apply) ? "Pruned " : "Would prune ") * ReportEngine.notebook_envs_root())
        for v in (:remove, :unmatched, :keep)
            g = [r for r in rows if r.verdict === v]
            isempty(g) && continue
            println(io, "  ", v === :remove ? (yes(apply) ? "removed" : "remove") : String(v), ": ",
                    length(g), " (", hum(sum(r.bytes for r in g)), ")")
            v === :keep && continue
            reasons = Dict{String,Int}()
            for r in g; k = String(first(split(r.why, ':'))); reasons[k] = get(reasons, k, 0) + 1; end
            for (k, n) in sort!(collect(reasons); by = last, rev = true); println(io, "    $n × $k"); end
            v === :unmatched && println(io, "    ", join(first(basename.(getfield.(g, :dir)), 12), ", "),
                                        length(g) > 12 ? ", …" : "")
        end
        return String(take!(io))
    end

    """
        transfers() -> String

    Live view of region→region blob transfers the hub is orchestrating (or recently ran) over the
    transfer-control plane: each row is `dst ← src`, the value name, size, progress + %, measured
    throughput, and route (direct / ssh-bridge). Active first, then recently completed. The data moves
    worker→worker OFF the MCP gate — this reads the hub's live view.
    """
    function transfers()::String
        vs = ReportEngine.xfer_views()
        isempty(vs) && return "No transfers active or recent."
        hum(b) = b < 0 ? "?" : b < 1024 ? "$(b) B" : b < 2^20 ? "$(round(b / 1024; digits = 1)) KB" :
                 b < 2^30 ? "$(round(b / 2^20; digits = 1)) MB" : "$(round(b / 2^30; digits = 2)) GB"
        io = IOBuffer()
        for v in vs
            el = (v.finished > 0 ? v.finished : time()) - v.started
            rate = (el > 0 && v.done > 0) ? v.done / el : 0.0
            state = !isempty(v.err) ? "❌ " * first(v.err, 60) : v.finished > 0 ? "✓ done" : "▶ running"
            pct = v.total > 0 ? " ($(round(Int, 100 * v.done / v.total))%)" : ""
            println(io, "$(v.dst) ← $(v.src)  ·  $(v.name)  [$(v.via)]")
            println(io, "   $(hum(v.done))$(v.total > 0 ? " / " * hum(v.total) : "")$(pct)  ·  " *
                        "$(rate > 0 ? hum(round(Int, rate)) * "/s" : "—")  ·  $(round(el; digits = 1))s  ·  $(state)")
        end
        return String(take!(io))
    end

    """
        region_on(notebook, regions) -> String

    Choose which named regions this notebook uses — a comma-separated list of names from the global
    registry (define them with `region`). Cells tagged `region=<name>` then run on that region's
    worker; boundary values cross automatically as content-addressed blobs (a DataFrame crosses as
    Arrow IPC; unchanged values dedup to nothing), so a huge frame produced AND consumed inside one
    region never moves. Mutations auto-follow their data. Durable (notebook footer). `regions=""`
    clears. Pure `using` cells run on every side; keep `@bind` cells on the main kernel.
    """
    function region_on(notebook::String, regions::String)::String
        nb, err = _nb(notebook); nb === nothing && return err
        names = NotebookServer.set_notebook_regions!(nb, regions)   # teardown old region kernels + persist the footer
        isempty(names) && return "✅ regions cleared — all cells run on the main kernel again."
        unknown = [nm for nm in names if ReportEngine.region_get(nm) === nothing]
        n = count(c -> !isempty(NotebookServer._cell_region(c)), nb.report.cells)
        return "✅ $(basename(nb.path)) uses region(s): " * join(names, ", ") *
               (isempty(unknown) ? "" : "  ⚠ not defined in the registry: " * join(unknown, ", ")) *
               ". Tag cells with `region=<name>` ($n tagged now)."
    end

    # ── cell debugger ─────────────────────────────────────────────────────────────────────────
    #
    # The stepping verbs, for an agent rather than a browser. They call the same functions the
    # HTTP routes do (server_debug.jl), so a specialist and a reader cannot end up with different
    # semantics — and every call broadcasts, so a person watching sees the agent work in the
    # notebook's own debugger rather than reading about it afterwards.
    #
    # Every call here is an AGENT: the browser reaches the session over HTTP, not MCP. That
    # identity is what the ownership rule turns on — a session a person started is not one of
    # these tools' to end or take over without asking (see `may_disturb`).
    # Why a generalist is turned away from the stepping verbs (see `debug_specialist_only`), or
    # "" when it may proceed.
    #
    # Refused rather than hidden: a tool that is simply absent sends an agent looking for another
    # way to do the same thing, while a refusal naming `spec_summon` tells it what the right move
    # is. Only KAIMON AGENTS are judged — a person driving from the browser or an MCP client is
    # not an agent that can wander, and blocking them would break the manual path the UI is.
    function _dbg_refusal(nb)
        debug_specialist_only() || return ""
        # Gate on the AGENT id, not on `_dbg_who`. `_dbg_who` falls back to the raw session id when
        # no Kaimon agent owns the call, so an external MCP client came out as `agent:<session>` and
        # was refused — the setting is about the notebook's own agent, and a person driving the
        # tools from outside is not it.
        a = _agent_id()
        isempty(a) && return ""                                     # nobody's agent: a person
        a == String(NotebookServer.specialist_here(nb, NotebookServer.DEBUG_ROLE)) && return ""  # itself
        # Naming the supervisor's verbs, not the specialist's. This used to name the asking and
        # signing-off verbs, which are the things the SPECIALIST calls — so an orchestrator that followed
        # it signed off on an investigation it had not run, filing a second finding that said what
        # the first one already did.
        return "⛔ Stepping is the debugging specialist's. Call " *
               "`spec_summon(notebook, role=\"debugger\", subject=cell, task=…)` to put one on it, " *
               "then supervise: `spec_wait` blocks until it asks or finishes, `spec_answer` " *
               "unblocks a question, `spec_tell` redirects it. When it has finished, read " *
               "`spec_findings` and put a course of action to the person with `spec_propose`. " *
               "(Turn this off with `KaimonSlate.set_debug_specialist_only!(false)`.)"
    end

    _dbg_who() = (a = _agent_id(); "agent:" * (isempty(a) ? (c = _caller(); isempty(c) ? "mcp" : c) : a))

    """
    Which KIND of specialist is calling, from the agent id behind the call.

    A specialist knows what it is without being told, and asking it to name its own role in every
    message would be a parameter that can only be got wrong. `nb.agents` maps role to agent id, so
    this is that map read backwards. Empty when the caller is not a specialist at all — an
    orchestrator, or a person — which is the case the callers treat as "say which one you mean".
    """
    function _spec_role_of(nb)::String
        a = _agent_id()
        isempty(a) && return ""
        for (role, id) in nb.agents
            String(id) == a && return String(role)
        end
        return ""
    end

    """
    The role a message is FOR, when the caller did not name one.

    An orchestrator talking to the only specialist in the notebook should not have to name it, and
    naming the wrong one is worse than being asked. So: what was asked for, else the only one here,
    else empty — and a caller that gets empty back says which it meant.
    """
    function _spec_role_for(nb, want::AbstractString)::String
        isempty(strip(want)) || return String(strip(want))
        live = [String(r) for (r, id) in nb.agents if !isempty(String(id))]
        return length(live) == 1 ? live[1] : ""
    end

    # A frame, rendered for reading rather than for a renderer. Values are summaries — type, size,
    # a clipped repr — because the frame may be on a compute node and the point is to decide what
    # to ask for next, not to haul it here.
    # A blocked question comes FIRST, above the frame. A specialist waiting on an answer is not
    # doing anything else, so it is the most important fact about the session.


    """
        dbg_start(notebook, cell) -> String

    Begin stepping `cell` line by line, on whichever kernel it runs on — a `region=` cell steps on
    that region's worker, with its locals and evaluations staying there. Returns the frame BEFORE
    the first line runs.

    Re-starting the same cell is how you watch a block again. If someone else is using the
    session, this BLOCKS while they are asked whether you may take it.
    """
    function dbg_start(notebook::String, cell::String)::String
        nb, err = _nb(notebook); nb === nothing && return err
        r = _dbg_refusal(nb); isempty(r) || return r
        return _dbg_render(NotebookServer.start_debug!(nb, strip(cell); by = _dbg_who()))
    end

    """
        dbg_step(notebook; mode="next", call="", admit="", drop="") -> String

    Advance the session. `next` runs the line and stops on the next one in this frame; `into`
    descends into the call on this line when its module is being interpreted; `out` finishes this
    frame and stops at the caller; `continue` runs on until a breakpoint or the end of the cell.

    On a loop, a breakpoint plus `continue` is the tool — stepping 10,000 iterations is not. But a
    breakpoint inside a loop is hit on every iteration, so once you have seen what that line does,
    turn it off with `dbg_break(enabled=false)` and continue. The line and its condition stay set,
    so you can turn it back on without retyping either.

    `mode="calls"` advances nowhere and lists what THIS line calls: each entry is a name, the module
    it would land in, and whether that module is being interpreted. `push!(xs, f(y))` offers `f` and
    `push!`, and a plain `into` picks for you. Name one with `call=` to step into that one instead.
    The list is in call order and the first match wins, so reach a repeated name with `next` first.

    A module the session runs compiled (Base, a stdlib, a registered package) cannot be stepped into
    until it is interpreted. `admit` names one to start interpreting; `drop` hands one back. Admit
    when you have reason to disbelieve a library, not by habit, and drop it once you have your
    answer: everything in an interpreted module steps, which is slow and fills the stack.
    """
    function dbg_step(notebook::String; mode::String = "next", call::String = "",
                      admit::String = "", drop::String = "")::String
        nb, err = _nb(notebook); nb === nothing && return err
        r = _dbg_refusal(nb); isempty(r) || return r
        isempty(strip(drop)) ||
            return _dbg_render(NotebookServer.interpret_debug!(nb; drop = strip(drop)))
        m = String(strip(mode))
        want = String(strip(call))
        if m == "calls" || !isempty(want)
            ts = get(NotebookServer.into_targets_debug(nb), "targets", [])
            if m == "calls"
                isempty(ts) && return "this line calls nothing you can step into"
                return "this line calls:\n" * join(
                    [string("  ", get(t, "name", ""), "  in ", get(t, "mod", ""),
                            get(t, "interpreted", false) === true ? "" :
                            "  (compiled — pass admit=\"" * String(get(t, "mod", "")) * "\" to step in)")
                     for t in ts], "\n")
            end
            i = findfirst(t -> String(get(t, "name", "")) == want, ts)
            i === nothing && return "⛔ this line does not call `$want`. It calls: " *
                join([String(get(t, "name", "")) for t in ts], ", ")
            t = ts[i]
            return _dbg_render(NotebookServer.into_debug!(nb; pc = Int(get(t, "pc", 0)), admit = admit))
        end
        return _dbg_render(NotebookServer.step_debug!(nb, m))
    end

    """
        prof_run(notebook, cell; mode="cpu") -> String

    Run `cell` under the profiler, on whichever kernel it runs on (a `region=` cell on its node),
    and wait for it. The run is a real one: the cell's output, bindings and stored result are what
    this run leaves. Returns the profile's summary, with the run before it for comparison, what
    compiled during the run and which calls were dispatched at runtime.

    `mode`: `cpu` (where the time goes), `wall` (time spent waiting too: I/O, locks, other tasks),
    `alloc` (what allocates, by bytes and type), `gpu` (`cpu` plus the device's kernels and copies,
    when the notebook uses CUDA).

    The first run of a cell includes compiling its code; run it again for the steady state.
    """
    function prof_run(notebook::String, cell::String; mode::String = "cpu")::String
        nb, err = _nb(notebook); nb === nothing && return err
        r = NotebookServer.profile_now!(nb, strip(cell); mode = mode)
        get(r, "kind", "") == "waiting" && return String(r["why"]) * ". `prof_summary` reads it once it has."
        get(r, "kind", "") == "result" || return "⛔ " * String(get(r, "error", "the profile did not complete"))
        return NotebookServer.profile_summary_text(nb, strip(cell))
    end

    """
        prof_check(notebook, cell) -> String

    Compile `cell`'s code where it runs, without running it, and check it statically. When the
    notebook's environment has JET, lists each place the code dispatches at runtime (a type
    instability) or captures a variable in a box, at the line in the notebook's code it comes from
    and, for one inside a library, the call it ends in. Without JET it says so; JET is the
    notebook's to add.
    """
    function prof_check(notebook::String, cell::String)::String
        nb, err = _nb(notebook); nb === nothing && return err
        r = NotebookServer.prepare_now!(nb, strip(cell))
        get(r, "kind", "") == "prepared" || return "⛔ " * String(something(get(r, "error", nothing), "the compile did not complete"))
        return NotebookServer.profile_static_text(nb, strip(cell))
    end

    """
        prof_summary(notebook, cell) -> String

    The last profile of `cell`: how long it ran (beside its last run without the profiler and the
    last profile taken the same way), the sampling period, the share of samples spent waiting, the
    lines that took the most time of their own over the rest (with their total, and whether that
    time was runtime dispatch, GC or compiling), and the hot path under each of the cell's heaviest
    lines. A GPU profile adds how busy the device was and its idle gaps, the waits for it (inside
    the cell's code, or draining its work at the end, each on the line and call that waited), and
    the kernels by line and by name.
    """
    function prof_summary(notebook::String, cell::String)::String
        nb, err = _nb(notebook); nb === nothing && return err
        return NotebookServer.profile_summary_text(nb, strip(cell))
    end

    """
        prof_tree(notebook, cell; at="", depth=6, min=1.0) -> String

    The call tree of the last profile, keyed by source line: each entry is one line of one function
    with its share of the run and of its own time. `at` starts it somewhere: `cell:<id>:<line>`, a
    `file:line` (a suffix of the path is enough), or a function name. Entries under `min` percent of
    the run are left out, and it stops `depth` levels down.
    """
    function prof_tree(notebook::String, cell::String; at::String = "", depth::Int = 6, min::Float64 = 1.0)::String
        nb, err = _nb(notebook); nb === nothing && return err
        return NotebookServer.profile_tree_text(nb, strip(cell); at = at, depth = depth, min = min)
    end

    """
        prof_source(notebook, cell, file; line=0, around=20) -> String

    `file` as the machine the cell ran on has it, with each line's share of the last profile (total
    and self) and its marks, `around` lines either side of `line`. `file` may be a suffix of the path
    as the summary or tree shows it, or `cell:<id>` for a cell.
    """
    function prof_source(notebook::String, cell::String, file::String; line::Int = 0, around::Int = 20)::String
        nb, err = _nb(notebook); nb === nothing && return err
        return NotebookServer.profile_source_text(nb, strip(cell), file; line = line, around = around)
    end

    """
        prof_eval(notebook, cell, code) -> String

    Evaluate `code` on the kernel `cell` runs on, in the notebook's namespace, and return what it
    printed and its value. This is where a hypothesis is checked at the values the cell uses:
    `@code_warntype f(x)`, `@allocated f(x)`, `@time f(x)`, `typeof(x)`. It changes nothing in the
    notebook unless the code does, so do not assign to the notebook's names here.
    """
    function prof_eval(notebook::String, cell::String, code::String)::String
        nb, err = _nb(notebook); nb === nothing && return err
        return NotebookServer.profile_eval(nb, strip(cell), code)
    end

    """
        dbg_frame(notebook) -> String

    Where the session is now, without advancing: the line, the call stack, every local in the
    paused frame, and the cell's own module-level bindings.
    """
    function dbg_frame(notebook::String)::String
        nb, err = _nb(notebook); nb === nothing && return err
        r = _dbg_refusal(nb); isempty(r) || return r
        return _dbg_render(NotebookServer.frame_debug(nb))
    end

    """
        dbg_eval(notebook, expr) -> String

    Evaluate `expr` in the paused frame's scope — the frame's locals are bound first, so a probe
    sees exactly what the code sees at that line. This is how you test a hypothesis: the value may
    live on another machine, and this asks it there rather than moving it.
    """
    function dbg_eval(notebook::String, expr::String)::String
        nb, err = _nb(notebook); nb === nothing && return err
        r = _dbg_refusal(nb); isempty(r) || return r
        r = NotebookServer.eval_debug(nb, expr)
        get(r, "ok", false) === true || return "⛔ " * string(get(r, "error", "evaluation failed"))
        v = get(r, "value", nothing)
        v === nothing && return "(no value)"
        out = string(get(v, "repr", ""), "  ::", get(v, "type", ""), get(v, "size", ""))
        # Where the value came from, attached to the value itself. A wrong number is only half an
        # answer; the other half is which cell produced it, and that is a fact the notebook holds
        # and the agent would otherwise have to think to go and ask for.
        note = NotebookServer.provenance_note(nb, expr)
        return isempty(note) ? out : out * "\n" * note
    end

    """
        request_file_access(notebook, why) -> String

    Ask the user for the shell and file tools, which you do not have by default.

    Say what you need to do and why the slate tools cannot do it. The user decides, so "I would
    like to look around" is a no. The narrow cases this is for are editing the package's own
    `src/`, and reading a file the notebook uses that no slate tool exposes.

    Blocks until they answer. Allowed, the tools arrive with your NEXT message, because the preset
    binds when the agent starts. A refusal is an answer: do not ask again.
    """
    function request_file_access(notebook::String, why::String)::String
        nb, err = _nb(notebook); nb === nothing && return err
        isempty(strip(why)) && return "⛔ say what you need file access for"
        reply = NotebookServer.ask_and_wait(nb, "", "choice", _dbg_who(),
            "The agent is asking for shell and file access.\n\n" * strip(why);
            options = [("allow", "Allow file + shell tools for this notebook"),
                       ("deny",  "Keep it to the slate tools")])
        pick, note = _decision(reply)
        pick == "allow" || return "Refused — work with the slate tools." *
                                  (isempty(note) ? "" : " They said: " * note)
        # The preset binds when the agent process starts, so this one keeps what it has. Say so
        # rather than letting the agent try `Read` on the next line and be refused.
        NotebookServer.grant_agent_permission!(nb, "lab")
        return "Allowed. Finish this message. The file tools are there from the next one." *
               (isempty(note) ? "" : "\n\nThey added: " * note)
    end

    # An answer that carries a comment: the choice on the first line, anything the person added
    # after it. Yes/no with no way to qualify it forces a false binary — the useful answer to a
    # proposal is very often "go ahead, but not that part".
    function _decision(reply::AbstractString)
        parts = split(String(reply), '\n'; limit = 2)
        pick = lowercase(strip(first(parts)))
        note = length(parts) > 1 ? strip(parts[2]) : ""
        return (String(pick), String(note))
    end

    """
        spec_findings(notebook) -> String

    Every finding on this notebook: the claim, the cell it names, the checker's verdict if one has
    arrived, and what was decided about it.

    This is what you read after `spec_wait` says a specialist is done. The finding is the record; the
    specialist's chat message is the same thing in prose, and re-summarising it for the person is
    work nobody asked for. Read this, judge it against what the notebook is FOR — which the
    specialist does not know and you do — and then propose what to do with `spec_propose`.
    """
    function spec_findings(notebook::String)::String
        nb, err = _nb(notebook); nb === nothing && return err
        fs = NotebookServer.findings_json(nb)
        isempty(fs) && return "No findings on this notebook."
        io = IOBuffer()
        for f in fs
            println(io, "[", f["id"], "] ", f["role"], " → cell `", f["cell"], "`")
            println(io, "  claim: ", f["claim"])
            isempty(f["evidence"]) || println(io, "  evidence: ", f["evidence"])
            isempty(f["unread_upstream"]) ||
                println(io, "  never looked at: ", join(f["unread_upstream"], ", "))
            isempty(f["verdict"]) ?
                println(io, "  verdict: (none)") :
                println(io, "  verdict: ", f["verdict"], " — ", f["verdict_why"])
            isempty(f["plan"]) || println(io, "  plan: ", f["plan"])
            isempty(f["decision"]) || println(io, "  decided: ", f["decision"])
        end
        return String(take!(io))
    end

    """
        spec_propose(notebook, finding, plan, why) -> String

    Put a plan to the person and block until they answer. Returns what they said.

    This is the end of a debugging session: a specialist found something, a checker read the claim,
    and you are the only one who knows what this notebook is for. Judge it, then propose ONE course
    of action.

    Say the plan in `plan` — ONE sentence, imperative, the thing you would do. Put the argument in
    `why`, which is where there is room for it. A plan that runs to a paragraph is a plan the person
    has to parse before they can agree with it. If the checker disputed, say so and say why
    you think what you think — a located disagreement tells the person exactly where their judgement
    is needed, and presenting a tidy consensus you had to manufacture wastes the one thing they are
    better at than you. If the plan needs file access you do not have, say that in the plan: this is
    the question, and asking a second time for the tools to carry it out is one interruption too
    many.

    They can agree, decline, or say something else entirely — the last is usually the useful one, so
    do not treat a reply that is not "go ahead" as a refusal. Silence is not agreement: if nobody
    answers, this returns no and you must not act.
    """
    function spec_propose(notebook::String, finding::String, plan::String, why::String)::String
        nb, err = _nb(notebook); nb === nothing && return err
        isempty(strip(plan)) && return "⛔ a proposal needs a plan"
        f = NotebookServer.finding_by_id(nb, strip(finding))
        f === nothing && return "⛔ no finding `$(strip(finding))` on this notebook"
        NotebookServer.set_plan!(nb, f.id, strip(plan))
        # Not emphasised: a plan runs to a few sentences and bolding the lot makes a wall of heavy
        # type rather than a heading. The card gives the first paragraph its prominence.
        q = string(strip(plan), "\n\n", strip(why))
        reply = NotebookServer.ask_and_wait(nb, "", "choice", _dbg_who(), q;
            options = [("go", "Go ahead"), ("no", "Don't")])
        # An unanswered proposal is a refusal. Nobody was there, and a plan nobody approved must not
        # be carried out because the timer ran out rather than because anyone agreed.
        pick, note = _decision(reply)
        isempty(pick) && (pick = "no")
        NotebookServer.set_decision!(nb, f.id, isempty(note) ? pick : pick * " — " * note)
        aside = isempty(note) ? "" : "\n\nThey added: " * note *
                "\nThat is part of the instruction, not a remark to acknowledge."
        pick == "no" && return "They said no (or did not answer). Do not carry out the plan." * aside
        pick == "go" && return "Approved. Carry out the plan." * aside
        return "They answered in their own words — this is the instruction, not the plan you " *
               "proposed:\n\n" * pick * (isempty(note) ? "" : "\n" * note)
    end

    """
        check_ok(notebook; note="") -> String

    You reviewed the changes and found nothing wrong. Say so and stop.

    Recorded rather than discarded. "Looked, clean" is information: without it, silence is
    indistinguishable from a crash, a stall, or a model that lost the thread, and a reviewer you
    cannot tell from a dead one gets ignored either way.
    """
    function check_ok(notebook::String; note::String = "")::String
        nb, err = _nb(notebook); nb === nothing && return err
        NotebookServer.checker_ok!(nb, note)
        return "✓ recorded: nothing to report."
    end

    """
        check_verdict(notebook, finding, verdict, why) -> String

    Your independent read of another agent's finding: `confirmed` or `disputed`.

    You were given its claim and not its reasoning, on purpose — you are the second opinion, and a
    reviewer shown the argument agrees with the argument. So the only confirmation worth anything is
    one where you went and looked: say in `why` what you checked. "Looks right" confirms nothing and
    makes a guess appear reviewed, which is worse than staying quiet.

    Dispute freely. You cost a sentence; a confident wrong finding costs a change to the wrong code.
    The usual reason to dispute is that the named cell is where a bad value SHOWED UP rather than
    where it was produced.
    """
    function check_verdict(notebook::String, finding::String, verdict::String, why::String)::String
        nb, err = _nb(notebook); nb === nothing && return err
        v = lowercase(strip(verdict))
        v in ("confirmed", "disputed") || return "⛔ verdict must be \"confirmed\" or \"disputed\""
        isempty(strip(why)) && return "⛔ say what you checked, in a sentence"
        f = NotebookServer.set_verdict!(nb, strip(finding), v, strip(why))
        f === nothing && return "⛔ no finding `$(strip(finding))` on this notebook"
        return "Recorded: $v."
    end

    """
        check_flag(notebook, cell, what) -> String

    Report one thing that is wrong, in one cell.

    `cell` is required. A finding that cannot point at a cell is an opinion, and the reader has no
    way to act on it. Say what is wrong and what you saw that says so — this is read between
    someone else's turns, so it has to be worth the interruption on its own.

    One call per finding. Two unrelated problems are two flags, not one paragraph.
    """
    function check_flag(notebook::String, cell::String, what::String)::String
        nb, err = _nb(notebook); nb === nothing && return err
        r = NotebookServer.checker_flag!(nb, strip(cell), what)
        get(r, "ok", true) === false && return "⛔ " * String(get(r, "error", "could not record that"))
        return "⚑ flagged $(strip(cell))."
    end

    """
        dbg_watch(notebook, file, line; expr) -> String

    Sample an expression every time a line runs, without stopping, and keep the series.

    This answers a question stepping cannot: not what a value is now, but what it has been.
    `dbg_watch(file="cell:step", line=7, expr="maximum(abs, u)")` then `dbg_step(mode="continue")`
    gives you the whole trajectory — which is how you see that something fell for fifty iterations
    before it turned, and where it turned. A number at one breakpoint cannot show that.

    `dbg_frame` reports each watch with how many samples it has and its first, last, smallest and
    largest — enough to see a turn without moving a hundred thousand numbers through a tool result.
    The full series goes to the notebook's chart. Pair a watch with `dbg_break(cond=…)` on the same
    line: sample every pass, stop on the pass that matters.

    Non-numeric values are skipped, since a trace is a curve. An empty `expr` clears the watch.
    """
    function dbg_watch(notebook::String, file::String, line::Int; expr::String = "")::String
        nb, err = _nb(notebook); nb === nothing && return err
        r = _dbg_refusal(nb); isempty(r) || return r
        r = NotebookServer.watch_debug!(nb, strip(file), line; expr = expr)
        get(r, "ok", false) === true || return "⛔ " * string(get(r, "error", "could not set that"))
        ws = get(r, "watches", [])
        isempty(strip(expr)) && return "○ cleared the watch on $file:$line"
        return "◉ watching `$(strip(expr))` at $file:$line\n" *
               "watches: " * join([string(get(w, "file", ""), ":", get(w, "line", 0),
                                          " → ", get(w, "expr", "")) for w in ws], ", ")
    end

    """
        dbg_break(notebook, file, line; on="toggle", cond="", enabled="") -> String

    Arm or clear a breakpoint: `on` is `toggle` (the default), `on` or `off`. `file` is what a
    frame reports — `cell:<id>` for notebook code, a path for a package — so copy it from
    `dbg_frame`. Breakpoints may be set before a session exists and survive one, which is the
    order the work usually happens in.

    `enabled="false"` silences one without clearing it, which is what you want after a breakpoint
    in a loop has shown you what it had to show: the line and its condition stay, and the person
    watching can see it is set but off. `enabled="true"` brings it back. Silencing costs nothing
    per pass, because a disabled breakpoint is not armed in the interpreter at all.

    `cond` is a Julia expression that has to hold, in that frame, for the line to stop: pass
    `cond="maximum(abs, du) > 1e3"` and `dbg_step(mode="continue")` lands on the first iteration
    where it does. This is how a long run is reached at all — a plain breakpoint inside a loop
    stops on the first pass, which is usually the one that is fine, and stepping to iteration
    4,700 is not something you can do. Write it in terms of the locals `dbg_frame` reports.

    A predicate that errors while running does not stop and does not abort the run, so a
    misspelled name reads as a breakpoint that never fires.
    """
    function dbg_break(notebook::String, file::String, line::Int; on::String = "toggle",
                       cond::String = "", enabled::String = "")::String
        nb, err = _nb(notebook); nb === nothing && return err
        r = _dbg_refusal(nb); isempty(r) || return r
        want = on == "toggle" ? nothing : _dbg_flag(on)
        want === missing && return "⛔ on=\"$on\" is not one of toggle, on, off"
        en = isempty(enabled) ? nothing : _dbg_flag(enabled)
        en === missing && return "⛔ enabled=\"$enabled\" is not one of true, false"
        r = NotebookServer.mark_debug!(nb, strip(file), line; on = want,
                                       cond = isempty(cond) ? nothing : cond, enabled = en)
        get(r, "ok", false) === true || return "⛔ " * string(get(r, "error", "could not set that"))
        ms = get(r, "marks", [])
        head = get(r, "on", false) !== true ? "○ cleared " :
               en === false ? "○ disabled " : en === true ? "● enabled " : "● armed "
        return head * "$file:$line" * (isempty(cond) ? "" : " when $cond") * "\n" *
               (isempty(ms) ? "no breakpoints set" : "breakpoints: " * join(_dbg_mark.(ms), ", "))
    end

    """
        spec_ask(notebook, question; options="") -> String

    Ask the person watching — or whoever started you — and WAIT for the reply.

    You know the frame in front of you and nothing about why this notebook exists. When what to do
    next turns on that, ask instead of guessing. This blocks your turn until an answer arrives, so
    ask a specific question and expect a real answer.

    `options` turns it into a CHOICE and returns the picked value: `value=label` pairs separated by
    `|`, shown as a button each.

        spec_ask(notebook="nb", question="Which model should the specialist use?",
                options="acp:claude:sonnet=Sonnet — fast, good at traces|" *
                        "acp:claude:default=Opus — slower, better at subtle coupling")

    Pass them whenever you already know the alternatives. You did the work of finding them, and
    making someone retype one is both slower and a way to get a typo you will not notice until the
    call fails. It is also how you propose a fix: the options are what you would do, and the answer
    is whether to do it.
    """
    function spec_ask(notebook::String, question::String; options::String = "")::String
        nb, err = _nb(notebook); nb === nothing && return err
        isempty(strip(question)) && return "⛔ a question needs asking"
        opts = Tuple{String,String}[]
        for part in split(options, '|')
            isempty(strip(part)) && continue
            i = findfirst('=', part)
            v = i === nothing ? strip(part) : strip(part[1:i-1])
            l = i === nothing ? strip(part) : strip(part[i+1:end])
            isempty(v) || push!(opts, (String(v), String(isempty(l) ? v : l)))
        end
        # One option is not a choice, and silently asking it as prose would drop the buttons the
        # caller meant to offer.
        (length(opts) == 1) && return "⛔ a choice needs at least two options (value=label|value=label)"
        if isempty(opts)
            reply = NotebookServer.ask_and_wait(nb, _spec_role_of(nb), "question",
                                                _dbg_who(), strip(question))
            return isempty(strip(reply)) ?
                "No answer came back. Decide for yourself and say what you assumed." : reply
        end
        reply = NotebookServer.ask_and_wait(nb, _spec_role_of(nb), "choice", _dbg_who(),
                                            strip(question); options = opts)
        isempty(strip(reply)) && return "No answer — the question is still open, or it timed out."
        return String(strip(reply))
    end

    """
        spec_summon(notebook, role; subject="", task="", model="") -> String

    Bring a SPECIALIST of kind `role` into the notebook and hand it `subject`.

    `role` is what kind of narrow agent you want — `spec_roles` lists them. A specialist gets its
    role's verbs and nothing else: no file edits, no shell, no browsing. That narrowness is why the
    brief matters. You know what this notebook is for and what "wrong" would mean here; it does not,
    and cannot find out on its own. Put that in `task`: what you suspect, what you have already
    ruled out, what a correct answer would look like.

    `subject` is what it is being pointed AT, which for most roles is a cell id.

    `model` picks the backend — an `acp:<agent>:<model>` id runs it over ACP. Empty uses the
    notebook's default. It works in the open: its reasoning and every tool call stream into the
    notebook's chat while it goes, and it can call `spec_ask` to come back to YOU for detail —
    answer with `spec_answer`.
    """
    function spec_summon(notebook::String, role::String; subject::String = "",
                         task::String = "", model::String = "")::String
        nb, err = _nb(notebook); nb === nothing && return err
        want = String(strip(role))
        known = NotebookServer.specialist_names()
        want in known || return "⛔ no specialist `$want`. This notebook has: " * join(known, ", ")
        r = try
            NotebookServer.summon!(nb, want; subject = strip(subject), model = strip(model),
                                   task = task, orchestrator = _agent_id())
        catch e
            # With the top frames: summoning threads a briefing through cell analysis, the agent
            # service and the chat bus, and "it failed" names none of those.
            bt = first(sprint(Base.show_backtrace, catch_backtrace()), 900)
            return "Could not summon a $want: $(first(sprint(showerror, e), 300))\n$bt"
        end
        return "✳ $want specialist $(get(r, "agent_id", "")) is on '$(strip(subject))'. " *
               "It works in the chat pane; watch it there, answer its questions with spec_answer, " *
               "and wait on it with spec_wait."
    end

    """
        spec_roles(notebook) -> String

    The kinds of specialist this notebook can summon, which are already here, and where a new one
    is defined. A role is a brief and a list of verbs, so adding one is editing a file rather than
    writing code — and nothing in the interface says so, which is why this does.
    """
    function spec_roles(notebook::String)::String
        nb, err = _nb(notebook); nb === nothing && return err
        io = IOBuffer()
        for r in NotebookServer.specialist_names()
            here = String(NotebookServer.specialist_here(nb, r))
            println(io, "  ", rpad(r, 12),
                    r in _CONFIG_ROLES ? "from config" : "built in",
                    isempty(here) ? "" : "   ← here now ($here)")
        end
        println(io)
        println(io, "Add one in ", joinpath(SlateHome.config_home(), "specialists.toml"),
                " — a `brief`, the `verbs` it may call, and an optional `opening` template.")
        println(io, "Read at startup, so a change needs the hub restarted.")
        return String(take!(io))
    end

    """
        spec_wait(notebook; timeout=300, since=0) -> String

    WAIT for the specialist to need you, or to finish. This is how it pages you.

    You reach this notebook over MCP, which is request/response — nothing can be pushed at you, so
    a question it asks would otherwise block for its full timeout while you, the only one who can
    answer, never learn it was asked. Call this after `spec_summon` and you are genuinely in the
    loop: it returns the moment a question is posted (answer with `spec_answer`) or a sign-off lands.

    The normal shape is a loop — summon, wait, answer, wait, until it is done. A timeout means it
    is still working; check `dbg_frame` to see where it has got to, and wait again.
    """
    function spec_wait(notebook::String; timeout::Int = 300, since::String = "0")::String
        nb, err = _nb(notebook); nb === nothing && return err
        sec = clamp(timeout, 5, 900)
        r = NotebookServer.wait_for_specialist(nb; timeout = sec,
                                               since = something(tryparse(Float64, since), 0.0))
        kind = String(get(r, "kind", ""))
        if kind == "ask"
            io = IOBuffer()
            println(io, "The specialist is WAITING on you:")
            for a in get(r, "asks", [])
                println(io, "  ", get(a, "kind", "question") == "consent" ? "🔔" : "❓",
                        " id ", get(a, "id", ""), "  (from ", get(a, "from", ""), ")")
                println(io, "     ", get(a, "text", ""))
            end
            print(io, "Answer with spec_answer(notebook, id, text). It is blocked until you do.")
            return String(take!(io))
        elseif kind == "done"
            io = IOBuffer()
            println(io, "🐞 The specialist finished (mark ", string(get(r, "at", 0)), "):")
            println(io, String(get(r, "text", "")))
            # The record, not another copy of the prose. The person has already read the sentence
            # above in the chat; what you do next turns on the cell it names and on whether anyone
            # has checked it, and neither of those is in the sentence.
            f = NotebookServer.latest_finding(nb)
            if f !== nothing
                println(io)
                println(io, "As a record — finding `", f.id, "`, cell `",
                        isempty(f.cell) ? "(none named)" : f.cell, "`",
                        isempty(f.verdict) ? ", no verdict yet" : ", verdict: " * f.verdict *
                        (isempty(f.verdict_why) ? "" : " (" * f.verdict_why * ")"), ".")
                isempty(f.unread_upstream) ||
                    println(io, "It never looked at ", join(f.unread_upstream, ", "),
                            ", which produce that cell's inputs.")
                println(io, "Judge it, then put ONE course of action to the person with ",
                        "spec_propose(finding=\"", f.id, "\", plan=…, why=…). Do not retell the ",
                        "summary above — they have read it.")
            end
            print(io, "\nPass that mark back as `since` if you wait again, or it will re-report this ending.")
            return String(take!(io))
        end
        return "Still working after $(round(Int, get(r, "waited", sec)))s — nothing asked, nothing finished. " *
               "Check dbg_frame for where it has got to, then wait again."
    end

    """
        spec_tell(notebook, text; role="") -> String

    Say something to the specialist while it works — a correction, a constraint, something you have
    just learned that changes what it should look at.

    This is the half of the conversation `spec_ask` does not cover: it can stop and ask YOU, and this
    is how you reach IT without being asked. Refused while it is mid-turn, because a second message
    into a live turn destroys the reply in progress — wait for it, or interrupt it in the notebook.
    """
    function spec_tell(notebook::String, text::String; role::String = "")::String
        nb, err = _nb(notebook); nb === nothing && return err
        want = _spec_role_for(nb, role)
        isempty(want) && return "⛔ say which specialist with role= — this notebook has more than " *
                                "one, or none. `spec_roles` lists them."
        r = try
            NotebookServer.tell!(nb, want, text)
        catch e
            return "Could not reach the specialist: $(first(sprint(showerror, e), 200))"
        end
        get(r, "ok", false) === true && return "Delivered. Watch its reply in the notebook chat."
        return "⛔ " * string(get(r, "error", "could not deliver"))
    end

    """
        spec_answer(notebook, id, text) -> String

    Answer a question the specialist is BLOCKED on (its id comes from `dbg_frame`).

    It stopped because the next move depends on something only you know — the goal, the data, what
    counts as correct. Answer the question that was asked, concretely. A person can answer in the
    notebook too, so check `dbg_frame` before replying to something already handled.
    """
    function spec_answer(notebook::String, id::String, text::String)::String
        nb, err = _nb(notebook); nb === nothing && return err
        ok = NotebookServer.answer_ask!(nb, strip(id), text)
        return ok ? "Answered $(strip(id)); the specialist is unblocked." :
                    "No pending question with id '$(strip(id))' — it may have been answered already."
    end

    """
        spec_done(notebook, summary; cell="", evidence="") -> String

    Finish: say what you found and let go of the session.

    Call this when you have an answer, when you have run out of ideas, or when going further would
    not help — deciding you are done is yours to make. The session is closed only if it was yours;
    one a person started stays open for them, and the summary is delivered either way.

    `cell` is the cell you are saying is AT FAULT, and it is what makes your finding reviewable:
    someone else reads it against the notebook, and a claim with no cell is an opinion. `evidence`
    is what you saw that says so, kept separate from the claim so a reader can check the one against
    the other. Omit `cell` when you genuinely have no answer — that is an honest result and better
    said plainly than dressed up.

    If the cell you name has inputs you never looked at, this asks you once to go and look. Say
    where the value came from, not only where it landed.
    """
    function spec_done(notebook::String, summary::String; cell::String = "",
                      evidence::String = "")::String
        nb, err = _nb(notebook); nb === nothing && return err
        who = _dbg_who()
        role = _spec_role_of(nb)
        # The stepping session belongs to the debugger. Another kind of specialist has none, and
        # asking after one would make every role answer a debugger's question about itself.
        dbg_owner = role == NotebookServer.DEBUG_ROLE || isempty(role) ?
                    NotebookServer._debug_session(nb).owner : ""
        owner = dbg_owner
        # Someone who is not a specialist can still have done the work — a person stepping a cell by
        # hand, which is the manual path the tools are also there for. Attribute it to the role whose
        # session they are holding, so the finding says what kind of work produced it rather than
        # being filed under nothing.
        isempty(role) && dbg_owner == who && (role = NotebookServer.DEBUG_ROLE)
        # A supervising orchestrator signing off after its specialist already did was observed, and
        # it recorded a second finding saying the same thing. Signing off is reporting what YOU
        # found; with no session left and someone else's conclusion already on the record, there is
        # nothing here to report. Only a finding filed since the latest session started counts: an
        # older one concluded an earlier investigation and says nothing about this one.
        if isempty(owner)
            prev = NotebookServer.latest_finding(nb)
            prev === nothing || prev.from == who ||
                prev.at < NotebookServer.debug_started_at(nb) ||
                return "The session is already finished and `$(prev.from)` has recorded its " *
                       "finding (`$(prev.id)`). Read it with spec_findings and decide what to do " *
                       "about it — signing off again would only file a second copy."
        end
        # Naming the cell where a bad value was USED, having never looked at the cell that produced
        # it, is reporting a symptom — and the fix that follows is to the code that received the
        # value rather than to whatever made it wrong. Asked once, then it is the caller's call:
        # sometimes the upstream genuinely does not matter, and a gate with no way past it is a
        # trap rather than a check.
        if !isempty(strip(cell))
            unread = NotebookServer.unread_upstream(nb, strip(cell))
            if !isempty(unread) && !NotebookServer.done_warned(nb)
                NotebookServer.mark_done_warned!(nb)
                return "⛔ Not yet. You are naming `$(strip(cell))`, but its inputs come from " *
                       join(("`" * c * "`" for c in unread), ", ") *
                       " and you have not looked at any of those. If the value you found wrong " *
                       "was produced upstream, the fault is there and not in the cell that " *
                       "consumed it. Read them (`read(cells=…)`) or step them, then sign off " *
                       "again — calling this a second time goes through."
            end
        end
        f = NotebookServer.record_finding!(nb, role, who;
                                           cell = strip(cell), claim = strip(summary),
                                           evidence = strip(evidence))
        NotebookServer.sign_off!(nb, role, who, strip(summary))
        NotebookServer.review_finding!(nb, f)   # the checker, if it is on: a second read of the CLAIM
        # Three outcomes, and they are not the same thing: a cell that ran to the end has already
        # closed its own session, which is not "someone else has it".
        isempty(owner) && return "Signed off. The session had already finished."
        owner == who || return "Signed off. The session belongs to $owner, so it was left running."
        NotebookServer.stop_debug!(nb; by = who)
        return "Signed off; the session is closed."
    end

    """
        memo_trace(notebook; cell="") -> String

    What the durable memo cache DID on each cell's latest eval — the direct probe for "why did
    this cell (not) restore?". Per cell: action (restored / stored / recomputed / unkeyed), the
    full cache key with its src- and manifest-digest components (compare across hosts to spot a
    key drift), the per-binding blobs (name/codec/bytes/sha) read or written, and the exact miss
    reason on a recompute (no manifest / blob missing / decode failed / below threshold / …).
    `cell=""` returns every recorded cell. Reads the LIVE worker — run a cell first.
    """
    function memo_trace(notebook::String; cell::String = "")::String
        nb, err = _nb(notebook); nb === nothing && return err
        k = nb.kernel
        k isa ReportEngine.GateKernel || return "In-process kernel — no durable memo layer to trace."
        t = try
            ReportEngine.memo_trace(k, strip(cell))
        catch e
            return "memo_trace failed: $(first(sprint(showerror, e), 200))"
        end
        t === nothing && return "Worker not connected — run a cell first."
        fmt(d) = join(sort!(["  $k2: $(v2 isa AbstractVector ? join((string(x) for x in v2), "; ") : v2)"
                             for (k2, v2) in d]), "\n")
        if !isempty(strip(cell))
            return "memo trace — cell '$cell':\n" * fmt(t)
        end
        isempty(t) && return "No memoized evals recorded yet this worker session."
        io = IOBuffer()
        for cid in sort!(collect(keys(t)))
            println(io, "• $cid:\n", fmt(t[cid]))
        end
        return String(take!(io))
    end

    # What a scheduler region asks for, under the job name the scheduler lists it by, with the
    # walltime it would actually request. An option with no value is a switch. A stored option that
    # the request leaves out (`Sweep._option_args`) is listed apart, as not sent.
    function _region_request(r)::String
        SW = ReportEngine.Sweep
        parts = String["scheduler=$(r.scheduler)", "job_name=$(ReportEngine.region_alloc_name(r))"]
        isempty(r.partition) || push!(parts, "partition=$(r.partition)")
        push!(parts, "walltime=$(ReportEngine._alloc_walltime(r))")
        r.cpus > 0 && push!(parts, "cpus=$(r.cpus)")
        isempty(r.mem) || push!(parts, "mem=$(r.mem)")
        isempty(r.gpus) || push!(parts, "gpus=$(r.gpus)")
        isempty(r.account) || push!(parts, "account=$(r.account)")
        # An `auto` region resolves its scheduler only when it asks, so an option counts as sent
        # when either scheduler would send it.
        unsent = String[]
        for k in sort!(collect(keys(r.options)))
            v = r.options[k]
            kinds = r.scheduler in (:slurm, :pbs) ? (r.scheduler,) : (:slurm, :pbs)
            sent = any(kind -> !isempty(SW._option_args(kind, Dict(k => v))), kinds)
            push!(sent ? parts : unsent, isempty(v) ? k : "$k=$v")
        end
        r.idle_release > 0 && push!(parts, "idle_release=$(SW.format_duration(r.idle_release))" *
                                           (r.idle_warn > 0 ? " (warn $(SW.format_duration(r.idle_warn)) before)" : ""))
        isempty(unsent) || push!(parts, "(not sent: $(join(unsent, ", ")))")
        return join(parts, "  ")
    end

    # The allocation as this hub holds it. A hub that restarted holds none until a notebook
    # attaches to the job again, even when the scheduler still runs it.
    function _region_allocation(r)::String
        SW = ReportEngine.Sweep
        f = NotebookServer._region_alloc_facts(r.name)
        state = get(f, "allocState", "none")
        state == "pending" && return "queued for a node on $(_sched_at(r))"
        p = ReportEngine.region_placement(r)
        (state == "running" && p !== nothing) ||
            return "none held by this hub (the next region cell attaches to a job named " *
                   "$(ReportEngine.region_alloc_name(r)) if the scheduler still lists one, and asks for " *
                   "a new allocation otherwise)"
        left = haskey(f, "walltimeLeft") ? "$(SW.hms(f["walltimeLeft"])) of walltime left" :
               "with no walltime limit"
        s = "running as job $(p.job) on $(p.host), $left"
        haskey(f, "idleFor") &&
            (s *= ", idle for $(SW.hms(f["idleFor"])) of the $(SW.format_duration(f["idleRelease"])) idle release")
        # The idle release waits for the cells that queued for a node to reach it.
        (haskey(f, "idleFor") && NotebookServer._granted_within(r, NotebookServer._GRANT_GRACE_S)) &&
            (s *= " (not released within $(SW.format_duration(NotebookServer._GRANT_GRACE_S)) of the grant)")
        return s
    end

    """
        machine(; name="", action="list", project="") -> String

    Machines: where regions run their workers and job cells send their sweeps. A machine is an
    entry in the compute registry (the Remotes → Machines form; `cluster=<name>` in a job cell),
    holding its login host, scheduler, account, the Julia to use (blank = juliaup at the hub's
    version), the depot (blank = automatic: the site's scratch when preparing finds one) and a
    prologue. A region names one with `region(…; machine=…)`.

    `action="set"` creates or updates one from the arguments given (`host`, `kind` = slurm | pbs |
    exec, `account`, `root_remote` (its batch store, on scratch), `depot`, `julia`, `prologue`, the
    batch defaults `partition`, `walltime`, `cpus`, `mem`, `gpus`, `qos`, `directives` (scheduler
    flags, one per line or `;`-separated), `test_qos`, `compile` (`node`, the default, compiles
    packages on the granted node; `login` compiles them on the login node first, as some sites ask, and a
    node of the same CPU architecture reuses that), and `transfer_host`, the site's data transfer node
    (e.g. `dtn01.example.org`) that bulk reads go through instead of the login host; an empty argument
    leaves that field as it is. `action="delete"` removes it.

    `action="list"` lists them; `"show"` gives one with what preparing found on its host (Julia,
    depot, the site's module fix, staleness) and the project environments that passed a test task
    there. `"prepare"` runs the machine's own steps (sign in, Julia, read the site, settle the depot)
    in the background. `"prepare_batch"` does that, then builds `project`'s task environment on the
    machine and runs ONE test task through the scheduler (precompile, load, CUDA check) — a sweep
    whose environment has not passed this does not submit. `"status"` reports a running prepare, or
    the last one. Progress for either is kept like a region's: `region_prepare(name="machine_<m>"
    or "batch_<m>", action="history")`.
    """
    function machine(; name::String = "", action::String = "list", project::String = "",
                     host::String = "", kind::String = "", account::String = "", root_remote::String = "",
                     depot::String = "", julia::String = "", prologue::String = "", partition::String = "",
                     walltime::String = "", cpus::String = "", mem::String = "", gpus::String = "",
                     qos::String = "", directives::String = "", test_qos::String = "",
                     compile::String = "", transfer_host::String = "")::String
        a = strip(action); n = strip(name)
        if a == "set"
            isempty(n) && return "Give the machine's name."
            (isempty(strip(compile)) || lowercase(strip(compile)) in ("node", "login")) ||
                return "`compile` is `node` or `login`."
            cur = something(ReportEngine.cluster_get(n), Dict{String,Any}())
            d = Dict{String,Any}(String(k) => v for (k, v) in cur)
            d["name"] = n
            for (k, v) in ("host" => host, "kind" => kind, "account" => account, "root_remote" => root_remote,
                           "depot" => depot, "julia" => julia, "prologue" => prologue, "partition" => partition,
                           "walltime" => walltime, "cpus" => cpus, "mem" => mem, "gpus" => gpus, "qos" => qos,
                           "directives" => replace(directives, r"\s*;\s*" => "\n"), "test_qos" => test_qos,
                           "compile" => lowercase(compile), "transfer_host" => transfer_host)
                isempty(strip(v)) || (d[k] = String(strip(v)))
            end
            haskey(d, "kind") || (d["kind"] = "slurm")
            try
                ReportEngine.cluster_set!(d)
            catch e
                return "⛔ " * sprint(showerror, e)
            end
            return "✓ machine '$n' saved.\n" * machine(; name = String(n), action = "show")
        elseif a == "delete"
            ReportEngine.cluster_get(n) === nothing && return "No machine '$n'."
            ReportEngine.cluster_delete!(n)
            return "🗑️ machine '$n' deleted (its store and environments on the host are untouched)."
        end
        if a == "list"
            ms = ReportEngine.clusters_all()
            isempty(ms) && return "No machines defined."
            io = IOBuffer()
            for d in ms
                m = ReportEngine.machine_from(d)
                println(io, "• $(m.name) → $(isempty(m.host) ? "this machine" : m.host) ($(m.kind))",
                        isempty(m.host) ? "" : " · depot $(let x = ReportEngine.machine_depot(m); isempty(x) ? "~/.julia" : x end)")
            end
            return String(take!(io))
        end
        isempty(n) && return "Give the machine's name."
        ReportEngine.cluster_get(n) === nothing && return "No machine '$n'. `machine(action=\"list\")` shows them."
        if a == "show"
            v = ReportEngine.machine_view(n)
            site = v["site"]
            io = IOBuffer()
            println(io, "Machine '$n' on $(v["host"]) · depot $(isempty(v["depot"]) ? "~/.julia" : v["depot"]) · compiles on the ",
                    ReportEngine.machine_get(n).compile === :login ? "login node" : "granted node")
            if isempty(site)
                println(io, "  not prepared")
            else
                f = get(site, "facts", Dict())
                println(io, "  prepared ", ReportEngine.Dates.format(ReportEngine.Dates.unix2datetime(Float64(get(site, "prepared_at", 0))), "yyyy-mm-dd HH:MM"), " UTC",
                        isempty(get(site, "stale", "")) ? "" : " — STALE ($(site["stale"]))")
                isempty(get(f, "julia", "")) || println(io, "  ", f["julia"])
                isempty(get(site, "site_prologue", "")) || println(io, "  site prologue: ", site["site_prologue"])
            end
            for t in v["tests"]
                println(io, "  tested $(get(t, "project", "")) on $(get(t, "node_type", "")) by $(get(t, "by", "")): ",
                        "$(get(t, "status", "")), loads in $(get(t, "load_s", 0))s",
                        get(t, "cuda", nothing) isa AbstractDict ? ", CUDA functional=$(t["cuda"]["functional"])" : "",
                        get(t, "changed", false) === true ? " (packages changed since)" : "")
            end
            return String(take!(io))
        elseif a == "prepare" || a == "prepare_batch"
            batch = a == "prepare_batch"
            batch && isempty(strip(project)) && return "prepare_batch needs `project` (a notebook or project folder)."
            key = batch ? ReportEngine._batch_key(n) : ReportEngine._machine_key(n)
            st = ReportEngine.preparing(key)
            (st !== nothing && st["running"] === true) && return "Already preparing — `machine(name=\"$n\", action=\"status\"$(batch ? ", project=…" : ""))`."
            Threads.@spawn try
                batch ? ReportEngine.prepare_batch!(n; project = strip(project)) : ReportEngine.prepare_machine!(n)
            catch e
                ReportEngine.prepare_failed_to_start!(key, e)
            end
            return "Preparing '$n'$(batch ? " for $(strip(project))'s sweeps (one test task through the scheduler)" : "") in the background. " *
                   "Follow it with machine(name=\"$n\", action=\"status\"$(batch ? ", project=\"…\"" : "")) or region_prepare(name=\"$key\", action=\"history\")."
        elseif a == "status"
            key = isempty(strip(project)) ? ReportEngine._machine_key(n) : ReportEngine._batch_key(n)
            st = ReportEngine.preparing(key)
            st === nothing && return "No prepare of '$n' has run on this hub since it started. History: region_prepare(name=\"$key\", action=\"history\")."
            io = IOBuffer()
            println(io, st["running"] === true ? "Preparing '$n':" : "Last prepare of '$n':")
            ReportEngine._steps_text(io, st["steps"])
            return String(take!(io))
        end
        return "Unknown action '$a': list, show, set, delete, prepare, prepare_batch or status."
    end

    """
        region_prepare(name; action="start", node="", project="", id="", sysimage="") -> String

    Prepare region `name` for workers, outside any notebook: sign in, put Julia and the worker runtime
    in place, read the site (default modules, CUDA libraries on the path, CPU), create the data root,
    and on a scheduler region start a worker on a granted node to time its loads and check its GPUs
    and CUDA, then give the node back. What it finds is kept in the region and used by every start:
    a site prologue (unloading a module that shadows CUDA.jl's libraries), a liveness grace from the
    measured load time, and fingerprints that mark the region stale when the site changes.

    `action="start"` runs it in the background and returns at once; `action="status"` reports the
    steps so far, or the stored record when none is running. Every run is kept: `action="history"`
    lists them (newest first, with how each ended, including runs cut off mid-way), and
    `action="report", id=…` shows one in full, with its activity log. `node` is `"true"`/`"false"` to force
    the node stage on or off; by default it runs on a scheduler region's first prepare only. The node
    stage queues for an allocation like any region cell.

    `project` is a notebook (`.jl`) or a project folder to test with (the region's preload when
    empty). The node stage installs its environment there, loads every package with timing and checks
    CUDA, and the report is kept per project: a start for that project uses its load time for the
    liveness grace, and finds its environment already installed.

    A region with `sysimage` on builds its workers' sysimage as a step of the prepare, after the
    precompile and before the worker starts, on the node and in the machine's shell; it is skipped
    when the image is current. `sysimage="rebuild"` builds it even then. The report gives the outcome
    (built, current, deferred and why, failed), the image's size, and whether the worker booted from it.
    """
    function region_prepare(name::String; action::String = "start", node::String = "", project::String = "",
                            id::String = "", sysimage::String = "")::String
        r = ReportEngine.region_get(strip(name))
        r === nothing && return "No region '$name'. `regions()` lists them."
        st = ReportEngine.preparing(r.name)
        if strip(action) == "history"
            reps = ReportEngine.prepare_reports(r.name)
            isempty(reps) && return "No prepare of '$(r.name)' has run on this hub."
            io = IOBuffer()
            println(io, "Prepares of '$(r.name)', newest first:")
            for x in reps
                println(io, "  $(x["id"])  $(x["outcome"])",
                        x["failures"] > 0 ? "  $(x["failures"]) failed" : "",
                        x["warnings"] > 0 ? "  $(x["warnings"]) warned" : "",
                        isempty(x["project"]) ? "" : "  · $(x["project"])")
            end
            print(io, "region_prepare(\"$(r.name)\", action=\"report\", id=…) shows one.")
            return String(take!(io))
        end
        if strip(action) == "report"
            rep = ReportEngine.prepare_report(r.name, strip(id))
            rep === nothing && return "No report '$id' for '$(r.name)'. action=\"history\" lists them."
            io = IOBuffer()
            println(io, "Prepare of '$(r.name)' $(rep["id"]) — $(rep["outcome"])",
                    isempty(get(rep, "project", "")) ? "" : " · tested with $(rep["project"])")
            ReportEngine._steps_text(io, get(rep, "steps", Any[]))
            lg = get(rep, "log", Any[])
            isempty(lg) || (println(io, "Activity (last $(min(60, length(lg))) of $(length(lg)) lines):");
                            foreach(l -> println(io, "  ", ReportEngine._strip_ansi(string(l))), lg[max(1, end - 59):end]))
            return String(take!(io))
        end
        if strip(action) == "status"
            if st !== nothing && st["running"] === true
                io = IOBuffer()
                println(io, "Preparing '$(r.name)' ($(round(Int, time() - st["started"]))s so far):")
                ReportEngine._steps_text(io, st["steps"])
                return String(take!(io))
            end
            return "Region '$(r.name)': " * ReportEngine.readiness_text(r)
        end
        strip(action) == "start" || return "⛔ action must be start, status, history or report, not '$action'"
        n = isempty(strip(node)) ? nothing : _dbg_flag(node)
        n === missing && return "⛔ node must be true or false, not '$node'"
        try; ReportEngine._reference_env(isempty(strip(project)) ? r.preload : project)
        catch e; return "⛔ project: " * sprint(showerror, e); end
        si = lowercase(strip(sysimage))
        si in ("", "rebuild") || return "⛔ sysimage must be \"rebuild\" or empty, not '$sysimage'"
        # A project that is an open notebook gets the notebook's own prepare: the node is kept for its
        # worker, which starts on it, and its waiting cells run.
        nb = n === false ? nothing : NotebookServer._open_notebook_at(_HUB[], project)
        if nb !== nothing
            env = NotebookServer._nb_origin_env(nb)
            ReportEngine.prepare_running(r.name; env) &&
                return "'$(r.name)' is already being prepared for $(basename(nb.path)) — region_prepare(\"$(r.name)\", action=\"status\")"
            NotebookServer._prepare_for_notebook!(nb, r.name; rebuild_sysimage = si == "rebuild")
            NotebookServer._prepare_queued(nb, r.name) &&
                return "'$(r.name)' is being prepared for another notebook; $(basename(nb.path))'s prepare starts when " *
                       "that one ends, and its cells wait for it."
            return "Preparing '$(r.name)' for the open notebook $(basename(nb.path)): its node is kept for " *
                   "the notebook's worker. region_prepare(\"$(r.name)\", action=\"status\") to follow it."
        end
        (st !== nothing && st["running"] === true) &&
            return "'$(r.name)' is already being prepared — region_prepare(\"$(r.name)\", action=\"status\")"
        Threads.@spawn try
            ReportEngine.prepare_region!(r.name; node = n, project = project, rebuild_sysimage = si == "rebuild")
        catch e
            ReportEngine.prepare_failed_to_start!(r.name, e)
        end
        return "Preparing '$(r.name)' in the background" *
               (n === true || (n === nothing && r.scheduler !== :none && isempty(r.readiness)) ?
                    " (with a node stage — it queues for an allocation)" : "") *
               ". Follow it with region_prepare(\"$(r.name)\", action=\"status\")."
    end

    """
        regions() -> String

    The compute registry at a glance, no ssh: every configured region (name, host, transport, warm
    count, preload env, data root, and the last reconcile outcome) and every parked wire (a live
    connection kept across a notebook close for instant reattach). For the LIVE per-host roster —
    which workers actually run, their state and telemetry — use `worker(action="list", host=…)`;
    for one notebook's placement use `worker(notebook=…)`.

    A scheduler region also shows what it asks for (scheduler, job name, partition, walltime, cpus,
    mem, gpus, account, further scheduler options, idle release, and any stored option the request
    does not send) and its allocation as this hub holds it: none, queued, or running with the job
    id, the node, the walltime left and the idle time. `worker(action="release" | "keep",
    region=…)` acts on that allocation, and `worker(action="log", region=…)` returns the bring-up
    log of any region.

    Last, the scheduler commands this hub has sent each cluster (`squeue`, `srun`, `sbatch`, `qstat`,
    …): in the last minute and the last ten, by command and by the Slate function that sent them, and
    since the hub started. Sites ask for a low aggregate rate (often one or two a minute); the hub
    warns in its log above `KAIMONSLATE_SCHED_BUDGET` a minute (default 2), and keeps a per-minute
    history in `sched_calls.jsonl` in its cache directory.
    """
    function regions()::String
        rs = ReportEngine.regions()
        parked = ReportEngine.parked_wires()
        isempty(rs) && isempty(parked) &&
            return "No regions configured and no parked wires. Define one with region(name; host, warm, …)."
        io = IOBuffer()
        if !isempty(rs)
            println(io, "Regions (desired state; live roster → worker(action=\"list\", host=…)):")
            for r in rs
                ports = (r.transport === :direct && r.base_port > 0 && r.warm > 0) ?
                        "  ports=$(r.base_port)–$(r.base_port + 3r.warm - 1)" : ""
                println(io, "  • $(r.name)  → $(isempty(r.host) ? "(no host)" : r.host)  warm=$(r.warm)  ",
                        "transport=$(r.transport)$ports  preload=",
                        isempty(r.preload) ? "(none)" : r.preload,
                        isempty(r.data_root) ? "" : "  data_root=$(r.data_root)")
                st = ReportEngine.region_status(r.name)
                st === nothing || println(io, "      last: ", st.ok ? "ok" : "FAILED", " — ", st.msg)
                println(io, "      ", first(split(ReportEngine.readiness_text(r), '\n')))
                if r.scheduler !== :none
                    println(io, "      asks: ", _region_request(r))
                    println(io, "      allocation: ", _region_allocation(r))
                end
            end
        end
        if !isempty(parked)
            println(io, "Parked wires (live conns kept across close — reattach is ~0 network):")
            for p in parked
                println(io, "  • $(p.label) → $(p.host):$(p.port)  (idle $(round(Int, time() - p.since))s)")
            end
        end
        sc = ReportEngine.Sweep.sched_calls()
        if !isempty(sc)
            println(io, "Scheduler commands sent (budget $(ReportEngine.Sweep.sched_budget())/min):")
            for c in sc
                println(io, "  • $(c.host): $(c.last_minute) in the last minute, $(c.window) in the last ",
                        round(Int, c.window_s / 60), " min, $(c.total) since the hub started")
                isempty(c.breakdown) || println(io, "      ", c.breakdown)
            end
        end
        return String(take!(io))
    end

    """
        worker(notebook) -> String

    Where this notebook's cells execute RIGHT NOW: local worker (pid/port) or remote host —
    with transport, ports (main/stream/data), connection state, and for a remote worker its
    lifecycle state, pool provenance (adopted from a warm pool?), and latest telemetry
    (cpu/rss/memo). The placement queries: `pools()` for the hub view, `worker(action="list", host=…)`
    for a host's full roster.
    """
    function _worker_status(notebook::String)::String
        isempty(strip(notebook)) && return "Give a notebook (id or .jl path), or use action=list with a host."
        nb, err = _nb(notebook); nb === nothing && return err
        k = nb.kernel
        k isa ReportEngine.GateKernel || return "'$notebook' runs IN-PROCESS (no worker — standalone/fallback kernel $(typeof(k)))."
        io = IOBuffer()
        t = k.target
        if t isa ReportEngine.RemoteTarget
            println(io, "'$notebook' runs REMOTELY on '$(t.ssh_host)' (transport=$(t.transport))")
            dp = ReportEngine._blob_data_port_display(t, k)
            println(io, "  ports: main $(k.port) · stream $(k.stream_port) · data " *
                        (dp > 0 ? string(dp) : "not asked yet") * "  (remote env: $(t.project))")
            println(io, "  connection: ", k.conn === nothing ? "not connected (connects on next run)" :
                        "live" * (k.tunnel === nothing ? " (direct CURVE)" : " (ssh tunnel)"))
            # one ssh probe for the worker's own view: lifecycle state, pool provenance, telemetry
            w = nothing
            try
                for x in ReportEngine.list_remote_workers(t.ssh_host)
                    x["port"] == k.port && (w = x; break)
                end
            catch
            end
            if w !== nothing
                mf = w["manifest"]
                prov = ReportEngine._manifest_get(mf, "adopted") == "1" ? "adopted from the warm pool" :
                       ReportEngine._manifest_get(mf, "pool") == "1" ? "warm-pool member (unadopted)" : "spawned for this notebook"
                println(io, "  worker: ", w["alive"] === true ? "alive" : "NOT RUNNING", " · state=$(get(w, "state", "?")) · $prov")
                stj = get(w, "stats", "")
                isempty(stj) || println(io, "  stats: ", stj)
            end
        elseif k.remote
            println(io, "'$notebook' is ATTACHED to a pre-running worker at 127.0.0.1:$(k.port) (stream $(k.stream_port)) — not managed by this hub.")
        else
            alive = k.proc !== nothing && (try; Base.process_running(k.proc); catch; false; end)
            println(io, "'$notebook' runs LOCALLY: worker port $(k.port) (stream $(k.stream_port)), ",
                    alive ? "pid $(getpid(k.proc))" : "no live process (spawns on next run)")
            println(io, "  env: $(k.project)")
        end
        return String(take!(io))
    end

    """
        read(notebook::String; cells="", delta_since="") -> String

    Your view of the live notebook. `notebook` is its id or .jl path. Three modes:
    - default: a compact OUTLINE — one line per cell (id, kind, state, the names it defines, a
      one-line result / md heading). Token-cheap; use it to map a large notebook, then drill in.
    - `cells="id1,id2"`: the FULL source + output of just those cells.
    - `delta_since="<token>"`: only the cells added/edited/removed since that token.
    Every read ends with a STATE TOKEN ("state=…") — pass it back as `delta_since` to catch up.
    """
    function read_cells(notebook::String; cells::String = "", delta_since::String = "")::String
        nb, err = _nb(notebook); nb === nothing && return err
        # Naming cells is looking at them; the outline is not. A debugging finding is checked
        # against what its investigation actually read, and an outline tells you a cell exists
        # rather than what it does.
        isempty(strip(cells)) ||
            NotebookServer.note_cells_seen!(nb, [strip(c) for c in split(cells, ',') if !isempty(strip(c))])
        return notebook_digest(nb; cells = cells, delta_since = delta_since)
    end

    # NOTHING may sit between a docstring and its definition — not even a comment. KaimonGate recovers
    # a closure's docstring by scanning UP from the definition line and stops at the first non-blank
    # line that isn't part of the string, so an interposed comment leaves the tool with NO description
    # at all, silently. Explanatory notes go here, above the docstring, or inside the body.
    #
    # `topic` is a kwarg because optional GateTool params always are: a positional can only be omitted
    # from the END, so the moment a second one is added the caller loses the ability to pass just the
    # later one. (It was an optional POSITIONAL, which the gate's dispatcher then dropped silently —
    # every call returned the index. Fixed in KaimonGate's `_dispatch_tool_call`, but the convention
    # stands on its own.)
    """
        api() -> String

    The Kaimon Slate notebook API: the Slate-specific helpers injected into every cell — `echart` (a
    custom ECharts DSL), `@bind` widgets, `animate`/`playhead`, `reactive`/`@onclick` for live
    updates, `slate_table`, web cells + the JS bridge, `@asset`, and cell tags. CALL THIS BEFORE
    writing a cell that plots, binds a control, animates, or touches the front end — these names are
    NOT in package docs, and a `search_docs` for "chart"/"series" returns Makie, which will lead you
    astray.

    - no `topic` → the INDEX: one line per helper. Cheap — start here.
    - `topic="echart"` → that helper in full; `topic="echart @bind slate_table"` → all three in ONE call.
    - `topic="Widgets"` → a whole category; `topic="all"` → every entry.
    - a concept you can't name ("log axis", "clickable row") routes to the right entry too.

    These helpers are also indexed for `search_docs` under module "Slate".
    """
    api(; topic::String = "")::String = NotebookServer.slate_api_reference(topic)   # SSOT (also feeds the prompt)

    """
        add_cell(notebook, source; after="", kind="code", id="", tags="", run=true, background=false, run_locked=false) -> String

    Append a cell containing `source`, RUN it, and return its result (value/output,
    or the error to fix). A cell that outruns a ~30s grace window is PROMOTED to a background job
    automatically: you get the cell id plus a job id, and collect the result with
    `check_eval(notebook, job)` while the run continues on the worker. So a slow cell costs you one
    extra call, never a lost result, and you needn't predict which cells are slow.

    `background=true` sets that grace window to ZERO and hands back a job id at once — for when you
    know the cell is expensive and have other work to get on with meanwhile. It is not the cautious
    setting for a cell that might be slow (auto-promotion covers that), and pairing it with a sleep
    defeats its whole purpose: if you have nothing to do during the run, you wanted the default. See
    `run` for the full rule. `after` = the id to insert after ("" = end of notebook).
    `kind` = "code", "md", "web", or "job" (work that runs as a background job: a `@sweep` or a
    campaign; a new job cell starts from a `@sweep` skeleton, and `tags="cluster=<name>"` names its
    compute target, see `api("job cell")`). `id` = an optional explicit cell id (a meaningful label like
    "ground_state"); must be UNIQUE — errors if already in use — and is folded to header-safe
    characters (letters/digits/underscore). Omit it to auto-generate. `tags` = optional cell tags
    (comma/space-separated), both behaviour tags (`hidecode`, `collapsed`, `trace`, `nocache`, …)
    and free-form metadata. Add ONE cell at a time and read its result before the next — do not
    compose the whole notebook up front.

    `run_locked=true` computes held locked cells upstream of the new cell, as for `run`.

    `run=false` lands the cell STALE without evaluating it. Default to leaving it alone: an added
    cell you haven't run is a cell you don't know works, and it returns no result to check. Reach
    for it only when adding several cells whose FIRST one can't run yet (a later cell defines what
    it needs), or when the notebook is mid-computation — then reconcile with `run(notebook, "")`.

    Cells run in a REACTIVE notebook with Slate helpers injected (charts via `echart`, widgets
    via `@bind`, live updates via `reactive`/`@onclick`, tables via `slate_table`) — call
    `slate.api` for the reference before plotting or adding interactivity; their names are not in
    package docs.
    """
    function add_cell(notebook::String, source::String; after::String = "", kind::String = "code", id::String = "", tags::String = "", run::Bool = true, background::Bool = false, run_locked::Bool = false)::String
        nb, err = _nb(notebook); nb === nothing && return err
        res = agent_add_cell!(nb, source; after = after, kind = kind, id = id, tags = tags, run = run,
                              background = background, run_locked = run_locked, caller = _caller())
        return _surfaced(nb, "add_cell",
            Dict{String,Any}("source" => source, "after" => after, "kind" => kind, "id" => id, "tags" => tags, "run" => run), res)
    end

    """
        rename_cell(notebook, cell, newid) -> String

    Rename cell `cell`'s id (its label) to `newid`. Ids must be UNIQUE (errors if `newid` is
    already in use) and are folded to header-safe characters (letters/digits/underscore).
    Dependencies are preserved. Use to give cells meaningful ids (e.g. "ground_state", "viz_conv").
    """
    function rename_cell(notebook::String, cell::String, newid::String)::String
        nb, err = _nb(notebook); nb === nothing && return err
        res = agent_rename_cell!(nb, cell, newid; caller = _caller())
        return _surfaced(nb, "rename_cell", Dict{String,Any}("cell" => cell, "newid" => newid), res)
    end

    """
        edit_cell(notebook, cell, source; tags=nothing, run=true, background=false, run_locked=false) -> String

    Replace cell `cell`'s source, run it, and return its result. Use to fix a cell
    that errored, or to revise one in place. `tags` (optional, comma/space-separated) REPLACES the
    cell's tags — behaviour tags (`hidecode`, `collapsed`, `trace`, `nocache`, …) and free-form
    metadata. OMIT it to leave the existing tags unchanged; pass an EMPTY string (`tags=""`) to
    CLEAR every tag on the cell. Those are deliberately different: an ordinary source edit must
    never silently wipe tags, but removing a tag has to be possible.

    A cell that outruns a ~30s grace window is PROMOTED to a background job automatically: you get a
    job id and collect the result with `check_eval(notebook, job)`, while the run continues on the
    worker. `background=true` sets that grace to ZERO and returns a job id at once — for when you know
    the cell is expensive and have other work to get on with. It isn't the cautious setting for a cell
    that might be slow (auto-promotion covers that), and following it with a sleep defeats its purpose:
    if you have nothing to do meanwhile, you wanted the default. See `run` for the full rule.

    `run_locked=true` computes the cell even if it is locked and unchanged, and the held locked cells
    upstream of it, as for `run`.

    `run=false` writes the source and leaves the cell (and its dependents) STALE without running it.
    It is not a faster edit — it is an UNVERIFIED one: you get no result back, so you don't know the
    new source works, and the stale cells are yours to clear. Two cases want it: a BULK refactor
    (renaming a binding across many cells, repointing paths), where running after every edit means
    one reactive cascade per edit — make all the edits, then reconcile ONCE with `run(notebook, "")`;
    and editing a notebook whose cells are mid-computation. Otherwise edit one cell at a time and
    read the result. Every `run=false` result tells you how many cells are stale — that count is
    work you still owe; don't finish a task with it outstanding.
    """
    function edit_cell(notebook::String, cell::String, source::String;
                       # `tags` is deliberately UNTYPED: it is tri-state (absent / "" / a tag list),
                       # and the gate's arg coercion would have to turn an incoming "" into a
                       # `Union{Nothing,String}`. Taking it as Any and normalizing in the body keeps
                       # that off the dispatch boundary.
                       tags = nothing, run::Bool = true, background::Bool = false, run_locked::Bool = false)::String
        nb, err = _nb(notebook); nb === nothing && return err
        t = tags === nothing ? nothing : String(tags)
        res = agent_edit_cell!(nb, cell, source; tags = t, run = run,
                               background = background, run_locked = run_locked, caller = _caller())
        return _surfaced(nb, "edit_cell",
            Dict{String,Any}("cell" => cell, "source" => source,
                             "tags" => something(t, ""), "run" => run), res)
    end

    """
        run(notebook, cell; background=false, run_locked=false) -> String

    Run cell `cell` and return its result; `cell` = "" recomputes all stale cells.

    LOCKED CELLS compute only when run deliberately. `run` on a locked cell computes it, but a locked
    cell UPSTREAM of it that has no stored result is held ("🔒 · ▶ to compute") and the cell waits on
    it, as does a run of the whole notebook. `run_locked=true` says the run is deliberate: the held
    locked cells it reaches (upstream of `cell`, or all of them for `cell=""`) compute too. Use it for
    a planned sequence of expensive runs, not to clear a wait you did not expect.

    SLOW RUNS HANDLE THEMSELVES. A run that outruns a ~30s grace window is promoted to a background
    job automatically: you get a job id, collect the result with `check_eval(notebook, job)`, and it
    keeps computing on the worker meanwhile. This needs nothing from you — you do not have to predict
    which runs are slow, the call never blocks past ~30s, and no result is ever lost.

    `background=true` sets that grace window to ZERO, so the call hands back a job id at once instead
    of waiting for the answer. Use it when you don't want the result right away: you know the work is
    expensive and you have something else to get on with during the ~30s the default would otherwise
    spend waiting. `cell=""` (recompute every stale cell) is the usual candidate.

    What it is NOT is the cautious setting for work that MIGHT be slow — auto-promotion already covers
    that, and on anything that would have finished inside the window you've turned one call into two
    for nothing. Pick it because you have other work queued up, not to be safe.

    THEN ACTUALLY DO THE OTHER WORK. Passing `background=true` and immediately sleeping or idling to
    wait for the job is self-defeating: you asked not to wait, then waited anyway, and now owe a poll
    on top. If you have nothing to do during the run, you wanted the default — let the call block and
    hand you the result. Never sleep on a clock either way: the worker computes at the same rate and
    holds your result until you ask, so waiting spends only your time.

    Further cell RUNS queue behind the job, but reads (`read`, `inspect`, `api`, `search_docs`) and
    `run=false` edits go through immediately. Collect with `check_eval` once you've genuinely run out
    of other work.
    """
    function run_cell(notebook::String, cell::String; background::Bool = false, run_locked::Bool = false)::String
        nb, err = _nb(notebook); nb === nothing && return err
        res = agent_run!(nb, cell; background = background, run_locked = run_locked, caller = _caller())
        return _surfaced(nb, "run", Dict{String,Any}("cell" => cell), res)
    end

    """
        delete_cell(notebook, cell) -> String

    Delete a cell from the notebook. `cell` is a cell id — or SEVERAL ids (comma- or
    space-separated) to delete many at once in a single step, so you needn't call this once per
    cell. Ids that don't exist are reported, and the rest still delete.
    """
    function delete_cell(notebook::String, cell::String)::String
        nb, err = _nb(notebook); nb === nothing && return err
        ids = String.(split(strip(cell), r"[\s,]+"; keepempty = false))   # ids are [A-Za-z0-9_] → safe to split
        isempty(ids) && return "(no cell id given)"
        if length(ids) == 1
            res = agent_delete_cell!(nb, ids[1]; caller = _caller())
            return _surfaced(nb, "delete_cell", Dict{String,Any}("cell" => ids[1]), res)
        end
        res = agent_delete_cells!(nb, ids; caller = _caller())
        return _surfaced(nb, "delete_cell", Dict{String,Any}("cells" => join(ids, ", ")), res)
    end

    """
        surface(notebook, cell, controls) -> String

    Surface `@bind` controls onto `cell`'s control strip — the presentation layer that renders the
    live widgets WITH a plotting/output cell instead of back at their `@bind` definition, so a reader
    adjusts the knobs right next to the figure they drive. Presentation only (no re-eval).

    Two authoring patterns for interactive cells:
      • EMBED — declare `@bind x Slider(…)` in the SAME cell that reads `x`; the widget renders there
        automatically (no surface call needed). Best when the control is local to one plotting cell.
      • SURFACE — declare the `@bind`s once (e.g. a hidden `hidecode` setup cell), then surface those
        variables onto the figure cell(s) that use them. Best when several cells share controls, or to
        keep the knobs beside the figure.

    `controls` uses the layout grammar: `a,b,c` = a row of single controls; `[a,b],c` = a stacked
    column `[a,b]` then a column `c`; `""` clears the strip. Names must be `@bind` variables defined
    somewhere in the notebook (a typo is rejected with the list of available controls).
    """
    function surface_controls(notebook::String, cell::String, controls::String)::String
        nb, err = _nb(notebook); nb === nothing && return err
        res = agent_surface_controls!(nb, cell, controls; caller = _caller())
        return _surfaced(nb, "surface", Dict{String,Any}("cell" => cell, "controls" => controls), res)
    end

    # ── Multi-agent write safety (MULTIAGENT.md §3) ───────────────────────────
    # Only needed when SEVERAL agents drive one notebook. A solo agent ignores all of
    # this — your edits already carry your session id implicitly, so they just work.

    """
        acquire_floor(notebook) -> String

    Claim the notebook's BUILD-FLOOR before a run of edits, so no other agent can
    commit underneath you ("one voice at a time"). No token to manage — every edit you
    make is recognized as yours automatically; just `release_floor` when done. The lease
    auto-expires after a few minutes idle. If another agent holds it, you get told who.
    """
    function acquire_floor(notebook::String)::String
        nb, err = _nb(notebook); nb === nothing && return err
        ok, why = acquire_floor!(nb, _caller())
        ok || return "⛔ build-floor $why. Try again shortly, or coordinate via the team."
        return "🔓 build-floor acquired — you hold it; other agents are locked out until slate.release_floor (auto-expires after $(Int(NotebookServer.FLOOR_TTL))s idle). Your edits carry your session automatically."
    end

    """
        release_floor(notebook) -> String

    Release the build-floor you hold so other agents can commit.
    """
    function release_floor(notebook::String)::String
        nb, err = _nb(notebook); nb === nothing && return err
        return release_floor!(nb, _caller()) ? "✅ build-floor released." : "(you don't hold the build-floor — nothing to release)"
    end

    """
        index_docs(notebook, modules) -> String

    Index the documentation of `using`'d packages/modules (comma- or space-separated
    names) into semantic search so `search_docs` can find them. The modules must be
    loaded in the notebook first (a cell with `using Foo`).
    """
    function index_docs(notebook::String, modules::String)::String
        nb, err = _nb(notebook); nb === nothing && return err
        mods = String[strip(m) for m in split(modules, r"[,\s]+") if !isempty(strip(m))]
        isempty(mods) && return "Name the packages/modules to index (comma-separated); they must be `using`'d in the notebook."
        recs = ReportEngine.harvest_docs(nb.kernel, nb.report, mods)
        n = index_docs!(recs)
        n == 0 || NotebookServer.ensure_docs_fts!()   # light up lexical search + module filters for these
        return n == 0 ?
            "Indexed nothing — are the modules loaded (run `using …`) and the docs service (Ollama/Qdrant) up?" :
            "Indexed $n documented symbols from $(join(mods, ", ")). Search them with slate.search_docs."
    end

    """
        search_docs(notebook, query) -> String

    Fuzzy SEMANTIC search of indexed docs ("a function that sorts in place") — discover
    Julia/package API by meaning instead of reading source (you have no file access).
    Build the index first with `index_docs`.
    """
    function search_docs_tool(notebook::String, query::String)::String
        nb, _ = _nb(notebook)   # scope to this notebook's packages when resolvable; unfiltered otherwise
        mods = nb === nothing ? String[] : NotebookServer._inscope_modules(nb)
        res = search_docs(query; modules = mods)
        isempty(res) && return "No matches — build the index first with slate.index_docs, or rephrase."
        io = IOBuffer()
        # Shown RELATIVE to the best hit. The backend's score is a Reciprocal Rank Fusion sum
        # (`weight / (60 + rank)` per engine), so its absolute value is bounded near 0.05 whatever the
        # match quality — printed raw it reads like a confidence and says "0.04" for an excellent hit.
        # A percentage of the top result is the part that carries information: how much weaker than
        # the best answer this one is.
        top = maximum(Float64(get(r, "score", 0.0)) for r in res)
        for r in res
            rel = top > 0 ? round(Int, 100 * Float64(get(r, "score", 0.0)) / top) : 100
            println(io, "● $(r["module"]).$(r["name"])  ($(rel)% of top)")
            snip = NotebookServer.doc_summary(string(r["doc"]))
            isempty(strip(snip)) || println(io, snip)
            println(io)
        end
        return String(take!(io))
    end

    """
        view(notebook, cell) -> image

    SEE a cell's rendered figure — returns the cell's PNG as an image you can look at
    (e.g. a CairoMakie plot), so you can inspect/verify/fix a visualization. Use this
    after running a plotting cell. ECharts/tables are interactive (not raster) — read
    those with `read`; text output also comes back via `read`.
    """
    function view_cell(notebook::String, cell::String)::String
        nb, err = _nb(notebook); nb === nothing && return err
        findfirst(c -> c.id == cell, nb.report.cells) === nothing &&
            return "No cell '$cell' in '$notebook' (use slate.read to list cells)."
        png = cell_image_fresh(nb, cell)   # CairoMakie/ECharts raster, or a fresh on-demand capture (md/table/value)
        png === nothing && return "Cell '$cell' has no figure to view yet — run a plotting cell (CairoMakie or an ECharts chart); text/data → use slate.read."
        isdefined(Main, :Kaimon) || return "Image view needs the Kaimon host (unavailable in standalone mode)."
        return getfield(Main, :Kaimon).KaimonGate.image_result(png; text = "Cell '$cell' — rendered figure")
    end

    """
        slide_view(notebook; slide = 1, step = "end", theme = "") -> image

    SEE a slide of the notebook's deck as the audience sees it: slide `slide` (counting from 1, as the
    deck numbers them) at build step `step` ("end" for its last step, or a number; 0 is the slide
    before any build). Figures show their state at that step, clips their last frame, math terms
    lit as they would be. Use it after building a slide to check that the text fits beside the
    figure, that a step brings in what it should, and that nothing is cut off. `slide = 0` shows
    the WHOLE DECK as a contact sheet, every slide at its last step: start a review there. The reply
    also gives the deck's position (which slide of how many, which step of how many) and the error of
    any math on the slide that failed to typeset. Needs Chrome, Chromium, Edge or Brave on the hub's
    machine (or KAIMONSLATE_CHROME pointing at one). `theme` names the Slate palette to paint in (e.g.
    "daylight", "nord"; "" for the default), since the headless browser does not know the author's.
    """
    function slide_view(notebook::String; slide::Int = 1, step::String = "end", theme::String = "")::String
        nb, err = _nb(notebook); nb === nothing && return err
        isdefined(Main, :Kaimon) || return "Image view needs the Kaimon host (unavailable in standalone mode)."
        k = lowercase(strip(step))
        (k == "end" || tryparse(Int, k) !== nothing) || return "step must be \"end\" or a number, got '$step'."
        at = slide <= 0 ? "sheet" : "$(slide).$(k)"
        png, pos, errs = try
            NotebookServer.deck_shot("$(_base())/n/$(nb.id)?deck=$(at)&shot=1" * NotebookServer._slatetheme_qs(theme))
        catch e
            return "Could not capture the slide: " * sprint(showerror, e)
        end
        text = slide <= 0 ? "The whole deck, each slide at its last step" : "Slide $slide, step $k — deck position: $pos"
        isempty(errs) || (text *= "\nMath that failed to typeset:\n" * join(("  • " * e for e in errs), "\n"))
        return getfield(Main, :Kaimon).KaimonGate.image_result(png; text)
    end

    """
        render_deck(notebook; length = "5:00", fps = 30, theme = "") -> String

    Render the notebook's whole deck to a silent MP4 exactly `length` long ("m:ss", or seconds), with a
    chapter per slide (a .vtt beside it), into `recordings/` beside the notebook. The deck is stepped
    through in a headless Chrome on the hub: transitions, builds and figure clips are recorded as they
    play, and each step then holds for its share of the length, by its rehearsed time if it has one,
    else by the words it brings in. A step is never shorter than its own motion; if the motion alone
    is longer than `length`, the reply says how long it needs. Rendering takes about as long as the
    deck's motion plays, not the video's length. Waits up to about four minutes; a longer render keeps
    going, and calling this again reports how far it has got (it does not start a second one). Needs
    Chrome, Chromium, Edge or Brave and ffmpeg on the hub's machine. `theme` names the Slate palette to paint in
    (e.g. "daylight", "nord"; "" for the default), since the headless browser does not know the author's.
    """
    function render_deck(notebook::String; length::String = "5:00", fps::Int = 30, theme::String = "")::String
        nb, err = _nb(notebook); nb === nothing && return err
        m = match(r"^\s*(?:(\d+):)?(\d+(?:\.\d+)?)\s*$", length)
        m === nothing && return "length must be m:ss or seconds, got '$length'."
        secs = parse(Int, something(m.captures[1], "0")) * 60 + parse(Float64, m.captures[2])
        st = NotebookServer.deck_render_start!(nb, _base(); seconds = secs, fps = clamp(fps, 10, 60), theme)
        t0 = time()
        while st["state"] == "running" && time() - t0 < 240
            sleep(2)
            st = NotebookServer.deck_render_status(nb)
        end
        file = get(st, "file", "")
        st["state"] == "done" && return "Rendered $(file) ($(length)), with chapters beside it (.vtt)."
        st["state"] == "error" && return "The render failed: $(st["message"])"
        return "Still rendering ($(st["message"])) into $(file); call render_deck again to check on it."
    end

    """
        inspect(notebook, cell) -> String

    Everything about one cell, for inspecting while you build: its state (kind/state/deps/
    reads/writes/duration/flags), source, the canonical result, and its edit history. Use it
    after add_cell/edit_cell/run to decide the next step. (Rendered figure → slate.view;
    whole notebook → slate.read.)
    """
    function inspect_cell(notebook::String, cell::String)::String
        nb, err = _nb(notebook); nb === nothing && return err
        return cell_inspect(nb, cell)
    end

    """
        set_bind(notebook, name; value="") -> String

    Set a `@bind` control's value from OUTSIDE the browser — the write-half of the reactive loop
    (`read`/`inspect` observe state; this DRIVES it). Routes through the exact same path as a
    browser change: coerce against the widget, update the registry, restale the reader cells, and
    fire any `@onclick`/`@onchange` handler. Works headless — no open tab required.

    `name` is the bound variable (e.g. "njobs"), NOT a cell id. `value` is JSON: a number ("42"),
    bool ("true"), string, or array ("[1,2]"); a bare word that isn't valid JSON is taken literally.
    For Select/Radio/MultiSelect/MultiCheckBox, `value` is an option value, and an array names a
    tuple option ("[\"dog\", 2]"). Some option lists (tuples, structs, two options with the same
    text) give each option an `#opt:` key: the reply then shows the key, and `value` can also be a key.
    For a Button, OMIT `value` — a valueless set is a CLICK: the server increments the click count
    and fires the handler, so you never need to read (or race) the current count.
    """
    function set_bind_tool(notebook::String, name::String; value::String = "")::String
        nb, err = _nb(notebook); nb === nothing && return err
        bindref, _ = NotebookServer._bind_index(nb.report)
        entry = get(bindref, name, nothing)
        if entry === nothing
            names = sort(collect(keys(bindref)))
            return isempty(names) ? "⛔ '$(basename(nb.path))' has no @bind controls." :
                   "⛔ no @bind named '$name' (available: $(join(names, ", ")))."
        end
        cell, spec = entry
        isbtn = spec.widget == "button"
        v = if isempty(strip(value))
            isbtn || return "⛔ '$name' is a $(spec.widget) — pass value= (JSON), e.g. value=\"5\". Only a button fires with no value (a click)."
            nothing                                   # valueless → server-side click increment
        else
            try; JSON.parse(value); catch; String(value); end
        end
        NotebookServer.set_bind!(nb, cell.id, name, v)
        newv = let (br, _) = NotebookServer._bind_index(nb.report)
            haskey(br, name) ? br[name][2].value : v
        end
        return "✅ $name = $(repr(newv))" * (isbtn && v === nothing ? "  (button clicked)" : "")
    end

    """
        settings(notebook; key="", value="", clear="false") -> String

    Read or change a notebook's own settings: the ones under Settings → This notebook, kept in the
    `.jl` so they travel with it. Among them the slide deck's style (`deckstyle`), default transition
    (`slidetransition`), autoplay seconds (`slideauto`), aspect ratio (`slideratio`) and the heading level
    that starts a slide (`slidelevel`), the deck settings TOML (`decksettings`), and the citation style.

    With no `key`: every setting with its current value and, for a choice, the allowed values. With
    `key` and `value`: set it (open pages update). `clear="true"`: back to its default. A set of
    `decksettings` also lists the warnings of its checks: a key or value that fails one is not used.
    """
    function settings_tool(notebook::String; key::String = "", value::String = "", clear::String = "false")::String
        nb, err = _nb(notebook); nb === nothing && return err
        NS = NotebookServer
        if isempty(strip(key))
            io = IOBuffer()
            for it in NS.notebook_config_payload(nb)["items"]
                ch = isempty(it["choices"]) ? "" : "  (" * join(map(c -> isempty(c) ? "\"\"" : c, it["choices"]), " | ") * ")"
                println(io, rpad(it["key"], 16), " = ", repr(it["value"]), it["overridden"] ? "  [set here]" : "",
                        ch, it["readonly"] ? "  read-only" : "", "  — ", it["label"])
            end
            return String(take!(io))
        end
        it = NS._config_item(String(key))
        it === nothing && return "⛔ no setting '$key'. Call settings(notebook) with no key to list them."
        get(it, :readonly, false) && return "⛔ '$key' is read-only here."
        doclear = lowercase(strip(clear)) in ("true", "1", "yes")
        if !doclear && !isempty(it.choices) && !(value in it.choices)
            return "⛔ '$value' is not a choice for '$key': " * join(map(c -> isempty(c) ? "\"\"" : c, it.choices), " | ")
        end
        res = NS.set_notebook_config!(nb, key, value; clear = doclear)
        get(res, "ok", false) === true || return "⛔ " * string(get(res, "message", "could not set '$key'"))
        NS._agent_push!(nb)
        now = get(nb.report.meta, String(key), it.default)
        warns = key == "decksettings" ? NS.notebook_deck_settings(nb).warnings : String[]
        return "✅ $key = $(repr(now))" * (doclear ? "  (default)" : "") * join(("\n⚠ " * w for w in warns))
    end

    """
        diag(notebook) -> String

    Browser diagnostics for an OPEN notebook tab: console errors, failed resource loads
    (e.g. 404s), and unhandled promise rejections captured by the live page. Push-based —
    reflects the most recent tab session, so open the notebook in a browser and reload to
    refresh. Use after a front-end change to verify the console is clean (no headless browser
    needed). Reports "✓ clean" when nothing was captured.
    """
    function notebook_diag(notebook::String)::String
        nb, err = _nb(notebook); nb === nothing && return err
        return diag_report(nb)
    end

    """
        eval(notebook, source; ephemeral="0", region="", memo_key="", memo_threshold="0") -> String

    Run `source` as Julia in the notebook's LIVE kernel (its LOCAL worker; a cell tagged
    `region=<name>` lives on that region's worker, so pass `region`) and return its captured output — a
    throwaway diagnostic scratchpad that does NOT create a cell or touch the `.jl`. Use it for
    one-off checks against the notebook's state (inspect a variable, a quick parameter scan, a
    sanity plot you save to a file with `Read`) WITHOUT littering the notebook with diagnostic
    cells. Persistent work still goes through `add_cell`/`edit_cell` — this is for diagnostics.

    It shares the notebook's kernel namespace: a bare `x = …` LEAKS (handy for setting up
    diagnostic state across calls), while wrapping in `let … end` — or passing `ephemeral="1"`,
    which wraps your code in a child scope — keeps bindings local (a pure read-only poke). Runs
    ON the notebook's eval queue (serialised with cell runs), so it never races a parallel batch.

    LONG EVALS DON'T TIME OUT: if the eval outruns a ~30s grace window it's promoted to a background
    job (like the gate `ex`) and the call returns a job id immediately — the eval keeps computing on
    the worker; collect its result with `check_eval(notebook, job)`. So use `eval` freely for slow
    computations; you'll just get a job id to collect instead of blocking. There is no `background`
    flag here and you don't need one — promotion is automatic. While a job runs, keep working or
    poll: never sleep or idle to pass the time, since the worker computes at the same rate either
    way and holds your result until you ask.

    `region="name"` runs it on that region's worker instead, in the namespace its cells see (the
    local worker does not have a region cell's bindings or packages). A region whose worker is not
    up yet (queued for a node, connecting, preparing) answers with what it is waiting for: run one
    of its cells, or retry once it is up.
    """
    function scratch_eval(notebook::String, source::String; ephemeral::String = "0", region::String = "",
                          memo_key::String = "", memo_threshold::String = "0")::String
        nb, err = _nb(notebook); nb === nothing && return err
        r = agent_scratch_eval_bg!(nb, source; region = strip(region),
            ephemeral = lowercase(ephemeral) in ("1", "true", "yes", "on"),
            memo_key = memo_key, memo_threshold = something(tryparse(Float64, memo_threshold), 0.0))
        return _surfaced(nb, "eval", Dict{String,Any}("source" => source, "ephemeral" => ephemeral, "region" => region), r.text)
    end
    """
        check_eval(notebook, job) -> String

    Collect a background job — the id `eval`, `run`, `add_cell` and `edit_cell` hand back when work
    outran its ~30s grace window. Returns the captured result once it finishes (and forgets the job),
    else a still-running note with elapsed time and any progress the cell reported.

    This is a COLLECTION call, not a wait: it returns at once either way and never blocks. So poll it
    when you have run out of other work, not on a timer, and never sleep between polls — the job runs
    on the worker at its own rate and keeps your result until you ask for it, so time spent waiting is
    only your time. If a poll says still running, do something else useful and come back.

    Mirrors the gate `check_eval` for `ex`. The job id is global; `notebook` just routes/validates
    the caller.
    """
    function check_scratch_eval(notebook::String, job::String)::String
        nb, err = _nb(notebook); nb === nothing && return err
        return scratch_check(job)
    end

    """
        eval_js(notebook, code) -> String

    Run `code` as JavaScript IN THE OPEN BROWSER TAB and return its result — the general way to
    drive or inspect the live notebook UI without a headless browser. Runs in the page's global
    scope, so page globals are reachable: invoke actions (`renderCharts(c)`, open a dialog, click a
    handler), read live state (`nbState`, a chart's resolved option `charts[id][0].getOption()`,
    DOM/computed styles), or trigger a reactive flow. The last expression is the return value; a
    returned Promise is awaited (so `await`-style snippets work). The value comes back JSON-encoded
    (functions / DOM nodes / cycles are collapsed, size-capped). Needs an OPEN tab — returns a notice
    if none answers in time. NOTE: this CANNOT capture a browser download (e.g. the PDF blob from
    `exportPdf()`); to inspect generated artifacts use the server-side tool (`slate.export_pdf`).
    """
    function eval_js(notebook::String, code::String)::String
        nb, err = _nb(notebook); nb === nothing && return err
        res = request_live_eval(nb, code)
        res === nothing && return "No open browser tab answered. Open/reload the notebook in a browser, then retry — eval_js runs in the live page."
        res isa AbstractDict || return string(res)
        get(res, "ok", false) === true && return String(get(res, "result", "null"))
        return "JS error: " * String(get(res, "error", "(unknown)"))
    end

    """
        export_pdf(notebook; theme="light", params="0", source="1", style="article",
                   columns="1", code="normal", body="", path="") -> String

    Render the notebook to a publication-quality PDF (the same server-side Typst pipeline as
    the browser's "Export PDF") and WRITE it to a file, so you can open that file with `Read`
    to verify the result — layout, figures, math, and whether interactive chrome or `@bind`
    parameter strips leaked in. This is how you check the PDF without a browser. Options mirror
    the export dialog: `theme ∈ ("light","dark")` sets the PAGE chrome; `charttheme` names the Slate
    PALETTE figures render in (e.g. "daylight"/"midnight"/"nord" — default: derived from `theme`) and
    `override="1"` re-renders native (Makie) figures under it too (the dialog's Light/Dark override —
    without it, only ECharts + page chrome follow the palette, Makie keeps its baked-in theme);
    `params="1"` shows the frozen `@bind`
    parameter strip (hidden by default); `source="0"` drops code listings; `style ∈
    ("article","report")`; `columns ∈ ("1","2")`; `code ∈ ("normal","small","smaller","tiny",
    "hidden")`; `body ∈ ("","large","normal","compact","small")`. `path` overrides the output
    file (default: a temp path). Returns the written path — pass it to `Read` to see the pages.
    For a deck (`slides` or `present`), the answer also lists the export warnings of the export
    dialog: a deck setting that failed its check, and each slide that does not fit at the text
    floor.

    Set `layout="slides"` to render a 16:9 (or the notebook's `slideratio`, 16:10 or 4:3) presentation DECK — one slide
    per page, segmented by markdown headings + `slide`/`notes` cell tags (see the live "Present"
    mode). On a deck, code is hidden by default (set `source="1"`/`code` to show it) and
    `notes="1"` appends a speaker-notes section.

    Set `layout="present"` to print the LIVE deck instead, as the audience sees it: one page per
    slide at its last step, drawn by the deck's own CSS in a headless browser (Chrome, Chromium,
    Edge or Brave on the hub's machine, or KAIMONSLATE_CHROME), in the Slate palette `charttheme` names ("" for the
    default). `steps="all"` prints a page for every step of each slide instead. Only `path`,
    `charttheme` and `steps` apply; the other options are for Typst.
    """
    function export_pdf_tool(notebook::String; theme::String = "light", charttheme::String = "",
                             override::String = "0", params::String = "0",
                             source::String = "1", style::String = "article", columns::String = "1",
                             code::String = "normal", body::String = "", path::String = "",
                             layout::String = "article", notes::String = "0", steps::String = "")::String
        nb, err = _nb(notebook); nb === nothing && return err
        # A cell whose output is HTML (a record grid, a custom card) has no figure bytes behind it,
        # so the PDF gets one by rasterising the rendered card IN AN OPEN TAB. Exporting headless
        # is the normal case for this tool, and the fallback is quiet: the PDF still builds and
        # those cells come out as plain text. Count them first so the answer can say so, rather
        # than leaving the caller to notice that a grid they expected is missing.
        # HTML outputs that carry a markdown form are typeset, so they need no tab. A print of the
        # live deck draws the cards itself.
        htmlcells = layout == "present" ? 0 : count(c -> NotebookServer._has_html_output(c) &&
                               NotebookServer._output_chunk(c.output, "text/markdown") === nothing, nb.report.cells)
        notab = htmlcells > 0 && lock(nb.llock) do; isempty(nb.listeners); end
        # Deck defaults: code hidden unless the caller explicitly opts in.
        slides = layout == "slides"
        slide_source = slides ? (source == "1") : (source != "0")
        pdf, warns = try
            layout == "present" ?
                NotebookServer.deck_print_report(nb, _base(); theme = charttheme, steps) :
            NotebookServer._export_pdf_report(nb; include_source = slide_source, style = style,
                       columns = something(tryparse(Int, columns), 1), theme = theme,
                       charttheme = charttheme, override = override == "1",
                       code = code, body = body, include_params = params == "1",
                       layout = layout, notes = notes == "1",
                       level = get(nb.report.meta, "slidelevel", 2))
        catch e
            return "PDF export failed: " * sprint(showerror, e)
        end
        # Per-user default directory, for the same reason the worker logs are: a fixed name under the
        # shared unix `tempdir()` belongs to whoever creates it first, and everyone after them gets
        # EACCES on the write. An explicit `path` is the caller's business and is used as given.
        out, werr = _write_export(nb, path, pdf, ".pdf", "PDF rendered")
        werr === nothing || return werr
        warn = notab ? "\n⚠ $htmlcells cell(s) render as HTML (a record grid, a custom card). No " *
                       "browser tab is open, so they fell back to plain text — the PDF is complete " *
                       "but those cells are not what the page shows. Open the notebook in a browser " *
                       "and re-export to capture them." : ""
        # The export warnings of the dialog: deck settings checks and slides at the fit floor.
        isempty(warns) || (warn *= "\nExport warnings (the PDF is complete):" * join(("\n⚠ " * w for w in warns)))
        return "Wrote $(length(pdf)) bytes → $out\n(open it with Read to view the pages)" * warn
    end

    """
        export(notebook; format, path="") -> String

    Export the notebook as a slide deck with an exporter that one of its loaded packages registers
    (`SlateExtensionsBase.register_exporter!`, for example a PowerPoint writer of a deck template),
    and WRITE the file. `format` is the name of the exporter; an unknown name lists the registered
    ones. The exporter gets the slides with the boxes and the text sizes of the slides PDF, in the
    default palette of the slides PDF. `path` overrides the output file (default: a temp path with the
    file extension of the exporter). Returns the written path and the export warnings of the dialog:
    those of the slides PDF, then those that the exporter gives.
    """
    function export_tool(notebook::String; format::String = "", path::String = "")::String
        nb, err = _nb(notebook); nb === nothing && return err
        r = try
            NotebookServer.export_with(nb, format)
        catch e
            return "Export failed: " * sprint(showerror, e)
        end
        if r === nothing
            names = [e.name for e in NotebookServer.notebook_exporters(nb)]
            return "No exporter named \"$format\". " *
                   (isempty(names) ? "The packages of this notebook register none." : "Registered: " * join(names, ", ") * ".")
        end
        out, werr = _write_export(nb, path, r.bytes, "." * r.exporter.ext, "Exported")
        werr === nothing || return werr
        warn = isempty(r.warnings) ? "" : "\nExport warnings (the file is complete):" * join(("\n⚠ " * w for w in r.warnings))
        return "Wrote $(length(r.bytes)) bytes → $out" * warn
    end

    """
        export_app(notebook, dir; theme="", pagewidth="", port="0", agent="0") -> String

    Write this notebook to `dir` as a self-contained **application**. Running `julia run.jl` inside
    that folder — here, or on any machine you copy it to, needing only Julia 1.12+ — installs the
    environment, reconstructs the notebook's exact packages, and serves it as an app: prose,
    results, figures and live controls, with the authoring API refused server-side. Windows users
    double-click `run.bat`.

    `title` names the app — it becomes the bundle filename and the served id, so a reader sees
    `/n/band-deconvolution` rather than `/n/app_standalone`. Omitted, it comes from the document's
    own title (its `role=title` cell), falling back to the notebook filename only if there is none.

    `theme`/`pagewidth` set what a visitor sees before expressing a preference of their own
    (a Slate palette name — "daylight", "midnight", "nord", … — and a column width in px). `port`
    pins the port (0 = pick a free one; `SLATE_PORT` overrides at run time). `agent="1"` includes
    the in-notebook AI agent, off by default since an app's readers are not authoring.

    WHAT SHIPS: by default the project's git-TRACKED files — right, because it carries the source
    and omits build output, scratch and strays. `include` is a comma-separated list of extra
    project-relative files/directories to carry anyway, for parts of the app that are deliberately
    untracked. The common case is reference data under the notebook's `datadir()`, which is
    git-ignored BY CONSTRUCTION (that dir self-ignores so a stray database is never committed) —
    so an app whose samples live there arrives unable to load them:
    `include="assets/spectra,reference"`. A project with NO commits has no tracked files at all and
    falls back to a partial copy; that is warned about, because it looks fine until deployed.

    There is **no authentication**: anything that can reach the port can drive the app and read its
    results. Treat "who can reach this port" as the whole access-control story.
    """
    function export_app_tool(notebook::String, dir::String; theme::String = "", pagewidth::String = "",
                             port::String = "0", agent::String = "0", include::String = "",
                             title::String = "")::String
        nb, err = _nb(notebook); nb === nothing && return err
        kw = Dict{Symbol,Any}()
        isempty(theme) || (kw[:theme] = theme)
        isempty(pagewidth) || (kw[:pagewidth] = pagewidth)
        extra = String[strip(s) for s in split(include, ','; keepempty = false) if !isempty(strip(s))]
        out = try
            export_app(nb, dir; appdefaults = app_defaults(; kw...),
                       port = something(tryparse(Int, port), 0), agent = agent == "1",
                       include = extra, title = title)
        catch e
            return "App export failed: " * sprint(showerror, e)
        end
        files = join(sort(readdir(out)), ", ")
        return """
        Wrote the app → $out
          $files

        To run it there:  cd $out && julia run.jl
        First run installs + precompiles the environment (minutes); later starts are fast.
        Operator page once it's up: /status  ·  no authentication — the port is the access control.
        """
    end

    """
        export_docs(notebook, dir="") -> String

    Write this notebook as a **doc bundle** for a Documenter / DocumenterVitepress site that uses the
    DocumenterSlate plugin, from its current live state (outputs as they stand; run it first if cells
    are stale). `@replay` controls are swept, so they stay interactive on the docs page.

    `dir` is where the bundle goes; relative paths resolve against the notebook's project. Empty →
    `docs/slate/<notebook>` under the nearest directory whose `docs/` has a `make.jl`. The folder's
    name is what a docs page calls the notebook: ```` ```@slate <name> ```` places the whole
    notebook (prose as the page's markdown, code as code blocks, outputs live), and
    ```` ```@slate <name> <cell> ```` one cell. Commit the folder with the docs.
    """
    function export_docs_tool(notebook::String; dir::String = "")::String
        nb, err = _nb(notebook); nb === nothing && return err
        NS = NotebookServer
        d = strip(expanduser(dir))
        dest = isempty(d) ? NS.doc_bundle_default_dir(nb) : isabspath(d) ? d :
               joinpath((r = NS._proj_root(nb); isempty(r) ? dirname(abspath(nb.path)) : r), d)
        man = try
            NS.export_doc_bundle(nb, normpath(dest); render_info = Dict{String,Any}("via" => "agent"))
        catch e
            return "Docs export failed: " * sprint(showerror, e)
        end
        name = basename(normpath(dest))
        withoutput = count(c -> get(c, "output", false) === true, man["cells"])
        errs = man["rendered"]["errors"]
        return string("Wrote the doc bundle → ", normpath(dest), "\n  ", withoutput, " cells with output, ",
                      length(man["replays"]), " replay sweep(s)",
                      isempty(errs) ? "" : string("\n  cells with errors (their error output is bundled): ", join(errs, ", ")),
                      "\n\nIn a docs page:  ```@slate ", name, "```  (whole notebook)  or  ```@slate ", name,
                      " <cell>```  (one cell).")
    end

    """
        pkg(notebook; op="list", name="") -> String

    View or manage THIS NOTEBOOK's own package dependencies — the packages it adds on top of its
    parent project, kept in the notebook's forked env and recorded in the `.jl` `Slate.env` footer.
    Use THIS, not `Pkg.add` or editing a `Project.toml`, to give a notebook a dependency:

    - `op="list"` (default): the notebook's own added packages, plus the deps inherited from the
      parent project (read-only).
    - `op="add", name="VideoIO"`: install it into the notebook's env, re-run the code cells so a
      `using VideoIO` lights up, and record it in the footer so the notebook stays reproducible.
      Add SEVERAL at once — `name="VideoIO, ColorTypes, ImageMorphology"` (whitespace/comma
      separated) — to resolve + precompile them together and re-run the notebook just once.
      Each add-spec can be a registry name (`Foo` or `Foo@1.2.3` for a pinned version), a **git URL**
      (`https://github.com/u/Y.jl`, optionally `…#rev` where rev is a tag/release, branch, or commit
      SHA → `Pkg.add(url=…, rev=…)`), or a **local path** (`~/dev/MyPkg`, `/abs/path`, `./rel`) which is
      `develop`ed (mutable, hot-reloadable). Registry + git specs stay reproducible and travel to a
      remote worker via the notebook's Manifest; a develop'd local checkout is rsync'd to the remote.
    - `op="rm", name="VideoIO"`: remove it (also accepts several).

    Adding may precompile (can take a while). The parent project's deps are never touched.
    """
    function pkg(notebook::String; op::String = "list", name::String = "")::String
        nb, err = _nb(notebook); nb === nothing && return err
        if op == "list"
            e = NotebookServer._notebook_adds(nb)
            _prov(p) = get(p, "source", "registry") == "path" ? "  [dev: $(get(p, "origin", ""))]" :
                       get(p, "source", "registry") == "git" ? "  [git: $(get(p, "origin", ""))]" : ""
            adds = isempty(e.adds) ? "  (none yet)" :
                   join(["  $(get(p, "name", "")) $(get(p, "version", ""))$(_prov(p))" for p in e.adds], "\n")
            parent = isempty(e.parent) ? "" :
                     "\nInherited from parent ($(basename(e.parentpath))) — read-only:\n  " *
                     join([string(get(p, "name", "")) for p in e.parent], ", ")
            head = e.detached ? "Notebook packages (detached — this env is everything):" :
                                "Notebook packages (its own adds):"
            return "$head\n$adds$parent"
        end
        (op in ("add", "rm")) || return "bad op '$op' — use op=list|add|rm."
        isempty(strip(name)) && return "op=$op needs name=<package>."
        res = NotebookServer.notebook_pkg_op!(nb, op, name)
        get(res, "ok", false) === true ?
            "✅ $(op == "add" ? "added" : "removed") $name — notebook env updated & Slate.env footer synced." :
            "❌ $op $name failed: $(get(res, "message", "?"))"
    end

    # ── Site membership: the model publishing actually runs on ────────────────────────────────────
    # A notebook is built into a SITE's canonical local copy, and the SITE deploys to its targets.
    # That membership lives in the site build's manifest (`publish_sites_info`), NOT in the doc-level
    # `assignedTargets` list — which is only the standalone escape hatch. Resolving publishing off
    # `assignedTargets` is what made a fully-configured site member look like it had no destinations.
    _member_sites(nb) = [s for s in get(NotebookServer.publish_sites_info(nb), "sites", Any[])
                         if get(s, "member", false) === true]

    _site_targets(s) = String[String(t) for t in get(s, "targets", String[])]
    _site_dests(s) = isempty(_site_targets(s)) ? "(local-only)" : join(_site_targets(s), ", ")
    _site_line(s, mark = "") =
        "  " * mark * String(get(s, "name", "?")) *
        (get(s, "isHome", false) === true ? "  ★ front page" : "") *
        "  → " * _site_dests(s) *
        (isempty(String(get(s, "url", ""))) ? "" : "  " * String(get(s, "url", "")))

    # Per-target result rows shared by the site publish/sync paths.
    _result_lines(res) = ["$(r["ok"] ? "✅" : "❌") $(r["target"]) — $(r["status"])" *
                          (isempty(String(get(r, "url", ""))) ? "" : " → " * String(r["url"])) *
                          (isempty(String(get(r, "doi", ""))) ? "" : " (DOI $(r["doi"]))")
                          for r in get(res, "results", Any[])]

    """
        publish(notebook; site="", targets="") -> String

    Publish THIS notebook. Publishing is SITE-FIRST: the notebook is built into a site's canonical
    local copy, and the SITE deploys to its destination targets (GitHub Pages, Cloudflare Pages,
    S3/R2, rsync, …), recording each result in the publish ledger. With no arguments this resolves
    the site(s) this notebook is a member of — read or change that with `slate.site_membership`.
    Pass `site="name"` to choose when it belongs to several.

    `targets="a,b"` is the ESCAPE HATCH: publish this document straight to named targets, bypassing
    sites entirely. That ships the notebook as a STANDALONE page — no site index, nav, or siblings —
    so use it only for a document that isn't part of a site.

    To deploy a site without rebuilding it from this notebook — and to DRY-RUN first — use
    `slate.site_publish`. Publishing only ever touches OUTPUT (a `gh-pages`-style branch / bucket),
    never a source repo. ARCHIVES (Zenodo DOIs) are a different verb — permanent and immutable,
    never part of a site push; mint one deliberately with `slate.archive`.
    """
    function publish_tool(notebook::String; site::String = "", targets::String = "")::String
        nb, err = _nb(notebook); nb === nothing && return err
        names = String[String(strip(t)) for t in split(targets, ',') if !isempty(strip(t))]
        sname = String(strip(site))
        # ── Site-first path (explicit `targets` opts out) ─────────────────────────────────────────
        if isempty(names)
            sites = try
                _member_sites(nb)
            catch e
                return "⛔ Could not read site membership: " * sprint(showerror, e)
            end
            if isempty(sname)
                length(sites) == 1 && (sname = String(get(sites[1], "name", "")))
                length(sites) > 1 && return "This notebook belongs to several sites — pass site=\"name\":\n" *
                                            join([_site_line(s) for s in sites], "\n")
            elseif !any(s -> String(get(s, "name", "")) == sname, sites)
                # Naming a site it isn't in is a membership change, not a publish — never implicit.
                return "⛔ This notebook is not a member of site '$sname'. Add it first:\n" *
                       "  slate.site_membership(notebook, site=\"$sname\", member=\"true\")"
            end
        end
        if !isempty(sname)
            res = try
                NotebookServer.publish_to_site!(nb, sname; hub = _hub())
            catch e
                return _surfaced(nb, "publish", Dict{String,Any}("site" => sname),
                                 "⛔ Publish failed: " * sprint(showerror, e))
            end
            msg = if get(res, "localOnly", false) === true
                "✅ Staged into site '$sname' — it has no configured destinations, so nothing deployed.\n" *
                "   Preview: $(get(res, "url", ""))  ·  add destinations with " *
                "slate.sites(op=\"set\", name=\"$sname\", targets=\"…\")"
            else
                (get(res, "ok", false) === true ? "Published into site '$sname'" :
                 "Site '$sname' published with errors") * ":\n" * join(_result_lines(res), "\n")
            end
            return _surfaced(nb, "publish", Dict{String,Any}("site" => sname), msg)
        end
        # ── Standalone document path (explicit targets, or a doc-level assignment) ────────────────
        note = ""
        if isempty(names)
            info = NotebookServer.publish_doc_info(nb)
            names = String[String(t) for t in get(info, "assignedTargets", String[])]
            # An archive assigned to the doc (a past deposit) must not be re-minted as a side
            # effect of an implicit "publish everywhere" — archives are always explicit.
            archives = try; Set(NotebookServer.archive_target_names()); catch; Set{String}(); end
            skipped = [n for n in names if n in archives]
            if !isempty(skipped)
                filter!(n -> !(n in archives), names)
                note = "\n(skipped archive target$(length(skipped) == 1 ? "" : "s") $(join(skipped, ", ")) — a DOI deposit is deliberate; use slate.archive)"
            end
        end
        isempty(names) && return "Nothing to publish to: this notebook isn't a member of any site, and its " *
            "document has no targets assigned.\n" *
            "  • Site (the normal route): slate.site_membership(notebook) to see the sites, then " *
            "…(notebook, site=\"…\", member=\"true\") and publish again.\n" *
            "  • Standalone page: slate.publish(notebook, targets=\"name1,name2\")." * note
        res = try
            NotebookServer.run_publish(nb, names)
        catch e
            return _surfaced(nb, "publish", Dict{String,Any}("targets" => join(names, ",")),
                             "⛔ Publish failed: " * sprint(showerror, e))
        end
        lines = ["$(r["ok"] ? "✅" : "❌") $(r["target"]) — $(r["status"])" *
                 (isempty(r["url"]) ? "" : " → " * r["url"]) *
                 (isempty(r["doi"]) ? "" : " (DOI $(r["doi"]))") for r in res["results"]]
        msg = (res["ok"] ? "Published" : "Publish completed with errors") * ":\n" * join(lines, "\n") * note
        return _surfaced(nb, "publish", Dict{String,Any}("targets" => join(names, ",")), msg)
    end

    """
        archive(notebook; target="") -> String

    ⚠ PERMANENT: deposit this notebook's standalone bundle to an ARCHIVE target (Zenodo), minting an
    immutable, citable DOI version that can never be edited or deleted. This is a milestone act (a
    release, a paper) — NEVER do it casually or as part of routine publishing, and CONFIRM WITH THE
    USER before calling unless they just asked for exactly this. `target` is the archive target's
    name from the Publishing manager; empty is accepted only when exactly one archive target is
    configured. Live-site publishing is `slate.publish`.
    """
    function archive_tool(notebook::String; target::String = "")::String
        nb, err = _nb(notebook); nb === nothing && return err
        archives = try
            NotebookServer.archive_target_names()
        catch e
            return "⛔ Could not read the publish ledger: " * sprint(showerror, e)
        end
        isempty(archives) && return "No archive target configured. Add one in the Publishing manager (kind=zenodo, with the API token in Secrets), then retry."
        name = String(strip(target))
        if isempty(name)
            length(archives) == 1 || return "Several archive targets configured ($(join(archives, ", "))) — pass target=\"name\"."
            name = archives[1]
        elseif !(name in archives)
            return "⛔ '$name' is not an archive target (archives: $(join(archives, ", "))). Live sites go through slate.publish."
        end
        res = try
            NotebookServer.run_publish(nb, [name]; archive = true)
        catch e
            return _surfaced(nb, "archive", Dict{String,Any}("target" => name),
                             "⛔ Archive failed: " * sprint(showerror, e))
        end
        r = res["results"][1]
        msg = r["ok"] ?
            "✅ Archived — DOI $(r["doi"]) (permanent, citable; this version can never be changed)" *
            (isempty(r["url"]) ? "" : " → " * r["url"]) :
            "❌ Archive failed: $(r["status"])\n$(r["log"])"
        return _surfaced(nb, "archive", Dict{String,Any}("target" => name), msg)
    end

    """
        publish_history(notebook="") -> String

    The publish ledger — a durable record of what was published where, and when. Pass `notebook` for
    just that document's history (timestamped events with live URLs / DOIs / commit SHAs); leave it
    empty for a summary across all documents and the configured targets.
    """
    function publish_history_tool(; notebook::String = "")::String
        if !isempty(strip(notebook))
            nb, err = _nb(notebook); nb === nothing && return err
            info = NotebookServer.publish_doc_info(nb)
            evs = get(info, "events", Any[])
            isempty(evs) && return string("No publish history for '", get(info, "slug", ""), "' yet.")
            lines = ["  $(e["ts"])  $(e["target"])  $(e["status"])" *
                     (isempty(e["url"]) ? "" : "  " * e["url"]) *
                     (isempty(e["doi"]) ? "" : "  DOI " * e["doi"]) for e in evs]
            return "History for $(get(info, "title", "")) [$(get(info, "docId", ""))]:\n" * join(lines, "\n")
        end
        view = NotebookServer.publish_ledger_view()
        docs = get(view, "documents", Any[]); tgts = get(view, "targets", Any[])
        dl = isempty(docs) ? "  (nothing published yet)" :
             join(["  $(d["title"]) [$(length(d["events"])) events] → $(join(d["targets"], ", "))" for d in docs], "\n")
        tl = isempty(tgts) ? "  (no targets configured)" :
             join(["  $(t["name"]) ($(t["kind"]))" for t in tgts], "\n")
        return "Publish ledger (backend: $(get(view, "backend", "?"))):\nDocuments:\n$dl\nTargets:\n$tl"
    end

    """
        publish_targets(op="list"; name="", kind="", config="") -> String

    Manage the named publish TARGETS in the ledger (shared across notebooks). `op="list"` shows them;
    `op="add"` upserts target `name` of `kind` ("github-pages" | "cloudflare-pages" | "netlify" |
    "s3" | "r2" | "rsync" | "rsync-serve" | "zenodo") with a JSON `config` — e.g.
    `{"repo":"me/site"}`, `{"dest":"s3://bucket","endpoint":"…"}`, `{"secretRef":"zenodo-token"}`, or
    for "rsync-serve" (rsync to your own host + a self-hosted Julia static server there):
    `{"dest":"user@host:/path","url":"http://…","bind":"127.0.0.1","port":8080}`. `op="rm"` deletes
    it. Secret VALUES are never set here — put a `secretRef` in the config and store the token in the
    manager's secret store. Note "zenodo" is an ARCHIVE backend: configured here, but deposits are
    minted only via `slate.archive` (permanent, immutable DOIs) — `slate.publish` refuses it.

    Removal is LOCAL by default (the definition goes away; sites/documents are detached; deployed
    content stays live). `op="rm", purge="true"` ALSO tears down the deployed side where feasible —
    rsync-serve stops its remote server and deletes the served dir; static hosts are a no-op.
    """
    function publish_targets_tool(; op::String = "list", name::String = "", kind::String = "",
                                  config::String = "", purge::String = "")::String
        if op == "list"
            tgts = get(NotebookServer.publish_ledger_view(), "targets", Any[])
            isempty(tgts) && return "No publish targets configured. Add one, e.g.\n  slate.publish_targets(op=add, name=site, kind=github-pages, config={\"repo\":\"me/site\"})."
            rows = [string("  ", t["name"], "  (", t["kind"], ")  ", JSON.json(t["config"])) for t in tgts]
            return "Publish targets:\n" * join(rows, "\n")
        elseif op == "add"
            (isempty(strip(name)) || isempty(strip(kind))) && return "op=add needs name= and kind=."
            cfg = try
                isempty(strip(config)) ? Dict{String,Any}() : JSON.parse(config)
            catch e
                return "bad config JSON: " * sprint(showerror, e)
            end
            NotebookServer.publish_target_set!(String(name), String(kind), cfg)
            return string("✅ target '", name, "' (", kind, ") saved.")
        elseif op == "rm"
            isempty(strip(name)) && return "op=rm needs name=."
            view = NotebookServer.publish_target_delete!(String(name); purge = lowercase(purge) == "true")
            plog = get(view, "purgeLog", String[])
            return string("✅ target '", name, "' removed (references detached).",
                          isempty(plog) ? "" : "\n" * join(plog, "\n"))
        else
            return string("bad op '", op, "' — use list|add|rm.")
        end
    end

    """
        sites(op="list"; name="", targets="", home="", title="", paths="", purge="") -> String

    Manage publish SITES (logical portfolios: one canonical local build synced to a set of
    destination targets). `op="list"` shows them. `op="set"` creates/updates site `name`:
    `targets` = comma-separated target names, `home` = the home doc slug (optional), `title` = the
    site's display title ("" ⇒ the site name), `paths` = optional per-target subpaths as
    `target=subpath` pairs (comma-separated, e.g. `bucket=stat-mech,gh=blog`) so several sites can
    share one target without overwriting each other (blank ⇒ that target's root). A (target,
    subpath) already claimed by another site is refused. `op="delete"` removes the definition AND
    the local build — when the site has destination targets you must DECIDE about the deployed
    content: the first call reports the targets and asks you to re-invoke with `purge="true"` (also
    tear down deployed content where feasible — rsync-serve is stopped and wiped; static hosts stay
    live) or `purge="false"` (leave everything deployed as-is). Ask the user which they want.
    """
    function sites_tool(; op::String = "list", name::String = "", targets::String = "",
                        home::String = "", title::String = "", paths::String = "", purge::String = "")::String
        if op == "list"
            sites = get(NotebookServer.publish_ledger_view(), "sites", Any[])
            isempty(sites) && return "No sites yet. Create one: slate.sites(op=\"set\", name=\"…\", targets=\"t1,t2\")."
            return "Sites:\n" * join(["  $(s["name"])" *
                (isempty(String(get(s, "title", ""))) ? "" : "  “$(s["title"])”") *
                "  → " * (isempty(s["targets"]) ? "(local-only)" :
                    join([let p = String(get(get(s, "paths", Dict()), t, "")); isempty(p) ? t : "$t/$p"; end for t in s["targets"]], ", ")) *
                "  · $(length(get(s, "docs", []))) doc(s)" for s in sites], "\n")
        elseif op in ("set", "create")
            isempty(strip(name)) && return "op=set needs name=."
            ts = String[String(strip(t)) for t in split(targets, ',') if !isempty(strip(t))]
            pmap = Dict{String,String}()
            for pair in split(paths, ',')
                kv = split(pair, '='; limit = 2)
                length(kv) == 2 && !isempty(strip(kv[1])) && (pmap[String(strip(kv[1]))] = String(strip(kv[2])))
            end
            try
                NotebookServer.publish_site_set!(String(name), ts, String(home), String(title); paths = pmap)
            catch e
                return "⛔ " * sprint(showerror, e)
            end
            return string("✅ site '", name, "' saved (targets: ", isempty(ts) ? "none — local staging" :
                join([let p = get(pmap, t, ""); isempty(p) ? t : "$t/$p"; end for t in ts], ", "), ").")
        elseif op == "delete"
            isempty(strip(name)) && return "op=delete needs name=."
            site = let v = NotebookServer.publish_ledger_view()
                idx = findfirst(s -> s["name"] == name, get(v, "sites", Any[]))
                idx === nothing ? nothing : v["sites"][idx]
            end
            site === nothing && return "No site '$name'."
            tnames = String[String(t) for t in get(site, "targets", String[])]
            if !isempty(tnames) && !(lowercase(purge) in ("true", "false"))
                return "Site '$name' deploys to: $(join(tnames, ", ")).\nDECIDE about the deployed content " *
                       "(ask the user): re-invoke with purge=\"true\" to also tear it down where feasible, " *
                       "or purge=\"false\" to remove only the local definition + build."
            end
            view = NotebookServer.publish_site_delete!(String(name); purge = lowercase(purge) == "true")
            plog = get(view, "purgeLog", String[])
            return string("✅ site '", name, "' removed (definition + local build).",
                          isempty(plog) ? "" : "\n" * join(plog, "\n"))
        else
            return string("bad op '", op, "' — use list|set|delete.")
        end
    end

    """
        site_membership(notebook; site="", member="", home="") -> String

    Read or change which SITES this notebook belongs to — the model `slate.publish` resolves, and the
    one the notebook's Publish panel edits. With `site` empty this READS: every site, whether this
    notebook is a member (✓), whether it's that site's front page (★), and where the site deploys.

    `member="true"|"false"` builds this notebook into the site's local copy, or drops it.
    `home="true"|"false"` sets/clears it as the site's FRONT PAGE — a site has exactly one, so
    setting it here REPLACES the current front page. Both are LOCAL: nothing deploys until you
    `slate.publish` the notebook or `slate.site_publish` the site.
    """
    function site_membership_tool(notebook::String; site::String = "", member::String = "",
                                  home::String = "")::String
        nb, err = _nb(notebook); nb === nothing && return err
        render(info) = begin
            sites = get(info, "sites", Any[])
            isempty(sites) ? "No sites defined yet — create one with slate.sites(op=\"set\", name=\"…\", targets=\"…\")." :
                "Sites for '$(get(info, "title", ""))':\n" *
                join([_site_line(s, get(s, "member", false) === true ? "✓ " : "· ") for s in sites], "\n")
        end
        sname = String(strip(site))
        mem, hm = lowercase(strip(member)), lowercase(strip(home))
        isempty(sname) && return (isempty(mem) && isempty(hm)) ? render(NotebookServer.publish_sites_info(nb)) :
            "member=/home= need site=\"name\" — call with no arguments to see the sites."
        info = try
            NotebookServer.publish_sites_info(nb)
        catch e
            return "⛔ Could not read site membership: " * sprint(showerror, e)
        end
        any(s -> String(get(s, "name", "")) == sname, get(info, "sites", Any[])) ||
            return "⛔ No site '$sname'. Sites:\n" * render(info)
        (isempty(mem) && isempty(hm)) && return render(info)
        (isempty(mem) || mem in ("true", "false")) || return "member= must be true or false."
        (isempty(hm) || hm in ("true", "false")) || return "home= must be true or false."
        acts = String[]
        try
            # Membership first: setting the front page also rebuilds into the site, so joining and
            # starring in one call lands in the right order.
            isempty(mem) || (info = NotebookServer.publish_set_membership!(nb, sname, mem == "true");
                             push!(acts, mem == "true" ? "added to '$sname'" : "removed from '$sname'"))
            isempty(hm) || (info = NotebookServer.publish_set_home!(nb, sname, hm == "true");
                            push!(acts, hm == "true" ? "set as '$sname' front page" : "cleared as front page"))
        catch e
            return _surfaced(nb, "site_membership", Dict{String,Any}("site" => sname),
                             "⛔ " * sprint(showerror, e))
        end
        msg = "✅ " * join(acts, " · ") * " (local — publish to deploy).\n" * render(info)
        return _surfaced(nb, "site_membership",
                         Dict{String,Any}("site" => sname, "member" => member, "home" => home), msg)
    end

    """
        site_publish(site; dry_run="true", stage="true") -> String

    Deploy a whole SITE: (re)Stage its canonical local build, then Sync that build to every
    destination target. This is the site-level verb — it ships EVERY member, where `slate.publish`
    rebuilds one notebook into the site and then syncs.

    `dry_run` DEFAULTS TO "true" and returns the plan only: each member, what would ship, whether its
    staged copy is stale against its source, and the destinations. Deploying is public and REPLACES
    the live site, so read the plan and confirm with the user before re-invoking with
    `dry_run="false"`.

    `stage="true"` (the default) re-exports every member whose notebook is currently OPEN, so live
    edits ship; a member whose notebook is closed keeps its last build either way. `stage="false"`
    deploys the already-staged copy verbatim.

    A real deploy STREAMS PROGRESS (per member staged, per destination started/finished) and is
    CANCELLABLE — but only up to the moment the first byte ships. Cancelling before or just after
    staging leaves the live site untouched; once the destinations are being written concurrently it
    runs to completion, since a half-deployed site is worse than a finished one.
    """
    function site_publish_tool(site::String; dry_run::String = "true", stage::String = "true")::String
        name = String(strip(site))
        isempty(name) && return "site= is required — slate.sites(op=\"list\") shows them."
        h = _hub()
        plan = try
            NotebookServer.sync_site_plan(name, h)
        catch e
            return "⛔ Could not plan the sync: " * sprint(showerror, e)
        end
        perr = String(get(plan, "error", ""))
        isempty(perr) || return "⛔ site '$name': $perr"
        tgts = String[String(t) for t in get(plan, "targets", String[])]
        members = get(plan, "members", Any[])
        # Whether a member's notebook is OPEN matters more than it looks: with stage="true" an open
        # member is RE-EXPORTED from its live state, so a notebook opened but never run would ship a
        # blank page over a good one. Surface it per row rather than leaving it in the plan data.
        rows = ["  " * (get(m, "home", false) === true ? "★ " : "· ") * String(get(m, "title", "?")) *
                "  [" * String(get(m, "action", "?")) * (get(m, "stale", false) === true ? " · STALE" : "") *
                (get(m, "open", false) === true ? " · will re-export (open)" : "") * "]\n" *
                "      " * String(get(m, "reason", "")) for m in members]
        openct = count(m -> get(m, "open", false) === true, members)
        head = "Site '$name' → " * (isempty(tgts) ? "(no configured destinations)" : join(tgts, ", ")) * "\n" *
               (isempty(rows) ? "  (no members)" : join(rows, "\n"))
        lowercase(strip(dry_run)) == "false" ||
            return head * "\n\nDRY RUN — nothing deployed." *
                   (openct == 0 ? "" : "\n⚠ $openct member$(openct == 1 ? " is" : "s are") OPEN and will be " *
                    "RE-EXPORTED from live state when you stage — make sure each has actually been RUN, or a " *
                    "blank render ships over a good page. Use stage=\"false\" to deploy the staged copy as-is.") *
                   "\nConfirm with the user, then re-invoke with dry_run=\"false\" to stage and deploy."
        isempty(tgts) && return head * "\n\n⛔ Nothing to deploy to — add destinations with " *
                                "slate.sites(op=\"set\", name=\"$name\", targets=\"…\")."
        # Cancellation is only honoured at the two points where it's SAFE and meaningful: before
        # staging, and after staging but before the first byte ships. Once `sync_site!` fans out to the
        # destinations concurrently, aborting would leave some live and some not — worse than finishing.
        _cancelled() && return "⛔ Cancelled before staging — nothing was staged or deployed."
        staged = ""
        if lowercase(strip(stage)) != "false"
            _say("Staging '$name' — re-exporting open members…")
            try
                NotebookServer.stage_site!(name; hub = h,
                    on_event = (_i, phase, payload) -> (phase === :status || phase === :log) && _say(string(payload)))
                staged = "Staged — open members re-exported.\n"
            catch e
                return "⛔ Stage failed: " * sprint(showerror, e)
            end
        end
        _cancelled() && return "⛔ Cancelled after staging — the local build is updated, but " *
                               "NOTHING was deployed. The live site is untouched."
        _say("Deploying to $(length(tgts)) destination$(length(tgts) == 1 ? "" : "s"): $(join(tgts, ", "))…")
        # `sync_site!` fans each destination into its own `@async` task, and task-local storage is NOT
        # inherited by a child task — so the gate request id that `progress`/`stash` key off is absent
        # there and every per-target line silently vanishes (the main-task lines still appear, which is
        # what made this look like "progress, then nothing until done"). The callback runs ON the
        # target's task, so re-seed the id there before reporting.
        rid = get(task_local_storage(), :gate_request_id, nothing)
        bind_gate!() = (rid === nothing || task_local_storage(:gate_request_id, rid); nothing)
        done_ct = Threads.Atomic{Int}(0)
        res = try
            NotebookServer.sync_site!(name; hub = h, on_event = (i, phase, payload) -> begin
                bind_gate!()
                tn = (1 <= i <= length(tgts)) ? tgts[i] : "target $i"
                phase === :start && _say("Starting $tn …")
                if phase === :done
                    ok = try; payload.ok === true; catch; false; end
                    st = try; String(payload.status); catch; ""; end
                    _keep(tn, (; ok = ok, status = st))   # per-target outcome, visible via check_eval
                    n = Threads.atomic_add!(done_ct, 1) + 1
                    _say("$(ok ? "✓" : "✗") $tn $(ok ? "complete" : "FAILED")" *
                         (isempty(st) || st == "ok" ? "" : " — $st") * "  ($n/$(length(tgts)))")
                end
            end)
        catch e
            return "⛔ Sync failed: " * sprint(showerror, e)
        end
        _say("Done — $name deployed to $(join(tgts, ", ")).")
        return staged * (get(res, "ok", false) === true ? "Synced site '$name'" :
                         "Site '$name' synced with errors") * ":\n" * join(_result_lines(res), "\n")
    end

    # Auto-start the hub at extension init so the server is always up on its port
    # (browse the index, open notebooks over HTTP) — no longer gated on the first
    # `slate.open` MCP call. Reap any orphaned workers from a prior crashed instance
    # first, and register an atexit backstop so a normal process exit also reaps.
    # Guarded: a failure here must not break tool registration.
    #
    # ONLY when Kaimon is really hosting us. Building the tool list is otherwise a pure
    # description of the surface — anyone may ask for it, and a caller passing a stand-in
    # `GateTool` (the drift test does exactly that) must not thereby bind a port, adopt the
    # persisted notebook registry, or reap workers belonging to the hub that IS running.
    if _hosted_by_kaimon(GateTool)
        try
            _load_slate_config!()            # apply the persisted worker-thread spec before any worker spawns
            _reap_orphan_workers!()
            # No ssh processes to reap beside them: the transport is libssh2 in this process, which
            # multiplexes natively, so a hard-killed hub leaves no `ssh -N` forwards behind.
            atexit(on_shutdown)
            _hub()
            NotebookServer._register_permission_ask!()
            @info "KaimonSlate hub auto-started" url = _base()
        catch e
            @warn "KaimonSlate hub auto-start failed" exception = (e, catch_backtrace())
        end
    end

    # Declared silence budgets. Kaimon's session-tool deadline is refreshed by every progress
    # frame, so a tool that reports progress through `_say` (site_publish) needs nothing here,
    # and neither does one that returns straight away and leaves the work to an @async task
    # (run_on). These are the ones that BLOCK and stay SILENT while they do, where the client
    # would otherwise give up on a perfectly healthy call.
    #
    # run/add_cell/edit_cell PROMOTE to a background job once they outrun the grace window, so
    # they never block for a cell's full duration — their budget only has to outlast that window.
    # Derived from the grace rather than hardcoded, so raising KAIMONSLATE_SCRATCH_GRACE can't
    # silently push the blocking path past a budget that stayed put.
    CELL_RUN_MS = round(Int, (NotebookServer._scratch_grace() + 120) * 1000)
    DEPLOY_MS   = 1_800_000   # package precompile / a build + deploy round-trip
    # `spec_ask` blocks on a PERSON answering, so its budget is theirs, not a machine's. A little
    # over the server-side wait (`_ASK_TIMEOUT`), so the answer that times out is the one with the
    # explanation rather than a bare tool timeout.
    ASK_MS      =   960_000
    RENDER_MS   =   900_000   # Typst render + figure warm, doc harvest — one silent round-trip

    tools = [
        GateTool("api", api),
        GateTool("open", nb_open),
        GateTool("list", nb_list),
        GateTool("close", nb_close),
        GateTool("run_on", run_on),
        GateTool("region_on", region_on),
        GateTool("sync_memo", sync_memo),
        GateTool("check_remote", check_remote),
        GateTool("worker", worker),
        GateTool("region", region),
        GateTool("regions", regions),
        GateTool("region_prepare", region_prepare),
        GateTool("machine", machine),
        GateTool("peer_introduce", peer_introduce),
        GateTool("peer_teardown", peer_teardown),
        GateTool("peer_plan", peer_plan_tool),
        GateTool("transfers", transfers),
        GateTool("prune_envs", prune_envs),
        GateTool("memo_trace", memo_trace),
        # Cell debugger. `dbg_start` and `spec_ask` can both block on a PERSON — one asking to take
        # a session, the other asking a question — so they get a person's budget, not a machine's.
        # `dbg_step` only runs user code, so the cell-run one fits it.
        GateTool("dbg_start", dbg_start; timeout_ms = ASK_MS),
        GateTool("dbg_step", dbg_step; timeout_ms = CELL_RUN_MS),
        GateTool("dbg_frame", dbg_frame),
        GateTool("dbg_eval", dbg_eval; timeout_ms = CELL_RUN_MS),
        GateTool("dbg_break", dbg_break),
        GateTool("dbg_watch", dbg_watch),
        # Cell profiler: a run waits for the cell, so it gets the cell-run budget, as does an eval.
        GateTool("prof_run", prof_run; timeout_ms = CELL_RUN_MS),
        GateTool("prof_check", prof_check; timeout_ms = CELL_RUN_MS),
        GateTool("prof_summary", prof_summary),
        GateTool("prof_tree", prof_tree),
        GateTool("prof_source", prof_source),
        GateTool("prof_eval", prof_eval; timeout_ms = CELL_RUN_MS),
        GateTool("request_file_access", request_file_access; timeout_ms = ASK_MS),
        GateTool("spec_findings", spec_findings),
        GateTool("spec_propose", spec_propose; timeout_ms = ASK_MS),
        GateTool("check_ok", check_ok),
        GateTool("check_verdict", check_verdict),
        GateTool("check_flag", check_flag),
        GateTool("spec_ask", spec_ask; timeout_ms = ASK_MS),
        GateTool("spec_done", spec_done),
        # The orchestrator's half of the pair: summon a specialist with a brief only you can
        # write, and answer what it comes back to ask. NOT in `DEBUG_TOOLS` — a specialist
        # summoning specialists is a recursion, and answering its own questions is a loop.
        GateTool("spec_summon", spec_summon; timeout_ms = CELL_RUN_MS),
        GateTool("spec_roles", spec_roles),
        GateTool("spec_answer", spec_answer),
        GateTool("spec_tell", spec_tell),
        # A long poll: it BLOCKS on the specialist, so its budget is the specialist's, not a
        # control message's — that is the whole point of it.
        GateTool("spec_wait", spec_wait; timeout_ms = ASK_MS),
        GateTool("read", read_cells),
        GateTool("add_cell", add_cell; timeout_ms = CELL_RUN_MS),
        GateTool("edit_cell", edit_cell; timeout_ms = CELL_RUN_MS),
        GateTool("rename_cell", rename_cell),
        GateTool("run", run_cell; timeout_ms = CELL_RUN_MS),
        GateTool("delete_cell", delete_cell),
        GateTool("surface", surface_controls),
        GateTool("acquire_floor", acquire_floor),
        GateTool("release_floor", release_floor),
        GateTool("view", view_cell),
        GateTool("slide_view", slide_view),
        GateTool("render_deck", render_deck),
        GateTool("inspect", inspect_cell),
        GateTool("set_bind", set_bind_tool),
        GateTool("settings", settings_tool),
        GateTool("diag", notebook_diag),
        GateTool("eval", scratch_eval),
        GateTool("check_eval", check_scratch_eval),
        GateTool("eval_js", eval_js),
        GateTool("export_pdf", export_pdf_tool; timeout_ms = RENDER_MS),
        GateTool("export", export_tool; timeout_ms = RENDER_MS),
        GateTool("export_app", export_app_tool; timeout_ms = DEPLOY_MS),
        GateTool("export_docs", export_docs_tool; timeout_ms = DEPLOY_MS),
        GateTool("index_docs", index_docs; timeout_ms = RENDER_MS),
        GateTool("search_docs", search_docs_tool),
        GateTool("pkg", pkg; timeout_ms = DEPLOY_MS),
        GateTool("publish", publish_tool; timeout_ms = DEPLOY_MS),
        GateTool("archive", archive_tool; timeout_ms = DEPLOY_MS),
        GateTool("publish_history", publish_history_tool),
        GateTool("publish_targets", publish_targets_tool),
        GateTool("sites", sites_tool),
        GateTool("site_membership", site_membership_tool),
        GateTool("site_publish", site_publish_tool),
    ]
    _warn_undocumented_tools(GateTool, tools)
    # Roles defined outside this file. Done HERE because the verbs a role may call have to be
    # checked against the tools that actually exist, and this is the first moment both are known.
    _load_specialists!(Set(String(t.name) for t in tools))
    return tools
end

"""
Register the specialist roles defined in `<config>/specialists.toml`.

A role is a brief and a list of verbs, which is data — so a new kind of specialist should not need
a new release. The file is read at startup and nowhere else: a role is the standing instruction an
agent is spawned with, and one that changed under a running specialist would leave it working to a
brief nobody could read afterwards.

    [profiler]
    brief  = "You are a profiling specialist. …"        # or a TOML multi-line string
    verbs  = ["read", "view", "eval", "spec_ask", "spec_done"]
    opening = "Profile {subject}. {task}"      # optional; default is the task alone

Two things this deliberately will NOT let a file do.

It cannot replace a role defined in code. `verbs` is an allowlist, so redefining `debugger` with a
longer one is a way to widen the narrowest agent in the system by editing a text file.

It cannot choose a `permission` preset. A preset carrying allowances of its own is UNIONED with
`verbs` on the Claude Code path, so naming a permissive one widens the allowlist and undoes the
narrowness the role exists for. Config roles get `specialist`, which grants nothing by itself.

A verb that names no real tool is dropped and said so. It would otherwise read as a granted
capability that silently does nothing, which is the same symptom as a role that does not work.
"""
const _CONFIG_ROLES = Set{String}()

function _load_specialists!(known::Set{String})
    path = joinpath(SlateHome.config_home(), "specialists.toml")
    isfile(path) || return 0
    doc = try
        TOML.parsefile(path)
    catch e
        @warn "slate: could not read $path — no roles from it" exception = e
        return 0
    end
    builtin = Set(NotebookServer.specialist_names())
    n = 0
    for (name, v) in doc
        nm = String(name)
        v isa AbstractDict || (@warn "slate: specialist `$nm` is not a table — skipped"; continue)
        if nm in builtin
            @warn "slate: specialist `$nm` is defined in code and cannot be replaced from $path"
            continue
        end
        occursin(r"^[a-z][a-z0-9_]*$", nm) ||
            (@warn "slate: specialist `$nm` — a role name is lowercase letters, digits and _"; continue)
        brief = String(get(v, "brief", ""))
        isempty(strip(brief)) && (@warn "slate: specialist `$nm` has no brief — skipped"; continue)
        raw = get(v, "verbs", nothing)
        raw isa AbstractVector ||
            (@warn "slate: specialist `$nm` has no verbs — skipped"; continue)
        verbs = String[]
        for x in raw
            b = String(x)
            if b in known
                push!(verbs, b)
            else
                @warn "slate: specialist `$nm` names `$b`, which is not a tool here — dropped"
            end
        end
        isempty(verbs) && (@warn "slate: specialist `$nm` has no usable verbs — skipped"; continue)
        tmpl = String(get(v, "opening", ""))
        # The opening turn is the only place a role needs to say anything about the thing it was
        # pointed at, and a template covers that without a config file carrying code.
        briefing = (nb, subject, task) -> isempty(strip(tmpl)) ? String(task) :
            replace(tmpl, "{subject}" => String(subject), "{task}" => String(task))
        NotebookServer.register_specialist!(
            NotebookServer.Specialist(nm; brief = brief, verbs = verbs, briefing = briefing))
        push!(_CONFIG_ROLES, nm)
        n += 1
    end
    n > 0 && @info "slate: registered $n specialist role(s) from $path"
    return n
end

"""
Say so, now, if any tool would reach a client with no description.

A bare tool is silent in every other way: it registers, dispatches and works, and the only symptom
is a model that never calls it because it cannot tell what it does. `test_tool_docs.jl` is the
durable guard; this is for whoever is running right now, since that is who can still fix it.

Descriptions are recovered by scanning the source file UP from each closure's definition line, so
the usual cause is something placed between a docstring and its `function` line — a comment is
enough. It also reads empty when the file has been EDITED under a running host: the line numbers
come from the compiled method and the text from disk, so they stop agreeing. That case is not a
defect and clears on restart, which is why this warns rather than throws.
"""
function _warn_undocumented_tools(GateTool::Type, tools)
    bare = String[]
    try
        KG = parentmodule(GateTool)
        isdefined(KG, :_source_docstring) || return nothing
        for t in tools
            d = try; strip(String(KG._source_docstring(t.handler))); catch; ""; end
            isempty(d) && push!(bare, t.name)
        end
    catch
        return nothing          # never let a diagnostic stop the extension from loading
    end
    isempty(bare) && return nothing
    @warn """slate: $(length(bare)) tool(s) will reach agents with NO description — they will \
             mostly go uncalled. Check for a comment between the docstring and the `function` \
             line; if the source was edited while this host was running, restart it.""" tools = bare
    return nothing
end

"""
    on_event(channel, data, session_name)

Gate event-bus callback (the extension manifest subscribes to the `agent:` topic
prefix). Kaimon's agent service publishes each agent session's `{kind,turn,data}`
events on `agent:<id>`; we relay them onto the bound notebook's SSE so the chat
pane updates live. Other channels are ignored.
"""
function on_event(channel, data, session_name)
    try
        startswith(String(channel), "agent:") &&
            NotebookServer.relay_agent_event(String(channel), data)
    catch e
        @warn "KaimonSlate on_event failed" channel exception = (e, catch_backtrace())
    end
    return nothing
end

include("embedded_kaimon.jl")   # `slate --ai`: an isolated headless Kaimon host (compute gate + MCP)
include("docbundle_render.jl") # render doc bundles through a hub (a running one, or an embedded host started for it)
include("app.jl")   # the `slate` Pkg-app entrypoint + Tachikoma status TUI

"""
    on_shutdown()

Stop every running notebook server before the extension subprocess exits.
"""
function on_shutdown()
    lock(_LOCK) do
        _drop_hub!()
    end
    @info "KaimonSlate shut down"
end

end # module
