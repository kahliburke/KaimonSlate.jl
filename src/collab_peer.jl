# Running a cell on another participant's worker (see collab_hub.jl and the worker's `_peer_run`).
# Each hub has a CURVE key pair of its own, which the knowledge base vouches for (collab_keys.jl) and
# which it presents to another's worker. A participant runs a cell where they choose: the hub sends
# the cell's text and its SHA-256 to the worker owner's hub, which answers from what its owner allows
# that key (anything, this code, or this run once) or asks its owner. Once allowed, the owner's hub
# pushes the policy to its worker (gate protocol v3), which checks every run against it, and the
# asking hub sends the code to the worker itself, over the channel between the hubs (`_worker_tunnel`).

"Where a hub keeps its CURVE key pair: Slate's config folder, readable by its owner alone."
hub_key_path() = joinpath(SlateHome.config_home(), "collab", "hub.key")

const _HUB_KEYPAIR = Ref{Union{Nothing,Tuple{String,String}}}(nothing)

"""
    hub_keypair() -> (public, secret)

This hub's CURVE key pair (Z85), made the first time and kept in `hub_key_path()` (public key, then
secret, one per line, mode 0600).
"""
function hub_keypair()
    kp = _HUB_KEYPAIR[]
    kp === nothing || return kp
    path = hub_key_path()
    if isfile(path)
        lines = readlines(path)
        length(lines) >= 2 && length(lines[1]) == 40 && length(lines[2]) == 40 && return (_HUB_KEYPAIR[] = (lines[1], lines[2]))
    end
    pub, sec = zeros(UInt8, 41), zeros(UInt8, 41)
    ccall((:zmq_curve_keypair, ZMQ.lib.libzmq), Cint, (Ptr{UInt8}, Ptr{UInt8}), pub, sec) == 0 ||
        error("This libzmq has no CURVE")
    kp = (unsafe_string(pointer(pub)), unsafe_string(pointer(sec)))
    mkpath(dirname(path))
    tmp = path * ".tmp"
    open(tmp, "w") do io
        chmod(tmp, 0o600)
        println(io, kp[1]); println(io, kp[2])
    end
    mv(tmp, path; force = true)
    return (_HUB_KEYPAIR[] = kp)
end

const _ZMQ_CURVE_PUBLICKEY, _ZMQ_CURVE_SECRETKEY, _ZMQ_CURVE_SERVERKEY = 48, 49, 50

function _zset(sock, opt::Integer, s::AbstractString)
    b = codeunits(String(s))
    rc = GC.@preserve b ZMQ.lib.zmq_setsockopt(sock, Cint(opt), pointer(b), length(b))
    rc == 0 || error("zmq_setsockopt($opt) failed")
end

# A reply on `sock` by `deadline` (`time()`), or `nothing`. ZMQ.jl's `rcvtimeo` wait starts again
# whenever the socket's descriptor signals, and libzmq signals it on its own events (each reconnect
# after a refused handshake), so a peer the worker refuses would be waited on for ever. This reads
# without blocking and polls on a short backoff, which also suits Windows, where a poll handle per
# wait misbehaves.
function _recv_by(sock::ZMQ.Socket, deadline::Float64)
    msg = ZMQ.Message()
    pause = 0.002
    while true
        ZMQ.lib.zmq_msg_recv(msg, sock, ZMQ.ZMQ_DONTWAIT) != -1 && return collect(msg)
        ZMQ.lib.zmq_errno() == ZMQ.EAGAIN || error("Receiving from the other worker failed: ", ZMQ.jl_zmq_error_str())
        time() >= deadline && return nothing
        sleep(pause)
        pause = min(2pause, 0.05)
    end
end

