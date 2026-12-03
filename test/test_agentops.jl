# Agent cell operations — the incremental-build tool surface. Runs against a live
# hub (so the file-watcher is active) to guard the watcher-vs-rapid-write race that
# was deleting just-added cells.
using ReTest
include(joinpath(@__DIR__, "freeport.jl"))
using KaimonSlate
const NS = KaimonSlate.NotebookServer

@testset "agent cell ops" begin
    NS.SlateHistory._ROOT[] = mktempdir()
    hub = NS.start_hub(; port = freeport())
    try
        nbp = tempname() * ".jl"
        write(nbp, "#%% md id=intro\n# T\n")
        nb = hub.notebooks[NS.open_notebook!(hub, nbp)]   # WITH file watcher

        @testset "add + run returns results" begin
            @test occursin("42", NS.agent_add_cell!(nb, "x = 6 * 7"))
            @test occursin("142", NS.agent_add_cell!(nb, "x + 100"))      # reads x reactively
            r = NS.agent_add_cell!(nb, "sqrt(-1.0)")
            @test occursin("ERROR", r) && occursin("DomainError", r)      # errors surface
            @test occursin("20", NS.agent_add_cell!(nb, "sum([5,5,10])"))
        end

        @testset "no cells lost to the watcher race" begin
            @test length(nb.report.cells) == 5                            # intro + 4
        end

        @testset "colour never reaches an agent" begin
            # Cell streams are colour-enabled so the PAGE can render spans. A tool result is plain
            # text, where an escape code is noise the agent pays tokens for — so it's stripped.
            r = NS.agent_add_cell!(nb, "printstyled(\"loud\\n\"; color = :red, bold = true); :done")
            @test occursin("loud", r)
            @test !occursin('\e', r)
            @test !occursin("[31m", r)
            # Including a stacktrace, which colours too.
            e = NS.agent_add_cell!(nb, "error(\"boom\")")
            @test occursin("boom", e) && !occursin('\e', e)
        end

        @testset "edit + reactive recompute" begin
            cid_x = match(r"id=(\w+)", NS.agent_add_cell!(nb, "y = 2"))[1]
            cid_d = match(r"id=(\w+)", NS.agent_add_cell!(nb, "y * 10"))[1]
            @test occursin("20", NS._result_of(nb, cid_d))
            NS.agent_edit_cell!(nb, cid_x, "y = 5")                        # downstream restales
            sleep(0.2)
            @test occursin("50", NS.agent_run!(nb, cid_d))                 # y*10 → 50
        end

        @testset "run=false defers the eval (bulk-refactor mode)" begin
            cid_s = match(r"id=(\w+)", NS.agent_add_cell!(nb, "z = 3"))[1]
            cid_r = match(r"id=(\w+)", NS.agent_add_cell!(nb, "z * 7"))[1]
            @test occursin("21", NS._result_of(nb, cid_r))
            # deferred edit: source is committed, nothing runs, the cell reports itself stale
            r = NS.agent_edit_cell!(nb, cid_s, "z = 4"; run = false)
            # The result must carry the DEBT, not just "not run" — the edited cell, the dependent it
            # restaled, and the running total are the only signal a caller gets that work is owed.
            @test occursin("NOT RUN", r) && occursin("2 cells stale", r) &&
                  occursin(cid_s, r) && occursin(cid_r, r)
            sleep(0.2)
            src_of(id) = nb.report.cells[findfirst(c -> c.id == id, nb.report.cells)].source
            @test src_of(cid_s) == "z = 4"                                  # the edit landed …
            @test occursin("21", NS._result_of(nb, cid_r))                  # … but the old result stands
            # a deferred ADD likewise lands stale, with no result
            ra = NS.agent_add_cell!(nb, "z * 100"; run = false)
            cid_a = match(r"id=(\w+)", ra)[1]
            @test occursin("NOT RUN", ra) && occursin("3 cells stale", ra)   # the total ACCUMULATES across deferred writes
            sleep(0.2)
            # one deliberate reconcile picks up every deferred edit at once
            NS.agent_run!(nb)
            @test occursin("28", NS._result_of(nb, cid_r))                  # z*7  → 28
            @test occursin("400", NS._result_of(nb, cid_a))                 # z*100 → 400
        end

        @testset "read digest + delete" begin
            dig = NS.notebook_digest(nb)
            @test occursin("id=intro", dig) && occursin("[code,", dig)
            n0 = length(nb.report.cells)
            cid = match(r"id=(\w+)", NS.agent_add_cell!(nb, "99"))[1]
            @test length(nb.report.cells) == n0 + 1
            NS.agent_delete_cell!(nb, cid)
            @test length(nb.report.cells) == n0
        end

        @testset "delete several cells in one call" begin
            n0 = length(nb.report.cells)
            a = match(r"id=(\w+)", NS.agent_add_cell!(nb, "111"))[1]
            b = match(r"id=(\w+)", NS.agent_add_cell!(nb, "222"))[1]
            c = match(r"id=(\w+)", NS.agent_add_cell!(nb, "333"))[1]
            @test length(nb.report.cells) == n0 + 3
            # a list of ids → one atomic delete; missing ids are reported, the rest still go
            r = NS.agent_delete_cells!(nb, [a, b, "nope_zzz"])
            @test occursin("deleted 2 cells", r) && occursin("not found: nope_zzz", r)
            @test length(nb.report.cells) == n0 + 1                        # only c remains of the three
            @test NS._cell_exists(nb, c) && !NS._cell_exists(nb, a) && !NS._cell_exists(nb, b)
            NS.agent_delete_cells!(nb, [c])                                # single-element list also works
            @test length(nb.report.cells) == n0
            @test occursin("no cell", NS.agent_delete_cells!(nb, String[]))   # empty → guarded message
        end

        @testset "add_cell with an explicit id; rename_cell" begin
            r = NS.agent_add_cell!(nb, "1 + 1"; id = "my_sum")
            @test occursin("id=my_sum", r)
            @test NS._cell_exists(nb, "my_sum")
            # a taken id errors (no cell added)
            n0 = length(nb.report.cells)
            r2 = NS.agent_add_cell!(nb, "2"; id = "my_sum")
            @test occursin("already in use", r2) && length(nb.report.cells) == n0
            # non-id characters fold to underscore
            r3 = NS.agent_add_cell!(nb, "3"; id = "a b!c")
            @test occursin("id=a_b_c", r3) && NS._cell_exists(nb, "a_b_c")
            # rename: success, collision, missing
            @test occursin("renamed my_sum → total", NS.agent_rename_cell!(nb, "my_sum", "total"))
            @test NS._cell_exists(nb, "total") && !NS._cell_exists(nb, "my_sum")
            @test occursin("already in use", NS.agent_rename_cell!(nb, "total", "a_b_c"))
            @test occursin("no cell", NS.agent_rename_cell!(nb, "ghost", "x"))
        end

        @testset "read modes: outline / cells / delta_since" begin
            NS.agent_add_cell!(nb, "# " * repeat("Q", 4000) * "\n21 * 2"; id = "bigcell")  # large SOURCE, small result
            out = NS.notebook_digest(nb)                       # default → compact OUTLINE
            tok = match(r"state=(\w+)", out)[1]
            @test occursin("OUTLINE", out) && occursin("defines:", out)
            @test occursin("id=bigcell", out)
            @test !occursin("QQQQQ", out)                      # the big SOURCE is NOT dumped in the outline
            # cells="…" → FULL content of just those cells
            full = NS.notebook_digest(nb; cells = "bigcell")
            @test occursin("QQQQQ", full) && occursin("### id=bigcell", full)
            # delta_since: no change → "(no changes)", then an add shows only it
            @test occursin("no changes", NS.notebook_digest(nb; delta_since = tok))
            NS.agent_add_cell!(nb, "7 + 7"; id = "delta_probe")
            d = NS.notebook_digest(nb; delta_since = tok)
            @test occursin("[ADDED]", d) && occursin("id=delta_probe", d) && occursin("14", d)
            @test !occursin("id=bigcell", d)                   # unchanged cell omitted from the delta
            # an unknown token falls back to the outline
            @test occursin("full outline", NS.notebook_digest(nb; delta_since = "deadbeef"))
        end

        @testset "find_live by id and path" begin
            @test NS.find_live(hub, nb.id) === nb
            @test NS.find_live(hub, nbp) === nb
            @test NS.find_live(hub, "nope") === nothing
        end

        @testset "slate API reference + search records (SSOT)" begin
            # `slate_api()` is the INDEX (cheap, names every helper); `("all")` is the full reference.
            # The index/drill-down/lookup contract itself is covered in test_slate_api.jl.
            full = NS.slate_api_reference("all")
            @test occursin("echart", full) && occursin("@bind", full) && occursin("animate", full)
            @test occursin("playhead", full) && occursin("nocache", full)   # newest helpers present
            @test occursin("@asset", full) && occursin("readfile", full) &&
                  occursin("@use", full) && occursin("WebPage", full)       # front-end asset system present
            one = NS.slate_api_reference("animate")
            @test occursin("animate", one) && !occursin("## Charts", one)     # filtered detail, not full ref
            @test occursin("No Slate API entry", NS.slate_api_reference("zzzznope"))
            # The echart DSL must be documented in full AND teach the non-obvious bits — the three forms,
            # the top-level-component routing (log axis, dataZoom, visualMap), and per-kind data shapes —
            # so `slate.api`/`search_docs` surface them to agents instead of leaving them to grep source.
            ec = NS.slate_api_reference("echart")
            @test occursin("Express", ec) && occursin("Composable", ec) && occursin("Raw", ec)
            @test occursin("type=:log", ec) || occursin("type = :log", ec)   # the log-axis pattern
            @test occursin("dataZoom", ec) && occursin("visualMap", ec)      # components documented
            @test occursin("candlestick", ec) && occursin("boxplot", ec)     # per-kind data shapes
            @test occursin("type=:log", NS.slate_api_reference("log axis")) ||    # searchable by concept
                  occursin("echart", NS.slate_api_reference("log axis"))
            # @asset + the front-end asset system: documented in full AND teaching the non-obvious
            # bit — a LITERAL path is statically TRACKED (memo-invalidation + a file-watcher re-run),
            # while a computed path needs `readfile` (untracked). Agents get this from the reference.
            as = NS.slate_api_reference("@asset")
            @test occursin("bytes", as) && occursin("readfile", as)          # both forms + the escape hatch
            @test occursin("track", lowercase(as)) && occursin("watch", lowercase(as))   # reactivity explained
            @test occursin("WebPage", as)                                    # cross-ref to the primary consumer
            @test occursin("readfile", NS.slate_api_reference("computed path")) ||    # searchable by concept
                  occursin("@asset", NS.slate_api_reference("read a file"))
            recs = NS.slate_api_records()
            @test !isempty(recs) && all(r -> r["module"] == "Slate", recs)
            @test any(r -> r["name"] == "@bind", recs) && any(r -> r["name"] == "animate", recs)
            # These records ARE what feeds `slate.search_docs` (module "Slate"), so every asset helper
            # must ride along — that's how they surface in search, not just the `slate.api` tool.
            @test all(nm -> any(r -> r["name"] == nm, recs), ["@asset", "readfile", "@use", "WebPage"])
            @test any(r -> r["name"] == "@asset" && occursin("track", lowercase(r["doc"])), recs)
            @test !isempty(NS.slate_api_version())
            # Drill-down / "Related" resolution: a Slate helper resolves from the registry (real doc),
            # NOT a live binding (which for a DSL constructor/macro yields "No documentation found").
            @test NS.slate_api_entry("Checkbox") !== nothing && NS.slate_api_entry("nope_zzz") === nothing
            @test NS.slate_api_entry("bind") === NS.slate_api_entry("@bind")   # tolerant of a leading @
            h = NS.help_lookup(nb, "Checkbox")
            @test h["module"] == "Slate" && h["kind"] == "slate"
            @test !isempty(h["docHtml"]) && occursin("checkbox", lowercase(h["doc"]))
            hb = NS.help_lookup(nb, "@bind")
            @test hb["module"] == "Slate" && occursin("Slider", hb["doc"])
            # Curated ECharts option docs: indexed under module "ECharts" and resolvable by path, so a
            # chart question surfaces the option AND the Slate DSL form that reaches it.
            erecs = NS.echarts_doc_records()
            @test !isempty(erecs) && all(r -> r["module"] == "ECharts", erecs)
            @test any(r -> r["name"] == "yAxis.type", erecs)
            @test "ECharts" in NS._UNIVERSAL_MODULES        # in scope so scoped search surfaces it
            he = NS.help_lookup(nb, "yAxis.type")
            @test he["module"] == "ECharts" && he["kind"] == "echarts"
            @test occursin("log", lowercase(he["doc"])) && occursin("echart(", he["doc"])   # carries the DSL mapping
            @test !isempty(NS.echarts_docs_version()) && NS.echarts_doc_entry("nope.zzz") === nothing
        end

        @testset "outline shows a cell's tags" begin
            cid = match(r"id=(\w+)", NS.agent_add_cell!(nb, "1 + 1"))[1]
            NS.set_cell_tags!(nb, cid, ["nocache", "wip"])
            out = NS.notebook_digest(nb)
            @test occursin("{nocache wip}", out) || occursin("{wip nocache}", out)
        end

        @testset "retagging a cell's region ends the wait it was in" begin
            # A BLOCKED cell is waiting for a node in the region it is TAGGED for. Retag it and that
            # wait is about somewhere it no longer runs — left standing, the header reads
            # "local · queued", which is not a state anything can be in.
            cid = match(r"id=(\w+)", NS.agent_add_cell!(nb, "6 * 7"))[1]
            cell() = nb.report.cells[NS._index_of(nb.report.cells, cid)]
            NS.set_cell_tags!(nb, cid, ["region=gpu"])
            KaimonSlate.ReportEngine.mark_blocked!(cell(), "queued", "waiting for a node")
            @test cell().state == KaimonSlate.ReportEngine.BLOCKED

            NS.set_cell_tags!(nb, cid, ["region=other"])
            @test cell().state == KaimonSlate.ReportEngine.STALE
            @test isempty(cell().blocked) && cell().blocked_at == 0.0

            # Dropping the tag entirely (back to the main kernel) is the same move.
            KaimonSlate.ReportEngine.mark_blocked!(cell(), "queued", "waiting for a node")
            NS.set_cell_tags!(nb, cid, String[])
            @test cell().state == KaimonSlate.ReportEngine.STALE && isempty(cell().blocked)

            # A tag change that does NOT move the cell leaves its state alone — restaling on every
            # unrelated tag edit would re-run cells for nothing.
            NS.set_cell_tags!(nb, cid, ["region=gpu"])
            KaimonSlate.ReportEngine.mark_fresh!(cell())
            NS.set_cell_tags!(nb, cid, ["region=gpu", "wip"])
            @test cell().state == KaimonSlate.ReportEngine.FRESH

            # Take the cell away again. Each restale above hands it to the runner, which tries to
            # reach a region that does not exist — and a run still thrashing at that in the
            # background outlives this testset and fails whichever later one closes the notebook.
            NS.delete_cell!(nb, cid)
        end

        @testset "table cells render as text for agents" begin
            r = NS.agent_add_cell!(nb, "slate_table([(sym=\"AAPL\", px=42.0), (sym=\"MSFT\", px=13.5)])")
            @test occursin("sym", r) && occursin("px", r)         # header
            @test occursin("AAPL", r) && occursin("42.0", r)      # data cells, not just "[rendered: table]"
            @test !occursin("[rendered: table]", r)
        end

        @testset "add_cell / edit_cell manage tags" begin
            _flags(id) = nb.report.cells[NS._index_of(nb.report.cells, id)].flags
            # add_cell applies tags (comma/space-separated) to the fresh cell
            cid = match(r"id=(\w+)", NS.agent_add_cell!(nb, "2 + 2"; tags = "hidecode, wip"))[1]
            @test :hidecode in _flags(cid) && :wip in _flags(cid)
            # edit_cell with tags REPLACES them
            NS.agent_edit_cell!(nb, cid, "2 + 3"; tags = "reviewed")
            @test :reviewed in _flags(cid) && !(:wip in _flags(cid)) && !(:hidecode in _flags(cid))
            # edit_cell WITHOUT tags leaves the existing tags untouched (no silent wipe)
            NS.agent_edit_cell!(nb, cid, "2 + 4")
            @test :reviewed in _flags(cid)
        end

        @testset "`needs=` tags survive sanitization and wire a manual edge" begin
            # The sanitizer folds punctuation to underscores — but a `key=value` tag's `=` and
            # value-commas are GRAMMAR: `needs=a,b` mangled to `needs_a_b` silently severs every
            # manual edge on the first tag round-trip (live regression).
            @test Symbol("needs=up,db") in NS._parse_tag_symbols(["needs=up,db"])
            @test Symbol("needs=up") in NS._parse_tag_symbols("needs=up cache")     # string form: whitespace-split
            @test :cache in NS._parse_tag_symbols("needs=up cache")
            # A `needs=`/`mutates=`/`region=` value NAMES a Julia binding or a region, so it still
            # folds to an identifier. Everything else is configuration and keeps the punctuation
            # that carries its meaning — a walltime, a size, a path, a hyphenated partition — which
            # folding to `_` silently corrupted.
            @test Symbol("needs=a_b") in NS._parse_tag_symbols(["needs=a-b"])
            @test Symbol("region=a_b") in NS._parse_tag_symbols(["region=a-b"])
            @test Symbol("walltime=00:10:00") in NS._parse_tag_symbols(["walltime=00:10:00"])
            @test Symbol("mem=1.5G") in NS._parse_tag_symbols(["mem=1.5G"])
            @test Symbol("partition=gpu-a100") in NS._parse_tag_symbols(["partition=gpu-a100"])
            @test Symbol("root=/scratch/cas") in NS._parse_tag_symbols(["root=/scratch/cas"])
            # Whitespace would break the header token, so it still folds.
            @test Symbol("note=a_b") in NS._parse_tag_symbols(["note=a b"])
            @test isempty(NS._parse_tag_symbols(["needs="]))                        # empty value → dropped
            # End-to-end: tag a downstream cell via the UI path; the edge lands in deps, the cell keeps
            # its result (a tag does not re-run it), and the tag survives the persist round-trip verbatim.
            up = match(r"id=(\w+)", NS.agent_add_cell!(nb, "sideeffect = 1"))[1]
            dn = match(r"id=(\w+)", NS.agent_add_cell!(nb, "observed = 2"))[1]
            NS.set_cell_tags!(nb, dn, ["needs=$up"])
            dncell = nb.report.cells[NS._index_of(nb.report.cells, dn)]
            @test up in dncell.deps
            @test dncell.state == KaimonSlate.ReportEngine.FRESH
            @test occursin("needs=$up", read(nb.path, String))
        end

        @testset "scratch eval — diagnostics without a cell" begin
            n0 = length(nb.report.cells)
            @test occursin("7", NS.agent_scratch_eval!(nb, "3 + 4"))
            @test length(nb.report.cells) == n0                              # no cell created
            # a bare assignment LEAKS into the kernel namespace (diagnostic state across calls)
            NS.agent_scratch_eval!(nb, "scratch_probe = 123")
            @test occursin("123", NS.agent_scratch_eval!(nb, "scratch_probe"))
            # ephemeral wraps in a `let` child scope → the binding is discarded
            NS.agent_scratch_eval!(nb, "ephemeral_probe = 999"; ephemeral = true)
            @test occursin("UndefVarError", NS.agent_scratch_eval!(nb, "ephemeral_probe"))
            # errors are CAPTURED, not thrown; still no cells added
            @test occursin("ERROR", NS.agent_scratch_eval!(nb, "sqrt(-1.0)"))
            @test length(nb.report.cells) == n0
            # a region with no definition is reported as the eval's error
            @test occursin("not defined", NS.agent_scratch_eval!(nb, "1 + 1"; region = "no_such_region"))
        end

        @testset "surface @bind controls onto a cell" begin
            NS.agent_add_cell!(nb, "@bind sfreq Slider(1:100)\n@bind samp Slider(0:0.1:1)"; id = "sctl")
            NS.agent_add_cell!(nb, "sfreq * samp"; id = "splot")
            _ctrls(id) = nb.report.cells[NS._index_of(nb.report.cells, id)].controls
            # a row of two single-control columns
            @test occursin("surfaced 2", NS.agent_surface_controls!(nb, "splot", "sfreq,samp"))
            @test _ctrls("splot") == [["sfreq"], ["samp"]]
            # columns grammar: one stacked column
            NS.agent_surface_controls!(nb, "splot", "[sfreq,samp]")
            @test _ctrls("splot") == [["sfreq", "samp"]]
            # a typo is rejected (names listed), layout untouched
            r = NS.agent_surface_controls!(nb, "splot", "nope")
            @test occursin("unknown", r) && occursin("sfreq", r)
            @test _ctrls("splot") == [["sfreq", "samp"]]
            # empty clears the strip; a missing cell is reported
            NS.agent_surface_controls!(nb, "splot", "")
            @test isempty(_ctrls("splot"))
            @test occursin("no cell", NS.agent_surface_controls!(nb, "ghostcell", "sfreq"))
        end

        @testset "external tool calls surface in the chat panel" begin
            # Pure envelope shape — exactly what the browser's `agentEvent` consumes.
            use, res = NS._external_tool_envelopes("ext-1", "edit_cell",
                Dict{String,Any}("cell" => "intro", "source" => "x = 1"), "edited id=intro"; ok = true)
            ue = NS.JSON.parse(use); re = NS.JSON.parse(res)
            @test ue["kind"] == "tool_use" && ue["external"] === true
            @test ue["data"]["call"]["toolCallId"] == "ext-1"
            @test ue["data"]["call"]["title"] == "slate_edit_cell"          # → _prettyTool → "✏️ edit cell"
            @test ue["data"]["call"]["rawInput"]["source"] == "x = 1"       # → code preview + navigate chip
            @test re["kind"] == "tool_result" && re["external"] === true
            @test re["data"]["update"]["toolCallId"] == "ext-1"             # pairs with the tool_use
            @test re["data"]["update"]["status"] == "completed"
            @test re["data"]["update"]["content"][1]["content"]["text"] == "edited id=intro"
            # ok=false → a failed (error) row
            _, rf = NS._external_tool_envelopes("ext-2", "run", Dict{String,Any}("cell" => "x"), "⛔ nope"; ok = false)
            @test NS.JSON.parse(rf)["data"]["update"]["status"] == "failed"

            loglen() = lock(NS._AGENT_LOCK) do; length(get(NS._AGENT_LOG, nb.id, String[])); end

            # An external MCP client (agent_id "") → surfaced as a tool_use + tool_result pair.
            empty!(nb.agents)
            n0 = loglen()
            NS.note_external_tool!(nb, "", "add_cell", Dict{String,Any}("source" => "1+1"), "added id=z1")
            @test loglen() == n0 + 2
            # A crew agent (its id is in nb.agents) → NOT surfaced (already relayed over the agent bus).
            nb.agents["default"] = "slate-crew-1"
            n1 = loglen()
            NS.note_external_tool!(nb, "slate-crew-1", "add_cell", Dict{String,Any}("source" => "2"), "added id=z2")
            @test loglen() == n1
            # A foreign Kaimon agent (spawned for another notebook; not our crew) → surfaced.
            NS.note_external_tool!(nb, "slate-other-nb", "add_cell", Dict{String,Any}("source" => "3"), "added id=z3")
            @test loglen() == n1 + 2
            empty!(nb.agents)

            # A prompt the hub wrapped comes back from the agent whole. Its echo carries what was
            # typed and the cell, so the chat never has to find them inside the cell's context, which
            # may itself contain the wrapping's marker text.
            prompt = "context of cell c1\n\nUSER REQUEST:\nmore context\n\nUSER REQUEST:\nfix it"
            echo = NS.JSON.json(Dict("kind" => "user_text", "data" => Dict("content" => Dict("text" => prompt))))
            lastlog() = lock(NS._AGENT_LOCK) do; NS.JSON.parse(last(NS._AGENT_LOG[nb.id]))["data"]; end
            lock(NS._AGENT_LOCK) do; NS._AGENT_ROUTES["shown-1"] = nb; end
            try
                NS._remember_shown!(nb, prompt, "fix it", "c1")
                NS.relay_agent_event("agent:shown-1", echo)
                @test (lastlog()["shown"], lastlog()["scope"]) == ("fix it", "c1")
                # Used once: a second echo of the same text is shown as sent.
                NS.relay_agent_event("agent:shown-1", echo)
                @test !haskey(lastlog(), "shown")
            finally
                lock(NS._AGENT_LOCK) do; delete!(NS._AGENT_ROUTES, "shown-1"); end
            end
        end
    finally
        NS.stop_hub(hub)
    end
