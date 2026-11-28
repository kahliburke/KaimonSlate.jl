# Writing a notebook together through a knowledge base (see assets/js/collab.js). The browsers of the
# people editing it meet in the notebook's room there: a project's, named by the notebook's `docid`. The
# page asks its hub for a ticket to the room, and the hub asks the knowledge base with what it holds for
# that site (a sign-in or a token, see bib_remote.jl), so no key reaches the page. A ticket is the
# page's alone to use: it opens the room's WebSocket, and nothing else.

"The scope a sign-in for writing together asks for: reading, and contributing to the projects' work."
const COLLAB_SCOPE = "read tasks.view tasks.edit"

"""
    collab_ticket(nb, kb, project) -> NamedTuple

A ticket to notebook `nb`'s room in `project` at knowledge base `kb` (its address): `(; ok = true,
ws, room, name, expires, rooms, origin, project, hub_key, hub_keys)`, `ws` the WebSocket to open,
`name` the person's as the knowledge base knows them, `rooms` the project's rooms with someone in
them, `hub_key` this hub's CURVE public key and `hub_keys` the keys the knowledge base vouches for
in the room; or `(; ok = false, status, signin, error)`, `signin` when signing in there would help.
"""
function collab_ticket(nb, kb::AbstractString, project::AbstractString)
    origin = _bib_origin(String(strip(kb)))
    isempty(origin) && return (; ok = false, status = 400, signin = false, error = "A knowledge base's address starts with http:// or https://")
    key = uppercase(strip(project))
    occursin(r"^[A-Z][A-Z0-9]{0,15}$", key) || return (; ok = false, status = 400, signin = false, error = "A project's key is letters and digits")
    # The hub's CURVE public key goes with it: the knowledge base keeps it as this person's hub's,
    # and answers with the keys it vouches for in the room (see collab_keys.jl).
    hub_key = try first(hub_keypair()) catch; "" end
    body = JSON.json(Dict("document" => _ensure_docid!(nb), "hub_key" => hub_key, "hub_label" => gethostname()))
    url = origin * "/api/projects/" * key * "/collab/ticket"
    ask(token) = _BIB_POST[](url, ["Content-Type" => "application/json", "Accept" => "application/json",
                                   (isempty(token) ? Pair{String,String}[] : ["Authorization" => "Bearer " * token])...], body)
    resp = try
        r = ask(bib_access_token(origin))
        # A signed-in token refused (past its hour, say): renewed once, and asked again.
        if r.status == 401 && _bib_oauth_saved(origin) !== nothing
            token = bib_access_token(origin; renew = true)
            isempty(token) || (r = ask(token))
        end
        r
    catch e
        return (; ok = false, status = 502, signin = false, error = "$(origin) did not answer: " * first(split(sprint(showerror, e), '\n')))
    end
    if resp.status != 200
        said = try String(get(JSON.parse(String(resp.body)), "error", "")) catch; "" end
        signin = resp.status in (401, 403) && bib_oauth_metadata(origin) !== nothing
        return (; ok = false, status = Int(resp.status), signin,
                error = isempty(said) ? "$(origin) refused the ticket: HTTP $(resp.status)" : said)
    end
    t = JSON.parse(String(resp.body))
    ws = replace(origin, r"^http"i => "ws") * String(t["path"]) * "?ticket=" * String(t["ticket"])
    return (; ok = true, ws, room = String(t["room"]), name = String(get(t, "name", "")), expires = String(get(t, "expires", "")),
            rooms = get(t, "rooms", Any[]), origin, project = key, hub_key, hub_keys = get(t, "hub_keys", Any[]))
end

# ── Hosted by a knowledge base ───────────────────────────────────────────────────────────────────
# A hub a knowledge base hosts (Zemi's hosted_slate.jl) is reached through its web server, which asks
# the knowledge base about every request and passes on who is asking as `X-Zemi-*` headers. Such a hub
# listens on this machine alone and is started with `KAIMONSLATE_HOSTED=zemi`; the web server drops
# any `X-Zemi-*` a browser sends. The notebook page is told who its viewer is and which room is its
# notebook's, and joins it as that person with a ticket from the knowledge base (`/.zemi/ticket`).

collab_hosted() = get(ENV, "KAIMONSLATE_HOSTED", "") == "zemi"

