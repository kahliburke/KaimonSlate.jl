# Running a cell on another participant's worker (collab_peer.jl): the owner's hub answers an ask at
# once from what its owner allowed the asking hub's key, or keeps it for them to answer, and gives its
# worker the policy that lets the run through.
using ReTest
using KaimonSlate
const NS = KaimonSlate.NotebookServer
const RE = KaimonSlate.ReportEngine
import SHA, TOML, Sockets, Base64
const DC = NS.DataChannels
include(joinpath(@__DIR__, "freeport.jl"))

# A hub channel that keeps what is sent on it.
struct SentChannel
    sent::Vector{Any}
end
NS.DataChannels.send(c::SentChannel, s::AbstractString) = (push!(c.sent, NS.JSON.parse(s)); nothing)

# Ada's hub in a room with Bea's, whose key the knowledge base vouches for.
function room(; worker = true, endpoint = "tcp://127.0.0.1:5999", nb = (; id = "runs-test"))
    pushed = String[]
    w = (; endpoint, server_key = "S"^40, policy! = t -> push!(pushed, t))
    NS._WORKER_OF[] = nb -> worker ? w : error("This notebook's worker is not a gated one: it runs nothing for others")
    l = NS.HubLink(nb.id, "WT/doc", "ws://kb", "ada1", "Ada", Dict{String,NS.HubPeer}(), ReentrantLock(), ReentrantLock(),
                   "A"^40, nothing, Dict{Tuple{String,String,String},NamedTuple}(), nb, nothing, false, nothing)
    p = NS.HubPeer("bea1", "Bea")
    p.state, p.key, p.vouched, p.dc = :open, "B"^40, (; name = "Bea", label = "laptop", user_id = 2), SentChannel(Any[])
    l.peers[p.id] = p
    lock(() -> (NS.HUB_LINKS[nb.id] = l), NS.HUB_LINKS_LOCK)
    lock(() -> (empty!(NS._ALLOWED); empty!(NS._LAST_RUN)), NS._ALLOWED_LOCK)
    return (; l, p, nb, pushed, sent = p.dc.sent)
end

function done!(r)
    lock(() -> delete!(NS.HUB_LINKS, r.nb.id), NS.HUB_LINKS_LOCK)
    lock(() -> (empty!(NS._ALLOWED); empty!(NS._LAST_RUN)), NS._ALLOWED_LOCK)
    NS._WORKER_OF[] = NS._shared_worker
end

ask!(r, src; id = "q1", cell = "c1", hash = bytes2hex(SHA.sha256(src))) =
    NS._run_asked!(r.l, r.p, Dict("t" => "run_ask", "id" => id, "cell" => cell, "hash" => hash, "source" => src))
waiting(r) = NS.collab_allowances(r.nb, r.l).asks
policy(r) = TOML.parse(last(r.pushed))

@testset "a project's server asks for the person who ran the cell, and what its owner allows is that person's" begin
    r = room()
    r.p.name = "WT server"
    asks!(src, who, name; id = "q-$who") = NS._run_asked!(r.l, r.p, Dict("t" => "run_ask", "id" => id, "cell" => "c1",
        "hash" => bytes2hex(SHA.sha256(src)), "source" => src, "for" => Dict("id" => who, "name" => name)))
    try
        asks!("x = 1", "zemi:2", "Bea")
        a = only(waiting(r))
        @test (a.name, a.who) == ("Bea, on WT server", "zemi:2")
        NS.collab_answer!(r.nb, r.p.id, "c1", "code"; who = "zemi:2")
        @test only(r.sent)["ok"] === true
        @test only(NS.collab_allowances(r.nb, r.l).allowed).name == "Bea, on WT server"
        # The same code, run by someone else on the server, is asked of the owner again.
        asks!("x = 1", "zemi:3", "Rowan")
        @test length(r.sent) == 1 && only(waiting(r)).name == "Rowan, on WT server"
        # Bea's again goes through; taking hers back leaves Rowan's ask.
        asks!("x = 1", "zemi:2", "Bea"; id = "q-again")
        @test r.sent[end]["id"] == "q-again" && r.sent[end]["ok"] === true
        NS.collab_disallow!(r.nb, r.p.key; who = "zemi:2")
        @test isempty(NS.collab_allowances(r.nb, r.l).allowed) && length(waiting(r)) == 1
        @test_throws ErrorException NS.collab_answer!(r.nb, r.p.id, "c1", "once")      # an ask is answered for its person
    finally
        done!(r)
    end
end

@testset "an ask the owner has not allowed waits for them, and their answer goes back to the asker" begin
    r = room()
    try
        ask!(r, "x = 1")
        @test isempty(r.sent)
        a = only(waiting(r))
        @test (a.name, a.cell, a.source, a.was) == ("Bea", "c1", "x = 1", "")

        NS.collab_answer!(r.nb, "bea1", "c1", "once")
        m = only(r.sent)
        @test m["t"] == "run_answer" && m["id"] == "q1" && m["ok"] === true
        @test m["server_key"] == "S"^40
        pol = policy(r)
        @test pol["keys"]["B"^40] == "p1"
        @test pol["allow"]["p1"]["always"] === false && isempty(pol["allow"]["p1"]["hashes"])
        @test only(pol["allow"]["p1"]["once"])["hash"] == bytes2hex(SHA.sha256("x = 1"))
        @test isempty(waiting(r))

        # Once is once: the same text asks again, and the owner sees it beside what ran before.
        ask!(r, "x = 1"; id = "q2")
        @test length(r.sent) == 1
        @test only(waiting(r)).was == "x = 1"
        @test_throws ErrorException NS.collab_answer!(r.nb, "bea1", "c1", "sometimes")
    finally
        done!(r)
    end
end

@testset "this code is run again without asking; changed code is asked about, with what changed" begin
    r = room()
    try
        ask!(r, "y = 2")
        NS.collab_answer!(r.nb, "bea1", "c1", "code")
        @test only(policy(r)["allow"]["p1"]["hashes"]) == bytes2hex(SHA.sha256("y = 2"))
        ask!(r, "y = 2"; id = "q2")
        @test r.sent[end]["id"] == "q2" && r.sent[end]["ok"] === true
        @test isempty(waiting(r))
        ask!(r, "y = 3"; id = "q3")
        @test r.sent[end]["id"] == "q2"
        a = only(waiting(r))
        @test (a.source, a.was) == ("y = 3", "y = 2")
        @test only(NS.collab_allowances(r.nb, r.l).allowed) == (; key = "B"^40, who = "", name = "Bea", always = false, codes = 1)
    finally
        done!(r)
    end
end

@testset "always lets anything from that hub run until it is taken back" begin
    r = room()
    try
        ask!(r, "z = 3")
        NS.collab_answer!(r.nb, "bea1", "c1", "always")
        @test policy(r)["allow"]["p1"]["always"] === true
        ask!(r, "anything()"; id = "q2", cell = "c2")
        @test r.sent[end]["id"] == "q2" && r.sent[end]["ok"] === true
        @test only(NS.collab_allowances(r.nb, r.l).allowed).always
        # Given in this notebook's room, for its worker: nothing in another notebook's.
        @test !NS._allowed("WT/another-doc", "B"^40, "", "x") && isempty(TOML.parse(NS._policy_toml("WT/another-doc"))["keys"])

        NS.collab_disallow!(r.nb, "B"^40)
        @test isempty(policy(r)["keys"])
        @test isempty(NS.collab_allowances(r.nb, r.l).allowed)
        ask!(r, "anything()"; id = "q3", cell = "c2")
        @test r.sent[end]["id"] == "q2"
        @test only(waiting(r)).cell == "c2"
    finally
        done!(r)
    end
end

@testset "a declined ask tells the asker, and allows nothing" begin
    r = room()
    try
        ask!(r, "rm_everything()")
        NS.collab_answer!(r.nb, "bea1", "c1", "deny")
        m = only(r.sent)
        @test m["ok"] === false && occursin("Ada declined", m["why"])
        @test isempty(r.pushed)
        @test isempty(waiting(r))
        @test_throws ErrorException NS.collab_answer!(r.nb, "bea1", "c1", "once")   # no such ask now
    finally
        done!(r)
    end
end

@testset "code not matching its hash, an unvouched key, or a worker that runs nothing for others is refused at once" begin
    r = room()
    try
        ask!(r, "a = 1"; hash = bytes2hex(SHA.sha256("b = 2")))
        @test r.sent[end]["ok"] === false && occursin("hash", r.sent[end]["why"])
        r.p.vouched = nothing
        ask!(r, "a = 1"; id = "q2")
        @test r.sent[end]["ok"] === false && occursin("vouch", r.sent[end]["why"])
        @test isempty(waiting(r))
    finally
        done!(r)
    end
    r = room(; worker = false)
    try
        ask!(r, "a = 1")
        @test r.sent[end]["ok"] === false && occursin("not a gated one", r.sent[end]["why"])
        @test !NS.collab_allowances(r.nb, r.l).can_share
    finally
        done!(r)
    end
end

@testset "an ask from a hub that has left the room is not shown, and cannot be answered" begin
    r = room()
    try
        ask!(r, "x = 1")
        r.p.state = :closed
        @test isempty(waiting(r))
        @test_throws ErrorException NS.collab_answer!(r.nb, "bea1", "c1", "once")
    finally
        done!(r)
    end
end

