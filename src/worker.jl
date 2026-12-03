# The body of the `SlateWorker` package (src/SlateWorker), the per-notebook gate worker. It runs in a
# worker Julia process pinned to the notebook's project and serves capture tools over a KaimonGate TCP
# gate; the KaimonSlate extension drives it over the gate via `:tool_call`.
#
# This is NOT part of `using KaimonSlate`: the extension server never loads it, and KaimonSlate gains
# no KaimonGate dependency. It shares `capture.jl` and the other engine files with the hub, so there is
# exactly one capture implementation.

import KaimonGate
import Pkg                                   # project dep listing for eager docs auto-index
import Serialization                         # slate_emit value → bytes (unconditional; memo re-imports under its guard)
import Base64                                # …then base64 so an arbitrary Julia value rides the string stream
import Logging, Dates                        # timestamped worker log (legible after a slow bring-up / eval)
import Sockets                               # TCP reachability probe for peer-route resolution
import SHA                                   # code a peer runs is allowed by its SHA-256

# Cold-boot phase timing: start()'s socket bring-up self-reports into the worker log with the same
# `[slate-boot]` prefix the boot script uses, timed from `__init__`.
const _BOOT_T0 = Ref(time())
_blog(m) = try; println("[slate-boot] payload +" * string(round(time() - _BOOT_T0[]; digits = 1)) * "s " * m); flush(stdout); catch; end

# The enclosing/parent project dir stacked behind this notebook env on LOAD_PATH (set by
# the boot script; "" when the notebook is detached). Used to attribute package provenance
# — which deps are notebook-specific adds vs. inherited from the parent project.
const PARENT_PROJECT = Ref("")

# The directory the notebook `.jl` lives in, when the worker runs on the same machine as the file
# (set by the boot script; "" for a remote worker, where that path means nothing). It is the
# fallback base for a relative `@asset`/`include` read the project dir doesn't have — the detached
# case, where the asset base is the per-notebook env dir but the author's files sit by the notebook.
const NOTEBOOK_DIR = Ref("")

# The owner tag of the hub that started this worker (set by the boot script). A sweep this worker
# queues on a region records it, so only that hub's driver serves the work — see region_sweeps.jl.
const HUB_OWNER = Ref("")
worker_owner_tag() = isempty(HUB_OWNER[]) ? error("slate: this worker was booted without its hub's owner tag") :
                     HUB_OWNER[]

# SHA of the worker payload this process BOOTED with (set from the boot script; "" for a local worker
# that inherits the hub's version). The hub compares it against the current payload on reattach and
# reprovisions a worker running stale code — see remote.jl `_payload_sha` / `attached!`.
const PAYLOAD_SHA = Ref("")
# The scheduler job this process booted in (`SLURM_JOB_ID`, or `PBS_JOBID`), read by `__init__`; "" outside
# one. Read at boot, so a cell that changes the environment does not change it.
const BOOT_JOB = Ref("")
# Where the host records which environment it built for this worker (set from a remote boot script; ""
# otherwise), and that record as this process booted. A worker whose environment was built again since
# it booted holds the packages it loaded then, so the hub replaces it on reattach (`__slate_env_info`).
const ENV_STAMP_FILE = Ref("")
const BOOT_ENV_STAMP = Ref("")
_env_stamp_now() = isempty(ENV_STAMP_FILE[]) ? "" :
    (try; replace(strip(read(ENV_STAMP_FILE[], String)), r"\+pc$" => ""); catch; ""; end)

# Minimal ECharts marker so notebooks can `echart(opt)`. Only the struct + helper
# live here (no JSON); the server JSON-encodes the option Dict. `capture.jl`
# detects `value isa EChart` and ships back the raw Dict.
struct EChart
    option::Any
end
echart(option::AbstractDict) = EChart(_mark_option_replays!(Dict{String,Any}(string(k) => v for (k, v) in option)))

include(joinpath(@__DIR__, "echarts_dsl.jl")) # echart(:line,…)/series DSL (shared with the engine)
include(joinpath(@__DIR__, "slate_look.jl")) # slate_theme()/use_slate_theme! — shared ECharts/Makie palette
include(joinpath(@__DIR__, "slide_figure.jl")) # slide_figure/callout!/slate_color — Makie figures that build on slides
include(joinpath(@__DIR__, "animation.jl")) # animate(frames;…) → Animation (used by capture.jl; shared)
include(joinpath(@__DIR__, "reactive.jl"))  # reactive/@onclick/pause async primitives (shared with the engine)
include(joinpath(@__DIR__, "tables.jl"))    # SlateTable / slate_table — uses no deps; soft-detects Tables.jl
include(joinpath(@__DIR__, "tools.jl"))     # slate_tool / @tool / slate_tools — gate tool calls as cell values
include(joinpath(@__DIR__, "agent_tools.jl")) # @agent_tool — a notebook's functions offered to agents (shared with the engine)
include(joinpath(@__DIR__, "slate_matrix.jl")) # slate_matrix — auto-render for AbstractMatrix (used by capture.jl)
include(joinpath(@__DIR__, "trace.jl"))     # @trace / SlateTrace inline value tracing (engine + worker)
include(joinpath(@__DIR__, "paged.jl"))     # PagedProvider / SlatePagedTable / slate_query (provider registry)
include(joinpath(@__DIR__, "widgets.jl"))   # shared @bind widgets + namespace contract (engine + worker)
include(joinpath(@__DIR__, "worker_debug.jl")) # step a cell line by line (shared with the engine)
include(joinpath(@__DIR__, "profile.jl"))      # profile a cell where it runs (shared with the engine)

# Gate-tool wrappers for the profiler, in this worker's namespace.
__slate_profile_prepare(; cell::String = "", source::String = "", reads::Vector{String} = String[]) =
    profile_prepare!(_NS[]; cell = cell, source = source, reads = reads)
__slate_profile_arm(; cell::String = "", mode::String = "cpu", delay_ms::Float64 = 1.0, buffer::Int = _PROF_BUFFER,
                     trace::Bool = true, alloc_rate::Float64 = 0.001) =
    profile_arm!(cell, mode; delay_ms, buffer, trace, alloc_rate)
__slate_profile_disarm(; cell::String = "") = profile_disarm!(cell)
__slate_profile_result(; cell::String = "") = something(profile_result(cell), Dict{String,Any}())
__slate_profile_source(; file::String = "") = profile_source(file)

# Gate-tool wrappers: the stepper is namespace-agnostic, the worker supplies its own.
__slate_debug_start(; cell::String = "", source::String = "",
                      mark_files::Vector{String} = String[], mark_lines::Vector{Int} = Int[],
                      mark_conds::Vector{String} = String[], mark_enabled::Vector{Bool} = Bool[],
                      watch_files::Vector{String} = String[], watch_lines::Vector{Int} = Int[],
                      watch_exprs::Vector{String} = String[]) =
    debug_start!(_NS[]; cell = cell, source = source, mark_files = mark_files,
                 mark_lines = mark_lines, mark_conds = mark_conds, mark_enabled = mark_enabled,
                 watch_files = watch_files, watch_lines = watch_lines, watch_exprs = watch_exprs)
__slate_debug_step(; mode::String = "next") = debug_step!(; mode = mode)
__slate_debug_into_targets() = debug_into_targets()
__slate_debug_into(; pc::Int = 0, admit::String = "") = debug_into!(; pc = pc, admit = admit)
__slate_debug_interpret(; admit::String = "", drop::String = "") =
    debug_interpret!(; admit = admit, drop = drop)
__slate_debug_frame() = debug_frame()
__slate_debug_eval(; expr::String = "") = debug_eval_expr(; expr = expr)
__slate_debug_marks(; mark_files::Vector{String} = String[], mark_lines::Vector{Int} = Int[],
                      mark_conds::Vector{String} = String[], mark_enabled::Vector{Bool} = Bool[]) =
    debug_marks!(; mark_files = mark_files, mark_lines = mark_lines, mark_conds = mark_conds,
                   mark_enabled = mark_enabled)
__slate_debug_watch(; watch_files::Vector{String} = String[], watch_lines::Vector{Int} = Int[],
                      watch_exprs::Vector{String} = String[]) =
    debug_watch!(; watch_files = watch_files, watch_lines = watch_lines, watch_exprs = watch_exprs)
__slate_debug_traces() = debug_traces()
__slate_debug_frame_locals() = debug_frame_locals!()
__slate_debug_stop() = debug_stop!()
include(joinpath(@__DIR__, "envprep.jl"))   # shared notebook-env prep policy (seed/dev-path/staleness; engine + worker + remote)
include(joinpath(@__DIR__, "gateauth.jl"))  # how the gate's auth switches are read (pure; unit-tested on its own)
include(joinpath(@__DIR__, "docharvest.jl")) # shared docstring harvest (runs where the deps are loaded)
include(joinpath(@__DIR__, "demux.jl"))     # task-demux output capture (parallel evaluator I/O isolation)
include(joinpath(@__DIR__, "parsched.jl"))  # brings in graphics_detect.jl (the theme-call scan the restore replay uses)
include(joinpath(@__DIR__, "macroexpand.jl")) # _expand_cell_source — macro-aware deps (engine + worker)
include(joinpath(@__DIR__, "termcook.jl"))  # cook_terminal — replay \r/cursor redraws (used by capture.jl)
include(joinpath(@__DIR__, "record_display.jl")) # record_html — a NamedTuple value as a grid of fields (used by capture.jl)
include(joinpath(@__DIR__, "gpustats.jl"))  # gpu_sample — the GPUs' load from NVML, for the telemetry sample
include(joinpath(@__DIR__, "sysstats.jl"))  # sys_sample! — host, process and job figures from /proc and the cgroup
include(joinpath(@__DIR__, "celldefs.jl"))  # what a cell defines, and taking it back (engine + worker)
include(joinpath(@__DIR__, "capture.jl"))   # run_capture — uses EChart + SlateTable above
include(joinpath(@__DIR__, "pkg_ops.jl"))   # _pkg_apply — package add/update/rm (shared with the engine)
include(joinpath(@__DIR__, "completion.jl")) # slate_completions — REPLCompletions in the NB namespace
include(joinpath(@__DIR__, "prepare.jl"))   # PrepareTracker — classify precompile output into structured status (shared w/ engine)
include(joinpath(@__DIR__, "framepool.jl")) # FramePool — reused buffers for binary frames sent on the emit channel

# Buffers binary frames are encoded into before they go on the emit channel.
const _FRAME_POOL = FramePool(4)

include(joinpath(@__DIR__, "emitchannel.jl")) # EmitServer — `slate_emit` on a socket pair of its own

# The worker's emit channel (docs/_emit-channel.md): `slate_emit` traffic goes on it while the hub is
# attached, and on the gate stream otherwise. Bound on loopback, on ports the system picks, admitting only
# a client that presents the secret, which the hub learns over the gate (`__slate_ports`).
const _EMIT = Ref{Union{Nothing,EmitServer}}(nothing)
const _EMIT_SECRET = Ref("")

# 16 bytes from the system's random source, as hex. Read directly: SlateWorker does not depend on Random.
_emit_secret() = bytes2hex(Sys.iswindows() ? rand(UInt8, 16) : open(io -> read(io, 16), "/dev/urandom"))

function _start_emit_channel!()
    try
        _EMIT_SECRET[] = _emit_secret()
        _EMIT[] = emit_server!(KaimonGate.ZMQ, "tcp://127.0.0.1:*", "tcp://127.0.0.1:*"; secret = _EMIT_SECRET[])
    catch e
        @warn "slate worker: emit channel did not start; emits use the gate stream" exception = e
        _EMIT[] = nothing
    end
    return nothing
end

# `slate_emit` from a notebook: the emit channel while the hub is attached to it, the gate stream
# otherwise. A message the channel cannot take in time (it detached) goes on the gate stream. Order
# holds on each path, not across the switch: see docs/_emit-channel.md.
function _slate_emit(channel::String, value)
    s = _EMIT[]
    if s !== nothing && emit_attached(s)
        r = value isa SlateExtensionsBase.SlateBinary ? _emit_binary_channel(s, channel, value) :
                                                       _emit_json_channel(s, channel, value)
        r === :detached || return nothing
    end
    if value isa SlateExtensionsBase.SlateBinary
        KaimonGate._publish_stream_raw("slate_emit_bin", SlateExtensionsBase.encode_binary_frame(channel, value))
        return nothing
    end
    KaimonGate._publish_stream("slate_emit",
        channel * "\x1f" * Base64.base64encode(Serialization.serialize, value))
    return nothing
end

# Encoded into a pooled buffer when the notebook's SlateExtensionsBase can; `emit_send!` returns once
# libzmq has its own copy, so the buffer goes straight back.
function _emit_binary_channel(s::EmitServer, channel::String, value::SlateExtensionsBase.SlateBinary)
    if isdefined(SlateExtensionsBase, :encode_binary_frame!)
        buf = SlateExtensionsBase.encode_binary_frame!(take_buffer!(_FRAME_POOL), channel, value)
        try
            return emit_send!(s, EMIT_KIND_BINARY, buf)
        finally
            give_buffer!(_FRAME_POOL, buf)
        end
    end
    return emit_send!(s, EMIT_KIND_BINARY, SlateExtensionsBase.encode_binary_frame(channel, value))
end

function _emit_json_channel(s::EmitServer, channel::String, value)
    io = IOBuffer()
    write(io, channel, UInt8(0x1f))
    Serialization.serialize(io, value)
    return emit_send!(s, EMIT_KIND_JSON, take!(io))
end

# Per-notebook execution namespace (warm; reset by replacing the module). Built by the
# SAME shared contract `_populate_notebook_ns!` as the in-process kernel, so the two
# namespaces are identical; only `slate_refresh` differs — here it PUBs on the gate
# stream (a cell's async task calls `slate_refresh(:data)`; the KaimonSlate server,
# subscribed, recomputes those vars' readers and pushes a live update).
function _new_ns(m::Module = Module(:NB))
    _populate_notebook_ns!(m;
        echart = echart, EChart = EChart, slate_table = slate_table, SlateTable = SlateTable,
        slate_query = slate_query,
        slate_refresh = (vars...) -> KaimonGate._publish_stream("slate_refresh", join(string.(vars), ",")),
        # wire: "cid\x1fid\x1ffrac\x1fdone\x1fmsg" — the cell the bar belongs to, then the bar itself
        slate_progress = (frac; msg = "", id = "", done = false) ->
            KaimonGate._publish_stream("slate_progress", string(_current_cell_id(), "\x1f", id, "\x1f", Float64(frac),
                                                                "\x1f", done === true ? 1 : 0, "\x1f", msg)),
        # Live cell output (capture.jl's streaming watchdog). Wire: "cid\x1fstdout\x1fstderr" — the
        # unit separator, as elsewhere, because the payload is arbitrary text and `|` is not.
        slate_cellout = (cid, out, err) ->
            KaimonGate._publish_stream("slate_cellout", string(cid, "\x1f", out, "\x1f", err)),
        # slate_emit(channel, value): push ANY Julia value to a browser handler (slateOnStream) — no
        # hand-built JSON. The gate stream frames are strings, so the value is Serialization-serialized
        # then base64'd and wired as `channel\x1fb64` (unit separator — absent from identifiers and from
        # base64's alphabet); the hub deserializes it back to a Julia value and JSON-encodes it for the
        # `cellstream:` frame. (In-process notebooks skip this and pass the value straight through.) Bulk
        # data belongs on the blob channel, not here — base64+serialize suits small streaming payloads.
        # A SlateBinary rides a raw binary frame on the `slate_emit_bin` channel (encode_binary_frame packs
        # channel+meta+dtype+shape+raw bytes) — published via `_publish_stream_raw` (multipart, NO
        # Serialization envelope: the frame moves by reference, copied only once at the wire) → forwarded as
        # a binary WS frame → a TypedArray in the browser. Any other value takes the string path
        # (Serialization+base64; the hub deserializes + JSON-encodes it). While the hub is attached to the
        # worker's emit channel, both kinds go there instead (`_slate_emit`).
        slate_emit = (channel, value) -> _slate_emit(string(channel), value),
        # `set_bind(:name, value)` — the bind registry lives in the HUB, so this publishes and the
        # poller applies it (`_do_setbind`). Same `name\x1fb64` wire shape as `slate_emit`.
        set_bind = (name, value) -> KaimonGate._publish_stream("slate_setbind",
                string(name) * "\x1f" * Base64.base64encode(Serialization.serialize, value)),
        # `@asset`/`readfile` resolve relative paths against the notebook's project dir (what
        # `pkgdir(...)` gives, and where a package notebook's assets live). Read at call time so a
        # provenance change is picked up; falls back to the active project when PARENT_PROJECT is unset.
        assetbase = () -> (p = PARENT_PROJECT[]; !isempty(p) ? p :
                           (ap = Base.active_project(); ap === nothing ? "" : dirname(ap))),
        notebookdir = () -> NOTEBOOK_DIR[],
        kb_ask = _hub_ask)
    return m
end

# A cell's request of what only the hub holds (its knowledge base's data, kb_data.jl): sent and
# answered as a cluster operation is, under its own names.
function _hub_ask(op::Symbol, args::NamedTuple)
    id = "k" * string(rand(UInt64); base = 16)
    KaimonGate._publish_stream("slate_emit", Sweep.OP_CHANNEL * "\x1f" *
        Base64.base64encode(Serialization.serialize, (id = id, op = String(op), args = args)))
    r = Sweep.await_op(id; timeout = 120.0)
    r === nothing && error("The hub did not answer")
    (r isa NamedTuple && haskey(r, :error)) && error(String(r.error))
    return r
end

# Declared here, POPULATED after the last include that contributes a name to the namespace (the
# batch fabric, below). `_populate_notebook_ns!` reads this module for what to inject, so building
# the first namespace eagerly here would silently omit anything loaded later — the failure looks
# like a helper that simply does not exist, with nothing to point at.
const _NS = Ref{Module}()

# The namespace is `Module(:NB)`, whose full name is `Main.NB`, and that is the path a stored value
# records for a type a cell defined: the raw codec writes the element type as `Main.NB.Sample`, and jls
# resolves the type's module by the same path. Binding the live namespace there is what lets such a
# value decode. Done at run time only (`__init__`, a reset, an adopt): an image build can't write into
# `Main`.
_bind_ns!(m::Module) = (Base.invokelatest(Core.eval, Main, :(global $(nameof(m)) = $m)); m)
_set_ns!(m::Module) = (_NS[] = m; _bind_ns!(m))

# ── Capture tools (invoked by the server via synchronous :tool_call) ───────────
# Each returns a serialization-friendly value that rides back binary in the gate
# response's `value` field.

# ── Durable cell-result memoization ───────────────────────────────────────────────────────────
# An expensive cell (measured runtime ≥ threshold) is cached to disk so a worker / extension restart
# RESTORES its result + the globals it defined instead of recomputing. The server passes a `memo_key`
# digesting the cell's source + its upstream cells' sources + relevant @bind values; here we fold in
# the Revise-tracked `src/` state and the resolved Manifest — making the key TOTAL, so a src edit or a
# package change invalidates the entry (no silent stale restore). See ANIMATION_PIPELINE_DESIGN.md.
# `Serialization` is the (only) codec today; `memostore.jl` (stdlib SHA/TOML, pure — see its
# header) is the content-addressed blob + manifest layer under it. Both inside the guard: if
# either is unavailable the worker degrades to memo-off, exactly as before — never fails to boot.
const _MEMO_ERR = Ref{Any}(nothing)   # why the memo layer failed to load (surfaced at boot + in traces)
const _MEMO_OK = try
    @eval import Serialization
    include(joinpath(@__DIR__, "memostore.jl"))
    include(joinpath(@__DIR__, "memocodecs.jl"))   # value↔bytes: jls fallback + raw/arrow fast paths
    include(joinpath(@__DIR__, "blobchannel.jl"))  # the blob data channel (server + direct-pull client)
    true
catch e
    _MEMO_ERR[] = e
    false
end

# Prefer a vendored, version-pinned OpenSSL (SHA-NI) for CAS content hashing when it's in the worker
# env; otherwise MemoStore falls back to the system libcrypto, then SHA.jl. Best-effort and isolated
# from the memo load above — a missing OpenSSL_jll must never disable memoization. `@eval` runs the
# import + path read in one latest-world step (no world-age on the fresh binding). Called from
# `__init__`: the path is the running host's, never one baked into a precompiled image.
_load_libcrypto!() = _MEMO_OK && try
    p = @eval begin
        import OpenSSL_jll
        if isdefined(OpenSSL_jll, :libcrypto_path)      # JLLWrappers const path
            String(OpenSSL_jll.libcrypto_path)
        else                                            # older String product / newer LazyLibrary
            lc = OpenSSL_jll.libcrypto
            lc isa AbstractString ? String(lc) : String(lc.path)
        end
    end
    MemoStore.set_libcrypto!(p)
catch
end

# The batch fabric: `@sweep` and friends, injected into every notebook namespace by
# `_populate_notebook_ns!`. It goes AFTER the memo block deliberately — its own guards would
# otherwise pull in a second copy of `memostore.jl`, and the content-addressed store a sweep writes
# its shards into is the same one memoization uses. Behind `_MEMO_OK` for the same reason: without a
# store there is nowhere for a shard result to live, and a namespace missing `@sweep` reports itself
# far more clearly than one whose sweeps silently lose their results.
const _SWEEP_ERR = Ref{Any}(nothing)
const _SWEEP_OK = _MEMO_OK && try
    include(joinpath(@__DIR__, "sweep.jl"))
    true
catch e
    _SWEEP_ERR[] = e
    false
end

# Process-time state, set when the package is loaded rather than when its image is built. The first
# namespace is built here because every contributor to it is loaded by now.
# The built-in widget kinds are registered here too: widgets.jl registers them when included, but a
# precompiled image would drop that write into a dict owned by SlateExtensionsBase (see
# KaimonSlate.__init__ for the same fix). Idempotent.
function __init__()
    _register_builtin_kinds!()
    _BOOT_T0[] = time()
    BOOT_JOB[] = get(ENV, "SLURM_JOB_ID", get(ENV, "PBS_JOBID", ""))
    _LAST_HUB_REQ[] = time()
    _LAST_EVAL_AT[] = time_ns()
    _load_libcrypto!()
    _set_ns!(_new_ns())               # bound at `Main.NB`, so a value of a type a cell defined decodes
    _PROF_OTHER_TASKS[] = _running_task_ids
end
const _MEMO_DIR = Ref{String}("")
# On-disk ceiling for the durable memo store (LRU-evicted). Configurable — big-data notebooks
# legitimately cache multi-GB artifacts: `KAIMONSLATE_MEMO_CAP_GB` (forwarded into the worker's env
# by `_spawn_worker!` from the panel/slate.json setting, or set directly). Unset → an ADAPTIVE
# default: a quarter of the volume's free space, clamped to [2, 20] GB — a flat number is either
# too small for a workstation or eats a laptop's last gigabytes. Note a SINGLE entry larger than
# the cap can never stay cached — prefer caching artifact PATHS (DuckDB/parquet files) over giant
# in-memory values.
function _default_memo_cap()::Int
    free = try; Base.diskstat(dirname(_memo_dir())).available; catch; 0; end
    gb = 1024^3
    free <= 0 ? 10gb : clamp(round(Int, free ÷ 4), 2gb, 20gb)
end
const _MEMO_CAP = Ref{Int}(0)   # resolved lazily — _memo_dir must exist for diskstat
_memo_cap() = (_MEMO_CAP[] > 0 ? _MEMO_CAP[] : (_MEMO_CAP[] =
    (v = tryparse(Float64, get(ENV, "KAIMONSLATE_MEMO_CAP_GB", "")); v !== nothing && v > 0 ?
        round(Int, v * 1024^3) : _default_memo_cap())))
function _memo_dir()
    if _MEMO_DIR[] == ""
        # Resolve the cache HOME with the SAME precedence as SlateHome.cache_home() — a dedicated
        # `KAIMONSLATE_CACHE_HOME` (or the `KAIMONSLATE_HOME` shortcut) lets a worker pin its OWN
        # content store (e.g. a region isolating its CAS from co-located workers, which otherwise
        # share `~/.cache/kaimonslate/memo`) WITHOUT hijacking XDG_CACHE_HOME — that would relocate
        # every other tool's cache too. Falls back to XDG_CACHE_HOME, then ~/.cache. (SlateHome isn't
        # loaded in the worker, so its tiny resolver is inlined here.)
        cache = get(ENV, "KAIMONSLATE_CACHE_HOME", "")
        home  = get(ENV, "KAIMONSLATE_HOME", "")
        base = !isempty(cache) ? abspath(expanduser(cache)) :
               !isempty(home)  ? joinpath(abspath(expanduser(home)), "cache") :
               joinpath(get(ENV, "XDG_CACHE_HOME", joinpath(get(ENV, "HOME", tempdir()), ".cache")), "kaimonslate")
        d = joinpath(base, "memo")
        try; mkpath(d); catch; d = joinpath(tempdir(), "kaimonslate-" * get(ENV, "USER", "user") * "-memo"); mkpath(d); end
        _MEMO_DIR[] = d
    end
    return _MEMO_DIR[]
end

# The DEVELOPED source dirs whose edits should invalidate a memo entry: the parent project's `src/`
# plus any dev'd path-dependency's `src/` (from `path = "…"` lines in the Manifest that resolves the
# active project). Derived deterministically from disk + the Manifest — NOT Revise's `pkgdatas`.
function _memo_src_dirs()
    dirs = String[]
    p = PARENT_PROJECT[]
    isempty(p) || (d = joinpath(p, "src"); isdir(d) && push!(dirs, d))
    try
        proj = Base.active_project()
        man = proj === nothing ? "" : _manifest_for(proj)
        if !isempty(man)
            # A relative `path` is anchored on the manifest's dir: the workspace root for a member.
            base = dirname(man)
            for m in eachmatch(r"(?m)^\s*path\s*=\s*\"([^\"]+)\"", read(man, String))
                pd = String(m.captures[1])
                # `_replicate_env!` rewrites remote dev paths as literal "~/…" — without
                # expanduser the remote worker can't FIND the synced source it should digest,
                # so its src_digest fell to the empty-constant while the local one didn't:
                # divergent fullkeys, and every transferred memo entry missed (found live).
                startswith(pd, "~") && (pd = expanduser(pd))
                isabspath(pd) || (pd = normpath(joinpath(base, pd)))
                d = joinpath(pd, "src"); isdir(d) && push!(dirs, d)
            end
        end
    catch
    end
    return unique!(dirs)
end

# The deterministic, sorted `.jl` file set under those dirs (defname.jl — shared with the digest
# itself, so the mtime sweep and the hash can never disagree about which files are in scope).
_memo_src_files() = src_tree_files(_memo_src_dirs())

# Digest of the developed `src/` (def-name → body-hash) so an edit to a function a cell calls
# invalidates its memo entry. Read deterministically FROM DISK (fixed file set + def-body hashes) —
# NOT Revise's async `pkgdatas`, whose membership varied with load timing, so store-time and
# restore-time digests diverged and nearly every restart MISSED the cache (recompute, not restore).
# Cached by the newest src mtime so it costs one `stat` sweep per eval, not a full re-parse.
# HOST-PORTABLE: files are keyed by their path RELATIVE to their src root (never the absolute
# path — /Users/… locally vs ~/.cache/kaimonslate/remote/… on a host would fork the digest and
# make every transferred memo entry unfindable). rsync mirrors the tree, so relpaths + def-body
# hashes agree across hosts; entries sort by (relpath, defhash) so root ORDER can't matter either.
const _SRC_DIGEST_CACHE = Ref{Tuple{Float64,UInt}}((-1.0, UInt(0)))
function _src_digest()
    try; _seed_new_src_defs!(); catch; end          # keep seeding the hot-reload watcher's baseline
    files = _memo_src_files()
    isempty(files) && return SRC_DIGEST_EMPTY        # nothing developed → a constant (deterministic)
    mt = try; maximum(mtime, files; init = 0.0); catch; 0.0; end
    _SRC_DIGEST_CACHE[][1] == mt && return _SRC_DIGEST_CACHE[][2]
    # The walk + def-body digest itself is shared with the batch fabric (defname.jl); what is local
    # here is WHICH dirs to digest and the mtime cache that keeps it to one stat sweep per eval.
    h = src_tree_digest(_memo_src_dirs())
    _SRC_DIGEST_CACHE[] = (mt, h)
    return h
end

# Digest of the notebook env's DIRECT deps → resolved versions (Project [deps] minus the
# worker-infra adds KaimonGate/Revise; see `deps_digest`). HOST-PORTABLE by construction: the remote
# worker env is the notebook env RESOLVED TOGETHER with that infra, so whole-Manifest bytes can never
# match across hosts (found live: local 4239… vs remote f48c… made every transferred entry miss).
# The user's own name→version/tree-sha pairs are the behavior-pinning, host-invariant core.
# Cached by the resolving manifest's path + mtime.
const _MANIFEST_DIGEST = Ref{Tuple{String,Float64,UInt}}(("", -1.0, UInt(0)))
const _INFRA_DEPS = ("KaimonGate", "Revise", "ExpressionExplorer")   # mirror _WORKER_INFRA_PKGS (server_history.jl)
function _manifest_digest()
    try
        proj = Base.active_project(); proj === nothing && return UInt(0)
        man = _manifest_for(proj); isempty(man) && return UInt(0)
        mt = Float64(mtime(man))
        c = _MANIFEST_DIGEST[]
        (c[1] == man && c[2] == mt) && return c[3]
        h = deps_digest(proj, _INFRA_DEPS)
        _MANIFEST_DIGEST[] = (man, mt, h); return h
    catch; return UInt(0); end
end

