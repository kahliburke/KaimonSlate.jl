// Preact notebook view — Phase 2+3 of the migration. Owns #nb and diffs cells by id, so
// CodeMirror editors and live figures SURVIVE structural ops (add/move/delete/rename) instead
// of being wiped and rebuilt on every renderAll. The signals store (store.js) is the source;
// the per-cell HTML and the imperative output processors are reused from the classic scripts
// via window.* (see the expose block at the end of view.js). One single render path.
//
// The top-level render is driven by an explicit `effect()` reading the store signals and
// passing them as props — robust regardless of component auto-subscription, and Preact still
// diffs the keyed <Cell>/<Editor> children so editors are preserved across re-renders.
import { html, render } from 'htm/preact';
import { Component } from 'preact';
import { useRef, useEffect, useState } from 'preact/hooks';
import { effect, signal } from '@preact/signals';
import { cells as cellsSignal, selected as selectedSignal, selectedSet as selectedSetSignal, liveStates as liveSignal, focus as focusSignal, editing as editingSignal, localDirty as dirtySignal, runQueue as runQueueSignal, isDirty, srcEq, clearEdited } from './store.js';
import { DebugStrip } from './debugger.js';

const raw = s => ({ __html: s || '' });
const _reduceMotion = !!(window.matchMedia && window.matchMedia('(prefers-reduced-motion: reduce)').matches);

// Let extension seams re-render the cell headers after they register post-hydration (e.g.
// slateRegisterCellAction adding a toolbar button once the bundle + extension scripts have loaded).
// Nudge the state signal — the render effect reads the `cells` COMPUTED, which dedups on Object.is, so
// a shallow `{...nbState}` (same `.cells` array) wouldn't notify.
//
// Each CELL is copied too, not just the array: <MemoCell> skips a cell whose object is identical, so
// a fresh array of the same objects would notify the top-level render and then change nothing. The
// payload is unchanged — the point is the new identity, which is what makes cellHeaderInner re-run.
window._slateRefreshCells = () => {
  try {
    const s = window.slateStore;
    if (s && s.nbState && s.nbState.value) {
      const st = s.nbState.value;
      s.nbState.value = { ...st, cells: Array.isArray(st.cells) ? st.cells.map(c => ({ ...c })) : st.cells };
    }
  } catch (e) {}
};

// Dep-focus: the SET of cell ids in `id`'s dependency CHAIN — itself, its transitive precursors
// (deps), and its transitive dependents — so focusing on a cell shows just that flow. Returns a
// Set, or `null` when nothing is focused (→ every cell visible). All cells stay mounted either
// way; cells outside the cone are animated collapsed (see <Cell>), so editors/figures survive.
function _coneIds(cells, id) {
  if (!id) return null;
  const byId = {}; cells.forEach(c => (byId[c.id] = c));
  if (!byId[id]) return null;
  const cone = new Set([id]);
  const up = x => (byId[x]?.deps || []).forEach(d => { if (!cone.has(d)) { cone.add(d); up(d); } });
  up(id);                                            // upstream precursors
  // downstream dependents: reachability from `id` ONLY (seeding from the whole cone would pull
  // in siblings that merely share a precursor like `setup`).
  const down = new Set();
  let changed = true;
  while (changed) {
    changed = false;
    for (const c of cells) {
      if (down.has(c.id) || c.id === id) continue;
      if ((c.deps || []).some(d => d === id || down.has(d))) { down.add(c.id); changed = true; }
    }
  }
  down.forEach(x => cone.add(x));
  return cone;
}

// Smoothly collapse a cell out of the flow (focus dropped it from the cone) or expand it back,
// by animating max-height/opacity/margin. max-height is set to the MEASURED pixel height first
// (not a guessed large value), so there's no "wait then snap" — neighbours flow as it shrinks.
function _animateCollapse(el, collapse) {
  const T = 'max-height .26s ease, opacity .18s ease, margin .26s ease, border-top-width .26s, border-bottom-width .26s';
  if (_reduceMotion) {                               // honour the OS setting: no tween, just the end state
    el.style.maxHeight = collapse ? '0px' : '';
    el.style.opacity = collapse ? '0' : '';
    el.style.marginTop = el.style.marginBottom = collapse ? '0px' : '';
    el.style.borderTopWidth = el.style.borderBottomWidth = collapse ? '0px' : '';
    return;
  }
  if (collapse) {
    el.style.maxHeight = el.scrollHeight + 'px';     // start from the real height
    el.getBoundingClientRect();                      // force reflow so the next change transitions
    el.style.transition = T;
    el.style.maxHeight = '0px'; el.style.opacity = '0';
    el.style.marginTop = '0px'; el.style.marginBottom = '0px';
    el.style.borderTopWidth = '0px'; el.style.borderBottomWidth = '0px';
  } else {
    el.style.maxHeight = 'none';                      // measure natural height
    const full = el.scrollHeight;
    el.style.maxHeight = '0px';
    el.getBoundingClientRect();                       // reflow at collapsed size
    el.style.transition = T;
    el.style.maxHeight = full + 'px'; el.style.opacity = '1';
    el.style.marginTop = '14px'; el.style.marginBottom = '14px';   // back to the .cell CSS value
    el.style.borderTopWidth = '1px'; el.style.borderBottomWidth = '1px';
    const done = e => {                               // wait for max-height (the longest) before cleanup
      if (e.target !== el || e.propertyName !== 'max-height') return;
      el.removeEventListener('transitionend', done);
      el.style.maxHeight = el.style.transition = el.style.marginTop = el.style.marginBottom = el.style.borderTopWidth = el.style.borderBottomWidth = '';
    };
    el.addEventListener('transitionend', done);
  }
}

