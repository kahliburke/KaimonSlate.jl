# The layout source of an exporter (`slide_layout`) and the regions: the box of each block and of each
# region of the slides PDF, from the marks of the slides preamble, and the warnings about the regions.
include("slides_helpers.jl")

@testset "layout source" begin
    # The layout source of an exporter (`slide_layout`): the box of each block and of each region of
    # the slides PDF, from the marks of the slides preamble.
    @testset "layout source: blocks in reading order, in the page, as wide as their column" begin
        src = "#%% md id=a\n## A\n\nA paragraph.\n\n- one\n- two\n\n> A key message.\n\n" *
              ":::: columns\n::: column\nLeft one.\n\nLeft two.\n:::\n::: column\nRight one.\n:::\n::::\n\n" *
              "| a | b |\n|---|---|\n| 1 | 2 |\n\n```julia\nx = 1\n```\n"
        b = only(NS.slide_layout(_mknb(src))).blocks
        @test [x.index for x in b] == 1:8
        @test [x.kind for x in b] == ["prose", "prose", "key-message", "prose", "prose", "prose", "table", "code"]
        @test [x.path for x in b] == [[], [], [], [(1, 1)], [(1, 1)], [(1, 2)], [], []]
        @test all(x -> x.cell == "a" && x.frag == 1 && x.row == 1 && x.page == 1, b)
        @test occursin("A key message", b[3].src)
        inpage(q) = q.x >= 0 && q.y >= 0 && q.x + q.w <= 1920 && q.y + q.h <= 1080
        over(p, q) = p.x < q.x + q.w - 1 && q.x < p.x + p.w - 1 && p.y < q.y + q.h - 1 && q.y < p.y + p.h - 1
        @test all(x -> inpage(x.box), b)
        @test !any(over(b[i].box, b[j].box) for i in eachindex(b) for j in i+1:lastindex(b))
        # Reading order: down the page, and column 1 before column 2 at the same height.
        flow = b[[1, 2, 3, 4, 7, 8]]
        @test issorted([x.box.y for x in flow])
        @test b[4].box.y < b[5].box.y && b[6].box.y ≈ b[4].box.y && b[6].box.x > b[4].box.x + b[4].box.w
        # A block is as wide as its column: the body less the padding of a markdown cell, or its `::: column`.
        s = NS.deck_settings("", "").values
        body = 1920 - 2 * 120 - 2 * 16
        @test all(x -> x.box.w ≈ body && x.box.x ≈ 120 + 16, b[[1, 2, 3, 7, 8]])
        @test all(x -> x.box.w ≈ (body - s["columns"]["gap"].value) / 2, b[4:6])
        # The text size of a block, and the columns and the rows of the table.
        @test b[1].size ≈ s["text"]["size"].value
        @test b[7].size ≈ s["text"]["size"].value * s["table"]["text-size"].value
        @test length(b[7].cols) == 2 && length(b[7].rows) == 2
        @test sum(b[7].cols) ≈ b[7].box.w && sum(b[7].rows) ≈ b[7].box.h
        @test all(x -> x.cols === nothing && x.rows === nothing, b[1:6])
    end

    @testset "layout source: the body of a center slide is as wide as its content" begin
        # As on the live deck, a filled block of a `layout=center` slide is as wide as the widest line
        # of the body and centred, not as wide as the page. A line wider than the body fills it.
        src = "#%% md id=a layout=center\n## A\n\nThe body of a centre slide is centred on the slide.\n\n" *
              "> **One message.**\n\n```julia\nx = 1\n```\n\n" *
              "#%% md id=b layout=center\n## B\n\n" * repeat("A line that is wider than the body of the slide. ", 4) *
              "\n\n> **One message.**\n"
        short, long = NS.slide_layout(_mknb(src))
        p, k, c = short.blocks
        @test (p.kind, k.kind, c.kind) == ("prose", "key-message", "code")
        @test 500 < p.box.w < 1200 && k.box.w ≈ p.box.w && c.box.w ≈ p.box.w
        @test all(x -> x.box.x + x.box.w / 2 ≈ 960, short.blocks)
        @test all(x -> x.box.w ≈ 1920 - 2 * 120 - 2 * 16, long.blocks)
    end

    # The marks take no space: the pages and the fit of each page are the same with and without them.
    @testset "layout source: the marks change no page and no fit" begin
        list = join(("- item $i of a long list" for i in 1:18), "\n")
        nb = _mknb("#%% md id=a\n## A\n\nText.\n\n#%% md id=b\n## B\n\n$list\n")
        dir = NS._build_slides_project(nb)
        try
            doc = joinpath(dir, "doc.typ")
            off, on = NS._typst_query(doc, "<slate>"), NS._typst_query(doc, "<slate>"; marks = true)
            @test [r["kind"] for r in off] == ["fit", "fit"]      # no mark without the input
            @test [r for r in on if r["kind"] == "fit"] == off
            @test off[1]["s"] == 1 && off[2]["s"] < 1
            @test count(r -> r["kind"] == "block", on) == 2 && count(r -> r["kind"] == "region", on) == 2
        finally
            rm(dir; recursive = true, force = true)
        end
    end

    @testset "layout source: the regions of the title slide, the title of a slide" begin
        tc = NS._title_cell("# The title\n\n### The subtitle\n\nThe byline\non two lines\n\nOne more line.\n")
        @test (tc.title, tc.subtitle, tc.byline, tc.rest) == ("The title", "The subtitle", "The byline on two lines", "One more line.")
        html = KaimonSlate.ReportRender.markdown_html(tc.marked)
        @test occursin(r"<slate-subtitle>\s*<h3[^>]*>The subtitle</h3>\s*</slate-subtitle>", html)
        @test occursin(r"<slate-byline>\s*<p>The byline\s+on two lines</p>\s*</slate-byline>", html)
        src = "#%% md id=t title\n# The title\n\n### The subtitle\n\nThe byline\n\nOne more line.\n\n" *
              "#%% md id=abs abstract\nThe abstract.\n\n#%% md id=a\n## A\n\nText.\n"
        # The live deck gets the regions as elements.
        cells = RE.parse_report(src).cells
        @test occursin("<slate-byline>", NS.cell_json(cells[1])["output"]) && occursin("<slate-abstract>", NS.cell_json(cells[2])["output"])
        # The text of a region is plain text: a byline in emphasis is no caption.
        out = NS.cell_json(RE.parse_report("#%% md id=t title\n# Deck\n\n*An Author, 2026*\n").cells[1])["output"]
        @test occursin("<slate-byline>", out) && !occursin("<slate-caption>", out)
        L = NS.slide_layout(_mknb(src))
        r = L[1].regions
        @test [x.name for x in r] == ["title", "subtitle", "byline", "abstract"]
        @test all(x -> x.page == 1, r)
        @test all(r[i].box.y + r[i].box.h <= r[i+1].box.y + 1 for i in 1:3)
        # The sizes and the spacing of the live title slide: the title at 0.94 em with 0.2 of its size
        # below it, the subtitle at the size of its heading level with 0.08 of its size above it, the
        # byline at the body size just below the subtitle.
        s = NS.deck_settings("", "").values
        S, h3 = s["text"]["size"].value, s["heading"]["h3"].value
        @test r[1].size ≈ 0.94S && r[2].size ≈ h3 * S && r[3].size ≈ S
        @test r[2].box.y - (r[1].box.y + r[1].box.h) ≈ 0.2 * 0.94S + 0.08 * h3 * S atol = 0.1
        @test r[3].box.y ≈ r[2].box.y + r[2].box.h atol = 0.1
        L2 = NS.slide_layout(_mknb(replace(src, "### The subtitle" => "## The subtitle")))
        @test L2[1].regions[2].size ≈ s["heading"]["h2"].value * S
        # The line of the title cell that is no region is a block of the title slide, below the regions.
        rest = only(L[1].blocks)
        @test (rest.cell, rest.frag, rest.page, rest.kind) == ("t", 0, 1, "prose") && occursin("One more line", rest.src)
        @test rest.box.y >= r[4].box.y + r[4].box.h - 1
        # A content slide: its title is a region above its blocks, at the size of its heading.
        t = only(L[2].regions)
        s = NS.deck_settings("", "").values
        @test t.name == "title" && t.page == 2 && t.size ≈ s["text"]["size"].value * s["heading"]["h2"].value
        @test t.box.y + t.box.h <= only(L[2].blocks).box.y
    end

    # cmarker reads a footnote only when its definition is in the same call, and a link reference too.
    @testset "layout source: footnotes and link definitions in a split cell" begin
        R = KaimonSlate.ReportRender
        md = "One[^a] and [a link][ref].\n\n- two[^b]\n\nThree.\n\n[^a]: Note a.\n\n[^b]: Note b.\n\n[ref]: https://example.com\n"
        parts = R._md_split(md)
        @test [p.kind for p in parts] == ["prose", "prose", "prose"]
        @test startswith(parts[1].text, "[^a]: Note a.\n\nOne[^a]") && !occursin("Note b", parts[1].text)
        @test startswith(parts[2].text, "[^b]: Note b.\n\n- two[^b]")
        @test all(p -> endswith(p.text, "[ref]: https://example.com"), parts) && !occursin("Note", parts[3].text)
        # Two blocks that refer to one footnote stay one block.
        two = "One[^a].\n\nTwo[^a].\n\n[^a]: Note a.\n"
        @test R._md_split(two) == [(kind = "prose", text = two)]
        nb = _mknb("#%% md id=a\n## A\n\n$md")
        @test length(only(NS.slide_layout(nb)).blocks) == 3
        dir = NS._build_slides_project(nb)
        try
            pdf = joinpath(dir, "out.pdf")
            NS._typst_compile(joinpath(dir, "doc.typ"), pdf)
            text = read(`$(Poppler_jll.pdftotext()) $pdf -`, String)
            @test occursin("Note a.", text) && occursin("Note b.", text)
            @test !occursin("[^", text) && !occursin("[ref]", text)
        finally
            rm(dir; recursive = true, force = true)
        end
    end

    @testset "layout source: a region that is out of place gives an export warning that names its slide" begin
        function warns(tpl, src = "#%% md id=a\n## A\n\nText.\n")
            nb = _mknb(src)
            nb.deck_template = (; hash = "h", source = tpl, settings = "", files = Dict{String,Vector{UInt8}}(), body_width = nothing)
            return last(NS._export_pdf_report(nb; layout = "slides"))
        end
        @test isempty(warns(""))
        # A deck template that draws the title over the first block of the body.
        slide(title) = "#let slide(body, layout: none, title: none, n: none) = page({ $title; fit(body) })\n"
        over = slide("place(top + left, block(width: 100%, region(\"title\", title)))")
        @test warns(over) == ["Slide 1: the title region is over a block of cell a."]
        # A title in a box that is too low for it.
        @test "Slide 1: the title region is out of its area." in warns(slide("box(width: 100%, height: 10 * u, region(\"title\", title))"))
        # The PDF draws no page for a slide that holds only the H1 of the document title, so page 1 holds
        # slide 2: the warning names the slide.
        @test warns(over, "#%% md id=h\n# Deck\n\n#%% md id=a\n## A\n\nText.\n") == ["Slide 2: the title region is over a block of cell a."]
    end

    # The layout check of the warnings is a second Typst run (a query with the marks on). When only
    # that run fails, the export still gives the PDF, the other warnings, and one warning with the
    # reason. When the compile fails, its error is the error of the export.
    @testset "a slides PDF whose layout check fails is still made, with a warning" begin
        nb = _mknb("#%% md id=a\n## A\n\nText.\n")
        # A deck template that stops Typst only with the marks on, and a deck setting that warns.
        tpl = "#if sys.inputs.at(\"slate-marks\", default: \"0\") == \"1\" { panic(\"slate-probe-marks\") }\n"
        nb.deck_template = (; hash = "q", source = tpl, settings = "[text]\nslate_no_key = 1\n", files = Dict{String,Vector{UInt8}}(),
                            body_width = nothing)
        pdf, ws = NS._export_pdf_report(nb; layout = "slides")
        @test String(pdf[1:4]) == "%PDF"
        @test length(ws) == 2 && occursin("slate_no_key", ws[1]) && occursin("slate-probe-marks", ws[2])
        nb.deck_template = (; nb.deck_template..., source = "#panic(\"slate-probe-all\")\n")
        @test_throws r"typst compile failed.*slate-probe-all"s NS._export_pdf_report(nb; layout = "slides")
    end
