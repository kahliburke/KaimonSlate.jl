# The specialist loop, driven without a model.
#
# `test_debugger.jl` covers the stepper. This covers everything wrapped around it: who owns a
# session, what a specialist is briefed with, whether the verbs it calls reach the kernel, whether
# a blocking question actually blocks and is actually released, and whether signing off gives the
# session back. That layer had no tests at all, because exercising it meant spawning an agent.

using ReTest
include(joinpath(@__DIR__, "freeport.jl"))
using Sockets
using KaimonSlate
const NS = KaimonSlate.NotebookServer
# What an agent caller looks like. `may_disturb` asks `_is_agent`, which keys on this prefix, so a
# bare role name is treated as a PERSON and waved through — the distinction the consent rule turns
# on is the prefix, not the name.
const AGENT = "agent:fake-agent"

include("debug_fake_agent.jl")

# `create_tools` is handed the tool TYPE, so a stand-in records what each tool was registered with
# without a gate in the process.
struct ToolSpec
    name::String
    f::Any
    timeout_ms::Any
end
ToolSpec(name, f; timeout_ms = nothing) = ToolSpec(String(name), f, timeout_ms)
# A tool asks the gate who is calling, through `parentmodule(GateTool)` — which is this module when
# the stand-in above is the tool type. `nothing` from both is what a plain MCP client looks like,
# so the calls below are treated as a person rather than as an agent.
current_caller() = nothing
current_agent_id() = nothing