end

@testset "open with autorun=false: cells land STALE, untouched" begin
    hub = NS.start_hub(; port = freeport())
    try
        nbp = tempname() * ".jl"
        write(nbp, "#%% code id=a\nbase = 10\n#%% code id=b\nderived = base * 2\n")
        nb = hub.notebooks[NS.open_notebook!(hub, nbp; autorun = false)]
        sleep(0.3)   # generous: long enough for an errant auto-run to have started/finished
        @test all(c -> c.state == KaimonSlate.ReportEngine.STALE, nb.report.cells)
        @test get(nb.report.meta, "hydrating", false) !== true
        @test nb.report.cells[1].output === nothing    # never ran — no output at all

        # A manual run still works normally once triggered.
        NS._eval!(nb; wait_all = true)
        @test all(c -> c.state == KaimonSlate.ReportEngine.FRESH, nb.report.cells)
        @test nb.report.cells[2].output.value_repr == "20"

        # Re-opening the ALREADY-open notebook (autorun defaults true) doesn't touch it — `autorun`
        # only applies on a fresh open, mirroring `runon`.
        NS.open_notebook!(hub, nbp)
        @test all(c -> c.state == KaimonSlate.ReportEngine.FRESH, nb.report.cells)
    finally
        NS.stop_hub(hub)
    end
