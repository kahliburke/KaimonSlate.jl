# The hub in the room (see collab.jl). Besides the browsers, the hubs of the people writing a notebook
# meet in its room, on the `<room>#hubs` topic, and connect to each other directly with WebRTC
# (lib/DataChannels), the knowledge base relaying only their handshake. A channel between two hubs is
# what running a cell on another participant's machine travels over (collab_peer.jl), and moving values
# between their kernels will; it also carries hellos, round trips and probes of how fast it is.
#
# On a channel, a text message is a JSON control message (`t` its kind), a binary one a chunk of the
# payload the last control message announced.

import DataChannels
using DataChannels: PeerConnection, Description, Candidate, signals, create_data_channel, wait_open,
    wait_writable, selected_candidate_pair, candidate_type, set_remote_description!, add_remote_candidate!

"How long a call or a request between hubs is given."
const HUB_TIMEOUT = 30.0
"The size of a chunk of a payload: 64 KiB, which any peer accepts."
const HUB_CHUNK = 1 << 16

mutable struct HubPeer
    const id::String
    name::String
    pc::Union{Nothing,PeerConnection}
    dc::Any                                  # its DataChannel once open, else nothing
    state::Symbol                            # :connecting, :open, :closed
    rtt_ms::Union{Nothing,Float64}
    const waiting::Dict{String,Channel{Any}}  # replies awaited, by request id
    incoming::Any                            # a payload being received: (; id, bytes, sha, buf, t0)
    pair::Tuple{String,String}               # the selected candidates' types, read once the channel opens
    key::String                              # the CURVE public key it said in its hello
    vouched::Any                             # whose the key authority says that key is, or nothing
end
HubPeer(id, name) = HubPeer(id, name, nothing, nothing, :connecting, nothing, Dict{String,Channel{Any}}(), nothing, ("", ""), "", nothing)

mutable struct HubLink
    const nb_id::String
    const room::String
    ws_url::String                           # the room's socket, with the ticket it was last given
    const me::String
    const name::String
    const peers::Dict{String,HubPeer}
    const lock::ReentrantLock                # the peers
    const sending::ReentrantLock             # the room's socket, apart: a stalled send holds up no one else
    const key::String                        # this hub's CURVE public key
    authority::Any                           # who vouches for the others' keys (collab_keys.jl)
    const asks::Dict{Tuple{String,String,String},NamedTuple}  # others asking to run code here: (peer id, person asked for, cell) → the ask (collab_peer.jl)
    const nb::Any                            # the notebook
    ws::Any
    closed::Bool
    renew::Any                               # a fresh ticket to the room, `() -> ticket`, or nothing
end

const HUB_LINKS = Dict{String,HubLink}()   # by notebook id
const HUB_LINKS_LOCK = ReentrantLock()

_hub_topic(l::HubLink) = l.room * "#hubs"

function _hub_publish(l::HubLink, data)
    ws = l.ws
    ws === nothing && return
    msg = JSON.json(Dict("type" => "publish", "topic" => _hub_topic(l), "data" => data))
    try
        lock(() -> HTTP.WebSockets.send(ws, msg), l.sending)
    catch
    end
end

"Who vouches for the keys of the hubs in the room `t` admits to: its knowledge base, or the hosted hub's."
_key_authority(t) = hasproperty(t, :hosted) ? HostedKeys(t.hosted.base, t.hosted.secret, t.hub_keys) : ZemiKeys(t.origin, t.project, t.hub_keys)

"""
    collab_hub_join!(nb, ticket; renew = nothing)

Have notebook `nb`'s hub take part in the room `ticket` (from [`collab_ticket`](@ref)) admits it
to: kept when already there, with the fresh ticket's socket address and word on the keys, moved when
the room changed. `renew`, `() -> ticket`, gets it another when its socket closes: a ticket lasts
only so long, and a knowledge base that restarts forgets the tickets it gave.
"""
function collab_hub_join!(nb, t; renew = nothing)
    lock(HUB_LINKS_LOCK) do
        old = get(HUB_LINKS, nb.id, nothing)
        authority = _key_authority(t)
        if old !== nothing && !old.closed && old.room == t.room
            old.authority = authority
            old.ws_url = t.ws
            renew === nothing || (old.renew = renew)
            return old
        end
        old === nothing || _hub_leave!(old)
        l = HubLink(nb.id, t.room, t.ws, bytes2hex(rand(UInt8, 6)), t.name, Dict{String,HubPeer}(), ReentrantLock(), ReentrantLock(),
                    t.hub_key, authority, Dict{Tuple{String,String,String},NamedTuple}(), nb, nothing, false, renew)
        HUB_LINKS[nb.id] = l
        errormonitor(Threads.@spawn _hub_run(l))
        errormonitor(Threads.@spawn _hub_keys_watch(l))
        return l
    end
