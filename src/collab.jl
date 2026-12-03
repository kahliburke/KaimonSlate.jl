# Writing a notebook together through a knowledge base (see assets/js/collab.js). The browsers of the
# people editing it meet in the notebook's room there: a project's, named by the notebook's `docid`. The
# page asks its hub for a ticket to the room, and the hub asks the knowledge base with what it holds for
# that site (a sign-in or a token, see bib_remote.jl), so no key reaches the page. A ticket is the
# page's alone to use: it opens the room's WebSocket, and nothing else.

"The scope a sign-in for writing together asks for: reading, and contributing to the projects' work."
const COLLAB_SCOPE = "read tasks.view tasks.edit"

"""
    collab_notebook_card(nb; hub) -> Dict

What the knowledge base shows of notebook `nb` to the people of its project (Working now): its title
(its first top-level heading, else its own), its outline (the other headings of its markdown cells,
never its code), its own choices of how it may be
seen and joined (`collab_show`, `collab_drop_in` in its settings; empty leaves them to its people) and
where it runs (`hub`, `own` or `hosted`).
"""
function collab_notebook_card(nb; hub::AbstractString)
    r = nb.report
    heads, title = String[], ""
    for c in r.cells
        is_prose(c.kind) || continue
        for l in split(c.source, '\n')
            m = match(r"^\s{0,3}(#{1,3})\s+(.+?)\s*#*\s*$", l)
            m === nothing && continue
            h = first(String(m.captures[2]), 120)
            # Its first top-level heading names it, ahead of its file's name.
            isempty(title) && m.captures[1] == "#" ? (title = h) : push!(heads, h)
        end
        length(heads) >= 60 && break
    end
    return Dict("title" => isempty(title) ? String(r.title) : title, "outline" => heads[1:min(end, 60)], "hub" => String(hub),
                "show" => String(get(r.meta, "collab_show", "")), "drop_in" => String(get(r.meta, "collab_drop_in", "")))
end

"""
    collab_ticket(nb, kb, project) -> NamedTuple

A ticket to notebook `nb`'s room in `project` at knowledge base `kb` (its address): `(; ok = true,
ws, room, name, expires, rooms, origin, project, hub_key, hub_keys, hub_starting)`, `ws` the WebSocket
to open, `name` the person's as the knowledge base knows them, `rooms` the project's rooms with someone
in them, `hub_key` this hub's CURVE public key, `hub_keys` the keys the knowledge base vouches for in
the room, and `hub_starting` when the knowledge base started its project's hosted hub, which keeps the
room's notebook; or `(; ok = false, status, signin, error)`, `signin` when signing in there would help.
"""
function collab_ticket(nb, kb::AbstractString, project::AbstractString; members = nothing)
    origin = _bib_origin(String(strip(kb)))
    isempty(origin) && return (; ok = false, status = 400, signin = false, error = "A knowledge base's address starts with http:// or https://")
    key = uppercase(strip(project))
    occursin(r"^[A-Z][A-Z0-9]{0,15}$", key) || return (; ok = false, status = 400, signin = false, error = "A project's key is letters and digits")
    # The hub's CURVE public key goes with it: the knowledge base keeps it as this person's hub's,
    # and answers with the keys it vouches for in the room (see collab_keys.jl).
    hub_key = try first(hub_keypair()) catch; "" end
    card = collab_notebook_card(nb; hub = "own")
    source = collab_card_source(nb)
    source === nothing || (card["source"] = source)
    d = Dict{String,Any}("document" => _ensure_docid!(nb), "hub_key" => hub_key, "hub_label" => gethostname(), "notebook" => card)
    # Shared with chosen people of the project from the start (account ids; empty: everyone in it).
    members isa AbstractVector && (d["members"] = Int[Int(m) for m in members])
    body = JSON.json(d)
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
    _room_kb!(nb, origin, key)
    collab_source_given!(nb, source)
    ws = replace(origin, r"^http"i => "ws") * String(t["path"]) * "?ticket=" * String(t["ticket"])
    return (; ok = true, ws, room = String(t["room"]), name = String(get(t, "name", "")), expires = String(get(t, "expires", "")),
            rooms = get(t, "rooms", Any[]), origin, project = key, hub_key, hub_keys = get(t, "hub_keys", Any[]),
            hub_starting = get(t, "hub_starting", false) === true, source = get(t, "source", nothing))
end

# ── Hosted by a knowledge base ───────────────────────────────────────────────────────────────────
# A hub a knowledge base hosts (Zemi's hosted_slate.jl) is reached through its web server, which asks
# the knowledge base about every request and passes on who is asking as `X-Zemi-*` headers. Such a hub
# listens on this machine alone and is started with `KAIMONSLATE_HOSTED=zemi`; the web server drops
# any `X-Zemi-*` a browser sends. The notebook page is told who its viewer is and which room is its
# notebook's, and joins it as that person with a ticket from the knowledge base (`/.zemi/ticket`).

collab_hosted() = get(ENV, "KAIMONSLATE_HOSTED", "") == "zemi"

# ── A hosted hub's own notebooks ──────────────────────────────────────────────────────────────────
# Its project's notebooks are kept in one folder (`KAIMONSLATE_PROJECT_DIR`, else the one holding its
# join folder, `<project folder>/rooms`), and its front page lists them; a new one is made there from
# a title. Nothing is opened from outside that folder: the container's other files are not its people's.

"The folder a hosted hub keeps its project's notebooks in; `\"\"` on a hub that is not hosted."
function hosted_dir()
    collab_hosted() || return ""
    d = strip(get(ENV, "KAIMONSLATE_PROJECT_DIR", ""))
    isempty(d) || return normpath(abspath(String(d)))
    j = strip(get(ENV, "KAIMONSLATE_JOIN_DIR", ""))
    return isempty(j) ? "" : normpath(dirname(abspath(String(j))))
end

"Whether path `p` may be opened here: anywhere on a hub of one's own, within its project's folder on a hosted one."
function hosted_allows(p::AbstractString)
    collab_hosted() || return true
    d = hosted_dir()
    isempty(d) && return false
    q = normpath(abspath(expanduser(String(p))))
    return q == d || startswith(q, rstrip(d, '/') * "/")
end

"Where a file uploaded from the browser is kept: the project folder's `.uploads` on a hosted hub, else `~/KaimonSlate/uploads`."
uploads_dir() = (d = hosted_dir(); mkpath(isempty(d) ? joinpath(homedir(), "KaimonSlate", "uploads") : joinpath(d, ".uploads")))

"""
    import_target(path) -> String

The folder a standalone notebook at `path` is unpacked into by default: on a hosted hub a new folder
of the project's named from it (another number on it when that name is taken), else `""`, beside it.
"""
function import_target(path::AbstractString)
    d = hosted_dir()
    isempty(d) && return ""
    stem = replace(replace(splitext(basename(String(path)))[1], r"\.standalone$" => ""), r"[^\w\-]+" => "_")
    stem = strip(stem, ['_', '.'])
    isempty(stem) && (stem = "imported")
    t, n = joinpath(d, stem), 1
    while ispath(t)
        n += 1
        t = joinpath(d, "$(stem)_$n")
    end
    return t
end

"""
    hosted_notebook_files() -> Vector{String}

The notebooks of this hosted hub's project, by their paths in its folder (`/` between parts): its
`.jl` files, and the notebook of each folder a standalone notebook was unpacked into.
"""
function hosted_notebook_files()
    d = hosted_dir()
    (isempty(d) || !isdir(d)) && return String[]
    out = String[]
    for f in readdir(d)
        startswith(f, ".") && continue
        p = joinpath(d, f)
        if endswith(f, ".jl") && isfile(p)
            push!(out, f)
        elseif isdir(p) && isfile(joinpath(p, ".slatebundle.json"))
            nb = try _read_coords(p).notebook catch; "" end
            (!isempty(nb) && isfile(nb) && hosted_allows(nb)) && push!(out, join(splitpath(relpath(nb, d)), "/"))
        end
    end
    return out
end

"The path in this hosted hub's project folder of its notebook `name` (one of `hosted_notebook_files`), else `nothing`."
hosted_notebook_path(name::AbstractString) =
    String(name) in hosted_notebook_files() ? joinpath(hosted_dir(), split(String(name), '/')...) : nothing