@testset "where each cell runs and who added it are the person's own, kept by their hub" begin
    hub = NS.start_hub(; port = freeport())
    try
        nbp = tempname() * ".jl"
        write(nbp, "#%% code id=a\nx = 1\n#%% code id=b\ny = 2\n")
        nb = hub.notebooks[NS.open_notebook!(hub, nbp; autorun = false)]
        base = "http://127.0.0.1:$(hub.port)/api/$(nb.id)/collab"
        get_json(path) = NS.JSON.parse(String(NS.HTTP.get(base * path).body))
        post(path, body) = NS.JSON.parse(String(NS.HTTP.post(base * path, ["Content-Type" => "application/json"], NS.JSON.json(body)).body))

        @test isempty(get_json("/runs-on"))
        post("/runs-on", Dict("cell" => "a", "key" => "K"^40, "name" => "Ada"))
        @test get_json("/runs-on")["a"] == Dict("key" => "K"^40, "name" => "Ada")
        post("/runs-on", Dict("cell" => "a", "key" => "", "name" => ""))       # back to here
        @test isempty(get_json("/runs-on"))

        post("/provenance", Dict("cells" => Dict("a" => "Ada", "b" => "Bea")))
        post("/provenance", Dict("cells" => Dict("a" => "Rowan")))            # the first name recorded stays
        @test get_json("/provenance") == Dict("a" => "Ada", "b" => "Bea")
        @test NS.provenance(nb) == Dict("a" => "Ada", "b" => "Bea")
    finally
        NS.stop_hub(hub)
    end
end

# This process's notebooks stand in for workers that give their values as plain data, by kernel.
include(joinpath(@__DIR__, "..", "src", "plaindata.jl"))
const PLAIN_NS = Dict{UInt,Any}()   # kernel → its report, whose module is made when it first runs
function RE._tool(k::RE.InProcessKernel, name::String, args::Dict; timeout::Float64 = 120.0)
    name == "__slate_plain_of" || error("no tool $name here")
    return (; data = PlainData.encode(Base.invokelatest(getglobal, PLAIN_NS[objectid(k)].mod, Symbol(args["name"]))))
end

# A notebook run in this process, its hub in a room with Bea's.
function peer_notebook(src)
    rep = RE.parse_report(src)
    RE.build_dependencies!(rep)
    nb = NS.LiveNotebook("peer-side", joinpath(mktempdir(), "peer.jl"), rep, RE.InProcessKernel(), 1,
                         String[], String[], ReentrantLock(), Channel{String}[],
                         ReentrantLock(), "", false, Dict{String,String}())
    PLAIN_NS[objectid(nb.kernel)] = rep
    return nb, room(; nb)
end

# Bea's hub answers the first ask it is sent with `answer`; the ask, once answered.
function answer_first(r, answer)
    Threads.@spawn for _ in 1:400
        i = findfirst(m -> get(m, "t", "") == "run_ask", r.sent)
        if i !== nothing
            m = r.sent[i]
            put!(r.p.waiting[m["id"]], merge(Dict{String,Any}("t" => "run_answer", "id" => m["id"]), answer))
            return m
        end
        sleep(0.05)
    end
end

@testset "a cell its person runs on another's worker goes there on every run, and runs here while they are away" begin
    nb, r = peer_notebook("#%% code id=a\nx = 20\n#%% code id=b\ny = x + 1\n")
    try
        a, b = nb.report.cells
        NS.runs_on!(nb, "b", r.p.key, "Bea")
        @test NS._cell_side(nb, b) == NS.peer_side(r.p.key)
        @test NS._cell_side(nb, a) == ""
        @test NS._side_label(nb, NS._cell_side(nb, b)) == "Bea's worker"

        # The stale pass takes it to Bea's hub, as it stands; nothing of it runs here.
        asked = answer_first(r, Dict("ok" => false, "why" => "Bea declined to run it"))
        NS._eval!(nb; wait_all = true)
        m = fetch(asked)
        @test (m["cell"], m["source"]) == ("b", "y = x + 1")
        @test a.output.value_repr == "20"
        @test b.output.exception == "Bea declined to run it"
        @test !isdefined(nb.report.mod, :y)

        # Bea leaves: it runs here. Back: it goes to her again.
        r.p.state = :closed
        @test NS._cell_side(nb, b) == ""
        RE.force_stale!(b)
        NS._eval!(nb; wait_all = true)
        @test b.output.value_repr == "21"
        r.p.state = :open
        @test NS._cell_side(nb, b) == NS.peer_side(r.p.key)
    finally
        done!(r)
    end
end

@testset "code others in the room changed waits here until this hub's person runs it" begin
    p = joinpath(mktempdir(), "held.jl"); write(p, "#%% code id=z\nz = 1\n#%% code id=w\nw = z + 1\n")
    rep = RE.parse_report(read(p, String)); RE.build_dependencies!(rep)
    nb = NS.LiveNotebook("held", p, rep, RE.InProcessKernel(), 1, String[], String[], ReentrantLock(),
                         Channel{String}[], ReentrantLock(), "", false, Dict{String,String}())
    cell(id) = nb.report.cells[findfirst(c -> c.id == id, nb.report.cells)]
    NS._eval!(nb; wait_all = true)
    @test cell("w").output.value_repr == "2"

    # Another's change is saved and held, and its reader waits on it, through a run of the notebook too.
    NS.collab_apply!(nb, [Dict("op" => "source", "id" => "z", "source" => "z = 10")])
    @test cell("z").source == "z = 10" && "z" in NS.held_cells(nb)
    @test (cell("z").state, cell("z").blocked) == (RE.BLOCKED, NS.WAIT_OTHERS_CODE)    # shown held at once
    NS._restale_blocked!(nb)
    NS._eval!(nb; wait_all = true)
    @test (cell("z").state, cell("z").blocked) == (RE.BLOCKED, NS.WAIT_OTHERS_CODE)
    @test (cell("w").state, cell("w").blocked, cell("w").blocked_host) == (RE.BLOCKED, NS.WAIT_OTHERS_CODE, "z")
    @test Base.invokelatest(getglobal, nb.report.mod, :z) == 1

    # A cell the room adds is held too.
    NS.collab_apply!(nb, [Dict("op" => "insert", "id" => "v", "kind" => "code", "source" => "v = 5", "after" => "w")])
    @test "v" in NS.held_cells(nb)

    # This hub's person runs the changed cell: it runs, and its reader with it. The added one still waits.
    NS.edit_cell!(nb, "z", "z = 10"; force = true)
    NS._eval!(nb; wait_all = true)
    @test cell("z").output.value_repr == "10"
    @test cell("w").output.value_repr == "11"
    @test !("z" in NS.held_cells(nb)) && "v" in NS.held_cells(nb)
    @test cell("v").state == RE.BLOCKED

    # An empty cell has nothing to hold, and one the room clears is let go.
    NS.collab_apply!(nb, [Dict("op" => "insert", "id" => "e", "kind" => "code", "source" => "", "after" => "v")])
    @test !("e" in NS.held_cells(nb))
    NS.collab_apply!(nb, [Dict("op" => "source", "id" => "v", "source" => "  \n")])
    @test !("v" in NS.held_cells(nb)) && cell("v").state != RE.BLOCKED

    # Taking the room's code as it is now: every held cell runs, and a later change is held again.
    NS.collab_apply!(nb, [Dict("op" => "source", "id" => "z", "source" => "z = 20")])
    @test "z" in NS.held_cells(nb)
    @test NS.collab_run_held!(nb) == 1 && isempty(NS.held_cells(nb))
    @test timedwait(() -> cell("w").output !== nothing && cell("w").output.value_repr == "21", 30.0) == :ok
    NS.collab_apply!(nb, [Dict("op" => "source", "id" => "z", "source" => "z = 30")])
    @test "z" in NS.held_cells(nb)
    # The room saying a cell's text again, as when a page comes back, holds nothing.
    @test NS.collab_apply!(nb, [Dict("op" => "source", "id" => "w", "source" => cell("w").source)]) == 0
    @test !("w" in NS.held_cells(nb))

    # Running the whole notebook lets the held cells go too.
    @test NS.release_held!(nb) == 1 && isempty(NS.held_cells(nb))
    NS._restale_blocked!(nb)
    NS._eval!(nb; wait_all = true)
    @test cell("w").output.value_repr == "31"
end

@testset "another's run on this notebook's worker shows in this notebook when it is the cell's code" begin
    p = joinpath(mktempdir(), "ran.jl"); write(p, "#%% code id=z\nz = 1\n#%% code id=w\nw = z + 1\n")
    rep = RE.parse_report(read(p, String)); RE.build_dependencies!(rep)
    nb = NS.LiveNotebook("ran", p, rep, RE.InProcessKernel(), 1, String[], String[], ReentrantLock(),
                         Channel{String}[], ReentrantLock(), "", false, Dict{String,String}())
    cell(id) = nb.report.cells[findfirst(c -> c.id == id, nb.report.cells)]
    NS._eval!(nb; wait_all = true)
    wire = (; stdout = "", mime = Tuple{String,Vector{UInt8}}[], binds = NamedTuple[], echarts = Any[], tables = Any[],
              value_repr = "7", exception = nothing, backtrace = nothing, duration_ms = 3.0, trace = Any[], stderr = "")
    sha(s) = bytes2hex(SHA.sha256(s))

    # The room's code for z, held here; the other's run of that code is taken as z's run, and its reader waits.
    NS.collab_apply!(nb, [Dict("op" => "source", "id" => "z", "source" => "z = 7")])
    @test "z" in NS.held_cells(nb)
    @test NS.peer_ran_here!(nb, "z", sha("z = 7"), wire; by = "Kahli") == :taken
    @test cell("z").state == RE.FRESH && cell("z").output.value_repr == "7"
    @test !("z" in NS.held_cells(nb)) && cell("w").state == RE.STALE

    # A run of other code than the cell's: the cell and its reader wait for a run here.
    NS._eval!(nb; wait_all = true)
    @test NS.peer_ran_here!(nb, "z", sha("z = 8"), wire) == :stale
    @test cell("z").state == RE.STALE && cell("w").state == RE.STALE
    @test NS.peer_ran_here!(nb, "gone", sha("x"), wire) == :gone

    # Let go, the hub asks the worker after the run until it is done, and takes it.
    NS._eval!(nb; wait_all = true)
    asked = Ref(0)
    w = (; ran = (c, h) -> (asked[] += 1; asked[] < 3 ? (; state = "running") : (; state = "done", wire)))
    NS._peer_ran_watch(nb, w, "z", sha("z = 7"), "Kahli")
    @test asked[] == 3 && cell("z").output.value_repr == "7"
end