end

"Notebook `nb`'s hub leaves its room."
function collab_hub_leave!(nb)
    l = lock(() -> pop!(HUB_LINKS, nb.id, nothing), HUB_LINKS_LOCK)
    l === nothing || _hub_leave!(l)
    return nothing
end

function _hub_leave!(l::HubLink)
    l.closed && return
    _hub_publish(l, Dict("type" => "bye", "from" => l.me))
    l.closed = true
    for p in collect(values(l.peers))
        _hub_drop!(p)
    end
    ws = l.ws
    ws === nothing || try; close(ws); catch; end
end

function _hub_drop!(p::HubPeer)
    p.state == :closed && p.pc === nothing && return
    p.state = :closed
    pc = p.pc
    p.pc = nothing
    for (_, ch) in p.waiting
        try; close(ch); catch; end
    end
    # Closed apart from the caller: deleting a peer connection waits for libdatachannel's threads.
    pc === nothing || errormonitor(Threads.@spawn try close(pc) catch end)
end

# Peer `p` of `l` is gone (its connection failed or closed, or it stopped answering): out of the room's list.
function _hub_forget!(l::HubLink, p::HubPeer)
    lock(l.lock) do
        get(l.peers, p.id, nothing) === p && delete!(l.peers, p.id)
    end
    _hub_drop!(p)
    _hubs_changed(l)
end

# The notebook's pages see the room's hubs, and the asks on this one, again at once (`collab_hubs`).
_hubs_changed(l::HubLink) = (try; _broadcast(l.nb, "collabhubs:"); catch; end; nothing)

# Whose `key` is, asking the authority again when it is one it has not heard of (a hub that joined
# after this one took its ticket), at most every few seconds.
function _vouch(l::HubLink, key::AbstractString)
    isempty(key) && return nothing
    v = key_owner(l.authority, key)
    v === nothing && time() - keys_checked(l.authority) > 5 || return v
    try refresh_keys!(l.authority) catch end
    return key_owner(l.authority, key)
end

# Every minute, which keys the authority still vouches for: a peer whose key it no longer does is forgotten.
function _hub_keys_watch(l::HubLink)
    while !l.closed
        sleep(60)
        l.closed && break
        gone = try refresh_keys!(l.authority) catch; String[] end
        for p in lock(() -> collect(values(l.peers)), l.lock)
            p.vouched = key_owner(l.authority, p.key)
            p.key in gone && _hub_forget!(l, p)
        end
        # What the knowledge base no longer vouches for may run nothing here.
        isempty(gone) || (lock(() -> filter!(((k, _),) -> !(k[2] in gone), _ALLOWED), _ALLOWED_LOCK); _push_policy_everywhere!())
    end
end

# The room's WebSocket, kept open while the hub is in the room: reconnected with a growing pause.
function _hub_run(l::HubLink)
    pause = 1.0
    while !l.closed
        try
            HTTP.WebSockets.open(l.ws_url) do ws
                l.ws = ws
                pause = 1.0
                lock(() -> HTTP.WebSockets.send(ws, JSON.json(Dict("type" => "subscribe", "topics" => [_hub_topic(l)]))), l.sending)
                _hub_publish(l, Dict("type" => "announce", "from" => l.me, "name" => l.name))
                for raw in ws
                    l.closed && break
                    _hub_message(l, raw)
                end
            end
        catch e
            l.closed || @debug "slate collab: the room's socket closed" exception = e
        end
        l.ws = nothing
        l.closed && break
        sleep(pause)
        pause = min(30.0, 2pause)
        _hub_renew!(l)
    end
end

"Give link `l` a fresh ticket to its room, when it has a way to get one and the knowledge base gives it."
function _hub_renew!(l::HubLink)
    (l.renew === nothing || l.closed) && return false
    t = try l.renew() catch e
        @debug "slate collab: no fresh ticket for the room" exception = e
        nothing
    end
    (t === nothing || !t.ok || t.room != l.room) && return false
    l.authority = _key_authority(t)
    l.ws_url = t.ws
    return true
end