# The FULL entry key: the server's memo_key (cell + upstream sources + binds + assets) with the
# worker-side src/ and Manifest digests folded in. Names the manifest in the store (fmt 3); the
# entry's DATA lives in content-addressed blobs the manifest references, so a re-key with
# unchanged values (e.g. any src/ edit restaling every entry) re-stores only ~1 KB of manifest —
# every data byte dedups against the blobs already on disk.
function _memo_key_parts(cellkey::AbstractString)
    sd = _src_digest(); md = _manifest_digest()
    return (fullkey = string(hash((String(cellkey), sd, md)); base = 16),
            src_digest = string(sd; base = 16), manifest_digest = string(md; base = 16))
end

function _memo_fullkey(cellkey::AbstractString)
    p = _memo_key_parts(cellkey)
    # Opt-in diagnostic: log the two digests that complete the cache key, so a store-run vs a
    # restore-run can be compared to see which one drifts (→ near-total cache misses). KAIMONSLATE_MEMO_DEBUG=1.
    get(ENV, "KAIMONSLATE_MEMO_DEBUG", "") == "1" &&
        @info "slate memo key" cell = String(cellkey) src_digest = p.src_digest manifest_digest = p.manifest_digest
    return p.fullkey
end

# ── Memo trace: the durable-cache decision record, per cell ──────────────────────────────────
# Every memoized eval leaves a small record of WHAT the memo layer did and WHY — action
# (restored/stored/recomputed/forced/off/unkeyed), the full key and its component digests, the
# per-binding blobs (name/codec/bytes/sha) it read or wrote, and the miss reason when it fell
# through to a recompute. This turns cache debugging from "mint a rand token and diff it across
# hosts" into one direct question: `slate.memo_trace(notebook, cell)`. Always on — it's a few
# strings per cell (the digests are mtime-cached), keyed by cell id, latest eval wins.
const _MEMO_TRACE = Dict{String,Dict{String,Any}}()
const _MEMO_TRACE_LOCK = ReentrantLock()

_trace_commit!(cid::String, tr::Dict{String,Any}) =
    (tr["ts"] = round(Int, time()); lock(_MEMO_TRACE_LOCK) do; _MEMO_TRACE[cid] = tr; end; nothing)

"Memo decision record for `cell` (or all cells when empty): what the durable cache did on the
latest eval — restored/stored/recomputed + why, the full key, its src/manifest digests, and the
blobs involved. The direct probe for 'why did this cell (not) restore?'. (`cell` is a kwarg —
GateTool drops optional positionals.)"
function __slate_memo_trace(; cell::String = "")
    lock(_MEMO_TRACE_LOCK) do
        isempty(cell) ? Dict{String,Any}(k => copy(v) for (k, v) in _MEMO_TRACE) :
        haskey(_MEMO_TRACE, cell) ? copy(_MEMO_TRACE[cell]) :
        Dict{String,Any}("action" => "none", "note" => "no memoized eval recorded for cell '$cell' this session")
    end
end

"Pin (`pin=true`) or release (`pin=false`) `key`'s CURRENT fullkey against `gc` eviction — the
`locked` cell tag's durability guarantee. No-op (`ok=false`) if the memo layer is off or `key` is
empty (an unkeyable cell has nothing to pin)."
function __slate_memo_pin(; key::String = "", pin::Bool = true)
    (_MEMO_OK && !isempty(key)) || return Dict{String,Any}("ok" => false)
    try
        MemoStore.set_pin!(_memo_dir(), _memo_fullkey(key), pin)
        return Dict{String,Any}("ok" => true)
    catch e
        return Dict{String,Any}("ok" => false, "message" => sprint(showerror, e))
    end
end

# Each cell's last error-free run: the namespace it ran in, the memo key it ran under, and its wire.
# A cell that is already up to date can then be stored as it stands (`__slate_memo_keep`) when a tag
# asks for its result to persist, with the output it actually rendered. A wire past `_LAST_RUN_CAP`
# bytes is not kept; such a cell is stored by its next run.
const _LAST_RUN = Dict{String,Tuple{Module,String,Any}}()
const _LAST_RUN_LOCK = ReentrantLock()
const _LAST_RUN_CAP = 256 * 2^20

function _keep_last_run!(cid::AbstractString, key::AbstractString, wire)
    keep = !isempty(key) && wire.exception === nothing && (try; Base.summarysize(wire) <= _LAST_RUN_CAP; catch; false; end)
    lock(_LAST_RUN_LOCK) do
        keep ? (_LAST_RUN[String(cid)] = (_NS[], String(key), wire)) : delete!(_LAST_RUN, String(cid))
    end
    return nothing
end

"""
    __slate_memo_keep(; cell, key, names, unread, safe) -> Dict

Store cell `cell`'s current result under memo key `key` without running it: the values of `names`
from the namespace and the wire of its last run there. Refused when that run was under another key
(its inputs have changed since) or there is none in this namespace. An entry already stored under
the key is left as it is. Returns `stored`, `fullkey` and, when not stored, `why`.
"""
function __slate_memo_keep(; cell::String = "", key::String = "", names::Vector{String} = String[],
                           unread::Vector{String} = String[], safe::Vector{String} = String[])
    res(ok, why = "") = Dict{String,Any}("stored" => ok, "fullkey" => isempty(key) ? "" : _memo_fullkey(key), "why" => why)
    _MEMO_OK || return res(false, "the memo store is off in this worker")
    isempty(key) && return res(false, "the cell has no memo key")
    root = _memo_dir(); fk = _memo_fullkey(key)
    (try; MemoStore.read_manifest(root, fk) !== nothing; catch; false; end) && return res(true)
    last = lock(() -> get(_LAST_RUN, cell, nothing), _LAST_RUN_LOCK)
    (last === nothing || last[1] !== _NS[]) && return res(false, "this worker holds no run of the cell")
    last[2] == key || return res(false, "the cell's inputs have changed since it ran")
    tr = Dict{String,Any}()
    ok = try
        _memo_store(key, names, last[3]; unread = unread, safe = safe, trace = tr)
    catch e
        tr["store_fail"] = first(sprint(showerror, e), 200); false
    end
    return res(ok === true, String(get(tr, "store_fail", "")))
end

# Snapshot the CURRENT namespace values for the given memoizable cells into the durable store,
# BYPASSING the auto-store time threshold — so a standalone export can offer every memoizable
# result for embedding, not just the cells that happened to run slow. `cells` maps cell-id →
# {key (the server-side srckey), names, unread, safe, ms}. Reuses `_memo_store` (which reads the
# live namespace by name), so nothing recomputes — it just serialises what's already computed.
# Returns id → {fullkey, bytes, stored}: `stored=false` when a value wouldn't serialise; `bytes`
# is the entry's on-disk footprint (for the export UI's size/density ranking). For a DATA cell the
# stored wire is minimal (`duration_ms` + value_repr) — its VALUE blobs are what a restore injects,
# and rich display comes from the preview; a WIRE-ONLY display cell (a self-theming plot) instead
# reports the real-wire entry from its last interactive run, so its figure ships and restores on
# Dual-lookup on a possibly-symbol-keyed nested Dict (raw-Dict fast-path can arrive symbol-keyed).
_g(d, k, dv) = haskey(d, k) ? d[k] : get(d, Symbol(k), dv)

# import. NOTE: `cells` MUST be a keyword arg (raw-Dict fast-path
# caveat — see __slate_macroexpand); nested dicts may arrive symbol-keyed, hence `_g` dual-lookup.
# EXPORT-time `@replay` support. `@replay` is a PASS-THROUGH during an ordinary run — it computes only
# the control's current value and registers the closure — so these are the only paths that pay for a
# sweep, and they run when an export is being built, never while someone is editing.
#
# `plan` answers "what would this cost?" without computing anything: which controls are replayable, how
# many values each holds, which cell it came from. `run` does the work and hands the packed bytes back
# base64'd (the export registers the asset itself — a sweep has no running cell, so `save_asset`'s
# task-local sink would silently drop it).
function __slate_replay_plan()
    m = _NS[]
    isdefined(m, :__slate_replay_plan) || return Dict{String,Any}()
    return try; Base.invokelatest(Base.invokelatest(getfield, m, :__slate_replay_plan)); catch; Dict{String,Any}(); end
end

function __slate_replays(; stride::Int = 1, only = nothing, strides = nothing)
    m = _NS[]
    isdefined(m, :__slate_run_replays) || return Dict{String,Any}()
    f = Base.invokelatest(getfield, m, :__slate_run_replays)
    only2 = only isa AbstractVector ? Set(String(x) for x in only) : nothing
    # Per-mark resolution. Arrives as a plain dict over the gate (possibly symbol-keyed on the raw-dict
    # fast path), so normalise both halves before it reaches the sweep.
    sd = Dict{String,Int}()
    if strides isa AbstractDict
        for (k, v) in strides
            n = try; Int(v); catch; 1; end
            sd[String(k)] = max(1, n)
        end
    end
    return Base.invokelatest(f; stride = max(1, Int(stride)), only = only2, strides = sd)
end

# Register sweeps the EXPORT composed from the cell graph — a table two hops from its control, whose
# closure no cell declares (see server_export.jl `_chain_sweep_source`). The source arrives as ONE
# expression, `<control> -> let … end`, and is evaluated in the notebook namespace so the chain's cells
# read the globals they normally read; the `let` keeps every name they ASSIGN local, so a sweep over a
# hundred positions leaves the notebook exactly as it found it.
#
# Registering, not running: what lands here is an entry in the same dict `@replay` writes, so the cost
# dialog prices it and the sweep below runs it, with no second code path for a composed closure.
#
# Per-sweep results, so a chain that fails to parse or to bind names says so instead of taking the other
# marks down with it — the export reads these back and leaves that one control frozen.
function __slate_replay_chain(; sweeps = Any[])
    m = _NS[]
    isdefined(m, :__slate_replay_chain) || return Dict{String,Any}()
    reg = Base.invokelatest(getfield, m, :__slate_replay_chain)
    out = Dict{String,Any}()
    entries = NamedTuple[]
    for s in (sweeps isa AbstractVector ? sweeps : Any[])
        s isa AbstractDict || continue
        id = String(_g(s, "id", "")); isempty(id) && continue
        try
            f = Base.invokelatest(Core.eval, m, Meta.parse(String(_g(s, "source", ""))))
            # `target` says what the closure RETURNS — "" for the array/table shapes the packer can
            # infer from the value, "prose" for a markdown cell's interpolations, which come back as an
            # ordinary Vector and would otherwise be packed as numbers.
            push!(entries, (; id = id, name = Symbol(String(_g(s, "control", ""))), f = f,
                              cell = String(_g(s, "cell", "")), target = String(_g(s, "target", ""))))
        catch e
            # A synthesized source that will not parse or compile is reported per-sweep, not thrown: the
            # other tables on the page are unaffected and the export says which one it dropped.
            out[id] = string("failed: ", sprint(showerror, e))
        end
    end
    # ONE call, so the pass can also retire composed sweeps it no longer asks for.
    res = Base.invokelatest(reg, entries)
    res isa AbstractDict && merge!(out, Dict{String,Any}(String(k) => v for (k, v) in res))
    return out
end

# The wire an entry already holds, or `nothing` if there is none this process can read. Read-only:
# unlike `_memo_restore` it assigns no globals and does not touch the LRU.
function _memo_stored_wire(fullkey::AbstractString)
    _MEMO_OK || return nothing
    root = _memo_dir()
    mf = try; MemoStore.read_manifest(root, fullkey); catch; nothing; end
    mf === nothing && return nothing
    w = get(mf, "wire", nothing)
    w isa AbstractDict || return nothing
    ok, wire = try
        MemoStore.with_blob(io -> Serialization.deserialize(io), root, String(get(w, "blob", "")))
    catch
        (false, nothing)
    end
    return (ok && wire !== nothing && hasproperty(wire, :mime)) ? wire : nothing
end

function __slate_memo_snapshot(; cells::Dict = Dict{String,Any}())
    out = Dict{String,Any}()
    _MEMO_OK || return out
    root = _memo_dir()
    _strs(x) = String[String(v) for v in (x isa AbstractVector ? x : Any[])]
    for (id, spec) in cells
        spec isa AbstractDict || continue
        key = String(_g(spec, "key", "")); isempty(key) && continue
        names = _strs(_g(spec, "names", Any[]))
        fk = _memo_fullkey(key)
        if isempty(names)
            # Wire-only (display) cell — a self-theming plot / pure figure. It has no data binding to
            # snapshot, and its figure wire can't be reconstructed here (it came from a real render).
            # Report the entry from the last interactive run if one exists, so export can embed the
            # cached figure (→ restores on import instead of re-rendering); skip if never run/stored.
            # Do NOT force-store: that would overwrite the real figure wire with a synthetic blank one.
            exists = try; MemoStore.read_manifest(root, fk) !== nothing; catch; false; end
            out[String(id)] = Dict{String,Any}("fullkey" => fk, "stored" => exists,
                                               "bytes" => MemoStore.entry_bytes(root, fk))
            continue
        end
        unread = _strs(_g(spec, "unread", Any[])); safe = _strs(_g(spec, "safe", Any[]))
        ms = try; Float64(_g(spec, "ms", 0.0)); catch; 0.0; end
        vrepr = String(_g(spec, "value_repr", ""))
        # A VALID wire in the same shape a real run produces. A minimal `(; duration_ms)` wire crashes
        # the restore path, which accesses `wire.mime` — that must never happen (see _memo_restore's
        # shape guard).
        #
        # What this cannot do is INVENT the rendered halves. The `isempty(names)` branch above protects
        # a pure-display cell, but a cell that defines globals AND renders is the ordinary case, not an
        # exotic one — a figure built from the very globals being snapshotted. Storing a blank display
        # over it ERASES what the cell produced: it then restores clean, reports no value, and its
        # chart is simply absent from the page, with nothing anywhere saying so. The same erasure hits
        # `binds`, which is how a cell that mixes a `@bind` with real compute loses its control.
        #
        # So carry those halves across from the entry already on disk. It is keyed by source AND
        # upstream digest, so an existing entry was produced by exactly these inputs — only the value
        # blobs are being refreshed here.
        prev = _memo_stored_wire(fk)
        keep(f, dflt) = (prev !== nothing && hasproperty(prev, f)) ? getproperty(prev, f) : dflt
        wire = (stdout = "", mime = keep(:mime, Tuple{String,Vector{UInt8}}[]),
                echarts = keep(:echarts, Any[]), tables = keep(:tables, Any[]),
                binds = keep(:binds, NamedTuple[]), value_repr = vrepr,
                exception = nothing, backtrace = nothing, duration_ms = ms,
                trace = Any[], stderr = "", overflow = NamedTuple[],
                animations = keep(:animations, Any[]), effects = keep(:effects, Any[]),
                assets = keep(:assets, Any[]), live = keep(:live, false))
        ok = try
            _memo_store(key, names, wire; unread = unread, safe = safe)
        catch
            false
        end
        out[String(id)] = Dict{String,Any}("fullkey" => fk, "stored" => (ok === true),
                                           "bytes" => MemoStore.entry_bytes(root, fk))
    end
    return out
end

# Bound the store to the cap: manifests are the LRU roots (restore touches them), blobs are
# refcount-swept once no surviving manifest references them — a blob shared by several entries
# outlives any one entry's eviction. Legacy fmt≤2 flat files are swept too. See MemoStore.gc.
function _memo_gc()
    _MEMO_OK || return
    try; MemoStore.gc(_memo_dir(); cap = _memo_cap()); catch; end
end

# Restore the entry for `cellkey`: decode every stored binding + the wire from the manifest's
# blobs, assign the globals into the namespace, return the wire. An entry snapshots exactly the
# globals the original run left defined (`_memo_store`), so assigning them all reproduces the
# post-run namespace faithfully — a declared write ABSENT from the entry was equally absent after
# the genuine run (a conditional assignment whose branch didn't fire). The manifest fmt gate
# (MemoStore, fmt 3) drops pre-manifest entries; those miss once, re-run, and re-store. Everything
# is DECODED before anything is ASSIGNED, so a missing/corrupt blob (partial gc, a concurrent
# worker's eviction) is a clean miss, never a half-mutated namespace. Returns nothing (miss) or the wire.
function _memo_restore(cellkey::String; unread::Vector{String} = String[],
                       writes::Vector{String} = String[],
                       trace::Union{Nothing,Dict{String,Any}} = nothing)
    # `trace` (when given) receives the decision detail — a hit's per-binding blobs, or the exact
    # miss reason. `miss(why)` centralizes the fall-through so no exit forgets to explain itself.
    miss(why) = (trace === nothing || (trace["miss"] = why); nothing)
    _MEMO_OK || return miss("memo layer disabled (see worker boot log)")
    root = _memo_dir(); key = _memo_fullkey(cellkey)
    mf = MemoStore.read_manifest(root, key)
    mf === nothing && return miss("no manifest for fullkey $key")
    # An entry that binds NOTHING cannot stand in for a cell that DEFINES something: restoring it
    # hands back the cell's output, binds none of its names, and skips the body, so every downstream
    # reader throws `UndefVarError` — and because run-all restores too, the notebook has no way back
    # except running that one cell by hand. The store side refuses to WRITE such an entry (and now
    # evicts one it finds), but this is the half that matters for entries already on disk: written
    # before that guard existed, imported from an export bundle's memo, or synced from a peer, none
    # of which any local store-side check ever saw. Costs a recompute for the rare cell that declares
    # writes and legitimately defines none (every branch skipped) — the safe direction to be wrong in.
    if MemoStore.restores_no_bindings(mf) && !isempty(writes)
        return miss("entry binds nothing but the cell defines $(join(writes, ", ")) — refusing an unfaithful restore")
    end
    # An entry must bind every name the cell defines NOW. One that lacks a name (written for an older
    # version of the cell, or synced from elsewhere) restores the output while leaving that name
    # undefined, and a reader fails on it. A name the run itself left undefined is recorded as such.
    let lacking = MemoStore.unbound_writes(mf, writes)
        isempty(lacking) || return miss("entry does not bind $(join(lacking, ", ")), which the cell defines")
    end
    # An entry that ELIDED a display object (stored the wire image, not the object — see
    # `_memo_store`) is only faithful while that name stays UNREAD. A reader added since means the
    # real object is needed → treat as a miss; the re-run re-stores WITH the object (its name is no
    # longer in `unread`). Self-healing, no key games.
    for e in get(mf, "elided", Any[])
        e isa AbstractDict || return miss("malformed manifest (elided entry)")
        nm = String(get(e, "name", ""))
        nm in unread || return miss("elided display object '$nm' now has a reader — re-run stores the real object")
    end
    binds = Tuple{Symbol,Any}[]
    restored = Dict{String,Any}[]
    for b in get(mf, "bindings", Any[])
        b isa AbstractDict || return miss("malformed manifest (binding entry)")
        h = String(get(b, "blob", "")); nm = String(get(b, "name", ""))
        p = MemoStore.blob_path(root, h)
        isfile(p) || return miss("binding '$nm' blob missing on disk ($(first(h, 12))…)")
        # Codec-dispatched decode (path-based: raw/arrow mmap the blob file in place). A codec
        # whose package isn't loaded yet, or any decode failure, is a clean miss → recompute.
        codec = String(get(b, "codec", "jls"))
        v = try
            _codec_decode(codec, p, get(b, "zc", false) === true)
        catch e
            return miss("binding '$nm' $codec decode failed: $(first(sprint(showerror, e), 120))")
        end
        push!(binds, (Symbol(nm), v))
        push!(restored, Dict{String,Any}("name" => nm, "codec" => codec,
                                         "bytes" => get(b, "bytes", 0), "blob" => first(h, 12)))
    end
    w = get(mf, "wire", nothing)
    w isa AbstractDict || return miss("malformed manifest (no wire)")
    ok, wire = try
        MemoStore.with_blob(io -> Serialization.deserialize(io), root, String(get(w, "blob", "")))
    catch
        (false, nothing)
    end
    ok || return miss("wire blob missing or undeserializable")
    # Wire shape guard: the wire must look like a run capture (has `mime`) — the server accesses
    # `wire.mime`/`.echarts`/… on it. An entry written by an incompatible/older store (e.g. a
    # bad-shape snapshot wire) would crash the cell on restore; treat it as a MISS so the cell
    # recomputes and RE-STORES a valid entry, self-healing the store. Checked BEFORE any binds are
    # assigned, so a rejected entry never half-mutates the namespace.
    hasproperty(wire, :mime) || return miss("incompatible wire shape (stale entry) — recomputing")
    m = _NS[]
    for (s, v) in binds
        try; Core.eval(m, :($s = $v)); catch; return miss("assigning restored global '$s' failed"); end
    end
    MemoStore.touch_manifest(root, key)             # mark as recently used (LRU root)
    if trace !== nothing
        trace["bindings"] = restored
        trace["stored_ms"] = get(mf, "ms", 0.0)      # what the entry originally cost to compute
        trace["created"] = get(mf, "created", 0)
    end
    return wire
end

# `_call_leaf` / `_collect_theme_calls!` (the theme-setter AST scan) come from graphics_detect.jl,
# included via parsched.jl above — shared with the engine's EVERYWHERE-prime replay.

# Re-execute a restored cell's cheap GLOBAL side effects — its top-level `using`/`import` statements
# and any theme-setter call (`_THEME_CALL_NAMES`) — so the process state matches what the skipped run
# would have left, for any downstream cell that later RE-RUNS. `using`: keeps imported names +
# method tables in scope (a NOVEL `using X`, the sole importer of X, is re-established here). Theme:
# re-applies the global Makie theme (the rendered figure itself rides the cached wire image; this
# just fixes the ambient theme a re-running sibling would render against). Both effects are pure
# functions of (source, environment), so replaying reproduces the real run. Returns false if any
# replay throws (→ caller distrusts the restore and recomputes) — e.g. a `set_theme!(local_var)`
# referencing a cell-local, or a package that stored fine but won't `using` now (a real env change).
# Evaluate the type definitions among a cell's replayed statements (structs, abstract and primitive
# types, `@kwdef` structs). Failures are left to the restore, which then misses and runs the cell.
function _replay_types!(m::Module, source::AbstractString, cid::AbstractString)
    fname = Symbol(isempty(cid) ? "none" : "cell:" * cid)
    plan = _replay_plan(source; filename = String(fname))
    for i in plan.idx
        ln, s = plan.stmts[i]
        d = _unwrap_definition(s)
        (d isa Expr && d.head in (:struct, :abstract, :primitive)) || continue
        try; Base.invokelatest(Core.eval, m, Expr(:toplevel, LineNumberNode(ln.line, fname), s))
        catch e; @debug "slate memo: type replay before decode failed" cell = cid exception = e; end
    end
    return nothing
end

function _replay_scaffold!(m::Module, source::AbstractString; cid::AbstractString = "")
    fname = isempty(cid) ? "none" : "cell:" * cid
    top = try; Meta.parseall(String(source); filename = fname); catch; return true; end   # unparseable → nothing to replay
    stmts = (top isa Expr && top.head === :toplevel) ? top.args : Any[top]
    # The statements under the cell's name, as a run records them: a sweep ships a helper this cell
    # defines by that text (`_helper_defs`), and a restored cell has otherwise left none.
    (!isempty(cid) && _ns_defined(m, :__slate_cell_stmts)) &&
        (_ns_read(m, :__slate_cell_stmts)[fname] = stmt_texts(source, top))
    for s in stmts                                   # top-level using/import — bring names into scope
        s isa LineNumberNode && continue
        (s isa Expr && s.head in (:using, :import)) || continue
        try; Base.invokelatest(Core.eval, m, s)
        catch e; @info "slate memo: import replay failed on restore — recomputing" reason = first(split(sprint(showerror, e), '\n')); return false; end
    end
    # The statements that re-establish the cell's definitions (`_replay_plan`): the entry stores none of
    # the names they bind (see `_eval_one`), so they run again here, in source order. Each carries a line
    # node naming this cell's `cell:<id>` file, the tag that later removes the methods it defines.
    isempty(cid) || _redefine_cell!(m, cid, source)
    plan = _replay_plan(source; filename = fname)
    for i in plan.idx
        ln, s = plan.stmts[i]
        try; Base.invokelatest(Core.eval, m, Expr(:toplevel, LineNumberNode(ln.line, Symbol(fname)), s))
        catch e; @info "slate memo: definition replay failed on restore — recomputing" reason = first(split(sprint(showerror, e), '\n')); return false; end
    end
    for s in stmts                                   # top-level `@bind name W(…)` — RE-REGISTER the widget
        s isa LineNumberNode && continue             # (assign the control global) without running the cell's
        # compute. `@bind` expands to `name = __slate_bind(:name, W)`, so evaluating it re-establishes the
        # per-namespace registry entry + the global; `_do_bind` reconciles the value against the registry
        # (seeded with the host's current value on a fresh namespace), NOT the widget default. Runs AFTER
        # the imports above so a data-dependent widget (`Select(sort(keys(d)))`) sees its upstream names.
        (s isa Expr && s.head === :macrocall && s.args[1] === Symbol("@bind")) || continue
        try; Base.invokelatest(Core.eval, m, s)
        catch e; @info "slate memo: @bind replay failed on restore — recomputing" reason = first(split(sprint(showerror, e), '\n')); return false; end
    end
    for call in _collect_theme_calls!(Any[], top)    # set_theme!/update_theme! — restore the ambient theme
        try; Base.invokelatest(Core.eval, m, call)
        catch e; @info "slate memo: theme replay failed on restore — recomputing" reason = first(split(sprint(showerror, e), '\n')); return false; end
    end
    return true
end

# Persist the entry: each defined global → its own content-addressed blob (+ one for the wire),
# tied together by a small TOML manifest under the full key. Per-name blobs mean an unserializable
# value is diagnosed BY NAME, identical data across entries/cells/notebooks stores once, and a
# consumer can fetch one binding without the rest (the region-transfer seam). Snapshots exactly
# the declared writes that ARE defined post-run. One that isn't (a conditional assignment whose
# branch didn't fire, or static over-approximation by the dataflow pass) is simply left out — a
# genuine re-run would leave it equally undefined, so the entry stays faithful. A DEFINED value
# that won't serialize aborts the whole entry (a restore missing it would NOT be faithful); its
# already-written sibling blobs are simply unreferenced and swept by a later gc.
# Display objects (Makie figures/scenes, Plots plots) are the pathological Serialization case:
# a large scene graph and seconds to serialize for a chart whose RENDERED image already rides the
# wire blob. When nothing downstream reads the binding, the object is pure dead weight — store the
# pixels, elide the object. Type check by ROOT MODULE NAME so the dep-light worker never needs a
# plotting package loaded to decide.
function _is_display_object(v)
    T = typeof(v)
    nameof(T) in (:Figure, :FigureAxisPlot, :Scene, :Plot) || return false
    mod = parentmodule(T)
    while parentmodule(mod) !== mod
        mod = parentmodule(mod)
    end
    return nameof(mod) in (:Makie, :CairoMakie, :GLMakie, :WGLMakie, :RPRMakie, :Plots, :PlotlyBase, :PlotlyJS)
end

