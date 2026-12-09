# Package test entry point. Each file is included into its OWN module so the per-file
# `include("../src/…")` namespaces stay isolated (what `@safetestset` gave us before), and every file
# uses ReTest's LAZY `@testset` — so a subset can be run by pattern:
#   run_tests(pattern="parsched")                       # via Kaimon
#   julia --project -e 'using Pkg; Pkg.test(test_args=["parsched"])'
# The suite's OWN home, set before anything reads one. `KAIMONSLATE_HOME` is the documented
# shortcut for all three (`SlateHome`: config, data, cache), and a const like `_REMOTE_LOG` resolves
# at module load, so this has to come before the includes below.
#
# Without it every home falls back to the developer's. The registry is the one that bites: a test
# that invents a region writes it into the real Remotes list, and the sweep then walks the REAL
# regions beside it — which point at real machines. That is a suite opening ssh connections to a
# cluster because it ran, and a test that hangs for as long as one takes to answer.
ENV["KAIMONSLATE_HOME"] = mktempdir(; cleanup = true)
ENV["KAIMONSLATE_NOTEBOOK_ENVS"] = mktempdir(; cleanup = true)   # notebooks' own envs, kept out of the depot

using ReTest

module Defname;   include("test_defname.jl");   end
module Prepare;   include("test_prepare.jl");   end
module Demux;     include("test_demux.jl");     end
module Termcook;  include("test_termcook.jl");  end
module SharedInc; include("test_shared_includes.jl"); end
module Parsched;  include("test_parsched.jl");  end
module Memostore; include("test_memostore.jl"); end
module Slatetask; include("test_slatetask.jl"); end
module Batchsweep; include("test_batchsweep.jl"); end
module Transfer;  include("test_transfer.jl");  end
module SyncDictT; include("test_syncdict.jl"); end
module Dataset; include("test_dataset.jl"); end
module TablesInc; include("test_tables_include.jl"); end
module Jobcell;   include("test_jobcell.jl");   end
module FormatT;   include("test_format.jl");    end
module Effectstore; include("test_effectstore.jl"); end
module Blobchannel; include("test_blobchannel.jl"); end
module RemotePool; include("test_remote_pool.jl"); end
module SshTransportT; include("test_sshtransport.jl"); end
module Regions;   include("test_regions.jl");   end
module Machines;  include("test_machines.jl");  end
module SlateDiagT; include("test_slatediag.jl"); end
module Parallel;  include("test_parallel.jl");  end
module Animation; include("test_animation.jl"); end
module Echarts;   include("test_echarts.jl");   end
module SlateLook; include("test_slate_look.jl"); end
module Engine;    include("test_engine.jl");    end
module Eval;      include("test_eval.jl");      end
module Deps;      include("test_deps.jl");      end
module Edits;     include("test_edits.jl");     end
module Envprep;   include("test_envprep.jl");   end
module ForkRebuild; include("test_fork_rebuild.jl"); end
module Gateauth;  include("test_gateauth.jl"); end
module PeerOwnerT; include("test_peer_owner.jl"); end
module Tools;     include("test_tools.jl");     end
module Registry;  include("test_registry.jl");  end
module Toolcell;  include("test_toolcell.jl");  end
module Web;       include("test_web.jl");       end
module Bind;      include("test_bind.jl");      end
module ReactiveState; include("test_reactive_state.jl"); end
module Render;    include("test_render.jl");    end
module LiveOutput; include("test_live_output.jl"); end
module Tables;    include("test_tables.jl");    end
module Trace;     include("test_trace.jl");     end
module Complete;  include("test_complete.jl");  end
module RunRecord; include("test_runrecord.jl"); end
module Debugger;  include("test_debugger.jl");  end
module Profiler;  include("test_profile.jl");   end
module Specialist;include("test_specialist.jl");end
module Findings;  include("test_findings.jl");  end
module ToolDocs;  include("test_tool_docs.jl"); end
module AppRender; include("test_app_render.jl");end
module History;   include("test_history.jl");   end
module SlateApi;  include("test_slate_api.jl"); end
module Agentops;  include("test_agentops.jl");  end
module Repro;     include("test_repro.jl");     end
module Slides;    include("test_slides.jl");    end
module SlidesModel; include("test_slides_model.jl"); end
module SlidesTemplate; include("test_slides_template.jl"); end
module SlidesFit; include("test_slides_fit.jl"); end
module SlidesSettings; include("test_slides_settings.jl"); end
module SlidesParity; include("test_slides_parity.jl"); end
module SlidesBlocks; include("test_slides_blocks.jl"); end
module SlidesFigureHook; include("test_slides_figure_hook.jl"); end
module SlidesLayout; include("test_slides_layout.jl"); end
module SlidesExporter; include("test_slides_exporter.jl"); end
module SlidesGrid; include("test_slides_grid.jl"); end
module SlidesCharts; include("test_slides_charts.jl"); end
module Recording; include("test_recording.jl"); end
module Frontmatter; include("test_frontmatter.jl"); end
module Export;    include("test_export.jl");    end
module DocBundle; include("test_docbundle.jl"); end
module Bootfail;  include("test_bootfail.jl");  end
module Reaper;    include("test_reaper.jl");    end
module Publishing; include("test_publishing.jl"); end
module App;       include("test_app.jl");       end
module AppMode;   include("test_appmode.jl");   end
module Workbook;  include("test_workbook.jl");  end
module Extensions; include("test_extensions.jl"); end
module CatalogT;  include("test_catalog.jl");   end
module AssetsSyntax; include("test_assets_syntax.jl"); end
module Files;     include("test_files.jl");     end
module Config;    include("test_config.jl");    end
module WscallBinary; include("test_wscall_binary.jl"); end
module FramePoolT; include("test_framepool.jl"); end
module EmitChannelT; include("test_emitchannel.jl"); end
module WsOrder;   include("test_ws_order.jl");   end
module BindObs;   include("test_bind_observable.jl"); end
module RecordDisplay; include("test_record_display.jl"); end
module MatrixDisplay; include("test_matrix_display.jl"); end
module Confine;   include("test_confine.jl");   end

