# ── Self-contained "single-source .jl" export ────────────────────────────────
# Bundle the notebook together with its FULL resolved environment (Project + Manifest), the
# local / path-dependency source (the parent module code), and — when the project is a git
# repo — a shallow git bundle (so an expanded copy can attach to the original remote and
# open PRs with matching SHAs), all into ONE `.jl`. `expand` reinflates it into a project
# tree that instantiates and runs. The heavy bundle lives ONLY in the exported file; the
# working notebook keeps just the lightweight `Slate.env` delta footer.
#
# Footer layout (terminal, like `Slate.env`): an open marker, the gzip'd archive as base64
# wrapped into commented lines, then a close marker. `parse_report` strips any `Slate.*`
# block, so a standalone `.jl` still opens as an ordinary notebook.
import SHA
# Self-contained content hash (this file is also `include`d standalone in tests, where the
# SlateHistory module isn't present — so don't reach into it).
_bundle_sha(s) = bytes2hex(SHA.sha2_256(codeunits(String(s))))

const _BUNDLE_OPEN = "# ╔═╡ Slate.bundle"
const _BUNDLE_CLOSE = "# ╚═╡ Slate.bundle"

# Wrap a base64 payload into a `Slate.*` terminal footer block: an open marker (with a one-line
# description), the payload split into 100-char commented lines, then a close marker. Shared by
# `_bundle_footer` and `_preview_footer` (encode side) so the two layouts can't drift apart.
function _footer_block(open_marker::AbstractString, close_marker::AbstractString, header::AbstractString, b64::AbstractString)
    io = IOBuffer()
    println(io, open_marker, " ", header)
    for i in 1:100:lastindex(b64)
        println(io, "# ", SubString(b64, i, min(i + 99, lastindex(b64))))
    end
    print(io, close_marker)
    return String(take!(io))
end

# Pull a footer's base64 payload out of `text` (between `open_marker`/`close_marker`), or
# `nothing` if the marker isn't present. Shared by `_read_preview` and `_read_bundle_b64`
# (decode side) so the two extraction passes can't drift apart.
function _read_footer_b64(text::AbstractString, open_marker::AbstractString, close_marker::AbstractString)
    lines = split(text, '\n')
    oi = findfirst(l -> startswith(l, open_marker), lines)
    oi === nothing && return nothing
    rest = @view lines[(oi + 1):end]
    ci = findfirst(l -> startswith(l, close_marker), rest)
    body = ci === nothing ? rest : @view rest[1:(ci - 1)]
    return join((startswith(l, "# ") ? SubString(l, 3) : l for l in body))
end

_bundle_footer(b64::AbstractString) = _footer_block(_BUNDLE_OPEN, _BUNDLE_CLOSE,
    "v1 · self-contained env (Project + Manifest + local source). Expand: julia> using KaimonSlate; KaimonSlate.expand(\"this.jl\")", b64)

# ── Frozen render (preview) ───────────────────────────────────────────────────
# A standalone `.jl` optionally embeds the cells' rendered outputs as of export time, so the
# notebook can be shown instantly while its env reconstructs in the background (then swapped for
# live cells). Stored like the bundle: a marked, base64'd (gzip'd) block, terminal so
# `parse_report` strips it. gzip via CodecZlib (in-process; no `gzip` binary / PATH / Windows
# dependency).
const _PREVIEW_OPEN = "# ╔═╡ Slate.preview"
const _PREVIEW_CLOSE = "# ╚═╡ Slate.preview"

# Footer compression: Zstd (better ratio + faster than gzip). The footer container is entirely
# ours — never handed to `tar`/`gzip` — so there's no external-tool compatibility constraint (the
# actual `.tar.gz` downloads and HTTP `gzip` content-encoding elsewhere deliberately stay gzip).
# DECODE auto-detects the codec by magic bytes (zstd `28 b5 2f fd`, gzip `1f 8b`) so every EXISTING
# gzip-footer standalone `.jl` still expands. `_deflate`/`_inflate` are the raw-bytes primitives.
_deflate(data::AbstractVector{UInt8}) = transcode(CodecZstd.ZstdCompressor, Vector{UInt8}(data))
function _inflate(data::AbstractVector{UInt8})
    if length(data) >= 4 && data[1] == 0x28 && data[2] == 0xb5 && data[3] == 0x2f && data[4] == 0xfd
        return transcode(CodecZstd.ZstdDecompressor, Vector{UInt8}(data))
    end
    return transcode(GzipDecompressor, Vector{UInt8}(data))   # legacy gzip footer (or assume it)
end
_zb64(data::AbstractVector{UInt8}) = Base64.base64encode(_deflate(data))
_zb64(data::AbstractString) = _zb64(Vector{UInt8}(data))
_unzb64_bytes(b64::AbstractString) = _inflate(Base64.base64decode(b64))
_unzb64(b64::AbstractString) = String(_unzb64_bytes(b64))

# `cells` is the JSON-able rendered-cells array (`state_json(nb)["cells"]`).
_preview_footer(cells) = _footer_block(_PREVIEW_OPEN, _PREVIEW_CLOSE,
    "v1 · frozen render shown while the live env reconstructs", _zb64(JSON.json(cells)))

# Externalized rendered figures AND `save_asset` specs reference the blob-serving server
# (`/api/<nbid>/blob/<hash>`), which ISN'T there when an exported `.jl` is reopened elsewhere — so the
# frozen preview's images would 404 and its widgets would resolve no data. Re-inline both from the
# durable blob store so the preview TRAVELS with the export: figures as `data:` URIs in the output
# HTML, assets as the `data` field `Slate.asset` prefers over a `url`. Capped: a single asset over
# `_PREVIEW_MAX_ASSET`, or one that would push the running total past `budget`, is left as a URL (it
# recomputes on hydrate rather than bloating the file); gzip-encoded blobs (animation stacks) can't be
# a plain data URI and the live page cannot inflate an inline one, so they're skipped and their heavy
# `animations` manifests dropped from the travelling preview. Mutates + returns `cells`.
const _BLOBURL_RE = r"/api/[^/\"]+/blob/([A-Za-z0-9]+)"
function _inline_preview_blobs!(nbid::AbstractString, cells; budget::Integer = _PREVIEW_MAX_TOTAL)
    total = Ref(0)
    for e in cells
        e isa AbstractDict || continue
        haskey(e, "animations") && (e["animations"] = Any[])   # frame stacks are too heavy to embed
        # An asset spec carries its own `/api/<id>/blob/<sha>` URL, which is as absent on another
        # machine as a figure's. `Slate.asset` prefers an inline `data` over a `url`, so hand it the
        # bytes — otherwise a travelling preview's widgets resolve nothing and draw empty. Same caps as
        # the figures below, and the same skip for a gzip-encoded blob: the LIVE page's `Slate.asset`
        # (core.js) reads `data` straight, and only the static export's shim knows how to inflate it.
        as = get(e, "assets", nothing)
        if as isa AbstractVector
            for a in as
                (a isa AbstractDict && !haskey(a, "data")) || continue
                sha = String(get(a, "sha", ""))
                isempty(sha) && continue
                b = blob_lookup(string(nbid, "/", sha))
                b === nothing && continue
                _, bytes, enc = b
                (isempty(enc) && length(bytes) <= _PREVIEW_MAX_ASSET &&
                 total[] + length(bytes) <= budget) || continue
                total[] += length(bytes)
                a["data"] = Base64.base64encode(bytes)
                delete!(a, "url")                              # `data` wins, and the URL cannot resolve
            end
        end
        out = get(e, "output", nothing)
        (out isa AbstractString && occursin("/blob/", out)) || continue
        e["output"] = replace(out, _BLOBURL_RE => function (s)
            m = match(_BLOBURL_RE, s); h = m.captures[1]
            b = blob_lookup(string(nbid, "/", h))
            b === nothing && return s
            mime, bytes, enc = b
            (isempty(enc) && length(bytes) <= _PREVIEW_MAX_ASSET &&
             total[] + length(bytes) <= budget) || return s
            total[] += length(bytes)
            string("data:", mime, ";base64,", Base64.base64encode(bytes))
        end)
    end
    return cells
end