function _memo_store(cellkey::String, names::Vector{String}, wire;
                     unread::Vector{String} = String[], safe::Vector{String} = String[],
                     trace::Union{Nothing,Dict{String,Any}} = nothing)
    # Where to evict from, once the key is known. A refusal below is not just "don't write": whether a
    # cell is cacheable depends on what it ACTUALLY defined this run, not on its source, so the same
    # key can store cleanly one run and be refused the next (a notebook-local function that only
    # appears on a full run, say). Declining alone would leave the earlier entry live, and restoring
    # it returns the cell's OUTPUT while binding none of its names and skipping its body — every
    # downstream reader then throws, and a run-all re-restores it, so the notebook cannot heal itself.
    # Evict instead, so the verdict is two-way.
    evict = Ref{Tuple{String,String}}(("", ""))
    # `evict = false` for a refusal that is NOT a verdict on the cell — an I/O failure says nothing
    # about whether the value is cacheable, and the manifest write is atomic, so a previously-good
    # entry is still intact and worth keeping.
    function fail(why; evict_stale::Bool = true)
        trace === nothing || (trace["store_fail"] = why)
        r, k = evict[]
        (evict_stale && !isempty(k) && MemoStore.drop_manifest(r, k)) &&
            @info "slate memo: dropped a stale entry for a cell that is no longer cacheable" cell = cellkey why = why
        return false
    end
    _MEMO_OK || return fail("memo layer disabled (see worker boot log)")
    m = _NS[]
    root = _memo_dir(); key = _memo_fullkey(cellkey)
    evict[] = (root, key)
    entries = Dict{String,Any}[]
    elided = Dict{String,Any}[]
    absent = String[]        # declared writes this run left undefined (a branch not taken)
    # Read each declared write at the LATEST world age. A global the cell defines for the FIRST
    # time this run lives in a binding partition NEWER than this method's captured (older) world
    # age, so a naive `isdefined`/`getglobal` here would not observe it — and we'd wrongly skip
    # caching on every fresh-namespace run (a cold reopen defines all its globals anew), which is
    # exactly why the durable cache almost never populated. `invokelatest` re-dispatches the read
    # at the current world so the just-created binding is visible. (A later cell that reads the
    # global runs in its own newer world, which is why it saw the value while this guard didn't.)
    for nm in names
        s = Symbol(nm)
        if !Base.invokelatest(isdefined, m, s)
            @info "slate memo: a declared write is undefined post-run — cached without it" key = cellkey name = nm
            push!(absent, nm)
            continue
        end
        v = Base.invokelatest(getglobal, m, s)
        # A NOTEBOOK-DEFINED function (or closure) can't be faithfully cached: jls serialises it by
        # its defining module + name, and on RESTORE in a reconstructed notebook that module has a
        # different name (`Main.<rebuilt>` vs the original), so the decode throws `UndefVarError`.
        # These are cheap to recompute anyway (a def), so ABORT the whole entry rather than embed a
        # value that can't come back — restoring the cell's other bindings without this one would be
        # unfaithful (the function would be undefined downstream). Package functions (parentmodule ≠
        # the notebook module) serialise fine and are kept.
        if v isa Function && parentmodule(v) === m
            return fail("cell defines the notebook-local function '$nm' — not cacheable (restores unfaithfully)")
        end
        # A live process-state handle (DB/socket/file — a non-null Ptr) serialises to a dangling pointer,
        # so a restore hands back a dead handle. Refuse to cache it (this is what `:resource` DECLARES;
        # the user just hasn't tagged it) and record a hint so the UI can SUGGEST the tag — the author-
        # time advisory, caught here before a stale restore or a region transfer bites.
        let why = _unportable_reason(v)
            if !isempty(why)
                trace === nothing || (trace["handle_hint"] =
                    Dict{String,Any}("name" => nm, "type" => string(typeof(v)), "reason" => why))
                @info "slate memo: not cached — live handle; tag the cell `resource`" cell = cellkey name = nm type = string(typeof(v))
                return fail("'$nm' is a live handle ($(string(typeof(v)))) — not cacheable; tag the cell `resource`")
            end
        end
        if nm in unread && _is_display_object(v)
            push!(elided, Dict{String,Any}("name" => nm, "type" => string(typeof(v))))
            @info "slate memo: display object elided (wire image only)" cell = cellkey name = nm
            continue
        end
        codec = try; _codec_pick(v); catch; "jls"; end
        h, n = try
            try
                MemoStore.put_blob(io -> _codec_encode(io, codec, v), root)
            catch e1
                # A fast codec choking on an exotic value (e.g. Arrow vs a custom column type)
                # must not cost the entry — demote THIS NAME to jls and keep going.
                codec == "jls" && rethrow()
                @info "slate memo: $(codec) encode failed — falling back to jls" name = nm reason = first(split(sprint(showerror, e1), '\n'))
                codec = "jls"
                MemoStore.put_blob(io -> _codec_encode(io, "jls", v), root)
            end
        catch e
            @info "slate memo: not cached — a binding won't serialize" cell = cellkey name = nm codec = codec reason = first(split(sprint(showerror, e), '\n'))
            return fail("binding '$nm' won't serialize ($codec): $(first(sprint(showerror, e), 120))")
        end
        # `zc`: the graph proved (at store time) that nothing downstream MUTATES this name, so
        # restore may hand back a read-only mmap / arrow-backed view instead of a copy. A mutator
        # added later throws ReadOnlyMemoryError (safe), and one producer re-run re-stores zc=false.
        push!(entries, Dict{String,Any}("name" => nm, "codec" => codec, "blob" => h, "bytes" => n,
                                        "zc" => (nm in safe)))
    end
    try
        wh, wn = MemoStore.put_blob(io -> Serialization.serialize(io, wire), root)
        mf = Dict{String,Any}(
            "srckey" => String(cellkey),            # the server half of the key (diagnostics)
            # what this entry COST to compute — the transfer-vs-recompute heuristic's key input
            # (bytes are per-binding below; bandwidth comes from the data channel measuring itself)
            "ms" => (hasproperty(wire, :duration_ms) ? round(Float64(wire.duration_ms); digits = 1) : 0.0),
            "created" => round(Int, time()),
            "julia" => string(VERSION),
            "bindings" => entries,
            "wire" => Dict{String,Any}("codec" => "jls", "blob" => wh, "bytes" => wn))
        isempty(elided) || (mf["elided"] = elided)  # restore checks these against CURRENT readers
        isempty(absent) || (mf["absent"] = absent)  # left undefined on purpose: not a gap in the entry
        MemoStore.write_manifest(root, key, mf)
        _memo_gc()
        if trace !== nothing
            trace["bindings"] = [Dict{String,Any}("name" => e["name"], "codec" => e["codec"],
                                                  "bytes" => e["bytes"], "blob" => first(String(e["blob"]), 12))
                                 for e in entries]
            isempty(elided) || (trace["elided"] = [String(e["name"]) for e in elided])
        end
        return true
    catch e
        @info "slate memo: not cached" cell = cellkey reason = first(split(sprint(showerror, e), '\n'))
        return fail("manifest/wire write failed: $(first(sprint(showerror, e), 120))"; evict_stale = false)
    end
end

# Evaluate ONE cell's source in the warm namespace, returning its wire-form capture — the shared core
# of `__slate_eval`. Runs under a `DemuxCapture`
# so it's safe to call from a spawned task (each task captures its own task-local stdout/stderr/display;
# see demux.jl). `memo_*` enable durable caching: restore an expensive cell with no recompute, or persist
# it after a run exceeding `memo_threshold` ms. NOTE: assignment into the shared namespace `_NS[]` is the
# unavoidable shared-state write — the scheduler (`par_blockers`) guarantees two cells that read/write the
# same global are never in flight at once, so concurrent evals only ever touch disjoint globals.
function _eval_one(source::String, filename::String, memo_key::String,
                   memo_names::Vector{String}, memo_threshold::Float64,
                   memo_force::Bool = false, memo_always::Bool = false,
                   memo_unread::Vector{String} = String[], memo_safe::Vector{String} = String[];
                   memo_restore_only::Bool = false, slate_ctx = nothing)
    _await_prepare()
    cid = replace(filename, r"^cell:" => "")
    # What the cell's top-level definitions bind is re-established from source on restore
    # (`_replay_scaffold!`), so the entry stores only the rest. A function value can't be stored
    # faithfully, and this is what lets a cell that defines helpers beside an expensive result cache.
    defs = _definition_names(source)
    store_names = isempty(defs) ? memo_names : String[n for n in memo_names if !(Symbol(n) in defs)]
    # The decision record for this eval (see _MEMO_TRACE): filled in as the memo layer acts,
    # committed at every exit — `slate.memo_trace` reads it back.
    tr = Dict{String,Any}("srckey" => memo_key)
    if !isempty(memo_key) && _MEMO_OK
        p = _memo_key_parts(memo_key)
        tr["fullkey"] = p.fullkey; tr["src_digest"] = p.src_digest; tr["manifest_digest"] = p.manifest_digest
    end
    # `memo_force` (the ▶ play button): an explicit run request — never satisfy it from the cache.
    # The fresh result still stores below, replacing the entry.
    if !isempty(memo_key) && !memo_force
        # `memo_names` = the cell's declared writes; the restore needs them to reject an entry that
        # would define none of them (see `_memo_restore`).
        # A stored value of a type this cell defines decodes only once the type exists, so the cell's
        # type definitions run first. On a miss the cell runs anyway, and an unchanged struct
        # definition evaluates as a no-op.
        _replay_types!(_NS[], source, cid)
        w = _memo_restore(memo_key; unread = memo_unread, writes = store_names, trace = tr)
        # A restored cell is memoized WITHOUT running its source, so its cheap global side effects —
        # `using X` (a provider's imported names) and `set_theme!` (the ambient Makie theme) — are
        # replayed here so any downstream cell that later re-runs sees the right scope + theme. A
        # replay failure (env changed under us) distrusts the entry → fall through to a full
        # recompute rather than serve a half-scoped restore.
        # The stored wire's `binds` hold each control's value at STORE time, but the `@bind` replay
        # reconciles the value against the live registry. The hub copies the reported values and keys
        # the memo entries of the readers with them, so report the values the replay gave. Otherwise
        # the hub shows the stored value while the namespace holds another one, and a reader that runs
        # stores its output under the key of the wrong value.
        if w !== nothing
            sink = task_local_storage(_BIND_SINK_KEY, NamedTuple[])
            replayed = try; _replay_scaffold!(_NS[], source; cid = cid)
                       finally; delete!(task_local_storage(), _BIND_SINK_KEY); end
            if replayed
                @info "slate memo: restored (no recompute)" cell = cid
                tr["action"] = "restored"
                _trace_commit!(cid, tr)
                live = Dict(b.name => b for b in sink)
                binds = [get(live, b.name, b) for b in w.binds]
                _keep_last_run!(cid, memo_key, w)
                return merge(w, (binds = binds, memo = "restored"))   # tell the server this run came from the durable cache
            end
        end
    elseif !isempty(memo_key) && memo_force
        tr["miss"] = "explicit ▶ run (memo_force) — restore skipped, fresh result re-stores"
    end
    # A locked cell asked to restore and nothing else: with no entry it is not run at all, and the hub
    # holds it until its own ▶.
    if memo_restore_only
        tr["action"] = "held"
        tr["note"] = "locked — restore only, " * String(get(tr, "miss", "no stored result"))
        _trace_commit!(cid, tr)
        return merge(_empty_wire(), (memo = "absent",
                                     memo_why = String(get(tr, "miss", "no stored result"))))
    end
    local r
    try
        r = run_capture(_NS[], source, filename; capture = DemuxCapture(), slate_ctx = slate_ctx)
    catch e
        # Capture machinery itself threw (a worker/infra bug, NOT a normal cell error — those are
        # captured inside run_capture). Log it loudly and return an error wire so the cell shows the
        # failure and the worker keeps running, instead of the exception vanishing into the gate.
        @error "slate eval: capture machinery threw" cell = cid exception = (e, catch_backtrace())
        return merge(_empty_wire(), (; exception = "internal capture error: " * sprint(showerror, e)))
    end
    _keep_last_run!(cid, memo_key, r)
    if r.exception !== nothing
        @warn "slate eval: cell errored" cell = cid error = first(split(String(r.exception), '\n'))
    else
        @info "slate eval: ran cell" cell = cid ms = round(r.duration_ms; digits = 1)
    end
    isempty(r.overflow) ||
        @info "slate eval: output truncated for display — full result saved" cell = cid items = [(String(e.kind), Int(e.bytes)) for e in r.overflow]
    # Cache error-free runs that are expensive (over the threshold) — or explicitly `cache`-tagged
    # (memo_always: a pipeline stage persisted regardless of runtime; cheap untagged cells never pay
    # the serialize cost).
    if !isempty(memo_key) && r.exception === nothing &&
       (memo_always || (memo_threshold > 0 && r.duration_ms >= memo_threshold))
        if _memo_store(memo_key, store_names, r; unread = memo_unread, safe = memo_safe, trace = tr)
            @info "slate memo: cached" cell = cid ms = round(r.duration_ms; digits = 1)
            tr["action"] = "stored"; tr["ms"] = round(r.duration_ms; digits = 1)
            _trace_commit!(cid, tr)
            return merge(r, (memo = "stored",))
        end
        tr["action"] = "recomputed"                  # ran fine but the store itself failed (see store_fail)
    elseif isempty(memo_key)
        tr["action"] = "unkeyed"
        tr["note"] = "no memo key — cell not memoizable (markdown/using/binds/volatile) or memo off hub-side"
    elseif r.exception !== nothing
        tr["action"] = "recomputed"; tr["note"] = "cell errored — errors are never cached"
    else
        tr["action"] = "recomputed"
        tr["note"] = "below threshold ($(round(r.duration_ms; digits = 1))ms < $(memo_threshold)ms) and no `cache` tag"
    end
    tr["ms"] = round(r.duration_ms; digits = 1)
    _trace_commit!(cid, tr)
    # A cell that writes a live handle can't be cached (and shouldn't cross a region) — surface it as a
    # `handle` memo status (reusing the existing memo field) so the UI can nudge the `resource` tag; the
    # binding name/type live in the memo trace (`slate_memo_trace`). This is the author-time advisory.
    haskey(tr, "handle_hint") && return merge(r, (memo = "handle", memo_why = String(get(tr, "store_fail", ""))))
    # A keyed, expensive cell whose STORE failed for another reason (defines a notebook-local function,
    # an unserializable global, a manifest write error) — surface it as `uncacheable` WITH the reason so
    # the badge explains why it won't persist. `store_fail` is set only when a store was actually
    # attempted (keyed + over threshold), so an unkeyed / below-threshold cell never lands here.
    (haskey(tr, "store_fail") && !isempty(memo_key)) &&
        return merge(r, (memo = "uncacheable", memo_why = String(tr["store_fail"])))
    return r
end

# Publish one agent tool call for the hub to record as a cell. Same envelope as `slate_emit`
# (Serialization + base64) because the gate stream carries strings.
_publish_toolcall(p) = KaimonGate._publish_stream("slate_toolcall",
    Base64.base64encode(Serialization.serialize, p))

# The notebook's JS→Julia registry, read fresh on every call: a namespace reset replaces the module,
# so a captured reference would register the recorded panel's callback into a dead one.
_ns_handlers() = try
    Base.invokelatest(getglobal, _NS[], :__slate_handlers)
catch
    nothing
end

_wrap_tools_now() = watch_session_tools!(_publish_toolcall; handlers = _ns_handlers)

"Evaluate a cell's source in the warm namespace; return the wire-form capture. `filename` (a
kwarg — GateTool drops optional positionals) becomes the parse/backtrace location, `cell:<id>`.
`memo_*` (when set) enable durable caching: restore an expensive cell's result on a cold start, or
persist it after a run that exceeds `memo_threshold` ms."
function __slate_eval(source::String; filename::String = "string",
                     memo_key::String = "", memo_names::Vector{String} = String[],
                     memo_threshold::Float64 = 0.0, memo_force::Bool = false,
                     memo_always::Bool = false, memo_unread::Vector{String} = String[],
                     memo_safe::Vector{String} = String[], memo_restore_only::Bool = false,
                     ctx_region::String = "", ctx_notebook::String = "", ctx_docid::String = "",
                     ctx_regions::Vector{String} = String[],
                     ctx_attrs::Vector{String} = String[],
                     ctx_clusters::Vector{String} = String[],
                     run_id::String = "",
                     lane::String = "")   # read by `_route_request` before this runs; "ui" ⇒ the UI threads
    filename == "cell:__prewarm__" || (_HUB_SEEN[] = true)   # an eval is the hub attached, too
    # Register this eval's task under its run id, which is what the hub stops and what it asks about
    # (the server runs parallel cells as concurrent __slate_eval calls). An eval outside a run (a
    # namespace prime, a scratch eval) is registered under its file name instead.
    cid = replace(filename, r"^cell:" => "")
    rid = isempty(run_id) ? cid : run_id
    lock(_CANCEL_LOCK) do; _RUNNING_TASKS[rid] = current_task(); _RUN_CELLS[rid] = cid; end
    # Rebuild the Slate execution context from the hub's `ctx_*` args, adding this worker's own
    # `slate_emit` (which PUBs on the gate stream) — cell code reads it via `slate_context()`.
    ctx = _build_slate_ctx(_NS[], ctx_notebook, ctx_region, ctx_regions, ctx_attrs, ctx_clusters,
                           ctx_docid)
    try
        return task_local_storage(:slate_run_id, rid) do
            _eval_one(source, filename, memo_key, memo_names, memo_threshold, memo_force,
                      memo_always, memo_unread, memo_safe; memo_restore_only, slate_ctx = ctx)
        end
    finally
        lock(_CANCEL_LOCK) do
            _RUNNING_TASKS[rid] === current_task() && (delete!(_RUNNING_TASKS, rid); delete!(_RUN_CELLS, rid))
        end
        # A cell that loaded a package registers ITS gate tools during this eval (a model package's
        # `using` is how they arrive), so the wrap runs after every cell rather than once at boot.
        # Idempotent and cheap: a no-op once every tool is wrapped.
        try; _wrap_tools_now(); catch; end
    end
end

# Evaluations in flight: run id → its task, and run id → the cell it evaluates, so `__slate_cancel_cells`
# can stop a run and telemetry can say which cells are busy. Guarded by a lock (mutated from each eval's
# task and read by the cancel handler and the telemetry loop).
const _CANCEL_LOCK = ReentrantLock()
const _RUNNING_TASKS = Dict{String,Task}()
const _RUN_CELLS = Dict{String,String}()
# The running cells' tasks, for the profiler to tell another cell's samples from the profiled one's.
_running_task_ids() = lock(_CANCEL_LOCK) do; UInt[UInt(pointer_from_objref(t)) for t in values(_RUNNING_TASKS)]; end
const _WARM_STATUS = Ref{String}("")     # pool worker's preload/precompile progress → telemetry → pool UI
const _LAST_HUB_REQ = Ref(time())        # wall time of the last hub heartbeat (__slate_running) — the spin-guard's orphan signal
const _LAST_EVAL_AT = Ref(time_ns())     # MONOTONIC: reported as an instant, mapped into hub time by ClockTrack
# The wire-form of a cell that produced nothing (callers fill in why).
_empty_wire() = (stdout = "", mime = Tuple{String,Vector{UInt8}}[], echarts = Any[], tables = Any[],
                 binds = NamedTuple[], value_repr = "", exception = nothing,
                 backtrace = nothing, duration_ms = 0.0, trace = Any[], stderr = "",
                 overflow = NamedTuple[], animations = Any[])

# Stop every running cell (a worker about to be torn down). Julia cannot interrupt a task running on
# another thread, so each run is asked to stop (`request_stop!`: it ends at its next checkpoint,
# progress report or log record) and is interrupted if it is waiting (`interrupt_when_parked!`). An
# interrupted cell's `run_capture` catches the exception and returns an error wire, and the WARM
# NAMESPACE is preserved. Returns how many runs were asked.
__slate_cancel(; run_id::String = "") = _stop_runs!(nothing)

"Stop ONLY the named runs (the Stop button, and superseded-edit preemption). `ids` are run ids; unknown
or finished ones are no-ops. Returns how many of them were running. (`ids` is a KEYWORD arg — see
`__slate_macroexpand`'s raw-Dict caveat.)"
__slate_cancel_cells(; ids::Vector = Any[]) = _stop_runs!(String[String(i) for i in ids])

# `ids` nothing: every run.
function _stop_runs!(ids)
    running = lock(_CANCEL_LOCK) do
        [(id, t, get(_RUN_CELLS, id, id)) for (id, t) in _RUNNING_TASKS if !istaskdone(t) && (ids === nothing || id in ids)]
    end
    n = request_stop!([r[1] for r in running])
    foreach(r -> interrupt_when_parked!(r[2]), running)
    @info "slate cancel: asked cells to stop" count = n cells = join((r[3] for r in running), ",")
    return max(n, length(running))
end

"Apply a browser `@bind` value change: coerce against the widget, update the registry,
and assign the global — via the namespace's injected `__slate_set_bind`. Returns the
coerced value."
function __slate_set_bind(name::String, value)
    # invokelatest must span the `getfield` too — the injected `__slate_set_bind` is bound in a newer
    # world than this method, so reading it eagerly (outside invokelatest) trips Julia 1.12's binding
    # world-age warning. The closure runs the whole access at the latest world.
    ns = _NS[]
    return Base.invokelatest(() -> getfield(ns, :__slate_set_bind)(Symbol(name), value))
end

# JS→Julia CALL — the `window.slateCall` counterpart to `slate_emit`'s one-way push. Look up the
# handler a cell registered with `slate_on(channel, …)` in the LIVE namespace and invoke it with the
# caller's (already-decoded) args. Dispatched off the page WebSocket over the gate's REQ/REP, so it
# rides the interactive path and stays responsive even while a compute batch runs. Returns
# `(; ok, value)` (the hub JSON-encodes `value` for the socket) or `(; ok=false, error)` — a missing
# channel or a throwing handler is a clean error, never a hang. `caller` is the person whose page
# called and `people` who is in the notebook, as the hub knows them (`slate_caller`, `slate_people`).
function __slate_call(channel::String, args; call_id::String = "", caller = nothing, people = nothing)
    # A 2-arg handler `(args, progress) -> …` gets a `progress` closure: it streams a frame on the reserved
    # `__slate_call_progress` emit channel carrying THIS call's id, which the browser routes to the call's
    # onProgress (no user-visible token). Reuses the slate_emit transport (publish → poller → WS).
    progress = isempty(call_id) ? (p -> nothing) :
        (p -> (try
            KaimonGate._publish_stream("slate_emit", "__slate_call_progress\x1f" *
                Base64.base64encode(Serialization.serialize, (id = call_id, data = p)))
        catch; end; nothing))
    r = _call_slate_handler(_NS[], channel, args, progress; caller, people)   # a browser call is main-side: no region
    return r.ok ? (; ok = true, value = r.value) : (; ok = false, error = r.error)
end

"Discard the namespace (full rebuild). Fire the outgoing namespace's per-cell cleanups first so a live
resource it holds (a Bonito `Session`) is released rather than orphaned in the discarded module."
__slate_reset() = (@info "slate: namespace reset (fresh rebuild)"; _run_all_cleanups!(_NS[]); _set_ns!(_new_ns()); true)

"Run the given cells' `slate_on_cleanup` callbacks in the warm namespace — deleted-cell teardown, driven
by the server (`run_cleanups!` → this) when `update_source!` detects removed cells. Unknown ids no-op."
function __slate_cleanup_cells(; ids::Vector = Any[])
    reg = isdefined(_NS[], :__slate_cleanups) ? getfield(_NS[], :__slate_cleanups) : nothing
    reg === nothing && return 0
    n = 0
    for id in ids
        haskey(reg, String(id)) && (n += 1)
        _run_cell_cleanups!(reg, String(id))
    end
    n > 0 && @info "slate: ran cleanups for deleted cells" count = n
    return n
end

"Take back what no cell defines any more: delete the methods the removed `cells` defined, and remove the
global `names` no cell writes now (`forget!` on the hub). Returns the names actually removed."
function __slate_forget(; cells::Vector = Any[], names::Vector = Any[])
    m = _NS[]
    nm = 0
    for id in cells
        nm += _forget_cell!(m, String(id))
    end
    gone = _unbind_globals!(m, Symbol[Symbol(n) for n in names])
    (nm > 0 || !isempty(gone)) && @info "slate: removed deleted definitions" methods = nm globals = gone
    return String[String(g) for g in gone]
end

"Encode the namespace global `name` into this worker's content-addressed store and return its
address — `(; hash, codec, bytes)` (or `(; error)`). One half of cross-kernel value transport
(region runner): the hub moves the blob to the other worker's CAS over the data channel (or the
filesystem, when that worker is local) and calls `__slate_bind_blob` there. Codec-picked like
the memo store (arrow/raw/jls), so a DataFrame crosses as mmap-ready Arrow IPC."
function __slate_blob_of(name::String; cellkey::String = "", host::String = "")
    _MEMO_OK || return (; error = "memo/blob layer disabled on this worker")
    m = _NS[]
    s = Symbol(name)
    if !Base.invokelatest(isdefined, m, s)
        # The live global is gone — this worker was SWAPPED (fresh namespace) after the value was produced,
        # yet the producing cell's result is durable in the memo store. Restore it from there so the
        # cross-region transfer succeeds instead of erroring "no global named". The hub supplies the
        # producing cell's `cellkey` (the worker's own name→cell index doesn't survive the swap that caused
        # this). A non-memoized producer has no entry to restore → the cell must re-run on its side first.
        restored = !isempty(cellkey) &&
                   (try; _memo_restore(cellkey; writes = [name]) !== nothing; catch; false; end)
        m = _NS[]
        (restored && Base.invokelatest(isdefined, m, s)) || return (; error = "no global named '$name'" *
            (isempty(cellkey) ? "" : " (absent from the live namespace and no memo entry restores it — its cell must re-run on its side)"))
    end
    v = Base.invokelatest(getglobal, m, s)
    # A dataset over this machine's files is read from elsewhere over ssh through `host`, the host the
    # hub reaches this worker's files by. Its bytes stay here.
    (!isempty(host) && isdefined(@__MODULE__, :Sweep) && v isa Sweep.Dataset) && (v = Sweep.relocate(v, host))
    codec = try; _codec_pick(v); catch; "jls"; end
    h, n = try
        try
            MemoStore.put_blob(io -> _codec_encode(io, codec, v), _memo_dir())
        catch
            codec == "jls" && rethrow()
            codec = "jls"
            MemoStore.put_blob(io -> _codec_encode(io, "jls", v), _memo_dir())
        end
    catch e
        return (; error = "'$name' won't serialize: " * first(sprint(showerror, e), 160))
    end
    return (; hash = h, codec = codec, bytes = n)
end

"Decode the CAS blob `hash` (already present in THIS worker's store) with `codec` and assign it
to the namespace global `name` — the other half of cross-kernel value transport. `zc=true`
allows a zero-copy (mmap/arrow-view) materialization when the graph proved nothing mutates it."
function __slate_bind_blob(name::String, hash::String, codec::String; zc::Bool = false)
    _MEMO_OK || return (; error = "memo/blob layer disabled on this worker")
    p = MemoStore.blob_path(_memo_dir(), hash)
    isfile(p) || return (; error = "blob $hash not in this worker's store")
    v = try
        _codec_decode(codec, p, zc)
    catch e
        return (; error = "decode failed ($codec): " * first(sprint(showerror, e), 160))
    end
    s = Symbol(name)
    try
        Core.eval(_NS[], :($s = $v))
    catch e
        return (; error = "assign failed: " * first(sprint(showerror, e), 160))
    end
    return (; ok = true)
end

# ── Direct worker→worker blob transport (the brokered mesh — blobchannel.jl + WORKER_CHANNEL_SPIKE.md) ──
# The star path moves a cross-region value A→hub→B (`transfer_binding!` relays through the hub's CAS).
# These four tools let the HUB instead BROKER a direct A→B pull: it reads B's client key, authorises it
# on A's blob channel (`authorize_client!`), hands B A's data endpoint, and B pulls the blob straight
# from A into its own CAS — one leg, no hub relay. The hub drives each step via `_tool`; a worker never
# initiates on its own. Generic transport — no notebook/graph specifics.

"This worker's CURVE client PUBLIC key (Z85) — the hub reads it to authorise this worker as a puller on
a peer's blob channel. Public key only; the secret never leaves the process."
function __slate_client_key()
    try
        pub, _ = KaimonGate._load_or_create_client_keypair()
        return (; key = pub)
    catch e
        return (; error = "no client keypair: " * first(sprint(showerror, e), 120))
    end
end

"This worker's blob-channel CURVE server PUBLIC key (Z85) — the hub reads it to connect as a CURVE client
(pinning us as the server). The blob channel is ALWAYS CURVE (PEER_TUNNEL_PLAN §2); on a CURVE gate this
is the gate's server key, and on a plaintext-gate (`:tunnel`) worker it's the persisted `server.key`'s
public half (the same key the blob server binds with). Public key only; the secret never leaves the
process. Symmetric with `__slate_client_key`."
function __slate_server_key()
    try
        pub = KaimonGate._curve_server_public()
        isempty(pub) && ((pub, _) = KaimonGate._load_or_create_server_keypair())
        return (; key = pub)
    catch e
        return (; error = "no server keypair: " * first(sprint(showerror, e), 120))
    end
end

"The id this worker's hub gave it at its spawn: the hub checks it reached the worker it spawned."
__slate_spawn_id() = (; id = String(get(ENV, "KAIMONSLATE_SPAWN_ID", "")))

"The two auxiliary ports THIS worker bound, so the hub owns only the gate port (its first-contact anchor)
and LEARNS the rest over the gate — no `gate+1`/`gate+2` assumption (PEER_TUNNEL_PLAN §2). `stream` is the
telemetry/output PUB port (hub-assigned today); `blob` is the data-channel port, which a `:tunnel` worker
picks as a VERIFIED-FREE port (never `gate+2`) so a co-tenant holding `gate+2` on a shared host can't stall
it. `blob = 0` until the (boot-deferred) blob server has bound. Never throws."
function __slate_ports()
    _HUB_SEEN[] = true   # the hub asks this as soon as it has attached
    e = _EMIT[]
    return (; stream = _STREAM_PORT[], blob = _BLOB_DATA_PORT[],
              emit = e === nothing ? "" : e.data_endpoint,
              emit_credit = e === nothing ? "" : e.credit_endpoint,
              emit_secret = e === nothing ? "" : _EMIT_SECRET[])
end

# Set when the hub first asks for the ports, which it does as soon as its handshake is through. The
# heavy compiles of a worker's start wait for it, so the handshake never competes with them; a worker
# nothing attaches to (a warm one) starts them after a while all the same.
const _HUB_SEEN = Threads.Atomic{Bool}(false)
_after_hub_attached(timeout::Real = 15.0) = timedwait(() -> _HUB_SEEN[], timeout; pollint = 0.1)

"Authorise `pubkey` (a peer worker's Z85 client public key) on THIS worker's BLOB-channel allow-list so
it may connect to this worker's blob server — blob-pull rights ONLY, never the control gate (the blob
channel has its own ZAP handler + allow-file; PEER_TUNNEL_PLAN §2). Hub-brokered; takes effect on the
peer's next handshake (the handler re-reads the list per handshake). Returns (; status) — \"added\"/\"already\"."
function __slate_authorize_client(pubkey::String)
    try
        return (; status = String(_authorize_blob_client!(pubkey)))
    catch e
        return (; error = first(sprint(showerror, e), 140))
    end
end

include(joinpath(@__DIR__, "plaindata.jl"))   # values between people's workers, as data only

# ── Other people's hubs (gate protocol v3) ───────────────────────────────────────────────────────
# Besides its own hub, this worker's gate may admit the hubs of the others writing the notebook with
# its owner. Which keys are whose, and what each may ask, is the owner's hub's to say, through
# `__slate_peer_policy` (protocol v2, so only the owner's hub can call it). A peer's messages reach
# `_peer_request` as TOML text, never deserialized: a verb and its fields, answered with TOML.

const _PEER_LOCK = ReentrantLock()
"Who's who among peers' hubs (key Z85 → peer id) and what each may run (peer id → `(; always, hashes, once)`)."
const _PEER_POLICY = Ref((; keys = Dict{String,String}(), allow = Dict{String,NamedTuple}()))
"One-time allowances used here, by id: a policy pushed again never makes one usable twice."
const _PEER_SPENT = Set{String}()

_peer_of_key(z85::String) = lock(() -> get(_PEER_POLICY[].keys, z85, nothing), _PEER_LOCK)

