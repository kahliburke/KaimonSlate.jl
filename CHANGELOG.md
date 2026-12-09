# Changelog

Notable changes to KaimonSlate, newest first. Each entry is the release notes for that version, so
the wording is the one published at the time rather than a later summary.

`SlateExtensionsBase` lives in `lib/` and versions separately, with its own
[changelog](lib/SlateExtensionsBase/CHANGELOG.md); where a release requires a particular version of
it, the entry below says so.

Entries for 1.3.0, 1.3.1, 1.5.2 and 1.10.0 were reconstructed from their commits, because no notes
were written when they went out. They are marked.

## [Unreleased]

### Added

- A package can declare a Typst deck template with `provide_deck_template!` (`SlateExtensionsBase` 0.11.4, now required). The manifest
  carries a hash, and the hub asks the worker for the bytes only when the hash changes. The PDF deck export puts the template source
  after the default preamble, so a `#let slide` replaces the default.
  The template files go into the Typst project, and a `fonts` directory gets `--font-path`. The export refuses a template file that has
  the name of a file that Slate writes (`doc.typ`, `deck-settings.typ`, `media.json`, `code-dark.tmTheme`).
- Deck settings: one set of content values for the live deck and the PDF deck. The base file
  `src/assets/deck-settings.toml` lists every key. A template adds a partial file with `provide_deck_template!(…; settings)`,
  and the notebook setting **Deck settings (TOML)** (`decksettings`) adds a second. The hub merges the layers key by key.
  A bad key, unit, or value gives a warning in the setting and the export dialog. A colour is a hex value, a `[palette]` name,
  or `slate.<name>`. Each value is a `--deck-*` custom property, and a slides export writes `deck-settings.typ` into the project.
  The setting `text.list-marker` sets the bullet colour (`accent`).
- Slate finds the kind of each markdown block once and writes an element around it: `<slate-key-message>`, `<slate-caption>`,
  `<slate-admonition>`, `<slate-figure>`, `<slate-table>`. They make no box outside a slide, and a slide stylesheet selects them.
  The base preamble has `base-draw`, one function for each kind. A template replaces one with `#let draw = (caption: it => …)`.
- `SlateExtensionsBase.slate_export_figure(io, mime, x, ctx)` lets a package draw its figures for the Typst PDF export, as PDF, SVG, or
  PNG, on the worker, with no open tab. `ctx` (`FigureContext`) gives the width, figure cap, scale, palette, `text_size`, and colour
  `roles`. A throw gives an export warning. `provide_deck_template!(…; body_width)` gives the body width in `u`.
- Regions: the base preamble has `region(name, body)`. A template names each region it draws: `"title"`, `"subtitle"`, `"byline"`, `"abstract"`.
  The live deck has `data-deck-region` and `<slate-*>` elements for the subtitle, byline, and abstract. A compile with `--input slate-marks=1`
  writes the box and size of each block and region under `<slate>`: read them with `typst query doc.typ "<slate>"`.
  The export dialog warns of a region out of its area or over another. `center-body(body)` sizes the body of a centre slide.
- `register_exporter!(f, name; label, ext, mime, figure_mimes)` adds an export format of the slide deck. The dialog lists it, and the
  route `/api/<notebook>/export/<name>` and the tool `export(notebook; format, path)` give the file. `f(deck)` runs on the worker and
  can return `(bytes, warnings)`. The hub checks the name, extension, and MIME types, and refuses a file over 256 MiB.
  A markdown video or audio file reaches `f` as a figure block when `figure_mimes` lists its type. The deck value has the merged deck
  settings, and the marks of the layout source gain the line height `lh` of each block and region.
- A `:::: grid` group: a CSS grid live and a Typst `grid` in the slides PDF, from the same markdown. It takes `columns` and `gap`;
  each `::: cell` takes `fill`, `align`, `valign`, and `size`. Grids nest. The settings group `[grid]` has `gap` and `pad`.
  A bad value shows an outline with a tooltip and an export warning. The notebook page and HTML export show the columns with no
  fill. The exporter deck value gets `"cells"` and a block `"path"`.
- A `{{ echart(…) }}` value goes into the PDF deck and an exporter: the open tab draws the SVG at the width of its column,
  also in a grid cell. With no open tab, the export gives a warning that names the cells.
- Deck setting `fit.text`: `"auto"` (the default) or `"fixed"`. With `"fixed"` the text scale is 1 on each slide of the live deck
  and the PDF deck, so the same kind of content has the same size on each slide. Figures and wide equations still get smaller.
- A slide that does not fit at the text floor has a red edge round its body on the contact sheet, also in a capture of the sheet, and
  on the live deck in a window. Full screen (`f` or F11), a tab recording, an app, a capture of one slide, a video render and the
  deck print do not show it.
- A `::: {.table widths="auto 3 1 1"}` fence sets the column widths of the table in it, on the live deck and in the PDF deck: an
  `auto` column takes the width of its content and does not wrap, and the numbers share the rest, as Typst `fr` columns. You can
  also put the fence around the markdown output of a code cell. An exporter gets the widths in the cell marks of the table. A
  count that is not the number of columns gives a dashed outline round the table and an export warning.
- Deck setting `text.sublist-size` (default `"1em"`): the text size of a nested list, in em of the list around it, on the live deck
  and the PDF deck. Each level takes the factor once more.

### Changed

- The PDF deck reads the layout tag and title of each slide from the slide model of the live deck. The preamble defines `SLIDE_W` and `fit(body)`.
  It also defines `slidecols(widths, ..cols)` and `slide(body, layout: none, title: none, n: none)`. A template can redefine them.
  The title, references, and notes pages pass their name as `layout`.
  On the live deck the first heading of a slide is in `.slide-title`, and a slide with a `title` cell has `data-role="title"`.
- One fit for text and figures on both decks. The preamble defines `u` and `SLIDE_H` and records each fit as `(kind: "fit", …)`
  under `<slate>`. A slide below the floor gives a warning in the export dialog, `X-Slate-Warnings`, the `export_pdf` answer, and deck print.
- The default `slide` draws its body in `base-rhythm(body)`. A template with its own pages keeps its rules, or calls `base-rhythm`.
  The default `slide` stays callable as `base-slide`, and the default `fit` as `base-fit`.

### Visible changes

- The PDF deck draws `center` and `section` slides and `:::: columns` with widths as the live deck does. A title above a figure in a second column spans both.
- On the live deck, a markdown video takes the width of its column at its own aspect ratio, up to the figure cap. It had `max-width: 100%`.
- Smallest text scale: 0.62 (was 0.5 in the PDF). A tall slide shares the shrink: at text scale `s` a figure keeps `(1 + s) / 2`. Live charts shrink with it.
- One figure cap, 0.7 of the slide height, for pictures and charts on both decks. A chart that fits is about 15 % smaller.
- On the live deck, a capped image keeps its aspect. The fit scales an SVG or canvas output (a Plotly plot) as a figure.
- PDF `u` is 1/1920 of the page width at 16:9 and 16:10, and 1/1440 at 4:3, as live. The PDF text size stays 50.67 u, which is 19 pt at 16:9.
- The PDF column gap is 56 u and code is 0.62 em (was 8.5 pt). Wide display math shrinks to 0.4.
- On the live deck, a cell that held only the slide heading is not drawn. A markdown output of a code cell is at body size (was 0.7 em)
  and as wide as its column, as in the PDF deck (it had 12 px of padding at each side).
- A slide that does not fit at the text floor gives the warning "Slide N does not fit: its end runs past the page bottom." in the
  export dialog and the deck print.
- PDF body text is 34 u (was 19 pt), as live. The row gap is 48 u.
- Inter 4.1 is the base font on both decks (the PDF used New Computer Modern). Slate ships it (OFL, 1.7 MB). The live base CSS reads the deck settings.
- The slides PDF takes the Theme picker palette (`light`: Daylight, `dark`: Midnight). Text is no longer black.
- A template with `figures.slate-palette` fixes the figure palette in the PDF, deck print, live charts, and captures. The export dialog says so.
- PDF geometry as the live deck: body padding 84, 120, and 72 u, body at the top, slide number at the bottom right.
- PDF headings take the sizes of the settings and the live weights; a level-2 heading has the accent bar.
- PDF lines and blocks follow the live rhythm: CSS line boxes, settings spacing, 18 u below cells, no space below a table.
- Live deck: a heading has `rhythm.heading-above` and a block quote has no indent. A nested list has item spacing, and a markdown cell pads 12 by 16 u.
- Code takes `code.font`; output blocks have a `code.fill` band, with no red tint, on both decks.
- PDF output text is 0.7 em of the body (was 0.56 em). PDF figures have their natural size, at most their column.
- Base tables take `[table]` on both decks: full width, 0.8 em text, bold header on a fill, a rule under each row. The setting
  `table.rule-width` (2 u) sets that rule; `0u` removes it. PDF list markers are `•`, `◦`, `▪`.
- A key message is a band with a left bar, and a caption is 0.8 em in the dim colour, on both decks. A `caption` cell prints "Figure N.".
- An admonition on a slide is a box with a left bar and a bold heading on both decks. Article and report PDFs draw the box too.
- PDF figures have `figures.radius` corners.
- A `Markdown.MD` value of a code cell (`md"…"`, `@doc`) renders as a markdown cell, not as Julia's HTML.
- An output with no picture in the PDF export prints a note, in documents too. A figure-hook picture has its live size.
- The PDF title slide has the live sizes: title 0.94 em (was 2.4), dim subtitle at its heading size, byline at body size. The live deck centres them.
- The PDF deck draws every line of a `title` cell on the title slide. A `center` slide body is as wide as its widest content.
- A markdown video or audio file alone in a paragraph has the live box in the PDF deck, with a placeholder. Audio is 300 × 54 u.
- Both decks find `:::: columns` and `:::: grid` in one CommonMark parse. A fence that does not close reads the same, and `width=33.3` is 33.3 %.
- A code-cell chart on a slide has its live size in the PDF deck. A markdown picture with a size of its own is that many `u` wide live.

### Fixed

- A `[@fig:label]` on a slide is `Figure N` in the PDF deck. It was a citation, and the reference printed as `(fig:label?)`.
- A picture narrower than its column has its own box in the layout.
- A missing image no longer stops the PDF export: the alt text shows, with an export warning. A cell error on a slide gives a warning.
- An audio file from image syntax shows its controls.
- A `{{ echart(…) }}` chart draws on the notebook page and the live deck at page load, not only after a theme change.
- The PDF finds the block kinds of a markdown source before it drops the `:::` fence lines, as the live view does. So a block
  next to a fence line keeps its kind: an image in a `::: step` is a figure, and an emphasis paragraph in a `::: step` is a caption.
  The `:::` and `. . .` lines of a markdown output of a code cell no longer print as text.