end

@testset "close stops the notebook's watcher loops (a reopen must not leave a zombie snapshotting)" begin
    hub = NS.start_hub(; port = freeport())
    try
        nbp = tempname() * ".jl"
        write(nbp, "#%% code id=a\nbase = 10\n")
        id = NS.open_notebook!(hub, nbp; autorun = false)
        nb = hub.notebooks[id]

        # The flag the four `_start_watcher!` loops close over, captured before the close so we
        # hold the SAME object the tasks do — a reopen reuses the id and installs a fresh one.
        flag = NS._WATCHER_STOP[id]
        @test flag[] == false

        NS.close_notebook!(hub, id)
        @test flag[] == true                       # every loop's `while !stop[]` now ends
        @test !haskey(NS._WATCHER_STOP, id)        # entry cleared, so a reopen starts clean

        # Reopening installs a fresh flag; the closed notebook's tasks keep the old (set) one.
        # Without this, both notebooks' 60s `_history!` snapshots write to the same path-keyed
        # history forever, one of them from a report frozen at the close.
        id2 = NS.open_notebook!(hub, nbp; autorun = false)
        @test id2 == id                            # same path ⇒ same id
        @test NS._WATCHER_STOP[id][] == false
        @test NS._WATCHER_STOP[id] !== flag
    finally
        NS.stop_hub(hub)
    end
end

@testset "an agent mid-turn outlives its notebook's close and returns on reopen" begin
    # A stand-in agent service: `slate-w` has a turn in flight, `slate-w-rev` is idle.
    closed = String[]
    NS._AGENT_SERVICE[] = (tool, args) -> begin
        aid = String(get(args, "agent_id", ""))
        tool == :agent_close && push!(closed, aid)
        tool == :agent_status ? "{\"status\":\"$(aid == "slate-w" ? "working" : "idle")\"}" : "{}"
    end
    bind!(nb) = lock(NS._AGENT_LOCK) do
        for (label, aid) in ("" => "slate-w", "rev" => "slate-w-rev")
            nb.agents[label] = aid; NS._AGENT_ROUTES[aid] = nb; NS._AGENT_CREW[aid] = label
        end
    end
    event(kind, text = "") = NS.relay_agent_event("agent:slate-w",
        "{\"kind\":\"$kind\",\"turn\":1,\"data\":{\"text\":\"$text\"}}")
    hub = NS.start_hub(; port = freeport())
    withenv("XDG_CACHE_HOME" => mktempdir()) do
        try
            nbp = tempname() * ".jl"
            write(nbp, "#%% code id=a\nbase = 10\n")
            id = NS.open_notebook!(hub, nbp; autorun = false)
            nb = hub.notebooks[id]
            bind!(nb)

            NS.close_notebook!(hub, id)
            @test closed == ["slate-w-rev"]                          # the idle agent is reaped
            @test NS._AGENT_ROUTES["slate-w"] === nb                 # the busy one lives on
            @test haskey(NS._DETACHED_AGENTS, abspath(nbp))

            event("text", "while closed")                            # goes to the transcript on disk
            nb2 = hub.notebooks[NS.open_notebook!(hub, nbp; autorun = false)]
            @test nb2.agents == Dict("" => "slate-w")
            @test nb2.agent_id == "slate-w"
            @test NS._AGENT_ROUTES["slate-w"] === nb2
            @test !haskey(NS._DETACHED_AGENTS, abspath(nbp))
            @test any(l -> occursin("while closed", l), get(NS._AGENT_LOG, nb2.id, String[]))

            # Closed again and never reopened: the agent is closed when its turn ends.
            NS.close_notebook!(hub, nb2.id)
            @test haskey(NS._AGENT_ROUTES, "slate-w")
            event("result")
            @test timedwait(() -> "slate-w" in closed, 5.0) === :ok
            @test !haskey(NS._AGENT_ROUTES, "slate-w")
            @test isempty(NS._DETACHED_AGENTS)
        finally
            NS._AGENT_SERVICE[] = nothing
            NS.stop_hub(hub)
        end
    end
end

@testset "a reopened notebook starts without the closed one's per-id state" begin
    hub = NS.start_hub(; port = freeport())
    try
        nbp = tempname() * ".jl"
        write(nbp, "#%% code id=a\nbase = 10\n")
        id = NS.open_notebook!(hub, nbp; autorun = false)
        nb = hub.notebooks[id]
        NS._snapshot!(nb; label = "edit a")
        @test NS.undo_label(nb) == "edit a"

        NS.close_notebook!(hub, id)
        nb2 = hub.notebooks[NS.open_notebook!(hub, nbp; autorun = false)]
        @test nb2.id == id
        @test NS.undo_label(nb2) == ""             # the label of an undo the new stack does not hold

        # A restart owns the failure state: the last bring-up's error does not outlive it. The reopen's
        # boot is still in flight here, so this is also a restart that has to wait for it rather than hang.
        nb2.report.meta["hydrate_error"] = "an earlier failure"
        NS.restart_kernel!(nb2)
        timedwait(() -> !haskey(nb2.report.meta, "hydrating"), 30.0)
        @test !haskey(nb2.report.meta, "hydrate_error")
    finally
        NS.stop_hub(hub)
    end