@testset "what a notebook tells its project's people of itself is its title and headings, never its code" begin
    nb, r = peer_notebook("#%% md id=intro\n# Reef survey\n\nNotes.\n#%% code id=a\n# a code comment, not a heading\nx = 1\n" *
                          "#%% md id=m\n## Bootstrap\n### The interval\n")
    try
        nb.report.meta["collab_show"] = "visible"
        c = NS.collab_notebook_card(nb; hub = "own")
        @test c["title"] == "Reef survey" && c["outline"] == ["Bootstrap", "The interval"]
        @test c["hub"] == "own" && c["show"] == "visible" && c["drop_in"] == ""
        @test !occursin("x = 1", NS.JSON.json(c))
    finally
        done!(r)
    end
end

@testset "a link joins a notebook's room only through a press on this hub's own page" begin
    dir = mktempdir()
    withenv("KAIMONSLATE_JOIN_DIR" => dir) do
        hub = NS.start_hub(; port = freeport())
        try
            base = "http://127.0.0.1:$(hub.port)"
            q = "kb=" * NS.HTTP.escapeuri("https://kb.example.org") * "&project=WT&document=doc-77&title=" * NS.HTTP.escapeuri("Reef <survey>")
            page = String(NS.HTTP.get("$base/collab/join?$q").body)
            @test occursin("Join Reef &lt;survey&gt;", page) && occursin("action=\"/collab/join\"", page) && !occursin("<survey>", page)
            @test occursin("letters and digits", String(NS.HTTP.get("$base/collab/join?kb=https://kb.example.org&project=w%20t&document=d").body))
            @test isempty(readdir(dir))                                   # the link alone made nothing
            # Another site cannot send the press.
            r = NS.HTTP.post("$base/collab/join", ["Content-Type" => "application/x-www-form-urlencoded", "Sec-Fetch-Site" => "cross-site"],
                             q; status_exception = false)
            @test r.status == 403 && isempty(readdir(dir))
            post() = NS.HTTP.post("$base/collab/join", ["Content-Type" => "application/x-www-form-urlencoded"], q; redirect = false, status_exception = false)
            r = post()
            loc = NS.HTTP.header(r, "Location")
            @test r.status == 303 && startswith(loc, "/n/") && occursin("collab_kb=https%3A%2F%2Fkb.example.org", loc) && occursin("collab_project=WT", loc)
            @test isfile(joinpath(dir, "doc-77.jl"))
            nb = only(values(hub.notebooks))
            @test nb.report.meta["docid"] == "doc-77"
            @test occursin("doc-77", read(joinpath(dir, "doc-77.jl"), String))
            # Joined again, the same notebook opens.
            @test NS.HTTP.header(post(), "Location") == loc && length(hub.notebooks) == 1
        finally
            NS.stop_hub(hub)
        end
    end
end

@testset "a joined copy runs in its own environment, not a project that encloses its folder" begin
    proj = mktempdir()
    write(joinpath(proj, "Project.toml"), "name = \"Enclosing\"\n")
    rooms = joinpath(proj, "data", "rooms")
    withenv("KAIMONSLATE_JOIN_DIR" => rooms) do
        @test NS.notebook_project(joinpath(rooms, "doc-1.jl")) === nothing
        @test NS.notebook_project(joinpath(rooms, "WT", "doc-2.jl")) === nothing
        @test NS.notebook_project(joinpath(proj, "notebooks", "own.jl")) == joinpath(proj, "Project.toml")
        @test NS.notebook_project(joinpath(proj, "data", "roomsx", "n.jl")) == joinpath(proj, "Project.toml")
    end
end

@testset "a joined copy runs from its room's repository, and only what the repository's remote has" begin
    base = mktempdir()
    g(dir, args...) = run(pipeline(`git -C $dir -c user.name=Ada -c user.email=ada@example.org -c init.defaultBranch=main $(collect(args))`;
                                   stdout = devnull, stderr = devnull))
    # Ada's repository, published at an address the joining hub fetches from (here a bare one beside it).
    ada = joinpath(base, "ada"); mkpath(joinpath(ada, "src")); mkpath(joinpath(ada, "notebooks"))
    write(joinpath(ada, "Project.toml"), "name = \"Reefs\"\n")
    write(joinpath(ada, "src", "Reefs.jl"), "module Reefs\nsize() = 1\nend\n")
    write(joinpath(ada, "notebooks", "survey.jl"), "#%% code id=a\nx = 1\n")
    g(ada, "init", "--quiet"); g(ada, "add", "."); g(ada, "commit", "--quiet", "-m", "Survey")
    g(base, "clone", "--quiet", "--bare", ada, "reefs.git")
    g(ada, "remote", "add", "origin", "https://ada:secret@example.org/reefs.git")
    rooms = joinpath(base, "rooms")
    withenv("KAIMONSLATE_JOIN_DIR" => rooms, "GIT_CONFIG_COUNT" => "1",
            "GIT_CONFIG_KEY_0" => "url.file://$base/.insteadOf", "GIT_CONFIG_VALUE_0" => "https://example.org/") do
        nbfile = joinpath(ada, "notebooks", "survey.jl")
        s = NS.notebook_source(nbfile)
        @test s["remote"] == "https://example.org/reefs.git"                       # no password goes with it
        @test s["path"] == "notebooks/survey.jl" && length(s["commit"]) == 40 && isempty(s["changed"])
        write(nbfile, "#%% code id=a\nx = 2\n")                                    # the notebook's cells are the room's
        write(joinpath(ada, "src", "extra.jl"), "1")
        @test NS.notebook_source(nbfile)["changed"] == ["src/extra.jl"]
        rm(joinpath(ada, "src", "extra.jl"))
        @test NS.notebook_source(joinpath(base, "elsewhere.jl")) === nothing
        lone = joinpath(base, "lone"); mkpath(lone); g(lone, "init", "--quiet"); g(lone, "remote", "add", "origin", "/srv/reefs")
        @test NS.notebook_source(joinpath(lone, "n.jl")) === nothing               # an origin no one else reaches

        hub = NS.start_hub(; port = freeport())
        try
            q = "kb=" * NS.HTTP.escapeuri("https://kb.example.org") * "&project=WT&document=doc-9"
            NS.HTTP.post("http://127.0.0.1:$(hub.port)/collab/join", ["Content-Type" => "application/x-www-form-urlencoded"], q;
                         redirect = false)
            nb = only(values(hub.notebooks))
            @test nb.report.meta["inactive"] === true                                 # nothing runs until its person launches it
            NS.collab_shared!(nb, "https://kb.example.org", "WT")
            @test NS.collab_follow_source!(nb, merge(s, Dict("path" => "../x.jl")); hub) == :none
            # Checked out beside the copy, the notebook at its path there, in the repository's project.
            @test NS.collab_follow_source!(nb, merge(s, Dict("changed" => ["data/tides.csv"])); hub) == :moved
            checkout = joinpath(rooms, "doc-9")
            @test nb.path == joinpath(checkout, "notebooks", "survey.jl") && !isfile(joinpath(rooms, "doc-9.jl"))
            @test NS.notebook_project(nb.path) == joinpath(checkout, "Project.toml")
            st = NS.collab_source_state(nb)
            @test st["joined"] && st["commit"] == s["commit"] && occursin("data/tides.csv", only(st["notes"]))
            @test NS.collab_follow_source!(nb, s; hub) == :current
            @test NS.collab_card_source(nb) === nothing                               # it follows the room, with nothing to tell it
            # A commit Ada has not pushed stays behind; pushed, the copy moves to it.
            write(joinpath(ada, "src", "Reefs.jl"), "module Reefs\nsize() = 2\nend\n")
            g(ada, "commit", "--quiet", "-am", "Bigger")
            s2 = NS.notebook_source(nbfile)
            @test NS.collab_follow_source!(nb, s2; hub) == :failed
            @test any(n -> occursin("has not pushed it", n), NS.collab_source_state(nb)["notes"])
            g(ada, "push", "--quiet", joinpath(base, "reefs.git"), "HEAD:main")
            @test NS.collab_follow_source!(nb, s2; hub) == :moved
            @test occursin("size() = 2", read(joinpath(checkout, "src", "Reefs.jl"), String))
            # Changes of its person's own keep it where it is, and are theirs to tell the room.
            write(joinpath(checkout, "src", "Reefs.jl"), "module Reefs\nsize() = 3\nend\n")
            write(joinpath(ada, "README.md"), "Reefs"); g(ada, "add", "."); g(ada, "commit", "--quiet", "-m", "Readme")
            g(ada, "push", "--quiet", joinpath(base, "reefs.git"), "HEAD:main")
            @test NS.collab_follow_source!(nb, NS.notebook_source(nbfile); hub) == :kept
            @test any(n -> occursin("Your changes here", n), NS.collab_source_state(nb)["notes"])
            @test NS.collab_card_source(nb)["changed"] == ["src/Reefs.jl"]
        finally
            NS.stop_hub(hub)
        end
    end
end

@testset "a run on another's worker ends when their hub leaves, and the next runs here" begin
    nb, r = peer_notebook("#%% code id=a\nx = 20\n#%% code id=b\ny = x + 1\n")
    try
        NS.runs_on!(nb, "b", r.p.key, "Bea")
        # Bea's hub is asked and never answers; she leaves while the run waits.
        @async (sleep(1.0); r.p.state = :closed)
        t0 = time()
        NS._eval!(nb; wait_all = true)
        b = nb.report.cells[2]
        @test occursin("left the room during the run", b.output.exception) && time() - t0 < 20
        RE.force_stale!(b)
        NS._eval!(nb; wait_all = true)
        @test b.output.value_repr == "21"
    finally
        done!(r)
    end
end