"""
    peer_ask(endpoint, server_key, text; timeout = 60) -> String

Ask another participant's worker at `endpoint` (`tcp://host:port`), whose CURVE server key is
`server_key`, as this hub's key: send `text` (a TOML request) and return its answer.
"""
function peer_ask(endpoint::AbstractString, server_key::AbstractString, text::AbstractString; timeout::Real = 60)
    pub, sec = hub_keypair()
    ctx = ZMQ.Context()
    sock = ZMQ.Socket(ctx, ZMQ.REQ)
    try
        sock.linger = 0
        _zset(sock, _ZMQ_CURVE_SERVERKEY, server_key)
        _zset(sock, _ZMQ_CURVE_PUBLICKEY, pub)
        _zset(sock, _ZMQ_CURVE_SECRETKEY, sec)
        ZMQ.connect(sock, endpoint)
        ZMQ.send(sock, text)
        reply = _recv_by(sock, time() + timeout)
        reply === nothing && error("The other worker did not answer in $(timeout) s (not admitted, or away)")
        return String(reply)
    finally
        close(sock)
        close(ctx)
    end
end


# ── What this hub's workers run for others, on the owner's hub ───────────────────────────────────

"""
What another hub may run on a notebook's worker here, given in its room: anything (`always`), code by its SHA-256
(`hashes`), or code one time each (`once`, `(; id, hash, at)`, used up by the worker).
"""
mutable struct RunAllowance
    name::String
    always::Bool
    const hashes::Set{String}
    const once::Vector{NamedTuple}
end
RunAllowance(name) = RunAllowance(name, false, Set{String}(), NamedTuple[])

# By room, the other hub's key, and the person it asks for: given in a notebook's room, for its worker.
# A hosted hub (a project's server) asks for whichever of its people pressed Run, and what its owner
# allows one of them is theirs alone; another person's own hub asks for no one (`""`).
const _ALLOWED = Dict{Tuple{String,String,String},RunAllowance}()
"The text each hub last ran of each cell here, for each person, by room (the notebook's document), `(room, key, person, cell) → source`: what a new ask is compared with."
const _LAST_RUN = Dict{Tuple{String,String,String,String},String}()
const _ALLOWED_LOCK = ReentrantLock()
"How long a one-time allowance waits to be used."
const RUN_ONCE_SECONDS = 600
"How long a hub waits for the owner of a worker to answer an ask to run on it."
const RUN_ASK_SECONDS = 300.0

"""
The notebook's worker, when it is one others can run code on (a gated worker serving CURVE):
`(; endpoint, server_key, policy!, ran)`, `policy!(toml)` giving it the policy and `ran(cell, hash)`
asking after a peer's run of a cell there (the worker's `__slate_peer_ran`).
"""
function _shared_worker(nb)
    k = nb.kernel
    k isa ReportEngine.GateKernel || error("This notebook's worker is not a gated one: it runs nothing for others")
    keys = ReportEngine._local_curve_keys()
    keys === nothing && error("This notebook's worker serves without CURVE, so it cannot tell who asks: it runs nothing for others")
    return (; server_key = keys.server, endpoint = "tcp://127.0.0.1:$(k.port)",
              policy! = toml -> ReportEngine._tool(k, "__slate_peer_policy", Dict("policy" => toml)),
              ran = (cell, hash) -> ReportEngine._tool(k, "__slate_peer_ran", Dict("label" => cell, "hash" => hash); timeout = 15.0))
end
"How a notebook's worker is reached: `_shared_worker`, or a stand-in."
const _WORKER_OF = Ref{Any}(_shared_worker)