# Every module above belongs here. A file that is `include`d but left out of this tuple is still
# COMPILED, so it never looks broken — it is simply never run, and its testsets pass silently by
# not existing.
const _TESTMODS = (Defname, Prepare, Demux, Termcook, SharedInc, Parsched, Memostore, Slatetask,
                   Batchsweep, Transfer, SyncDictT, Dataset, TablesInc, Jobcell, FormatT, Effectstore,
                   Blobchannel, RemotePool, Regions, Machines, SlateDiagT, Parallel, Animation, Echarts, SlateLook,
                   Engine, Eval, Deps, Edits, Envprep, ForkRebuild, Gateauth, PeerOwnerT, SshTransportT, Tools, Registry, Toolcell, Web,
                   Bind, ReactiveState, Render, LiveOutput, Tables, Trace, Complete, RunRecord, History, SlateApi,
                   Agentops, Repro, Slides, SlidesModel, SlidesTemplate, SlidesFit, SlidesSettings, SlidesParity,
                   SlidesBlocks, SlidesFigureHook, SlidesLayout, SlidesExporter, SlidesGrid, SlidesCharts,
                   Recording, Debugger, Profiler, Specialist, Findings, ToolDocs, AppRender,
                   Frontmatter, Export, DocBundle, Bootfail, Publishing, App, AppMode, Workbook, Extensions, CatalogT, AssetsSyntax, Files, Config, WscallBinary, FramePoolT, EmitChannelT, WsOrder, BindObs, RecordDisplay, MatrixDisplay, Confine)

# ARGS carries the optional ReTest pattern (forwarded by run_tests / Pkg.test); empty → run all.
# ReTest matches a plain String LITERALLY (regex metacharacters escaped), so "deps|eval" would match
# nothing — promote each arg to a case-insensitive Regex so alternation/anchors work.
retest(_TESTMODS..., (Regex(a, "i") for a in ARGS)...)