@testset "a notebook's own choices and its figure go to its knowledge base" begin
    nb, r = peer_notebook("#%% md id=t\n# Reef survey\n## Data\n#%% code id=a\nx = 1\n")
    sent = Any[]
    was = NS._BIB_POST[]
    NS._BIB_POST[] = (url, headers, body) -> (push!(sent, (url, Dict(headers), body)); NS.HTTP.Response(200, "{}"))
    try
        @test !NS.collab_push_card(nb).ok                                  # no room yet: nothing sent
        @test isempty(sent)
        NS._room_kb!(nb, "https://kb.example.org", "WT")
        @test NS.collab_set_card!(nb; show = "visible", drop_in = "ask").ok
        url, headers, body = only(sent)
        card = NS.JSON.parse(body)
        @test url == "https://kb.example.org/api/projects/WT/collab/notebook"
        @test card["title"] == "Reef survey" && card["outline"] == ["Data"] && card["show"] == "visible" && card["drop_in"] == "ask"
        @test card["document"] == nb.report.meta["docid"] && nb.report.meta["collab_show"] == "visible"
        @test_throws ErrorException NS.collab_set_card!(nb; show = "loud")
        NS.collab_set_card!(nb)                                            # back to its people's choices
        @test !haskey(nb.report.meta, "collab_show") && NS.JSON.parse(sent[end][3])["show"] == ""
        @test NS.collab_push_shot(nb, UInt8[1, 2, 3], "image/jpeg").ok
        url, headers, body = sent[end]
        @test startswith(url, "https://kb.example.org/api/projects/WT/collab/shot?document=") && headers["Content-Type"] == "image/jpeg" && body == UInt8[1, 2, 3]
    finally
        NS._BIB_POST[] = was
        done!(r)
    end
end

@testset "where each cell runs comes with the room's hubs, so every page of the notebook sees a change" begin
    nb, r = peer_notebook("#%% code id=a\nx = 1\n")
    r.l.authority = (; keys = Dict{String,Any}())
    try
        @test isempty(NS.collab_hubs(nb).runs_on)
        NS.runs_on!(nb, "a", r.p.key, "Bea")
        @test NS.collab_hubs(nb).runs_on["a"] == Dict("key" => r.p.key, "name" => "Bea")
    finally
        done!(r)
    end
end

@testset "a name another's worker lacks: a value is sent again, a definition goes only as code its owner allows" begin
    nb, r = peer_notebook("#%% code id=sites\ndepths = [1.0, 2.0]\n#%% code id=f\nhalf(x) = x / 2\n#%% code id=b\nhalf(sum(depths))\n")
    try
        k = NS.PeerKernel(nb, r.p.key, "Bea")
        side = NS.peer_side(r.p.key)
        lock(() -> (get!(Dict{String,String}, NS._REGION_SYNCED, nb.id)[side * ":depths"] = "t"), NS._REGION_LOCK)
        note = NS._peer_missing_note(k, "UndefVarError: `depths` not defined in `Main.NB`")
        @test occursin("sent to Bea's worker is no longer there", note)
        @test !haskey(NS._REGION_SYNCED[nb.id], side * ":depths")      # the next run sends it again
        note = NS._peer_missing_note(k, "UndefVarError: `half` not defined in `Main.NB`")
        @test occursin("defined by cell f", note) && occursin("run cell f there too", note)
        @test NS._peer_missing_note(k, "DomainError") == "DomainError"
        @test NS._peer_missing_note(k, "UndefVarError: `nowhere` not defined") == "UndefVarError: `nowhere` not defined"
    finally
        done!(r)
    end
end

@testset "a cell run on another's worker takes along the values it reads from here, once each" begin
    nb, r = peer_notebook("#%% code id=sites\ndepths = [3.2, 4.8, 6.1]\n#%% code id=n\nn = 3\n#%% code id=summary\nsum(depths) / n\n")
    try
        NS._eval!(nb; wait_all = true)
        summary = nb.report.cells[3]
        NS.runs_on!(nb, "summary", r.p.key, "Bea")
        side = NS._cell_side(nb, summary)
        NS._peer_presync!(nb, summary, side)
        ins = NS._take_peer_inputs!(nb, "summary")
        @test sort([x.name for x in ins]) == ["depths", "n"]
        x = only(filter(x -> x.name == "depths", ins))
        @test PlainData.decode(x.get()) == [3.2, 4.8, 6.1] && x.from == "local"
        @test isempty(NS._take_peer_inputs!(nb, "summary"))           # taken by the run they go with

        # Sent with a run: not again while they are the same values.
        foreach(x -> x.sent(), ins)
        NS._peer_presync!(nb, summary, side)
        @test isempty(NS._take_peer_inputs!(nb, "summary"))
        # sites runs again (summary with it, here): its new value goes, n does not.
        NS.runs_on!(nb, "summary", "", "")
        RE.force_stale!(nb.report.cells[1])
        NS._eval!(nb; wait_all = true)
        NS.runs_on!(nb, "summary", r.p.key, "Bea")
        NS._peer_presync!(nb, summary, side)
        @test [x.name for x in NS._take_peer_inputs!(nb, "summary")] == ["depths"]
    finally
        done!(r)
    end
end

@testset "a value going to another's worker goes in chunks, shown as it goes and kept for the dashboard" begin
    nb, r = peer_notebook("#%% code id=a\nx = 1\n")
    try
        bytes = rand(UInt8, 2_500_000)
        got = IOBuffer()
        calls = Dict{String,Any}[]
        ask = function (text; timeout = 60)
            d = TOML.parse(text)
            push!(calls, d)
            write(got, Base64.base64decode(d["data"]))
            sprint(TOML.print, Dict("received" => position(got)))
        end
        sent = Ref(false)
        x = (; name = "depths", get = () -> bytes, from = "local", sent = () -> (sent[] = true))
        NS._peer_send_value(ask, nb, "a", x, "s1", "@Bea")
        @test take!(got) == bytes
        @test length(calls) == 3 && all(c -> c["verb"] == "stage" && c["stage"] == "s1", calls)
        @test [c["offset"] for c in calls] == [0, 2^20, 2^21]
        @test all(c -> c["sha"] == bytes2hex(SHA.sha256(bytes)), calls)
        @test !sent[]                                                  # sent once the run takes it, not before
        v = first(filter(v -> v.name == "depths" && v.via == "room", RE.xfer_views()))
        @test (v.src, v.dst, v.done, v.total) == ("local", "@Bea", length(bytes), length(bytes)) && v.finished > 0
        t = last(RE.xfer_traces())
        @test (t.src, t.dst, t.name, t.via, t.total) == ("local", "@Bea", "depths", "room", length(bytes)) && length(t.ts) >= 4
        @test occursin("'depths'", NS._CELL_STATS[nb.id]["a"].last_xfer)

        # A worker that refuses a chunk ends the transfer with its reason.
        no = (text; timeout = 60) -> sprint(TOML.print, Dict("error" => "Nothing is allowed you here"))
        @test_throws ErrorException NS._peer_send_value(no, nb, "a", x, "s2", "@Bea")
        @test last(RE.xfer_traces()).err != ""
    finally
        done!(r)
    end
end

@testset "what another's worker shows runs no script on this page" begin
    html(c) = String(copy(c.data))
    @test NS._peer_display("image/png", UInt8[1, 2]).mime == "image/png"
    h = NS._peer_display("text/html", Vector{UInt8}("<b>hi</b><script>steal()</script>"))
    @test h.mime == "text/html" && startswith(html(h), "<iframe sandbox=\"\"") && !occursin("<script>", html(h))
    s = NS._peer_display("image/svg+xml", Vector{UInt8}("<svg onload='steal()'/>"))
    @test startswith(html(s), "<img alt=\"\" src=\"data:image/svg+xml;base64,") && !occursin("onload", html(s))
    @test NS._peer_display("application/javascript", UInt8[]) === nothing
    c = NS._peer_chart(Dict("tooltip" => Dict("formatter" => "<img onerror=x>"), "series" => [Dict("label" => Dict("formatter" => "{b}"))]))
    @test c["tooltip"] == Dict("renderMode" => "richText")
    @test c["series"][1]["label"] == Dict()
    paged = NS._peer_table(Dict("paged" => true, "tableId" => "t1", "pageSize" => 50, "rows" => [[1]], "columns" => []))
    @test !haskey(paged, "paged") && !haskey(paged, "tableId") && paged["rows"] == [[1]]
    @test NS._peer_table(Dict("rows" => [[2]])) == Dict("rows" => [[2]])
end

# Two peer connections in one process, each one's signals given to the other: the asker's and the owner's.
function linked_pcs()
    a, b = DC.PeerConnection(ice_servers = String[]), DC.PeerConnection(ice_servers = String[])
    for (from, to) in ((a, b), (b, a))
        Threads.@spawn for sig in DC.signals(from)
            try sig isa DC.Description ? DC.set_remote_description!(to, sig) : DC.add_remote_candidate!(to, sig) catch end
        end
    end
    return a, b
end

# A stand-in worker port: answers whatever it is sent, upper-cased.
function shouting_port()
    server = Sockets.listen(Sockets.localhost, 0)
    Threads.@spawn try
        while true
            s = Sockets.accept(server)
            Threads.@spawn (try while !eof(s); write(s, uppercase(String(readavailable(s)))); end catch end; close(s))
        end
    catch
    end
    return server, Int(Sockets.getsockname(server)[2])
end

