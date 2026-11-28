# The deck settings: the base file, the layers of the deck template and of the notebook with their
# checks, the live CSS, `deck-settings.typ`, the dictionary of an exporter, and the shipped Inter.
include("slides_helpers.jl")

@testset "deck settings" begin
    # The deck settings: base file ← deck template ← notebook, key by key. A value that fails a check
    # gives a warning, and the value below it stays.
    @testset "deck settings: merge order and checks" begin
        base = NS.deck_settings("", "")
        @test isempty(base.warnings)
        @test base.values["text"]["size"] == (value = 34.0, unit = :u)
        len(g, k, r) = r.values[g][k]
        wpath(r, p) = count(w -> occursin("`$p`", w), r.warnings)       # the warnings about key path `p`

        r = NS.deck_settings("[text]\nsize = \"36u\"\nline-height = 1.3\n", "[text]\nsize = \"38u\"\n")
        @test isempty(r.warnings)
        @test len("text", "size", r) == (value = 38.0, unit = :u)       # the notebook wins
        @test len("text", "line-height", r) == 1.3                      # the template's other key stays
        @test len("text", "paragraph-after", r) == (value = 0.55, unit = :em)   # the base fills the rest

        # An unknown group or key: a warning, and no value.
        r = NS.deck_settings("[text]\nsizes = \"36u\"\n[nogroup]\na = 1\n", "")
        @test length(r.warnings) == 2 && wpath(r, "text.sizes") == 1 && wpath(r, "nogroup") == 1
        @test r.values == base.values

        # A unit that is not the unit of the key, or not u or em: a warning, and the value below stays.
        r = NS.deck_settings("[text]\nsize = \"36u\"\n", "[text]\nsize = \"2em\"\n[columns]\ngap = \"56px\"\n")
        @test len("text", "size", r).value == 36 && len("columns", "gap", r) == (value = 56.0, unit = :u)
        @test length(r.warnings) == 2 && wpath(r, "text.size") == 1 && wpath(r, "columns.gap") == 1

        # Values reach CSS and Typst text, so each must match a strict pattern.
        r = NS.deck_settings("[roles]\nfg = \"red; } body { x\"\n[text]\nfont = [\"Inter\\\"; }\"]\n" *
                             "[code]\nsyntax = \"neon\"\n[palette]\nbad = \"blue\"\n", "")
        @test length(r.warnings) == 4 && r.values == base.values

        # A base key from a deck template warns; from the notebook it does not.
        r = NS.deck_settings("[rhythm]\ncell-gap = \"20u\"\n", "")
        @test length(r.warnings) == 1 && wpath(r, "rhythm.cell-gap") == 1 && r.values["rhythm"]["cell-gap"].value == 20
        @test isempty(NS.deck_settings("", "[rhythm]\ncell-gap = \"20u\"\n").warnings)

        # A colour word must be in [palette] (or [roles], outside the roles); else the base value stays.
        r = NS.deck_settings("[palette]\nnavy = \"#003247\"\n[roles]\nfg = \"navy\"\n[caption]\ncolor = \"accent\"\n", "")
        @test isempty(r.warnings) && r.values["roles"]["fg"] == "navy" && r.values["caption"]["color"] == "accent"
        r = NS.deck_settings("[roles]\nfg = \"dim\"\n", "")
        @test length(r.warnings) == 1 && r.values["roles"]["fg"] == "slate.text"

        # A fixed surface with text roles or admonition accents on the Slate palette warns.
        r = NS.deck_settings("[roles]\nsurface = \"#ffffff\"\nfg = \"#003247\"\n", "")
        @test length(r.warnings) == 1 && occursin("roles.strong", r.warnings[1]) && occursin("roles.dim", r.warnings[1])
        fixedroles = "[roles]\nsurface = \"#ffffff\"\nfg = \"#003247\"\nstrong = \"#003247\"\ndim = \"#8197a6\"\naccent = \"#0055aa\"\n"
        r = NS.deck_settings(fixedroles, "")
        @test length(r.warnings) == 1 && occursin("`admonition.tip.accent`", r.warnings[1]) && !occursin("roles.dim", r.warnings[1])
        cats = join("[admonition.$c]\naccent = \"#22aa55\"\n" for c in ("tip", "hint", "answer", "solution", "warning",
                                                                       "caution", "danger", "error", "compat"))
        @test isempty(NS.deck_settings(fixedroles * cats, "").warnings)

        # Text that is not TOML: one warning that gives the line and the reason, and the layer is not used.
        r = NS.deck_settings("[text\n", "")
        @test length(r.warnings) == 1 && r.values == base.values
        @test occursin(r"\(line \d+: \S", r.warnings[1])

        # An admonition category takes the default for the keys it does not set; any word is a category.
        r = NS.deck_settings("[admonition.aside]\naccent = \"#123456\"\n", "")
        @test isempty(r.warnings)
        d = NS.deck_settings_dict(r.values; palette = "daylight")
        @test d["admonition"]["aside"]["accent"] == "#123456"
        @test d["admonition"]["aside"]["radius"] == d["admonition"]["radius"]

        # A category with the name of a default key: a warning, and the notebook page still loads.
        r = NS.deck_settings("", "[admonition.fill]\naccent = \"#ffffff\"\n")
        @test wpath(r, "admonition.fill") == 1 && r.values == base.values
        nb = _mknb("#%% md id=a\n## A\n")
        nb.report.meta["decksettings"] = "[admonition.fill]\naccent = \"#ffffff\"\n"
        @test NS.state_json(nb)["deckCss"] isa String

        # A number out of its range: a warning, and the value below stays. A large number never reaches
        # the CSS or the Typst text.
        for (g, k, v) in (("text", "size", "\"100000000000000000000u\""), ("text", "size", "\"0u\""),
                          ("text", "size", "\"-5u\""), ("columns", "gap", "\"-100u\""),
                          ("text", "line-height", "1e25"), ("text", "line-height", "-1"),
                          ("fit", "text-floor", "2"), ("fit", "text-floor", "-1"), ("fit", "figure-cap", "0"))
            r = NS.deck_settings("", "[$g]\n$k = $v\n")
            @test wpath(r, "$g.$k") == 1 && r.values == base.values
        end
        r = NS.deck_settings("", "[fit]\ntext-floor = 1\n[columns]\ngap = \"0u\"\n")
        @test isempty(r.warnings)

        # A wrong colour word from the notebook keeps the template's value.
        r = NS.deck_settings("[caption]\ncolor = \"#123456\"\n", "[caption]\ncolor = \"typo\"\n")
        @test wpath(r, "caption.color") == 1 && r.values["caption"]["color"] == "#123456"
        # A palette name of the same layer is found, whatever the order of the groups.
        @test isempty(NS.deck_settings("[caption]\ncolor = \"navy\"\n[palette]\nnavy = \"#003247\"\n", "").warnings)

        # "none" is a paint only: a text colour or a role must have a colour.
        r = NS.deck_settings("[caption]\ncolor = \"none\"\n[roles]\nfg = \"none\"\n[table]\nstripe-fill = \"none\"\nheader-fill = \"none\"\n", "")
        @test wpath(r, "caption.color") == 1 && wpath(r, "roles.fg") == 1 && length(r.warnings) == 2
        @test r.values["table"]["header-fill"] == "none"

        # At most 64 palette names and 32 admonition categories: one warning for the rest.
        many = "[palette]\n" * join(("c$i = \"#000000\"" for i in 1:100), "\n") * "\n" *
               join(("[admonition.k$i]\naccent = \"#000000\"" for i in 1:40), "\n") * "\n"
        r = NS.deck_settings("", many)
        @test length(r.warnings) == 1 && length(r.values["palette"]) == 64
        @test count(v -> v isa AbstractDict, values(r.values["admonition"])) == 32

        # The export picker changes no colour only when no value follows the Slate palette and the
        # figures have a palette of their own.
        @test !NS.deck_fixes_colours(base.values)
        fixed = replace(read(NS._DECK_BASE_PATH, String), r"\"slate\.\w+\"" => "\"#123456\"",
                        "slate-palette = \"\"" => "slate-palette = \"daylight\"")
        @test NS.deck_fixes_colours(NS.deck_settings("", fixed).values)
        @test !NS.deck_fixes_colours(NS.deck_settings("", replace(fixed, "\"daylight\"" => "\"\"")).values)
        # An admonition category accent on the Slate palette is a colour that the picker changes.
        @test !NS.deck_fixes_colours(NS.deck_settings(fixed, "[admonition.tip]\naccent = \"slate.green\"\n").values)
    end

    # A `slate.` colour is a CSS reference on the live deck and a hex value of the export's Slate
    # palette in the PDF and for an exporter.
    @testset "deck settings: slate. colours, the live CSS and deck-settings.typ" begin
        s = NS.deck_settings("", "").values
        for (name, p) in RE.SLATE_PALETTES
            d = NS.deck_settings_dict(s; palette = name)
            @test (d["roles"]["fg"], d["roles"]["strong"], d["roles"]["dim"], d["roles"]["accent"], d["roles"]["surface"]) ==
                  (p.text, p.strong, p.dim, p.accent, p.bg)
            @test d["slate_palette"] == name
            typ = NS.deck_settings_typ(s; ratio = "16:9", palette = name)
            @test occursin("\"fg\": rgb(\"$(p.text)\")", typ) && occursin("\"surface\": rgb(\"$(p.bg)\")", typ)
        end
        # A figure palette that the deck settings name wins over the export palette.
        fixed = NS.deck_settings("[figures]\nslate-palette = \"daylight\"\n", "").values
        @test NS.deck_settings_dict(fixed; palette = "midnight")["slate_palette"] == "daylight"
        # The page gets it too, so that the live deck draws its charts in it ("" = the UI theme).
        nb = _mknb("#%% md id=a\n## A\n")
        @test NS.state_json(nb)["deckFigurePalette"] == ""
        nb.report.meta["decksettings"] = "[figures]\nslate-palette = \"daylight\"\n"
        @test NS.state_json(nb)["deckFigurePalette"] == "daylight"

        # Live: `slate.` names stay CSS references, and every rule is inside `:where(…)`, so that a
        # package CSS overrides it.
        nb = _mknb("#%% md id=a\n## A\n\nbody\n")
        css = NS.state_json(nb)["deckCss"]
        @test occursin("--deck-fg: var(--text);", css) && occursin("--deck-surface: var(--bg);", css)
        @test occursin("--deck-strong: var(--strong);", css)    # bold text and headings keep the theme's --strong
        @test occursin("--deck-font: \"Inter\", \"Slate Inter\", sans-serif;", css)   # the font keeps its property name
        @test occursin("--deck-rhythm-cell-gap: calc(18 * var(--u));", css)
        @test occursin("--deck-fit-figure-floor: $(NS._deck_num(NS._FIT_FIG_FLOOR));", css) &&
              occursin("--deck-fit-math-floor: $(NS._deck_num(NS._FIT_MATH_FLOOR));", css)   # the fixed floors of the fit
        rules = [strip(r) for r in split(css, '}') if !isempty(strip(r))]
        @test !isempty(rules) && all(r -> startswith(r, ":where("), rules)

        # The slides PDF: with no export palette, `theme = "light"` gives daylight and `"dark"` midnight.
        for (theme, name) in (("light", "daylight"), ("dark", "midnight"))
            dir = NS._build_slides_project(nb; theme)
            try
                typ = read(joinpath(dir, "deck-settings.typ"), String)
                @test occursin("\"fg\": rgb(\"$(RE.SLATE_PALETTES[name].text)\")", typ)
                @test occursin("#import \"deck-settings.typ\"", read(joinpath(dir, "doc.typ"), String))
            finally
                rm(dir; recursive = true, force = true)
            end
        end
    end

    # Each key of the base file reaches the live deck (`--deck-<group>-<key>` in notebook.css or
    # slides.js) and the slides PDF (`settings.<group>.<key>` in export_typst.jl). Julia reads the keys
    # in `julia`. The two `todo` lists hold the keys that a target does not read yet: a key must leave
    # its list when a target starts to read it, so the lists only get shorter.
    @testset "deck settings: each key has a reader on each target" begin
        src = joinpath(@__DIR__, "..", "src")
        live = read(joinpath(src, "assets", "notebook.css"), String) * read(joinpath(src, "assets", "js", "slides.js"), String)
        typ = read(joinpath(src, "export_typst.jl"), String)
        julia = ("code.syntax", "figures.slate-palette")
        todo_live = ("admonition.accent", "admonition.bar-width", "admonition.fill", "admonition.pad-x",
                     "admonition.pad-y", "admonition.radius", "admonition.title-color", "caption.color", "caption.size",
                     "code.fill", "code.font", "key-message.bar-color", "key-message.bar-width", "key-message.fill",
                     "key-message.pad-x", "key-message.pad-y", "key-message.text-color", "rhythm.after-table",
                     "rhythm.heading-above", "rhythm.nested-list", "table.body-pad-y", "table.full-width",
                     "table.header-color", "table.header-fill", "table.header-pad-y", "table.line-height", "table.pad-x",
                     "table.rule-color", "table.stripe-fill", "table.text-size")
        todo_typst = ("admonition.accent", "admonition.bar-width", "admonition.fill", "admonition.pad-x",
                      "admonition.pad-y", "admonition.radius", "admonition.title-color", "caption.color", "caption.size",
                      "figures.radius", "heading.h1", "heading.h2", "heading.h3", "key-message.bar-color",
                      "key-message.bar-width", "key-message.fill", "key-message.pad-x", "key-message.pad-y",
                      "key-message.text-color", "rhythm.after-table", "rhythm.cell-gap", "rhythm.heading-above",
                      "rhythm.heading-below", "rhythm.nested-list", "roles.accent2", "table.body-pad-y",
                      "table.full-width", "table.header-color", "table.header-pad-y", "table.line-height", "table.pad-x",
                      "table.text-size", "text.line-height", "text.list-indent", "text.list-item-after",
                      "text.list-marker", "text.paragraph-after")
        keys_ = ["$g.$k" for (g, d) in NS.deck_settings("", "").values for (k, v) in d if g != "palette" && !(v isa AbstractDict)]
        @test length(keys_) > 50
        reads_live(key) = occursin(Regex(NS._deck_css_name(split(key, '.')...) * "(?![\\w-])"), live)
        reads_typst(key) = occursin(Regex("settings\\." * replace(key, "." => "\\.") * "(?![\\w-])"), typ)
        checked = filter(!in(julia), keys_)
        @test isempty(filter(key -> reads_live(key) == (key in todo_live), checked))
        @test isempty(filter(key -> reads_typst(key) == (key in todo_typst), checked))
    end

    # The Typst preamble reads the deck settings: a template's `text.size` moves the body text size that
    # the fit record measures, in `u`. A deck template from before the deck settings (its own pages and
    # text size, CSS of its own, no settings file) keeps its text size and gets no settings warning. Its
    # CSS keeps winning on the live deck because every base rule is in `:where` (tested above), and its
    # blocks keep the look their markdown gives them (the block kinds test below).
    @testset "a deck setting moves the measured text size in the PDF; an old template keeps its own" begin
        function size(src, set)
            nb = _mknb("#%% md id=a\n## A\n\nbody text\n")
            nb.deck_template = (; hash = "h", source = src, settings = set, files = Dict{String,Vector{UInt8}}())
            @test isempty(NS.notebook_deck_settings(nb).warnings)
            dir = NS._build_slides_project(nb)
            try
                recs = NS._typst_query(joinpath(dir, "doc.typ"), "<slate>")
                only(r["size"] for r in recs if r isa AbstractDict && r["kind"] == "fit")
            finally
                rm(dir; recursive = true, force = true)
            end
        end
        @test size("", "") ≈ 34 && size("", "[text]\nsize = \"40u\"\n") ≈ 40
        old = "#let slide(body, layout: none, title: none, n: none) = page[#set text(size: 30 * u); #title #fit(body)]\n"
        @test size(old, "") ≈ 30
    end

    # The base deck font is Inter in the PDF too: the project carries the shipped files, and Typst
    # embeds them on a machine that has no Inter of its own.
    @testset "the base slides PDF is set in the shipped Inter" begin
        nb = _mknb("#%% md id=a\n## A\n\nbody text\n")
        dir = NS._build_slides_project(nb)
        try
            @test isfile(joinpath(dir, "fonts", "Inter-Regular.ttf")) && isfile(joinpath(dir, "fonts", "Inter-Bold.ttf"))
            pdf = joinpath(dir, "out.pdf")
            NS._typst_compile(joinpath(dir, "doc.typ"), pdf)
            @test occursin("Inter-Regular", read(`$(Poppler_jll.pdffonts()) $pdf`, String))
        finally
            rm(dir; recursive = true, force = true)
        end
    end