# Room `room`'s policy, as its notebook's worker takes it (see the worker's `__slate_peer_policy`).
function _policy_toml(room::AbstractString)
    keys, allow = Dict{String,String}(), Dict{String,Any}()
    lock(_ALLOWED_LOCK) do
        # The worker knows hubs by key alone: a hosted hub's entry is what any of its people may run,
        # and the hub, its project's server, asks for each person before it sends their code.
        bykey = Dict{String,Vector{RunAllowance}}()
        for (k, a) in _ALLOWED
            k[1] == room && push!(get!(Vector{RunAllowance}, bykey, k[2]), a)
        end
        for (i, key) in enumerate(sort!(collect(Base.keys(bykey))))
            as = bykey[key]
            foreach(a -> filter!(o -> time() - o.at < RUN_ONCE_SECONDS, a.once), as)
            id = "p$i"
            keys[key] = id
            allow[id] = Dict("always" => any(a -> a.always, as), "hashes" => sort!(collect(union((a.hashes for a in as)...))),
                             "once" => [Dict("id" => o.id, "hash" => o.hash) for a in as for o in a.once])
        end
    end
    return sprint(TOML.print, Dict("keys" => keys, "allow" => allow))
end

_push_policy!(w, room::AbstractString) = w.policy!(_policy_toml(room))

# Every worker of a notebook in a room takes the policy again: after an allowance is taken back.
function _push_policy_everywhere!()
    for l in lock(() -> collect(values(HUB_LINKS)), HUB_LINKS_LOCK)
        try _push_policy!(_WORKER_OF[](l.nb), l.room) catch end
    end
end

_allowed(room, key, who, hash) = lock(_ALLOWED_LOCK) do
    a = get(_ALLOWED, (String(room), String(key), String(who)), nothing)
    a !== nothing && (a.always || hash in a.hashes)
end

# An ask from hub `p` to run code here (a `run_ask` on the channel), answered when its owner has
# allowed the code already, else kept for its owner to answer (`collab_answer!`).
function _run_asked!(l::HubLink, p::HubPeer, m)
    id, cell = string(get(m, "id", "")), string(get(m, "cell", ""))
    hash, source = string(get(m, "hash", "")), string(get(m, "source", ""))
    # The person a hosted hub asks for: allowances are theirs, and the ask names them.
    f = get(m, "for", nothing)
    who = f isa AbstractDict ? first(string(get(f, "id", "")), 120) : ""
    whoname = f isa AbstractDict ? first(string(get(f, "name", "")), 120) : ""
    name = isempty(who) ? p.name : string(isempty(whoname) ? who : whoname, ", on ", p.name)
    no(why) = _hub_send(p, Dict("t" => "run_answer", "id" => id, "ok" => false, "why" => why))
    p.vouched === nothing && return no("The knowledge base does not vouch for your hub's key")
    bytes2hex(SHA.sha256(source)) == hash || return no("The code is not the code its hash names")
    w = try _WORKER_OF[](l.nb) catch e; return no(sprint(showerror, e)) end
    # A hosted hub is its project's server: it runs what anyone the knowledge base vouches for in the
    # room sends (the project's contributors), with no one to ask.
    collab_hosted() && lock(() -> (get!(() -> RunAllowance(name), _ALLOWED, (l.room, p.key, who)).always = true), _ALLOWED_LOCK)
    if _allowed(l.room, p.key, who, hash)
        lock(() -> (_LAST_RUN[(l.room, p.key, who, cell)] = source), _ALLOWED_LOCK)
        return _run_go!(p, id, w, l.room; nb = l.nb, cell, hash, name)
    end
    ReportEngine._rlog("collab: $name asks to run $cell; waiting for this hub's person")
    was = lock(() -> get(_LAST_RUN, (l.room, p.key, who, cell), ""), _ALLOWED_LOCK)
    lock(() -> (l.asks[(p.id, who, cell)] = (; peer = p.id, who, name, key = p.key, cell, hash, source, was, id, at = time())), l.lock)
    _hubs_changed(l)
end

function _run_go!(p::HubPeer, id, w, room::AbstractString; nb = nothing, cell = "", hash = "", name = "")
    _push_policy!(w, room)
    _hub_send(p, Dict("t" => "run_answer", "id" => id, "ok" => true, "server_key" => w.server_key))
    (nb === nothing || isempty(cell) || !hasproperty(w, :ran)) || errormonitor(Threads.@spawn _peer_ran_watch(nb, w, cell, hash, name))
    return nothing