# A notebook file's title: the first heading of its first markdown cells; `""` for none.
function _file_title(path::AbstractString)
    md = false
    for l in eachline(path)
        if startswith(l, "#%%")
            md = occursin(r"^#%%\s*md\b", l)
        elseif md
            m = match(r"^\s{0,3}#\s+(.+?)\s*#*\s*$", l)
            m === nothing || return first(String(m.captures[1]), 120)
        end
    end
    return ""
end

"""
    hosted_notebooks(h) -> Vector{Dict}

The notebooks in this hosted hub's project folder (`hosted_notebook_files`), each `path`, `name`,
`title`, `changed` (its file's time), `open` (its id here when open) and `people` (who has it open).
"""
function hosted_notebooks(h)
    d = hosted_dir()
    (isempty(d) || !isdir(d)) && return Dict{String,Any}[]
    open = Dict(normpath(abspath(String(nb.path))) => nb.id for nb in lock(() -> collect(values(h.notebooks)), h.lock))
    out = Dict{String,Any}[]
    for f in hosted_notebook_files()
        p = joinpath(d, split(f, '/')...)
        id = get(open, p, "")
        push!(out, Dict{String,Any}("path" => p, "name" => f, "title" => (try _file_title(p) catch; "" end),
                                    "changed" => mtime(p), "open" => id, "people" => isempty(id) ? String[] : hosted_viewers(id)))
    end
    return sort!(out; by = x -> -x["changed"])
end

"""
    hosted_new_notebook!(title) -> String

Make a notebook titled `title` in this hosted hub's project folder, its file named from the title
(another number on it when that name is taken). Returns its path.
"""
function hosted_new_notebook!(title::AbstractString)
    d = hosted_dir()
    isempty(d) && error("This hub keeps no project folder")
    t = first(strip(replace(String(title), r"[\r\n]+" => " ")), 120)
    isempty(t) && error("Give the notebook a title")
    stem = strip(replace(lowercase(t), r"[^a-z0-9]+" => "_"), '_')
    isempty(stem) && (stem = "notebook")
    p, n = joinpath(d, stem * ".jl"), 1
    while ispath(p)
        n += 1
        p = joinpath(d, "$(stem)_$n.jl")
    end
    mkpath(d)
    write(p, "#%% md id=intro\n# $(t)\n")
    return p
end

# ── Notebook tools for agents, through the knowledge base ────────────────────────────────────────
# An agent reaches a hosted project's notebooks through its knowledge base's MCP service, signed in as
# its person: the knowledge base checks the person's access and calls the hub here, on its address on
# the server, with the secret the two share. The tools are Slate's own (`create_tools`), run by
# whatever started the hub (`HOSTED_TOOLS`), on the project's notebooks alone.

"Runs a notebook tool for an agent on a hosted hub: `(tool, args) -> String`, set by what started the hub; `nothing` refuses."
const HOSTED_TOOLS = Ref{Any}(nothing)

"The notebook tools an agent may use on a hosted hub, each acting on one of its project's notebooks (`api` on none)."
const HOSTED_AGENT_TOOLS = ("read", "add_cell", "edit_cell", "rename_cell", "delete_cell", "run", "view", "inspect",
                            "eval", "check_eval", "pkg", "set_bind", "diag", "api", "spec_ask")

"The hosted tools that take no notebook."
const HOSTED_NOTEBOOKLESS = ("api",)

"Describes a hosted tool, `tool -> (; description, schema)`, its JSON schema; set by what started the hub."
const HOSTED_TOOL_INFO = Ref{Any}(nothing)

"""
    hosted_tools_response(h, req) -> HTTP.Response

`GET /api/hosted/tools`, from the knowledge base: the tools this hub runs for agents, as `{tools,
notebook_tools}`. `tools` are Slate's (`HOSTED_AGENT_TOOLS`), each `name`, `description` and `schema`.
`notebook_tools` are those the project's notebooks declare with `@agent_tool`, each also with its
`notebook` and `access`. Refused without the secret the hub shares with its knowledge base.
"""
function hosted_tools_response(h, req)
    collab_hosted() || return HTTP.Response(404)
    (secret = get(ENV, "KAIMONSLATE_HOSTED_SECRET", ""); !isempty(secret) && _same_secret(HTTP.header(req, "X-Zemi-Hub-Secret", ""), secret)) ||
        return HTTP.Response(403, ["Content-Type" => "application/json"], JSON.json(Dict("error" => "Not this hub's knowledge base")))
    info = HOSTED_TOOL_INFO[]
    tools = Dict{String,Any}[]
    info === nothing || for t in HOSTED_AGENT_TOOLS
        i = try
            Base.invokelatest(info, t)
        catch e
            @warn "slate: a hosted tool could not be described" tool = t exception = e
            continue
        end
        push!(tools, Dict{String,Any}("name" => t, "description" => i.description, "schema" => i.schema))
    end
    return _json(Dict("tools" => tools, "notebook_tools" => hosted_notebook_tools()))
end

"The tools this hosted hub's notebooks declare (`notebook_agent_tools`), each with its notebook's file name."
function hosted_notebook_tools()
    d = hosted_dir()
    (isempty(d) || !isdir(d)) && return Dict{String,Any}[]
    out = Dict{String,Any}[]
    for f in hosted_notebook_files(), t in notebook_agent_tools(joinpath(d, split(f, '/')...))
        push!(out, merge(t, Dict{String,Any}("notebook" => f)))
    end
    return out
end

const _DECLS = Dict{String,Tuple{Float64,Vector{Dict{String,Any}}}}()
const _DECLS_LOCK = ReentrantLock()

"""
    notebook_agent_tools(path) -> Vector{Dict{String,Any}}

The tools notebook file `path` declares with `@agent_tool` (`ReportEngine.agent_tool_decls`), each with
the `cell` it is declared in; read again only when the file changes.
"""
function notebook_agent_tools(path::AbstractString)
    p = normpath(abspath(path))
    t = try
        mtime(p)
    catch
        return Dict{String,Any}[]
    end
    hit = lock(() -> get(_DECLS, p, nothing), _DECLS_LOCK)
    hit !== nothing && hit[1] == t && return hit[2]
    decls = Dict{String,Any}[]
    try
        for c in ReportEngine.parse_report(read(p, String)).cells
            c.kind == ReportEngine.CODE || continue
            for d in ReportEngine.agent_tool_decls(c.source)
                push!(decls, merge(d, Dict{String,Any}("cell" => c.id)))
            end
        end
    catch e
        @warn "slate: could not read a notebook's tools" path = p exception = e
    end
    lock(() -> (_DECLS[p] = (t, decls)), _DECLS_LOCK)
    return decls
end

"""
    run_agent_tool(nb, name, args; caller = "") -> String

Call the function notebook `nb` offers as tool `name` (`@agent_tool`) with `args`, in its worker, as
`caller` (`KaimonGate.current_caller()` there, the person whose agent is calling); its result as text.
The call goes to the tool its worker's gate offers, in a task of its own, so a call that waits holds
up no one else's, and it is not shown in the notebook: its arguments may be the caller's secrets. A
kernel in the hub's own process runs it as a scratch evaluation instead. The notebook's stale cells
are run first when the cell that defines it has not run.
"""
function run_agent_tool(nb, name::AbstractString, args::AbstractDict; caller::AbstractString = "")
    decls = notebook_agent_tools(nb.path)
    i = findfirst(d -> d["name"] == name, decls)
    i === nothing && return "⛔ $(basename(nb.path)) offers no tool $name"
    decl = decls[i]
    fresh() = lock(nb.lock) do
        c = findfirst(c -> c.id == decl["cell"], nb.report.cells)
        c !== nothing && nb.report.cells[c].state == ReportEngine.FRESH
    end
    if !fresh()
        ran = agent_run!(nb)
        fresh() || return "⛔ The cell that defines $name has not run yet: $ran"
    end
    given = Dict{String,Any}(String(k) => v for (k, v) in args)
    k = nb.kernel
    if k isa ReportEngine.GateKernel && k.conn !== nothing
        K = ReportEngine._kaimon()
        return task_local_storage(:mcp_caller, String(caller)) do
            string(Base.invokelatest(getfield(K, :_call_session_tool_async), k.conn, String(name), given))
        end
    end
    src = """
        let g = Base.loaded_modules[Base.PkgId(Base.UUID("5ee84a8c-75bd-412f-a7b8-4e6463aa635f"), "KaimonGate")],
            r = g._dispatch_tool_call($(decl["function"]), $(repr(given)); tool_name = $(repr(String(name))))
            r isa AbstractString ? (print(r); nothing) : r
        end"""
    return agent_scratch_eval!(nb, src)