end

# The box of a figure block is the picture as the fit draws it, not its column.
@testset "layout source: the box of a figure is the drawn picture" begin
    nb = _hooknb("#%% code id=lf1\nFigHook.Svg()\n\n#%% md id=lf2\nText.\n")
    fig, text = only(NS.slide_layout(nb)).blocks
    @test (fig.kind, fig.cell, fig.index, fig.src) == ("figure", "lf1", 1, nothing)
    @test fig.box.w ≈ 1680 && fig.box.h ≈ 100 && fig.box.x ≈ 120          # the picture of the hook: 1680 by 100 u
    @test text.box.y >= fig.box.y + fig.box.h
end

# The live deck renders a `Markdown.MD` output as markdown, so the PDF splits it as a markdown cell.
@testset "layout source: a markdown output gives one block for each top-level node" begin
    nb = _hooknb("#%% code id=mo\nimport Markdown\nMarkdown.parse(\"One.\\n\\n> A key message.\\n\\n- a\\n- b\\n\")\n")
    b = only(NS.slide_layout(nb)).blocks
    @test [x.kind for x in b] == ["prose", "key-message", "prose"]
    @test all(x -> x.cell == "mo" && x.page == 1, b) && [x.index for x in b] == 1:3
    @test occursin("A key message", b[2].src) && issorted([x.box.y for x in b])
    # A `Markdown.MD` value alone in its paragraph is prose on the page and in the PDF, not a figure.
    nb = _hooknb("#%% code id=u\nusing Markdown\n\n#%% md id=m\n{{ Markdown.parse(\"Some *text*.\") }}\n")
    @test !occursin("<slate-figure>", NS.cell_json(nb.report.cells[2])["output"])
    @test [b.kind for sl in NS.slide_layout(nb) for b in sl.blocks if b.cell == "m"] == ["prose"]
