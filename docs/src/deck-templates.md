# Deck templates

A deck template sets the look of the slide deck of a notebook. A package declares it, and every notebook that loads the package gets it. This page is for the authors of such packages. To arrange the slides of one notebook, read [Slides & Present](slides.md).

A template is Typst code. The hub adds it to the Typst project of the PDF deck export, after the base template of Slate. Your code can redefine the functions that draw a page. The Typst source does not change the live deck. The live deck takes its style from CSS that your package ships through the functions in [Front-end extensions](frontend-extensions.md).

The deck template functions need SlateExtensionsBase (SEB) 0.11.4 or later, as in [Writing an Extension](extensions.md).

## Declaring a template

Call [`provide_deck_template!`](@ref) from the `__init__` function of your package. This fragment declares a template with one layout file and one font:

```julia
using SlateExtensionsBase

function __init__()
    provide_deck_template!(
        @pkg_asset("typst/deck.typ");
        files = Dict(
            "layouts/title.typ" => @pkg_asset("typst/layouts/title.typ"),
            "fonts/Brand-Regular.ttf" => read(joinpath(pkgdir(@__MODULE__), "fonts", "Brand-Regular.ttf")),
        ),
    )
end
```

The first argument is the Typst source, as text. The keyword `files` maps a file name to its bytes: the layout catalogue, the art, and the fonts that your source reads. A later call replaces the template.

A file name is a relative POSIX path. A name that is absolute or has a `..` segment throws an `ArgumentError`. The export refuses the name of a file that Slate writes into the project: `doc.typ`, `media.json`, and `code-dark.tmTheme`.

Slate writes each file into the Typst project directory, which is the `--root` of the compile. Put fonts under `fonts/`: Slate then passes `--font-path fonts` to Typst. To rebuild a bundle export, run `typst compile --font-path fonts doc.typ`. The source stays inline in `doc.typ`, so use `#import`, not `#include`, for code in `files`.

### How the hub gets the template

The extension manifest carries a hash of the template as `deck_template_hash` (see [`extension_manifest`](@ref)). The hub asks the worker for the bytes only when the hash changes, so a large template does not cross the gate on every run. A notebook that pins an older SEB has no hash and no template. [`deck_template`](@ref) returns the declared template as a named tuple with the fields `hash`, `source`, and `files`, or `nothing`.

`source` and each value of `files` can be a [`PkgAsset`](@ref), which `@pkg_asset` returns. A `PkgAsset` is a string that remembers its path. Slate reads the file again when its modification time changes. An edit reaches the next export with no run and no worker restart. A value that is plain bytes does not follow edits.

## The Typst API of a template

The base template defines the functions that draw the deck. Your source comes after it in the same file. A `#let` in your source replaces the base definition for all code that follows. These names matter to a template:

- `slide(body, layout: none, title: none, n: none)` draws one page. `layout` is the string of the `layout=` tag, or `none`. The title page, the references page, and each notes page pass `"title"`, `"references"`, and `"notes"`. `title` is the `heading` element that starts the slide, or `none`. `n` is the number of the slide on a notes page.
- `fit(body)` makes a tall body smaller, so that it fits the page.
- `slidecols(widths, ..cols)` draws a row of columns. `widths` has one entry for each column: a ratio, a length, or `none` for a column that takes an equal share of the rest. The other arguments are the column bodies.
- `SLIDE_W` is the page width.

This fragment draws every page on a dark fill. It passes the body through `fit`, so that a tall body fits the page:

```typst
#let slide(body, layout: none, title: none, n: none) = page(fill: rgb("#003247"))[
  #set text(fill: white)
  #title
  #fit(body)
]
```

The base deck draws each `:::: columns` group with `slidecols`. A template can redefine it.

The preamble also defines `SLIDE_H` and the slide unit `u`. One `u` is 1/1920 of the page width at 16:9 and 16:10, and 1/1440 at 4:3. This is the unit of the live canvas, so `120 * u` takes the same share of the slide as 120 CSS px on the live deck.

`fit` records its result for each slide as metadata under the label `<slate>`: `(kind: "fit", slide, s, f, at_floor, size)`. `s` is the text scale and `f` is the figure scale. `at_floor` is true when the slide does not fit at the smallest text scale. The export dialog warns about each such slide. A slide that skips `fit` gives no record.