end

"""
    hosted_tool_response(h, req) -> HTTP.Response

`POST /api/hosted/tool` `{tool, notebook, args, declared}`, from the knowledge base for an agent:
`tool` one of `HOSTED_AGENT_TOOLS` run on `notebook` (a file of the project's folder, opened if it is
not), or with `declared` the tool `notebook` offers (`run_agent_tool`), or `list`, the project's
notebooks. Refused without the secret the hub shares with its knowledge base.
"""
function hosted_tool_response(h, req)
    collab_hosted() || return HTTP.Response(404)
    (secret = get(ENV, "KAIMONSLATE_HOSTED_SECRET", ""); !isempty(secret) && _same_secret(HTTP.header(req, "X-Zemi-Hub-Secret", ""), secret)) ||
        return HTTP.Response(403, ["Content-Type" => "application/json"], JSON.json(Dict("error" => "Not this hub's knowledge base")))
    no(status, why) = HTTP.Response(status, ["Content-Type" => "application/json"], JSON.json(Dict("error" => why)))
    b = _body(req)
    tool = String(get(b, "tool", ""))
    tool == "list" && return _json(Dict("notebooks" => hosted_notebooks(h)))
    declared = get(b, "declared", false) === true
    declared || tool in HOSTED_AGENT_TOOLS || return no(400, "Not a notebook tool here: $tool")
    run = HOSTED_TOOLS[]
    run === nothing && return no(503, "This hub runs no tools for agents")
    args = Dict{String,Any}(String(k) => v for (k, v) in something(get(b, "args", nothing), Dict{String,Any}()))
    if tool in HOSTED_NOTEBOOKLESS
        text = try
            String(Base.invokelatest(run, tool, args))
        catch e
            "⛔ " * sprint(showerror, e)
        end
        return _json(Dict("notebook" => "", "result" => text))
    end
    name = strip(String(get(b, "notebook", "")))
    endswith(name, ".jl") || (name *= ".jl")
    p = hosted_notebook_path(name)
    p === nothing && return no(404, "No notebook $name in this project")
    id = open_notebook!(h, p)
    nb = lock(() -> get(h.notebooks, id, nothing), h.lock)
    nb === nothing && return no(404, "No notebook $name in this project")
    # A notebook that keeps agents to its own tools (`agenttoolsonly`): nothing else reaches its worker,
    # so an agent learns only what those tools tell it.
    !declared && get(nb.report.meta, "agenttoolsonly", false) === true &&
        return no(403, "$name lets agents use only the tools it offers")
    # The agent acts for its person: a run it starts is asked of others as theirs, and the cells it adds
    # are recorded as added by it (`X-Zemi-Name`, "Claude for …"), which the pages carry to the room.
    run_actor!(nb, req)
    before = Set(c.id for c in nb.report.cells)
    args["notebook"] = id
    text = try
        declared ? run_agent_tool(nb, tool, delete!(args, "notebook"); caller = ws_person(req).id) :
                   String(Base.invokelatest(run, tool, args))
    catch e
        "⛔ " * sprint(showerror, e)
    end
    by = HTTP.header(req, "X-Zemi-Name", "")
    added = Dict{String,Any}(c.id => by for c in nb.report.cells if !(c.id in before))
    isempty(by) || isempty(added) || try
        provenance!(nb, added)
    catch e
        @warn "slate: could not record who added cells" exception = e
    end
    return _json(Dict("notebook" => id, "result" => text))
end

# ── The Agent panel, through the knowledge base ──────────────────────────────────────────────────
# A hosted hub has no Kaimon service of its own. Its Agent panel's calls to Kaimon's agent tools go to
# its knowledge base, at `/.zemi/agent` on the hub's host, with the secret the two share and the person
# who asked: the knowledge base runs the agent, for that person, working on the notebook through its
# notebook tools. It sends the agent's events back to `/api/hosted/agent-events`, which shows them in
# the panel as Kaimon's bus does on a hub of one's own (`relay_agent_event`).

# The notebook an agent call is about: the agent's, or for `agent_open` the one its id is made from.
function _hosted_agent_notebook(h, args::AbstractDict)
    aid = String(get(args, "agent_id", ""))
    isempty(aid) || return lock(() -> get(_AGENT_ROUTES, aid, nothing), _AGENT_LOCK)
    id = String(get(args, "id", ""))
    return lock(h.lock) do
        for nb in values(h.notebooks)
            (id == "slate-" * nb.id || startswith(id, "slate-" * nb.id * "-")) && return nb
        end
        nothing
    end
end

"""
    hosted_agent_call(h, tool, args) -> String

Kaimon's agent tool `tool` (`agent_open`, `agent_send`, …) with `args`, for hosted hub `h`'s Agent
panel, asked of its knowledge base (see above) for the person who acted last on the notebook: the
tool's answer, as Kaimon gives it, or an `Error …` line. Set as the hub's agent service by what
starts a hosted hub.
"""
function hosted_agent_call(h, tool::Symbol, args::AbstractDict)
    check, secret = get(ENV, "KAIMONSLATE_HOSTED_CHECK", ""), get(ENV, "KAIMONSLATE_HOSTED_SECRET", "")
    base = replace(check, r"/\.zemi/check$" => "")
    (isempty(secret) || base == check) && return "Error: this hub has no knowledge base to run agents"
    nb = _hosted_agent_notebook(h, args)
    who = nb === nothing ? nothing : run_actor(nb)
    body = Dict{String,Any}("tool" => String(tool), "args" => args,
                            "user" => who === nothing ? "" : replace(who.id, r"^zemi:" => ""),
                            "notebook" => nb === nothing ? "" : basename(nb.path))
    resp = try
        _BIB_POST[](base * "/.zemi/agent", ["Content-Type" => "application/json", "X-Zemi-Hub-Secret" => secret], JSON.json(body))
    catch e
        return "Error: the knowledge base did not answer: " * first(split(sprint(showerror, e), '\n'))
    end
    b = try JSON.parse(String(resp.body)) catch; Dict{String,Any}() end
    b isa AbstractDict || (b = Dict{String,Any}())
    resp.status == 200 || return "Error: " * string(get(b, "error", "the knowledge base answered $(resp.status)"))
    return string(get(b, "reply", ""))
end

"""
    hosted_agent_events_response(req) -> HTTP.Response

`POST /api/hosted/agent-events` `{agent_id, events}`, from the knowledge base: the events of an agent it
runs for this hub's Agent panel (each `{kind, turn, data}`, as Kaimon logs them), shown in the panel of
the agent's notebook. Refused without the secret the hub shares with its knowledge base.
"""
function hosted_agent_events_response(req)
    collab_hosted() || return HTTP.Response(404)
    (secret = get(ENV, "KAIMONSLATE_HOSTED_SECRET", ""); !isempty(secret) && _same_secret(HTTP.header(req, "X-Zemi-Hub-Secret", ""), secret)) ||
        return HTTP.Response(403, ["Content-Type" => "application/json"], JSON.json(Dict("error" => "Not this hub's knowledge base")))
    b = _body(req)
    aid = String(get(b, "agent_id", ""))
    isempty(aid) && return HTTP.Response(400)
    for e in something(get(b, "events", nothing), Any[])
        e isa AbstractDict || continue
        relay_agent_event("agent:" * aid, JSON.json(Dict(k => v for (k, v) in e if k != "ts")))
    end
    return _json(Dict("ok" => true))
end

"Stamp the page's viewer and room into the notebook page of a hosted hub; the page as it is otherwise."
function _inject_hosted(html::AbstractString, req, nb)
    collab_hosted() || return String(html)
    who = HTTP.header(req, "X-Zemi-Name", "")
    isempty(who) && return String(html)
    d = Dict("name" => who, "user" => HTTP.header(req, "X-Zemi-User", ""), "project" => HTTP.header(req, "X-Zemi-Project", ""),
             "document" => _ensure_docid!(nb))
    return replace(String(html), "window.__SLATE_HOSTED__=null;" => "window.__SLATE_HOSTED__=" * replace(JSON.json(d), "</" => "<\\/") * ";"; count = 1)