# Pull the embedded frozen-render cells out of a standalone `.jl` (or `nothing` if absent).
function _read_preview(text::AbstractString)
    b64 = _read_footer_b64(text, _PREVIEW_OPEN, _PREVIEW_CLOSE)
    b64 === nothing && return nothing
    return try; JSON.parse(_unzb64(b64)); catch; nothing; end
end

# ── Precomputed results (memo) ────────────────────────────────────────────────
# A standalone `.jl` can also embed the durable-cache entries for ITS OWN memoizable cells — a
# content-addressed subset of the memo store (MemoStore.pack) — so the expensive cells RESTORE
# instantly on import instead of recomputing, while the preview shows them meanwhile. Never the
# whole shared store: only this notebook's cells, and only up to a chosen size budget (the export
# UI ranks entries by compute-saved-per-byte, JPEG-quality style). Stored like the bundle/preview:
# a marked, base64'd (Zstd) block, terminal so `parse_report` strips it.
const _MEMO_OPEN = "# ╔═╡ Slate.memo"
const _MEMO_CLOSE = "# ╚═╡ Slate.memo"

# `packed` is the raw MemoStore.pack container bytes.
_memo_footer(packed::AbstractVector{UInt8}) = _footer_block(_MEMO_OPEN, _MEMO_CLOSE,
    "v1 · precomputed cell results (this notebook's memo entries) — restore instantly on import",
    _zb64(packed))

# The raw memo container bytes embedded in `text` (decompressed), or `nothing` if absent.
function _read_memo(text::AbstractString)
    b64 = _read_footer_b64(text, _MEMO_OPEN, _MEMO_CLOSE)
    b64 === nothing && return nothing
    return try; _unzb64_bytes(b64); catch; nothing; end
end

# Slate's local memo store root — matches the worker's `_memo_dir()` and remote.jl's
# `_slate_cache_dir()` literally (self-contained: those live in other module scopes).
_memo_root() = joinpath(SlateHome.cache_home(), "memo")

# Copy a directory's contents into `dest`, skipping `.git` (history travels via the git
# bundle, not as loose objects) — keeps the tarball lean and avoids nested-repo confusion.
function _copy_tree!(dest::AbstractString, src::AbstractString)
    mkpath(dest)
    for rel in ReportEngine._files_under(src; descend = r -> basename(r) != ".git")
        to = joinpath(dest, rel)
        mkpath(dirname(to))
        try; cp(joinpath(src, rel), to; force = true, follow_symlinks = true); catch; end
    end
    return dest
end

# Tracked files (relative, forward-slashed) of the git worktree at `dir`, or `nothing` when `dir`
# isn't under git. `git ls-files` gives exactly the source we want to ship: it drops `.git`, every
# `.gitignore`d path (build/output dirs), AND untracked stray files (a large `test.out` sitting in
# the tree) — the working-tree copy of each tracked file, so uncommitted source edits still ride.
function _git_tracked_files(dir::AbstractString)
    Sys.which("git") === nothing && return nothing
    out = try; read(pipeline(`git -C $dir ls-files -z`; stderr = devnull), String); catch; return nothing; end
    files = String[replace(String(f), '\\' => '/') for f in split(out, '\0'; keepempty = false)]
    return isempty(files) ? nothing : files
end

# Vendor a path-dep's SOURCE into `dest` WITHOUT its data/computed bloat. A dev'd package can carry
# huge untracked/ignored artifacts (data/`output/` dirs, a stray `test.out`); copying it
# whole (`_copy_tree!`) ballooned standalone bundles. If the dep is a git worktree, ship
# only its tracked files; otherwise ship just what `using <Pkg>` needs — the `*.toml` metadata plus
# `src`/`ext`/`test` — so a data dir alongside the source can't bloat the bundle.
function _copy_dep_source!(dest::AbstractString, src::AbstractString)
    tracked = _git_tracked_files(src)
    if tracked !== nothing
        for rel in tracked
            s = joinpath(src, rel); isfile(s) || continue
            d = joinpath(dest, rel); mkpath(dirname(d))
            try; cp(s, d; force = true, follow_symlinks = true); catch; end
        end
    else
        for f in readdir(src)                                             # package metadata (Project/Manifest/…)
            endswith(lowercase(f), ".toml") && isfile(joinpath(src, f)) &&
                (mkpath(dest); cp(joinpath(src, f), joinpath(dest, f); force = true))
        end
        for d in ("src", "ext", "test")                                   # the loadable source
            isdir(joinpath(src, d)) && _copy_tree!(joinpath(dest, d), joinpath(src, d))
        end
    end
    return dest
end

# Canonical path (symlinks resolved) so repo-root and project-dir comparisons line up; falls
# back to `abspath` if the path can't be resolved.
_safe_realpath(p::AbstractString) = try realpath(p) catch; abspath(p) end

# The realpath of the git work-tree root containing `dir`, or `nothing` (no git / not a repo).
function _git_toplevel(dir::AbstractString)
    Sys.which("git") === nothing && return nothing
    top = try
        strip(read(pipeline(`git -C $dir rev-parse --show-toplevel`; stderr = devnull), String))
    catch
        return nothing
    end
    (isempty(top) || !isdir(top)) && return nothing
    return realpath(top)
end

# Add a git bundle of `top` (+ its `origin` URL) so an expanded copy can `git clone` it and
# attach to the original remote with MATCHING SHAs (branch & PR off the real history).
# FULL history, straight from the repo — NOT a `--depth=1` clone: a bundle built from a shallow
# clone can't be cloned back (no shallow boundary → "failed to traverse parents" / "remote did
# not send all necessary objects"). `--branches HEAD` carries the branch refs so the expanded
# clone lands on its real branch (e.g. `main`) instead of a detached HEAD. Returns `true` on
# success. (The size cost of full history is the price of a checkout that actually works offline.)
function _git_bundle!(stage::AbstractString, top::AbstractString)
    try
        run(pipeline(`git -C $top bundle create $(joinpath(stage, "repo.gitbundle")) --branches HEAD`;
                     stdout = devnull, stderr = devnull))
        url = try; strip(read(pipeline(`git -C $top remote get-url origin`; stderr = devnull), String)); catch; ""; end
        isempty(url) || write(joinpath(stage, "git-remote.txt"), url)
        return true
    catch
        return false
    end
end

# `src`'s path relative to `top` if it lies within `top` (or IS `top` ⇒ "."), else `nothing`.
function _within(top::AbstractString, src::AbstractString)
    rel = relpath(src, top)
    (rel == "." || !startswith(rel, "..")) ? replace(rel, '\\' => '/') : nothing
end

# Rewrite the staged `Manifest.toml` so each bundled path-dependency points at its in-bundle
# source (a path RELATIVE to the manifest's dir — `local/<name>` for a copied tree) instead of
# the author's original absolute path — otherwise an expanded copy fails to instantiate with
# "Missing source file" on a machine where that absolute path doesn't exist. `targets` maps dep
# name → relative path. Line-oriented so the generated manifest's formatting is preserved untouched.
function _rewrite_manifest_paths!(manifest::AbstractString, targets::AbstractDict)
    isfile(manifest) || return
    lines = readlines(manifest)
    cur = ""
    for (i, l) in pairs(lines)
        m = match(r"^\[\[deps\.(.+)\]\]$", strip(l))
        if m !== nothing
            cur = String(m.captures[1])
        elseif haskey(targets, cur) && occursin(r"^\s*path\s*=", l)
            lines[i] = "path = " * repr(targets[cur])      # forward slash: Julia/TOML-portable
        end
    end
    write(manifest, join(lines, "\n") * "\n")
    return
end

