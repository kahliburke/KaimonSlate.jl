# ── A room notebook's repository ─────────────────────────────────────────────────────────────────
# A notebook in a git repository tells its room which one (`notebook_source`): the repository's address,
# the commit its hub has checked out, the notebook's path there, and the names of the files that hub
# changed without committing. A hub that joined the room clones that repository with its person's own
# access, checks the commit out beside its other joined copies and runs the notebook there, in its
# project (`collab_follow_source!`). Only what the repository's remote has comes along: a commit not
# pushed, a change not committed and a package developed from outside the repository are named, and
# stay behind.
#
# The copy's environment is set up when its person launches it: a copy joined, or given a new
# environment by the room, waits inactive until then, since installing a project can run its code.

import SHA

# An address another machine can fetch from: http(s), ssh or git, or `user@host:path`.
const _PUBLISHED_REMOTE = r"^(?:(?:https?|ssh|git)://[^\s/]+/\S+|[A-Za-z0-9._-]+@[A-Za-z0-9.-]+:\S+)$"

_repo_relpath(p) = p isa AbstractString && 0 < length(p) <= 300 && !startswith(p, "/") &&
                   !occursin(r"[\\\x00-\x1f]", p) && !any(==(".."), split(p, '/'))

# git in `dir`, never asking for a password (a repository its person cannot reach fails instead).
function _git(dir::AbstractString, args::AbstractString...)
    Sys.which("git") === nothing && return (; ok = false, out = "", err = "git is not installed")
    env = ["GIT_TERMINAL_PROMPT" => "0"]
    haskey(ENV, "GIT_SSH_COMMAND") || push!(env, "GIT_SSH_COMMAND" => "ssh -o BatchMode=yes")
    out, err = IOBuffer(), IOBuffer()
    ok = try
        success(pipeline(addenv(`git -C $dir $(collect(args))`, env...); stdout = out, stderr = err))
    catch e
        print(err, sprint(showerror, e)); false
    end
    return (; ok, out = String(take!(out)), err = String(take!(err)))
end

_git_says(r) = (l = split(strip(r.err), '\n'); isempty(l) ? "" : String(strip(last(l))))

# A repository's address as others see it: no user name or password an https address may carry.
_public_remote(u::AbstractString) = String(replace(strip(u), r"^(https?://)[^@/\s]+@"i => s"\1"))

# What `git status` lists of the work tree at `root`, apart from `skip`: changed tracked files and new ones.
function _git_changed(root::AbstractString; skip = ())
    out = String[]
    for e in split(_git(root, "status", "--porcelain", "-z", "--untracked-files=normal").out, '\0'; keepempty = false)
        (length(e) > 3 && e[3] == ' ') || continue          # a rename's old path follows its entry, unprefixed
        p = String(e[4:end])
        p in skip || push!(out, p)
    end
    return out
end

"""
    notebook_source(path) -> Union{Dict,Nothing}

The repository the notebook at `path` is in, as its room is told of it: `remote` (its `origin`, an
address another machine can fetch from), `commit` (the one checked out), `path` (the notebook's, in
the repository) and `changed` (up to 20 files changed and not committed, apart from the notebook,
by name). `nothing` outside a repository with such an `origin`.
"""
function notebook_source(path::AbstractString)
    file = abspath(String(path))
    top = _git(dirname(file), "rev-parse", "--show-toplevel")
    top.ok || return nothing
    root = String(strip(top.out))
    remote = _public_remote(_git(root, "config", "--get", "remote.origin.url").out)
    occursin(_PUBLISHED_REMOTE, remote) || return nothing
    head = _git(root, "rev-parse", "HEAD")
    head.ok || return nothing
    rel = replace(relpath(try realpath(file) catch; file end, realpath(root)), '\\' => '/')
    changed = _git_changed(root; skip = (rel,))
    return Dict{String,Any}("remote" => remote, "commit" => String(strip(head.out)), "path" => rel,
                            "changed" => changed[1:min(end, 20)])
end

