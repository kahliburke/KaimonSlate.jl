# The shared fit: one search for the text scale and the figure scale of each slide, on the live deck
# and in the slides PDF, and a warning for each slide at the floor. test/js/fit_search.mjs runs the
# search of the live deck.
include("slides_helpers.jl")

@testset "shared fit" begin
    @testset "the PDF deck fits each slide and records the fit" begin
        # The fixture deck at 16:9 and at 4:3, with four slides added: a figure that shares a tall
        # slide with text, a portrait figure alone whose drawn height is measured, a slide of text
        # that is taller than the page at full size, and a data table of 35 rows, which shrinks with the
        # text. One `typst query` per ratio reads the fit records of `fit` (label `<slate>`).
        fixture = read(joinpath(@__DIR__, "fixtures", "deck_fixture.jl"), String)
        svg(w, h) = """<svg xmlns="http://www.w3.org/2000/svg" width="$w" height="$h"><rect width="$w" height="$h" fill="#38c"/></svg>"""
        table = NS._typst_table(Dict("columns" => [Dict("name" => "n"), Dict("name" => "square")],
                                     "rows" => [[i, i^2] for i in 1:35]); theme = "deck")
        extra = """
        #slide(title: heading(level: 2)[A figure that shares the slide])[
        Two lines of text above the figure make this slide taller than the page at full size, so
        that the text and the figure share the shrink of the slide.

        #figureimg("wide.svg")
        ]
        #slide[#layout(sz => [#metadata(measure(block(width: sz.width, figureimg("tall.svg"))).height / SLIDE_H) <figcap>])]
        #slide(title: heading(level: 2)[A tall slide of text])[
        #for i in range(20) [Line #i of a slide that is a little taller than the page at full size.\\ ]
        ]
        #slide(title: heading(level: 2)[A data table])[
        $table
        ]
        """
        function query(ratio)
            dir = NS._build_slides_project(_mknb(fixture); ratio)
            try
                write(joinpath(dir, "wide.svg"), svg(2400, 1200)); write(joinpath(dir, "tall.svg"), svg(300, 900))
                doc = joinpath(dir, "doc.typ")
                open(io -> print(io, extra), doc, "a")
                vals = NS._typst_query(doc, "selector(<slate>).or(<figcap>)")
                fits = filter(v -> v isa AbstractDict && v["kind"] == "fit", vals)
                return Dict(r["slide"] => r for r in fits), only(filter(v -> v isa Number, vals)), fits
            finally
                rm(dir; recursive = true, force = true)
            end
        end
        tie(r) = (1 + r["s"]) / 2
        fit, cap, recs = query("16:9")
        n = length(fit) - 4                                 # the pages of the fixture; the four added slides follow
        @test sort(collect(keys(fit))) == 1:n+4             # one page per slide: no slide breaks
        tall, atfloor, fig = fit[n+3], fit[13], fit[n+1]    # the added tall slide, fixture "…at the floor"
        @test 0.62 <= tall["s"] < 1 && tall["f"] >= tie(tall) && !tall["at_floor"]
        @test fit[n+4]["s"] < 1 && !fit[n+4]["at_floor"]    # the table shrinks with the text
        @test atfloor["at_floor"] && atfloor["s"] == 0.62
        @test count(r -> r["at_floor"], recs) == 1
        @test 0.62 <= fig["s"] < 1 && tie(fig) <= fig["f"] < 1 && !fig["at_floor"]   # the figure shrinks less than the text
        @test cap ≈ 0.7 atol = 0.01                          # a tall figure takes at most 0.7 of the slide height
        warns = NS._fit_warnings(recs)                       # the deck print's warnings: the number of the record
        @test length(warns) == 1 && startswith(only(warns), "Slide 13 ")
        # The header that carries the warnings to the page is ASCII, at most 21 lines of at most 300
        # characters.
        h = NS._warnings_header(vcat(["tëst"], fill("x"^400, 30)))
        l = JSON.parse(h)
        @test isascii(h) && length(l) == 21 && l[1] == "tëst" && length(l[2]) == 300 && occursin("11 more", l[21])
        # At 4:3 the slide unit is 1/1440 of the page width, as on the live canvas: the body text has
        # the same size in `u` as at 16:9.
        fit43, cap43, _ = query("4:3")
        @test fit43[2]["size"] ≈ fit[2]["size"] && fit43[2]["s"] == 1
        @test cap43 ≈ 0.7 atol = 0.01
    end

    # `fit.text = "fixed"`: a slide of text that is taller than the page keeps text scale 1 and is at the
    # floor. With "auto" the same slide gets smaller and fits. A slide with a tall picture still fits
    # with fixed text: the figure gets smaller.
    @testset "fixed text keeps the text scale at 1 in the PDF; figures still shrink" begin
        lines = join(("Line $i of a slide that is taller than the page." for i in 1:14), "\n\n")
        tall = """<svg xmlns="http://www.w3.org/2000/svg" width="300" height="900"><rect width="300" height="900" fill="#38c"/></svg>"""
        function fitrecs(set)
            nb = _assetnb("#%% md id=a\n## Tall\n\n$lines\n\n#%% md id=b\n## Figure\n\nOne line.\n\nTwo lines.\n\n" *
                          "Three lines.\n\n![](tall.svg)\n", "tall.svg" => tall)
            nb.report.meta["decksettings"] = set
            _with_project(nb) do dir
                recs = [r for r in NS._typst_query(joinpath(dir, "doc.typ"), "<slate>") if r isa AbstractDict && r["kind"] == "fit"]
                sort(recs; by = r -> r["slide"])
            end
        end
        (fixed, fig), (auto, _) = fitrecs("[fit]\ntext = \"fixed\"\n"), fitrecs("")
        @test fixed["s"] == 1 && fixed["at_floor"]
        @test auto["s"] < 1 && !auto["at_floor"]
        @test fig["s"] == 1 && fig["f"] < 1 && !fig["at_floor"]
    end
