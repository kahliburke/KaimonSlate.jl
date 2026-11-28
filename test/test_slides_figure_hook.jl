# The figure export hook: a value whose type has a figure hook (SlateExtensionsBase
# `slate_export_figure`) prints the picture that the hook draws for its column, with no browser tab.
# A decline or a throw takes the next path.
include("slides_helpers.jl")

# The files that `doc.typ` draws as figures, in order, as (name, text).
_drawn_figs(dir) = [(m[1], read(joinpath(dir, m[1]), String))
                    for m in eachmatch(r"figureimg\(\"([^\"]+)\"", read(joinpath(dir, "doc.typ"), String))]
_svg_width(t) = parse(Float64, match(r"width=\"([\d.]+)\"", t)[1])

@testset "figure hook: the picture of a value reaches the PDF with no tab" begin
    nb = _hooknb("#%% code id=fh1\nFigHook.Svg()\n\n#%% md id=fh2\n{{ FigHook.Svg() }}\n")
    w = String[]
    dir = NS._build_slides_project(nb; warnings = w)
    try
        figs = _drawn_figs(dir)
        @test length(figs) == 1 && endswith(figs[1][1], ".svg")
        @test _svg_width(figs[1][2]) == 1680                      # the base body: 1920 u less 240 u
        @test occursin("data-cap=\"756.0\"", figs[1][2]) && occursin("data-palette=\"midnight\"", figs[1][2])
        # The body text size of the deck in u, and the colour roles as hex in the palette of the export.
        @test occursin("data-text=\"34.0\"", figs[1][2])
        @test occursin("data-fg=\"$(RE.SLATE_PALETTES["midnight"].text)\"", figs[1][2])
        @test occursin("data-accent=\"$(RE.SLATE_PALETTES["midnight"].accent)\"", figs[1][2])
        comp = filter(f -> occursin(r"_comp\d+\.svg$", f), readdir(dir))   # the `{{ }}` value
        @test length(comp) == 1 && _svg_width(read(joinpath(dir, comp[1]), String)) == 1680 - 32
        @test isempty(w)
        NS._typst_compile(joinpath(dir, "doc.typ"), joinpath(dir, "out.pdf"))
        @test isfile(joinpath(dir, "out.pdf"))
    finally
        rm(dir; recursive = true, force = true)
    end
end

@testset "figure hook: the width comes from the columns and the template's body width" begin
    widths(nb) = (dir = NS._build_slides_project(nb);
                  try; [_svg_width(t) for (_, t) in _drawn_figs(dir)]; finally; rm(dir; recursive = true, force = true); end)
    nb = _hooknb("#%% code id=fw1\nFigHook.Svg()\n\n#%% code id=fw2 column=2\nFigHook.Svg()\n")
    @test widths(nb) == [816, 816]                                # two cells share 1680 u with the 48 u row gap
    # A deck template with its own body width (the template reaches the hub through the manifest).
    SEB = RE.SlateExtensionsBase
    try
        SEB.provide_deck_template!(""; body_width = 1000)
        @test widths(nb) == [476, 476]                            # (1000 − 48) / 2
    finally
        SEB._DECK_TEMPLATE[] = nothing
    end
    # A document: the text width of the A4 page in px at 96 dpi (article margins 2.2 cm).
    dir = NS._build_typst_project(_hooknb("#%% code id=fw3\nFigHook.Svg()\n"))
    try
        @test only(_svg_width(t) for (_, t) in _drawn_figs(dir)) ≈ (210 - 44) / 25.4 * 96
    finally
        rm(dir; recursive = true, force = true)
    end
end

@testset "figure hook: a decline and a throw take the next path; a throw warns" begin
    w = String[]
    dir = NS._build_slides_project(_hooknb("#%% code id=fd1\nFigHook.Decline()\n\n#%% code id=fd2\nFigHook.Boom()\n");
                                   warnings = w)
    try
        @test [t for (_, t) in _drawn_figs(dir)] == [FigHook.STATIC, FigHook.STATIC]   # the image the cell showed
        @test length(w) == 1 && occursin("Cell fd2", w[1]) && occursin("Boom", w[1]) && endswith(w[1], ": boom")
    finally
        rm(dir; recursive = true, force = true)
    end
end

@testset "figure hook: a notebook from stored output warns and notes the figure" begin
    nb = _hooknb("#%% code id=fs1\nFigHook.Svg()\n")
    RE._figure_forget!("fs1")              # the output stays and the value is gone, as after an open from storage
    w = String[]
    dir = NS._build_slides_project(nb; warnings = w)
    try
        # One warning; the header of the export dialog keeps it whole, and it ends with the cell id.
        @test length(w) == 1 && length(w[1]) <= 300 && endswith(w[1], " fs1.")
        @test occursin("▶", w[1]) && !occursin("POST", w[1])   # the advice is the ▶ button, not a route that can empty a cell
        @test occursin("#notefig(\"[figure not captured — run this cell with its ▶ button, then re-export]\")",
                       read(joinpath(dir, "doc.typ"), String))
    finally
        rm(dir; recursive = true, force = true)
    end
    # Two cells: the warning names both, once each.
    nb = _hooknb("#%% code id=fs2\nFigHook.Svg()\n\n#%% md id=fs3\n{{ FigHook.Svg() }} {{ FigHook.Svg() }}\n")
    RE._figure_forget!("fs2"); RE._figure_forget!("fs3")
    w = String[]
    rm(NS._build_slides_project(nb; warnings = w); recursive = true, force = true)
    @test length(w) == 1 && endswith(w[1], " fs2, fs3.")
    # A cell that the memo restored did not run: a value that its worker keeps is of an earlier run, so
    # the export does not draw it and warns as for stored output.
    nb = _hooknb("#%% code id=fs4\nFigHook.Svg()\n")
    c = only(nb.report.cells)
    c.output = RE.CellOutput((f === :memo ? "restored" : getfield(c.output, f) for f in fieldnames(RE.CellOutput))...)
    w = String[]
    dir = NS._build_slides_project(nb; warnings = w)
    try
        @test isempty(_drawn_figs(dir)) && length(w) == 1 && occursin("fs4", w[1])
    finally
        rm(dir; recursive = true, force = true)
        RE._figure_forget!("fs4")
    end
end

# The roles follow the deck settings of the notebook on a slide; a document gives the body text size in
# px at 96 dpi.
@testset "figure hook: text_size and roles follow the deck settings and the document" begin
    nb = _hooknb("#%% code id=ft1\nFigHook.Svg()\n")
    nb.report.meta["decksettings"] = "[text]\nsize = \"40u\"\n[roles]\nfg = \"#003247\"\n"
    dir = NS._build_slides_project(nb)
    try
        t = only(t for (_, t) in _drawn_figs(dir))
        @test occursin("data-text=\"40.0\"", t) && occursin("data-fg=\"#003247\"", t)
    finally
        rm(dir; recursive = true, force = true)
    end
    dir = NS._build_typst_project(_hooknb("#%% code id=ft2\nFigHook.Svg()\n"))
    try
        t = only(t for (_, t) in _drawn_figs(dir))
        pal = match(r"data-palette=\"(\w+)\"", t)[1]
        @test occursin("data-text=\"14.0\"", t)                    # 10.5 pt of the normal body
        @test occursin("data-fg=\"$(RE.SLATE_PALETTES[pal].text)\"", t)
    finally
        rm(dir; recursive = true, force = true)
    end
end
