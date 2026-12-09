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

A file name is a relative POSIX path. A name that is absolute or has a `..` segment throws an `ArgumentError`. The export refuses the name of a file that Slate writes into the project: `doc.typ`, `deck-settings.typ`, `media.json`, and `code-dark.tmTheme`.

Slate writes each file into the Typst project directory, which is the `--root` of the compile. Put fonts under `fonts/`: Slate then passes `--font-path fonts` to Typst. To rebuild a bundle export, run `typst compile --font-path fonts doc.typ`. The source stays inline in `doc.typ`, so use `#import`, not `#include`, for code in `files`.

### How the hub gets the template

The extension manifest carries a hash of the template as `deck_template_hash` (see [`extension_manifest`](@ref)). The hub asks the worker for the bytes only when the hash changes, so a large template does not cross the gate on every run. A notebook that pins an older SEB has no hash and no template. [`deck_template`](@ref) returns the declared template as a named tuple with the fields `hash`, `source`, `settings`, `files`, and `body_width`, or `nothing`.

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

`fit` records its result for each slide as metadata under the label `<slate>`: `(kind: "fit", slide, s, f, at_floor, size)`. `s` is the text scale and `f` is the figure scale. `at_floor` is true when the slide does not fit at the text floor (the deck setting `fit.text-floor`, or 1 with `fit.text = "fixed"`). The export dialog warns about each such slide. A slide that skips `fit` gives no record.

The base `slide` and the base `fit` stay callable as `base-slide` and `base-fit` after you redefine the names. Your `slide` can call `base-slide` for the layouts that it does not change. This fragment draws a section slide in its own way:

```typst
#let slide(body, layout: none, title: none, n: none) = {
  if layout == "section" {
    page(fill: rgb("#003247"))[
      #set text(fill: white)
      #title
      #fit(body)
    ]
  } else {
    base-slide(body, layout: layout, title: title, n: n)
  }
}
```

A Typst function keeps the definitions that it saw when you defined it, so a new `fit` does not reach `base-slide`. To change `fit`, define your own `slide` as well.

## Deck settings

Deck settings are the content values of the deck: text sizes, spacing, colours, and the paint of each block. The live deck and the PDF deck read the same values. The base file `src/assets/deck-settings.toml` lists every key with its unit and its base value.

### Layers

Slate merges three layers, key by key. The first is the base file. The second is the settings of the deck template. The third is the notebook setting **Deck settings (TOML)**, with the key `decksettings`. A layer is a partial file with the same groups and keys. A key that a layer does not set keeps the value below it.

A template gives its layer with the keyword `settings` of [`provide_deck_template!`](@ref). The value is TOML text or bytes, or a `PkgAsset` that follows edits:

```julia
provide_deck_template!(@pkg_asset("typst/deck.typ"); settings = @pkg_asset("typst/deck.toml"))
```

This fragment of `deck.toml` sets the roles of a light template and its body text:

```toml
[roles]
surface = "#ffffff"
fg = "#1b1b1b"
strong = "#000000"
dim = "#5a5a5a"
accent = "#e4002b"

[text]
font = ["Brand Sans"]
size = "30u"
```

The hash of the template covers the settings. `deck_template` returns them in a `settings` field.

### Value forms

A length is a string with a unit: `"18u"` is 18 slide units, and `"0.55em"` is 0.55 of the body text size. The base file fixes the unit of each key. A ratio is a plain number. A colour is a hex value, a name from `[palette]`, a role name, or `"slate.<name>"`. A paint can also be `"none"`. A font is a list of family names.

### Colour roles and Slate palette names

The group `[roles]` has seven roles: `fg`, `strong`, `dim`, `accent`, `accent2`, `surface`, and `ink`. Other keys name a role in place of a colour, so one change in `[roles]` repaints the deck.

`slate.<name>` is a colour of the Slate palette in force, for example `slate.bg2`. The base file lists the names. In the slides PDF, the Theme picker of the export dialog chooses the palette. With no choice, `theme=light` gives Daylight and `theme=dark` gives Midnight.

A template with fixed brand colours sets `roles.surface` to a hex value. Then set each text role and each admonition accent that still follows the Slate palette. Slate warns about the ones that you leave.

