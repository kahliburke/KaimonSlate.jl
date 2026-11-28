# The exporter hook (`register_exporter!`): the deck value that an exporter gets, the route, the tools,
# the export warnings, and the figure forms.
include("slides_helpers.jl")

# The `text/plain` value of a code cell reaches an exporter as a code block; stdout carries no text.
@testset "layout source: a text/plain value is a fenced code block" begin
    nb = _hooknb("#%% code id=pv\nprintln(\"hi\")\n1 + 2\n")
    b = only(NS.exporter_deck(nb)["slides"])["blocks"]
    @test [(x["kind"], x["markdown"]) for x in b] == [("code", nothing), ("code", "```\n3\n```\n")]
    v = only(NS.exporter_deck(_hooknb("#%% code id=pq\n\"a ``` b\"\n"))["slides"])["blocks"]
    @test only(v)["markdown"] == "````\n\"a ``` b\"\n````\n"   # the fence is longer than a run of backticks in the text
end

# The text of an output block has the size and the line height that the live deck draws: 0.7 em of
# the body text around it (`.deck-slide .output`), not the body text. Each more line makes the block
# one line height taller.
@testset "layout source: an output block has the size and the line height of its text" begin
    nb = _hooknb("#%% md id=pt\nText.\n\n#%% code id=p1\nprintln(\"a\")\n1\n\n#%% code id=p5\n[1, 2, 3, 4]\n\n#%% code id=pe\nerror(\"x\")\n")
    deck = NS.exporter_deck(nb)
    p, o1, v1, v5, e = only(deck["slides"])["blocks"]
    L = deck["settings"]["text"]["line-height"]
    for b in (o1, v1, v5, e)
        @test b["kind"] == "code" && b["size"] ≈ 0.7 * p["size"] && b["lineheight"] ≈ L * b["size"]
    end
    @test v5["box"]["h"] - v1["box"]["h"] ≈ 4 * v1["lineheight"]
end

# A markdown image whose file is not in the project shows its alt text, or its address, and warns, in
# a markdown cell and in a markdown output. The slides PDF, the document PDF and the deck value of an
# exporter are made all the same. An image in code is code.
@testset "a markdown image with no file warns and does not stop the export" begin
    nb = _hooknb("#%% md id=mi\n## Pic\n\n![a clip](slate-no-clip.mp4)\n\nText ![](slate-no-pic.png) and `![x](c.png)`.\n\n```\n![y](f.png)\n```\n\n" *
                 "#%% code id=mo\nimport Markdown\nMarkdown.parse(\"Out ![an output](slate-no-out.png)\")\n")
    w = String[]
    b = only(NS.exporter_deck(nb; warnings = w)["slides"])["blocks"]
    @test w == ["Cell mi: the file of the image `slate-no-clip.mp4` is not in the project, so the export shows its alt text in its place.",
                "Cell mi: the file of the image `slate-no-pic.png` is not in the project, so the export shows its address in its place.",
                "Cell mo: the file of the image `slate-no-out.png` is not in the project, so the export shows its alt text in its place."]
    @test [x["markdown"] for x in b][1:3] == ["<slate-figure>\n\na clip\n\n</slate-figure>", "Text slate-no-pic.png and `![x](c.png)`.",
                                              "```\n![y](f.png)\n```"]
    @test occursin("Out an output", b[end]["markdown"])
    for kw in ((; layout = "slides"), (;))
        pdf, ws = NS._export_pdf_report(nb; kw...)
        @test String(pdf[1:4]) == "%PDF" && issubset(w, ws)
    end
end

