// ── History (time machine) ──────────────────────────────────────────────────
// Durable, append-only edit history. The rail lists every checkpoint, each marked
// by its source (human / agent / external / restore / open / · auto-draft); selecting one shows
// a line-diff of that step against its parent, and you can restore (non-destructive)
// or ▶ replay the whole buildup. Sources are fetched lazily and cached by hash.
let histEntries = [], histCurrent = '', histSel = '', histReplaying = false;
const _histSrcCache = {};
// Sprite icon (see _ic) per history source; `auto` saves wear a dim dot.
const _HIST_ICON = { browser:'user', agent:'bot', external:'file-text', restore:'rotate-ccw', open:'folder-open' };
const _histIcon = src => _HIST_ICON[src] ? _ic(_HIST_ICON[src]) : src === 'auto' ? '·' : '•';
function _reltime(ts) {
  const s = Math.max(0, Date.now() / 1000 - ts);
  if (s < 60) return Math.floor(s) + 's ago';
  if (s < 3600) return Math.floor(s / 60) + 'm ago';
  if (s < 86400) return Math.floor(s / 3600) + 'h ago';
  return Math.floor(s / 86400) + 'd ago';
}
// ── Packages panel ────────────────────────────────────────────────────────────
// List + add/remove the notebook project's dependencies (the worker's active env).
// Add/remove installs/uninstalls then re-runs cells, so a `using` lights up live.
let _pkgManageable = false;
function togglePackages() {
  const p = document.getElementById('pkgpanel'); p.classList.toggle('open');
  if (p.classList.contains('open')) loadPackages();
}
async function loadPackages() {
  const r = await api('GET', '/api/packages') || {};
  _pkgManageable = !!r.manageable;
  const byName = (a, b) => a.name.localeCompare(b.name);
  const nb = (r.notebook || []).slice().sort(byName);
  const parent = (r.parent || []).slice().sort(byName);
  document.getElementById('pkgstatus').textContent =
    nb.length + ' notebook' + (parent.length ? ' · ' + parent.length + ' from parent' : (r.detached ? ' · detached' : '')) +
    // Unmanageable means an in-process kernel, which is a statement about WHERE cells run, not about
    // whether the notebook sits in a project — a standalone notebook can have a parent project and
    // still be read-only here, because there is no worker env to add into.
    (_pkgManageable ? '' : ' · read-only (runs in-process)');
  const inp = document.getElementById('pkgin'); inp.disabled = !_pkgManageable;
  // Provenance badge: flag a dep that points at something machine-specific rather than a pinned
  // registry release — a dev'd local checkout ("dev", won't resolve elsewhere unless the source
  // travels) or a git URL ("git", pinned to a rev). Registry deps show just their version.
  const srcBadge = p =>
    p.source === 'path' ? `<span class="pkgsrc path" title="local dev checkout — ${_esc(p.origin || '')}\n(machine-specific: won't resolve on another machine unless the source travels)">dev</span>`
    : p.source === 'git' ? `<span class="pkgsrc git" title="git — ${_esc(p.origin || '')}">git</span>`
    : '';
  const row = (p, removable) =>
    `<div class="pkgrow"><span class="pkgname">${_esc(p.name)}</span>${srcBadge(p)}<span class="pkgver">${_esc(p.version || '')}</span>` +
    (removable ? `<button class="cdel" onclick="pkgRm(${window.slateJsArg(p.name)})" title="remove">✕</button>` : '') + '</div>';
  let html = '';
  html += `<div class="pkggrouphdr">Notebook${r.detached ? ' (detached — all deps)' : ' adds'}</div>`;
  html += nb.length ? nb.map(p => row(p, _pkgManageable)).join('') : '<div class="phint">No notebook-specific packages yet.</div>';
  if (parent.length) {
    html += `<div class="pkggrouphdr">Parent project <span class="pkgpath">${_esc(window.PLATFORM.baseOf(r.parentPath || ''))}</span></div>`;
    html += parent.map(p => row(p, false)).join('');
  }
  // What each region's sysimage holds: those packages are loaded before any cell there runs.
  for (const si of (r.sysimages || [])) {
    html += `<div class="pkggrouphdr">Sysimage · ${_esc(si.region)}${si.built ? ` <span class="pkgpath">${si.total} packages with dependencies</span>` : ''}</div>`;
    if (!si.built) { html += '<div class="phint">Not built yet: it is built when the region is prepared.</div>'; continue; }
    html += si.packages.map(p => {
      const tag = p.clash ? `<span class="pkgsrc clash" title="this notebook resolves ${_esc(p.notebook)}, so its workers on ${_esc(si.region)} start without the image">notebook has ${_esc(p.notebook)}</span>`
        : !p.notebook && !p.slate ? `<span class="pkgsrc only" title="not in this notebook's environment: it loads only in cells on ${_esc(si.region)}">image only</span>`
        : p.slate ? `<span class="pkgsrc slate" title="Slate's own worker packages, in every image">slate</span>` : '';
      const ver = p.path ? 'path' : (p.version || '');
      return `<div class="pkgrow"><span class="pkgname">${_esc(p.name)}</span>${tag}<span class="pkgver">${_esc(ver)}</span></div>`;
    }).join('');
  }
  document.getElementById('pkglist').innerHTML = html;
}
async function pkgAdd() {
  if (!_pkgManageable) return;
  const inp = document.getElementById('pkgin'), name = inp.value.trim(); if (!name) return;
  if (!await confirmDark('Add package “' + name + '” to this notebook’s project? It is installed (may precompile) and the notebook re-runs.', 'Add')) return;
  inp.value = '';
  // Block the notebook with the shared install modal — the worker is frozen while it resolves/precompiles.
  const stop = window.startPkgInstall ? window.startPkgInstall('Installing <b>' + _esc(name) + '</b> → notebook') : () => {};
  const r = await api('POST', '/api/package', { op: 'add', name });
  stop();
  if (r && r.ok === false) { window._pkgInstallFail ? window._pkgInstallFail(r.message) : await alertDark('Add failed:\n' + (r.message || '?')); }
  else window.hidePkgInstalling && window.hidePkgInstalling();
  loadPackages();
}
async function pkgRm(name) {
  if (!await confirmDark('Remove package “' + name + '” from this notebook’s project?', 'Remove', 'danger')) return;
  document.getElementById('pkgstatus').textContent = 'removing ' + name + '…';
  const r = await api('POST', '/api/package', { op: 'rm', name });
  if (r && r.ok === false) await alertDark('Remove failed:\n' + (r.message || '?'));
  loadPackages();
}
// Package-name completion: a custom dropdown anchored under the input (a native <datalist>
// renders its popup off to the side and unbounded — it drifts over the panel). Fetches registry
// matches as you type; ↑/↓ move, ↵ picks the highlighted one (else adds what's typed), click
// picks, esc/blur hides. The list is scrollable + height-capped so a flood of matches stays put.
const _pkgsug = () => document.getElementById('pkgsug');
let _pkgCands = [], _pkgSel = -1;
function _pkgPaintSug() {
  const el = _pkgsug();
  if (!_pkgCands.length) { el.style.display = 'none'; el.innerHTML = ''; return; }
  el.innerHTML = _pkgCands.map((n, i) => `<div class="${i === _pkgSel ? 'on' : ''}" data-i="${i}">${_esc(n)}</div>`).join('');
  el.style.display = '';
  if (_pkgSel >= 0 && el.children[_pkgSel]) el.children[_pkgSel].scrollIntoView({ block: 'nearest' });
}
function _pkgHideSug() { _pkgCands = []; _pkgSel = -1; _pkgPaintSug(); }
function _pkgPick(i) {
  const n = _pkgCands[i]; if (n == null) return;
  const inp = document.getElementById('pkgin'); inp.value = n; _pkgHideSug(); inp.focus();
}
const _pkgComplete = debounce(async () => {
  const q = document.getElementById('pkgin').value.trim();
  if (q.length < 2) { _pkgHideSug(); return; }
  let names = [];
  try { const r = await api('GET', '/api/pkg-complete?q=' + encodeURIComponent(q)); names = (r && r.names) || []; } catch (_) {}
  _pkgCands = names; _pkgSel = -1; _pkgPaintSug();
}, 160);
document.getElementById('pkgin').addEventListener('input', _pkgComplete);
document.getElementById('pkgin').addEventListener('keydown', e => {
  const open = _pkgCands.length > 0;
  if (e.key === 'ArrowDown' && open) { e.preventDefault(); _pkgSel = Math.min(_pkgSel + 1, _pkgCands.length - 1); _pkgPaintSug(); }
  else if (e.key === 'ArrowUp' && open) { e.preventDefault(); _pkgSel = Math.max(_pkgSel - 1, 0); _pkgPaintSug(); }
  else if (e.key === 'Enter') { e.preventDefault(); (open && _pkgSel >= 0) ? _pkgPick(_pkgSel) : (_pkgHideSug(), pkgAdd()); }
  else if (e.key === 'Escape' && open) { e.preventDefault(); _pkgHideSug(); }
});
_pkgsug().addEventListener('mousedown', e => { const d = e.target.closest('div[data-i]'); if (d) { e.preventDefault(); _pkgPick(+d.dataset.i); } });
document.getElementById('pkgin').addEventListener('blur', () => setTimeout(_pkgHideSug, 120));