"""
An id for hub `h` while it runs. Its pages put it in the room, so the pages of one hub (several people
on a hosted hub, or one person's tabs) can choose one of them to carry the hub's changes to the room.
"""
_hub_run_id(h) = string(hash((gethostname(), getpid(), objectid(h))); base = 36)

"""
Stamp into a notebook page its hub's run id and, on a hosted hub, the page's viewer and room.
"""
function _inject_collab(html::AbstractString, h, req, nb)
    html = replace(String(html), "window.__SLATE_HUB__=null;" => "window.__SLATE_HUB__=\"$(_hub_run_id(h))\";"; count = 1)
    collab_hosted() || return html
    who = HTTP.header(req, "X-Zemi-Name", "")
    isempty(who) && return html
    d = Dict("name" => who, "user" => HTTP.header(req, "X-Zemi-User", ""), "project" => HTTP.header(req, "X-Zemi-Project", ""),
             "document" => _ensure_docid!(nb))
    return replace(html, "window.__SLATE_HOSTED__=null;" => "window.__SLATE_HOSTED__=" * replace(JSON.json(d), "</" => "<\\/") * ";"; count = 1)
end

# ── The room's changes, applied here ─────────────────────────────────────────────────────────────
# What the others in the room changed in the notebook reaches this hub as operations on its cells.
# None runs anything: another person's code runs on this machine only when its owner runs it. A cell
# that gains or loses inputs is marked stale, as an edit marks it.

"""
    collab_apply!(nb, ops) -> Int

Apply the room's operations to notebook `nb` without running any cell: `insert` (`id`, `kind`,
`source`, `tags`, after the cell `after`, first when empty), `delete` (`id`), `move` (`id` to after
`after`), `kind` (`id`, `kind`), `tags` (`id`, `tags`) and `source` (`id`, `source`). One undo step
for the structural ones. Returns how many applied.
"""
function collab_apply!(nb, ops)
    applied = 0
    structural = any(op -> get(op, "op", "") in ("insert", "delete", "move"), ops)
    lock(nb.lock) do
        cells = nb.report.cells
        structural && _snapshot!(nb; label = "from the room")
        old = Dict{String,Set{String}}(c.id => copy(c.deps) for c in cells)
        place(after) = isempty(after) ? 1 : something(_index_of(cells, after), length(cells)) + 1
        for op in ops
            kind, id = String(get(op, "op", "")), String(get(op, "id", ""))
            i = _index_of(cells, id)
            if kind == "insert"
                (i === nothing && !isempty(id)) || continue
                c = Cell(id, _cellkind(String(get(op, "kind", "code"))), String(get(op, "source", "")))
                tags = get(op, "tags", nothing)
                tags isa AbstractVector && union!(c.flags, setdiff(_parse_tag_symbols(tags), ReportEngine._INTERNAL_FLAGS))
                insert!(cells, place(String(get(op, "after", ""))), c)
            elseif kind == "delete"
                i === nothing && continue
                _preempt_superseded!(nb, (cells[i],))
                deleteat!(cells, i)
            elseif kind == "move"
                i === nothing && continue
                c = cells[i]
                deleteat!(cells, i)
                insert!(cells, place(String(get(op, "after", ""))), c)
            elseif kind == "kind"
                i === nothing && continue
                set_kind!(nb, id, String(get(op, "kind", "code")))
            elseif kind == "tags"
                (i === nothing || !(get(op, "tags", nothing) isa AbstractVector)) && continue
                set_cell_tags!(nb, id, op["tags"])
            elseif kind == "source"
                i === nothing && continue
                replace_cells!(nb, Dict(id => String(get(op, "source", ""))); label = "from the room")
            else
                continue
            end
            applied += 1
        end
        if structural
            build_dependencies!(nb.report)
            changed = Set{String}(c.id for c in cells if get(old, c.id, nothing) != c.deps)
            restale = isempty(changed) ? Set{String}() : dependents_of(nb.report, changed)
            for c in cells
                c.id in restale && ReportEngine.restale!(c)
            end
            _persist!(nb; label = "from the room")
        end
    end
    return applied
end

"A markdown cell's text as it would render, its `{{ }}` values as last run, without committing it: for watching another type."
collab_render(nb, id::AbstractString, source::AbstractString) =
    (c = (i = _index_of(nb.report.cells, id)) === nothing ? nothing : nb.report.cells[i];
     markdown_html(source, c === nothing ? CellOutput[] : c.interp))