end

# How long the other hub has to start a run it was let go with, and the longest a run is waited for.
const PEER_RAN_START_SECONDS = 90.0
const PEER_RAN_MAX_SECONDS = 6 * 3600.0

# A run let go on this notebook's worker computes into its namespace: once it is done, this notebook
# takes its result (`peer_ran_here!`). Asked of the worker until it says so, or the run never starts.
function _peer_ran_watch(nb, w, cell::AbstractString, hash::AbstractString, name::AbstractString)
    t0, started, wait = time(), false, 0.25
    while time() - t0 < PEER_RAN_MAX_SECONDS
        sleep(wait); wait = min(2.0, wait * 1.5)
        r = try w.ran(String(cell), String(hash)) catch; continue end
        st = string(get(r, :state, "none"))
        if st == "done"
            peer_ran_here!(nb, cell, hash, r.wire; by = name)
            return
        end
        started |= st == "running"
        (!started && time() - t0 > PEER_RAN_START_SECONDS) && return
    end
end

"""
    peer_ran_here!(nb, cell, hash, wire; by) -> Symbol

Another person's run of cell `cell` (code `hash`) has computed into notebook `nb`'s namespace on its
worker. When the cell here is that code, it takes the run's output as its own run's (`:taken`): its
hold lets go, and its readers wait for a run. Otherwise the values it writes are another version's,
so it and its readers wait for a run (`:stale`). `:gone` when the cell is no longer here.
"""
function peer_ran_here!(nb, cell::AbstractString, hash::AbstractString, wire; by::AbstractString = "")
    taken = lock(nb.lock) do
        i = _index_of(nb.report.cells, cell)
        i === nothing && return :gone
        c = nb.report.cells[i]
        c.run === nothing || return :busy
        readers = dependents_of(nb.report, Set([String(cell)]))
        if bytes2hex(SHA.sha256(c.source)) == hash
            out = ReportEngine._wire_to_output(wire)
            c.binds = out.binds
            ReportEngine.mark_result!(c, out)
            _release_held_on!(nb, cell, c.state)
            touched = [c]
        else
            ReportEngine.restale!(c)
            touched = [c]
        end
        for d in nb.report.cells
            (d.id in readers && d.id != cell && d.run === nothing) && ReportEngine.restale!(d) && push!(touched, d)
        end
        nb.version += 1
        foreach(x -> _broadcast_progress(nb, x), touched)
        bytes2hex(SHA.sha256(c.source)) == hash ? :taken : :stale
    end
    taken == :taken && hold_cells!(nb, [String(cell)]; held = false)
    ReportEngine._rlog("collab: $(isempty(by) ? "another hub" : by)'s run of $cell " *
                       (taken == :taken ? "shows here" : taken == :stale ? "was of other code: it waits for a run here" : "is not shown ($taken)"))
    return taken
end

"""
    collab_answer!(nb, peer, cell, answer) -> NamedTuple

Answer hub `peer`'s ask to run cell `cell`'s text on this notebook's worker: `"once"` this run,
`"code"` this text whenever they run it, `"always"` anything they send until taken back, `"deny"`.
"""
function collab_answer!(nb, peer::AbstractString, cell::AbstractString, answer::AbstractString; who::AbstractString = "")
    answer in ("once", "code", "always", "deny") || error("An answer is once, code, always or deny")
    l = lock(() -> get(HUB_LINKS, nb.id, nothing), HUB_LINKS_LOCK)
    l === nothing && error("This notebook is in no room")
    a, p = lock(l.lock) do
        pop!(l.asks, (String(peer), String(who), String(cell)), nothing), get(l.peers, String(peer), nothing)
    end
    a === nothing && error("No such ask")
    (p === nothing || p.state != :open) && error("$(a.name)'s hub has left the room")
    if answer == "deny"
        _hub_send(p, Dict("t" => "run_answer", "id" => a.id, "ok" => false, "why" => "$(l.name) declined to run it"))
        return (; cell = a.cell, answer)
    end
    w = _WORKER_OF[](nb)
    lock(_ALLOWED_LOCK) do
        x = get!(() -> RunAllowance(a.name), _ALLOWED, (l.room, a.key, a.who))
        x.name = a.name
        answer == "always" ? (x.always = true) :
        answer == "code" ? push!(x.hashes, a.hash) :
        push!(x.once, (; id = bytes2hex(rand(UInt8, 8)), hash = a.hash, at = time()))
        _LAST_RUN[(l.room, a.key, a.who, a.cell)] = a.source
    end
    _run_go!(p, a.id, w, l.room; nb, cell = a.cell, hash = a.hash, name = a.name)
    return (; cell = a.cell, answer)