// ── Topbar ☰ overflow menu ──────────────────────────────────────────────────
function toggleTopMenu(e) { if (e) e.stopPropagation(); document.getElementById('topmenu').classList.toggle('open'); }
function closeTopMenu() { document.getElementById('topmenu').classList.remove('open'); }
document.addEventListener('click', e => { if (!e.target.closest('.menuwrap')) closeTopMenu(); });

let _histPoll = null;
async function toggleHistory() {
  const p = document.getElementById('histpanel'); p.classList.toggle('open');
  if (p.classList.contains('open')) {
    await loadHistory();
    // Light poll so the rail also reflects the user's own browser edits (which
    // don't fire SSE). Cheap GET; paused during replay.
    _histPoll = _histPoll || setInterval(() => { if (!histReplaying) loadHistory(); }, 3000);
  } else if (_histPoll) { clearInterval(_histPoll); _histPoll = null; }
}
async function loadHistory() {
  const r = await api('GET', '/api/history');
  histEntries = (r && r.entries) || []; histCurrent = (r && r.current) || '';
  document.getElementById('histcount').textContent = histEntries.length + ' steps';
  renderHistList();
}
function renderHistList() {
  const el = document.getElementById('histlist');
  // newest first
  el.innerHTML = histEntries.slice().reverse().map(e => {
    const cur = e.hash === histCurrent ? ' cur' : '', sel = e.hash === histSel ? ' sel' : '';
    const draft = e.kind === 'draft' ? ' draft' : '';
    const icon = _histIcon(e.source);
    return `<div class="hrow${cur}${sel}${draft}" onclick="histSelect('${e.hash}')">
      <span class="hsrc">${icon}</span>
      <span class="hlabel">${_esc(e.label)}${cur ? ' · now' : ''}</span>
      <span class="htime">${_reltime(e.ts)}</span></div>`;
  }).join('');
}
async function _histSrc(hash) {
  if (_histSrcCache[hash] != null) return _histSrcCache[hash];
  const r = await api('GET', '/api/history/' + hash);
  return (_histSrcCache[hash] = (r && r.source) || '');
}
// Minimal LCS line-diff → array of {t:'add'|'del'|'ctx', s}.
function _lineDiff(a, b) {
  const A = a.split('\n'), B = b.split('\n'), n = A.length, m = B.length;
  const C = Array.from({ length: n + 1 }, () => new Int32Array(m + 1));
  for (let i = n - 1; i >= 0; i--) for (let j = m - 1; j >= 0; j--)
    C[i][j] = A[i] === B[j] ? C[i + 1][j + 1] + 1 : Math.max(C[i + 1][j], C[i][j + 1]);
  const out = []; let i = 0, j = 0;
  while (i < n && j < m) {
    if (A[i] === B[j]) { out.push({ t: 'ctx', s: A[i] }); i++; j++; }
    else if (C[i + 1][j] >= C[i][j + 1]) { out.push({ t: 'del', s: A[i] }); i++; }
    else { out.push({ t: 'add', s: B[j] }); j++; }
  }
  while (i < n) out.push({ t: 'del', s: A[i++] });
  while (j < m) out.push({ t: 'add', s: B[j++] });
  return out;
}
// Collapse long runs of unchanged (ctx) lines to `n` lines of context around each change, so the
// diff shows the CHANGES — not the whole notebook. Dropped runs become a `{t:'gap', n}` marker.
function _collapseDiff(diff, n = 3) {
  const keep = new Array(diff.length).fill(false);
  diff.forEach((d, i) => {
    if (d.t !== 'ctx') for (let k = Math.max(0, i - n); k <= Math.min(diff.length - 1, i + n); k++) keep[k] = true;
  });
  const out = []; let gap = 0;
  for (let i = 0; i < diff.length; i++) {
    if (keep[i]) { if (gap) { out.push({ t: 'gap', n: gap }); gap = 0; } out.push(diff[i]); }
    else gap++;
  }
  if (gap) out.push({ t: 'gap', n: gap });
  return out;
}
async function histSelect(hash) {
  histSel = hash; renderHistList();
  const idx = histEntries.findIndex(e => e.hash === hash);
  const e = histEntries[idx]; if (!e) return;
  const cur = await _histSrc(hash);
  const parent = idx > 0 ? await _histSrc(histEntries[idx - 1].hash) : '';
  const raw = _lineDiff(parent, cur);
  const changed = raw.some(d => d.t !== 'ctx');
  const diff = !changed ? '<span class="dl gap">no textual change</span>'
    : _collapseDiff(raw).map(d =>
        d.t === 'gap'
          ? `<span class="dl gap">⋯ ${d.n} unchanged line${d.n === 1 ? '' : 's'} ⋯</span>`
          : `<span class="dl ${d.t}">${d.t === 'add' ? '+' : d.t === 'del' ? '-' : ' '} ${_esc(d.s)}</span>`).join('');
  const isCur = hash === histCurrent;
  document.getElementById('histprev').innerHTML =
    `<div class="pvhead"><span>${_histIcon(e.source)} ${_esc(e.label)}</span>
       ${isCur ? '<span class="hint">current state</span>'
               : `<button class="hbtn" onclick="histRestore('${hash}')">↩ Restore this version</button>`}</div>${diff}`;
}
async function histRestore(hash) {
  const st = await api('POST', '/api/history/restore', { hash });
  // Rebaseline before rendering: restoring a version is this tab rewriting its own cells, so an
  // open editor over one of them has nothing to reconcile — see `slateRebaselineAll`.
  if (st && st.cells) {
    window.slateRebaselineAll && window.slateRebaselineAll(st);
    renderAll(st); lastVersion = st.version;
  }
  await loadHistory(); histSelect(histCurrent);
}
async function histReplay() {
  const btn = document.getElementById('histplay');
  if (histReplaying) { histReplaying = false; return; }
  if (!histEntries.length) return;
  const label = btn.innerHTML;   // the idle "Replay" label, restored when the replay ends
  histReplaying = true; btn.innerHTML = _ic('square') + ' Stop'; btn.classList.add('stop');
  for (const e of histEntries) {
    if (!histReplaying) break;
    await histSelect(e.hash);
    document.querySelector('.hrow.sel')?.scrollIntoView({ block: 'nearest' });
    await new Promise(r => setTimeout(r, 850));
  }
  histReplaying = false; btn.innerHTML = label; btn.classList.remove('stop');
}

