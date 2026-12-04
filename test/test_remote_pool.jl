# Unit tests for the remote bookkeeping (src/remote.jl + gate_kernel.jl): the port allocator
# (3-port stride, roster floor), the global region registry + warm-worker adoption matching, the
# claim set, parked-connection bookkeeping, and manifest parsing. Pure/local — no ssh, no
# workers; roster entries are hand-built Dicts shaped like `list_remote_workers` output.
using ReTest
import Sockets   # squat on a port to prove the allocator probes before handing one out
import Dates     # a file time for `touch` in UTC
import Pkg       # Pkg.TOML — read back the Project.toml the devpath script rewrites

include(joinpath(@__DIR__, "..", "src", "engine.jl"))
using .ReportEngine
const RE = ReportEngine

# A roster entry as `list_remote_workers` returns it. Region/hub default to an adoptable-by-us shape.
mkworker(port; alive = true, state = "idle", region = "testreg", hub = gethostname(),
         owner = RE.worker_owner_tag(),   # spawned by THIS hub — the ownership testset varies it
         transport = "tunnel", project = "~/.cache/kaimonslate/remote/examples",
         stream_port = port + 1) = Dict{String,Any}(
    "port" => port, "alive" => alive, "state" => state, "lastActivity" => 0, "logBytes" => 0,
    "stateSince" => 0, "stats" => "",
    "manifest" => "{\"notebook\":\"\",\"region\":\"$region\",\"hub\":\"$hub\",\"owner\":\"$owner\"," *
                  "\"transport\":\"$transport\",\"project\":\"$project\",\"stream_port\":\"$stream_port\"}")