// <Editor>: a CodeMirror created into a host div and preserved. To keep a large notebook from
// freezing on load (each CM6 mount costs ~tens of ms), the real editor is mounted LAZILY — a cheap
// static <pre> placeholder shows the code immediately, and the EditorView is created when the cell
// nears the viewport (IntersectionObserver), when something needs it (ensureEditor), or during idle
// background hydration (hydrateSoon) — whichever comes first. The placeholder is plain DOM appended
// in the effect (NOT Preact's vdom — the returned host stays empty), so reconciliation never
// disturbs the editor we append. Once mounted, cursor/undo/scroll survive notebook updates.
function Editor({ cell }) {
  const ref = useRef(null);
  useEffect(() => {
    const host = ref.current;
    host.querySelector('.cm-editor')?.remove();               // guard against a stacked editor in a reused host
    const ph = document.createElement('pre');
    ph.className = 'cm-placeholder'; ph.textContent = cell.source || '';
    host.appendChild(ph);
    let view = null;
    const mount = () => {
      if (view) return view;
      try { io.disconnect(); } catch (_) {}
      const p = host.querySelector('.cm-placeholder'); if (p) p.remove();
      let primed = false;
      view = window.mkEditor(host, {
        // Seed from the LIVE source too, for the same reason the comment below gives. This effect has
        // `[]` deps, so `mount` closes over the FIRST render's `cell` and may not run until the reader
        // scrolls to it — by which time an agent edit or a file-watcher refresh can have landed, which
        // the Cell effect wrote to `srcMap` and the placeholder precisely BECAUSE no editor existed
        // yet. Seeding from the closure re-opened the cell at its old text.
        doc: (window.srcMap && window.srcMap[cell.id] != null) ? window.srcMap[cell.id] : cell.source,
        cellId: cell.id, markdown: !!kindInfo(cell.kind).prose,
        // Compare against the LIVE server source (srcMap), NOT the mount-time `cell.source` closure —
        // else applying an agent/external edit via edSetText (which fires this) would look like a USER
        // edit, falsely marking the cell `edited` + backing it up, which later pops phantom reconcile
        // popups for cells you never touched. (Mirrors the editSource editor.)
        onDoc: () => { if (!primed) return;
          if (!srcEq(window.edText(cell.id), window.srcMap[cell.id] || '')) { window.setState(cell.id, 'edited'); window._backupSoon && window._backupSoon(); }
          else clearEdited(cell.id); },
        onFocus: () => window.setEditing(cell.id, true),
        onBlur: () => window.setEditing(cell.id, false),
        // Command ids, not chords: the keymap supplies the chord (Settings → Keyboard), and what each
        // command MEANS here — run this cell, split this cell — is supplied by us. `Mod` covers both
        // the ⌘ and Ctrl spellings these used to list separately.
        keys: [
          { cmd: 'cell.run', run: () => window.runCell(cell.id) },
          { cmd: 'cell.runAndAdd', run: () => window.runAndAddBelow(cell.id) },
          { cmd: 'cell.split', run: () => window.splitCell(cell.id, view) },
        ],
      });
      setTimeout(() => primed = true, 0);
      // Apply a pending unsaved-edit restore (restore.js): a prior session's in-flight text.
      const pend = window._pendingRestore && window._pendingRestore[cell.id];
      if (pend != null) { window.edSetText(cell.id, pend); window.setState && window.setState(cell.id, 'edited'); delete window._pendingRestore[cell.id]; }
      return view;
    };
    // ensureEditor(id) and the IO both call the (idempotent) mount; register so ensureEditor finds it.
    (window._editorMount || (window._editorMount = {}))[cell.id] = mount;

    // An app's reader cannot edit, so mounting an editor for them buys nothing and costs a lot: a CM6
    // mount is not cheap, and the observer plus idle hydration will build one for every code cell in
    // the document. Worse in an app than in the authoring UI, where the mounts at least trickle in as
    // you scroll: the reading view hides the code, so the page is short and a large share of the
    // document sits inside the observer's margin at once. All for editors `body.zen` keeps hidden and
    // the server would refuse edits from. A WORKBOOK still mounts the cells the reader may write.
    // `mount` stays registered either way, so an explicit `ensureEditor` can still force one.
    // Read the posture off `window`, not the `SLATE_IS_APP` const in core.js: this file is an ES
    // MODULE, and a classic script's top-level `const` is not a property of the global object.
    const _app = window.__SLATE_APP__ || {};
    const readerOwnsIt = !_app.on || (_app.workbook && cell.workbook);
    if (!readerOwnsIt) return () => { if (window._editorMount) delete window._editorMount[cell.id]; };

    const io = new IntersectionObserver(es => { if (es.some(e => e.isIntersecting)) mount(); }, { rootMargin: '600px 0px' });
    io.observe(host);
    window.hydrateSoon && window.hydrateSoon('ed:' + cell.id, mount);   // background fallback for off-screen cells
    // A workbook mounts an ON-SCREEN exercise immediately instead of waiting for the observer to be
    // serviced, which can queue behind whatever the page is already doing and leave the reader
    // looking at a cell with no editor in it. Strictly the visible ones: mounting every tagged cell
    // up front is one long synchronous build of every editor in the document, which is the cost the
    // lazy path exists to spread out. Off-screen cells still wait for the observer.
    if (_app.workbook) {
      const r = host.getBoundingClientRect();
      const margin = window.innerHeight;   // matches the observer's rootMargin in spirit, not exactly
      if (r.bottom > -margin && r.top < window.innerHeight + margin) mount();
    }
    return () => {
      try { io.disconnect(); } catch (_) {}
      if (window._editorMount) delete window._editorMount[cell.id];
      if (window.editors[cell.id] === view) delete window.editors[cell.id];
      // Removing a focused element fires no blur, so the editor's own onBlur never runs — leave
      // edit mode explicitly or the cell keeps claiming the keyboard it no longer has.
      window.setEditing && window.setEditing(cell.id, false);
      try { view && view.destroy(); } catch (_) {}
    };
  }, []);
  return html`<div ref=${ref} class="srchost"></div>`;
}

