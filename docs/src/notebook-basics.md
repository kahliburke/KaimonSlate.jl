# Notebook Basics

## Cell types

There are five kinds:

- **Code cells** evaluate Julia. The last expression's value renders below, along with
  stdout and any rich display (images, ECharts, tables, LaTeX).
- **Markdown cells** render GitHub-flavored markdown with LaTeX math and double-brace
  interpolation of Julia values. GFM tables work, as do `!!! note "Title"` admonitions; the category
  is free-form, so a notebook can coin its own.
- **Web cells** hold HTML, CSS and JS in their own panes, for building an interface that talks to
  Julia. See [Front-end Extensions](frontend-extensions.md).
- **Tool cells** hold an `@tool name(...)` call to one of the tools an [agent](agent.md) can call. They
  are never swept up by an automatic run, so reopening a notebook does not re-fire one.
- **Job cells** hold work whose result lands over time: a parameter sweep (`@sweep`) on a compute
  target, or a design campaign (`@campaign`) running in the background. Running the cell picks up
  the job where it is rather than starting it again, so reopening a notebook resumes watching work
  already in flight. See [Compute Targets](clusters.md).

The cell header has one button naming the cell's kind (`{·}` code, `M↓` markdown, `</>` web, `⌁` tool,
`🛰` job). Click it for a picker of all five, each with what it is for. In command mode, `y` / `m` /
`w` convert to code, markdown and web.

The other buttons in a cell's header show when you hover over the cell or select it:

| Button | What it does |
| --- | --- |
| Sparkles | Scope the next [agent](agent.md) turn to this cell. |
| Eye | Hide the code and show only the output; click again to show it. A markdown or `@bind` cell has a pencil here instead, to edit its source. |
| Bug | Step through the cell line by line. See [Debugging a Cell](debugger.md). |
| Flame | Profile the cell. See [Profiling a Cell](profiler.md). |
| Tag | The cell's [tags](cell-tags.md). It takes the accent colour once the cell has any. |
| + | Add a code cell below. Right-click to choose its kind. |
| ⋯ | Everything else: add a code cell above or markdown below, move up or down, show only this cell's dependency chain, trace its values, surface its controls, edit its source, convert it to another kind, and delete it. |

Trace and surfaced controls also show as buttons in the header while they are on.

A code cell shows an always-on editor with tree-based Julia highlighting (CodeMirror 6 + the
Lezer Julia grammar), the run button, timing, and state badge:

![A code cell with Julia syntax highlighting, run button, timing, and FRESH badge](./assets/editor-highlighting.png)

## Command mode vs. edit mode

KaimonSlate uses a Jupyter-style two-mode model:

- **Command mode** — the cell has an accent ring and single keys act on it.
- **Edit mode** — focus is inside the editor (green ring); `Esc` returns to command mode.

