# The deck template hook: the Typst deck template of a package (`provide_deck_template!`) draws the
# slides PDF and the bundle. The SlateExtensionsBase tests cover the registry; test_frontmatter.jl
# covers the pull by the hub and the wire.
include("slides_helpers.jl")

@testset "deck template" begin
    @testset "a deck template drives the PDF and the bundle" begin
        tpl = """
        #let slide(body, layout: none, title: none, n: none) = page[
          TPL layout=#repr(layout) title=#(if title == none { "none" } else { title.body }) name=#toml("cfg.toml").name
          #body
        ]
        """
        files = Dict("cfg.toml" => Vector{UInt8}("name = \"tomlvalue\"\n"))
        src = "#%% md id=s layout=center\n## Shown\n\nbody text\n"
        text(pdf) = (f = tempname() * ".pdf"; write(f, pdf);
                     try read(`$(Poppler_jll.pdftotext()) -layout $f -`, String) finally rm(f) end)
        dir = NS._build_slides_project(_mknb(src))
        before = try read(joinpath(dir, "doc.typ"), String) finally rm(dir; recursive = true, force = true) end
        nb = _mknb(src)
        nb.deck_template = (; hash = "h", source = tpl, files)
        t = text(NS.export_pdf(nb; layout = "slides"))
        @test occursin("TPL layout=\"center\"", t) && occursin("title=Shown", t) && occursin("name=tomlvalue", t)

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

        # Without a template the preamble is the only prefix; no template text leaks in.
        @test !occursin("── deck template ──", before)

        # The write site refuses a file name that leaves the project directory, and the name of a file
        # that Slate writes.
        io = IOBuffer(); d = mktempdir()
        try
            for name in ("../x", "media.json")
                @test_throws ArgumentError NS._apply_deck_template!(io, d, (; hash = "h", source = "", files = Dict(name => UInt8[])))
            end
        finally
            rm(d; recursive = true, force = true)
        end
    end
end