function _hub_message(l::HubLink, raw)
    m = try JSON.parse(raw isa AbstractString ? raw : String(copy(raw))) catch; return end
    (m isa AbstractDict && get(m, "type", "") == "publish") || return
    d = get(m, "data", nothing)
    d isa AbstractDict || return
    from = string(get(d, "from", ""))
    (isempty(from) || from == l.me) && return
    to = get(d, "to", nothing)
    to === nothing || to == l.me || return
    kind = get(d, "type", "")
    if kind == "announce"
        _hub_meet!(l, from, string(get(d, "name", "")); answer = to === nothing)
    elseif kind == "signal"
        _hub_signal!(l, from, get(d, "signal", nothing))
    elseif kind == "bye"
        p = lock(() -> pop!(l.peers, from, nothing), l.lock)
        p === nothing || (_hub_drop!(p); _hubs_changed(l))
    end
end

# A hub announced, or was heard from: known from now on, and called if it is ours to call (the lower id calls).
function _hub_meet!(l::HubLink, id, name; answer::Bool)
    p, fresh = lock(l.lock) do
        p = get(l.peers, id, nothing)
        p !== nothing && return (p, false)
        p = HubPeer(id, name)
        l.peers[id] = p
        (p, true)
    end
    isempty(name) || (p.name = name)
    fresh || return p
    answer && _hub_publish(l, Dict("type" => "announce", "from" => l.me, "to" => id, "name" => l.name))
    l.me < id && errormonitor(Threads.@spawn _hub_call!(l, p))
    return p
end

function _hub_pc!(l::HubLink, p::HubPeer)
    p.pc === nothing || return p.pc
    pc = PeerConnection()
    p.pc = pc
    # What this side says, to the other hub through the room; what it opens: the hub channel, and a
    # channel to this hub's worker for each connection the other hub makes to it (`_worker_tunnel`).
    say = Threads.@spawn for s in signals(pc)
        sig = s isa Description ? Dict("sdp" => s.sdp, "type" => s.type) : Dict("candidate" => s.candidate, "mid" => s.mid)
        _hub_publish(l, Dict("type" => "signal", "from" => l.me, "to" => p.id, "signal" => sig))
    end
    take = Threads.@spawn try
        while true
            dc = DataChannels.accept(pc)
            errormonitor(Threads.@spawn DataChannels.label(dc) == "worker" ? _worker_tunnel_in!(l, p, dc) : _hub_channel!(l, p, dc))
        end
    catch e
        e isa InvalidStateException || p.state == :closed || @debug "slate collab: no channel from a hub" exception = e
    end
    # A peer whose connection fails, closes or goes quiet is forgotten, so nothing calls into it again.
    gone = Threads.@spawn try
        DataChannels.wait_state(pc, :disconnected, :failed, :closed)
        _hub_forget!(l, p)
    catch
    end
    errormonitor(say)
    errormonitor(take)
    errormonitor(gone)
    return pc
end

function _hub_call!(l::HubLink, p::HubPeer)
    pc = _hub_pc!(l, p)
    _hub_channel!(l, p, create_data_channel(pc, "hub"))
end

function _hub_signal!(l::HubLink, from, s)
    s isa AbstractDict || return
    p = _hub_meet!(l, from, ""; answer = false)
    pc = _hub_pc!(l, p)
    try
        if haskey(s, "sdp")
            set_remote_description!(pc, string(s["sdp"]), string(get(s, "type", "")))
        elseif haskey(s, "candidate")
            add_remote_candidate!(pc, string(s["candidate"]), string(get(s, "mid", "")))
        end
    catch e
        @debug "slate collab: a hub's signal was refused" exception = e
    end
end

function _hub_channel!(l::HubLink, p::HubPeer, dc)
    wait_open(dc; timeout = HUB_TIMEOUT) || (p.state = :closed; return)
    p.dc = dc
    p.state = :open
    pair = try selected_candidate_pair(p.pc) catch; nothing end
    pair === nothing || (p.pair = (String(candidate_type(pair.local_candidate)), String(candidate_type(pair.remote_candidate))))
    _hub_send(p, Dict("t" => "hello", "name" => l.name, "key" => l.key))
    errormonitor(Threads.@spawn _hub_pings(l, p))
    for msg in dc
        try
            msg isa AbstractString ? _hub_control!(l, p, JSON.parse(msg)) : _hub_chunk!(p, msg)
        catch e
            @debug "slate collab: a hub's message failed" exception = e
        end
    end
    _hub_forget!(l, p)
end