@testset "a run's connection reaches the owner's worker port over the channel between the hubs" begin
    server, wport = shouting_port()
    r = room(; endpoint = "tcp://127.0.0.1:$wport")
    pa, pb = linked_pcs()
    try
        # The owner's hub takes every channel the asker opens, as `_hub_pc!` does.
        Threads.@spawn try
            while true
                dc = DC.accept(pb)
                Threads.@spawn DC.label(dc) == "worker" ? NS._worker_tunnel_in!(r.l, r.p, dc) : nothing
            end
        catch
        end
        first = DC.create_data_channel(pa, "hub")          # the hub channel, which connects the two
        @test DC.wait_open(first; timeout = 20)
        asker = NS.HubPeer("ada1", "Ada")
        asker.pc, asker.state = pa, :open
        talk(endpoint, text) = begin
            m = match(r":(\d+)$", endpoint)
            s = Sockets.connect(Sockets.localhost, parse(Int, m[1]))
            write(s, text)
            got = timedwait(() -> bytesavailable(s) > 0 || eof(s), 20) === :ok && !eof(s) ? String(readavailable(s)) : ""
            close(s)
            got
        end

        # Nothing allowed to Bea's key: the owner's hub closes the channel, and nothing reaches the worker.
        t = NS._worker_tunnel(asker)
        @test talk(t.endpoint, "hello") == ""
        t.close()

        lock(() -> (NS._ALLOWED[(r.l.room, r.p.key, "")] = NS.RunAllowance("Bea")), NS._ALLOWED_LOCK)
        t = NS._worker_tunnel(asker)
        @test talk(t.endpoint, "hello") == "HELLO"
        @test talk(t.endpoint, "again") == "AGAIN"           # each connection a channel of its own
        t.close()
        @test_throws Base.IOError Sockets.connect(Sockets.localhost, parse(Int, match(r":(\d+)$", t.endpoint)[1]))
    finally
        close(pa); close(pb); close(server)
        done!(r)
    end
end

@testset "a hosted hub, its project's server, runs what any vouched hub sends without asking" begin
    r = room()
    try
        withenv("KAIMONSLATE_HOSTED" => "zemi") do
            ask!(r, "x = 1")
            @test only(r.sent)["ok"] === true
            @test isempty(waiting(r))
            @test policy(r)["allow"]["p1"]["always"] === true
            r.p.vouched = nothing                         # not a contributor's: refused as ever
            ask!(r, "y = 2"; id = "q2")
            @test r.sent[end]["ok"] === false
        end
    finally
        done!(r)
    end
end

@testset "a hosted hub asks the knowledge base for its own ticket and keys, with the secret they share" begin
    asked = Any[]
    post, get_ = NS._BIB_POST[], NS._BIB_GET[]
    NS._BIB_POST[] = (url, headers, body) -> (push!(asked, (url, Dict(headers), NS.JSON.parse(body)));
        NS.HTTP.Response(200, NS.JSON.json(Dict("ticket" => "t"^48, "room" => "WT/doc-9", "path" => "/api/collab", "name" => "WT server",
                                                 "kb" => "https://kb.example.org", "project" => "WT",
                                                 "hub_keys" => [Dict("key" => "K"^40, "name" => "Ada", "label" => "", "user_id" => 5)]))))
    NS._BIB_GET[] = (url, headers) -> (push!(asked, (url, Dict(headers), nothing));
        NS.HTTP.Response(200, NS.JSON.json(Dict("keys" => [Dict("key" => "B"^40, "name" => "Bea", "label" => "", "user_id" => 6)]))))
    hub = NS.start_hub(; port = freeport())
    try
        proj = mktempdir()
        nbp = joinpath(proj, "reef survey.jl")
        write(nbp, "#%% md id=intro\n@md\"\"\"\n# Reef survey\n## Sites\n\"\"\"\n#%% code id=a\nx = 1\n")
        nb = hub.notebooks[NS.open_notebook!(hub, nbp; autorun = false)]
        withenv("KAIMONSLATE_HOSTED_CHECK" => "https://slate.kb.example.org/.zemi/check", "KAIMONSLATE_HOSTED_SECRET" => "s3cret",
                "KAIMONSLATE_HOSTED" => "zemi", "KAIMONSLATE_PROJECT_DIR" => proj) do
            t = NS.collab_hosted_ticket(nb)
            url, headers, body = only(asked)
            @test url == "https://slate.kb.example.org/.zemi/hub-ticket"
            @test headers["X-Zemi-Hub-Secret"] == "s3cret"
            @test body["hub_key"] == first(NS.hub_keypair()) && body["document"] == NS._ensure_docid!(nb)
            # The notebook's card goes with it, for Working now: its title, and where to open it on the hub.
            card = body["notebook"]
            @test card["title"] == "Reef survey" && card["outline"] == ["Sites"] && card["hub"] == "hosted"
            @test card["address"] == "/hosted/open?name=reef%20survey.jl"
            @test t.ok && t.room == "WT/doc-9" && t.ws == "wss://kb.example.org/api/collab?ticket=" * "t"^48 && t.project == "WT"
            k = NS.HostedKeys(t.hosted.base, t.hosted.secret, t.hub_keys)
            @test NS.key_owner(k, "K"^40).name == "Ada"
            @test NS.refresh_keys!(k) == ["K"^40]          # Ada's no longer vouched for, Bea's now
            @test asked[end][1] == "https://slate.kb.example.org/.zemi/hub-keys" && asked[end][2]["X-Zemi-Hub-Secret"] == "s3cret"
            @test NS.key_owner(k, "B"^40).name == "Bea" && NS.key_owner(k, "K"^40) === nothing
        end
        withenv("KAIMONSLATE_HOSTED_CHECK" => nothing, "KAIMONSLATE_HOSTED_SECRET" => nothing) do
            @test !NS.collab_hosted_ticket(nb).ok
        end
    finally
        NS._BIB_POST[], NS._BIB_GET[] = post, get_
        NS.stop_hub(hub)
    end
end

@testset "a notebook's hub leaves its room when the notebook closes" begin
    hub = NS.start_hub(; port = freeport())
    try
        nbp = tempname() * ".jl"
        write(nbp, "#%% code id=a\nx = 1\n")
        id = NS.open_notebook!(hub, nbp; autorun = false)
        nb = hub.notebooks[id]
        l = NS.HubLink(id, "WT/doc", "ws://kb.invalid", "me", "Ada", Dict{String,NS.HubPeer}(), ReentrantLock(), ReentrantLock(),
                       "A"^40, nothing, Dict{Tuple{String,String,String},NamedTuple}(), nb, nothing, false, nothing)
        lock(() -> (NS.HUB_LINKS[id] = l), NS.HUB_LINKS_LOCK)
        @test NS.close_notebook!(hub, id)
        @test l.closed
        @test !haskey(NS.HUB_LINKS, id)
    finally
        NS.stop_hub(hub)
    end
end

@testset "a hub in a room takes a fresh ticket's socket address, and asks for one when its socket closes" begin
    nb = (; id = "renew-test")
    l = NS.HubLink(nb.id, "WT/doc", "ws://kb/api/collab?ticket=old", "me", "Ada", Dict{String,NS.HubPeer}(), ReentrantLock(), ReentrantLock(),
                   "A"^40, nothing, Dict{Tuple{String,String,String},NamedTuple}(), nb, nothing, false, nothing)
    lock(() -> (NS.HUB_LINKS[nb.id] = l), NS.HUB_LINKS_LOCK)
    t(ticket; room = "WT/doc") = (; ok = true, room, ws = "ws://kb/api/collab?ticket=$ticket", name = "Ada", origin = "http://kb",
                                  project = "WT", hub_key = "A"^40, hub_keys = Any[])
    try
        # The page's fresh ticket to the same room: the same link, at the new address.
        @test NS.collab_hub_join!(nb, t("page"); renew = () -> t("renewed")) === l && l.ws_url == "ws://kb/api/collab?ticket=page"
        # Its socket closed (the knowledge base restarted and forgot the ticket): it asks for another.
        @test NS._hub_renew!(l) && l.ws_url == "ws://kb/api/collab?ticket=renewed"
        # A refusal, or a ticket to another room, leaves it as it was.
        l.renew = () -> (; ok = false, error = "signed out")
        @test !NS._hub_renew!(l) && l.ws_url == "ws://kb/api/collab?ticket=renewed"
        l.renew = () -> t("other"; room = "WT/else")
        @test !NS._hub_renew!(l) && l.ws_url == "ws://kb/api/collab?ticket=renewed"
    finally
        lock(() -> delete!(NS.HUB_LINKS, nb.id), NS.HUB_LINKS_LOCK)
        l.closed = true
    end
end

@testset "a hub keeps its person's knowledge bases, and knows who it is signed in as at each" begin
    get_, persist = NS._BIB_GET[], NS._KBS_PERSIST[]
    NS._KBS_PERSIST[] = nothing; empty!(NS._KBS_MEM)
    try
        @test NS.kb_add!("https://kb.example.org/projects#RF") == ["https://kb.example.org"]   # its site, once
        @test NS.kb_add!("https://kb.example.org") == ["https://kb.example.org"]
        NS.kb_add!("https://other.example.org")
        @test_throws ErrorException NS.kb_add!("kb.example.org")
        @test [s["signed_in"] for s in NS.kbs_status()] == [false, false]

        NS.publish_secret_set!(NS.bib_token_ref("https://kb.example.org"), "tok")
        NS._BIB_GET[] = (url, headers) -> url == "https://kb.example.org/api/me" && Dict(headers)["Authorization"] == "Bearer tok" ?
            NS.HTTP.Response(200, NS.JSON.json(Dict("name" => "Ada"))) : NS.HTTP.Response(401)
        st = NS.kbs_status()
        @test st[1]["signed_in"] && st[1]["name"] == "Ada" && !st[2]["signed_in"]

        # Taken off, and signed out there.
        @test NS.kb_remove!("https://kb.example.org") == ["https://other.example.org"]
        @test NS.bib_access_token("https://kb.example.org") == ""
    finally
        NS._BIB_GET[], NS._KBS_PERSIST[] = get_, persist
        empty!(NS._KBS_MEM)
    end
end

