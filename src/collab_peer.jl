# Running a cell on another participant's worker (see collab_hub.jl and the worker's `_peer_run`).
# Each hub has a CURVE key pair of its own, which the knowledge base vouches for (collab_keys.jl) and
# which it presents when it asks another's worker to run a cell. A cell's owner grants it to another
# hub: the owner's hub gives its worker the cell's source and hash for that hub's key (gate protocol
# v3: the worker admits the key as a peer and runs only what is granted), and tells the other hub
# where to ask. The other hub then asks by cell id and hash; it never sends code.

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

# ── Granting, on the cell's owner's hub ─────────────────────────────────────────────────────────

"What this hub has granted, per notebook: peer key → cell id → `(; hash, source)`."
const _GRANTS = Dict{String,Dict{String,Dict{String,NamedTuple}}}()
const _GRANTS_LOCK = ReentrantLock()

"The notebook's worker, when it is one other hubs can be granted cells on (a gated worker serving CURVE)."
function _grantable_worker(nb)
    k = nb.kernel
    k isa ReportEngine.GateKernel || error("This notebook's worker is not a gated one: cells cannot be run on it for others")
    keys = ReportEngine._local_curve_keys()
    keys === nothing && error("This notebook's worker serves without CURVE, so it cannot tell who asks: nothing can be granted on it")
    return (; kernel = k, server_key = keys.server, endpoint = "tcp://127.0.0.1:$(k.port)")
end

# The whole policy, as the worker takes it: who's who among the granted hubs, and their cells.
function _policy_toml(nb_id::String)
    g = lock(() -> deepcopy(get(_GRANTS, nb_id, Dict{String,Dict{String,NamedTuple}}())), _GRANTS_LOCK)
    keys = Dict{String,String}()
    grants = Dict{String,Any}()
    for (i, (key, cells)) in enumerate(sort!(collect(g); by = first))
        isempty(cells) && continue
        id = "p$i"
        keys[key] = id
        grants[id] = Dict(c => Dict("hash" => v.hash, "source" => v.source) for (c, v) in cells)
    end
    return sprint(TOML.print, Dict("keys" => keys, "grants" => grants))
end

_push_policy!(nb, w) = ReportEngine._tool(w.kernel, "__slate_peer_policy", Dict("policy" => _policy_toml(nb.id)))

"""
    collab_grant!(nb, cell, peer) -> NamedTuple

Grant cell `cell` of notebook `nb` to hub `peer` (an id from `collab_hubs`): its worker may run that
cell's present source for that hub's key, or `source`, the cell's text as its owner saw and approved it
(an answer to an ask). The grant is sent to the hub. A changed cell needs granting
again. Returns `(; cell, hash, to)`.
"""
function collab_grant!(nb, cell::AbstractString, peer::AbstractString; source::Union{Nothing,AbstractString} = nothing)
    l = lock(() -> get(HUB_LINKS, nb.id, nothing), HUB_LINKS_LOCK)
    l === nothing && error("This notebook is in no room")
    p = lock(() -> get(l.peers, String(peer), nothing), l.lock)
    (p === nothing || p.state != :open) && error("No hub $peer in the room")
    isempty(p.key) && error("That hub has no key to grant to")
    p.vouched === nothing && (p.vouched = _vouch(l, p.key))
    p.vouched === nothing && error("That hub's key is not one the knowledge base vouches for")
    c = findfirst(x -> x.id == cell, nb.report.cells)
    c === nothing && error("No cell $cell")
    source = source === nothing ? nb.report.cells[c].source : String(source)
    hash = bytes2hex(SHA.sha256(source))
    w = _grantable_worker(nb)
    lock(_GRANTS_LOCK) do
        get!(Dict{String,Dict{String,NamedTuple}}, _GRANTS, nb.id)
        get!(Dict{String,NamedTuple}, _GRANTS[nb.id], p.key)[String(cell)] = (; hash, source)
    end
    _push_policy!(nb, w)
    lock(() -> delete!(l.asks, (p.id, String(cell))), l.lock)
    _hub_send(p, Dict("t" => "grant", "cell" => String(cell), "hash" => hash, "server_key" => w.server_key,
                      "endpoint" => w.endpoint))
    return (; cell = String(cell), hash, to = p.name)
end

"Take back cell `cell`'s grant to hub `peer` (all its cells when `cell` is empty)."
function collab_revoke!(nb, cell::AbstractString, peer::AbstractString)
    l = lock(() -> get(HUB_LINKS, nb.id, nothing), HUB_LINKS_LOCK)
    p = l === nothing ? nothing : lock(() -> get(l.peers, String(peer), nothing), l.lock)
    key = p === nothing ? String(peer) : p.key
    lock(_GRANTS_LOCK) do
        cells = get(get(_GRANTS, nb.id, Dict()), key, nothing)
        cells === nothing && return
        isempty(cell) ? empty!(cells) : delete!(cells, String(cell))
    end
    try _push_policy!(nb, _grantable_worker(nb)) catch end
    p === nothing || p.state != :open || _hub_send(p, Dict("t" => "revoke", "cell" => String(cell)))
    return (; cell = String(cell))
end

_cell_hash(nb, cell) = (i = findfirst(x -> x.id == cell, nb.report.cells); i === nothing ? "" : bytes2hex(SHA.sha256(nb.report.cells[i].source)))