// <WebEditor>: a web cell's HTML/CSS/JS editor. Not all web cells need all three panes, so only the ones
// with content are mounted (a fresh cell opens JS-only — most widgets render into `root`); absent panes
// show a `+ HTML`/`+ CSS`/`+ JS` chip to add one, and each mounted pane has a `×` to remove it. Panes stay
// in HTML→CSS→JS order regardless of add order. Each pane is a CM6 view with its native grammar; on any
// edit they reassemble into the `@web(...)` source (via _webSkin, which OMITS empty sections) so run/save
// see ONE source. The first mounted pane is registered in `window.editors[id]` so the generic cell logic
// (edited-state, reveal-measure) works; edText/edSetText route through `window.webEditors[id]`.
const _WEB_LANGS = [['html', 'HTML'], ['css', 'CSS'], ['js', 'JS']];
function WebEditor({ cell }) {
  const ref = useRef(null);
  useEffect(() => {
    const host = ref.current;
    host.querySelector('.webedit')?.remove();
    const wrap = document.createElement('div'); wrap.className = 'webedit';
    host.appendChild(wrap);
    const chips = document.createElement('div'); chips.className = 'webadd';
    wrap.appendChild(chips);                              // add-chips row stays LAST
    const secs = cell.web || window._webSections(cell.source) || { html: '', css: '', js: '' };
    const idx = l => _WEB_LANGS.findIndex(x => x[0] === l);
    const label = l => (_WEB_LANGS.find(x => x[0] === l) || [, ''])[1];
    const panes = {};   // lang → EditorView (mounted only)
    const boxes = {};   // lang → pane element
    let primed = false;

    // Only mounted panes contribute — a removed pane's content is dropped from the assembled source.
    const assemble = () => window._webSkin({
      html: panes.html ? panes.html.state.doc.toString() : '',
      css:  panes.css  ? panes.css.state.doc.toString()  : '',
      js:   panes.js   ? panes.js.state.doc.toString()   : '',
    });
    // What the panes were last loaded from: the server's source and its sections. A pane that differs
    // from its section is an edit; while none does, the editor's text is that source as written.
    // `assemble` writes one layout, and a source laid out another way (`""", css"""` on one line, say)
    // compared after a round trip through it read as an edit nobody made.
    const base = { src: cell.source || '', secs: { html: secs.html || '', css: secs.css || '', js: secs.js || '' } };
    const changed = () => readerOwnsIt &&
      _WEB_LANGS.some(([l]) => (panes[l] ? panes[l].state.doc.toString() : '') !== base.secs[l]);
    const text = () => changed() ? assemble() : base.src;
    const rebase = src => { base.src = src || ''; base.secs = window._webSections(base.src); };
    const onAnyDoc = () => {
      if (!primed) return;
      if (changed()) { window.setState(cell.id, 'edited'); window._backupSoon && window._backupSoon(); }
      else clearEdited(cell.id);
    };
    const setPrimary = () => {                            // a real view for edited-state/measure
      const first = _WEB_LANGS.map(x => x[0]).find(l => panes[l]);
      if (first) window.editors[cell.id] = panes[first]; else delete window.editors[cell.id];
    };
    const refreshChips = () => {
      chips.innerHTML = '';
      for (const [l, lab] of _WEB_LANGS) {
        if (panes[l]) continue;
        const b = document.createElement('button');
        b.className = 'webadd-chip'; b.type = 'button'; b.textContent = '+ ' + lab;
        b.onclick = () => { addPane(l, ''); const v = panes[l]; v && v.focus(); };
        chips.appendChild(b);
      }
    };
    function addPane(lang, code) {
      if (panes[lang]) return;
      const box = document.createElement('div'); box.className = 'webpane webpane-' + lang;
      const head = document.createElement('div'); head.className = 'webpane-label';
      const name = document.createElement('span'); name.textContent = label(lang);
      const rm = document.createElement('button'); rm.className = 'webpane-rm'; rm.type = 'button';
      rm.title = 'remove this pane'; rm.textContent = '×'; rm.onclick = () => removePane(lang);
      head.appendChild(name); head.appendChild(rm);
      const edhost = document.createElement('div'); edhost.className = 'webpane-ed';
      box.appendChild(head); box.appendChild(edhost);
      boxes[lang] = box;
      const later = _WEB_LANGS.map(x => x[0]).find(l => idx(l) > idx(lang) && boxes[l]);
      wrap.insertBefore(box, later ? boxes[later] : chips);   // keep HTML→CSS→JS order, before the chips
      panes[lang] = window.mkEditor(edhost, {
        doc: code || '', lang,
        onDoc: onAnyDoc,
        onFocus: () => window.setEditing(cell.id, true),
        onBlur: () => window.setEditing(cell.id, false),
        keys: [
          { cmd: 'cell.run', run: () => window.runCell(cell.id) },
          { cmd: 'cell.runAndAdd', run: () => window.runAndAddBelow(cell.id) },
        ],
      });
      setPrimary(); refreshChips(); onAnyDoc();
    }
    function removePane(lang) {
      const v = panes[lang]; if (!v) return;
      if (v.hasFocus) window.setEditing && window.setEditing(cell.id, false);   // destroy fires no blur
      try { v.destroy(); } catch (_) {}
      delete panes[lang];
      if (boxes[lang]) { boxes[lang].remove(); delete boxes[lang]; }
      setPrimary(); refreshChips(); onAnyDoc();           // dropping a pane changes the assembled source
    }

    // Initial panes: the sections that have content, else JS-only for a fresh web cell.
    // Skipped entirely for a reader who cannot edit this cell — a web cell mounts a CM6 pane per
    // section, and in an app all three are invisible chrome behind the rendered fragment, which is
    // the part a reader came for. Same rule as <Editor>: an app mounts none, a workbook mounts the
    // cells it marks. (`window.webEditors` is still registered below, holding an empty pane set, so
    // callers that look it up find the same shape.)
    const _app = window.__SLATE_APP__ || {};
    const readerOwnsIt = !_app.on || (_app.workbook && cell.workbook);
    const activeLangs = _WEB_LANGS.map(x => x[0]).filter(l => (secs[l] || '').trim() !== '');
    if (!activeLangs.length) activeLangs.push('js');
    if (readerOwnsIt) for (const [l] of _WEB_LANGS) if (activeLangs.includes(l)) addPane(l, secs[l] || '');

    (window.webEditors || (window.webEditors = {}))[cell.id] = { panes, assemble, addPane, text, rebase };
    setTimeout(() => { primed = true; }, 0);
    return () => {
      if (window.editors[cell.id] && Object.values(panes).includes(window.editors[cell.id])) delete window.editors[cell.id];
      window.setEditing && window.setEditing(cell.id, false);   // destroy fires no blur
      Object.values(panes).forEach(v => { try { v.destroy(); } catch (_) {} });
      if (window.webEditors) delete window.webEditors[cell.id];
    };
  }, []);
  return html`<div ref=${ref} class="srchost webhost"></div>`;
}

// ── Charts: Preact owns the container, ECharts owns what is inside it ────────────────────────────
// A chart host is a KEYED list of `.echart` divs, so creating and destroying one is Preact's diff
// rather than a reconciler hand-written to survive Preact (which is what core.js used to carry: a
// filter for instances whose DOM had detached, an orphan sweep, and two while-loops matching child
// count to spec count).
//
// The boundary is one-way and deliberate: Preact never renders INSIDE a `.echart` div — zrender owns
// that subtree, and a re-render would fight it — and every call that touches ECharts goes through
// `window.chartRuntime` (core.js), which never creates or removes a div.
//
// Sizing stays imperative rather than a `style` prop: present mode measures and overwrites those
// inline sizes (slides.js `_fitCharts`), and a style prop would undo its work on the next render.
const chartGen = signal(0);
if (window.chartRuntime) window.chartRuntime.onGen = () => { chartGen.value++; };   // theme switch → re-init

function EChart({ spec, index, readies }) {
  const ref = useRef(null);
  const ready = useRef(null);
  const gen = chartGen.value;              // read during render so a palette switch re-runs the effect
  useEffect(() => {
    const el = ref.current;
    let live = true;
    ready.current = window.chartRuntime.scripts(spec).then(() => {
      if (!live || !el) return null;
      const inst = window.chartRuntime.init(el, spec);
      return window.chartRuntime.apply(el, inst, spec).then(() => inst);
    });
    readies.current[index] = ready.current;
    return () => {
      live = false;
      const inst = el && el.__inst;
      if (inst) window.chartRuntime.dispose(el, inst);
    };
  }, [gen]);
  // A data change re-applies the option IN PLACE so ECharts animates instead of redrawing. Chained
  // onto the init promise, so an update landing before the instance exists still arrives.
  useEffect(() => {
    const p = ready.current;
    if (!p) return;
    p.then(() => {
      const el = ref.current, inst = el && el.__inst;
      if (inst) window.chartRuntime.apply(el, inst, spec);
    });
  }, [spec]);
  return html`<div class="echart" ref=${ref}></div>`;
}