_hub_send(p::HubPeer, d) = DataChannels.send(p.dc, JSON.json(d))

function _hub_control!(l::HubLink, p::HubPeer, m)
    t = get(m, "t", "")
    if t == "hello"
        p.name = string(get(m, "name", p.name))
        # The key it says is its own: vouched for or not. A hello proves nothing; the CURVE handshake to
        # a worker does (gate protocol v3), this tells who to expect there.
        p.key = string(get(m, "key", ""))
        p.vouched = _vouch(l, p.key)
        _hubs_changed(l)
    elseif t == "ping"
        _hub_send(p, Dict("t" => "pong", "id" => m["id"]))
    elseif t == "run_ask"
        # Another hub asks to run code on this one's worker (collab_peer.jl): answered apart, as its owner may take a while.
        errormonitor(Threads.@spawn _run_asked!(l, p, m))
    elseif t == "probe"
        p.incoming = (; id = string(m["id"]), bytes = Int(m["bytes"]), sha = string(m["sha"]), buf = IOBuffer(), t0 = time())
        Int(m["bytes"]) == 0 && _hub_probe_done!(p)
    elseif haskey(m, "id")
        ch = get(p.waiting, string(m["id"]), nothing)
        ch === nothing || put!(ch, m)
    end
end

function _hub_chunk!(p::HubPeer, bytes::Vector{UInt8})
    r = p.incoming
    r === nothing && return
    write(r.buf, bytes)
    position(r.buf) >= r.bytes && _hub_probe_done!(p)
end

function _hub_probe_done!(p::HubPeer)
    r = p.incoming
    p.incoming = nothing
    data = take!(r.buf)
    _hub_send(p, Dict("t" => "probe_ok", "id" => r.id, "verified" => bytes2hex(SHA.sha256(data)) == r.sha,
                      "bytes" => length(data), "seconds" => time() - r.t0))
end

# Ask the other hub `m` and wait for its answer (a control message with the same `id`).
function _hub_ask(p::HubPeer, m::AbstractDict; timeout::Real = HUB_TIMEOUT, payload = nothing)
    id = bytes2hex(rand(UInt8, 6))
    ch = Channel{Any}(1)
    p.waiting[id] = ch
    try
        _hub_send(p, merge(m, Dict("id" => id)))
        if payload !== nothing
            for i in 1:HUB_CHUNK:length(payload)
                wait_writable(p.dc)
                DataChannels.send(p.dc, view(payload, i:min(i + HUB_CHUNK - 1, length(payload))))
            end
        end
        # Woken by the answer itself; the timer closes the channel if none comes.
        late = Timer(_ -> close(ch), timeout)
        try
            return take!(ch)
        catch
            error(isopen(late) ? "the channel to the other hub closed" : "the other hub did not answer in $(timeout) s")
        finally
            close(late)
        end
    finally
        delete!(p.waiting, id)
    end
end

# A round trip every 10 s while the channel is open; three unanswered in a row and the peer is gone.
function _hub_pings(l::HubLink, p::HubPeer)
    missed = 0
    while p.state == :open
        try
            t0 = time()
            _hub_ask(p, Dict("t" => "ping"); timeout = 10)
            p.rtt_ms = round((time() - t0) * 1000; digits = 1)
            missed = 0
        catch
            (missed += 1) >= 3 && (_hub_forget!(l, p); break)
        end
        sleep(10)
    end
end

# ── The worker's port, carried over the hub channel ──────────────────────────────────────────────
# A run on another participant's worker reaches the worker's gate port on their machine. The asking hub
# opens a loopback port for the run, and each connection to it opens a `worker` channel to the owner's
# hub, which connects it to its notebook's worker. The CURVE handshake runs end to end through it, so
# the worker still sees whose key asks and checks every run against its owner's policy.

"Copy what arrives on `sock` to channel `dc` and what arrives on `dc` to `sock`, until either closes."
function _pipe(sock::Sockets.TCPSocket, dc)
    up = Threads.@spawn try
        while !eof(sock)
            data = readavailable(sock)
            wait_writable(dc)
            DataChannels.send(dc, data)
        end
    catch
    finally
        try close(dc) catch end
    end
    try
        for msg in dc
            write(sock, msg isa AbstractString ? codeunits(msg) : msg)
        end
    catch
    finally
        try close(sock) catch end
    end
    wait(up)
end