"""
    collab_grants(nb, link) -> NamedTuple

What the page shows of grants: `granted`, the cells this hub lets others run (`(; cell, hash, to, current)`,
`to` the hubs as `(; peer, name, here)`), and `received`, the cells others let it run (`(; cell, from,
hash, current)`), `asks`, others' asks to run a cell's text here (`(; peer, name, cell, hash, was)`,
`was` the source granted them before), and `asked`, this hub's own (`(; cell, hash, name, state)`).
`current` is false once the cell's source here differs from the source granted.
`can_grant` says whether this notebook's worker can run cells for others, `why_not` why it cannot.
"""
function collab_grants(nb, l)
    peers = lock(() -> collect(values(l.peers)), l.lock)
    byid = Dict{String,Vector{NamedTuple}}()
    for (key, cells) in lock(() -> deepcopy(get(_GRANTS, nb.id, Dict{String,Dict{String,NamedTuple}}())), _GRANTS_LOCK)
        i = findfirst(p -> p.key == key, peers)
        to = i === nothing ? (; peer = key, name = "a hub that left", here = false) : (; peer = peers[i].id, name = peers[i].name, here = true)
        for (c, v) in cells
            push!(get!(Vector{NamedTuple}, byid, c), (; to..., hash = v.hash))
        end
    end
    granted = [(; cell = c, hash = first(ts).hash, to = [(; peer = t.peer, name = t.name, here = t.here) for t in ts],
                current = all(t -> t.hash == _cell_hash(nb, c), ts)) for (c, ts) in byid]
    received = lock(() -> [(; cell = c, from = g.name, hash = g.hash) for (c, g) in l.received], l.lock)
    received = [(; r..., current = r.hash == _cell_hash(nb, r.cell)) for r in received]
    why_not = try _grantable_worker(nb); "" catch e; sprint(showerror, e) end
    # Asks, with the source the asker was last granted, so the owner sees what changed.
    sources = lock(() -> deepcopy(get(_GRANTS, nb.id, Dict{String,Dict{String,NamedTuple}}())), _GRANTS_LOCK)
    keyof = Dict(p.id => p.key for p in peers)
    asks = filter(a -> haskey(keyof, a.peer), lock(() -> collect(values(l.asks)), l.lock))   # of hubs still in the room
    asks = [(; a.peer, a.name, a.cell, a.hash, was = (v = get(get(sources, get(keyof, a.peer, ""), Dict()), a.cell, nothing);
                                                    v === nothing ? "" : v.source)) for a in asks]
    asked = lock(() -> [(; cell = c, a.hash, a.name, a.state) for (c, a) in l.asked], l.lock)
    return (; granted, received, asks, asked, can_grant = isempty(why_not), why_not)
end

"Turn down hub `peer`'s ask to run cell `cell`: the ask is dropped, and the hub told."
function collab_decline!(nb, cell::AbstractString, peer::AbstractString)
    l = lock(() -> get(HUB_LINKS, nb.id, nothing), HUB_LINKS_LOCK)
    l === nothing && error("This notebook is in no room")
    p = lock(l.lock) do
        delete!(l.asks, (String(peer), String(cell)))
        get(l.peers, String(peer), nothing)
    end
    p === nothing || p.state != :open || _hub_send(p, Dict("t" => "declined", "cell" => String(cell)))
    return (; cell = String(cell))
end

"""
    collab_ask!(nb, cell, hash) -> NamedTuple

Ask the hub that granted cell `cell` to this one to let it run the cell's text as it is here (`hash`,
its SHA-256): its owner sees the ask and answers it by granting that text, or not.
"""
function collab_ask!(nb, cell::AbstractString, hash::AbstractString)
    l = lock(() -> get(HUB_LINKS, nb.id, nothing), HUB_LINKS_LOCK)
    l === nothing && error("This notebook is in no room")
    occursin(r"^[0-9a-f]{64}$", hash) || error("A hash is 64 hex digits")
    g = lock(() -> get(l.received, String(cell), nothing), l.lock)
    g === nothing && error("Cell $cell is granted to this hub by no one: there is no one to ask")
    p = lock(() -> get(l.peers, g.from, nothing), l.lock)
    (p === nothing || p.state != :open) && error("$(g.name)'s hub is not in the room")
    _hub_send(p, Dict("t" => "ask", "cell" => String(cell), "hash" => String(hash)))
    lock(() -> (l.asked[String(cell)] = (; hash = String(hash), to = p.id, name = p.name, state = "waiting")), l.lock)
    return (; cell = String(cell), to = p.name)
end

# ── Running, on the grantee's hub ────────────────────────────────────────────────────────────────

"""
    collab_run_granted(nb, cell) -> Dict

Run cell `cell`, granted to this hub by another, on that other's worker: its answer, the run's
`stdout`, `stderr`, `value`, `displays`, `exception` and `duration_ms`, with `ran_on`, whose worker it
was.
"""
function collab_run_granted(nb, cell::AbstractString)
    l = lock(() -> get(HUB_LINKS, nb.id, nothing), HUB_LINKS_LOCK)
    l === nothing && error("This notebook is in no room")
    g = lock(() -> get(l.received, String(cell), nothing), l.lock)
    g === nothing && error("Cell $cell is granted to this hub by no one")
    answer = peer_ask(g.endpoint, g.server_key, sprint(TOML.print, Dict("verb" => "run", "cell" => String(cell), "hash" => g.hash)))
    r = TOML.parse(answer)
    r["ran_on"] = g.name
    return r
end