function EChartHost({ cell }) {
  const ref = useRef(null);
  const readies = useRef([]);
  const specs = cell.echarts || [];
  // Once the children have settled, republish the dense `window.charts` registry (slides fitting, the
  // SVG snapshot and inspect all read it) and take the cell snapshot ONCE for the whole cell. Waiting
  // on the children's init promises matters: snapshotting before setOption resolves captures a blank
  // canvas. Keyed on the spec array, which is a fresh object only when the DATA actually changed.
  useEffect(() => {
    const host = ref.current;
    if (!host) return;
    let live = true;
    Promise.all(readies.current.slice(0, specs.length)).then(() => {
      if (!live) return;
      const insts = window.chartRuntime.sync(cell.id, host);
      if (insts.length) window.chartRuntime.settled(cell.id, insts, specs[0]);
    });
    return () => { live = false; };
  }, [specs, chartGen.value]);
  // The cell itself going away takes its registry entry with it.
  useEffect(() => () => { delete window.charts[cell.id]; }, []);
  return html`<div class="echarts" ref=${ref}>${
    specs.map((s, i) => html`<${EChart} key=${i} spec=${s} index=${i} readies=${readies} />`)
  }</div>`;
}

// Rebuild a control host without taking the control the user is working in away from them.
//
// A rebuild replaces the host's innerHTML wholesale, which destroys the focused node. Focus then falls
// to <body>, and command mode binds bare letters — so the REST of what someone types gets read as
// commands. Typing a filter into a `@bind TextField` converted the cell to a web cell on the `w`,
// because the first keystroke rebuilt the row out from under the caret.
//
// It rebuilds on a genuine structural change, and the option list of a `Select` fed by another bind IS
// one, so this fires on every keystroke for exactly the notebooks that wire controls together. The
// control is found again by `data-name` (widgets carry it) and the caret is put back where it was.
function _keepFocus(host, rebuild) {
  const a = document.activeElement;
  const held = a && host.contains(a) && a !== host
    ? { name: a.getAttribute && a.getAttribute('data-name'),
        // Only text-ish inputs expose a selection; reading it elsewhere throws.
        start: (() => { try { return a.selectionStart; } catch (_) { return null; } })(),
        end: (() => { try { return a.selectionEnd; } catch (_) { return null; } })() }
    : null;
  rebuild();
  if (!held || !held.name) return;
  let next = null;
  try { next = host.querySelector('[data-name="' + (window.CSS && CSS.escape ? CSS.escape(held.name) : held.name) + '"]'); } catch (_) {}
  if (!next) return;
  try {
    next.focus({ preventScroll: true });
    if (held.start != null && next.setSelectionRange) next.setSelectionRange(held.start, held.end);
  } catch (_) {}
}

// Where a cell stands in a run under way: `loading` while the main worker loads the packages this
// cell imports (before anything can run), `queued` while it waits for its turn. Neither is a server
// state; both are a stale cell seen from the run that will bring it up to date.
function _queuedState(c, state, queue) {
  if (!queue) return state;
  if (queue.setupCell === c.id && state !== 'running' && state !== 'edited') return 'loading';
  if (state === 'stale' && queue.active && kindInfo(c.kind).runs_automatically) return 'queued';
  return state;
}

// A fresh cell that leaves `fresh` only briefly keeps reading as fresh: `stale` or `running` shows
// once it has lasted SETTLE_MS. A reactive push restales its reader cells and they re-run in tens of
// milliseconds, so without this a cell refreshing at ~10 Hz flashed stale/running on every push. A
// cell that was never shown fresh (stale on load, after an upstream edit) shows its state at once.
// Same delay as runstatus.js REVEAL_MS, before a fast run shows as running.
const SETTLE_MS = 140;
function useSettledState(state) {
  const s = useRef({ shown: state, left: 0, timer: null }).current;   // left: when it left `fresh`
  const [, bump] = useState(0);
  useEffect(() => () => clearTimeout(s.timer), []);
  if ((state === 'stale' || state === 'running') && (s.shown === 'fresh' || s.left)) {
    const t = performance.now();
    if (!s.left) s.left = t;
    const wait = SETTLE_MS - (t - s.left);
    if (wait > 0) {
      if (!s.timer) s.timer = setTimeout(() => { s.timer = null; bump(n => n + 1); }, wait + 1);
      return 'fresh';
    }
  }
  s.left = 0;
  if (s.timer) { clearTimeout(s.timer); s.timer = null; }
  s.shown = state;
  return state;
}