end

"""
    collab_hosted_ticket(nb) -> NamedTuple

A ticket to notebook `nb`'s room for this hosted hub itself, as its project's server: asked of the
knowledge base beside its check (`KAIMONSLATE_HOSTED_CHECK`), at `/.zemi/hub-ticket`, with the secret
the two share and this hub's CURVE key, which it vouches for in the project's rooms from then on.
Shaped as [`collab_ticket`](@ref)'s, with `hosted`, where to ask which keys it vouches for.
"""
function collab_hosted_ticket(nb)
    check, secret = get(ENV, "KAIMONSLATE_HOSTED_CHECK", ""), get(ENV, "KAIMONSLATE_HOSTED_SECRET", "")
    base = replace(check, r"/\.zemi/check$" => "")
    (isempty(secret) || base == check) && return (; ok = false, status = 400, signin = false, error = "No knowledge base to ask for the hub's ticket")
    hub_key = first(hub_keypair())
    card = hosted_notebook_card(nb)
    source = collab_card_source(nb)
    source === nothing || (card["source"] = source)
    resp = try
        _BIB_POST[](base * "/.zemi/hub-ticket", ["Content-Type" => "application/json", "Accept" => "application/json", "X-Zemi-Hub-Secret" => secret],
                    JSON.json(Dict("document" => _ensure_docid!(nb), "hub_key" => hub_key, "notebook" => card)))
    catch e
        return (; ok = false, status = 502, signin = false, error = "The knowledge base did not answer: " * first(split(sprint(showerror, e), '\n')))
    end
    resp.status == 200 || return (; ok = false, status = Int(resp.status), signin = false, error = "The knowledge base refused the hub's ticket: HTTP $(resp.status)")
    t = JSON.parse(String(resp.body))
    collab_source_given!(nb, source)
    origin = String(t["kb"])
    ws = replace(origin, r"^http"i => "ws") * String(t["path"]) * "?ticket=" * String(t["ticket"])
    return (; ok = true, ws, room = String(t["room"]), name = String(get(t, "name", "")), expires = String(get(t, "expires", "")),
            rooms = get(t, "rooms", Any[]), origin, project = String(t["project"]), hub_key, hub_keys = get(t, "hub_keys", Any[]),
            hosted = (; base, secret))
end

"""
    hosted_notebook_card(nb) -> Dict

What a hosted hub tells its knowledge base of notebook `nb` with each ticket, for Working now: its
card ([`collab_notebook_card`](@ref)) and, when it is one of the project's notebooks, its address on
the hub's host.
"""
function hosted_notebook_card(nb)
    card = collab_notebook_card(nb; hub = "hosted")
    d = hosted_dir()
    p = normpath(abspath(String(nb.path)))
    name = isempty(d) ? "" : join(splitpath(relpath(p, d)), "/")
    name in hosted_notebook_files() && (card["address"] = "/hosted/open?name=" * HTTP.escapeuri(name))
    return card
end

"A hosted hub takes part in notebook `nb`'s room once a page of it is there, and stays while the hub serves it."
function collab_hosted_join!(nb)
    l = lock(() -> get(HUB_LINKS, nb.id, nothing), HUB_LINKS_LOCK)
    l === nothing || l.closed || l.nb !== nb || return     # in it already, for this notebook as it is open now
    errormonitor(Threads.@spawn try
        t = collab_hosted_ticket(nb)
        t.ok ? collab_hub_join!(nb, t; renew = () -> collab_hosted_ticket(nb)) :
               @warn "slate collab: the hosted hub could not join the room" error = t.error
    catch e
        @warn "slate collab: the hosted hub could not join the room" exception = e
    end)
    return
end

# ── This hub's pages in a room ───────────────────────────────────────────────────────────────────
# Several pages of one notebook can be in its room: people on a hosted hub, or one person's tabs. Each
# sees every change to the notebook, whoever made it, so one of them carries the hub's changes to the
# room and the room's to the hub, and starts an empty room; were each to, a new cell would be put in
# the room once per page, each time with a fresh text in place of the one being typed into.
#
# A page in the room says so over its socket, with an id it makes, and says when it leaves; a socket
# that closes takes its page out. The carrier is the page in longest. A page is told who carries when
# it comes in, and every page when that changes, with how many of this hub's pages are in the room.

const _ROOM_PAGES = Dict{String,Vector{Pair{String,Any}}}()   # notebook id → page id => its socket, oldest first
const _ROOM_LOCK = ReentrantLock()

"The page carrying notebook `nb`'s changes to its room, and how many of its pages are in it."
collab_carrier(nb) = lock(_ROOM_LOCK) do
    v = get(_ROOM_PAGES, nb.id, Pair{String,Any}[])
    (; page = isempty(v) ? "" : first(v).first, pages = length(v))
end

# Change the room's pages of `nb` with `f!` and return the carrier before and after.
function _room_pages!(f!, nb)
    lock(_ROOM_LOCK) do
        v = get!(_ROOM_PAGES, nb.id, Pair{String,Any}[])
        before = (; page = isempty(v) ? "" : first(v).first, pages = length(v))
        f!(v)
        isempty(v) && delete!(_ROOM_PAGES, nb.id)
        before, (; page = isempty(v) ? "" : first(v).first, pages = length(v))
    end
end

"""
    collab_page_in!(nb, conn, page) -> (; page, pages, changed)

Page `page`, on socket `conn`, is in `nb`'s room. A page in already keeps its place, on `conn` if
its socket reconnected before the old one was seen to close; one that left, or whose socket closed,
comes in as the newest. Returns who carries now, which the page is told, how many of the hub's pages
are in the room, and whether either changed (and was announced). So do `collab_page_out!` and
`collab_conn_closed!`.
"""
collab_page_in!(nb, conn, page::AbstractString) = _room_changed(nb, _room_pages!(nb) do v
    i = findfirst(p -> p.first == page, v)
    if i === nothing
        filter!(p -> p.second !== conn, v)       # a socket holds one page
        push!(v, String(page) => conn)
    else
        v[i] = String(page) => conn
    end
end)

"Page `page` has left `nb`'s room."
collab_page_out!(nb, page::AbstractString) = _room_changed(nb, _room_pages!(v -> filter!(p -> p.first != page, v), nb))

"Socket `conn` has closed: its page is no longer in `nb`'s room."
collab_conn_closed!(nb, conn) = _room_changed(nb, _room_pages!(v -> filter!(p -> p.second !== conn, v), nb))

# Tell the notebook's pages when who carries, or how many of this hub's pages are in the room, changed.
function _room_changed(nb, (before, now))
    changed = before != now
    changed && _announce_carrier(nb, now)
    return (; now..., changed)
end
_announce_carrier(nb, c) = try
    _ws_broadcast!(nb, JSON.json(Dict("t" => "carrier", "page" => c.page, "pages" => c.pages)))
catch
end

# ── Who opened each page socket, on a hosted hub ─────────────────────────────────────────────────
# A page socket is let in by the knowledge base's check when it opens, and then stays open. So the hub
# keeps who opened each (the `X-Zemi-User` the check gave, and the hub's cookie they came with), and
# closes their sockets when their access ends: when the knowledge base says so (`access-ended`, with
# the secret the two share), or when the hub, asking the knowledge base's check again with their
# cookie every few minutes, is refused.

const _SOCKET_PEOPLE = IdDict{Any,NamedTuple}()   # page socket → (; user, cookie, name, nb, live)
const _SOCKET_PEOPLE_LOCK = ReentrantLock()

"The close code of a page socket whose person no longer reaches the hosted hub's project."
const COLLAB_ACCESS_ENDED = 4403
"The close code of a page socket whose person's sign-in to the hosted hub has lapsed."
const COLLAB_SIGNIN_ENDED = 4401

"Note who opened page socket `conn` (request `req`) of notebook `nb` (its id; `live` the notebook), on a hosted hub."
function collab_socket_person!(conn, req; nb::AbstractString = "", live = nothing)
    collab_hosted() || return nothing
    user = HTTP.header(req, "X-Zemi-User", "")
    isempty(user) && return nothing
    cookie = something(match(r"(?:^|;\s*)zemi_hosted=([^;]*)", HTTP.header(req, "Cookie", "")), (; captures = [""])).captures[1]
    lock(() -> (_SOCKET_PEOPLE[conn] = (; user, cookie = String(cookie), name = HTTP.header(req, "X-Zemi-Name", ""), nb = String(nb), live)), _SOCKET_PEOPLE_LOCK)
    return nothing