# A code cell that stopped with an error and a `{{ }}` that threw give one export warning each, with
# the slide and the cell, in the slides PDF and in the deck value of an exporter. A `{{ }}` of a title
# counts too.
@testset "an error on a slide gives an export warning" begin
    nb = _hooknb("#%% md id=ea\n## Errors\n\nText {{ slate_no_such_name }} and {{ 1 + 1 }}.\n\n#%% code id=ec\nerror(\"boom\")\n\n" *
                 "#%% md id=eb\n## Fine {{ slate_no_title }}\n\n{{ 2 + 2 }}\n\n#%% md id=ok\n## Clean\n\n{{ 3 + 3 }}\n")
    w = String[]
    NS.exporter_deck(nb; warnings = w)
    @test length(w) == 3
    @test startswith(w[1], "Slide 1, cell ea: `{{ slate_no_such_name }}` stopped with an error, so the export leaves its value out: ") &&
          occursin("UndefVarError", w[1])
    @test startswith(w[2], "Slide 1, cell ec: the cell stopped with an error, so its output is the error: ") && occursin("boom", w[2])
    @test startswith(w[3], "Slide 2, cell eb: `{{ slate_no_title }}` stopped with an error")
    @test issubset(w, last(NS._export_pdf_report(nb; layout = "slides")))
end

# A markdown video or audio file of the project is a figure whose form is the bytes of the file, for an
# exporter that asks for its MIME type, in a markdown cell and in a markdown output. The markdown keeps
# the alt text, and the files of the slides project have no media mark. A file over the cap warns.
@testset "a markdown video or audio file gives a figure form" begin
    root = mktempdir()
    write(joinpath(root, "clip.mp4"), "mp4 bytes")
    write(joinpath(root, "talk.mp3"), "mp3 bytes")
    open(io -> truncate(io, NS._EXPORT_MAX_BYTES + 1), joinpath(root, "big.mp4"), "w")   # sparse
    nb = _hooknb("#%% md id=mv\n## Media\n\n![a clip](clip.mp4)\n\n![](talk.mp3)\n\nText ![inline](talk.mp3) here.\n\n![big](big.mp4)\n\n" *
                 "#%% code id=mo\nimport Markdown\nMarkdown.parse(\"![out clip](clip.mp4)\")\n")
    nb.report.meta["assetbase"] = root
    w = String[]
    b = only(NS.exporter_deck(nb; figure_mimes = ["image/png", "video/mp4", "audio/mpeg"], warnings = w)["slides"])["blocks"]
    @test [x["kind"] for x in b] == ["figure", "figure", "prose", "figure", "figure"]
    @test b[1]["forms"] == [("video/mp4", Vector{UInt8}("mp4 bytes"))] && b[1]["markdown"] == "<slate-figure>\n\na clip\n\n</slate-figure>"
    @test b[2]["forms"] == [("audio/mpeg", Vector{UInt8}("mp3 bytes"))]
    @test b[3]["markdown"] == "Text inline here." && !haskey(b[3], "forms")
    @test isempty(b[4]["forms"])
    @test w == ["Cell mv: the file `big.mp4` is larger than 256 MiB, so the export shows its alt text in its place."]
    @test b[5]["forms"] == [("video/mp4", Vector{UInt8}("mp4 bytes"))] && occursin("out clip", b[5]["markdown"])
    @test !any(x -> occursin('\x1f', something(x["markdown"], "")), b)
    # An exporter that does not ask for the type gets no form and no warning.
    w = String[]
    b = only(NS.exporter_deck(nb; warnings = w)["slides"])["blocks"]
    @test all(isempty(x["forms"]) for x in b if x["kind"] == "figure") && isempty(w)
    dir = NS._build_slides_project(nb)
    try
        @test !any(f -> occursin('\x1f', read(joinpath(dir, f), String)), filter(endswith(".md"), readdir(dir)))
    finally
        rm(dir; recursive = true, force = true)
    end
end

# A minimal MP4 file: a sound track (0 × 0) and a video track of `w` × `h` px, each with its `tkhd` box.
function _mp4(w, h)
    bx(t, p) = vcat(reinterpret(UInt8, [hton(UInt32(8 + length(p)))]), Vector{UInt8}(t), p)
    trak(w, h) = bx("trak", bx("tkhd", vcat(zeros(UInt8, 76), reinterpret(UInt8, hton.(UInt32[w << 16, h << 16])))))
    return vcat(bx("ftyp", Vector{UInt8}("isom")), bx("moov", vcat(trak(0, 0), trak(w, h))))