@testset "remote pool + park bookkeeping" begin

    @testset "_next_ports: 3-port stride, floor pushes past a live roster" begin
        # reserve=3: the :direct-transport stride (blob pinned at gate+2, so the NEXT worker's
        # gate must clear it). The default (reserve=2) is for local/:tunnel workers, whose blob
        # never lands at a fixed offset — see the reserve= doc at gate_kernel.jl's _next_ports.
        base, bstream = RE._next_ports(reserve = 3)
        nxt, _ = RE._next_ports(reserve = 3)
        # `>=`, not `==`: the allocator PROBES and skips a block whose ports are in use, so on a
        # machine with anything squatting in 9100-9999 — a normal state, since that is where live
        # workers live — it advances further than one stride. The invariant that matters is that
        # consecutive blocks never overlap; a 2-stride here would hand the next worker's gate the
        # previous one's data port.
        @test nxt - base >= 3                               # main/stream/data → stride 3, not 2
        @test bstream == base + 1
        floored, _ = RE._next_ports(floor = nxt + 100, reserve = 3)
        @test floored >= nxt + 100
        @test first(RE._next_ports(reserve = 3)) >= floored + 3   # counter advanced FROM the floor
        @test first(RE._next_ports(floor = 1)) > 9100       # a low floor never rewinds the counter
    end

    @testset "_next_ports never hands out a port already in use" begin
        # The bug this guards: the counter is module state, so an extension restart rewinds it to the
        # base while WARM WORKERS SURVIVE, and the next spawns walk back over ports still held. Only
        # the GATE port fails loudly on reuse (the worker's own bind errors). The STREAM port is
        # silent — the hub DIALS it, so its SUB socket lands on another worker's PUB and the notebook
        # loses every stream frame while its calls keep working.
        p, _ = RE._next_ports()
        squat = Sockets.listen(Sockets.localhost, p + 2)     # hold where the NEXT block would land
        try
            @test !RE._port_free(p + 2)                      # the probe sees it
            RE._GATE_PORT[] = p + 2                          # rewind, as an extension restart does
            got, stream = RE._next_ports()
            @test got != p + 2                               # …so the held block is skipped
            @test stream == got + 1
            @test RE._port_free(got) && RE._port_free(stream)
        finally
            close(squat)
        end
    end

    @testset "_next_ports skips what the far host already has listening" begin
        # `_port_free` probes THIS process's loopback, which is the wrong machine for a remote
        # worker, and `_port_floor` only knows Slate's own roster. `taken` carries what the far host
        # actually has listening, whoever owns it.
        #
        # `ss`/`netstat` write the local address as host:port on Linux and host.port on BSD; it is
        # the only column followed by whitespace, since the peer column ends the line.
        got = RE._listen_ports("""
        LISTEN 0      4096   127.0.0.53%lo:53         0.0.0.0:*
        LISTEN 0      128          0.0.0.0:9100       0.0.0.0:*
        LISTEN 0      128             [::]:9101          [::]:*
        """)
        @test 53 in got && 9100 in got && 9101 in got
        @test RE._listen_ports("tcp4 0 0 *.9200 *.* LISTEN") == Set([9200])
        @test isempty(RE._listen_ports(""))

        # A block is refused if ANY port in it is taken, not only the gate port.
        p, _ = RE._next_ports(reserve = 2)
        @test RE._next_ports(floor = p + 2, reserve = 2, taken = Set([p + 3]))[1] > p + 3

        # A spawn in FLIGHT is invisible to both guards: nothing is listening yet, and the roster
        # entry is written only after a successful dial — across a remote julia boot, which
        # `_dial_deadline_cold` sizes in tens of seconds. Two hubs on one login node would both see
        # the block as free. The worker's script is written as `worker-<port>.jl` before its julia
        # starts, so on a shared home that file is the reservation.
        sp = RE._spawning_ports("/h/.cache/kaimonslate/worker/worker-9148.jl\n" *
                                "/h/.cache/kaimonslate/worker/worker-9200.jl")
        @test sort(collect(sp)) == [9148, 9149, 9150, 9200, 9201, 9202]   # the BLOCK, not one port
        @test isempty(RE._spawning_ports(""))
        @test isempty(RE._spawning_ports("/h/worker-notaport.jl"))
        # The two halves of the probe are read apart, so a path never reads as a listening port.
        @test isempty(RE._listen_ports("/h/.cache/kaimonslate/worker/worker-9148.jl"))

        # A cold spawn reads both from one command; run it in a local shell against a fake home.
        mktempdir() do home
            wd = mkpath(joinpath(home, RE._REMOTE_WORKER))
            write(joinpath(wd, "worker-9300.jl"), "")
            write(joinpath(wd, "worker-9300.json"), "{\"notebook\":\"nb\"}")
            script = RE._busy_ports_sh() * "\n" * RE._workers_probe_sh()
            out = read(setenv(`sh -c $script`, merge(ENV, Dict("HOME" => home)); dir = home), String)
            busy, roster = RE._parse_survey(out)
            @test issubset(9300:9302, busy)
            @test length(roster) == 1 && roster[1]["port"] == 9300 && roster[1]["alive"] == false

            # A start asks for its provisioning state in the same command.
            rdir = mkpath(joinpath(home, RE._runtime_dir()))
            write(joinpath(rdir, RE._RUNTIME_READY), "k")
            # No julia on PATH: a launcher started under a fresh HOME sets itself up first, which is slow.
            survey(script) = read(setenv(`sh -c $script`, merge(ENV, Dict("HOME" => home, "PATH" => "/usr/bin:/bin")); dir = home), String)
            sv = RE._parse_start_survey(survey(RE._host_state_script("x") * "echo '" * RE._SURVEY_SPLIT * "'\n" * script))
            @test sv.state["runtime"] == "1" && haskey(sv.state, "env")
            @test issubset(9300:9302, sv.busy) && only(sv.roster)["port"] == 9300
            @test !haskey(sv.state, "alive")                     # the roster stays out of the state
        end

        # A worker on a compute node is invisible to the login node's `pgrep`; its stats sidecar, on
        # the shared filesystem, is what says it is alive. A record quiet for an hour is collected.
        mktempdir() do home
            wd = mkpath(joinpath(home, RE._REMOTE_WORKER))
            for p in (9400, 9410, 9420)
                write(joinpath(wd, "worker-$p.json"), "{\"notebook\":\"nb\"}")
                write(joinpath(wd, "worker-$p.log"), "x")
            end
            write(joinpath(wd, "worker-9400.stats"), "{}")                    # written just now
            write(joinpath(wd, "worker-9410.stats"), "{}")
            # In UTC: a local time is ambiguous in the hour a clock goes back, and `touch` may pick the later one.
            touch_at(f, ago) = run(setenv(`touch -t $(Dates.format(Dates.unix2datetime(time() - ago), "yyyymmddHHMM.SS")) $(joinpath(wd, f))`,
                                          merge(ENV, Dict("TZ" => "UTC0"))))
            touch_at("worker-9410.stats", 600); touch_at("worker-9410.log", 600)   # stopped ten minutes ago
            touch_at("worker-9420.log", 7200)                                       # stopped two hours ago
            out = read(setenv(`sh -c $(RE._workers_probe_sh())`, merge(ENV, Dict("HOME" => home)); dir = home), String)
            alive = Dict(w["port"] => w["alive"] for w in RE._parse_workers(out))
            @test alive == Dict(9400 => true, 9410 => false)
            @test !isfile(joinpath(wd, "worker-9420.json")) && isfile(joinpath(wd, "worker-9420.log"))
        end

        # For a worker that binds on ANOTHER machine, this one's loopback is not the question.
        # Holding a port here must not make the allocator skip it over there.
        q, _ = RE._next_ports(reserve = 2)
        squat = Sockets.listen(Sockets.localhost, q + 2)
        try
            RE._GATE_PORT[] = q + 2
            @test RE._next_ports(reserve = 2, probe = false)[1] == q + 2   # remote: not our port
            RE._GATE_PORT[] = q + 2
            @test RE._next_ports(reserve = 2)[1] != q + 2                  # local: still ours
        finally
            close(squat)
        end
    end

    @testset "a spawn that loses the port race picks another block" begin
        # The window between picking a port and the worker binding it is a remote julia boot, which
        # no amount of probing closes. So the answer is to notice and pick again — but only for the
        # one cause retrying can fix. The worker logs the bind failure before it exits; anything
        # else means retrying would just be a slower way to fail.
        @test RE._bind_conflict(sc -> (true, "ERROR: Address already in use (EADDRINUSE)"), 9100)
        @test !RE._bind_conflict(sc -> (true, "ERROR: LoadError: UndefVarError: `foo`"), 9100)
        @test !RE._bind_conflict(sc -> (false, ""), 9100)          # host unreachable ≠ port taken
        @test !RE._bind_conflict(sc -> error("boom"), 9100)        # …nor does the probe itself throw
        # It reads THAT worker's log, so a busy neighbour's is not mistaken for ours.
        seen = String[]
        RE._bind_conflict(sc -> (push!(seen, sc); (true, "")), 9137)
        @test occursin("worker-9137.log", seen[1]) && occursin("tail", seen[1])

        # A port the target NAMES was opened in a firewall for this worker, so moving it silently
        # would trade a loud failure for a quiet one. `:direct`'s port is the base of a stride.
        @test RE._port_movable(RE.RemoteTarget("h"))                                   # auto
        @test RE._port_movable(RE.RemoteTarget("h"; transport = :direct, port = 9400))  # a hint
        @test !RE._port_movable(RE.RemoteTarget("h"; transport = :tunnel, port = 9400)) # a pin
        # A region's base is a stride on either transport, so a taken port there moves on.
        @test RE._port_movable(RE.RemoteTarget("h"; transport = :tunnel, port = 9400, region = "gpu"))
    end

    @testset "a region's base stride skips ports the host already has in use" begin
        # A socket a dead worker left behind is in no roster, so only the host's own listing sees it.
        @test RE._base_port_slots(9400, 2; roster = Any[], taken = Set([9401])) == [(9403, 9404), (9406, 9407)]
        @test RE._base_port_slots(9400, 1; roster = Any[mkworker(9400)], taken = Set([9405])) == [(9406, 9407)]
        @test RE._base_port_slots(9400, 1; roster = Any[]) == [(9400, 9401)]
    end

    @testset "_port_floor: above every live worker's 3-port block; dead ports are free" begin
        @test RE._port_floor("h"; workers = Any[]) == 0
        ws = Any[mkworker(9100), mkworker(9106; alive = false), mkworker(9103)]
        @test RE._port_floor("h"; workers = ws) == 9103 + 2 + 1   # 9106 is dead → its block is free
    end

    @testset "region registry: round-trip, listing, target keyed by preload basename" begin
        name = "__regtest-$(getpid())__"
        withenv("KAIMONSLATE_CONFIG_HOME" => mktempdir()) do   # isolate regions.json from the real one
            RE.region_set!(name; host = "h1", transport = :direct, base_port = 9200,
                           preload = "/tmp/My Proj", data_root = "/scratch/flights", warm = 2, threads = "8,1")
            r = RE.region_get(name)
            @test r.host == "h1" && r.warm == 2 && r.transport === :direct && r.base_port == 9200
            @test r.preload == "/tmp/My Proj" && r.data_root == "/scratch/flights" && r.threads == "8,1"
            t = RE._region_target(r)
            @test t.project == "~/.cache/kaimonslate/remote/" * RE._proj_key("/tmp/My Proj")   # env dir isolated by preload path
            @test startswith(basename(t.project), "My_Proj-")          # readable prefix + a path hash (no cross-project collision)
            @test t.transport === :direct && t.origin_env == "/tmp/My Proj"
            @test t.datadir == "/scratch/flights" && t.region == RE._fold_region(name)  # worker is tagged with its (folded) region
            @test any(x -> x.name == RE._fold_region(name) && x.warm == 2 && x.data_root == "/scratch/flights", RE.regions())
            # Only what is passed changes: the rest of the record stays as it was.
            RE.region_set!(name; warm = 1)
            r = RE.region_get(name)
            @test r.warm == 1 && r.preload == "/tmp/My Proj" && r.base_port == 9200 && r.threads == "8,1"
            # A field is reset by passing its default, which is how a caller clears one.
            RE.region_set!(name; preload = "", data_root = "")
            @test RE.region_get(name).preload == "" && RE.region_get(name).data_root == ""
            @test RE._region_target(RE.region_get(name)).project == "~/.cache/kaimonslate/remote/detached"
            @test RE._region_target(RE.region_get(name)).datadir == ""
            @test RE.region_get("__no-such-region__") === nothing
            @test_throws ArgumentError RE.region_set!(name; nosuchfield = 1)

            # A scheduler region edited by something that knows nothing about schedulers keeps them.
            RE.region_set!(name; scheduler = :slurm, partition = "gpu", walltime = "00:20:00", gpus = "1")
            RE.region_set!(name; base_port = 9710)
            r = RE.region_get(name)
            @test r.scheduler === :slurm && r.partition == "gpu" && r.gpus == "1" && r.base_port == 9710
            u = r.uuid
            @test !isempty(u) && RE.region_set!(name; warm = 0).uuid == u   # never rotated by an edit
            RE.region_delete!(name)
            @test RE.region_get(name) === nothing
        end
    end

    @testset "warm-worker matching: region tag + idle + ours" begin
        @test RE._region_warm_worker(mkworker(9100; region = "gpu"), "gpu")
        @test !RE._region_warm_worker(mkworker(9100; region = "gpu"), "other")            # different region
        @test !RE._region_warm_worker(mkworker(9100; region = "", ), "gpu")               # untagged ≠ region gpu
        @test !RE._region_warm_worker(mkworker(9100; region = "gpu", alive = false), "gpu")   # dead
        @test !RE._region_warm_worker(mkworker(9100; region = "gpu", state = "attached"), "gpu") # in use
        @test !RE._region_warm_worker(mkworker(9100; region = "gpu", hub = "someone-else"), "gpu") # another hub's
    end

    @testset "_region_target: origin_env override decouples the env from preload" begin
        name = "__regenv-$(getpid())__"
        withenv("KAIMONSLATE_CONFIG_HOME" => mktempdir()) do
            RE.region_set!(name; host = "h1", transport = :tunnel, preload = "/tmp/warm-proj")
            r = RE.region_get(name)
            # default: the region's preload IS the env (warm-pool key)
            @test RE._region_target(r).origin_env == "/tmp/warm-proj"
            @test RE._region_target(r).project == "~/.cache/kaimonslate/remote/" * RE._proj_key("/tmp/warm-proj")
            # override: a region cell runs the NOTEBOOK's env — project keyed by it, not by preload
            t = RE._region_target(r; origin_env = "/home/u/NeuroSlate")
            @test t.origin_env == "/home/u/NeuroSlate"
            @test t.project == "~/.cache/kaimonslate/remote/" * RE._proj_key("/home/u/NeuroSlate")
            @test t.project != RE._region_target(r).project              # different env ⇒ isolated dir
            @test t.transport === :tunnel && t.region == RE._fold_region(name)  # region def still governs the rest
            RE.region_delete!(name)
        end
    end

    @testset "adoption env gate: only a worker with the notebook's project+transport fits" begin
        proj = "~/.cache/kaimonslate/remote/NeuroSlate-abc123"
        w = mkworker(9100; region = "gpu", project = proj, transport = "tunnel")
        @test RE._worker_env_fits(w, proj, "tunnel")                     # exact env + transport → adoptable
        @test !RE._worker_env_fits(w, "~/.cache/kaimonslate/remote/Other-def456", "tunnel")  # wrong env (packages differ)
        @test !RE._worker_env_fits(w, proj, "direct")                    # right env, wrong transport
        @test RE._worker_env_fits(w, "", "")                             # empty ⇒ don't-care (back-compat)
        @test RE._worker_env_fits(w, proj, "")                           # gate on project only
    end

    @testset "claim set: exclusive, idempotent release" begin
        h = "__claimtest__"
        RE._release_region_claim!(h, 9100)                  # clean slate (idempotent on absent)
        @test !RE._region_claimed(h, 9100)
        lock(RE._REGION_CLAIM_LOCK) do; push!(RE._REGION_CLAIMS, (h, 9100)); end
        @test RE._region_claimed(h, 9100)
        @test !RE._region_claimed(h, 9103)                  # per-port
        @test !RE._region_claimed("other-host", 9100)       # per-host
        RE._release_region_claim!(h, 9100)
        @test !RE._region_claimed(h, 9100)
    end

    @testset "parked wires: park on detach, unpark once, evict by port/label" begin
      # Redirect the durable orchestration log to a throwaway file so park/evict lines don't land in the
      # user's real ~/.cache/kaimonslate/remote.log (which a running hub tails).
      withenv("KAIMONSLATE_REMOTE_LOG" => joinpath(mktempdir(), "remote.log")) do
        t = RE.RemoteTarget("__parktest__")
        mkk(label, port) = (k = RE.GateKernel("~/proj"; label = label, target = t);
                            k.conn = :fake_conn; k.port = port; k.stream_port = port + 1; k)
        # park is refused without the preconditions (no conn / no port / not remote)
        k0 = RE.GateKernel("~/proj"; label = "np.jl", target = t); k0.port = 9100
        @test !RE.park_remote!(k0)                          # conn === nothing
        k1 = mkk("a.jl", 9100)
        @test RE.park_remote!(k1)
        k2 = mkk("b.jl", 9103)
        @test RE.park_remote!(k2)
        wires = RE.parked_wires()
        @test any(p -> p.host == "__parktest__" && p.label == "a.jl" && p.port == 9100, wires)
        # unpark pops — a second unpark misses
        p = RE.unpark_remote!("__parktest__", "a.jl")
        @test p !== nothing && p.port == 9100 && p.conn === :fake_conn
        @test RE.unpark_remote!("__parktest__", "a.jl") === nothing
        # evict by port (reap path) — the label is unknown there
        RE._evict_parked!("__parktest__"; port = 9103)
        @test RE.unpark_remote!("__parktest__", "b.jl") === nothing
        # evict by label (teardown-kill path)
        k3 = mkk("c.jl", 9106)
        @test RE.park_remote!(k3)
        RE._evict_parked!("__parktest__"; label = "c.jl")
        @test isempty([w for w in RE.parked_wires() if w.host == "__parktest__"])
      end
    end

    @testset "carry cost gate: ship iff transfer beats recompute (with floors + ceiling)" begin
        MB = 2^20
        # cheap+small always ships (0.5s floor): 100KB @ 1MB/s ≈ 0.1s vs 5ms recompute
        @test RE._carry_should_ship(100_000, 5.0, 1.0e6, 30.0)
        # big+cheap skips: 80MB @ 1MB/s = 80s vs 0.3s recompute (the live case)
        @test !RE._carry_should_ship(80MB, 290.0, 1.0e6, 30.0)
        # big+expensive ships when the link affords it: 80MB @ 10MB/s = 8s vs 30min recompute
        @test RE._carry_should_ship(80MB, 1_800_000.0, 10.0e6, 30.0)
        # …but the hard ceiling still wins (never stall a notebook open): same entry, 1MB/s = 80s > cap
        @test !RE._carry_should_ship(80MB, 1_800_000.0, 1.0e6, 30.0)
        # bandwidth EMA memory round-trips per host
        h = "__bwtest-$(getpid())__"
        try
            @test RE._bw_get(h) == 0.0
            RE._bw_note!(h, 2.0e6)
            @test RE._bw_get(h) ≈ 2.0e6
            RE._bw_note!(h, 4.0e6)                      # EMA: 0.7·2e6 + 0.3·4e6 = 2.6e6
            @test RE._bw_get(h) ≈ 2.6e6
        finally
            rm(RE._bw_path(h); force = true)
        end
    end

    @testset "_manifest_get: flat JSON field extraction incl. escapes" begin
        s = "{\"a\":\"x\",\"esc\":\"say \\\"hi\\\"\",\"back\":\"a\\\\b\",\"port\":\"9100\"}"
        @test RE._manifest_get(s, "a") == "x"
        @test RE._manifest_get(s, "esc") == "say \"hi\""
        @test RE._manifest_get(s, "back") == "a\\b"
        @test RE._manifest_get(s, "port") == "9100"
        @test RE._manifest_get(s, "missing") == ""
    end

    @testset "worker ownership: a hub only sees its own workers and attach records" begin
        # Two hubs on one machine: same hostname, different state home / port ⇒ different owner tags.
        env_a = ("KAIMONSLATE_HOME" => "/tmp/hub-a", "KAIMONSLATE_PORT" => "8765")
        env_b = ("KAIMONSLATE_HOME" => "/tmp/hub-b", "KAIMONSLATE_PORT" => "8902")
        tag_a = withenv(() -> RE.worker_owner_tag(), env_a...)
        tag_b = withenv(() -> RE.worker_owner_tag(), env_b...)
        @test tag_a != tag_b
        host = gethostname()
        mf(owner) = RE._flat_json(["notebook" => "nb", "parent" => "/p", "hub" => host, "owner" => owner, "port" => "9100"])
        withenv(env_a...) do
            @test RE._manifest_ours(mf(tag_a))
            @test !RE._manifest_ours(mf(tag_b))                       # the other hub's worker on this machine
            @test !RE._manifest_ours(mf(""))                          # written by a hub on older code: foreign
            @test !RE._manifest_ours(RE._flat_json(["hub" => "elsewhere", "owner" => tag_a]))   # another machine
        end
        # Attach records are keyed by owner too, and a record read back under a different owner is
        # rejected even if it were found — the record is tried BEFORE any probe.
        dir = mktempdir()
        withenv("KAIMONSLATE_HOME" => dir, "KAIMONSLATE_PORT" => "8765") do
            pa = RE._attach_path("h", "nb")
            pb = withenv(() -> RE._attach_path("h", "nb"), "KAIMONSLATE_HOME" => dir, "KAIMONSLATE_PORT" => "8902")
            @test pa != pb
            RE._attach_record!("h", "nb"; port = 9100, stream_port = 9101, transport = :tunnel)
            r = RE._attach_lookup("h", "nb")
            @test r !== nothing && r.port == 9100
            # Same file, other hub: unreadable as ours. (Force the path so the owner field is the gate.)
            other = read(RE._attach_path("h", "nb"), String)
            withenv("KAIMONSLATE_PORT" => "8902") do
                write(RE._attach_path("h", "nb"), other)
                @test RE._attach_lookup("h", "nb") === nothing
                RE._attach_clear_port!("h", 9100)                     # must not touch the other hub's record
            end
            @test RE._attach_lookup("h", "nb") !== nothing
            RE._attach_clear_port!("h", 9100)
            @test RE._attach_lookup("h", "nb") === nothing
        end
    end

    @testset "_dev_deps: path deps detected; registry deps excluded" begin
        dir = mktempdir()
        write(joinpath(dir, "Manifest.toml"), """
        [[deps.JSON]]
        uuid = "682c06a0-de6a-54ab-a142-c8b1cf79cde6"
        version = "0.21.4"

        [[deps.NeuroDSL]]
        deps = ["JSON"]
        path = "../NeuroDSL"
        uuid = "a1b2c3d4-e5f6-7890-abcd-ef1234567890"

        [[deps.NeuroSlate]]
        path = "."
        uuid = "5e9a7c2b-1d4f-4a6e-b3c8-0f2a9d5e8b71"
        """)
        d = Dict(RE.Sweep.dev_deps(joinpath(dir, "Manifest.toml"), dir))
        @test !haskey(d, "JSON")                                   # registry dep (no path) → not a dev dep
        @test d["NeuroDSL"] == abspath(joinpath(dir, "../NeuroDSL"))
        @test rstrip(d["NeuroSlate"], '/') == abspath(dir)         # path="." → the project itself (self-skip target)
    end

    @testset "_env_instantiate_script: rewrites Manifest AND Project.toml [sources]" begin
        s = RE._env_instantiate_script(".cache/kaimonslate/remote/NeuroSlate",
                                       [("NeuroDSL", ".cache/kaimonslate/devsrc/NeuroDSL")])
        @test !any(a -> a isa Expr && a.head === :error, Meta.parseall(s).args)   # valid Julia
        @test occursin("Manifest.toml", s) && occursin("Project.toml", s)
        @test occursin("\"sources\"", s)                           # the resolver-facing path (Julia ≥1.11)
        @test occursin("devsrc/NeuroDSL", s)
        # No dev deps → no TOML surgery at all, just activate + instantiate.
        s0 = RE._env_instantiate_script("x", Tuple{String,String}[])
        @test !occursin("sources", s0) && !occursin("parsefile", s0)
        @test occursin("Pkg.instantiate()", s0)
    end

    @testset "_rewrite_devpaths_script: adds a [sources] entry the project never declared" begin
        # A workspace member declares no `[sources]` of its own — it inherits the workspace root's,
        # and only the member dir is shipped. So there is nothing to REWRITE and the dev dep dangles
        # on the remote unless the entry is added outright. Run the generated script for real, with
        # HOME pointed at a fixture, rather than grepping the source it produces.
        home = mktempdir()
        mkpath(joinpath(home, "proj"))
        write(joinpath(home, "proj", "Project.toml"), """
        [deps]
        NeuroDSL = "a1b2c3d4-e5f6-7890-abcd-ef1234567890"
        Registered = "682c06a0-de6a-54ab-a142-c8b1cf79cde6"
        """)
        s = RE.Sweep.devpaths_script("proj", [("NeuroDSL", "devsrc/NeuroDSL"),
                                                 ("NotDeclared", "devsrc/NotDeclared")])
        jl = Base.julia_cmd()[1]
        io = IOBuffer()
        # `homedir()` reads USERPROFILE on Windows and HOME elsewhere, so pinning only HOME
        # would let the script rewrite the real home instead of the fixture.
        homeenv = Sys.iswindows() ? ["USERPROFILE" => home, "HOME" => home] : ["HOME" => home]
        run(pipeline(ignorestatus(addenv(`$jl --startup-file=no -e $s`, homeenv...)),
                     stdout = io, stderr = io))
        p = Pkg.TOML.parsefile(joinpath(home, "proj", "Project.toml"))
        # The script targets a remote unix host, so the dev-path tail it writes stays
        # forward-slashed. Running it locally on Windows prefixes a backslashed homedir,
        # giving a mixed path that is still the right answer — compare separator-agnostically.
        _sep(x) = replace(String(x), '\\' => '/')
        @test _sep(get(get(p, "sources", Dict()), "NeuroDSL", Dict())["path"]) ==
              _sep(joinpath(home, "devsrc", "NeuroDSL"))
        # Pkg REJECTS a source naming a package the project doesn't list, which an indirect
        # (manifest-only) path dep would be — so an undeclared name must not be inserted.
        @test !haskey(get(p, "sources", Dict()), "NotDeclared")
        # Declared deps are left alone otherwise.
        @test p["deps"]["Registered"] == "682c06a0-de6a-54ab-a142-c8b1cf79cde6"
    end

    @testset "_rewrite_devpaths_script: an existing git source is left intact" begin
        # An entry without a `path` is a git source; its url/rev still resolve on the remote, and
        # bolting a path onto it would fight that.
        home = mktempdir()
        mkpath(joinpath(home, "proj"))
        write(joinpath(home, "proj", "Project.toml"), """
        [deps]
        NeuroDSL = "a1b2c3d4-e5f6-7890-abcd-ef1234567890"

        [sources.NeuroDSL]
        url = "https://example.invalid/NeuroDSL.jl"
        rev = "main"
        """)
        s = RE.Sweep.devpaths_script("proj", [("NeuroDSL", "devsrc/NeuroDSL")])
        jl = Base.julia_cmd()[1]
        io = IOBuffer()
        # `homedir()` reads USERPROFILE on Windows and HOME elsewhere, so pinning only HOME
        # would let the script rewrite the real home instead of the fixture.
        homeenv = Sys.iswindows() ? ["USERPROFILE" => home, "HOME" => home] : ["HOME" => home]
        run(pipeline(ignorestatus(addenv(`$jl --startup-file=no -e $s`, homeenv...)),
                     stdout = io, stderr = io))
        src = Pkg.TOML.parsefile(joinpath(home, "proj", "Project.toml"))["sources"]["NeuroDSL"]
        @test src["url"] == "https://example.invalid/NeuroDSL.jl"
        @test !haskey(src, "path")
    end

    @testset "remote timing config: default → env → slate.json precedence" begin
        saved = copy(RE._REMOTE_CFG[])
        try
            RE._REMOTE_CFG[] = Dict{String,Any}()
            # 1. defaults (no config, no env) — the exact literals that used to be hardcoded
            withenv("KAIMONSLATE_DIAL_DEADLINE_COLD" => nothing,
                    "KAIMONSLATE_PROBE_TIMEOUT" => nothing, "KAIMONSLATE_FWD_READY_WAIT" => nothing,
                    "KAIMONSLATE_BLOB_CHUNK_TIMEOUT" => nothing,
                    "KAIMONSLATE_PEER_BW_MBPS" => nothing,
                    "KAIMONSLATE_SYSIMAGE_LOCK_STALE" => nothing) do
                @test RE._dial_deadline_cold() == 120.0
                # Short once the hub has dialled; until then long enough for its first dial to compile.
                dialed = RE._DIALED[]
                try
                    RE._DIALED[] = true
                    @test RE._dial_deadline_probe() == 15.0 && RE._dial_deadline_record() == 5.0
                    RE._DIALED[] = false
                    @test RE._dial_deadline_probe() == 30.0 && RE._dial_deadline_record() == 30.0
                finally
                    RE._DIALED[] = dialed
                end
                @test RE._probe_timeout() == 4.0 && RE._fwd_ready_wait() == 8.0
                @test RE._firewall_giveup() == 10.0
                @test RE._connect_deadline_local() == 90.0
                @test RE._pkg_op_timeout() == 900.0
                @test RE._blob_xfer_timeout() == 600.0
                @test RE._blob_chunk_timeout_ms() == 20_000       # 20s → ms
                @test RE._peer_bw_default() == 30.0e6             # 30 MB/s → bytes/s
                @test RE._sysimage_lock_stale() == 1800 && RE._sysimage_lock_stale() isa Int

                # 2. env override applies when no config key is present
                withenv("KAIMONSLATE_DIAL_DEADLINE_COLD" => "250") do
                    @test RE._dial_deadline_cold() == 250.0
                    # 3. slate.json ("remote" table) wins over the env — number OR string form both parse
                    RE._REMOTE_CFG[] = Dict{String,Any}("dial_deadline_cold" => 300)
                    @test RE._dial_deadline_cold() == 300.0
                    RE._REMOTE_CFG[] = Dict{String,Any}("dial_deadline_cold" => "175")
                    @test RE._dial_deadline_cold() == 175.0
                    RE._REMOTE_CFG[] = Dict{String,Any}()
                end
                # transforms honor the config value too
                RE._REMOTE_CFG[] = Dict{String,Any}("blob_chunk_timeout" => 45, "peer_bw_mbps" => 12)
                @test RE._blob_chunk_timeout_ms() == 45_000
                @test RE._peer_bw_default() == 12.0e6
                RE._REMOTE_CFG[] = Dict{String,Any}()
            end
            # the sysimage build lock window is interpolated (tunable) into the generated remote script
            script = RE._sysimage_build_script(RE.region_set!("lockr"; host = "h"), "proj", Dict{String,String}[])
            RE.region_delete!("lockr")
            @test occursin("const STALE = $(RE._sysimage_lock_stale())", script)
            @test !any(a -> a isa Expr && a.head === :error, Meta.parseall(script).args)   # still valid Julia
        finally
            RE._REMOTE_CFG[] = saved
        end
    end