end

# A locked cell computes only on its own ▶. This kernel keeps no durable results, so nothing can be
# restored: every other run holds the cell instead of computing it, and its readers wait on it.
@testset "a locked cell with nothing to restore is held until its own ▶" begin
    hub = NS.start_hub(; port = freeport())
    RE_ = KaimonSlate.ReportEngine
    try
        nbp = tempname() * ".jl"
        write(nbp, "#%% code id=a\nbase = 10\n#%% code id=b\nderived = base * 2\n#%% code id=c\nuse = derived + 1\n")
        id = NS.open_notebook!(hub, nbp)
        nb = hub.notebooks[id]
        NS._eval!(nb; wait_all = true)
        NS.set_cell_tags!(nb, "b", ["locked"])   # a FRESH cell freezes on the result it holds
        cell(n, id) = n.report.cells[findfirst(c -> c.id == id, n.report.cells)]
        @test !isempty(RE_._locked_key(cell(nb, "b")))

        # Reopened: nothing in memory and nothing to restore from.
        NS.close_notebook!(hub, id)
        nb2 = hub.notebooks[NS.open_notebook!(hub, nbp)]
        timedwait(10.0; pollint = 0.05) do
            cell(nb2, "c").state == RE_.BLOCKED
        end
        b, c = cell(nb2, "b"), cell(nb2, "c")
        @test (b.state, b.blocked, b.output) == (RE_.BLOCKED, NS.WAIT_LOCKED, nothing)
        @test (c.state, c.blocked, c.blocked_host) == (RE_.BLOCKED, NS.WAIT_LOCKED, "b")
        @test cell(nb2, "a").state == RE_.FRESH

        # A run of the notebook is not its ▶, and neither is the ▶ of a cell upstream: still held.
        NS._restale_blocked!(nb2); NS._eval!(nb2; wait_all = true)
        held_after_run = cell(nb2, "b").state
        @test occursin("2 waiting:\n  b (locked; run it to compute)", NS._drain_text(nb2))   # not "up to date"
        NS.edit_cell!(nb2, "a", cell(nb2, "a").source; force = true)
        NS._eval!(nb2; wait_all = true)
        @test (held_after_run, cell(nb2, "b").state, cell(nb2, "a").state) == (RE_.BLOCKED, RE_.BLOCKED, RE_.FRESH)

        # Its own ▶ computes it, and the reader follows.
        NS.edit_cell!(nb2, "b", cell(nb2, "b").source; force = true)
        NS._eval!(nb2; wait_all = true)
        NS._restale_blocked!(nb2); NS._eval!(nb2; wait_all = true)
        @test (cell(nb2, "b").state, cell(nb2, "b").output.value_repr) == (RE_.FRESH, "20")
        @test (cell(nb2, "c").state, cell(nb2, "c").output.value_repr) == (RE_.FRESH, "21")

        # An agent's run of a reader with `run_locked` computes the held locked cell it needs.
        NS.close_notebook!(hub, nb2.id)
        nb3 = hub.notebooks[NS.open_notebook!(hub, nbp)]
        timedwait(() -> cell(nb3, "c").state == RE_.BLOCKED, 10.0; pollint = 0.05)
        plain = (NS.agent_run!(nb3, "c"); NS._eval!(nb3; wait_all = true); cell(nb3, "b").state)
        @test occursin("run_locked=true", NS._cell_result_text(cell(nb3, "c")))   # the reply says how
        # Code that does not parse fails with the parser's message, not a wait on the held cell above it.
        bad = "y = \"n \$derived–\$(base)\""
        added = NS.agent_add_cell!(nb3, bad; id = "p", run = false)
        NS.agent_run!(nb3, "p"); NS._eval!(nb3; wait_all = true)
        p = cell(nb3, "p")
        @test occursin("does not parse", added) && occursin("line 1, column", added)
        @test p.state == RE_.ERRORED && occursin("interpolated variable", p.output.exception)
        NS.agent_delete_cell!(nb3, "p")
        NS.agent_run!(nb3, "c"; run_locked = true); NS._eval!(nb3; wait_all = true)
        @test (plain, cell(nb3, "b").state, cell(nb3, "c").output.value_repr) == (RE_.BLOCKED, RE_.FRESH, "21")
    finally
        NS.stop_hub(hub)
    end
end

@testset "a forced locked cell waiting on its upstream computes once the upstream runs" begin
    hub = NS.start_hub(; port = freeport())
    RE_ = KaimonSlate.ReportEngine
    try
        nbp = tempname() * ".jl"
        write(nbp, "#%% code id=a\nbase = 10\n#%% code id=b\nderived = base * 2\n#%% code id=c\nuse = derived + 1\n")
        id = NS.open_notebook!(hub, nbp)
        nb = hub.notebooks[id]
        NS._eval!(nb; wait_all = true)
        NS.set_cell_tags!(nb, "b", ["locked"])
        cell(n, id) = n.report.cells[findfirst(c -> c.id == id, n.report.cells)]
        NS.close_notebook!(hub, id)
        nb2 = hub.notebooks[NS.open_notebook!(hub, nbp)]
        timedwait(() -> cell(nb2, "c").state == RE_.BLOCKED, 10.0; pollint = 0.05)
        # the upstream waits on something else (a queued node, say) when the run reaches the locked cell
        RE_.mark_blocked!(cell(nb2, "a"), NS.WAIT_QUEUED)
        NS.agent_run!(nb2, "c"; run_locked = true); NS._eval!(nb2; wait_all = true)
        @test cell(nb2, "b").state == RE_.BLOCKED && "b" in get(NS._FORCE_RUN, nb2.id, Set{String}())
        # the upstream runs: the locked cell computes, and its reader follows
        NS._restale_blocked!(nb2); NS._eval!(nb2; wait_all = true)
        @test (cell(nb2, "b").state, cell(nb2, "c").output.value_repr) == (RE_.FRESH, "21")
    finally
        NS.stop_hub(hub)
    end
end

@testset "the readers of a held locked cell run once it has computed" begin
    hub = NS.start_hub(; port = freeport())
    RE_ = KaimonSlate.ReportEngine
    try
        nbp = tempname() * ".jl"
        write(nbp, "#%% code id=a\nbase = 10\n#%% code id=b\nderived = base * 2\n#%% code id=c\nuse = derived + 1\n")
        id = NS.open_notebook!(hub, nbp)
        nb = hub.notebooks[id]
        NS._eval!(nb; wait_all = true)
        NS.set_cell_tags!(nb, "b", ["locked"])
        cell(n, id) = n.report.cells[findfirst(c -> c.id == id, n.report.cells)]
        NS.close_notebook!(hub, id)
        nb2 = hub.notebooks[NS.open_notebook!(hub, nbp)]
        timedwait(() -> cell(nb2, "c").state == RE_.BLOCKED, 10.0; pollint = 0.05)
        @test (cell(nb2, "c").blocked, cell(nb2, "c").blocked_host) == (NS.WAIT_LOCKED, "b")
        # the locked cell computes on a force that does not touch its reader (as `run_locked` from below
        # does), and the reader, held on it, follows without a run of the notebook
        lock(nb2.lock) do; NS._force_locked!(nb2, "b"; self = true); end
        NS._eval!(nb2; wait_all = true)
        @test (cell(nb2, "b").state, cell(nb2, "c").state, cell(nb2, "c").output.value_repr) == (RE_.FRESH, RE_.FRESH, "21")
    finally
        NS.stop_hub(hub)
    end
end

@testset "▶ force-run on an upstream cell does not restale a locked FRESH dependent" begin
    hub = NS.start_hub(; port = freeport())
    try
        nbp = tempname() * ".jl"
        write(nbp, "#%% code id=a\nbase = 10\n#%% code id=b\nderived = base * 2\n")
        nb = hub.notebooks[NS.open_notebook!(hub, nbp)]
        NS._eval!(nb; wait_all = true)
        NS.set_cell_tags!(nb, "b", ["locked"])
        bcell() = nb.report.cells[findfirst(c -> c.id == "b", nb.report.cells)]
        acell() = nb.report.cells[findfirst(c -> c.id == "a", nb.report.cells)]
        @test bcell().state == KaimonSlate.ReportEngine.FRESH
        lockedkey_before = KaimonSlate.ReportEngine._locked_key(bcell())
        @test !isempty(lockedkey_before)

        # Pressing ▶ on `a` (edit_cell! with force=true, same source) — the play button's own path.
        NS.edit_cell!(nb, "a", acell().source; force = true)
        NS._eval!(nb; wait_all = true)

        @test acell().state == KaimonSlate.ReportEngine.FRESH        # the played cell itself re-ran
        @test bcell().state == KaimonSlate.ReportEngine.FRESH        # `b` stayed frozen — never went STALE
        @test KaimonSlate.ReportEngine._locked_key(bcell()) == lockedkey_before
    finally
        NS.stop_hub(hub)
    end
end

@testset "a tag change does not run the cell" begin
    hub = NS.start_hub(; port = freeport())
    try
        log = tempname()
        nbp = tempname() * ".jl"
        write(nbp, "#%% code id=a\nbase = 10\n#%% code id=b\nderived = (open(io -> write(io, 'x'), $(repr(log)), \"a\"); base * 2)\n")
        nb = hub.notebooks[NS.open_notebook!(hub, nbp)]
        NS._eval!(nb; wait_all = true)
        runs() = filesize(log)
        bcell() = nb.report.cells[findfirst(c -> c.id == "b", nb.report.cells)]
        @test runs() == 1
        # Locking an up-to-date cell freezes it on the result it already holds, and caching it stores
        # that result: neither runs it again, nor does a trace, a manual edge or a free-form tag.
        for tags in (["locked"], ["locked", "cache"], ["locked", "cache", "trace"], ["cache", "needs=a", "note"])
            NS.set_cell_tags!(nb, "b", tags)
            NS._eval!(nb; wait_all = true)
        end
        @test runs() == 1 && bcell().state == KaimonSlate.ReportEngine.FRESH
        @test bcell().output.value_repr == "20"
    finally
        NS.stop_hub(hub)
    end
