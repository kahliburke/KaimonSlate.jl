# Running a cell on another participant's worker (collab_peer.jl): the owner's hub answers an ask at
# once from what its owner allowed the asking hub's key, or keeps it for them to answer, and gives its
# worker the policy that lets the run through.
using ReTest
using KaimonSlate
const NS = KaimonSlate.NotebookServer
import SHA, TOML
include(joinpath(@__DIR__, "freeport.jl"))

# A hub channel that keeps what is sent on it.
struct SentChannel
    sent::Vector{Any}
end
NS.DataChannels.send(c::SentChannel, s::AbstractString) = (push!(c.sent, NS.JSON.parse(s)); nothing)

# Ada's hub in a room with Bea's, whose key the knowledge base vouches for.
function room(; worker = true)
    pushed = String[]
    w = (; endpoint = "tcp://127.0.0.1:5999", server_key = "S"^40, policy! = t -> push!(pushed, t))
    NS._WORKER_OF[] = nb -> worker ? w : error("This notebook's worker is not a gated one: it runs nothing for others")
    nb = (; id = "runs-test")
    l = NS.HubLink(nb.id, "WT/doc", "ws://kb", "ada1", "Ada", Dict{String,NS.HubPeer}(), ReentrantLock(), ReentrantLock(),
                   "A"^40, nothing, Dict{Tuple{String,String},NamedTuple}(), nb, nothing, false)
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
        @test m["endpoint"] == "tcp://127.0.0.1:5999" && m["server_key"] == "S"^40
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
        @test only(NS.collab_allowances(r.nb, r.l).allowed) == (; key = "B"^40, name = "Bea", always = false, codes = 1)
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

        NS.collab_disallow!("B"^40)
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