"""
Set the whole peer policy from TOML text. `[keys]` maps each Z85 key to its peer id, and
`[allow.<peer id>]` says what that peer may run: `always = true` anything; `hashes`, any code whose
SHA-256 is listed; `once`, a list of `{ id, hash }`, that code one time each. An empty policy admits
no one. Returns `(; peers)`.
"""
function __slate_peer_policy(policy::String)
    p = Pkg.TOML.parse(policy)
    k = Dict{String,String}(String(z) => String(id) for (z, id) in get(p, "keys", Dict()))
    a = Dict{String,NamedTuple}()
    for (id, v) in get(p, "allow", Dict())
        v isa AbstractDict || continue
        once = [(; id = String(get(o, "id", "")), hash = String(get(o, "hash", ""))) for o in get(v, "once", Any[]) if o isa AbstractDict]
        a[String(id)] = (; always = get(v, "always", false) === true, hashes = Set{String}(String.(get(v, "hashes", String[]))),
                          once = filter(o -> !isempty(o.id), once))
    end
    lock(() -> (_PEER_POLICY[] = (; keys = k, allow = a)), _PEER_LOCK)
    return (; peers = length(k))
end

_peer_reply(d::AbstractDict) = sprint(Pkg.TOML.print, d)

"Answer one message from peer `peer` (its text; see `KaimonGate.set_peer_handler!`)."
function _peer_request(peer::String, text::String)
    req = try
        Pkg.TOML.parse(text)
    catch
        return _peer_reply(Dict("error" => "A request is TOML: a verb and its fields"))
    end
    admitted = lock(() -> peer in values(_PEER_POLICY[].keys), _PEER_LOCK)
    admitted || return _peer_reply(Dict("error" => "Not admitted"))
    verb = get(req, "verb", "")
    verb == "hello" && return _peer_reply(Dict("peer" => peer, "verbs" => ["hello", "run", "stage", "give", "give_chunk"]))
    verb == "run" && return _peer_reply(_peer_run(peer, req))
    verb == "stage" && return _peer_reply(_peer_stage(peer, req))
    verb == "give" && return _peer_reply(_peer_give(peer, req))
    verb == "give_chunk" && return _peer_reply(_peer_give_chunk(peer, req))
    return _peer_reply(Dict("error" => "No verb $(repr(verb)) for a peer"))
end

# ── Values between people's workers ──────────────────────────────────────────────────────────────
# A run a peer asks for may come with values made elsewhere, sent ahead (`stage`) and bound before its
# code runs; a peer may read back (`give`) a value its own runs made here, while it is still that value.
# Values travel as plain data (plaindata.jl): never through the deserializer.

"What a peer may send ahead of its runs, in all, at once."
const PEER_STAGE_MAX = 2^31
"How much of a value one request carries, either way."
const PEER_CHUNK = 2^20
# By peer: values sent ahead of a run, by id (`(; buf, total, sha, at)`).
const _PEER_STAGED = Dict{String,Dict{String,Any}}()
# By peer's key (its id changes when the policy does): the values its runs made here, name → the
# value's objectid as the run left it.
const _PEER_MADE = Dict{String,Dict{Symbol,UInt}}()

"The key of peer `peer` (an id the policy gave it), or `\"\"`."
_peer_key(peer::String) = lock(() -> something(findfirst(==(peer), _PEER_POLICY[].keys), ""), _PEER_LOCK)
# By peer: values being read back, by id.
const _PEER_GIVING = Dict{String,Dict{String,Vector{UInt8}}}()

_peer_allowed_any(peer) = lock(() -> haskey(_PEER_POLICY[].allow, peer), _PEER_LOCK)

function _peer_stage(peer::String, req::AbstractDict)
    _peer_allowed_any(peer) || return Dict("error" => "Nothing is allowed you here")
    id, off = first(String(get(req, "stage", "")), 64), Int(get(req, "offset", 0))
    total, sha = Int(get(req, "total", 0)), String(get(req, "sha", ""))
    isempty(id) && return Dict("error" => "A value sent ahead has an id")
    data = try Base64.base64decode(String(get(req, "data", ""))) catch; return Dict("error" => "Its data is not base64") end
    lock(_PEER_LOCK) do
        mine = get!(Dict{String,Any}, _PEER_STAGED, peer)
        # Values sent ahead and never run with are dropped after a while.
        filter!(((_, s),) -> time() - s.at < 3600, mine)
        s = get(mine, id, nothing)
        if s === nothing
            off == 0 || return Dict("error" => "A value sent ahead starts at its beginning")
            sum((x.total for x in values(mine)); init = 0) + total <= PEER_STAGE_MAX ||
                return Dict("error" => "More is sent ahead than this worker takes at once")
            s = mine[id] = (; buf = IOBuffer(), total, sha, at = time())
        end
        position(s.buf) == off || return Dict("error" => "Out of order: expected offset $(position(s.buf))")
        position(s.buf) + length(data) <= s.total || return Dict("error" => "More than the value's size")
        write(s.buf, data)
        return Dict("received" => position(s.buf))
    end
end

# The values sent ahead that run `req` names (`inputs`, each `{ name, stage }`), decoded: name → value.
function _peer_inputs(peer::String, req::AbstractDict)
    ins = get(req, "inputs", Any[])
    isempty(ins) && return Pair{Symbol,Any}[]
    out = Pair{Symbol,Any}[]
    for x in ins
        x isa AbstractDict || continue
        name, id = String(get(x, "name", "")), String(get(x, "stage", ""))
        Base.isidentifier(name) || error("$(repr(name)) is not a name")
        s = lock(() -> pop!(get(_PEER_STAGED, peer, Dict{String,Any}()), id, nothing), _PEER_LOCK)
        s === nothing && error("The value of $name was not sent ahead")
        bytes = take!(s.buf)
        length(bytes) == s.total || error("The value of $name arrived in part")
        bytes2hex(SHA.sha256(bytes)) == s.sha || error("The value of $name is not what was sent")
        push!(out, Symbol(name) => PlainData.decode(bytes))
    end
    return out
end

# The identity of each global the notebook's namespace holds now, to tell what a run changed. In the
# latest world: a run that just defined a global is newer than the code asking.
function _ns_ids(m::Module)
    ids = Dict{Symbol,UInt}()
    for n in Base.invokelatest(names, m; all = true)
        Base.invokelatest(isdefined, m, n) || continue
        ids[n] = objectid(Base.invokelatest(getglobal, m, n))
    end
    return ids
end

function _peer_give(peer::String, req::AbstractDict)
    name = String(get(req, "name", ""))
    s = Symbol(name)
    m = _NS[]
    made = lock(() -> get(get(_PEER_MADE, _peer_key(peer), Dict{Symbol,UInt}()), s, nothing), _PEER_LOCK)
    ok = made !== nothing && Base.invokelatest(isdefined, m, s) && objectid(Base.invokelatest(getglobal, m, s)) == made
    ok || return Dict("error" => "$name here is not a value your runs made")
    bytes = try
        PlainData.encode(Base.invokelatest(getglobal, m, s))
    catch e
        return Dict("error" => sprint(showerror, e))
    end
    id = bytes2hex(rand(UInt8, 8))
    lock(() -> (get!(Dict{String,Vector{UInt8}}, _PEER_GIVING, peer)[id] = bytes), _PEER_LOCK)
    return Dict("id" => id, "bytes" => length(bytes), "sha" => bytes2hex(SHA.sha256(bytes)))
end

function _peer_give_chunk(peer::String, req::AbstractDict)
    id, off = String(get(req, "id", "")), Int(get(req, "offset", 0))
    bytes = lock(() -> get(get(_PEER_GIVING, peer, Dict{String,Vector{UInt8}}()), id, nothing), _PEER_LOCK)
    bytes === nothing && return Dict("error" => "No value is being read as $id")
    0 <= off <= length(bytes) || return Dict("error" => "Past the value's end")
    last = min(length(bytes), off + PEER_CHUNK)
    last == length(bytes) && lock(() -> delete!(_PEER_GIVING[peer], id), _PEER_LOCK)
    return Dict("data" => Base64.base64encode(view(bytes, off+1:last)), "end" => last)
end

"""
    __slate_plain_of(name) -> NamedTuple

The namespace global `name` as plain data (plaindata.jl), to be sent to another person's worker:
`(; data)`, or `(; error)` when it is not a value plain data holds.
"""
function __slate_plain_of(name::String)
    m, s = _NS[], Symbol(name)
    Base.invokelatest(isdefined, m, s) || return (; error = "no global named '$name'")
    try
        return (; data = PlainData.encode(Base.invokelatest(getglobal, m, s)))
    catch e
        return (; error = sprint(showerror, e))
    end
end

"""
    __slate_bind_plain(name, data) -> NamedTuple

Decode `data`, a value another person's worker sent as plain data, and assign it to the namespace
global `name`: `(; ok)` or `(; error)`.
"""
function __slate_bind_plain(name::String, data::Vector{UInt8})
    Base.isidentifier(name) || return (; error = "$(repr(name)) is not a name")
    v = try
        PlainData.decode(data)
    catch e
        return (; error = sprint(showerror, e))
    end
    s = Symbol(name)
    Core.eval(_NS[], :($s = $v))
    return (; ok = true)
end

"""
    _peer_may_run!(peer, hash) -> Union{Nothing,String}

Whether peer `peer` may run code whose SHA-256 is `hash`: `nothing` when it may (a one-time
allowance for it is used up now), else why not.
"""
function _peer_may_run!(peer::String, hash::String)
    lock(_PEER_LOCK) do
        a = get(_PEER_POLICY[].allow, peer, nothing)
        a === nothing && return "Nothing is allowed you here"
        (a.always || hash in a.hashes) && return nothing
        i = findfirst(o -> o.hash == hash && !(o.id in _PEER_SPENT), a.once)
        i === nothing && return "This code is not allowed you here: ask for it to be"
        push!(_PEER_SPENT, a.once[i].id)
        return nothing
    end
end

"""
The last run a peer made here of each cell (its label), for the owner's hub: the code's hash, and the
run's output as this worker's own runs give it (`nothing` while it runs). The run computed into this
notebook's namespace, so the owner's notebook takes its result (see `__slate_peer_ran`).
"""
const _PEER_RAN = Dict{String,NamedTuple}()

"""
    __slate_peer_ran(label, hash) -> NamedTuple

The owner's hub asks after a peer's run of cell `label` with code `hash`: `(; state = "none")`,
`"running"`, or `"done"` with `wire`, its output (as `__slate_eval` returns it), taken once.
"""
function __slate_peer_ran(label::String, hash::String)
    lock(_PEER_LOCK) do
        r = get(_PEER_RAN, label, nothing)
        (r === nothing || r.hash != hash) && return (; state = "none")
        r.wire === nothing && return (; state = "running")
        delete!(_PEER_RAN, label)
        return (; state = "done", wire = r.wire)
    end
end

"""
    _peer_run(peer, req) -> Dict

Run code for peer `peer`: `req["source"]`, whose SHA-256 must be `req["hash"]`, when this worker's
hub has allowed it that code (see `__slate_peer_policy`); `req["label"]` names it in tracebacks.
The answer is the run's output: stdout and stderr, the value's text, its displays (MIME type and
base64 data), its charts and tables (each spec as JSON), any exception and the duration.
"""
function _peer_run(peer::String, req::AbstractDict)
    source, hash = String(get(req, "source", "")), String(get(req, "hash", ""))
    label = first(String(get(req, "label", "")), 80)
    bytes2hex(SHA.sha256(source)) == hash || return Dict("error" => "The code is not the code its hash names")
    why = _peer_may_run!(peer, hash)
    why === nothing || return Dict("error" => why, "hash" => hash)
    # The values it reads that were made elsewhere, sent ahead: bound only now, for a run allowed.
    inputs = try
        _peer_inputs(peer, req)
    catch e
        return Dict("error" => sprint(showerror, e), "hash" => hash)
    end
    for (s, v) in inputs
        Core.eval(_NS[], :($s = $v))
    end
    isempty(label) || lock(() -> (_PEER_RAN[label] = (; hash, at = time(), wire = nothing)), _PEER_LOCK)
    before = _ns_ids(_NS[])
    w = __slate_eval(source; filename = "peer:" * peer * (isempty(label) ? "" : ":" * label), run_id = "peer:" * peer * ":" * first(hash, 12))
    isempty(label) || lock(() -> (_PEER_RAN[label] = (; hash, at = time(), wire = w)), _PEER_LOCK)
    # What the run made here is the peer's to read back (`_peer_give`): the names its code assigns, and
    # any other global it changed. An assigned value equal to the one before is still the run's: an
    # immutable value's identity is its content.
    after = _ns_ids(_NS[])
    b = _expanded_bindings_of(ExpressionExplorer, _expand_cell_statements(_NS[], source))
    assigned = b === nothing ? Symbol[] : collect(Symbol, b[2])
    key = _peer_key(peer)
    lock(_PEER_LOCK) do
        made = get!(Dict{Symbol,UInt}, _PEER_MADE, key)
        for (n, id) in after
            (n in assigned || get(before, n, nothing) != id) && (made[n] = id)
        end
    end
    return Dict{String,Any}(
        "hash" => hash, "stdout" => String(w.stdout), "stderr" => String(w.stderr),
        "value" => String(w.value_repr), "duration_ms" => Float64(w.duration_ms),
        "exception" => w.exception === nothing ? "" : first(String(w.exception), 4000),
        "displays" => [Dict("mime" => String(m), "data" => Base64.base64encode(d)) for (m, d) in w.mime],
        "echarts" => [_slate_json(o) for o in w.echarts],
        "tables" => [_slate_json(t) for t in w.tables])
end

# Install the peer hooks on a KaimonGate that has them (protocol v3); an older one admits no peers.
function _install_peer_hooks!()
    isdefined(KaimonGate, :set_peer_keys!) || return false
    KaimonGate.set_peer_keys!(_peer_of_key)
    KaimonGate.set_peer_handler!(_peer_request)
    return true
end

"Revoke a previously-authorised peer client `pubkey` from THIS worker's blob-channel allow-list
(post-transfer cleanup). Returns (; status) — \"removed\"/\"absent\"."
function __slate_revoke_client(pubkey::String)
    try
        return (; status = String(_revoke_blob_client!(pubkey)))
    catch e
        return (; error = first(sprint(showerror, e), 140))
    end
end

# Peer-pull tuning for potentially-SLOW links (cross-cloud direct, or the ssh bridge). The default 8 MB
# chunk × 20 s recv timeout fails below ~400 KB/s — a real cross-cloud rate. A smaller chunk bounds the
# time each REQ/REP round-trip needs (so a thin link doesn't blow the recv timeout AND progress is visible
# more often), and a generous per-chunk timeout tolerates a slow-but-progressing transfer. Env-overridable.
_peer_pull_chunk()      = max(65_536, round(Int, 2^20 * something(tryparse(Float64, get(ENV, "KAIMONSLATE_BLOB_PULL_CHUNK_MB", "")), 4.0)))
_peer_pull_timeout_ms() = round(Int, 1000 * something(tryparse(Float64, get(ENV, "KAIMONSLATE_BLOB_PULL_TIMEOUT_S", "")), 120.0))
# Max time a pull may make NO progress before failing fast (vs. burning the whole pull timeout on a wedged
# link — e.g. an ssh forward stuck on a since-changed grant). Generous enough for one slow chunk to land;
# a failure drops the forward so the next attempt relaunches clean. Env-overridable.
_peer_pull_stall_ms()   = round(Int, 1000 * something(tryparse(Float64, get(ENV, "KAIMONSLATE_BLOB_PULL_STALL_S", "")), 20.0))

# The CURVE `configure!` hook for a client-side blob pull: presents this worker's client keypair when
# `server_key` is non-empty (the hub must have authorised it on the peer), or `nothing` for plaintext.
_curve_client_configure(server_key) = isempty(server_key) ? nothing : function (sock)
    cpub, csec = KaimonGate._load_or_create_client_keypair()
    KaimonGate.make_curve_client!(sock, server_key, cpub, csec)
end

"PULL the content-addressed blob `hash` DIRECTLY from a peer worker's blob server at `ip:port` into THIS
worker's CAS (the direct-transport data leg). CURVE is used when `server_key` is non-empty — this worker
presents its client keypair, which the hub must have authorised on the peer (`__slate_authorize_client`).
Streams, sha-verifies, atomic-lands; an already-present blob returns 0. Returns (; bytes) or (; error)."
function __slate_pull_blob(ip::String, port::Int, server_key::String, hash::String; on_progress = nothing)
    _MEMO_OK || return (; error = "memo/blob layer disabled on this worker")
    configure! = _curve_client_configure(server_key)
    try
        moved = pull_blob_into!(KaimonGate.ZMQ, ip, port, _memo_dir(), hash; configure! = configure!,
                                chunk = _peer_pull_chunk(), timeout_ms = _peer_pull_timeout_ms(),
                                stall_ms = _peer_pull_stall_ms(), on_progress = on_progress)
        return (; bytes = moved)
    catch e
        return (; error = first(sprint(showerror, e), 200))
    end
end

"Bounded NETWORK reachability probe: can THIS worker open a TCP connection to a peer's blob port at
`ip:port`? TCP-level ONLY — NOT the CURVE handshake, which needs this worker authorised on the peer's
blob channel (that happens inside the pull); routing just needs to know the network path exists
(PEER_TUNNEL_PLAN §3). Only the PULLER can test B→A, so the hub asks it here to choose direct-CURVE vs
the SSH bridge. A non-routable peer DROPS the SYN, so a timed-out connect is ABANDONED rather than
sitting on the ~75s OS TCP timeout. Never throws. Returns (; reachable::Bool, rtt_ms)."
function __slate_probe_peer(ip::String, port::Int)
    result = Threads.Atomic{Int}(0)              # 0 pending · 1 open · 2 refused/error
    t0 = time()
    _spawn_infra() do
        r = try
            s = Sockets.connect(ip, port); close(s); 1
        catch
            2
        end
        Threads.atomic_cas!(result, 0, r)
    end
    while result[] == 0 && time() - t0 < 3.0      # abandon a SYN-dropped connect at 3s
        sleep(0.03)
    end
    reachable = result[] == 1
    return (; reachable = reachable, rtt_ms = reachable ? round((time() - t0) * 1000; digits = 1) : -1.0)
end

# An OS-assigned free local TCP port (bind :0, read it, release) — the local end of a worker-local ssh
# forward. Small race window between release and the ssh -L bind; acceptable for a short-lived pull.
function _free_local_port()
    srv = Sockets.listen(Sockets.localhost, 0)
    p = Int(Sockets.getsockname(srv)[2])
    close(srv)
    return p
end

# A local TCP connect probe — is `127.0.0.1:port` accepting? Used to confirm an ssh forward's local end
# is live before pulling (and before reusing a pooled one).
_port_open(port::Int) = (try; s = Sockets.connect("127.0.0.1", port); close(s); true; catch; false; end)

# ── Standing ssh-forward pool (peer-transfer overhead cut) ─────────────────────────────────────────
# Launching an `ssh -N -L` forward costs an SSH connect + handshake (~0.3-0.5s, up to a 5s worst case) —
# the dominant per-pull overhead when a region pulls the SAME peer repeatedly (small/rapid transfers).
# So keep the forward STANDING, keyed by (ssh_target, blob_port), and reuse it across pulls; relaunch
# only when it died (source reaped / link dropped). `busy` guards a forward from the idle reaper mid-pull
# (a slow transfer can outlast the idle window); the reaper releases idle forwards so a pair that stops
# transferring doesn't hold an SSH connection open forever. Serial with the transfer executor (one puller
# at a time), so the lock is uncontended — held across a launch (≤5s) only blocks the background reaper.
mutable struct _SshFwd
    proc::Base.Process
    lport::Int
    last::Float64        # last-use wall time (idle reaping)
    busy::Bool           # a pull is using it right now — never reap
end
const _SSH_FWDS = Dict{Tuple{String,Int},_SshFwd}()
const _SSH_FWD_LOCK = ReentrantLock()
# Keys with a launch in flight. The ≤5s forward come-up poll runs OFF `_SSH_FWD_LOCK` (so a pull to
# another target, the idle-reaper, and shutdown teardown never stall behind it); a second caller for
# the SAME key waits on the condition rather than launching a duplicate forward.
const _SSH_FWD_COND = Threads.Condition(_SSH_FWD_LOCK)
const _SSH_FWD_LAUNCHING = Set{Tuple{String,Int}}()
_ssh_fwd_idle_s() = something(tryparse(Float64, get(ENV, "KAIMONSLATE_SSH_FWD_IDLE_S", "")), 90.0)

# Get (or launch) the standing forward for (ssh_target → 127.0.0.1:blob_port) and MARK it busy. Returns
# (; lport, err): lport>0 and empty err on success. The caller MUST `_ssh_fwd_release!` when done.
function _ensure_ssh_fwd(ssh_target::String, key_path::String, known_hosts::String, blob_port::Int)
    key = (ssh_target, blob_port)
    # Phase 1 (locked): reuse a live forward, or CLAIM the launch for this key. A concurrent caller for
    # the same key blocks on the condition until the claimant publishes, then re-checks (no duplicate launch).
    claimed = lock(_SSH_FWD_COND) do
        while true
            f = get(_SSH_FWDS, key, nothing)
            if f !== nothing
                if !process_exited(f.proc) && _port_open(f.lport)
                    f.busy = true; f.last = time()         # reuse — the whole point
                    return (; lport = f.lport, err = "")
                end
                try; kill(f.proc); catch; end              # dead/stale forward — drop and relaunch
                delete!(_SSH_FWDS, key)
            end
            key in _SSH_FWD_LAUNCHING || break             # nobody launching this key → we claim it
            wait(_SSH_FWD_COND)                            # someone is; wait (releases the lock), then re-check
        end
        push!(_SSH_FWD_LAUNCHING, key)
        return nothing                                     # sentinel: WE own the launch, do it off-lock
    end
    claimed === nothing || return claimed                  # reused an existing forward
    # Phase 2 (OFF the lock): launch + ≤5s come-up poll — the blocking part that must not hold the pool lock.
    # Any throw is turned into an error result so Phase 3 always releases the claim + wakes waiters (else the
    # key would be stuck "launching" forever and same-key callers would wait indefinitely).
    r = try
        _launch_ssh_fwd(ssh_target, key_path, known_hosts, blob_port)
    catch e
        (; proc = nothing, lport = 0, err = "ssh forward launch failed: " * first(sprint(showerror, e), 140))
    end
    # Phase 3 (locked): publish the result, release the claim, wake same-key waiters.
    return lock(_SSH_FWD_COND) do
        delete!(_SSH_FWD_LAUNCHING, key)
        notify(_SSH_FWD_COND; all = true)                  # waiters re-check: reuse the new forward, or relaunch if it failed
        if r.err != ""
            r.proc === nothing || (try; kill(r.proc); catch; end)
            return (; lport = 0, err = r.err)
        end
        _SSH_FWDS[key] = _SshFwd(r.proc, r.lport, time(), true)
        return (; lport = r.lport, err = "")
    end
end

# The blocking half of `_ensure_ssh_fwd`, run OFF `_SSH_FWD_LOCK`: launch the `ssh -N -L` forward and
# wait ≤5s for it to accept. Returns (; proc, lport, err) — err set (and proc killed by the caller) on failure.
function _launch_ssh_fwd(ssh_target::String, key_path::String, known_hosts::String, blob_port::Int)
    lport = _free_local_port()
    kp = expanduser(key_path); kh = expanduser(known_hosts)
    # -L lport → (from A) 127.0.0.1:blob_port (A binds 0.0.0.0, so its loopback works). ExitOnForwardFailure
    # so a blocked permitopen/auth fails fast instead of hanging; least-privilege key is `permitopen`-scoped.
    cmd = `ssh -i $kp -o IdentitiesOnly=yes -o UserKnownHostsFile=$kh -o StrictHostKeyChecking=yes
              -o ExitOnForwardFailure=yes -o ServerAliveInterval=15 -o ConnectTimeout=10 -o BatchMode=yes
              -N -L $(lport):127.0.0.1:$(blob_port) $ssh_target`
    proc = try
        run(pipeline(cmd; stdout = devnull, stderr = devnull); wait = false)
    catch e
        return (; proc = nothing, lport = 0, err = "ssh forward launch failed: " * first(sprint(showerror, e), 140))
    end
    for _ in 1:100                                         # wait ≤5s for the forward to accept
        process_exited(proc) && break
        _port_open(lport) && return (; proc = proc, lport = lport, err = "")
        sleep(0.05)
    end
    exited = process_exited(proc)
    return (; proc = proc, lport = lport, err = exited ?
        "ssh forward exited before coming up (auth / host key / permitopen?)" :
        "ssh forward did not come up on 127.0.0.1:$lport within 5s")
end

# Release a forward after a pull. `drop=true` (the pull errored) tears it down unconditionally: a failed
# pull can mean a forward that's "up" (proc alive, local port binds) yet useless — e.g. it authenticated
# under a since-changed grant, so its channel-opens are refused. Dropping guarantees the next pull relaunches
# a fresh one (deterministic recovery, matching the old per-pull teardown). A clean pull keeps it for reuse,
# still dropping if the tunnel silently died.
function _ssh_fwd_release!(ssh_target::String, blob_port::Int; drop::Bool = false)
    key = (ssh_target, blob_port)
    lock(_SSH_FWD_LOCK) do
        f = get(_SSH_FWDS, key, nothing); f === nothing && return
        if drop || process_exited(f.proc) || !_port_open(f.lport)
            try; kill(f.proc); catch; end
            delete!(_SSH_FWDS, key)
        else
            f.busy = false; f.last = time()
        end
    end
    return nothing
end

# Reap forwards that are idle (not busy, unused past the idle window) or dead. Runs on a background timer
# (started in `start`) so a pair that stops transferring releases its held SSH connection.
function _ssh_fwd_reap_idle!()
    idle = _ssh_fwd_idle_s()
    lock(_SSH_FWD_LOCK) do
        for (k, f) in collect(_SSH_FWDS)
            if !f.busy && (process_exited(f.proc) || time() - f.last > idle)
                try; kill(f.proc); catch; end
                delete!(_SSH_FWDS, k)
            end
        end
    end
    return nothing
end

# Kill every pooled forward — atexit hook (registered in `start`) so worker shutdown doesn't orphan the
# standing ssh child processes.
_ssh_fwd_killall!() = lock(_SSH_FWD_LOCK) do
    for (_, f) in _SSH_FWDS; try; kill(f.proc); catch; end; end
    empty!(_SSH_FWDS)
end

"SSH-BRIDGED pull (PEER_TUNNEL_PLAN §4): A's blob port is firewalled from THIS worker, but A is reachable
on SSH — so tunnel the blob port over a worker-local `ssh -N -L` forward and CURVE-pull through the local
end. The forward is POOLED and STANDING (`_ensure_ssh_fwd`): launched once per (ssh_target, blob_port) and
reused across pulls — relaunched only if it died — so a rapid stream of pulls to the same peer pays the
SSH connect once, not every time. Explicit flags, no ~/.ssh/config dependency: `key_path` + slate-owned
`known_hosts` come from the friend-group intro (§5); `ssh_target` = A's `user@peer-ip`. Never throws.
Returns (; bytes, via) or (; error)."
function __slate_pull_blob_ssh(ssh_target::String, key_path::String, known_hosts::String,
                               blob_port::Int, server_key::String, hash::String; on_progress = nothing)
    _MEMO_OK || return (; error = "memo/blob layer disabled on this worker")
    fw = _ensure_ssh_fwd(ssh_target, key_path, known_hosts, blob_port)
    isempty(fw.err) || return (; error = fw.err)
    ok = false
    try
        configure! = _curve_client_configure(server_key)
        moved = pull_blob_into!(KaimonGate.ZMQ, "127.0.0.1", fw.lport, _memo_dir(), hash; configure! = configure!,
                                chunk = _peer_pull_chunk(), timeout_ms = _peer_pull_timeout_ms(),
                                stall_ms = _peer_pull_stall_ms(), on_progress = on_progress)
        ok = true
        return (; bytes = moved, via = "ssh")
    catch e
        return (; error = first(sprint(showerror, e), 200))
    finally
        _ssh_fwd_release!(ssh_target, blob_port; drop = !ok)   # keep it for reuse on success; drop it on any error
    end
end

# ── Transfer-control plane (peer-to-peer pulls, OFF the gate) — TRANSFER_CONTROL_PLAN Mode A ──────────
# The hub (or, later, a peer) sends a transfer REQUEST over the blob channel (verb `X`) instead of a gate
# `:tool_call`. We mint a job id, enqueue it, and reply immediately; a dedicated executor task pumps the
# pull (reusing __slate_pull_blob[_ssh]) on a DEFAULT-pool thread — off the gate loop (so liveness never
# starves) AND off the blob serve loop (so peers keep getting served). Status is polled with verb `S`.
struct _XferJob
    id::String
    run::Function      # (on_progress) -> NamedTuple: the pull, (; bytes[, via]) or (; error)
end
mutable struct _XferRec
    via::String        # "direct" | "ssh"
    hash::String       # short blob id
    done::Int          # bytes pulled so far (fed by on_progress)
    total::Int         # blob size (known once the first chunk lands; -1 until then)
    started::Float64
    result::Any        # nothing = running | (:done, bytes) | (:err, msg)
end
const _XFER_QUEUE = Channel{_XferJob}(256)
const _XFER_JOBS  = Dict{String,_XferRec}()
const _XFER_LOCK  = ReentrantLock()
const _XFER_SEQ   = Threads.Atomic{Int}(0)

# Drop terminal jobs started >120s ago — keep recent ones for the `transfers` view, bound memory.
_xfer_prune!() = lock(_XFER_LOCK) do
    for (id, r) in collect(_XFER_JOBS)
        (r.result !== nothing && time() - r.started > 120) && delete!(_XFER_JOBS, id)
    end
end

# Dedicated executor: serial per worker (concurrency = more executor tasks later). Wires an on_progress
# callback into the pull so `S`/`Q` report live bytes-moved (→ throughput).
function _xfer_executor!()
    for job in _XFER_QUEUE
        rec = lock(_XFER_LOCK) do; get(_XFER_JOBS, job.id, nothing); end
        rec === nothing && continue
        prog = (off, total) -> lock(_XFER_LOCK) do; rec.done = off; rec.total = total; end
        res = try; job.run(prog); catch e; (; error = first(sprint(showerror, e), 200)); end
        err = try; getproperty(res, :error); catch; nothing; end
        lock(_XFER_LOCK) do
            rec.result = err === nothing ? (:done, Int(getproperty(res, :bytes))) : (:err, String(err))
        end
    end