end

@testset "running an edited locked cell computes its new code" begin
    hub = NS.start_hub(; port = freeport())
    try
        nbp = tempname() * ".jl"
        write(nbp, "#%% code id=a\nbase = 10\n#%% code id=b\nderived = base * 2\n")
        nb = hub.notebooks[NS.open_notebook!(hub, nbp)]
        NS._eval!(nb; wait_all = true)
        NS.set_cell_tags!(nb, "b", ["locked"])
        NS._eval!(nb; wait_all = true)
        RE_ = KaimonSlate.ReportEngine
        bcell() = nb.report.cells[findfirst(c -> c.id == "b", nb.report.cells)]
        key0, stamp0 = RE_._locked_key(bcell()), RE_._frozen_stamp(bcell())
        @test !isempty(key0)
        # Shift-Enter after an edit: no force. The frozen result belongs to the old code, so the run
        # computes the new code and the freeze moves to its result.
        NS.edit_cell!(nb, "b", "derived = base * 3"; force = false)
        NS._eval!(nb; wait_all = true)
        @test bcell().state == RE_.FRESH
        @test RE_._locked_key(bcell()) != key0 && RE_._frozen_stamp(bcell()) != stamp0
        # The same source again is not an edit: nothing is forced, and the freeze stays.
        key1 = RE_._locked_key(bcell())
        NS.edit_cell!(nb, "b", "derived = base * 3"; force = false)
        @test !("b" in get(NS._FORCE_RUN, nb.id, Set{String}()))
        @test RE_._locked_key(bcell()) == key1
    finally
        NS.stop_hub(hub)
    end
end

# `replace_cells!` — the bulk rewrite behind notebook-wide find-and-replace. The property that
# matters is that it is ONE operation: applying it per-cell (which is what the browser used to do)
# left one undo stack per touched cell, so reversing a replace across nine cells took nine separate
# ⌘Z presses in nine editors and a web cell could not be reversed from the cell at all.
@testset "bulk replace rewrites many cells as one undoable operation" begin
    NS.SlateHistory._ROOT[] = mktempdir()
    hub = NS.start_hub(; port = freeport())
    try
        nbp = tempname() * ".jl"
        write(nbp, "#%% md id=intro\n@md\"\"\"\nthreshold prose\n\"\"\"\n" *
                   "#%% code id=a\nthreshold = 1\n#%% code id=b\nthreshold + threshold\n")
        nb = hub.notebooks[NS.open_notebook!(hub, nbp)]
        NS._eval!(nb; wait_all = true)
        src(id) = nb.report.cells[findfirst(c -> c.id == id, nb.report.cells)].source
        before = Dict(c.id => c.source for c in nb.report.cells)

        n = NS.replace_cells!(nb, Dict("intro" => replace(src("intro"), "threshold" => "cutoff"),
                                       "a"     => replace(src("a"),     "threshold" => "cutoff"),
                                       "b"     => replace(src("b"),     "threshold" => "cutoff"));
                              label = "replace \"threshold\" → \"cutoff\" (4 in 3 cells)")

        @test n == 3
        # Markdown is rewritten too — the per-cell path skipped exactly those cells, because a md
        # cell has no mounted editor until its source overlay is opened.
        @test !occursin("threshold", join(c.source for c in nb.report.cells))
        @test count(==("cutoff"), [m.match for m in eachmatch(r"cutoff", join(c.source for c in nb.report.cells))]) == 4

        # ONE undo puts every cell back, and reports the label the caller gave.
        @test NS.undo!(nb) == "replace \"threshold\" → \"cutoff\" (4 in 3 cells)"
        @test all(c.source == before[c.id] for c in nb.report.cells)

        # One durable checkpoint for the whole rewrite, carrying that same label.
        labels = [get(e, "label", "") for e in NS.SlateHistory.entries(NS.nbdoc(nb))]
        @test count(l -> occursin("replace", l), labels) == 1

        # An id the notebook doesn't have is ignored rather than fatal, and a rewrite that changes
        # nothing records nothing (so an accidental no-op can't bury the undo stack).
        depth = length(nb.undo)
        @test NS.replace_cells!(nb, Dict("nosuchcell" => "x = 1"); label = "ghost") == 0
        @test NS.replace_cells!(nb, Dict("a" => src("a")); label = "no-op") == 0
        @test length(nb.undo) == depth
    finally
        NS.stop_hub(hub)
    end
end

@testset "formatting code cells computes new text and skips what does not parse" begin
    NS.SlateHistory._ROOT[] = mktempdir()
    hub = NS.start_hub(; port = freeport())
    saved_default = NS.FORMATTER_DEFAULT[]
    try
        dir = mktempdir(); mkdir(joinpath(dir, ".git"))
        nbp = joinpath(dir, "fmt.jl")
        write(nbp, "#%% md id=intro\n@md\"\"\"\nx=1 stays as prose\n\"\"\"\n" *
                   "#%% code id=a\nx=1\n#%% code id=b\nfor i=1:3\n  println(i,x)\nend\n" *
                   "#%% code id=c\ny = 2\n")
        nb = hub.notebooks[NS.open_notebook!(hub, nbp)]
        src(id) = nb.report.cells[findfirst(c -> c.id == id, nb.report.cells)].source
        before = Dict(c.id => c.source for c in nb.report.cells)

        # The browser sends each cell's editor text, which may be unsaved: `c` arrives half-typed.
        r = NS.format_texts(nb, Dict("intro" => src("intro"), "a" => src("a"), "b" => src("b"),
                                     "c" => "y = (2, "))
        @test r.formatter == "runic"
        @test r.formatted == Dict("a" => "x = 1", "b" => "for i in 1:3\n    println(i, x)\nend")
        @test collect(keys(r.failed)) == ["c"] && startswith(r.failed["c"], "line 1: Expected")
        @test all(c.source == before[c.id] for c in nb.report.cells)   # computing changes nothing

        # A browser-side formatter's output is checked, not trusted: one that mangles code is refused,
        # and the trailing newline it adds is dropped.
        r = NS.format_texts(nb, Dict("a" => "x=1", "b" => "f(1)");
                            formatted = Dict("a" => "x = 1\n", "b" => "f(1,\n"))
        @test r.formatted == Dict("a" => "x = 1")
        @test occursin("does not parse", r.failed["b"])
        # Output that parses but changes the program is refused too; dropped line breaks, an added
        # `return` and `;`-joined statements split onto lines are not changes.
        r = NS.format_texts(nb, Dict("a" => "x=1", "b" => "f(1)",
                                     "c" => "function g()\n  1\nend\nb = 2; c = 3"),
                            formatted = Dict("a" => "x = 2", "b" => "f(\n    1,\n)",
                                             "c" => "function g()\n    return 1\nend\nb = 2\nc = 3"))
        @test collect(keys(r.formatted)) |> sort == ["b", "c"]
        @test occursin("change what the code does", r.failed["a"])
        # A cell that does not parse yet: a browser-side formatter may format around the broken part,
        # but the statements around it must stay the same and the broken part must keep its tokens.
        r = NS.format_texts(nb, Dict("a" => "x=1\ny=2 +* 3\nz=x+y", "b" => "u=foo(1,2\nv=3+4", "c" => "w=(1+2))"),
                            formatted = Dict("a" => "x = 1\ny = 2 + * 3\nz = x + y\n", "b" => "u = foo(1,2\nv = 3 + 5",
                                             "c" => "w = (1 + 2)"))
        @test r.formatted == Dict("a" => "x = 1\ny = 2 + * 3\nz = x + y")
        @test startswith(r.failed["b"], "line 1: Expected") && occursin("extra tokens", r.failed["c"])
        # Code a formatter can only read by guessing is refused with the parse error, not rewritten.
        r = NS.format_texts(nb, Dict("a" => "y = cos.(3.*xs)"); formatted = Dict("a" => "y = cos.(3.0 * xs)"))
        @test isempty(r.formatted) && occursin("ambiguous `.` syntax", r.failed["a"])

        # Which formatter: a project's fatou.toml (up to the repository root), then the global default,
        # with the notebook's own setting over both.
        @test NS.notebook_formatter(nb)["from"] == "default"
        NS.FORMATTER_DEFAULT[] = "fatou"
        @test NS.notebook_formatter(nb)["name"] == "fatou" && NS.notebook_formatter(nb)["from"] == "global"
        NS.FORMATTER_DEFAULT[] = "runic"
        write(joinpath(dir, "fatou.toml"), "[format]\nline-width = 100\n")
        f = NS.notebook_formatter(nb)
        @test (f["name"], f["from"], f["config"]) == ("fatou", "fatou.toml", Dict{String,Any}("lineWidth" => 100))
        @test occursin("formats in the browser", NS.format_texts(nb, Dict("a" => "x=1")).failed["a"])
        NS.set_notebook_config!(nb, "formatter", "runic")
        @test NS.notebook_formatter(nb)["from"] == "notebook"
        @test NS.format_texts(nb, Dict("a" => "x=1")).formatted["a"] == "x = 1"
    finally
        NS.FORMATTER_DEFAULT[] = saved_default
        NS.stop_hub(hub)
    end
end

