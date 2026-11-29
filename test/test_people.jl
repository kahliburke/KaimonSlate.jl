# Several people in one notebook: who called a `slate_on` handler, who is in the notebook, and an emit
# for one person's pages only. Two page sockets stand in for two people's browsers.
using ReTest
using HTTP
import KaimonSlate.NotebookServer as NS
const RE = NS.ReportEngine

function people_notebook(id)
    nb = NS.LiveNotebook(id, "/tmp/$id.jl", RE.parse_report("x = 1"; title = id),
        RE.InProcessKernel(), 1, String[], String[], ReentrantLock(), Channel{String}[],
        ReentrantLock(), "", false, Dict{String,String}())
    return nb, RE.report_module(nb.report)
end

# A page socket of `person`'s, registered with notebook `nb`.
function page!(nb, person)
    c = NS._wsconn(64)
    NS._ws_register!(nb, c)
    lock(() -> (NS._WS_PEOPLE[c] = person), NS._WS_PEOPLE_LOCK)
    return c
end

# The frames queued on a page socket (nothing drains them here).
frames(c) = (v = String[]; while isready(c.out); push!(v, take!(c.out)); end; v)

const ADA = (; id = "dev:Ada", name = "Ada")
const BEA = (; id = "dev:Bea", name = "Bea")

@testset "people" begin
    @testset "a handler is told who called, and only by the hub" begin
        nb, m = people_notebook("people-caller")
        Core.eval(m, :(slate_on("who", a -> slate_caller())))
        r = NS._do_slate_call(nb, "who", Dict{String,Any}("caller" => Dict("id" => "zemi:1", "name" => "Mallory")); caller = ADA)
        @test r["ok"] && r["value"] == ADA                 # what the page sends does not decide it
        @test NS._do_slate_call(nb, "who", Dict{String,Any}(); caller = BEA)["value"] == BEA
        @test NS._do_slate_call(nb, "who", Dict{String,Any}())["value"] === nothing
        @test Core.eval(m, :(slate_caller())) === nothing  # outside a handler
    end

    @testset "who is in the notebook" begin
        nb, m = people_notebook("people-here")
        heard = Any[]
        Core.eval(m, :(slate_on("slate:people", a -> push!($heard, [p.name for p in a.people]))))
        a1 = page!(nb, ADA); a2 = page!(nb, ADA); b = page!(nb, BEA)
        @test [p.id for p in NS.notebook_people(nb)] == ["dev:Ada", "dev:Bea"]      # each once
        NS._do_slate_call(nb, "slate:people", Dict{String,Any}("people" => NS.people_json(nb)))
        @test last(heard) == ["Ada", "Bea"]
        @test [p.name for p in Core.eval(m, :(slate_people()))] == ["Ada", "Bea"]
        NS._ws_unregister!(nb, b)
        @test [p.id for p in NS.notebook_people(nb)] == ["dev:Ada"]
        # Any call carries who is here, so a notebook that missed a change is put right by the next.
        Core.eval(m, :(slate_on("noop", a -> nothing)))
        NS._do_slate_call(nb, "noop", Dict{String,Any}(); caller = ADA)
        @test [p.name for p in Core.eval(m, :(slate_people()))] == ["Ada"]
        foreach(c -> NS._ws_unregister!(nb, c), (a1, a2))
        # A notebook with no `slate:people` handler has still been told.
        nb2, _ = people_notebook("people-quiet")
        @test NS._do_slate_call(nb2, "slate:people", Dict{String,Any}("people" => Any[]))["ok"]
    end

    @testset "a notebook hears whose access ended" begin
        nb, m = people_notebook("people-ended")
        heard = Any[]
        Core.eval(m, :(slate_on("slate:access_ended", a -> push!($heard, [(p.id, p.name) for p in a.people]))))
        quiet, _ = people_notebook("people-ended-quiet")
        gone = [(; user = "5", name = "Bea", live = nb), (; user = "5", name = "Bea", live = nb),
                (; user = "6", name = "", live = quiet), (; user = "7", name = "Cy", live = nothing)]
        tasks = NS.access_ended!(gone)
        @test length(tasks) == 2
        foreach(wait, tasks)
        @test heard == [[("zemi:5", "Bea")]]                   # each person once, with the id slate_caller gives
        @test NS._do_slate_call(quiet, "slate:access_ended", Dict{String,Any}("people" => Any[]))["ok"]
    end

    @testset "an emit for one person reaches only their pages" begin
        nb, m = people_notebook("people-emit")
        a1 = page!(nb, ADA); a2 = page!(nb, ADA); b = page!(nb, BEA)
        NS._ws_emit!(nb, "cards" * RE.EMIT_TO_SEP * "dev:Ada", ["As", "Kd"])
        NS._ws_emit!(nb, "board", ["2c"])
        fa1, fa2, fb = frames(a1), frames(a2), frames(b)
        @test fa1 == fa2
        @test length(fa1) == 2 && occursin("\"channel\":\"cards\"", fa1[1]) && occursin("As", fa1[1])
        @test length(fb) == 1 && occursin("\"channel\":\"board\"", fb[1])
        @test !any(f -> occursin("As", f), fb)
        foreach(c -> NS._ws_unregister!(nb, c), (a1, a2, b))
    end

    @testset "slate_emit's `to`" begin
        @test RE._emit_channel("cards", nothing) == "cards"
        @test RE._emit_channel("cards", "dev:Ada") == "cards\x1edev:Ada"
        @test RE._emit_channel("cards", ADA) == "cards\x1edev:Ada"
        @test NS.emit_target("cards\x1edev:Ada") == ("cards", "dev:Ada")
        @test NS.emit_target("cards") == ("cards", nothing)
    end

    @testset "whose page a socket opens" begin
        @test match(NS._WS_RE, "/api/nb/ws").captures[1] == "nb"
        @test match(NS._WS_RE, "/api/nb/ws?as=Bea").captures[1] == "nb"    # the page's `as` reaches the hub
        req(target, headers = Pair{String,String}[]) = HTTP.Request("GET", target, headers)
        withenv("KAIMONSLATE_HOSTED" => nothing, "KAIMONSLATE_DEV_PEOPLE" => nothing) do
            @test NS.ws_person(req("/api/nb/ws?as=Bea")).id == "local"       # no switch: the hub's user
            @test NS.ws_person(req("/api/nb/ws", ["X-Zemi-User" => "7"])).id == "local"
        end
        withenv("KAIMONSLATE_HOSTED" => nothing, "KAIMONSLATE_DEV_PEOPLE" => "1") do
            @test NS.ws_person(req("/api/nb/ws?as=Bea")) == BEA
            @test NS.ws_person(req("/api/nb/ws")).id == "local"
        end
        withenv("KAIMONSLATE_HOSTED" => "zemi", "KAIMONSLATE_DEV_PEOPLE" => "1") do
            @test NS.ws_person(req("/api/nb/ws?as=Bea", ["X-Zemi-User" => "7", "X-Zemi-Name" => "Rowan"])) ==
                  (; id = "zemi:7", name = "Rowan")                          # hosted: never `as`
            @test NS.ws_person(req("/api/nb/ws?as=Bea")).id == ""
        end
    end
end