# Point the staged Project.toml's `[sources]` at the same in-bundle copies the Manifest names. Julia
# ≥1.11 reads `[sources]` whenever it resolves, so without an entry a re-resolve on the receiving
# machine (another Julia version, a changed compat) loses the bundled copy and looks the package up in
# a registry, where an unregistered one is not found. An author's own `[sources]` path would point at
# their machine. Only a package the project lists itself may have an entry; a bundled dependency of a
# bundled package is reached through that package. Other entries (a `url`) are kept. A workspace member
# takes its sources from the workspace root, so a project with a `[workspace]` is left alone.
function _rewrite_project_sources!(project::AbstractString, targets::AbstractDict)
    (isempty(targets) || !isfile(project)) && return false
    proj = TOML.parsefile(project)
    haskey(proj, "workspace") && return false
    listed = Set{String}()
    for t in ("deps", "weakdeps", "extras")
        d = get(proj, t, nothing)
        d isa AbstractDict && union!(listed, keys(d))
    end
    old = get(proj, "sources", Dict{String,Any}())
    new = Dict{String,Any}(String(k) => v for (k, v) in old)
    for (nm, rel) in targets
        nm in listed && (new[nm] = Dict{String,Any}("path" => rel))
    end
    new == old && return false
    keep = String[]
    insources = false
    for l in readlines(project)
        h = match(r"^\s*\[\s*([^\[\]]+?)\s*\]\s*(#.*)?$", l)
        h === nothing || (insources = h.captures[1] == "sources" || startswith(h.captures[1], "sources."))
        insources || push!(keep, l)
    end
    while !isempty(keep) && isempty(strip(keep[end])); pop!(keep); end
    push!(keep, "", "[sources]")
    for nm in sort!(collect(keys(new)))
        spec = new[nm]
        fields = [strip(sprint(TOML.print, Dict(String(k) => v))) for (k, v) in sort!(collect(spec); by = first)]
        push!(keep, string(nm, " = {", join(fields, ", "), "}"))
    end
    write(project, join(keep, "\n") * "\n")
    return true
end

# After `[sources]` changes, the Manifest's `project_hash` no longer matches on Julia ≥1.13, which hashes
# the sources too, and every instantiate warns that the project changed since it was resolved. The check
# uses the RECEIVING Julia's rule, so no one hash suits every version; recompute it with this Julia's
# rule, the version the export was made with. This uses Pkg internals, so if they are not there the
# hash is left as it was and the only cost is that warning.
function _refresh_project_hash!(envdir::AbstractString)
    man = joinpath(envdir, "Manifest.toml")
    isfile(man) || return false
    h = try
        string(Pkg.Types.workspace_resolve_hash(Pkg.Types.EnvCache(joinpath(envdir, "Project.toml"))))
    catch
        return false
    end
    lines = readlines(man)
    i = findfirst(l -> occursin(r"^project_hash\s*=", l), lines)
    i === nothing && return false
    lines[i] = "project_hash = " * repr(h)
    write(man, join(lines, "\n") * "\n")
    return true
end

# ── Archive: a trivial (path, bytes) container, compressed ────────────────────
# We don't need tar — there are no symlinks (staging follows them), no exec bits or other
# metadata that matter, and we own both ends. So pack the staged tree as a flat stream of
# [pathlen:u32][path][len:u64][bytes] entries (network byte order) and compress it (Zstd; the
# decoder auto-detects legacy gzip archives). In-process, cross-platform, no `tar`/`gzip` binary
# and no macOS AppleDouble `._*` cruft.
function _pack_tree(dir::AbstractString)
    io = IOBuffer()
    for (root, _, files) in walkdir(dir), f in files
        full = joinpath(root, f)
        isfile(full) || continue
        relb = Vector{UInt8}(replace(relpath(full, dir), '\\' => '/'))   # portable forward slashes
        data = read(full)
        write(io, hton(UInt32(length(relb))), relb, hton(UInt64(length(data))), data)
    end
    return _deflate(take!(io))
end

function _unpack_tree(packed::Vector{UInt8}, dest::AbstractString)
    mkpath(dest)
    # Path-escape guard prefix — MUST use the OS separator: `normpath` emits backslashes on
    # Windows, so the old hardcoded "/" prefix rejected EVERY entry there (a ghost expansion:
    # empty folder, then the printed instantiate manufactured an empty Project.toml).
    sep = Base.Filesystem.path_separator
    base = normpath(dest)
    endswith(base, sep) || (base *= sep)
    io = IOBuffer(_inflate(packed))              # Zstd, or legacy gzip (auto-detected)
    written = 0; rejected = 0
    while !eof(io)
        rel = String(read(io, ntoh(read(io, UInt32))))
        data = read(io, ntoh(read(io, UInt64)))
        out = normpath(joinpath(dest, rel))
        startswith(out, base) || (rejected += 1; continue)   # no path-escape
        mkpath(dirname(out))
        write(out, data)
        written += 1
    end
    # A malicious archive may lose a few entries to the guard; losing ALL of them means the
    # guard itself is broken — fail loudly instead of leaving a convincing empty expansion.
    written == 0 && rejected > 0 &&
        error("bundle unpack: the path guard rejected all $(rejected) entries — this is a Slate bug, please report it")
    return dest
end

_pd_source(pd) = pd isa NamedTuple ? pd.source : pd[2]
_pd_name(pd) = String(pd isa NamedTuple ? pd.name : pd[1])

# The git repo to root a bundle on: the worktree that is the notebook's PROJECT — either the active
# env itself (package-as-project / base mode) or a package the notebook develops (a `dev`'d path-dep,
# e.g. the parent package a Slate *forked-env* notebook lives inside). Prefer the repo CONTAINING THE
# NOTEBOOK (the common `MyPkg/notebooks/nb.jl` case — its env is a depot fork OUTSIDE the repo, so the
# env's own toplevel is `nothing`); fall back to the env's repo. The "is the env OR a `dev`'d path-dep"
# guard is what stops a notebook merely sitting inside a big UNRELATED checkout from dragging that whole
# repo into the bundle. Returns the worktree root, or `nothing` (no qualifying repo → flat layout).
function _root_repo(projectdir::AbstractString, pathdeps, nbpath::AbstractString)
    proj = _safe_realpath(projectdir)
    is_project(top) = proj == top ||
        any(pd -> (s = _pd_source(pd); isdir(s) && _safe_realpath(s) == top), pathdeps)
    for cand in (dirname(_safe_realpath(nbpath)), projectdir)
        top = _git_toplevel(cand)
        top !== nothing && is_project(top) && return top
    end
    return nothing
end

# Stage the notebook's env (Project/Manifest at `envrel`) and its path-deps into a bundle tree, and
# rewrite the (live) Manifest so EVERY path-dep points at its in-bundle location relative to the env
# dir — a dep INSIDE the repo resolves from the tree at its repo-relative path; one OUTSIDE is vendored
# (source only, no data/computed bloat) under `<localroot>/local/<name>`. So no author-absolute path
# leaks, including the parent package a forked env `dev`s at the repo root. `envroot` is where the env
# files land (an `overlay/` for the git layout; the stage root for the source snapshot); `localroot` is
# where `local/` lands. Shared by the repo-rooted (git-history) and source-rooted (no-history) layouts.
function _stage_env_and_deps!(envroot::AbstractString, localroot::AbstractString,
                              projectdir::AbstractString, pathdeps, top::AbstractString, envrel::AbstractString)
    for f in ("Project.toml", "Manifest.toml")
        s = joinpath(projectdir, f)
        isfile(s) && (mkpath(joinpath(envroot, envrel)); cp(s, joinpath(envroot, envrel, f); force = true))
    end
    targets = Dict{String,String}()
    for pd in pathdeps
        s = _pd_source(pd); nm = _pd_name(pd)
        isdir(s) || continue
        inside = _within(top, _safe_realpath(s))                              # dep's path within the repo, or `nothing`
        intree = inside === nothing ? "local/$nm" : inside
        inside === nothing && _copy_dep_source!(joinpath(localroot, "local", nm), s)
        targets[nm] = replace(envrel == "." ? intree : relpath(intree, envrel), '\\' => '/')
    end
    man = joinpath(envroot, envrel, "Manifest.toml")
    (isempty(targets) || !isfile(man)) || _rewrite_manifest_paths!(man, targets)
    _rewrite_project_sources!(joinpath(envroot, envrel, "Project.toml"), targets) &&
        _refresh_project_hash!(joinpath(envroot, envrel))
    return
end