end

# The blob-channel control handler (injected into blob_server!). FAST — mint id + enqueue (`X`), read
# status (`S`), or list all transfers (`Q`); never runs the transfer inline. Framing (newline-separated
# after the verb byte):
#   X<hash>\ndirect\n<ip>\n<port>\n<server_key>
#   X<hash>\nssh\n<ssh_target>\n<key_path>\n<known_hosts>\n<blob_port>\n<server_key>
# `S<jobid>` → "running <done> <total>" | "done <bytes> <via>" | "err <msg>".
# `Q`        → one `\x1f`-delimited record per line: id·via·hash·done·total·elapsed_ms·state.
function _xfer_control(cmd::Char, data::Vector{UInt8})
    _MEMO_OK || return "err: memo/blob layer disabled"
    if cmd == 'X'
        lines = split(String(data)[2:end], '\n')
        length(lines) >= 2 || return "err: bad X request"
        hash = String(lines[1]); kind = String(lines[2])
        run = if kind == "direct" && length(lines) >= 5
            ip = String(lines[3]); port = something(tryparse(Int, lines[4]), 0); skey = String(lines[5])
            (prog) -> __slate_pull_blob(ip, port, skey, hash; on_progress = prog)
        elseif kind == "ssh" && length(lines) >= 7
            tgt = String(lines[3]); kp = String(lines[4]); kh = String(lines[5])
            bp = something(tryparse(Int, lines[6]), 0); skey = String(lines[7])
            (prog) -> __slate_pull_blob_ssh(tgt, kp, kh, bp, skey, hash; on_progress = prog)
        else
            return "err: bad X spec"
        end
        _xfer_prune!()
        id = "x" * string(Threads.atomic_add!(_XFER_SEQ, 1))
        lock(_XFER_LOCK) do; _XFER_JOBS[id] = _XferRec(kind, first(hash, 12), 0, -1, time(), nothing); end
        try; put!(_XFER_QUEUE, _XferJob(id, run)); catch; return "err: queue closed"; end
        return id
    elseif cmd == 'S'
        id = String(data)[2:end]
        r = lock(_XFER_LOCK) do; get(_XFER_JOBS, id, nothing); end
        r === nothing && return "err: no job $id"
        r.result === nothing && return "running $(r.done) $(r.total)"
        r.result[1] === :done && return "done $(r.result[2]) $(r.via)"
        return "err: $(r.result[2])"
    elseif cmd == 'Q'
        return lock(_XFER_LOCK) do
            join([let state = r.result === nothing ? "running" : (r.result[1] === :done ? "done" : "err")
                      "$(id)\x1f$(r.via)\x1f$(r.hash)\x1f$(r.done)\x1f$(r.total)\x1f$(round(Int, (time() - r.started) * 1000))\x1f$(state)"
                  end for (id, r) in _XFER_JOBS], "\n")
        end
    end
    return "err: unknown control cmd '$cmd'"
end

"Cheap size estimate for the namespace global `name` — `(; bytes, type)` via Base.summarysize
(walks the object, no serialization), or `(; error)`. The transfer-preview input: for numeric
columns summarysize tracks the arrow/raw blob size closely, so how much a read will move can be
answered BEFORE paying the encode."
function __slate_sizeof(name::String)
    m = _NS[]
    s = Symbol(name)
    Base.invokelatest(isdefined, m, s) || return (; error = "no global named '$name'")
    v = Base.invokelatest(getglobal, m, s)
    b = try; Base.summarysize(v); catch e; return (; error = first(sprint(showerror, e), 120)); end
    return (; bytes = b, type = string(typeof(v)))
end

# Why a value can't survive being serialized and reconstructed in ANOTHER process: it holds a live
# `Ptr` — a DB / socket / file handle, i.e. process state — which deserializes to a dangling address
# on the far side. Same reason such a value can't be memo-restored on a fresh worker. Bounded,
# cycle-safe walk over STRUCT FIELDS (and small non-bits containers) — never array elements of a
# bits-eltype array (a `Vector{Float64}` can't hide a handle, and walking a huge frame would be
# absurd). Returns "" when portable, else a human-readable reason. Conservative: unseen exotic
# wrappers pass (we only flag a definite live pointer), so it never blocks legitimate data.
function _unportable_reason(v)
    seen = Base.IdSet{Any}(); found = Ref("")
    function walk(x, path, depth)
        (depth > 6 || !isempty(found[])) && return
        if x isa Ptr
            x != C_NULL && (found[] = string(isempty(path) ? "it" : path, " is a live ",
                                             typeof(x), " (a process-local handle)"))
            return
        end
        (x === nothing || x isa Symbol || x isa AbstractString || x isa Number ||
         x isa Char || x isa Function || x isa Type) && return
        (x in seen) && return
        push!(seen, x)
        if x isa Tuple || x isa AbstractArray
            (isbitstype(eltype(x)) || length(x) > 64) && return
            for (i, el) in pairs(x)
                walk(el, string(path, "[", i, "]"), depth + 1); isempty(found[]) || return
            end
            return
        end
        isstructtype(typeof(x)) || return
        for f in fieldnames(typeof(x))
            isdefined(x, f) || continue
            walk(getfield(x, f), string(path, ".", f), depth + 1); isempty(found[]) || return
        end
    end
    try; walk(v, "", 0); catch; end   # never let a walk error block a transfer — default to portable
    return found[]
end

"Is the namespace global `name` safe to serialize + reconstruct in another process — i.e. can it
CROSS a region boundary (or be restored on a fresh worker)? `(; portable, reason, type)`. `false`
means it holds a live handle (process state); tag its cell `resource` so each side opens its own."
function __slate_portable(name::String)
    m = _NS[]; s = Symbol(name)
    Base.invokelatest(isdefined, m, s) || return (; portable = true, reason = "", type = "")
    v = Base.invokelatest(getglobal, m, s)
    reason = _unportable_reason(v)
    return (; portable = isempty(reason), reason = reason, type = string(typeof(v)))
end

"Adopt this worker for a notebook (warm-pool handoff): point `PARENT_PROJECT` at the remote
project dir and swap in a fresh namespace. Loaded packages + the memo store survive — that is
the warmth a pool worker exists to hold; only the (empty) namespace is discarded. `datadir` is
the adopting REGION's declared data root (`datadir()`/`@sfile`): set-or-clear so a generic pool
worker takes on this region's root — or falls back to `<parent>/data` when the region has none
(clearing a prior region's root). `nbdir` is the adopting notebook's own directory (empty unless the
worker is on the same machine as the file). Optional args are kwargs (the gate strips optional
positionals)."
function __slate_adopt(parent::String; datadir::AbstractString = "", nbdir::AbstractString = "")
    PARENT_PROJECT[] = parent
    NOTEBOOK_DIR[] = String(nbdir)
    if isempty(strip(String(datadir)))
        haskey(ENV, "KAIMONSLATE_DATADIR") && delete!(ENV, "KAIMONSLATE_DATADIR")
    else
        ENV["KAIMONSLATE_DATADIR"] = String(datadir)
    end
    _run_all_cleanups!(_NS[])   # release the prior namespace's live per-cell resources before rebuild
    _set_ns!(_new_ns())
    @info "slate: adopted by a notebook" parent = parent datadir = datadir
    return true
end

# Flat scalar args only (the gate reflects the signature into an MCP schema — a
# nested-Dict argument doesn't validate, so we pass page params individually).
"Fetch one page of a registered paged table (server-paged tables / `slate_query`)."
__slate_table_page(table_id::String, page::Int, page_size::Int, sort_col::Int, sort_desc::Bool, search::String) =
    _provider_page(table_id, PageRequest(page, page_size, sort_col, sort_desc, search))

"Capture markdown `{{ }}` interpolation expressions (rich) — one wire-form each."
__slate_interp(exprs::Vector{String}) = [run_capture(_NS[], e; capture = DemuxCapture()) for e in exprs]

# Re-render a native (server-side, e.g. Makie) figure cell under a specific Slate PALETTE, for a themed
# PDF export that OVERRIDES the notebook's live theme. Makie bakes its theme when the figure is built,
# so the only way to re-theme a figure is to re-render it: we re-run the cell's `source` in the live
# namespace inside `with_theme(slate_theme(theme=…))` so the figure is BUILT under that palette, then
# return the richest export representation — `(; ok, ext, b64)` with `ext ∈ ("pdf","svg","png")`, or
# `ok=false` if Makie isn't loaded, the cell yielded no figure, or anything threw. Export-only; the
# result rides back as bytes (base64) and never touches the live cell output. `with_theme` restores the
# prior default theme on exit, so a cell that relies on the ambient theme picks up the palette while one
# that sets its OWN styling still wins (its code runs last).
function __slate_rerender_fig(; source::String = "", theme::String = "", raster::Bool = false,
                             filename::String = "cell:export")
    Mk = _loaded_makie()
    Mk === nothing && return (; ok = false)
    thm = try; slate_theme(theme = theme); catch; return (; ok = false); end
    wire = nothing
    themed = () -> (wire = run_capture(_NS[], source, filename; capture = DemuxCapture()))
    # The re-run shows a themed copy; the figure kept for the cell stays the one its own run showed.
    cid = replace(filename, r"^cell:" => "")
    held = _figure_held(cid)
    themedfig = nothing
    try
        Base.invokelatest(Mk.with_theme, themed, thm)
        themedfig = _figure_held(cid)
    catch
        return (; ok = false)
    finally
        _figure_restore!(cid, held)
    end
    wire === nothing && return (; ok = false)
    # A run captures the raster only; the vector form is rendered here from the themed figure.
    if !raster && themedfig !== nothing
        pdf = try; _vector_bytes(themedfig); catch; UInt8[]; end
        isempty(pdf) || return (; ok = true, ext = "pdf", b64 = Base64.base64encode(pdf))
    end
    # PDF export wants VECTOR (pdf/svg); HTML can't embed pdf, so `raster` prefers svg/png instead.
    prefs = raster ? (("image/svg+xml", "svg"), ("image/png", "png")) :
                     (("application/pdf", "pdf"), ("image/svg+xml", "svg"), ("image/png", "png"))
    for (mime, ext) in prefs
        for (m, bytes) in wire.mime
            m == mime && return (; ok = true, ext = ext, b64 = Base64.base64encode(bytes))
        end
    end
    return (; ok = false)
end

"Fetch a byte asset an extension registered via `SlateExtensionsBase.provide_served_asset!` (keyed by
content hash) so the hub can serve it at a stable URL. Returns `(; ok, mime, b64)` (base64 bytes)."
function __slate_get_served_asset(; hash::String = "")
    a = SlateExtensionsBase.served_asset(hash)
    a === nothing && return (; ok = false)
    return (; ok = true, mime = a.mime, b64 = Base64.base64encode(a.bytes))
end

"Bytes of an overflow file this worker wrote (`_write_overflow`), for a hub on another machine to serve.
Only a file directly inside this worker's overflow folder is handed out, by its name."
function __slate_overflow_file(; name::String = "")
    (isempty(name) || name != basename(name)) && return (; ok = false)
    p = joinpath(_overflow_dir(), name)
    isfile(p) || return (; ok = false)
    return (; ok = true, b64 = Base64.base64encode(read(p)))
end

"Re-render every retained live (session-bound) cell output for a browser page that just (re)connected —
resets per-page runtime (SEB `on_live_reset`) then re-renders each retained value. Returns FLAT parallel
arrays `(; cids, mimetypes, b64s)` (base64 bytes) — a nested `[(cid, wire)…]` doesn't survive the gate's
structured-return serialization. The hub rebuilds each cell's wire (see `rerender_live`). A live figure
has ONE rich chunk (its `html+html` card), so we take the first chunk per cell."
function __slate_rerender_live()
    cids = String[]; mimetypes = String[]; b64s = String[]
    # Assets ride as ONE flat vector rather than one per cell: an asset record is already a
    # NamedTuple with payload-dependent fields, and that exact shape crosses the gate today as
    # `__slate_eval`'s `wire.assets`. Nesting a vector of them PER CELL is the shape that does not
    # survive (hence the flat arrays above), so each record carries the cell it belongs to instead and
    # the hub regroups. Without this a reconnected live output published markup pointing at asset paths
    # nothing had registered.
    assets = Any[]
    for (cid, chunks, cas) in rerender_live_outputs(_NS[]; running = lock(() -> Set{String}(values(_RUN_CELLS)), _CANCEL_LOCK))
        isempty(chunks) && continue
        m, b = chunks[1]
        push!(cids, cid); push!(mimetypes, String(m)); push!(b64s, Base64.base64encode(b))
        for a in cas; push!(assets, merge((; cell = String(cid)), a)); end
    end
    return (; cids = cids, mimetypes = mimetypes, b64s = b64s, assets = assets)
end

"Run extensions' `on_worker_reset` hooks — this worker replaced the one an extension was set up in."
__slate_worker_reset() = (SlateExtensionsBase.run_worker_resets(); (; ok = true))

"Completion candidates in the warm namespace → `(; items, from, to)` (see `slate_completions`)."
__slate_complete(code::String, pos::Int) = slate_completions(_NS[], code, pos)

# A throwaway module to `import` packages into for harvesting, so eager indexing can
# load project deps the notebook hasn't `using`'d WITHOUT polluting the cell namespace.
const _DOC_SCAN = Ref{Module}()
_doc_scan() = (isassigned(_DOC_SCAN) || (_DOC_SCAN[] = Module(:_SlateDocScan)); _DOC_SCAN[])

"Harvest `{module,name,doc}` for the named modules (loading them if needed) — for docs search."
function __slate_harvest_docs(mod_names::Vector{String})
    # Nothing is harvested while the environment changes or compiles; the hub does not record an
    # empty harvest as indexed, so it asks again later.
    env_work_idle() || return Dict{String,Any}[]
    m = _doc_scan()
    for nm in mod_names
        try; Core.eval(m, Meta.parse("import " * nm)); catch; end   # load if needed; no-op if already
    end
    return harvest_module_docs(m, mod_names)
end

"Resolve `name` (loading its head module if needed) and return its help record
`{name,module,doc,kind,exports}` — powers the docs palette's `?Module` drill-down."
function __slate_module_help(name::String)
    head = String(first(split(name, '.')))
    # Prefer the live notebook namespace: a `using`'d or cell-defined symbol (e.g. `damped_wave`)
    # resolves there WITH its docs. Try it ALWAYS — `module_help` resolves a bare name
    # case-insensitively (a wrong-case `regionplan` finds `RegionPlan`), so gating on an exact
    # `isdefined(nb, head)` would skip that path. Accept the record only if it actually found docs.
    nb = _NS[]
    rec = try; module_help(nb, name); catch; nothing; end
    rec !== nothing && (get(rec, "kind", "unknown") != "unknown" || !isempty(strip(get(rec, "doc", "")))) && return rec
    # Fall back to a throwaway module that imports the head package for `?Module` drill-down on a
    # package the notebook hasn't brought into scope.
    m = _doc_scan()
    env_work_idle() && (try; Core.eval(m, Meta.parse("import " * head)); catch; end)   # load the package if needed
    return module_help(m, name)
end

# ExpressionExplorer for macro-aware analysis.
import ExpressionExplorer

# ── Infrastructure threads ────────────────────────────────────────────────────────────────────
# Cell code runs on `:default`. When it saturates that pool (CPU-bound tasks that rarely yield), any
# worker machinery also scheduled there stalls with it. So the worker keeps two pools of its own OS
# threads, from DedicatedThreads:
#   • `:slate` — the control plane: status, cancel, the hub heartbeat, telemetry, blob transfers.
#     Never runs notebook code, so it always answers.
#   • `:slate_ui` — what keeps the page live: markdown interpolation, live re-renders, table pages,
#     completions, and cells re-run by a reactive push. These do run notebook code (`show` methods,
#     `{{ }}` expressions, reader cells), so they are kept off `:slate`: a slow one delays only UI work.
# Everything else, including every cell a user runs, stays on `:default`. If the pools fail to start,
# the control plane runs on `:interactive` and UI work on `:default`.
import DedicatedThreads

const _INFRA_THREADS = 2
const _UI_THREADS = 2
const _INFRA_POOL = Ref{Union{DedicatedThreads.DedicatedPool,Nothing}}(nothing)
const _UI_POOL = Ref{Union{DedicatedThreads.DedicatedPool,Nothing}}(nothing)

function _start_worker_pools!()
    _INFRA_POOL[] = DedicatedThreads.DedicatedPool(_INFRA_THREADS; name = :slate)
    _UI_POOL[] = DedicatedThreads.DedicatedPool(_UI_THREADS; name = :slate_ui)
    _blog("worker thread pools started")
    return nothing
end

"Run `f()` on the control-plane threads (never notebook code); returns its Task."
function _spawn_infra(f)
    pool = _INFRA_POOL[]
    pool === nothing && return Threads.@spawn :interactive f()
    return DedicatedThreads.spawn(f, pool)
end

"Run `f()`, which may run notebook code, on the UI threads; returns its Task."
function _spawn_ui(f)
    pool = _UI_POOL[]
    pool === nothing && return Threads.@spawn f()
    # Outside the pool's scope, so notebook code's own `spawn(f)` still defaults to `:default`.
    return DedicatedThreads.spawn(() -> DedicatedThreads.with_pool(f, nothing), pool)
end

# Gate requests that never run notebook code → the control plane.
const _CONTROL_TOOLS = Set([
    "__slate_running", "__slate_cancel", "__slate_cancel_cells", "__slate_ports",
    "__slate_client_key", "__slate_server_key", "__slate_authorize_client", "__slate_revoke_client",
    "__slate_peer_policy", "__slate_peer_ran", "__slate_spawn_id",
    "__slate_probe_peer",
    # The hub's answer to a cluster operation a task here is parked on. Queued behind the default
    # lane, it waits on the very calls that are waiting for it.
    "__slate_sshop_reply",
])

# Gate requests that render or answer the page → the UI threads. Each may run notebook code, but
# only display-sized work: an expression, a `show`, a page of a table.
const _UI_TOOLS = Set([
    "__slate_interp", "__slate_rerender_live", "__slate_rerender_fig", "__slate_table_page",
    "__slate_matrix_render", "__slate_complete", "__slate_get_served_asset",
    "__slate_extension_manifest", "__slate_module_help",
])

# KaimonGate request router (`set_request_router!`): a spawner for requests that leave the default
# lane, `nothing` for those that stay on it.
function _route_request(request)
    type = get(request, :type, nothing)
    type === :ping && return _spawn_infra
    type === :tool_call || return nothing
    name = get(request, :name, "")
    name in _CONTROL_TOOLS && return _spawn_infra
    name in _UI_TOOLS && return _UI_POOL[] === nothing ? nothing : _spawn_ui
    # A cell re-run by a reactive push (the hub tags it, server.jl `_UI_LANE_CELLS`).
    if name == "__slate_eval" && _UI_POOL[] !== nothing
        args = get(request, :arguments, nothing)
        args isa AbstractDict && get(args, "lane", "") == "ui" && return _spawn_ui
    end
    return nothing
end

"Macro-expand cell sources in the live notebook namespace (recursive, NO evaluation) and ANALYZE
them right here, where the macros live — returns id → {reads, writes} name lists. A cell whose
expansion/analysis yields nothing (parse failure, macro not yet defined) is omitted — the server
keeps its conservative static analysis for it.
NOTE: `cells` must be a KEYWORD arg — a single positional `::Dict` param triggers the gate
dispatcher's raw-Dict fast path, which hands the handler the WHOLE arguments dict instead."
function __slate_macroexpand(; cells::Dict = Dict{String,Any}())
    out = Dict{String,Any}()
    nb = _NS[]
    for (id, src) in cells
        src isa AbstractString || continue
        b = _expanded_bindings_of(ExpressionExplorer, _expand_cell_statements(nb, String(src)))
        b === nothing || (out[String(id)] = Dict{String,Any}(
            "reads" => String[string(s) for s in b[1]],
            "writes" => String[string(s) for s in b[2]]))
    end
    return out
end

"The worker project's direct dependencies, as `_project_deps` (pkg_ops.jl) reads them."
__slate_project_deps() = _project_deps()

"Read a project's direct deps as `[{name, version, uuid, source, origin}]`, in the shape
`__slate_project_deps` gives. Versions and sources come from whichever manifest resolves that project
when present (best-effort), so this works for a project that isn't the active one (e.g. the parent).
Returns `[]` on any failure."
function _project_deps_at(projdir::AbstractString)
    out = Dict{String,Any}[]
    try
        pf = project_file_in(projdir)
        isempty(pf) && return out
        proj = Pkg.TOML.parsefile(pf)
        deps = get(proj, "deps", Dict{String,Any}())
        # Parse the Manifest that RESOLVES this project if present (format differs across Julia, but
        # each dep entry is a 1-elt array of tables). For a workspace member that manifest is the shared
        # one at the workspace root, not a sibling file. An entry with a `path` is a dev'd checkout
        # (relative to the manifest), one with a `repo-url` was added from git.
        ents = Dict{String,Any}()
        mf = parent_manifest(projdir)
        if !isempty(mf)
            man = Pkg.TOML.parsefile(mf)
            mdeps = get(man, "deps", man)               # Julia ≥1.7 nests under "deps"
            for (nm, entries) in mdeps
                entries isa AbstractVector && !isempty(entries) && entries[1] isa AbstractDict &&
                    (ents[nm] = entries[1])
            end
        end
        for (name, uuid) in deps
            e = get(ents, name, Dict{String,Any}())
            source, origin = if haskey(e, "path")
                ("path", normpath(joinpath(dirname(mf), String(e["path"]))))
            elseif haskey(e, "repo-url")
                url = String(e["repo-url"]); rev = String(get(e, "repo-rev", ""))
                ("git", isempty(rev) ? url : url * "#" * rev)
            else
                ("registry", "")
            end
            push!(out, Dict{String,Any}("name" => name, "version" => string(get(e, "version", "")),
                                        "uuid" => string(uuid), "source" => source, "origin" => origin))
        end
    catch
    end
    return out
end

"Environment provenance for the package viewer: the notebook's own direct deps (the active
project — where `Pkg.add` lands) and, separately, the parent project's deps (inherited via
LOAD_PATH stacking). Shape: `{notebook:{path,deps[,error]}, parent:{path,deps}|nothing, payload_sha, job,
env_rebuilt}`. `notebook.error` says the notebook's packages could not be read, so an empty `deps` is
not mistaken for a notebook with none of its own. `job` is the scheduler job this process booted in,
and empty outside one (`BOOT_JOB`). `env_rebuilt` says the host built this worker's environment
again after it booted."
function __slate_env_info()
    nb = Dict{String,Any}("path" => "", "deps" => Dict{String,Any}[])
    try
        nb["path"] = dirname(Pkg.project().path)
        nb["deps"] = _project_deps(; strict = true)
    catch e
        nb["error"] = sprint(showerror, e)
    end
    parent = nothing
    p = PARENT_PROJECT[]
    if !isempty(p)
        name = ""
        ppf = joinpath(p, "Project.toml")
        isfile(ppf) && (name = string(get(Pkg.TOML.parsefile(ppf), "name", "")))
        parent = Dict{String,Any}("path" => p, "name" => name, "deps" => _project_deps_at(p))
    end
    return Dict{String,Any}("notebook" => nb, "parent" => parent, "payload_sha" => PAYLOAD_SHA[],
                            "job" => BOOT_JOB[],
                            "env_rebuilt" => !isempty(BOOT_ENV_STAMP[]) && _env_stamp_now() != BOOT_ENV_STAMP[])
end

# Seed a forked notebook env from `parent`: write the env's Project/Manifest from the parent (the
# shared `seed_env_project!` policy — deps/compat/sources with dev paths made absolute — from
# envprep.jl), stamp the parent fingerprint (so a later parent change is detected stale), then
# activate + `dev` the parent package in so `using ParentModule` works, preserving the parent's
# pinned versions. One consistent env.
function _seed_notebook_env!(envdir::AbstractString, parent::AbstractString)
    _await_loads()
    pname = seed_env_project!(envdir, parent)   # shared policy (envprep.jl)
    stamp_env!(envdir, parent)
    Pkg.activate(envdir)
    if !isempty(pname)
        try
            Pkg.develop(Pkg.PackageSpec(path = parent); preserve = Pkg.PRESERVE_ALL)
        catch
            try; Pkg.develop(Pkg.PackageSpec(path = parent)); catch; end
        end
    else
        # No parent package to develop, so nothing has resolved the fork: the seed lists packages the
        # copied manifest does not have (SlateExtensionsBase), and the copy can carry entries the
        # project no longer lists, which block adding the package their UUID names.
        Pkg.resolve()
    end
    return pname
end

"Fork this notebook off its parent: materialise + activate the notebook env (`envdir`) as a
single environment that extends the parent. Called the first time a package is added while
running in base mode. Returns `{ok, message}`."
function __slate_fork(envdir, parent)
    try
        with_env_work(() -> _seed_notebook_env!(String(envdir), String(parent)))
        return Dict{String,Any}("ok" => true)
    catch e
        return Dict{String,Any}("ok" => false, "message" => sprint(showerror, e))
    finally
        _after_env_change!()
    end
end

"Re-create the notebook's own packages after a re-seed, each the way it was added (`readd_specs`,
envprep.jl). Returns what was left out: local checkouts missing on this machine (`skipped`) and
records whose name and UUID disagree (`mismatched`)."
function _readd!(delta; pinned::Bool = false, preserve = Pkg.PRESERVE_TIERED, base::AbstractString = "")
    s = readd_specs(delta; pinned, base)
    isempty(s.devs) || Pkg.develop([Pkg.PackageSpec(; d...) for d in s.devs]; preserve)
    isempty(s.adds) || Pkg.add([Pkg.PackageSpec(; a...) for a in s.adds]; preserve)
    return (; s.skipped, s.mismatched)
end

"Reconstruct a notebook env from its `.jl` footer: seed from the parent, then add the
notebook's own packages at the recorded versions. Called on open when the env dir is
absent (e.g. a fresh git clone) but the footer records a delta. `pkgs` is the footer's
`{name, version, uuid[, source, origin]}` records. Returns `{ok, skipped, mismatched}` or
`{ok=false, message}`."
function __slate_reconstruct(envdir, parent, pkgs)
    try
        left = with_env_work() do
            _seed_notebook_env!(String(envdir), String(parent))
            _readd!(pkgs; pinned = true, base = String(parent))
        end
        return Dict{String,Any}("ok" => true, "skipped" => left.skipped, "mismatched" => left.mismatched)
    catch e
        return Dict{String,Any}("ok" => false, "message" => sprint(showerror, e))
    finally
        _after_env_change!()
    end
end

"Filesystem coordinates for a self-contained export: the active project dir (its
Project.toml + Manifest.toml fully pin the env) and any path/dev dependencies' source dirs
(the local/parent module code to bundle). The server reads these paths directly (same
machine) to build the tarball. Shape: `{projectdir, pathdeps:[{name, source}]}`."
function __slate_bundle_info()
    out = Dict{String,Any}("projectdir" => "", "pathdeps" => Dict{String,Any}[])
    try
        out["projectdir"] = dirname(Pkg.project().path)
        for (_uuid, pi) in Pkg.dependencies()
            if pi.is_tracking_path && pi.source !== nothing && isdir(pi.source)
                push!(out["pathdeps"], Dict{String,Any}("name" => pi.name, "source" => String(pi.source)))
            end
        end
    catch
    end
    return out
end

"The worker's SlateExtensionsBase extension manifest — what its loaded packages registered for the
page to mirror: `{frontend:[{id, js, esm, kind}]}` (widget renderers + editor extensions declared from
`__init__`; `esm` ⇒ ES module; a non-empty `kind` ⇒ a component whose default export Slate wraps). The
server pulls this at the end of each run drain and on an `/ext-assets/` miss, and injects the scripts
into the page. Empty when no such package is loaded."
function __slate_extension_manifest()
    out = Dict{String,Any}("frontend" => Dict{String,Any}[], "assets" => Dict{String,Any}[],
                           "imports" => Dict{String,Any}[], "fences" => String[])
    try
        m = inprocess_extension_manifest(_NS[])
        out["frontend"] = Dict{String,Any}[Dict{String,Any}(
            "id" => String(e.id), "js" => String(e.js), "esm" => e.esm, "kind" => String(e.kind))
            for e in m.frontend]
        out["assets"] = Dict{String,Any}[Dict{String,Any}(
            "pkg" => String(e.pkg), "dir" => String(e.dir)) for e in m.assets]
        # Read separately (and only if present): a notebook project pinning an older SEB yields a
        # manifest without this field, and reading it inside the block above would drop `frontend` and
        # `assets` too — every extension's front-end silently vanishing over one missing seam.
        if hasproperty(m, :imports)
            out["imports"] = Dict{String,Any}[Dict{String,Any}(
                "spec" => String(e.spec), "url" => String(e.url)) for e in m.imports]
        end
        hasproperty(m, :fences) && (out["fences"] = String[String(f) for f in m.fences])
    catch
    end
    return out
end

# `slate_pkg` / the package pane: `_pkg_apply` (pkg_ops.jl), shared with the in-process kernel.
__slate_pkg(op, name) = (r = _pkg_apply(op, name); _after_env_change!(); r)

# Pkg operations in this process do not precompile (`JULIA_PKG_PRECOMPILE_AUTO=0`, set in `start`):
# precompiling in a live worker can take it down. The subprocess pass of `_prepare_env!` compiles
# what an operation changed. The work count is taken before the pass is spawned, so no harvesting
# load slips in between the operation and its compile.
function _after_env_change!()
    Threads.atomic_add!(_ENV_WORK, 1)
    Threads.@spawn try
        _prepare_env_task()
    finally
        Threads.atomic_sub!(_ENV_WORK, 1)
    end
    return nothing
end

"Install a package registry into THIS worker's depot, the one the notebook resolves against (for a
remote region, not the hub's). See `_registry_add` (pkg_ops.jl)."
__slate_registry_add(url) = _registry_add(url)