# Liveness reporting for a BLOCKED agent call. `_note_run_progress` only fires after
# _AGENT_PROGRESS_EVERY seconds of blocking, so no ordinary test path reaches it — call it
# directly, or a rename/typo here (it reaches across into ReportEngine) ships silently.
@testset "agent run progress line" begin
    NS.SlateHistory._ROOT[] = mktempdir()
    hub = NS.start_hub(; port = freeport())
    try
        nbp = tempname() * ".jl"
        write(nbp, "#%% md id=intro\n# T\n")
        nb = hub.notebooks[NS.open_notebook!(hub, nbp)]
        NS.agent_add_cell!(nb, "z = 1"; id = "zcell")
        NS._eval!(nb; wait_all = true)

        # Must not throw: it calls ReportEngine._gate_progress across a module boundary, and
        # `progress` itself is a no-op outside a gate request — the whole thing has to be inert
        # when nobody's listening rather than erroring inside a run.
        @test NS._note_run_progress(nb, "zcell", time() - 5) === nothing
        @test NS._note_run_progress(nb, "", time() - 5) === nothing

        # A slate_progress frame is RECORDED for sampling (latest-value-wins) rather than pushed
        # per-frame — that's what stops a 10Hz loop flooding the agent.
        zc = nb.report.cells[findfirst(c -> c.id == "zcell", nb.report.cells)]
        lock(nb.lock) do; NS.ReportEngine.begin_run!(zc); NS._broadcast_progress(nb, zc); end
        NS.ReportEngine._do_userprog(nb.report.id, "zcell", "bar1", 0.5, "halfway", false)
        rec = NS._live_latest(nb.id)
        @test rec[1] == 0.5 && rec[2] == "halfway"
        # A burst collapses: the record holds only the most recent reading.
        for i in 1:20
            NS.ReportEngine._do_userprog(nb.report.id, "zcell", "bar1", i / 20, "step $i", false)
        end
        @test NS._live_latest(nb.id)[2] == "step 20"
        @test NS._note_run_progress(nb, "zcell", time() - 5) === nothing

        # Closing must drop the record: notebook ids are reused on reopen, so a leftover would
        # be reported against the next notebook's first run as if it described it.
        NS._unwire_callbacks!(nb)
        @test NS._live_latest(nb.id) === nothing
    finally
        NS.stop_hub(hub)
    end
end

# A promoted job's poll must carry the cell's own progress. After promotion the caller is off
# the gate request, so the poll is the ONLY channel left for slate_progress to reach them —
# without it a poll can't tell "70% through" from "wedged".
@testset "check_eval surfaces in-cell progress" begin
    NS.SlateHistory._ROOT[] = mktempdir()
    hub = NS.start_hub(; port = freeport())
    try
        nbp = tempname() * ".jl"
        write(nbp, "#%% md id=intro\n# T\n")
        nb = hub.notebooks[NS.open_notebook!(hub, nbp)]
        NS.agent_add_cell!(nb, "y = 2"; id = "ycell")
        NS._eval!(nb; wait_all = true)
        yc = nb.report.cells[findfirst(c -> c.id == "ycell", nb.report.cells)]
        lock(nb.lock) do; NS.ReportEngine.begin_run!(yc); NS._broadcast_progress(nb, yc); end

        @test NS._userprog_note(nb.id) == ""                       # nothing reported yet
        NS.ReportEngine._do_userprog(nb.report.id, "ycell", "bar", 0.45, "step 9/20", false)
        note = NS._userprog_note(nb.id)
        @test occursin("45%", note) && occursin("step 9/20", note)

        # A FINISHED bar must not be reported as live state — it would read as current progress
        # for whatever runs next.
        NS.ReportEngine._do_userprog(nb.report.id, "ycell", "bar", 1.0, "all done", true)
        @test NS._userprog_note(nb.id) == ""

        # And it reaches the actual poll response for a running job.
        NS.ReportEngine._do_userprog(nb.report.id, "ycell", "bar", 0.7, "phase two", false)
        r = NS._run_bg(nb, "probe"; grace = 0) do
            sleep(5); "done"
        end
        @test !r.done && !isempty(r.jobid)
        polled = NS.scratch_check(r.jobid)
        @test occursin("still running", polled)
        @test occursin("70%", polled) && occursin("phase two", polled)

        # Both the promotion notice and the poll response have to say what to do NEXT, because the
        # observed failure is an agent that promotes a job and then sleeps out the clock waiting for
        # it — spending its own time while the worker runs at the same rate regardless. Naming
        # check_eval isn't enough on its own; the text has to rule sleeping out.
        for msg in (r.text, polled)
            @test occursin("check_eval", msg)
            @test occursin(r"(?i)\bsleep"a, msg)
        end

        # Unknown job ids stay a clean message, not an error.
        @test occursin("No such scratch job", NS.scratch_check("nope"))
    finally
        NS.stop_hub(hub)
    end
end

# An agent that starts a slow run is told when it ends, so it doesn't have to poll for it.
@testset "a promoted job tells its caller when it finishes" begin
    hub = NS.start_hub(; port = freeport())
    notices = Channel{Any}(Inf)
    caller = Ref("agent-1")
    try
        nbp = tempname() * ".jl"
        write(nbp, "#%% md id=intro\n# T\n")
        nb = hub.notebooks[NS.open_notebook!(hub, nbp)]
        NS.set_job_notices!(() -> caller[], (c, body; meta...) -> put!(notices, (c, body, Dict(meta))))
        next_notice() = timedwait(() -> isready(notices), 10.0) === :ok ? take!(notices) : nothing

        r = NS._run_bg(nb, "run cellA"; grace = 0) do
            sleep(0.3); "x = 3"
        end
        @test !r.done
        n = next_notice()
        @test n !== nothing
        c, body, meta = n
        @test c == "agent-1"
        @test meta[:kind] == "slate.run" && meta[:id] == r.jobid && meta[:status] == "ok"
        @test occursin("Result: x = 3. Collect", body) && occursin("check_eval", body) && occursin(nb.id, body)
        @test occursin("x = 3", NS.scratch_check(r.jobid))     # still collectable after the notice
        sleep(0.2); @test !isready(notices)                      # told once

        # Work that ends inside its grace window is returned by the call itself: no notice.
        r = NS._run_bg(() -> "quick", nb, "run cellB"; grace = 5)
        @test r.done && r.text == "quick"
        sleep(0.2); @test !isready(notices)

        r = NS._run_bg(nb, "add_cell c2"; grace = 0) do
            sleep(0.2); error("boom")
        end
        _, body, meta = next_notice()
        @test meta[:kind] == "slate.add_cell" && meta[:status] == "error" && occursin("boom", body)

        # An agent that receives notices is told it needn't poll, here and when it does check.
        NS.set_job_notices!(() -> caller[], (c, body; meta...) -> put!(notices, (c, body, Dict(meta)));
                            notified = () -> true)
        r = NS._run_bg(nb, "run cellD"; grace = 0) do
            sleep(1.0); "z"
        end
        @test occursin("no need to poll", r.text) && !occursin(r"(?i)\bsleep"a, r.text)
        @test occursin("no need to poll", NS.scratch_check(r.jobid))
        @test next_notice() !== nothing

        # A call with no agent behind it (the notebook's own assistant) tells nobody.
        caller[] = ""
        r = NS._run_bg(nb, "run cellC"; grace = 0) do
            sleep(0.2); "y"
        end
        @test timedwait(() -> NS._SCRATCH_JOBS[r.jobid].done[], 10.0) === :ok
        sleep(0.2); @test !isready(notices)
    finally
        NS._JOB_NOTICES[] = nothing
        NS.stop_hub(hub)
    end
end

# A page that loads mid-run learns of the run only from /api/state: the event stream reports runs
# that start while it listens. So the state carries each running cell's start and current bars.
@testset "state carries a running cell's start and progress" begin
    NS.SlateHistory._ROOT[] = mktempdir()
    hub = NS.start_hub(; port = 8865)
    try
        nbp = tempname() * ".jl"
        write(nbp, "#%% md id=intro\n# T\n")
        nb = hub.notebooks[NS.open_notebook!(hub, nbp)]
        NS.agent_add_cell!(nb, "w = 3"; id = "wcell")
        NS._eval!(nb; wait_all = true)
        wc = nb.report.cells[findfirst(c -> c.id == "wcell", nb.report.cells)]
        rid = nb.report.id
        run!() = lock(nb.lock) do
            wc.run === nothing && NS.ReportEngine.begin_run!(wc); NS._broadcast_progress(nb, wc)
        end
        # A run ends when its record does; the stored state is what the finish wrote.
        finish!() = (NS.ReportEngine.end_run!(wc, wc.run); NS.ReportEngine.mark_fresh!(wc))
        wjson() = (s = NS.state_json(nb); (s, s["cells"][findfirst(c -> c["id"] == "wcell", s["cells"])]))

        run!()
        s, c = wjson()
        @test c["state"] == "running" && c["runStartedAt"] <= s["now"] && isempty(c["progress"])
        started = c["runStartedAt"]

        # Bars keep the order they appeared in; an update replaces in place, `done` removes.
        NS.ReportEngine._do_userprog(rid, "wcell", "outer", 0.3, "epoch 3", false)
        NS.ReportEngine._do_userprog(rid, "wcell", "inner", 0.6, "batch", false)
        NS.ReportEngine._do_userprog(rid, "wcell", "outer", 0.4, "epoch 4", false)
        NS.ReportEngine._do_userprog(rid, "wcell", "inner", 1.0, "batch", true)
        # Progress naming a cell that isn't running has no run to attach to.
        NS.ReportEngine._do_userprog(rid, "intro", "x", 0.5, "stray", false)
        _, c = wjson()
        @test [(b["id"], b["frac"], b["msg"]) for b in c["progress"]] == [("outer", 0.4, "epoch 4")]
        @test !haskey(NS._CELL_LIVE[nb.id], "intro")

        # A second start announcement (a region cell's) keeps the original start.
        sleep(0.01); run!()
        @test wjson()[2]["runStartedAt"] == started

        # A run that ends without a finish broadcast (a reset) is dropped by the next state.
        lock(nb.lock) do; finish!(); end
        _, c = wjson()
        @test !haskey(c, "runStartedAt") && !haskey(NS._CELL_LIVE[nb.id], "wcell")

        # The ordinary finish drops it too.
        run!()
        lock(nb.lock) do; finish!(); NS._broadcast_progress(nb, wc); end
        @test !haskey(NS._CELL_LIVE[nb.id], "wcell")
    finally
        NS.stop_hub(hub)
    end
end

@testset "a recorded tool call lands next to its tool" begin
    RE = NS.ReportEngine
    cell(id, kind, src) = RE.Cell(id, kind, src)
    cells = [cell("intro", RE.MARKDOWN, "# about start_job"),
             cell("setup", RE.CODE, "x = 1"),
             cell("train", RE.TOOL, "@tool start_job(size = 4)"),
             cell("plot", RE.CODE, "plot(x)")]

    # After the cell that already calls it, not at the tail — a recorded call belongs where the
    # reader is already looking, and repeated calls stack there in call order.
    @test NS._toolcall_slot(cells, "start_job") == 4
    # Prose that merely NAMES a tool is not a call site.
    @test NS._toolcall_slot(cells, "list_jobs") == 5
    # The function form counts too, and the LAST mention wins so calls accumulate in order.
    push!(cells, cell("again", RE.CODE, "slate_tool(\"start_job\"; size = 8)"))
    @test NS._toolcall_slot(cells, "start_job") == 6
    # A tool the document has never mentioned has nowhere better than the end.
    @test NS._toolcall_slot(RE.Cell[], "start_job") == 1
