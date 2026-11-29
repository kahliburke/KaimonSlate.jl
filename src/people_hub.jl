# Who is in a notebook, on the hub: the person each page socket was opened by. A call from a page
# carries its person to the notebook (`slate_caller`), the notebook is told who is in it whenever
# someone comes or goes (`slate_people`, and a call on `slate:people`), and `slate_emit(…; to)` reaches
# one person's pages. The person is never taken from what a page sends.

const _WS_PEOPLE = IdDict{Any,ReportEngine.SlatePerson}()   # page socket → whose page it is
const _WS_PEOPLE_LOCK = ReentrantLock()

"""
    dev_people() -> Bool

Whether `?as=<name>` in a notebook page's address makes the page that person: a switch for trying a
notebook used by several people on one machine, `KAIMONSLATE_DEV_PEOPLE=1`. Never on a hosted hub,
where who is asking comes from the knowledge base.
"""
dev_people() = get(ENV, "KAIMONSLATE_DEV_PEOPLE", "") == "1" && !collab_hosted()

"The person of a hub of one's own: its user."
local_person() = (; id = "local", name = String(something(get(ENV, "USER", nothing), get(ENV, "USERNAME", nothing), "you")))

"""
    ws_person(req) -> SlatePerson

Whose page a socket request opens: on a hosted hub the account the knowledge base's check named
(`X-Zemi-User`, `X-Zemi-Name`, which the web server in front sets and never takes from a browser);
otherwise the hub's own user, or with [`dev_people`](@ref) the `as` in the request's address. An
anonymous request on a hosted hub has an empty id.
"""
function ws_person(req)
    if collab_hosted()
        user = HTTP.header(req, "X-Zemi-User", "")
        name = HTTP.header(req, "X-Zemi-Name", "")
        return (; id = isempty(user) ? "" : "zemi:" * user, name = String(isempty(name) ? user : name))
    end
    if dev_people()
        as = strip(get(HTTP.queryparams(HTTP.URI(req.target)), "as", ""))
        isempty(as) || return (; id = "dev:" * as, name = String(as))
    end
    return local_person()
end

ws_person_of(c) = lock(() -> get(_WS_PEOPLE, c, nothing), _WS_PEOPLE_LOCK)

"Note whose page socket `c` is, and tell the notebook who is in it now."
function ws_person!(nb, c, req)
    lock(() -> (_WS_PEOPLE[c] = ws_person(req)), _WS_PEOPLE_LOCK)
    people_changed!(nb)
end

"Page socket `c` has closed: tell the notebook who is in it now."
function ws_person_gone!(nb, c)
    lock(() -> delete!(_WS_PEOPLE, c), _WS_PEOPLE_LOCK)
    people_changed!(nb)
end

"The people with a page of notebook `nb` open, each once, in the order they came."
function notebook_people(nb)
    conns = lock(_WS_LOCK) do; v = get(_WS_CONNS, nb.id, nothing); v === nothing ? Any[] : copy(v); end
    ps = lock(_WS_PEOPLE_LOCK) do; [_WS_PEOPLE[c] for c in conns if haskey(_WS_PEOPLE, c)]; end
    return unique(p -> p.id, filter(p -> !isempty(p.id), ps))
end

people_json(nb) = [Dict{String,Any}("id" => p.id, "name" => p.name) for p in notebook_people(nb)]

# The notebook hears who is in it on `slate:people`; `_do_slate_call` also carries the people to it.
people_changed!(nb) =
    (@async try; _do_slate_call(nb, ReportEngine.PEOPLE_CHANNEL, Dict{String,Any}("people" => people_json(nb))); catch; end; nothing)

"""
    access_ended!(people) -> Vector{Task}

Tell each notebook that people whose access ended had open, on `slate:access_ended`, with
`{"people": [{id, name}]}`, the ids `slate_caller` and `slate_people` give. `people` are the page
sockets' people (`_SOCKET_PEOPLE`'s entries: `user`, `name`, and the notebook, `live`). Returns the
calls' tasks.
"""
function access_ended!(people)
    by = IdDict{Any,Vector{Dict{String,Any}}}()
    for p in people
        p.live === nothing && continue
        ps = get!(() -> Dict{String,Any}[], by, p.live)
        id = "zemi:" * p.user
        any(q -> q["id"] == id, ps) || push!(ps, Dict{String,Any}("id" => id, "name" => isempty(p.name) ? p.user : p.name))
    end
    return [@async(try
                r = _do_slate_call(nb, ReportEngine.ACCESS_ENDED_CHANNEL, Dict{String,Any}("people" => ps))
                @info "slate: told a notebook whose access ended" notebook = nb.id people = [p["id"] for p in ps] ok = get(r, "ok", false) error = get(r, "error", "")
            catch e
                @warn "slate: could not tell a notebook whose access ended" notebook = nb.id exception = e
            end) for (nb, ps) in by]
end

"""
    emit_target(channel) -> (channel, to)

A `slate_emit` channel and the person it is for, when `slate_emit(…; to)` named one (`to` is then
their id), or `nothing`.
"""
function emit_target(channel::String)
    i = findfirst(ReportEngine.EMIT_TO_SEP, channel)
    i === nothing && return (channel, nothing)
    return (channel[1:prevind(channel, i)], channel[nextind(channel, i):end])
end

"Send `frame` to the page sockets of notebook `nb` that are person `to`'s."
function ws_send_to!(nb, frame, to::AbstractString)
    conns = lock(_WS_LOCK) do; v = get(_WS_CONNS, nb.id, nothing); v === nothing ? Any[] : copy(v); end
    for c in conns
        p = ws_person_of(c)
        p !== nothing && p.id == to && _ws_send!(c, frame)
    end
    return nothing
end