end

"""
How a browser may keep a notebook's outputs: for good where they are the person's own; on a hosted
hub not at all, so nothing of them outlasts the person's access.
"""
_output_cache() = collab_hosted() ? "private, no-store" : "public, max-age=31536000, immutable"

"Whether any notebook open on hub `h` is running a cell, so the knowledge base does not stop its container."
hosted_busy(h) = any(nb -> any(c -> c.state == ReportEngine.RUNNING || c.run !== nothing, nb.report.cells),
                     lock(() -> collect(values(h.notebooks)), h.lock))

"Who has notebook `nbid` open now on this hosted hub, by name."
hosted_viewers(nbid::AbstractString) = lock(_SOCKET_PEOPLE_LOCK) do
    sort!(unique(String[p.name for p in values(_SOCKET_PEOPLE) if p.nb == nbid && !isempty(p.name)]))
end

"Page socket `conn` has closed."
collab_socket_gone!(conn) = (lock(() -> delete!(_SOCKET_PEOPLE, conn), _SOCKET_PEOPLE_LOCK); nothing)

"""
    collab_end_people!(users, why; close = conn -> …) -> Int

Close the page sockets opened by `users` (the knowledge base's account ids, as strings), telling
each page `why`, then tell each notebook they were on (`tell`, see `access_ended!`). Returns how many
closed. Only the knowledge base, which knows who is a member, ends access this way.
"""
function collab_end_people!(users, why::AbstractString; close = conn -> _close_socket(conn, why),
                            tell = access_ended!)
    ends = lock(_SOCKET_PEOPLE_LOCK) do
        [(conn, p) for (conn, p) in _SOCKET_PEOPLE if p.user in users]
    end
    foreach(close ∘ first, ends)
    tell(last.(ends))
    return length(ends)
end

_close_socket(conn, why; code = COLLAB_ACCESS_ENDED) = try
    HTTP.WebSockets.close(conn.ws, HTTP.WebSockets.CloseFrameBody(code, why))
catch
end

"""
    collab_access_ended(req) -> HTTP.Response

`POST /api/collab/access-ended` `{users}`: the knowledge base says these people's access to the
hosted hub's project ended. Refused (403) without the secret the two share, `KAIMONSLATE_HOSTED_SECRET`.
"""
function collab_access_ended(req)
    secret = get(ENV, "KAIMONSLATE_HOSTED_SECRET", "")
    given = HTTP.header(req, "X-Zemi-Hub-Secret", "")
    (collab_hosted() && !isempty(secret) && length(given) == length(secret) && _same_secret(given, secret)) ||
        return HTTP.Response(403, "Not the knowledge base")
    users = Set{String}(string(u) for u in get(_body(req), "users", Any[]))
    n = collab_end_people!(users, "You are no longer a member of this notebook's project")
    @info "slate collab: the knowledge base ended people's access" users = collect(users) closed = n
    return _json(Dict("closed" => n))
end

# Compared in time that does not depend on where they first differ.
_same_secret(a::AbstractString, b::AbstractString) = (x = codeunits(a); y = codeunits(b); length(x) == length(y) && reduce(|, x .⊻ y; init = 0x00) == 0x00)

"""
    collab_recheck_sockets!(check; ask = …) -> Int

Ask the knowledge base's check (`KAIMONSLATE_HOSTED_CHECK`, e.g.
`https://slate.example.org/.zemi/check`) about each page socket's person again, with the cookie they
came with, and close the sockets of those it refuses: with `COLLAB_SIGNIN_ENDED` when their sign-in
has lapsed (`ask` gives `:signin`), else with `COLLAB_ACCESS_ENDED` (`:member`, or `false`). Returns
how many closed.
"""
function collab_recheck_sockets!(check::AbstractString; ask = cookie -> _ask_check(check, cookie),
                                 close = (conn, v) -> v === :signin ?
                                     _close_socket(conn, "Your sign-in to this notebook's project has lapsed"; code = COLLAB_SIGNIN_ENDED) :
                                     _close_socket(conn, "You are no longer a member of this notebook's project"))
    people = lock(() -> collect(_SOCKET_PEOPLE), _SOCKET_PEOPLE_LOCK)
    verdict = Dict{String,Any}()
    ends = [(conn, v) for (conn, p) in people for v in (get!(() -> ask(p.cookie), verdict, p.cookie),) if !(v === true || v === :ok)]
    foreach(((conn, v),) -> close(conn, v), ends)
    isempty(ends) || @info "slate collab: closed the pages of people the knowledge base's check now refuses" closed = length(ends)
    return length(ends)
end

# What the check says of whoever holds `cookie`: `:ok`; `:signin` when it does not know them (401);
# `:member` when they no longer reach the project (403). An answer other than a refusal keeps them.
function _ask_check(check, cookie)
    isempty(cookie) && return :signin
    r = try
        HTTP.get(check, ["Cookie" => "zemi_hosted=$cookie", "Accept" => "application/json"]; status_exception = false,
                 retry = false, redirect = false, request_timeout = 10)
    catch
        return :ok
    end
    return r.status == 401 ? :signin : r.status == 403 ? :member : :ok
end

const _FOLLOWING_SOCKETS = Ref{Any}(nothing)

"On a hosted hub with a check to ask, ask it about the open page sockets every `seconds` (once per process)."
function collab_follow_sockets!(; seconds::Real = 120)
    check = get(ENV, "KAIMONSLATE_HOSTED_CHECK", "")
    (collab_hosted() && !isempty(check) && _FOLLOWING_SOCKETS[] === nothing) || return _FOLLOWING_SOCKETS[]
    return _FOLLOWING_SOCKETS[] = Timer(seconds; interval = seconds) do _
        try; collab_recheck_sockets!(check); catch e; @warn "Checking hosted page sockets failed" exception = e; end
    end
end

# ── The room's changes, applied here ─────────────────────────────────────────────────────────────
# What the others in the room changed in the notebook reaches this hub as operations on its cells.
# None runs anything: another person's code runs on this machine only when its owner runs it. A cell
# that gains or loses inputs is marked stale, as an edit marks it. A cell whose code another changed is
# held (`held_cells`): no run of the notebook takes it up until this hub's person runs that cell.

const _HELD = WeakKeyDict{Any,Set{String}}()
const _HELD_LOCK = ReentrantLock()

"""
    held_cells(nb) -> Set{String}

The cells of notebook `nb` whose code others in its room changed and this hub's person has not run
since. Each waits until they run it (`edit_cell!`), and the cells reading it wait with it. Kept in the
notebook's sidecar, so a restart holds them still.
"""
held_cells(nb) = lock(_HELD_LOCK) do
    get!(_HELD, nb) do
        Set{String}(String.(something(SlateHistory.read_side(nbdoc(nb), "held"), String[])))
    end
end

"Hold cells `ids` of `nb` (`held = false`: let them go)."
function hold_cells!(nb, ids; held::Bool = true)
    s = held_cells(nb)
    moved = lock(_HELD_LOCK) do
        n = length(s)
        held ? union!(s, ids) : setdiff!(s, ids)
        length(s) != n
    end
    moved && SlateHistory.write_side!(nbdoc(nb), "held", sort!(collect(s)))
    return moved
end

"""
    collab_run_held!(nb) -> Int

This hub's person takes the code others in the room wrote, as it is now: every held cell is let go
and the notebook runs. What the room changes after is held again. Returns how many were let go.
"""
function collab_run_held!(nb)
    n = release_held!(nb)
    waiting = get(nb.report.meta, "inactive", false) === true
    (n == 0 && !waiting) && return 0
    _restale_blocked!(nb)
    # A joined copy still waiting to be launched starts now, and runs everything: its person asked for that.
    launch_notebook!(nb) && return n
    _eval!(nb)
    return n
end

"""
    release_held!(nb) -> Int

Lets every held cell go without running anything. Running the whole notebook does this first: the
person asked for every cell to run. Returns how many were held.
"""
function release_held!(nb)
    ids = collect(held_cells(nb))
    isempty(ids) || hold_cells!(nb, ids; held = false)
    return length(ids)
end

