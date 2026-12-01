# Settings

Settings live in one dialog with two **scopes**. **Global** is your own preference, applied to every
notebook. Most of it is kept per browser; the keyboard shortcuts are kept in `keymap.json` and the
Specialists settings in `slate.json`, both in your config home, so they apply in every browser. **This notebook** is the per-notebook override, and the pinned ones
travel *in the `.jl`* so the notebook reopens the same way anywhere.

Open it from **☰ → ⚙ Settings**, or ⌘K → *Settings*. ⌘K → *Settings: this notebook* opens the
same dialog already on the second scope. The hub's front page has a **Settings** button too, which
opens the Global scope without the rows that configure a notebook's editor (Editor syntax, Match
highlight, Editor keymap and the Keyboard section).

A section list runs down the side and a search box sits above it. The search covers both scopes and
matches tooltips and placeholders as well as visible text, so typing "vim", "trackpad" or "svg" finds
the setting even when the word is not its label.

## Global

Seven sections: Display, Appearance, Notebooks, Keyboard, Editing, Agent and Specialists.

**Display**

| Setting | Effect |
| --- | --- |
| **Full page width** | Use the full window width instead of the centered column. |
| **Page width** | The content column's width, when not using full width. |
| **Figure width** | How wide figures render, independently of the text column. |
| **Chart scroll-zoom** | How much a wheel notch zooms a chart that has zooming enabled. |
| **Wrap text output** | Soft-wrap long lines of cell output instead of scrolling them. |
| **NamedTuple as plain text** | Show a NamedTuple value as Julia's one-line text instead of a grid of its fields. |
| **Wrap code editor** | Soft-wrap long lines in the editor. |
| **Line numbers** | Show a line-number gutter in every code cell. Off by default — a cell is usually short enough not to need one. The Files tab always numbers its lines. |
| **Indent guides** | Draw a hairline at each indent level, so a nested block's extent is visible at a glance. |
| **Code folding** | Let Julia blocks be collapsed from the gutter: `function`, `struct`, `module`, `macro`, `if`, `for`, `while`, `try`, `let`, `begin`, `quote` and `do`. A folded block keeps its own header line and its `end`. Markdown cells have no grammar to fold. |
| **Highlight matching words** | Select a word and its other occurrences in that cell are tinted. On by default. |
| **Match highlight** | Colour of that tint, as a row of swatches. **Theme accent** (the default, marked with a ring) follows the notebook theme, so it recolours when you switch theme; the named hues override it. A theme can set its own via the `--selmatch` CSS variable. |

**Appearance**

