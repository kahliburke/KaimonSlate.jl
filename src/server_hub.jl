# Part of the NotebookServer submodule — included by server.jl (which holds the module
# header: imports/exports, the LiveNotebook struct). Names here resolve in NotebookServer.

# ── Hub: one server, one port, many notebooks ────────────────────────────────
#
# Notebooks live in a registry keyed by a unique hub `id`. Routes are
# notebook-scoped (`/n/<id>` SPA, `/api/<id>/…`, `/api/<id>/events` SSE); `/` is
# an index/switcher page. One HTTP 2.0 server replaces the old one-port-per-file.
mutable struct Hub
    notebooks::Dict{String,LiveNotebook}
    server::Any
    host::String
    port::Int
    lock::ReentrantLock
    # App mode (see server_app.jl): this hub serves its notebooks as finished applications and
    # refuses the authoring API. A property of the PROCESS, so one flag covers every route —
    # including the SSE/WebSocket branches that never reach the router.
    app::Bool
    # Workbook mode (see server_app.jl): app mode, plus the reader may rewrite and run the cells the
    # DOCUMENT marks `editable` — a course notebook whose exercises the student fills in. Also a
    # process property, for the same reason `app` is: the capability comes from how the hub was
    # started, and the document can only narrow it. Meaningless without `app`.
    workbook::Bool
    # Presentation defaults for an app's visitors: theme, page/figure width, scroll-zoom feel.
    # Reader preferences live in localStorage, which is per-browser — so an app deployed with a
    # light theme would still open midnight-dark for everyone who hadn't already changed it. These
    # are what a visitor gets BEFORE they express a preference; their own choice still wins.
    appdefaults::Dict{String,Any}
end
Hub(notebooks, server, host, port, lock) =
    Hub(notebooks, server, host, port, lock, false, false, Dict{String,Any}())

# The URL to SHOW someone, which is not the address we BIND. `0.0.0.0` (and `::`) mean "every
# interface" to a listener and are not destinations at all: they name no host to connect to. Chrome
# papers over that by rewriting them to loopback, Safari does not — it navigates nowhere and leaves a
# blank tab, so an app served on the default `--host 0.0.0.0` looked broken in one browser and fine in
# another, from the very URL its own launcher printed. Bind wide, advertise loopback.
_display_host(h::AbstractString) =
    h in ("0.0.0.0", "*", "") ? "127.0.0.1" : h in ("::", "[::]", "::0") ? "[::1]" : h
_hub_url(h::Hub) = "http://$(_display_host(h.host)):$(h.port)"
_esc(s) = replace(String(s), '&' => "&amp;", '<' => "&lt;", '>' => "&gt;", '"' => "&quot;")

# A unique id from the filename (deduped against the registry).
function _unique_id(h::Hub, path::AbstractString)
    base = replace(splitext(basename(path))[1], r"[^A-Za-z0-9]" => "_")
    isempty(base) && (base = "nb")
    id = base; i = 1
    while haskey(h.notebooks, id); i += 1; id = "$(base)_$i"; end
    return id
end

# Snapshot the registry under h.lock, then read each notebook's cells under ITS OWN nb.lock — the
# runner mutates `report.cells` (a Vector) under nb.lock on another thread, so counting over it while
# only holding h.lock would race that mutation (a torn read, or an error mid-iteration). Never takes
# nb.lock WHILE h.lock is held (h.lock is released first), preserving the h.lock→(no nb.lock) ordering.
#
# A notebook whose lock stays held gets a "busy" row without cell counts rather than stalling
# the whole index behind it.
function _notebooks_json(h::Hub)
    nbs = lock(h.lock) do; collect(values(h.notebooks)); end
    rows = map(nbs) do nb
        row = try_with_report(nb) do report
            cs = report.cells
            Dict{String, Any}("title" => report.title,
                 "cells" => length(cs),
                 "code" => count(c -> evaluates(c.kind), cs),
                 "md" => count(c -> is_prose(c.kind), cs),
                 "errors" => count(c -> c.state == ERRORED, cs),
                 "stale" => count(c -> c.state == STALE, cs),
                 "running" => count(is_running, cs),
                 "binds" => sum(c -> length(c.binds), cs; init = 0),
                 "compute_ms" => sum(c -> c.output === nothing ? 0.0 : c.output.duration_ms, cs; init = 0.0))
        end
        row === nothing && (row = Dict{String, Any}("title" => nb.id, "busy" => true))
        merge!(row, Dict{String, Any}("id" => nb.id, "path" => abspath(nb.path),
             "mtime" => _file_mtime(nb.path),
             "worker" => _worker_label(nb), "port" => _worker_port(nb),
             "runLocation" => _worker_location(nb)))
    end
    # Most-recently-edited first (the dict's iteration order is otherwise arbitrary).
    sort!(rows; by = d -> d["mtime"], rev = true)
    return rows