"""
    collab_card_source(nb) -> Union{Dict,Nothing}

The source notebook `nb`'s card gives its room: its repository (see [`notebook_source`](@ref)) when
that differs from what this hub last gave the room or took from it, else `nothing` and the room keeps
the one it has. So the room follows the hub that moved last, and a hub left behind does not take it
back. Recorded as given by [`collab_source_given!`](@ref), once the room has it.
"""
function collab_card_source(nb)
    s = notebook_source(nb.path)
    (s === nothing || get(_collab_side(nb), "source", nothing) == s) && return nothing
    return s
end

"The room now has `s` from notebook `nb`'s hub (or `nothing`, nothing new)."
collab_source_given!(nb, s) = (s === nothing || _collab_side!(nb; source = s); nothing)

# ── Following the room's repository, in a joined copy ────────────────────────────────────────────

"Whether the file at `path` is a copy this hub joined from a room: one under [`collab_join_root`](@ref)."
function collab_joined_path(path::AbstractString)
    d, root = normpath(abspath(String(path))), rstrip(normpath(abspath(collab_join_root())), '/')
    return startswith(d, root * "/")
end
collab_joined_copy(nb) = collab_joined_path(nb.path)

"Where this hub checks out the repository of the notebook `document` of `project` it joined."
collab_checkout_dir(project::AbstractString, document::AbstractString) = joinpath(collab_join_dir(project), String(document))

# What this hub keeps of a checkout it made for a room's notebook, in the checkout's git folder, so a
# copy joined again opens where the last one was: `remote`, `commit`, `path`.
_checkout_record_file(dir) = joinpath(dir, ".git", "slate-room.json")
_checkout_record(dir) = (f = _checkout_record_file(dir); isfile(f) ? (try JSON.parse(read(f, String)) catch; Dict{String,Any}() end) : Dict{String,Any}())

# What each joined copy's page shows of its repository: `remote`, `commit`, `notes`.
const _FOLLOWING = Dict{String,Dict{String,Any}}()
const _FOLLOW_LOCKS = Dict{String,ReentrantLock}()
const _FOLLOWING_LOCK = ReentrantLock()

"""
    collab_source_state(nb) -> Dict

What joined copy `nb` follows of its room's repository, for its page: `joined` (whether it is a joined
copy), `remote` and `commit` checked out (empty before any), `notes`, what it could not bring.
"""
collab_source_state(nb) = lock(_FOLLOWING_LOCK) do
    merge(Dict{String,Any}("joined" => collab_joined_copy(nb), "remote" => "", "commit" => "", "notes" => String[]),
          get(_FOLLOWING, nb.id, Dict{String,Any}()))
end

_following!(nb; kw...) = lock(_FOLLOWING_LOCK) do
    d = get!(Dict{String,Any}, _FOLLOWING, nb.id)
    for (k, v) in kw; d[String(k)] = v; end
    d
end

_short(c) = first(String(c), 7)

"""
    collab_follow_source!(nb, source; hub = nothing) -> Symbol

Bring joined copy `nb` to `source`, its room's repository (see [`notebook_source`](@ref)): clone it
(beside the copy, see [`collab_checkout_dir`](@ref)) or fetch the commit, check that out, and serve
the notebook from its path there, its cells as they are. Changes of its person's in the checkout,
or a commit of theirs, keep it where it is. A change to its environment (the first checkout, a
different `Project.toml` or manifest) stops a running copy until its person launches it again.
Returns what it did: `:none` (not a joined copy, no source, or busy), `:current`, `:moved`, `:kept`
(its person's changes hold it) or `:failed`; what it could not bring is in [`collab_source_state`](@ref).
"""
function collab_follow_source!(nb, source; hub = nothing)
    (source isa AbstractDict && collab_joined_copy(nb)) || return :none
    remote, commit, rel = String(get(source, "remote", "")), lowercase(String(get(source, "commit", ""))), String(get(source, "path", ""))
    (occursin(_PUBLISHED_REMOTE, remote) && occursin(r"^(?:[0-9a-f]{40}|[0-9a-f]{64})$", commit) && _repo_relpath(rel)) || return :none
    lk = lock(() -> get!(ReentrantLock, _FOLLOW_LOCKS, nb.id), _FOLLOWING_LOCK)
    trylock(lk) || return :none
    try
        return _follow_source!(nb, remote, commit, rel, source; hub)
    finally
        unlock(lk)
    end
