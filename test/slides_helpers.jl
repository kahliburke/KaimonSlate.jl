# The setup that the slide deck test files (`test_slides*.jl`) share. Each file includes it into its
# own module.
using ReTest
using Poppler_jll
import JSON
using KaimonSlate
const NS = KaimonSlate.NotebookServer
const RE = KaimonSlate.ReportEngine

_mknb(src) = NS.LiveNotebook("deck", "/tmp/slidetest.jl", RE.parse_report(src),
    RE.InProcessKernel(), 1, String[], String[], ReentrantLock(), Channel{String}[],
    ReentrantLock(), "", false, Dict{String,String}())

# Types whose values have a figure hook (SlateExtensionsBase `slate_export_figure`), for the tests of
# the figure hook, the layout source and the exporter hook. A decline or a throw takes the next path.
module FigHook
import SlateExtensionsBase as SEB
struct Svg end
struct Decline end
struct Boom end
struct Two end                                     # draws itself as SVG and as PNG, and counts the calls
const PNG = UInt8[0x89, 0x50, 0x4e, 0x47]
const CALLS = Ref(0)
Base.show(io::IO, ::MIME"text/html", ::Two) = print(io, "<div>live plot</div>")
SEB.slate_export_figure(io::IO, ::MIME"image/svg+xml", ::Two, ctx) =
    (CALLS[] += 1; print(io, "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"200\" height=\"100\"/>"); true)
SEB.slate_export_figure(io::IO, ::MIME"image/png", ::Two, ctx) = (CALLS[] += 1; write(io, PNG); true)
Base.show(io::IO, ::MIME"text/html", ::Svg) = print(io, "<div>live plot</div>")
SEB.slate_export_figure(io::IO, ::MIME"image/svg+xml", ::Svg, ctx) =
    (print(io, "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"", ctx.width, "\" height=\"100\" data-cap=\"",
           ctx.max_height, "\" data-palette=\"", ctx.slate_palette, "\" data-text=\"", ctx.text_size,
           "\" data-fg=\"", ctx.roles["fg"], "\" data-accent=\"", ctx.roles["accent"], "\"/>"); true)
const STATIC = "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"300\" height=\"100\" id=\"static\"/>"
Base.show(io::IO, ::MIME"image/svg+xml", ::Union{Decline,Boom}) = print(io, STATIC)
SEB.slate_export_figure(::IO, ::MIME"image/svg+xml", ::Decline, _) = false
SEB.slate_export_figure(::IO, ::MIME"image/svg+xml", ::Boom, _) = error("boom\nsecond line")
end

# A notebook whose cells ran in this process, so that the figure values are kept here.
function _hooknb(src)
    nb = _mknb(src)
    Core.eval(RE.report_module(nb.report), :(const FigHook = $FigHook))
    foreach(c -> RE.eval_cell!(nb.report, c, nb.kernel), nb.report.cells)
    return nb
end

# A notebook of `src` with a temporary asset directory that holds the files (`name => content`).
# `mk` makes the notebook; use `_hooknb` when a cell must run.
function _assetnb(src, files::Pair...; mk = _mknb)
    root = mktempdir()
    for (name, content) in files
        write(joinpath(root, name), content)
    end
    nb = mk(src)
    nb.report.meta["assetbase"] = root
    return nb
end

# Build the slides project of `nb`, call `f(dir)` and remove the project. Return what `f` returns.
function _with_project(f, nb; kw...)
    dir = NS._build_slides_project(nb; kw...)
    try
        return f(dir)
    finally
        rm(dir; recursive = true, force = true)
    end
end

# A deck template, as `notebook_deck_template` returns it.
_tpl(; hash = "h", source = "", settings = "", files = Dict{String,Vector{UInt8}}(), body_width = nothing) =
    (; hash, source, settings, files, body_width)

# Call `f(path)` on a PDF that is given as bytes or as a path. A PDF given as bytes is a temporary file.
function _withpdf(f, pdf)
    pdf isa AbstractString && return f(pdf)
    path = tempname() * ".pdf"
    write(path, pdf)
    try
        return f(path)
    finally
        rm(path)
    end
end
# The text of a PDF (Poppler `pdftotext`; `args` are extra options), and the fonts that it embeds.
_pdftext(pdf, args = ``) = _withpdf(f -> read(`$(Poppler_jll.pdftotext()) $args $f -`, String), pdf)
_pdffonts(pdf) = _withpdf(f -> read(`$(Poppler_jll.pdffonts()) $f`, String), pdf)

# A tool type for `create_tools` that keeps what each tool was registered with.
struct _XTool; name::String; f::Any; timeout_ms::Any; end
_XTool(name, f; timeout_ms = nothing) = _XTool(String(name), f, timeout_ms)