@testset "a hub asks its knowledge bases which projects a notebook could be shared with, by its folder's repository" begin
    get_, persist = NS._BIB_GET[], NS._KBS_PERSIST[]
    NS._KBS_PERSIST[] = nothing; empty!(NS._KBS_MEM)
    dir = mktempdir()
    run(`git -C $dir init -q`); run(`git -C $dir remote add origin git@github.com:reefs/survey.git`)
    p = joinpath(dir, "survey.jl"); write(p, "#%% code id=a\na = 1\n")
    rep = RE.parse_report(read(p, String))
    nb = NS.LiveNotebook("survey", p, rep, RE.InProcessKernel(), 1, String[], String[], ReentrantLock(),
                         Channel{String}[], ReentrantLock(), "", false, Dict{String,String}())
    asked = String[]
    try
        NS.kb_add!("https://kb.example.org")
        NS.publish_secret_set!(NS.bib_token_ref("https://kb.example.org"), "tok")
        NS._BIB_GET[] = (url, headers) -> begin
            push!(asked, url)
            endswith(url, "/api/me") && return NS.HTTP.Response(200, NS.JSON.json(Dict("name" => "Ada")))
            NS.HTTP.Response(200, NS.JSON.json(Dict("projects" => [Dict("key" => "RF", "name" => "Reefs", "codebase" => true, "members" => [])])))
        end
        @test NS.notebook_remote(nb) == "git@github.com:reefs/survey.git"
        here = NS.collab_projects_here(nb)
        @test here["remote"] == "git@github.com:reefs/survey.git"
        k = only(here["kbs"])
        @test k["url"] == "https://kb.example.org" && only(k["projects"])["key"] == "RF" && isempty(k["error"])
        @test any(u -> occursin("/api/collab/projects?remote=git%40github.com%3Areefs%2Fsurvey.git", u), asked)
    finally
        NS.publish_secret_set!(NS.bib_token_ref("https://kb.example.org"), "")
        NS._BIB_GET[], NS._KBS_PERSIST[] = get_, persist
        empty!(NS._KBS_MEM)
    end
end

@testset "a shared notebook says which room it is in, and goes back in while its person keeps it shared" begin
    p = joinpath(mktempdir(), "shared.jl"); write(p, "#%% code id=a\na = 1\n")
    rep = RE.parse_report(read(p, String))
    nb = NS.LiveNotebook("shared", p, rep, RE.InProcessKernel(), 1, String[], String[], ReentrantLock(),
                         Channel{String}[], ReentrantLock(), "", false, Dict{String,String}())
    @test NS.collab_record(nb) == Dict("kb" => "", "project" => "", "joined" => false, "trust" => false)
    NS.collab_shared!(nb, "https://kb.example.org", "RF")
    @test NS.collab_record(nb) == Dict("kb" => "https://kb.example.org", "project" => "RF", "joined" => true, "trust" => false)
    back = RE.parse_report(read(p, String)).meta                                              # in its file, for a copy's reader
    @test back["collab_kb"] == "https://kb.example.org" && back["collab_project"] == "RF"
    NS.collab_left!(nb)
    @test NS.collab_record(nb) == Dict("kb" => "https://kb.example.org", "project" => "RF", "joined" => false, "trust" => false)
end

@testset "a hub's front page shows who is working where, and asks to join for its person" begin
    get_, post, persist = NS._BIB_GET[], NS._BIB_POST[], NS._KBS_PERSIST[]
    NS._KBS_PERSIST[] = nothing; empty!(NS._KBS_MEM)
    sent = Any[]
    try
        NS.kb_add!("https://kb.example.org")
        NS.publish_secret_set!(NS.bib_token_ref("https://kb.example.org"), "tok")
        card = Dict("room" => "RF/doc-1", "project" => "RF", "document" => "doc-1", "title" => "Reef survey", "drop_in" => "ask",
                    "people" => [Dict("name" => "Ada"), Dict("name" => "Bea")], "others" => 1)
        NS._BIB_GET[] = (url, headers) -> endswith(url, "/api/me") ? NS.HTTP.Response(200, NS.JSON.json(Dict("name" => "Cy"))) :
            endswith(url, "/api/collab/working") ? NS.HTTP.Response(200, NS.JSON.json(Dict("cards" => [card]))) :
            occursin("/api/collab/knock/", url) ? NS.HTTP.Response(200, NS.JSON.json(Dict("answer" => "yes"))) : NS.HTTP.Response(404)
        NS._BIB_POST[] = (url, headers, body) -> (push!(sent, (url, Dict(headers), NS.JSON.parse(body))); NS.HTTP.Response(200, NS.JSON.json(Dict("id" => "k1"))))

        w = only(NS.kbs_working(; cards = true))
        @test w["people"] == 3 && w["notebooks"] == 1 && only(w["cards"])["title"] == "Reef survey"
        @test !haskey(only(NS.kbs_working()), "cards")
        @test NS.kb_knock("https://kb.example.org", "rf", "doc-1") == Dict("id" => "k1")
        url, headers, body = only(sent)
        @test url == "https://kb.example.org/api/projects/RF/collab/knock" && body == Dict("document" => "doc-1")
        @test headers["Authorization"] == "Bearer tok" && headers["X-Zemi"] == "1"
        @test NS.kb_knock_answer("https://kb.example.org", "k1") == "yes"
        # Only the hub's own knowledge bases are asked.
        @test haskey(NS.kb_knock("https://elsewhere.example.org", "RF", "doc-1"), "error") && length(sent) == 1
        @test NS.kb_knock_answer("https://elsewhere.example.org", "k1") == "gone"
    finally
        NS._BIB_GET[], NS._BIB_POST[], NS._KBS_PERSIST[] = get_, post, persist
        empty!(NS._KBS_MEM)
    end
end

@testset "a notebook shared with chosen people says so to its knowledge base, and its owner changes who" begin
    get_, post, persist = NS._BIB_GET[], NS._BIB_POST[], NS._KBS_PERSIST[]
    NS._KBS_PERSIST[] = nothing; empty!(NS._KBS_MEM)
    p = joinpath(mktempdir(), "chosen.jl"); write(p, "#%% code id=a\na = 1\n")
    rep = RE.parse_report(read(p, String))
    nb = NS.LiveNotebook("chosen", p, rep, RE.InProcessKernel(), 1, String[], String[], ReentrantLock(),
                         Channel{String}[], ReentrantLock(), "", false, Dict{String,String}())
    sent = Any[]
    try
        NS.kb_add!("https://kb.example.org")
        NS.publish_secret_set!(NS.bib_token_ref("https://kb.example.org"), "tok")
        NS._BIB_POST[] = (url, headers, body) -> begin
            push!(sent, (url, NS.JSON.parse(body)))
            endswith(url, "/collab/ticket") ?
                NS.HTTP.Response(200, NS.JSON.json(Dict("ticket" => "t", "room" => "RF/x", "path" => "/api/collab", "name" => "Ada"))) :
                NS.HTTP.Response(200, NS.JSON.json(Dict("owner" => 1, "members" => [3], "everyone" => false, "may_change" => true)))
        end
        NS._BIB_GET[] = (url, headers) -> NS.HTTP.Response(200, NS.JSON.json(Dict("owner" => 1, "members" => [2], "everyone" => false, "may_change" => true)))

        @test haskey(NS.collab_members(nb), "error")                          # shared in no room yet
        t = NS.collab_ticket(nb, "https://kb.example.org", "RF"; members = [2])
        @test t.ok && last(only(sent))["members"] == [2] && !t.hub_starting
        NS.collab_ticket(nb, "https://kb.example.org", "RF")
        @test !haskey(last(last(sent)), "members")                           # no choice: left as it is
        NS.collab_shared!(nb, t.origin, t.project)
        @test NS.collab_members(nb)["members"] == [2]
        r = NS.collab_members!(nb, [3])
        url, body = last(sent)
        @test r["members"] == [3] && url == "https://kb.example.org/api/projects/RF/collab/members" && body["members"] == [3]
        @test body["document"] == nb.report.meta["docid"]
    finally
        NS._BIB_GET[], NS._BIB_POST[], NS._KBS_PERSIST[] = get_, post, persist
        empty!(NS._KBS_MEM)
    end
end

@testset "a notebook reads its knowledge base's data through the hub, and a cell that follows it goes stale when it changes" begin
    get_, persist = NS._BIB_GET[], NS._KBS_PERSIST[]
    NS._KBS_PERSIST[] = nothing; empty!(NS._KBS_MEM)
    NS.publish_secret_set!(NS.bib_token_ref("https://kb.example.org"), "")   # not signed in there yet
    asked = Any[]
    answer = Ref{Any}(NS.HTTP.Response(200, ["X-Zemi-Fingerprint" => "f1", "Server" => "x"], "{}"))
    NS._BIB_GET[] = (url, headers) -> (push!(asked, (url, Dict(headers))); answer[])
    p = joinpath(mktempdir(), "atlas.jl"); write(p, "#%% code id=src\nsrc = 1\n#%% code id=use\nuse = src + 1\n")
    rep = RE.parse_report(read(p, String)); RE.build_dependencies!(rep)
    nb = NS.LiveNotebook("atlas", p, rep, RE.InProcessKernel(), 1, String[], String[], ReentrantLock(),
                         Channel{String}[], ReentrantLock(), "", false, Dict{String,String}())
    cell(id) = nb.report.cells[findfirst(c -> c.id == id, nb.report.cells)]
    try
        # A person's hub: the knowledge base the notebook is shared at, with their sign-in; the dataset only.
        @test_throws "Knowledge bases" NS.kb_data_get(nb, "/api/dataset")
        NS.kb_add!("https://kb.example.org")
        @test_throws "Sign in" NS.kb_data_get(nb, "/api/dataset")
        NS.publish_secret_set!(NS.bib_token_ref("https://kb.example.org"), "tok")
        r = NS.kb_data_get(nb, "/api/dataset?project=RF")
        @test r.status == 200 && r.headers == Dict("X-Zemi-Fingerprint" => "f1") && String(r.body) == "{}"
        @test last(asked)[1] == "https://kb.example.org/api/dataset?project=RF" && last(asked)[2]["Authorization"] == "Bearer tok"
        @test_throws "nothing else" NS.kb_data_get(nb, "/api/projects")
        @test_throws "nothing else" NS.kb_data_get(nb, "/api/datasets-elsewhere")
        # A hosted hub: its knowledge base, with the secret they share.
        withenv("KAIMONSLATE_HOSTED" => "zemi", "KAIMONSLATE_HOSTED_CHECK" => "https://rf.slate.kb.example.org/.zemi/check",
                "KAIMONSLATE_HOSTED_SECRET" => "s3cret") do
            NS.kb_data_get(nb, "/api/dataset/doc/2401.00001")
            @test last(asked)[1] == "https://rf.slate.kb.example.org/.zemi/dataset/doc/2401.00001"
            @test last(asked)[2]["X-Zemi-Hub-Secret"] == "s3cret" && !haskey(last(asked)[2], "Authorization")
        end
        # The long poll, read for the cell.
        answer[] = NS.HTTP.Response(200, NS.JSON.json(Dict("version" => "v2", "changed" => ["2401.00001"], "removed" => String[], "full" => false)))
        w = NS.kb_data_wait(nb, "project=RF", "v1")
        @test w.version == "v2" && w.changed == ["2401.00001"] && !w.full
        @test last(asked)[1] == "https://kb.example.org/api/dataset/wait?since=v1&project=RF"

        # What a cell read changed: it is marked stale, and nothing runs.
        NS._eval!(nb; wait_all = true)
        @test cell("src").state == RE.FRESH
        @test NS._run_kbop(nb, :kb_changed, (; cell = "src")) === true
        @test cell("src").state == RE.STALE && cell("use").state == RE.FRESH

        # A cell follows from its run until it runs again: told once the version moves on.
        calls = Any[]
        moved = Channel{Any}(1)
        ask(op, a) = (push!(calls, (op, a)); op === :kb_wait ? (isempty(filter(c -> c[1] === :kb_wait, calls[1:end-1])) ?
                         (; version = "v1") : (; version = "v2")) : (put!(moved, a); true))
        stops = Any[]
        task_local_storage(() -> RE._kb_follow(ask, "project=RF", "v1", f -> push!(stops, f)), :slate_cell, "src")
        @test take!(moved) == (; cell = "src") && length(stops) == 1
        @test [c[1] for c in calls] == [:kb_wait, :kb_wait, :kb_changed] && calls[1][2] == (; query = "project=RF", since = "v1")
        @test_throws "follows what the cell" RE._kb_follow(ask, "", "v1", f -> nothing)
    finally
        NS._BIB_GET[], NS._KBS_PERSIST[] = get_, persist
        empty!(NS._KBS_MEM)
    end
