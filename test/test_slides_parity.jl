# The base parity: the base slides PDF copies the rhythm, the geometry, the tables and the list markers
# of the live base deck.
include("slides_helpers.jl")

@testset "base parity" begin
    # The base preamble copies the rhythm and the geometry of the live base deck: two paragraphs are
    # `text.line-height` + `text.paragraph-after` apart, a content slide shows its number at the
    # bottom right, and list items have the markers `•`, then `◦`, then `▪`.
    @testset "the base PDF: the paragraph gap of the settings, the slide number" begin
        # A mark inside the first line of each paragraph (at the start of a line, the comment would be
        # an HTML block that joins the two paragraphs).
        mark(k) = "<!--raw-typst #context [#metadata(here().position().y.pt()) <$k>]-->"
        set = "[text]\nparagraph-after = \"1em\"\n"
        nb = _mknb("#%% md id=a\n## A\n\nOne$(mark("p1")) line.\n\nThe$(mark("p2")) next line.\n\n" *
                   "#%% md id=l\n## List\n\n- top\n  - nested\n    - third\n")
        nb.deck_template = _tpl(; settings = set)
        _with_project(nb) do dir
            doc = joinpath(dir, "doc.typ")
            p1, p2 = NS._typst_query(doc, "selector(<p1>).or(<p2>)") ./ (720 / 1920)      # in u
            t = NS.deck_settings(set, "").values["text"]
            @test p2 - p1 ≈ t["size"].value * (t["line-height"] + t["paragraph-after"].value) atol = 0.5
            pdf = joinpath(dir, "out.pdf")
            NS._typst_compile(doc, pdf)
            num = match(r"xMin=\"([\d.]+)\" yMin=\"([\d.]+)\"[^>]*>1</word>", read(`$(Poppler_jll.pdftotext()) -bbox -f 1 -l 1 $pdf -`, String))
            @test num !== nothing && parse(Float64, num[1]) > 680 && parse(Float64, num[2]) > 380
            list = _pdftext(pdf)
            @test occursin(r"•\s*top", list) && occursin(r"◦\s*nested", list) && occursin(r"▪\s*third", list)
        end
    end

    # A table wider than its column: a column of hyphenated words can break after each hyphen, as in a
    # browser, so it gets less width than a column of words of the same length with no hyphen.
    @testset "the base PDF: a table column breaks its words after a hyphen" begin
        long(w) = join(fill(w, 12), " ")
        nb = _mknb("#%% md id=a\n## A\n\n| $(long("aaaaaaaaaa-bbbbbbbbbb")) | $(long("aaaaaaaaaaxbbbbbbbbbb")) |\n|---|---|\n| x | y |\n")
        _with_project(nb) do dir
            out = IOBuffer()
            NS._typst_run("query", joinpath(dir, "doc.typ"), ["table", "--field", "columns"]; out)
            w = [parse(Float64, chopsuffix(c, "fr")) for c in last(JSON.parse(String(take!(out))))]   # the table with its widths
            @test w[1] < 0.9 * w[2]
        end
    end

    # `text.sublist-size`: each nested list, bullets or numbers, is that factor of the list around it,
    # so the third level is the factor squared. The top level keeps the body size.
    @testset "the base PDF: text.sublist-size compounds on nested lists" begin
        mark(k) = "<!--raw-typst #context [#metadata(text.size / 1pt) <$k>]-->"
        nb = _mknb("#%% md id=l\n## List\n\nBody$(mark("p"))\n\n- top$(mark("l1"))\n  - nested$(mark("l2"))\n" *
                   "    - third$(mark("l3"))\n      1. fourth$(mark("l4"))\n")
        nb.report.meta["decksettings"] = "[text]\nsublist-size = \"0.8em\"\n"
        _with_project(nb) do dir
            p, l1, l2, l3, l4 = NS._typst_query(joinpath(dir, "doc.typ"), "selector(<p>).or(<l1>).or(<l2>).or(<l3>).or(<l4>)")
            @test l1 ≈ p && l2 ≈ 0.8p && l3 ≈ 0.64p && l4 ≈ 0.512p
        end
    end
end

# `table.rule-width = "0u"` gives rows with no rule and no room for it, on the live deck and in the PDF.
@testset "deck settings: table.rule-width 0u removes the rule and its room" begin
    s = NS.deck_settings("", "[table]\nrule-width = \"0u\"\n").values
    @test occursin("--deck-table-rule-width: calc(0 * var(--u));", NS.deck_settings_css(s))
    mark = "<!--raw-typst #context [#metadata(here().position().y.pt()) <after>]-->"
    got = map(("", "[table]\nrule-width = \"0u\"\n")) do set
        nb = _mknb("#%% md id=a\n## A\n\n| a | b |\n|---|---|\n| 1 | 2 |\n\nAfter$mark the table.\n")
        nb.deck_template = _tpl(; settings = set)
        _with_project(nb) do dir
            doc, pdf = joinpath(dir, "doc.typ"), joinpath(dir, "out.pdf")
            y = only(NS._typst_query(doc, "<after>")) / (720 / 1920)     # in u
            NS._typst_compile(doc, pdf)
            (y, count("stroke-width", read(`$(Poppler_jll.pdftocairo()) -svg -f 1 -l 1 $pdf -`, String)))
        end
    end
    @test got[1][1] - got[2][1] ≈ 2 * 2 atol = 0.01      # two rows, each 2 u shorter
    @test got[1][2] > 0 && got[2][2] == 0                # the base rules, then none
end