function Cell({ cell, selectedId, selSet, live, focusId, editingId, collapsed, queue }) {
  const c = cell;
  const ref = useRef(null);
  const last = useRef({ bindKey: undefined, ctrlKey: undefined, out: undefined, vis: undefined });
  let state = (live && live[c.id]) || c.state;   // transient (running/edited) wins until server state arrives
  // A cell you typed into stays `edited` even after a server-state push clears the transient live
  // mark (applyState wipes liveStates) — re-derive it from the durable dirty mark so an unsaved
  // edit doesn't silently read as `fresh`. Covers code cells and OPEN markdown/@bind source
  // editors; `running` still wins (it's executing).
  if (state !== 'running') {
    if (isDirty(c.id, c.source)) state = 'edited';
  }
  state = useSettledState(state);
  state = _queuedState(c, state, queue);

  // Dep-focus: cells outside the focused cone collapse out of the flow (and expand back) rather
  // than unmounting, so the transition is smooth and editors/figures survive. Animate only on a
  // real change; `false` initial avoids animating the first mount of an already-collapsed cell.
  const wasCollapsed = useRef(false);
  useEffect(() => {
    const el = ref.current;
    if (el && collapsed !== wasCollapsed.current) { wasCollapsed.current = collapsed; _animateCollapse(el, collapsed); }
  }, [collapsed]);

  // Dispose this cell's ECharts and animation players when it unmounts; both otherwise update in place.
  useEffect(() => () => {
    const cs = window.charts[c.id];
    if (cs) { cs.forEach(i => { try { i.dispose(); } catch (_) {} }); delete window.charts[c.id]; }
    const el = ref.current;   // inline `{{ echart }}` instances live on the nodes, not in window.charts
    if (el) el.querySelectorAll('.ichart').forEach(e => { if (e._inst) { try { e._inst.dispose(); } catch (_) {} } });
    // A player owns a WebGL texture array, so an undisposed one holds GPU memory for the page's life.
    window.disposeAnimations && window.disposeAnimations(c.id);
    // Same for a PACKAGE output holding a resource. A deleted cell is the removal path no re-run swap
    // ever sees, so without this a returned figure's `destroy` is never called at all.
    if (el) window.slateTeardownOutput && window.slateTeardownOutput(el);
    // Cancel any pending debounced snapshot (core.js _snapCell) — its closure holds a reference
    // to the now-disposed chart instances and would otherwise fire against a removed cell.
    if (window._cancelSnap) window._cancelSnap(c.id);
  }, []);

  // Fill/update the cell's content IMPERATIVELY via the vanilla helpers, so live widgets aren't
  // recreated on a value echo (a drag survives), outputs swap in place (no flash in cells below),
  // and a CodeMirror created inside a collapsed cell is refreshed once it becomes visible (it
  // renders blank otherwise). The hosts in the returned vnode are stable, so Preact keeps them.
  useEffect(() => {
    const el = ref.current; if (!el) return;
    // An EXTERNAL source change (agent edit, file watcher, another tab) must refresh the editor —
    // the always-on <Editor> is created once and never re-applies cell.source, so without this an
    // agent edit updates the output but leaves the editor showing the OLD source. Only refresh when
    // the user has no unsaved local edits (editor still matches the prior server source), so we
    // never clobber in-flight work; a true divergence stays `edited` for the reconcile flow.
    const _prevSrc = window.srcMap[c.id];
    const _prevHash = (window.srcHash || (window.srcHash = {}))[c.id];
    window.srcMap[c.id] = c.source;
    window.srcHash[c.id] = c.hash;
    // Compare trailing-whitespace-insensitively: a lone trailing newline (which CM6 and the server
    // can disagree on) is not a real edit and must NOT pop the conflict modal.
    const _eq = srcEq;
    // The server's per-cell content hash is the authoritative "did THIS cell change" signal — immune to
    // browser-side srcMap drift. Fall back to a string compare only if an older state carries no hash.
    // The verdict itself is `slateReconcileVerdict` (cellops.js), kept pure and out of this effect so
    // it can be unit-tested — see test/js/reconcile_verdict.mjs.
    const _hasEd = !!window.editors[c.id];
    const _mine = _hasEd ? window.edText(c.id) : null;
    const _sent = (window._sentSrc || {})[c.id];
    if (_sent != null && _eq(c.source, _sent)) delete window._sentSrc[c.id];   // answered
    // An editor bound to a shared text (collab.js) follows the text: the hub's source is a commit of it.
    const _shared = !!(window.slateCollabBound && window.slateCollabBound(c.id));
    if (!_shared) switch (window.slateReconcileVerdict({ prevSrc: _prevSrc, prevHash: _prevHash,
                                           source: c.source, hash: c.hash,
                                           mine: _mine, hasEditor: _hasEd, eq: _eq, sent: _sent })) {
      case 'forward':  window.edSetText(c.id, c.source); break;                          // no local edits → adopt it
      case 'conflict': window.slateLiveConflict && window.slateLiveConflict(c.id, _mine, c.source); break;
      case 'placeholder': {
        const ph = el.querySelector('.cm-placeholder'); if (ph) ph.textContent = c.source || '';   // not yet hydrated
        break;
      }
    }
    const badge = el.querySelector('.badge');     // header renders c.state; reflect the live state
    const word = window._heldHere && window._heldHere(c) ? 'held' : state;   // others' code waiting to be run here (view.js)
    if (badge && badge.textContent !== word) badge.textContent = word;
    // Durable-cache badge — the memo verdict arrives with a run (celldone), AFTER the header mounted,
    // so patch it in place (like `.badge`) keyed on memo+reason rather than re-rendering the header.
    const head = el.querySelector('.cellhead');
    if (head) {
      const mkey = (c.memo || '') + '\x1f' + (c.memoWhy || '');
      if (head.dataset.memokey !== mkey) {
        head.dataset.memokey = mkey;
        const slot = head.querySelector('.memoslot');   // fixed-width slot rendered in the header; just refill it
        if (slot) slot.innerHTML = window._memoBadge(c);
      }
      // Why the cell can't run yet. Arrives and clears on its own schedule — a node is granted
      // minutes after the run that asked for it — so it patches in place rather than waiting for a
      // header re-render. The status rides ON the region chip, so patching it swaps that chip; a
      // notebook with nothing else remote has no chip to swap until the wait creates one.
      // Keyed off the CHIP, not the header: a header Preact just re-rendered already carries the
      // right chip, and replacing it anyway would destroy the node under the pointer — the chip is
      // clickable, and a node swapped between mousedown and mouseup eats the click.
      const chip = head.querySelector('.cregion');
      const bkey = window._blockedKey(c);
      if ((chip ? chip.dataset.bkey || '' : '') !== bkey) {
        // The hover panel is anchored to the chip about to be replaced, and a removed node never
        // fires `mouseleave` — so close it here or it stays on screen with nothing to dismiss it.
        window.blockInfoDrop(c.id);
        const markup = window.cellRegionChip(c);
        if (chip && markup) chip.outerHTML = markup;
        else if (chip) chip.remove();
        else if (markup) head.querySelector('.editchip').insertAdjacentHTML('afterend', markup);
      }
      // Interim stored-render badge: present during hydration (c.preview), cleared the moment a live
      // celldone (no preview flag) replaces the cell — patch the slot in place like the memo badge.
      const pkey = c.preview ? (c.previewStale ? 'stale' : 'stored') : '';
      if (head.dataset.previewkey !== pkey) {
        head.dataset.previewkey = pkey;
        const pslot = head.querySelector('.previewslot');
        if (pslot) pslot.innerHTML = window._previewBadge(c);
      }
    }

    // The cell's own @bind rows (`.binds`) and its surfaced-control strip (`.controls`) are
    // INDEPENDENT structures — a MIXED cell (e.g. a plot that also declares @bind) has both.
    // (Re)build each ONLY when ITS structure changes — never on a value echo — then sync
    // values in place. Keyed on names/widgets/params (value excluded so dragging a slider
    // doesn't rebuild). The binds key also tracks `hosted`/`hostedby` (a row flips between live
    // widget and jump-chip as it's surfaced/unsurfaced); the strip keys on `controls` so the 🎛
    // picker, which mutates `controls` (not `binds`), actually re-renders the strip.
    const bindKey = JSON.stringify((c.binds || []).map(b => [b.name, b.widget, b.params, b.hosted, b.hostedby]));
    const ctrlKey = JSON.stringify((c.controls || []).map(col => col.map(s => [s.name, s.widget, s.params])));
    const rebuilt = [];
    if (bindKey !== last.current.bindKey) {
      last.current.bindKey = bindKey;
      const host = el.querySelector('.binds');
      // Let any custom widgets clean up before the swap orphans their nodes (mirrors the .ichart dispose above).
      if (host) { _keepFocus(host, () => { window.teardownCustomWidgets(host); host.innerHTML = window.bindsInner(c); }); rebuilt.push(host); }
    }
    if (ctrlKey !== last.current.ctrlKey) {
      last.current.ctrlKey = ctrlKey;
      const host = el.querySelector('.controls');
      if (host) { _keepFocus(host, () => { window.teardownCustomWidgets(host); host.innerHTML = window.controlStripInner(c); }); rebuilt.push(host); }
    }
    // Wire only the hosts just rebuilt: wiring is not idempotent, and the other host's controls are live.
    if (rebuilt.length) window.mountControls(c, rebuilt);

    // Markdown renders its prose and nothing else — but the strip above is built first, because
    // `{{ }}` interpolation puts prose in the reactive graph, so a markdown cell can host a
    // control that drives what it says.
    if (kindInfo(c.kind).prose) {
      const md = el.querySelector('.md'); const h = window.mdHtml(c);
      if (md && h !== last.current.out) {
        // Dispose any inline `{{ echart }}` instances before the innerHTML swap orphans their nodes
        // (their ECharts instance + zrender would otherwise leak on every markdown re-render).
        md.querySelectorAll('.ichart').forEach(e => { if (e._inst) { try { e._inst.dispose(); } catch (_) {} e._inst = null; } });
        last.current.out = h; window._swapOutput(md, h, '', () => window.typesetVisible(md, c.id));
      }
      if ((c.controls || []).length) window.syncControlValuesSoon(c);
      window.slateMarkBlank && window.slateMarkBlank(el, c);
      return;
    }
    // A cell you're actively editing is YOURS until you resolve. When its editor holds unsaved edits
    // that diverge from the incoming server source (a live conflict — the modal above is offering the
    // choice), DON'T let the external run's output/charts replace what you're looking at. Freeze the
    // presentation; the reconcile flow re-applies the incoming result if you pick "use the change".
    const _conflicted = isDirty(c.id, c.source);
    // …and don't re-apply a payload that isn't newer than one already applied. A full-state publish
    // (every mutating request answers with one) carries the same cell the live push just delivered,
    // as a distinct object, so the reference compares below can't tell it's the same result — which
    // is what made one run draw a chart twice. `slateAcceptRev` is the single arbiter of recency;
    // see its definition in view.js.
    const out = el.querySelector('.output');
    const _stale = window.slateRevIsNew ? !window.slateRevIsNew(c, out) : false;
    // A cell's payload has FOUR consumers — output, charts, tables, animations — and `rev` is one
    // stamp covering all of them. `revMark`'s contract (view.js) is that the stamp is spent only
    // where the payload actually reaches the DOM; spending it in the output branch broke that for
    // any cell whose real content is not text. An `animate(…)` cell has EMPTY output, so the stamp
    // was spent on a no-op swap and every later pass skipped the player as stale — it appeared only
    // after a full page reload. `_landed` tracks whether everything that had work to do did it.
    let _landed = true;
    // …and against the element, not only this component's memo: an element built again after the
    // payload landed holds nothing, while the memo still says the output was applied.
    if (!_conflicted && !_stale && (c.output !== last.current.out || (out && out.__slateOut !== c.output))) {
      if (out) {
        // Typeset and clamp AFTER the swap has decoded, not beside it (main): doing them inline ran
        // them against the outgoing content.
        //
        // Record it as applied only if the swap took. A swap can decline (a live output outranking
        // a placeholder), and calling it is not the same as landing: treating the two as one spent
        // the cell's stamp on a DOM that still held the previous output, and every payload after
        // that read as stale. The cell then froze — a sweep card kept showing a superseded run, and
        // acting on it drove the wrong one.
        if (window._swapOutput(out, c.output, c.live,
                               () => { window.typesetVisible(out, c.id); window._clampOutputs && window._clampOutputs(out);
                                     window.mountPicks && window.mountPicks(c, el); }))
          last.current.out = c.output;
        else _landed = false;
      } else _landed = false;                     // host not committed yet — retry on the next pass
    }
    window._applyErrorLine && window._applyErrorLine(c);   // tint the offending line
    window._applyMissingPkg && window._applyMissingPkg(c);   // "Package X not found" → one-click install banner
    window._applyStaleCache && window._applyStaleCache(c);   // deleted compiled cache → restart banner
    window._applyOldSlate && window._applyOldSlate(c);       // Slate packages too old for this Slate → update banner
    // Only re-apply setOption / refill rows when the chart/table DATA actually changed — reference
    // compare, since a selection click or live-state tick re-renders with the SAME nbState (same cell
    // objects). Without this, every such re-render re-ran setOption on EVERY chart in the notebook
    // (a real CPU sink during slider drags). Data changes produce a fresh cell object → fresh array.
    // Charts make that judgement themselves now (`_chartsUnchanged`, core.js), so that the imperative
    // patch path gets it too rather than each caller keeping its own copy of the answer.
    if (!_conflicted && !_stale) window.renderCharts(c);
    // Memoize on the spec array to skip re-mounting on unrelated re-renders — but record it only
    // when the render actually HAPPENED. The cell's output reaches here over two transports, and the
    // `.tables`/`.anim` host may not be committed by Preact when the first one lands; marking the
    // memo regardless left the output permanently un-rendered until a full page reload.
    if (!_conflicted && !_stale && c.tables !== last.current.tables) {
      if (window.renderTables(c)) last.current.tables = c.tables; else _landed = false;
    }
    if (!_conflicted && !_stale && c.animations !== last.current.animations) {
      if (window.renderAnimation && window.renderAnimation(c)) last.current.animations = c.animations;
      else _landed = false;
    }
    // Spend the stamp only now, and only if the whole payload landed. A pass that could not mount
    // something leaves the stamp unspent so the next render retries, instead of marking the cell
    // applied and leaving it blank until its next change.
    if (!_conflicted && !_stale && _landed) window.slateRevMark && window.slateRevMark(c);
    if ((c.binds && c.binds.length) || (c.controls && c.controls.length)) window.syncControlValuesSoon(c);
    // `pick_on!` click targets ride with the OUTPUT, not the control strip — the figure is the
    // control — so they mount from the output swap's callback above, once the image is actually in
    // the DOM. This second call catches the case where the output did NOT change (a reconnect, a
    // re-render at the same revision) and the overlay would otherwise never be built. Idempotent:
    // an overlay whose axis is unchanged is kept rather than replaced, so a drag survives it.
    if ((c.picks || []).length) window.mountPicks && window.mountPicks(c, el);
    // Last: whether this cell shows anything is only knowable once its output, charts, tables and
    // controls are in place. The reading view collapses `.cell-blank` (see notebook.css).
    window.slateMarkBlank && window.slateMarkBlank(el, c);

    // Only a plain code cell has the always-on <Editor> to refresh once it becomes visible.
    const visible = !window.hasBinds(c) && !c.collapsed && !c.codeHidden;
    if (visible && !last.current.vis) {
      const ed = window.editors[c.id]; ed && ed.requestMeasure && ed.requestMeasure();
      (window.charts[c.id] || []).forEach(i => { try { i.resize(); } catch (_) {} });   // chart sized 0 while hidden → fix on reveal
    }
    last.current.vis = visible;
  });

  // Selection: the ACTIVE cell gets `.selected` (strong); other members of a multi-selection
  // get `.multisel` (lighter), so "the cell ops act on" reads distinctly from "also selected".
  const inSet = selSet ? selSet.has(c.id) : false;
  const selCls = selectedId === c.id ? ' selected' : (inSet ? ' multisel' : '');
  // MODE. The ring drawn by `.selected` means "this cell is armed for notebook keys"; `.editing`
  // stands it down and lights the editor instead, so the chrome always says where the keyboard is.
  // Part of the computed class on purpose — see the `editing` signal in store.js.
  const edCls = editingId === c.id ? ' editing' : '';
  const isBind = window.hasBinds(c);
  // Document-metadata roles (title / abstract / bibliography) style the cell in place, so what
  // you author flows naturally in the notebook and exports interpret the role for placement.
  const roleCls = (c.roleTitle ? ' role-title' : '') + (c.roleAbstract ? ' role-abstract' : '')
    + (c.roleBib ? ' role-bib' : '') + (c.roleCaption ? ' role-caption' : '');
  // A tool cell keeps the `code` class (its body IS a code editor) and adds `tool`, so the chrome
  // can mark it without re-implementing the editor mounting.
  // A job cell keeps the `code` class for the same reason a tool cell does — its body IS a code
  // editor — and adds `sweep`, which the chrome uses to mark it as work that runs off this machine.
  // A cell a newer Slate wrote is `foreign`: shown as written, never edited or run.
  const cls = 'cell ' + (!kindInfo(c.kind).editable ? 'foreign' : c.kind === 'md' ? 'md' : c.kind === 'web' ? 'web'
                        : c.kind === 'tool' ? 'code tool' : c.kind === 'job' ? 'code job'
                        : (isBind ? 'bind' : 'code')) + ' state-' + state
    + (c.collapsed ? ' collapsed' : '') + (c.codeHidden ? ' codehidden' : '')
    // A workbook cell is the reader's to write. The class is emitted in every posture so the author
    // can see which cells they've marked; only `body.app` gives it the reading-view treatment.
    + (c.workbook ? ' workbook' : '')
    // Presentation tags, as classes so the stylesheet can reach them — `notes` is the one that
    // MATTERS: speaker notes are presenter-only (docs/src/slides.md), and without a class the
    // reading view had no way to keep them off a reader's screen. `slide` rides along so an
    // explicit slide break is visible while authoring.
    + (c.notes ? ' cell-notes' : '') + (c.slide ? ' slide-start' : '')
    + roleCls + selCls + edCls + (focusId === c.id ? ' dep-focus' : '');
  const header = html`<div class="cellhead" dangerouslySetInnerHTML=${raw(window.cellHeaderInner(c))}></div>`;
  const srcedit = html`<div class="srcedit" style="display:none" dangerouslySetInnerHTML=${raw(window.srcEditInner())}></div>`;
  // Content hosts are empty/stable — Preact preserves them; the effect above fills them.
  let body;
  if (!kindInfo(c.kind).editable) {
    body = html`<div class="foreign-note">Needs a newer Slate</div><pre class="foreign-src">#%% ${c.header || ''}${c.source ? '\n' + c.source : ''}</pre>`;
  } else if (kindInfo(c.kind).prose) {
    // Prose reaches the reactive graph through `{{ }}` interpolation, so a markdown cell can be
    // driven by a control and is worth hosting one. The strip sits above the prose, matching where
    // it sits relative to a code cell's output.
    body = html`<div class="controls${(c.controls || []).length ? '' : ' empty'}" data-cell=${c.id}></div><div class="md" title="double-click to edit" ondblclick=${() => window.editSource(c.id, 'markdown')}></div>${srcedit}`;
  } else if (c.kind === 'web') {
    // Web cell: the 3-pane HTML/CSS/JS editor, then the same output/controls hosts a code cell uses
    // (the rendered WebPage swaps into `.output`).
    body = html`<${WebEditor} cell=${c} /><div class="controls${(c.controls || []).length ? '' : ' empty'}" data-cell=${c.id}></div><div class="output"></div><div class="tables"></div><${EChartHost} cell=${c} /><div class="anim"></div>`;
  } else if (isBind) {
    // A bind/MIXED cell: its own @bind rows, the surfaced-control strip (so controls surfaced
    // here — including its own @bind — actually render), then the toggle source editor + output.
    body = html`<div class="binds"></div><div class="controls${(c.controls || []).length ? '' : ' empty'}" data-cell=${c.id}></div>${srcedit}<div class="output"></div><div class="tables"></div><${EChartHost} cell=${c} /><div class="anim"></div>`;
  } else {
    // The debugger strip sits between the code and its output — where the cell's result would be,
    // because while a session is running that is what it is.
    body = html`<${Editor} cell=${c} /><${DebugStrip} cell=${c} /><div class="controls${(c.controls || []).length ? '' : ' empty'}" data-cell=${c.id}></div><div class="output"></div><div class="tables"></div><${EChartHost} cell=${c} /><div class="anim"></div>`;
  }
  // Reorder rail: move up / down, out on the page margin to the LEFT of the cell rather than in the
  // header's action strip at the opposite corner. Placement, hover zone and when it stands down are
  // all `.cellmove` in notebook.css.
  //
  // A click moves the cell out from under the pointer, so the button has to let go of focus — the
  // rail also shows on `:focus-within`, which left the arrows lit on a cell the pointer had left.
  // Pointer clicks only: `detail` is 0 when the keyboard activates a button, and focus is the whole
  // of what makes the rail reachable that way.
  const step = dir => (e) => { if (e.detail) e.currentTarget.blur(); window.moveCell(c.id, dir); };
  const moverail = html`<div class="cellmove">
    <button title="move this cell up" onclick=${step('up')}>↑</button>
    <button title="move this cell down" onclick=${step('down')}>↓</button>
  </div>`;
  return html`<div ref=${ref} id=${'cell-' + c.id} data-cid=${c.id} class=${cls}>${moverail}${header}${body}</div>`;
}