// ── Source-reload banner (parent /src hot-reload) ─────────────────────────────
// Persistent, top-left. The change detector is best-effort (~file-granular), so rather than
// silently trust it we keep this up until the user acts: run our guess (the stale cells), or
// re-run the whole notebook (safe). Parse errors show a red, button-less variant.
function hideSrcBanner() { const b = document.getElementById('srcbanner'); b.style.display = 'none'; b.innerHTML = ''; _srcWatch = null; }
// The banner asks for a run, so a run answers it, whoever makes it: once the cells it marked stale
// have all run (an agent running them, ⇧⏎ on each), it closes. With no cells named, it closes after
// the first run that starts while it is up. `ids` is the stale set when it appeared.
let _srcWatch = null;   // { ids: Set, began: bool } while the reload banner is up
function _watchSrcBanner(n) {
  const cells = (typeof nbState !== 'undefined' && nbState && nbState.cells) || [];
  const ids = n > 0 ? cells.filter(c => c.state === 'stale' || c.state === 'edited').map(c => c.id) : [];
  _srcWatch = { ids: new Set(ids), began: false };
}
window.checkSrcBanner = function (state) {
  const w = _srcWatch;
  if (!w) return;
  const running = typeof window._runActive === 'function' && window._runActive();
  if (w.ids.size) {
    const pending = ((state && state.cells) || []).some(c => w.ids.has(c.id) && (c.state === 'stale' || c.state === 'edited'));
    if (!pending && !running) hideSrcBanner();
  } else {
    if (running) w.began = true;
    else if (w.began) hideSrcBanner();
  }
};
function showSrcReload(n) {
  const b = document.getElementById('srcbanner'); b.className = 'srcbanner';
  // n>0: we mapped the edit to cells (Run affected, or Re-run all to be safe). n===0: a source def
  // changed but we couldn't pin it to any cell — never stay silent; lead with Re-run all.
  const msg = n > 0
    ? `${_ic('refresh')} <b>Project source changed</b> — ~${n} cell${n === 1 ? '' : 's'} likely affected (our guess may be incomplete).`
    : `${_ic('refresh')} <b>Project source changed</b> — couldn't tell which cells; re-run all to be safe.`;
  b.innerHTML =
    `<span class="msg">${msg}</span>` +
    (n > 0 ? `<button class="primary" id="srcrunaff">Run affected (${n})</button>` : '') +
    `<button class="${n > 0 ? '' : 'primary'}" id="srcrunall">Re-run all (safe)</button>` +
    `<button class="x" title="dismiss">✕</button>`;
  b.style.display = 'flex';
  b.querySelector('.x').onclick = hideSrcBanner;
  const aff = b.querySelector('#srcrunaff');
  if (aff) aff.onclick = async () => { hideSrcBanner(); updateStates(await api('POST', '/api/run', {})); };
  b.querySelector('#srcrunall').onclick = async () => { hideSrcBanner(); updateStates(await api('POST', '/api/rerun-all', {})); };
}
function showSrcError(msg) {
  const b = document.getElementById('srcbanner'); b.className = 'srcbanner err';
  b.innerHTML = `<span class="msg">${_ic('alert')} <b>Source didn’t compile</b> — ${_esc(msg)}</span>` +
    `<button class="x" title="dismiss">✕</button>`;
  b.style.display = 'flex';
  b.querySelector('.x').onclick = hideSrcBanner;
}