end

@testset "a bibliography cell that names no source cites the notebook's knowledge base" begin
    get_, persist = NS._BIB_GET[], NS._KBS_PERSIST[]
    NS._KBS_PERSIST[] = nothing; empty!(NS._KBS_MEM)
    NS._BIB_GET[] = (url, headers) -> NS.HTTP.Response(404)
    dir = mktempdir(); p = joinpath(dir, "refs.jl")
    write(p, "#%% md id=body\nAs shown [@x].\n\n#%% md id=refs bibliography\n\n#%% md id=named bibliography\nhttps://other.example.org\n")
    rep = RE.parse_report(read(p, String))
    nb = NS.LiveNotebook("refs", p, rep, RE.InProcessKernel(), 1, String[], String[], ReentrantLock(),
                         Channel{String}[], ReentrantLock(), "", false, Dict{String,String}())
    cell(id) = nb.report.cells[findfirst(c -> c.id == id, nb.report.cells)]
    try
        @test isempty(NS.bib_sources(cell("refs"), dir; nb))                 # no knowledge base: nothing to cite
        NS.kb_add!("https://kb.example.org"); NS.kb_add!("https://second.example.org")
        s = only(NS.bib_sources(cell("refs"), dir; nb))
        @test s.kind == :url && s.name == "https://kb.example.org"           # the hub's first
        nb.report.meta["collab_kb"] = "https://second.example.org"
        @test only(NS.bib_sources(cell("refs"), dir; nb)).name == "https://second.example.org"   # the one it was shared into
        @test only(NS.bib_sources(cell("named"), dir; nb)).name == "https://other.example.org"   # one it names is its own
    finally
        NS._BIB_GET[], NS._KBS_PERSIST[] = get_, persist
        empty!(NS._KBS_MEM)
    end
end

@testset "code from a room its person trusts is not held, and turning that on runs what was" begin
    p = joinpath(mktempdir(), "trust.jl"); write(p, "#%% code id=z\nz = 1\n#%% code id=w\nw = z + 1\n")
    rep = RE.parse_report(read(p, String)); RE.build_dependencies!(rep)
    nb = NS.LiveNotebook("trust", p, rep, RE.InProcessKernel(), 1, String[], String[], ReentrantLock(),
                         Channel{String}[], ReentrantLock(), "", false, Dict{String,String}())
    cell(id) = nb.report.cells[findfirst(c -> c.id == id, nb.report.cells)]
    NS._eval!(nb; wait_all = true)
    @test !NS.collab_trusts(nb)
    NS.collab_apply!(nb, [Dict("op" => "source", "id" => "z", "source" => "z = 2")])
    @test "z" in NS.held_cells(nb)

    # Turned on: what was held runs, and the room's next change waits for a run like one's own.
    NS.collab_trust!(nb, true)
    @test isempty(NS.held_cells(nb)) && NS.collab_record(nb)["trust"]
    @test timedwait(() -> cell("w").output !== nothing && cell("w").output.value_repr == "3", 30.0) == :ok
    NS.collab_apply!(nb, [Dict("op" => "source", "id" => "z", "source" => "z = 5")])
    @test !("z" in NS.held_cells(nb)) && cell("z").state != RE.BLOCKED
    NS._eval!(nb; wait_all = true)
    @test cell("w").output.value_repr == "6"

    # Turned off: held again. Joining and leaving keep the choice.
    NS.collab_trust!(nb, false)
    NS.collab_shared!(nb, "https://kb.example.org", "RF"); NS.collab_left!(nb)
    @test !NS.collab_trusts(nb)
    NS.collab_trust!(nb, true); NS.collab_left!(nb)
    @test NS.collab_trusts(nb)
    NS.collab_trust!(nb, false)
    NS.collab_apply!(nb, [Dict("op" => "source", "id" => "z", "source" => "z = 7")])
    @test "z" in NS.held_cells(nb)
end

@testset "a hosted hub lists its project's notebooks, makes one from a title, and opens nothing outside its folder" begin
    dir = mktempdir()
    mkpath(joinpath(dir, "rooms"))
    write(joinpath(dir, "survey.jl"), "#%% code id=a\n# a comment, not a title\na = 1\n#%% md id=intro\n@md\"\"\"\n# Reef survey\n\"\"\"\n")
    write(joinpath(dir, "rooms", "copy.jl"), "#%% md id=intro\n# A joined copy\n")
    old = Dict(k => get(ENV, k, nothing) for k in ("KAIMONSLATE_HOSTED", "KAIMONSLATE_PROJECT_DIR", "KAIMONSLATE_JOIN_DIR"))
    h = (; notebooks = Dict{String,Any}(), lock = ReentrantLock())
    try
        @test NS.hosted_dir() == "" && NS.hosted_allows("/etc/passwd")              # a hub of one's own opens anything
        ENV["KAIMONSLATE_HOSTED"] = "zemi"; ENV["KAIMONSLATE_JOIN_DIR"] = joinpath(dir, "rooms")
        @test NS.hosted_dir() == normpath(dir)                                     # the folder holding its join folder
        @test NS.hosted_allows(joinpath(dir, "survey.jl")) && NS.hosted_allows(joinpath(dir, "rooms", "copy.jl"))
        @test !NS.hosted_allows("/etc/passwd") && !NS.hosted_allows(joinpath(dir, "..", "elsewhere.jl")) && !NS.hosted_allows(dir * "-other/x.jl")
        nbs = NS.hosted_notebooks(h)
        @test [n["name"] for n in nbs] == ["survey.jl"] && only(nbs)["title"] == "Reef survey" && only(nbs)["open"] == ""
        p = NS.hosted_new_notebook!("Tide gauges: 2026")
        @test basename(p) == "tide_gauges_2026.jl" && dirname(p) == normpath(dir) && NS._file_title(p) == "Tide gauges: 2026"
        @test basename(NS.hosted_new_notebook!("Tide gauges 2026")) == "tide_gauges_2026_2.jl"
        @test_throws ErrorException NS.hosted_new_notebook!("   ")
        @test length(NS.hosted_notebooks(h)) == 3
        # Uploads are kept in the folder, unlisted; a standalone is unpacked into a folder of its own,
        # whose notebook is listed by its path in the project's folder and opened by it.
        up = NS.uploads_dir()
        @test up == joinpath(normpath(dir), ".uploads") && isdir(up)
        write(joinpath(up, "stray.jl"), "#%% md id=intro\n# Not listed\n")
        @test NS.import_target(joinpath(up, "Reef model.standalone.jl")) == joinpath(normpath(dir), "Reef_model")
        mkpath(joinpath(dir, "survey"))
        @test NS.import_target(joinpath(up, "survey.jl")) == joinpath(normpath(dir), "survey_2")
        model = mkpath(joinpath(dir, "reef_model"))
        write(joinpath(model, ".slatebundle.json"), """{"env": ".", "notebook": "model.jl"}""")
        write(joinpath(model, "model.jl"), "#%% md id=intro\n# Reef model\n")
        @test "reef_model/model.jl" in NS.hosted_notebook_files() && !any(f -> occursin("stray", f) || occursin("rooms", f), NS.hosted_notebook_files())
        @test NS.hosted_notebook_path("reef_model/model.jl") == joinpath(model, "model.jl")
        @test NS.hosted_notebook_path("../elsewhere.jl") === nothing && NS.hosted_notebook_path(".uploads/stray.jl") === nothing
        @test length(NS.hosted_notebooks(h)) == 4
        # Busy while a notebook runs a cell, so the knowledge base leaves its container up.
        @test !NS.hosted_busy(h)
        cell(state) = (; state, run = nothing)
        h.notebooks["x"] = (; report = (; cells = [cell(RE.FRESH), cell(RE.RUNNING)]))
        @test NS.hosted_busy(h)
        h.notebooks["x"] = (; report = (; cells = [cell(RE.FRESH)]))
        @test !NS.hosted_busy(h)
    finally
        for (k, v) in old; v === nothing ? delete!(ENV, k) : (ENV[k] = v); end
    end
