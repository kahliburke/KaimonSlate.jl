# A notebook reading its knowledge base's data (Zemi's `/api/dataset…`) through the hub, which holds
# what reaching it takes: on a person's hub, their sign-in there (see bib_remote.jl); on a hosted hub,
# the secret it shares with the knowledge base, reading as its project's members do. Neither goes into
# the notebook. A cell asks with `slate_kb_get`; one that follows the data with `slate_kb_follow` is
# marked stale when what it read changes, and runs again when someone runs it.

"The knowledge base notebook `nb` reads from on a person's hub: the one it is shared at, else the first this hub knows."
_kb_data_origin(nb) = _default_bib_kb(nb)

"""
    kb_data_get(nb, path) -> (; status, headers, body)

`GET path` (`/api/dataset…`, nothing else) of notebook `nb`'s knowledge base, as the hub reaches it:
the status, the `X-Zemi-*` and `Content-Type` headers, and the body's bytes.
"""
function kb_data_get(nb, path::AbstractString)
    p = String(path)
    occursin(r"^/api/dataset(/|\?|$)", p) || error("A notebook reads its knowledge base's data (/api/dataset…) and nothing else of it")
    if collab_hosted()
        check, secret = get(ENV, "KAIMONSLATE_HOSTED_CHECK", ""), get(ENV, "KAIMONSLATE_HOSTED_SECRET", "")
        base = replace(check, r"/\.zemi/check$" => "")
        (isempty(secret) || base == check) && error("This hub has no knowledge base to read from")
        r = _BIB_GET[](base * replace(p, r"^/api/dataset" => "/.zemi/dataset"; count = 1),
                       ["Accept" => "application/json", "X-Zemi-Hub-Secret" => secret])
    else
        origin = _kb_data_origin(nb)
        isempty(origin) && error("This hub knows no knowledge base: add one, and sign in to it, under Knowledge bases")
        ask(token) = _BIB_GET[](origin * p, ["Accept" => "application/json", "Authorization" => "Bearer " * token])
        token = bib_access_token(origin)
        isempty(token) && error("Sign in to $origin under Knowledge bases first")
        r = ask(token)
        r.status == 401 && (token = bib_access_token(origin; renew = true); isempty(token) || (r = ask(token)))
    end
    headers = Dict{String,String}(String(k) => String(v) for (k, v) in r.headers
                                  if startswith(lowercase(k), "x-zemi-") || lowercase(k) == "content-type")
    return (; status = Int(r.status), headers, body = Vector{UInt8}(r.body))
end

"""
    kb_data_wait(nb, query, since) -> (; version, changed, removed, full)

Zemi's long poll on the listing `query` asks for (`project=KEY&kind=…`, see its `/api/dataset`): once
it is no longer version `since`, or after the knowledge base's wait, its version and what changed.
"""
function kb_data_wait(nb, query::AbstractString, since::AbstractString)
    q = isempty(query) ? "" : "&" * lstrip(String(query), ['?', '&'])
    r = kb_data_get(nb, "/api/dataset/wait?since=" * HTTP.escapeuri(String(since)) * q)
    b = try JSON.parse(String(r.body)) catch; Dict{String,Any}() end
    r.status == 200 || error("The knowledge base answered $(r.status): " * string(get(b, "error", "")))
    return (; version = String(b["version"]), changed = String.(b["changed"]), removed = String.(b["removed"]), full = b["full"] === true)
end

"""
    kb_data_changed!(nb, cell)

What cell `cell` of notebook `nb` read from the knowledge base has changed: it is marked stale, and
the pages show it so. It is not run: that is for whoever runs it.
"""
function kb_data_changed!(nb::LiveNotebook, cell::AbstractString)
    msg = ""
    lock(nb.lock) do
        i = _index_of(nb.report.cells, String(cell))
        i === nothing && return
        c = nb.report.cells[i]
        ReportEngine.restale!(c) || return
        bindref, hostednames = _bind_index(nb.report)
        msg = "refresh:" * JSON.json(Dict("cells" => [cell_json(c, bindref, hostednames; nbid = nb.id, bibctx = _bib_link_ctx(nb),
                                                               figidx = figure_index(nb.report), report = nb.report)]))
    end
    isempty(msg) || _broadcast(nb, msg)
    return true
end

"A knowledge-base request from notebook `nb`'s worker (see `slate_kb_get`), as the hub answers it."
function _run_kbop(nb::LiveNotebook, op::Symbol, a)
    op === :kb_get     && return kb_data_get(nb, a.path)
    op === :kb_wait    && return kb_data_wait(nb, a.query, a.since)
    op === :kb_changed && return kb_data_changed!(nb, a.cell)
    error("unknown knowledge-base request :$op")
end