end

"Take back what hub key `key` was allowed to run on notebook `nb`'s worker, in its room, for person `who` (`\"\"` for a hub that asks for no one)."
function collab_disallow!(nb, key::AbstractString; who::AbstractString = "")
    l = lock(() -> get(HUB_LINKS, nb.id, nothing), HUB_LINKS_LOCK)
    l === nothing && error("This notebook is in no room")
    lock(() -> delete!(_ALLOWED, (l.room, String(key), String(who))), _ALLOWED_LOCK)
    try _push_policy!(_WORKER_OF[](nb), l.room) catch end
    return (; key = String(key), who = String(who))
end

"""
    collab_allowances(nb, l) -> NamedTuple

What the page shows of running for others: `asks`, the others' asks waiting on this hub's owner
(`(; peer, name, cell, hash, source, was)`, `was` the text they last ran of the cell here), and
`allowed`, who may run what (`(; key, name, always, codes)`). `can_share` says whether this
notebook's worker can run code for others, `why_not` why it cannot.
"""
function collab_allowances(nb, l)
    here = Set(p.id for p in lock(() -> collect(values(l.peers)), l.lock) if p.state == :open)
    asks = [(; a.peer, a.who, a.name, a.cell, a.hash, a.source, a.was)
            for a in sort!(lock(() -> collect(values(l.asks)), l.lock); by = a -> a.at) if a.peer in here]
    allowed = lock(_ALLOWED_LOCK) do
        [(; key = k[2], who = k[3], a.name, a.always, codes = length(a.hashes)) for (k, a) in _ALLOWED if k[1] == l.room && (a.always || !isempty(a.hashes))]
    end
    why_not = try _WORKER_OF[](nb); "" catch e; sprint(showerror, e) end
    return (; asks, allowed, can_share = isempty(why_not), why_not)
end

# ── Running elsewhere, on the asking hub ─────────────────────────────────────────────────────────

# Who did what last on each notebook of a hosted hub, which serves many people: the person whose
# action a run follows, named when the run is asked of another person's hub (`collab_run_on`).
const _RUN_ACTOR = Dict{String,NamedTuple}()
const _RUN_ACTOR_LOCK = ReentrantLock()

"Note that the person `req` comes from (a page of a hosted hub) acted on notebook `nb`. Nothing on a hub of one's own."
function run_actor!(nb, req)
    collab_hosted() || return nothing
    p = ws_person(req)
    isempty(p.id) || lock(() -> (_RUN_ACTOR[nb.id] = p), _RUN_ACTOR_LOCK)
    return nothing
end

"The person who acted last on notebook `nb` of a hosted hub, `(; id, name)`, or `nothing`."
run_actor(nb) = lock(() -> get(_RUN_ACTOR, nb.id, nothing), _RUN_ACTOR_LOCK)