// Inter-cell insert affordance: a thin hover zone in the gap between rows (and above the first / below
// the last) that reveals a "+" to insert a cell RIGHT THERE. `afterId` = insert after that cell; the
// top gap has no `afterId`, so it inserts BEFORE `firstId`. Left-click = code cell; right-click =
// the code/markdown chooser (reuses addMenu, which inserts below `afterId`). Like the other add-cell
// affordances, a fresh cell is NOT put into edit mode — so it can be flipped to markdown first.
function CellGap({ afterId, firstId }) {
  const insert = (kind) => afterId
    ? window.addCell(afterId, kind, false)           // after afterId (last cell of the row above)
    : window.addCell(firstId, kind, true);           // top gap → before the first cell (firstId='' ⇒ append)
  // Right-click → chooser. Below a cell: insert after `afterId`. Top gap: insert before `firstId`.
  const onMenu = (e) => {
    e.preventDefault();
    if (!window.addMenu) return insert('code');
    afterId ? window.addMenu(e, afterId, false) : window.addMenu(e, firstId, true);
  };
  return html`<div class="cellgap">
    <button class="cellgap-add" onClick=${() => insert('code')} oncontextmenu=${onMenu}
      title="insert a cell here — right-click for markdown">＋</button>
  </div>`;
}