# Whether a cell with this kind and text runs code here: code that is not blank, or a markdown or web
# cell with expressions in it.
_runs_code(kind, source) = !isempty(strip(source)) && (ReportEngine.evaluates(kind) ||
    (ReportEngine.interpolates(kind) && !isempty(ReportEngine.is_prose(kind) ? ReportEngine._md_interp_exprs(source) :
                                                                              ReportEngine._web_interp_exprs(source))))

"""
    collab_apply!(nb, ops) -> Int

Apply the room's operations to notebook `nb` without running any cell, holding each whose code they
change until this hub's person runs it (`held_cells`): `insert` (`id`, `kind`,
`source`, `tags`, after the cell `after`, first when empty), `delete` (`id`), `move` (`id` to after
`after`), `kind` (`id`, `kind`), `tags` (`id`, `tags`) and `source` (`id`, `source`). One undo step
for the structural ones. Returns how many applied.
"""
function collab_apply!(nb, ops)
    applied = 0
    held, freed = String[], String[]      # freed: cleared by the room, so nothing of theirs is left to run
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
                _runs_code(c.kind, c.source) && push!(held, id)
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
                source = String(get(op, "source", ""))
                # The text it has already (the room said it again, as on a page's return): nothing new to hold.
                cells[i].source == source && continue
                replace_cells!(nb, Dict(id => source); label = "from the room")
                push!(_runs_code(cells[i].kind, source) ? held : freed, id)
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
        collab_trusts(nb) && empty!(held)          # its person runs the room's code like their own
        if !isempty(held)
            hold_cells!(nb, held)
            # Shown held at once, not only once a run reaches them.
            for c in nb.report.cells          # an edit replaces a cell: the ones there now
                (c.id in held && c.run === nothing) && ReportEngine.mark_blocked!(c, WAIT_OTHERS_CODE, c.id)
            end
        end
        if !isempty(freed) && hold_cells!(nb, freed; held = false)
            for c in nb.report.cells          # the cleared cells, and those that waited on them
                (c.state == BLOCKED && c.blocked == WAIT_OTHERS_CODE && c.blocked_host in freed) &&
                    ReportEngine.restale!(c) && _broadcast_progress(nb, c)
            end
        end
    end
    return applied
end

"A markdown cell's text as it would render, its `{{ }}` values as last run, without committing it: for watching another type."
collab_render(nb, id::AbstractString, source::AbstractString) =
    (c = (i = _index_of(nb.report.cells, id)) === nothing ? nothing : nb.report.cells[i];
     markdown_html(source, c === nothing ? CellOutput[] : c.interp))


# ── Joining a notebook's room from a link ────────────────────────────────────────────────────────
# A knowledge base lists the notebooks its people are working on (Working now) and links to this hub's
# `/collab/join` to join one. The link alone changes nothing: it shows what joining means, and only a
# press on this hub's own page (a POST, which another site cannot send here) opens a copy of the
# notebook, empty, under the room's document id. The page joins the room and the room fills it, each
# cell held until this hub's person runs it (see `held_cells`).

const _COLLAB_DOCUMENT = r"^[A-Za-z0-9][A-Za-z0-9._:-]{0,127}$"

"The folder this hub keeps the copies of notebooks it joined under: `KAIMONSLATE_JOIN_DIR`, else `rooms` in its data folder."
collab_join_root() = (d = strip(get(ENV, "KAIMONSLATE_JOIN_DIR", ""))) |> isempty ? joinpath(SlateHome.data_home(), "rooms") : String(d)

"Where this hub keeps the copies of notebooks it joined in `project`: `KAIMONSLATE_JOIN_DIR`, else `rooms/<PROJECT>` in its data folder."
collab_join_dir(project::AbstractString) =
    isempty(strip(get(ENV, "KAIMONSLATE_JOIN_DIR", ""))) ? joinpath(collab_join_root(), uppercase(String(project))) : collab_join_root()

"""
    notebook_project(path) -> Union{String,Nothing}

The `Project.toml` the notebook at `path` runs in: the nearest above it, or `nothing`. A copy joined
from a room runs in the project of the repository checked out for it (see `collab_follow_source!`),
else in its own environment: the folder it is kept in is this hub's, and a project that happens to
enclose that folder is not the notebook's.
"""
function notebook_project(path::AbstractString)
    d, root = normpath(dirname(abspath(path))), rstrip(normpath(abspath(collab_join_root())), '/')
    (d == root || startswith(d, root * "/")) || return Base.current_project(d)
    top = d
    while top != root && !isdir(joinpath(top, ".git"))
        top = dirname(top)
    end
    top == root && return nothing
    p = Base.current_project(d)
    return p !== nothing && startswith(p, top * "/") ? p : nothing
end

# The join's parameters, checked: `(; kb, project, document, title)`, or a string saying what is wrong.
function _collab_join_params(q::AbstractDict)
    kb = _bib_origin(String(strip(get(q, "kb", ""))))
    project = uppercase(strip(String(get(q, "project", ""))))
    document = strip(String(get(q, "document", "")))
    title = first(strip(String(get(q, "title", ""))), 200)
    isempty(kb) && return "A knowledge base's address starts with http:// or https://"
    occursin(r"^[A-Z][A-Z0-9]{0,15}$", project) || return "A project's key is letters and digits"
    occursin(_COLLAB_DOCUMENT, document) || return "A document's id is letters, digits and . _ : -"
    return (; kb, project, document, title)
end

"The notebook open in hub `h` whose document id is `document`, or `nothing`."
function _open_by_docid(h, document::AbstractString)
    nbs = lock(() -> collect(values(h.notebooks)), h.lock)
    i = findfirst(nb -> get(nb.report.meta, "docid", "") == document, nbs)
    return i === nothing ? nothing : nbs[i]
end

"""
    collab_join_page(h, q) -> String

The page `/collab/join?kb=…&project=…&document=…&title=…` shows: the notebook to join, where, and a
button that joins it (see [`collab_join!`](@ref)).
"""
function collab_join_page(h, q::AbstractDict)
    p = _collab_join_params(q)
    body = if p isa AbstractString
        "<p>$(_esc(p)).</p>"
    else
        here = _open_by_docid(h, p.document) !== nothing
        name = isempty(p.title) ? p.document : p.title
        "<h1>Join $(_esc(name))</h1>" *
        "<p>A notebook of $(_esc(p.project)) at $(_esc(p.kb)), written together in its room there.</p>" *
        (here ? "<p>It is open in this hub already.</p>" :
                "<p>An empty copy opens here and fills from the room. Code the others wrote runs here only when you run it.</p>") *
        "<form method=\"post\" action=\"/collab/join\">" *
        join(("<input type=\"hidden\" name=\"$k\" value=\"$(_esc(getfield(p, Symbol(k))))\">" for k in ("kb", "project", "document", "title")), "") *
        "<button>$(here ? "Open it" : "Join")</button></form>"
    end
    return "<!doctype html><html lang=\"en\"><head><meta charset=\"utf-8\"><title>Join a notebook</title><style>" *
           "body{font:16px/1.5 system-ui,sans-serif;background:#141826;color:#d4d8e8;display:grid;place-items:center;min-height:100vh;margin:0}" *
           "main{max-width:32rem;padding:2rem}h1{font-size:1.3rem}button{font:inherit;padding:.5rem 1.2rem;border-radius:8px;border:0;" *
           "background:#3fb950;color:#0d1117;cursor:pointer}</style></head><body><main>$body</main></body></html>"
end

"""
    collab_join!(h, q) -> String

Open the notebook of the room `q` names (`kb`, `project`, `document`, `title`) in hub `h`: the one open
with that document id, else this hub's copy of it (see [`collab_join_dir`](@ref)), made empty if there
is none. Returns the address its page opens at, which joins the room.
"""
function collab_join!(h, q::AbstractDict)
    p = _collab_join_params(q)
    p isa AbstractString && error(p)
    nb = _open_by_docid(h, p.document)
    if nb === nothing
        # Where the last copy was, in the repository checked out for it; else a new, empty one: every
        # cell comes from the room, and a cell of its own would meet the room's of the same id.
        rec = _checkout_record(collab_checkout_dir(p.project, p.document))
        prior = isempty(String(get(rec, "path", ""))) ? "" : joinpath(collab_checkout_dir(p.project, p.document), String(rec["path"]))
        path = isfile(prior) ? prior : joinpath(collab_join_dir(p.project), p.document * ".jl")
        mkpath(dirname(path))
        isfile(path) || write(path, "")
        # Inactive until its person launches it: its environment comes from the room's repository.
        nb = h.notebooks[open_notebook!(h, path; inactive = true)]
        lock(nb.lock) do
            nb.report.meta["docid"] = p.document
            isempty(p.title) || (nb.report.title = p.title)
            _persist!(nb; label = "joined its room")
        end
    end
    return "/n/$(nb.id)?collab_kb=" * HTTP.escapeuri(p.kb) * "&collab_project=" * HTTP.escapeuri(p.project)