"""
    collab_run_on(nb, cell, peer, source) -> Dict

Run `source`, cell `cell`'s text, on the worker of hub `peer` in the room:
asked of its owner's hub, which answers at once when its owner has allowed it, else when they have
answered. The run's `stdout`, `stderr`, `value`, `displays`, `exception` and `duration_ms`, with
`ran_on`, whose worker it was, or `error`.
"""
function collab_run_on(nb, cell::AbstractString, peer::AbstractString, source::AbstractString; who = nothing)
    l = lock(() -> get(HUB_LINKS, nb.id, nothing), HUB_LINKS_LOCK)
    l === nothing && error("This notebook is in no room")
    p = lock(() -> get(l.peers, String(peer), nothing), l.lock)
    (p === nothing || p.state != :open) && error("That hub is not in the room")
    hash = bytes2hex(SHA.sha256(source))
    r = try
        ask = Dict{String,Any}("t" => "run_ask", "cell" => String(cell), "hash" => hash, "source" => String(source))
        who === nothing || (ask["for"] = Dict("id" => who.id, "name" => who.name))
        _hub_ask(p, ask; timeout = RUN_ASK_SECONDS)
    catch e
        return Dict{String,Any}("error" => "$(p.name) did not answer: " * sprint(showerror, e), "ran_on" => p.name)
    end
    get(r, "ok", false) === true || return Dict{String,Any}("error" => string(get(r, "why", "Not allowed")), "ran_on" => p.name)
    # Their worker, reached over the channel between the two hubs, wherever its machine is.
    tunnel = _worker_tunnel(p)
    answer = try
        peer_ask(tunnel.endpoint, string(r["server_key"]),
                 sprint(TOML.print, Dict("verb" => "run", "source" => String(source), "hash" => hash, "label" => String(cell))))
    finally
        tunnel.close()
    end
    out = TOML.parse(answer)
    out["ran_on"] = p.name
    return out
end

# ── Where each cell runs, as this hub's person prefers ───────────────────────────────────────────

# Each notebook's preferences as read from its sidecar, so the run path can ask for every cell's side.
const _RUNS_ON = WeakKeyDict{Any,Dict{String,Any}}()
const _RUNS_ON_LOCK = ReentrantLock()

"""
    runs_on(nb) -> Dict{String,Any}

Where this hub's person runs each of notebook `nb`'s cells, when not here: cell id → `{key, name}`,
the hub (by its key) and its person. Kept in the notebook's sidecar, so it is theirs alone and
survives the room.
"""
runs_on(nb) = copy(_runs_on(nb))
_runs_on(nb) = lock(_RUNS_ON_LOCK) do
    get!(() -> something(SlateHistory.read_side(nbdoc(nb), "runs_on"), Dict{String,Any}()), _RUNS_ON, nb)
end

"Set where cell `cell` runs for this hub's person: on hub `key` (`name` its person's), or here when `key` is empty."
function runs_on!(nb, cell::AbstractString, key::AbstractString, name::AbstractString)
    r = runs_on(nb)
    isempty(key) ? delete!(r, String(cell)) : (r[String(cell)] = Dict("key" => String(key), "name" => String(name)))
    SlateHistory.write_side!(nbdoc(nb), "runs_on", r)
    lock(() -> (_RUNS_ON[nb] = r), _RUNS_ON_LOCK)
    return copy(r)
end

# ── Another person's worker as a side of the notebook ────────────────────────────────────────────
# A cell this hub's person runs on another's worker has that person's hub as its side, like a region:
# every run of it (its ▶, the stale pass, a re-run of everything) goes there. While that hub is not in
# the room the cell runs on its own side, and goes back when the hub returns. Values do not cross: each
# person's worker computes the notebook's values itself.

"The side named for hub key `key`."
peer_side(key::AbstractString) = "@" * first(bytes2hex(SHA.sha256(String(key))), 12)
is_peer_side(side::AbstractString) = startswith(side, "@")

# The hub in `nb`'s room with key `key`, open, or nothing.
function _open_peer(nb, key::AbstractString)
    l = lock(() -> get(HUB_LINKS, nb.id, nothing), HUB_LINKS_LOCK)
    (l === nothing || l.closed) && return nothing
    lock(l.lock) do
        for p in values(l.peers)
            p.key == key && p.state == :open && p.vouched !== nothing && return p
        end
        return nothing
    end
