# The slide model: the slides of a notebook with their layout, title and column groups
# (`slide_deck`), and the `slide` and `slidecols` calls that reach the slides PDF.
include("slides_helpers.jl")

@testset "slide model" begin
    @testset "slide_deck: layout, title, frags, transition, auto, notes" begin
        src = """
        #%% md id=a layout=title transition=zoom auto=5
        # Hello *world*

        body one

        #%% md id=b notes
        say hello

        #%% md id=c
        ## Plain

        - x

        #%% code id=d column=2
        1 + 1

        #%% md id=e
        intro, no heading first
        ### Later heading

        #%% code id=f slide layout=center
        y = 2

        #%% md id=g slide layout=section
        #### Deep title
        """
        deck = NS.slide_deck(_mknb(src); level = 3)
        @test length(deck) == 5
        # a tagged slide that starts with a heading: tag values, title out of the body
        @test deck[1].layout == "title" && deck[1].transition == "zoom" && deck[1].auto == "5"
        @test deck[1].title.text == "Hello *world*" && deck[1].title.depth == 1
        @test [b.cell for b in deck[1].frags] == ["a"]
        @test strip(deck[1].frags[1].src) == "body one"
        @test deck[1].notes == ["b"]
        # an untagged slide: no tag values
        @test deck[2].layout === nothing && deck[2].transition === nothing && deck[2].auto === nothing
        @test deck[2].title.text == "Plain" && deck[2].title.depth == 2
        @test deck[2].notes == String[]
        # column group of a body block
        @test [(b.cell, b.row, b.column) for b in deck[2].frags] == [("c", 1, 1), ("d", 1, 2)]
        # a slide whose first block is not a heading has no title
        @test deck[3].title === nothing && deck[3].frags[1].cell == "e"
        # the first cell with a layout tag wins; a code cell first means no title
        @test deck[4].layout == "center" && deck[4].title === nothing
        # a title-only slide stays in the deck, with no fragments
        @test deck[5].title.depth == 4 && isempty(deck[5].frags) && deck[5].layout == "section"
    end

    @testset "slide_deck: a heading with an interpolation keeps the body's numbering" begin
        src = "#%% md id=a\n## Total {{ t }}\n\nvalue {{ v }}\n"
        deck = NS.slide_deck(_mknb(src))
        @test deck[1].title.interpbase == 0
        @test deck[1].frags[1].interpbase == 1
    end

    # The live deck has its own title rule (slides.js `_titleOf`): test/js/slide_title.mjs runs it on
    # the same cases.
    @testset "slide_deck: the title follows the CommonMark ATX rule" begin
        title(src) = (d = NS.slide_deck(_mknb("#%% md id=a\n" * src)); isempty(d) || d[1].title === nothing ? nothing : d[1].title.text)
        cases = JSON.parsefile(joinpath(@__DIR__, "js", "slide_title_cases.json"))
        @test [c["rule"] for c in cases if title(c["in"]) != c["title"]] == []
    end

    @testset "slides project: layouts and titles reach doc.typ" begin
        src = """
        #%% md id=a layout=center
        ## Tagged

        text

        #%% md id=b
        plain body, no heading
        ## Second

        #%% md id=c notes
        a note

        #%% md id=s layout=section
        ## Part one

        #%% md id=r bibliography
        @book{k, author = {A, B}, title = {T}, publisher = {P}, year = {2000}}
        """
        dir = NS._build_slides_project(_mknb(src); notes = true)
        try
            doc = read(joinpath(dir, "doc.typ"), String)
            @test occursin(r"#slide\(layout: \"center\", title: heading\(level: 2,", doc)
            @test occursin(r"#slide\(layout: \"section\", title: heading\(level: 2,", doc)
            @test occursin("#slide[\n", doc)                                  # untagged, untitled
            @test occursin("#slide(layout: \"references\")[", doc)
            @test occursin(r"#slide\(layout: \"notes\", n: 2\)\[", doc)      # slide 2 has no title
        finally
            rm(dir; recursive = true, force = true)
        end
        # the title slide from role-tagged metadata passes its layout
        dir = NS._build_slides_project(_mknb("#%% md id=t title\n# Doc\n\n#%% md id=a\n## One\n"))
        try
            @test occursin("#slide(layout: \"title\", metablock(", read(joinpath(dir, "doc.typ"), String))
        finally
            rm(dir; recursive = true, force = true)
        end
    end

    @testset "slides project: columns" begin
        # A `:::: columns` group and a `column=N` row are drawn side by side, each column where its
        # width puts it. Other fenced divs keep their content.
        src = """
        #%% md id=a
        ## Cols

        :::: columns
        ::: {.column width="40%"}
        <!--raw-typst #context { let p = here().position(); [#metadata((x: p.x.pt())) <colx>] }-->left
        :::
        ::: column
        <!--raw-typst #context { let p = here().position(); [#metadata((x: p.x.pt())) <colx>] }-->right
        :::
        ::::

        ::: step
        kept text
        :::

        #%% md id=b
        ## Rows

        <!--raw-typst #context { let p = here().position(); [#metadata((x: p.x.pt())) <rowx>] }-->one

        #%% md id=c column=2
        <!--raw-typst #context { let p = here().position(); [#metadata((x: p.x.pt())) <rowx>] }-->two

        #%% md id=d
        ## Equal

        :::: columns
        ::: column
        <!--raw-typst #context { let p = here().position(); [#metadata((x: p.x.pt())) <eqx>] }-->a
        :::
        ::: column
        <!--raw-typst #context { let p = here().position(); [#metadata((x: p.x.pt())) <eqx>] }-->b
        :::
        ::::
        """
        dir = NS._build_slides_project(_mknb(src))
        try
            md = join((read(joinpath(dir, f), String) for f in readdir(dir) if endswith(f, ".md")), "\n")
            @test occursin("kept text", md) && !occursin(":::", md)
            # The `width` of a column: a bare number is a percentage, as in the live deck. A column with
            # no `width` takes its share of the rest.
            @test NS._column_width_typst("min-width=50%") == "none" && NS._column_width_typst(".column width=30") == "30%"
            # The columns start where the widths say (a 16:9 page is 254 mm wide with 16 mm margins;
            # the gutter is 1.2 em of 19 pt text, in a row of cells too). Typst needs its packages, so
            # it may be unavailable.
            plain = try
                NS.export_pdf(_mknb("#%% md id=s\n## One\n\nplain\n"); layout = "slides")
            catch
                nothing
            end
            if plain === nothing
                @info "column position check skipped (typst unavailable)"
            else
                function xs(label)
                    out = IOBuffer()
                    query(exe) = run(pipeline(`$exe query --root $dir $(joinpath(dir, "doc.typ")) $label --field value`;
                                              stdin = devnull, stdout = out, stderr = devnull))
                    sys = Sys.which("typst")
                    sys === nothing ? NS.Typst_jll.typst(query) : query(sys)
                    return [p["x"] for p in JSON.parse(String(take!(out)))]
                end
                left, row, gap = 16 * 72 / 25.4, 222 * 72 / 25.4, 1.2 * 19
                @test xs("<colx>") ≈ [left, left + 0.4row + gap] atol = 1       # `width="40%"` and the rest
                @test xs("<eqx>") ≈ [left, left + (row - gap) / 2 + gap] atol = 1   # equal columns
                @test xs("<rowx>") ≈ [left, left + (row - gap) / 2 + gap] atol = 1   # the `column=2` row
            end
        finally
            rm(dir; recursive = true, force = true)
        end
    end
end