end

# The hub reads the local CAS that its WORKER wrote (`push_blob!`), so the two must resolve the same
# cache home. They agree on `~/.cache/kaimonslate` by default, which hides a divergence until a home
# is pinned — a standalone/app run pins one, and then a boundary transfer looks for a blob in a store
# nothing wrote to. This pins the precedence against the worker's own copy of it (worker.jl
# `_memo_dir`), which cannot import this one.
@testset "hub and worker resolve the same memo store" begin
    # Verbatim from worker.jl's `_memo_dir`, which inlines the resolver because SlateHome isn't
    # loaded there. If these drift, a region boundary transfer breaks.
    function worker_memo()
        cache = get(ENV, "KAIMONSLATE_CACHE_HOME", ""); home = get(ENV, "KAIMONSLATE_HOME", "")
        base = !isempty(cache) ? abspath(expanduser(cache)) :
               !isempty(home)  ? joinpath(abspath(expanduser(home)), "cache") :
               joinpath(get(ENV, "XDG_CACHE_HOME", joinpath(get(ENV, "HOME", tempdir()), ".cache")), "kaimonslate")
        joinpath(base, "memo")
    end
    hub_memo() = joinpath(RE._slate_cache_dir(), "memo")

    for env in (Dict("KAIMONSLATE_CACHE_HOME" => nothing, "KAIMONSLATE_HOME" => nothing, "XDG_CACHE_HOME" => nothing),
                Dict("KAIMONSLATE_HOME" => "/tmp/ks-home", "XDG_CACHE_HOME" => "/tmp/other-cache"),  # an app pins both
                Dict("KAIMONSLATE_CACHE_HOME" => "/tmp/ks-cache", "KAIMONSLATE_HOME" => "/tmp/ks-home"),
                Dict("XDG_CACHE_HOME" => "/tmp/xdg-only", "KAIMONSLATE_HOME" => nothing))
        withenv(collect(env)...) do
            @test hub_memo() == worker_memo()
        end
    end
    # …and the specific precedence, so a future edit to either side has to state its intent.
    # Both sides run through `abspath`, which rewrites the separator on Windows, so the
    # comparison is on the resolved path rather than a posix literal.
    _sep(x) = replace(String(x), '\\' => '/')
    withenv("KAIMONSLATE_CACHE_HOME" => "/tmp/a", "KAIMONSLATE_HOME" => "/tmp/b", "XDG_CACHE_HOME" => "/tmp/c") do
        @test _sep(hub_memo()) == _sep(joinpath(abspath("/tmp/a"), "memo"))          # dedicated cache home wins
    end
    withenv("KAIMONSLATE_CACHE_HOME" => nothing, "KAIMONSLATE_HOME" => "/tmp/b", "XDG_CACHE_HOME" => "/tmp/c") do
        @test _sep(hub_memo()) == _sep(joinpath(abspath("/tmp/b"), "cache", "memo"))  # then the HOME shortcut, NOT XDG
    end
end

@testset "transfer labels: a region's worker by its region, the hub's own as local" begin
    @test RE._xfer_label((; target = RE.RemoteTarget("h"; region = "gpu"))) == "gpu"
    @test RE._xfer_label((; target = RE.LocalTarget())) == "local"
end

@testset "a hub's orchestration log and attach records live in its own home, whichever home it starts with" begin
    a, b = mktempdir(), mktempdir()
    withenv("KAIMONSLATE_HOME" => a, "KAIMONSLATE_REMOTE_LOG" => nothing) do
        @test startswith(RE._remote_log_path(), a) && startswith(RE._attach_dir(), a)
        RE._rlog("one")
        @test occursin("one", RE.remote_log())
    end
    withenv("KAIMONSLATE_HOME" => b, "KAIMONSLATE_REMOTE_LOG" => nothing) do
        @test startswith(RE._remote_log_path(), b) && startswith(RE._attach_dir(), b)
        @test !occursin("one", RE.remote_log())
        @test startswith(RE._using_disk_path(), b)
    end
end