Set `figures.slate-palette` to the name of a Slate palette to fix the colours of the figures. The Theme picker then does not change them. When no other value follows the Slate palette, the export dialog says that the template fixes the colours.

### Checks and warnings

Slate checks each key and value of the template layer and of the notebook layer. A check that fails gives one warning, and the value of the layer below stays. A warning never stops a deck or an export. The notebook shows the warnings under its setting, and the export dialog shows them.

The groups `rhythm`, `fit`, and `columns` are base keys. So are the structure keys of `[table]`: `text-size`, `line-height`, `pad-x`, `header-pad-y`, `body-pad-y`, and `full-width`. A template that sets one gets a warning. The notebook can set them with no warning.

### Custom properties on the live deck

The hub writes each value as a CSS custom property named `--deck-<group>-<key>`, for example `--deck-text-size`. The roles are `--deck-fg`, `--deck-strong`, and so on, and the font is `--deck-font`.

The roles, the font, and the palette are on the deck root, `.deck`. Every other value is on each slide, `.deck-slide`. The rules use `:where(…)`, so any rule in your stylesheet wins. A rule that overrides a value other than a role or the font must match `.deck-slide`, not `.deck`.

### deck-settings.typ

A slides export writes `deck-settings.typ` into the Typst project. It defines `SLIDE_W`, `SLIDE_H`, `u`, and `settings`, a dictionary with one dictionary for each group. A length is a Typst length, and a colour is an `rgb` value. The preamble imports the file, so your source reads `settings.roles.accent` directly. A file in `files` cannot have this name.

### Inter

The base font of the deck is Inter 4.1, under the SIL Open Font License. Slate ships its TTF files. A font list of the settings can name Inter. The export then copies the files into `fonts/` of the Typst project. To use another font, set `text.font`, ship the files under `fonts/` with `files`, and load the same font in your CSS.

## Draw pages with the base rhythm

The base `slide` draws its body inside `base-rhythm(body)`. This function gives the body the vertical rhythm of the live base deck, from the deck settings. A template that draws its own pages can call `base-rhythm` around its `fit` to get the same rhythm, or keep its own rules. This fragment keeps the base rhythm and replaces the page:

```typst
#let slide(body, layout: none, title: none, n: none) = page(margin: 60 * u)[
  #base-rhythm(fit(body))
]
```

## Block kinds

Slate finds the kind of each block of markdown in one place and writes it into the markdown as an element. These kinds have an element:

| Kind | Markdown | Element |
|:-----|:---------|:--------|
| `key-message` | A block quote. | `<slate-key-message>` |
| `caption` | A paragraph that is all emphasis, and each block of a cell with the `caption` tag. | `<slate-caption>` |
| `admonition` | `!!! category "Title"`. | `<slate-admonition category="…" heading="…">` |
| `figure` | A paragraph with only one image or one `{{ }}` figure value. | `<slate-figure>` |
| `table` | A table. | `<slate-table>` |

A code block and each other block have no element. The elements are in the HTML of the notebook and of the live deck, and in the markdown of the PDF exports. Outside a slide, an element makes no box (`display: contents`). On a slide, your stylesheet selects the element and its child, for example `.deck-slide slate-caption > p`.

### The draw dictionary

The PDF deck draws each kind with a function of the dictionary `draw`. The base template defines `base-draw` with one function for each kind. Each function reads the deck settings. To draw a kind in your own way, give its function in `draw`:

```typst
#let draw = (
  caption: it => text(size: 0.8em, style: "italic", it.body),
  key-message: it => block(stroke: (left: 4pt + settings.roles.accent), inset: 12pt, it.body),
)
```

`it` is a dictionary. `it.body` is the content of the block. The attributes are `category` and `heading` for an admonition, and `number` for the caption of a numbered figure. A function paints a block and does not size it. A key of `draw` that is not a block kind gives an export warning.

A template that does not call `base-rhythm` keeps each block as its markdown gives it. A function in `draw` always applies.

## Drawing figures for the PDF

A package can draw the picture of its own figure type for the PDF export. Define a method of [`slate_export_figure`](@ref) for each picture format that the type can write. This fragment writes an SVG for a type `MyPlot`:

