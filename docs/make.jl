using Documenter
using DocumenterVitepress
using KaimonSlate
using SlateExtensionsBase

# Copy demo assets into VitePress public/assets/.
# In CI (KAIMONSLATE_ASSET_BASE set) the generated GIFs/MP4s are served from the
# docs-assets GitHub Release, so nothing needs to be copied. Locally, copy whatever
# the asset generator produced into public/assets/ so the dev server can serve it.
# (The committed logo already lives in public/assets/ and is left untouched.)
let public_assets = joinpath(@__DIR__, "src", "public", "assets")
    src_dir = joinpath(@__DIR__, "src", "assets")
    if isdir(src_dir) && !haskey(ENV, "KAIMONSLATE_ASSET_BASE")
        mkpath(public_assets)
        for f in readdir(src_dir; join = false)
            src = joinpath(src_dir, f)
            isfile(src) || continue
            endswith(f, ".tach") && continue
            cp(src, joinpath(public_assets, f); force = true)
        end
    end
end

# Clean stale build directory to avoid ENOTEMPTY errors from Documenter.
let build_dir = joinpath(@__DIR__, "build")
    for attempt = 1:3
        isdir(build_dir) || break
        try
            rm(build_dir; recursive = true, force = true)
        catch
            attempt == 3 && rethrow()
            sleep(0.5)
        end
    end
end

# Step 1: Generate markdown only — skip VitePress so we can patch config first.
makedocs(;
    sitename = "KaimonSlate.jl",
    modules = [
        KaimonSlate,
        KaimonSlate.NotebookServer,
        KaimonSlate.NotebookServer.SlateHistory,
        KaimonSlate.ReportEngine,
        KaimonSlate.ReportRender,
        SlateExtensionsBase,
    ],
    remotes = nothing,
    # Only exported or `public` names must appear in the manual. Internal helpers carry docstrings
    # for the people working on them, and requiring each in the manual would publish the internals.
    checkdocs = :public,
    format = DocumenterVitepress.MarkdownVitepress(;
        repo = "https://github.com/kahliburke/KaimonSlate.jl",
        devurl = "dev",
        deploy_url = "kahliburke.github.io/KaimonSlate.jl",
        build_vitepress = false,
    ),
    pages = [
        "Home" => "index.md",
        "Installation" => "installation.md",
        "Getting Started" => "getting-started.md",
        "Guide" => [
            "Notebook Basics" => "notebook-basics.md",
            "Project Files" => "project-files.md",
            "Cell Tags & Caching" => "cell-tags.md",
            "Memoization & Caching" => "memoization.md",
            "Command Palette & Help" => "palette-and-help.md",
            "Architecture" => "architecture.md",
            "Reactive Cells" => "reactivity.md",
            "The Dependency Graph" => "dag.md",
            "Live Updates" => "live-updates.md",
            "Widgets & @bind" => "widgets.md",
            "Offline Interactivity" => "replay.md",
            "Charts" => "visualization.md",
            "Tables" => "tables.md",
            "Animation" => "animation.md",
            "Front-end Extensions" => "frontend-extensions.md",
            "Extensions Gallery" => "extension-gallery.md",
            "Writing an Extension" => "extensions.md",
            "Listing an Extension" => "listing-an-extension.md",
            "Documents & Citations" => "documents.md",
            "Slides & Present" => "slides.md",
            "Deck Templates" => "deck-templates.md",
            "The AI Agent" => "agent.md",
            "Timeline" => "history.md",
            "Export" => "export.md",
            "App Mode" => "app-mode.md",
            "Publishing" => "publishing.md",
            "Packages" => "packages.md",
            "Editing Project Source" => "hot-reload.md",
            "Debugging a Cell" => "debugger.md",
            "Profiling a Cell" => "profiler.md",
            "Settings" => "settings.md",
            "Running the Hub" => "hub.md",
            "Workers & Telemetry" => "workers.md",
            "Remotes" => "remotes.md",
            "Regions" => "regions.md",
            "Clusters" => "clusters.md",
        ],
        "API Reference" => "api.md",
    ],
)

# Step 2: Fix &amp; in markdown headings before VitePress sees them.
let documenter_out = joinpath(@__DIR__, "build", ".documenter")
    for (root, dirs, files) in walkdir(documenter_out)
        for f in files
            endswith(f, ".md") || continue
            path = joinpath(root, f)
            content = read(path, String)
            fixed = replace(content, r"^(#{1,6}\s.*)&amp;(.*)"m => s"\1&\2")
            fixed != content && write(path, fixed)
        end
    end
end

# Step 3: Patch the VitePress config.mts base path for the deploy subfolder
# (e.g. /KaimonSlate.jl/dev/ or /KaimonSlate.jl/previews/PR42/).
let config_path =
    joinpath(@__DIR__, "build", ".documenter", ".vitepress", "config.mts")
    if isfile(config_path)
        deploy_decision = Documenter.deploy_folder(
            Documenter.auto_detect_deploy_system();
            repo = "github.com/kahliburke/KaimonSlate.jl",
            devbranch = "main",
            devurl = "dev",
            push_preview = true,
        )
        folder = deploy_decision.subfolder
        base = "/KaimonSlate.jl/$(folder)$(isempty(folder) ? "" : "/")"
        config = read(config_path, String)
        config = replace(config, r"const BASE = '[^']*'" => "const BASE = '$(base)'")
        write(config_path, config)
    end
end

# Step 4: Build VitePress and deploy.
DocumenterVitepress.build_docs(joinpath(@__DIR__, "build"))

deploydocs(;
    repo = "github.com/kahliburke/KaimonSlate.jl",
    target = "build/.documenter/.vitepress/dist",
    devbranch = "main",
    push_preview = true,
)
