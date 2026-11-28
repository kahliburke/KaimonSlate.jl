# The base parity: the base slides PDF copies the rhythm, the geometry, the tables and the list markers
# of the live base deck.
include("slides_helpers.jl")

@testset "base parity" begin
    # The base preamble copies the rhythm and the geometry of the live base deck: two paragraphs are
    # `text.line-height` + `text.paragraph-after` apart, and a content slide shows its number at the
    # bottom right. A second slide holds a table wider than its column, which takes the other branch of
    # the column widths.
    @testset "the base PDF: the paragraph gap of the settings, the slide number" begin
        # A mark inside the first line of each paragraph (at the start of a line, the comment would be
        # an HTML block that joins the two paragraphs).
        mark(k) = "<!--raw-typst #context [#metadata(here().position().y.pt()) <$k>]-->"
        set = "[text]\nparagraph-after = \"1em\"\n"
        long = join(fill("word", 30), " ")
        wide = "| $long | $long | x |\n|---|---|---|\n| a | b | c |\n"
        nb = _mknb("#%% md id=a\n## A\n\nOne$(mark("p1")) line.\n\nThe$(mark("p2")) next line.\n\n#%% md id=b\n## B\n\n$wide")
        nb.deck_template = (; hash = "h", source = "", settings = set, files = Dict{String,Vector{UInt8}}(), body_width = nothing)
        dir = NS._build_slides_project(nb)
        try
            doc = joinpath(dir, "doc.typ")
            y(k) = only(NS._typst_query(doc, "<$k>")) / (720 / 1920)      # in u
            t = NS.deck_settings(set, "").values["text"]
            @test y("p2") - y("p1") ≈ t["size"].value * (t["line-height"] + t["paragraph-after"].value) atol = 0.5
            pdf = joinpath(dir, "out.pdf")
            NS._typst_compile(doc, pdf)
            num = match(r"xMin=\"([\d.]+)\" yMin=\"([\d.]+)\"[^>]*>1</word>", read(`$(Poppler_jll.pdftotext()) -bbox -f 1 -l 1 $pdf -`, String))
            @test num !== nothing && parse(Float64, num[1]) > 680 && parse(Float64, num[2]) > 380
        finally
            rm(dir; recursive = true, force = true)
        end
    end

    # A table wider than its column: a column of hyphenated words can break after each hyphen, as in a
    # browser, so it gets less width than a column of words of the same length with no hyphen.
    @testset "the base PDF: a table column breaks its words after a hyphen" begin
        long(w) = join(fill(w, 12), " ")
        nb = _mknb("#%% md id=a\n## A\n\n| $(long("aaaaaaaaaa-bbbbbbbbbb")) | $(long("aaaaaaaaaaxbbbbbbbbbb")) |\n|---|---|\n| x | y |\n")
        dir = NS._build_slides_project(nb)
        try
            out = IOBuffer()
            NS._typst_run("query", joinpath(dir, "doc.typ"), ["table", "--field", "columns"]; out)
            w = [parse(Float64, chopsuffix(c, "fr")) for c in last(JSON.parse(String(take!(out))))]   # the table with its widths
            @test w[1] < 0.9 * w[2]
        finally
            rm(dir; recursive = true, force = true)
        end
    end
end

# `table.rule-width = "0u"` gives rows with no rule and no room for it, on the live deck and in the PDF.
@testset "deck settings: table.rule-width 0u removes the rule and its room" begin
    s = NS.deck_settings("", "[table]\nrule-width = \"0u\"\n").values
    @test occursin("--deck-table-rule-width: calc(0 * var(--u));", NS.deck_settings_css(s))
    css = read(joinpath(@__DIR__, "..", "src", "assets", "notebook.css"), String)
    @test occursin(":is(th, td) { border: none; border-bottom: var(--deck-table-rule-width) solid", css)
    mark = "<!--raw-typst #context [#metadata(here().position().y.pt()) <after>]-->"
    got = map(("", "[table]\nrule-width = \"0u\"\n")) do set
        nb = _mknb("#%% md id=a\n## A\n\n| a | b |\n|---|---|\n| 1 | 2 |\n\nAfter$mark the table.\n")
        nb.deck_template = (; hash = "h", source = "", settings = set, files = Dict{String,Vector{UInt8}}(), body_width = nothing)
        dir = NS._build_slides_project(nb)
        try
            doc, pdf = joinpath(dir, "doc.typ"), joinpath(dir, "out.pdf")
            y = only(NS._typst_query(doc, "<after>")) / (720 / 1920)     # in u
            NS._typst_compile(doc, pdf)
            (y, count("stroke-width", read(`$(Poppler_jll.pdftocairo()) -svg -f 1 -l 1 $pdf -`, String)))
        finally
            rm(dir; recursive = true, force = true)
        end
    end
    @test got[1][1] - got[2][1] ≈ 2 * 2 atol = 0.01      # two rows, each 2 u shorter
    @test got[1][2] > 0 && got[2][2] == 0                # the base rules, then none
end

# The base slides PDF marks list items as the live deck does: `•`, then `◦`, then `▪`.
@testset "slides PDF: the list markers of the live deck" begin
    f = tempname() * ".pdf"
    write(f, NS.export_pdf(_mknb("#%% md id=l\n## List\n\n- top\n  - nested\n    - third\n"); layout = "slides"))
    t = try read(`$(Poppler_jll.pdftotext()) $f -`, String) finally rm(f) end
    @test occursin(r"•\s*top", t) && occursin(r"◦\s*nested", t) && occursin(r"▪\s*third", t)
end