"Add, update or remove package(s) in the notebook's PARENT PROJECT (shared) rather than its own env,
then re-resolve the active notebook env so the change is visible. `parent` is the parent project dir.
Restores the active project even on error. Returns `{ok, message}`."
function __slate_pkg_parent(op, name, parent)
    isempty(String(parent)) && return Dict{String,Any}("ok" => false, "message" => "no parent project")
    tokens = filter(!isempty, split(String(name), r"[\s,]+"))
    isempty(tokens) && return Dict{String,Any}("ok" => false, "message" => "empty package name")
    _await_loads()
    r = with_env_work(() -> _pkg_parent_now(String(op), tokens, String(parent)))
    _after_env_change!()
    return r
end

# ── Hot-reload of the parent project's /src (Revise) ──────────────────────────
# Revise is loaded in Main by the boot script and tracks dev'd packages (the notebook's
# parent project). KaimonGate's serve() PUBs `files_changed` on each Revise.revision_event;
# the slate server then calls __slate_revise to APPLY the pending revisions and learn which
# definitions changed, so it can invalidate exactly the cells that read them.

# `_def_name` / `_sig_name` / `_name_str` / `findfirst_def` — the top-level-def name extractor,
# in a shared, dependency-free file so it's unit-tested directly (test/test_defname.jl).
include(joinpath(@__DIR__, "defname.jl"))

# Per-file snapshot of (def-name → body-hash), so we can report the names whose DEFINITION
# actually changed — not every name in the touched file. Keyed by the file's absolute path.
# Seeded lazily each watcher tick (`_seed_new_src_defs!`) so the first edit diffs against a
# baseline. We parse the file FROM DISK (not Revise's `mod_exs_infos`) because Revise parses a
# package's files lazily — only on the first revision — so before any edit `mod_exs_infos` is
# empty; the same disk parse for seed AND diff also keeps body-hashes directly comparable.
const _SRC_DEFS = Dict{String,Dict{String,UInt64}}()
# Two independent writers: `_seed_new_src_defs!` runs from `_src_digest` on whatever eval task is
# computing a memo key (several at once, on real threads), and `_changed_names` runs on the src
# watcher. Both rehash the Dict, so they need to be serialised. The file PARSE stays outside the
# lock — it is the slow part, and the worst a concurrent parse costs is doing it twice.
const _SRC_DEFS_LOCK = ReentrantLock()
# path → (def-name → names its source mentions): the package's call graph, for `_src_reaching`.
# Guarded by `_SRC_DEFS_LOCK` alongside `_SRC_DEFS`.
const _SRC_REFS = Dict{String,Dict{String,Set{String}}}()
_file_path(pd, rpath) = try; joinpath(pd.info.basedir, String(rpath)); catch; String(rpath); end

# (def-name → body-hash) for one source file — `file_defs` in defname.jl, alongside the extractor
# it is built on and the tree digest that shares it.
const _file_defs = file_defs

function _file_refs(path::AbstractString)
    d = Dict{String,Set{String}}()
    src = try; read(path, String); catch; return d; end
    top = try; Meta.parseall(src); catch; return d; end
    return _collect_refs!(d, top)
end

# The tracked definitions that reach a changed name through the package source, transitively. The
# compiler's invalidations only cover code that has been compiled in this worker; a cell restored
# from the cache never ran its calls, and this is what still finds it.
function _src_reaching(changed, queue)
    # Only the packages this pass revised: names are matched bare, and across every tracked package
    # an edit's names would run into unrelated code that happens to share them.
    paths = Set{String}()
    for item in queue
        try
            pd = item[1]
            for rpath in pd.info.files
                push!(paths, _file_path(pd, rpath))
            end
        catch
        end
    end
    refs = Dict{String,Set{String}}()
    lock(_SRC_DEFS_LOCK) do
        for path in paths
            d = get(_SRC_REFS, path, nothing); d === nothing && continue
            for (k, v) in d
                union!(get!(Set{String}, refs, k), v)
            end
        end
    end
    return collect(_reaching_defs(refs, changed))
end

# Baseline the defs of any tracked file we haven't seen yet, WITHOUT reporting — so the first
# edit diffs against a real snapshot. Idempotent (only fills missing keys), so it's safe to run
# every watcher tick: a package `using`'d after the worker booted gets seeded on the next tick,
# before its first edit (otherwise that edit would conservatively flag every reader in the file).
function _seed_new_src_defs!()
    R = Main.Revise
    (isdefined(R, :pkgdatas)) || return nothing
    try
        for pd in values(R.pkgdatas), rpath in pd.info.files
            path = _file_path(pd, rpath)
            lock(_SRC_DEFS_LOCK) do; haskey(_SRC_DEFS, path); end && continue
            defs = _file_defs(path)                      # parsed off the lock
            refs = _file_refs(path)
            lock(_SRC_DEFS_LOCK) do
                get!(_SRC_DEFS, path, defs)              # a racing seeder may have won; either is fine
                get!(_SRC_REFS, path, refs)
            end
        end
    catch
    end
    return nothing
end

# Names whose DEFINITION changed (added / body-changed / removed) across a snapshot of
# (PkgData, relpath) revision entries — change-granular, so editing one method flags only the
# cells that read THAT method, not every cell reading anything in the file. Updates the snapshot.
function _changed_names(queue)
    changed = Set{String}()
    for item in queue
        try
            pd, rpath = item
            path = _file_path(pd, rpath)
            newdefs = _file_defs(path)                   # parsed off the lock
            olddefs = lock(_SRC_DEFS_LOCK) do; get(_SRC_DEFS, path, nothing); end
            if olddefs === nothing
                union!(changed, keys(newdefs))                 # unseeded → report all (first edit)
            else
                for (nm, h) in newdefs                          # new or body-changed
                    get(olddefs, nm, nothing) == h || push!(changed, nm)
                end
                for nm in keys(olddefs)                         # removed
                    haskey(newdefs, nm) || push!(changed, nm)
                end
            end
            newrefs = _file_refs(path)
            lock(_SRC_DEFS_LOCK) do; _SRC_DEFS[path] = newdefs; _SRC_REFS[path] = newrefs; end
        catch
        end
    end
    return collect(changed)
end

# Revise applies method changes but NEVER re-runs a package's `__init__`. So a dev package that GAINS or
# CHANGES its `__init__` — e.g. to install a host-integration hook, register something, set up global
# state — would silently miss it under Slate's hot-reload; a pool-adopted worker that first loaded the
# package's OLDER source (before the `__init__` existed) has the same gap (`using` on an already-loaded
# module is a no-op, so it never fires either). When a revise pass (re)defines an `__init__`, run it — but
# ONLY for the packages actually revised in this pass (mapped from the queue), so we never blanket-re-run
# unrelated inits. `__init__` is expected idempotent; a throw is logged, never fatal.
function _run_revised_inits!(queue, changed)
    ("__init__" in changed) || return nothing
    ran = String[]; seen = Set{Module}()
    for item in queue
        try
            pd = item[1]
            id = pd.info.id                                   # Revise PkgData → PkgId
            m = get(Base.loaded_modules, id, nothing)
            (m isa Module && !(m in seen) && Base.invokelatest(isdefined, m, :__init__)) || continue
            push!(seen, m)
            try
                # invokelatest spans the `getfield` so reading `__init__` (a binding that may be newer
                # than this method) stays at the latest world — Julia 1.12 binding world-age discipline.
                Base.invokelatest(() -> getfield(m, :__init__)())
                push!(ran, String(nameof(m)))
            catch e
                @warn "slate hot-reload: package __init__ threw on re-run" pkg = string(m) exception = e
            end
        catch
        end
    end
    isempty(ran) || @info "slate hot-reload: re-ran package __init__ after a revise that (re)defined one" packages = ran
    return nothing
end

# A Revise apply error → a short message (the file + reason), best-effort across Revise versions.
# Snapshot of the keys currently in Revise's (persistent) error queue.
_qe_keys(R) = try; isdefined(R, :queue_errors) ? Set(collect(keys(R.queue_errors))) : Set{Any}(); catch; Set{Any}(); end

# An error message IF this revise introduced one. `thrown` is a revise() throw; otherwise we
# compare queue_errors against `before` and only report errors NEW to this pass — `queue_errors`
# RETAINS old entries, so checking it absolutely would wedge us in the error branch forever
# (the bug behind "stopped notifying after a few edits").
function _revise_error_msg(R, thrown, before::Set)
    thrown === nothing || return first(sprint(showerror, thrown), 400)
    qe = try; isdefined(R, :queue_errors) ? R.queue_errors : nothing; catch; nothing; end
    qe === nothing && return ""
    newks = [k for k in keys(qe) if !(k in before)]
    isempty(newks) && return ""
    return try
        k = newks[1]; v = qe[k]; ex = v isa Tuple ? v[1] : v
        "$(basename(string(k))): $(first(sprint(showerror, ex), 300))"
    catch
        "Revise could not apply a source change."
    end
end

const _LAST_SRC_ERR = Ref{String}("")

# ── Background precompile (keep the warm environment hot after a source edit) ─────────────────────
# After a src edit, Revise carries THIS session, but the on-disk precompile cache is stale — a fresh
# or warm worker would pay the precompile on its boot path. So refresh it here, in the warm worker,
# off the interactive path: `Pkg.precompile()` on a spawned thread. The per-package compile JOBS fork
# regardless (Julia's model) — this just ORCHESTRATES them, so there's no extra orchestrator process,
# and it logs to THIS worker's log. Debounced + coalesced: a burst of saves collapses to one trailing
# precompile; a save mid-run schedules exactly one re-run. Only rebuilds what's stale (the edited pkg).
const _BGPC_LOCK = ReentrantLock()
const _BGPC_RUN = Ref(false)
const _BGPC_PENDING = Ref(false)
function _kick_bg_precompile!()
    start = lock(_BGPC_LOCK) do
        _BGPC_RUN[] ? (_BGPC_PENDING[] = true; false) : (_BGPC_RUN[] = true; true)
    end
    start && @async _bg_precompile_loop!()
    return nothing
end
function _bg_precompile_loop!()
    while true
        try; sleep(1.5); catch; end                       # debounce a burst of saves
        t0 = time()
        @info "slate precompile: refreshing the env in the background — fresh workers will boot hot"
        try
            # In a SUBPROCESS, NOT in-process: `Pkg.precompile()` inside a live worker crashes it. The
            # per-package compile jobs fork regardless (Julia's model), so this only adds a thin
            # orchestrator; `run` on @async yields on the subprocess I/O, so interactive cells stay
            # responsive. The worker still owns + logs it (worker log), off the interactive path.
            root = dirname(Base.active_project()::String)
            run(pipeline(`$(Base.julia_cmd()) --startup-file=no --project=$root -e "using Pkg; Pkg.precompile()"`;
                         stdout = devnull, stderr = devnull))
            @info "slate precompile: env warm — fresh workers boot hot" seconds = round(time() - t0; digits = 1)
        catch e
            @warn "slate precompile: failed" reason = first(split(sprint(showerror, e), '\n'))
        end
        again = lock(_BGPC_LOCK) do
            _BGPC_PENDING[] ? (_BGPC_PENDING[] = false; true) : (_BGPC_RUN[] = false; false)
        end
        again || break
    end
    return nothing
end

# What `_prepare_env!` runs in its subprocess: the accurate full-closure total (`Base.isprecompiled` over
# the manifest) as a control marker, then the precompile, whose combined output is what it classifies.
const _PREP_SCRIPT = raw"""
    using Pkg
    try
        local need = 0
        for (uuid, info) in Pkg.dependencies()
            info.name in ("KaimonGate", "Revise", "ExpressionExplorer") && continue
            pid = Base.PkgId(uuid, info.name)
            ready = (try; Base.in_sysimage(pid); catch; false; end) || (try; Base.isprecompiled(pid); catch; true; end)
            ready || (need += 1)
        end
        println(stderr, "@@SLATE_PREP total=", need); flush(stderr)
    catch; end
    try
        Pkg.precompile()
    catch e
        println(stderr, "@@SLATE_PREP error ", first(split(sprint(showerror, e), '\n')))
    end
    println(stderr, "@@SLATE_PREP done"); flush(stderr)
"""

# ── Proactive, NARRATED precompile on boot (the slow-Makie-open fix) ───────────────────────────────
# A notebook whose env isn't precompiled pays that cost lazily, under the first cell's `using` — and
# because cell output is capture-redirected, Julia's "Precompiling…" progress lands in the cell buffer,
# INVISIBLE, so the topbar just shows a frozen "Running 0/N". Here we pay it up front instead: detect a
# cold env, precompile it in a SUBPROCESS (in-process `Pkg.precompile()` crashes a live worker — see
# `_bg_precompile_loop!`), and stream each package through the shared classifier onto `slate_prepare`, so
# the browser narrates "Preparing packages · precompiling k/N · <pkg>". Edits proceed; cells wait for it
# (`_await_prepare`). They need its packages, and a cell's `using` that took the per-package precompile
# lock first would compile them in this process, where the progress reaches no one, leaving the pass
# here nothing to do. A warm env is a near-instant no-op — no subprocess, no banner.
function _prepare_env!()
    projfile = try; Base.active_project(); catch; nothing; end
    projfile === nothing && return nothing
    proj = dirname(String(projfile))
    # Cheap warm-check: if every DIRECT dep is already precompiled, the whole closure is too (precompile
    # is bottom-up — a stale indirect dep leaves its dependents stale), so there's nothing to narrate.
    direct = try
        [Base.PkgId(uuid, name) for (name, uuid) in Pkg.project().dependencies
         if !(name in _PREP_SKIP)]
    catch; return nothing; end
    isempty(direct) && return nothing
    cold = any(pid -> !_pkg_ready(pid), direct)
    cold || return nothing
    @info "slate prepare: env cold — precompiling in the background (one-time; narrated to the notebook)"
    tr = PrepareTracker(time())
    out = Pipe()
    cmd = `$(Base.julia_cmd()) --startup-file=no --project=$proj -e $_PREP_SCRIPT`
    proc = try
        run(pipeline(cmd; stdout = out, stderr = out); wait = false)
    catch e
        @warn "slate prepare: precompile subprocess could not start" exception = e
        return nothing
    end
    close(out.in)
    for line in eachline(out)
        (prepare_feed!(tr, line) && prepare_active(tr)) &&
            (try; KaimonGate._publish_stream("slate_prepare", prepare_json(tr)); catch; end)
    end
    try; wait(proc); catch; end
    tr.phase == "error" || (tr.phase = "done")
    try; KaimonGate._publish_stream("slate_prepare", prepare_json(tr)); catch; end
    @info "slate prepare: precompile complete" pkgs = tr.done secs = round(Int, time() - tr.t0)
    return nothing
end
const _PREP_SKIP = _INFRA_DEPS   # infra deps — never notebook-relevant (single source: _INFRA_DEPS)
# "Available without compiling": a sysimage-baked stdlib (Libdl/LinearAlgebra/…) has NO separate cache, so
# `Base.isprecompiled` reports false for it — treat in-sysimage packages as ready, else a warm env always
# looks cold. `in_sysimage` is 1.9+; the guard degrades gracefully if it's ever absent.
_pkg_ready(pid::Base.PkgId) =
    (try; Base.in_sysimage(pid); catch; false; end) || (try; Base.isprecompiled(pid); catch; true; end)

# Resilient headless hot-reload. Revise's own file watchers populate `revision_queue`
# headlessly; we poll it, APPLY the revisions, and PUB either the changed def-names
# (`slate_revise`) or a parse/load error (`slate_revise_err`). Every iteration is wrapped so a
# bad/invalid save can NEVER kill the watcher — tracking resumes the instant the file parses
# again. Logs each pass so the worker log shows what hot-reload is doing.
function _start_src_watcher()
    if !isdefined(Main, :Revise)
        @info "slate hot-reload: Revise not loaded — disabled"
        return nothing
    end
    @info "slate hot-reload: watcher started"
    @async while true
        try
            sleep(0.4)
            _apply_revisions!()
        catch e
            try; @warn "slate hot-reload: watcher iteration failed" exception = e; catch; end
            try; sleep(0.5); catch; end
        end
    end
    return nothing
end

const _APPLY_LOCK = ReentrantLock()

# Apply what Revise has queued and report it: the changed definitions, or the error a save left.
function _apply_revisions!()
    lock(_APPLY_LOCK) do
        R = Main.Revise
        _seed_new_src_defs!()             # baseline newly-loaded files so their first edit diffs cleanly
        (isdefined(R, :revision_queue) && !isempty(R.revision_queue)) || return nothing
        queue = collect(R.revision_queue)
        before = _qe_keys(R)
        invs, thrown = _logged_revise(R)
        emsg = _revise_error_msg(R, thrown, before)
        if !isempty(emsg)
            @warn "slate hot-reload: revise error" error = emsg
            if emsg != _LAST_SRC_ERR[]
                _LAST_SRC_ERR[] = emsg
                KaimonGate._publish_stream("slate_revise_err", emsg)
            end
        else
            _LAST_SRC_ERR[] = ""
            names = _changed_names(queue)
            _run_revised_inits!(queue, names)   # a dev pkg that (re)defined __init__ → run it (Revise won't)
            append!(names, _src_reaching(names, queue)); append!(names, _invalidated_names(invs, queue)); unique!(names)
            @info "slate hot-reload: revised" files = length(queue) changed = names
            isempty(names) || KaimonGate._publish_stream("slate_revise", join(names, ","))
            _kick_bg_precompile!()   # the on-disk cache is now stale → refresh it in the background (worker log)
        end
        return nothing
    end
end

"""
Files the hub has just written into this worker's copies of its sources (`paths`, \$HOME-relative or
absolute). Each that Revise tracks is queued for revision and applied now: a copy written from another
machine, as a cluster's login node writes for a compute node, raises no change event here, and the
hub waits on this before running a cell. Returns `{queued}`.
"""
function __slate_files_changed(paths)
    isdefined(Main, :Revise) || return Dict{String,Any}("queued" => 0)
    R = Main.Revise
    want = Set{String}()
    for p in paths
        s = String(p)
        f = startswith(s, "~/") ? joinpath(homedir(), s[3:end]) : isabspath(s) ? s : joinpath(homedir(), s)
        push!(want, try; realpath(f); catch; f; end)
    end
    n = 0
    try
        Base.@lock R.revise_lock for (id, pd) in R.pkgdatas
            id == R.NOPACKAGE && continue
            base = R.basedir(pd)
            for rel in R.srcfiles(pd)
                f = joinpath(base, rel)
                (try; realpath(f); catch; f; end) in want || continue
                push!(R.revision_queue, (pd, rel)); n += 1
            end
        end
    catch e
        @warn "slate hot-reload: could not queue the files the hub sent" exception = e
    end
    n > 0 && _apply_revisions!()
    return Dict{String,Any}("queued" => n)
end

"Apply pending Revise revisions; return the changed top-level def names (manual / testing)."
function __slate_revise()
    isdefined(Main, :Revise) || return String[]
    queue = try; collect(Main.Revise.revision_queue); catch; Tuple[]; end
    invs, _ = _logged_revise(Main.Revise)
    names = _changed_names(queue)
    _run_revised_inits!(queue, names)   # a dev pkg that (re)defined __init__ → run it (Revise won't)
    append!(names, _src_reaching(names, queue)); append!(names, _invalidated_names(invs, queue))
    return unique!(names)
end

# Run a Revise pass with Julia's invalidation log on. The log lists the compiled code a method change
# invalidates: every caller inference linked to a replaced method, transitively, which is the set of
# functions whose behaviour the edit can change. Returns `(log, error)`.
function _logged_revise(R)
    invs = ccall(:jl_debug_method_invalidation, Any, (Cint,), 1)
    thrown = nothing
    try
        try; R.revise(); catch e; thrown = e; end
    finally
        ccall(:jl_debug_method_invalidation, Any, (Cint,), 0)
    end
    return invs, thrown
end

# Functions a show/print method shapes the output of: a change to one changes how values of the types
# in its signature display, in cells that never call anything that changed.
const _DISPLAY_FNS = (:show, :print, :display, :repr, :string, :summary, :showerror, :show_default)

# From the invalidation log of a revise pass: the names of the functions whose compiled code it
# invalidated, limited to the revised packages and the notebook (an edited `show` method also
# invalidates Base's `repr` and `print`, which would otherwise mark every cell that prints); for a
# replaced display method, the type names in its signature, and `=name` for each notebook global whose
# value has one of those types, since the cell that made it shows it.
function _invalidated_names(invs, queue)
    roots = Set{Module}()
    for item in queue
        try
            m = get(Base.loaded_modules, item[1].info.id, nothing)
            m isa Module && push!(roots, m)
        catch
        end
    end
    ns = _NS[]
    out = String[]
    types = Set{Symbol}()
    for x in invs
        if x isa Core.MethodInstance && x.def isa Method
            m = x.def
            (m.module === ns || Base.moduleroot(m.module) in roots) || continue
            s = String(m.name)
            startswith(s, '#') || push!(out, s)
        elseif x isa Method && x.name in _DISPLAY_FNS
            sig = Base.unwrap_unionall(x.sig)
            for P in sig.parameters[2:end]
                P = Base.unwrap_unionall(P)
                (P isa DataType && (P.name.module === ns || Base.moduleroot(P.name.module) in roots)) &&
                    push!(types, nameof(P))
            end
        end
    end
    for t in types
        push!(out, String(t))
    end
    if !isempty(types)
        mentions(T) = T isa DataType && (nameof(T) in types || any(mentions, T.parameters))
        for n in Base.invokelatest(names, ns; all = true, imported = false)
            Base.invokelatest(isdefinedglobal, ns, n) || continue
            v = Base.invokelatest(getglobal, ns, n)
            (v isa Type || v isa Function || v isa Module) && continue
            mentions(typeof(v)) && push!(out, "=" * String(n))
        end
    end
    return out
end

# GateTools exposed to the KaimonSlate server.
"The runs this worker is evaluating RIGHT NOW — the authoritative in-flight set the hub reconciles its
runs against. `runs` are run ids, `running` the cells they evaluate. A run the hub has dispatched that is
absent here was orphaned (the worker bounced under it). Cheap: a snapshot under the lock."
function __slate_running()
    t2 = time_ns()             # monotonic, this machine — the hub pairs it with its own send/receive
    _LAST_HUB_REQ[] = time()   # the supervisor's heartbeat — proof the hub is still driving us; the spin-guard treats staleness as "orphaned"
    runs, cells = lock(_CANCEL_LOCK) do
        (String[String(k) for k in keys(_RUNNING_TASKS)], String[String(get(_RUN_CELLS, k, k)) for k in keys(_RUNNING_TASKS)])
    end
    # `mono_recv`/`mono_send` bracket the work done here, so the hub can subtract it out and be left
    # with the network. Monotonic, so this machine's clock being stepped never perturbs the measure.
    return (; running = cells, runs = runs, ts = time(), mono_recv = t2, mono_send = time_ns())
end

# Materialize content-addressed blobs into THIS worker's data dir (`datadir()`) — the receiving half
# of the datadir sync. Reuses the CAS the memo/boundary transport already fills via `push_blob!`
# (`MemoStore.blob_path`); the only new concept vs `__slate_bind_blob` (blob → namespace var) is
# placing a blob at a FILE path (a portable `@sfile`). `files`: [{rel, hash}]. Path-escape guarded.
function __slate_materialize_datadir(; files = Any[])
    _MEMO_OK || return (; materialized = 0, error = "memo layer off")
    root = _memo_dir()
    # Same resolution as `datadir()`: a region-pinned root (`KAIMONSLATE_DATADIR`) wins, else <project>/data.
    _rr = strip(get(ENV, "KAIMONSLATE_DATADIR", ""))
    ddir = if !isempty(_rr)
        String(_rr)
    else
        base = PARENT_PROJECT[]
        isempty(base) && (ap = Base.active_project(); base = ap === nothing ? "" : dirname(ap))
        isempty(base) && return (; materialized = 0, error = "no project dir")
        joinpath(base, "data")
    end
    n = 0
    for f in (files isa AbstractVector ? files : Any[])
        f isa AbstractDict || continue
        rel = String(_g(f, "rel", "")); h = String(_g(f, "hash", ""))
        (isempty(rel) || isempty(h) || isabspath(rel) || occursin("..", rel)) && continue
        bp = MemoStore.blob_path(root, h); isfile(bp) || continue
        tgt = joinpath(ddir, rel)
        try
            (isfile(tgt) && filesize(tgt) == filesize(bp)) && (n += 1; continue)   # already present
            mkpath(dirname(tgt)); cp(bp, tgt; force = true)
            n += 1
        catch
        end
    end
    return (; materialized = n)
end

# Make a THROWAWAY random blob in the CAS (content-addressed, NO manifest → never a memo value): a probe
# payload for measuring peer transfer rate on demand. Random bytes ⇒ a unique hash that never dedups
# against a real value; the caller drops it right after the pull (`__slate_drop_blob`). Returns (; hash, bytes).
function __slate_make_probe_blob(bytes::Int)
    _MEMO_OK || return (; error = "memo/blob layer disabled on this worker")
    n = clamp(bytes, 1, 1 << 30)
    try
        h, moved = MemoStore.put_blob(io -> write(io, rand(UInt8, n)), _memo_dir())
        return (; hash = String(h), bytes = Int(moved))
    catch e
        return (; error = first(sprint(showerror, e), 200))
    end
end

# Delete a blob from this worker's CAS by hash (probe cleanup — a throwaway probe blob must never linger).
# Best-effort; a missing blob counts as success. Returns (; ok).
function __slate_drop_blob(hash::String)
    _MEMO_OK || return (; error = "memo/blob layer disabled on this worker")
    try
        p = MemoStore.blob_path(_memo_dir(), String(hash))
        isfile(p) && rm(p; force = true)
        return (; ok = true)
    catch e
        return (; error = first(sprint(showerror, e), 200))
    end
end

# What a named cluster is doing, for the ⎈ panel. Answered HERE rather than in the hub because the
# transfer ledger belongs to the process that did the reading, and cells read in this one. The hub
# owns the cluster DEFINITION (the notebook footer) and passes it in, so neither side has to know
# the other's half.
# Release one sweep's results back to the store's free space. Refuses a STARTED sweep, because the
# work may still be queued and dropping the descriptors would leave jobs running against a run
# nothing remembers — `Sweep.forget_run!` makes that call, not this.
function __slate_cluster_forget(; name::AbstractString = "", sweep::AbstractString = "",
                                spec::Dict = Dict{String,Any}())
    try
        isempty(sweep) && return Dict{String,Any}("error" => "name the sweep to release")
        clusters = Dict{String,Dict{String,String}}(
            String(name) => Dict{String,String}(String(k) => String(v) for (k, v) in spec))
        t = Sweep.cluster(clusters[String(name)])
        n = Sweep.forget_run!(t, String(sweep))
        return Dict{String,Any}("ok" => true, "dropped" => n)
    catch e
        return Dict{String,Any}("error" => first(sprint(showerror, e), 300))
    end
end

function __slate_cluster_status(; name::AbstractString = "", spec::Dict = Dict{String,Any}(),
                                notebook::AbstractString = "")
    try
        clusters = Dict(String(name) =>
            Dict{String,String}(String(k) => string(v) for (k, v) in spec))
        s = Sweep.cluster_status(String(name); clusters)
        return Dict{String,Any}(
            # `root` is where the HUB plans — the mirror, for a cluster. `store` is where the data
            # actually is. The panel shows the second and labels the first, so a local cache path
            # is never read as the size beside it.
            "name" => s.name, "root" => s.root,
            "store_path" => String(get(s.spec, "root_remote", "")),
            "kind" => get(s.spec, "kind", ""), "host" => get(s.spec, "host", ""),
            "store" => Dict{String,Any}("bytes" => s.store.bytes, "blobs" => s.store.blobs),
            # Queued and running are counted apart: "8 jobs live" reads the same whether the
            # scheduler is working or the queue is simply long, and those need different actions.
            "jobs" => Dict{String,Any}(
                "running" => count(==(:running), values(s.live)),
                "pending" => count(==(:pending), values(s.live)),
                "live" => count(v -> v in (:running, :pending), values(s.live)),
                "known" => length(s.live)),
            "xfer" => Dict{String,Any}(
                "bytes" => s.xfer.bytes, "reads" => s.xfer.reads, "chunks" => s.xfer.chunks,
                "rate" => s.xfer.rate,
                "recent" => Dict{String,Any}[Dict{String,Any}(
                    "kind" => string(r.kind), "bytes" => r.bytes, "chunks" => r.chunks,
                    "ms" => r.ms, "label" => r.label) for r in s.xfer.recent]),
            "sweeps" => Dict{String,Any}[Dict{String,Any}(
                "sweep" => r.sweep, "state" => String(r.state), "total" => r.total,
                "done" => r.done, "ok" => r.ok, "failed" => r.failed,
                "missing" => r.missing, "started" => r.started, "blocked" => r.blocked,
                "rate" => r.rate, "eta" => r.eta, "idle" => r.idle,
                "hosts" => r.hosts, "stored" => r.stored, "read" => r.read,
                # When it was minted, and the span its units actually ran over.
                "cell" => r.cell, "notebook" => r.notebook,
                "created" => r.created, "started_at" => r.started_at,
                "finished_at" => r.finished_at)
                for r in s.sweeps],
            "notebook" => String(notebook),
            "err" => s.err)
    catch e
        return Dict{String,Any}("error" => first(sprint(showerror, e), 200))
    end
end

# ── reaching a cluster from a worker ─────────────────────────────────────────────────────────
# The hub holds the ssh sessions, so a cell that touches a cluster asks the hub to do it. The
# request goes out on the emit stream the hub already reads and the result comes back as a tool
# call — the two directions that exist between these processes anyway.
#
# The point is one login per cluster per MACHINE. A worker with its own session would mean a second
# second-factor for the same cluster, and a sweep and a region on the same host authenticated
# separately — which is how logging in from a notebook used to leave regions locked out.
function __slate_sshop_reply(id::String, b64::String)
    val = try
        Serialization.deserialize(IOBuffer(Base64.base64decode(b64)))
    catch e
        (; error = "could not read the hub's reply: " * first(sprint(showerror, e), 120))
    end
    Sweep.deliver!(id, val)
    return (; ok = true)
