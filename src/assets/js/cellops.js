// `force` (the ▶ play button) re-evaluates even when the source is unchanged. Shift-Enter and
// the keyboard/palette flow leave it false: a clean cell isn't re-run (just commits any edit +
// advances), so stepping through a notebook doesn't redundantly recompute expensive cells.
async function runCell(id, force = false) {
  const before = _cellById(id);                // shape BEFORE the run (from the live state)
  // An ERRORED cell always re-runs on an explicit run (⇧⏎ / palette), even with unchanged source —
  // the whole point is to retry it. A clean cell with unchanged source is still skipped (advance-only).
  if (!force && before && before.state === 'errored') force = true;
  // So does a cell held because others in the room wrote its code: running it is what lets it run here.
  if (!force && before && before.state === 'blocked' && before.blocked === 'others_code') force = true;
  setState(id, 'running');
  // A DELIBERATE run (⇧⏎ / ▶) must re-execute even if the output is byte-identical: clear the output-swap
  // dedupe marker so `_swapOutput` re-renders (and re-runs a web fragment's <script>) instead of skipping
  // it. Automatic/reactive renders keep the marker, so an unchanged output still doesn't double-run.
  const _out = document.querySelector('#cell-' + id + ' .output');
  if (_out) _out.__slateOut = undefined;
  const sent = editors[id] ? edText(id) : (srcMap[id] || '');
  // What a run sends is what the cell now is: the editor's baseline, and the text that identifies the
  // push answering it as this tab's own change (`reconcileVerdict`). Recorded BEFORE the request,
  // because the push answering a run can land before the reply to it does.
  const wasSrc = srcMap[id];
  srcMap[id] = sent;
  (window._sentSrc || (window._sentSrc = {}))[id] = sent;
  document.dispatchEvent(new CustomEvent('slate:source-committed', { detail: { id, source: sent, run: true } }));
  let ack;
  try {
    ack = await api('POST', '/api/cell/' + id, { source: sent, force: !!force });
  } catch (e) {
    // The run never reached the server, so the server does NOT hold `sent` — `api` throws on a
    // network error. Leaving the baseline advanced would make the next push read as `forward` and
    // overwrite the edit this run was trying to commit, which is the one thing the conflict prompt
    // exists to prevent.
    srcMap[id] = wasSrc;
    delete window._sentSrc[id];
    throw e;
  }
  // The run answers with a receipt; the RESULT arrives over the live push, which also handles the
  // structural case (a cell gaining or losing `@bind` widgets makes `patchCells` fall back to a full
  // publish).
  applyAck(ack);
  // The local `running` mark was ours to set, so it is ours to lift: nothing clears it now that the
  // reply carries no state (`applyState` used to wipe every transient mark). Scoped to `running` so
  // an `edited` mark from typing during the run survives.
  const _store = window.slateStore;
  if (_store && _store.clearLiveState) _store.clearLiveState(id, 'running');
}
async function addCell(after, kind, before, edit) {
  const oldIds = new Set(cellIds());
  const state = await api('POST', '/api/cell-add', { after, kind, before: !!before });
  renderAll(state);
  const neu = (state.cells || []).map(c => c.id).find(id => !oldIds.has(id));
  // renderAll restores the prior scroll on the next frame, so scroll to the new cell a frame
  // later (otherwise the restore wins). Center it in the viewport — but if it's near the top of
  // the document (can't center without scrolling past the top), just bring it to the top.
  if (neu) requestAnimationFrame(() => requestAnimationFrame(() => {
    selectCell(neu, false);
    if (edit) enterEdit(neu);
    const el = document.getElementById('cell-' + neu);
    if (el) {
      const r = el.getBoundingClientRect();
      const block = (r.height >= window.innerHeight * 0.9) ? 'start'   // taller than the viewport → top
                  : (window.scrollY + r.top < window.innerHeight / 2) ? 'start'   // near doc top → top
                  : 'center';
      el.scrollIntoView({ block, behavior: 'smooth' });
    }
  }));
  return neu;
}
// Add a code cell that ALREADY HAS SOURCE — the snippet-insert path (palette @bind/recipe
// snippets, an extension's starter cell).
//
// It does not poke the new cell's editor. `addCell` mounts that editor from inside a double
// requestAnimationFrame but returns before it, so `editors[id]` is usually still empty when the
// caller resumes: writing through `edSetText` there silently drops the text and leaves an empty
// cell. Committing the source over `/api/cell/<id>` instead is race-free, and it runs the cell, so
// a `using` lights up straight away.
//
// `name` is an optional cell id to rename to (deduped against the ids in play, since a collision is
// a 400). A rename failure is not fatal — the cell keeps its generated id and still gets its source.
async function addCellWithSource(after, source, name) {
  const id = await addCell(after || '', 'code', false, false);
  if (!id) { window.toast && window.toast('Still loading — try again in a moment', 3000); return null; }
  let cid = id;
  if (name) {
    const want = uniqueCellId(name, id);
    if (want && want !== id) {
      try {
        const st = await api('POST', '/api/cell-rename/' + id, { newid: want });
        if (st && st.cells) { cid = want; renderAll(st); }
      } catch (_) { /* keep the generated id */ }
    }
  }
  applyAck(await api('POST', '/api/cell/' + cid, { source }));   // a receipt now; the push carries the result
  selectCell(cid, true);
  return cid;
}
// A header-safe cell id derived from `base`, not colliding with any existing cell (`self` excluded —
// it's the cell being renamed). Falls back to base_2, base_3, …
function uniqueCellId(base, self) {
  const clean = String(base).replace(/[^A-Za-z0-9_]/g, '_').replace(/^_+|_+$/g, '').toLowerCase();
  if (!clean) return null;
  const taken = new Set(cellIds().filter(x => x !== self));
  if (!taken.has(clean)) return clean;
  for (let i = 2; i < 100; i++) if (!taken.has(clean + '_' + i)) return clean + '_' + i;
  return null;
}