end

# Front-end logic the Julia side can't see, asserted from node: the chat pane's markdown renderer,
# and the predicate deciding which mousedowns land on empty page. Skips cleanly without node.
@testset "front-end logic (node, if available)" begin
    node = Sys.which("node")
    if node === nothing
        @info "node not found — skipping the JS assertions"
        @test true
    else
        for script in ("agent_md.mjs", "click_background.mjs", "worker_rank.mjs", "vim_escape.mjs",
                       "dialog_message.mjs", "editor_reconfigure.mjs", "esc_html.mjs",
                       "keymap_resolve.mjs", "bytes_fmt.mjs", "dag_spline.mjs", "dag_drafts.mjs", "sched_opts.mjs",
                       "rebaseline_all.mjs", "rebaseline_callsites.mjs", "reconcile_verdict.mjs",
                       "keymap_key_owner.mjs", "keep_focus.mjs", "ansi_html.mjs",
                       "settings_section_links.mjs", "agent_models.mjs", "logview_window.mjs",
                       "sweep_tile_panel.mjs", "agent_toolrow.mjs",
                       "specialist_ask_routing.mjs", "echarts_dark_labels.mjs",
                       "teardown_output.mjs", "carry_mounted.mjs", "duration_fmt.mjs",
                       "swap_hold.mjs", "pkg_log_tail.mjs", "run_resume.mjs",
                       "setbind_coalesce.mjs", "src_banner_close.mjs",
                       "replay_figure.mjs", "copymath.mjs")
            io = IOBuffer()
            ok = success(pipeline(`$node $(joinpath(@__DIR__, "js", script))`; stdout = io, stderr = io))
            ok || print(String(take!(io)))
            @test ok
        end
    end
end

# A save replaces the notebook file whole. A reader that came between a plain `write`'s truncation and
# its end parsed an empty or cut-short notebook, took it for an outside edit, and emptied the live one.
@testset "a save never shows a reader a partial notebook" begin
    RE = KaimonSlate.ReportEngine
    dir = mktempdir()
    real = joinpath(dir, "real.jl"); write(real, "#%% code id=a\na = 1\n")
    chmod(real, 0o640)
    link = joinpath(dir, "nb.jl"); symlink(real, link)
    nb = NS.LiveNotebook("savewhole", link, RE.parse_report("#%% code id=a\na = 1\n#%% code id=b\nb = 2\n"),
        RE.InProcessKernel(), 1, String[], String[], ReentrantLock(), Channel{String}[],
        ReentrantLock(), "", false, Dict{String,String}())
    before = stat(real).inode
    NS._persist!(nb; source = "agent")
    # A new file moved into place, not the old one rewritten: a reader never sees it emptied.
    @test stat(real).inode != before
    @test [c.id for c in RE.parse_report(read(link, String)).cells] == ["a", "b"]
    @test islink(link) && filemode(real) & 0o777 == 0o640
    @test readdir(dir) == ["nb.jl", "real.jl"]                       # nothing left beside it
    @test !NS.sync_from_file!(nb)                                     # its own write is not an edit

    # A file written moments ago is not read yet, since an in-place save may still be under way.
    f = joinpath(dir, "fresh.jl"); write(f, "#%% code id=a\na = 1\n")
    @test NS._read_settled(f) === nothing
    sleep(NS._SETTLE_S + 0.05)
    @test NS._read_settled(f) == "#%% code id=a\na = 1\n"

    # Saves in a tight loop against readers that parse the file, as the watcher and a state poll do.
    # A read lands inside a write only on another thread.
    if Threads.nthreads() >= 2
        ncells = 30
        text(i) = join(("#%% code id=c$k\nx$k = $i\n" for k in 1:ncells), "\n")
        function torn_reads(save!, reader; seconds = 0.5, gap = 0.0)
            p = joinpath(mktempdir(), "nb.jl"); write(p, text(0)); RE.parse_report(text(0))
            done = Threads.Atomic{Bool}(false); torn = Threads.Atomic{Int}(0); n = Threads.Atomic{Int}(0)
            ts = [Threads.@spawn while !done[]
                      t = try; reader(p); catch; nothing; end
                      t === nothing && (yield(); continue)
                      Threads.atomic_add!(n, 1)
                      length(RE.parse_report(t).cells) < ncells && Threads.atomic_add!(torn, 1)
                  end for _ in 1:2]
            while n[] < 1; yield(); end
            t0 = time(); i = 0
            while time() - t0 < seconds
                save!(p, text(i += 1)); gap > 0 && sleep(gap)
            end
            done[] = true; foreach(wait, ts)
            return torn[]
        end
        @test torn_reads(NS._write_notebook, p -> read(p, String)) == 0     # the hub's own saves
        @test torn_reads(write, NS._read_settled; seconds = 1.0, gap = 0.05) == 0   # an editor saving in place
    end
end

# Several pages of one notebook: two people on a shared hub, or one person's tabs. A change made from
# one reaches the others, which pull the new state on its version; a page shown cells the others lack
# would act on a notebook that is not the hub's.
@testset "a change made from one page is announced to the notebook's other pages" begin
    RE = KaimonSlate.ReportEngine
    p = joinpath(mktempdir(), "nb.jl"); write(p, "#%% code id=a\na = 1\n")
    nb = NS.LiveNotebook("pages", p, RE.parse_report(read(p, String)),
        RE.InProcessKernel(), 1, String[], String[], ReentrantLock(), Channel{String}[],
        ReentrantLock(), "", false, Dict{String,String}())
    other = NS.SseClient(256)
    push!(nb.listeners, other)
    heard() = (got = String[]; while isready(other.ch); push!(got, take!(other.ch)); end; got)
    NS.add_cell!(nb, "a", "code")
    @test heard() == [string(nb.version)]
    id = nb.report.cells[end].id
    NS.delete_cell!(nb, id)
    @test heard() == [string(nb.version)]
    @test NS.collab_apply!(nb, [Dict("op" => "insert", "id" => "b", "kind" => "code", "source" => "b = 2", "after" => "a")]) == 1
    @test heard() == [string(nb.version)]
    # The room's changes again, as a second page would carry them: nothing changes, twice over.
    @test NS.collab_apply!(nb, [Dict("op" => "insert", "id" => "b", "kind" => "code", "source" => "b = 2", "after" => "a")]) == 0
    @test NS.collab_apply!(nb, [Dict("op" => "delete", "id" => "gone")]) == 0
    @test [c.id for c in nb.report.cells] == ["a", "b"]
end

# A hub behind a web server that serves it over https (a hub a knowledge base hosts): the page's
# Origin is https while the hub speaks http. Its socket is let in by the hub's allowed hosts, as every
# other request is, and a page from elsewhere is still refused.
@testset "a page served over https by a web server in front of the hub opens its socket" begin
    nbp = tempname() * ".jl"; write(nbp, "#%% code id=a\na = 1\n")
    status(port, id, host, origin) = let s = Sockets.connect("127.0.0.1", port)
        write(s, "GET /api/$id/ws HTTP/1.1\r\nHost: $host\r\nOrigin: $origin\r\n" *
                 "Connection: Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Version: 13\r\n" *
                 "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n")
        line = readline(s); close(s); parse(Int, split(line)[2])
    end
    with_hub() do hub
        id = NS.open_notebook!(hub, nbp; autorun = false)
        withenv("KAIMONSLATE_ALLOWED_HOSTS" => "slate.example.org") do
            @test status(hub.port, id, "slate.example.org", "https://slate.example.org") == 101
            @test status(hub.port, id, "slate.example.org", "https://elsewhere.example.org") == 403
        end
    end
end

# Pages of one notebook in its room, kept by the hub: the page in longest carries the hub's changes to
# the room. Every order of coming in, leaving and a socket closing names exactly one carrier, and the
# pages are told only when who carries, or how many are in, changes.
@testset "the hub names one of its pages in the room to carry its changes" begin
    RE = KaimonSlate.ReportEngine
    mk(id) = NS.LiveNotebook(id, tempname() * ".jl", RE.parse_report("#%% code id=a\na = 1\n"),
        RE.InProcessKernel(), 1, String[], String[], ReentrantLock(), Channel{String}[],
        ReentrantLock(), "", false, Dict{String,String}())
    nb = mk("roompages-1")
    a, b, c = Ref(:a), Ref(:b), Ref(:c)                  # three sockets
    @test NS.collab_carrier(nb) == (; page = "", pages = 0)
    @test NS.collab_page_in!(nb, a, "A") == (; page = "A", pages = 1, changed = true)
    @test NS.collab_page_in!(nb, b, "B") == (; page = "A", pages = 2, changed = true)
    @test NS.collab_page_in!(nb, a, "A").changed == false            # said twice: nothing to tell
    @test NS.collab_page_in!(nb, c, "C") == (; page = "A", pages = 3, changed = true)
    # The carrier leaves: the page in longest after it carries.
    @test NS.collab_page_out!(nb, "A") == (; page = "B", pages = 2, changed = true)
    @test NS.collab_page_out!(nb, "A").changed == false              # already out
    # It comes back: as the newest, so the carrier stays.
    @test NS.collab_page_in!(nb, a, "A") == (; page = "B", pages = 3, changed = true)
    # The carrier's socket closes; a page that reconnects on a new socket comes in as the newest.
    @test NS.collab_conn_closed!(nb, b) == (; page = "C", pages = 2, changed = true)
    b2 = Ref(:b2)
    @test NS.collab_page_in!(nb, b2, "B") == (; page = "C", pages = 3, changed = true)
    # A socket that held no page in the room closes: nothing to tell.
    @test NS.collab_conn_closed!(nb, Ref(:none)).changed == false
    # A page in already whose socket reconnects before the old one is seen to close keeps its place,
    # on the new socket; the old one closing then takes nothing out.
    a2 = Ref(:a2)
    @test NS.collab_page_in!(nb, a2, "A") == (; page = "C", pages = 3, changed = false)
    @test NS.collab_conn_closed!(nb, a).changed == false
    @test NS.collab_carrier(nb) == (; page = "C", pages = 3)
    # Several leaving at once, from different tasks: the room ends empty and is forgotten.
    @sync for p in ("A", "B", "C"); Threads.@spawn NS.collab_page_out!(nb, p); end
    @test NS.collab_carrier(nb) == (; page = "", pages = 0)
    @test !haskey(NS._ROOM_PAGES, nb.id)
    # Notebooks are separate rooms.
    other = mk("roompages-2")
    NS.collab_page_in!(nb, a, "A"); NS.collab_page_in!(other, b, "B")
    @test NS.collab_carrier(nb).page == "A" && NS.collab_carrier(other).page == "B"
    NS.collab_conn_closed!(nb, a); NS.collab_conn_closed!(other, b)