# Build the base64 archive from explicit coordinates (kernel-independent, so it's unit testable):
# the active project (env) dir, its path deps `[(name, source)]`, and the notebook's absolute path.
# `history` chooses what the reproducible tree ships when the notebook lives in a git repo (below).
#
# Three layouts:
#  • REPO-ROOTED (history=true) — the notebook lives in a git repo that IS its project. Bundle a
#    matching-SHA git bundle of the repo plus an `overlay/` of the LIVE env files + notebook. On expand
#    the repo becomes the project ROOT (its `src/`, `notebooks/…`), the notebook back in place, wired to
#    `origin` — ready to branch & PR. Ships the FULL commit history (deliberate for a shared `.jl`).
#  • SOURCE-ROOTED (history=false) — same reconstructed structure, but the repo's TRACKED SOURCE is
#    staged directly (git `ls-files`, no `.git`) instead of a git bundle — a runnable snapshot that does
#    NOT publish the commit history (the safe default for a PUBLIC web export). No clone on expand.
#  • FLAT (fallback) — no enclosing repo (or the notebook lives outside it). Stage the env at the root,
#    vendor every path-dep under `local/<name>`, drop the notebook at the root. Structure-less, git-free.
# The env lands at `envrel`: the repo-relative env dir when the env lives INSIDE the repo (package-as-
# project / a committed `notebooks/` env), else a dedicated `_slate_env/` for a depot FORK outside it
# (the common Slate case — a per-notebook env that `dev`s the parent package). Path-deps inside the repo
# resolve from the tree; those `dev`'d from outside are vendored under `local/<name>`.
function _make_bundle_b64(projectdir::AbstractString, pathdeps, nbpath::AbstractString, cells::AbstractString;
                          history::Bool = true, assetbase::AbstractString = "", assetfiles = Dict{String,String}(),
                          extra = String[])
    # `mktempdir()` alone only registers an atexit hook, so the staging tree would survive for the whole
    # hub process — and it is not small: a full-history git bundle, the repo's tracked tree, and every
    # vendored path-dep, once per export. The result is a base64 String, so nothing points into it.
    stage = mktempdir()
    try
        return _stage_bundle_b64(stage, projectdir, pathdeps, nbpath, cells;
                                 history = history, assetbase = assetbase, assetfiles = assetfiles,
                                 extra = extra)
    finally
        rm(stage; recursive = true, force = true)
    end
end

function _stage_bundle_b64(stage::AbstractString, projectdir::AbstractString, pathdeps,
                           nbpath::AbstractString, cells::AbstractString;
                           history::Bool = true, assetbase::AbstractString = "",
                           assetfiles = Dict{String,String}(), extra = String[])
    top = _root_repo(projectdir, pathdeps, nbpath)
    # Author-embedded media (drag/drop / paste → project files the asset route serves) is UNTRACKED,
    # so it rides in neither the git tree/bundle nor the env staging — copy each REFERENCED file
    # explicitly (any subdir, not just `assets/`) so a `/n/…/asset/<rel>` reference in an expanded
    # notebook still resolves. `assetfiles` is `rel => source` (rel relative to the asset base);
    # `placement` is the asset base's position within the reproduced tree, so the file lands where the
    # expanded notebook's route (rooted at meta `assetbase`) looks. Inline `data:` media needs nothing
    # here — it travels in the cell source.
    stage_assets!(destroot::AbstractString, placement::AbstractString) = begin
        for (rel, src) in assetfiles
            isfile(src) || continue
            dst = normpath(joinpath(destroot, placement, rel))
            mkpath(dirname(dst)); cp(src, dst; force = true)
        end
    end
    # Author-declared extras (`include=`): project-relative files or DIRECTORIES staged verbatim,
    # whether or not git tracks them.
    #
    # The default — the repo's tracked files — is the right one: it ships the source and leaves out
    # build output, scratch and stray artifacts, which is what makes a bundle small and
    # reproducible. But "tracked" and "part of the app" are not the same set, and the gap is silent:
    # data under the notebook's `datadir()` is git-ignored BY CONSTRUCTION (it self-ignores so a
    # stray database is never committed), so an app whose reference data lives there arrives unable
    # to load it, with nothing in the export to say so. This is how an author names the difference.
    stage_extra!(destroot::AbstractString, root::AbstractString) = begin
        for rel in extra
            r = replace(strip(String(rel)), '\\' => '/')
            (isempty(r) || isabspath(r) || occursin("..", r)) && continue   # stay inside the project
            src = normpath(joinpath(root, r))
            ispath(src) || continue
            dst = normpath(joinpath(destroot, r))
            if isdir(src)
                mkpath(dst); _copy_tree!(dst, src)
            else
                mkpath(dirname(dst)); cp(src, dst; force = true)
            end
        end
    end
    if top !== nothing
        nrel = _within(top, _safe_realpath(nbpath))                           # notebook file relative to repo
        prel = _within(top, _safe_realpath(projectdir))                       # env dir relative to repo, or `nothing`
        envrel = prel === nothing ? "_slate_env" : prel
        if nrel !== nothing && history && _git_bundle!(stage, top)
            ov = joinpath(stage, "overlay")                                   # live files overlay the committed clone
            _stage_env_and_deps!(ov, stage, projectdir, pathdeps, top, envrel)
            mkpath(dirname(joinpath(ov, nrel)))
            write(joinpath(ov, nrel), cells)                                  # live notebook cells
            let arel = _within(top, _safe_realpath(assetbase))                # untracked embedded media (if the base is in-tree)
                arel === nothing || stage_assets!(ov, arel)
            end
            stage_extra!(ov, top)                                             # author-declared `include=`
            write(joinpath(stage, "bundle.json"),
                  JSON.json(Dict("mode" => "repo-rooted", "env" => envrel, "notebook" => nrel, "parent" => ".")))
            return Base64.base64encode(_pack_tree(stage))
        elseif nrel !== nothing && !history
            # Source snapshot: the repo's TRACKED files (working-tree copy, no `.git`, no gitignored data)
            # staged directly at the root, then the env + vendored deps + LIVE notebook cells on top.
            _copy_dep_source!(stage, top)
            _stage_env_and_deps!(stage, stage, projectdir, pathdeps, top, envrel)
            mkpath(dirname(joinpath(stage, nrel)))
            write(joinpath(stage, nrel), cells)                               # live cells overwrite the committed notebook
            let arel = _within(top, _safe_realpath(assetbase))                # untracked embedded media (if the base is in-tree)
                arel === nothing || stage_assets!(stage, arel)
            end
            stage_extra!(stage, top)                                          # author-declared `include=`
            write(joinpath(stage, "bundle.json"),
                  JSON.json(Dict("mode" => "source-rooted", "env" => envrel, "notebook" => nrel, "parent" => ".")))
            return Base64.base64encode(_pack_tree(stage))
        end
        # fall through to the flat layout (notebook outside the repo, or the git bundle failed)
    end
    # ── Flat fallback: self-contained, structure-less, git-free ────────────────────────────────────
    for f in ("Project.toml", "Manifest.toml")
        s = joinpath(projectdir, f)
        isfile(s) && cp(s, joinpath(stage, f); force = true)
    end
    targets = Dict{String,String}()                  # dep name → in-bundle relative source path
    for pd in pathdeps
        src = _pd_source(pd); nm = _pd_name(pd)
        isdir(src) || continue
        _copy_dep_source!(joinpath(stage, "local", nm), src)  # source only (no data/computed bloat)
        targets[nm] = "local/" * nm
    end
    _rewrite_manifest_paths!(joinpath(stage, "Manifest.toml"), targets)
    _rewrite_project_sources!(joinpath(stage, "Project.toml"), targets) && _refresh_project_hash!(stage)
    # Package-as-project: an active project carrying its OWN package source (`src/`, `ext/`) needs
    # that source at the expanded root or `using <Pkg>` fails there.
    for d in ("src", "ext")
        s = joinpath(projectdir, d)
        isdir(s) && _copy_tree!(joinpath(stage, d), s)
    end
    write(joinpath(stage, basename(nbpath)), cells)
    stage_assets!(stage, ".")                        # flat layout: notebook + assets/ at the expanded root
    stage_extra!(stage, projectdir)                  # author-declared `include=` (project-relative here)
    return Base64.base64encode(_pack_tree(stage))
end