end

function _follow_source!(nb, remote, commit, rel, source; hub)
    project, docid = String(get(nb.report.meta, "collab_project", "")), String(get(nb.report.meta, "docid", ""))
    (isempty(project) || isempty(docid)) && return :none
    dir = collab_checkout_dir(project, docid)
    theirs = String[String(x) for x in get(source, "changed", Any[]) if x isa AbstractString]
    notes = String[]
    isempty(theirs) || push!(notes, "Changed on the hub this came from and not committed, so not here: " * join(theirs, ", "))
    done(what) = (_following!(nb; notes = vcat(notes, _outside_sources(dir, rel))); what)
    fail(msg) = (push!(notes, msg); done(:failed))
    mine = abspath(String(nb.path))
    if !isdir(joinpath(dir, ".git"))
        isdir(dir) && !isempty(readdir(dir)) && return fail("$(dir) is in the way of the repository's checkout")
        mkpath(dirname(dir))
        c = _git(dirname(dir), "clone", "--no-checkout", "--quiet", remote, dir)
        c.ok || (rm(dir; recursive = true, force = true); return fail("Could not clone $remote: " * _git_says(c)))
    else
        have = _public_remote(_git(dir, "config", "--get", "remote.origin.url").out)
        have == remote || return fail("This copy's checkout is of $have, and its room's notebook is now in $remote")
    end
    rec = _checkout_record(dir)
    head = _git(dir, "rev-parse", "--verify", "--quiet", "HEAD")
    at = head.ok ? String(strip(head.out)) : ""
    target = normpath(joinpath(dir, rel))
    here = startswith(mine, rstrip(dir, '/') * "/") ? replace(relpath(mine, dir), '\\' => '/') : ""
    # A clone not yet checked out (no record of this hub's) has nothing of its person's in it.
    if !isempty(rec) && !isempty(at)
        # Its person's own work in the checkout holds it: changes, or a commit of theirs.
        own = _git_changed(dir; skip = filter(!isempty, (here, rel)))
        followed = String(get(rec, "commit", ""))
        if !isempty(own)
            _following!(nb; remote, commit = at)
            at == commit && return done(:current)
            push!(notes, "Your changes here keep this copy at $(_short(at)), and the room's notebook is at $(_short(commit)): " * join(first(own, 5), ", "))
            return done(:kept)
        elseif !isempty(followed) && at != followed
            _following!(nb; remote, commit = at)
            at == commit || push!(notes, "Your commit $(_short(at)) keeps this copy there, and the room's notebook is at $(_short(commit))")
            return done(at == commit ? :current : :kept)
        elseif at == commit && here == rel
            _following!(nb; remote, commit = at)
            return done(:current)
        end
    end
    # The commit, fetched if this clone does not have it: only what the repository's remote has.
    has(c) = _git(dir, "cat-file", "-e", c * "^{commit}").ok
    has(commit) || _git(dir, "fetch", "--quiet", "origin", commit).ok || _git(dir, "fetch", "--quiet", "origin").ok
    has(commit) || return fail("$remote does not have commit $(_short(commit)) yet: the hub this came from has not pushed it")
    envbefore = (isempty(rec) || isempty(at)) ? "" : _env_digest(dir, at, rel)
    text = isfile(mine) ? read(mine, String) : ""
    co = _git(dir, "checkout", "--quiet", "--force", "--detach", commit)
    co.ok || return fail("Could not check out $(_short(commit)): " * _git_says(co))
    # The notebook's cells are the room's, as this copy has them, at its path in the checkout.
    mkpath(dirname(target))
    write(target, text)
    write(_checkout_record_file(dir), JSON.json(Dict("remote" => remote, "commit" => commit, "path" => rel)))
    moved = target != mine
    if moved
        lock(nb.lock) do
            nb.path = target
        end
        try SlateHistory.rehome_path!(nbdoc(nb), mine, target) catch e
            @warn "slate collab: could not move the notebook's history with it" exception = e
        end
        collab_joined_path(mine) && !startswith(mine, rstrip(dir, '/') * "/") && rm(mine; force = true)
        hub === nothing || _persist_registry!(hub)
    end
    _following!(nb; remote, commit)
    # What this hub would say of its checkout now is the room's, not news to give back.
    collab_source_given!(nb, notebook_source(target))
    (moved || envbefore != _env_digest(dir, commit, rel)) && _await_launch!(nb)
    return done(:moved)