Every key in the tables below is the **default** and every one of them can be changed — see
[Keyboard shortcuts](#Keyboard-shortcuts) at the end of this page.

| Key | Action |
| --- | --- |
| `↑`/`k`, `↓`/`j` | move selection |
| `⇧↑` / `⇧↓` (also `⇧K` / `⇧J`) | extend the selection to the cell above / below |
| `⌥↑` / `⌥↓` | **move the cell** up/down |
| `Esc` | collapse a multi-selection back to one cell |
| `⏎` | enter edit mode |
| `a` / `b` | add cell above / below |
| `c` / `x` / `v` | copy / cut / paste cell(s) |
| `m` / `y` / `w` | to markdown / to code / to [web](frontend-extensions.md) |
| `dd` | delete cell |
| `⇧M` | merge with the cell below |

Select several cells with shift-click (a range) or ⌘/Ctrl-click (toggle one), as well as the
⇧-arrow keys. Delete, cut, copy and the type-toggle keys then act on the whole selection, and a
floating chip shows how many are selected. The cell clipboard is shared across notebook tabs.

You can also reorder with the mouse: drag the **⠿** grip in a cell's header and a drop line shows
where it will land, or use the ↑/↓ arrows on the rail beside the cell, in the page margin, to move
it one place.

In edit mode:

| Key | Action |
| --- | --- |
| `⇧⏎` | run (or commit a markdown/bind cell) |
| `⌘⇧⏎` / `Ctrl⇧⏎` | run and open a fresh cell below |
| `⌘⇧-` / `Ctrl⇧-` | split the cell at the cursor |
| `⇥` | completion (Julia REPL completions + cell-local bindings) |
| `⌘⌥↑` / `⌘⌥↓` | add a caret on the line above / below |
| `⌥`-click | add a caret at the click |
| `⌘D` / `CtrlD` | select the word under the caret, then each next occurrence |

Extra carets type together.
`Esc` drops back to a single caret, or clears a selection, and a second `Esc` returns to command mode.
That holds under every keymap. Vim reaches it one rung later: `Esc` leaves insert or visual mode
first, then collapses the carets, and only once there is a single bare caret does it hand the cell
back to command mode.

Selecting a word also tints its other occurrences in that cell. Turn it off, or recolour it, under
Settings → *Highlight matching words* and *Match highlight*.

Notebook-wide:

| Key | Action |
| --- | --- |
| `⌘↵` | run stale cells |
| `⌘F` / `⌘⌥F` | find across every cell / find and replace |
| `⌘G` / `⇧⌘G` | next / previous match |
| `⌘K` / `⌘⇧K` | command palette / docs search |
| `⌘⇧A` | agent panel |
| `⌘⇧F` | controls palette |
| `⌘⇧L` | table of contents |
| `⌘⇧G` | dependency graph |
| `⌘⇧S` | scratchpad |
| `⌘Z` / `⌘⇧Z` | undo / redo structural changes |
| `⌘⇧←` / `⌘⇧→` | back / forward through the cells you selected |
| `⌘⇧P` | present the notebook as [slides](slides.md) |

While a [debugging](debugger.md) session runs: `F10` next line, `F11` into, `⇧F11` out, `F5`
continue, `⇧F5` stop, and `F9` toggles a breakpoint on the editor's line.

## Keyboard shortcuts

Every shortcut above is a **command** with a stable name, and the chord that runs it is yours to
change. **Settings → Keyboard → Customise…** opens the full list: search it, click a chord to
re-record it, `✕` to remove one, `+` to add a second, `↺` to put a row back the way it came.

A whole **keymap preset** switches the lot at once, in the same Settings section:

| Preset | What it follows |
| --- | --- |
| **Slate** | the defaults above — Jupyter-style command mode, ⌘-chords for the panels |
| **VS Code** | ⌘⇧P palette, ⌘⇧O outline, ⌃↵ run cell, ⌥↵ run and insert below, ⌘⇧E files |
| **Jupyter / Colab** | classic command mode verbatim — ⌃↵ run, ⇧↵ run and advance, `z` undo, `ii` interrupt, `00` restart |
| **Vim-flavoured** | vim motions over the *cells* — `j`/`k`, `gg`/`⇧G`, `i`/`o`/`⇧O`, `dd`/`yy`/`p`, `u` and `⌃R` |

A preset is a starting point, not a lock: anything you rebind on top of it is kept separately, so
switching preset moves everything you *haven't* touched and leaves what you have.

Three things the panel does that are worth knowing about:

- **Sequences.** A binding can be more than one keystroke — `dd`, `gg`, `⌘K Z`. Press the strokes in
  turn while recording and pause to save. When you type the first stroke of one, a chip at the bottom
  of the window shows what is armed.
- **Reserved chords.** A browser keeps a handful of combinations for itself — new tab, close window,
  the devtools — and a page never sees them. Those are refused outright rather than accepted and
  quietly broken. Ones the browser *will* give up (⌘S, ⌘P, ⌘F) are allowed with a note saying what
  they shadow. None of the four presets ships a chord from either group.
- **Clashes are a question, not an outcome.** Record a chord something else already uses and nothing
  is written: the panel names the command holding it and offers **Reassign…** (take it, then record a
  replacement for the one you displaced, right there), **Take it** (leave the other unbound),
  **Keep both** (flagged as a conflict on both rows), or **Cancel** — which changes nothing at all.
  Only a clash in a context the two actually *share* counts, so `b` in command mode and `b` in the
  editor are left alone.

Shortcuts are stored per person rather than per notebook, in `keymap.json` under your Slate config
directory — so they follow you between browsers, and you can read, hand-edit or check in the file.
**Export** / **Import** move a keymap as JSON.

Text editing *inside* a cell — word motion, indentation, bracket matching, `⌘/` for comments — is a
separate choice: **Settings → Editing → Editor keymap**, which is `default`, `vim` or `emacs`. Those
bring complete binding sets of their own, and where one of them claims a chord Slate also uses, the
editor keymap wins inside the editor. Consequently a row in the panel's **Editor** group adds a chord
next to whatever that keymap already binds for the same action, rather than replacing it.

An [extension](extensions.md) that contributes a palette command gets a row here too, badged with the
package that owns it, so its shortcut is as changeable as the built-in ones.

### Finding across the notebook

**⌘F** opens one find bar for the whole document rather than a panel inside the focused cell — in a
notebook what you are looking for is usually in a *different* cell. It walks every cell in order,
counts the hits and steps between them across cell boundaries with **⏎** or **⌘G**. **⌘⌥F** opens the
replace row as well; **⌘⏎** there replaces every match in the notebook.

The three switches on the bar are match case (`Aa`), whole word (`ab`) and regular expression (`.*`).
Whole word is decided by character category rather than `\b`, so it behaves sensibly for the Unicode
names Julia encourages: searching `α` matches a standalone `α` and not the `α` inside `αβ`. In regex
mode `$1`…`$9`, `$&` and `$$` expand in the replacement; in plain mode a `$` stays a `$`.

Cells that have not been scrolled to yet still contribute to the count — their text comes from the
last saved source. Stepping onto a match in a markdown or `@bind` cell opens that cell's source so
the match can be shown.

Cell names are searched as well, so typing a cell's id finds the cell; the count reads **· cell
name** while you are on one. The replace row leaves names alone and only rewrites cell contents.

**Replace All is a single action.** It rewrites every match across the notebook in one step, which
means one **⌘Z** puts it all back — the toast names what it undid — and the [timeline](history.md)
gets one checkpoint labelled with the search and replacement, so you can also restore it later from
**☰ → 🕘 History**. The rewritten cells are left stale rather than re-run: a text substitution
decides what your code says, not when it should run.

Inside the **Files** tab's whole-file editor, ⌘F keeps CodeMirror's own single-document find panel,
scoped to that one file.

## Running cells

Run a single cell with **⇧⏎**, or press **⌘⏎** (**Ctrl⏎**) to recompute every stale cell. The same
action is in the command palette as *Run stale cells*. The kernel dot in the top bar breathes while a
computation is in flight.

### Stopping a run

A run in flight can be interrupted. That leaves the namespace intact, so everything computed so far
is still there. **⟲ Restart worker** is the heavier option: it discards the run and the namespace
with it.

### When a run gets stuck

A supervisor sweeps every few seconds and raises a badge in the top bar when something looks wrong:
amber for a warning, red for something critical. Clicking it opens a panel naming each alert, a
stalled kernel or a runaway loop, with the recovery action for that alert (stop the run, or restart
the worker).

## The scratchpad

**☰ → 🧪 Scratchpad** (⌘⇧S) opens a panel where you can run Julia in the notebook's own kernel
without creating a cell or touching the `.jl`. Results stream in with a timestamp, 🧹 clears them,
and the 🧪 pill in the top bar lights up while something is running there.

It is the place for a quick check that is not part of the document. The [agent](agent.md)'s
`slate_eval` runs in the same scratchpad.

## Opening a cold notebook

The first open of a notebook whose packages are not yet precompiled takes a while. The worker
pill in the top bar names the step it is on, and the [worker dock](workers.md) shows the
precompile's progress and its build log. This is one-time; later opens are fast, and you can keep
editing while it runs.

Installing a package mid-session is different: that shows a blocking overlay, because the notebook is
paused while its environment resolves and precompiles.

A notebook can also open **inactive**, showing its stored results with no worker behind it. See
[the front page](getting-started.md#The-front-page).

## Notebook file format

A notebook file records the format it is written in, as `format = 2` in its `Slate.config` footer; a
file with no format line is format 1. Opening a notebook written in an older format whose update
changes something asks first, and says what changes. Agreeing keeps a copy of the original beside it
(`name.format1.<time>.jl`) and writes the notebook in the current format; declining leaves the file
alone and does not open it. An older notebook the update would not change is simply stamped with the
current format the next time it is saved.

| Format | What changed |
|---|---|
| 1 | The original format. |
| 2 | Sweep cells (`#%% sweep`) and cells running a campaign become job cells (`#%% job`); the `Slate.sweep` scheduler options become `Slate.job`. |

From format 2, a cell kind or footer block this Slate does not know came from a newer one. Such a
cell is shown as written, marked "Needs a newer Slate", and never runs. It can be moved or deleted
but not edited. Saving writes it back unchanged, along with any unknown footer block.

## Quiet cells

A code cell whose last non-comment line ends in `;` suppresses display of the value (stdout
and explicit `display()` still show) — handy for setup cells.

```julia
big = rand(1000, 1000);   # no 1000×1000 dump
```

## Markdown interpolation

Inside a markdown cell, a double-brace `expr` block splices a Julia value into the rendered output:

```markdown
Mean: {{ round(mean(data); digits=2) }}

{{ echart(spec) }}          <!-- an interactive chart -->
{{ slate_table(df) }}       <!-- an interactive table -->
```

Scalars render inline; images, charts, and tables render as blocks. Interpolation works
inside math (`$…$`) too.

![A markdown cell with interpolated values and typeset LaTeX math](./assets/markdown.png)

## Images and clips

An image alone in its paragraph is treated as a figure and centred; one sitting inside a run of
prose stays inline where you put it. An attribute block directly after the image (no space, as in
Pandoc/Quarto) overrides how it is drawn:

```markdown
![A phase portrait](plot.png){width=300}
![Logo](logo.svg){width=40% align=right}
![Detail](detail.png){.zoomable #fig-detail title="click to enlarge"}
```

`width`/`height` take a bare number as pixels (`300` → `300px`) or any CSS length or percentage;
`align` is `left`, `right`, or `center`; `.name` adds a class, `#name` sets an id. The same block
works on a `<video>` or `<audio>` you dropped into the cell, and on an interpolated `{{ }}` image.
Sizes carry into the HTML export and the PDF; unrecognised keys are dropped rather than emitted.

A relative path, such as `plot.png` or `figures/plot.png`, names a file in the notebook's project
folder, the same place `@asset` reads from. The notebook loads it from there, and every export
carries it: a standalone page and the PDF embed it, a published site copies it beside the page, and
an app or bundle takes the file along.

## Formatting code

**Format selected cell(s)** (`⌘⌥L`, or `⇧⌥F` outside an editor) and **Format all cells**, both in the
[command palette](palette-and-help.md), lay out code cells with one of two formatters:

| Formatter | Where it runs | What it does |
| --- | --- | --- |
| **Runic** | the hub | Keeps the line breaks you wrote and has no settings. `# runic: off` and `#! format: off` exclude a region. |
| **Fatou** | the browser, from its WASM build | Lays each expression out to a line width, joining short calls that span lines. |

A notebook uses its own **Formatter** setting (Settings → This notebook) if it has one. Otherwise a
`fatou.toml` found by walking up from the notebook to the repository root selects Fatou, with that
file's line width and indent. After that comes the global default (Settings → Editing →
**Formatter**), then Runic.

Formatted text replaces a cell only when it is the same program as the source. Line positions, an
added `return`, and `;`-joined statements split onto lines of their own do not count as changes.
Fatou also formats a cell that does not parse yet, provided the statements around the broken one
are unchanged and the broken one keeps its tokens; Runic leaves such a cell alone. A cell that is
refused keeps its text, and the toast says why: click it to go to the cell, with the cursor on the
reported line.

Formatting reads each editor's current text, so unsaved edits are included. In a notebook being
authored, one format is one undo step. A reader of a [workbook](app-mode.md) can format the cells
they write; a plain app and a static export have no formatting.

## Completion

Tab-completion uses Julia's REPL completions against the live kernel **plus** the cell's own
local bindings (assignments, loop/comprehension variables, function parameters) so names
complete even before the cell has run. The popup carries a docstring preview, and method
completions insert tab-through argument placeholders. LaTeX/emoji shortcuts work — type
`\pi`⇥ → `π`.

![The completion popup with a docstring preview card](./assets/completion.png)

## Renaming cells

Cell ids are header-safe labels. Double-click a cell's id to rename it; renames are tracked
as renames in [history](history.md), and dependencies (which are by id) are rebuilt.