"""
    export_standalone(nb; include_preview=true, history=true) -> String

Render the notebook as a self-contained single-source `.jl`: the runnable cells, a
`Slate.bundle` footer embedding the full environment (Project + Manifest), the local package
source, and (when the project is a git repo) either its full git history or a source-only
snapshot — and, when `include_preview`, a `Slate.preview` footer holding the cells' rendered
outputs so the notebook displays instantly while its env reconstructs. `history=true` (the
default for a deliberately-shared `.jl`) ships a matching-SHA git bundle so the expanded copy
can branch & PR; `history=false` ships the tracked SOURCE only — same runnable structure, no
commit history published — the safe default for a PUBLIC web export. Reinflate / run with
[`expand`](@ref) or the open box.
"""
# For a self-contained `.jl`, inline any EXTERNAL bibliography into its `:bibliography` cell so the
# reproducible notebook keeps its citations working without a file outside the bundle: a `.bib`
# file's contents, and of an address's bibliography only the entries the notebook cites (the
# library is the knowledge base's, behind its sign-in). Embedded-BibTeX cells and notebooks
# without an external bibliography are returned unchanged.
function _serialize_cells_inlining_bibs(report, nbdir::AbstractString)
    isext(c) = :bibliography in c.flags && !occursin(r"@\w+\s*\{", c.source)
    any(isext, report.cells) || return ReportEngine.serialize_cells(report)
    cited = cited_citation_keys(report)
    cells2 = map(report.cells) do c
        isext(c) || return c
        io = IOBuffer()
        for s in bib_sources(c, nbdir)
            if s.kind == :url
                println(io, isempty(s.remote.text) ? s.name : _bib_cited_text(s, cited))   # keep the address if no copy
            else
                isfile(s.path) ? println(io, rstrip(read(s.path, String))) : println(io, s.name)   # keep path if missing
            end
        end
        nc = ReportEngine.Cell(c.id, c.kind, rstrip(String(take!(io))))
        union!(nc.flags, c.flags)
        nc
    end
    tmp = ReportEngine.Report(report.id, report.title)
    append!(tmp.cells, cells2)
    return ReportEngine.serialize_cells(tmp)
end

# Per-cell memo spec (mirrors server.jl `_eval_one!`): a memoizable cell's cache key + the names
# whose VALUES to snapshot (writes ∖ provides — never imported functions), plus the elision
# (`unread`) and zero-copy (`safe`) hints and the compute time (for density ranking). "" key ⇒
# not memoizable ⇒ skipped. Returns id → Dict spec, and id → compute-ms.
function _memo_specs(report)
    specs = Dict{String,Any}(); msof = Dict{String,Float64}()
    for cell in report.cells
        # Key each entry by the key the RESTORE side will request (`_eval_one!` uses `target_key`),
        # not the freshly-computed one: a `locked` cell that has drifted from its upstream restores
        # by its frozen `lockedkey`, so the exported footer must carry the entry under THAT key or a
        # fresh machine misses it and recomputes the frozen result away. Same-machine reopen hides
        # this (the local store keeps the pinned entry); the export footer is the only carrier that
        # must agree with the restore key. For every non-locked cell this equals `_memo_key`.
        key = ReportEngine.target_key(cell, report)
        isempty(key) && continue
        # `defs` = genuinely-defined values (drop import names and the synthetic theme sentinel).
        # Empty ⇒ a WIRE-ONLY cell (a self-theming plot / pure display): no data binding to embed,
        # but its cached wire IMAGE (from an interactive run) is worth shipping so the figure RESTORES
        # on import instead of re-rendering. Kept — the worker snapshot reports its EXISTING entry for
        # an empty-names cell rather than force-storing a synthetic (image-less) wire over the real one.
        # …minus @bind control vars too: re-established by the `@bind` replay on restore, not embedded
        # (mirrors `_eval_one!`). A MIXED cell ships only its genuine compute; its control replays.
        bindnames = Set{Symbol}(b.name for b in cell.binds)
        defs = [w for w in cell.writes
                if !(w in cell.provides) && !(w in bindnames) && w !== ReportEngine._THEME_SENTINEL]
        unread = String[string(w) for w in defs if !any(o -> o !== cell && w in o.reads, report.cells)]
        safe   = String[string(w) for w in defs if !any(o -> o !== cell && w in o.mutates, report.cells)]
        ms = cell.output === nothing ? 0.0 : Float64(cell.output.duration_ms)
        vrepr = cell.output === nothing ? "" : String(cell.output.value_repr)
        specs[cell.id] = Dict{String,Any}("key" => key, "names" => String[string(w) for w in defs],
                                          "unread" => unread, "safe" => safe, "ms" => ms, "value_repr" => vrepr)
        msof[cell.id] = ms
    end
    return specs, msof
end

# Snapshot this notebook's memoizable results into the store (worker) and return them ranked by
# compute-saved-per-byte (densest first — the most seconds banked per KB). Each entry:
# `(cell_id, fullkey, bytes, ms)`. Empty when nothing is embeddable (in-process kernel, no
# memoizable cells, remote store, snapshot failure). Shared by the export footer AND the catalog
# endpoint that drives the size/quality slider. `_g` dual-lookup: gate dicts arrive symbol-keyed.
function _memo_ranked(nb::LiveNotebook)
    nb.kernel isa ReportEngine.GateKernel || return Tuple{String,String,Int,Float64}[]
    specs, msof = _memo_specs(nb.report)
    isempty(specs) && return Tuple{String,String,Int,Float64}[]
    cat = try; ReportEngine.memo_snapshot(nb.kernel, specs); catch; nothing; end
    (cat isa AbstractDict) || return Tuple{String,String,Int,Float64}[]
    _g(d, k, dv) = haskey(d, k) ? d[k] : get(d, Symbol(k), dv)
    ranked = Tuple{String,String,Int,Float64}[]           # (cell_id, fullkey, bytes, ms)
    for (id, r) in cat
        r isa AbstractDict || continue
        (_g(r, "stored", false) === true) || continue
        fk = String(_g(r, "fullkey", "")); by = Int(_g(r, "bytes", 0))
        (isempty(fk) || by <= 0) && continue
        push!(ranked, (String(id), fk, by, get(msof, String(id), 0.0)))
    end
    sort!(ranked; by = t -> t[4] / max(t[3], 1), rev = true)   # ms per byte, densest first
    return ranked
end

# Build the `Slate.memo` footer for `nb`: pack the ranked subset that fits `budget` bytes (densest
# first, so a small budget still banks the most expensive solves). "" when nothing fits / to embed.
function _build_memo_footer(nb::LiveNotebook; budget::Integer = typemax(Int))
    ranked = _memo_ranked(nb)
    isempty(ranked) && return ""
    # A `locked`/`cache` cell's entry is a DURABILITY guarantee, not a discretionary cache: it must
    # ride in the bundle regardless of `budget` — even at `budget <= 0` ("embed nothing") — or a
    # fresh machine recomputes a frozen result (or can't — a gated resource / a heavy solve the
    # reader won't reproduce). The budget governs only the discretionary rest, filled densest-first
    # after the mandatory pins are banked.
    pinned = Set{String}(c.id for c in nb.report.cells if :locked in c.flags || :cache in c.flags)
    chosen = String[]; used = 0
    for (id, fk, by, _ms) in ranked
        (id in pinned) || continue
        push!(chosen, fk); used += by                     # pins ALWAYS ride — no budget check
    end
    if budget > 0
        for (id, fk, by, _ms) in ranked
            (id in pinned) && continue                    # already banked above
            used + by > budget && continue                # skip this one; a later denser/smaller may still fit
            push!(chosen, fk); used += by
        end
    end
    isempty(chosen) && return ""
    packed = try; MemoStore.pack(_memo_root(), chosen); catch; UInt8[]; end
    isempty(packed) ? "" : _memo_footer(packed)
end