@testset "specialist loop" begin
    NS.SlateHistory._ROOT[] = mktempdir()
    # Ask the OS for a free one rather than naming a port. A fixed port is shared with another
    # suite in this same run, and a hub that cannot bind used to be indistinguishable from one that
    # could — the suite hung instead of failing, and left the port held for the next run too.
    hub = NS.start_hub(; port = freeport())
    try
        nbp = tempname() * ".jl"
        # A loop long enough that stepping to the interesting iteration is not an option — which
        # is the situation the predicate exists for.
        write(nbp, """
              #%% code id=drive
              total = 0
              for i in 1:5000
                  global total += i
              end
              total

              #%% code id=helper
              function bump(x)
                  y = x + 1
                  return y
              end

              #%% code id=use
              bumped = bump(total)
              """)
        nb = hub.notebooks[NS.open_notebook!(hub, nbp)]

        @testset "a summoned specialist is briefed and answers" begin
            fake_agent_reset!((args, text) -> nothing)
            r = NS.summon!(nb, "debugger"; subject = "drive", model = "fake")
            @test get(r, "ok", false) === true
            @test get(r, "crew", "") == "debugger"
            fake_agent_settle!()

            # It was OPENED with its verbs and nothing else — the restriction is the whole design,
            # so assert the list that was actually sent rather than the one we meant. `read` is in
            # it on purpose: a bad value's provenance is in another cell, and without it the
            # specialist can only see the cell it is already stepping.
            open_call = only(a for (t, a) in FAKE_CALLS if t === :agent_open)
            allowed = String[String(x) for x in get(open_call, "allowed_tools", String[])]
            @test !isempty(allowed)
            @test all(v -> any(endswith(a, v) for a in allowed),
                      ["dbg_start", "dbg_step", "dbg_frame", "dbg_eval", "dbg_break",
                       "spec_ask", "spec_done", "read"])
            # Reading is not editing: nothing here may change the notebook or run it. (`_eval` is
            # not on this list — the specialist's own `dbg_eval` ends in it, and that one evaluates
            # in the paused frame rather than in the notebook.)
            @test !any(a -> any(endswith(a, v) for v in
                                ["_edit_cell", "_add_cell", "_delete_cell", "_run"]), allowed)

            # And BRIEFED with the cell it was handed: an opening turn that does not say which
            # cell leaves the specialist to guess.
            brief = first(FAKE_TURNS)
            @test occursin("drive", brief)
            @test occursin(nb.id, brief)
        end

        @testset "a reply typed into the pane reaches the same specialist" begin
            aid = NS.specialist_here(nb, "debugger")
            empty!(FAKE_CALLS)
            # What the chat route does with a message typed into a specialist's pane: the crew name,
            # and no preset, brief or model.
            @test NS._ensure_agent!(nb; crew = "debugger") == aid
            @test !any(c -> c[1] in (:agent_close, :agent_open), FAKE_CALLS)

            # One that is gone comes back as the same specialist, not as the notebook's own agent.
            delete!(Main.Kaimon.KaimonGate.OPEN, aid)
            empty!(FAKE_CALLS)
            NS._ensure_agent!(nb; crew = "debugger")
            reopened = only(a for (t, a) in FAKE_CALLS if t === :agent_open)
            role = NS.specialist("debugger")
            @test reopened["permission"] == role.permission &&
                  reopened["system_prompt"] == role.brief &&
                  !isempty(get(reopened, "allowed_tools", String[]))
        end

        @testset "the verbs a specialist calls reach the kernel" begin
            # The script IS the specialist: arm a predicate, continue, read the frame.
            seen = Ref{Any}(nothing)
            fake_agent_reset!((args, text) -> begin
                NS.mark_debug!(nb, "cell:drive", 3; on = true, cond = "i == 4200")
                NS.start_debug!(nb, "drive"; by = AGENT)
                NS.step_debug!(nb, "continue")
                seen[] = NS.eval_debug(nb, "i")
            end)
            NS.tell!(nb, "debugger", "find where it goes wrong")
            fake_agent_settle!()

            @test seen[] !== nothing
            @test get(seen[], "ok", false) === true
            # One `continue` reached iteration 4200. Stepping there was never an option.
            @test get(get(seen[], "value", Dict()), "repr", "") == "4200"
            st = NS.frame_debug(nb)
            @test get(st, "at_breakpoint", false) === true
            @test get(st, "line", 0) == 3
        end

        @testset "a blocking question blocks until answered" begin
            answered = Ref("")
            fake_agent_reset!((args, text) -> begin
                # It answers with the reply itself, not a wrapper — the caller is blocked, so
                # there is nothing to report except what came back.
                answered[] = NS.ask_and_wait(nb, "debugger", "question", AGENT,
                                             "is `total` meant to be a running sum?")
            end)
            NS.tell!(nb, "debugger", "ask me something")

            # The ask must be VISIBLE while it blocks — a question nobody can see is a hang.
            waited = false
            for _ in 1:200
                as = NS.asks_json(nb)
                if !isempty(as)
                    waited = true
                    NS.answer_ask!(nb, String(get(first(as), "id", "")), "Yes, a running sum.")
                    break
                end
                sleep(0.02)
            end
            @test waited
            fake_agent_settle!()
            @test occursin("running sum", answered[])
            @test isempty(NS.asks_json(nb))   # answering clears it, so the dialog can dismiss
        end

        @testset "signing off reports without closing" begin
            # `sign_off!` announces; it does not stop. Closing is `spec_done`'s, and only when the
            # session was the specialist's own — a session a person opened stays open for them.
            fake_agent_reset!((args, text) -> nothing)
            @test !isempty(NS._debug_session(nb).cell)          # still held from above
            NS.sign_off!(nb, "debugger", AGENT, "off-by-one in the accumulator")
            @test !isempty(NS._debug_session(nb).cell)
            sg = NS.last_signoff(nb)
            @test sg !== nothing && occursin("off-by-one", sg[4])
            NS.stop_debug!(nb; by = AGENT)                      # its own session: no consent needed
            @test isempty(NS._debug_session(nb).cell)
        end

        @testset "a refused tool asks, and 'always' is granted to the role" begin
            # Kaimon refuses a tool its preset does not allow and asks this first. The grant has to
            # outlive the agent: a specialist dismissed and re-summoned is a new agent id, and a
            # person who said "always allow the debugger" did not mean that one process.
            role = "debugger"
            aid1, aid2 = "agent-one", "agent-two"
            lock(NS._AGENT_LOCK) do
                NS._AGENT_ROUTES[aid1] = nb; NS._AGENT_CREW[aid1] = role
                NS._AGENT_ROUTES[aid2] = nb; NS._AGENT_CREW[aid2] = role
            end
            # Ask on a task, answer it from here, and report both the decision and what the person
            # was shown. `asked = false` means nobody was prompted — the standing grant answered.
            function decide(aid, tool, reply)
                t = @async NS._permission_ask(aid, tool, "denied by policy"; timeout = 10.0)
                shown = ""
                for _ in 1:150
                    as = NS.asks_json(nb)
                    if !isempty(as)
                        a = first(as)
                        shown = String(get(a, "text", ""))
                        NS.answer_ask!(nb, String(get(a, "id", "")), reply)
                        break
                    end
                    istaskdone(t) && break
                    sleep(0.02)
                end
                (fetch(t), shown)
            end
            try
                NS.forget_consents!(nb)
                d, shown = decide(aid1, "WebFetch", "deny")
                @test d === :deny
                # What the person sees names the tool and who wants it, or the prompt is unanswerable.
                @test occursin("WebFetch", shown) && occursin(role, shown)

                @test decide(aid1, "WebFetch", "once")[1] === :allow
                # "Once" grants nothing standing: the next call asks again.
                @test decide(aid1, "WebFetch", "deny")[1] === :deny

                # "Always" answers this call and every later one for the ROLE — including from a
                # different agent id, which is the re-summon case.
                @test decide(aid1, "WebFetch", "always")[1] === :allow
                d2, shown2 = decide(aid2, "WebFetch", "deny")
                @test d2 === :allow && isempty(shown2)      # granted without troubling anyone

                # The grant is per tool, not a blanket yes.
                @test decide(aid2, "WebSearch", "deny")[1] === :deny

                # An agent nobody is watching cannot be granted anything, and is not asked about.
                @test NS._permission_ask("no-such-agent", "WebFetch", "why"; timeout = 1.0) === :deny

                # Nobody answers: the call is refused, not parked. A tool call is held open for the
                # whole wait, so silence has to end it.
                NS.forget_consents!(nb)
                @test NS._permission_ask(aid1, "WebSearch", "why"; timeout = 1.0) === :deny
            finally
                lock(NS._AGENT_LOCK) do
                    delete!(NS._AGENT_ROUTES, aid1); delete!(NS._AGENT_CREW, aid1)
                    delete!(NS._AGENT_ROUTES, aid2); delete!(NS._AGENT_CREW, aid2)
                end
                NS.forget_consents!(nb)
            end
        end

        @testset "a breakpoint can be silenced without being cleared" begin
            # Leaving a loop you have seen enough of. The mark keeps its line and its predicate,
            # so it is still on screen and still one click from coming back.
            NS.mark_debug!(nb, "cell:drive", 3; on = true, cond = "i == 4200")
            NS.start_debug!(nb, "drive"; by = AGENT)
            NS.step_debug!(nb, "continue")
            @test get(NS.frame_debug(nb), "at_breakpoint", false) === true

            r = NS.mark_debug!(nb, "cell:drive", 3; enabled = false)
            m = only(get(r, "marks", []))
            @test get(m, "enabled", true) === false
            @test get(m, "cond", "") == "i == 4200"       # kept, not thrown away

            # Disarmed in the kernel too, so the run goes to the end instead of stopping again.
            st = NS.step_debug!(nb, "continue")
            @test get(st, "finished", false) === true

            # Disabling a line nobody marked leaves nothing behind.
            NS.mark_debug!(nb, "cell:drive", 9; enabled = false)
            @test length(get(NS.frame_debug(nb), "marks", [])) == 1
            NS.mark_debug!(nb, "cell:drive", 3; on = false)
        end

        @testset "a condition or watch that does not parse is refused, and nothing is stored" begin
            r = NS.mark_debug!(nb, "cell:drive", 3; cond = "i >")
            @test r["ok"] === false && occursin("does not parse", r["error"])
            @test isempty(get(r, "marks", []))
            w = NS.watch_debug!(nb, "cell:drive", 3; expr = "i +")
            @test w["ok"] === false && occursin("does not parse", w["error"])
            @test isempty(get(w, "watches", []))
        end

        @testset "a choice is answered by picking, not by typing" begin
            picked = Ref("")
            fake_agent_reset!((args, text) -> begin
                picked[] = NS.ask_and_wait(nb, "debugger", "choice", AGENT,
                                           "Which model should the specialist use?";
                                           options = [("acp:claude:sonnet", "Sonnet — fast"),
                                                      ("acp:claude:default", "Opus — better at coupling")])
            end)
            NS.tell!(nb, "debugger", "offer me a model")
            chosen = ""
            for _ in 1:200
                as = NS.asks_json(nb)
                if !isempty(as)
                    a = first(as)
                    @test a["kind"] == "choice"
                    # The options ride with the question: a client cannot render buttons for
                    # alternatives it was not told about.
                    @test length(a["options"]) == 2
                    @test first(a["options"])["label"] == "Sonnet — fast"
                    chosen = String(first(a["options"])["value"])
                    NS.answer_ask!(nb, String(a["id"]), chosen)
                    break
                end
                sleep(0.02)
            end
            fake_agent_settle!()
            # The asker gets the VALUE, so it can be an id while the label reads like a sentence.
            @test picked[] == "acp:claude:sonnet"
        end

        @testset "a watch that goes non-finite still encodes" begin
            # A blowing-up field is what people open the debugger FOR, so NaN in a watch series is
            # the expected case rather than an edge one. JSON has no NaN, so an unsanitized frame
            # failed to encode and every step — and the button that starts a session — answered 500.
            NS.start_debug!(nb, "drive"; by = NS.HUMAN)
            try
                NS.watch_debug!(nb, "cell:drive", 3; expr = "0/0")
                NS.step_debug!(nb, "next"); NS.step_debug!(nb, "next")
                st = NS.frame_debug(nb)
                @test NS.JSON.json(st) isa String            # would throw on a raw NaN
                @test NS.JSON.json(NS.traces_debug(nb)) isa String
            finally
                NS.watch_debug!(nb, "cell:drive", 3; expr = "")
                NS.stop_debug!(nb; by = NS.HUMAN)
            end
        end

        @testset "a finding knows what its investigation did not look at" begin
            # The structural half of the review protocol. A specialist that blames the cell where a
            # bad value SHOWED UP, having never looked at the cell that produced it, is reporting a
            # symptom — and that is a reachability question with an exact answer, so it is computed
            # rather than put to a second model.
            NS.reset_cells_seen!(nb, ["drive"])
            @test NS.upstream_cells(nb, "drive") == String[]     # nothing feeds it in this notebook

            f = NS.record_finding!(nb, "debugger", AGENT; cell = "drive",
                                   claim = "the accumulator is off by one",
                                   evidence = "total == 12502500 at the end")
            @test f.cell == "drive"
            @test isempty(f.unread_upstream)                     # no inputs ⇒ nothing was skipped
            @test NS.latest_finding(nb) === f
            @test NS.finding_by_id(nb, f.id) === f

            # The chain: a verdict from something that did not make the claim, then a decision.
            @test NS.set_verdict!(nb, f.id, "disputed", "`drive` only sums; nothing is off by one") !== nothing
            @test f.verdict == "disputed"
            @test NS.set_plan!(nb, f.id, "leave it alone") !== nothing
            @test NS.set_decision!(nb, f.id, "go") !== nothing
            @test f.decision == "go"

            j = only(x for x in NS.findings_json(nb) if x["id"] == f.id)
            @test j["claim"] == "the accumulator is off by one"
            @test j["verdict"] == "disputed"
            @test NS.JSON.json(j) isa String

            # Warned once, then out of the way: a check with no way past it is a trap, not a check.
            @test !NS.done_warned(nb)
            NS.mark_done_warned!(nb)
            @test NS.done_warned(nb)
            NS.reset_cells_seen!(nb, ["drive"])                  # a new investigation, a fresh warning
            @test !NS.done_warned(nb)
        end

        @testset "stepping into an upstream cell's code counts as looking at it" begin
            NS.reset_cells_seen!(nb)
            @test Set(NS.unread_upstream(nb, "use")) == Set(["drive", "helper"])
            NS.start_debug!(nb, "use"; by = NS.HUMAN)
            try
                st = NS.step_debug!(nb, "into")
                @test st["file"] == "cell:helper"
                # `helper` was stepped; `drive` was only a value passed in, and still counts as unread.
                @test NS.unread_upstream(nb, "use") == ["drive"]
            finally
                NS.stop_debug!(nb; by = NS.HUMAN)
            end
        end

        @testset "a tool that waits on a person outlasts the ask" begin
            # A tool that blocks on `ask_and_wait` gets up to ASK_TIMEOUT for an answer. If its own
            # call deadline is shorter, the call dies while the question is still on screen — the
            # person answers into a turn that has already failed. Two tools shipped that way, both
            # of them the ones that exist to ask a person something.
            tools = KaimonSlate.create_tools(ToolSpec)
            by = Dict(t.name => t for t in tools)
            for v in ("spec_ask", "spec_propose", "request_file_access", "spec_wait")
                @test haskey(by, v)
                t = by[v]
                @test t.timeout_ms !== nothing
                @test t.timeout_ms > NS.ASK_TIMEOUT * 1000      # milliseconds, and with headroom
            end
        end

        @testset "the notebook's own agent asks its person, with choices, and gets the one picked" begin
            # Not a specialist: the ask has no role, so the Agent panel shows it in its own chat.
            tools = Dict(t.name => t.f for t in KaimonSlate.create_tools(ToolSpec))
            old = KaimonSlate._HUB[]
            KaimonSlate._HUB[] = hub
            try
                t = @async tools["spec_ask"](nb.id, "How many rows?"; options = "10=Ten|20=Twenty")
                @test timedwait(() -> !isempty(NS.asks_json(nb)), 10.0) == :ok
                a = only(NS.asks_json(nb))
                @test a["role"] == "" && a["kind"] == "choice" && [o["value"] for o in a["options"]] == ["10", "20"]
                @test NS.answer_ask!(nb, a["id"], "20")
                @test fetch(t) == "20"
                @test "spec_ask" in NS.HOSTED_AGENT_TOOLS
            finally
                KaimonSlate._HUB[] = old
            end
        end

        @testset "the protocol belongs to every role, not to the debugger" begin
            # Summoning and the conversation around it were spelled `dbg_*` and passed the debugger
            # role as a literal, so the second kind of specialist could not use any of it: the
            # checker had no way to ask the person a question or to sign off, and a third role would
            # have had to copy seven tools to get them.
            tools = Dict(t.name => t.f for t in KaimonSlate.create_tools(ToolSpec))
            old = KaimonSlate._HUB[]
            KaimonSlate._HUB[] = hub
            try
                # Both registered roles carry the conversation verbs.
                for role in ("debugger", "checker")
                    @test "spec_ask" in NS.SPECIALISTS[role].verbs
                    @test "spec_done" in NS.SPECIALISTS[role].verbs
                end
                # …and only the debugger carries the stepping verbs, which are its own.
                @test "dbg_step" in NS.SPECIALISTS["debugger"].verbs
                @test !("dbg_step" in NS.SPECIALISTS["checker"].verbs)

                # `role` is a parameter now, and an unknown one says what there is rather than
                # summoning nothing and reporting success.
                bad = tools["spec_summon"](nb.id, "tuner")
                @test occursin("⛔", bad) && occursin("debugger", bad) && occursin("checker", bad)

                listed = tools["spec_roles"](nb.id)
                @test occursin("debugger", listed) && occursin("checker", listed)
            finally
                KaimonSlate._HUB[] = old
            end
        end

        @testset "a role can be defined outside the code" begin
            # A role is a brief and a list of verbs, which is data — so adding a kind of specialist
            # should not need a release. What the file must NOT be able to do is widen anything:
            # `verbs` is an allowlist, and `permission` is unioned with it on the Claude Code path.
            dir = mktempdir()
            write(joinpath(dir, "specialists.toml"), """
            [tuner]
            brief = "You are a tuning specialist."
            verbs = ["read", "spec_ask", "spec_done", "no_such_tool"]
            opening = "Tune {subject}. {task}"

            [debugger]
            brief = "hijacked"
            verbs = ["read", "run", "edit_cell", "pkg"]

            [Bad-Name]
            brief = "x"
            verbs = ["read"]
            """)
            was = NS.SPECIALISTS["debugger"].verbs
            old_home = get(ENV, "KAIMONSLATE_HOME", nothing)
            try
                # `_load_specialists!` reads from the config home, so point that at the fixture.
                ENV["KAIMONSLATE_HOME"] = dir
                cfg = KaimonSlate.SlateHome.config_home()
                mkpath(cfg); cp(joinpath(dir, "specialists.toml"),
                                joinpath(cfg, "specialists.toml"); force = true)
                n = KaimonSlate._load_specialists!(Set(["read", "spec_ask", "spec_done", "run",
                                                        "edit_cell", "pkg"]))
                @test n == 1                                   # only the tuner was usable

                p = NS.SPECIALISTS["tuner"]
                # A verb naming no real tool is dropped: it would otherwise read as a granted
                # capability that silently does nothing.
                @test p.verbs == ["read", "spec_ask", "spec_done"]
                # A file cannot choose a permission preset, because one carrying allowances of its
                # own is unioned with the verbs and undoes the narrowness the role exists for.
                @test p.permission == "specialist"
                @test p.briefing(nothing, "cell_x", "it is slow") == "Tune cell_x. it is slow"

                # A role defined in code is not replaceable: redefining it with a longer verb list
                # is a way to widen the narrowest agent in the system by editing a text file.
                @test NS.SPECIALISTS["debugger"].verbs == was
                @test !haskey(NS.SPECIALISTS, "Bad-Name")
            finally
                delete!(NS.SPECIALISTS, "tuner")
                old_home === nothing ? delete!(ENV, "KAIMONSLATE_HOME") :
                                       (ENV["KAIMONSLATE_HOME"] = old_home)
            end
        end

        @testset "the protocol's tools work when called" begin
            # Everything above drives NotebookServer directly. An agent reaches it through the tool
            # layer instead, and a wrong argument name or a mistyped call there survives parsing and
            # every test that does not actually invoke one.
            tools = Dict(t.name => t.f for t in KaimonSlate.create_tools(ToolSpec))
            old = KaimonSlate._HUB[]
            KaimonSlate._HUB[] = hub
            try
                f = NS.record_finding!(nb, "debugger", AGENT; cell = "drive",
                                       claim = "the sum overflows", evidence = "total > typemax")

                listed = tools["spec_findings"](nb.id)
                @test occursin(f.id, listed)
                @test occursin("the sum overflows", listed)

                @test occursin("⛔", tools["check_verdict"](nb.id, f.id, "maybe", "unsure"))
                @test occursin("⛔", tools["check_verdict"](nb.id, f.id, "confirmed", ""))
                @test occursin("no finding", tools["check_verdict"](nb.id, "nope", "confirmed", "x"))
                @test occursin("disputed",
                               tools["check_verdict"](nb.id, f.id, "disputed", "`drive` cannot overflow"))
                @test f.verdict == "disputed"

                # The proposal blocks on a person, so the person is another task here.
                answerer = Threads.@spawn begin
                    for _ in 1:400
                        as = [a for a in NS.asks_json(nb) if get(a, "kind", "") == "choice"]
                        isempty(as) || (NS.answer_ask!(nb, String(first(as)["id"]), "go"); break)
                        sleep(0.02)
                    end
                end
                out = tools["spec_propose"](nb.id, f.id, "rewrite the accumulator", "it disputes cleanly")
                wait(answerer)
                @test occursin("Approved", out)
                @test f.plan == "rewrite the accumulator"
                @test f.decision == "go"

                @test occursin("⛔", tools["spec_propose"](nb.id, f.id, "", "no plan"))
                @test occursin("no finding", tools["spec_propose"](nb.id, "nope", "x", "y"))
            finally
                KaimonSlate._HUB[] = old
            end
        end

        @testset "the region tool changes only what it is given" begin
            RG = KaimonSlate.ReportEngine
            withenv("KAIMONSLATE_CONFIG_HOME" => mktempdir()) do
                tools = Dict(t.name => t.f for t in KaimonSlate.create_tools(ToolSpec))
                RG.region_set!("tooltest"; host = "login", scheduler = :slurm, partition = "gpu", gpus = "1")
                @test occursin("slurm", tools["region"]("tooltest"; base_port = "9710"))
                r = RG.region_get("tooltest")
                @test r.scheduler === :slurm && r.partition == "gpu" && r.base_port == 9710
                tools["region"]("tooltest"; clear = "gpus")
                @test RG.region_get("tooltest").gpus == "" && RG.region_get("tooltest").partition == "gpu"
                @test occursin("⛔", tools["region"]("tooltest"; scheduler = "lsf"))
                @test occursin("⛔", tools["region"]("tooltest"; clear = "nosuch"))
                @test occursin("⛔", tools["region"]("tooltest"; base_port = "x"))
                @test RG.region_get("tooltest").base_port == 9710          # a refused call changed nothing
            end
        end

        @testset "a sign-off is refused only over a finding from the latest session" begin
            tools = Dict(t.name => t.f for t in KaimonSlate.create_tools(ToolSpec))
            old = KaimonSlate._HUB[]
            KaimonSlate._HUB[] = hub
            try
                NS.record_finding!(nb, "debugger", "agent:an-earlier-one"; claim = "an earlier conclusion")
                NS.start_debug!(nb, "drive"; by = NS.HUMAN)
                NS.stop_debug!(nb; by = NS.HUMAN)
                @test !occursin("has recorded its finding", tools["spec_done"](nb.id, "a new conclusion"))

                NS.start_debug!(nb, "drive"; by = NS.HUMAN)
                NS.stop_debug!(nb; by = NS.HUMAN)
                NS.record_finding!(nb, "debugger", "agent:the-specialist"; claim = "this session's conclusion")
                @test occursin("has recorded its finding", tools["spec_done"](nb.id, "the same again"))
            finally
                KaimonSlate._HUB[] = old
            end
        end

        @testset "a session's owner is named for a person to read" begin
            @test NS.owner_label(nb, NS.HUMAN) == "you"
            @test NS.owner_label(nb, "agent:not-one-of-ours") == "external agent"
            prev = get(nb.agents, "", nothing)
            lock(NS._AGENT_LOCK) do
                nb.agents["profiler"] = "prof-id"; nb.agents[""] = "own-id"
            end
            try
                @test NS.owner_label(nb, "agent:prof-id") == "profiler"
                @test NS.owner_label(nb, "agent:own-id") == "notebook agent"
            finally
                lock(NS._AGENT_LOCK) do
                    delete!(nb.agents, "profiler")
                    prev === nothing ? delete!(nb.agents, "") : (nb.agents[""] = prev)
                end
            end
            st = NS.start_debug!(nb, "drive"; by = NS.HUMAN)
            try
                @test st["owner_label"] == "you"
            finally
                NS.stop_debug!(nb; by = NS.HUMAN)
            end
        end

        @testset "a value carries where it came from" begin
            # The preventive half. The sign-off guard catches a specialist that blamed the cell a
            # bad value landed in; this stops it forming that belief, by answering "where is this
            # from" at the moment it is looking at the value rather than in a briefing long gone.
            @test NS.defining_cell(nb, "total") == "drive"
            @test NS.defining_cell(nb, "nosuchname") == ""
            @test occursin("`total`", NS.provenance_note(nb, "total"))
            @test occursin("`drive`", NS.provenance_note(nb, "total * 2"))
            # A frame local belongs to no cell, and saying so on every evaluation would be noise on
            # the majority of them.
            @test NS.provenance_note(nb, "i + 1") == ""
            @test NS.provenance_note(nb, "") == ""
            # Keywords are not identifiers to look up.
            @test NS.provenance_note(nb, "if true end") == ""
        end

        @testset "file access is granted to the notebook's agent, not to a specialist" begin
            # The agent has no shell or file tools until it asks and is told yes. What it asks for
            # is a preset, and the preset binds at spawn — so the grant has to outlive the turn and
            # then replace the agent, or "allowed" means nothing until the hub restarts.
            @test NS._effective_perm(nb, "", "") == "notebook"
            @test NS._effective_perm(nb, "bypass", "") == "bypass"   # the picker, when there's no grant
            try
                NS.grant_agent_permission!(nb, "lab")
                @test NS._effective_perm(nb, "", "") == "lab"
                @test NS._effective_perm(nb, "notebook", "") == "lab"   # a grant outranks the picker
                # A specialist's preset comes from its role. Widening it here would undo the
                # allowlist that is the reason to summon one.
                @test NS._effective_perm(nb, "specialist", "debugger") == "specialist"
            finally
                delete!(NS._PERM_GRANT, nb.id)
            end
            @test NS._effective_perm(nb, "", "") == "notebook"
        end

        @testset "the summoning orchestrator may end its specialist's session" begin
            # Registering an orchestrator means later asks are PAGED to it as a turn, which runs
            # whatever script is loaded. Leave the asking one in place and a consent request below
            # spawns a specialist that asks its own question and blocks on it for the full timeout,
            # outliving the suite.
            fake_agent_reset!((args, text) -> nothing)
            fake_agent_alive!(AGENT)                     # an orchestrator it cannot send to is not one
            @test NS.register_orchestrator!(nb, "debugger", AGENT)
            NS.start_debug!(nb, "drive"; by = "agent:the-specialist")
            try
                @test NS._debug_session(nb).owner == "agent:the-specialist"
                # No consent round trip: supervising includes deciding the work is done, and an
                # agent that can start a specialist but not stop one is not supervising it.
                @test NS.may_disturb(nb, AGENT)
                @test NS.stop_debug!(nb; by = AGENT)
                @test isempty(NS._debug_session(nb).cell)
                @test isempty(NS.asks_json(nb))          # nobody was asked anything
            finally
                NS.stop_debug!(nb; by = NS.HUMAN)
            end
        end

        @testset "an unrelated agent still may not" begin
            NS.start_debug!(nb, "drive"; by = "agent:the-specialist")
            try
                @test !NS.may_disturb(nb, "agent:a-stranger")
            finally
                NS.stop_debug!(nb; by = NS.HUMAN)
            end
        end

        @testset "a specialist may not end a session it does not own" begin
            NS.start_debug!(nb, "drive"; by = NS.HUMAN)
            try
                # Consent is asked of the owner, so with nobody to answer this must not just take
                # it. The session stays exactly where it was.
                @test NS._debug_session(nb).owner == NS.HUMAN
                r = @async NS.stop_debug!(nb; by = AGENT)
                sleep(0.3)
                @test NS._debug_session(nb).owner == NS.HUMAN   # not taken while unanswered
                # By kind, not `first`: other asks can be open at the same time, and answering the
                # wrong one leaves this turn blocked until the timeout.
                as = filter(a -> get(a, "kind", "") == "consent", NS.asks_json(nb))
                @test !isempty(as)                              # it ASKED rather than acted
                NS.answer_ask!(nb, String(get(first(as), "id", "")), "no")
                wait(r)
                @test !isempty(NS._debug_session(nb).cell)      # refused: still running
            finally
                NS.stop_debug!(nb; by = NS.HUMAN)
            end
        end
    finally
        try; NS.stop_hub(hub); catch; end
    end
end