end

# The same over the pages' own sockets to a running hub: a page that comes in is told who carries, the
# others hear when that changes, and a page whose socket closes is taken out.
@testset "pages say over their socket that they are in the room, and are told who carries" begin
    HTTP, JSON = NS.HTTP, NS.JSON
    nbp = tempname() * ".jl"; write(nbp, "#%% code id=a\na = 1\n")
    with_hub() do hub
        id = NS.open_notebook!(hub, nbp; autorun = false)
        url = "ws://127.0.0.1:$(hub.port)/api/$id/ws"
        # A page: its socket's carrier messages in a channel, and a way to send.
        function page(f)
            heard = Channel{Any}(32)
            HTTP.WebSockets.open(url) do ws
                @async try
                    for msg in ws
                        m = JSON.parse(String(msg))
                        get(m, "t", "") == "carrier" && put!(heard, (m["page"], m["pages"]))
                    end
                catch
                end
                f(m -> HTTP.WebSockets.send(ws, JSON.json(m)), heard)
            end
        end
        next(ch) = (t = Timer(_ -> close(ch), 10); v = try; take!(ch); catch; :timeout; end; close(t); v)
        page() do sendA, heardA
            sendA(Dict("t" => "room", "page" => "A", "in" => true))
            @test next(heardA) == ("A", 1)                     # announced, and told on coming in
            @test next(heardA) == ("A", 1)
            page() do sendB, heardB
                sendB(Dict("t" => "room", "page" => "B", "in" => true))
                @test next(heardA) == ("A", 2)                 # the others hear one more is in
                @test ("A", 2) in (next(heardB), next(heardB))
            end
            # B's socket closed: A is told it is the only page in the room.
            @test next(heardA) == ("A", 1)
            sendA(Dict("t" => "room", "page" => "A", "in" => false))
            @test next(heardA) == ("", 0)
        end
        @test NS.collab_carrier(hub.notebooks[id]) == (; page = "", pages = 0)
    end
end

# The dependency graph shows cells whose text the page has not committed: the hub works out their links
# on a copy of the notebook, which stays as it was.
@testset "the graph's draft cells get their links without the notebook changing" begin
    HTTP, JSON = NS.HTTP, NS.JSON
    src = "#%% code id=a\na = 1\n\n#%% code id=b\nb = 2\n\n#%% code id=c\nc = a + 1\n"
    nbp = tempname() * ".jl"; write(nbp, src)
    with_hub() do hub
        id = NS.open_notebook!(hub, nbp; autorun = false)
        saved = read(nbp, String)
        ask(drafts) = JSON.parse(String(HTTP.post("http://127.0.0.1:$(hub.port)/api/$id/dag/drafts",
                                                  ["Content-Type" => "application/json"], JSON.json(Dict("drafts" => drafts))).body))["cells"]
        @test ask(Dict())["c"]["deps"] == ["a"]
        # A draft's links and names come from its text.
        r = ask(Dict("c" => "c = b * 2\nd = c"))
        @test r["c"]["deps"] == ["b"] && r["c"]["defs"] == ["c", "d"]
        # A draft that stops defining a name takes its readers' links to it away.
        @test isempty(ask(Dict("a" => "z = 1"))["c"]["deps"])
        nb = hub.notebooks[id]
        c = nb.report.cells[findfirst(x -> x.id == "c", nb.report.cells)]
        @test strip(c.source) == "c = a + 1" && collect(c.deps) == ["a"]
        @test read(nbp, String) == saved
    end
end

# A hosted hub's page sockets are let in by the knowledge base when they open, and stay open; when a
# person's access ends, the knowledge base says so with the secret the two share, and the hub closes
# that person's sockets alone, with a reason the page shows. Asking the knowledge base's check again
# with each socket's cookie does the same for anyone it now refuses.
@testset "a hosted hub closes the page sockets of people whose access ended" begin
    HTTP, JSON = NS.HTTP, NS.JSON
    nbp = tempname() * ".jl"; write(nbp, "#%% code id=a\na = 1\n")
    withenv("KAIMONSLATE_HOSTED" => "zemi", "KAIMONSLATE_HOSTED_SECRET" => "s3cret") do
        with_hub() do hub
            id = NS.open_notebook!(hub, nbp; autorun = false)
            url = "ws://127.0.0.1:$(hub.port)/api/$id/ws"
            # A page of person `user`, in the room as `page`: what it was told, and how its socket ended.
            function page(f, user, page)
                heard, ended = Channel{Any}(32), Channel{Any}(1)
                t = @async try
                    HTTP.WebSockets.open(url; headers = ["X-Zemi-User" => user, "Cookie" => "zemi_hosted=c-$user"]) do ws
                        HTTP.WebSockets.send(ws, JSON.json(Dict("t" => "room", "page" => page, "in" => true)))
                        r = @async try
                            for msg in ws
                                m = JSON.parse(String(msg))
                                get(m, "t", "") == "carrier" && put!(heard, (m["page"], m["pages"]))
                            end
                            # The loop can end quietly when the socket closes before it reads the close
                            # frame; the frame is kept on the socket.
                            cb = ws.closebody
                            put!(ended, cb === nothing ? (1000, "") : (cb.code, cb.reason))
                        catch e
                            put!(ended, e isa HTTP.WebSockets.WebSocketError ? (e.message.code, e.message.reason) : e)
                        end
                        f(heard, ended)
                        wait(r)
                    end
                catch
                end
                return t
            end
            next(ch) = (t = Timer(_ -> close(ch), 10); v = try; take!(ch); catch; :timeout; end; close(t); v)
            post(headers, users) = HTTP.post("http://127.0.0.1:$(hub.port)/api/collab/access-ended",
                                             ["Content-Type" => "application/json", headers...], JSON.json(Dict("users" => users));
                                             status_exception = false)
            a_heard, a_ended, b_heard, b_ended = Channel{Any}(1), Channel{Any}(1), Channel{Any}(1), Channel{Any}(1)
            done = Channel{Any}(2)
            page("4", "A") do heard, ended; put!(a_heard, heard); put!(a_ended, ended); take!(done); end
            ah = take!(a_heard); @test next(ah) == ("A", 1)
            page("5", "B") do heard, ended; put!(b_heard, heard); put!(b_ended, ended); take!(done); end
            bh = take!(b_heard); ae, be = take!(a_ended), take!(b_ended)
            @test timedwait(() -> length(NS._SOCKET_PEOPLE) == 2, 5.0) == :ok
            # Without the secret, or with another, nothing closes.
            @test post([], ["4"]).status == 403
            @test post(["X-Zemi-Hub-Secret" => "nope!!"], ["4"]).status == 403
            @test !isready(ae) && !isready(be)
            # With it: person 4's socket closes and says why; 5's stays, and its page now carries.
            r = post(["X-Zemi-Hub-Secret" => "s3cret"], ["4"])
            @test r.status == 200 && JSON.parse(String(r.body))["closed"] == 1
            @test next(ae) == (NS.COLLAB_ACCESS_ENDED, "You are no longer a member of this notebook's project")
            @test ("B", 1) in (next(bh), next(bh), next(bh))
            @test !isready(be)
            @test timedwait(() -> length(NS._SOCKET_PEOPLE) == 1, 5.0) == :ok
            # Asking the check again: a cookie it no longer knows closes that socket as a lapsed sign-in.
            @test NS.collab_recheck_sockets!("unused"; ask = cookie -> cookie == "c-5" ? :signin : :ok) == 1
            @test next(be) == (NS.COLLAB_SIGNIN_ENDED, "Your sign-in to this notebook's project has lapsed")
            @test timedwait(() -> isempty(NS._SOCKET_PEOPLE), 5.0) == :ok
            put!(done, 1); put!(done, 1)
        end
    end
    # Not a hosted hub: the route refuses whatever is sent.
    withenv("KAIMONSLATE_HOSTED" => nothing, "KAIMONSLATE_HOSTED_SECRET" => "s3cret") do
        req = NS.HTTP.Request("POST", "/api/collab/access-ended", ["X-Zemi-Hub-Secret" => "s3cret"], """{"users":["4"]}""")
        @test NS.collab_access_ended(req).status == 403
    end
end

@testset "a client is behind only when its queue has waited, not when a burst is queued" begin
    # A fast reply arrives as a burst of small messages, queued faster than the page's writer is
    # scheduled. That is not a slow client, and the burst goes through whole.
    t0 = 1000.0
    c = NS.SseClient(256)
    for i in 1:40; NS._deliver!(c, "agent:delta $i", 7; now = t0); end
    @test Base.n_avail(c.ch) == 40
    # Nothing taken for longer than the limit: patches stop, and ONE version token stands in for
    # them. The reply's complete copy is what repairs the streamed text, so it still arrives.
    later = t0 + NS.SSE_BEHIND_S + 1
    NS._deliver!(c, "agent:delta 41", 7; now = later)
    NS._deliver!(c, "agent:delta 42", 7; now = later)
    NS._deliver!(c, "agent:final", 7; essential = true, now = later)
    got = String[]
    while isready(c.ch); push!(got, take!(c.ch)); end
    @test got[41:end] == ["7", "agent:final"]
    # Short of capacity, so a put never blocks the broadcaster.
    full = NS.SseClient(256)
    for i in 1:245; put!(full.ch, "x"); end
    NS._deliver!(full, "agent:final", 7; essential = true, now = t0)
    @test Base.n_avail(full.ch) == 245
end