# The size/compute catalog for the export slider: this notebook's embeddable results, densest
# first. Returns `(entries = [(cell, bytes, ms)], total_bytes, total_ms)` — the client renders a
# JPEG-quality slider over it (cumulative bytes vs seconds-saved as the budget grows).
function memo_catalog(nb::LiveNotebook)
    ranked = _memo_ranked(nb)
    # `pinned` = `locked`/`cache` cells whose entry ALWAYS embeds (budget-exempt, see
    # `_build_memo_footer`). Surface it per-entry + as a floor so the export UI can show WHICH cells
    # force the bundle size — a 1 GB locked result should be visible, not a silent surprise.
    pinned = Set{String}(c.id for c in nb.report.cells if :locked in c.flags || :cache in c.flags)
    entries = [Dict{String,Any}("cell" => id, "bytes" => by, "ms" => round(ms; digits = 1),
                                "pinned" => (id in pinned))
               for (id, _fk, by, ms) in ranked]
    return Dict{String,Any}("entries" => entries,
                            "total_bytes" => sum(t -> t[3], ranked; init = 0),
                            "total_ms" => round(sum(t -> t[4], ranked; init = 0.0); digits = 1),
                            "pinned_bytes" => sum((t[3] for t in ranked if t[1] in pinned); init = 0))
end

# `memo_budget` bytes caps the embedded precomputed results (default: all memoizable results;
# 0 disables). Entries are chosen by compute-saved-per-byte so a small budget still banks the
# most expensive solves. See `_build_memo_footer`.
function export_standalone(nb::LiveNotebook; include_preview::Bool = true, history::Bool = true,
                           memo_budget::Integer = typemax(Int), preview_budget::Integer = _PREVIEW_MAX_TOTAL,
                           include = String[])
    lock(nb.lock) do
        info = ReportEngine.bundle_info(nb.kernel, nb.report)
        isempty(info.projectdir) &&
            error("this notebook has no project environment to bundle (in-process kernel)")
        cells = _serialize_cells_inlining_bibs(nb.report, dirname(abspath(nb.path)))
        b64 = _make_bundle_b64(info.projectdir, info.pathdeps, abspath(nb.path), cells;
                               history = history, assetbase = String(get(nb.report.meta, "assetbase", "")),
                               assetfiles = _embedded_asset_files(nb.report.cells, String(get(nb.report.meta, "assetbase", ""))),
                               extra = include)
        out = cells
        # Carry the reproducibility env footer (the notebook's declared package delta) so a reopened
        # standalone can LIST its packages at parse time — no instantiation needed (the inactive launch
        # popover reads `meta["env"]`). The full env still rides in the bundle; this is the human-readable
        # summary. Emitted before the bundle footer (matches serialize_report's ordering).
        let envf = ReportEngine._render_env_footer(get(nb.report.meta, "env", Dict{String,Any}[]))
            isempty(envf) || (out *= "\n" * envf)
        end
        # The document's own identity, so a bundle someone downloads and runs is recognisably the SAME
        # document that was published rather than an anonymous copy with a fresh id. `docid` ONLY: the
        # rest of the config footer describes the author's machine (`runon` names their ssh host,
        # `regions` their local registry, `publishrepo`/`publishslug` their destinations) and would be
        # both meaningless and misleading to a reader. Config footer follows the env one, as in
        # `serialize_report`.
        let did = strip(String(get(nb.report.meta, "docid", "")))
            isempty(did) ||
                (out *= "\n" * ReportEngine._render_config_footer(Dict{String,Any}("docid" => did)))
        end
        out *= "\n" * _bundle_footer(b64)
        (include_preview && preview_budget > 0) && try
            # Re-inline blob URLs → data URIs so the frozen render travels self-contained (capped).
            pcells = _inline_preview_blobs!(nb.id, state_json(nb)["cells"]; budget = preview_budget)
            out *= "\n" * _preview_footer(pcells)   # frozen render for instant display
        catch
        end
        try
            mf = _build_memo_footer(nb; budget = memo_budget)        # precomputed results → restore on import
            isempty(mf) || (out *= "\n" * mf)
        catch
        end
        return out * "\n"
    end
end

# Pull the base64 payload out of a standalone `.jl`'s `Slate.bundle` footer.
function _read_bundle_b64(text::AbstractString)
    b64 = _read_footer_b64(text, _BUNDLE_OPEN, _BUNDLE_CLOSE)
    b64 === nothing && error("no Slate.bundle footer found")
    return b64
end

# The verbatim `Slate.bundle` (+ `Slate.preview`) footer blocks present in `text`, in file order,
# or "" if none. These are the SELF-CONTAINED env artifacts: `serialize_report` emits only the
# lightweight env/config footers, so a persist (any edit / save / config toggle) over a standalone
# `.jl` would strip its bundle — silently turning a reproducible artifact into a notebook that no
# longer `expand`s or reconstructs its env on another machine (beta report, 2026-07). `_persist!`
# re-appends what this returns so the artifact survives edits. Carried verbatim (no re-encode): the
# embedded env is edit-independent, and a preview only goes briefly stale before live cells replace
# it on the next hydrate. CRLF-tolerant (the markers are matched as a prefix; trailing \r stripped).
function _carry_env_footers(text::AbstractString)
    lines = split(text, '\n')
    io = IOBuffer(); wrote = false
    for (openm, closem) in ((_BUNDLE_OPEN, _BUNDLE_CLOSE), (_PREVIEW_OPEN, _PREVIEW_CLOSE),
                            (_MEMO_OPEN, _MEMO_CLOSE))
        oi = findfirst(l -> startswith(l, openm), lines)
        oi === nothing && continue
        rest = @view lines[(oi + 1):end]
        ci = findfirst(l -> startswith(l, closem), rest)
        lasti = ci === nothing ? length(lines) : oi + ci
        wrote && println(io)
        for i in oi:lasti; println(io, rstrip(lines[i], ['\r'])); end
        wrote = true
    end
    return String(take!(io))
end

# True if `text` carries a `Slate.bundle` footer (cheap marker scan, no base64 decode).
_has_bundle(text::AbstractString) = occursin(_BUNDLE_OPEN, text)

# The single notebook `.jl` at the root of a FLAT expanded bundle (Project/Manifest/local are the
# only other root entries). "" if none found. (Repo-rooted bundles record the path in `bundle.json`.)
function _expanded_notebook(tdir::AbstractString)
    for f in readdir(tdir)
        (endswith(f, ".jl") && isfile(joinpath(tdir, f))) && return joinpath(tdir, f)
    end
    return ""
end

# The bundle layout marker unpacked at `dir` (repo-rooted bundles ship `bundle.json`), else `nothing`.
function _read_bundle_meta(dir::AbstractString)
    f = joinpath(dir, "bundle.json")
    isfile(f) || return nothing
    return try; JSON.parse(read(f, String)); catch; nothing; end
end

_joinrel(dir, rel) = (rel == "." || isempty(rel)) ? String(dir) : normpath(joinpath(dir, rel))

# Written beside the coords once a reconstructed bundle's environment has instantiated. Extraction and
# instantiation are separate steps, and only the first is atomic: a failed or interrupted instantiate
# (a dropped download, a full disk) leaves an extracted tree that looks reusable. Without the marker a
# later open would reuse it as is, and its cells would fail to load packages that were never installed.
const _INSTANTIATED = ".slateinstantiated"
_bundle_instantiated(root::AbstractString) = isfile(joinpath(root, _INSTANTIATED))
_mark_bundle_instantiated!(root::AbstractString) = (write(joinpath(root, _INSTANTIATED), ""); nothing)

# Persist the expanded project's coordinates so the open/reconstruct paths (and cache hits) know the
# ENV dir to activate, the PARENT package, and where the notebook landed — without re-deriving.
_write_coords!(dir; mode, env, parent, notebook) =
    write(joinpath(dir, ".slatebundle.json"),
          JSON.json(Dict("mode" => mode, "env" => env, "parent" => parent, "notebook" => notebook)))

# Read `.slatebundle.json` → absolute coordinates `(root, envdir, parent, notebook)`.
function _read_coords(dir::AbstractString)
    f = joinpath(dir, ".slatebundle.json")
    m = isfile(f) ? (try; JSON.parse(read(f, String)); catch; Dict{String,Any}(); end) : Dict{String,Any}()
    env = String(get(m, "env", ".")); parent = String(get(m, "parent", "")); nb = String(get(m, "notebook", ""))
    return (root = String(dir), envdir = _joinrel(dir, env),
            parent = isempty(parent) ? "" : _joinrel(dir, parent),
            notebook = isempty(nb) ? _expanded_notebook(dir) : _joinrel(dir, nb))