- A code cell with no output right after the `title` cell no longer gives a blank page after the cover in the PDF deck and an
  exporter. A slide with no title and nothing to draw has no page.

## [2.6.0] - 2026-12-02

### Added

- A background job (an `eval`, `run`, `add_cell` or `edit_cell` handed back as a job id) tells the agent that started it when it finishes, with KaimonGate 1.10 or later and Kaimon's job-notice bridge set up, so the agent doesn't have to poll `check_eval`. An agent that receives notices is told so when the job id is handed back and when it checks the job.

## [2.5.0] - 2026-11-30

### Added

- The hub's front page has a Settings button. It opens the same Global settings as a notebook's
  Settings, less the rows that configure a notebook's editor.
- Settings has a Notebooks section: where notebooks run (the hub's default run location) and
  whether opening one starts its worker. Both were controls on the front page's open bar.
- The front page follows the Slate theme, and a theme picked in one tab repaints the others.
- Open on the front page shows a file browser over the hub's disk when the typed path is empty, a
  folder, missing, or not something Slate opens. It starts in the typed folder, and the chosen file
  fills the open box. ⌘O (Ctrl+O off a Mac) uploads a file from the browser's computer, which is how
  a file reaches a hub on another machine; it replaces the Upload button.
- The front page's version opens a panel describing the hub: where Slate was loaded from and whether
  that copy changed since it started, whether Kaimon started it, its address and state folders, and
  the machine. Copy puts it on the clipboard for a bug report.

### Changed

- The interface draws its icons as SVG instead of emoji, on the hub page and the notebook page. An
  emoji comes from the system's colour font, so its size and baseline differed between browsers and
  platforms and rows of controls did not line up. The icons are Lucide, in one sprite at
  `src/assets/js/icons.js`.
- A status icon (passed, warning, failed) is coloured by its state from the theme palette.
- Every control on the notebook toolbar has one height, and the ⌘K hint is a search field that opens
  the command palette.
- A cell's header keeps the actions used most — ask the agent, hide code, tags, add a cell below —
  and moves the rest, delete included, into a ⋯ menu. Trace and surfaced controls show in the header
  only while they are on; the tag button takes the accent once a cell has tags.
- The docs panel opens as a search field over a list of common lookups and widens to the two-pane
  view only when there are results. Name suggestions show inside the panel.
- Panel headers (pipeline, contents, files, agent and the rest) share one button style.
- The front page's header buttons are icons, with their names as tooltips.

### Fixed

- Docs search falls back to matching words when its embedding model is unavailable, instead of
  returning nothing.
- Looking up a macro by name in the docs panel (`@bind`, `Mod.@time`) finds its docstring.
- Name suggestions in the docs panel were cut off by the panel's edge.
- Clearing the docs search box left the previous results on screen.
- The Files panel's dotfiles toggle read "Hiding dotfiles" while it was showing them.
- The pipeline header's cell and edge count wrapped over several lines in a narrow pane.

## [2.4.0] - 2026-11-25

### Added

- While a notebook starts, its worker's pill stays amber until a cell can run, and names what it
  waits on: starting the worker, loading the notebook's packages, precompiling (`k/N`), analyzing
  imports. The run status says the same with a running clock and the number of cells queued.
  Cells waiting in the run read QUEUED, and the cell whose packages are loading reads LOADING.
- Markdown reads Documenter's forms: a span in two backticks and a ```` ```math ```` fence are math,
  and strikethrough, task lists and footnotes render. The page, the PDF and the docs export agree.
- A bibliography's references card signs in to a site that offers OAuth. Sign in opens the site's
  approval page, and the hub keeps the tokens with its secrets and renews them. A pasted token
  still works for a site with no sign-in.

### Changed

- A citation group renders as one citation in every view: the live page, the HTML and Markdown
  exports and the docs bundle. Author-date styles name an author's consecutive works once, and the
  bare `@key` form reads as a narrative citation, `Knuth (1984)`.
- A work with no author is cited by its title, `(Water levels, 2026)`.
- Adding a package to a notebook runs a plain `Pkg.add`, which is faster in a large environment.
- The sign-in result page uses Slate's dark palette, and light only when the system asks for it.

### Fixed

- A cold notebook environment precompiles, with its progress shown, before the cells run. On
  Julia 1.13 the narrated pass never ran, and the first cell compiled everything with nothing shown.
- A notebook's fork is kept when its rebuild fails, and so are the region workers' copies of it.
  The footer's packages and the project's entries are checked against the registries by UUID
  before a fork uses them, so a name listed under another package's UUID is reported.
- A sweep's task environment builds from a project that is not a package.
- Update works for a package the notebook inherits from its parent project.
- A memo value holding a closure built inside another notebook closure restores in another process.
- In the PDF, a bracketed key the bibliography lacks prints as the key, marked, and the export
  completes.
- A markdown cell whose prose shows a `#%%` line in a code block reads back whole.
- A machine whose default Julia differs from the hub's keeps its built environment between starts.
- A `using` cell that mirrors to a region is not treated as orphaned while the region comes up.
- A replaced ssh session is announced as dropped only if it had signed in.
- An image or video in a slide's markdown or output gives up height to fit the slide, as a
  `slide_figure` does, so the slide's text keeps its size.
- `?deck=sheet`, `?deck=print` and `?deck=S.K` wait for the cells' images before they copy a slide.
  A markdown cell or an output with an image fills in only after the image decodes, so a capture
  taken at once showed the cell empty: a contact sheet with no figures and no markdown images.
  (#89, @disberd)
- `?deck=sheet` and `?deck=print` fit each slide again after its images load. The fit ran when the
  slide was drawn, and a copied image has no size then, so a slide with a markdown image kept full
  size, ran past its box, and the footer cut the last lines. (#89, @disberd)
- A tall slide in the PDF deck starts below the top margin. The fit shrinks the slide, but the
  page centred it at its height before the shrink, so the title sat above the page edge.
  (#88, @disberd)

## [2.3.1] - 2026-11-23

### Fixed

- A notebook saved with CRLF line endings, as a Windows checkout under `core.autocrlf` writes it,
  reads the same as with LF. Markdown cells showed their `@md"""` wrapper, and cells showed as
  edited in the browser.
- A standalone app's environment updates to the latest Kaimon on each start. Kaimon is bounded to
  2.x there, and the launcher starts Julia without the user's startup file.

## [2.3.0] - 2026-11-23

### Added

- **`Form` control.** `@bind costs Form(years = Slider(1:10), price = Slider(5_000:5_000:200_000))`
  groups several controls that are applied at once. Moving a field edits a draft in the page, and
  Apply sends every field, so the cells reading the form run once. It binds a NamedTuple of the
  fields' values, each as its own control would bind it. `set_bind(:costs, (; years = 3))` applies
  values from a cell, with a field left out taking its default. The controls palette and the design
  graph's tooltip list a form's fields.
- A sweep's card says what changed since its cell's last run. Each run records the parts of its
  key, with the environment broken down by package source, so a cell that runs under a new key
  names what moved and the run it replaces.
- The Sweeps panel tells runs of one sweep apart, and a click copies a run's id. `Sweep.reopen`
  takes the id as the panel shows it.
- A sweep's card can be a section of another card that hosts it: with `:sweep_hosted` on the
  display context it drops its frame and chart, offers only Logs, and leaves driving the run to
  the host. A hosted card is left out of the Sweeps panel.
- A machine whose juliaup runs another Julia version gets the hub's version added by a prepare,
  and every Julia Slate starts there asks for it with `JULIAUP_CHANNEL`. The user's default
  channel is left alone.

### Changed

- A hub-resolved sweep runs in a snapshot of its developed sources. Each version of the sources
  gets its own environment beside the shared one, and a sweep already running keeps the code its
  key names.
- A cluster's runs advance in one pass at a time, which the hub serves for every notebook and
  worker on its machine. The pass asks the scheduler and pulls results in one round trip, launches
  with the store's changes in another, and skips finished runs. Each cluster advances on a task of
  its own, so a host that stops answering holds only its own sweeps. Slow cluster operations are
  logged with where they spend their time.
- `Sweep.logs` reads a job's output through the same listing the log viewer uses, headed by its
  try when a task was launched more than once. A plain-SSH machine keeps each launch's log.
- A bind cell's controls line up in shared columns, and a label reads as text. Only a slider, a
  labelled toggle and a pick keep a readout beside them.
- Markdown cells render in the parallel batch, each as soon as the cells it interpolates from
  finish.
- A notebook's checkout inside its project is recorded in the footer relative to the project, so
  it resolves wherever the project is cloned.

### Fixed

- An app installed from a bundle keeps its project's `Project.toml`. The app runs in the project
  it shipped, which Slate no longer re-seeds as if it were a notebook's forked environment, so the
  notebook's `using` of its own package resolves.
- A region worker defines the functions and types of the cells it reads, and a value holding a
  notebook closure crosses to another worker with its code.
- A restored cell's methods are defined under the cell's file and its statements recorded, so a
  sweep ships the helpers a restored cell defines.
- A package from a registry only this machine reaches is sent to another machine as source. A
  failed Pkg run is reported from its error line.
- A remote mirror's pull cannot skip a file across concurrent pulls or a failed transfer, and a
  chunk whose job is seen gone is pulled for again before it is launched a second time. Lock order
  between the collector and the store is consistent.
- A worker asked to shut down exits cleanly, after its atexit hooks and output flush, instead of
  crashing while threads are still in native code.
- A bind value reaches the worker as plain Base types, so a structured value set from the page or
  the `set_bind` tool arrives in a worker without the JSON package.
- The worker accepts DedicatedThreads 0.2.

## [2.2.0] - 2026-11-16

### Added

- An HTML export can carry a table of contents. Turn on **Contents** in the export dialog, or add
  `?toc=1` to the export route, and the page gets a button that opens a side panel of the
  document's headings. The panel highlights the section you are reading, and each heading gets an
  anchor you can link to.
- **Print the live deck.** A new PDF layout, "Slides — as presented (Chrome)", prints the
  deck as the audience sees it: the hub opens `?deck=print` in headless Chrome, one page per slide
  at its last step, with the deck's own CSS. Text and SVG stay vector. `export.pdf?layout=present`,
  or `export_pdf(notebook; layout = "present")`. Steps "Every step" (`steps=all`) prints a page for
  each build step of a slide instead.
- **Format cells.** "Format selected cell(s)" (⌘⌥L) and "Format all cells" in the command palette
  format code with Runic, on the hub, or Fatou, in the browser from its WASM build. A notebook's
  Formatter setting picks one; otherwise a `fatou.toml` up to the repository root selects Fatou,
  then the global default in Settings. Formatted text is applied only when it parses to the same
  program as the source. See "Formatting code" in the notebook basics.
- The deck print, deck video and slide views run in Edge or Brave as well as Chrome or Chromium, and
  find a browser installed for one user. Without one, the Chrome layout and the video's Render button
  are disabled and say what is missing; a `KAIMONSLATE_CHROME` that names no file is reported as such.
- A deck can be 16:10 (Settings → This notebook → Slide aspect ratio), the shape of a MacBook screen
  and of many projectors. The live deck, both slide PDF layouts and a rendered video use it. A
  video is now recorded at the deck's own ratio, so a 4:3 deck's video has no bars either.

### Fixed

- A slide in the PDF deck that is taller than the page shrinks to fit and keeps its items in order.
  The last items of a long list used to print on top of each other, with an empty bullet below them.
- A figure in the PDF deck counts in the height of its slide. A figure is now 62% of the body
  region of the page, as a fixed length. Before, the figure height was a ratio that the slide
  measure resolved against an unbounded container, so a slide with text and two figures did not
  shrink and ran off the top and bottom of the page.
- **Markdown values keep their literal characters in the PDF and the Markdown export.** A `Markdown.MD`
  value is exported in its `text/markdown` form, which Julia prints without escapes. A literal `*`, `_`,
  `$` or `!` before a link, and a line that starts with `#`, `-` or `1.`, came out as markup: `_\* note_`
  printed as `** note*`, and `\*a\*` turned into italic text. A hard line break came out as a soft one.
  Slate now escapes the text of the value before it prints it, so a CommonMark reader gets the text the
  page shows. Code, formulas and link targets stay as they are. Brackets stay brackets in the PDF.
  The text form of an `MD` value (`value_repr`, which the `{{ }}` splice, agents and the debugger read)
  is now this escaped text, so a locked markdown cell that shows such a value is saved once more.
- A deck video rendered from the record panel uses the editor's palette. The headless Chrome has no
  saved theme, so every capture came out in the default palette. A notebook URL takes
  `?slatetheme=<name>` to set the palette for that page, and `slide_view` and `render_deck` take a
  `theme` argument.
- An exported HTML page whose only rich output is charts draws them. The chart runtime called
  `Slate.roots()`, which is defined only on a page with data assets, so on any other page it
  stopped before mounting a chart.
- The deck's contact sheet and the presenter's slide previews draw a diagram's arrowheads and other
  parts that its SVG refers to by id. A copy of a slide now has ids of its own.
- A worker that rebuilds its notebook's environment (on the first open under a new Julia, for one)
  no longer crashes while the hub indexes the notebook's docs. A package operation in a worker
  leaves compiling to the background pass that shows "Preparing packages", and docs indexing
  waits until the environment is ready.
- A cell that stops importing a name the notebook provides, such as `echart`, no longer takes that
  name away. Removing the globals no cell defines any more now leaves the names a notebook starts with.

## [2.1.1] - 2026-11-15

### Fixed

- `slate --ai` starts its Kaimon host: `--headless` goes after `-m Kaimon`, where Kaimon reads it.
  A host log that cannot be opened is reported.
- Precompiling binds the ports the OS assigns to its gate, so another process cannot take one
  between the check and the bind.
- In the markdown export, a cell's outputs sit in a blockquote under its code, and text outputs are
  fenced as text.
- A hub running under WSL serves a browser on Windows. The owner check now accepts the connection
  Windows forwards in, where it used to answer that the hub belongs to another account.

## [2.1.0] - 2026-11-08

### Added

- **Sweep labels.** `@sweep(...; labels = :chapter)` names parameter fields that are for display
  only. They stay out of a unit's key and out of what its body receives, and appear in `r.params`,
  the results and the card. Relabelling a grid keeps every result.
- **Earlier sweeps.** `Sweep.list()` lists the sweeps in a cluster's store with their notebook,
  counts and state, read from the store without asking the scheduler. `Sweep.reopen(run)` rebuilds
  a sweep's result from the store and attaches the same live card a job cell shows, for a sweep its
  cell no longer reaches. See [Clusters](https://kahliburke.github.io/KaimonSlate.jl/dev/clusters).
- A chart or typeset math output has a corner button that opens it full window, redrawn at that
  size, so a downsampled heatmap gets real pixels per cell. A record's matrix popup uses the same
  view.
- Sweep task processes start Julia with `--threads=auto,1`, and the interactive thread writes the
  units a task has finished while a longer one is still running. `threads=` on the cell header, the
  cluster or a `LocalTarget` changes it.

### Changed

- Cells that add methods to the same function with different signatures are read as multiple
  dispatch, not as a name collision, and a cell calling the function depends on every cell that
  defines one of its methods. The same method in two cells still collides.
- The markdown export writes a value's markdown form when it has one, in place of its HTML or LaTeX.

### Fixed

- A sweep unit that takes its task process down twice is recorded as an error, and the rest of its
  chunk runs. Such a unit used to fail the whole chunk on every attempt until its attempts ran out.
- On this machine and over SSH, a task process that exits frees its own chunks for resubmission
  while the other processes of the same submission keep running.
- Retry, on the card or as `Sweep.retry_failed!`, gives exhausted chunks their attempts back and
  keeps the units that finished. An exhausted sweep's card points at Retry and names a process
  death as a cause.
- A sweep card's stall warning ages and clears with the run, rather than staying as first drawn.
- A sweep card's chart updates without a transition animation.
- A name a job cell assigns counts as one of its known writes.
- Matching text is highlighted only in the editor that has focus.
- Typing `/` in the path box descends into the directory the typed text names, rather than the
  first directory that starts with it.
- An opened `.jl` file counts as a notebook only for a cell header at the start of a line or a
  footer at the end of the file, as the notebook parser reads it.
- In-process notebooks read a cell's job options from the footer as worker notebooks do.
- The debugger's watch plot is styled.

## [2.0.2] - 2026-11-07

### Fixed

- An agent's reply in the chat arrives whole when it streams faster than the page draws it. The
  page used to miss the reply's complete copy and keep it as far as its streamed pieces got.
- The page stays responsive while an agent writes cells: the chat redraws at most every 100 ms
  during a burst, rather than once per streamed piece.
- A notebook whose project resolves a KaimonSlate or SlateExtensionsBase this Slate cannot run with
  is caught before its worker starts. The cell says which versions it found and offers to update
  KaimonSlate in that environment. A worker that exits at boot shows its own error line.
- A sweep whose jobs stop before any unit lands quotes the jobs' error, rather than reporting that
  its units outran their walltime or memory.

## [2.0.1] - 2026-11-06

### Fixed

- Clusters and regions work on a host whose login shell is not bash, such as zsh. Slate's commands
  run in bash there, so a pattern that matches no file no longer stops a command.
- A worker's setup that uses `module`, on a host whose shell does not define it, reads the site's
  login profile first and keeps Julia on the PATH.

## [2.0.0] - 2026-11-05

This is 2.0 for the size of the release. Code written for 1.x keeps working, and notebooks are
upgraded automatically: one made with 1.x opens as before and is written in the new notebook format
when it is next saved. Once saved by 2.0, a notebook does not open correctly in 1.x (see Changed).

### Added

- **Job cells and sweeps.** A new cell kind, `#%% job`, runs its body over a parameter grid
  (`@sweep`) on this machine, on a host Slate drives over SSH, or through SLURM or PBS. Its card
  shows the units as a live grid, charts the results as they land, and reads every chunk's log by
  byte range with whole-file search. The hub keeps submitting until the sweep finishes, retries
  failed units, and holds a sweep whose environment has not been tested on the machine until a short
  test job has passed. Results come back as one dataset, `r.dataset`, readable lazily and by part,
  and as a table (`DataFrame(r.dataset)`) through the new Tables extension. A job cell with
  `region=` runs its units on the node the region holds. Running sweeps are listed in the top bar.
  See [Clusters](https://kahliburke.github.io/KaimonSlate.jl/dev/clusters).

- **Machines.** A cluster is described once, on the front page under 🖧 Remotes → ⎈ Machines:
  its login host, scheduler (SLURM or PBS, detected from the host), store, queue, scheduler options,
  and who may read its store. Every machine with a host is also a region of the same name, and a
  region can vary its machine's shape. A machine's **Scheduler use** shows the commands the hub
  sends its scheduler against a budget (`KAIMONSLATE_SCHED_BUDGET`), with a dashboard by command
  and caller.

- **Regions on scheduler nodes.** A region can get its worker on a node the scheduler grants, asked
  for only when a cell needs it. A cell waiting for its node shows as BLOCKED with what it waits
  for and for how long. An idle node is given back after a set time, with a warning first, and an
  allocation can be extended before its walltime runs out.

- **Prepare.** Preparing a machine or a region installs Julia and the worker on the host, reads the
  site, settles the depot and, for a region, builds and loads the notebook's packages on a node
  (and its sysimage, if it uses one). Each step reports as it runs, in a dialog with the activity
  log and every earlier run. A notebook that needs a prepare says why, and which packages changed.

- **SSH without `ssh`.** The hub speaks SSH itself, over one connection per host: keys from the
  agent or files, OpenSSH certificates, and password, one-time-code and keyboard-interactive
  sign-in from the browser, so hosts behind MFA work. A sweep waits for sign-in rather than fail.
  Transfers send only changed files, compress, and read large files over several streams, through a
  data transfer host when the machine names one.

- **Datasets.** `adopt(path)` makes an HDF5 or NetCDF file on a region readable from any notebook,
  by part, without copying it whole. Remote results are cached locally by byte range, so a read
  that stops keeps what arrived.

- **Cell debugger.** Any code cell can be stepped line by line, on this machine or a region's
  worker, with breakpoints and conditions, watches sampled over a run, live views, and a scratchpad
  in the paused frame. See [Debugging a Cell](https://kahliburke.github.io/KaimonSlate.jl/dev/debugger).

- **Cell profiler.** Any code cell can be profiled where it runs: CPU, wall time, allocations or
  GPU (CUPTI kernels and copies), as a flame graph keyed by source line, a timeline, and per-function
  and per-line tables, with library code folded onto your lines. A run is compared with the
  previous one, and a static check (JET) explains dispatch and boxed captures on the lines they
  affect. See [Profiling a Cell](https://kahliburke.github.io/KaimonSlate.jl/dev/profiler).

- **Specialists.** The agent can bring in a debugging or profiling specialist that works in the
  debugger or profiler beside you, asks you questions in the page, and records what it found.
  More roles can be defined in `specialists.toml`.

- **The worker dock.** The worker pill opens a dock along the bottom of the page with every worker
  of the notebook, its controls (restart, shut down, release a node, start a region), its details,
  its recent log messages, a paged and searchable log, and its telemetry: CPU, memory, GPUs, garbage
  collection and every cell run on a timeline. Telemetry is also kept on disk for 14 days. See
  [Workers & Telemetry](https://kahliburke.github.io/KaimonSlate.jl/dev/workers).

- **The agent panel.** Drag its edge to resize it, open it full screen, and step through what you
  sent before with ↑ and ↓. Repeated identical tool calls fold into one line with a count. Agents
  that speak ACP (opencode, Codex, Gemini CLI) can be picked as the model. (#80, Guido Wolf
  Reichert)

- **Profile** and **Debug** the selected cell from the command palette.

- Presentation mode is a designed deck. A slide is a fixed-aspect canvas that scales to the window;
  cell tags set its layout (`title`, `section`, `center`, `cover`), background (presets, colour,
  gradient, image or video), transition (`fade`, `slide`, `zoom`, `rise`) and timing (`auto=`).
- Builds: `::: step` blocks with entrance and emphasis effects, `::: incremental` lists, `. . .`
  pauses and `step`-tagged cells, all on one step counter per slide. `SlideSteps(n)` binds that counter
  to a value, so a figure is recomputed at each step.
- `::: columns`, video and audio from image syntax (`![autoplay loop](clip.mp4)`), relative media paths
  resolved beside the notebook, and byte-range requests on notebook assets.
- Morphs: a heading, image or named math term present on consecutive slides moves into its new place;
  chart cells sharing a `morph=` tag animate one figure into the other.
- Presentation math: `\term`, `\stepat`, `\hlat`, `\braceat`, `\cancelat`, `\focusat` and `\note`, with
  term colours shared by chart series of the same name, and `::: derive` blocks that transform one
  equation into the next.
- `echart(…; steps = …)` moves a chart through axis windows on build steps. `slide_figure` builds a
  Makie figure on a slide (plots appear, others dim, the camera moves or turns in 3-D, orbits draw
  themselves with `trace!`, steps light the math terms they show), with `callout!` and `slate_color`.
- `slide_view(notebook; slide, step)` lets an agent see a slide at a build step as the audience sees
  it, captured in a headless Chrome. A notebook URL with `?deck=S.K` opens presenting slide S at step K.
- Render the deck to a silent video of a set length (record panel, or `render_deck`): the hub records
  only the motion and holds each step for its share, by rehearsed time or reading time.
- The presenter window shows the current and next step, a timer, rehearsal pacing and notes. Rehearsal
  (`t`) saves per-step timings that autoplay (`a`) follows. Overview (`o`), laser (`l`), drawing (`d`),
  black screen (`b`), go-to and a key list (`?`).
- Recording (`r`) captures the deck with the microphone and slide sound (chosen with ⇧R) into
  `recordings/` beside the notebook, with chapters and step timings.
- A `settings` tool reads and changes a notebook's own settings, including the deck style.

- A notebook's worker runs its own machinery on dedicated threads, so a notebook that saturates
  `:default` with CPU-bound work no longer stalls it. A `:slate` pool serves status, cancel, the hub
  heartbeat, telemetry and blob transfers, and never runs notebook code. A `:slate_ui` pool serves
  markdown `{{ }}` values, live re-renders, table pages, completions, and cells re-run by a reactive
  value push. Cells you run, and cells re-run by a control, stay on `:default`. Needs KaimonGate with
  `set_request_router!`. The pools come from
  [DedicatedThreads](https://github.com/kahliburke/DedicatedThreads.jl), a dependency of the worker,
  so local, remote and region workers all have them. **Dedicated worker threads** in a notebook's
  settings, or `dedicated_threads` in slate.json, turns them off.

- A notebook's worker serves its gate with KaimonGate's event-driven request loop, so each reply
  goes out as soon as it is ready. A cell run, a control change and a completion are sequences of
  requests, and each request now takes a fraction of a millisecond instead of several. Needs
  KaimonGate 1.6; with an older one the worker serves as before. `KAIMON_GATE_OWNER_WAKE=0` turns
  it off.

- Find in notebook (⌘F) matches cell names, so a cell can be found by its id. Replace does not
  touch them.

- The Files panel shows a markdown file rendered, the way a markdown cell is, with **✎ Source** to
  edit it. Images resolve from the file's own folder, and a link to another project file opens it in
  the panel.

- A cell that defines functions, structs or macros next to an expensive computation is cached. Its
  entry stores the computed values, and on restore the definitions run again from the cell's source,
  so cells below can call them. This covers definitions inside a top-level `begin`, and a `let` that
  only names values and defines functions. Values of a type the notebook defines restore too.

- Editing project source marks the cells that reach the edited code through other functions, not only
  the cells that name it. Slate uses the code the compiler invalidates and the package's own call
  graph, so a cell restored from the cache is found too. An edited `show` method marks the cells that
  build or hold a value of its type. The rule that marked every cell using a package when one of its
  exports changed is gone.

### Changed

- **Notebook format 2.** The lifecycle cell is a job: `#%% job` and a `Slate.job` footer. A notebook
  from 1.x is upgraded automatically: it opens as before and is written in format 2 when next saved.
  A notebook whose cells the upgrade changes (a `#%% sweep` cell from a pre-release build becomes a
  job cell) asks first, keeps a copy of the file as it was (`name.format1.<time>.jl`), and rewrites
  it. Notebooks in format 2 do not open correctly in older versions of Slate.
- A cell kind or footer block from a newer Slate is kept: the cell shows read-only, never runs, and
  is saved back as written.
- ☰ → 🪵 Worker log opens the worker dock at its Log tab. The separate log panel is gone.
- A worker's log records read `Info 18:47:51: …`, level then clock, like a sweep task's.
- A cached result is keyed on every package the notebook loads, directly or through another package,
  and on the Julia version. Cached cells recompute once after upgrading.
- A cell that runs `eval` or `include` stops being a barrier for the cells below it once it has run:
  they depend on it only through the names it bound, and they can be cached. Before it has run, or
  after an edit, everything below it still waits on it.

### Security

- On Linux the hub accepts loopback connections only from its own user, so other accounts on a
  shared login node cannot reach it (`KAIMONSLATE_ALLOW_OTHER_USERS` opts out). Locally spawned
  workers use CURVE as remote ones do, and the hub refuses cross-site requests that carry no
  `Origin`.
- The hub starts on the first free port and records it, and the Kaimon it embeds runs in strict
  mode with a persistent API key.

### Fixed

- A chart hidden while presenting is no longer resized to nothing, and a chart sized for a slide returns
  to its notebook size.
- The slides PDF no longer fails to compile on a chart that was not captured.
- A notebook's packages are rebuilt the way each was added: a local checkout is developed again
  from its path and a git package added from its URL, instead of being looked up by name. A
  checkout missing on this machine is skipped and named, and the rest still install.
- Adding a package while another is loading no longer fails with "Unknown package" or drops a
  package added just before.
- A precompile failure caused by a package whose compiled cache was deleted under the worker names
  that package and offers to restart the worker.
- Copying rendered math gives its LaTeX source, `$…$` inline and `$$…$$` for display, with a line
  break between paragraphs, in the notebook and in exported pages. A selection that ends inside a
  formula takes the whole formula.
- A cell re-run by a fast reactive value (a live chart updating ten times a second) reads as fresh
  between updates instead of flashing running and stale on every one. A run or a stale state now shows
  only once it has lasted 140 ms; a batch of three or more cells still shows at once.
- Worker CPU usage in telemetry reads correctly on Apple Silicon Macs, where it was about 42 times too
  low.
- In an exported page, a figure's `@replay` marks on one control move together or not at all. The
  control moves the figure only when every one of those marks has its data over the same positions;
  otherwise the figure stays as exported and the browser console names the marks. A figure could
  show data from different control positions when one mark's sweep failed or was exported at a
  different stride. (#64, reported by @disberd)
- A markdown image with a relative path, such as `![logo](figures/logo.png)`, loads in the notebook
  and travels into every export. The path names a file in the notebook's project folder, as
  `@asset`'s paths do; it used to resolve against the page's address and come back missing. (#79)
- An agent in the notebook's panel that closes its notebook during a turn carries on with the turn.
  When the notebook opens again, the agent and its transcript are back in the panel, and a tab
  showing the notebook as closed returns to it by itself. (#78)
- Deleting or renaming a cell that defined a function or a global removes it from the namespace, so a
  cell still using it fails as it would in a fresh run. Re-running a cell first removes the methods its
  previous run defined, so a changed signature doesn't leave the old method winning dispatch. (#33)
- Editing a cell that defines something through a macro (`Base.@kwdef`, `@enum`, a notebook macro)
  restales the cells that read it.
- Re-running a cell that changes a value in place (`push!(v, …)`, `acc += 1`, `v .*= 2`, `c[] += 1`)
  re-runs the cell that defines the value first, so the change applies once.
- A cell that calls a notebook function depends on what the function's body reads, and is the writer
  of what it assigns or mutates, including an argument a helper mutates. A loop at the top of a cell
  that updates an existing global is an update of it.
- A global a cell binds in a way the analysis can't see, such as through a helper that `eval`s into
  the notebook, gets its dependency edges once the cell has run.
- Deleting a cell from the notebook runs its `slate_on_cleanup` callbacks.

## [1.12.1] - 2026-10-26

### Fixed

- An agent's edit no longer empties the notebook in the browser. A save rewrote the file in place,
  and the file watcher or a state poll that read it part way through took the cut-short file for an
  outside edit and replaced the notebook with it. The file on disk stayed whole, which is why
  reopening brought the cells back. A save now writes a file beside the notebook and moves it into
  place. (#35, reported by @yl4070)
- An edit made outside Slate by a writer that saves in place, such as an editor or an agent writing
  the file directly, is read once the writer has finished, not part way through.
- The "Project source changed" banner closes once the cells it marked stale have run, whoever runs
  them, so an agent running them clears it.
- A web cell laid out differently from the editor's own layout, such as `""", css"""` on one line, no
  longer reads as edited, so an agent's change to it no longer raises the conflict prompt. Running or
  saving an untouched web cell keeps its layout.

## [1.12.0] - 2026-10-26

### Added

- Image outputs zoom and pan. A click makes a figure active, as with a chart; the wheel then zooms
  around the cursor at the strength of the "Chart scroll-zoom" setting, a drag pans, and a
  double-click switches between the fitted figure and a close look. The ⤢ button opens the figure in
  a full-window view with its own zoom controls, which the scratch panel's thumbnails open too.
  Static HTML exports carry the same zoom.
- A cell that returns a vector or tuple of figures shows them in a grid of two to four columns, by
  how many there are. Snapshots and exports keep each figure as before.

### Changed

- An option widget whose option values are not all plain (a string, symbol, `Bool`, character, date
  or finite number, with no two of the same text) gives each option a key by its position,
  `"#opt:1"`, `"#opt:2"` and so on, and keeps the option values in the worker. A pick survives a
  worker restart. `window.slateBindValue`, `slate_bind_value`, the `set_bind` agent tool and the hub
  report the key; `set_bind` accepts the key or the option value, and a JSON array names a tuple
  option. (#71, @disberd)
- The value mirror, the controls palette and the PDF parameter strip show the label of a key. The
  palette escapes the value text. (#71, @disberd)

### Fixed

- A cell with `@replay` marks no longer compiles Slate's replay code or its marked expressions again
  on each run, so moving a control costs about what the cell's own work does. (#70, @disberd)
- A cell that runs again with fewer `@replay` marks no longer leaves the old marks registered. The
  export swept them and shipped their data, although no output on the page read it. (#66, @disberd)
- A cell that uses `bind_observable(:name)` offers that control in its header control picker. The
  cell still does not run again when the control changes. (#68, @disberd)
- `window.slateSetBind` coalesces calls per control again. A second definition replaced the
  coalescing one, so each call sent its own request, and a fast drag built a backlog that moved the
  figure after the reader let go. (#69, @disberd)
- `Select`, `Radio`, `MultiSelect` and `MultiCheckBox` bind the picked option value when it is a
  tuple, a vector, a `NamedTuple`, a `Dict`, `nothing`, a function or a struct of the notebook. Such
  a pick reached the cell as text (`"dog,2"`), and a multiple choice lost its picks. A struct or a
  function option made the `@bind` cell fail on a gate worker, and froze every `@replay` control of
  the export. (#71, @disberd)
- Two options with the same text in the page, such as `Any[1, "1"]`, or with one value and two
  labels, bind the picked option. (#71, @disberd)
- A page that closes leaves the hub's list of page connections. Each closed page stayed registered,
  and later updates to its notebook kept queueing for it. (#73, @haakon-e)
- `serve_notebook` prints its ready banner to the terminal it started from. A cell still running at
  that moment captured the banner, or ended the server when it closed its output during the write.
  (#75, @haakon-e)
- A page that loads while a cell runs shows that cell's progress bars and elapsed time.
- A chart drawn by the SVG renderer keeps its font. The font stack is quoted with single quotes,
  which survive the double-quoted style attribute the renderer writes.
- Precompile output printed while a worker loads a package goes through the worker's own output
  methods, which package loading could not see before.
## [1.11.1] - 2026-10-08

### Changed

- A control runs its readers only when its value changes. A select sends its value on input and
  again on change, and each send re-ran every cell reading it. A button is exempt: pressing it is
  the change.
- The package-install modal shows the last few lines of Pkg's own output, in its colour, starting
  from the point the install began rather than from whatever the worker log already held.

### Fixed

- A figure that imports a module from `/ext-assets/` no longer stays blank when it shows before the
  notebook declares the package.
- A cell whose HTML output imports a module from `/ext-assets/` now draws in a static HTML export,
  opened from disk or from a site below the host root. A standalone page carries each such module
  once. (#63, @disberd)
- A vendored module is carried into a static export uncompressed. The browser's own loader has no
  inflate step, so a compressed one did not load at all.
- A static export resolves its vendored asset directories itself, so one taken before a notebook's
  first run finishes no longer ships a page pointing at a route it has no server for.
- A cell's own run is no longer reported back to it as an external edit, so blank lines the server
  trims and typing during a run do not raise the conflict prompt.
- An edit survives a run that never reaches the server. The baseline used to advance anyway, and the
  next update then overwrote the edit the run was committing.

## [1.11.0] - 2026-10-06

### Added

- A record field holding rows of the same shape, a vector of NamedTuples sharing their keys, draws
  as a stack of cards with the first row face-up. A click fans them out over the page in a cards or
  table view, and the field header names the row count and the column types.

### Changed

- A cell's duration reads in a unit that fits its length: milliseconds under a second, seconds under
  a minute, then minutes with seconds and hours with minutes. The clock of a running cell uses the
  same format. (#50, @haakon-e)

### Fixed

- A record's collection field shows its contents rather than its type signature.
- A control reports its live value after a memo restore replays its `@bind`. A cell that declares a
  control without reading it was restored for every value of that control and then reported the
  stored one, so a reader computed with one value and cached its output under the key of another.
  (#58, @disberd)
- An output keeps its height hold when a newer swap supersedes an older one, so a figure no longer
  collapses while its images load. (#59, @disberd)

### Performance

- Naming a byte asset takes a plain SHA-256 instead of the general fingerprint, about 9x faster.
  Each byte asset gets a new filename once, so a published site gets copies under the new names on
  its next publish. (#61, @disberd)

## [1.10.0] - 2026-10-05

*Reconstructed; no notes were published with the release.*

### Changed

- Speaker notes are presenter-only. A `notes` cell no longer appears in the reading view, the table
  of contents, or an HTML or Markdown export, omitted rather than hidden so the text is not in the
  published page's source. It stays visible while authoring, and the presenter window and PDF notes
  appendix are unaffected. A `slide`-tagged cell shows a `slide` chip, and both expose
  `.cell-notes` / `.slide-start` for styling.
- Requires SlateExtensionsBase 0.11.

### Added

- A package's render can save a cell asset (`slate_save_asset`), so bulk data travels as bytes
  beside the markup instead of a literal inside it: content-addressed, memo-carried, export-inlined.
- A returned output gets `destroy` on every path that discards it. An extension holding a WebGL
  context can release it rather than the page walking into the browser's per-page limit and blanking
  unrelated figures.
- A workspace member's deps reach the memo key. The manifest lookup missed a workspace root and a
  versioned manifest, so the key did not move when a dependency changed version and a restart
  restored results computed by the old one. (#49, @disberd)
- A returned output can stay mounted across runs (`update`, `keepMounted`, `data-slate-keep`).
  (#45, @disberd)

### Fixed

- An app's failure banner names the failing step under a `column=N` layout instead of falling back
  to "Something didn't finish".
- `Slate.asset` rejects a failed fetch. A pruned blob's 404 body was returned as data, and an asset
  with a `dtype` reinterpreted it as a typed array.
- A live output's saved assets survive a page reconnect, on both kernels.
- A `.jl` bundle's frozen preview carries its asset bytes, not only its figures. A bundle opened on
  another machine resolved nothing for any widget reading `Slate.asset`.
- An asset saved while interpolating markdown reaches the page. Echarts and tables from the same
  interpolations were already carried; assets were dropped at the JSON boundary.
- ECharts take their dark mode from the Slate palette background.
- A slide's cells stay on the stage when they re-run, so a knob works in present mode.
  (#48, @disberd)
- A stored render no longer outranks a live payload while a notebook hydrates. (#43, @disberd)

### Performance

- Fingerprinting a numeric array no longer allocates per element: roughly 977 MiB to 0.1 MiB on an
  8 MB vector, about 2.3x faster. Byte-identical, so no memo is invalidated.
- The durable blob store is held to a disk budget (`KAIMONSLATE_BLOB_CACHE_MB`, default 2048) with
  least-recently-used eviction, which bounds the blobs of notebooks closed long ago.

## [1.9.0] - 2026-09-25

- **Pick a point, region or path by clicking a figure.** `PickPoint`, `PickRegion` and `PickPath`
  read data coordinates off a Makie axis, log and reversed axes included. `pick_on!(fig, control)`
  aims one at a figure.
- `snapto` restricts a pick to a named set of points and returns the nearest, measured across the
  axis rather than in data units. A snapped pick enumerates for static export.
- A widget kind registered from outside Slate can declare its own replay domain, so an extension's
  control is exportable.
- **A PDF export captures all of its HTML cells in one browser round-trip**, rendered under the
  export's palette rather than the reader's.
- A PDF export reports when it fell back to text because no browser was available.
- The deck follows the presenter window when it navigates. (#42, @disberd)
- The remotes panel stays inside the window, and only the default host is marked in gold.

## [1.8.7] - 2026-09-24

- **A standalone notebook gets its own package environment.** A notebook outside a project resolves
  packages in an environment of its own, not the hub's. `Pkg.status()` and the Packages panel
  describe the notebook, and adding a package affects only it.
- A cell whose value is a NamedTuple renders as a grid of fields: five significant figures, units
  and uncertainties set apart, and a quantity in SI base units read back in its named unit.
- A matrix field shows as a thumbnail and opens its `slate_matrix` rendering on click.
- Clicking a field's name highlights the source that produced it.
- **Settings → Display → NamedTuple as plain text** switches the grid back to Julia's text.
- A cell that raised an error can be captured again by `slate.view` and PDF export.
- A leading `~` expands with the platform's own separator on Windows.

## [1.8.6] - 2026-09-22

- `include` works in a notebook cell: the file is evaluated into the cell namespace, a literal path
  is tracked as a cell input, and the definitions it makes join the dependency graph.
- A notebook with no enclosing project resolves `@asset`, `readfile` and `include` beside the `.jl`
  itself when its project dir has no such file.
- Vim keymap fixes (#36): Escape inside a cell no longer exits the dep-focus or zen view, and a
  chord that types a character is no longer installed into the cell editor.

## [1.8.5] - 2026-09-20

Windows fixes.

- `~` paths now resolve. `Base.expanduser` does nothing on Windows, so opening a notebook by a tilde
  path failed with an empty error.
- ssh runs unmuxed. Win32-OpenSSH has no connection multiplexing, and ControlMaster made every
  remote call fail before it ran.
- Cross-cell error jump, `vscode://file` source links, and exported page asset urls all handle
  Windows paths.
- The export check for an `include` the bundle cannot carry compares against `git ls-files` output,
  which is forward-slashed; on Windows it matched nothing and reported no gaps.
- A depot package is no longer misread as a dev checkout.
- The embedded Kaimon host is redirected into its private location on Windows too. It reads
  APPDATA/LOCALAPPDATA there and ignored the XDG vars, so an exported app used, and wrote to, the
  real user config.

## [1.8.4] - 2026-09-17

Requires Tachikoma 2.6.2, which fixes Windows console input for the notebook TUI: arrow keys and
Esc reached the TUI as stray characters and mouse movement produced spurious keypresses.

## [1.8.3] - 2026-09-15

### Fixed

- A cell could bind a global while the dependency analysis reported it bound nothing, leaving its
  readers with a stale value shown as up to date, with no error and no stale marker. Two causes,
  both fixed:
  - `global x = …` where `x` was also bound earlier in the same scope, as in
    `let; v, _ = f(); global v = g(v); end`. ExpressionExplorer reads the earlier line as
    introducing a local; Julia binds the global, because one `global v` makes every `v` in that
    scope the global.
  - `eval(:(x = 1))`, `@eval x = 1` and `Core.eval(m, ex)`, which assemble the expression at run
    time. These now make a cell a barrier, as `include` already did. Macro-generated names
    (`@enum`, `Base.@kwdef`) were already resolved precisely by the macro-aware pass and are
    unaffected.

  The visible symptom was either a reader silently showing an old value, or an `UndefVarError` about
  a binding "too new" on a notebook's first run that a re-run cleared.

## [1.8.2] - 2026-09-14

### Fixed

- `bind_observable` threw `UndefVarError: Observables not defined in Main.SlateWorker` on the gate
  worker, where notebooks normally run (#34). It worked in standalone Slate, which is why it passed
  its own tests. The package is now resolved by the code that uses it, from the notebook's own
  manifest, so a notebook with Makie has it without naming it.
- A cell that defines a documented function no longer warns `Replacing docs for …` every time it
  re-runs. Re-running is the normal operation in a reactive notebook, and the one case the warning
  could have flagged, the same function documented in two cells, the cell header already reports.

## [1.8.1] - 2026-09-14

### Fixed

- Output from a running cell appears as it is printed, instead of only when the cell finishes.
  Terminal progress meters work as a result: `ProgressMeter`'s `@showprogress` renders as one line
  that updates while the loop runs, the way it does in a terminal, rather than a new line per redraw
  after the fact. Anything that redraws in place gets the same treatment, with no API to call.
- `printstyled`, `@warn`, stacktraces and `Pkg` output keep their colour instead of arriving as
  literal escape codes. Exports follow: an HTML export carries the colour, PDF and Markdown take the
  plain text.
- Undo, redo, Replace All, a split or merge, and a timeline restore no longer raise the "changed on
  disk" dialog for the user's own edit.
- Typing in a `@bind` text control no longer fires command-mode shortcuts, so typing `w` no longer
  converts the cell to a web cell.
- A control keeps its caret and selection when its row is rebuilt.
- The Files tree's arrow keys, Enter and F2 no longer reach the notebook behind it.
- Live cell updates take the same render path as the rest of the app, so an external edit landing on
  unsaved work is raised as a conflict rather than applied silently.
- A downloaded bundle no longer reads as a second copy of the notebook it installed.
- A published page resolves its build settings from one place, and a published bundle carries the id
  of the document it came from.

### Changed

- Move up / move down have left the cell header for a rail in the margin beside the cell, shown when
  the pointer is near its top-left corner.
- The agent panel has a settings button that opens Settings on the Agent section.

## [1.8.0] - 2026-09-13

### Rebindable keyboard shortcuts

Every shortcut in the notebook is now a named command resolved through one keymap, and the whole set
is editable under **Settings → Keyboard**. Search the list, click a chord to re-record it, remove
one, add a second, or reset a row to its default.

Four presets ship: **Slate** (the existing bindings), **VS Code**, **Jupyter / Colab**, and a
**vim-flavoured** set that puts vim motions over the cells. Customisations sit on top of the chosen
preset, so switching preset only moves the bindings you have not changed.

- Bindings can be multi-stroke (`dd`, `gg`, `⌘K Z`). The half-typed sequence shows on screen while
  it is armed.
- Chords the browser keeps for itself are refused outright. Chords it merely uses are flagged with
  what they shadow.
- Recording a chord another command already holds opens a prompt: reassign, take it, keep both, or
  cancel. Nothing is written until you answer, and reassign chains straight into recording a
  replacement for whatever was displaced.
- Shortcuts are saved in `keymap.json` under the Slate config directory, so they follow you between
  browsers. Import and export as JSON.
- An extension's palette command gets a row too, and the `key` it declares is its default binding
  rather than a display hint.

Text editing inside a cell still comes from the editor keymap in Settings → Editing (default, vim
or emacs).

Also in this release: a structural edit made from inside a cell editor no longer reports your own
keystroke back to you as an external change.

## [1.7.0] - 2026-09-12

### Controls that drive a figure without rebuilding it

Reading a `@bind` variable makes a cell a reader, so every change reruns it. For an expensive cell,
or a figure whose state is the point, like an interactive scene with a camera you have positioned,
that is the wrong shape: the work is redone and the state is lost.

- **`bind_observable(:name)`** hands the control over as an `Observable` instead. The name is quoted,
  so it is data rather than a read and the cell never restales; the value is pushed in and the figure
  updates in place. The Observable is cell-local, a fresh one per run, released when the cell reruns,
  which is what makes an ordinary `lift` on top of it safe.
- **`hidden(Widget(…))`** declares a control the notebook does not draw: no row in its `@bind` cell,
  no entry in a surfaced strip, not offered by the palette. It is otherwise completely normal. It
  holds a value, coerces it, fires `@onchange`, feeds `bind_observable`, and stays a parameter in a
  static export. For when something else is drawing the control and you want one control rather than
  two copies that can drift.

Extensions reach the same controls through the execution context, added in SlateExtensionsBase
0.10.5: `slate_bind_widget`, `slate_bind_value`, `slate_bind_names`, `slate_on_bind` and
`slate_bind_observable`, plus the `window.slateSetBind` / `window.slateBindValue` globals for
writing a change back the way a native control does.

### Fixed

- A live re-render no longer wipes a cell's controls. The re-render wire carries no bind specs, and
  mirroring them unconditionally deleted the controls of any cell that both declares `@bind`s and
  returns a session-bound output. They vanished the moment a browser connected.
- Cell callbacks and cleanups are invoked at the latest world age, so teardown registered by a
  package loaded mid-session actually runs instead of failing silently and leaking.
- The in-process kernel gained `rerender_live`, `get_served_asset` and `notify_worker_reset`, which
  only the worker path had. Standalone notebooks with session-bound output previously hung on a
  placeholder.
- Axis backgrounds follow the Slate theme rather than being transparent.
- Tested on Julia 1.13 as well as 1.12. (#32)

## [1.6.0] - 2026-09-11

### Editor

**Multiple cursors.** `⌥`-click or `⌘⌥↑`/`⌘⌥↓` to add carets, and `⌘D` to select the word under the
caret and then each next occurrence. Extra carets type together. `Esc` collapses back to a single
caret under every keymap, vim included. (#29, @haakon-e)

**Optional editor chrome.** Line numbers, indent guides and code folding, each off by default and
each applying live from Settings without a reload. Julia folding covers `function`, `struct`,
`module`, `macro`, `if`, `for`, `while`, `try`, `let`, `begin`, `quote` and `do`, and a folded block
keeps its own header line and its `end`. (#30, @haakon-e)

**Find and replace across every cell.** `⌘F` opens one find bar for the whole notebook rather than a
panel inside the focused cell. `Enter` and `⌘G` step across cell boundaries, and cells you have not
scrolled to still contribute to the count. Whole-word matching is decided by character category
rather than `\b`, so it behaves correctly for the Unicode names Julia encourages. (#31, @haakon-e)

**Replace All is a single undoable action.** It applies as one operation, so one `⌘Z` reverses the
whole rewrite and the timeline records one labelled checkpoint you can restore later. It also
rewrites markdown and `@bind` cells, which were silently skipped before.

**Saving under the vim and emacs keymaps.** `:w`, `:wq`, `:x` and `C-x C-s` apply the buffer
wherever you are: running a code cell, committing a markdown or `@bind` cell's source, or writing a
file in the Files tab.

### Appearance

**The matching-word highlight is a setting.** Selecting a word tints its other occurrences in that
cell. It can now be turned off, and its colour chosen from a swatch row. The default follows the
notebook theme's accent, so it recolours with the theme.

**Error and warning colours follow the theme.** Output washes, the editor's error lines and app-mode
errors carried fixed colours that disagreed with every theme but the default.

**An open panel highlights the button that opened it.** Files, Controls, Agent, Contents, DAG,
Worker log, History and Scratchpad.

### Other

**`slate --ai`** starts an isolated Kaimon host, which is what enables remote workers and lets a CLI
agent drive the notebook.

Fixes: the find bar reports `5000+` instead of a truncated total that read as exact; the history
store resolves from Slate's cache home; a worker is reaped only when its hub is actually gone; and a
run location this hub cannot honour is reported rather than ignored.

## [1.5.2] - 2026-09-09

*Reconstructed; no notes were published with the release.*

- The completion popup is parented on the document body, and closes when a cell key runs the cell.
- A module's dotted completion leads with its own names.
- The docs search box completes names.
- The in-process kernel takes the same environment model as a worker.

## [1.5.1] - 2026-09-08

### Fixed

- The worker and hub log directory in `/tmp` was shared between users, and is now namespaced per
  user (#27). (#26, @mcontim)
- Echarts rendered as black on black in Firefox (#25).

## [1.5.0] - 2026-09-08

Workbook mode: serve a notebook as an app whose `workbook`-tagged cells the reader fills in, with
reset from a pristine copy the export ships alongside the launcher. Editors mount only where the
reader owns the cell, so a large document opens quickly.

Chart renderer: a reader setting chooses how ECharts rasterise. Some browser and driver combinations
composite a canvas as a blank rectangle, and the SVG renderer avoids that path. Static exports
honour a renderer query parameter.

Settings and the notebook config panel are now one dialog with a scope switch. Settings that existed
in both surfaces, once as a global default and once as a per-notebook override, appear once.

Web cells reconfigure their CSS and JS panes with the rest of the editors (#22, @haakon-e).

Requires Tachikoma 2.6.1. Earlier versions ship a build script that hung `app add` (#28). Accepts
SHA 1 on Julia 1.13.

## [1.4.9] - 2026-09-05

Emacs mode for the cell editor, alongside vim, under Settings → Editing → Editor keymap. Modeless,
so Escape still leaves the cell; `M-;` toggles comments and `C-g` cancels.

Background evaluation semantics are documented properly: promotion to a background job at ~30s is
automatic, so `background=true` is for when you don't want the result yet and have other work for
that window. Three tools (`api`, `run_on`, `edit_cell`) had been shipping with empty MCP
descriptions and now carry them again.

## [1.4.8] - 2026-09-04

Vim mode for the cell editor, under Settings → Editing → Editor keymap, off by default.

Escape steps out one level at a time: completion popup, insert/visual mode, a half-typed operator,
then the cell. `Ctrl-[` only ever leaves insert. Shift-Enter still runs the cell in every mode; `:w`
runs it, `:q` leaves it, `:q!` discards the edit. CodeMirror panels (the ex line and the Files-tab
find/replace) now follow the Slate theme.

## [1.4.7] - 2026-09-04

**Apps can run region cells.** An app keeps its own state home, which meant four separate failures
between a `region=` cell and the worker it names: no region registry in the app (an export now
carries the definitions its cells use, and `run.jl` seeds them), a memo store the hub resolved
differently from the worker, an ssh multiplex `ControlPath` longer than `sun_path`, which ssh
refuses outright and which reads as an unreachable host, and a routing failure that aborted the run
instead of landing on the cell. The last two are not app-specific: any pinned state home hit them.

**An export won't silently ship a package it has broken.** Exports carry git-tracked files, so a
source file that was never committed but is `include`d leaves the app unable to load, failing on the
target machine minutes after an export that reported success. That is now caught at export, naming
the files.

**Worker panel.** One tab per worker, severity-ranked with overflow, so comparing them is a click
rather than a re-navigation. Each carries host, transport, ports, environment and whether it was
adopted warm. `/status` serves logs per worker rather than only the main one.

**A remote worker is judged by its wire**, not by a local process handle it never had. It was
reporting "not running" beside its own live CPU and memory.

Also: the shared-document notice no longer reaches an app, where it named a path from the machine
the app was built on.

## [1.4.6] - 2026-09-03

**Worker lifecycle is one tool.** `reap_worker`, `remote_workers` and `whereis` become
`worker(action="status"|"list"|"restart"|"reap")`, and `restart` joins them: the browser has always
had it, the tool surface never exposed it. Where a worker runs is no longer part of the interface.
Every action takes the same arguments and routes to the local or remote machinery itself.

Reaping a local worker now actually reaps it, and reaping reports what happened rather than assuming
success.

**Clicking the empty page clears the selection** instead of entering edit mode. WebKit and Blink
place the caret in the nearest `contenteditable` when you click a block containing one, so a click
in the margin level with a line of code focused that cell's editor.

## [1.4.5] - 2026-09-02

**Julia workspaces.** A notebook in a project that is a `[workspace]` member now resolves its
environment the way the loader does. A member has no manifest beside its `Project.toml` and inherits
the workspace root's `[sources]`, so seeding an environment from the member alone dropped both, and
an unregistered dependency that resolved fine in place failed elsewhere with "expected package X to
be registered". Manifest path deps are also resolved relative to the manifest's own directory, which
for a member is the workspace root.

**Dependency graph.** `!x` no longer counts as mutating `x`. The `f!` mutation convention also
matched the negation operators, so any cell negating a value claimed to define it, chaining
unrelated cells and raising phantom multi-def conflicts.

**Math.** `\(…\)` and `\[…\]` now typeset in both the notebook and the PDF. CommonMark was dropping
the backslash before KaTeX saw it, and Typst's markdown renderer only recognizes the dollar forms.

**Saved files.** Prose containing LaTeX no longer breaks the `.jl` as a runnable script. Cells whose
text carries a backslash command Julia does not recognize as an escape (`\sum`, `\int`) are written
with a raw literal; every other cell keeps the existing skin, so current notebooks are untouched.

**Docs.** The two raw-Typst markers (`raw-typst`, `typst-begin-exclude`) are documented, and
`examples/typst_print.jl` demonstrates the print-formatting surface.

## [1.4.4] - 2026-09-01

Numeric arrays stream to the browser as `Int8`, `UInt16`, `UInt32`, `Int64`, `UInt64`, `Bool` and
`Float16` as well as the previous five types. `Int64` is the one that mattered, Julia's default
integer, previously rejected outright; it maps to `BigInt64Array` rather than narrowing. The dtype
table now lives in one place, `SlateExtensionsBase.DTYPES`, and generates the frame encoder, the
asset packer and both browser decoders, which were four hand-kept copies. Needs
SlateExtensionsBase 0.10.4.

Markdown and web cells can host `@bind` controls: drag-to-host accepts any cell with a control
strip, and surfacing one from outside the browser no longer needs a reload.

A notebook copied from another shares one document with its original: history, chat and preview.
Those stores are keyed by document id now, and "Split from copy…" gives a copy its own.

## [1.4.3] - 2026-08-31

Fixes the agent chat pane eating numbers. `mdLite` stashed code spans behind bare decimal
placeholders and restored them with a global digit scan, so every number in an agent's prose was
swallowed too: a measurement rendered as `undefined`, or silently as an unrelated code span when the
digits fell inside the stash's range. Transcripts were never damaged, only their rendering; reloading
a notebook re-renders existing history correctly.

Also renders GFM tables in the chat pane, which previously came through as raw pipe soup.

## [1.4.2] - 2026-08-28

### Fixed

- **Math renders in the docs pane.** The help viewer (⌘⇧K) and the autocomplete documentation card
  showed a docstring's `$…$` and `$$…$$` as raw delimiters instead of typesetting them.
- **A cell's edit mode is visible again.** The edit-mode ring was erased by the first keystroke, so
  the chrome claimed command mode while the keyboard was still in the editor. Mode is now part of the
  cell's rendered state, and it is cleared correctly when an editor is torn down.
- **Escape leaves the editor on the first press.** It was being swallowed whenever a completion query
  was still in flight with nothing yet on screen, which is most of the time while typing.
- **Escape no longer discards a markdown cell's edits.** It leaves edit mode and keeps the text; a
  second Escape closes the source overlay, committing a changed source rather than dropping it.
- Makie's in-figure widgets are themed.
- Docs search answers from the whole docstring.

### Changed

- A cell's ring colour now means one thing: purple for command mode, teal for edit mode, with an
  `✎ edit` chip in the header. Green is left to the run-state stripe.

## [1.4.0] - 2026-08-25

A static HTML export follows its controls further. `@replay` already carried a chart's numbers and a
table's rows into a page with no Julia behind it; this release adds the two axes that were missing,
so a frozen page can change its columns, its prose and its images as the reader moves a control.

### A replayed table can change its columns

A control that chooses which columns a table shows used to be refused: rows were matched by their
whole vector, so a row with a column dropped matched nothing. The two axes are now swept separately.
The page carries every column any position can show, plus a short mask per position, in the same
slice as the row order.

```julia
#%% code id=overview controls=groups
keep = [c for c in names(df) if !(c in OPTIONAL) || wanted(c, groups)]
slate_table(df[!, keep])
```

Cases that cannot be expressed this way say so with the reason rather than shipping a page whose
cells sit under the wrong headings: a control that moves rows *and* columns together, a column whose
values also change with the control, and positions that disagree about column order.

### Prose follows its control

A markdown cell's `{{ }}` now replays. Before this, a sentence beside a replayed figure kept its
export-time numbers while the figure moved, so a page could state something the chart next to it
contradicted. The strings ride inline in the routing table, which for a KPI line is a couple of
kilobytes against the hundreds a single figure's sweep costs.

### Interpolated image URLs

`![alt](frame_{{ n }}.png)` works, in the live notebook and in an export. Previously the
interpolation was substituted with its `<span>`, which wrote markup into the attribute and broke the
tag.

In an export, every position's URL is resolved and its asset inlined, so all of them ship. Picking a
picture from a slider is now one line of markdown instead of a web cell with hand-written
JavaScript.

### Fixed

- A `MultiCheckBox` exported as a `<select multiple>`, where a plain click clears every other
  choice. It renders as the checkbox list it is live, so the control takes the same gestures in both.
- A table wider than the content column had nowhere to scroll: the export stylesheet clamped the box
  without setting `overflow-x`, leaving the far columns unreachable.
- A control driven by the page's own JavaScript never updated its printed value.
  `Slate.replay.relabel` now handles it, and fires before a caller's own handler so a custom readout
  still wins.
- A replayed table opened showing the union of every position. `Slate.replay.wire` applies the
  export-time position on load.

### Compatibility

Nothing breaks, and no notebook needs changing. A notebook that interpolates into an image URL
requires 1.4.0, since earlier versions render that tag broken.

## [1.3.1] - 2026-08-24

*Reconstructed; no notes were published with the release.*

- A registry's repo url is read from the field Pkg actually has.
- The extension screenshot is framed on rendered output, and its re-run is fixed.

## [1.3.0] - 2026-08-24

*Reconstructed; no notes were published with the release.*

- An extension catalog and gallery.
- `@replay` works for every control with a finite domain.
- A table can follow its control in a static export, and a published page's replay data is written
  beside it.
- An exported slider is drawn rather than left to the browser.
- Surfaced controls render where they were surfaced, and animation can be turned off.
- What a cell rendered is kept when snapshotting its values.
- An extension's video shows behind its screenshot.
- Requires SlateExtensionsBase 0.10.2.

## [1.2.3] - 2026-08-22

### Which Slate is running is now visible

The version was unanswerable from anywhere a report comes from: not the front page, not the TUI, not
an app's operator page. It matters most in the case it was missing from. `slate` attaches to whatever
hub is already up, normally Kaimon's extension, which after an update is a **different install** from
the launcher. A hub still serving the copy that was replaced looked exactly like everything working.

- The `slate` TUI has a **Version** row. Attached to an external hub it reports that hub's version
  and calls out a mismatch: *"hub is v1.2.2, this slate is v1.2.3 — Kaimon is serving a different
  install"*. A hub with no `/api/version` can only be an older build, and is described that way.
- `GET /api/version`, served in both postures, and reachable in app mode.
- The app `/status` page names the serving version, and the front-page chip links to its release.
- Re-pointing a registration left behind by an update no longer announces itself as a first-time
  registration; it says what moved, and that a running Kaimon reloads within seconds
  (Kaimon ≥ 2.6.1).

### Upgrading

Documented in the README and the installation page, because the second step is easy to miss:

```julia-repl
pkg> registry update
pkg> app up KaimonSlate
```

```sh
slate
```

Running `slate` once is what points Kaimon at the new install.

## [1.2.2] - 2026-08-22

### Extension registration survives an update

A Pkg-installed KaimonSlate lives at `packages/KaimonSlate/<slug>`, and the slug follows each
version's tree hash, so an upgrade lands in a **new directory** while Kaimon's `extensions.json`
goes on naming the old one. Nothing errored, because the old slug survives until a `Pkg.gc`: Kaimon
simply kept loading the version that had been replaced, and the update appeared to have done nothing.

The `slate` app now re-points a registration it has outgrown. Deliberately narrow: it acts only when
the registered path is gone, or when both it and the running package are Pkg copies under different
slugs. Two genuine checkouts are left alone, so loading from a git worktree still cannot repoint the
config, and `enabled` / `auto_start` are carried across so repairing a path cannot re-enable an
extension that was turned off.

### The running version is visible

Previously it appeared nowhere, not the front page and not the hub log. Now it shows beside the title
on the front page and in the hub's startup line. Read from the loaded package, so it cannot go stale.

## [1.2.1] - 2026-08-22

### Fixed

An extension's declared module imports now extend the open page's import map, so a
`using YourExtension` in a live notebook makes `import "spec"` resolve without a page reload, the
same way a front-end script is injected.

Re-pointing a specifier the page has *already* declared still needs a reload, since a document
cannot redefine a specifier something may already have resolved against.

## [1.2.0] - 2026-08-22

### App mode

A notebook can now be served as a finished **application**: prose, results, figures and live
controls, with the authoring API refused server-side rather than merely hidden in the UI. Readers
cannot edit a cell, install a package, reach the filesystem, talk to the agent, or publish. Those
routes are not served at all.

- `export_app(nb, dir)` writes a self-contained folder with launchers (`run.sh` / `run.bat` /
  `run.jl`); a recipient needs only Julia 1.10+.
- `start_hub(; app = true)` serves an existing hub's notebooks in that posture. It is a property of
  the process, not a flag inside the document.
- `app_defaults(...)` sets the presentation a visitor gets before choosing their own.
- `/status` is an operator page: worker vitals, uptime, failures, logs.
- There is **no authentication** at any bind address; who can reach the port is the whole access
  story.

See the [App Mode](https://kahliburke.github.io/KaimonSlate.jl/dev/app-mode) page.

### Windows

`app add` on Windows could not start a worker at all: the worker's infra environment substituted an
unescaped Windows path into a TOML basic string, so `C:\Users\...` was read as a unicode escape and
the generated `Project.toml` failed to parse. Fixed, with a round-trip regression test.

### Reactive state and caching

- Memo entries are keyed on the state a cell actually reads, so a cell reading only reactives no
  longer serves output computed from values that have since moved.
- An entry that would define nothing is no longer served in place of a cell that defines something.
- Control changes answer with a receipt instead of the whole notebook.
- Every cell payload carries a revision, so a stale payload cannot overwrite a newer one.
- Charts replace their series rather than merging by index.

### Other

- Re-exporting over a deployed app's folder now actually updates it.
- A worker whose environment fails to build reports the build failure instead of naming a package.
- A silent worker is logged once and shown as degraded, rather than once per sweep.
- Requires SlateExtensionsBase 0.10.

## [1.1.0] - 2026-08-14

### Added

- Tool calls are a first-class cell kind. `slate_tool` / `@tool` / `slate_tools` expose a session's
  tool calls as cell values, tool calls are recorded as TOOL cells, and the tool panel is an
  interface rather than a readout.
- Cell runs can be promoted to background jobs, with progress surfaced in the cell.
- `animate` takes a displayed size and is capped by default.
- Files panel: hidden files, file operations, and a lost-update guard on save.

### Fixed

- A worker that dies during boot is reported as a crash instead of an unreachable gate (#18). The
  connect retry surfaced only its last socket error, so a worker that exited during boot was
  reported as "not reachable (connection refused or timed out)", a network condition it never got far
  enough to have, after waiting out the full connect deadline. The retry now stops as soon as the
  process is gone, and the error carries the worker's own failure plus its log path. A kernel with no
  process of its own (attached or remote) is unaffected.
- An extension's `slate_render` runs one time for each display rather than 2-3 (#19, requires
  SlateExtensionsBase 0.9.1; older versions keep working and log a warning). (@disberd)
- A worker port is probed before it is handed out. The port counter is module state, so an extension
  restart rewound it while warm workers survived, and the next spawns walked over ports those workers
  still held. A hub-dialed stream port then landed on another worker's PUB and the notebook silently
  lost every stream frame.
- Exporting a front end follows its imports, so a widget split across several ES modules no longer
  ships with files missing.
- A notebook's own packages are restored when its environment is rebuilt, and
  `[weakdeps]` / `[extras]` carry into a forked notebook env.
- Watcher loops stop when a notebook closes.

## [1.0.0] - 2026-08-04

First release in General.

- Fix Kaimon detection on Windows: `_kaimon_dir()` matches `kaimon_config_dir()`. (#1, @mthelm85)
- A `+` between cells inserts a cell before or after. (#3, @s-celles)
- A wide `slate_table` scrolls horizontally instead of clipping columns. (#4, @mthelm85)
- A per-cell toolbar action extension point: `slateRegisterCellAction` and
  `register_cell_action!`. (#8, @s-celles)
- BonitoSlate: live WGLMakie and Bonito over Slate's own transport (#7). (#9)
- `KAIMONSLATE_PORT` is read at run time rather than captured at precompile time, so a launcher can
  pin the hub port (#6).

[Unreleased]: https://github.com/kahliburke/KaimonSlate.jl/compare/v2.0.0...HEAD
[2.0.0]: https://github.com/kahliburke/KaimonSlate.jl/compare/v1.12.1...v2.0.0
[1.12.1]: https://github.com/kahliburke/KaimonSlate.jl/compare/v1.12.0...v1.12.1
[1.12.0]: https://github.com/kahliburke/KaimonSlate.jl/compare/v1.11.1...v1.12.0
[1.11.1]: https://github.com/kahliburke/KaimonSlate.jl/compare/v1.11.0...v1.11.1
[1.11.0]: https://github.com/kahliburke/KaimonSlate.jl/compare/v1.10.0...v1.11.0
[1.10.0]: https://github.com/kahliburke/KaimonSlate.jl/compare/v1.9.0...v1.10.0
[1.9.0]: https://github.com/kahliburke/KaimonSlate.jl/compare/v1.8.7...v1.9.0
[1.8.7]: https://github.com/kahliburke/KaimonSlate.jl/compare/v1.8.6...v1.8.7
[1.8.6]: https://github.com/kahliburke/KaimonSlate.jl/compare/v1.8.5...v1.8.6
[1.8.5]: https://github.com/kahliburke/KaimonSlate.jl/compare/v1.8.4...v1.8.5
[1.8.4]: https://github.com/kahliburke/KaimonSlate.jl/compare/v1.8.3...v1.8.4
[1.8.3]: https://github.com/kahliburke/KaimonSlate.jl/compare/v1.8.2...v1.8.3
[1.8.2]: https://github.com/kahliburke/KaimonSlate.jl/compare/v1.8.1...v1.8.2
[1.8.1]: https://github.com/kahliburke/KaimonSlate.jl/compare/v1.8.0...v1.8.1
[1.8.0]: https://github.com/kahliburke/KaimonSlate.jl/compare/v1.7.0...v1.8.0
[1.7.0]: https://github.com/kahliburke/KaimonSlate.jl/compare/v1.6.0...v1.7.0
[1.6.0]: https://github.com/kahliburke/KaimonSlate.jl/compare/v1.5.2...v1.6.0
[1.5.2]: https://github.com/kahliburke/KaimonSlate.jl/compare/v1.5.1...v1.5.2
[1.5.1]: https://github.com/kahliburke/KaimonSlate.jl/compare/v1.5.0...v1.5.1
[1.5.0]: https://github.com/kahliburke/KaimonSlate.jl/compare/v1.4.9...v1.5.0
[1.4.9]: https://github.com/kahliburke/KaimonSlate.jl/compare/v1.4.8...v1.4.9
[1.4.8]: https://github.com/kahliburke/KaimonSlate.jl/compare/v1.4.7...v1.4.8
[1.4.7]: https://github.com/kahliburke/KaimonSlate.jl/compare/v1.4.6...v1.4.7
[1.4.6]: https://github.com/kahliburke/KaimonSlate.jl/compare/v1.4.5...v1.4.6
[1.4.5]: https://github.com/kahliburke/KaimonSlate.jl/compare/v1.4.4...v1.4.5
[1.4.4]: https://github.com/kahliburke/KaimonSlate.jl/compare/v1.4.3...v1.4.4
[1.4.3]: https://github.com/kahliburke/KaimonSlate.jl/compare/v1.4.2...v1.4.3
[1.4.2]: https://github.com/kahliburke/KaimonSlate.jl/compare/v1.4.0...v1.4.2
[1.4.0]: https://github.com/kahliburke/KaimonSlate.jl/compare/v1.3.1...v1.4.0
[1.3.1]: https://github.com/kahliburke/KaimonSlate.jl/compare/v1.3.0...v1.3.1
[1.3.0]: https://github.com/kahliburke/KaimonSlate.jl/compare/v1.2.3...v1.3.0
[1.2.3]: https://github.com/kahliburke/KaimonSlate.jl/compare/v1.2.2...v1.2.3
[1.2.2]: https://github.com/kahliburke/KaimonSlate.jl/compare/v1.2.1...v1.2.2
[1.2.1]: https://github.com/kahliburke/KaimonSlate.jl/compare/v1.2.0...v1.2.1
[1.2.0]: https://github.com/kahliburke/KaimonSlate.jl/compare/v1.1.0...v1.2.0
[1.1.0]: https://github.com/kahliburke/KaimonSlate.jl/compare/v1.0.0...v1.1.0
[1.0.0]: https://github.com/kahliburke/KaimonSlate.jl/releases/tag/v1.0.0