end

# The figure record of a picture narrower than its column has the top left corner of the drawn picture,
# which the live deck puts in the centre of the column: for a picture that `fit` sizes and for one with
# a height of its own. It had the x of the column, and the y of the bottom for a picture with a height.
@testset "slides PDF: the box of a picture is the drawn picture" begin
    root = mktempdir()
    write(joinpath(root, "pic.svg"), """<svg xmlns="http://www.w3.org/2000/svg" width="400" height="200"><rect width="400" height="200" fill="red"/></svg>""")
    nb = _hooknb("#%% md id=f\n## F\n\n![](pic.svg)\n\n#%% md id=h\n## H\n\n![](pic.svg){height=150}\n")
    nb.report.meta["assetbase"] = root
    boxes = [only(b.box for b in s.blocks if b.kind == "figure") for s in NS.slide_layout(nb)]
    # The column of a markdown cell of the base deck at 16:9 is 1648 u wide, from x = 136.
    @test boxes[1].x ≈ 136 + (1648 - 400) / 2 && boxes[1].w ≈ 400 && boxes[1].h ≈ 200
    @test boxes[2].x ≈ 136 + (1648 - boxes[2].w) / 2 && boxes[2].w ≈ 2 * boxes[2].h
    @test boxes[2].y ≈ boxes[1].y