// Render boundary. <Cell> is a function component with hooks, so it cannot carry
// shouldComponentUpdate itself and there is no `memo` here (preact/compat is not in the import map,
// and vendoring it for one helper is not worth it) — this class wraps it and answers the one
// question that matters: did anything change for THIS cell?
//
// It has to be asked per cell, not per prop: `selectedId`, `editingId`, `live` and `selSet` are
// document-wide values that change constantly (every selection click, every cell that starts
// running), and comparing them by identity would re-render the whole document each time — the very
// cost this exists to remove. What matters to a cell is whether IT is the selected one, whether IT is
// being edited, and whether ITS live state moved. `cell` is compared by identity, which is only
// meaningful because `applyState` now carries unchanged cell objects across pushes (store.js).
class MemoCell extends Component {
  shouldComponentUpdate(next) {
    const p = this.props, id = p.cell.id;
    if (p.cell !== next.cell || p.collapsed !== next.collapsed || p.focusId !== next.focusId) return true;
    if ((p.selectedId === id) !== (next.selectedId === id)) return true;
    if ((p.editingId === id) !== (next.editingId === id)) return true;
    if (!!(p.selSet && p.selSet.has(id)) !== !!(next.selSet && next.selSet.has(id))) return true;
    if ((p.live || {})[id] !== (next.live || {})[id]) return true;
    const pq = p.queue || {}, nq = next.queue || {};
    if ((pq.setupCell === id) !== (nq.setupCell === id)) return true;
    if (next.cell.state === 'stale' && !!pq.active !== !!nq.active) return true;
    return false;
  }
  // The `.cellslot` (`display: contents`) is the node that preact keeps in order under #nb. The live
  // deck moves only the `.cell` inside it onto a slide, so a render that moves the slot does not
  // take the cell off the slide (slides.js).
  render() { return html`<div class="cellslot"><${Cell} ...${this.props} /></div>`; }
  // A slide cell whose slot goes away (the cell was deleted, or preact mounted it again in a new
  // slot) stays on the slide until slides.js settles it.
  componentWillUnmount() { window._deckSettle && window._deckSettle(); }
}