// ── Connection liveness (detect disconnect → modal → reconnect + resync) ──────
// When the server restarts (or the network drops), requests silently fail and a cell can
// sit on "running" forever. We surface it: a failed fetch (api()) or a dropped SSE arms a
// short grace timer; if we don't recover, a blocking modal informs and waits.
//
// We DON'T trust EventSource's built-in retry: once the HTTP server is back but the
// notebook isn't re-registered yet, the SSE returns 404, and a browser EventSource treats
// any 4xx as fatal and gives up PERMANENTLY. So instead we actively poll /api/state while
// down; the notebook id is stable (derived from the filename), so the moment it's
// re-registered the poll succeeds — then we open a FRESH SSE and resync. In-editor edits
// survive (CodeMirror is created once, never reset on re-render), so a resync only
// refreshes badges/outputs/controls; the user's unsaved source stays put, ready to re-run.
const _GRACE_MS = 1200, _PROBE_MS = 1500;
let _es = null, _connDown = false, _modalShown = false, _graceTimer = null, _probeTimer = null;
const _REOPEN_WATCH_MS = 3000;   // while closed, how often to check whether it is open again
let _closedByHub = false;   // a deliberate close (SSE "closed:") — no reconnect, no auto-reopen
// A deliberate close from the hub (slate.close / the TUI's [c]): back up in-flight edits,
// stand down ALL recovery (the auto-reopen would respawn the notebook), and show the
// closed overlay. Reopening restores the backed-up edits via the normal reconcile path.
function _notebookClosed() {
  if (_closedByHub) return;
  _closedByHub = true;
  window.backupEdits && window.backupEdits();
  if (_es) { try { _es.close(); } catch (_) {} _es = null; }
  clearTimeout(_graceTimer); clearInterval(_probeTimer); _graceTimer = _probeTimer = null;
  _connDown = false;
  const dm = document.getElementById('disconnmodal'); if (dm) dm.style.display = 'none';
  const m = document.getElementById('closedmodal'); if (m) m.style.display = 'flex';
  // Someone else (an agent, another tab) may open it again: come back when they do. Only watch,
  // never reopen, so a deliberate close stays closed.
  const watch = setInterval(async () => {
    try { if ((await fetch(_apipath('/api/state'))).ok) { clearInterval(watch); location.reload(); } } catch (_) {}
  }, _REOPEN_WATCH_MS);
}
// The overlay's button: ask the server to re-open the file we remember, then reload —
// the boot path re-syncs and reconcileBackup() restores any backed-up unsaved edits.
async function reopenClosed() {
  let path = null;
  try { path = localStorage.getItem('slate:path:' + NB_ID); } catch (_) {}
  if (path) {
    let d = null;
    try { d = await slateOpenPath(path); } catch (_) {}
    if (!d) { location.href = '/'; return; }     // not opened (an update declined): back to the front page
  }
  location.reload();
}
// Trouble detected. Arm a grace timer (show the modal only if we don't bounce back quickly)
// and start actively polling for recovery. Idempotent while already handling a drop.
function _onConnTrouble() {
  if (_connDown || _closedByHub) return;
  _connDown = true;
  window.backupEdits && window.backupEdits();     // snapshot in-flight edits immediately, before any reload/restart loses them
  _graceTimer = setTimeout(() => { if (_connDown) { _modalShown = true; const m = document.getElementById('disconnmodal'); if (m) m.style.display = 'flex'; } }, _GRACE_MS);
  _probeTimer = setInterval(_probe, _PROBE_MS);
  _probe();                                      // try immediately too (covers a one-off blip)
}
// Update the modal's live status line — tells the user WHERE recovery is (down → re-opening →
// starting worker → done) instead of an opaque spinner.
function _setConnStatus(text) { const el = document.getElementById('dm-status'); if (el) el.textContent = text; }
// Probe the server and report the phase. We only DISMISS once the server answers AND the worker is
// live — a fresh start has to re-open the notebook and spin up its kernel, and we surface each step.
async function _probe() {
  if (!_connDown || _closedByHub) return;
  let r;
  try { r = await fetch(_apipath('/api/state')); }
  catch (_) { _setConnStatus('Waiting for the server to come back online…'); return; }   // no response — still down
  let state = null;
  if (r.status === 404) {                          // server is up but the notebook isn't registered yet
    _setConnStatus('Server is back — re-opening the notebook and starting the worker…');
    state = await _reopenByPath();                 // blocks while the notebook loads + its kernel spins up
  } else if (r.ok) {
    try { state = await r.json(); } catch (_) { return; }
  } else { _setConnStatus('Waiting for the server…'); return; }
  if (!state || !_connDown) return;                // nothing usable, or a concurrent probe already recovered
  // The HTTP server answered with usable state — get the user BACK INTO the notebook immediately,
  // even if a background run (hydrating) or worker boot is still finishing. Those stream in live (the
  // hydrating banner + `celldone:` patches + a version bump on completion) rather than trapping the
  // user behind a modal.
  const w = state.worker || {};
  _connDown = false;
  clearTimeout(_graceTimer); clearInterval(_probeTimer); _graceTimer = _probeTimer = null;
  connectLive();                                 // fresh SSE — the old one gave up on the 404
  // Drop the per-cell payload highwater marks BEFORE the resync. The server we just reached may be a
  // RESTARTED one, whose revision counter began again at zero; a client still holding marks from the
  // previous process would read every payload as older than what it has and quietly ignore all of
  // them — a notebook that looks connected and never updates again. (See `revIsNew` in view.js.)
  window.slateResetCellRevs && window.slateResetCellRevs();
  updateStates(state);                           // resync (editors preserved)
  window.reconcileBackup && window.reconcileBackup(state);   // if boot 404'd, restore unsaved edits now that we have state
  if (_modalShown) {
    const m = document.getElementById('disconnmodal'); if (m) m.style.display = 'none';
    const msg = state.hydrating ? 'Reconnected — finishing the run in the background…'
              : (w.kind === 'inproc' || w.connected) ? 'Reconnected — worker live, synced'
              : 'Reconnected — worker still starting…';
    toast(msg, 3000, 'ok');
  }
  _modalShown = false;
}
// Server is up but doesn't have this notebook (empty registry after a restart). Ask it to
// re-open the file we remembered from the last good state — the empty registry yields the same
// (filename-stem) id, so our /n/<id> URL resolves again — then read the freshly-loaded state.
async function _reopenByPath() {
  let path = null;
  try { path = localStorage.getItem('slate:path:' + NB_ID); } catch (_) {}
  if (!path) return null;                          // never saw a good state — can't know the path
  try {
    const d = await slateOpenPath(path);
    if (!d) return null;
    const st = await fetch(_apipath('/api/state'));
    return st.ok ? st.json() : null;
  } catch (_) { return null; }
}
// Back-compat alias used by api()'s catch.
const _showDisconnect = _onConnTrouble;