end

# A short "worker :port" tag for the index, when a notebook runs on a gate worker.
_worker_label(nb::LiveNotebook) =
    nb.kernel isa GateKernel && nb.kernel.port != 0 ? " · worker&nbsp;:$(nb.kernel.port)" : ""

# The gate worker's port (0 / nothing when in-process) — for the index card's running dot.
_worker_port(nb::LiveNotebook) =
    nb.kernel isa GateKernel && nb.kernel.port != 0 ? nb.kernel.port : nothing

# Where this notebook's worker actually runs — "" (local) or the ssh host — for the index card badge.
_worker_location(nb::LiveNotebook) =
    (nb.kernel isa GateKernel && nb.kernel.target isa ReportEngine.RemoteTarget) ? nb.kernel.target.ssh_host : ""

# File mtime as unix seconds (the index renders it as relative "edited Nm ago"); 0 if absent.
_file_mtime(path::AbstractString) = try; round(Int, mtime(abspath(path))); catch; 0; end


# `frame-ancestors 'none'` / X-Frame-Options: DENY — the notebook UI must never be framed by another
# page (clickjacking: the origin guard allows same-origin clicks, so a redressed frame could drive it).
# A stricter CSP is deliberately NOT set: cell output is allowed to render arbitrary HTML/JS by design.
const _FRAME_GUARD = ["X-Frame-Options" => "DENY", "Content-Security-Policy" => "frame-ancestors 'none'"]
_html(body) = HTTP.Response(200, ["Content-Type" => "text/html", "Cache-Control" => "no-store", _FRAME_GUARD...],
                            _vendor_versioned(body))
_asset(body, ctype) = HTTP.Response(200, ["Content-Type" => ctype, "Cache-Control" => "no-store", _FRAME_GUARD...], body)

# ── Persisted open-notebook registry (survive a server restart) ───────────────
# The in-memory hub registry is empty after a restart, so a browser polling
# /api/<id>/… gets a 404 and can't reconnect (and the watcher/worker are gone).
# We persist {id => abspath} to a small per-port file on every open/close, and
# LAZILY re-open a notebook the first time a request arrives for a known-but-
# unloaded id — under its ORIGINAL id, so the browser's existing /n/<id> URL
# resolves again and it resyncs automatically (no page reload, edits preserved).
const _REOPEN_LOCK = ReentrantLock()
_registry_file(h::Hub) = joinpath(_VENDOR_CACHE, "open-notebooks-$(h.port).json")

# Snapshot the current registry to disk. Reentrant-lock safe (callers may already hold h.lock).
function _persist_registry!(h::Hub)
    data = lock(h.lock) do
        Dict{String,String}(id => abspath(nb.path) for (id, nb) in h.notebooks)
    end
    try
        f = _registry_file(h); mkpath(dirname(f)); write(f, JSON.json(data))
    catch
    end
    return nothing
end

# Re-register a notebook by its persisted id after a restart. Returns the (re)loaded
# LiveNotebook, or nothing if the id isn't persisted / its file is gone. Serialized via
# _REOPEN_LOCK with a double-check, so concurrent probes (poll + SSE) can't double-load;
# the heavy load happens OUTSIDE h.lock so it doesn't block every other request.
function _reopen_persisted!(h::Hub, id::AbstractString)
    cur = lock(h.lock) do; get(h.notebooks, id, nothing); end
    cur === nothing || return cur
    path = try
        get(JSON.parsefile(_registry_file(h)), id, nothing)
    catch
        nothing
    end
    (path isa AbstractString && isfile(path)) || return nothing
    return lock(_REOPEN_LOCK) do
        again = lock(h.lock) do; get(h.notebooks, id, nothing); end
        again === nothing || return again
        nb = try
            load_notebook(abspath(path); id = id)
        catch err
            # A notebook to update to the current format waits for its page to ask (a 404 here sends
            # the page to reopen it by path, which is refused with the question).
            err isa NotebookNeedsUpdate && return nothing
            @warn "Kaimon Slate: failed to re-open notebook after restart" id path exception = err
            return nothing
        end
        lock(h.lock) do; h.notebooks[id] = nb; end
        _start_watcher!(nb)
        _persist_registry!(h)
        @info "Kaimon Slate: re-opened notebook after restart" id path
        return nb
    end