"""
    _worker_tunnel(p) -> (; endpoint, close)

A loopback port whose connections reach hub `p`'s notebook worker over the channel between the two
hubs: `endpoint` to connect to, `close()` when done with it.
"""
function _worker_tunnel(p::HubPeer)
    server = Sockets.listen(Sockets.localhost, 0)
    port = Int(Sockets.getsockname(server)[2])
    errormonitor(Threads.@spawn try
        while true
            sock = Sockets.accept(server)
            pc = p.pc
            if pc === nothing || p.state != :open
                close(sock)
                continue
            end
            dc = create_data_channel(pc, "worker")
            errormonitor(Threads.@spawn if wait_open(dc; timeout = HUB_TIMEOUT)
                _pipe(sock, dc)
            else
                close(sock); try close(dc) catch end
            end)
        end
    catch e
        e isa Base.IOError || e isa InvalidStateException || @debug "slate collab: a worker tunnel ended" exception = e
    end)
    return (; endpoint = "tcp://127.0.0.1:$port", close = () -> close(server))
end

# A `worker` channel from hub `p`: connected to this notebook's worker when the knowledge base vouches
# for `p`'s key and this hub's owner has allowed it something (collab_peer.jl), else closed.
function _worker_tunnel_in!(l::HubLink, p::HubPeer, dc)
    wait_open(dc; timeout = HUB_TIMEOUT) || return
    allowed = p.vouched !== nothing && lock(() -> any(k -> k[1] == l.room && k[2] == p.key, keys(_ALLOWED)), _ALLOWED_LOCK)
    w = allowed ? (try _WORKER_OF[](l.nb) catch; nothing end) : nothing
    m = w === nothing ? nothing : match(r"^tcp://([0-9.]+):(\d+)$", w.endpoint)
    m === nothing && return close(dc)
    sock = try Sockets.connect(Sockets.IPv4(m[1]), parse(Int, m[2])) catch; return close(dc) end
    _pipe(sock, dc)
end

"""
    collab_hubs(nb) -> Vector{NamedTuple}

The hubs notebook `nb`'s hub has met in its room, `peers`: `(; id, name, state, local, remote, rtt_ms,
key, vouched)`, `local` and `remote` the selected candidates' types (`host`, `srflx`, `prflx`, `relay`).
With them the asks to run code here, what others are allowed (`collab_allowances`), and where each
cell runs (`runs_on`).
"""
function collab_hubs(nb)
    l = lock(() -> get(HUB_LINKS, nb.id, nothing), HUB_LINKS_LOCK)
    l === nothing && return (; room = "", connected = false, peers = NamedTuple[])
    # Read from what the peers hold, never from libdatachannel: a list asked for every few seconds must not wait on it.
    peers = map(collect(lock(() -> collect(values(l.peers)), l.lock))) do p
        (; id = p.id, name = p.name, state = String(p.state), var"local" = p.pair[1], remote = p.pair[2], rtt_ms = p.rtt_ms,
           key = p.key, vouched = p.vouched === nothing ? "" : p.vouched.name)
    end
    g = collab_allowances(nb, l)
    return (; room = l.room, connected = l.ws !== nothing, peers, key = l.key, vouched_keys = length(l.authority.keys),
              runs_on = runs_on(nb), g...)
end

"""
    collab_probe(nb, peer, bytes) -> NamedTuple

Send `bytes` random bytes to hub `peer` (an id from [`collab_hubs`](@ref), or its name) over their
channel, the other hub checking their SHA-256: `(; bytes, seconds, mb_per_s, verified)`.
"""
function collab_probe(nb, peer::AbstractString, nbytes::Integer)
    l = lock(() -> get(HUB_LINKS, nb.id, nothing), HUB_LINKS_LOCK)
    l === nothing && error("This hub is in no room")
    p = get(l.peers, peer, nothing)
    if p === nothing
        k = findfirst(x -> x.name == peer, l.peers)
        p = k === nothing ? nothing : l.peers[k]
    end
    (p === nothing || p.state != :open) && error("No open channel to the hub $peer")
    data = rand(UInt8, nbytes)
    t0 = time()
    r = _hub_ask(p, Dict("t" => "probe", "bytes" => nbytes, "sha" => bytes2hex(SHA.sha256(data))); payload = data,
                 timeout = max(HUB_TIMEOUT, nbytes / 1e6))
    s = time() - t0
    return (; bytes = nbytes, seconds = round(s; digits = 3), mb_per_s = round(nbytes / 1e6 / s; digits = 1),
              verified = get(r, "verified", false) === true)
end
