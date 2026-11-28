# The charts and pictures of a slide: the open tab draws a `{{ }}` chart and the chart of a code cell
# at their size on the live deck for the exports, and a markdown picture with a size of its own takes
# slide units on the live deck.
include("slides_helpers.jl")

# The chart of a `{{ }}` value has no bytes on the server: the open tab draws it for the export, at the
# width of the track of its grid cell. With no open tab, or with a tab that loaded an older page of
# Slate, the export leaves the chart out and says why. An older page draws the chart at the ECharts
# default size of 640 × 400 px, so its picture must not take the place of the track-wide one.
@testset "grid: a chart of a `{{ }}` value in a grid cell" begin
    nb = _mknb("#%% md id=g\n## G\n\n:::: {.grid columns=\"2fr 1fr\" gap=32}\n::: cell\n{{ c }}\n:::\n" *
               "::: cell\nText.\n:::\n::::\n")
    only(nb.report.cells).interp = [RE.CellOutput("", RE.MimeChunk[], Any[Dict("series" => Any[])], Any[], RE.BindSpec[],
                                                  "", nothing, nothing, 1.0)]
    geo = NS._slide_figure_geometry(nb, NS.notebook_deck_settings(nb), "16:9", 2, "daylight")
    cid, i, k, w, h = only(NS._interp_chart_targets(nb, geo))
    @test (cid, i, k) == ("g", 1, 0)
    @test w ≈ (1648 - 32) * 2 / 3 && h ≈ w / 2       # the 2fr track of the 1648 u body less the gap
    warns = String[]
    NS.exporter_deck(nb; warnings = warns)
    @test any(x -> occursin("No open tab", x) && endswith(x, "Cells: g."), warns)
    # A tab asked for the chart gets the track size and the slide styling; its picture is the value's.
    asked = []
    figs = NS._warm_interp_charts!(nb, NS._CompFigs(), String[], geo; present = true,
                                   draw = (c; kw...) -> (push!(asked, (c, NamedTuple(kw))); "<svg/>"))
    @test only(asked)[2].width ≈ w && only(asked)[2].present && figs[("g", NS._hook_slot(1))] == (codeunits("<svg/>"), "svg")
    warns = String[]
    figs = NS._warm_interp_charts!(nb, NS._CompFigs(), warns, geo; draw = (c; kw...) -> NS._STALE_TAB)
    @test isempty(figs) && occursin("Reload the tab", only(warns))
    # The tab draws the picture with the slide styling of the live deck: its font stack must not hold
    # a double quote, or the SVG is invalid and Typst stops the slides PDF (node, when available).
    node = Sys.which("node")
    node === nothing || @test success(`$node $(joinpath(@__DIR__, "js", "deck_chart_font.mjs"))`)
end

# The chart of a code cell fills its column on the live deck, at its notebook aspect and at most the
# figure cap high. The export asks the open tab for it at that size, so the slides PDF and an exporter
# do not draw it at its notebook size. A tab with an older page of Slate gives a warning.
@testset "a chart of a code cell on a slide is drawn for its column" begin
    nb = _mknb("#%% md id=h\n## Chart\n\n#%% code id=c\necho()\n\n#%% md id=cap caption\nA caption.\n")
    nb.report.cells[2].output = RE.CellOutput("", RE.MimeChunk[], Any[Dict("series" => Any[])], Any[], RE.BindSpec[],
                                              "", nothing, nothing, 1.0)
    geo = NS._slide_figure_geometry(nb, NS.notebook_deck_settings(nb), "16:9", 2, "daylight")
    asked = []
    figs = NS._warm_slide_charts!(nb, NS._CompFigs(), String[], geo;
                                  draw = (c; kw...) -> (push!(asked, (c, NamedTuple(kw))); "<svg/>"))
    c, kw = only(asked)
    @test c == "c" && kw.width ≈ geo.body && kw.height ≈ 0.7 * 1080
    @test figs[("c", NS._hook_slot(0))] == (codeunits("<svg/>"), "svg")
    warns = String[]
    @test isempty(NS._warm_slide_charts!(nb, NS._CompFigs(), warns, geo; draw = (c; kw...) -> NS._STALE_TAB))
    @test occursin("Reload the tab", only(warns))
end

# A markdown picture with a size of its own is as many slide units wide on the live deck as in the
# slides PDF, at each window size (node, when available).
@testset "a markdown picture with a size of its own takes slide units on the live deck" begin
    node = Sys.which("node")
    node === nothing || @test success(`$node $(joinpath(@__DIR__, "js", "deck_natural_img.mjs"))`)
end