end

# A markdown video or audio file alone in its paragraph has the box of the live deck, in the slides PDF
# and in the deck value: a video fills the width of its column at the aspect of the file (its `tkhd`
# box), or 2:1 when the file gives none, up to the figure cap; an audio file has the 300 × 54 u of the
# live audio controls. Each is in the centre of its column. The PDF draws a placeholder with the alt
# text, else the file name.
@testset "slides PDF: a video or audio file has the box of the live deck" begin
    root = mktempdir()
    write(joinpath(root, "wide.mp4"), _mp4(1280, 720))
    write(joinpath(root, "std.mp4"), _mp4(640, 480))
    write(joinpath(root, "nosize.mp4"), "not an mp4")
    write(joinpath(root, "talk.mp3"), "mp3 bytes")
    @test NS._mp4_size(joinpath(root, "wide.mp4")) == (1280.0, 720.0)
    @test NS._mp4_size(joinpath(root, "nosize.mp4")) === nothing
    nb = _hooknb("#%% md id=v\n## V\n\n![The wide clip](wide.mp4)\n\n#%% md id=s\n## S\n\n![](std.mp4)\n\n" *
                 "#%% md id=n\n## N\n\n![](nosize.mp4)\n\n#%% md id=a\n## A\n\n![The sound](talk.mp3)\n")
    nb.report.meta["assetbase"] = root
    boxes = [only(b["box"] for b in s["blocks"] if b["kind"] == "figure") for s in NS.exporter_deck(nb)["slides"]]
    # The column of a markdown cell of the base deck at 16:9 is 1648 u wide, from x = 136. The figure cap
    # is 0.7 of the 1080 u slide height: each video here is 756 u high.
    want = [(136 + (1648 - 1344) / 2, 1344, 756), (136 + (1648 - 1008) / 2, 1008, 756),
            (136 + (1648 - 1512) / 2, 1512, 756), (810, 300, 54)]
    @test all(isapprox.([b[k] for b in boxes, k in ("x", "w", "h")], [w[i] for w in want, i in 1:3]; atol = 0.01))
    f = tempname() * ".pdf"
    write(f, NS.export_pdf(nb; layout = "slides"))
    t = try read(`$(Poppler_jll.pdftotext()) $f -`, String) finally rm(f) end
    @test all(s -> occursin(s, t), ("The wide clip", "std.mp4", "nosize.mp4", "The sound"))
end

# The exporter hook (`register_exporter!`). The outline exporter is the example of its docstring.
function _outline(deck)
    io = IOBuffer()
    nfig = 0
    w, h = deck["size"]
    println(io, "<!-- ", deck["ratio"], ", ", w, " × ", h, " u -->")
    isempty(deck["title"]) || println(io, "\n# ", deck["title"])
    for (i, s) in enumerate(deck["slides"])
        t = s["title"]
        println(io, "\n## ", i, ". ", t === nothing ? "(no title)" : t["text"])
        for b in s["blocks"]
            if b["kind"] == "figure"
                nfig += 1
                println(io, "\n[figure: ", join(first.(b["forms"]), ", "), "]")
            elseif b["markdown"] !== nothing
                println(io, "\n", strip(b["markdown"]))
            end
        end
        foreach(n -> println(io, "\n> Notes: ", strip(n)), s["notes"])
    end
    return take!(io), nfig == 0 ? String[] : ["The outline names $nfig figures but does not show them."]
end

_xwarns(r) = JSON.parse(NS.HTTP.header(r, "X-Slate-Warnings", "[]"))

const _XSRC = "#%% md id=xa\n## Intro\n\nOne paragraph and [a link][r].\n\n> A key message.\n\n[r]: https://example.com\n\n" *
              "#%% code id=xf\nFigHook.Two()\n\n#%% md id=xv\n{{ FigHook.Two() }}\n\n#%% md id=xn notes\nSay hi.\n\n" *
              "#%% md id=xb\n## Table\n\n| a | b |\n|---|---|\n| 1 | 2 |\n"