function Notebook({ cells, selectedId, selSet, live, focusId, editingId, cone, queue }) {
  useEffect(() => {
    window.renderPalette && window.renderPalette();
    window.syncAgentTopSoon && window.syncAgentTopSoon();
    window._tocOpen && window.renderTOC && window.renderTOC();   // keep the open TOC in sync with edits
  });
  const coneCount = cone ? cone.size : (cells || []).length;
  const banner = focusId ? html`<div class="focusbar" onClick=${() => window.slateStore.setFocus(focusId)}
      title="click or press Esc to exit focus"><svg class="ic"><use href="#i-link"/></svg> Dependency chain of <b>${focusId}</b> · ${coneCount} cell${coneCount === 1 ? '' : 's'} — click to exit</div>` : null;
  // Render EVERY cell always; cells outside the cone collapse (see <Cell>) instead of unmounting.
  const renderCell = c => html`<${MemoCell} key=${c.id} cell=${c} selectedId=${selectedId} selSet=${selSet} live=${live} focusId=${focusId} editingId=${editingId} collapsed=${!!(cone && !cone.has(c.id))} queue=${queue} />`;
  // Side-by-side columns: a `column=N` tag (N≥2) places a cell in the Nth slot of the row anchored by
  // the preceding un-tagged (column 1, the default) cell — so you only tag the EXTRA columns. A plain
  // cell always starts a fresh row; a lone row renders as a normal full-width cell (no wrapper).
  const rows = [];
  (cells || []).forEach(c => {
    const col = _cellColumn(c);
    if (col >= 2 && rows.length) rows[rows.length - 1].push(c);
    else rows.push([c]);
  });
  const renderRow = row => row.length === 1
    ? renderCell(row[0])
    : html`<div class="cell-row" key=${'row-' + row[0].id}>${row.map(renderCell)}</div>`;
  // Interleave a CellGap before the first row and after each one — EXCEPT in dep-focus (a read-oriented
  // view where gaps between collapsed cells would just be noise). A row's trailing gap is anchored to
  // its LAST cell, so an insert lands after the whole row as a new full-width cell.
  const firstId = (cells && cells.length) ? cells[0].id : '';
  const out = [];
  if (!focusId) out.push(html`<${CellGap} key="gap-top" afterId=${''} firstId=${firstId} />`);
  rows.forEach(row => {
    out.push(renderRow(row));
    if (!focusId) out.push(html`<${CellGap} key=${'gap-' + row[row.length - 1].id} afterId=${row[row.length - 1].id} firstId=${firstId} />`);
  });
  return html`${banner}${out}`;
}
// The row column a cell sits in: `column=N` tag → N, default 1. Only N≥2 pulls a cell up beside its predecessor.
function _cellColumn(c) {
  const tags = (c && c.tags) || [];
  for (const t of tags) { const m = /^column=(\d+)$/.exec(t); if (m) return Math.max(1, parseInt(m[1], 10) || 1); }
  return 1;
}

// The floating "N cells selected" pill (top-left), shown only when a multi-selection is active.
function _updateSelCount(selSet) {
  const el = document.getElementById('selcount'); if (!el) return;
  const n = selSet ? selSet.size : 0;
  if (n > 1) { el.textContent = n + ' cells selected'; el.classList.add('show'); }
  else el.classList.remove('show');
}

const nbHost = document.getElementById('nb');
if (nbHost) {
  // Re-render on cell list / selection / live-state / dep-focus change. Every cell stays
  // mounted; when focused, cells outside the dependency cone animate collapsed (the rest of the
  // smoothing lives in <Cell>/_animateCollapse), so editors and live figures survive the toggle.
  let _prevFocus;
  effect(() => {
    const fid = focusSignal.value;
    const cone = _coneIds(cellsSignal.value, fid);
    // On a focus TOGGLE the cells above the anchor collapse/expand, which would shift the page
    // (you'd land at the top on exit). Pin the anchor cell — the one focused, or the one we're
    // leaving — to its current viewport offset for the duration of the collapse animation, so it
    // stays put while everything reflows around it.
    const focusChanged = fid !== _prevFocus;
    const anchorId = focusChanged ? (fid || _prevFocus) : null;
    const anchorEl = anchorId && document.getElementById('cell-' + anchorId);
    const beforeTop = anchorEl ? anchorEl.getBoundingClientRect().top : null;
    _prevFocus = fid;

    const selSet = selectedSetSignal.value;
    _updateSelCount(selSet);
    dirtySignal.value;   // <Cell> derives `edited` from it — read it here so the effect re-runs on a change
    render(html`<${Notebook} cells=${cellsSignal.value} cone=${cone} selectedId=${selectedSignal.value} selSet=${selSet} live=${liveSignal.value} focusId=${fid} editingId=${editingSignal.value} queue=${runQueueSignal.value} />`, nbHost);

    if (beforeTop != null) {
      const t0 = performance.now();
      const pin = () => {
        const el = document.getElementById('cell-' + anchorId);
        if (el) { const d = el.getBoundingClientRect().top - beforeTop; if (Math.abs(d) > 0.5) window.scrollBy(0, d); }
        if (performance.now() - t0 < 340) requestAnimationFrame(pin);   // through the .26s collapse
      };
      requestAnimationFrame(pin);
    }
  });
}
