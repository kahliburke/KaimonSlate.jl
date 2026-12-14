// CodeMirror 6 notebook editor (native — no CM5 compat). `window.editors[id]` is the EditorView.
// Highlighting is Lezer-Julia (cm6.bundle.js); completion, snippets, bracket-close, comment-toggle
// and indentation are CM6 built-ins. Clean helpers (edText/edFocus/markErrorLine/…) are what the
// rest of the UI calls — no `.getValue()`/`.getCursor()` emulation.
(function () {
  const CM = window.CM6;
  if (!CM) { console.error('CM6 bundle missing'); return; }
  const { EditorView, EditorState, Compartment, StateField, StateEffect, Decoration, Transaction,
          ViewPlugin, WidgetType, Prec, RangeSetBuilder,
          vimMode, vimApi, vimGetCM, emacsMode,
          keymap, defaultKeymap, history, historyKeymap, undoDepth, redoDepth, indentWithTab, toggleComment,
          indentUnit, bracketMatching, indentOnInput, syntaxTree, drawSelection, tooltips,
          syntaxHighlighting, julia, juliaHighlightStyle, juliaThemes, slateThemes, slateThemeMeta,
          htmlLang, cssLang, jsLang, jsEmbed, scopeCompletionSource, localCompletionSource,
          syntaxErrorLinter,

          autocompletion, closeBrackets, closeBracketsKeymap, completionKeymap,
          completionStatus, startCompletion, acceptCompletion, snippet,
          cmSearch, cmView, cmAutocomplete, cmCommands, cmLanguage, indentationMarkers } = CM;

  // ── Every live editor view ──────────────────────────────────────────────────────
  // The audience for a settings change: theme, wrap, keymap, completion delay and the extension
  // registry all apply across the page, and `window.editors` cannot tell them who that is. It is a
  // cell→view map, one entry per cell, so a web cell's CSS and JS panes are missing (only the first
  // pane is registered) and a view built without a cell id — a file editor — is missing outright.
  // Looping over it recoloured a third of a web cell and none of a file editor.
  //
  // So enumerate at the one place a view is ever constructed, `mkEditor`, rather than by unioning
  // whichever maps happen to exist today. That stays right for editor kinds nobody has written yet,
  // and leaves `window.editors` to the job it is actually for: finding a given CELL's editor.
  //
  // Membership rides on the teardown Preact already runs — the cell and pane effect cleanups call
  // `destroy()`, which the wrapper in `mkEditor` uses to deregister, so no call site has to know
  // about this set. The `isConnected` sweep covers a view whose DOM was dropped without one.
  const _views = new Set();
  const _allViews = () => {
    for (const v of _views) if (v.dom && !v.dom.isConnected) _views.delete(v);
    return [..._views];
  };
  // Published for the same reason it exists: anything asking a question ABOUT THE PAGE rather than
  // about a given cell needs the whole set. `palette.js` asks which view has focus, and got that
  // wrong from the cell map. Each view carries `_edctx` ({markdown, cellId, lang}), which is how a
  // caller tells a web cell's CSS pane from a Julia cell editor.
  window.slateAllEditors = _allViews;

  // ── code-highlight theme (Settings → Editor syntax). Each theme is a COMPLETE look — token
  //    colours AND editor chrome (background, gutter, selection, active line, caret) — defined once
  //    in cm6's `slateThemes`. Two Compartments (tokens + chrome) let the choice hot-swap across all
  //    live editors without rebuilding the views. `slateSyntaxTheme` persists the selection. ──────
  const themeComp = new Compartment();    // token colours (HighlightStyle)
  const chromeComp = new Compartment();   // editor chrome (EditorView.theme)
  const wrapComp = new Compartment();     // soft line-wrap: always on for markdown (prose), opt-in for code
  // Markdown editors always soft-wrap (prose); code editors follow the `slateWrapEditor` preference.
  const _wrapCodePref = () => localStorage.getItem('slateWrapEditor') === '1';
  // How long to pause typing before the completion popup auto-opens (Settings → Editing). Manual
  // triggers (Tab / Ctrl-Space) are instant regardless. Default 250ms — a middle ground: CM6's native
  // default is a flickery ~100ms, VS Code is near-instant; 250 cuts the on/off churn without feeling
  // sluggish. In a Compartment so the setting applies LIVE to every open editor (not just new ones).
  const acompComp = new Compartment();
  const _completeDelay = () => { const n = parseInt(localStorage.getItem('slateCompleteDelay'), 10); return Number.isFinite(n) ? n : 250; };
  // The completion extension for one editor (markdown vs code differ only in the override source).
  // `markdownComplete`/`juliaComplete` are hoisted function declarations, so referencing them here is fine.
  const _acompExt = isMd => autocompletion({ override: [isMd ? markdownComplete : juliaComplete], icons: true,
    activateOnTypingDelay: _completeDelay() });
  // Live-apply the autocomplete typing-delay across every open editor (Settings → Editing).
  window.setCompleteDelay = ms => {
    localStorage.setItem('slateCompleteDelay', String(parseInt(ms, 10) || 0));
    for (const v of _allViews()) {
      try { v.dispatch({ effects: acompComp.reconfigure(v._mkAcomp()) }); } catch (_) {}
    }
  };
  const _wrapExt = isMd => (isMd || _wrapCodePref()) ? EditorView.lineWrapping : [];
  // Live-toggle code-editor wrapping across every open editor (markdown stays wrapped regardless).
  window.setEditorWrap = on => {
    localStorage.setItem('slateWrapEditor', on ? '1' : '0');
    // Guarded like its neighbours: one editor that refuses the dispatch must not strand the rest of
    // the page half-wrapped.
    for (const v of _allViews())
      try { v.dispatch({ effects: wrapComp.reconfigure((v._wrapMd || on) ? EditorView.lineWrapping : []) }); } catch (_) {}
  };
  // "Apply this buffer" — what `:w` means, for whichever kind of editor you are in. A code cell
  // runs; a md / @bind cell edits its source in the `.srcedit` OVERLAY, where there is no run and
  // the apply action is commitSource (what Shift-Enter does there), which writes the source back and
  // collapses to the rendered view; a whole-file editor writes the file. Same intent, three verbs.
  //
  // Shared by the vim Ex commands and the emacs `C-x C-s` chord, so the two keymaps cannot drift
  // apart on what saving means. Returns whether it did anything, which is what a CM6 keymap wants.
  const _overlayView = v => !!(v && v.dom && v.dom.closest && v.dom.closest('.srcedit'));
  const _apply = (v, id) => {
    if (v && v._onSave) { v._onSave(); return true; }           // whole-file editor (Files tab)
    if (!id) return false;
    if (_overlayView(v)) { window.commitSource && window.commitSource(id); return true; }
    if (window.runCell) { window.runCell(id); return true; }
    return false;
  };

  // ── Editor keymap (Settings → Editing → Editor keymap) ──────────────────────────
  // `vim` / `emacs` layer an alternative keymap over every cell editor. In a Compartment so the
  // setting applies live to editors that are already open.
  //
  // Vim is deliberately built WITHOUT its status panel: that panel is per-editor and would put a
  // permanent mode bar under all forty cells. The ex line (`:`) still gets one when you open it,
  // because vim falls back to a dialog-only panel, and the block-vs-bar cursor is the mode indicator.
  //
  // Emacs needs none of the Escape arbitration below — it is modeless, takes M- (Alt) for Meta rather
  // than the ESC-prefix convention, and cancels with C-g, so Escape keeps meaning "leave the cell".
  // Its one overlap with Slate's own bindings resolves itself: it claims C-/ for undo (also on C-x u,
  // C-_ and C-z) and brings M-; for comment-toggle, which is the chord an emacs user reaches for.
  const _KEYMAP_MODES = { vim: vimMode, emacs: emacsMode };
  const keymapModeComp = new Compartment();
  const _keymapMode = () => {
    const m = localStorage.getItem('slateEditorKeymap');
    return (m && _KEYMAP_MODES[m]) ? m : 'default';
  };
  // `C-x C-s` — save, the chord an emacs user's fingers already know. @replit/codemirror-emacs binds
  // no `C-x` prefix at all, so it fell through to the browser and the only way to save a file was
  // ⌘S. Runs the same `_apply` the vim `:w` does. `Prec.high` puts it ahead of the cell keymap, and
  // CM6 resolves the two-stroke sequence itself.
  const _emacsSave = keymap.of([{
    key: 'Ctrl-x Ctrl-s',
    run: view => _apply(view, (view._edctx && view._edctx.cellId) || null),
    preventDefault: true,
  }]);
  const _keymapExt = mode =>
    !_KEYMAP_MODES[mode] ? [] :
    mode === 'emacs' ? [_KEYMAP_MODES[mode](), Prec.high(_emacsSave)] :
    [_KEYMAP_MODES[mode]()];
  window.editorKeymapMode = _keymapMode;
  window.editorKeymapModes = () => Object.keys(_KEYMAP_MODES).filter(m => _KEYMAP_MODES[m]);
  window.setEditorKeymap = mode => {
    const m = _KEYMAP_MODES[mode] ? mode : 'default';
    localStorage.setItem('slateEditorKeymap', m);
    for (const v of _allViews()) {
      try { v.dispatch({ effects: keymapModeComp.reconfigure(_keymapExt(m)) }); } catch (_) {}
    }
  };
  // ── Slate's own in-editor bindings, from the keymap ─────────────────────────────
  // The chords used to be written out in `mkEditor`'s keymap, which meant they were the one set of
  // Slate shortcuts nobody could change and the one set the palette's hints couldn't see. Now the
  // commands are declared in commands.js, their chords come from whichever keymap is active, and this
  // file supplies only the four implementations that genuinely need the editor's own state.
  //
  // Placement does the arbitration, without a single `Prec` call. Within one precedence level CM6
  // tries bindings in extension order, and this compartment sits after `keymapModeComp` and
  // `opts.extra` but before the keymap holding `defaultKeymap`:
  //
  //   vim / emacs  →  per-editor extras (the Files tab's ⌘F panel)  →  THESE  →  CM6's defaults
  //
  // So a modal keymap's binding wins (picking vim means asking for vim's keys), the Files editor keeps
  // its own find panel, and ⌘⇧K still isn't eaten by `defaultKeymap`'s `deleteLine`.
  const slateKeysComp = new Compartment();
  const cellKeysComp = new Compartment();       // this editor's own "apply" keys (see `_mkCellKeys`)
  const _slateKeysExt = () => {
    const specs = (window.slateKeymap ? window.slateKeymap.editorSpecs() : [])
      .map(s => ({ key: s.key, run: s.run }));
    return specs.length ? keymap.of(specs) : [];
  };

  // Implementations for the four `editor.*` commands declared in commands.js. A CM6 command returns
  // false when it did not apply, and the keymap treats that as declining the key — which is how ⌘D
  // falls through to the browser in an editor that has no multi-select extension.
  if (window.slateBindEditorCommand) {
    const bind = window.slateBindEditorCommand;
    bind('editor.comment', (_t, v) => (v && v.state ? toggleComment(v) : false));
    bind('editor.complete', (_t, v) => (v && v.state ? startCompletion(v) : false));
    // `selectNextOccurrence` lives in searchKeymap, which only the Files-tab editor is given, so the
    // chord is bound here for every editor instead. Absent bundle → decline, don't throw.
    bind('editor.nextOccurrence', (_t, v) =>
      !!(cmSearch && v && v.state) && cmSearch.selectNextOccurrence(v));
    bind('editor.gotoDefinition', (_t, v) => {
      if (!v || !v.state) return false;
      const pos = v.state.selection.main.head, w = v.state.wordAt(pos);
      if (!w) return false;
      let name = v.state.doc.sliceString(w.from, w.to);
      if (v.state.doc.sliceString(w.to, w.to + 1) === '!') name += '!';   // Julia bang functions
      return !!(window.gotoDef && window.gotoDef(name, v._edctx && v._edctx.cellId));
    });
  }
  // A rebind has to reach editors that are already open, so both compartments are reconfigured across
  // every live view — the same pattern as the theme, wrap and completion-delay settings. The
  // per-editor "apply" keys are rebuilt from the view's own closure (`_mkCellKeys`), since what ⇧⏎
  // means depends on which kind of editor it is.
  window.addEventListener('slate:keymap-changed', () => {
    const ext = _slateKeysExt();
    for (const v of _allViews()) {
      try {
        v.dispatch({ effects: [slateKeysComp.reconfigure(ext),
                               ...(v._mkCellKeys ? [cellKeysComp.reconfigure(v._mkCellKeys())] : [])] });
      } catch (_) {}
    }
  });

  // An editor's vim adapter / state, or null when vim is off or not yet attached. The state carries
  // `{insertMode, visualMode, inputState:{keyBuffer}}`.
  const _vimCM = v => { try { return (vimGetCM && v && vimGetCM(v)) || null; } catch (_) { return null; } };
  const _vimState = v => { const cm = _vimCM(v); return (cm && cm.state && cm.state.vim) || null; };
  window.slateVimState = _vimState;
  // Enter on a selected cell means "edit this", so land in INSERT rather than making you press `i`
  // first. Called by enterEdit (keyboard.js); no-op unless vim is on and the editor is in normal
  // mode. Deliberately NOT hooked into focus itself — a ⌘-click go-to-definition focuses an editor
  // to SHOW you something, and dropping that into insert would be wrong.
  window.slateVimEnterInsert = id => {
    const v = (window.editors || {})[id];
    const vs = _vimState(v);
    if (!vs || vs.insertMode) return;
    try { vimApi.handleKey(vimGetCM(v), 'i', 'mapping'); } catch (_) {}
  };

  // Escape, as one handler rather than a keymap binding. It has to out-rank both the keymap facet
  // and vim's own key interception, and both of those sit at Prec.default — so this is the only
  // placement that reliably sees Escape first. The ladder dismisses the innermost live layer:
  //   completion popup → vim insert/visual → a half-typed vim operator → the cell itself.
  // Ctrl is excluded so vim's own `<C-[>` insert-exit can never fall through to leaving the cell —
  // that's the key to reach for when you want to assert normal mode without risking the cell.
  const _escapeLadder = Prec.highest(EditorView.domEventHandlers({
    keydown(e, view) {
      if (e.key !== 'Escape' || e.ctrlKey || e.metaKey || e.altKey) return false;
      // A list that is actually ON SCREEN is the innermost thing, and CM6's own binding closes it.
      // Only "active" counts, never "pending" — see below for why that distinction is the whole game.
      if (completionStatus(view.state) === 'active') return false;
      const cm = _vimCM(view), vs = _vimState(view);   // both null under emacs / the default keymap
      if (vs) {
        // Change the mode HERE rather than handing the key down to vim. `closeCompletion` claims
        // Escape whenever a completion source is merely PENDING — query in flight, nothing rendered
        // — and it runs between this handler and vim's, so deferring dropped the keypress entirely
        // for as long as the worker took to answer. Which reads as Escape doing nothing at all, and
        // then working once you pause. Doing the transition here leaves nothing in between.
        if (vs.insertMode) { vimApi.exitInsertMode(cm); return true; }
        if (vs.visualMode) { vimApi.exitVisualMode(cm); return true; }
        // A half-typed operator (`d`, `2f`) is the innermost thing left — cancel it, keep the cell.
        const buf = vs.inputState && vs.inputState.keyBuffer;
        if (buf && buf.length) { try { vimApi.handleKey(cm, '<Esc>', 'user'); } catch (_) {} return true; }
      }
      // defaultKeymap's own Escape binding, which this ladder pre-empts: collapse a selection or
      // extra carets. Under EVERY keymap, vim included — extra carets are a state you have to be
      // able to get out of, and Escape is the key everyone reaches for. Leaving the cell with three
      // carets still live meant the only way back to one was the mouse.
      //
      // It is safe to run this under vim because it returns false on a bare caret, so a plain
      // normal-mode Escape still falls through to leaving the cell and keeps its "assert the mode"
      // meaning. Vim's block cursor does NOT stand in the way: the replit plugin draws it as a
      // decoration and leaves the selection empty, so `simplifySelection` sees nothing to collapse.
      // Insert and visual mode are already handled above, so this rung is only ever reached from
      // normal mode.
      if (cmCommands.simplifySelection(view)) return true;
      view.contentDOM.blur();
      return true;
    },
  }));

  // Ex commands that mean something for a notebook cell. Registered once — vim's command registry is
  // global, not per-editor. Slate has no save step separate from execution: the editor buffer is the
  // working copy and RUNNING is what applies it (store.js `isDirty`), so `:w` runs the cell.
  if (vimApi) {
    const _view = cm => (cm && cm.cm6) || null;
    const _cellOf = cm => { const v = _view(cm); return (v && v._edctx && v._edctx.cellId) || null; };
    const _leave = cm => { const v = _view(cm); try { if (v) v.contentDOM.blur(); } catch (_) {} };
    const _run = cm => _apply(_view(cm), _cellOf(cm));
    // `:q!` — throw the buffer away: put the saved source back, which drops the `edited` mark by
    // itself (the editor's own input handler re-checks the text). The only way to abandon an edit
    // in one action; plain `:q` keeps it, exactly as clicking away does.
    const _discard = cm => {
      const id = _cellOf(cm);
      if (id && window.edSetText) window.edSetText(id, (window.srcMap || {})[id] || '');
    };
    vimApi.defineEx('write', 'w', _run);
    vimApi.defineEx('wq', 'wq', cm => { _run(cm); _leave(cm); });
    vimApi.defineEx('xit', 'x', cm => { _run(cm); _leave(cm); });
    vimApi.defineEx('quit', 'q', (cm, params) => {
      if (String((params && params.argString) || '').trim() === '!') _discard(cm);
      _leave(cm);
    });
  }

  const THEMES = slateThemes || { 'dark-plus': { style: juliaHighlightStyle, chrome: [] } };
  // Exposed for settings.js to build the dropdown — [{name,label}] in declared order.
  window._syntaxThemes = slateThemeMeta || Object.keys(THEMES).map(name => ({ name, label: name }));
  window._syntaxThemeNames = window._syntaxThemes.map(t => t.name);
  const curSyntaxTheme = () => {
    const n = localStorage.getItem('slateSyntaxTheme');
    return (n && THEMES[n]) ? n : 'dark-plus';
  };
  const styleFor = name => syntaxHighlighting((THEMES[name] || THEMES['dark-plus']).style || juliaHighlightStyle);
  const chromeFor = name => (THEMES[name] || THEMES['dark-plus']).chrome || [];
  window.setSyntaxTheme = (name) => {
    if (!THEMES[name]) return;
    localStorage.setItem('slateSyntaxTheme', name);
    for (const v of _allViews()) {
      try { v.dispatch({ effects: [themeComp.reconfigure(styleFor(name)), chromeComp.reconfigure(chromeFor(name))] }); } catch (_) {}
    }
  };

  window.editors = window.editors || {};

  // ── Multiple cursors ──────────────────────────────────────────────────────────
  // The gestures are documented in notebook-basics.md. CodeMirror supplies the rest once multiple
  // ranges are allowed: defaultKeymap already binds ⌘⌥↑/↓ to addCursorAbove/Below and Escape to
  // simplifySelection, and `drawSelection()` (on every editor) draws the extra carets.
  const _multiCursor = [
    EditorState.allowMultipleSelections.of(true),   // without it CM6 discards all but one range
    // ⌘ is go-to-definition and ⌃ is the macOS context menu, so require ⌥ alone.
    EditorView.clickAddsSelectionRange.of(e => e.altKey && !e.metaKey && !e.ctrlKey),
  ];

  // ── Matching-word highlight ───────────────────────────────────────────────────
  // Select a word and its other occurrences in that cell get tinted. CodeMirror's
  // `highlightSelectionMatches`, which arrived with multiple cursors as a side effect of the same
  // PR — so it is a setting rather than a fact, because whether it reads as helpful or as noise
  // depends on how you work (select a single letter and it lights up half the cell).
  //
  // The tint is one colour applied at two strengths: a fill and a slightly stronger outline. It has
  // to be translucent — a solid fill would swallow the syntax colours underneath and only work on
  // one background — so the choice is a short list of hues rather than a free colour picker.
  //
  // The DEFAULT follows the UI theme: `--selmatch` (notebook.css) points at that theme's accent, so
  // the highlight is recoloured by switching theme and needs no setting of its own to look right.
  // The named hues are for overriding that deliberately.
  const matchHiComp = new Compartment();
  const MATCH_TINTS = {
    theme:  'var(--selmatch, var(--accent))',   // follows the UI theme — the default
    neutral: '#7f7f7f', blue: '#5a96ff', green: '#6ec878',
    amber:   '#e6b450', violet: '#af8cf0', rose: '#f08296',
  };
  window.matchTintNames = () => Object.keys(MATCH_TINTS);
  // The colour behind a name, so the Settings swatches can show the real thing rather than a second
  // copy of the palette that could drift from this one. `theme` returns the CSS variable, which the
  // swatch resolves against the live theme exactly as the editor does.
  window.matchTintValue = n => MATCH_TINTS[n] || MATCH_TINTS.theme;
  // Default ON: it is how the feature shipped, so a notebook does not silently change under anyone
  // who has already got used to it. `'0'` is the only value that turns it off.
  const _matchHiOn = () => localStorage.getItem('slateMatchHighlight') !== '0';
  const _matchTint = () => MATCH_TINTS[localStorage.getItem('slateMatchTint')] || MATCH_TINTS.theme;
  const _matchHiExt = () => {
    if (!cmSearch || !_matchHiOn()) return [];
    // `color-mix` rather than an rgba() literal, because the theme option is a CSS variable and its
    // value isn't known here. Both halves come out of the same colour, so a hue swap moves together.
    const c = _matchTint(), mix = pct => `color-mix(in srgb, ${c} ${pct}%, transparent)`;
    return [
      cmSearch.highlightSelectionMatches(),
      // Overrides the fixed #99ff7780 green the extension ships, which ignores the editor theme.
      // Shown only while the editor has focus: the matches describe a selection being worked on,
      // and a cell left behind keeps its selection.
      EditorView.theme({
        '&.cm-focused .cm-selectionMatch': { backgroundColor: mix(20),
                                             outline: `1px solid ${mix(38)}`, borderRadius: '2px' },
        '&:not(.cm-focused) .cm-selectionMatch': { backgroundColor: 'transparent', outline: 'none' },
      }),
    ];
  };
  const _applyMatchHi = () => {
    for (const v of _allViews()) {
      try { v.dispatch({ effects: matchHiComp.reconfigure(_matchHiExt()) }); } catch (_) {}
    }
  };
  window.setMatchHighlight = on => { localStorage.setItem('slateMatchHighlight', on ? '1' : '0'); _applyMatchHi(); };
  window.setMatchTint = name => { if (MATCH_TINTS[name]) { localStorage.setItem('slateMatchTint', name); _applyMatchHi(); } };

  // ── Editor chrome: line numbers, indent guides, code folding ──────────────────
  // The three structural affordances a cell deliberately did without. Each is off by default, so
  // the notebook keeps its uncluttered look until asked, and each sits in a Compartment so a
  // Settings toggle applies LIVE to every open editor — the `setEditorWrap` pattern. The
  // Files-tab whole-file editor forces line numbers on regardless: it is a document you scroll
  // and navigate, not a cell.
  const gutterComp = new Compartment();    // line numbers + active-line gutter highlight
  const guideComp = new Compartment();     // indent guides
  const foldComp = new Compartment();      // code folding + the fold gutter
  const _prefOn = k => localStorage.getItem(k) === '1';

  // Every editor gets the gutter, markdown cells included. A markdown cell is always soft-wrapped
  // (see `_wrapExt`), so a number marks a logical line and a wrapped paragraph leaves blanks
  // beside its later rows. A whole-file editor keeps its gutter whatever the setting says.
  const _gutterExt = isFile => (cmView && (isFile || _prefOn('slateLineNumbers')))
    ? [cmView.lineNumbers(), cmView.highlightActiveLineGutter()] : [];

  // A markdown cell has no grammar (entry.js bundles Julia, HTML, CSS and JS), so it has no syntax
  // tree and nothing to fold. Section folding would need @codemirror/lang-markdown in the bundle.
  const _foldExt = isMd => (cmLanguage && !isMd && _prefOn('slateCodeFolding'))
    ? [cmLanguage.codeFolding(), cmLanguage.foldGutter(), keymap.of(cmLanguage.foldKeymap)] : [];

  // ── Indent guides ─────────────────────────────────────────────────────────────
  // A hairline at each indent stop; CodeMirror core has none. One neutral color serves both editor
  // themes. `codeOnly` stops a guide at the last line of its block rather than running it through
  // the gap below. The active-block highlight rebuilds every marker on a selection change, and is
  // off because a cell is short enough not to need the cue.
  const _GUIDE = 'rgba(127,127,127,.34)';
  const _guideExt = () => (indentationMarkers && _prefOn('slateIndentGuides'))
    ? indentationMarkers({ thickness: 1, markerType: 'codeOnly', highlightActiveBlock: false,
                           colors: { light: _GUIDE, dark: _GUIDE } })
    : [];

  // Live-apply a chrome toggle across every open editor. `key` is the localStorage flag, `comp`
  // the compartment holding that piece, `build` its extension for one view.
  const _setChrome = (key, comp, build) => on => {
    localStorage.setItem(key, on ? '1' : '0');
    for (const v of _allViews()) {
      try { v.dispatch({ effects: comp.reconfigure(build(v)) }); } catch (_) {}
    }
  };
  window.setLineNumbers = _setChrome('slateLineNumbers', gutterComp, v => _gutterExt(!!v._isFile));
  window.setIndentGuides = _setChrome('slateIndentGuides', guideComp, () => _guideExt());
  window.setCodeFolding = _setChrome('slateCodeFolding', foldComp, v => _foldExt(!!v._isMd));
  // ── Notebook-wide search: match highlighting ──────────────────────────────────
  // search.js owns the ⌘F bar and the cross-cell match list; a cell editor only paints what it is
  // handed. Decorations map through edits, so highlights survive typing until the next recompute.
  const setMatches = StateEffect.define();
  const _mkMatch = Decoration.mark({ class: 'cm-nbmatch' });
  const _mkMatchActive = Decoration.mark({ class: 'cm-nbmatch cm-nbmatch-active' });
  const matchField = StateField.define({
    create: () => Decoration.none,
    update(deco, tr) {
      deco = deco.map(tr.changes);
      for (const e of tr.effects) if (e.is(setMatches)) {
        const b = new RangeSetBuilder(), max = tr.state.doc.length;
        for (const m of e.value) {
          const from = Math.min(m.from, max), to = Math.min(m.to, max);
          if (to > from) b.add(from, to, m.active ? _mkMatchActive : _mkMatch);
        }
        deco = b.finish();
      }
      return deco;
    },
    provide: f => EditorView.decorations.from(f),
  });
  // A web cell's source is the assembled @web(html"..", css"..", js"..") skin, so a match offset is
  // against that string and not against any one pane. Replay `_webSkin`'s layout to learn where each
  // pane's text sits inside it, so an offset can be moved into the pane that holds it. Without this
  // the offsets reach the first pane and highlight arbitrary characters.
  const _webSpans = id => {
    const w = (window.webEditors || {})[id];
    if (!w || !w.panes) return null;
    const out = [];
    let pos = '@web('.length;
    for (const lang of ['html', 'css', 'js']) {
      const view = w.panes[lang];
      const text = view ? view.state.doc.toString() : '';
      if (!text.trim()) continue;                       // `_webSkin` omits an empty section entirely
      if (out.length) pos += ',\n'.length;
      pos += lang.length + '"""\n'.length;
      out.push({ lang, view, from: pos, to: pos + text.length });
      pos += text.length + '\n"""'.length;
    }
    return out.length ? out : null;
  };
  // Move an assembled-source offset into the pane holding it. Null when it falls in the skin's own
  // punctuation rather than in a section's text.
  const _webAt = (spans, pos) => {
    for (const sp of spans) if (pos >= sp.from && pos <= sp.to) return { sp, at: pos - sp.from };
    return null;
  };

  // `ranges` is [{from, to, active?}] in ascending order; [] clears. A cell with no editor at all is
  // a no-op — search.js still counts its matches, it just has nothing to paint them on.
  window.edMarkMatches = (id, ranges) => {
    const spans = _webSpans(id);
    if (spans) {                                        // web cell: split the ranges across the panes
      const per = new Map(spans.map(sp => [sp.lang, []]));
      for (const m of ranges || []) {
        const a = _webAt(spans, m.from), b = _webAt(spans, m.to);
        if (!a || !b || a.sp !== b.sp) continue;        // a match spanning two sections cannot be painted
        per.get(a.sp.lang).push({ from: a.at, to: b.at, active: m.active });
      }
      for (const sp of spans)
        try { sp.view.dispatch({ effects: setMatches.of(per.get(sp.lang)) }); } catch (_) {}
      return;
    }
    const v = (window.editors || {})[id];
    if (!v) return;
    try { v.dispatch({ effects: setMatches.of(ranges || []) }); } catch (_) {}
  };
  // A markdown or @bind cell renders its output and keeps its source in a hidden `.srcedit` overlay,
  // so it has no editor for `ensureEditor` to return. Opening the overlay mounts one under the same
  // id, which is what `editCellSource` does for the ✎ button. Focus is not taken here: `reveal` puts
  // it back in the find box afterwards so Enter keeps stepping.
  const _mountSource = id => {
    const cell = document.getElementById('cell-' + id);
    if (!cell || !cell.querySelector('.srcedit') || !window.editSource) return null;
    const md = (cell.className || '').split(/\s+/).includes('md');
    try { window.editSource(id, md ? 'markdown' : 'julia'); } catch (_) { return null; }
    return (window.editors || {})[id] || null;
  };

  // The editor for `id`, mounting whatever it takes to get one — a lazy code editor, or an overlay
  // cell's source. Anything that WRITES to a cell needs this rather than `ensureEditor`: a markdown
  // or @bind cell has no editor until its overlay is opened, and `edSetText` is a no-op without one,
  // so an unmounted cell would silently swallow the write.
  window.edEnsureSource = id => window.ensureEditor(id) || _mountSource(id);

  // Select a range in a cell and scroll it into view, mounting a lazy editor if needed. `mount` also
  // allows opening a md / @bind cell's source overlay, which is a visible change to the cell, so the
  // caller asks for it only on a deliberate step and not on find-as-you-type.
  window.edReveal = (id, from, to, mount) => {
    const spans = _webSpans(id);
    if (spans) {                                     // web cell: select inside the pane that holds it
      const a = _webAt(spans, from), b = _webAt(spans, to);
      if (!a || !b || a.sp !== b.sp) return null;
      const v = a.sp.view;
      try { v.dispatch({ selection: { anchor: a.at, head: b.at }, effects: EditorView.scrollIntoView(a.at, { y: 'center' }) }); }
      catch (_) { return null; }
      return v;
    }
    const v = mount ? window.edEnsureSource(id) : window.ensureEditor(id);
    if (!v) return null;
    const max = v.state.doc.length, a = Math.min(from, max), h = Math.min(to, max);
    try {
      v.dispatch({ selection: { anchor: a, head: h }, effects: EditorView.scrollIntoView(a, { y: 'center' }) });
    } catch (_) { return null; }
    return v;
  };

  // ── Editor-extension registry (extension point) ──────────────────────────────
  // A package can teach EVERY cell editor a new behaviour (e.g. render giac"…" as an
  // inline math field) without editing core — the editor counterpart of
  // slateRegisterWidget. Register a function that, given the editor's context
  // ({markdown, cellId, lang}), returns CM6 extension(s) to merge in. It's consulted when an
  // editor is built, so register at notebook load (before cells hydrate); editors that
  // mount later pick it up. Registered extensions sit BEFORE the default keymap, so a
  // returned keymap can take precedence.
  //
  // `lang` is what a web cell's HTML, CSS and JS panes are distinguishable by: they are editors
  // like any other and get consulted, and an extension that decorates Julia source wants to say so
  // rather than run over markup. A Julia cell editor leaves it undefined.
  window._slateEditorExts = window._slateEditorExts || [];
  const _editorExtComp = new Compartment();
  const _buildEditorExts = ctx => window._slateEditorExts.flatMap(fn => {
    try { return fn(ctx) || []; } catch (e) { console.error('slate editor extension failed', e); return []; }
  });
  window.slateRegisterEditorExtension = fn => {
    if (typeof fn !== 'function' || window._slateEditorExts.includes(fn)) return;
    window._slateEditorExts.push(fn);
    // Apply to editors already open (registration can land after they mounted).
    for (const v of _allViews()) {
      try { v.dispatch({ effects: _editorExtComp.reconfigure(_buildEditorExts(v._edctx || {})) }); } catch (e) {}
    }
  };

  // ── Cell-action registry (extension point) ───────────────────────────────────
  // The header-toolbar counterpart of slateRegisterEditorExtension: a package can add a
  // button to EVERY cell's action strip (the `.cellacts` cluster in cellHeaderInner) without
  // editing core. A spec is:
  //   { id, icon, title?, show?(cell)->bool, onClick(cellId, cell, event) }
  // `id` dedups (re-register replaces — a reload doesn't stack duplicates); `icon` is the glyph
  // (emoji / entity, like the built-in buttons); `show` gates per cell (default: all); `onClick`
  // runs on click. cellHeaderInner reads the registry and emits a `<button>` per visible action,
  // wired to _slateRunCellAction so the handler survives the innerHTML round-trip. Registering
  // after cells have mounted asks the notebook view to re-render the headers.
  window._slateCellActions = window._slateCellActions || [];
  window.slateRegisterCellAction = spec => {
    if (!spec || !spec.id || typeof spec.onClick !== 'function') return;
    const i = window._slateCellActions.findIndex(s => s.id === spec.id);
    if (i >= 0) window._slateCellActions[i] = spec; else window._slateCellActions.push(spec);
    if (window._slateRefreshCells) window._slateRefreshCells();   // re-render open headers
  };
  // Invoked from a cell button's inline onclick (id + cell id) — looks the action and cell up and
  // runs its handler. Kept off the button element so it survives cellHeaderInner's innerHTML render.
  window._slateRunCellAction = (id, cellId, ev) => {
    const s = (window._slateCellActions || []).find(x => x.id === id);
    if (!s) return;
    const c = ((window.__slateState || window.nbState || {}).cells || []).find(x => x.id === cellId) || { id: cellId };
    try { s.onClick(cellId, c, ev); } catch (e) { console.error('slate cell action failed', e); }
  };

  // Complete Julia keywords — a finished one is a token, not a completion prefix (e.g. `end`).
  const JL_KEYWORDS = new Set(['baremodule', 'begin', 'break', 'catch', 'const', 'continue', 'do',
    'else', 'elseif', 'end', 'export', 'false', 'finally', 'for', 'function', 'global', 'if', 'import',
    'in', 'isa', 'let', 'local', 'macro', 'module', 'mutable', 'primitive', 'quote', 'return', 'struct',
    'true', 'try', 'type', 'using', 'where', 'while', 'abstract']);
  window._JL_KEYWORDS = JL_KEYWORDS;

  // ── completion: live Julia completions via /api/complete (REPLCompletions) ─────
  const _cmType = k => ({ method: 'function', function: 'function', type: 'type', module: 'namespace',
    macro: 'macro', keyword: 'keyword', field: 'property', kwarg: 'property', latex: 'constant' }[k] || 'variable');

  // A method completion's server `text` is the full REPL signature WITH location, e.g.
  //   "diag(B::BitMatrix; k) @ LinearAlgebra ~/…/bitarray.jl:79"
  // We split off the ` @ Module path` tail → a clean signature + the defining module, and turn the
  // arg list into a CM6 snippet (tab-through placeholders) instead of pasting the raw text.
  function parseMethod(text) {
    const at = text.indexOf(' @ ');
    const sig = (at >= 0 ? text.slice(0, at) : text).trim();
    const tail = at >= 0 ? text.slice(at + 3).trim() : '';          // "LinearAlgebra ~/…:79"
    const mod = tail.split(/\s+/)[0] || '';
    const op = sig.indexOf('('), cl = sig.lastIndexOf(')');
    const name = op >= 0 ? sig.slice(0, op) : sig;
    const inner = (op >= 0 && cl > op) ? sig.slice(op + 1, cl) : '';
    return { sig, mod, name, args: _splitArgs(inner) };   // full arg specs (e.g. "A::AbstractMatrix")
  }
  // Split an arg list on top-level `,`/`;` (kwargs), respecting (), [], {} nesting so a type like
  // `Array{Int,2}` isn't torn apart.
  function _splitArgs(s) {
    const out = []; let depth = 0, cur = '';
    for (const ch of s) {
      if ('([{'.includes(ch)) depth++;
      else if (')]}'.includes(ch)) depth--;
      if ((ch === ',' || ch === ';') && depth === 0) { if (cur.trim()) out.push(cur.trim()); cur = ''; }
      else cur += ch;
    }
    if (cur.trim()) out.push(cur.trim());
    return out;
  }

  // Lazy docstring preview shown in CM6's native `.cm-completionInfo` card (restores the old
  // _showHintDoc). Fetches /api/help for the option's base name; methods carry a signature in
  // their label, so strip the arg list first. Returns a DOM node or null (no popup card).
  function docPreview(name) {
    if (!name || !/^[A-Za-z_@]/.test(name)) return null;   // skip operators/keys with no doc
    return async () => {
      try {
        const r = await (await fetch(_apipath('/api/help') + '?name=' + encodeURIComponent(name))).json();
        if (!r || !r.docHtml) return null;
        const dom = document.createElement('div');
        dom.className = 'docmd';
        // markdown_html puts a `\n` between block tags; as text nodes those render as ~16px
        // anonymous line boxes (huge gaps in the small card). Strip ONLY tag-to-tag newlines
        // (keep real inline spaces, which never contain a newline).
        dom.innerHTML = r.docHtml.replace(/>\s*\n\s*</g, '><');
        if (window.typeset) try { window.typeset(dom); } catch (_) {}   // `$…$` in the docstring
        return dom;
      } catch (_) { return null; }
    };
  }

  async function juliaComplete(ctx) {
    const word = ctx.matchBefore(/[A-Za-z_][\w!]*$/);
    const dot = ctx.matchBefore(/\.$/);
    const bs = ctx.matchBefore(/\\[A-Za-z\d^_]*$/);             // LaTeX/emoji: \pi → π
    if (!ctx.explicit && !word && !dot && !bs) return null;
    // A finished keyword is a token, not a prefix — `end` should not open a popup. But AFTER A DOT a
  // keyword is not a keyword, it is the start of a field name, and suppressing there killed
  // completion for every property that begins with one: `.do`→`done`, `.in`→`index`,
  // `.type`→`types`, `.local`, `.const`. Julia completes all of these correctly; the popup just
  // never asked.
  const afterDot = ctx.matchBefore(/\.[A-Za-z_][\w!]*$/);
  if (word && !afterDot && JL_KEYWORDS.has(word.text)) return null;
    const node = syntaxTree(ctx.state).resolveInner(ctx.pos, -1);
    if (!ctx.explicit && /Comment|String|Char/.test(node.name)) return null;
    const code = ctx.state.doc.toString();
    // _byteLen/_apipath/_charFromByte are global `const`s from core.js (NOT window props — classic
    // scripts don't attach const/let to window), so reference them bare via the scope chain.
    const bytePos = _byteLen(code.slice(0, ctx.pos));
    let d;
    try {
      d = await (await fetch(_apipath('/api/complete'), {
        method: 'POST', headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ code, pos: bytePos }),
      })).json();
    } catch (_) { return null; }
    const raw = d.completions || [];
    // In the debugger's editors the names that matter most are the paused FRAME's locals, and the
    // server's completer cannot see them: they belong to a frame, not to the namespace. Offer them
    // first (the boost outranks every server tier), then everything the namespace knows.
    //
    // Matched by PREFIX, not by the one id: the scratchpad was the first of these editors and is
    // not the only one — a breakpoint predicate and a watch expression are written against the
    // same frame and want the same names. Keying on `__dbgscratch` alone left the newer ones
    // completing against the namespace, which silently offers the wrong thing rather than nothing.
    const frame = (ctx.view && String(ctx.view._cellId || '').startsWith('__dbg') &&
                   window.slateDebugNames)
      ? window.slateDebugNames().map((n, i) => ({
          label: n.name, detail: n.type || 'in frame', type: 'variable', boost: 200 - i }))
      : [];
    if (!raw.length && !frame.length) return null;
    // A reply with no completions carries no range, so fall back to the word under the caret.
    const from = raw.length ? _charFromByte(code, d.from) : (word ? word.from : ctx.pos);
    const to = raw.length ? _charFromByte(code, d.to) : ctx.pos;
    const options = raw.map((it, i) => {
      const o = (it && typeof it === 'object') ? it : { text: String(it) };
      const text = o.text != null ? o.text : (o.label != null ? o.label : String(it));
      // The server already ranks (current-cell locals → other-cell notebook vars → library names).
      // CM6 would otherwise re-sort by its own fuzzy score, burying those tiers — so pin each option's
      // `boost` to its server position (descending, floored at -99) to preserve the intended order.
      const boost = Math.max(-99, 99 - i);
      if (o.kind === 'method') {
        // Clean label (no location), module as detail, full arg specs as tab-through snippet fields
        // (e.g. `A::AbstractMatrix`). Braces in parametric types are escaped for the snippet syntax.
        const m = parseMethod(text);
        const esc = s => s.replace(/[{}]/g, '\\$&');                  // \{ \} are the only field escapes
        // Trailing ${} is the final tab-stop: after the last arg, Tab lands the cursor just past
        // the closing paren (CM6 has no implicit end field, so without this the last Tab indents).
        const tmpl = m.name + '(' + m.args.map(a => '${' + esc(a) + '}').join(', ') + ')${}';
        return {
          label: m.sig, detail: m.mod || 'method', type: 'function', info: docPreview(m.name), boost,
          apply: (view, completion, from, to) => {
            // The server range covers just the name; swallow the `(` the user typed AND the `)`
            // that closeBrackets auto-inserted, so the snippet's own `()` isn't doubled.
            let end = to;
            if (view.state.sliceDoc(end, end + 1) === '(') { end++; if (view.state.sliceDoc(end, end + 1) === ')') end++; }
            snippet(tmpl)(view, completion, from, end);
          },
        };
      }
      const opt = { label: text, type: _cmType(o.kind), boost };
      // LaTeX/emoji: a partial query shows the NAME (`\alpha`, filterable) but the server attaches
      // the resolved symbol as `o.apply` → insert the character in ONE step. An exact query already
      // returns the symbol as `text` (no `o.apply`). Show the symbol as the detail (`\alpha  α`);
      // for the exact case the label IS the symbol, so just tag it `tex`.
      if (o.kind === 'latex') { opt.apply = o.apply || text; opt.detail = o.apply || 'tex'; }
      else opt.info = docPreview(text);    // lazy docstring card
      return opt;
    });
    // LaTeX path: the label is the symbol (α), which does NOT fuzzy-match the typed `\alpha`, so
    // CM6 would filter every option out. Disable filtering (the server already narrowed by prefix)
    // and omit `validFor` so each keystroke re-queries the server. Normal completions keep CM6's
    // fuzzy filter + `validFor` (no backslash needed — that span is handled here).
    if (bs) return { from, to, options, filter: false };
    return { from, to, options: frame.concat(options), validFor: /^[\w!]*$/ };
  }

  // Is the cursor inside a fenced code block? Markdown editors have no language tree, so count
  // ``` / ~~~ fence lines before the cursor — an odd count means we're inside code.
  function _inFencedCode(ctx) {
    const before = ctx.state.doc.sliceString(0, ctx.pos);
    return ((before.match(/^[ \t]*(```|~~~)/gm) || []).length % 2) === 1;
  }
  // `[@key]`-citation completion in markdown. The hub searches the notebook's bibliography for the
  // typed prefix (`/api/{id}/bibkeys`), since a library can hold thousands of entries. Triggers
  // right after `[@`; inserts the chosen key before the `]`.
  async function citeComplete(ctx, match) {
    if (!(typeof nbState !== 'undefined' && nbState && nbState.hasBib)) return null;
    const q = ctx.state.doc.sliceString(match.from + 2, ctx.pos);
    let keys = [];
    try {
      const r = await fetch(`/api/${encodeURIComponent(NB_ID)}/bibkeys?q=${encodeURIComponent(q)}`);
      if (r.ok) keys = await r.json();
    } catch (e) { return null; }
    if (ctx.aborted || !keys.length) return null;
    return {
      from: match.from + 2,                              // after the `[@`
      options: keys.map(k => ({ label: k.key, detail: k.label || 'citation', type: 'constant', apply: k.key })),
      filter: false,                                     // the hub already matched and ranked them
    };
  }
  // Markdown editor completion: offer citations on `[@`, delegate to Julia ONLY inside a fenced
  // code block, and otherwise stay quiet — prose must not trigger code completion (the bug a tester
  // hit). Manual (Ctrl/Alt-Space) still completes citations / fenced code, never prose.
  async function markdownComplete(ctx) {
    const cite = ctx.matchBefore(/\[@[\w:.\-]*$/);
    if (cite) return citeComplete(ctx, cite);
    if (_inFencedCode(ctx)) return juliaComplete(ctx);
    return null;
  }

  // CM6's bundle doesn't export moveCompletionSelection, but completionKeymap binds it to the
  // arrows — pull those run fns out so Tab/Shift-Tab can drive the SAME navigation.
  const _compNav = dir => (completionKeymap.find(k => k.key === (dir > 0 ? 'ArrowDown' : 'ArrowUp')) || {}).run;
  const _compDown = _compNav(1), _compUp = _compNav(-1);
  // What Tab does in an OPEN popup, from the `slateCompleteTab` preference (Settings → Editing):
  //   'accept'   — Tab (and Enter) accept the highlighted item. The mainstream IDE convention. DEFAULT.
  //   'navigate' — Tab moves to the next option, Shift-Tab to the previous; only Enter accepts.
  // Read live (per keypress) so the toggle takes effect without a reload.
  const _tabMode = () => (localStorage.getItem('slateCompleteTab') || 'accept');
  // Tab in an OPEN popup accepts or navigates per the pref. With the popup CLOSED, Tab indents when
  // the cursor is in leading whitespace / a selection is active (block indent), else OPENS completion.
  // Enter always accepts + closes (completionKeymap). Returns false to fall through to indentWithTab.
  function tabComplete(v) {
    if (completionStatus(v.state) === 'active')
      return _tabMode() === 'navigate' ? (_compDown ? _compDown(v) : true) : acceptCompletion(v);
    const sel = v.state.selection.main;
    if (!sel.empty) return false;                                   // selection → indent block
    const line = v.state.doc.lineAt(sel.from);
    if (/^\s*$/.test(v.state.sliceDoc(line.from, sel.from))) return false;   // only whitespace before → indent
    return startCompletion(v);
  }
  // Shift-Tab: navigate UP through an open popup (navigate-mode only), else fall through to indentLess.
  function shiftTabComplete(v) {
    if (completionStatus(v.state) === 'active' && _tabMode() === 'navigate') return _compUp ? _compUp(v) : true;
    return false;
  }

  // ── error-line decoration (replaces CM5 addLineClass) ──────────────────────────
  // Three independent line marks: `err` (faint, the call site in the cell that threw), `origin`
  // (brighter, the actual offending line — may be a DIFFERENT cell), and `flash` (transient pulse).
  const setErr = StateEffect.define(), setFlash = StateEffect.define(), setOrigin = StateEffect.define();
  const lineDeco = cls => Decoration.line({ class: cls });
  const mkField = (effect, cls) => StateField.define({
    create: () => Decoration.none,
    update(deco, tr) {
      deco = deco.map(tr.changes);
      for (const e of tr.effects) if (e.is(effect)) {
        deco = (e.value == null) ? Decoration.none
          : Decoration.set([lineDeco(cls).range(tr.state.doc.line(e.value).from)]);
      }
      return deco;
    },
    provide: f => EditorView.decorations.from(f),
  });
  const errField = mkField(setErr, 'cm-errorline');
  const flashField = mkField(setFlash, 'cm-errorline-flash');
  const originField = mkField(setOrigin, 'cm-errorline-origin');
  // The debugger's "you are here" line. A fourth independent mark rather than reusing the error
  // one: a cell can be stopped on a line AND still be showing where it last threw, and those two
  // want to stay distinguishable.
  const setDbg = StateEffect.define();
  const dbgField = mkField(setDbg, 'cm-dbgline');

  // A RANGE mark, not a line one: clicking a record's field points at the expression that produced
  // it, which is usually part of a line rather than all of it. Two marks, because the ask is a
  // flash that then settles — the flash clears itself and the quiet one stays until the next click.
  const setSpan = StateEffect.define(), setSpanFlash = StateEffect.define();
  const mkSpanField = (effect, cls) => StateField.define({
    create: () => Decoration.none,
    update(deco, tr) {
      deco = deco.map(tr.changes);            // survives edits: the mark follows the text it marks
      for (const e of tr.effects) if (e.is(effect)) {
        deco = (e.value == null) ? Decoration.none
          : Decoration.set([Decoration.mark({ class: cls }).range(e.value.from, e.value.to)]);
      }
      return deco;
    },
    provide: f => EditorView.decorations.from(f),
  });
  const spanField = mkSpanField(setSpan, 'cm-recordspan');
  const spanFlashField = mkSpanField(setSpanFlash, 'cm-recordspan-flash');

  // ── Inline data-URI "chit" ────────────────────────────────────────────────────────────────────
  // A pasted/dropped image with no project to attach into lands in the cell source as a HUGE
  // `data:…;base64,<blob>` — thousands of chars that make the cell impossible to edit. Collapse each
  // such blob in the EDITOR into one compact, atomic chip (mime + size). The document text is
  // untouched, so it still renders + exports; the chip selects/deletes as a single unit, and the
  // rest of the cell stays editable. Only genuinely long blobs collapse (a hand-written `data:` stays).
  const _DATA_URI_RE = /data:([\w.+-]+\/[\w.+-]+)?;base64,[A-Za-z0-9+/=]{48,}/g;
  const _fmtChitBytes = n => window.slateBytes(n);
  class DataUriChit extends WidgetType {
    constructor(label) { super(); this.label = label; }
    eq(o) { return o.label === this.label; }
    toDOM() {
      const s = document.createElement('span');
      s.className = 'data-uri-chit';
      s.innerHTML = _ic('image');
      s.appendChild(document.createTextNode(' ' + this.label));
      s.title = 'Inline data URI, collapsed in the editor (it still renders). Select or delete this chip to remove the image.';
      return s;
    }
    ignoreEvent() { return true; }
  }
  const _dataUriDecos = (view) => {
    const ranges = [];
    for (const { from, to } of view.visibleRanges) {
      const text = view.state.doc.sliceString(from, to);
      _DATA_URI_RE.lastIndex = 0;
      let m;
      while ((m = _DATA_URI_RE.exec(text))) {
        const s = from + m.index, e = s + m[0].length;
        const b64 = m[0].slice(m[0].indexOf('base64,') + 7).replace(/=+$/, '');
        const bytes = Math.floor(b64.length * 3 / 4);
        ranges.push(Decoration.replace({ widget: new DataUriChit((m[1] || 'data') + ' · ' + _fmtChitBytes(bytes)) }).range(s, e));
      }
    }
    return Decoration.set(ranges, true);
  };
  const dataUriChit = ViewPlugin.fromClass(class {
    constructor(view) { this.decorations = _dataUriDecos(view); }
    update(u) { if (u.docChanged || u.viewportChanged) this.decorations = _dataUriDecos(u.view); }
  }, {
    decorations: v => v.decorations,
    // Treat each collapsed blob as ATOMIC — the caret can't wander into the base64, and one Backspace
    // removes the whole image rather than nibbling a character at a time.
    provide: p => EditorView.atomicRanges.of(view => view.plugin(p)?.decorations || Decoration.none),
  });

  const _validLine = (view, n) => n >= 1 && n <= view.state.doc.lines;
  window.markErrorLine = (id, line1) => { const v = editors[id]; if (v) v.dispatch({ effects: setErr.of(_validLine(v, line1) ? line1 : null) }); };
  window.clearErrorLine = (id) => { const v = editors[id]; if (v) v.dispatch({ effects: setErr.of(null) }); };
  window.markOriginLine = (id, line1) => { const v = editors[id]; if (v) v.dispatch({ effects: setOrigin.of(_validLine(v, line1) ? line1 : null) }); };
  window.clearOriginLine = (id) => { const v = editors[id]; if (v) v.dispatch({ effects: setOrigin.of(null) }); };
  // Debugger: mark (and scroll to) the line the cell is stopped on. Never focuses the editor —
  // the keys belong to the step controls while a session is running, not to typing.
  window.markDebugLine = (id, line1) => {
    const v = window.ensureEditor ? window.ensureEditor(id) : editors[id];
    if (!v) return;
    if (!_validLine(v, line1)) return v.dispatch({ effects: setDbg.of(null) });
    v.dispatch({ effects: [setDbg.of(line1), EditorView.scrollIntoView(v.state.doc.line(line1).from, { y: 'nearest' })] });
  };
  window.clearDebugLine = (id) => { const v = editors[id]; if (v) v.dispatch({ effects: setDbg.of(null) }); };
  // Flash a source range, then leave it quietly marked. `from`/`to` are JS string offsets, which is
  // what the server sends (it converts from Julia's bytes). Out-of-range is ignored rather than
  // clamped: a stale offset would otherwise mark arbitrary text with confident-looking styling.
  window.flashRange = (id, from, to) => {
    const v = (window.ensureEditor && window.ensureEditor(id)) || editors[id];
    if (!v) return;
    const len = v.state.doc.length;
    if (!(from >= 0 && to > from && to <= len)) return;
    const span = { from, to };
    v.dispatch({ effects: [setSpan.of(span), setSpanFlash.of(span),
                           EditorView.scrollIntoView(from, { y: 'center' })] });
    setTimeout(() => { try { v.dispatch({ effects: setSpanFlash.of(null) }); } catch (_) {} }, 900);
  };
  window.clearRange = id => { const v = editors[id]; if (v) v.dispatch({ effects: [setSpan.of(null), setSpanFlash.of(null)] }); };

  window.flashLine = (id, line1) => {
    const v = editors[id]; if (!v || !_validLine(v, line1)) return;
    const off = v.state.doc.line(line1).from;
    v.dispatch({ selection: { anchor: off }, effects: [setFlash.of(line1), EditorView.scrollIntoView(off, { y: 'center' })] });
    setTimeout(() => { try { v.dispatch({ effects: setFlash.of(null) }); } catch (_) {} }, 1300);  // > the 1.2s flash animation
    v.focus();
  };

  // ── breakpoint gutter ─────────────────────────────────────────────────────────
  // A margin you click to arm a line. Mounted only while the notebook is DEBUGGING — a permanent
  // column on every code cell would change how the whole notebook reads for a feature most
  // sessions never use, and the session is exactly when it earns its width.
  //
  // The editor owns where a breakpoint is DRAWN; it owns nothing about where one IS. A click calls
  // out and paints nothing; the lines come back through `setBreakpointLines` once the server has
  // them, so the dot you see is always a breakpoint that exists on the kernel.
  const bpComp = new Compartment();
  const setBps = StateEffect.define();
  const bpField = StateField.define({
    create: () => [],
    update(lines, tr) {
      for (const e of tr.effects) if (e.is(setBps)) return e.value || [];
      return lines;
    },
  });
  let _bpOn = false;
  let _bpClick = null;   // (cellId, line) — set by the debugger island

  // Filled when the breakpoint is armed, hollow when it is set but disabled. Without the second
  // state a silenced breakpoint is indistinguishable from one that was never set.
  const _bpMarker = cmView && class extends cmView.GutterMarker {
    constructor(off) { super(); this.off = !!off; }
    eq(o) { return o.off === this.off; }
    toDOM() {
      const s = document.createElement('span');
      s.className = this.off ? 'cm-bpdot off' : 'cm-bpdot';
      return s;
    }
  };
  // The field holds `{line, enabled}`. A bare number still means an armed line, so a caller that
  // only knows about line numbers keeps working.
  const _bpAt = (v, list) => {
    const rs = [];
    for (const m of list) {
      const n = typeof m === 'number' ? m : m.line;
      const off = typeof m === 'number' ? false : m.enabled === false;
      if (n >= 1 && n <= v.state.doc.lines) rs.push(new _bpMarker(off).range(v.state.doc.line(n).from));
    }
    return Decoration.set(rs, true);
  };
  // A breakpoint belongs to a line of a cell, so the margin is only for editors showing one. The
  // scratchpad and the predicate editors are built by the same factory and would otherwise get it
  // too, and a click there armed a line of a cell that does not exist.
  const _bpExt = (debuggable = true) => {
    if (!cmView || !_bpOn || !debuggable) return [];
    return [cmView.gutter({
      class: 'cm-bpgutter',
      markers: (v) => _bpAt(v, v.state.field(bpField, false) || []),
      initialSpacer: () => new _bpMarker(false),
      domEventHandlers: {
        mousedown(v, block, ev) {
          ev.preventDefault();
          if (!_bpClick) return true;
          _bpClick(v._cellId || '', v.state.doc.lineAt(block.from).number);
          return true;
        },
      },
    })];
  };
  // Enter/leave debug mode across every open editor at once.
  window.setDebugGutter = (on) => {
    on = !!on;
    if (on === _bpOn) return;
    _bpOn = on;
    for (const v of _allViews()) {
      try { v.dispatch({ effects: bpComp.reconfigure(_bpExt(!v._noBp)) }); } catch (_) {}
    }
  };
  window.onBreakpointClick = (fn) => { _bpClick = fn; };
  window.setBreakpointLines = (id, lines) => {
    const v = editors[id]; if (!v) return;
    try { v.dispatch({ effects: setBps.of((lines || []).slice()) }); } catch (_) {}
  };

  // ── read-only source viewer ───────────────────────────────────────────────────
  // A CodeMirror view for source the user cannot edit: the debugger's frame pane, showing a method
  // that lives on whichever machine the kernel runs on. Built here rather than in the caller so it
  // picks up the notebook's own syntax theme and Julia grammar, and so a theme change reaches it
  // through the same compartments every other editor uses.
  //
  // `firstLine` offsets the gutter: the text is one method, not the file, so its numbers have to
  // read as the file's — the whole point is to be able to say "src/ridge.jl:14" and see line 14.
  // ── Profile heat (profiler.js) ───────────────────────────────────────────────
  // Rows `{line, incl, self, d, g, c}` in DOCUMENT lines: `incl`/`self` are shares of the samples,
  // `d`/`g`/`c` the samples under runtime dispatch, GC and compilation, `j` the static check's
  // findings on the line. A margin shows the share and the marks; the line itself is tinted by it. `hot` outlines lines the flame graph points at.
  const setHeat = StateEffect.define(), setHot = StateEffect.define();
  const heatField = StateField.define({
    create: () => ({ rows: [], hot: [] }),
    update(v, tr) {
      for (const e of tr.effects) {
        if (e.is(setHeat)) v = { rows: e.value || [], hot: v.hot };
        if (e.is(setHot)) v = { rows: v.rows, hot: e.value || [] };
      }
      return v;
    },
  });
  const _heatDeco = (state, v) => {
    const rs = [], n = state.doc.lines, hot = new Set(v.hot);
    const byLine = new Map(v.rows.map(r => [r.line, r]));
    for (const ln of [...new Set([...byLine.keys(), ...hot])].sort((a, b) => a - b)) {
      if (ln < 1 || ln > n) continue;
      const r = byLine.get(ln), x = r ? Math.min(1, Math.pow(r.incl, 0.6)) : 0;
      // A line JET flagged explains itself on hover in the profiler's own card (profiler.js).
      const attributes = { style: '--heat:' + x.toFixed(3) };
      rs.push(Decoration.line({ class: 'cm-heat' + (hot.has(ln) ? ' cm-heathot' : '') + (r && r.j ? ' cm-jet' : ''),
                                attributes }).range(state.doc.line(ln).from));
    }
    return Decoration.set(rs);
  };
  const heatDecoField = StateField.define({
    create: () => Decoration.none,
    update(d, tr) {
      return tr.effects.some(e => e.is(setHeat) || e.is(setHot)) || tr.docChanged
        ? _heatDeco(tr.state, tr.state.field(heatField)) : d;
    },
    provide: f => EditorView.decorations.from(f),
  });
  const _pct = (x) => x >= 0.995 ? '100%' : x >= 0.1 ? Math.round(x * 100) + '%' : x >= 0.001 ? (x * 100).toFixed(1) + '%' : '';
  const _heatMarker = cmView && class extends cmView.GutterMarker {
    constructor(r) { super(); this.r = r; }
    eq(o) { return o.r === this.r; }
    toDOM() {
      const r = this.r, s = document.createElement('span');
      s.className = 'cm-heatm';
      const marks = (r.d > 0 ? '<i class="pfm d" title="runtime dispatch">⤳</i>' : '') +
                    (r.c > 0 ? '<i class="pfm c" title="compilation">⚙</i>' : '') +
                    (r.g > 0 ? '<i class="pfm g" title="garbage collection">♻</i>' : '') +
                    (r.j > 0 ? '<i class="pfm j">◆</i>' : '');
      s.innerHTML = '<b style="width:' + Math.round(Math.min(1, r.incl) * 100) + '%"></b><em>' + _pct(r.incl) + '</em>' + marks;
      return s;
    }
  };
  const _heatGutter = () => cmView ? [cmView.gutter({
    class: 'cm-heatgutter',
    markers: (v) => {
      const rows = v.state.field(heatField).rows, rs = [], n = v.state.doc.lines;
      for (const r of [...rows].sort((a, b) => a.line - b.line))
        if (r.line >= 1 && r.line <= n) rs.push(new _heatMarker(r).range(v.state.doc.line(r.line).from));
      return Decoration.set(rs, true);
    },
    initialSpacer: () => new _heatMarker({ incl: 1, d: 1, c: 1, g: 1 }),
  })] : [];

  window.slateSourceViewer = (parent, opts) => {
    opts = opts || {};
    const cur = curSyntaxTheme();
    let offset = 1;
    const lnComp = new Compartment();
    const _ln = () => (cmView ? [cmView.lineNumbers({ formatNumber: n => String(n + offset - 1) })] : []);
    // A breakpoint margin, on the pane where the code actually IS. The cell editor has one too,
    // but a session opens straight into the workspace now, so this is where you go to arm a line
    // — including inside a method, which no cell editor shows.
    //
    // The document is one method, not the file, so a line here is `n + offset - 1` of the file:
    // the caller is told the FILE's line, which is the only number a breakpoint can be set on.
    const bpGutter = (cmView && opts.onToggleLine) ? [cmView.gutter({
      class: 'cm-bpgutter',
      markers: (v) => _bpAt(v, v.state.field(bpField, false) || []),
      initialSpacer: () => new _bpMarker(false),
      domEventHandlers: {
        mousedown(v, block, ev) {
          ev.preventDefault();
          opts.onToggleLine(v.state.doc.lineAt(block.from).number + offset - 1);
          return true;
        },
      },
    })] : [];
    // Hovering and clicking a line report it as a FILE line, for the profiler's two-way link.
    let _hoverLine = null;
    const lineEvents = (opts.onLineHover || opts.onLineClick) ? [EditorView.domEventHandlers({
      mousemove(ev, v) {
        if (!opts.onLineHover) return false;
        const pos = v.posAtCoords({ x: ev.clientX, y: ev.clientY });
        const ln = pos == null ? null : v.state.doc.lineAt(pos).number + offset - 1;
        if (ln !== _hoverLine) { _hoverLine = ln; opts.onLineHover(ln); }
        return false;
      },
      mouseleave() { if (opts.onLineHover && _hoverLine !== null) { _hoverLine = null; opts.onLineHover(null); } return false; },
      click(ev, v) {
        if (!opts.onLineClick) return false;
        const pos = v.posAtCoords({ x: ev.clientX, y: ev.clientY });
        if (pos != null) opts.onLineClick(v.state.doc.lineAt(pos).number + offset - 1);
        return false;
      },
    })] : [];
    const heat = opts.heat ? [heatField, heatDecoField, ..._heatGutter()] : [];
    const view = new EditorView({
      parent,
      doc: '',
      extensions: [
        EditorView.editable.of(false), EditorState.readOnly.of(true),
        bpField, ...bpGutter, ...heat, lnComp.of(_ln()), dbgField, julia(), ...lineEvents,

        chromeComp.of(chromeFor(cur)), themeComp.of(styleFor(cur)),
        EditorView.lineWrapping,
      ],
    });
    view._isViewer = true;
    _views.add(view);
    return {
      view,
      // Replace the text and re-base the gutter in one transaction, so the numbers can never be
      // briefly right for the previous frame's source.
      setDoc(text, firstLine) {
        offset = Math.max(1, firstLine | 0);
        view.dispatch({
          changes: { from: 0, to: view.state.doc.length, insert: String(text || '') },
          effects: [lnComp.reconfigure(_ln()), setDbg.of(null)],
        });
      },
      // Paint armed lines, as `{line, enabled}` or bare numbers. Lines are FILE numbers (that is
      // how a breakpoint is expressed); the ones outside this method's text simply don't appear.
      setMarks(absLines) {
        view.dispatch({ effects: setBps.of((absLines || []).map(m =>
          typeof m === 'number' ? m - offset + 1 : { line: m.line - offset + 1, enabled: m.enabled })) });
      },
      // `absLine` is a line of the FILE; the document starts at `offset`.
      setLine(absLine) {
        const n = (absLine | 0) - offset + 1;
        if (!_validLine(view, n)) return view.dispatch({ effects: setDbg.of(null) });
        view.dispatch({ effects: [setDbg.of(n), EditorView.scrollIntoView(view.state.doc.line(n).from, { y: 'center' })] });
      },
      // Profile heat, in FILE lines (see `setHeat` above); `[]` clears it.
      setHeat(rows) {
        if (!opts.heat) return;
        view.dispatch({ effects: setHeat.of((rows || []).map(r => Object.assign({}, r, { line: r.line - offset + 1 }))) });
      },
      setHot(absLines) {
        if (!opts.heat) return;
        view.dispatch({ effects: setHot.of((absLines || []).map(n => n - offset + 1)) });
      },
      destroy() { _views.delete(view); view.destroy(); },
    };
  };


  // ── clean accessors the rest of the UI uses ───────────────────────────────────
  // Force a deferred editor to mount NOW (lazy hydration — see notebook.js <Editor>), returning the
  // live view. Used by any path that needs the real editor before idle hydration reaches the cell.
  window.ensureEditor = id => {
    if (editors[id]) return editors[id];
    window.hydrateNow && window.hydrateNow('ed:' + id);          // run its queued mount immediately
    const m = window._editorMount && window._editorMount[id];
    if (!editors[id] && m) m();                                  // belt-and-suspenders if it wasn't queued
    return editors[id] || null;
  };
  // ── Web cell: assemble/split the `@web(...)` skin (JS mirror of Julia `_web_skin`/`_web_sections`) ──
  // A web cell's "source" is the runnable `@web(html"…", css"…", js"…")` skin; the 3-pane editor holds
  // the sections and this reconstructs the skin byte-for-byte the way the engine does, so a save/parse
  // round-trips stably. `webEditors[id] = { panes:{html,css,js}, assemble() }` is registered by the
  // <WebEditor> component; `edText`/`edSetText` route through it so run/save/reconcile see one source.
  window._webSkin = ({ html = '', css = '', js = '' } = {}) => {
    const secs = [];
    if (String(html).trim()) secs.push('html"""\n' + html + '\n"""');
    if (String(css).trim())  secs.push('css"""\n' + css + '\n"""');
    if (String(js).trim())   secs.push('js"""\n' + js + '\n"""');
    if (!secs.length) secs.push('html""""""');
    return '@web(' + secs.join(',\n') + ')';
  };
  window._webSections = (src) => {
    const grab = tag => { const m = new RegExp(tag + '"""([\\s\\S]*?)"""').exec(src || ''); return m ? m[1].replace(/^\n/, '').replace(/\n$/, '') : ''; };
    return { html: grab('html'), css: grab('css'), js: grab('js') };
  };
  // edText falls back to the last server source for a not-yet-mounted (lazy) editor — an unmounted
  // cell has no local edits, so its text IS its source. Keeps save/run/backup correct pre-hydration.
  window.edText = id => {
    const w = window.webEditors && window.webEditors[id];
    if (w) return w.text ? w.text() : w.assemble();
    const v = editors[id]; return v ? v.state.doc.toString() : ((window.srcMap && window.srcMap[id]) || '');
  };
  window.edSetText = (id, s) => {
    const w = window.webEditors && window.webEditors[id];
    if (w) {                                              // external/agent edit → split back into the panes
      // The server's own source becomes the panes' baseline before they change, so they read as
      // unedited; any other text set here (a restore, a replace) is an edit.
      if (w.rebase && s === (window.srcMap || {})[id]) w.rebase(s);
      const p = window._webSections(s);
      for (const k of ['html', 'css', 'js']) {
        const val = p[k] || '';
        if (!w.panes[k] && val.trim() && w.addPane) w.addPane(k, val);   // a section that arrived → mount its pane
        const v = w.panes[k]; if (v) _setDoc(v, val);
      }
      return;
    }
    const v = editors[id]; if (v) _setDoc(v, s);
  };
  // Replace only the span between the common prefix and suffix, so a cursor outside the change
  // stays where it was and one inside it lands at its end.
  function _setDoc(v, s) {
    const cur = v.state.doc.toString();
    if (cur === s) return;
    let a = 0; const n = Math.min(cur.length, s.length);
    while (a < n && cur.charCodeAt(a) === s.charCodeAt(a)) a++;
    let b = 0;
    while (b < n - a && cur.charCodeAt(cur.length - 1 - b) === s.charCodeAt(s.length - 1 - b)) b++;
    v.dispatch({ changes: { from: a, to: cur.length - b, insert: s.slice(a, s.length - b) } });
  }
  // Standalone CM6 editor for the Files tab. Delegates to the full cell factory `mkEditor` so a
  // source file gets the SAME feature set as a cell — Julia autocomplete (server `/api/complete`,
  // which keys off the code + cursor, not a cell id), snippets, comment-toggle (⌘/), bracket
  // match/close, indent-on-input, Tab-completion, ⌘-Space. No `cellId` ⇒ it isn't registered as a
  // cell editor. `opts`: {filename, onSave, onChange}; ⌘S saves (the caller owns persistence).
  // Pick a CM6 section grammar from the file extension. The bundle vendors html/css/js (for web
  // cells); everything else (Julia, .py, .toml, .sh, …) falls through to the default Julia tree —
  // acceptable highlighting, and no regression from the old Julia-for-everything behaviour.
  // The bundle carries four grammars (Julia, HTML, CSS, JS). Map a filename onto the closest one,
  // and fall back to PLAIN text rather than Julia for everything else: `#`-comment languages
  // (Python, shell, TOML, YAML, R, …) read acceptably through the Julia tree — same comment
  // character, same string quoting — but C-family and friends do not, and a wrong highlight is
  // worse than none.
  const _JULIAISH = /\.(jl|py|pyi|r|toml|ya?ml|sh|bash|zsh|fish|ini|cfg|conf|properties|jltxt)$/;
  const _fileLang = fn => {
    const e = (fn || '').toLowerCase();
    if (/\.(css|scss|less)$/.test(e)) return 'css';
    if (/\.(html?|xml|svg|vue)$/.test(e)) return 'html';
    if (/\.(m?js|cjs|jsx|tsx?|json|jsonl|ndjson)$/.test(e)) return 'js';
    if (_JULIAISH.test(e) || !/\.[^./\\]+$/.test(e)) return undefined;   // Julia tree (extensionless too)
    return 'plain';
  };
  // What kind of reference a dropped/pasted file should become, by editor context — or null when the
  // editor isn't an embeddable notebook cell (a Files-tab file editor has `filename`; we don't embed
  // there). Markdown cell → markdown image; a web-cell pane → its language (<img>/url()/string);
  // a plain code cell → Julia `@asset`. Drives `window.slateEmbedFiles` (files.js).
  const _embedSyntax = opts => {
    if (opts.filename) return null;                              // Files-tab file editor, not a cell
    if (opts.markdown) return 'markdown';
    if (opts.lang === 'html' || opts.lang === 'css' || opts.lang === 'js') return opts.lang;
    if (opts.cellId) return 'julia';                            // a plain code cell
    return null;
  };
  // A whole-file editor (the Files panel) — unlike a cell, it's a document you scroll and navigate,
  // so it gets what a cell only gets on request: an active-line highlight and CM6's own
  // find/replace panel (⌘F / ⌘⌥F, ⌘G to step), scoped to the one file rather than the notebook.
  // Its line numbers come from the shared `gutterComp` (forced on by `opts.file`), so the two
  // never stack into a double gutter when the notebook-wide toggle is also on.
  const _fileExtras = () => {
    const ex = [];
    if (cmView) ex.push(cmView.highlightActiveLine());
    // No `highlightSelectionMatches` here: `matchHiComp` (in `mkEditor`) already gives this editor
    // the matching-word highlight and respects the Settings toggle. Adding it again mounted the
    // plugin twice and, once the setting existed, kept it on in the Files tab after it was turned
    // off everywhere else. The search PANEL's own `.cm-searchMatch` is a different thing and stays.
    if (cmSearch) ex.push(cmSearch.search({ top: true }), keymap.of(cmSearch.searchKeymap));
    ex.push(EditorView.theme({
      '.cm-gutters': { background: 'transparent', border: 'none', opacity: '.55' },
      '.cm-panels': { background: 'var(--bg2)', color: 'var(--text)' },
      '.cm-panels.cm-panels-top': { borderBottom: '1px solid var(--border)' },
      '.cm-textfield': { background: 'var(--bg3)', color: 'var(--text)', border: '1px solid var(--border)' },
      '.cm-button': { background: 'var(--bg3)', color: 'var(--text)', border: '1px solid var(--border)', backgroundImage: 'none' },
    }));
    return ex;
  };
  window.mkFileEditor = (parent, text, opts = {}) => {
    const md = /\.(md|markdown|qmd)$/i.test(opts.filename || '');
    const view = mkEditor(parent, {
      doc: text,
      markdown: md,
      file: true,
      lang: md ? undefined : _fileLang(opts.filename),
      extra: _fileExtras(),
      keys: opts.onSave ? [{ key: 'Mod-s', run: () => { opts.onSave(); return true; } }] : [],
      onDoc: () => { if (opts.onChange) opts.onChange(); },
    });
    // The same save, reachable WITHOUT the keybinding. A whole-file editor has no `cellId`, so the
    // alternative keymaps' "apply this buffer" verbs (`:w` / `:wq` / `:x` under vim, `C-x C-s` under
    // emacs) had nothing to resolve and silently did nothing here — leaving ⌘S as the only way to
    // save a file, which is exactly the key a vim or emacs user is not reaching for.
    view._onSave = opts.onSave || null;
    // Restore where this file was last left (cursor + scroll), clamped to the current document —
    // the file may have changed on disk since.
    const st = opts.state;
    if (st && st.anchor != null) {
      const max = view.state.doc.length;
      const anchor = Math.min(Math.max(0, st.anchor | 0), max);
      const head = Math.min(Math.max(0, (st.head == null ? anchor : st.head) | 0), max);
      try {
        view.dispatch({ selection: { anchor, head }, scrollIntoView: !st.scrollTop });
        if (st.scrollTop) requestAnimationFrame(() => { try { view.scrollDOM.scrollTop = st.scrollTop; } catch (_) {} });
      } catch (_) {}
    }
    return view;
  };
  // Where a Files-tab editor is currently parked, for `opts.state` on the next open.
  window.fileEditorState = view => {
    if (!view) return null;
    const s = view.state.selection.main;
    return { anchor: s.anchor, head: s.head, scrollTop: (view.scrollDOM || {}).scrollTop || 0 };
  };
  window.edFocus = id => { const v = window.ensureEditor(id); if (v) v.focus(); };
  window.edInsert = (id, text) => { const v = editors[id]; if (!v) return; v.dispatch(v.state.replaceSelection(text)); v.focus(); };

  // ── ⌘-click go-to-definition ────────────────────────────────────────────────────
  // Find the cell that defines top-level `name` — nearest PRIOR definer (the reactive last-writer),
  // else nearest forward — and jump to its defining line. Cell-granular & name-based: resolves
  // notebook globals/functions, not locals inside a function body. Returns true if it navigated.
  window.gotoDef = function (name, fromCellId) {
    const cells = (typeof nbState !== 'undefined' && nbState && nbState.cells) || [];
    if (!cells.length) return false;
    const idx = cells.findIndex(c => c.id === fromCellId);
    const has = c => kindInfo(c.kind).dependency_graph && Array.isArray(c.defs) && c.defs.includes(name);
    let tgt = null;
    for (let i = (idx < 0 ? cells.length - 1 : idx); i >= 0; i--) if (has(cells[i])) { tgt = cells[i]; break; }
    if (!tgt) for (let i = (idx < 0 ? 0 : idx + 1); i < cells.length; i++) if (has(cells[i])) { tgt = cells[i]; break; }
    if (!tgt || typeof jumpToCellLine !== 'function') return false;
    jumpToCellLine(tgt.id, _defLine(tgt.source || '', name));
    return true;
  };
  // Best-effort line of the definition within a cell's source: a keyword def (function/struct/…),
  // an assignment, a short-form function, or `@bind name`; else first mention; else line 1.
  function _defLine(src, name) {
    const e = name.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
    const t = '(?![A-Za-z0-9_!])';   // identifier-end (Julia names may end in `!`, so `\b` won't do)
    const pats = [
      new RegExp('^\\s*(?:function|macro|const|global|local|mutable\\s+struct|struct|abstract\\s+type|primitive\\s+type)\\s+@?' + e + t),
      new RegExp('^\\s*@?' + e + t + '\\s*(?:::[^=\\n]*)?=(?!=)'),   // assignment (incl. typed), not ==
      new RegExp('^\\s*' + e + '\\s*\\('),                          // short-form function def
      new RegExp('^\\s*@bind\\s+' + e + t),
    ];
    const any = new RegExp('(?<![A-Za-z0-9_])' + e + t);
    const lines = src.split('\n');
    let fb = 0;
    for (let i = 0; i < lines.length; i++) {
      if (pats.some(p => p.test(lines[i]))) return i + 1;
      if (!fb && any.test(lines[i])) fb = i + 1;
    }
    return fb || 1;
  }
  // ⌘ held → link cursor over editors, signalling click-to-navigate is live.
  addEventListener('keydown', e => { if (e.key === 'Meta') document.body.classList.add('modkey'); });
  addEventListener('keyup',   e => { if (e.key === 'Meta') document.body.classList.remove('modkey'); });
  addEventListener('blur',    () => document.body.classList.remove('modkey'));

  // ── Undo through history ─────────────────────────────────────────────────────────
  // Once a cell editor's OWN undo stack is exhausted, ⌘Z keeps going — stepping back
  // through the durable snapshots of THIS cell's source (from the time machine), never
  // touching any other cell. ⌘⇧Z steps forward. The cell header flashes the age of the
  // version you land on. Typing anything commits to that version and leaves the mode (the
  // typed text becomes a fresh branch point, exactly like normal editing). Per-cell state:
  //   cellId → { versions:[{seq,ts,label,source}] (newest-first), idx, loading, applying }
  // idx 0 == the live/committed source (no badge); larger idx == older snapshots.
  const _hu = {};
  // Find the cell header's history badge, creating it (just after the cell-id span) if absent.
  function _huEnsureBadge(head) {
    let b = head.querySelector('.histago');
    if (!b) {
      b = document.createElement('span'); b.className = 'histago';
      const cid = head.querySelector('.cid');
      cid ? cid.insertAdjacentElement('afterend', b) : head.appendChild(b);
    }
    return b;
  }
  function _huBadge(cellId, ts, label, atOldest) {
    const cell = document.getElementById('cell-' + cellId); if (!cell) return null;
    const head = cell.querySelector('.cellhead'); if (!head) return null;
    const b = _huEnsureBadge(head);
    const st = _hu[cellId]; if (st && st._nowTimer) { clearTimeout(st._nowTimer); st._nowTimer = null; }
    b.className = 'histago' + (atOldest ? ' oldest' : '');
    b.textContent = '↶ ' + (window._reltime ? window._reltime(ts) : '') + (atOldest ? ' · oldest' : '');
    b.title = atOldest ? 'beginning of this cell’s history — nothing older'
                       : (label ? ('restored to: ' + label) : '');
    return b;
  }
  // Redone all the way forward → briefly confirm we're back on the live version, then clear.
  function _huNowFlash(cellId) {
    const st = _hu[cellId]; if (st && st._nowTimer) { clearTimeout(st._nowTimer); st._nowTimer = null; }
    const cell = document.getElementById('cell-' + cellId); if (!cell) return;
    const head = cell.querySelector('.cellhead'); if (!head) return;
    const b = _huEnsureBadge(head);
    b.className = 'histago now pulse';
    b.textContent = '⭢ now · current';
    b.title = 'back to the current version';
    if (st) st._nowTimer = setTimeout(() => _huClearBadge(cellId), 1100);
  }
  // Already at the oldest snapshot and ⌘Z again → re-pulse the pill so it's clear there's no more.
  function _huPulseOldest(cellId) {
    const st = _hu[cellId]; if (!st || !st.versions || !st.versions.length) return;
    const v = st.versions[st.versions.length - 1];
    const b = _huBadge(cellId, v.ts, v.label, true); if (!b) return;
    b.classList.remove('pulse'); void b.offsetWidth; b.classList.add('pulse');   // restart the animation
  }
  function _huClearBadge(cellId) {
    const cell = document.getElementById('cell-' + cellId); if (!cell) return;
    const b = cell.querySelector('.cellhead .histago'); if (b) b.remove();
  }
  function _huApply(view, cellId, idx) {
    const st = _hu[cellId]; if (!st || !st.versions || !st.versions.length) return false;
    idx = Math.max(0, Math.min(idx, st.versions.length - 1));
    if (idx === st.idx && idx !== 0) return true;    // already at the oldest — consume, no fall-through
    st.idx = idx;
    const v = st.versions[idx];
    st.applying = true;
    view.dispatch({
      changes: { from: 0, to: view.state.doc.length, insert: v.source },
      selection: { anchor: Math.min(view.state.selection.main.anchor, v.source.length) },
      scrollIntoView: true,
      // Keep the step OUT of CodeMirror's own undo history — otherwise it re-arms undoDepth and the
      // next ⌘Z would undo this replacement (a "redo") instead of stepping to an older snapshot.
      annotations: Transaction.addToHistory.of(false),
    });
    st.applying = false;
    idx === 0 ? _huNowFlash(cellId) : _huBadge(cellId, v.ts, v.label, idx === st.versions.length - 1);
    return true;
  }
  // ⌘Z when the editor's own undo is spent → one snapshot older. true = consumed.
  function huUndo(view, cellId) {
    if (!cellId) return false;
    let st = _hu[cellId];
    if (!st) {                                       // first step: fetch this cell's timeline, then apply
      st = _hu[cellId] = { versions: null, idx: 0, loading: true, applying: false };
      (async () => {
        let vs = [];
        try { const r = await window.api('GET', '/api/cell-history/' + encodeURIComponent(cellId)); vs = (r && r.versions) || []; } catch (e) {}
        st.versions = vs; st.loading = false;
        if (vs.length > 1) _huApply(view, cellId, 1);
      })();
      return true;
    }
    if (st.loading) return true;
    if (!st.versions || st.versions.length <= 1) return false;
    const next = Math.min(st.idx + 1, st.versions.length - 1);
    if (next === st.idx) { _huPulseOldest(cellId); return true; }   // already at the beginning of history
    return _huApply(view, cellId, next);
  }
  // ⌘⇧Z while stepped into history → one snapshot newer; at the live version, fall through
  // to the editor's normal redo.
  function huRedo(view, cellId) {
    const st = _hu[cellId];
    if (!st || !st.versions) return false;
    if (st.idx <= 0) { _huNowFlash(cellId); return true; }   // already at the current version
    return _huApply(view, cellId, st.idx - 1);
  }
  // A user edit (not one of our applies) branches off the shown version: leave history mode
  // and drop the cached timeline so the next ⌘Z re-fetches (this edit becomes a new version
  // once saved).
  function huUserEdit(cellId) {
    const st = _hu[cellId]; if (!st || st.applying) return;
    if (st._nowTimer) clearTimeout(st._nowTimer);
    if (st.idx !== 0 || st.versions) { _huClearBadge(cellId); }
    delete _hu[cellId];
  }

  // ── editor factory ─────────────────────────────────────────────────────────────
  function mkEditor(parent, opts) {
    opts = opts || {};
    // Chrome applies to every editor (code + markdown) so the panel reads coherently; tokens only
    // matter for code, but the compartment is harmless on a markdown editor (no Julia tree).
    const cur = curSyntaxTheme();
    const themed = [chromeComp.of(chromeFor(cur)), themeComp.of(styleFor(cur))];
    // `opts.lang` names a web-cell section grammar ('html'/'css'/'js'); default is Julia (markdown gets
    // no language tree, just the theme). The web section grammars carry their own native completion
    // (HTML tags/attrs, CSS props, JS), so those panes use plain `autocompletion()` instead of the
    // Julia/markdown override below.
    // The JS pane uses `jsEmbed` (highlights html`…`/css`…` template literals); html/css use their
    // own grammar. Completion: the JS pane completes in-scope locals + real page globals (document.,
    // Slate., root., Math.…); html/css use their grammar's native completion (tags/attrs, properties).
    // `lang:'plain'` = no grammar at all (theme chrome only). Used by the Files-tab editor for
    // languages the bundle has no parser for — running C/Rust/SQL through the Julia tree mis-colours
    // `//` comments and string literals, which is worse than no highlighting.
    const plainLang = !opts.markdown && opts.lang === 'plain';
    const webLang = !opts.markdown && !plainLang && ({ html: htmlLang, css: cssLang, js: jsEmbed }[opts.lang]);
    const lang = (opts.markdown || plainLang) ? themed : webLang ? [webLang(), ...themed] : [julia(), ...themed];
    // Kept as a BUILDER, not a built extension: the Settings delay slider reconfigures this
    // compartment later, and it has to rebuild the source this editor actually wants. Rebuilding
    // them all from `_acompExt` instead handed an HTML or CSS pane the Julia source and silently
    // replaced its tag and property completion.
    const mkAcomp = plainLang ? () => [] : !webLang ? () => _acompExt(!!opts.markdown)
      : opts.lang === 'js'
        ? () => autocompletion({ icons: true, activateOnTypingDelay: _completeDelay(),
            override: [localCompletionSource, scopeCompletionSource(globalThis)] })
        : () => autocompletion({ icons: true, activateOnTypingDelay: _completeDelay() });
    // Cell-level keys (⇧⏎ apply, ⌘⇧⏎ run-and-add) all APPLY the cell and move on, so an open
    // completion popup has outlived its question — it used to stay up over the result. Dismissed here
    // rather than in each caller's binding: this is the one place every cell key passes through, and
    // none of them wants the list left behind. `pending` counts too (a query still in flight would pop
    // a list open after the cell had already run).
    //
    // A caller names the COMMAND (`cmd: 'cell.run'`) and supplies what applying means for its kind of
    // editor — run the cell, commit a source overlay, run the scratchpad — and the chord comes from the
    // keymap. The three used to hardcode 'Shift-Enter', which is why ⇧⏎ was the one Slate shortcut the
    // Keyboard panel could not reach. `key` is still honoured for a binding with no command behind it.
    const _mkCellKeys = () => {
      const out = [];
      for (const k of opts.keys || []) {
        const run = v => {
          if (v && completionStatus(v.state) !== null) {
            try { cmAutocomplete.closeCompletion(v); } catch (_) {}
          }
          k.run(); return true;
        };
        const chords = k.cmd && window.slateKeymap ? window.slateKeymap.chordsFor(k.cmd)
                     : k.key ? [k.key] : [];
        for (const key of chords) out.push({ key, run });
      }
      return out.length ? keymap.of(out) : [];
    };
    const _edctx = { markdown: !!opts.markdown, cellId: opts.cellId, lang: opts.lang };   // for registered editor extensions
    // Web-cell panes (HTML/CSS/JS) indent 2 spaces — the web convention — vs Julia's 4. Drives
    // auto-indent (Enter / indentOnInput) and Tab; the language's indent service reads `indentUnit`.
    const _indent = webLang ? '  ' : '    ';
    const view = new EditorView({
      parent,
      doc: opts.doc || '',
      extensions: [
        history(), drawSelection(), bracketMatching(), closeBrackets(), indentOnInput(),
        // The completion popup is parented on <body>, not inside the editor. A cell clips to its
        // rounded corners with `overflow:hidden` (notebook.css `.cell`), and a tooltip rendered
        // inside the editor DOM inherits that clip — CM6 detects an overflow ancestor and
        // repositions, but Safari does not end up with a visible popup. Outside the cell there is
        // nothing to clip it. The `.cm-tooltip` rules are global and the theme variables sit on
        // `:root`, so the popup still themes correctly from here.
        tooltips({ parent: document.body }),
        indentUnit.of(_indent), EditorState.tabSize.of(webLang ? 2 : 4), errField, originField, flashField, dbgField,
        spanField, spanFlashField,
        // Breakpoint gutter. Built from the CURRENT mode, so a cell mounted mid-session (lazy
        // hydration, or one you just added) comes up with the margin the others already have.
        bpField, bpComp.of(_bpExt(!opts.noBreakpoints)),
        matchField,                      // notebook-wide search highlights (painted by search.js)
        wrapComp.of(_wrapExt(!!opts.markdown)),
        ..._multiCursor,
        matchHiComp.of(_matchHiExt()),   // tint the selection's other occurrences (Settings; live)
        // Line numbers, indent guides and folding, off unless turned on in Settings and each
        // live-reconfigurable through its own compartment.
        gutterComp.of(_gutterExt(!!opts.file)), guideComp.of(_guideExt()),
        foldComp.of(_foldExt(!!opts.markdown)),
        ...lang,
        // Web panes: inline syntax-error diagnostics (a red underline) as you type, so a typo like
        // `for x of …` is caught at author time instead of a cryptic runtime console error. No lint
        // GUTTER — it would reserve a left column the other (gutterless) Slate editors don't have.
        ...(webLang ? [syntaxErrorLinter] : []),
        dataUriChit,   // collapse inline base64 data-URIs into a compact atomic chip (keeps the cell editable)
        // Markdown editors complete citations + fenced code only (never prose); code cells get Julia.
        // Don't pop the completion list WHILE typing — only after a brief pause — so it stops
        // flickering on/off mid-word (and Tab-to-indent can't accidentally land on a just-opened
        // popup). Manual triggers (Tab / Ctrl-Space / Alt-Space) are immediate regardless. Tunable
        // via window.slateCompleteDelay (a settings hook); default 500ms.
        acompComp.of(mkAcomp()),
        // Registered editor extensions (e.g. inline-math rendering), in a compartment so a
        // later registration can reconfigure this open editor. Before the keymap below so a
        // returned keymap out-precedences the defaults.
        _editorExtComp.of(_buildEditorExts(_edctx)),
        // Modal editing + the Escape ladder that arbitrates between vim's modes and the cell's.
        // Both are inert when the keymap setting is `default`.
        _escapeLadder,
        keymapModeComp.of(_keymapExt(_keymapMode())),
        // Per-editor extras (the Files-tab editor's gutters + find/replace). Ahead of the keymap
        // below so an extra's bindings — ⌘F, ⌘G — take precedence over the defaults.
        ...(opts.extra || []),
        // This editor's own "apply" keys, and then Slate's in-editor bindings — both from the keymap
        // (keymap.js) rather than written out here, so they are rebindable in Settings → Keyboard and
        // cannot disagree with the same command's chord outside the editor. Both in Compartments, so a
        // rebind reaches editors that are already open.
        cellKeysComp.of(_mkCellKeys()),
        slateKeysComp.of(_slateKeysExt()),
        keymap.of([
          // Escape is handled by `_escapeLadder` above, not here: it has to out-rank vim's key
          // interception as well as this keymap, and only a Prec.highest handler does. It defers to
          // an ACTIVE completion (a list actually on screen) but not to a merely PENDING one —
          // CM6's own closeCompletion answers yes to pending, which swallowed an Escape typed
          // inside the activate-on-typing delay and made you press it twice.
          ...completionKeymap,                  // popup nav/close, once there IS a popup
          // Tab in an OPEN popup accepts or navigates down, per the `slateCompleteTab` setting
          // (default: accept — see `_tabMode`). Closed, it opens the popup when a word/`\`/`.` precedes
          // the cursor, else indents. Enter always accepts + closes. Shift-Tab navigates up / indents
          // less. Tab is not in the keymap panel: it is the editor's most overloaded key and its
          // behaviour is a SETTING (Tab in autocomplete), not a binding.
          { key: 'Tab', run: tabComplete }, { key: 'Shift-Tab', run: shiftTabComplete },
          // ⌘Z / ⌘⇧Z: while the editor's own undo stack has depth, use it; once it's spent,
          // keep undoing back through THIS cell's durable snapshots (returns false only when
          // there's local history to spend, so CM's own undo then runs).
          { key: 'Mod-z', run: (v) => (undoDepth(v.state) > 0 ? false : huUndo(v, opts.cellId)) },
          { key: 'Mod-Shift-z', run: (v) => (redoDepth(v.state) > 0 ? false : huRedo(v, opts.cellId)) },
          indentWithTab, ...closeBracketsKeymap, ...defaultKeymap, ...historyKeymap,
        ]),
        EditorView.domEventHandlers({
          // ⌘-click an identifier → jump to the cell that defines it (else fall through to normal click).
          mousedown(event, view) {
            if (!event.metaKey || opts.markdown) return false;
            const pos = view.posAtCoords({ x: event.clientX, y: event.clientY });
            if (pos == null) return false;
            const w = view.state.wordAt(pos);
            if (!w) return false;
            let name = view.state.doc.sliceString(w.from, w.to);
            if (view.state.doc.sliceString(w.to, w.to + 1) === '!') name += '!';   // Julia bang functions
            if (!/^[A-Za-z_]/.test(name)) return false;
            if (window.gotoDef && window.gotoDef(name, opts.cellId)) { event.preventDefault(); return true; }
            return false;
          },
          // Drop a media file onto a cell editor → attach-or-inline it and insert a context-appropriate
          // reference at the drop point (`window.slateEmbedFiles`, files.js): a markdown image, a web
          // pane's <img>/url()/string, or a Julia `@asset`. Shift forces attach, Alt forces inline
          // (default = a size threshold; a Julia cell always attaches). A Files-tab file drop falls through.
          drop(event, view) {
            const files = event.dataTransfer && event.dataTransfer.files;
            const syntax = _embedSyntax(opts);
            if (!syntax || !window.slateEmbedFiles || !files || !files.length) return false;
            event.preventDefault(); event.stopPropagation();
            const pos = view.posAtCoords({ x: event.clientX, y: event.clientY });
            window.slateEmbedFiles(files, { view, cellId: opts.cellId, pos, syntax,
              force: event.shiftKey ? 'attach' : event.altKey ? 'inline' : '' });
            return true;
          },
          // Paste an image/file from the clipboard (e.g. a screenshot) → same embed path. A normal text
          // paste (clipboard also carries text) falls through to CM6's default handling.
          paste(event, view) {
            const cd = event.clipboardData, files = cd && cd.files;
            const syntax = _embedSyntax(opts);
            if (!syntax || !window.slateEmbedFiles || !files || !files.length) return false;
            if (cd.getData && cd.getData('text/plain')) return false;
            event.preventDefault();
            window.slateEmbedFiles(files, { view, cellId: opts.cellId,
              pos: view.state.selection.main.head, syntax, force: '' });
            return true;
          },
        }),
        EditorView.updateListener.of(u => {
          // A history-undo STEP is provisional + editor-local: don't branch-reset it and don't
          // autosave it. Only a genuine user edit branches off the stepped-to snapshot and saves.
          const _stepping = opts.cellId && _hu[opts.cellId] && _hu[opts.cellId].applying;
          if (u.docChanged && opts.cellId && !_stepping) huUserEdit(opts.cellId);
          if (u.docChanged && !_stepping && opts.onDoc) opts.onDoc(u.state.doc.toString());
          if (u.focusChanged && opts.onFocus && u.view.hasFocus) opts.onFocus();
          if (u.focusChanged && opts.onBlur && !u.view.hasFocus) opts.onBlur();
        }),
        EditorView.theme({
          '&': { fontFamily: "'Cascadia Code','Fira Code',monospace", fontSize: '0.86rem', background: 'transparent' },
          '.cm-content': { padding: '6px 0', caretColor: 'var(--text)' },
          '.cm-cursor': { borderLeftColor: 'var(--text)' },
          '&.cm-focused': { outline: 'none' },
          '.cm-line': { padding: '0 4px' },
          // `.cm-selectionMatch` is NOT styled here — it moved into `matchHiComp` so the Settings
          // colour can be reconfigured live. A rule here would sit at the same precedence and race it.
          // A folded block's placeholder — CM6's default is a boxed "…"; this keeps it quiet.
          '.cm-foldPlaceholder': { background: 'var(--ovl)', border: '1px solid var(--border)',
                                   color: 'var(--dim)', borderRadius: '3px', padding: '0 4px', margin: '0 2px' },
          // Notebook-wide search matches: every hit tinted, the current one boxed.
          '.cm-nbmatch': { background: 'rgba(255,215,0,.22)', borderRadius: '2px' },
          '.cm-nbmatch-active': { background: 'rgba(255,215,0,.45)', outline: '1px solid var(--gold)' },
        }, { dark: true }),
      ],
    });
    view._wrapMd = !!opts.markdown;   // markdown views stay wrapped when the code-wrap toggle flips
    view._isFile = !!opts.file;       // whole-file editors keep line numbers whatever the toggle says
    view._isMd = !!opts.markdown;     // markdown cells have no grammar, so nothing to fold
    view._cellId = opts.cellId || ''; // a breakpoint-gutter click has to say WHICH cell's line
    view._noBp = !!opts.noBreakpoints; // scratchpads and predicate editors show no cell's source
    view._mkAcomp = mkAcomp;          // rebuilds THIS editor's completion source on a settings change
    view._mkCellKeys = _mkCellKeys;   // rebuilds THIS editor's apply keys when the keymap changes
    view._edctx = _edctx;             // ctx for reconfiguring registered editor extensions
    // Join the live set (see `_allViews`) and leave it on destroy, whoever destroys it — a pane
    // removed from a web cell, a cell unmounted, a file editor closed.
    _views.add(view);
    const _destroy = view.destroy.bind(view);
    view.destroy = () => { _views.delete(view); _destroy(); };
    if (opts.cellId) window.editors[opts.cellId] = view;
    return view;
  }
  window.mkEditor = mkEditor;
})();