// ── Custom per-cell live streams (slate_emit → slateOnStream) ─────────────────────────────────────
// A cell that renders a custom JS widget (via @asset) can receive a low-latency stream of its own
// data with NO recompute / NO output-swap: its Julia calls `slate_emit(channel, data)`, and its
// asset JS registers a handler here with `slateOnStream(channel, data => …)`. One handler per
// channel (a re-rendered cell re-registers, replacing the closure — which points at the renderer
// instance kept on `window`, so state persists). `onCellStream` (the SSE dispatcher above) fans a
// `cellstream:` frame to the channel's handler. Returns an unsubscribe fn.
window.__slateStream = window.__slateStream || {};
window.slateOnStream = function (channel, fn) {
  window.__slateStream[channel] = fn;
  return () => { if (window.__slateStream[channel] === fn) delete window.__slateStream[channel]; };
};
window.slateOffStream = function (channel) { delete window.__slateStream[channel]; };
window.onCellStream = function (channel, data) {
  const fn = window.__slateStream[channel];
  if (fn) { try { fn(data); } catch (e) { console.error('slateOnStream handler failed:', channel, e); } }
};

// ── Fragment lifetime, browser side ───────────────────────────────────────────────────────────────
// Re-running a cell builds a NEW output fragment and drops the old nodes — but nothing tells the old
// fragment's JAVASCRIPT that it is over. A requestAnimationFrame recursion, a setInterval, an
// observer or a GL context set up by asset JS keeps running for the life of the PAGE.
//
// Usually that is invisible waste. It stops being invisible the moment the orphan talks back to
// Julia, because channel names are stable across re-runs: a dead fragment's `slateCall` is answered
// by the LIVE cell's handler, so two fragments drive one view and the visible one jumps between
// them — while the controls, wired to the new fragment, cannot stop the old. Each re-run adds
// another. Julia-side cleanup (`slate_on_cleanup`) cannot catch this: the orphan holds no stale
// session, it is using a live and correctly-registered channel. Only the browser knows its node is
// gone, so the retirement has to happen here.
//
// `node.isConnected` is the signal, with one wrinkle worth encoding once rather than rediscovering:
// asset JS frequently runs BEFORE its own nodes are in the document (which is why fragments look
// themselves up by id on a retry), so a bare `!isConnected` test retires the loop at birth and the
// widget never starts. Alive means "attached, OR not attached YET" — only attached-then-detached is
// dead.
window.slateFragmentAlive = function (node) {
  let seen = false;
  return () => {
    if (!node) return false;
    if (node.isConnected) { seen = true; return true; }
    return !seen;                      // still booting, not yet abandoned
  };
};

// A requestAnimationFrame loop that retires with `node`. Return false from `fn` to stop early.
// Returns a cancel function. Prefer this to a bare rAF recursion in any fragment-owned JS.
window.slateRaf = function (node, fn) {
  const alive = window.slateFragmentAlive(node);
  let id = 0, stopped = false;
  const tick = (t) => {
    if (stopped || !alive()) return;
    let go = true;
    try { go = fn(t); } catch (e) { console.error('slateRaf callback failed:', e); return; }
    if (go === false) return;
    id = requestAnimationFrame(tick);
  };
  id = requestAnimationFrame(tick);
  return () => { stopped = true; if (id) cancelAnimationFrame(id); };
};

// Fire `fn` once, after `node` has been attached and then removed — for releasing what a rAF loop
// cannot release itself (a GL context, a socket, a worker). Polled on a timer rather than rAF
// deliberately: rAF is suspended in a hidden tab, and teardown should not wait for the user to look
// at the page. Returns a cancel function.
window.slateOnFragmentDispose = function (node, fn, periodMs) {
  const alive = window.slateFragmentAlive(node);
  const h = setInterval(() => {
    if (alive()) return;
    clearInterval(h);
    try { fn(); } catch (e) { console.error('slateOnFragmentDispose handler failed:', e); }
  }, periodMs || 1000);
  return () => clearInterval(h);
};

// ── Worker-reset notification ────────────────────────────────────────────────
// The worker underneath this page was replaced (restart / fresh namespace). Anything the page holds ON
// BEHALF OF that worker is now orphaned — a live renderer's sessions and their stream subscriptions point
// at channels whose receiver died with the process, so every message the page sends there fails and the
// renderer sits there waiting. Only the page can drop that state, and only the server knows the
// generation changed, so it says so (`workerreset:`) and whoever set the state up tears it down here.
// Handlers run ONCE per reset and are then dropped: they belong to the worker generation that registered
// them, so a re-registration by the new generation is what re-arms this.
//
// GENERATION-GATED. A page that booted against generation N holds nothing from any earlier worker, so a
// reset for N or lower is not its business — and acting on it is actively destructive: the handlers tear
// down sessions this page just established (Bonito's `close_session` removes their DOM outright, so the
// figure vanishes rather than merely stalling). Only a reset NEWER than our boot generation applies.
window.__slateWorkerResetHandlers = window.__slateWorkerResetHandlers || [];
window.slateOnWorkerReset = function (fn) { window.__slateWorkerResetHandlers.push(fn); };
window.onWorkerReset = function (gen) {
  const boot = (window.__slateState || {}).workerGen;
  if (typeof boot === 'number' && typeof gen === 'number' && gen <= boot) return;   // predates this page
  const fns = window.__slateWorkerResetHandlers;
  window.__slateWorkerResetHandlers = [];
  fns.forEach(fn => { try { fn(); } catch (e) { console.error('slateOnWorkerReset handler failed:', e); } });
};