end

"Whether any of `nb`'s cells runs on another's worker now."
peer_routed(nb) = any(((id, pref),) -> _open_peer(nb, string(get(pref, "key", ""))) !== nothing, _runs_on(nb))

"The side cell `id` runs on for this hub's person when it is another's worker, else `\"\"`."
function cell_peer_side(nb, id::AbstractString)
    pref = get(_runs_on(nb), String(id), nothing)
    pref === nothing && return ""
    key = string(get(pref, "key", ""))
    return _open_peer(nb, key) === nothing ? "" : peer_side(key)
end

"The person whose worker side `side` is, from this hub's preferences."
function peer_side_name(nb, side::AbstractString)
    for pref in values(_runs_on(nb))
        peer_side(string(get(pref, "key", ""))) == side && return string(get(pref, "name", ""))
    end
    return ""
end

"""
    PeerKernel(nb, key, name)

The kernel of a side that is another person's worker: a run is asked of their hub, which answers as
its owner allows (`collab_run_on`), and comes back as the cell's output.
"""
struct PeerKernel <: ReportEngine.Kernel
    nb::Any
    key::String
    name::String
end

function peer_kernel(nb, side::AbstractString)
    for pref in values(_runs_on(nb))
        key = string(get(pref, "key", ""))
        peer_side(key) == side && return PeerKernel(nb, key, string(get(pref, "name", "")))
    end
    error("No one's worker is the side $side")
end

ReportEngine.prepare!(::PeerKernel, ::ReportEngine.Report) = nothing

# What another's worker shows becomes part of this person's page, where script would act as them. So
# only what runs none is kept as it came: text, and raster images. An SVG is shown as an image, HTML in
# a frame that runs no script, and anything else not at all.
function _peer_display(mime::AbstractString, data::Vector{UInt8})
    mime in ("text/plain", "image/png", "image/jpeg", "image/gif") && return ReportEngine.MimeChunk(String(mime), data)
    html = mime == "image/svg+xml" ?
        "<img alt=\"\" src=\"data:image/svg+xml;base64,$(Base64.base64encode(data))\">" :
    mime == "text/html" ?
        "<iframe sandbox=\"\" style=\"width:100%;height:360px;border:0\" srcdoc=\"$(_attr_escape(String(copy(data))))\"></iframe>" :
        nothing
    return html === nothing ? nothing : ReportEngine.MimeChunk("text/html", Vector{UInt8}(codeunits(html)))
end
_attr_escape(s) = replace(s, "&" => "&amp;", "\"" => "&quot;", "<" => "&lt;", ">" => "&gt;")

# A chart's option from another's worker, without what the page would draw as HTML: its `formatter`
# strings are dropped and its tooltip is drawn as text.
function _peer_chart(o)
    o isa AbstractDict || return o
    d = Dict{String,Any}(string(k) => _peer_chart_value(v) for (k, v) in o if string(k) != "formatter")
    tip = get(d, "tooltip", nothing)
    text(t) = t isa AbstractDict ? merge(t, Dict{String,Any}("renderMode" => "richText")) : t
    tip === nothing || (d["tooltip"] = tip isa AbstractVector ? Any[text(t) for t in tip] : text(tip))
    return d
end
_peer_chart_value(v::AbstractDict) = Dict{String,Any}(string(k) => _peer_chart_value(x) for (k, x) in v if string(k) != "formatter")
_peer_chart_value(v::AbstractVector) = Any[_peer_chart_value(x) for x in v]
_peer_chart_value(v) = v