end

# Move every top-level entry of `src` into `dst` (preserves `.git`; cross-filesystem safe).
function _move_contents!(src::AbstractString, dst::AbstractString)
    mkpath(dst)
    for e in readdir(src)
        s = joinpath(src, e); d = joinpath(dst, e)
        rm(d; recursive = true, force = true)
        try; mv(s, d); catch; cp(s, d; force = true, follow_symlinks = true); rm(s; recursive = true, force = true); end
    end
    return dst
end

# After the embedded repo is cloned into place, make it a CLEAN working checkout: point `origin`
# at the real remote (or DROP the dangling bundle-path remote when there is none), and locally
# ignore Slate's `.slatebundle.json` coords file so `git status` stays clean. The bundle is
# full-history + `--branches HEAD`, so the checkout is already on its real branch with a working
# `git log` — no shallow graft to repair.
function _tidy_git_checkout!(dir::AbstractString, remote_url::AbstractString)
    if isempty(strip(remote_url))
        try; run(pipeline(`git -C $dir remote remove origin`; stdout = devnull, stderr = devnull)); catch; end
    else
        try
            run(pipeline(`git -C $dir remote set-url origin $remote_url`; stdout = devnull, stderr = devnull))
        catch
            try; run(pipeline(`git -C $dir remote add origin $remote_url`; stdout = devnull, stderr = devnull)); catch; end
        end
    end
    # Locally ignore Slate's reconstruction artifacts so `git status` stays clean (ready to branch &
    # PR): the coords file, the forked-env dir, and any vendored external deps that landed in-tree.
    excl = joinpath(dir, ".git", "info", "exclude")
    try; isdir(dirname(excl)) &&
        open(io -> foreach(l -> println(io, l), (".slatebundle.json", _INSTANTIATED, "/_slate_env/", "/local/")), excl, "a"); catch; end
    return dir
end

# Materialise a bundle payload into `dir` and return `(root, envdir, parent, notebook)` (absolute;
# `parent=""` when detached). Shared by `expand` and `_reconstruct_bundle!`.
#  • REPO-ROOTED — clone the embedded repo as the ROOT (tidy `origin`), then overlay the LIVE env
#    files + notebook so the checkout matches the author's tree with the current cells in place.
#  • SOURCE-ROOTED — unpack in place: the tracked source is already staged at its paths (env + vendored
#    deps + live notebook alongside), so just drop the `bundle.json` marker and record coords. No git.
#  • FLAT — unpack in place (self-contained, structure-less; no git).
function _extract_bundle!(b64::AbstractString, dir::AbstractString)
    try
        _unpack_tree(Base64.base64decode(b64), dir)
    catch e
        e isa InterruptException && rethrow()
        # A raw EOFError / bad-gzip / bad-base64 here means the payload is truncated or was written
        # by an INCOMPATIBLE Slate version (e.g. a pre-`(path,bytes)`-archive bundle) — surface an
        # actionable message rather than "EOFError: read end of file" in the hydrate banner.
        error("This notebook's embedded bundle is corrupt or from an incompatible Slate version — " *
              "re-export the standalone `.jl` from a current Slate. (bundle decode: $(sprint(showerror, e)))")
    end
    meta = _read_bundle_meta(dir)
    if meta !== nothing && get(meta, "mode", "") == "repo-rooted"
        Sys.which("git") === nothing && error("expand: this is a repo-rooted bundle but `git` isn't available")
        clone = joinpath(mktempdir(), "r")
        # The bundle is untrusted (it rides in a `.jl` anyone can hand you), so clone it with the
        # dangerous surfaces closed: no hooks (template hooks can't run), fsck the incoming objects
        # (reject malformed/oversized ones — the crafted-object CVE class), and never recurse
        # submodules (the `url = ext::…` RCE vector). Reconstruction stays inert data-materialisation.
        run(pipeline(`git -c core.hooksPath=/dev/null -c transfer.fsckObjects=true clone -q --no-recurse-submodules $(joinpath(dir, "repo.gitbundle")) $clone`;
                     stdout = devnull, stderr = devnull))
        urlf = joinpath(dir, "git-remote.txt")
        remote_url = isfile(urlf) ? strip(read(urlf, String)) : ""
        ov = joinpath(dir, "overlay")
        for f in ("repo.gitbundle", "git-remote.txt", "bundle.json")   # drop the scaffolding
            rm(joinpath(dir, f); force = true)
        end
        ovkeep = isdir(ov) ? mktempdir() : ""
        isempty(ovkeep) || _move_contents!(ov, ovkeep)                 # stash overlay before the repo lands
        rm(ov; recursive = true, force = true)
        _move_contents!(clone, dir)                                    # the repo IS the root (incl .git)
        isempty(ovkeep) || _copy_tree_overlay!(dir, ovkeep)           # live env + notebook overwrite committed
        _tidy_git_checkout!(dir, remote_url)                          # clean origin + ignore the coords file
        env = String(get(meta, "env", ".")); nb = String(get(meta, "notebook", ""))
        _write_coords!(dir; mode = "repo-rooted", env = env, parent = ".", notebook = nb)
        return _read_coords(dir)
    elseif meta !== nothing && get(meta, "mode", "") == "source-rooted"
        # The reconstructed tree is already complete (source staged in place, live cells written) — just
        # drop the marker and record coords (env dir + repo root as parent). No clone, no git needed.
        rm(joinpath(dir, "bundle.json"); force = true)
        env = String(get(meta, "env", ".")); nb = String(get(meta, "notebook", ""))
        _write_coords!(dir; mode = "source-rooted", env = env, parent = ".", notebook = nb)
        return _read_coords(dir)
    end
    # FLAT — self-contained vendored tree, no git.
    nb = _expanded_notebook(dir)
    _write_coords!(dir; mode = "flat", env = ".", parent = "",
                   notebook = isempty(nb) ? "" : replace(relpath(nb, dir), '\\' => '/'))
    return _read_coords(dir)
end

# Deep-merge overlay files into `dir` (file-by-file, overwriting individual files — NOT replacing whole
# dirs, so the repo's other files in an overlaid dir survive). Unlike `_copy_tree!`, keeps `.git`-named
# paths (none expected in an overlay, but don't special-case).
function _copy_tree_overlay!(dest::AbstractString, src::AbstractString)
    for (root, _, files) in walkdir(src)
        rel = relpath(root, src)
        mkpath(joinpath(dest, rel))
        for f in files
            try; cp(joinpath(root, f), joinpath(dest, rel, f); force = true, follow_symlinks = true); catch; end
        end
    end
    return dest
end

# ── Keeping a durable install in step with its bundle ───────────────────────────────────────────
# An app is UPDATED by re-exporting over its folder — the generated README says exactly that. That
# only works if the install can tell the bundle beside it has moved on, so stamp it with the bundle's
# digest and the paths that extraction produced. Kept beside the coords rather than inside them: it
# describes the EXTRACTION, not the project's layout, and an install written by an older Slate simply
# has no stamp and refreshes itself once.
_bundle_stamp_file(dir) = joinpath(dir, ".slatebundle.sha")
function _read_bundle_stamp(dir::AbstractString)
    f = _bundle_stamp_file(dir)
    isfile(f) || return (sha = "", files = String[])
    m = try; JSON.parse(read(f, String)); catch; Dict{String,Any}(); end
    return (sha = String(get(m, "sha", "")), files = String[String(x) for x in get(m, "files", [])])
end
_write_bundle_stamp!(dir, sha, files) =
    (try; write(_bundle_stamp_file(dir), JSON.json(Dict("sha" => sha, "files" => files))); catch; end; nothing)

# Every file under `dir`, project-relative with `/` separators — what an extraction just laid down.
function _tree_files(dir::AbstractString)
    out = String[]
    for (root, _, files) in walkdir(dir), f in files
        rel = relpath(joinpath(root, f), dir)
        push!(out, replace(rel, '\\' => '/'))
    end
    return out
end

# The extraction mode recorded in an install's coords (`_read_coords` doesn't carry it).
function _install_mode(dir::AbstractString)
    f = joinpath(dir, ".slatebundle.json")
    isfile(f) || return ""
    m = try; JSON.parse(read(f, String)); catch; Dict{String,Any}(); end
    return String(get(m, "mode", ""))