end

@testset "deck lengths: em for text, the slide unit for geometry" begin
    # The fit changes the text size only, so a deck length that must follow the text is in em and a
    # fixed one is in the slide unit (`--u` live, `u` in Typst), never in px, pt, mm or rem. This scans
    # the notebook.css rules whose selector starts with `.deck-slide`, the Typst slides preamble and a
    # data table of a slide (`_typst_table`).
    # It does not cover deck rules under other selectors (`.slide-title`, `.slide-body`,
    # `.deck-sheet`, `.cell.role-title`), the notebook rules that reach into a slide, or template
    # CSS. Markdown image sizes that the author writes (`mdlen`) stay as written.
    abslen = r"(?<![\w.])\d*\.?\d+(px|pt|mm|rem)\b"
    css = replace(read(joinpath(@__DIR__, "..", "src", "assets", "notebook.css"), String), r"/\*.*?\*/"s => "")
    rules = [m for m in eachmatch(r"(?:^|(?<=[{}]))\s*([^{}@]+?)\s*\{([^{}]*)\}", css) if startswith(m[1], ".deck-slide")]
    @test length(rules) > 100                          # the scan reads every rule, not a few
    bad = String[]
    for m in rules, d in split(m[2], ';')
        d = strip(d)
        startswith(d, "--u:") && continue              # the slide unit itself
        occursin(abslen, d) && push!(bad, "$(m[1]) { $d }")
    end
    @test isempty(bad)
    # An inline `max-width` of a deck image keeps its effect: only a picture that the fit gave `--fitw`
    # takes an `!important` width.
    img = [m for m in rules if occursin(":is(img, video)", m[1])]
    @test !isempty(img) && all(m -> !occursin(r"max-width[^;]*!important", m[2]) || occursin("[style*=\"--fitw\"]", m[1]), img)
    pre = split(NS._typst_preamble_slides("T"), '\n')
    @test isempty(filter(l -> occursin(abslen, l) && !occursin(r"#let (SLIDE_[WH]|mdlen)\b", l), pre))
    spec = Dict("columns" => [Dict("name" => "a")], "rows" => [[1], [2]],
                "opts" => Dict{String,Any}("title" => "T", "nrows" => 300))
    @test !occursin(abslen, NS._typst_table(spec; theme = "deck"))
end