// ⌘/Ctrl-⇧-Enter in edit mode: run (or commit) the cell, then open a fresh code
// cell below and drop into it — the keyboard-driven "next cell" flow.
async function runAndAddBelow(id)    { await runCell(id);       await addCell(id, 'code', false, true); }
async function commitAndAddBelow(id) { await commitSource(id);  await addCell(id, 'code', false, true); }
// Right-click on a ＋ add button → a tiny code/markdown chooser at the cursor. `before` inserts
// ABOVE the reference cell (the top inter-cell gap) instead of below it (the default).
function addMenu(e, cellId, before = false) {
  const m = document.getElementById('addmenu');
  m.innerHTML = '';
  delete m.dataset.owner;   // not a ⋯ menu — a ⋯ click must open over it, not read as "close mine"
  const where = before ? 'above' : 'below';
  [['code', 'Code ' + where], ['md', 'Markdown ' + where], ['web', 'Web widget ' + where],
   ['tool', 'Tool call ' + where]].forEach(([k, label]) => {
    const b = document.createElement('button');
    b.innerHTML = _ic(_KIND_ICON[k]) + '<span></span>';
    b.lastChild.textContent = label;
    b.onclick = () => { hideAddMenu(); addCell(cellId, k, before); }; m.appendChild(b);
  });
  m.style.left = Math.min(e.clientX, window.innerWidth - 180) + 'px';
  m.style.top = Math.min(e.clientY, window.innerHeight - 80) + 'px';
  m.classList.add('show');
}
function hideAddMenu() { document.getElementById('addmenu').classList.remove('show'); }
document.addEventListener('mousedown', e => {
  if (!e.target.closest('#addmenu') && !e.target.closest('.cellgap-add') && !e.target.closest('.cellmore')) hideAddMenu();
});
document.addEventListener('keydown', e => { if (e.key === 'Escape') hideAddMenu(); });