// Cell patches from the server are applied once per frame. A run of many cells (a worker restart
// re-runs the notebook) streams one `celldone:` per cell, and each patch re-renders the page and
// forces a layout of the whole document; applied one by one they block the page for seconds.
// Queued, a burst costs one render. The latest payload for a cell wins (`patchCells` also drops
// stale revisions), and each `celldone:` still reports its cell's status, after the patch lands.
const _patchQueue = new Map();
const _doneQueue = [];
let _patchPending = false;
function _queuePatch(cells, done) {
  (cells || []).forEach(c => _patchQueue.set(c.id, c));
  if (done) _doneQueue.push(done);
  if (_patchPending) return;
  _patchPending = true;
  // a hidden tab gets no animation frames
  if (document.hidden) setTimeout(_flushPatches, 50);
  else requestAnimationFrame(_flushPatches);
}
function _flushPatches() {
  _patchPending = false;
  const cells = [..._patchQueue.values()];
  _patchQueue.clear();
  const done = _doneQueue.splice(0);
  try { patchCells(cells); } catch (_) {}
  done.forEach(c => { try { window.onCellDone && window.onCellDone(c); } catch (_) {} });
}

// Instant push: the server streams the version over SSE and bumps it only on
// external (file) changes, so the browser's own edits never trigger a re-render.
function connectLive() {
  if (_es) { try { _es.close(); } catch (_) {} }
  const es = _es = new EventSource(_apipath('/api/events'));
  es.onopen = () => { if (_connDown) _probe(); };   // SSE back → confirm via state + dismiss
  es.onerror = () => { if (es.readyState !== EventSource.OPEN) _onConnTrouble(); };   // dropped
  es.onmessage = async (e) => {
    if (e.data.startsWith('closed:')) { _notebookClosed(); return; }   // deliberate close — overlay, no auto-reopen
    if (e.data.startsWith('agent:')) { try { agentEvent(JSON.parse(e.data.slice(6))); } catch (_) {} return; }
    if (e.data.startsWith('refresh:')) { try { _queuePatch(JSON.parse(e.data.slice(8)).cells); } catch (_) {} return; }   // targeted: only the changed cells, inline
    if (e.data.startsWith('runbatch:')) { const _rb = e.data.slice(9).split(':'); window.onRunBatch && window.onRunBatch(parseInt(_rb[0], 10) || 0, _rb[1] === '1'); return; }   // N cells about to run (+ whether it STARTS a run) → stable k/N
    if (e.data.startsWith('cellpre:')) { try { const r = JSON.parse(e.data.slice(8)); window.onCellPre && window.onCellPre(r.index, r.cell); } catch (_) {} return; }   // agent add/edit: show the (stale) cell BEFORE its eval finishes
    if (e.data.startsWith('cellrun:')) { try { const r = JSON.parse(e.data.slice(8)); window.onCellRun && window.onCellRun(r); } catch (_) {} return; }   // {id,rev} — a cell started running (live status)
    if (e.data.startsWith('celldone:')) { try { const c = JSON.parse(e.data.slice(9)); _queuePatch([c], c); } catch (_) {} return; }   // a cell finished — patch + status
    if (e.data.startsWith('cellprog:')) { try { const p = JSON.parse(e.data.slice(9)); window.onCellProgress && window.onCellProgress(p); } catch (_) {} return; }   // {cid,frac,msg,id,done} — one bar per (cell, id)
    if (e.data.startsWith('cellout:')) { try { const p = JSON.parse(e.data.slice(8)); window.onCellOutput && window.onCellOutput(p); } catch (_) {} return; }   // {cid,out,err} — a RUNNING cell's output so far (cooked text)
    if (e.data.startsWith('cellstream:')) { try { const p = JSON.parse(e.data.slice(11)); window.onCellStream && window.onCellStream(p.channel, p.data); } catch (_) {} return; }   // slate_emit(channel,data) → a cell's custom JS renderer
    if (e.data.startsWith('profile:')) { try { window.onProfilePush && window.onProfilePush(JSON.parse(e.data.slice(8))); } catch (_) {} return; }
    if (e.data.startsWith('debug:')) { try { window.onDebugPush && window.onDebugPush(JSON.parse(e.data.slice(6))); } catch (_) {} return; }   // the debug session moved — by anyone's hand, including an agent's
    // Any specialist: asked, arrived, signed off (carries `role`). Fanned out to every subscriber
    // rather than one handler: a blocked question can belong to the debugger's pane or to the chat,
    // depending on who asked, and both surfaces have to be listening at once.
    if (e.data.startsWith('specialist:')) { try { const p = JSON.parse(e.data.slice(11)); for (const h of (window.slateSpecialistSubs || [])) { try { h(p); } catch (_) {} } } catch (_) {} return; }
    if (e.data.startsWith('inspect:')) { try { const r = JSON.parse(e.data.slice(8)); window._slateInspect && window._slateInspect(r.reqid, r.cell); } catch (_) {} return; }   // slate.inspect: capture this cell for the agent
    if (e.data.startsWith('inspectmany:')) { try { const r = JSON.parse(e.data.slice(12)); window._slateInspectMany && window._slateInspectMany(r.reqid, r.cells, r.theme); } catch (_) {} return; }   // PDF export: every HTML-output cell, one round-trip
    if (e.data.startsWith('js:')) { try { const r = JSON.parse(e.data.slice(3)); window._slateEvalJs && window._slateEvalJs(r.reqid, r.code); } catch (_) {} return; }   // slate.eval_js: run agent JS in this tab
    if (e.data.startsWith('sshauth-result:')) { try { window.onSshAuthResult && window.onSshAuthResult(JSON.parse(e.data.slice(15))); } catch (_) {} return; }   // a login ended, and whether it worked (its prompts arrive as facts)
    if (e.data.startsWith('compfig:')) { try { const r = JSON.parse(e.data.slice(8)); window._slateComponentFig && window._slateComponentFig(r.reqid, r.cell, r.slot, r.theme); } catch (_) {} return; }   // PDF export: capture a mounted component as a figure
    if (e.data.startsWith('exportprog:')) { try { window.onExportProgress && window.onExportProgress(JSON.parse(e.data.slice(11)).cell); } catch (_) {} return; }   // a chart is being rendered live for PDF/Typst export
    if (e.data.startsWith('mesh-consent:')) { try { window.onMeshConsent && window.onMeshConsent(JSON.parse(e.data.slice(13))); } catch (_) {} return; }   // §5.1: a new cross-host pair needs a consented SSH mesh
    if (e.data.startsWith('regionprep:')) { try { window.onRegionPrep && window.onRegionPrep(JSON.parse(e.data.slice(11))); } catch (_) {} return; }   // a region cell waits for its region to be prepared
    if (e.data.startsWith('allocnotice:')) { try { window.onAllocNotice && window.onAllocNotice(JSON.parse(e.data.slice(12))); } catch (_) {} return; }   // a region's node is about to go, or has gone
    if (e.data.startsWith('allocevent:')) { try { window.onAllocEvent && window.onAllocEvent(JSON.parse(e.data.slice(11))); } catch (_) {} return; }   // a region's node was kept or released, from here or elsewhere
    if (e.data.startsWith('probe-progress:')) { try { window.onProbeProgress && window.onProbeProgress(JSON.parse(e.data.slice(15))); } catch (_) {} return; }   // recalculate: per-pair i/n probe progress → peer-plan panel status
    if (e.data.startsWith('mesh-build:')) { try { window.onMeshBuild && window.onMeshBuild(JSON.parse(e.data.slice(11))); } catch (_) {} return; }   // arming the mesh: per-pair i/n keygen/grant progress → consent popup
    if (e.data.startsWith('xfer:')) { try { window.onXfer && window.onXfer(JSON.parse(e.data.slice(5))); } catch (_) {} return; }   // a value moving between zones (dag.js)
    if (e.data.startsWith('collabhubs:')) { window.onCollabHubs && window.onCollabHubs(); return; }   // the room's hubs or the asks on this one changed
    if (e.data.startsWith('bringup:')) { window.onBringup && window.onBringup(e.data.slice(8)); return; }               // worker bring-up: raw instantiate/precompile line → banner build log
    if (e.data.startsWith('prepare:')) { window.onPrepare && window.onPrepare(e.data.slice(8)); return; }               // structured env-prep status → "Preparing packages" banner (phase/k-N/pkg)
    if (e.data.startsWith('workerreset:')) { window.onWorkerReset && window.onWorkerReset(parseInt(e.data.slice(12), 10)); return; }   // worker replaced → drop page state held for the old one (generation-gated)
    if (e.data.startsWith('scratchclear:')) { window.onScratchClear && window.onScratchClear(); return; }               // scratchpad emptied
    if (e.data.startsWith('scratch:')) { try { window.onScratchCell && window.onScratchCell(JSON.parse(e.data.slice(8))); } catch (_) {} return; }   // a slate.eval scratch cell (running/done)
    if (e.data === 'refresh') { updateStates(await api('GET', '/api/state')); return; }   // (fallback) full pull
    if (e.data.startsWith('srcreload:')) {   // parent /src hot-reload (Revise): show the persistent banner
      const n = parseInt(e.data.slice(10), 10) || 0;
      updateStates(await api('GET', '/api/state'));   // reflect our guessed stale marks
      showSrcReload(n);
      _watchSrcBanner(n);
      return;
    }
    if (e.data.startsWith('srcerror:')) {    // a /src save didn't parse — Revise couldn't apply it
      showSrcError(e.data.slice(9));
      return;
    }
    const v = parseInt(e.data, 10);
    if (!isNaN(v) && v !== lastVersion) { lastVersion = v; renderAll(await api('GET', '/api/state')); }
    // Keep the history rail fresh while it's open (agent turns, external edits).
    if (document.getElementById('histpanel').classList.contains('open') && !histReplaying) loadHistory();
  };
}