end

@testset "a hosted hub runs notebook tools for an agent, only from its knowledge base and only on its project's notebooks" begin
    dir = mktempdir()
    write(joinpath(dir, "survey.jl"), "#%% code id=a\na = 1\n")
    old = Dict(k => get(ENV, k, nothing) for k in ("KAIMONSLATE_HOSTED", "KAIMONSLATE_PROJECT_DIR", "KAIMONSLATE_HOSTED_SECRET"))
    hub = NS.start_hub(; port = freeport())
    ran = Any[]
    try
        ENV["KAIMONSLATE_HOSTED"] = "zemi"; ENV["KAIMONSLATE_PROJECT_DIR"] = dir; ENV["KAIMONSLATE_HOSTED_SECRET"] = "s3cret"
        call(body; secret = "s3cret", headers = Pair{String,String}[]) =
            (r = NS.hosted_tool_response(hub, NS.HTTP.Request("POST", "/api/hosted/tool",
                                             ["X-Zemi-Hub-Secret" => secret, headers...], NS.JSON.json(body)));
                                         (r.status, isempty(r.body) ? Dict() : NS.JSON.parse(String(r.body))))
        @test first(call(Dict("tool" => "list"); secret = "wrong")) == 403
        @test first(call(Dict("tool" => "read", "notebook" => "survey"))) == 503            # nothing to run tools with
        NS.HOSTED_TOOLS[] = (tool, args) -> (push!(ran, (tool, args)); tool == "view" ? error("no such cell") :
                                             tool == "add_cell" ? NS.add_cell!(hub.notebooks[args["notebook"]], "", "code") : "done")
        st, b = call(Dict("tool" => "list"))
        @test st == 200 && [n["name"] for n in b["notebooks"]] == ["survey.jl"]
        st, b = call(Dict("tool" => "read", "notebook" => "survey", "args" => Dict("cells" => "a")))
        @test st == 200 && b["result"] == "done" && last(ran) == ("read", Dict("cells" => "a", "notebook" => b["notebook"]))
        @test startswith(call(Dict("tool" => "view", "notebook" => "survey.jl"))[2]["result"], "⛔ no such cell")
        # The cells an agent adds are its own, and a run it starts is its person's.
        st, b = call(Dict("tool" => "add_cell", "notebook" => "survey"); headers = ["X-Zemi-User" => "7", "X-Zemi-Name" => "Claude for Ada"])
        nb = hub.notebooks[b["notebook"]]
        @test st == 200 && NS.provenance(nb) == Dict(b["result"] => "Claude for Ada")
        @test NS.run_actor(nb) == (; id = "zemi:7", name = "Claude for Ada")
        call(Dict("tool" => "read", "notebook" => "survey"); headers = ["X-Zemi-Name" => "Claude for Bea"])
        @test length(NS.provenance(nb)) == 1                                                  # nothing added, nothing recorded
        @test first(call(Dict("tool" => "dbg_eval", "notebook" => "survey"))) == 400        # not a notebook tool here
        @test first(call(Dict("tool" => "read", "notebook" => "../etc/passwd"))) == 404     # not one of the project's
        @test first(call(Dict("tool" => "read", "notebook" => "missing"))) == 404
        n = length(ran)
        withenv("KAIMONSLATE_HOSTED" => nothing) do
            @test first(call(Dict("tool" => "read", "notebook" => "survey"))) == 404        # a hub of one's own has no such route
        end
        @test length(ran) == n
        # A tool that takes no notebook runs without one.
        st, b = call(Dict("tool" => "api", "args" => Dict("topic" => "echart")))
        @test st == 200 && last(ran) == ("api", Dict("topic" => "echart"))
        # The catalog: Slate's tools as described by what started the hub, and the notebooks' own,
        # read from their source.
        write(joinpath(dir, "tools.jl"), "#%% code id=t\n\"\"\"\nThe first numbers.\n\"\"\"\n@agent_tool access = :view fib(n::Int) = n\n")
        NS.HOSTED_TOOL_INFO[] = t -> (; description = "about $t", schema = Dict("type" => "object", "properties" => Dict()))
        catalog(secret) = (r = NS.hosted_tools_response(hub, NS.HTTP.Request("GET", "/api/hosted/tools", ["X-Zemi-Hub-Secret" => secret]));
                           (r.status, isempty(r.body) ? Dict() : NS.JSON.parse(String(r.body))))
        @test first(catalog("wrong")) == 403
        st, c = catalog("s3cret")
        @test st == 200 && [t["name"] for t in c["tools"]] == collect(NS.HOSTED_AGENT_TOOLS) && c["tools"][1]["description"] == "about read"
        nt = only(c["notebook_tools"])
        @test nt["name"] == "fib" && nt["notebook"] == "tools.jl" && nt["cell"] == "t" && nt["access"] == "view" &&
              nt["description"] == "The first numbers." && nt["schema"]["required"] == ["n"]
        # A declared tool is called by its notebook; one it does not declare is refused.
        st, b = call(Dict("tool" => "nope", "notebook" => "survey", "declared" => true))
        @test st == 200 && b["result"] == "⛔ survey.jl offers no tool nope"
        # A notebook that keeps agents to its own tools refuses Slate's, and still runs its own.
        write(joinpath(dir, "table.jl"), "#%% code id=a\na = 1\n\n# ╔═╡ Slate.config · per-notebook settings (Settings panel)\n#   agenttoolsonly = true\n# ╚═╡\n")
        n = length(ran)
        @test first(call(Dict("tool" => "read", "notebook" => "table"))) == 403 && length(ran) == n
        st, b = call(Dict("tool" => "nope", "notebook" => "table", "declared" => true))
        @test st == 200 && b["result"] == "⛔ table.jl offers no tool nope"
    finally
        NS.HOSTED_TOOLS[] = nothing
        NS.HOSTED_TOOL_INFO[] = nothing
        try NS.stop_hub(hub) catch end
        for (k, v) in old; v === nothing ? delete!(ENV, k) : (ENV[k] = v); end
    end
end

@testset "a hosted hub's Agent panel runs its agent at the knowledge base, for the person who asked" begin
    dir = mktempdir()
    p = joinpath(dir, "survey.jl")
    write(p, "#%% code id=a\na = 1\n")
    keys_ = ("KAIMONSLATE_HOSTED", "KAIMONSLATE_PROJECT_DIR", "KAIMONSLATE_HOSTED_SECRET", "KAIMONSLATE_HOSTED_CHECK")
    old = Dict(k => get(ENV, k, nothing) for k in keys_)
    oldpost = NS._BIB_POST[]
    hub = NS.start_hub(; port = freeport())
    posted = Any[]
    try
        ENV["KAIMONSLATE_HOSTED"] = "zemi"; ENV["KAIMONSLATE_PROJECT_DIR"] = dir; ENV["KAIMONSLATE_HOSTED_SECRET"] = "s3cret"
        ENV["KAIMONSLATE_HOSTED_CHECK"] = "https://urs.example.org/.zemi/check"
        nb = hub.notebooks[NS.open_notebook!(hub, p)]
        NS.run_actor!(nb, NS.HTTP.Request("POST", "/api/x/chat", ["X-Zemi-User" => "7", "X-Zemi-Name" => "Ada"]))
        answer = Ref{Any}((200, Dict("reply" => "{\"agent_id\":\"kb-agent\"}")))
        NS._BIB_POST[] = (url, headers, body) -> (push!(posted, (; url, headers = Dict(headers), body = NS.JSON.parse(body)));
                                                  NS.HTTP.Response(answer[][1], NS.JSON.json(answer[][2])))
        # Opening the notebook's agent asks the knowledge base, with the secret, the person and the notebook.
        @test NS.hosted_agent_call(hub, :agent_open, Dict{String,Any}("id" => "slate-" * nb.id, "model" => "sonnet")) ==
              "{\"agent_id\":\"kb-agent\"}"
        q = last(posted)
        @test q.url == "https://urs.example.org/.zemi/agent" && q.headers["X-Zemi-Hub-Secret"] == "s3cret"
        @test q.body["tool"] == "agent_open" && q.body["user"] == "7" && q.body["notebook"] == "survey.jl"
        @test q.body["args"]["model"] == "sonnet"
        # Later calls name the agent, routed to its notebook.
        lock(() -> (NS._AGENT_ROUTES["kb-agent"] = nb), NS._AGENT_LOCK)
        NS.hosted_agent_call(hub, :agent_send, Dict{String,Any}("agent_id" => "kb-agent", "text" => "plot it"))
        @test last(posted).body["notebook"] == "survey.jl" && last(posted).body["user"] == "7"
        # A refusal reaches the panel as Kaimon's errors do.
        answer[] = (403, Dict("error" => "Not this project's hub"))
        @test NS.hosted_agent_call(hub, :agent_status, Dict{String,Any}("agent_id" => "kb-agent")) == "Error: Not this project's hub"
        # The agent's events come back with the secret and show in the notebook's panel.
        ev(secret) = NS.hosted_agent_events_response(NS.HTTP.Request("POST", "/api/hosted/agent-events", ["X-Zemi-Hub-Secret" => secret],
            NS.JSON.json(Dict("agent_id" => "kb-agent",
                              "events" => [Dict("ts" => 1.0, "kind" => "assistant_text", "turn" => 1, "data" => Dict("text" => "Plotted."))]))))
        @test ev("wrong").status == 403
        @test ev("s3cret").status == 200
        logged = lock(() -> copy(get(NS._AGENT_LOG, nb.id, String[])), NS._AGENT_LOCK)
        @test any(s -> occursin("Plotted.", s) && !occursin("\"ts\"", s), logged)
    finally
        NS._BIB_POST[] = oldpost
        lock(() -> delete!(NS._AGENT_ROUTES, "kb-agent"), NS._AGENT_LOCK)
        try NS.stop_hub(hub) catch end
        for (k, v) in old; v === nothing ? delete!(ENV, k) : (ENV[k] = v); end
    end
end