end


# ── The notebook's card at its knowledge base ────────────────────────────────────────────────────
# What the knowledge base shows of the notebook (Working now) is sent with its ticket, and again when
# its own choices change, when its page asks (the carrier page does now and then, so its title and
# outline keep up), and with its latest figure.

"Each notebook's room at its knowledge base, by notebook id, as its last ticket gave it: `(; origin, key)`."
const _ROOM_KB = Dict{String,NamedTuple}()
const _ROOM_KB_LOCK = ReentrantLock()

_room_kb!(nb, origin, key) = lock(() -> (_ROOM_KB[nb.id] = (; origin = String(origin), key = String(key))), _ROOM_KB_LOCK)

# A POST to notebook `nb`'s knowledge base, at `path` under its project, with this hub's token there.
function _room_kb_post(nb, path::AbstractString, body, ctype::AbstractString)
    w = lock(() -> get(_ROOM_KB, nb.id, nothing), _ROOM_KB_LOCK)
    w === nothing && return (; ok = false, error = "This notebook is in no knowledge base's room")
    token = bib_access_token(w.origin)
    r = _BIB_POST[](w.origin * "/api/projects/" * w.key * path,
                    ["Content-Type" => ctype, "Accept" => "application/json",
                     (isempty(token) ? Pair{String,String}[] : ["Authorization" => "Bearer " * token])...], body)
    said = try JSON.parse(String(r.body)) catch; nothing end
    return (; ok = r.status == 200, status = Int(r.status), body = said isa AbstractDict ? said : Dict{String,Any}())
end

"""
    collab_push_card(nb; hub = nothing) -> NamedTuple

Send notebook `nb`'s card (title, outline, its own choices, and its repository when that changed) to
its knowledge base again. A joined copy follows the repository the answer names (see
[`collab_follow_source!`](@ref)), in the background. `(; ok, status)`.
"""
function collab_push_card(nb; hub = nothing)
    card = merge(collab_notebook_card(nb; hub = "own"), Dict{String,Any}("document" => _ensure_docid!(nb)))
    source = collab_card_source(nb)
    source === nothing || (card["source"] = source)
    r = _room_kb_post(nb, "/collab/notebook", JSON.json(card), "application/json")
    if r.ok
        collab_source_given!(nb, source)
        room = get(r.body, "source", nothing)
        collab_joined_copy(nb) && room isa AbstractDict && @async try
            collab_follow_source!(nb, room; hub)
        catch e
            @warn "slate collab: could not follow the room's repository" exception = (e, catch_backtrace())
        end
    end
    return (; ok = r.ok, status = get(r, :status, 0))
end

"""
    collab_set_card!(nb; show, drop_in) -> NamedTuple

Set how notebook `nb` may be seen and joined, for everyone in it (`\"\"` leaves it to its people), and
tell its knowledge base.
"""
function collab_set_card!(nb; show::AbstractString = "", drop_in::AbstractString = "")
    show in ("", "off", "visible", "details") || error("Being seen is off, visible or details, or empty")
    drop_in in ("", "no", "ask", "open") || error("Being joined is no, ask or open, or empty")
    lock(nb.lock) do
        isempty(show) ? delete!(nb.report.meta, "collab_show") : (nb.report.meta["collab_show"] = show)
        isempty(drop_in) ? delete!(nb.report.meta, "collab_drop_in") : (nb.report.meta["collab_drop_in"] = drop_in)
        _persist!(nb; label = "how it may be seen and joined")
    end
    return collab_push_card(nb)
end

# ── The notebook's record of its room ────────────────────────────────────────────────────────────
# A notebook shared into a project's room says so in its file (`collab_kb`, `collab_project`), so
# whoever opens a copy of it, from a repository or a message, is offered that room. Whether this
# hub's person keeps it shared is theirs alone, kept beside the notebook (its sidecar): they joined
# from here and have not left. Such a notebook goes back into its room when it is opened.

"""
    collab_record(nb) -> Dict

The room notebook `nb` was shared into, as its file says (`kb`, `project`; empty for none), and
whether this hub's person keeps it shared (`joined`).
"""
function collab_record(nb)
    side = _collab_side(nb)
    return Dict{String,Any}("kb" => String(get(nb.report.meta, "collab_kb", "")), "project" => String(get(nb.report.meta, "collab_project", "")),
                            "joined" => get(side, "joined", false) === true, "trust" => get(side, "trust", false) === true)
end

# What this hub keeps of notebook `nb`'s room for its person, beside the notebook: `joined`, `trust`.
_collab_side(nb) = (d = SlateHistory.read_side(nbdoc(nb), "collab"); d isa AbstractDict ? Dict{String,Any}(d) : Dict{String,Any}())
_collab_side!(nb; kw...) = SlateHistory.write_side!(nbdoc(nb), "collab", merge(_collab_side(nb), Dict{String,Any}(String(k) => v for (k, v) in kw)))

"Notebook `nb` was shared into `project`'s room at knowledge base `kb` from this hub: its file says so, and its person keeps it shared."
function collab_shared!(nb, kb::AbstractString, project::AbstractString)
    lock(nb.lock) do
        if get(nb.report.meta, "collab_kb", "") != kb || get(nb.report.meta, "collab_project", "") != project
            nb.report.meta["collab_kb"], nb.report.meta["collab_project"] = String(kb), String(project)
            _persist!(nb; label = "shared with $project")
        end
    end
    _collab_side!(nb; joined = true)
    return nothing
end

"This hub's person left notebook `nb`'s room: it no longer goes back in when opened. Its file still says which room it is."
collab_left!(nb) = (_collab_side!(nb; joined = false); nothing)

"""
    collab_trusts(nb) -> Bool
    collab_trust!(nb, on) -> Bool

Whether this hub's person runs code others in notebook `nb`'s room write like their own: not held
(see [`held_cells`](@ref)), but waiting for a run as an edit of theirs would. Kept on this hub, for this
notebook alone. Turned on, what is held now is let go and run (as *Run them all*); turned off, the
room's changes are held again from then on.
"""
collab_trusts(nb) = get(_collab_side(nb), "trust", false) === true
function collab_trust!(nb, on::Bool)
    _collab_side!(nb; trust = on)
    on && collab_run_held!(nb)
    return on
end

"""
    collab_members(nb) -> Dict
    collab_members!(nb, members) -> Dict

Who notebook `nb`'s room is shared with, as its knowledge base says (`owner`, `members`, `everyone`,
`may_change`); and sharing it with `members` (account ids, empty for everyone in the project).
The room is the one its file names (`collab_kb`, `collab_project`).
"""
function collab_members(nb)
    kb, project = String(get(nb.report.meta, "collab_kb", "")), String(get(nb.report.meta, "collab_project", ""))
    (isempty(kb) || isempty(project)) && return Dict{String,Any}("error" => "This notebook is shared in no room")
    r = _kb_get(kb, "/api/projects/" * HTTP.escapeuri(project) * "/collab/members?document=" * HTTP.escapeuri(_ensure_docid!(nb)))
    return r isa AbstractDict ? r : Dict{String,Any}("error" => r.error)
end
function collab_members!(nb, members)
    kb, project = String(get(nb.report.meta, "collab_kb", "")), String(get(nb.report.meta, "collab_project", ""))
    (isempty(kb) || isempty(project)) && return Dict{String,Any}("error" => "This notebook is shared in no room")
    r = _kb_post(kb, "/api/projects/" * HTTP.escapeuri(project) * "/collab/members",
                 Dict("document" => _ensure_docid!(nb), "members" => Int[Int(m) for m in members]))
    return r isa AbstractDict ? r : Dict{String,Any}("error" => r.error)
end