# Only plain Base types: a `Dict` with string keys, vectors, tuples, named tuples, strings, symbols,
# numbers, `nothing` and bytes.
_plain(::Union{Nothing,Bool,Int,Float64,String,Symbol}) = true
_plain(::Vector{UInt8}) = true
_plain(x::Dict) = keytype(x) === String && all(_plain, values(x))
_plain(x::Union{Tuple,NamedTuple,Vector}) = all(_plain, x)
_plain(_) = false

@testset "exporter hook" begin
    SEB = RE.SlateExtensionsBase
    SEB.register_exporter!(_outline, "outline"; label = "Markdown outline", ext = "md", mime = "text/markdown",
                           figure_mimes = ["image/svg+xml", "image/png"])
    try
        nb = _hooknb(_XSRC)
        @testset "the outline round trip through the route and the gate" begin
            # The route of the hub's router.
            router = NS._make_router(NS.Hub(Dict("deck" => nb), nothing, "127.0.0.1", 0, ReentrantLock()))
            r = router(NS.HTTP.Request("GET", "/api/deck/export/outline?charttheme=daylight"))
            @test r.status == 200
            @test NS.HTTP.header(r, "Content-Type") == "text/markdown"
            @test NS.HTTP.header(r, "Content-Disposition") == "attachment; filename=\"slidetest.md\""
            md = String(r.body)
            @test startswith(md, "<!-- 16:9, 1920.0 × 1080.0 u -->")
            @test occursin("## 1. Intro", md) && occursin("## 2. Table", md) && occursin("> Notes: Say hi.", md)
            @test occursin("One paragraph and [a link][r].", md) && occursin("https://example.com", md)
            @test count("[figure: image/svg+xml, image/png]", md) == 2
            # The worker tools, called with the arguments that the hub sends through the gate. The figure
            # tool gives the picture of the hook; the exporter tool refuses an unknown exporter and gives
            # the reason.
            kw(args) = (Symbol(k) => v for (k, v) in args)
            ctx = RE.SlateExtensionsBase.FigureContext(; width = 500.0, max_height = 756.0, scale = 2.0,
                                                       slate_palette = "midnight", dark = true)
            f = RE._gate_figure(RE.__slate_export_figure(; kw(RE._export_figure_args("xf", 0, ["image/svg+xml"], ctx))...))
            @test f.held && f.mime == "image/svg+xml" && occursin("<svg", String(copy(f.bytes)))
            w = RE.__slate_export(; kw(RE._export_args("nope", Dict{String,Any}(), 1000))...)
            @test w.ok === false && occursin("no exporter", w.error)
            @test_throws ErrorException RE._gate_export(w, 1000)
            out = RE._gate_export(RE.__slate_export(; kw(RE._export_args("outline", NS.exporter_deck(nb), 10^6))...), 10^6)
            @test out.bytes isa Vector{UInt8} && out.warnings == ["The outline names 2 figures but does not show them."]
            # The dialog lists the exporter by its checked fields.
            @test NS.state_json(nb)["exporters"] == [Dict("name" => "outline", "label" => "Markdown outline", "ext" => "md")]
        end
        @testset "an unregistered name gives 404" begin
            @test NS._exporter_response(nb, "pptx", Dict()).status == 404
            @test NS._exporter_response(nb, "../outline", Dict()).status == 404
        end
        @testset "the warnings of an exporter reach the header and the tool answer" begin
            r = NS._exporter_response(nb, "outline", Dict())
            @test r.status == 200 && last(_xwarns(r)) == "The outline names 2 figures but does not show them."
            old = KaimonSlate._HUB[]
            KaimonSlate._HUB[] = NS.Hub(Dict("deck" => nb), nothing, "127.0.0.1", 0, ReentrantLock())
            try
                tool = only(t.f for t in KaimonSlate.create_tools(_XTool) if t.name == "export")
                path = tempname() * ".md"
                answer = tool("deck"; format = "outline", path)
                @test occursin("Wrote", answer) && isfile(path)
                @test occursin("⚠ The outline names 2 figures but does not show them.", answer)
                rm(path; force = true)
            finally
                KaimonSlate._HUB[] = old
            end
            # An exporter that gives only the bytes still works, and adds no warning.
            SEB.register_exporter!(d -> "plain text", "plain"; label = "Plain", ext = "txt", mime = "text/plain")
            try
                p = NS._exporter_response(nb, "plain", Dict())
                @test p.status == 200 && String(p.body) == "plain text"
                @test _xwarns(p) == _xwarns(r)[1:end-1]
            finally
                delete!(SEB._EXPORTERS, "plain")
            end
        end
        @testset "a bad name, ext or mime is dropped with a warning" begin
            ok = (; name = "good", label = "Good", ext = "md", mime = "text/markdown", figure_mimes = ["image/png"])
            m = (; exporters = [ok, merge(ok, (; name = "Bad Name")), merge(ok, (; name = "badext", ext = "m.d")),
                                merge(ok, (; name = "badmime", mime = "text")),
                                merge(ok, (; name = "badfig", figure_mimes = ["image/png\r\nX: y"]))])
            xnb = _mknb("#%% md id=a\nText.\n")
            empty!(NS._EXPORTER_WARNED)                       # each reason is logged once in a hub session
            @test_logs (:warn, r"Bad Name") (:warn, r"file extension \"m.d\"") (:warn, r"\"text\" is not a type/subtype") (:warn, r"figure MIME type") NS._merge_exporters!(xnb, m)
            @test [e.name for e in xnb.exporters] == ["good"]
            @test_logs min_level = Base.CoreLogging.Warn NS._merge_exporters!(xnb, m)   # the next drain logs nothing
            # A value that ends in a line feed fails too: it must not reach a header or a URL path.
            @test all(e -> NS._check_exporter(e) isa String, [merge(ok, (; name = "good\n")), merge(ok, (; ext = "md\n")),
                                                               merge(ok, (; mime = "text/markdown\n")),
                                                               merge(ok, (; figure_mimes = ["image/png\n"]))])
            @test NS._merge_exporters!(xnb, (; frontend = [])) && isempty(xnb.exporters)   # an older SEB: none
        end
        @testset "the size cap holds" begin
            r = NS._exporter_response(nb, "outline", Dict(); maxbytes = 10)
            @test r.status == 500 && occursin("more than the limit of 10 bytes", String(r.body))
            @test_throws ErrorException RE._gate_export((; ok = true, bytes = zeros(UInt8, 11)), 10)   # the hub checks again
        end
        @testset "the deck value has plain Base types only and its blocks join the slide model" begin
            deck = NS.exporter_deck(nb; figure_mimes = ["image/svg+xml"], charttheme = "daylight")
            @test _plain(deck)
            @test deck["size"] == (1920.0, 1080.0) && deck["ratio"] == "16:9" && deck["title"] == ""
            @test deck["settings"]["slate_palette"] == "daylight" && startswith(deck["settings"]["roles"]["fg"], "#")
            s1, s2 = deck["slides"]
            @test s1["title"] == Dict{String,Any}("text" => "Intro", "depth" => 2, "cell" => "xa") && strip.(s1["notes"]) == ["Say hi."]
            @test [(r["name"], r["text"]) for r in s1["regions"]] == [("title", "Intro")]
            L = NS.slide_layout(nb)
            for (s, l) in zip(deck["slides"], L)
                @test [(b["kind"], b["cell"], b["frag"], b["index"], b["row"], b["column"]) for b in s["blocks"]] ==
                      [(b.kind, b.cell, b.frag, b.index, b.row, b.column) for b in l.blocks]
                @test all(b["box"]["y"] ≈ q.box.y && b["box"]["h"] ≈ q.box.h && b["size"] ≈ q.size for (b, q) in zip(s["blocks"], l.blocks))
            end
            @test [b["kind"] for b in s1["blocks"]] == ["prose", "key-message", "figure", "figure"]
            t = only(s2["blocks"])
            @test t["kind"] == "table" && length(t["cols"]) == 2 && length(t["rows"]) == 2
            @test !haskey(s1["blocks"][1], "forms") && !haskey(s1["blocks"][1], "cols")
            # Line heights in `u`: prose in the base rhythm has the CSS line height of the deck settings.
            @test all(b["lineheight"] isa Float64 && b["lineheight"] > 0 for s in deck["slides"] for b in s["blocks"])
            @test only(s1["regions"])["lineheight"] > 0
            p = s1["blocks"][1]
            @test p["lineheight"] ≈ deck["settings"]["text"]["line-height"] * p["size"]
            # A table has the line height of its cells (`table.line-height`), not of the body around it.
            @test t["lineheight"] ≈ deck["settings"]["table"]["line-height"] * t["size"]
            # The title of the base title slide has the line height of a heading (`HEAD-LH`, 1.1).
            c = first(NS.exporter_deck(_mknb("#%% md id=t title\n# The deck\n\n#%% md id=b\n## Body\n\nText.\n"))["slides"])
            ct = only(r for r in c["regions"] if r["name"] == "title")
            @test ct["lineheight"] ≈ 1.1 * ct["size"]
            @test c["layout"] == "title"                     # the PDF draws it with the title layout; no tag says else
            # The title of a slide is the text that the PDF draws: its `{{ }}` values are resolved.
            s = only(NS.exporter_deck(_hooknb("#%% md id=f\n## Fine {{ 1 + 1 }}\n\nText.\n"))["slides"])
            @test s["title"]["text"] == "Fine 2" && only(r["text"] for r in s["regions"] if r["name"] == "title") == "Fine 2"
        end
        @testset "the deck title is the title of the front matter" begin
            tnb = _mknb("#%% md id=t title\n# The deck\n\n### A subtitle\n\n#%% md id=b\n## Body\n\nText.\n")
            deck = NS.exporter_deck(tnb)
            @test deck["title"] == "The deck"
            @test startswith(String(first(_outline(deck))), "<!-- 16:9, 1920.0 × 1080.0 u -->\n\n# The deck\n")
            # With no title in the notebook it is "", also when the report has the file name as its title.
            unb = _mknb("#%% md id=b\n## Body\n\nText.\n")
            unb.report.title = "slidetest"
            @test NS.exporter_deck(unb)["title"] == ""
        end
        @testset "figure forms follow figure_mimes" begin
            forms(mimes) = [[f[1] for f in b["forms"]] for b in NS.exporter_deck(nb; figure_mimes = mimes)["slides"][1]["blocks"]
                            if b["kind"] == "figure"]
            @test forms(["image/png", "image/svg+xml"]) == [["image/png", "image/svg+xml"], ["image/png", "image/svg+xml"]]
            @test forms(["image/svg+xml"]) == [["image/svg+xml"], ["image/svg+xml"]]
            @test forms(["image/jpeg"]) == [String[], String[]]
            png = only(b for b in NS.exporter_deck(nb; figure_mimes = ["image/png"])["slides"][1]["blocks"] if b["cell"] == "xv")
            @test only(png["forms"]) == ("image/png", FigHook.PNG)
            # The hook draws each type once: the SVG of the Typst pass is the SVG form, and a clip type is not asked.
            cnb = _hooknb("#%% code id=xc\nFigHook.Counted()\n")
            FigHook.CALLS[] = 0
            NS.exporter_deck(cnb; figure_mimes = ["image/svg+xml", "image/png", "video/mp4"])
            @test FigHook.CALLS[] == 2
            RE._figure_forget!("xc")
        end
    finally
        delete!(SEB._EXPORTERS, "outline")
    end
end