| Setting | Effect |
| --- | --- |
| **Theme** | Slate's colour theme, for the notebooks and the front page: Midnight (default), Graphite, Nord, Dracula, Solarized Dark, and the light Daylight and Solarized Light. |
| **Chart renderer** | How interactive charts are drawn: *Auto* (each chart's own setting), *Canvas*, or *SVG*. See below. |
| **Editor syntax** | Syntax-highlighting palette for the editor: Dark+, Monokai, Dracula, Nord, Tokyo Night, GitHub Dark, Gruvbox Dark, Solarized Dark, and the light One Light and Solarized Light. |

**Notebooks**

| Setting | Effect |
| --- | --- |
| **Run notebooks on** | Where a notebook runs when it is opened: this machine or one of your remote hosts. It is the hub's default run location, kept in `slate.json`, so every way of opening a notebook follows it. A notebook can still move from its own **Running on** picker. See [Remotes](remotes.md). |
| **Launch worker on open** | On, opening a notebook starts its worker and runs it. Off, it opens inactive, showing its stored results, until you launch it from its status pill. Kept per browser. |

**Keyboard**

| Setting | Effect |
| --- | --- |
| **Keymap preset** | The set of shortcuts the notebook starts from. Any shortcut can be changed on top of it. |
| **Keyboard shortcuts** | **Customise…** opens every shortcut, searchable, to rebind, add or remove one. See [Keyboard shortcuts](notebook-basics.md#Keyboard-shortcuts). |

**Editing**

| Setting | Effect |
| --- | --- |
| **Editor keymap** | Default, Vim or Emacs bindings in the cell editor. See below. |
| **Live-update debounce** | Minimum delay (ms) between live recomputes while dragging a control. Higher = fewer recomputes on a slow kernel. |
| **Autocomplete delay** | How long to wait before the completion popup opens. |
| **Tooltip delay** | How long the pointer rests on a control before its tooltip shows. 0 shows them at once; the far end of the slider turns them off. |
| **Tab in autocomplete** | Whether ⇥ accepts the highlighted completion. |
| **Formatter** | The code formatter, Runic or Fatou, for a notebook that does not choose one and has no `fatou.toml` above it. See [Formatting code](notebook-basics.md#Formatting-code). |

#### Saving under the Vim and Emacs keymaps

A notebook has no save separate from execution, so "write this buffer" means *apply it* — and what
that does depends on where you are:

| You are in | `:w` (vim) · `C-x C-s` (emacs) does |
| --- | --- |
| a code cell | runs it |
| a markdown or `@bind` cell's source | commits the source and returns to the rendered view |
| a file in the **Files** tab | writes the file |

Vim also takes `:wq` and `:x` (apply, then leave the editor), `:q` (leave, keeping your edits, the
same as clicking away) and `:q!` (discard the edit and leave — the one way to abandon it in a single
action). ⌘S saves a file under every keymap.

**Agent**

| Setting | Effect |
| --- | --- |
| **Agent model (global default)** | Sonnet / Opus / Haiku, any model served locally by Ollama or vmlx (both listed automatically, stored as `ollama:<name>` / `vmlx:<name>`), an installed agent that speaks ACP such as Codex or opencode (`acp:<agent>`), or a custom model id typed in. |
| **Agent permissions (global default)** | **Notebook** (the default: Slate's tools, no shell), **Lab** (adds files and the shell), **Auto** (the model governs itself), **Default** (edits only) or **Bypass** (no checks). |

Model and permission changes [reap the agent](agent.md) so the next message respawns on the
new setting (the transcript is kept).

**Specialists**

| Setting | Effect |
| --- | --- |
| **Only the debug specialist may step code** | The agent brings in the debugging specialist to step through code rather than stepping itself. Your own stepping is unaffected. |
| **Background checker** | A read-only reviewer that looks at changed cells once the notebook goes quiet, and speaks only when it finds a problem it can point at. |
| **Registered roles** | Each specialist role, what it can call, and the model it runs on. |

![The Settings dialog: a Global / This notebook scope switch, a search box, the section list down the side, and the settings rows](./assets/settings.png)

### Chart renderer

ECharts draws to a canvas, and some browser and driver combinations fail to composite it. The chart
then runs correctly behind a blank rectangle. Switching to **SVG** avoids that path.

Which renderer works depends on the browser doing the viewing, so this reader setting outranks the
[`renderer =`](visualization.md#Choosing-a-renderer) keyword an author put on a chart. Changing it
rebuilds every chart on the page, because ECharts fixes the renderer when a chart is created.

A static export has no Settings dialog, so a reader who hits this can add `?renderer=svg` to the URL
instead.

## This notebook

The second scope. Each setting starts from your global default and can be **pinned to this
notebook**, and the pinned ones travel in the `.jl`.

A row that has not been pinned is badged **default** and says which value it is following, so you can
tell an inherited setting from one this document has decided. The header says **all defaults** when
nothing has been pinned at all.

![The Settings dialog on its This notebook scope: sections for Agent, Execution, Slides, Publishing and Agent (local only), with an unpinned row badged default and showing the value it follows](./assets/settings-notebook.png)

It holds:

- **Worker threads** (`"<compute>,<interactive>"`) and **Extra Julia flags** (appended to this
  notebook's worker command line, e.g. `--gcthreads=4,1 --heap-size-hint=4G`). Changing either
  respawns the worker.
- **Parallel cells** — run independent cells concurrently.
- **Dedicated worker threads**: the worker runs its own machinery on
  [threads of its own](workers.md#Dedicated-threads). On by default; `dedicated_threads` in
  `slate.json` sets the default for every notebook. Changing it respawns the worker.
- **Hot-reload /src edits** — whether edits to the project's own source re-enter the running kernel.
  See [Editing project source](hot-reload.md).
- **Macro-aware deps** — expand unknown macros in the kernel to recover their real reads and writes.
  Off falls back to conservative static analysis, which is what you want for the rare macro with
  expansion-time side effects.
- **Slides** — heading level, transition, and aspect ratio for a [slide deck](slides.md). The
  ratio sets the deck on screen and in both slide PDF layouts.
- **Formatter** — Runic or Fatou for this notebook's code cells. See
  [Formatting code](notebook-basics.md#Formatting-code).
- **Citation style**, under Export: see [Documents & Citations](documents.md).
- **Agent model**: override the global agent default for this notebook.
- **Carry findings in the file**: keep what the agent's specialists concluded in the notebook's
  `.jl`, so it travels with it. Off by default.
- **Agent permission**, under Agent (local only): override the global preset for this notebook. It
  is kept by this browser and never written to the file.
- **Series** — the publishing series this notebook belongs to.
- **Replay resolution** — read-only here, showing what the export dialog's
  [replay step](replay.md#exporting) decided. The panel is where you clear it.

Whether a notebook runs its cells as it opens is not a per-notebook setting. It is the Global
**Launch worker on open**, under Notebooks.

Where a value crosses into other UI: the notebook's **run location** is the toolbar "Running on"
picker (whole-notebook placement, [Remotes](remotes.md)), and its **regions** are the
[Destinations](regions.md#Using-a-region-in-a-notebook) it enables — both are saved in the same
config footer.