// The cell header's ⋯ menu: every per-cell action the strip leaves out (see cellHeaderInner). It
// shares #addmenu with the add chooser — one popup, one outside-click rule. A second click on the
// same ⋯ closes it. The control picker opened from here anchors to the ⋯ button, since its own strip
// button only exists while it is on.
function cellMenu(e, id) {
  const m = document.getElementById('addmenu');
  const btn = e.currentTarget;
  // The ⋯ button in the cell's header as it is now: a header re-render while the menu is open
  // replaces the button, and a detached one measures at the page corner.
  const liveBtn = () => document.querySelector('#cell-' + CSS.escape(id) + ' .cellmore') || btn;
  if (m.classList.contains('show') && m.dataset.owner === id) { hideAddMenu(); return; }
  const c = _cellById(id);
  if (!c) return;
  const isCode = kindInfo(c.kind).evaluates && !hasBinds(c);   // same rule as the header (cellHeaderInner)
  // Stand-in for the click event the control picker expects: it reads `currentTarget` for placement
  // and calls `stopPropagation`.
  const anchor = { get currentTarget() { return liveBtn(); }, stopPropagation() {} };
  const items = [
    ['plus', 'Add code cell above', () => addCell(id, 'code', true)],
    ['pilcrow', 'Add markdown below', () => addCell(id, 'md')],
    ['arrow-up', 'Move up', () => moveCell(id, 'up')],
    ['arrow-down', 'Move down', () => moveCell(id, 'down')],
    null,
    kindInfo(c.kind).dependency_graph && ['network', 'Focus dependency chain', () => toggleDeps(id)],
    isCode && ['search', c.trace ? 'Open trace inspector' : 'Trace values', () => toggleTrace(id)],
    surfaceableNames(c).length > 0 && ['sliders', 'Surface controls…', () => openControlPicker(id, anchor)],
    isCode && ['pencil', 'Edit source', () => editCellSource(id, c.kind)],
    null,
    // Every other kind a cell can become (CELL_KINDS, view.js); a kind Slate can't edit converts to nothing.
    ...(kindInfo(c.kind).editable ? window.CELL_KINDS.map(x => x.k) : []).filter(k => k !== c.kind).map(k =>
      [_KIND_ICON[k], 'Convert to ' + _KIND_LABEL[k], () => toggleType(id, k)]),
    null,
    ['trash', 'Delete cell', () => delCell(id), 'danger'],
  ].filter(x => x === null || Array.isArray(x));   // null = separator; a gated-off item is falsy
  m.innerHTML = '';
  items.forEach(it => {
    if (it === null) { if (m.lastChild && m.lastChild.tagName !== 'HR') m.appendChild(document.createElement('hr')); return; }
    const [icon, label, run, cls] = it;
    const b = document.createElement('button');
    if (cls) b.className = cls;
    b.innerHTML = _ic(icon) + '<span></span>';
    b.lastChild.textContent = label;
    b.onclick = () => { hideAddMenu(); run(); };
    m.appendChild(b);
  });
  m.dataset.owner = id;
  m.classList.add('show');
  // Right-aligned under the ⋯ button, flipped above it when there is no room below.
  const r = btn.getBoundingClientRect(), mw = m.offsetWidth, mh = m.offsetHeight;
  m.style.left = Math.max(8, Math.min(r.right - mw, window.innerWidth - mw - 8)) + 'px';
  m.style.top = (r.bottom + 4 + mh > window.innerHeight ? Math.max(8, r.top - 4 - mh) : r.bottom + 4) + 'px';
}
document.addEventListener('mousedown', e => { if (!e.target.closest('#ctlpop') && !e.target.closest('.autoctl')) hideControlPicker(); });
document.addEventListener('keydown', e => { if (e.key === 'Escape') hideControlPicker(); });
// A structural edit made FROM an editor changes that cell's source underneath it: a split leaves the
// cell its `before` half, a merge gives it both halves. The editor still holds what it had, and the
// cell is still flagged `edited` — which is precisely the shape of an external divergence, so the
// reconcile flow pops "an external edit (an agent, the file on disk, or another tab) just changed
// this cell" and reports the user's own keystroke back to them.
//
// So tell the editor what it is about to become, before the new state lands. Updating `srcMap` is
// the part that matters: it is the baseline `onDoc` compares against, so setting it first means the
// text change does not re-mark the cell edited on its way through.
function _rebaseline(id, src) {
  if (typeof srcMap !== 'undefined' && srcMap) srcMap[id] = src;
  if (editors[id] && window.edSetText) window.edSetText(id, src);
  const st = window.slateStore;
  if (st && st.clearEdited) st.clearEdited(id);
}
// The same, for an action that rewrites SEVERAL cells at once and hands back the whole notebook:
// undo, redo, Replace All, restoring a version from the timeline. Each of those is this tab asking
// for the change, so the incoming source is the answer and there is nothing to reconcile — but the
// per-cell diff cannot tell them from an agent's edit, and accused one.
//
// Only cells that actually MOVED are touched, so an open editor the action did not rewrite keeps
// its uncommitted text and still reconciles properly if something external lands on it.
function rebaselineAll(state) {
  for (const c of (state && state.cells) || []) {
    const cur = (typeof srcMap !== 'undefined' && srcMap) ? srcMap[c.id] : undefined;
    if (cur !== c.source) _rebaseline(c.id, c.source);
  }
  return state;
}
window.slateRebaseline = _rebaseline;
window.slateRebaselineAll = rebaselineAll;