// ── Scratchpad panel ──────────────────────────────────────────────────────────
// Renders the in-memory scratch cells (slate.eval) the server streams over `scratch:` / `scratchclear:`.
// Read-only: source + the server-rendered output HTML (text, value reprs, and STATIC images — Makie
// plots come through as <img>). Interactive ECharts/paged tables aren't wired here (flagged instead) —
// scratch is for throwaway diagnostics, kept out of the document. `state.scratch` seeds it on load.
let _scratchCells = [], _scUnread = 0;
function _scPanelOpen() { const p = document.getElementById('scratchpanel'); return !!(p && p.classList.contains('open')); }
function _scBadge(st) {
  return st === 'running' ? '<span class="scspin"></span>'
       : st === 'errored' ? `<span class="scx">${_ic('alert')}</span>` : '<span class="scok">✓</span>';
}
// "just now" / "2m ago" / "3h ago". Relative rather than a clock time because the question a
// scratchpad answers is "is this the run I just did, or one from before lunch?" — and a wall clock
// makes the reader do that subtraction themselves.
function _scAgo(ms) {
  if (!ms) return '';
  const s = Math.max(0, (Date.now() - ms) / 1000);
  if (s < 5) return 'just now';
  if (s < 60) return Math.floor(s) + 's ago';
  if (s < 3600) return Math.floor(s / 60) + 'm ago';
  if (s < 86400) return Math.floor(s / 3600) + 'h ago';
  return Math.floor(s / 86400) + 'd ago';
}
function _scCellHtml(c) {
  const st = c.state || 'fresh';
  const dur = c.duration != null ? window.slateDuration(c.duration) : '';
  const ago = c.ranAt ? '<span class="scago" data-ranat="' + c.ranAt + '">' + _esc(_scAgo(c.ranAt)) + '</span>' : '';
  const rich = ((c.echarts && c.echarts.length) || (c.tables && c.tables.length))
    ? '<div class="scnote">interactive output — run it in a real cell to see the chart/table</div>' : '';
  return '<div class="sccell sc-' + _esc(st) + '">' +
    '<div class="schdr">' + _scBadge(st) + '<span class="scdur">' + _esc(dur) + '</span>' + ago + '</div>' +
    '<pre class="scsrc">' + _esc(c.source) + '</pre>' +
    '<div class="scout">' + (c.output || '') + '</div>' + rich + '</div>';
}
function _scRender() {
  const b = document.getElementById('scratchbody'); if (!b) return;
  // NEWEST FIRST. The input sits at the top of the panel, so appending put each result furthest
  // from the thing that produced it and made every run start with a scroll. Reversing also means a
  // long-running history costs nothing to ignore: it grows downward, out of the way.
  const ordered = _scratchCells.slice().reverse();
  // The empty state has to name whoever is actually looking at it. In a workbook that's a student
  // with an editor above this panel; telling them about agents and `slate.eval` describes a tool
  // they don't have and a workflow they're not in.
  const empty = (typeof SLATE_IS_WORKBOOK !== 'undefined' && SLATE_IS_WORKBOOK)
    ? '<div class="scempty">Nothing run yet. Type Julia above and press ⇧⏎ — results appear here, and nothing you do in the scratchpad changes the document.</div>'
    : '<div class="scempty">No scratch evals yet. Agents use <code>slate.eval</code> for throwaway diagnostics — they land here, out of the document.</div>';
  b.innerHTML = ordered.length ? ordered.map(_scCellHtml).join('') : empty;
  b.scrollTop = 0;   // newest is at the top, and that is what a new result should show
  _scWireImages(b);
  _scUpdateChrome();
}
// The labels above go stale by construction: "just now" is only true for five seconds. Re-stamping
// the spans in place (rather than re-rendering) keeps scroll position and any open lightbox intact.
// 30s is fine — the shortest bucket a stale label can misreport by is a minute.
setInterval(() => {
  const p = document.getElementById('scratchpanel');
  if (!p || !p.classList.contains('open')) return;   // nothing to keep honest while it's closed
  p.querySelectorAll('.scago[data-ranat]').forEach(el => {
    el.textContent = _scAgo(Number(el.dataset.ranat) || 0);
  });
}, 30000);