```julia
using SlateExtensionsBase

function SlateExtensionsBase.slate_export_figure(io::IO, ::MIME"image/svg+xml", p::MyPlot, ctx)
    write(io, my_svg(p; width = ctx.width, dark = ctx.dark))
    return true
end
```

The method writes the picture to `io` and returns `true`. It returns `false` to decline, and the default method declines. Do not give `ctx` a type.

Slate calls the hook when a Typst PDF export needs the figure. The call runs on the worker that ran the cell, on the value that the cell showed. It needs no browser tab. The export asks for `application/pdf`, then `image/svg+xml`, then `image/png`, and uses the first format that a method writes.

When the hook declines or throws, Slate uses the `exportFigure` function of a component, then the output as the cell showed it. A throw adds one line to the export warnings.

The worker keeps the value of each output whose type has a method, until the cell runs again. A cell that Slate restored from its memo has no value. The export then uses the stored output and warns with the names of those cells. Run the cell with its ▶ button to compute the value.

### FigureContext

`ctx` is a [`FigureContext`](@ref). Your method reads these fields:

- `width`: the width of the column of the figure, in CSS px. On a slide, 1 px is 1 `u`.
- `max_height`: on a slide, the largest height of the figure, the figure cap. It is `nothing` in a document.
- `scale`: the factor for a raster. Slate gives 2.
- `slate_palette` and `dark`: the name of the Slate palette of the figures, and `true` when it is dark.
- `text_size`: the size of the body text of the page in the same px. Set the text of the figure relative to it.
- `roles`: the colour roles as hex values.

A test in your package can make a `FigureContext` from the first five fields. Each later field has a default. The `exportFigure` function of a component gets `width`, `max_height`, `scale`, `text_size`, and `roles` in its `ctx` too.

### The size of the picture

A picture from the hook has the size of the live figure. This is the page size of its PDF or SVG, or half the pixel width of its PNG. An SVG with no absolute `width` or `height` in its root tag fills its column.

### The body width

Slate computes `width` from the columns of the slide. The base body is the slide width less 240 u. If the body of your template has another width, state it with the keyword `body_width` of [`provide_deck_template!`](@ref), in `u`:

```julia
provide_deck_template!(@pkg_asset("typst/deck.typ"); body_width = 1818)
```

A value that is not a number in (0, 10000] throws an `ArgumentError`. `deck_template` returns the width in a `body_width` field.

## Layout source and regions

An exporter needs to know where the PDF deck puts each block. Slate reads these places from the Typst project.

### Marks

Each block of a slide is one `#blk(…)[…]` call in `doc.typ`. A compile with the input `slate-marks=1` writes one record for each block and each region, as metadata under the label `<slate>`. A compile with no such input writes none, and the pages are the same. Read the records with `typst query`:

```sh
typst query doc.typ "<slate>" --input slate-marks=1 --field value
```

The record of a block or a region has its `page` and its text size `size`. It has its box too: `x`, `y`, `w`, and `h`. All lengths are in `u`, from the top left corner of the page.

The record also has `lh`, the line height of its text: the distance between two lines.

### Regions

`region(name, body)` draws `body` as the region `name` of the slide. The names are `title`, `subtitle`, `byline`, and `abstract`. A template that draws such a part from notebook content must put it in `region`. Else an exporter gets no region and no region text. This fragment draws the regions of a title slide:

```typst
#let metablock(title, subtitle, byline, abstract) = {
  region("title", text(size: 80 * u, weight: "bold", title))
  if subtitle != none { region("subtitle", text(size: 40 * u, subtitle)) }
  if byline != none { region("byline", byline) }
}
```

Slate warns when a region is taller than its container, outside the page, over another region, or over a block. The check runs `typst query` beside the compile. A query that fails gives one warning, and the export goes on.

On the live deck, `.slide-title` has `data-deck-region="title"`. The subtitle and the byline of a `title` cell and the text of an `abstract` cell are in `<slate-subtitle>`, `<slate-byline>`, and `<slate-abstract>` elements.

### Centre slides

`center-body(body)` gives the body of a `layout=center` slide the width of its content, as the live deck does. The base `slide` uses it. A template that draws its own centre slide calls `fit(center-body(body))`.