end

# Run `f(nb)` for the notebook named by the request's `id` path param. If the id isn't
# loaded (e.g. the server restarted), try to re-open it from the persisted registry first.
function _withnb(h::Hub, req, f)
    id = HTTP.getparam(req, "id")
    nb = lock(h.lock) do; get(h.notebooks, id, nothing); end
    nb === nothing && (nb = _reopen_persisted!(h, id))
    nb === nothing && return HTTP.Response(404, "no such notebook: $id")
    try
        return f(nb)
    catch e
        # A handler that throws used to surface as a BARE 500 with nothing logged. The extension log
        # keeps only the FIRST LINE of an @error message (and not its `exception=` kwarg), so flatten
        # the error + backtrace to ONE line. Server-side only — the browser gets a GENERIC 500 (no leak).
        detail = replace(sprint(showerror, e, catch_backtrace()), r"\s*\n\s*" => " ⏎ ")
        @error "Kaimon Slate: request handler error [$(String(req.method)) $(String(req.target))] nb=$id :: $detail"
        return HTTP.Response(500, "internal error")
    end
end

# Filesystem path completions for the open box. Expands a leading `~`, lists the
# directory implied by the typed prefix, and returns full suggestions that PRESERVE
# the user's `~` (directories suffixed `/`). Dirs and `.jl` files surface first;
# dotfiles are hidden unless the prefix itself starts with a dot.
# Path completions for the open box's file-picker dropdown. Returns `(items, truncated)` —
# the (scrollable) dropdown shows every match in a directory; `limit` is a high guard against
# pathological dirs (node_modules, …), and `truncated` lets the UI say "keep typing to filter"
# rather than silently dropping entries. Directories sort first, then `.jl`, then the rest.
function _path_completions(q::AbstractString; limit::Int = 500)
    s = String(q)
    # Separator conventions differ by OS: accept BOTH `/` and `\` on input (a pasted
    # Windows path arrives with `\`), and echo back completions in whichever separator
    # the user is already typing — falling back to the host's native one.
    nativesep = Sys.iswindows() ? '\\' : '/'
    isempty(s) && (s = "~" * nativesep)
    (s == "~") && return (items = ["~" * nativesep], truncated = false)
    sepi   = findlast(c -> c == '/' || c == '\\', s)
    sep    = sepi === nothing ? nativesep : s[sepi]
    prefix = sepi === nothing ? "" : s[1:sepi]
    leaf   = sepi === nothing ? s : s[nextind(s, sepi):end]
    # `expanduser`/`readdir` can throw on a malformed prefix (e.g. a `~user` that doesn't
    # exist, or a foreign-separator path on this host) — treat any failure as "no matches"
    # so a stray keystroke never 500s the open box.
    base = pwd()
    entries = try
        base = isempty(prefix) ? pwd() : expanduser(prefix)
        isdir(base) || return (items = String[], truncated = false)
        readdir(base)
    catch
        return (items = String[], truncated = false)
    end
    keep = String[]
    for e in entries
        startswith(e, leaf) || continue
        (startswith(e, ".") && !startswith(leaf, ".")) && continue
        full = joinpath(base, e)
        push!(keep, isdir(full) ? string(prefix, e, sep) : string(prefix, e))
    end
    # Compare names without the trailing separator, so a directory precedes its longer namesakes
    # (`a.jl/` before `a.jl-b/`).
    sort!(keep; by = p -> ((endswith(p, '/') || endswith(p, '\\')) ? 0 : (endswith(p, ".jl") ? 1 : 2),
                           lowercase(rstrip(p, ('/', '\\')))))
    return (items = first(keep, limit), truncated = length(keep) > limit)
end