end

# How long to wait on the hub, by operation. A login is bounded by a person finding their phone;
# everything else is bounded by the cluster. Both are generous, because the alternative to waiting
# is failing a cell that would have worked.
_sshop_timeout(op::Symbol) = op === :connect ? 300.0 : op in (:fetch, :fetch_many) ? 3600.0 : 180.0

# "Is this host connected?" is asked on every sweep reconcile and every card poll, and the answer
# changes only when someone logs in or out. Caching it briefly keeps a polling notebook from
# spending a round trip per tick; anything that CHANGES a session clears it, so the staleness only
# ever lasts a beat and never outlives an action.
const _CONN_CACHE = Dict{String,Tuple{Float64,Bool}}()
const _CONN_LOCK = ReentrantLock()
const _CONN_TTL = 2.0

# A cluster operation slower than this is logged, with what it ran.
const _SLOW_SSHOP_S = 5.0
function _op_what(args)
    hasproperty(args, :script) || return ""
    ls = [strip(l) for l in split(String(args.script), '\n')]
    i = findfirst(l -> !isempty(l) && !startswith(l, "#") && !startswith(l, "set "), ls)
    return i === nothing ? "" : first(ls[i], 120)
end

function _install_sshop_delegate!()
    # A long read reports on the running cell, and ends at the cell's Stop.
    Sweep.READ_HOOKS[] = (;
        progress = (frac, msg, done) -> KaimonGate._publish_stream("slate_progress",
            string(_current_cell_id(), "\x1f", "slate-read", "\x1f", Float64(frac), "\x1f", done ? 1 : 0, "\x1f", msg)),
        checkpoint = slate_checkpoint)
    Sweep.set_delegate!() do op, args
        if op === :connected
            hit = lock(_CONN_LOCK) do; get(_CONN_CACHE, args.host, nothing); end
            hit !== nothing && time() - hit[1] < _CONN_TTL && return hit[2]
        elseif op === :connect || op === :disconnect
            lock(_CONN_LOCK) do; delete!(_CONN_CACHE, args.host); end
        end
        id = "o" * string(rand(UInt64); base = 16)
        try
            KaimonGate._publish_stream("slate_emit", Sweep.OP_CHANNEL * "\x1f" *
                Base64.base64encode(Serialization.serialize,
                    (id = id, op = String(op), args = args)))
        catch e
            @warn "slate: could not reach the hub to run a cluster operation" op exception = e
            return nothing
        end
        t0 = time()
        r = Sweep.await_op(id; timeout = _sshop_timeout(op))
        dt = time() - t0
        dt > _SLOW_SSHOP_S && op !== :connect &&
            @info "slate: a cluster operation took $(round(dt; digits = 1)) s" op host = get(args, :host, "") what = _op_what(args)
        # The hub reports a failure as a value rather than by throwing across the gate, so raise it
        # here — a cell asking for a cluster should fail with the reason, not with `nothing`.
        (r isa NamedTuple && haskey(r, :error)) && error(String(r.error))
        op === :connected && r isa Bool &&
            lock(_CONN_LOCK) do; _CONN_CACHE[args.host] = (time(), r); end
        return r
    end
    return nothing
end

"""
Render one field of a cell's remembered record through `slate_matrix` — the SAME renderer a bare
matrix gets, rather than a second-best made for the grid. The grid's thumbnail is a static picture;
this is the real thing, so the popup shows an ECharts heatmap or the KaTeX form as the matrix's own
size and structure warrant. Returns `{kind}` plus whichever payload that kind implies, or `{error}`
when the cell's value is no longer held (the cache is bounded) or the path names no matrix.
"""
__slate_matrix_render(; cell::String = "", field::String = "") = record_matrix_render(cell, field)

"The PDF of the figure `cell` last showed, rendered now (`figure_vector`): `(; ok, b64)`."
function __slate_figure_vector(; cell::String = "")
    bytes = figure_vector(cell)
    return bytes === nothing ? (; ok = false) : (; ok = true, b64 = Base64.base64encode(bytes))
end

function tools()
    return KaimonGate.GateTool[
        KaimonGate.GateTool("__slate_peer_policy", __slate_peer_policy),
        KaimonGate.GateTool("__slate_peer_ran", __slate_peer_ran),
        KaimonGate.GateTool("__slate_plain_of", __slate_plain_of),
        KaimonGate.GateTool("__slate_bind_plain", __slate_bind_plain),
        KaimonGate.GateTool("__slate_spawn_id", __slate_spawn_id),
        KaimonGate.GateTool("__slate_cluster_status", __slate_cluster_status),
        KaimonGate.GateTool("__slate_cluster_forget", __slate_cluster_forget),
        KaimonGate.GateTool("__slate_matrix_render", __slate_matrix_render),
        KaimonGate.GateTool("__slate_eval", __slate_eval),
        KaimonGate.GateTool("__slate_rerender_fig", __slate_rerender_fig),
        KaimonGate.GateTool("__slate_figure_vector", __slate_figure_vector),
        KaimonGate.GateTool("__slate_running", __slate_running),
        KaimonGate.GateTool("__slate_run_chunks", __slate_run_chunks),
        KaimonGate.GateTool("__slate_chunk_status", __slate_chunk_status),
        KaimonGate.GateTool("__slate_gc", __slate_gc),
        KaimonGate.GateTool("__slate_profile_prepare", __slate_profile_prepare),
        KaimonGate.GateTool("__slate_profile_arm", __slate_profile_arm),
        KaimonGate.GateTool("__slate_profile_disarm", __slate_profile_disarm),
        KaimonGate.GateTool("__slate_profile_result", __slate_profile_result),
        KaimonGate.GateTool("__slate_profile_source", __slate_profile_source),
        KaimonGate.GateTool("__slate_cancel", __slate_cancel),
        KaimonGate.GateTool("__slate_cancel_cells", __slate_cancel_cells),
        KaimonGate.GateTool("__slate_set_bind", __slate_set_bind),
        KaimonGate.GateTool("__slate_call", __slate_call),
        KaimonGate.GateTool("__slate_sshop_reply", __slate_sshop_reply),
        KaimonGate.GateTool("__slate_reset", __slate_reset),
        KaimonGate.GateTool("__slate_cleanup_cells", __slate_cleanup_cells),
        KaimonGate.GateTool("__slate_forget", __slate_forget),
        KaimonGate.GateTool("__slate_adopt", __slate_adopt),
        KaimonGate.GateTool("__slate_memo_trace", __slate_memo_trace),
        # Cell debugger. Verbs ride this same RPC path, so they reach a remote
        # region worker with no extra transport.
        KaimonGate.GateTool("__slate_debug_start", __slate_debug_start),
        KaimonGate.GateTool("__slate_debug_step", __slate_debug_step),
        KaimonGate.GateTool("__slate_debug_into_targets", __slate_debug_into_targets),
        KaimonGate.GateTool("__slate_debug_into", __slate_debug_into),
        KaimonGate.GateTool("__slate_debug_interpret", __slate_debug_interpret),
        KaimonGate.GateTool("__slate_debug_frame", __slate_debug_frame),
        KaimonGate.GateTool("__slate_debug_eval", __slate_debug_eval),
        KaimonGate.GateTool("__slate_debug_marks", __slate_debug_marks),
        KaimonGate.GateTool("__slate_debug_watch", __slate_debug_watch),
        KaimonGate.GateTool("__slate_debug_traces", __slate_debug_traces),
        KaimonGate.GateTool("__slate_debug_frame_locals", __slate_debug_frame_locals),
        KaimonGate.GateTool("__slate_debug_stop", __slate_debug_stop),
    KaimonGate.GateTool("__slate_memo_snapshot", __slate_memo_snapshot),
        # `@replay`: what the marks would cost, and running them. Export-only — an ordinary run touches
        # neither, because the macro is a pass-through while a notebook is being edited.
        KaimonGate.GateTool("__slate_replay_plan", __slate_replay_plan),
        KaimonGate.GateTool("__slate_replays", __slate_replays),
        # …plus the marks the export COMPOSES from the graph rather than reading off a cell.
        KaimonGate.GateTool("__slate_replay_chain", __slate_replay_chain),
        KaimonGate.GateTool("__slate_memo_pin", __slate_memo_pin),
        KaimonGate.GateTool("__slate_memo_keep", __slate_memo_keep),
        KaimonGate.GateTool("__slate_blob_of", __slate_blob_of),
        KaimonGate.GateTool("__slate_bind_blob", __slate_bind_blob),
        KaimonGate.GateTool("__slate_client_key", __slate_client_key),
        KaimonGate.GateTool("__slate_server_key", __slate_server_key),
        KaimonGate.GateTool("__slate_ports", __slate_ports),
        KaimonGate.GateTool("__slate_authorize_client", __slate_authorize_client),
        KaimonGate.GateTool("__slate_revoke_client", __slate_revoke_client),
        KaimonGate.GateTool("__slate_pull_blob", __slate_pull_blob),
        KaimonGate.GateTool("__slate_probe_peer", __slate_probe_peer),
        KaimonGate.GateTool("__slate_pull_blob_ssh", __slate_pull_blob_ssh),
        KaimonGate.GateTool("__slate_make_probe_blob", __slate_make_probe_blob),
        KaimonGate.GateTool("__slate_drop_blob", __slate_drop_blob),
        KaimonGate.GateTool("__slate_materialize_datadir", __slate_materialize_datadir),
        KaimonGate.GateTool("__slate_sizeof", __slate_sizeof),
        KaimonGate.GateTool("__slate_portable", __slate_portable),
        KaimonGate.GateTool("__slate_table_page", __slate_table_page),
        KaimonGate.GateTool("__slate_interp", __slate_interp),
        KaimonGate.GateTool("__slate_complete", __slate_complete),
        KaimonGate.GateTool("__slate_harvest_docs", __slate_harvest_docs),
        KaimonGate.GateTool("__slate_module_help", __slate_module_help),
        KaimonGate.GateTool("__slate_macroexpand", __slate_macroexpand),
        KaimonGate.GateTool("__slate_project_deps", __slate_project_deps),
        KaimonGate.GateTool("__slate_env_info", __slate_env_info),
        KaimonGate.GateTool("__slate_fork", __slate_fork),
        KaimonGate.GateTool("__slate_reconstruct", __slate_reconstruct),
        KaimonGate.GateTool("__slate_bundle_info", __slate_bundle_info),
        KaimonGate.GateTool("__slate_extension_manifest", __slate_extension_manifest),
        KaimonGate.GateTool("__slate_get_served_asset", __slate_get_served_asset),
        KaimonGate.GateTool("__slate_overflow_file", __slate_overflow_file),
        KaimonGate.GateTool("__slate_rerender_live", __slate_rerender_live),
        KaimonGate.GateTool("__slate_worker_reset", __slate_worker_reset),
        KaimonGate.GateTool("__slate_pkg", __slate_pkg),
        KaimonGate.GateTool("__slate_pkg_parent", __slate_pkg_parent),
        KaimonGate.GateTool("__slate_registry_add", __slate_registry_add),
        KaimonGate.GateTool("__slate_revise", __slate_revise),
        KaimonGate.GateTool("__slate_files_changed", __slate_files_changed),
    ]
end

# ── Blob data channel (the third socket — gate port + 2) ─────────────────────────────────────
# The transport itself (server + direct-pull client + wire protocol) lives in blobchannel.jl,
# unit-tested over loopback. This wrapper injects the CURVE identity + the channel's OWN
# authorization. Serves THIS worker's CAS (`_memo_dir()`); runs for the worker's lifetime.
#
# CURVE-encrypted by default, decoupled from the gate's hub transport (PEER_TUNNEL_PLAN §2). The
# server keypair is the gate's persisted `server.key` (shared with `__slate_server_key`, which the
# hub reads to pin us). `curve=false` runs it PLAINTEXT — the encryption-cost bench toggle
# (PEER_TUNNEL_PLAN §7), decided by the hub (`KAIMONSLATE_BLOB_CURVE`) and baked in at spawn so both
# ends agree; the hub then omits the server key so its client connects plaintext too.
#
# AUTHORIZATION is Slate's, NOT the generic gate's: blob transfer is a Slate concept, and the gate
# is shared by every (non-Slate) REPL session, so the channel runs its OWN ZAP handler on its OWN
# ZMQ context gating a SEPARATE allow-file. Authorising a peer to PULL a blob thus never also grants
# it control-gate access (which sharing the gate's "kaimon" domain would). It enforces the allow-list
# under the SAME condition the gate does (a CURVE allow-list gate, i.e. `:direct`); a `:tunnel`/
# allow_any worker runs CURVE encryption-only, exactly as before. Blob access is the UNION of the
# gate's control clients (the hub — already trusted, so it keeps data access with no second grant)
# and blob-only peers (`_authorized_blob_clients`).

# The blob allow-file is SLATE's (one Z85 client pubkey per line), so it lives under the kaimonslate
# cache base — NOT the gate's shared curve dir. That base honors `KAIMONSLATE_CACHE_HOME` (`cache_root`),
# the SAME per-region knob that isolates the CAS, so co-located regions with distinct cache_roots get
# distinct blob allow-lists and never write the same file — ending the cross-region write race. (The
# gate's shared CURVE identity — server/client keys + the control allow-list — is untouched; blob-only
# peer grants just don't ride on it.) Reads are lock-free (the ZAP handler reads it on EVERY handshake),
# so writes MUST be atomic: `_authorize`/`_revoke` rewrite via tmp+mv (rename is atomic within a dir), so
# a reader always sees a COMPLETE old-or-new file. An in-process lock serializes this worker's own
# concurrent transfers; same-region warm workers still share their region's file, but the atomic writes
# keep that non-corrupting (a lost update is recoverable — a dropped add retries/relays, a dropped revoke
# leaves one extra peer key).
_blob_allow_path() = joinpath(dirname(_memo_dir()), "authorized_blob_clients")
const _BLOB_ALLOW_LOCK = ReentrantLock()

function _authorized_blob_clients()
    f = _blob_allow_path(); s = Set{String}(); isfile(f) || return s
    for line in eachline(f)
        t = strip(line); (isempty(t) || startswith(t, "#")) && continue
        push!(s, String(first(split(t))))
    end
    return s
end

# Atomically replace the allow-file with `keys` (normalized: one sorted Z85 key per line). tmp is
# per-pid so co-located workers' tmp files never collide; the mv is the atomic publish point.
function _write_blob_allow!(keys)
    f = _blob_allow_path(); mkpath(dirname(f))
    tmp = string(f, ".tmp.", getpid())
    open(tmp, "w") do io; for k in sort!(collect(keys)); println(io, k); end; end
    mv(tmp, f; force = true)
    return nothing
end

function _authorize_blob_client!(pubkey::AbstractString)
    lock(_BLOB_ALLOW_LOCK) do
        s = _authorized_blob_clients()
        String(pubkey) in s && return :already
        push!(s, String(pubkey)); _write_blob_allow!(s)
        return :added
    end
end

function _revoke_blob_client!(pubkey::AbstractString)
    lock(_BLOB_ALLOW_LOCK) do
        s = _authorized_blob_clients()
        String(pubkey) in s || return :absent
        delete!(s, String(pubkey)); _write_blob_allow!(s)
        return :removed
    end
end

_blob_enforce() = blob_enforce()      # gateauth.jl, where it is unit-tested

const _BLOB_ZAP_DOMAIN = "kaimon-blob"
# The blob ZAP handler runs while this is set; cleared when the worker stops serving.
const _BLOB_ZAP_ON = Ref(true)
const _BLOB_CTX = Ref{Any}(nothing)   # anchor the blob ZMQ context so GC can't finalize it mid-serve
# The blob data port this worker ACTUALLY bound: the pinned `gate+2` on a `:direct` worker (firewall/peer
# constraint), or a VERIFIED-FREE port on a `:tunnel` worker (never `gate+2`; see `start`). `__slate_ports`
# returns it so the hub reaches the real port. Set from the blob server's `on_ready` (post-bind), so a
# reader never sees an un-bound port. `_STREAM_PORT` mirrors the (hub-assigned) stream port for the same tool.
const _BLOB_DATA_PORT = Ref(0)
const _STREAM_PORT = Ref(0)

# The blob channel's own ZAP handler (`blob_zap!`, blobchannel.jl), bound on the blob `ctx`: a key
# is let in when it is on the union of the gate's control clients and the blob-only allow-list,
# re-read on each handshake (handshakes are rare) so authorize/revoke apply without a restart. Bound
# before the blob server socket; runs while `_BLOB_ZAP_ON`.
_start_blob_zap!(ctx) =
    blob_zap!(KaimonGate.ZMQ, ctx, raw -> begin
        z85 = try; KaimonGate._z85_encode(raw); catch; ""; end
        !isempty(z85) && (z85 in _authorized_blob_clients() || z85 in KaimonGate._authorized_clients())
    end; running = _BLOB_ZAP_ON)

function _blob_server!(host::String, port::Int; curve::Bool = true)
    ctx = KaimonGate.ZMQ.Context()          # OWN context → OWN ZAP handler (never the gate's shared one)
    _BLOB_CTX[] = ctx                        # anchor it (see _BLOB_CTX) — a local would risk GC finalization
    enforce = curve && _blob_enforce()
    enforce && _start_blob_zap!(ctx)        # bind the handler BEFORE the server socket
    configure! = curve ? function (sock)
        sec = KaimonGate._curve_server_secret()
        isempty(sec) && ((_, sec) = KaimonGate._load_or_create_server_keypair())
        KaimonGate.make_curve_server!(sock, sec)
        # The ZAP domain, enforced, only when we started a handler: then a handshake the handler does not
        # answer is refused. No handler ⇒ CURVE encryption-only (the `:tunnel`/allow_any posture).
        enforce && blob_zap_domain!(KaimonGate.ZMQ, sock, _BLOB_ZAP_DOMAIN)
    end : nothing
    blob_server!(KaimonGate.ZMQ, host, port, _memo_dir(); ctx = ctx, configure! = configure!,
                 control_handler = _xfer_control,   # transfer-control plane rides the blob channel (X/S verbs)
                 on_ready = () -> begin             # publish the actually-bound port for `__slate_ports` (post-bind = never a stale/racing value)
                     _BLOB_DATA_PORT[] = port
                     @info "slate worker: blob data channel listening" port = port curve = curve allowlist = enforce
                 end)
    return nothing
end

# Total on-disk bytes under `d` (memo-store sample). Best-effort: a file vanishing mid-walk counts 0.
function _dir_bytes(d::AbstractString)
    n = 0
    isdir(d) || return 0
    for (root, _, files) in walkdir(d)
        for f in files
            n += try; filesize(joinpath(root, f)); catch; 0; end
        end
    end
    return n
end

# ── Garbage collections ────────────────────────────────────────────────────────────────────────
# Each collection: when it ended, its pause, whether it swept the whole heap, and the live heap after.
# A task polls Julia's GC counters for them. A post-GC callback would see every collection, but it
# runs inside the collection on whichever thread triggered it, and a Julia function called from there
# has to take a runtime lock that thread may already be waiting behind (a package load activating its
# methods), which deadlocks the process. Collections closer together than the poll read as one.
const _GC_N = 4096
const _GC_T = zeros(Float64, _GC_N)
const _GC_PAUSE = zeros(Int64, _GC_N)
const _GC_FULL = zeros(Bool, _GC_N)
const _GC_LIVE = zeros(Int64, _GC_N)
const _GC_COUNT = Threads.Atomic{Int}(0)
const _GC_LAST = Ref{NTuple{3,Int64}}((0, 0, 0))  # collections, total GC time and full sweeps, at the last poll
const _GC_HOOKED = Threads.Atomic{Bool}(false)
const _GC_POLL_S = 0.02

_gc_counts(g = Base.gc_num()) = (Int64(g.pause), Int64(g.total_time), Int64(g.full_sweep))

# Records the collections since the last poll as one event. Returns whether there were any.
function _gc_poll!()
    now = _gc_counts()
    np, tt, fs = _GC_LAST[]
    now[1] == np && return false
    n = _GC_COUNT[]; i = n % _GC_N + 1
    @inbounds begin
        _GC_T[i] = time()
        _GC_PAUSE[i] = now[2] - tt
        _GC_FULL[i] = now[3] > fs
        _GC_LIVE[i] = Base.gc_live_bytes()
    end
    _GC_LAST[] = now
    _GC_COUNT[] = n + 1
    return true
end

function _gc_hook!()
    _GC_HOOKED[] && return
    _GC_LAST[] = _gc_counts()
    _GC_HOOKED[] = true
    Threads.@spawn :interactive while true
        try; _gc_poll!(); catch; end
        sleep(_GC_POLL_S)
    end
    return
end

# The collections since the `seen`th, as JSON for the sample sent at `now`: `[age_ms, pause_ms, full,
# live_bytes]` each, the age taken back from `now` on this machine's clock, so the hub can place them
# against its own. A burst keeps the full collections and the longest pauses, `_GC_SEND` at most;
# the cumulative counts carry the rest. Returns the JSON and the new count.
const _GC_SEND = 64
function _gc_events(seen::Int, now::Float64)
    n = _GC_COUNT[]
    ks = collect(max(seen, n - _GC_N + 1):n-1)
    slot(k) = k % _GC_N + 1
    if length(ks) > _GC_SEND
        sort!(ks; by = k -> (!_GC_FULL[slot(k)], -_GC_PAUSE[slot(k)]))
        ks = sort!(ks[1:_GC_SEND])
    end
    io = IOBuffer(); print(io, '[')
    for (j, k) in enumerate(ks)
        i = slot(k); j > 1 && print(io, ',')
        print(io, '[', round(Int, 1000 * max(0.0, now - _GC_T[i])), ',', round(_GC_PAUSE[i] / 1e6; digits = 2), ',',
              _GC_FULL[i] ? 1 : 0, ',', _GC_LIVE[i], ']')
    end
    print(io, ']')
    return String(take!(io)), n
end

# ── Chunks of a region sweep ───────────────────────────────────────────────────────────────────
# The hub hands a task worker on a region's node the chunks queued for it (`_drive_region_sweeps!`).
# The worker runs them one after another, claiming each in the store (`BatchSweep.run_queued_chunks`),
# so it does not wait on the hub between chunks, and the hub asks here what it is doing.
const _CHUNKS = Ref{Any}(nothing)          # (; task, current::Ref{String}, chunks)
const _CHUNKS_LOCK = ReentrantLock()

function __slate_run_chunks(; root::AbstractString = "", chunks = String[], owner::AbstractString = "")
    (isempty(root) || isempty(chunks)) && return Dict{String,Any}("error" => "name the store and the chunks")
    lock(_CHUNKS_LOCK) do
        cur = _CHUNKS[]
        (cur !== nothing && !istaskdone(cur.task)) &&
            return Dict{String,Any}("error" => "running chunk $(cur.current[])")
        list = String.(collect(chunks))
        current = Ref("")
        t = Threads.@spawn Sweep.BatchSweep.run_queued_chunks(String(root), list; owner = String(owner),
                                                              on_chunk = c -> (current[] = c))
        _CHUNKS[] = (; task = t, current, chunks = list)
        Dict{String,Any}("ok" => true)
    end
end

# Whether this worker is running a sweep's chunks now: work, for the spin-guard, though no cell is running.
_running_chunks() = (cur = _CHUNKS[]; cur !== nothing && !istaskdone(cur.task))

function __slate_chunk_status()
    _LAST_HUB_REQ[] = time()   # the hub asking what a task worker is doing is its heartbeat, as `__slate_running` is
    cur = _CHUNKS[]
    cur === nothing && return Dict{String,Any}("state" => "idle")
    out = Dict{String,Any}("chunk" => cur.current[], "chunks" => cur.chunks)
    if !istaskdone(cur.task)
        out["state"] = "running"
    elseif istaskfailed(cur.task)
        out["state"] = "failed"
        out["error"] = first(sprint(showerror, cur.task.result), 300)
    else
        out["state"] = "finished"
        out["ran"] = fetch(cur.task)
    end
    return out
end

"""
Run a collection now, a full one with `full`: for the telemetry view's buttons. `GC.gc(true)` sweeps
the whole heap only when the collection before it did not, so a full one asked for straight after
another full one is incremental; it is run again then, which is then full.
"""
function __slate_gc(; full::Bool = false)
    t = time_ns(); fs = Base.gc_num().full_sweep
    GC.gc(full)
    full && Base.gc_num().full_sweep == fs && GC.gc(true)
    return (; ms = round((time_ns() - t) / 1e6; digits = 1), full = Base.gc_num().full_sweep > fs)
end