## Exporters

An exporter adds a file format of the slide deck. Call [`register_exporter!`](@ref) from `__init__`. This example writes a Markdown outline:

```julia
using SlateExtensionsBase

register_exporter!("outline"; label = "Markdown outline", ext = "md", mime = "text/markdown") do deck
    io = IOBuffer()
    println(io, "# ", deck["title"])
    for (i, s) in enumerate(deck["slides"])
        t = s["title"]
        println(io, "\n## ", i, ". ", t === nothing ? "(no title)" : t["text"])
        for b in s["blocks"]
            b["markdown"] === nothing || println(io, "\n", strip(b["markdown"]))
        end
    end
    take!(io)
end
```

The export dialog shows `label` next to the built-in formats. The route `GET /api/<notebook>/export/<name>` gives the file, and so does the tool `export(notebook; format, path)`. On an export, Slate builds the deck value on the hub and calls `f(deck)` on the worker of the notebook. `f` returns the bytes of the file, as a `Vector{UInt8}` or a `String`.

The route reads only the query keys `theme` and `charttheme`, which choose the Slate palette. Nothing of the query reaches `f`. Read other options from the state of your package.

### Names and limits

The hub checks each value and drops an exporter that fails, with a warning in its log. `name` has 1 to 32 lowercase letters, digits, and `-`. `ext` has 1 to 8 lowercase letters or digits. `mime` and each entry of `figure_mimes` are `type/subtype` MIME types. A later call with the same `name` replaces the exporter. The hub refuses a file of more than 256 MiB.

### Warnings

`f` can return the tuple `(bytes, warnings)`, where `warnings` is a `Vector{String}` with one line for each problem. The export warnings of the slides PDF come first, then those of the exporter. The export dialog shows them, the route sends them in the header `X-Slate-Warnings`, and the tool lists them in its answer. The file is written all the same.

Slate adds warnings from the deck build. A markdown image that is not in the project does not stop the export. The PDF deck shows its alt text, and the export warns. A cell that stopped with an error, and a `{{ }}` value that threw, give a warning too.

### The deck value

`deck` is a `Dict{String,Any}` with string keys and plain Base values. A length is in `u`. A box is a `Dict` with the keys `"x"`, `"y"`, `"w"`, and `"h"`, from the top left corner of the slide. The boxes come from the slides PDF. A later Slate can add keys, so ignore a key that you do not know.

| Key | Value |
|:----|:------|
| `"title"` | The deck title, or `""`. |
| `"size"`, `"ratio"` | The slide size `(w, h)` in `u`, and `"16:9"`, `"16:10"`, or `"4:3"`. |
| `"settings"` | The merged deck settings, one `Dict` for each group, with colours as hex. |
| `"slides"` | One `Dict` for each slide, in order. |

A slide has `"layout"`, `"title"`, `"notes"`, `"transition"`, `"auto"`, `"regions"`, and `"blocks"`. A block has `"kind"`, `"cell"`, `"markdown"`, `"box"`, `"size"`, and `"lineheight"`. A figure also has `"forms"`: pairs of a MIME type and bytes, in the order of `figure_mimes`.

A video or audio type in `figure_mimes` asks for the video and audio files of markdown. A clip such as `![a clip](clip.mp4)` is then a figure block with one form, the bytes of the file.

The docstring of [`register_exporter!`](@ref) has the full schema.

## Grid additions

A `:::: grid` group adds two things to the deck value. Each slide has a list `"cells"` with one `Dict` for each grid cell. A grid cell has the keys `"path"`, `"align"`, and `"valign"`. `"box"` is the whole grid cell with its pad, or `nothing`. `"fill"` is a hex string, or `nothing` for no fill.

Each block has a `"path"`. It is a vector of `[group, container]` pairs, outermost first, one pair for each `:::: columns` or `:::: grid` around the block. Both numbers start at 1. A block is in a grid cell when its path starts with the path of the cell.

The deck settings have the group `[grid]`. `gap` is the gap between the tracks and between the rows. When no layer sets it, it is `columns.gap`. `pad` is the space inside a grid cell that has a fill. A template can set `grid` with no warning, because `grid` is not a base group.
