# The deck template hook: the Typst deck template of a package (`provide_deck_template!`) draws the
# slides PDF and the bundle. The SlateExtensionsBase tests cover the registry; test_frontmatter.jl
# covers the pull by the hub and the wire.
include("slides_helpers.jl")

@testset "deck template" begin
    @testset "a deck template drives the PDF and the bundle" begin
        # The template sets its text in Inter from its own `fonts` directory (the shipped Inter file).
        # Its settings name another font, so Slate copies no Inter: only the template file can give it.
        tpl = """
        #let slide(body, layout: none, title: none, n: none) = page[
          #set text(font: "Inter")
          TPL layout=#repr(layout) title=#(if title == none { "none" } else { title.body }) name=#toml("cfg.toml").name
          #body
        ]
        """
        files = Dict("cfg.toml" => Vector{UInt8}("name = \"tomlvalue\"\n"),
                     "fonts/Inter-Regular.ttf" => read(joinpath(NS._INTER_DIR, "Inter-Regular.ttf")))
        src = "#%% md id=s layout=center\n## Shown\n\nbody text\n"
        text(pdf) = _pdftext(pdf, `-layout`)
        nb = _mknb(src)
        nb.deck_template = _tpl(; source = tpl, settings = "[text]\nfont = [\"DejaVu Sans\"]\n", files)
        pdf = NS.export_pdf(nb; layout = "slides")
        t = text(pdf)
        @test occursin("TPL layout=\"center\"", t) && occursin("title=Shown", t) && occursin("name=tomlvalue", t)
        fonts = _pdffonts(pdf)
        @test occursin("Inter-Regular", fonts)
        # A template that wraps the base `slide` calls it as `base-slide`: the base page, title and fit stay.
        wnb = _mknb(src)
        wrap = "#let slide(body, layout: none, title: none, n: none) = base-slide([WRAP #body], layout: layout, title: title, n: n)\n"
        wnb.deck_template = _tpl(; hash = "w", source = wrap)
        wt = text(NS.export_pdf(wnb; layout = "slides"))
        @test occursin("Shown", wt) && occursin("WRAP", wt) && occursin("body text", wt)

        # The bundle holds the same files; unpacked, it compiles to the same text and page count.
        bundle = NS.export_typst_bundle(nb; layout = "slides")
        out = mktempdir()
        try
            gz = joinpath(out, "b.tar.gz"); write(gz, bundle)
            proj = joinpath(out, "proj"); mkpath(proj)
            run(`tar -xzf $gz -C $proj`)
            @test read(joinpath(proj, "cfg.toml"), String) == "name = \"tomlvalue\"\n"
            NS._typst_compile(joinpath(proj, "doc.typ"), joinpath(proj, "again.pdf"))
            @test text(read(joinpath(proj, "again.pdf"))) == t
        finally
            rm(out; recursive = true, force = true)
        end

        # The write site refuses a file name that leaves the project directory, and the name of a file
        # that Slate writes.
        io = IOBuffer(); d = mktempdir()
        try
            for name in ("../x", "deck-settings.typ")
                @test_throws ArgumentError NS._apply_deck_template!(io, d, (; hash = "h", source = "", settings = "",
                                                                          files = Dict(name => UInt8[])))
            end
        finally
            rm(d; recursive = true, force = true)
        end
    end
end