"Send `bytes`, an image (`type`) of notebook `nb`'s latest figure, to its knowledge base for its card."
collab_push_shot(nb, bytes::AbstractVector{UInt8}, type::AbstractString) =
    (r = _room_kb_post(nb, "/collab/shot?document=" * HTTP.escapeuri(_ensure_docid!(nb)), bytes, type); (; r.ok, r.status))

# ── This hub's knowledge bases ───────────────────────────────────────────────────────────────────
# The knowledge bases this hub's person belongs to, kept with the hub's settings (slate.json, by the
# hook KaimonSlate installs) so no notebook has to name one. Each is signed in to by OAuth, as a
# bibliography's site is (bib_remote.jl), and its tokens stay with the hub's secrets. Optional: with
# none, writing together is set up from a notebook's panel as before.

"Reading and saving the list: `(; get, set)`, installed from slate.json; `nothing` keeps it in memory."
const _KBS_PERSIST = Ref{Any}(nothing)
const _KBS_MEM = String[]
const _KBS_LOCK = ReentrantLock()

"The knowledge bases this hub's person has added, by address (scheme and host), in the order added."
knowledge_bases() = lock(_KBS_LOCK) do
    h = _KBS_PERSIST[]
    String[String(x) for x in (h === nothing ? _KBS_MEM : h.get())]
end

function _kbs_save!(list::Vector{String})
    lock(_KBS_LOCK) do
        h = _KBS_PERSIST[]
        h === nothing ? (empty!(_KBS_MEM); append!(_KBS_MEM, list)) : h.set(list)
    end
    return list
end

"Add knowledge base `url` (any address on its site; its scheme and host are kept). Returns the list."
function kb_add!(url::AbstractString)
    origin = _bib_origin(String(strip(url)))
    isempty(origin) && error("A knowledge base's address starts with http:// or https://")
    list = knowledge_bases()
    origin in list || push!(list, origin)
    return _kbs_save!(list)
end

"Take knowledge base `url` off the list, and forget the hub's sign-in there. Returns the list."
function kb_remove!(url::AbstractString)
    origin = _bib_origin(String(strip(url)))
    _bib_oauth_save!(origin, nothing)
    publish_secret_set!(bib_token_ref(origin), "")
    return _kbs_save!(filter(!=(origin), knowledge_bases()))
end

"""
    kbs_status() -> Vector{Dict}

Each of this hub's knowledge bases as its person stands there: its `url`, whether the hub is
`signed_in`, and, when it is, the `name` the knowledge base knows them by (or why it did not say).
"""
function kbs_status()
    out = Dict{String,Any}[]
    for origin in knowledge_bases()
        token = try bib_access_token(origin) catch; "" end
        d = Dict{String,Any}("url" => origin, "signed_in" => !isempty(token), "name" => "", "error" => "")
        if !isempty(token)
            r = try _BIB_GET[](origin * "/api/me", ["Accept" => "application/json", "Authorization" => "Bearer " * token]) catch e; e end
            if r isa HTTP.Response && r.status == 200
                me = try JSON.parse(String(r.body)) catch; Dict() end
                d["name"] = String(string(get(me, "name", "")))
            elseif r isa HTTP.Response && r.status == 401
                d["signed_in"] = false                                    # the site no longer takes it
            else
                d["error"] = r isa HTTP.Response ? "it answered $(r.status)" : "it did not answer"
            end
        end
        push!(out, d)
    end
    return out
end

# What a signed-in knowledge base says at `path`, as parsed JSON, or `(; error)`.
function _kb_get(origin::AbstractString, path::AbstractString)
    token = try bib_access_token(origin) catch; "" end
    isempty(token) && return (; error = "Not signed in to $origin")
    r = try _BIB_GET[](origin * path, ["Accept" => "application/json", "Authorization" => "Bearer " * token]) catch e
        return (; error = "$origin did not answer")
    end
    r.status == 200 || return (; error = "$origin answered $(r.status)")
    return try JSON.parse(String(r.body)) catch; (; error = "$origin answered something other than JSON") end
end

"The address of the git repository notebook `nb`'s folder is a clone of (its `origin`), or `\"\"`."
function notebook_remote(nb)
    dir = dirname(abspath(String(nb.path)))
    return try strip(read(pipeline(`git -C $dir remote get-url origin`; stderr = devnull), String)) catch; "" end
end

"""
    collab_projects_here(nb) -> Dict

The projects notebook `nb` could be shared with, at each knowledge base this hub is signed in to:
`remote`, the notebook folder's repository, and `kbs`, each `url` with its `projects` (those whose
codebase is that repository first, see the knowledge base's `/api/collab/projects`) or an `error`.
"""
collab_projects_here(nb) = kbs_projects(notebook_remote(nb))

"The projects this hub's person writes notebooks in, at each knowledge base it is signed in to, those whose codebase is repository `remote` first (see [`collab_projects_here`](@ref))."
function kbs_projects(remote::AbstractString = "")
    q = isempty(remote) ? "" : "?remote=" * HTTP.escapeuri(remote)
    kbs = Dict{String,Any}[]
    for k in kbs_status()
        k["signed_in"] === true || continue
        r = _kb_get(k["url"], "/api/collab/projects" * q)
        push!(kbs, Dict{String,Any}("url" => k["url"], "name" => k["name"],
                                    "projects" => r isa AbstractDict ? get(r, "projects", Any[]) : Any[],
                                    "error" => r isa AbstractDict ? "" : r.error))
    end
    return Dict{String,Any}("remote" => remote, "kbs" => kbs)
end

"""
    kbs_working(; cards = false) -> Vector{Dict}

How many people are at work on notebooks of their projects, at each knowledge base this hub is
signed in to, as its Working now page shows them: `url`, `people`, `notebooks`, and `page`, the page;
with `cards`, the notebooks' `cards` as the knowledge base gives them.
"""
function kbs_working(; cards::Bool = false)
    out = Dict{String,Any}[]
    for k in kbs_status()
        k["signed_in"] === true || continue
        r = _kb_get(k["url"], "/api/collab/working")
        cs = r isa AbstractDict ? get(r, "cards", Any[]) : Any[]
        people = sum((length(get(c, "people", Any[])) + Int(get(c, "others", 0)) for c in cs); init = 0)
        d = Dict{String,Any}("url" => k["url"], "people" => people, "notebooks" => length(cs), "page" => k["url"] * "/working")
        cards && (d["cards"] = cs)
        push!(out, d)
    end
    return out
end

# What a signed-in knowledge base answers to a POST of `body` at `path`, as parsed JSON, or `(; error)`.
function _kb_post(origin::AbstractString, path::AbstractString, body)
    token = try bib_access_token(origin) catch; "" end
    isempty(token) && return (; error = "Not signed in to $origin")
    r = try _BIB_POST[](origin * path, ["Content-Type" => "application/json", "Accept" => "application/json", "X-Zemi" => "1",
                                        "Authorization" => "Bearer " * token], JSON.json(body)) catch
        return (; error = "$origin did not answer")
    end
    d = try JSON.parse(String(r.body)) catch; Dict{String,Any}() end
    r.status == 200 || return (; error = string(get(d, "error", "$origin answered $(r.status)")))
    return d
end

"""
    kb_knock(kb, project, document) -> Dict

Ask the people in `document`'s room of `project`, at knowledge base `kb`, to let this hub's person
join: `id`, to ask after the answer with [`kb_knock_answer`](@ref), or `error`.
"""
function kb_knock(kb::AbstractString, project::AbstractString, document::AbstractString)
    origin = _bib_origin(String(kb))
    origin in knowledge_bases() || return Dict("error" => "Not one of this hub's knowledge bases")
    r = _kb_post(origin, "/api/projects/" * HTTP.escapeuri(uppercase(strip(project))) * "/collab/knock", Dict("document" => document))
    return r isa AbstractDict ? Dict("id" => string(get(r, "id", ""))) : Dict("error" => r.error)
end

"The answer to ask `id` at knowledge base `kb`: `waiting`, `yes`, `no` or `gone`."
function kb_knock_answer(kb::AbstractString, id::AbstractString)
    origin = _bib_origin(String(kb))
    origin in knowledge_bases() || return "gone"
    r = _kb_get(origin, "/api/collab/knock/" * HTTP.escapeuri(id))
    return r isa AbstractDict ? string(get(r, "answer", "gone")) : "gone"
end