// Format code cells: the given ids, or every code cell when `ids` is empty. Each cell's text comes
// from its editor, so unsaved edits are formatted with it. The hub says which formatter applies:
// Runic runs on the hub, Fatou runs here and the hub checks what it produced. Authoring applies the
// result as one notebook undo entry, like Replace All. A workbook reader formats only their own
// cells, and the result goes into the editors for them to run.
async function formatCells(ids) {
  const reader = SLATE_IS_APP;
  const all = !ids || !ids.length;
  const sources = {};
  for (const id of all ? cellIds() : ids) {
    const c = window._cellById && window._cellById(id);
    if (c && c.kind === 'code' && (!reader || c.workbook)) sources[id] = window.edText(id);
  }
  if (!Object.keys(sources).length) { window.toast && window.toast('No code cell selected', 2500); return; }
  const fmt = await api('GET', '/api/formatter').catch(() => null);
  const body = { sources };
  if (fmt && fmt.name === 'fatou') {
    let f;
    try { f = await _fatou(); }
    catch (_) { window.toast && window.toast('Fatou could not be loaded', 4000); return; }
    f.setConfig({}, fmt.config || {});
    body.formatted = {};
    for (const id in sources) {
      try { body.formatted[id] = f.formatText({ filePath: 'cell.jl', fileText: sources[id] }); } catch (_) {}
    }
  }
  const r = await api('POST', '/api/format', body).catch(() => null);
  if (!r || r.ok === false) { window.toast && window.toast('Format failed', 3000); return; }
  const edits = {};
  for (const [id, out] of Object.entries(r.formatted || {})) if (out !== sources[id]) edits[id] = out;
  const n = Object.keys(edits).length;
  // A formatter mostly moves whitespace, so a cursor is carried across as the number of
  // non-whitespace characters before it.
  const marks = {};
  for (const id in edits) {
    const v = editors[id];
    if (v) marks[id] = _nonWs(v.state.doc.toString(), v.state.selection.main.head);
  }
  let undoable = false;
  if (n && reader) {
    for (const id in edits) window.edSetText(id, edits[id]);
  } else if (n) {
    let st = null;
    try { st = await api('POST', '/api/cells-replace', { edits, label: `format (${n} ${n === 1 ? 'cell' : 'cells'})` }); }
    catch (_) { window.toast && window.toast('Format failed', 3000); return; }
    undoable = !!(st && st.changed);
    if (st && st.cells) {
      rebaselineAll(st);
      // A cell whose formatted text equals its saved source is not changed on the hub, so the
      // rebaseline above skips it and its editor would keep the unformatted edit.
      for (const id in edits) {
        const c = st.cells.find(x => x.id === id);
        if (c && window.edText(id) !== c.source) _rebaseline(id, c.source);
      }
      renderAll(st);
      if (st.version != null) lastVersion = st.version;
    }
  }
  for (const id in marks) {
    const v = editors[id];
    if (v) v.dispatch({ selection: { anchor: _atNonWs(v.state.doc.toString(), marks[id]) } });
  }
  // Failures in notebook order, so a click on the toast goes to the first one in the document.
  const order = cellIds();
  const bad = Object.entries(r.failed || {}).sort((a, b) => order.indexOf(a[0]) - order.indexOf(b[0]));
  const name = _FMT_NAMES[r.formatter] || r.formatter;
  const msg = bad.length === 1 ? (bad[0][0] ? `${bad[0][0]} not formatted: ${bad[0][1]}` : bad[0][1])
            : bad.length ? `${bad.length} cells not formatted, first ${bad[0][0]}: ${bad[0][1]}`
            : n ? `Formatted ${n} ${n === 1 ? 'cell' : 'cells'} (${name})` + (undoable ? ' · ⌘Z to undo' : '')
            : 'Already formatted';
  const [badId, why] = bad.length ? bad[0] : ['', ''];
  const line = +((/^line (\d+):/.exec(why) || [])[1] || 1);
  const go = badId && window.jumpToCellLine ? () => window.jumpToCellLine(badId, line) : null;
  window.toast && window.toast(msg, bad.length ? 8000 : 2500, '', go);
}
window.formatCells = formatCells;
const _FMT_NAMES = { runic: 'Runic', fatou: 'Fatou' };
// Fatou's WASM build and dprint's host for it, loaded on the first format that needs them and kept.
let _fatouP = null;
function _fatou() {
  return _fatouP || (_fatouP = (async () => {
    const host = await import('/assets/vendor/dprint-formatter/mod.js');
    const r = await fetch('/assets/vendor/fatou/plugin.wasm');
    if (!r.ok) throw new Error('plugin.wasm: ' + r.status);
    return host.createFromBuffer(await r.arrayBuffer());
  })().catch(e => { _fatouP = null; throw e; }));
}
const _nonWs = (s, at) => { let n = 0; for (let i = 0; i < at; i++) if (!/\s/.test(s[i])) n++; return n; };
function _atNonWs(s, n) {
  let i = 0;
  for (; i < s.length && n > 0; i++) if (!/\s/.test(s[i])) n--;
  return i;
}
// What a state push means for ONE cell's open editor.
//
// Pure on purpose: the caller gathers the facts and acts on the verdict. This decision has been wrong
// three times (split and merge, then undo/redo and Replace All, then converting a cell's kind) and each
// time it was unreachable by any test, because it lived inline in the render effect that also swaps
// output, rebuilds control strips and measures visibility. Naming the outcomes is most of the value:
// `settled` used to be an unlabelled fall-through, which is why it was hard to see that it and
// `conflict` are different answers.
//
//   idle         the server's source for this cell did not move
//   placeholder  it moved, but no editor is mounted — only the preview text needs refreshing
//   forward      it moved and the editor has no local edits → adopt the new source
//   settled      it moved and the editor already holds exactly it → nothing to do
//   (idle too)   it is the answer to this tab's own run (`sent`), so typing since then is kept
//   conflict     it moved, the editor has local edits, and they differ from it → ask the user
//
// `hash` is the server's per-cell content hash and is authoritative when both sides have one; the
// string compare is the fallback for a state that predates it.
function reconcileVerdict({ prevSrc, prevHash, source, hash, mine, hasEditor, eq, sent }) {
  const same = eq || ((a, b) => a === b);
  const moved = (hash != null && prevHash != null) ? hash !== prevHash : !same(source, prevSrc);
  if (!moved) return 'idle';
  if (!hasEditor) return 'placeholder';
  // The answer to this tab's own run: what it sent, whatever was typed since.
  if (sent != null && same(source, sent)) return 'idle';
  if (same(mine, prevSrc)) return 'forward';
  return same(mine, source) ? 'settled' : 'conflict';
}
window.slateReconcileVerdict = reconcileVerdict;
// Split a code cell at the editor cursor into two cells.
async function splitCell(id, view) {
  const v = view || editors[id]; if (!v) return;
  const idx = v.state.selection.main.head, val = v.state.doc.toString();
  const before = val.slice(0, idx), after = val.slice(idx);
  _rebaseline(id, before);
  renderAll(await api('POST', '/api/cell-split/' + id, { before, after }));
}
// Merge a cell with the one below it (same kind only); sends current editor text.
// @bind cells ARE mergeable: a cell may hold several @bind statements (they render a combined
// control strip), so consolidating side-by-side control cells into one is exactly the point.
// The server re-analyzes the merged source, so multiple binds are picked up automatically.
async function mergeBelow(id) {
  const ids = cellIds(), i = ids.indexOf(id);
  if (i < 0 || i >= ids.length - 1) return;
  const a = _cellById(id), b = _cellById(ids[i + 1]);
  if (!a || !b || a.kind !== b.kind) return;
  const sa = editors[id] ? edText(id) : (srcMap[id] || '');
  const sb = editors[ids[i + 1]] ? edText(ids[i + 1]) : (srcMap[ids[i + 1]] || '');
  const merged = sa.replace(/\s+$/, '') + '\n' + sb.replace(/^\s+/, '');
  _rebaseline(id, merged);            // same reason as the split: this cell keeps the id
  renderAll(await api('POST', '/api/cell-merge/' + id, { source: merged }));
  selectCell(id, true);
}
// A single cell is named by its id in toasts/labels; multiples are counted ("3 cells").
function _idsLabel(ids) { return ids.length === 1 ? ids[0] : ids.length + ' cells'; }
async function delCell(id) {
  const sel = selectedIds();
  if (sel.length > 1) return delCells(sel);            // multi-selection → delete them all (one undo step)
  const idx = cellIds().indexOf(id);
  renderAll(await api('POST', '/api/cell-delete/' + id));
  const after = cellIds();
  // Select the PREVIOUS cell (idx-1), not the one that shifted up into the gap; clamp so
  // deleting the first cell falls back to the new first. selectCell scrolls it into view.
  after.length ? selectCell(after[Math.min(Math.max(0, idx - 1), after.length - 1)], true) : selectCell(null);
  _toastUndoable('Deleted ' + id);
}
// Delete several cells atomically (multi-select dd / cut). Selects the cell before the first
// removed. `verb` ("delete"/"cut") labels the undo entry so it reads "Undo cut 2 cells". A plain
// delete toasts here; a cut stays silent (cutCells fires its own "cut" toast).
async function delCells(ids, verb) {
  const all = cellIds();
  const firstIdx = Math.min(...ids.map(i => all.indexOf(i)).filter(i => i >= 0));
  renderAll(await api('POST', '/api/cells-delete', { ids, verb: verb || 'delete' }));
  const after = cellIds();
  after.length ? selectCell(after[Math.min(Math.max(0, firstIdx - 1), after.length - 1)], true) : selectCell(null);
  if (verb !== 'cut') _toastUndoable('Deleted ' + _idsLabel(ids));
}
// A toast for an action that has just become the top of the notebook's undo stack, clickable to undo
// it. The click undoes only while that action is still the top: anything done after it would be
// what an undo reverses instead.
function _toastUndoable(msg) {
  const label = nbState && nbState.undoLabel;
  if (!label) { toast(msg, 2000); return; }
  toast(msg + ' · Undo', 5000, '', () => {
    if (nbState && nbState.undoLabel === label) undoNb();
    else toast('Not undone: other changes came after it', 3000);
  });
}
async function moveCell(id, dir)     { renderAll(await api('POST', '/api/cell-move/' + id, { dir })); }
// ── Upstream-dependency navigation (🔗) ───────────────────────────────────────
// Light up a cell's transitive upstream cone — every precursor cell whose code it
// (transitively) reads from, computed client-side from each cell's `deps` (shipped in
// state_json). Lets you SEE what feeds a cell and click a precursor to jump to it.
function _upstreamCone(id) {
  const byId = {}; ((nbState && nbState.cells) || []).forEach(c => byId[c.id] = c);
  const up = new Set(), stack = [id];
  while (stack.length) {
    const c = byId[stack.pop()]; if (!c) continue;
    for (const d of (c.deps || [])) { if (d === id || up.has(d)) continue; up.add(d); stack.push(d); }
  }
  return up;
}
// Transitive @bind controls a cell is affected by: not just the ones it reads directly
// (server-computed `binduses` = (reads ∪ `bind_observable(:name)` names) ∩ bound vars), but any
// whose value flows into it through the dependency graph — e.g. a plot of `data` where
// `data = f(N)` and `N` is an @bind. Union each upstream cell's direct binduses over the cell's
// dependency cone, so a control can be surfaced on a downstream plot even though the plot never
// names it.
function transBinduses(c) {
  if (!c) return [];
  const own = new Set((c.binds || []).map(b => b.name));
  const acc = new Set((c.binduses || []).filter(n => !own.has(n)));
  for (const up of _upstreamCone(c.id)) {
    const u = _cellById(up);
    ((u && u.binduses) || []).forEach(n => { if (!own.has(n)) acc.add(n); });
  }
  return [...acc].sort();
}
// Does this cell render a result (plot/value/table/echart) that controls can pair with?
const _hasResult = c => !!(c && (c.output || (c.echarts && c.echarts.length) || (c.tables && c.tables.length)));
// Names a cell can surface into its control strip: its OWN @bind vars FIRST (only when the cell
// also shows a result — so a mixed plot+@bind cell can fold its own widget into the same strip as
// the external controls; a pure @bind cell stays as-is), then the transitively-affecting external
// binds. This is the picker's/🎛's source list — own + external in one arrangeable strip.
function surfaceableNames(c) {
  if (!c) return [];
  // A `hidden(…)` control is drawn outside the notebook, so it is not offered here — surfacing it
  // would only produce a strip entry the renderer then skips, i.e. a picker that appears to do
  // nothing.
  const own = _hasResult(c) ? (c.binds || []).filter(b => !window.isHiddenBind(b)).map(b => b.name) : [];
  const ext = transBinduses(c).filter(n => !own.includes(n) && !window.isHiddenBindName(n));
  return [...own, ...ext];
}
// Every @bind control declared anywhere in the notebook (unique, notebook order).
function allBindNames() {
  const seen = new Set(), out = [];
  ((nbState && nbState.cells) || []).forEach(c => (c.binds || []).forEach(b => {
    if (!seen.has(b.name)) { seen.add(b.name); out.push(b.name); }
  }));
  return out;
}
// What the 🎛 picker offers a cell: the controls AFFECTING it first (own + transitively-read),
// then every OTHER @bind in the notebook — so you can dock any control (incl. one just created),
// consistent with drag-from-palette. `all` is the full controllable set (for the apply step).
function pickerNames(c) {
  const aff = surfaceableNames(c), affSet = new Set(aff);
  const other = allBindNames().filter(n => !affSet.has(n));
  return { aff, other, all: [...aff, ...other] };
}
// 🔗 → dep-focus: render ONLY this cell's dependency chain (precursors + itself + dependents);
// click again (or Esc) to return to the full notebook. Filtering lives in the Preact <Notebook>.
function toggleDeps(id) { window.slateStore && window.slateStore.setFocus(id); }
// Only from the notebook itself: Escape inside a cell editor means "leave the editor" (and under vim,
// "leave insert mode"), so it must not also drop the focus view out from under you — one press, one
// layer. `ownsKeyEvent` is the same rule the keymap dispatcher applies to every other shortcut.
document.addEventListener('keydown', e => {
  if (e.key !== 'Escape' || (window.slateKeymap && window.slateKeymap.ownsKeyEvent(e))) return;
  if (window.slateStore && window.slateStore.focus.value) window.slateStore.setFocus(null);
});
async function moveCellRel(id, target, before) { renderAll(await api('POST', '/api/cell-move/' + id, { target, before })); }
async function toggleType(id, kind)  {
  // Carry the editor's CURRENT text along with the kind change, so converting (e.g. code→md after
  // Esc, which keeps the text in the editor but never commits it) preserves unsaved edits. Sent in
  // one request so the server converts WITHOUT evaluating — pressing m/y must not run the code yet.
  const body = { kind };
  if (window.editors[id]) body.source = edText(id);
  // The server may hand back a source DIFFERENT from the one sent: converting out of a web cell
  // unwraps the `@web(...)` skin (`set_kind!`). With an uncommitted edit open that lands as an
  // editor matching neither its baseline nor the incoming text, which is the shape of an external
  // edit, so the convert accused an agent of it. Rebaseline, the way undo and split already do.
  renderAll(rebaselineAll(await api('POST', '/api/cell-type/' + id, body)));
}
async function undoNb() {
  const s = await api('POST', '/api/undo'); renderAll(rebaselineAll(s));
  if (!(s && s.undid)) return;
  // Clickable to redo, while what was undone is still the top of the redo stack.
  const label = s.redoLabel;
  toast('Undid ' + s.undid + (label ? ' · Redo' : ''), label ? 4000 : 2000, '', label ? () => {
    if (nbState && nbState.redoLabel === label) redoNb();
    else toast('Not redone: other changes came after it', 3000);
  } : null);
}
async function redoNb() { const s = await api('POST', '/api/redo'); renderAll(rebaselineAll(s)); if (s && s.redid) toast('Redid ' + s.redid, 2000); }
// ── Cell clipboard: copy / cut / paste (command-mode c / x / v) ────────────────
// An internal clipboard of {kind, source} cells, mirrored to localStorage so you can copy
// cells in one notebook tab and paste them into another. The .jl source is ALSO written to the
// system clipboard (best-effort) so a copy can be pasted into an editor. Paste inserts below the
// active cell; the pasted cells land STALE (not auto-run) and become the new selection.
const CLIP_KEY = 'slateClipboard';
function _writeClip(cells) { try { localStorage.setItem(CLIP_KEY, JSON.stringify(cells)); } catch (e) {} }
function _readClip() { try { return JSON.parse(localStorage.getItem(CLIP_KEY) || 'null'); } catch (e) { return null; } }
function _cellsData(ids) {
  const want = new Set(ids);                           // preserve notebook order, take live editor text
  return ((nbState && nbState.cells) || []).filter(c => want.has(c.id)).map(c => ({
    kind: c.kind, source: editors[c.id] ? edText(c.id) : (srcMap[c.id] || c.source || '')
  }));
}
function copyCells(silent) {
  const ids = selectedIds(); if (!ids.length) return;
  const data = _cellsData(ids); _writeClip(data);
  // Best effort: it is refused when the page is not focused or the permission is denied.
  navigator.clipboard?.writeText(data.map(c => c.source).join('\n\n')).catch(() => {});
  if (!silent) toast(_idsLabel(ids) + ' copied', 2000);
}
async function cutCells() {
  const ids = selectedIds(); if (!ids.length) return;
  copyCells(true); await delCells(ids, 'cut');      // silent copy + silent delete — one "cut" toast
  toast(_idsLabel(ids) + ' cut', 2000);
}
async function pasteCells() {
  const clip = _readClip(); if (!clip || !clip.length) { toast('Clipboard is empty', 2000); return; }
  const after = selectedId || (cellIds().slice(-1)[0] || '');
  const oldIds = new Set(cellIds());
  const state = await api('POST', '/api/cells-paste', { after, cells: clip });
  renderAll(state);
  const neu = (state.cells || []).map(c => c.id).filter(id => !oldIds.has(id));
  if (neu.length) {
    selectedId = neu[neu.length - 1]; anchorId = neu[0];
    window.slateStore && window.slateStore.setSelection(neu, selectedId);
    requestAnimationFrame(() => requestAnimationFrame(() => {
      const el = document.getElementById('cell-' + neu[0]); if (el) el.scrollIntoView({ block: 'nearest' });
    }));
  }
  toast((neu.length ? _idsLabel(neu) : clip.length + ' cell' + (clip.length === 1 ? '' : 's')) + ' pasted', 2000);
}