end

# Land a re-exported bundle on an existing install. File-by-file: everything the bundle carries is
# replaced, and everything the app accumulated BESIDE it — its datadir, saved results, memo cache —
# is left exactly where it is, which is why this isn't just an `rm -rf` and re-extract. Files the
# previous bundle carried and this one no longer does are removed, so a deleted source file doesn't
# linger and get loaded; that's what the stamped file list is for. A repo-rooted bundle expands to a
# real git checkout the user may have committed to, so it is refused rather than overwritten.
# Returns whether the install was refreshed.
function _refresh_install!(b64::AbstractString, dir::AbstractString, sha::AbstractString)
    if _install_mode(dir) == "repo-rooted"
        @warn "The bundle beside this app has changed, but its install is a git checkout — refusing " *
              "to overwrite it. Expand the new bundle into a fresh directory to update." dir
        return false
    end
    was = _read_bundle_stamp(dir).files
    staging = mktempdir()
    try
        _extract_bundle!(b64, staging)
        now = _tree_files(staging)
        _copy_tree_overlay!(dir, staging)
        for rel in setdiff(was, now)              # carried before, gone now → drop the leftover
            try; rm(joinpath(dir, rel); force = true); catch; end
        end
        _write_bundle_stamp!(dir, sha, now)
    finally
        rm(staging; recursive = true, force = true)
    end
    @info "Updated the installed app from the re-exported bundle" dir
    return true
end

# Content-addressed cache dir under the depot for a bundle payload, keyed by a SHA-256 of the
# bundle bytes: identical content reuses the same extracted env (instant reopen), a changed
# bundle lands in a fresh dir. Uses SHA (like history.jl) — NOT `hash`, which is non-cryptographic,
# unstable across Julia versions/sessions (cache would never hit → rebuilds + orphan dirs), and
# collision-prone (a collision would serve the WRONG environment).
function _bundle_cache_dir(b64::AbstractString)
    key = _bundle_sha(b64)
    return joinpath(first(Base.DEPOT_PATH), "environments", "kaimonslate-bundles", key)
end

"""
    _reconstruct_bundle!(jl_path) -> (root, envdir, parent, notebook, fresh, install)

Reconstruct a standalone `.jl`'s embedded environment and return its coordinates — the project ROOT,
the ENV dir the kernel should activate, the PARENT package dir (`""` if none), the reconstructed
NOTEBOOK path, `fresh` (`false` when it was already populated, reused instantly), and `install`
(`true` when it landed in a durable user-chosen dir rather than the cache — the caller re-points the
notebook there so edits persist).

Destination: the content-addressed depot cache (`_bundle_cache_dir`) by default, OR — when a
launcher (`run.jl`) sets `ENV["SLATE_INSTALL_DIR"]` — a durable, user-owned directory THERE (a real
project: a git checkout for a full-history bundle). Does not instantiate (the caller does, so
download/precompile can be streamed). Cache extraction is staged in a sibling `.partial` dir and
swapped in, so a crash mid-extract can't leave a half-populated cache.
"""
# Entries in a would-be install dir that are NOT ours. The refusal below exists to protect someone's
# folder from being extracted over, and it reads emptiness to decide — but a launcher puts this run's
# own state home INSIDE the install dir (`<install>/.kaimonslate`), and anything that touches it
# before the bundle lands makes the directory "non-empty" with no stamp yet to vouch for it. The
# result is a refusal naming a path the user did choose, for files they did not put there. Our own
# state is not someone else's folder, so it does not count.
const _INSTALL_OWN_STATE = (".kaimonslate", ".cache", ".DS_Store")
_foreign_entries(dir) = filter(e -> !(e in _INSTALL_OWN_STATE), readdir(dir))

function _reconstruct_bundle!(jl_path::AbstractString)
    b64 = _read_bundle_b64(read(jl_path, String))
    # A durable install dir (run.jl's "where to set this up?" prompt) → reconstruct THERE, not the cache.
    install = strip(get(ENV, "SLATE_INSTALL_DIR", ""))
    if !isempty(install)
        dir = abspath(expanduser(String(install)))
        sha = _bundle_sha(b64)
        if isfile(joinpath(dir, ".slatebundle.json"))
            # Reuse only when the install was built from THIS bundle. It used to reuse unconditionally,
            # which meant re-exporting over an app's folder — the documented way to update one — left it
            # serving the old notebook indefinitely, with nothing on screen to say so.
            _read_bundle_stamp(dir).sha == sha &&
                return (; _read_coords(dir)..., fresh = false, install = true)
            fresh = _refresh_install!(b64, dir, sha)   # first: it rewrites the coordinates read next
            return (; _read_coords(dir)..., fresh = fresh, install = true)
        end
        (isdir(dir) && !isempty(_foreign_entries(dir))) &&
            error("SLATE_INSTALL_DIR is a non-empty directory that isn't a Slate install: $dir\n" *
                  "Choose an empty/new path, or remove it, and re-run.")
        _extract_bundle!(b64, dir)
        # A repo-rooted install is a git checkout and is never refreshed in place, so don't inventory
        # it — that would walk the whole `.git` and stamp tens of thousands of paths to no purpose.
        _write_bundle_stamp!(dir, sha, _install_mode(dir) == "repo-rooted" ? String[] : _tree_files(dir))
        return (; _read_coords(dir)..., fresh = true, install = true)
    end
    dir = _bundle_cache_dir(b64)
    isfile(joinpath(dir, ".slatebundle.json")) && return (; _read_coords(dir)..., fresh = false, install = false)   # cache hit
    mkpath(dirname(dir))
    staging = dir * ".partial"
    rm(staging; recursive = true, force = true)
    _extract_bundle!(b64, staging)
    if isfile(joinpath(dir, ".slatebundle.json"))    # someone raced us → keep theirs
        rm(staging; recursive = true, force = true)
        return (; _read_coords(dir)..., fresh = false, install = false)
    end
    rm(dir; recursive = true, force = true)
    mv(staging, dir)
    return (; _read_coords(dir)..., fresh = true, install = false)
end

"""
    expand(jl_path; target="") -> String

Reinflate a standalone `.jl` (one carrying a `Slate.bundle` footer) into a project directory at
`target` (default: `<jl>.expanded/`). A REPO-ROOTED bundle expands to a real git checkout of the
original project (its `src/`, `notebooks/`, …) with the LIVE notebook cells in place, wired to
`origin` (branch & PR with matching SHAs). A FLAT bundle writes Project + Manifest, any `local/`
package source, and the notebook at the root. Returns the target dir.
"""
function expand(jl_path::AbstractString; target::AbstractString = "", force::Bool = false)
    txt = read(jl_path, String)
    b64 = _read_bundle_b64(txt)
    tdir = isempty(target) ? splitext(abspath(jl_path))[1] * ".expanded" : abspath(target)
    # Don't silently overwrite into a non-empty dir (re-expanding over user edits would mix two
    # states + leave unrelated files behind). Require force=true to extract into it.
    (isdir(tdir) && !isempty(readdir(tdir)) && !force) &&
        error("expand: target exists and is not empty: $tdir  (pass force=true to overwrite)")
    force && isdir(tdir) && rm(tdir; recursive = true, force = true)
    co = _extract_bundle!(b64, tdir)
    isrepo = isdir(joinpath(tdir, ".git"))
    @info "Expanded standalone notebook" target = tdir
    # Double quotes throughout: cmd.exe treats single quotes as literal characters, so the
    # -e '…' form hands Windows users a broken command. Double quotes parse on cmd,
    # PowerShell, AND POSIX shells (nothing in the literal needs escaping in any of them).
    println("Expanded to: $tdir\n" *
            "  • notebook:   $(co.notebook)\n" *
            "  • instantiate: julia --project=\"$(co.envdir)\" -e \"using Pkg; Pkg.instantiate()\"" *
            (isdir(joinpath(tdir, "local")) ? "\n  • local package source: $(joinpath(tdir, "local"))" : "") *
            (isrepo ? "\n  • git checkout wired to origin (matching SHAs) — ready to branch & PR" : "") * "\n")
    return tdir
end