end

@testset "the config footer keeps the deck settings" begin
    r = RE.parse_report("#%% code id=a\nx=1\n")
    r.meta["decksettings"] = "[text]\nsize = \"36u\"  # a comment\n"
    @test RE.parse_report(RE.serialize_report(r)).meta["decksettings"] == r.meta["decksettings"]   # several lines survive the footer
end

@testset "the code= sizes of the slides PDF are factors on code.size" begin
    for (code, f) in (("normal", 1), ("small", 1), ("smaller", 7.5 / 8.5), ("tiny", 6.5 / 8.5))
        m = match(r"#let codeblock\(.*text\(size: ([0-9.]+) \* settings\.code\.size", NS._typst_preamble_slides("T"; code))
        @test m !== nothing && isapprox(parse(Float64, m[1]), f; atol = 1e-4)
    end
end

@testset "deck settings: text.list-marker reaches the live deck and the PDF" begin
    s = NS.deck_settings("[text]\nlist-marker = \"#123456\"\n", "").values
    @test occursin("--deck-text-list-marker: #123456;", NS.deck_settings_css(s))
    @test occursin("\"list-marker\": rgb(\"#123456\")", NS.deck_settings_typ(s; ratio = "16:9", palette = "midnight"))
    @test occursin("--deck-text-list-marker: var(--deck-accent);", NS.deck_settings_css(NS.deck_settings("", "").values))
end

# The settings tool answers a set of `decksettings` with the warnings of its checks.
@testset "the settings tool lists the warnings of the deck settings" begin
    nb = _mknb("#%% md id=a\n## A\n")
    old = KaimonSlate._HUB[]
    KaimonSlate._HUB[] = NS.Hub(Dict("deck" => nb), nothing, "127.0.0.1", 0, ReentrantLock())
    try
        tool = only(t.f for t in KaimonSlate.create_tools(_XTool) if t.name == "settings")
        answer = tool("deck"; key = "decksettings", value = "[text]\nsizee = \"40u\"\n")
        @test startswith(answer, "✅ decksettings") && occursin("\n⚠ ", answer) && occursin("sizee", answer)
    finally
        KaimonSlate._HUB[] = old
    end
end