end

# An SVG with only a `viewBox` has no natural size: the live deck draws it as wide as its column, so the
# PDF does too, not at the viewBox width. An SVG with one absolute side keeps it and takes the other
# side from the viewBox aspect, as a browser does; Typst gives that side the viewBox size.
@testset "slides PDF: an SVG has the size that a browser gives it" begin
    root = mktempdir()
    svg(attrs) = """<svg xmlns="http://www.w3.org/2000/svg" $attrs><rect width="600" height="132" stroke-width="2" fill="red"/></svg>"""
    write(joinpath(root, "vb.svg"), svg("viewBox='0 0 1500 132'"))
    write(joinpath(root, "w.svg"), svg("viewBox='0 0 600 132' width='300'"))
    write(joinpath(root, "h.svg"), svg("viewBox='0,0,600,132' height='66'"))
    nb = _hooknb("#%% md id=v\n## V\n\n![](vb.svg)\n\n#%% md id=w\n## W\n\n![](w.svg)\n\n#%% md id=h\n## H\n\n![](h.svg)\n")
    nb.report.meta["assetbase"] = root
    vb, w, h = [only(b.box for b in s.blocks if b.kind == "figure") for s in NS.slide_layout(nb)]
    # The column of a markdown cell of the base deck at 16:9 is 1648 u wide, from x = 136.
    @test vb.x ≈ 136 && vb.w ≈ 1648 && vb.h ≈ 1648 * 132 / 1500
    @test w.w ≈ 300 && w.h ≈ 66
    @test h.w ≈ 300 && h.h ≈ 66
end