# ── Telemetry: one sample every 2s — PUBbed on the stream socket (an attached hub sees it live)
# AND stamped into the `.stats` sidecar next to the worker script, atomically (the roster probe
# cats it, so an IDLE pool worker still shows cpu/rss in `list_remote_workers`). Linux /proc for
# cpu%/rss (remote workers are the audience); elsewhere cpu is -1 and rss falls back to maxrss.
# The memo-store walk is the one non-trivial sample, so it refreshes every 15th tick (~30s).
function _telemetry_loop!(stats_path::String)
    isempty(stats_path) || mkpath(dirname(stats_path))   # sidecar is remote-only; the PUB runs for every worker
    pagesz = Sys.islinux() ? Int(ccall(:sysconf, Clong, (Cint,), 30)) : 4096   # _SC_PAGESIZE
    clk    = Sys.islinux() ? Int(ccall(:sysconf, Clong, (Cint,), 2))  : 100   # _SC_CLK_TCK
    # macOS: proc_pid_rusage (libproc, unprivileged — no /proc, no Instruments, no root) gives CURRENT
    # RSS + cumulative user/system CPU time. Offsets from rusage_info_v0 (see perf_monitor_macos.jl).
    # The times are in Mach ticks, which are nanoseconds only on Intel: on Apple silicon a tick is
    # 125/3 ns, so the timebase converts them.
    tb = zeros(UInt32, 2)
    Sys.isapple() && ccall(:mach_timebase_info, Cint, (Ptr{UInt32},), tb)
    tick_ns = Sys.isapple() && tb[2] > 0 ? tb[1] / tb[2] : 1.0
    macos_rusage() = try
        buf = Vector{UInt8}(undef, 256)
        ccall(:proc_pid_rusage, Cint, (Cint, Cint, Ptr{UInt8}), Int32(getpid()), Cint(0), buf) == 0 || return nothing
        (user = reinterpret(UInt64, @view buf[17:24])[1],     # in Mach ticks
         sys  = reinterpret(UInt64, @view buf[25:32])[1],
         rss     = reinterpret(UInt64, @view buf[65:72])[1])
    catch; nothing; end
    cputime() = if Sys.islinux()
        try
            s = read("/proc/self/stat", String)
            rest = split(s[findlast(')', s)+2:end])     # stat fields from 3 on (comm may hold spaces)
            (parse(Int, rest[12]) + parse(Int, rest[13])) / clk   # utime + stime (fields 14/15)
        catch; -1.0; end
    elseif Sys.isapple()
        r = macos_rusage(); r === nothing ? -1.0 : (r.user + r.sys) * tick_ns / 1e9
    else
        -1.0                                            # Windows/other: no cheap cpu-time source → cpu% n/a
    end
    rssbytes() = if Sys.islinux()
        try; parse(Int, split(read("/proc/self/statm", String))[2]) * pagesz; catch; Int(Sys.maxrss()); end
    elseif Sys.isapple()
        r = macos_rusage(); r === nothing ? Int(Sys.maxrss()) : Int(r.rss)   # current RSS (not peak)
    else
        Int(Sys.maxrss())                               # Windows/other: peak RSS fallback
    end
    # SYSTEM-WIDE cpu — the whole HOST, not just this worker process — so a remote region shows what the
    # box is doing (a CUDA precompile pegging every core, a neighbour hogging it). Linux /proc/stat's
    # aggregate line → (busy, total) jiffies; the loop deltas them into a %. Non-Linux → n/a (loadavg
    # still rides along cross-platform).
    sysstat() = if Sys.islinux()
        try
            f = split(first(eachline("/proc/stat")))          # "cpu" user nice system idle iowait irq softirq steal …
            v = parse.(Int, f[2:end])
            total = sum(v); idle = v[4] + (length(v) >= 5 ? v[5] : 0)   # idle + iowait
            (total - idle, total)
        catch; (-1, -1); end
    else
        (-1, -1)
    end
    # The data root and the memo store's filesystem: what a long run fills. One entry per filesystem.
    disks() = try
        seen = Set{Tuple{Int,Int}}(); out = String[]
        root = strip(get(ENV, "KAIMONSLATE_DATADIR", ""))
        base = isempty(PARENT_PROJECT[]) ? "" : joinpath(PARENT_PROJECT[], "data")
        for (label, p) in (("data", isempty(root) ? base : String(root)), ("memo", dirname(_memo_dir())))
            (isempty(p) || !isdir(p)) && continue
            d = Base.diskstat(p)
            (d.total, d.available) in seen && continue
            push!(seen, (d.total, d.available))
            push!(out, "{\"label\":\"$label\",\"path\":\"" * replace(p, "\\" => "\\\\", "\"" => "\\\"") *
                       "\",\"free\":$(d.available),\"total\":$(d.total)}")
        end
        "[" * join(out, ",") * "]"
    catch
        "[]"
    end
    try; Base.cumulative_compile_timing(true); catch; end   # counted, so a cell's own @time leaves it on
    lastc = cputime(); lastw = time(); memo = -1; tick = 0; spin = 0; disk = "[]"
    g0 = Base.gc_num(); last_ttsp = g0.total_time_to_safepoint; last_gct = g0.total_time
    _gc_hook!(); gcseen = _GC_COUNT[]
    sys = try; SysSampler(); catch; nothing; end
    lastsb, lastst = sysstat()
    while true
        sleep(2.0)
        tick += 1
        c = cputime(); w = time()
        # A sample that comes late says this thread could not run. What held it: collections waiting
        # for a thread to reach a GC safepoint, collecting itself, or neither (this thread kept from
        # running by something else in the process). Logged here and sent with the sample.
        g = Base.gc_num()
        stall = ""
        if w - lastw > 6.0
            held = w - lastw - 2.0
            ttsp = (g.total_time_to_safepoint - last_ttsp) / 1e9
            gct = (g.total_time - last_gct) / 1e9
            @warn "slate telemetry: the sampler was held $(round(held; digits = 1))s" waiting_for_safepoint_s = round(ttsp; digits = 1) collecting_s = round(gct; digits = 1) max_time_to_safepoint_s = round(g.max_time_to_safepoint / 1e9; digits = 1)
            stall = ",\"stall\":{\"held_s\":$(round(held; digits = 1)),\"safepoint_s\":$(round(ttsp; digits = 1)),\"gc_s\":$(round(gct; digits = 1))}"
        end
        last_ttsp = g.total_time_to_safepoint; last_gct = g.total_time
        cpu = (c >= 0 && lastc >= 0 && w > lastw) ? round(100 * (c - lastc) / (w - lastw); digits = 1) : -1.0
        lastc = c; lastw = w
        (memo < 0 || tick % 15 == 0) && (memo = _dir_bytes(joinpath(_memo_dir(), "blobs")); disk = disks())
        # The LIVE running-cell ids — the per-eval heartbeat the hub reconciles against (a cell the hub
        # thinks is running but that's absent here is orphaned). Cheap: just the keys under the lock.
        runids = lock(_CANCEL_LOCK) do; [get(_RUN_CELLS, k, k) for k in keys(_RUNNING_TASKS)]; end
        evals = length(runids)
        # When this worker last had work, which only it can say: it sees every eval, whatever path
        # brought it. The hub used to infer this from cell dispatch and so missed anything else.
        evals > 0 && (_LAST_EVAL_AT[] = time_ns())
        # Spin-guard: an orphaned worker (hub restarted / connection died) can wedge a thread at ~one full
        # core forever — a userspace busy-loop that hogs the host while doing nothing useful. Detect the
        # wedge from three independent signals and self-terminate: HOT cpu, an EMPTY run set (no cell is
        # actually computing), and NO hub heartbeat for minutes (an attached kernel is pinged every few
        # seconds via __slate_running; silence ⇒ the hub has forgotten us). Warming/precompiling is exempt,
        # and a healthy idle worker sits near 0% cpu so it never trips. Require a sustained streak on top
        # of the heartbeat gap so a GC burst can't fire it. A task worker running a sweep's chunks is
        # working, not wedged, though no cell is: its chunks count as work.
        spin = (cpu > 70.0 && evals == 0 && !_running_chunks() && (time() - _LAST_HUB_REQ[]) > 300 &&
                !startswith(_WARM_STATUS[], "warming")) ? spin + 1 : 0
        if spin >= 15                                       # ~30s of hot-idle after ~5min of no hub contact ⇒ wedged orphan
            @error "slate worker: wedged orphan — a core pinned with no running eval and no hub heartbeat for minutes; exiting to free the host" cpu = cpu pid = getpid()
            flush(stdout); flush(stderr); exit(2)
        end
        running = "[" * join(("\"" * replace(String(id), "\\" => "\\\\", "\"" => "\\\"") * "\"" for id in runids), ",") * "]"
        gcms = round(Int, Base.gc_num().total_time / 1e6)
        gcev = ""
        if _GC_HOOKED[]
            j, gcseen = _gc_events(gcseen, time())
            gcev = ",\"gc\":" * j
        end
        warm = replace(_WARM_STATUS[], "\\" => "\\\\", "\"" => "\\\"")   # preload/precompile progress
        # System-wide load: host CPU% (delta), 1-min load average, and total/free RAM — the "in addition to
        # process-level" view for a region worker's whole box.
        sb, st = sysstat()
        syscpu = (st > 0 && lastst > 0 && st > lastst) ? round(100 * (sb - lastsb) / (st - lastst); digits = 1) : -1.0
        lastsb, lastst = sb, st
        load1 = try; round(Sys.loadavg()[1]; digits = 2); catch; -1.0; end
        smt = try; Int(Sys.total_memory()); catch; 0; end
        smf = try; Int(Sys.free_memory()); catch; 0; end
        gpus = try; gpu_sample_json(gpu_sample()); catch; "[]"; end
        hpj = try
            x = sys_sample!(sys)
            ",\"host\":$(sys_json(x.host)),\"proc\":$(sys_json(x.proc)),\"job\":$(sys_json(x.job))"
        catch
            ""
        end
        line = "{\"cpu\":$cpu,\"rss\":$(rssbytes()),\"gc_ms\":$gcms,\"evals\":$evals," *
               "\"running\":$running,\"warm\":\"$warm\",\"memo_bytes\":$memo," *
               "\"sys_cpu\":$syscpu,\"load1\":$load1,\"sys_mem_total\":$smt,\"sys_mem_free\":$smf," *
               "\"last_eval_mono\":$(_LAST_EVAL_AT[]),\"gpus\":$gpus,\"disks\":$disk$hpj$stall$gcev," *
               "\"ts\":$(round(Int, time()))}"
        try; KaimonGate._publish_stream("slate_telemetry", line); catch; end
        isempty(stats_path) || try                          # roster sidecar — remote workers only
            tmp = stats_path * ".tmp"
            write(tmp, line); mv(tmp, stats_path; force = true)
        catch
        end
    end
end

# An IO that mirrors writes to an inner stream (the worker's real stderr / log pipe) AND republishes each
# COMPLETED line over the gate stream as `slate_log`, so the hub can PUSH worker log records to open pages
# live (uniform for local + remote workers) instead of the browser polling the log file. Line-buffered:
# bytes accumulate until '\n', then the line (sans newline) is PUBbed. Thread-safe — many cells can log
# concurrently; the lock keeps one record from interleaving mid-line in the buffer.
mutable struct _LogTee <: IO
    inner::IO
    buf::IOBuffer
    lock::ReentrantLock
end
_LogTee(inner::IO) = _LogTee(inner, IOBuffer(), ReentrantLock())
function Base.unsafe_write(t::_LogTee, p::Ptr{UInt8}, n::UInt)
    lock(t.lock) do
        r = unsafe_write(t.inner, p, n)      # mirror verbatim to the real stream (file logging intact) — inside
        for i in 1:n                         # the lock so concurrent records can't interleave in the file or buffer
            b = unsafe_load(p, i)
            if b == UInt8('\n')
                line = String(take!(t.buf))
                isempty(line) || (try; KaimonGate._publish_stream("slate_log", line); catch; end)
            else
                write(t.buf, b)
            end
        end
        return r
    end
end
Base.flush(t::_LogTee) = flush(t.inner)
Base.isopen(t::_LogTee) = isopen(t.inner)
Base.get(t::_LogTee, k, d) = get(t.inner, k, d)   # IOContext property probing (e.g. :color) delegates through

# A process started from a sysimage inherits each package global as it was when the image was saved.
# GPUCompiler sets up LLVM's targets once per process, behind a flag that a compile during the image's
# build leaves set; a worker from that image would skip the setup and find no GPU target. Cleared at
# boot, the first compile here does it. A GPUCompiler loaded later starts with it clear anyway.
function _reset_image_once_flags!()
    for (id, m) in Base.loaded_modules
        id.name == "GPUCompiler" && isdefined(m, :__llvm_initialized) || continue
        try; getfield(m, :__llvm_initialized)[] = false; catch; end
    end
    return nothing
end

"""
    start(; host="127.0.0.1", port, stream_port)

Run the worker gate over TCP, exposing the capture tools. Blocks (this is the
worker process's main loop). `warm_deps=true` (pool workers) background-imports every direct
dep of the active project so package-load time is paid while idle; `stats_path` (remote
workers) turns on the 2s telemetry sampler writing that sidecar + PUBbing `slate_telemetry`.
"""
# The bodies of the tasks `start` spawns, as named functions so the package image can hold them
# compiled (see `_precompile_start`). A body left as a closure compiled when its task started, which is
# the moment the gate opens and the hub's handshake needs the compiler.
function _deferred_src_watcher()
    _after_hub_attached()
    try; _start_src_watcher(); catch e; @warn "slate worker: src-watcher start failed" exception = e; end
end

function _blob_channel(host::String, blob_bind::String, blob_free_port::Bool, data_port::Int, blob_curve::Bool)
    sleep(5)   # DEFERRED: another CURVE-server setup; keep it out of the hub's handshake window
    # The blob server binds `blob_bind` when given (remote workers → 0.0.0.0 so same-subnet PEERS can
    # reach it for direct pulls) else the gate's `host` (local → loopback). CURVE-protected regardless
    # (a peer must hold the server key to even handshake), so exposing it on a firewalled cloud subnet
    # is safe; peer allow-listing over :tunnel is the follow-on hardening.
    #
    # PORT SELECTION. A `:tunnel` worker's blob channel has no firewall/peer-dial constraint (the hub
    # discovers the port via `__slate_ports` and bridges it over ssh), so it binds a VERIFIED-FREE port
    # up front (`blob_free_port`) rather than the hub-assigned `gate+2` — a co-tenant holding `gate+2` on
    # a shared host then can't stall it (the old bug: same-port retries never cleared sustained
    # contention, so the worker ran blob-LESS for life and every pull FROM it relayed / an ssh-bridge
    # stalled). A `:direct` worker MUST bind the pinned `gate+2` (firewall-opened + dialed directly by
    # peers), so it keeps that port; a warm respawn / reap-replace can briefly RACE the predecessor's
    # not-yet-released socket there, so retry the SAME port a few times, then give up loudly.
    # `_blob_server!` only returns on shutdown, so reaching past it means a clean stop, not a bind failure.
    bind_host = isempty(blob_bind) ? host : blob_bind
    port_try = blob_free_port ? _free_local_port() : data_port
    for attempt in 1:12
        try
            _blob_server!(bind_host, port_try; curve = blob_curve)
            break
        catch e
            if !occursin("Address already in use", sprint(showerror, e))
                @warn "slate worker: blob channel died" port = port_try exception = e
                break
            end
            if blob_free_port
                port_try = _free_local_port()   # a just-probed-free port lost a rare race — pick another
                @info "slate worker: blob port raced, re-picking a free port" port = port_try attempt = attempt
                sleep(0.2)
            elseif attempt < 12
                @info "slate worker: blob port busy (pinned), retrying" port = port_try attempt = attempt
                sleep(1.5)
            else
                @warn "slate worker: blob channel gave up — pinned port stayed busy" port = port_try
            end
        end
    end
end

_xfer_executor_task() = try; _xfer_executor!(); catch e
    @warn "slate worker: transfer executor died" exception = e
end

# Process exit closes every libuv handle, so a task asleep in `sleep` wakes with an EOFError from its
# closed timer. That is the loop ending with the process, not a failure.
_closed_at_exit(e) = e isa EOFError

_ssh_fwd_reaper() = try
    while true; sleep(30); _ssh_fwd_reap_idle!(); end
catch e
    _closed_at_exit(e) || @warn "slate worker: ssh-forward reaper died" exception = e
end

# The gate's shutdown hook: the hub asked this worker to exit. Julia's atexit hooks run and output is
# flushed, then the process ends without the C runtime's exit teardown. Threads still inside native
# code segfault when that teardown frees what they are running.
function _exit_on_shutdown()
    try; Base._atexit(Cint(0)); catch; end
    try; flush(stdout); flush(stderr); catch; end
    @static if Sys.iswindows()
        ccall((:ExitProcess, "kernel32"), stdcall, Cvoid, (UInt32,), UInt32(0))
    else
        ccall(:_exit, Cvoid, (Cint,), Cint(0))
    end
end

# Prewarm the eval path: the package image holds most of what the first run through
# `_eval_one`/`run_capture` compiles; this pays for what it does not, which otherwise lands under the
# user's first cell. Deferred until the hub has attached. A real eval arriving mid-prewarm serializes
# with it harmlessly, and an idle-spawned worker (warm pool, detach target) has it paid before anyone
# attaches. "1 + 1" writes no globals.
function _prewarm_eval()
    try
        _after_hub_attached()
        t0 = time()
        # Through the TOOL entry point (not _eval_one) so the wrapper + cancel-registry +
        # kwarg path compile too — the layers a real first request would otherwise JIT.
        __slate_eval("1 + 1"; filename = "cell:__prewarm__")
        @info "slate worker: eval pipeline prewarmed" ms = round(Int, (time() - t0) * 1000)
    catch e
        @warn "slate worker: prewarm failed (harmless — first cell just pays the JIT)" exception = e
    end
end

# Pool warmth: pay package-load time NOW, while idle — import every direct dep of the active project
# (which provisioning populated from the preload env). A failing dep is logged, not fatal: the
# adopting notebook's own `using` cell will surface the real error with context.
function _warm_deps()
    try
        t0 = time(); n = 0
        names = [nm for nm in sort!(collect(keys(Pkg.project().dependencies)))
                 if !(nm in _INFRA_DEPS)]
        total = length(names)
        for name in names
            _WARM_STATUS[] = "warming $(n)/$(total) · $(name)"   # live status → telemetry → the pool UI
            try
                Base.require(Main, Symbol(name)); n += 1          # loads + precompiles if needed
            catch e
                @warn "slate worker: warm-deps import failed" pkg = name exception = e
            end
        end
        _WARM_STATUS[] = "ready · $(n) pkgs · $(round(Int, (time() - t0) * 1000))ms"
        @info "slate worker: warm deps loaded" pkgs = n ms = round(Int, (time() - t0) * 1000)
    catch e
        _WARM_STATUS[] = "warm failed"
        @warn "slate worker: warm-deps pass died" exception = e
    end
end

_prepare_env_task() = try; with_env_work(_prepare_env!); catch e
    @warn "slate worker: prepare pass died" exception = e
end

# Set while the boot's prepare pass runs, from before the gate opens, so no cell can start ahead of it.
const _PREPARING = Ref{Union{Nothing,Base.Event}}(nothing)
_await_prepare() = (ev = _PREPARING[]; ev === nothing || wait(ev); nothing)
function _start_prepare!(ev::Base.Event)
    try
        _prepare_env_task()
    finally
        _PREPARING[] = nothing
        notify(ev)
    end
end

_telemetry_task(stats_path::String) = try; _telemetry_loop!(stats_path); catch e
    _closed_at_exit(e) || @warn "slate worker: telemetry sampler died" exception = e
end

# The worker log's logger: timestamps every record (the default logger emits none), on the stream
# `start` hands it. Its heads read `┌ Info 18:47:51: …` (`log_record_prefix`, capture.jl).
_worker_logger(io::IO) = Logging.ConsoleLogger(io, Logging.Info;
    meta_formatter = (lvl, m, g, id, f, l) -> begin
        c, pre, suf = Logging.default_metafmt(lvl, m, g, id, f, l)
        (c, log_record_prefix(pre, Dates.format(Dates.now(), "HH:MM:SS")), suf)
    end)

# The notebook's environment comes first on the load path, so a package there that holds
# SlateExtensionsBase back shadows the worker's own copy. The hub checks the manifest before it
# starts a worker (`slate_version_gap`); this catches what loads all the same.
function _check_seb_version()
    floor, v = worker_seb_floor(), pkgversion(SlateExtensionsBase)
    (floor === nothing || v === nothing || v >= floor) && return nothing
    error("the environment at $(dirname(Base.active_project())) resolves SlateExtensionsBase $v, which this " *
          "Slate cannot run with: it needs SlateExtensionsBase $floor or later. Update KaimonSlate in that " *
          "environment; `Pkg.why(\"SlateExtensionsBase\")` there names what holds it back.")
end

function start(; host::String = "127.0.0.1", port::Int, stream_port::Int,
               curve::Bool = false, allowed_clients::Vector{String} = String[],
               data_port::Int = 0, warm_deps::Bool = false, stats_path::String = "",
               blob_curve::Bool = true, blob_bind::String = "", blob_free_port::Bool = false,
               dedicated_threads::Bool = true)
    _check_seb_version()
    # A Pkg operation in this process does not precompile; `_after_env_change!` runs the subprocess
    # pass instead.
    ENV["JULIA_PKG_PRECOMPILE_AUTO"] = "0"
    _STREAM_PORT[] = stream_port   # publish for `__slate_ports` (hub-assigned today; the hub owns only the gate)
    _start_emit_channel!()         # before the gate serves, so `__slate_ports` always reports it
    _reset_image_once_flags!()
    # Install the task-demux as stdout/stderr + a task-local capture display, so cell evaluators can
    # run CONCURRENTLY in this one process while each captures its own output (see demux.jl, capture.jl
    # DemuxCapture). Non-cell output falls through to the real streams (the worker log). Once installed,
    # all cell capture in this process MUST use DemuxCapture (RedirectCapture's restore can't redirect
    # back to the custom IO).
    try; install_demux!(); pushdisplay(_DemuxDisplay()); catch e; @warn "slate: demux install failed" exception = e; end
    # Timestamp every worker log record (local file + remote tail) so a bring-up / eval is legible after
    # the fact — the default logger emits none. The clock follows the level (`_worker_logger`).
    try
        # Tee the log stream so every formatted record ALSO PUBs on `slate_log` (→ hub → the worker popup,
        # live) while still writing to the worker-<port>.log file. Mirrors the pipe that `worker_log_tail`
        # reads, so the pushed lines and the polled snapshot are the same text.
        #
        # Base's own logger type, not a wrapper: GPUCompiler asks the GLOBAL logger for its level from
        # inside type inference, in a fixed world, and a logger type defined by a package loaded after
        # that world has no method there. A cell's own logger (capture.jl) is task-local, and is where
        # a cell's "Replacing docs" warnings are dropped.
        Base.global_logger(_worker_logger(_LogTee(stderr)))
    catch e; @warn "slate: timestamp logger install failed" exception = e; end
    # `curve`/`allowed_clients` are set for every worker a hub spawns, local or remote: the hub dials
    # with THIS gate's CURVE server key and the gate allow-lists the hub's client key — mutual auth.
    # Loopback alone is no boundary on a shared machine. Only a worker started by hand (attached, not
    # spawned) runs without them.
    # A cluster prompt raised in here has to reach the hub's dialog; nothing in this process has one.
    try; _install_sshop_delegate!(); catch e; @warn "slate: cluster delegate install failed" exception = e; end
    # The worker's own thread pools, started before the port opens, and the gate routing requests onto
    # them (see `_route_request`). With a KaimonGate that has no `set_request_router!`, every request
    # still gets a `:default` task.
    if dedicated_threads
        try; _start_worker_pools!(); catch e; @warn "slate: worker thread pools failed to start; using the built-in pools" exception = e; end
    end
    isdefined(KaimonGate, :set_request_router!) && KaimonGate.set_request_router!(_route_request)
    # DEFERRED (~5s): Revise/src-watcher setup is heavy compilation; running it now would contend for
    # the codegen lock with the hub's CURVE handshake in the first seconds after the port opens (the
    # handshake path is precompiled but still needs the lock free to run fast). Let the attach win the
    # quiet CPU first, then set up hot-reload.
    Threads.@spawn _deferred_src_watcher()
    # The blob data channel (port+2): bulk memo transfer that never queues ahead of cell results.
    # ALWAYS CURVE (decoupled from hub transport): allow-listed on :direct (its OWN Slate-side ZAP
    # handler + allow-file, not the gate's), encryption-only behind SSH on :tunnel. No plaintext blob
    # path on any worker. Needs the memo/CAS layer (MemoStore + codecs) — memo-off means no store to serve.
    data_port > 0 && _MEMO_OK &&
        _spawn_infra(() -> _blob_channel(host, blob_bind, blob_free_port, data_port, blob_curve))
    # Dedicated transfer executor — pumps queued peer pulls (verb `X`) on an infrastructure thread, off
    # the gate loop and off the blob serve loop (TRANSFER_CONTROL_PLAN Mode A). One task = serial per worker.
    data_port > 0 && _MEMO_OK && _spawn_infra(_xfer_executor_task)
    # Reap idle/dead pooled ssh forwards so a peer pair that stops transferring releases its held SSH
    # connection; kill them all on shutdown so exit never orphans the standing ssh children.
    if data_port > 0 && _MEMO_OK
        atexit(_ssh_fwd_killall!)
        _spawn_infra(_ssh_fwd_reaper)
    end
    # The gate opens LAST. A hub dials as soon as the port accepts (it asks over its ssh session), and
    # the handshake that follows needs compiled code; while this function was still compiling the
    # tasks above, that handshake waited behind it and the hub's dial sat out its whole ping timeout.
    # Opened here, the port accepts only when the worker can answer at once.
    prep = warm_deps ? nothing : Base.Event()
    _PREPARING[] = prep
    _install_peer_hooks!()      # before the gate opens: no peer is admitted until the owner's hub sets a policy
    _blog("start(): entering KaimonGate.serve")
    KaimonGate.serve(; mode = :tcp, host = host, port = port, stream_port = stream_port,
                     tools = tools(), force = true, allow_mirror = false,
                     allow_restart = false, spawned_by = "slate", on_shutdown = _exit_on_shutdown,
                     curve = curve, allowed_clients = allowed_clients, _owner_wake_kw()...)
    _blog("start(): gate SERVING — port reachable (hub can dial now)")
    @info "slate worker: ready" port = port tools = length(tools()) revise = isdefined(Main, :Revise)
    # A memo-off worker used to be SILENT (every store/restore just returned early) — the single
    # hardest-to-spot degradation, since cells still run fine and only recompute. Say it once, loudly.
    _MEMO_OK || @warn "slate worker: durable memo DISABLED — cache tags and restores are no-ops" exception = _MEMO_ERR[]
    (_MEMO_OK && !_SWEEP_OK) && @warn "slate worker: batch fabric unavailable — @sweep is not defined" exception = _SWEEP_ERR[]
    Threads.@spawn _prewarm_eval()
    warm_deps && Threads.@spawn _warm_deps()
    # Cold-env narration (attached workers; pool workers already warm via `warm_deps` above). If this
    # notebook's project isn't precompiled — the classic slow Makie open — precompile it in the background
    # NOW and stream structured progress, so a cold open reads as "Preparing packages · precompiling k/N"
    # instead of a frozen "Running 0/N". Cells wait for it; a warm env is a near-instant no-op.
    prep === nothing || Threads.@spawn _start_prepare!(prep)
    # Sample every worker — local kernels too. The `.stats` sidecar is still remote-only (empty
    # stats_path skips it), but the `slate_telemetry` PUB now flows from every worker process, so the
    # hub's watchdog can see cpu/rss/gc on a local kernel and not just remote regions.
    # On the control-plane threads, or `:interactive` without them: Julia never preempts a task, so a
    # sampler in the default pool waits behind cells that keep every default thread busy (BLAS calls,
    # tight loops), and a worker that is working hard would look silent.
    _spawn_infra(() -> _telemetry_task(stats_path))
    # `serve` runs the message loop on a spawned thread and returns — but this is
    # a non-interactive `-e` process, so we must block to keep it alive until a
    # remote `:shutdown` (which calls `exit(0)` from the gate task). Flush each
    # tick so stdout/stderr (block-buffered when piped, not a TTY) reaches the
    # parent's log reader live rather than only on exit/crash.
    while true
        flush(stdout); flush(stderr)
        sleep(1)
    end
end


# The gate's event-driven request loop, where this KaimonGate has one: each reply goes out as soon as
# it is ready, which is what a cell run's sequence of requests waits on. Left to
# KAIMON_GATE_OWNER_WAKE when that is set, so it can still be switched off.
_owner_wake_kw() = hasmethod(KaimonGate.serve, Tuple{}, (:owner_wake,)) && !haskey(ENV, "KAIMON_GATE_OWNER_WAKE") ?
                   (; owner_wake = true) : (;)

# Precompile workload, run while this module is compiled into a package image so a worker does not
# compile these paths at boot. Cells go into `_WarmNS` because precompilation can only evaluate into
# the module being compiled; `__init__` replaces it.
module _WarmNS end

# The gate a hub dials: serve it as `start` does (CURVE, allow-listed), then connect the way the hub
# does and make the calls it makes on attach. Its keys and session files go to a throwaway cache dir.
function _gate_workload()
    ZMQ = KaimonGate.ZMQ
    cache = mktempdir()
    old = get(ENV, "XDG_CACHE_HOME", nothing)
    ENV["XDG_CACHE_HOME"] = cache
    ctx = sock = nothing
    try
        cpub, csec = KaimonGate.curve_keypair()
        # Port 0: the gate binds ports the OS hands it, so no other process can take them first.
        redirect_stdout(devnull) do
            KaimonGate.serve(; mode = :tcp, host = "127.0.0.1", port = 0, stream_port = 0,
                             tools = tools(), force = true, allow_mirror = false,
                             allow_restart = false, spawned_by = "slate",
                             curve = true, allowed_clients = [cpub], _owner_wake_kw()...)
        end
        port = KaimonGate._tcp_port()
        ctx = ZMQ.Context()
        sock = ZMQ.Socket(ctx, ZMQ.DEALER)
        KaimonGate.make_curve_client!(sock, KaimonGate._curve_server_public(), cpub, csec)
        sock.rcvtimeo = 60_000   # a cold handshake on a slow CPU takes seconds
        sock.linger = 0
        ZMQ.connect(sock, "tcp://127.0.0.1:$port")
        reqs = ((type = :ping,), (type = :list_tools,),
                (type = :tool_call, name = "__slate_ports", arguments = Dict{String,Any}()),
                (type = :tool_call, name = "__slate_running", arguments = Dict{String,Any}()))
        for req in reqs
            io = IOBuffer(); Serialization.serialize(io, req)
            ZMQ.send(sock, UInt8[0x01]; more = true)
            ZMQ.send(sock, take!(io))
            ZMQ.recv(sock)
            while sock.rcvmore; ZMQ.recv(sock); end
        end
        # What ran above ran on the gate's own tasks, through `invokelatest`, and an image keeps another
        # package's compiled code only when this package's code reaches it. Name it so it is kept: the
        # requests' handler, and the bodies of the gate's tasks.
        for req in reqs
            precompile(KaimonGate.handle_message, (typeof(req),))
            precompile(Serialization.serialize, (IOBuffer, typeof(KaimonGate.handle_message(req))))
        end
        for acc in (:_gate_task, :_zap_task, :_stream_task)
            t = isdefined(KaimonGate, acc) ? getfield(KaimonGate, acc)() : nothing
            t isa Task && precompile(t.code, ())
        end
    finally
        sock === nothing || close(sock)
        ctx === nothing || close(ctx)
        # The ZAP handler notices its closed socket on its next receive timeout. Wait for it, or the
        # image build waits on its open poll handle.
        zap = isdefined(KaimonGate, :_zap_task) ? KaimonGate._zap_task() : nothing
        # The gate's owner-wake tick closes itself on its first firing after the gate stops. Wait
        # for that too.
        wake = isdefined(KaimonGate, :_GATE_WAKE) ? KaimonGate._GATE_WAKE[] : nothing
        redirect_stdout(KaimonGate.stop, devnull)
        zap === nothing || timedwait(() -> istaskdone(zap), 5.0)
        tick = hasproperty(wake, :tick) ? wake.tick : nothing
        tick isa Timer && timedwait(() -> !isopen(tick), 5.0)
        old === nothing ? delete!(ENV, "XDG_CACHE_HOME") : (ENV["XDG_CACHE_HOME"] = old)
        rm(cache; recursive = true, force = true)
    end
end

# `start` and the bodies of the tasks it spawns. Only compiled, never run: they serve, bind ports and
# loop forever. The logger calls are Base's, specialized for the worker's logger.
function _precompile_start()
    precompile(Core.kwcall, (NamedTuple{(:host, :port, :stream_port, :curve, :allowed_clients, :data_port,
                                         :warm_deps, :stats_path, :blob_curve, :blob_bind, :blob_free_port),
                                        Tuple{String, Int, Int, Bool, Vector{String}, Int, Bool, String, Bool,
                                              String, Bool}}, typeof(start)))
    precompile(_deferred_src_watcher, ())
    precompile(_blob_channel, (String, String, Bool, Int, Bool))
    precompile(_xfer_executor_task, ())
    precompile(_ssh_fwd_reaper, ())
    precompile(_prewarm_eval, ())
    precompile(_warm_deps, ())
    precompile(_prepare_env_task, ())
    precompile(_telemetry_task, (String,))
    # The profiler's own steps inside a profiled run, so they are not compiled in the middle of it.
    precompile(_toplevel_only, (Expr,))
    precompile(_prof_mark, (Int,))
    precompile(_read_trace!, (Dict{String,Any}, String))
    precompile(_gc_poll!, ())
    precompile(_gc_events, (Int, Float64))
    precompile(_worker_logger, (_LogTee,))
    precompile(Tuple{typeof(Base.CoreLogging.shouldlog), Logging.ConsoleLogger, Logging.LogLevel, Module, Symbol, Symbol})
    precompile(Tuple{typeof(Base.CoreLogging.handle_message), Logging.ConsoleLogger, Logging.LogLevel, Vararg{Any, 6}})
    precompile(Base.unsafe_write, (_LogTee, Ptr{UInt8}, UInt))
end

if ccall(:jl_generating_output, Cint, ()) == 1
    _precompile_start()
    try
        _NS[] = _new_ns(_WarmNS)
        # Their "ran cell" records go nowhere: output during precompilation is reported as a warning.
        Logging.with_logger(Logging.ConsoleLogger(devnull)) do
            __slate_eval("1 + 1"; filename = "cell:__prewarm__")
            __slate_eval("x = sum(rand(10)); x"; filename = "cell:__prewarm__")
        end
    catch e
        @warn "SlateWorker precompile workload (eval) failed" exception = (e, catch_backtrace())
    end
    try
        _gate_workload()
    catch e
        @warn "SlateWorker precompile workload (gate) failed" exception = (e, catch_backtrace())
    end
end