end

# The project files of the notebook at `rel` in the checkout at `dir`, at `commit`, as one digest.
function _env_digest(dir, commit, rel)
    ctx = SHA.SHA1_CTX()
    parts = split(rel, '/')
    for i in length(parts)-1:-1:0, f in ("Project.toml", "JuliaProject.toml", "Manifest.toml", "JuliaManifest.toml")
        p = join(vcat(parts[1:i], f), '/')
        r = _git(dir, "show", "$commit:$p")
        r.ok && SHA.update!(ctx, codeunits(p * "\0" * r.out))
    end
    return bytes2hex(SHA.digest!(ctx))
end

# Packages the checkout's project develops from a path outside the repository: named, since they are not here.
function _outside_sources(dir, rel)
    proj = notebook_project(joinpath(dir, rel))
    proj === nothing && return String[]
    notes = String[]
    t = try ReportEngine._toml(proj) catch; Dict{String,Any}() end
    root = rstrip(normpath(abspath(dir)), '/') * "/"
    for (name, s) in get(t, "sources", Dict{String,Any}())
        (s isa AbstractDict && haskey(s, "path")) || continue
        p = normpath(joinpath(dirname(proj), String(s["path"])))
        startswith(rstrip(p, '/') * "/", root) || push!(notes, "Its project develops $name from $(s["path"]), outside the repository, so it is not here")
    end
    return notes
end

# Stop joined copy `nb`'s worker, if it has one, until its person launches it again: its environment changed.
function _await_launch!(nb)
    get(nb.report.meta, "inactive", false) === true && return nothing
    _settle_boot!(nb)
    _interrupt_inflight!(nb)
    try ReportEngine.shutdown!(nb.kernel) catch; end
    with_report(nb) do report
        nb.kernel = PendingKernel()
        _drop_runs!(nb)
        ReportEngine.reset_all!(report)
        delete!(report.meta, "hydrating"); delete!(report.meta, "hydratingKind"); delete!(report.meta, "hydrate_error")
        report.meta["inactive"] = true
        nb.version += 1
    end
    try _broadcast(nb, string(nb.version)) catch; end
    return nothing
end

"""
    ready_joined_env!(project_dir; online) -> Bool

Install the environment of a joined copy's project at `project_dir`, once for each version of its
project and manifest files (recorded in its checkout's git folder). Called as its worker starts, which
its person asked for by launching it. Returns whether it is ready.
"""
function ready_joined_env!(project_dir::AbstractString; online = nothing)
    gd = _git(project_dir, "rev-parse", "--absolute-git-dir")
    gd.ok || return false
    ctx = SHA.SHA1_CTX()
    for f in ("Project.toml", "JuliaProject.toml", "Manifest.toml", "JuliaManifest.toml")
        p = joinpath(project_dir, f)
        isfile(p) && SHA.update!(ctx, codeunits(f * "\0" * read(p, String)))
    end
    key = bytes2hex(SHA.digest!(ctx))
    stamp = joinpath(strip(gd.out), "slate-env-" * bytes2hex(SHA.sha1(abspath(project_dir)))[1:12])
    (isfile(stamp) && read(stamp, String) == key) && return true
    ok = _instantiate_env!(project_dir; online)
    ok && write(stamp, key)
    return ok
end