# A name their worker does not have: each person's worker computes the notebook's values itself, so the
# cell that writes it has to have run there. Says which cell that is, after the error.
function _peer_missing_note(k::PeerKernel, exc::AbstractString)
    m = match(r"UndefVarError: `([^`]+)` not defined", exc)
    m === nothing && return String(exc)
    name = Symbol(m.captures[1])
    writer = findfirst(c -> name in c.writes, k.nb.report.cells)
    writer === nothing && return String(exc)
    id = k.nb.report.cells[writer].id
    return string(exc, "\n\n`", name, "` is computed by cell ", id, ", which has not run on ", k.name,
                  "'s worker: values are not sent between people's workers, so ", k.name, " runs it there first.")
end

function _peer_table(t)
    t isa AbstractDict || return t
    get(t, "paged", false) === true || return t
    return Dict{String,Any}(string(k) => v for (k, v) in t if string(k) ∉ ("paged", "tableId", "pageSize"))
end

_peer_output(err) = ReportEngine.CellOutput("", ReportEngine.MimeChunk[], Any[], Any[], ReportEngine.BindSpec[],
                                            "", String(err), nothing, 0.0)

function ReportEngine.eval_capture(k::PeerKernel, report::ReportEngine.Report, source::AbstractString,
                                   filename::AbstractString = "string", memo = nothing; kw...)
    cell = startswith(filename, "cell:") ? filename[6:end] : String(filename)
    p = _open_peer(k.nb, k.key)
    p === nothing && return _peer_output("$(k.name) has left the room")
    ReportEngine._rlog("collab: asking $(k.name)'s hub to run $cell")
    # The run ends when their hub leaves: it cannot finish there, and waiting for it to time out would
    # hold the cell. Its next run goes where it runs while they are away.
    t = Threads.@spawn try
        collab_run_on(k.nb, cell, p.id, source; who = collab_hosted() ? run_actor(k.nb) : nothing)
    catch e
        Dict{String,Any}("error" => sprint(showerror, e))
    end
    while !istaskdone(t)
        p.state == :open || return _peer_output("$(k.name) left the room during the run. Run it again to run it here while they are away.")
        sleep(0.25)
    end
    r = fetch(t)
    haskey(r, "error") && return _peer_output(string(r["error"]))
    display = ReportEngine.MimeChunk[]
    for d in get(r, "displays", Any[])
        d isa AbstractDict || continue
        c = _peer_display(string(get(d, "mime", "")), Base64.base64decode(string(get(d, "data", ""))))
        c === nothing || push!(display, c)
    end
    charts = Any[_peer_chart(JSON.parse(string(c))) for c in get(r, "echarts", Any[])]
    # A table is data the page draws itself, as text: it carries no markup of its own. A paged one is
    # shown as its first page: its further pages are asked of the worker that holds it, which is theirs.
    tables = Any[_peer_table(JSON.parse(string(t))) for t in get(r, "tables", Any[])]
    exc = _peer_missing_note(k, string(get(r, "exception", "")))
    return ReportEngine.CellOutput(string(get(r, "stdout", "")), display, charts, tables, ReportEngine.BindSpec[],
                                   string(get(r, "value", "")), isempty(exc) ? nothing : exc, nothing,
                                   Float64(get(r, "duration_ms", 0.0)), Any[], string(get(r, "stderr", "")))
end

"""
    provenance(nb) -> Dict{String,Any}

Who added each of notebook `nb`'s cells first, as its room said: cell id → their name. Kept in the
notebook's sidecar, so it outlasts the room.
"""
provenance(nb) = something(SlateHistory.read_side(nbdoc(nb), "provenance"), Dict{String,Any}())

"Record who added cells first (`cells`, id → name). A cell keeps the first name recorded for it."
function provenance!(nb, cells::AbstractDict)
    p = provenance(nb)
    for (id, name) in cells
        name isa AbstractString && !isempty(name) && !haskey(p, String(id)) && (p[String(id)] = first(String(name), 100))
    end
    SlateHistory.write_side!(nbdoc(nb), "provenance", p)
    return p
end