// Topbar "🧪 scratch" pill + menu-item badge — the always-visible signal that a slate.eval is
// running in the worker (it holds the eval mutex, so cell runs are paused meanwhile).
function _scUpdateChrome() {
  const running = _scratchCells.filter(c => (c.state || '') === 'running').length;
  const ind = document.getElementById('scratchrun');
  if (ind) {
    ind.style.display = (running || _scUnread) ? '' : 'none';        // notification: running OR unviewed evals
    ind.classList.toggle('sc-running', running > 0);                 // pulse the dot only while actually running
    const _lbl = ind.querySelector('.scrlabel');
    if (_lbl) _lbl.textContent = running ? 'scratch' : (_scUnread + ' new');
  }
  const btn = document.getElementById('scratchbtn');
  if (btn) btn.dataset.count = _scUnread ? String(_scUnread) : '';   // NEW since last viewed, not the total
}
// Scratch output images render as thumbnails; click → the full-window image view (imgzoom.js).
function _scWireImages(b) {
  b.querySelectorAll('.scout img').forEach(img => {
    if (img._scwired) return; img._scwired = true;
    img.classList.add('scthumb');
    img.title = 'click to enlarge';
    img.addEventListener('click', () => window.slateImageView(img.currentSrc || img.src, 'scratch output'));
  });
}
window.onScratchCell = function (cell) {
  if (!cell || !cell.id) return;
  const i = _scratchCells.findIndex(c => c.id === cell.id);
  const isNew = i < 0;
  if (i >= 0) _scratchCells[i] = cell; else _scratchCells.push(cell);
  if (_scratchCells.length > 50) _scratchCells = _scratchCells.slice(-50);
  if (isNew && !_scPanelOpen()) _scUnread++;              // a NEW eval while the panel is closed → unread
  _scRender();
};
window.onScratchClear = function () { _scratchCells = []; _scUnread = 0; _scRender(); };
window.loadScratch = function (cells) { _scratchCells = Array.isArray(cells) ? cells.slice() : []; _scRender(); };
window.toggleScratch = function () {
  const p = document.getElementById('scratchpanel'); if (!p) return;
  p.classList.toggle('open');
  if (p.classList.contains('open')) { _scUnread = 0; _scUpdateChrome(); }   // viewing clears the unread badge
};
window.clearScratch = function () {
  try { fetch(_apipath('/api/scratch/clear'), { method: 'POST' }); } catch (_) {}
  _scratchCells = []; _scRender();                               // optimistic; server broadcast confirms
};

// ── Open panels light up the button that opens them ──────────────────────────────────────────
// The side panels (Files / Controls / Agent / History) slide in from the right and
// look alike, so with one open there was nothing to say WHICH, and nothing to say that the button
// you pressed is also the button that closes it. Each opener carries `data-panel="<panel id>"`
// (notebook.html) and gets `.panelon` for as long as that panel is open.
//
// Driven by a MutationObserver on the panel rather than by the toggles: several of them are opened
// from more than one place (agent.js reveals its panel directly when a message arrives, a `.pclose`
// button closes it, the ☰ menu opens two of them), so reflecting the panel's OWN state is the only
// version that cannot fall out of sync. It also needs no change to the five toggle functions, which
// live in four different files.
(function () {
  const buttons = [...document.querySelectorAll('[data-panel]')];
  if (!buttons.length) return;
  const sync = () => {
    for (const b of buttons) {
      const p = document.getElementById(b.dataset.panel);
      b.classList.toggle('panelon', !!(p && p.classList.contains('open')));
    }
  };
  for (const b of buttons) {
    const p = document.getElementById(b.dataset.panel);
    if (p) new MutationObserver(sync).observe(p, { attributes: true, attributeFilter: ['class'] });
  }
  sync();
})();
