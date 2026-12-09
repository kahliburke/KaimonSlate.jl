// This notebook's hub id, from the /n/<id> URL; all API/SSE paths are scoped to it.
const NB_ID = decodeURIComponent((location.pathname.match(/^\/n\/([^\/]+)/) || ['', ''])[1]);
const _apipath = p => p.replace(/^\/api\//, '/api/' + NB_ID + '/');

// `window.slateEscHtml`, the front end's one HTML escaper, is defined in esc.js and loaded before
// this file.

// Is this page an APP (server_app.jl)? Read from the bootstrap object the server injects into
// <head>, so it is true from the very first script — `body.app` is only added on DOMContentLoaded
// and is therefore useless to anything that can run earlier.
//
// An app's server refuses the authoring API, so any BACKGROUND caller that keeps polling one of
// those routes doesn't just fail — it fails repeatedly, filling a reader's console with 403s and
// making a working app look broken to anyone who opens dev tools. The fix belongs at the callers:
// they should not be asking for authoring facilities on a page that has none.
const SLATE_IS_APP = !!(window.__SLATE_APP__ && window.__SLATE_APP__.on);
// A workbook is an app whose `workbook`-tagged cells the reader writes (server_app.jl). Anything
// that switches off FOR an app has to ask whether it meant "no editors" — because here there are.
const SLATE_IS_WORKBOOK = SLATE_IS_APP && !!window.__SLATE_APP__.workbook;

const editors = {};
const charts = {};            // cell id -> [echarts instances]
const tableState = {};        // cell id -> [{sort,filter,page,pageSize} per table] (view prefs, sticky)
const srcMap = {};            // cell id -> raw source (for markdown editing)
let nbState = null;           // latest notebook state (drives the controls palette)
// What a kind of cell does, from the kind table the hub stamps into the page (`kind_table` in
// engine.jl): `kindInfo(c.kind).evaluates`. A kind the table does not name can do nothing.
const _NO_KIND = Object.freeze({});
function kindInfo(kind) { return (window.__SLATE_KINDS__ || {})[kind] || _NO_KIND; }
window.kindInfo = kindInfo;
// Min delay (ms) between live recomputes while dragging a control. Persisted.
let updateMs = Math.max(0, parseInt(localStorage.getItem('slateUpdateMs') ?? '200', 10) || 0);
let lastVersion = -1;

// Lightweight transient notification (upper-left corner); stacks, auto-dismisses. `onClick`, when
// given, makes the toast clickable: it runs and the toast goes.
function toast(msg, ms = 4500, kind = '', onClick = null) {
  let host = document.getElementById('toasts');
  if (!host) { host = document.createElement('div'); host.id = 'toasts'; document.body.appendChild(host); }
  const t = document.createElement('div'); t.className = 'toast' + (kind ? ' ' + kind : ''); t.textContent = msg;
  const dismiss = () => { t.classList.remove('show'); setTimeout(() => t.remove(), 300); };
  if (typeof onClick === 'function') {
    t.classList.add('act');
    t.addEventListener('click', () => { dismiss(); onClick(); });
  }
  host.appendChild(t);
  requestAnimationFrame(() => t.classList.add('show'));
  setTimeout(dismiss, ms);
}

const mdHtml = c => c.output || '<em class="phantom">empty markdown — double-click to edit</em>';
const srcEditInner = () => '<textarea></textarea><div class="mdhint">⇧⏎ commit · esc cancel</div>';

// Strip the interactive-only chrome from a chart spec for a clean, static, publication render.
// ECharts has no "publication mode" flag — what reads as on-screen controls are spec components:
// the toolbox icon row, brush selection handles, and the dataZoom *slider* bar. We blank those for
// the exported figure while preserving the data, axes, legend, and the current zoom window (so the
// printed range matches what's on screen). Shallow-clones — never mutates the live spec, so the
// on-screen chart keeps its controls.
function _pubSpec(spec) {
  const s = Object.assign({}, spec);
  s.animation = false;                                              // capture the settled state
  if (s.toolbox) s.toolbox = Object.assign({}, s.toolbox, { show: false });
  if (s.brush) s.brush = undefined;
  if (s.dataZoom != null)                                           // keep start/end range, drop the slider UI
    s.dataZoom = [].concat(s.dataZoom).map(d => Object.assign({}, d, { show: false }));
  return s;
}

// Capture a cell's (first) ECharts canvas as a PNG and stash it server-side, so the
// agent's slate_view — and future PDF export — get a uniform image for client-rendered
// charts, the same way CairoMakie figures come through. Debounced so animation settles
// and reactive ticks don't spam; raw fetch so it doesn't pulse the busy indicator.
const _snapPending = {};
// ECharts draws into either a <canvas> or an <svg> child — ask the DOM rather than a painter
// internal, which is a zrender detail that moves between versions.
const _isSvgChart = inst => { try { return !!inst.getDom().querySelector('svg'); } catch (_) { return false; } };
const _snapUnwait = {};   // cellId → stops waiting for that chart's `finished`
window._cancelSnap = cellId => {
  clearTimeout(_snapPending[cellId]); delete _snapPending[cellId];
  if (_snapUnwait[cellId]) { _snapUnwait[cellId](); delete _snapUnwait[cellId]; }
};
function _snapCell(cellId, insts, spec) {
  // The snapshot exists for the AGENT's slate_view and for PDF export — neither of which an app
  // has. Skipping saves a repeated 403 on every settle AND the `getDataURL` that precedes it,
  // which rasterises the whole chart at 2× before we'd have thrown the result away.
  if (SLATE_IS_APP) return;
  window._cancelSnap(cellId);
  const inst = insts[0]; if (!inst) return;
  // Taken once the chart reports it has drawn everything, its entrance animation included (ECharts'
  // `finished`), after a short settle; or after a fixed wait if that never comes. A hidden tab does
  // not animate, so there it waits for the tab to be shown. A fixed delay alone caught charts with
  // their series not yet drawn.
  const settle = (ms) => { clearTimeout(_snapPending[cellId]); _snapPending[cellId] = setTimeout(shoot, ms); };
  const done = () => { if (!document.hidden) { unwait(); settle(150); } };
  const shown = () => { if (!document.hidden) settle(2500); };
  const unwait = () => {
    try { inst.off('finished', done); } catch (_) {}
    document.removeEventListener('visibilitychange', shown);
    _snapUnwait[cellId] === unwait && delete _snapUnwait[cellId];
  };
  inst.on('finished', done); document.addEventListener('visibilitychange', shown); _snapUnwait[cellId] = unwait;
  document.hidden || settle(2500);
  function shoot() {
    delete _snapPending[cellId];
    if (document.hidden) return;                      // shown again: `shown` sets the wait going
    unwait();
    if (inst.isDisposed && inst.isDisposed()) return;
    // `getDataURL({type:'png'})` reads the raster backing, which an SVG-rendered instance does not
    // have — so it cannot return a PNG, and posting whatever it does return would store a non-image
    // under a PNG's name. Skipping degrades cleanly: PDF export re-renders the spec on demand
    // (`_renderChartSvg`), and slate_view is left without an image for this cell. Rasterising
    // offscreen instead would not help — a reader on SVG is usually there BECAUSE canvas is broken
    // in their browser, so the offscreen capture would come back blank too.
    if (_isSvgChart(inst)) return;
    let png = '';
    // PNG (dark theme) → matches the live UI for the agent's slate_view, AND is the PDF-export
    // fallback for this cell. We used to ALSO eagerly re-render the spec offscreen as vector SVG
    // (twice — light + dark theme) on every settle, "just in case" a PDF export happened later.
    // For a large chart (a downsampled matrix heatmap can be tens of thousands of points) that's
    // an expensive SVG DOM tree built repeatedly for an export that may never happen — real
    // memory cost paid on every update, not just when exporting. `_figure_for_export`
    // (export_typst.jl) already falls back cleanly to this PNG when no SVG snapshot exists, so
    // dropping the eager SVG render costs nothing but export-time vector crispness for ECharts
    // figures specifically (Makie figures already export true vector PDF separately).
    // Match the page colour of the chart's palette (not a hardcoded dark) so the PNG fallback reads
    // correctly on a light export too; charts declare a transparent bg, so without an explicit fill
    // they'd come through with none. On a deck page the charts can take the deck's figure palette.
    const _bg = (_chartPalette && _themeVarsFor(_chartPalette)['--bg']) ||
                getComputedStyle(document.documentElement).getPropertyValue('--bg').trim() || '#0e1116';
    try { png = (inst.getDataURL({ type: 'png', pixelRatio: 2, backgroundColor: _bg }) || '').split(',')[1] || ''; } catch (_) {}
    if (png) fetch(_apipath('/api/snapshot'), { method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ cell: cellId, image: png }) }).catch(() => {});
  }
}

// ON-DEMAND vector SVG for one cell, called via `request_live_eval` (server_snapshots.jl) only
// when a PDF/Typst export actually needs it — the replacement for the eager per-settle render
// `_snapCell` used to do. Re-renders the spec offscreen (same technique as before, just invoked
// rarely instead of on every chart update) and disposes immediately; nothing is retained after
// this returns. `themeName` is the Slate palette to render in (e.g. "midnight"/"daylight"/"nord")
// — read straight from its stylesheet rule, so the export theme is honored REGARDLESS of the theme
// the live UI is currently showing. Returns an SVG string, or '' if the cell has no live chart.
window._renderChartSvg = function (cellId, themeName) {
  const cells = ((window.__slateState || window.nbState || {}).cells) || [];
  const cell = cells.find(c => c.id === cellId);
  const spec = cell && cell.echarts && cell.echarts[0];
  if (!spec) return '';
  const inst = (window.charts && window.charts[cellId] && window.charts[cellId][0]) || null;
  const w = (inst && inst.getWidth()) || (spec.__size && spec.__size.width) || 640;
  const h = (inst && inst.getHeight()) || (spec.__size && spec.__size.height) || 400;
  return _chartSvg(spec, themeName, w, h, null);
};
// The chart `index` (from 0) of the `{{ }}` values of the markdown cell `cellId`, as SVG at `width` ×
// `height` px: the column of the chart in the export. A height that the chart sets (`height=`) stays.
// With `present`, the chart has the slide styling of the live deck at `--u` 1 (slides.js
// `_deckChartOpts`).
window._renderInterpChartSvg = function (cellId, themeName, index, width, height, present) {
  const cells = ((window.__slateState || window.nbState || {}).cells) || [];
  const cell = cells.find(c => c.id === cellId);
  const spec = cell && cell.echarts && cell.echarts[index];
  if (!spec) return '';
  const sz = spec.__size || {};
  const extra = present ? window._deckChartOpts(spec) : null;
  return _chartSvg(spec, themeName, width, (typeof sz.height === 'number' && sz.height) || height, extra);
};
// Draw `spec` offscreen as SVG at `w` × `h` px in the palette `themeName`, with the option `extra`
// merged over it. '' on an error.
function _chartSvg(spec, themeName, w, h, extra) {
  const pub = _pubSpec(spec);
  const vars = _themeVarsFor(themeName);
  const bg = vars['--bg'] || '#ffffff';                          // the target palette's page colour
  let off = null, div = null;
  try {
    div = document.createElement('div');
    div.style.cssText = 'position:absolute;left:-99999px;top:0;width:' + w + 'px;height:' + h + 'px;';
    document.body.appendChild(div);
    echarts.registerTheme('__export', _slateEchartsThemeFrom((n, d) => vars[n] || d));
    off = echarts.init(div, '__export', { renderer: 'svg', width: w, height: h });
    off.setOption(Object.assign({ backgroundColor: bg }, pub));
    if (extra) off.setOption(extra);
    return off.renderToSVGString();
  } catch (_) { return ''; }
  finally { if (off) { try { off.dispose(); } catch (_) {} } if (div) div.remove(); }
}

// Geo maps: a spec may carry `registerMap` — {name, url} (or a list) declaring GeoJSON the chart
// needs (Slate serves a vendored world at /assets/maps/world.json). Each map is fetched + passed to
// echarts.registerMap ONCE per page (in-flight promise shared); setOption waits on it so a geo chart
// renders complete on first paint. The key is stripped before setOption (it isn't an ECharts option).
const _mapRegistry = {};                             // name → Promise (registration done/in flight)
function _ensureMaps(spec) {
  const reqs = spec && spec.registerMap ? [].concat(spec.registerMap) : [];
  return Promise.all(reqs.map(r => {
    if (!r || !r.name || !r.url || (echarts.getMap && echarts.getMap(r.name))) return Promise.resolve();
    if (!_mapRegistry[r.name])
      _mapRegistry[r.name] = fetch(r.url).then(x => x.json())
        .then(j => echarts.registerMap(r.name, j))
        .catch(() => { delete _mapRegistry[r.name]; });   // failed fetch → retry on a later render
    return _mapRegistry[r.name];
  }));
}
// ── `__light` / `__dark`: per-mode option overrides ─────────────────────────────────────────────
// A chart's theme already follows the page, but a colour the chart sets itself is fixed. A chart
// that needs its own colours per mode puts them under `__light` and `__dark`; the one for the mode
// it is drawn in is merged over the option. The mode is read from the surface the chart sits on (the
// lightness of the `--bg` it inherits), so a live notebook, an exported page and a docs site that
// toggles light and dark all decide it the same way. Objects merge key by key, arrays of objects
// merge by index (so `series: [{…}]` reaches series 0), and anything else is replaced.
function _slateDarkSurface(el) {
  const v = getComputedStyle(el || document.documentElement).getPropertyValue('--bg').trim();
  let r, g, b, m;
  if ((m = /^#([0-9a-f]{3}|[0-9a-f]{6})$/i.exec(v))) {
    const h = m[1].length === 3 ? m[1].split('').map(c => c + c).join('') : m[1];
    r = parseInt(h.slice(0, 2), 16); g = parseInt(h.slice(2, 4), 16); b = parseInt(h.slice(4, 6), 16);
  } else if ((m = /rgba?\(\s*([\d.]+)[ ,]+([\d.]+)[ ,]+([\d.]+)/i.exec(v))) {
    r = +m[1]; g = +m[2]; b = +m[3];
  } else return false;
  return (0.2126 * r + 0.7152 * g + 0.0722 * b) / 255 < 0.5;
}
function _slateDeepMerge(a, b) {
  const isObj = x => x !== null && typeof x === 'object' && !Array.isArray(x);
  if (Array.isArray(a) && Array.isArray(b) && b.length && b.every(isObj))
    return a.map((x, i) => i < b.length ? _slateDeepMerge(x, b[i]) : x).concat(b.slice(a.length));
  if (isObj(a) && isObj(b)) {
    const r = Object.assign({}, a);
    for (const k in b) r[k] = (k in a) ? _slateDeepMerge(a[k], b[k]) : b[k];
    return r;
  }
  return b;
}
function _slateForMode(o, dark) {
  if (!o || (!o.__light && !o.__dark)) return o;
  const over = dark ? o.__dark : o.__light;
  const c = Object.assign({}, o);
  delete c.__light; delete c.__dark;
  return over ? _slateDeepMerge(c, over) : c;
}

// ECharts fills `{@[n]}` and `{@name}` (a data item's dimensions) in label templates but not in
// tooltip ones, and a spec written in Julia cannot pass a function. A tooltip `formatter` string that
// uses them becomes a function here that fills them in, along with `{a}`, `{b}` and `{c}` as ECharts
// defines them. The mirror for exported pages is `_EXPORT_MODE_JS`.
function _slateFillTip(tpl, p) {
  const v = Array.isArray(p.value) ? p.value : [p.value];
  const dims = p.dimensionNames || [];
  const esc = window.slateEscHtml;
  return tpl.replace(/\{@\[(\d+)\]\}/g, (_, i) => esc(v[+i]))
    .replace(/\{@([^}]+)\}/g, (_, n) => { const i = dims.indexOf(n); return i < 0 ? '' : esc(v[i]); })
    .replace(/\{a\}/g, () => esc(p.seriesName)).replace(/\{b\}/g, () => esc(p.name))
    .replace(/\{c\}/g, () => esc(Array.isArray(p.value) ? p.value.join(', ') : p.value));
}
const _slateHasTipTpl = t => !!t && typeof t === 'object' && typeof t.formatter === 'string' && t.formatter.indexOf('{@') >= 0;
function _slateTipTemplate(t) {
  if (!_slateHasTipTpl(t)) return t;
  const tpl = t.formatter;
  return Object.assign({}, t, { formatter: ps => (Array.isArray(ps) ? ps : [ps]).map(p => _slateFillTip(tpl, p)).join('<br/>') });
}
function _slateTipTemplates(o) {
  if (!o) return o;
  const series = Array.isArray(o.series) ? o.series : null;
  const top = Array.isArray(o.tooltip) ? o.tooltip.some(_slateHasTipTpl) : _slateHasTipTpl(o.tooltip);
  if (!top && !(series && series.some(s => s && _slateHasTipTpl(s.tooltip)))) return o;
  const c = Object.assign({}, o);
  if (top) c.tooltip = Array.isArray(o.tooltip) ? o.tooltip.map(_slateTipTemplate) : _slateTipTemplate(o.tooltip);
  if (series) c.series = series.map(s => s && _slateHasTipTpl(s.tooltip) ? Object.assign({}, s, { tooltip: _slateTipTemplate(s.tooltip) }) : s);
  return c;
}

// Strip the keys that ride ALONG on a spec but are not ECharts options — sizing, script prereqs, map
// registrations, and the per-series `@replay` mark. ECharts carries an unknown key into its option
// model rather than rejecting it, so they come off at the one place every setOption goes through.
// The per-mode overrides are resolved here too, against the page the notebook is shown on.
function _sansMaps(s) {
  if (!s) return s;
  s = _slateTipTemplates(_slateForMode(s, _slateDarkSurface(document.documentElement)));
  const marked = Array.isArray(s.series) && s.series.some(x => x && (x.__replay || x.__valuefmt));
  if (!s.registerMap && !s.__size && !s.requireScripts && !s.__valuefmt && !s.__select && !s.__renderer && !marked) return s;
  const c = Object.assign({}, s);
  delete c.registerMap; delete c.__size; delete c.requireScripts; delete c.__select; delete c.__renderer;
  // Shallow-copy only the series that carry a mark — the DATA arrays are shared, not cloned, so this
  // stays cheap on a spec holding a few thousand points.
  if (marked) c.series = s.series.map(x => {
    if (!x || (!x.__replay && !x.__valuefmt)) return x;
    const y = Object.assign({}, x);
    delete y.__replay;
    if (y.__valuefmt) {
      // Per-series formatting lives on the series' own tooltip, which is what lets one chart mix
      // units — a percentage series beside a currency one.
      y.tooltip = Object.assign({}, y.tooltip, { valueFormatter: _valueFormatter(y.__valuefmt) });
      delete y.__valuefmt;
    }
    return y;
  });
  if (c.__valuefmt) {
    c.tooltip = Object.assign({}, c.tooltip, { valueFormatter: _valueFormatter(c.__valuefmt) });
    delete c.__valuefmt;
  }
  return c;
}

// `valuefmt` — the DATA half of tooltip number formatting (see echarts_dsl.jl `_valuefmt_wire`).
// ECharts wants a FUNCTION here, and a Slate spec is JSON with no reviver, so the spec crosses as
// a format object and becomes a function at the one place every setOption goes through. It reuses
// `fmtCell`, the same renderer the tables use, so a number is formatted identically whether it
// appears in a table cell or a chart tooltip. Guarded: an unformattable value falls back to its
// plain string rather than rendering "undefined" or throwing inside ECharts' tooltip path — a
// throw there wedges the axisPointer rather than failing visibly.
function _valueFormatter(fmt) {
  return function (v) {
    if (v == null || v === '') return '—';
    try { return fmtCell(v, fmt); } catch (_) { return String(v); }
  };
}

// Package-vendored front-end libraries (SlateExtensionsBase `provide_assets!`): a spec may carry
// `requireScripts` — a URL (or list of them) for JS that must load before the chart renders. The
// motivating case is echarts-gl, which registers the `globe`/`surface`/`bar3D`/`scatter3D` series
// types onto the global `echarts`; a 3D chart that `setOption`s before it loads blanks on an unknown
// series type and won't self-heal. Each URL is loaded via a <script> tag ONCE per page (in-flight
// promise shared, ordered `async=false` so dependents see their deps), and setOption waits on it — the
// exact `registerMap` discipline, generalised to any echarts extension. The key is stripped before
// setOption (not an ECharts option); a static export rewrites the URL to a page-local sibling
// (server_export.jl) so the frozen copy loads offline. A failed load resolves (doesn't reject) so one
// missing lib can't wedge every chart's render — the chart just paints without it.
const _scriptRegistry = {};                          // url → Promise (load done / in flight)
function _loadScript(url) {
  if (_scriptRegistry[url]) return _scriptRegistry[url];
  _scriptRegistry[url] = new Promise((resolve, reject) => {
    const s = document.createElement('script');
    s.src = url; s.async = false;                    // preserve load order (echarts-gl needs echarts first)
    s.onload = () => resolve();
    s.onerror = () => { delete _scriptRegistry[url]; reject(new Error('failed to load ' + url)); };
    document.head.appendChild(s);
  });
  return _scriptRegistry[url];
}
function _ensureScripts(spec) {
  const reqs = spec && spec.requireScripts ? [].concat(spec.requireScripts) : [];
  return Promise.all(reqs.map(u => u ? _loadScript(u).catch(() => {}) : Promise.resolve()));
}
// Everything a chart's render must await before setOption: registered geo maps AND loaded libraries.
const _ensurePrereqs = spec => Promise.all([_ensureMaps(spec), _ensureScripts(spec)]);

// Generated assets (`save_asset`): a cell's `assets` specs — {path, url, mime} — populate a page-wide
// path→asset registry so `Slate.asset(path)` resolves what a widget/chart references. Live, each asset
// is fetched from its blob `url`; the SAME `Slate.asset` runs in a static export (mirrored there in
// server_export.jl `_export_asset_js`), where an inlined asset carries `data` instead — one contract in
// the notebook, a standalone file, and a hosted site.
window.Slate = window.Slate || {};
window.__slateAssets = window.__slateAssets || {};
function _registerAssets(c) {
  (c && c.assets || []).forEach(a => { if (a && a.path) window.__slateAssets[a.path] = a; });   // whole spec
}
// A packed numeric asset (`save_asset` of an array) → an ndarray-lite: the TypedArray plus its shape and
// COLUMN-MAJOR layout (Julia's), with cheap `.col(k)` (a contiguous column) and `.at(i,j)` accessors —
// so a widget slices an eigenbasis column without a strided gather. The dtype→TypedArray table is
// generated from `SlateExtensionsBase.DTYPES` and injected as `window.__SLATE_DTYPES` (dtypes.js,
// loaded ahead of this file). A tag this page has no constructor for — an asset written by a newer
// Slate, or a type this engine lacks — REJECTS. Falling back to raw bytes would hand the caller a
// plausible-looking array of the wrong type and length, which is the one outcome worse than an error.
function _slateTyped(dtype, buf) {
  const C = ((window.__SLATE_DTYPES || {}).byTag || {})[dtype];
  if (!C) throw new Error('Slate.asset: this page cannot decode dtype "' + dtype + '"');
  return new C(buf);
}
function _slateNdarray(a, buf) {
  const data = _slateTyped(a.dtype, buf), rows = (a.shape && a.shape[0]) || data.length;
  return {
    data, dtype: a.dtype, shape: a.shape || [data.length], order: a.order || 'col', rows,
    col(k) { return this.data.subarray(k * this.rows, (k + 1) * this.rows); },   // col-major → contiguous
    at(i, j) { return this.data[j * this.rows + i]; },
  };
}
// Resolve a path from the registry, falling back to a scan of the current notebook state — so
// `Slate.asset` is ready no matter the render order (a widget can't race its own asset's registration).
// A static export has no `__slateState`; there the registry is pre-populated, so this is just the lookup.
function _lookupAsset(path) {
  if (!window.__slateAssets[path]) ((window.__slateState || {}).cells || []).forEach(_registerAssets);
  return window.__slateAssets[path];
}
// An <img>/<video> naming a cell asset by path (`data-slate-src`, `data-slate-poster`) gets the asset's
// URL: the served blob live, a data: URL in a static export where the bytes are inlined. Run with each
// typeset pass, so an output picks its media up whenever it renders.
function _assetMediaUrl(path) {
  const a = _lookupAsset(path);
  if (!a) return null;
  if (a.url) return a.url;
  return a.data !== undefined ? 'data:' + (a.mime || 'application/octet-stream') + ';base64,' + a.data : null;
}
// The aspect of each video, for the slide rule that fills a column with it (notebook.css `--clip-ar`).
// `loadedmetadata` does not bubble, so one capture listener sees every video, also the copies of the
// deck sheet and print.
document.addEventListener('loadedmetadata', e => {
  const v = e.target;
  if (v.tagName === 'VIDEO' && v.videoWidth && v.videoHeight) v.style.setProperty('--clip-ar', v.videoWidth / v.videoHeight);
}, true);
function _hydrateAssetMedia(root) {
  if (!root || !root.querySelectorAll) return;
  for (const el of root.querySelectorAll('[data-slate-src], [data-slate-poster]')) {
    for (const [attr, prop] of [['data-slate-poster', 'poster'], ['data-slate-src', 'src']]) {
      const p = el.getAttribute(attr); if (!p) continue;
      const u = _assetMediaUrl(p);
      if (u && el.getAttribute(prop) !== u) el.setAttribute(prop, u);
    }
  }
}
window.slateHydrateAssetMedia = _hydrateAssetMedia;
window.Slate.asset = function (path) {
  const a = _lookupAsset(path);
  if (!a) return Promise.reject(new Error('Slate.asset: unknown asset ' + path));
  let get;
  if (a.data !== undefined) {                       // inlined (static export)
    const b = atob(a.data), n = b.length, u = new Uint8Array(n);
    for (let i = 0; i < n; i++) u[i] = b.charCodeAt(i);
    get = Promise.resolve(u.buffer);
  } else {                                          // served blob (live / published)
    // Check the status. A blob the preview sweep has pruned answers 404 with a short text body, and
    // `arrayBuffer()` hands that body back as data: a `dtype` asset then reinterprets the error text
    // as a typed array and the caller plots it.
    get = fetch(a.url).then(r => {
      if (!r.ok) throw new Error('Slate.asset: ' + a.url + ' — ' + r.status + ' ' + r.statusText);
      return r.arrayBuffer();
    });
  }
  return get.then(buf => {
    if (a.dtype) return _slateNdarray(a, buf);      // packed numeric array → ndarray-lite
    const m = a.mime || '';
    if (m.indexOf('json') >= 0) return JSON.parse(new TextDecoder().decode(buf));
    if (m.indexOf('text/') === 0) return new TextDecoder().decode(buf);
    return buf;                                     // other binary → ArrayBuffer
  });
};
// Inspect an asset's format WITHOUT loading it: `{path, kind, mime, dtype, shape, order}` (or null if
// unknown) — so a widget can branch on `ndarray`/`json`/`text`/`binary` and read a matrix's shape first.
window.Slate.assetInfo = function (path) {
  const a = _lookupAsset(path);
  if (!a) return null;
  const m = a.mime || '';
  const kind = a.dtype ? 'ndarray' : m.indexOf('json') >= 0 ? 'json' : m.indexOf('text/') === 0 ? 'text' : 'binary';
  return { path, kind, mime: a.mime, name: a.name, bytes: a.bytes, sha: a.sha, cell: a.cell,
           created: a.created, dtype: a.dtype || null, shape: a.shape || null, order: a.order || null };
};
// Every asset path currently known to the page (registry + a state scan). Handy for discovery/debugging.
window.Slate.assetPaths = function () {
  ((window.__slateState || {}).cells || []).forEach(_registerAssets);
  return Object.keys(window.__slateAssets);
};
// Save a generated asset to the reader's disk. The whole point of a `download_button` is that the
// reader ends the session with a FILE — the result of what they just computed — so this resolves
// the asset the same way `Slate.asset` does and hands it to the browser's download machinery.
// Works identically live (the asset is a served blob URL) and in a static export (it's inlined
// base64), because both shapes come out of the same registry.
window.Slate.download = function (path, filename) {
  const a = _lookupAsset(path);
  if (!a) { console.error('Slate.download: unknown asset ' + path); return; }
  const name = filename || a.name || String(path).split('/').pop();
  let href = a.url, revoke = null;
  if (a.data !== undefined) {                        // inlined (static export) → a Blob URL
    const b = atob(a.data), n = b.length, u = new Uint8Array(n);
    for (let i = 0; i < n; i++) u[i] = b.charCodeAt(i);
    href = URL.createObjectURL(new Blob([u], { type: a.mime || 'application/octet-stream' }));
    revoke = href;
  }
  const el = document.createElement('a');
  el.href = href; el.download = name; el.style.display = 'none';
  document.body.appendChild(el); el.click(); el.remove();
  // Give the download a moment to start before releasing the object URL — revoking synchronously
  // races the browser and yields an empty file.
  if (revoke) setTimeout(() => URL.revokeObjectURL(revoke), 30000);
};
// Delegated: a `download_button(...)` output renders a plain anchor carrying its asset path, so it
// survives any re-render and needs no per-instance wiring.
document.addEventListener('click', function (e) {
  const el = e.target && e.target.closest ? e.target.closest('[data-slate-download]') : null;
  if (!el) return;
  e.preventDefault();
  window.Slate.download(el.getAttribute('data-slate-download'), el.getAttribute('download') || '');
});

// True inside a LIVE notebook (served at /n/<id> with a Julia kernel + WebSocket), false in a static
// export / published page. Server-backed widgets branch on this to pick a live vs offline data path.
// Mirrored (as a constant `false`) in the static-export Slate shim, so it's always defined.
window.Slate.isLive = function () { return /^\/n\/[^\/]+/.test(location.pathname); };

// ── `@replay`: a control driving shipped data, with no kernel ────────────────────────────────────
// Everything about a replayed control EXCEPT the one call that puts a slice on screen. That last step
// is the only part that is renderer-specific (`Plotly.restyle` for SlatePlotly, `setOption` for an
// echart), so it is passed in and nothing else is duplicated per renderer.
//
// Mirrored in server_export.jl for the same reason `Slate.asset`/`Slate.isLive` are: a static page
// cannot load core.js. One contract in a live notebook, a standalone file, and a hosted site.
//
// LIVE this does nothing at all — moving a `@bind` re-runs the cell in Julia and a fresh figure
// arrives, so taking over would fight the kernel and serve stale columns. It engages only where there
// is no kernel to ask, which is exactly what `isLive()` reports.
window.Slate.replay = {
  // EVERY host for a bound variable. Slate marks a rendered control with `data-name`, and — when it
  // knows the kind — `data-widget`; the actual input may be that node or sit inside it.
  //
  // Scanned rather than `querySelector`'d on the name, for two reasons. A bound name is arbitrary
  // Julia — `σ` is already in use — and building a selector out of it means escaping it correctly.
  // More importantly ONE name marks several nodes: a live cell shows three for a single slider (only
  // the middle one holds the input), and a control surfaced beside N figures renders N times. Taking
  // only the first meant every copy but one was inert — the reader drags a strip and nothing happens.
  hosts: function (name) {
    const out = [];
    const nodes = document.querySelectorAll('[data-name]');
    for (let i = 0; i < nodes.length; i++) {
      const h = nodes[i];
      if (h.getAttribute('data-name') !== String(name)) continue;
      if (h.getAttribute('data-widget')) { out.push(h); continue; }   // knows its own kind
      if (h.matches && h.matches('input,select')) { out.push(h); continue; }
      const inp = h.querySelector && h.querySelector('input,select');
      if (inp) out.push(inp);
    }
    return out;
  },
  kind: function (h) { return String(h.getAttribute('data-widget') || '').toLowerCase(); },
  _inputs: function (h) {
    return (h.matches && h.matches('input,select')) ? [h] : h.querySelectorAll('input,select');
  },
  truthy: function (v) { return v === true || v === 'true' || v === 1 || v === '1'; },
  // A control's current position as a KEY comparable against `bind_domain`'s wire values. Not every
  // control is one input holding one scalar: a range slider is two thumbs binding a pair, a table
  // select is a div whose state is an attribute, a multi-select is a set. Each reads back exactly the
  // shape Julia enumerated, so the comparison downstream stays a dumb equality.
  read: function (h) {
    const R = window.Slate.replay, k = R.kind(h);
    if (k === 'rangeslider') {
      const a = h.querySelector('.exp-rs-lo'), b = h.querySelector('.exp-rs-hi');
      if (!a || !b) return null;
      const lo = Number(a.value), hi = Number(b.value);
      return lo <= hi ? [lo, hi] : [hi, lo];    // thumbs can be dragged past each other
    }
    if (k === 'tableselect') return Number(h.getAttribute('data-selrow') || 0);
    if (k === 'multiselect' || k === 'multicheck') {
      const sel = (h.matches && h.matches('select')) ? h : h.querySelector('select');
      if (sel) return Array.prototype.map.call(sel.selectedOptions, function (o) { return o.value; });
      return Array.prototype.map.call(h.querySelectorAll('input[type="checkbox"]:checked'),
                                      function (c) { return c.value; });
    }
    if (k === 'checkbox' || k === 'toggle') {
      const c = (h.matches && h.matches('input')) ? h : h.querySelector('input');
      return c ? !!c.checked : null;
    }
    const inp = R._inputs(h)[0];
    return inp ? inp.value : null;
  },
  // Put a key back on a host — for the copies of a control the reader did NOT touch.
  mirror: function (h, key) {
    const R = window.Slate.replay, k = R.kind(h), want = Array.isArray(key) ? key.map(String) : null;
    if (k === 'rangeslider') {
      const a = h.querySelector('.exp-rs-lo'), b = h.querySelector('.exp-rs-hi');
      if (a && b && Array.isArray(key)) { a.value = key[0]; b.value = key[1]; }
      return;
    }
    if (k === 'tableselect') {
      h.setAttribute('data-selrow', String(key));
      Array.prototype.forEach.call(h.querySelectorAll('tbody tr'), function (r, i) {
        r.classList.toggle('sel', i + 1 === Number(key));
      });
      return;
    }
    if (k === 'checkbox' || k === 'toggle') {
      const c = (h.matches && h.matches('input')) ? h : h.querySelector('input');
      if (c) c.checked = R.truthy(key);
      return;
    }
    if ((k === 'multiselect' || k === 'multicheck') && want) {
      const sel = (h.matches && h.matches('select')) ? h : h.querySelector('select');
      const set = function (el) { el.selected = want.indexOf(el.value) >= 0; };
      if (sel) { Array.prototype.forEach.call(sel.options, set); return; }
      Array.prototype.forEach.call(h.querySelectorAll('input[type="checkbox"]'), function (c) {
        c.checked = want.indexOf(c.value) >= 0;
      });
      return;
    }
    const inp = R._inputs(h)[0];
    if (inp) inp.value = key;
  },
  // The number a slider prints beside itself. Only `wire` used to touch it, so a control driven by
  // the page's own JS instead — the supported way to make an export interactive with no shipped
  // sweep — showed a readout frozen at the export-time value while the control moved. A method, so
  // `listen` can drive it for everyone and a caller can relabel with its own text.
  relabel: function (h, key) {
    const ro = h.parentElement && h.parentElement.querySelector('.exp-ctl-val');
    if (ro) ro.textContent = window.Slate.replay.label(key);
  },
  // Subscribe to a host's changes. Inputs fire `input`/`change`; a table select has no input at all,
  // so its rows ARE the control and clicking one is the event.
  //
  // The default relabel fires BEFORE `run`, so a caller that writes its own readout (a unit, a name
  // for the position) overwrites it and wins rather than racing it.
  listen: function (h, run) {
    const R = window.Slate.replay;
    if (R.kind(h) === 'tableselect') {
      const rows = h.querySelectorAll('tbody tr');
      Array.prototype.forEach.call(rows, function (tr, i) {
        tr.addEventListener('click', function () {
          if (h.getAttribute('data-off') === '1') return;      // no data shipped → not a control
          R.mirror(h, i + 1);
          run();
        });
      });
      return;
    }
    const fire = function (e) { R.relabel(h, R.read(h)); run(e); };
    Array.prototype.forEach.call(R._inputs(h), function (i) {
      i.addEventListener('input', fire);
      i.addEventListener('change', fire);
    });
  },
  enable: function (h, on) {
    const R = window.Slate.replay;
    h.setAttribute('data-off', on ? '0' : '1');
    if (on) h.removeAttribute('title');
    Array.prototype.forEach.call(R._inputs(h), function (i) {
      i.disabled = !on;
      if (on) i.removeAttribute('title');
    });
    if (on) R.relabel(h, R.read(h));
  },
  label: function (key) { return Array.isArray(key) ? key.join(' – ') : String(key); },
  // A range slider draws the selected interval as a filled span between its two thumbs. The thumbs
  // are native inputs and move themselves; the fill is ours, so without this it stays wherever the
  // export left it and the control shows an interval it no longer has.
  paint: function (h) {
    if (window.Slate.replay.kind(h) !== 'rangeslider') return;
    const a = h.querySelector('.exp-rs-lo'), b = h.querySelector('.exp-rs-hi'),
          fill = h.querySelector('.rsfill');
    if (!a || !b || !fill) return;
    const min = Number(a.min), max = Number(a.max), span = (max - min) || 1;
    const lo = Math.min(Number(a.value), Number(b.value));
    const hi = Math.max(Number(a.value), Number(b.value));
    fill.style.left = ((lo - min) / span * 100) + '%';
    fill.style.right = (100 - (hi - min) / span * 100) + '%';
  },
  // Equality across the shapes a key can take. Matched NUMERICALLY where both sides are numbers — a
  // DOM control reports "8" as a string and Julia may have written 8.0, so comparing text would miss —
  // and elementwise for the composite keys (a pair, a subset), whose order Julia and the DOM agree on.
  same: function (a, b) {
    const R = window.Slate.replay;
    if (Array.isArray(a) || Array.isArray(b)) {
      if (!Array.isArray(a) || !Array.isArray(b) || a.length !== b.length) return false;
      for (let i = 0; i < a.length; i++) if (!R.same(a[i], b[i])) return false;
      return true;
    }
    if (typeof a === 'boolean' || typeof b === 'boolean') return R.truthy(a) === R.truthy(b);
    const x = Number(a), y = Number(b);
    if (!Number.isNaN(x) && !Number.isNaN(y) && a !== '' && b !== '' && a !== null && b !== null)
      return x === y;
    return String(a) === String(b);
  },
  // Which column a control's current key selects.
  index: function (domain, key) {
    const R = window.Slate.replay;
    for (let i = 0; i < domain.length; i++) if (R.same(domain[i], key)) return i;
    // Nearest match, but only on a NUMERIC SCALAR domain. A strided export ships every n-th slider
    // position while the rendered slider keeps its original step, so most of the track has no exact
    // column and the control was simply dead between the ones that shipped. Snapping keeps it
    // continuous. Categorical and composite domains have no "nearest" worth guessing at.
    const n = Number(key);
    if (Array.isArray(key) || Number.isNaN(n) || key === '' || key === null) return -1;
    let best = -1, bd = Infinity;
    for (let i = 0; i < domain.length; i++) {
      const d = Number(domain[i]);
      if (Number.isNaN(d)) return -1;
      const gap = Math.abs(d - n);
      if (gap < bd) { bd = gap; best = i; }
    }
    return best;
  },
  // Slices are stacked along the LAST dimension and the buffer is column-major, so the slice for one
  // control value is a contiguous run — a view, never a gather, however large the data.
  //
  // A 1-D slice (a series) goes straight through. A 2-D slice (a heatmap `z`) has to become rows, and
  // column-major means element (r,c) sits at c*rows + r — so this transposes on the way out rather
  // than shipping a second, row-major copy.
  slice: function (packed, sweep, i) {
    const shp = (sweep.slice && sweep.slice.length) ? sweep.slice : [packed.data.length];
    const n = shp.reduce((a, b) => a * b, 1);
    const flat = packed.data.subarray(i * n, (i + 1) * n);
    if (shp.length <= 1) return Array.from(flat);
    if (shp.length === 2) {
      const rows = shp[0], cols = shp[1], out = new Array(rows);
      for (let y = 0; y < rows; y++) {
        const row = new Array(cols);
        for (let x = 0; x < cols; x++) row[x] = flat[x * rows + y];
        out[y] = row;
      }
      return out;
    }
    return Array.from(flat);        // rank ≥ 3 has no direct chart field; hand back the flat run
  },
  // Two domains naming the same positions in the same order.
  sameDomain: function (a, b) {
    const R = window.Slate.replay;
    if (a.length !== b.length) return false;
    for (let i = 0; i < a.length; i++) if (!R.same(a[i], b[i])) return false;
    return true;
  },
  // `marks` are ONE figure's, each carrying at least `{id, control}`; `apply(slice, mark)` is the
  // renderer's one step.
  //
  // A figure's marks on one control move together or not at all. They are wired as a group, and only
  // when every one of them has a sweep over the same domain and every sweep's data has loaded; then
  // each move applies one index to all of them. Wired one by one, a mark whose sweep failed, or one
  // exported at a coarser stride, stayed behind while the others moved, and the figure showed data
  // from different positions with nothing to say so. A group that cannot be wired leaves the figure
  // as exported for that control, and says why in the console.
  wire: function (marks, apply) {
    if (window.Slate.isLive()) return;
    const R = window.Slate.replay, table = window.__slateReplays || {};
    const groups = new Map();
    (marks || []).forEach(function (m) {
      if (!groups.has(m.control)) groups.set(m.control, []);
      groups.get(m.control).push(m);
    });
    groups.forEach(function (ms, control) {
      const hosts = R.hosts(control);
      if (!hosts.length) return;
      // A mark names a SWEEP, not an asset: what shipped, and at what resolution, is the export's
      // decision, published in this table.
      const sweeps = ms.map(function (m) { return table[m.id]; });
      const ids = ms.map(function (m) { return m.id; });
      const missing = ids.filter(function (_, j) { return !sweeps[j]; });
      if (missing.length) {
        console.warn('@replay: `' + control + '` does not move this figure: no data shipped for ' + missing.join(', '));
        return;
      }
      const domain = sweeps[0].domain || [];
      if (!sweeps.every(function (s) { return R.sameDomain(s.domain || [], domain); })) {
        console.warn('@replay: `' + control + '` does not move this figure: its marks were exported at different positions (' + ids.join(', ') + ')');
        return;
      }
      // A sweep whose payload rode INLINE rather than in a binary asset is ready at once. Prose is the
      // case: a position is a few short strings, and the fetch/decode/narrow path exists to move
      // megabytes of floats.
      Promise.all(sweeps.map(function (s) {
        return Array.isArray(s.values) ? s.values : window.Slate.asset(s.asset);
      })).then(function (data) {
        const run = function (src) {
          const key = R.read(src);
          const i = R.index(domain, key);
          if (i < 0) return;
          // A control surfaced beside several figures renders once per cell. Push the mover's state
          // onto its copies, or the reader drags one strip and the others sit there stating something
          // false.
          hosts.forEach(function (h) {
            if (h !== src) R.mirror(h, key);
            R.paint(h);
            R.relabel(h, key);
          });
          ms.forEach(function (m, j) {
            const s = sweeps[j];
            apply(Array.isArray(s.values) ? s.values[i] : R.slice(data[j], s, i), m, i);
          });
        };
        // Inputs fire continuously while a thumb is dragged; the data is already in memory, so
        // redrawing per event is cheap and gives the same feel as the live kernel path at its best.
        hosts.forEach(function (h) { R.listen(h, function () { run(h); }); });
        // The export renders every control DISABLED, because one that moves without changing anything
        // reads as a broken page. Enabling here, and only here, means a control is live exactly when
        // the data for every mark it drives has arrived.
        hosts.forEach(function (h) { R.enable(h, true); });
        // Apply the export-time position ONCE. A figure is already drawn at it, so this repaints the
        // same numbers, but a replayed TABLE is written with the UNION of every position (which is
        // what the order and the mask index into), so until this ran the reader saw every row and
        // every column any position can show.
        run(hosts[0]);
      }).catch(function (e) {
        console.warn('@replay: `' + control + '` does not move this figure: its data did not load (' + ids.join(', ') + ')', e);
      });
    });
  }
};
// Resolve an `@asset` FILE (e.g. a web-cell JS module) to a loadable URL: live → the notebook's served
// `/n/<id>/asset/<path>` route; a static export overrides this to a data:/sibling URL from the inlined
// registry, so `import(Slate.assetUrl("webassets/foo.js"))` works both live and offline.
window.Slate.assetUrl = function (path) { return location.pathname + "/asset/" + path; };
// The runtime a web cell's `@web(...)` <script> calls: `Slate.runFragment(document.currentScript, fn)`.
// It hands the fragment its own `root` (the cell's output element, captured from the running script) and
// an `echo(...)` that prints a line into the cell (a `.weblog` block) plus the console; runs `fn(root,
// echo)`; and renders any thrown/rejected error ONTO the cell (a `.web-err` block) so a broken fragment
// shows why instead of going blank. Living here — normal JS — is why the macro emits one line, not a
// blob; `root` scoping means no `getElementById` and no cross-cell id clashes. Mirrored in the static
// export so a fragment behaves the same offline.
window.Slate.runFragment = function (scriptEl, fn) {
  const root = scriptEl && scriptEl.parentElement;
  const echo = function () {
    let g = root && root.querySelector('.weblog');
    if (root && !g) { g = document.createElement('pre'); g.className = 'weblog'; root.appendChild(g); }
    const line = Array.prototype.map.call(arguments, a =>
      typeof a === 'string' ? a : (() => { try { return JSON.stringify(a); } catch (_) { return String(a); } })()
    ).join(' ');
    if (g) g.textContent += line + '\n';
    try { console.log.apply(console, arguments); } catch (_) {}
  };
  Promise.resolve().then(() => fn(root, echo)).catch(function (e) {
    console.error(e);
    try {
      const b = document.createElement('pre'); b.className = 'web-err';
      b.innerHTML = window._ic('alert') + ' ' + window.slateEscHtml((e && e.stack) || e);
      (root || document.body).appendChild(b);
    } catch (_) {}
  });
};
// Slate `height=`/`width=` chart kwargs ride as `__size` — apply to the chart's DIV (a number is
// px; any CSS length string passes through), then let the instance re-measure. No-op when unchanged.
function _applySize(el, inst, s) {
  const sz = (s && s.__size) || {};
  const css = v => v == null ? '' : (typeof v === 'number' ? v + 'px' : String(v));
  const h = css(sz.height), w = css(sz.width);
  let changed = false;
  if (el.style.height !== h) { el.style.height = h; changed = true; }
  if (el.style.width !== w) { el.style.width = w; changed = true; }
  if (changed && inst) try { inst.resize(); } catch (_) {}
}

// ── The shared "Slate look" ECharts theme ───────────────────────────────────────────────────
// Registered from the live CSS custom properties (the same brand palette the UI + Makie use — see
// slate_look.jl), so interactive charts match the notebook instead of ECharts' generic 'dark', and
// FOLLOW the active Slate theme. Built once, lazily (echarts must be loaded); rebuilt on a theme
// switch (window._onSlateThemeChange). Series colour cycle order mirrors slate_series_cycle() in Julia.
let _slateThemeReady = false;
let _chartPalette = '';   // see `_syncChartPalette`
function _slateThemeVar(cs, name, dflt) { const v = cs.getPropertyValue(name).trim(); return v || dflt; }
function _slateAxisTheme(line, label, name) {
  // Font sizes lifted off ECharts' small defaults (12px) toward the Makie Slate theme, so an ECharts
  // figure and a Makie figure read at the same scale (see slate_look.jl). Tick labels in the dim tone,
  // axis names (titles) in the brighter text tone.
  return { axisLine: { lineStyle: { color: line } }, axisTick: { lineStyle: { color: line } },
    axisLabel: { color: label, fontSize: 14 }, nameTextStyle: { color: name, fontSize: 15 },
    splitLine: { lineStyle: { color: line, opacity: 0.4 } },
    splitArea: { areaStyle: { color: ['transparent', 'transparent'] } } };
}
// Sequential ramp for heatmap / calendar visualMaps — the SAME viridis Makie uses by default, so a
// heatmap reads identically whether it's an interactive ECharts figure or a rendered Makie one.
const _SLATE_VIRIDIS = ['#440154', '#472d7b', '#3b528b', '#2c728e', '#21918c',
  '#28ae80', '#5ec962', '#addc30', '#fde725'];
// Tooltip numbers, rounded. A Float64 straight out of Julia hovers as `14.11601595225456`, which is
// noise rather than precision — six significant figures is what a reader can actually use. It lives
// in the THEME rather than in the DSL because it is a DEFAULT: an author who sets their own
// `tooltip.valueFormatter` still overrides it, and it applies to every chart without being restated.
// (It cannot be set from Julia at all — `valueFormatter` is a function, and the option crosses as JSON.)
function _slateNum(v) {
  if (typeof v !== 'number' || !isFinite(v)) return v;
  if (Number.isInteger(v) && Math.abs(v) < 1e15) return String(v);
  const a = Math.abs(v);
  // Outside the range where fixed notation stays readable, exponential says more in less space.
  if (a < 1e-4 || a >= 1e15) return v.toExponential(3);
  // `parseFloat` drops the trailing zeros `toPrecision` pads with — 2.5 should not read as "2.50000".
  return String(parseFloat(v.toPrecision(6)));
}
// A datum is a scalar on a value axis, or a tuple: `[x, y]` for a line, `[x, y, v]` for a heatmap.
const _slateValueFormatter = v => Array.isArray(v) ? v.map(_slateNum).join(', ') : _slateNum(v);

// Whether a CSS colour (`#rgb`, `#rrggbb[aa]`, `rgb()`/`rgba()`) is dark; null when unparseable.
// Mirrored in server_export.jl `_EXPORT_ECHARTS_THEME_JS`.
function _slateIsDark(css) {
  const s = String(css || '').trim();
  let m = /^#([0-9a-f]{3}|[0-9a-f]{6}|[0-9a-f]{8})$/i.exec(s), rgb;
  if (m) {
    const h = m[1].length === 3 ? m[1].replace(/./g, c => c + c) : m[1];
    rgb = [0, 2, 4].map(i => parseInt(h.slice(i, i + 2), 16));
  } else if ((m = /^rgba?\(\s*([\d.]+)[\s,]+([\d.]+)[\s,]+([\d.]+)/i.exec(s))) {
    rgb = m.slice(1, 4).map(Number);
  } else return null;
  return (0.299 * rgb[0] + 0.587 * rgb[1] + 0.114 * rgb[2]) / 255 < 0.5;
}

// Build the Slate ECharts theme from a var-getter `V(name, default)` — decoupled from WHERE the
// palette comes from, so the live theme (computed styles) and an export render in an arbitrary
// named palette (its stylesheet rule) share one builder.
function _slateEchartsThemeFrom(V, fam) {
  const text = V('--text', '#d4d8e8'), dim = V('--dim', '#6a7090'),
        border = V('--border', '#2a2e40'), bg2 = V('--bg2', '#141828');
  // ECharts colours any label without an explicit colour (graph/scatter/pie labels, among others)
  // for contrast against the background it infers from `backgroundColor`, falling back to light when
  // that is 'transparent'. Tell it which the palette actually is.
  const dark = _slateIsDark(V('--bg', ''));
  const cycle = [['--accent', '#569cd6'], ['--green', '#56d364'], ['--orange', '#ce9178'],
    ['--purple', '#c586c0'], ['--teal', '#4ec9b0'], ['--gold', '#ffd700'], ['--red', '#e57575']]
    .map(([n, d]) => V(n, d));
  const ax = _slateAxisTheme(border, dim, text);
  // The canvas renderer sets `ctx.font = fontSize + 'px ' + fontFamily`; the CSS keyword 'inherit' is
  // NOT a valid canvas font-family, so the whole assignment is rejected and EVERY fontSize silently
  // reverts to the canvas default (color still applies — it's set via fillStyle, not the font string).
  // Resolve to a real stack so per-chart fontSize overrides actually take effect.
  // Quote family names with single quotes: the SVG renderer writes the stack into a double-quoted
  // style="…" attribute without escaping, and computed styles serialise names with double quotes.
  const family = (fam || "system-ui, -apple-system, 'Segoe UI', Roboto, Helvetica, Arial, sans-serif").replace(/"/g, "'");
  return {
    color: cycle, backgroundColor: 'transparent',
    textStyle: { color: text, fontFamily: family, fontSize: 14 },
    title: { left: 'center', textStyle: { color: text, fontSize: 19, fontWeight: 'bold' }, subtextStyle: { color: dim, fontSize: 12 } },
    legend: { textStyle: { color: dim, fontSize: 14 } },
    categoryAxis: ax, valueAxis: ax, logAxis: ax, timeAxis: ax,
    line: { symbolSize: 5 }, graph: { color: cycle },
    tooltip: { backgroundColor: bg2, borderColor: border, textStyle: { color: text },
               valueFormatter: _slateValueFormatter },
    visualMap: { textStyle: { color: dim }, inRange: { color: _SLATE_VIRIDIS } },
    timeline: { lineStyle: { color: dim }, label: { color: dim } },
    calendar: { splitLine: { lineStyle: { color: border } }, itemStyle: { borderColor: border } },
    ...(dark === null ? {} : { darkMode: dark }),
  };
}
// The live-theme ECharts theme (registered as 'slate') — reads the currently-applied CSS vars, or the
// vars of `_chartPalette` when a deck page draws its charts in the deck's figure palette.
function _slateEchartsTheme() {
  const cs = getComputedStyle(document.documentElement);
  // The document's real computed font stack — a valid canvas font-family that still matches the page.
  const fam = (getComputedStyle(document.body || document.documentElement).fontFamily || '').trim();
  const vars = _chartPalette ? _themeVarsFor(_chartPalette) : null;
  return _slateEchartsThemeFrom(vars ? (n, d) => vars[n] || d : (n, d) => _slateThemeVar(cs, n, d), fam || undefined);
}
// Read ONE Slate palette's CSS custom properties straight from its stylesheet rule (":root" for
// midnight, `html[data-slate-theme="<name>"]` otherwise), merged over :root so a block that omits a
// var still resolves. This lets an export render a chart in ANY theme WITHOUT applying it to the live
// UI — the palette is the single source of truth (notebook.css, golden-tested against SLATE_PALETTES).
function _themeVarsFor(name) {
  const read = wanted => {
    for (const ss of document.styleSheets) {
      let rules; try { rules = ss.cssRules; } catch (_) { continue; }   // cross-origin sheet → skip
      for (const r of rules || []) {
        if (r.selectorText !== wanted || !r.style) continue;
        const o = {};
        for (const p of r.style) if (p[0] === '-' && p[1] === '-') o[p] = r.style.getPropertyValue(p).trim();
        return o;
      }
    }
    return {};
  };
  const base = read(':root');
  return (!name || name === 'midnight') ? base
    : Object.assign(base, read('html[data-slate-theme="' + name + '"]'));
}
function _ensureSlateTheme() {
  if (_slateThemeReady || typeof echarts === 'undefined') return;
  try { echarts.registerTheme('slate', _slateEchartsTheme()); _slateThemeReady = true; } catch (_) {}
}
// Tear every chart on the page down and rebuild it from its spec. ECharts snapshots BOTH its theme
// and its renderer at init, so changing either is a dispose + re-create + re-setOption — there is no
// in-place setter for them.
window._reinitCharts = () => {
  try {
    // Inline `{{ echart }}` instances are still owned here, so they are disposed and re-rendered
    // directly. A code cell's charts are owned by the Preact host (`chartRuntime.onGen` below), which
    // re-creates them by bumping a generation the component's effect depends on — disposing them from
    // underneath it would leave the component holding a dead instance.
    document.querySelectorAll('.ichart').forEach(e => { if (e.__inst) { try { e.__inst.dispose(); } catch (_) {} e.__inst = null; } });
    window.chartRuntime.gen++;
    if (window.chartRuntime.onGen) window.chartRuntime.onGen();
    ((window.__slateState || {}).cells || []).forEach(c => { try { renderCharts(c); } catch (_) {} });
  } catch (_) {}
};
// A Slate theme switch changed the CSS vars: rebuild the 'slate' theme, then rebuild the charts on it.
window._onSlateThemeChange = () => {
  try { _slateThemeReady = false; _ensureSlateTheme(); } catch (_) {}
  window._reinitCharts();
};
// The Slate palette of the charts: on a deck page (`window._onDeck`, slides.js) the deck settings'
// `figures.slate-palette` (`deckFigurePalette` of the state), else '' (the UI theme). A change
// redraws every chart.
window._syncChartPalette = () => {
  const st = window.__slateState || {};
  const p = (window._onDeck && window._onDeck() && st.deckFigurePalette) || '';
  if (p !== _chartPalette) { _chartPalette = p; window._onSlateThemeChange(); }
};

// ── Chart renderer: canvas (default) or svg ──────────────────────────────────────────────────────
// ECharts rasterises to a <canvas>, which is the right default — it stays fast on the large series a
// notebook produces. But canvas goes through the browser's GPU compositor, and when that path is
// broken (a driver fault, a blocked GPU feature, an extension that neuters canvas) the chart
// composites as a blank rectangle even though ECharts itself is running correctly — the tooltip still
// tracks the data under a chart showing nothing. SVG draws into the DOM and sidesteps that path.
//
// Which renderer to use is therefore a property of the BROWSER doing the viewing, not of the
// notebook: the same document is fine in one browser and blank in another, and the reader who hits
// the fault is usually not the author and often cannot edit the source at all. So the viewer's own
// preference outranks the spec's `renderer=`, and both fall back to canvas.
const _RENDERERS = new Set(['canvas', 'svg']);
function _viewerRenderer() {
  const v = localStorage.getItem('slateRenderer');
  return _RENDERERS.has(v) ? v : '';                 // '' = follow the spec, then the canvas default
}
function _rendererFor(spec) {
  const s = spec && spec.__renderer;
  return _viewerRenderer() || (_RENDERERS.has(s) ? s : 'canvas');
}
function _initChart(el, spec) {
  _ensureSlateTheme();
  return echarts.init(el, 'slate', { renderer: _rendererFor(spec) });
}

// A chart for something that is not a cell's output — the debugger's watch traces are the first.
// Exported rather than duplicated so those charts get the notebook's theme, which is registered
// lazily here: an island calling `echarts.init(el, 'slate')` before any cell has drawn would ask
// for a theme that does not exist yet and silently fall back to the default palette.
window.slateInitChart = function (el) { return _initChart(el, null); };

// ── The imperative half of a code cell's charts ──────────────────────────────────────────────────
// Preact owns the container and the LIFECYCLE (see `EChartHost` in notebook.js); everything that
// actually touches ECharts stays here, where the rest of the chart knowledge already lives. The
// boundary is deliberate and one-way: Preact never renders INSIDE a `.echart` div — zrender owns that
// subtree — and this never creates or removes one.
//
// It replaces a hand-rolled reconciler: the old code filtered instances whose DOM had detached,
// swept orphaned children, then matched child count to spec count with two while-loops — all of it
// defending against the Preact re-render happening above it. Keyed children make that whole class of
// bug unrepresentable.
window.chartRuntime = {
  gen: 0,             // bumped on a theme switch; the component re-inits against it
  onGen: null,        // set by the Preact layer to a signal bump
  // A package-vendored lib (echarts-gl via `requireScripts`) must load BEFORE `echarts.init`: an
  // instance created before echarts-gl registers its 3D views paints blank and throws on resize.
  scripts(spec) { return spec && spec.requireScripts ? _ensureScripts(spec) : Promise.resolve(); },
  init(el, spec) { const inst = _initChart(el, spec); el.__inst = inst; return inst; },
  apply(el, inst, spec) {
    el.__spec = spec;                               // what the full-window view rebuilds from
    _applySize(el, inst, spec);
    return _ensurePrereqs(spec)
      .then(() => _geoSafeSetOption(inst, spec))
      .then(() => _wireEchartReplay(inst, spec))
      .then(() => _wireEchartSelect(inst, spec));
  },
  dispose(el, inst) { try { inst.dispose(); } catch (_) {} if (el) el.__inst = null; },
  // `window.charts` is read all over (slides fitting, the SVG snapshot, inspect, the resize listener),
  // so it stays the public registry — rebuilt DENSE from DOM order rather than index-assigned, which
  // keeps it hole-free for the `.forEach`/`.flat()` consumers however mounts interleave.
  sync(cellId, host) {
    const list = Array.from(host.querySelectorAll(':scope > .echart')).map(d => d.__inst).filter(Boolean);
    if (list.length) window.charts[cellId] = list; else delete window.charts[cellId];
    return list;
  },
  settled(cellId, insts, spec0) {
    if (insts.length) _snapCell(cellId, insts, _sansMaps(spec0));
    _healSizesSoon(insts);
  }
};

// Register a cell's assets and refresh any INLINE `{{ echart(…) }}` charts in a markdown cell.
//
// A code cell's charts are NOT handled here any more — `EChartHost` (notebook.js) owns those, so that
// creating and destroying a chart div is Preact's keyed diff rather than a reconciler hand-written to
// survive one. What is left is the inline case, where the placeholder is authored inside rendered
// markdown and has no component around it.
// ── "did this cell's chart output actually change?" — answered once, for every caller ───────────
// A cell reaches the page over two transports (the `celldone:` push and the full state a mutating
// request answers with) and through two render paths (Preact's effect and the imperative
// `patchCells`), so `renderCharts` was entered several times per run with the SAME data. That was
// invisible but not free: each entry stringifies the resolved option to compare it, and a real
// figure's spec runs to ~100 KB.
//
// `c.echarts` is a fresh array whenever the data changed and the same array otherwise, so a
// reference compare settles it without touching the specs. The generation is part of the key
// because a theme switch disposes every instance and bumps it — identical specs must re-render then.
// This replaces the per-cell compare `notebook.js` used to keep: recency (`rev`) and content
// (`__slateOptSig`) are separate questions, both still load-bearing, and this is neither.
const _lastCharts = new Map();                      // cell id -> {specs, gen}
function _chartsUnchanged(c) {
  const prev = _lastCharts.get(c.id);
  if (!prev || prev.specs !== c.echarts || prev.gen !== window.chartRuntime.gen) return false;
  // An inline `{{ echart(…) }}` placeholder is created by THIS function, not by a component, and the
  // markdown around it may have just been re-rendered from under us — leaving a fresh, empty div. A
  // cell is only skippable once every placeholder it has is backed by a live instance.
  const inline = document.querySelectorAll('#cell-' + c.id + ' .ichart');
  for (let i = 0; i < inline.length; i++) if (!inline[i].__inst) return false;
  return true;
}

function renderCharts(c) {
  _registerAssets(c);                               // publish this cell's save_asset blobs → Slate.asset
  // Assets first: they're keyed off the cell, not off its charts, so a spec-identical redelivery can
  // still be carrying new ones.
  if (_chartsUnchanged(c)) return;
  _lastCharts.set(c.id, { specs: c.echarts, gen: window.chartRuntime.gen });
  const specs = c.echarts || [];
  // A code cell's chart DIVS belong to Preact (`EChartHost` in notebook.js) — but this function is
  // also called from the IMPERATIVE patch path (view.js `patchCells`), which updates a cell without
  // rendering the Preact tree at all. That is the path a slider drag takes: without this, a chart only
  // caught up on release, when the next full render happened to land.
  //
  // Re-applying the option to instances that ALREADY exist is safe from either side, because it
  // creates and destroys nothing — the ownership split is unchanged. A change in the NUMBER of charts
  // is still Preact's to make, and arrives with the render that follows.
  const host = document.querySelector('#cell-' + c.id + ' .echarts');
  if (host) {
    Array.from(host.querySelectorAll(':scope > .echart')).forEach((el, i) => {
      if (el.__inst && specs[i]) window.chartRuntime.apply(el, el.__inst, specs[i]);
    });
  }
  document.querySelectorAll('#cell-' + c.id + ' .ichart').forEach(el => {
    const spec = specs[+el.dataset.i]; if (!spec) return;
    // The GL-lib deferral that applied to the whole cell now applies per placeholder — same rule,
    // narrower scope: init only after `requireScripts` has loaded.
    window.chartRuntime.scripts(spec).then(() => {
      const rt = window.chartRuntime;
      return rt.apply(el, el.__inst || rt.init(el, spec), spec);   // the same init/apply a code cell's chart gets
    });
  });
}

// setOption that can't leave a DEAD geo bind. If a spec needs a registered map but a setOption ever
// ran before registration (fetch in flight, or a transient fetch failure), ECharts silently binds the
// series to a broken geo — the map later merges in but the points keep a full-canvas layout ("zoom
// disconnected from the scatter"). Heal: on the first render where the map IS registered, clear()
// once to force a fresh coordinate bind; after that never clear again (preserves the user's roam).
function _geoSafeSetOption(inst, s) {
  if (!inst) return;
  try {
    const reqs = s && s.registerMap ? [].concat(s.registerMap) : [];
    const ready = reqs.every(r => r && r.name && echarts.getMap && echarts.getMap(r.name));
    let cleared = false;
    if (reqs.length && ready && !inst.__mapsReady) { inst.clear(); inst.__mapsReady = true; cleared = true; }
    const _opt = _sansMaps(s);
    // Skip an IDENTICAL re-apply. A single run delivers the cell TWICE — the `celldone:` push and
    // the run's HTTP-response render — and each arrives as an equal-but-distinct spec object, so the
    // reference compare upstream can't see they match. Re-applying used to be invisible (merging
    // identical data changes nothing on screen); replacing the series below makes it a second entry
    // animation, i.e. the chart visibly redrawing a beat after it drew. Same guard `_swapOutput`
    // already uses on `__slateOut` for HTML output. A clear() above always forces the re-apply —
    // otherwise the map-ready heal would skip and leave an emptied chart.
    let sig = null;
    try { sig = JSON.stringify(_opt); } catch (_) {}
    const same = !cleared && sig !== null && sig === inst.__slateOptSig;
    if (!same) {
      inst.__slateOptSig = sig;
      // `replaceMerge: series` — ECharts merges series BY INDEX by default, so a render with fewer
      // series than the last one leaves the surplus on the canvas: a fit that drops from 11 component
      // bands to 6 draws 6 fresh curves over 5 corpses, under a title that correctly says 6. Every
      // other component still merges, which is what keeps the user's roam/zoom across a re-render —
      // `notMerge: true` would reset all of it.
      // Only when the spec actually CARRIES series: with `replaceMerge` an option that omits them
      // (a theme-only or axis-only patch) would be read as "remove every series".
      Array.isArray(_opt && _opt.series) ? inst.setOption(_opt, { replaceMerge: ['series'] })
                                         : inst.setOption(_opt);
      _colorSeriesByTerms(inst);
      // A presented chart redrawn by a re-run needs the deck's view and styling back (slides.js).
      if (window._onChartRendered) try { window._onChartRendered(inst); } catch (e) {}
    }
    // Canvas-size self-heal: if layout/CSS changed the div since init (fonts settling, panel
    // toggles), the internal canvas keeps the stale size and every component lays out against it.
    const dom = inst.getDom();
    if (dom && (dom.clientWidth !== inst.getWidth() || dom.clientHeight !== inst.getHeight()))
      inst.resize();
  } catch (e) {}
}
// ── `@replay` in an ECharts figure ──────────────────────────────────────────────────────────────
// `Slate.replay.wire` owns everything except the call that puts a slice on screen. What is left here
// is the only ECharts-specific part: the DSL ZIPS, so a line series is `[[x,y],…]` and a heatmap is
// `[[x,y,v],…]`, and the mark (echarts_dsl.jl `_mark_replay!`) names which COMPONENT of each drawn
// entry the shipped array feeds. Rewriting that one slot in the entries ALREADY DRAWN reuses their
// coordinates, so the zip layout is expressed once, in Julia, and never restated here.
//
// A rank-2 slice arrives as ROWS, and a heatmap triple carries its own `[xIndex, yIndex]`, so it is
// indexed by those rather than by position — correct however the entries end up ordered.
// `visualMap` may be one component or a list of them; either is piecewise if any entry declares
// `pieces` (or says so by `type`).
function _vmPiecewise(vm) {
  return [].concat(vm).some(v => v && (v.pieces || v.type === 'piecewise'));
}

function _replayEntries(cur, m, slice) {
  if (m.comp === null || m.comp === undefined) return slice;
  if (m.rank === 2) return cur.map(p => { const q = p.slice(); q[m.comp] = slice[p[1]][p[0]]; return q; });
  return cur.map((p, i) => { const q = p.slice(); q[m.comp] = slice[i]; return q; });
}

// ── `select`: drag on a chart to set a `@bind` range ──────────────────────────────────────────
// The DSL's `select = :name` (echarts_dsl.jl `_apply_select!`) marks a spec with `__select`. Here
// that becomes a live link in BOTH directions, with the bind as the single source of truth:
//
//   chart → bind : a finished brush POSTs the swept range to the SAME endpoint the widget's own
//                  thumb posts to, so the widget, the reactive graph and the `.jl` all update
//                  through the one path that already exists;
//   bind → chart : every re-render reflects the bind's CURRENT value back onto the brush, so
//                  moving the slider moves the brush.
//
// The chart holds no selection state of its own — which is what makes the two agree by
// construction instead of by two copies being nudged into step.

// The cell that DECLARES a bind, from the notebook state. That mapping already exists there, so
// the Julia side only has to name the variable.
function _bindOwner(name) {
  const cells = ((window.__slateState || window.nbState || {}).cells) || [];
  for (const c of cells) {
    for (const b of (c.binds || [])) if (b && b.name === name) return { cell: c.id, value: b.value };
  }
  return null;
}

// ── Driving a control from outside Slate's own widgets ────────────────────────────────────────
//
// The one authoritative way for an EXTENSION's control — a Bonito slider inside a WGLMakie figure,
// a custom canvas widget — to set a `@bind` value. It goes through exactly the path a native Slate
// widget uses, so the registry, the global, `@onchange`, `bind_observable`, the notebook's own
// chrome and the persisted value all stay in agreement. Writing to the worker directly would move
// the value without the host ever learning, and the two copies would drift silently.
//
// The caller names the bound VARIABLE, not a cell. This function finds the cell that declares the
// control, so a custom visualisation does not have to know which cell that is.
//
// Coalesced per control, like the native widget path: a dragged control fires far faster than a
// round trip completes, and without this the queue grows for as long as the drag lasts and the
// figure keeps animating after the reader lets go. Only the LAST value of a burst matters: the server
// replaces a control's value with the one it receives, so a held value is replaced the same way.
//
// Returns a promise. It resolves to the ack of the POST, or to `null` when no control has this
// name, when the value is held for the next POST, or when the POST fails.
const _extBindQueue = new Map();   // name → { inflight, pending }

function slateSetBind(name, value) {
  const own = _bindOwner(name);
  if (!own) return Promise.resolve(null);          // not declared (yet) — nothing to drive
  let q = _extBindQueue.get(name);
  if (!q) { q = { inflight: false, pending: null }; _extBindQueue.set(name, q); }
  if (q.inflight) { q.pending = value; return Promise.resolve(null); }
  q.inflight = true;
  const send = v => api('POST', '/api/bind/' + own.cell, { name, value: v })
    .then(s => { (window.slateApplyAck || window.updateStates)(s); return s; })
    .catch(() => null)
    .finally(() => {
      q.inflight = false;
      if (q.pending !== null) { const nv = q.pending; q.pending = null; slateSetBind(name, nv); }
    });
  return send(value);
}
// ── A draggable split between two panes ──────────────────────────────────────────────────────
// `bar` is the handle, `pane` the side whose WIDTH the drag sets — the other side is whatever
// flexes into what is left. `key` remembers it, because a width you set every time you open a panel
// is a width nobody sets. Double-click gives the default back, which is the way out of any width.
//
// Bounded at both ends: a pane dragged to nothing is a control the reader cannot get back without
// knowing the key it was stored under. The listeners go on `document` so a fast drag that leaves
// the bar behind keeps working, and the whole body takes the resize cursor while it is down.
window.slateSplit = function (bar, pane, opts) {
  const o = opts || {};
  const min = o.min || 220, keep = o.keep || 320, key = o.key || '';
  const outer = () => (o.outer && o.outer()) || pane.parentElement;
  // Width AND flex-basis: `pane` is a flex item, and a basis of anything but `auto` wins over a
  // width set on it — the drag then moves nothing at all, which is how this first shipped.
  const put = w => { pane.style.width = w + 'px'; pane.style.flexBasis = 'auto'; };
  if (key) { const w = parseInt(localStorage.getItem(key) || '', 10); if (w > 0) put(w); }
  let from = 0, w0 = 0;
  const move = e => {
    const room = outer().clientWidth - keep;
    put(Math.round(Math.max(min, Math.min(w0 + (e.clientX - from) * (o.rtl ? -1 : 1), room))));
  };
  const up = () => {
    document.removeEventListener('mousemove', move); document.removeEventListener('mouseup', up);
    document.body.classList.remove('slate-dragging');
    if (key) { try { localStorage.setItem(key, String(pane.clientWidth)); } catch (e) {} }
  };
  bar.addEventListener('mousedown', e => {
    e.preventDefault(); from = e.clientX; w0 = pane.clientWidth;
    document.body.classList.add('slate-dragging');
    document.addEventListener('mousemove', move); document.addEventListener('mouseup', up);
  });
  bar.addEventListener('dblclick', () => {
    pane.style.width = ''; pane.style.flexBasis = '';
    if (key) { try { localStorage.removeItem(key); } catch (e) {} }
  });
};

// ── A panel that keeps its wheel ─────────────────────────────────────────────────────────────
// A docked panel sits beside or over the cells, and a wheel over it is meant for it. Whatever inside
// it can still scroll that way takes the wheel as usual; once nothing can (a list at its end, or a
// header that never scrolls), the wheel stops at the panel instead of moving the notebook.
// Ctrl+wheel is the browser's zoom and passes through.
window.slateOwnWheel = function (el) {
  const can = (n, cs, d, axis) => {
    if (!d || !/(auto|scroll)/.test(axis === 'y' ? cs.overflowY : cs.overflowX)) return false;
    const [pos, size, view] = axis === 'y' ? [n.scrollTop, n.scrollHeight, n.clientHeight]
                                           : [n.scrollLeft, n.scrollWidth, n.clientWidth];
    return size > view && (d < 0 ? pos > 0 : pos + view < size - 1);
  };
  el.addEventListener('wheel', e => {
    if (e.ctrlKey) return;
    for (let n = e.target; n && n.nodeType === 1; n = n.parentNode) {
      const cs = getComputedStyle(n);
      if (can(n, cs, e.deltaY, 'y') || can(n, cs, e.deltaX, 'x')) return;
      if (n === el) break;
    }
    e.preventDefault();
  }, { passive: false });
};

window.slateSetBind = slateSetBind;

// The current value of a control, for an extension seeding its own widget on first render.
window.slateBindValue = name => { const o = _bindOwner(name); return o ? o.value : undefined; };

function _wireEchartSelect(inst, spec) {
  const sel = spec && spec.__select;
  if (!inst || !sel || !sel.name) return;
  const owner = _bindOwner(sel.name);
  if (!owner) return;                               // the bind isn't declared (yet) — nothing to link
  const cur = Array.isArray(owner.value) && owner.value.length === 2
    ? [Math.min(owner.value[0], owner.value[1]), Math.max(owner.value[0], owner.value[1])] : null;

  if (!inst.__selectWired) {
    inst.__selectWired = true;
    // Permanently armed, so the reader just drags — no brush tool to pick up first.
    try { inst.dispatchAction({ type: 'takeGlobalCursor', key: 'brush', brushOption: { brushType: 'lineX', brushMode: 'single' } }); } catch (_) {}
    // A `brushEnd` counts as a GESTURE only if a pointer went down on this chart first.
    //
    // The alternative — flag the programmatic reflect below and clear it on a timer — looked
    // equivalent and is not: `dispatchAction` can fire `brushEnd` after the current tick, by which
    // point the flag is clear, so the reflect is read as a drag and POSTs a value back. That is
    // not merely a redundant write. On a fresh page or a just-restarted worker it can land BEFORE
    // the `@bind` cell has run in the new namespace, and a value arriving for an unknown name
    // makes `_do_set_bind` fabricate a `"?"` placeholder widget (widgets.jl). Until that cell runs
    // again the control has no registered kind, so nothing coerces or wraps its value — a
    // RangeSlider silently starts handing cells a raw array instead of `(lo, hi)`.
    // Keying on a real pointer removes the timing question entirely.
    try {
      inst.getDom().addEventListener('pointerdown', function () { inst.__selectUser = true; }, true);
    } catch (_) {}
    inst.on('brushEnd', function (p) {
      if (!inst.__selectUser) return;               // programmatic reflect, not a drag
      inst.__selectUser = false;
      const a = (p.areas || [])[0], r = a && a.coordRange;
      if (!r || r.length !== 2) return;
      const lo = Math.min(r[0], r[1]), hi = Math.max(r[0], r[1]);
      if (!(hi > lo)) return;                       // a click, not a sweep
      const own = _bindOwner(sel.name);
      if (!own) return;
      api('POST', '/api/bind/' + own.cell, { name: sel.name, value: [lo, hi] })
        .then(window.slateApplyAck || window.updateStates).catch(() => {});
    });
  }
  // Reflect the bind onto the brush, so moving the slider moves the brush. Never counts as a
  // gesture (no pointer went down), so it cannot echo back.
  if (cur) {
    try {
      inst.dispatchAction({ type: 'brush', areas: [{ brushType: 'lineX', xAxisIndex: 0, coordRange: cur }] });
    } catch (_) {}
  }
}

function _wireEchartReplay(inst, spec) {
  if (!inst || inst.__replayWired) return;         // renders repeat; listeners must not accumulate
  const marks = ((spec && spec.series) || [])
    .map((s, i) => (s && s.__replay) ? Object.assign({ series: i, base: s.data || [] }, s.__replay) : null)
    .filter(Boolean);
  if (!marks.length) return;
  inst.__replayWired = true;
  window.Slate.replay.wire(marks, function (slice, m) {
    // series merge by INDEX, so naming only the changed one leaves the reader's zoom, roam and legend
    // state untouched through every step of a drag. A full replace would not.
    const arr = [];
    for (let k = 0; k < m.series; k++) arr.push({});
    arr.push({ data: _replayEntries(m.base, m, slice) });
    const patch = { series: arr };
    // A colour scale was fitted to whichever slice drew first; leaving it pinned clips every other
    // one. This applies to ANY rank — a calendar heatmap is rank 1 and was silently excluded, so a
    // replayed calendar kept the first region's range and saturated on a busier one.
    //
    // A PIECEWISE visualMap is left alone: its `pieces` are an authored statement about what the
    // colours mean, and refitting bounds it doesn't use would either do nothing or quietly change
    // that meaning between control positions.
    if (spec.visualMap && !_vmPiecewise(spec.visualMap)) {
      let lo = Infinity, hi = -Infinity;
      const scan = v => Array.isArray(v) ? v.forEach(scan)
                      : (typeof v === 'number' && isFinite(v) && ((v < lo && (lo = v)), (v > hi && (hi = v))));
      scan(slice);
      if (isFinite(lo) && isFinite(hi)) patch.visualMap = { min: lo, max: hi };
    }
    inst.setOption(patch);
  });
}

// Only charts on screen: one in a hidden container (a notebook behind the deck, a closed panel) would
// measure as zero width and collapse. Whoever shows it again resizes it then.
window.addEventListener('resize', () => Object.values(charts).flat().forEach(c => {
  const d = c.getDom && c.getDom(); if (d && d.offsetWidth > 0) c.resize();
}));
// Late size heal: a chart initialized before its div finished layout has a 0×0 canvas, and
// the synchronous heal inside _geoSafeSetOption can't see the final size yet (clientWidth
// is still 0 in the same frame). Check again next frame and once more after layout settles.
function _healSizesSoon(insts) {
  const heal = () => insts.forEach(inst => {
    try {
      const dom = inst.getDom && inst.getDom();
      if (dom && dom.isConnected && (dom.clientWidth !== inst.getWidth() || dom.clientHeight !== inst.getHeight()))
        inst.resize();
    } catch (_) {}
  });
  requestAnimationFrame(heal);
  setTimeout(heal, 250);
}

// ── Interactive data tables (hand-rolled; no CDN dep) ────────────────────────
// A cell's `c.tables` is a list of {columns, rows, opts}; rows hold JSON-safe
// scalars (numbers stay numeric → numeric sort). Sort / filter / page are pure
// client state kept per (cell id, table index) in `tableState`, so they survive
// reactive recomputes — only the row data is re-filled when data changes.
function _cmp(a, b) {
  if (a == null && b == null) return 0;
  if (a == null) return -1; if (b == null) return 1;
  if (typeof a === 'number' && typeof b === 'number') return a - b;
  return String(a).localeCompare(String(b), undefined, { numeric: true });
}
// Columns are {name,type,align,format,sortable,filterable} objects (older specs may be bare strings).
const _colName = c => (typeof c === 'string' ? c : c.name);

// ── Cell formatter — the JS mirror of Julia `_format_cell` (src/format.jl) ────
// MUST match the Julia output; the golden fixture test/fixtures/format_cases.json is asserted from
// both sides. Rounding is hand-rolled (half-away-from-zero) to avoid `toFixed` divergence.
function _asNumber(v) {
  if (typeof v === 'number') return isFinite(v) ? v : null;
  if (typeof v === 'boolean') return null;
  if (typeof v === 'string') { const n = parseFloat(v); return isNaN(n) ? null : n; }
  return null;
}
function _roundDec(x, d) {                          // half-away-from-zero → plain decimal string
  const neg = x < 0;
  const u = Math.floor(Math.abs(x) * Math.pow(10, d) + 0.5);
  let s = String(u);
  if (d > 0) { while (s.length < d + 1) s = '0' + s; s = s.slice(0, s.length - d) + '.' + s.slice(s.length - d); }
  return (neg && u !== 0) ? '-' + s : s;
}
function _group3(dec) {
  const neg = dec[0] === '-', body = neg ? dec.slice(1) : dec;
  const dot = body.indexOf('.'), ip = dot < 0 ? body : body.slice(0, dot), rest = dot < 0 ? '' : body.slice(dot);
  let out = ''; const n = ip.length;
  for (let i = 0; i < n; i++) { if (i > 0 && (n - i) % 3 === 0) out += ','; out += ip[i]; }
  return (neg ? '-' : '') + out + rest;
}
const _maybeGroup = (dec, sep) => (sep ? _group3(dec) : dec);
function _sci(x, sig) {
  if (x === 0) return '0e0';
  const neg = x < 0, ax = Math.abs(x); let e = Math.floor(Math.log10(ax)); const m = ax / Math.pow(10, e);
  let ms = _roundDec(m, Math.max(sig - 1, 0));
  if (parseFloat(ms) >= 10) { e += 1; ms = _roundDec(m / 10, Math.max(sig - 1, 0)); }
  return (neg ? '-' : '') + ms + 'e' + String(e);
}
const _BYTE_UNITS = ['B', 'KB', 'MB', 'GB', 'TB', 'PB'];
function _bytes(x, d) {
  const neg = x < 0; let ax = Math.abs(x), i = 0;
  while (ax >= 1024 && i < _BYTE_UNITS.length - 1) { ax /= 1024; i++; }
  return (neg ? '-' : '') + _roundDec(ax, i === 0 ? 0 : d) + ' ' + _BYTE_UNITS[i];
}
// Clean default render for a raw value when a column has NO explicit format (mirrors Julia
// `_clean_default`): integers as-is; other numbers rounded to `_DEFAULT_SIGDIGITS` significant
// figures (trailing zeros stripped), scientific notation outside a normal display range. A column
// that needs full precision opts in via an explicit format spec.
const _DEFAULT_SIGDIGITS = 6;
function _stripTrailingZeros(s) {
  if (s.indexOf('.') < 0) return s;
  s = s.replace(/0+$/, '');
  return s.endsWith('.') ? s.slice(0, -1) : s;
}
function _cleanDefault(v) {
  if (v == null) return '';
  if (typeof v !== 'number' || !isFinite(v)) return String(v);
  if (v === Math.round(v) && Math.abs(v) < 1e15) return String(Math.round(v));
  const av = Math.abs(v);
  if (av >= 1e15 || av < 1e-4) {
    const s = _sci(v, _DEFAULT_SIGDIGITS);
    const idx = s.indexOf('e');
    return _stripTrailingZeros(s.slice(0, idx)) + s.slice(idx);
  }
  const e = Math.floor(Math.log10(av));
  const d = Math.max(_DEFAULT_SIGDIGITS - 1 - e, 0);
  return _stripTrailingZeros(_roundDec(v, d));
}
function fmtCell(value, fmt) {
  if (value == null) return '';
  if (!fmt) return _cleanDefault(value);
  const n = _asNumber(value);
  if (n === null) return String(value);            // non-numeric cell in a formatted column → raw
  const kind = fmt.kind || 'fixed';
  const digits = (fmt.digits != null) ? fmt.digits : null;
  const sep = !!fmt.sep, prefix = fmt.prefix || '', suffix = fmt.suffix || '';
  let body;
  if (kind === 'integer') body = _maybeGroup(_roundDec(n, 0), sep);
  else if (kind === 'percent') body = _roundDec(n * 100, digits == null ? 1 : digits) + '%';
  else if (kind === 'currency') body = _maybeGroup(_roundDec(n, digits == null ? 2 : digits), sep);
  else if (kind === 'scientific') body = _sci(n, digits == null ? 3 : digits);
  else if (kind === 'bytes') body = _bytes(n, digits == null ? 1 : digits);
  else body = _maybeGroup(_roundDec(n, digits == null ? 2 : digits), sep);   // fixed
  const neg = body[0] === '-';                      // sign sits OUTSIDE the prefix: -$1,234.50
  const core = neg ? body.slice(1) : body;
  return (neg ? '-' : '') + prefix + core + suffix;
}
// ── end cell formatter (marker for the Node parity test test/js/format_parity.mjs) ──
// Returns whether the work actually happened — see `renderAnimation` (animate.js) for why the
// caller must not memoize a render it could not perform: with specs to draw and no host yet, the
// tables would be marked rendered and never appear until a page reload.
function renderTables(c) {
  const specs = c.tables || [];
  const host = document.querySelector('#cell-' + c.id + ' .tables');
  const done = !!host || !specs.length;
  if (host) {                                   // code-cell tables host
    if (!specs.length) { host.innerHTML = ''; delete tableState[c.id]; }
    else {
      const states = tableState[c.id] || (tableState[c.id] = []);
      states.length = specs.length;             // drop view-state for removed tables
      while (host.children.length > specs.length) host.removeChild(host.lastChild);
      specs.forEach((spec, i) => {
        if (!states[i]) states[i] = { sort: null, filter: '', page: 0, pageSize: spec.paged ? (spec.pageSize || 50) : 25 };
        let wrap = host.children[i];
        if (!wrap) { wrap = document.createElement('div'); wrap.className = 'slatetable'; host.appendChild(wrap); }
        drawTable(wrap, spec, states[i]);
      });
    }
  }
  // Inline `{{ slate_table(…) / df }}` placeholders in a markdown cell.
  document.querySelectorAll('#cell-' + c.id + ' .itable').forEach(el => {
    const spec = specs[+el.dataset.i]; if (!spec) return;
    el.classList.add('slatetable');
    el._st = el._st || { sort: null, filter: '', page: 0, pageSize: spec.paged ? (spec.pageSize || 50) : 25 };
    drawTable(el, spec, el._st);
  });
  return done;
}
// Build the persistent shell once per column-signature; refresh fills the body.
// `sel` (optional) turns on ROW SELECTION (TableSelect @bind): {value, onSelect(origIdx1)} — rows
// become clickable and the row at 1-based ORIGINAL index `value()` is highlighted. Sorting/filtering
// reorder the view, so each row carries its original index (into spec.rows), which is what's bound.
function drawTable(wrap, spec, st, sel) {
  wrap._sel = sel || null;
  // Keep the CURRENT spec on the element. The persistent sort/filter/viz handlers are built ONCE in
  // _buildShell (the shell isn't rebuilt while the column signature is unchanged), so they must read the
  // live spec here rather than one captured at build time — a reactively-growing table replaces spec.rows
  // (e.g. 1 → 15) without a shell rebuild, and a stale closure would sort/filter the original tiny spec.
  wrap._spec = spec;
  const cols = spec.columns || [];
  const sig = (spec.paged ? 'p:' : 'e:') + _titleOf(spec) + '\u0002' + cols.map(_colName).join('');
  if (wrap._sig !== sig) { _buildShell(wrap, cols, spec, st); wrap._sig = sig; }
  _refreshTable(wrap, spec, st);
}
// A table's optional caption. Part of the shell's signature (above), since the shell is built once
// and a changed caption must rebuild it.
function _titleOf(spec) { return (spec && spec.opts && spec.opts.title) || ''; }

function _buildShell(wrap, cols, spec, st) {
  wrap.innerHTML = '';
  const title = _titleOf(spec);
  if (title) {
    const h = document.createElement('div'); h.className = 'st-title'; h.textContent = title;
    wrap.appendChild(h);
  }
  const bar = document.createElement('div'); bar.className = 'st-bar';
  const fi = document.createElement('input');
  fi.type = 'text'; fi.className = 'st-filter';
  fi.placeholder = spec.paged ? 'search…' : 'filter…'; fi.value = st.filter;
  const doFilter = () => { st.filter = fi.value; st.page = 0; _refreshTable(wrap, wrap._spec, st); };
  fi.oninput = spec.paged ? debounce(doFilter, 250) : doFilter;   // paged hits the server → debounce
  const info = document.createElement('span'); info.className = 'st-info';
  bar.appendChild(fi); bar.appendChild(info);
  if (cols.some(c => c && c.viz)) {                          // in-cell viz present → a show/hide toggle
    const vb = document.createElement('button'); vb.className = 'st-viztoggle'; vb.title = 'toggle in-cell bars / heat';
    vb.textContent = st.vizOff ? '▢ viz' : '▤ viz';
    vb.onclick = () => { st.vizOff = !st.vizOff; vb.textContent = st.vizOff ? '▢ viz' : '▤ viz'; _refreshTable(wrap, wrap._spec, st); };
    bar.appendChild(vb);
  }
  wrap.appendChild(bar);
  const tbl = document.createElement('table'); tbl.className = 'st-table';
  const thead = document.createElement('thead'); const htr = document.createElement('tr');
  const ths = cols.map((c, ci) => {
    const th = document.createElement('th'); th.dataset.label = _colName(c);
    const sortable = typeof c === 'string' || c.sortable !== false;
    if (sortable) th.onclick = () => {
      if (st.sort && st.sort.col === ci) st.sort.dir = st.sort.dir === 'asc' ? 'desc' : 'asc';
      else st.sort = { col: ci, dir: 'asc' };
      _refreshTable(wrap, wrap._spec, st);
    }; else th.style.cursor = 'default';
    htr.appendChild(th); return th;
  });
  thead.appendChild(htr); tbl.appendChild(thead);
  const tbody = document.createElement('tbody'); tbl.appendChild(tbody);
  // Scroll wrapper: a wide table pans horizontally instead of squeezing/clipping its
  // columns. Only the table scrolls — the filter bar and pagination stay put.
  const scroll = document.createElement('div'); scroll.className = 'st-scroll';
  scroll.appendChild(tbl); wrap.appendChild(scroll);
  const pag = document.createElement('div'); pag.className = 'st-pag'; wrap.appendChild(pag);
  wrap._refs = { fi, info, ths, tbody, pag };
}
function _drawArrows(wrap, st) {
  wrap._refs.ths.forEach((th, ci) => {
    const arr = st.sort && st.sort.col === ci ? (st.sort.dir === 'desc' ? ' ▾' : ' ▴') : '';
    th.textContent = th.dataset.label + arr;
  });
}
// Dispatch: eager tables compute locally; paged tables fetch a page from the server.
function _refreshTable(wrap, spec, st) {
  if (spec.paged) return _refreshPaged(wrap, spec, st);
  const allRows = spec.rows || [];
  const f = st.filter.trim().toLowerCase();
  // Carry each row's ORIGINAL index [row, i] through filter+sort so a selected row still maps back to
  // its position in spec.rows (the bound value) after the view is reordered.
  let idxd = allRows.map((r, i) => [r, i]);
  if (f) idxd = idxd.filter(([r]) => r.some(v => v != null && String(v).toLowerCase().includes(f)));
  if (st.sort) {
    const col = st.sort.col, mul = st.sort.dir === 'desc' ? -1 : 1;
    idxd = idxd.slice().sort((a, b) => _cmp(a[0][col], b[0][col]) * mul);
  }
  const total = idxd.length;
  const pages = Math.max(1, Math.ceil(total / st.pageSize));
  st.page = Math.min(Math.max(0, st.page), pages - 1);
  const start = st.page * st.pageSize;
  const page = idxd.slice(start, start + st.pageSize);
  _fillTable(wrap, spec, st, page.map(x => x[0]), total, allRows.length, page.map(x => x[1]));
}
// Server-paged: POST the request; a request token discards superseded responses.
function _refreshPaged(wrap, spec, st) {
  const token = (wrap._tok = (wrap._tok || 0) + 1);
  _drawArrows(wrap, st);                          // immediate feedback while the fetch is in flight
  const body = {
    table_id: spec.tableId, page: st.page + 1, page_size: st.pageSize,
    sort_col: st.sort ? st.sort.col + 1 : 0,
    sort_desc: !!(st.sort && st.sort.dir === 'desc'),
    search: st.filter.trim(),
  };
  api('POST', '/api/table-page', body).then(res => {
    if (token !== wrap._tok) return;              // a newer request already went out
    const total = res.total || 0;
    const pages = Math.max(1, Math.ceil(total / st.pageSize));
    if (st.page > pages - 1) { st.page = pages - 1; _refreshPaged(wrap, spec, st); return; }
    _fillTable(wrap, spec, st, res.rows || [], total, spec.opts ? spec.opts.nrows : total);
  }).catch(() => {});
}
// Shared render of one page into the shell (body rows, info line, pagination). `pageIdx` (optional,
// eager tables) is each page row's ORIGINAL index — used only in selection mode.
function _fillTable(wrap, spec, st, pageRows, total, baseCount, pageIdx) {
  const { info, tbody, pag } = wrap._refs;
  _drawArrows(wrap, st);
  const start = st.page * st.pageSize;
  const sel = wrap._sel;                                 // selection mode (TableSelect), else null
  const curSel = sel ? (sel.value() || 0) : 0;           // 1-based original index currently bound
  tbody.innerHTML = '';
  const cols = spec.columns || [];
  pageRows.forEach((r, k) => {
    const tr = document.createElement('tr');
    r.forEach((v, ci) => {
      const col = cols[ci] || {};
      const td = document.createElement('td');
      const numeric = col.type === 'int' || col.type === 'float' || (col.type == null && typeof v === 'number');
      const align = col.align || (numeric ? 'right' : 'left');   // ColumnDef.align (default from type)
      td.className = (numeric ? 'num ' : '') + 'align-' + align;
      td.textContent = col.format ? fmtCell(v, col.format) : _cleanDefault(v);
      td.title = td.textContent;
      if (col.viz && col.domain && !st.vizOff && typeof v === 'number') {   // in-cell bar/heat (toggleable), scaled over the domain
        const lo = col.domain[0], hi = col.domain[1], f = hi > lo ? Math.max(0, Math.min(1, (v - lo) / (hi - lo))) : 1;
        if (col.viz === 'bar') { const p = (f * 100).toFixed(1); td.style.background = 'linear-gradient(to right,rgba(88,166,255,.20) ' + p + '%,transparent ' + p + '%)'; }
        else if (col.viz === 'heat') td.style.background = 'rgba(88,166,255,' + (0.05 + 0.32 * f).toFixed(3) + ')';
      }
      tr.appendChild(td);
    });
    if (sel && pageIdx) {                                // clickable, highlightable selection row
      const oi = pageIdx[k] + 1;                         // 1-based original index = the bound value
      tr.dataset.row = oi;
      tr.classList.add('selrow');
      if (oi === curSel) tr.classList.add('on');
      tr.onclick = () => sel.onSelect(oi);
    }
    tbody.appendChild(tr);
  });
  let txt = `${total ? start + 1 : 0}–${start + pageRows.length} of ${total}`;
  if (baseCount != null && total !== baseCount) txt += ` (filtered from ${baseCount})`;
  if (spec.opts && spec.opts.truncated) txt += ` · capped at ${(spec.rows || []).length} of ${spec.opts.nrows}`;
  info.textContent = txt;
  const pages = Math.max(1, Math.ceil(total / st.pageSize));
  pag.innerHTML = '';
  if (pages > 1) {
    const go = to => { st.page = Math.max(0, Math.min(pages - 1, to)); _refreshTable(wrap, wrap._spec, st); };
    const mk = (label, to, disabled) => {
      const b = document.createElement('button'); b.textContent = label; b.disabled = disabled;
      b.onclick = () => go(to); return b;
    };
    pag.appendChild(mk('«', 0, st.page <= 0));                    // first
    pag.appendChild(mk('‹ prev', st.page - 1, st.page <= 0));
    const lbl = document.createElement('span'); lbl.className = 'st-page';
    lbl.textContent = `page ${st.page + 1} / ${pages}`; lbl.title = 'click to jump to a page';
    lbl.onclick = () => {                                          // click the label → a go-to input
      const inp = document.createElement('input'); inp.type = 'number'; inp.className = 'st-goto';
      inp.min = 1; inp.max = pages; inp.value = st.page + 1;
      lbl.replaceWith(inp); inp.focus(); inp.select();
      const commit = jump => { inp.onblur = null;
        if (jump) { const n = parseInt(inp.value, 10); if (!isNaN(n)) return go(n - 1); }   // go() clamps to [1, pages]
        _refreshTable(wrap, wrap._spec, st); };
      inp.onkeydown = e => { if (e.key === 'Enter') commit(true); else if (e.key === 'Escape') commit(false); };
      inp.onblur = () => commit(true);
    };
    pag.appendChild(lbl);
    pag.appendChild(mk('next ›', st.page + 1, st.page >= pages - 1));
    pag.appendChild(mk('»', pages - 1, st.page >= pages - 1));    // last
  }
}

// ── Math for explanation ─────────────────────────────────────────────────────────────────────
// A few macros let an equation take part in a presentation: a term can be named (it then keeps one
// colour wherever it appears, and glides into place when the next equation has it too), and a term can
// arrive, light up, be cancelled or leave on a build step. They are `\htmlClass` wrappers, carrying
// the term's name and step number as classes, so the deck finds them like any other build item; outside
// a deck they render as plain, coloured math. Only `\htmlClass` is trusted, which adds a class and
// nothing else, so cell output cannot use TeX to set styles or links.
const SLATE_TEX_MACROS = {
  '\\term':     '\\htmlClass{term term-#1}{#2}',
  '\\termc':    '\\htmlClass{term term-#1 tc-#2}{#3}',
  '\\step':     '\\htmlClass{step}{#1}',
  '\\stepat':   '\\htmlClass{step stepat-#1}{#2}',
  '\\hl':       '\\htmlClass{step highlight}{#1}',
  '\\hlat':     '\\htmlClass{step highlight stepat-#1}{#2}',
  '\\cancelat': '\\htmlClass{step mcancel stepat-#1}{\\cancel{#2}}',
  '\\fadeat':   '\\htmlClass{step fade-out stepat-#1}{#2}',
  '\\focusat':  '\\htmlClass{step focus stepat-#1}{#2}',
  '\\note':     '\\htmlClass{eqnote}{\\text{#1}}',
  '\\brace':    '\\htmlClass{step brace}{\\underbrace{#1}_{\\htmlClass{brace-label}{\\text{#2}}}}',
  '\\braceat':  '\\htmlClass{step brace stepat-#1}{\\underbrace{#2}_{\\htmlClass{brace-label}{\\text{#3}}}}',
  '\\obraceat': '\\htmlClass{step brace stepat-#1}{\\overbrace{#2}^{\\htmlClass{brace-label}{\\text{#3}}}}',
};
function slateKatexOpts(extra) {
  return Object.assign({
    throwOnError: false, strict: 'ignore', macros: Object.assign({}, SLATE_TEX_MACROS),
    trust: ctx => ctx.command === '\\htmlClass',
  }, extra || {});
}
// The colour a named term wears, from a palette of well-separated hues tuned for a dark slide. Terms
// take colours in the order they first appear in the notebook, so the first several are all distinct and
// a term keeps its colour on every slide; `\termc{name}{color}{…}` pins one by palette name or hex.
const SLATE_TERM_PALETTE = {
  blue: '#58c4dd', yellow: '#f4d345', red: '#fc6255', green: '#83c167', purple: '#a98bd8',
  orange: '#f39c4b', teal: '#4fd1c5', pink: '#e879b9', lime: '#c5e063', sky: '#8ab4ff',
};
const _TERM_HUES = Object.values(SLATE_TERM_PALETTE);
let _termOrderKey = '', _termOrder = new Map(), _termPick = new Map();
function _termIndex(name) {
  const cells = (typeof nbState !== 'undefined' && nbState && nbState.cells) || null;
  if (!cells) return -1;
  const key = cells.map(c => c.hash || '').join(',');
  if (key !== _termOrderKey) {
    _termOrderKey = key; _termOrder = new Map(); _termPick = new Map();
    for (const c of cells) for (const m of String(c.source || '').matchAll(/\\term(c?)\{([A-Za-z0-9_-]+)\}(?:\{([A-Za-z0-9#]+)\})?/g)) {
      if (!_termOrder.has(m[2])) _termOrder.set(m[2], _termOrder.size);
      if (m[1] && m[3] && !_termPick.has(m[2])) _termPick.set(m[2], m[3].replace(/^#/, ''));
    }
  }
  return _termOrder.has(name) ? _termOrder.get(name) : -1;
}
function slateTermColor(name, pick) {
  if (pick && SLATE_TERM_PALETTE[pick]) return SLATE_TERM_PALETTE[pick];
  if (pick && /^[0-9a-f]{3,8}$/i.test(pick)) return '#' + pick;
  let i = _termIndex(name);
  if (i < 0) {                                  // no notebook to order by (an export): by name
    let h = 2166136261;
    for (let k = 0; k < name.length; k++) { h ^= name.charCodeAt(k); h = Math.imul(h, 16777619); }
    i = h >>> 0;
  }
  return _TERM_HUES[i % _TERM_HUES.length];
}
// A chart series named like a term wears the term's colour, so the ω in an equation and the curve it
// controls read as one thing — in the notebook, on a slide, in the presenter's preview.
function _colorSeriesByTerms(inst) {
  if (_termIndex('') === -1 && !_termOrder.size) return;
  let opt; try { opt = inst.getOption(); } catch (e) { return; }
  const series = (opt && opt.series) || [];
  if (!series.some(x => x.name && _termOrder.has(x.name))) return;
  const upd = series.map(x => {
    if (!x.name || !_termOrder.has(x.name)) return {};
    const col = slateTermColor(x.name, _termPick.get(x.name));
    return { itemStyle: { color: col }, lineStyle: { color: col }, areaStyle: x.areaStyle ? { color: col } : undefined };
  });
  try { inst.setOption({ series: upd }); } catch (e) {}
}
function _termName(el) {
  for (const c of el.classList) if (c.startsWith('term-')) return c.slice(5);
  return null;
}
function _colorTerms(root) {
  if (!root || !root.querySelectorAll) return;
  for (const t of root.querySelectorAll('.katex .term')) {
    const name = _termName(t); if (!name) continue;
    let pick = null; for (const c of t.classList) if (c.startsWith('tc-')) pick = c.slice(3);
    t.style.color = slateTermColor(name, pick || _termPick.get(name));
  }
}
window.SLATE_TEX_MACROS = SLATE_TEX_MACROS;
window.slateKatexOpts = slateKatexOpts;
window.slateTermColor = slateTermColor;
window.slateTermName = _termName;
window.slateColorSeries = inst => _colorSeriesByTerms(inst);

// Typeset any LaTeX ($…$ / $$…$$ / \(…\) / \[…\]) inside `el` with KaTeX. Safe to
// call before KaTeX has loaded (no-op) and re-call (auto-render skips done spans).
// A code cell's unmounted placeholder is a <pre> (in KaTeX's default ignore list); a mounted
// CodeMirror editor is skipped by class below, so editor `$` is never touched.
function typeset(el) {
  if (!el) return;
  _hydrateAssetMedia(el);
  // Output `text/latex` blocks render in DISPLAY mode so they match markdown
  // `$$…$$` sizing (a LaTeXString arrives as inline `$…$`, which KaTeX would
  // otherwise typeset cramped). Render them explicitly first; cache the raw TeX
  // on the node so re-typeset (every /state poll) stays idempotent.
  if (typeof katex !== 'undefined' && el.querySelectorAll) {
    const blocks = el.matches && el.matches('.disp.latex') ? [el] : [...el.querySelectorAll('.disp.latex')];
    blocks.forEach(d => {
      if (d.dataset.tex === undefined) d.dataset.tex = d.textContent;
      let t = d.dataset.tex.trim();
      if (t.startsWith('$$') && t.endsWith('$$')) t = t.slice(2, -2);
      else if (t.startsWith('$') && t.endsWith('$')) t = t.slice(1, -1);
      else if (t.startsWith('\\[') && t.endsWith('\\]')) t = t.slice(2, -2);
      else if (t.startsWith('\\(') && t.endsWith('\\)')) t = t.slice(2, -2);
      try { katex.render(t, d, slateKatexOpts({ displayMode: true })); } catch (e) {}
    });
  }
  if (typeof renderMathInElement !== 'function') return;
  try {
    renderMathInElement(el, slateKatexOpts({
      delimiters: [
        { left: '$$', right: '$$', display: true },
        { left: '\\[', right: '\\]', display: true },
        { left: '$', right: '$', display: false },
        { left: '\\(', right: '\\)', display: false },
      ],
      // `text/latex` blocks are typeset whole above, and already-typeset math keeps its TeX source
      // in a hidden MathML <annotation>. A `$…$` inside either (math within \text{}) is part of
      // the surrounding formula, not a formula of its own. A mounted CodeMirror editor is
      // contenteditable DOM: typesetting inside it is read by the editor as an edit to the source.
      ignoredClasses: ['katex', 'latex', 'cm-editor'],
    }));
  } catch (e) {}
  _colorTerms(el);
}
// ── Background hydration scheduler ──────────────────────────────────────────────
// A big notebook's per-cell setup (mounting CodeMirror editors, typesetting KaTeX) costs ~tens of
// ms each — doing it ALL in the first render batch freezes the tab for seconds before anything
// paints. Instead, that work is ENQUEUED here and drained in small time-budgeted chunks during
// idle time: the page paints immediately (static placeholders + server-rendered HTML) and stays
// responsive while editors/math fill in behind it. Work is keyed + de-duped (newest fn wins).
const _hydQ = new Map();
let _hydPumping = false;
// A hidden tab never goes idle, so an idle callback alone would leave the queue waiting until the
// tab is shown — and a notebook changes most often while its tab is in the background (the file
// edited in another window). The timeout runs it anyway.
const _ric = window.requestIdleCallback ? (f => window.requestIdleCallback(f, { timeout: 500 }))
                                        : (f => setTimeout(() => f({ timeRemaining: () => 10 }), 16));
function _pumpHyd(deadline) {
  const budget = 14, t0 = performance.now();        // ≤14ms/chunk keeps each task well under a frame
  for (const [k, fn] of _hydQ) {
    _hydQ.delete(k);
    try { fn(); } catch (_) {}
    const left = (deadline && deadline.timeRemaining) ? deadline.timeRemaining() : (budget - (performance.now() - t0));
    if (performance.now() - t0 > budget || left < 3) break;
  }
  if (_hydQ.size) _ric(_pumpHyd); else _hydPumping = false;
}
// Enqueue keyed work to run during idle time.
window.hydrateSoon = (key, fn) => { _hydQ.set(key, fn); if (!_hydPumping) { _hydPumping = true; _ric(_pumpHyd); } };
// Run a queued task NOW, jumping the idle queue — for a cell the user is about to interact with.
window.hydrateNow = key => { const fn = _hydQ.get(key); if (fn) { _hydQ.delete(key); try { fn(); } catch (_) {} return true; } return false; };
// Run the queued tasks whose key starts with `prefix`, now: the math still waiting to be typeset
// (`'ts:'`) before the page is captured for an inspect raster or an export, which must show it.
window.hydrateAll = (prefix = '') => {
  for (const [k, fn] of _hydQ) if (k.startsWith(prefix)) { _hydQ.delete(k); try { fn(); } catch (_) {} }
};
// Typeset KaTeX off the critical path (text paints first; math fills in a tick later).
window.typesetSoon = (el, key) => { if (el) window.hydrateSoon('ts:' + (key || ''), () => typeset(el)); };
// Work after an output swap — typesetting its math, clamping a tall text block — runs in one
// pass per frame for every output swapped in that frame, in phases: read which outputs are near the
// viewport (one layout), typeset those (the rest when idle), then clamp, measuring every block
// together. Done per output as each swap lands, it forced a layout of the whole page per output,
// and a run of many cells (a worker restart re-runs the notebook) blocked the page for seconds.
// The pass runs before the next paint, so math near the viewport settles before it is seen.
const _afterSwap = new Map();     // element → { typeset: key | undefined, clamp: bool }
let _afterSwapPending = false;
function _scheduleAfterSwap() {
  if (_afterSwapPending) return;
  _afterSwapPending = true;
  if (document.hidden) setTimeout(_runAfterSwap, 50);   // a hidden tab gets no animation frames
  else requestAnimationFrame(_runAfterSwap);
}
function _runAfterSwap() {
  _afterSwapPending = false;
  const items = [..._afterSwap].filter(([el]) => el.isConnected);
  _afterSwap.clear();
  items.forEach(([el]) => observeHeight(el));
  const h = window.innerHeight || 800;
  const near = items.map(([el]) => { const r = el.getBoundingClientRect(); return r.top < h + 300 && r.bottom > -300; });
  items.forEach(([el, w], i) => {
    if (w.typeset === undefined) return;
    if (near[i]) { try { typeset(el); } catch (_) {} } else window.typesetSoon(el, w.typeset);
  });
  const roots = items.filter(([, w]) => w.clamp).map(([el]) => el);
  if (roots.length) _clampNow(roots);
}
// Typeset `el` in the next pass: now if it is in or near the viewport, else when idle.
window.typesetVisible = (el, key) => {
  if (!el) return;
  _afterSwap.set(el, { ...(_afterSwap.get(el) || {}), typeset: key || '' });
  _scheduleAfterSwap();
};
// Jupyter-style scrolled output: a tall TEXT block (stdout / value repr / warnings) is clamped to a
// max height with an in-place scroll + an Expand/Collapse toggle, so a big-but-not-massive result
// doesn't shove the whole page down. Figures, tables, and errors are left at full height. Idempotent
// per render — measures at natural height, (re)adds or removes the toggle as the content changes.
window._clampOutputs = (root) => {
  if (!root) return;
  _afterSwap.set(root, { ...(_afterSwap.get(root) || {}), clamp: true });
  _scheduleAfterSwap();
};
function _clampNow(roots) {
  const MAX = 480;   // px — ~30em; matches the .clamped CSS
  const blocks = roots.flatMap(root => [...root.querySelectorAll('.out, .val, .warn')]);
  blocks.forEach(b => b.classList.remove('clamped'));            // measure at natural height…
  const over = blocks.map(b => b.scrollHeight > MAX + 16);        // …all in one layout
  blocks.forEach((b, i) => {
    let btn = b.nextElementSibling;
    const hasBtn = btn && btn.classList && btn.classList.contains('outexpand');
    if (over[i]) {
      if (!b.classList.contains('expanded')) b.classList.add('clamped');
      if (!hasBtn) {
        btn = document.createElement('button');
        btn.className = 'outexpand';
        btn.textContent = b.classList.contains('expanded') ? '⤡ Collapse' : '⤢ Expand';
        btn.onclick = () => {
          const ex = b.classList.toggle('expanded');
          b.classList.toggle('clamped', !ex);
          btn.textContent = ex ? '⤡ Collapse' : '⤢ Expand';
          if (!ex) {                                            // collapse → don't strand the viewport
            const head = b.closest('.cell') && b.closest('.cell').querySelector('.cellhead');
            const r = head && head.getBoundingClientRect();
            if (r && r.top < 56) window.scrollTo({ top: window.scrollY + r.top - 60 });   // header scrolled off → bring it back
            else btn.scrollIntoView({ block: 'nearest' });      // header still visible → just keep the toggle in view
          }
        };
        b.after(btn);
      }
    } else if (hasBtn) { btn.remove(); b.classList.remove('expanded'); }
  });
}
// The last laid-out height of each output, recorded as layout happens anyway, so a swap can hold
// the old height without forcing a layout to read it.
window._heightObserver = typeof ResizeObserver === 'undefined' ? null : new ResizeObserver(entries => {
  for (const e of entries) e.target.__slateHeight = e.borderBoxSize && e.borderBoxSize[0] ? e.borderBoxSize[0].blockSize : e.contentRect.height;
});
// Record `el`'s height from its next layout on (once per element).
function observeHeight(el) {
  if (window._heightObserver && !el.__slateObserved) { window._heightObserver.observe(el); el.__slateObserved = true; }
}
// Synchronously typeset every cell currently in/near the viewport — call right AFTER a programmatic
// scroll (e.g. position restore), before paint, so deferred math doesn't render late and shift.
window.typesetInView = () => {
  const h = window.innerHeight || 800;
  for (const el of document.querySelectorAll('.cell .md, .cell .output')) {
    const r = el.getBoundingClientRect();
    if (r.top < h + 300 && r.bottom > -300) try { typeset(el); } catch (_) {}
  }
};

// KaTeX may finish loading after the first render; typeset everything once it's in (off the
// critical path — a big notebook's math would otherwise be one long task on the load event).
// Each cell is its own idle task, so a big notebook's math never becomes one long task; its outputs
// are observed for their heights (`_heightObserver`) from the start.
window.addEventListener('load', () => {
  document.querySelectorAll('#nb .cell .md, #nb .cell .output').forEach((el, i) => {
    window.typesetSoon(el, 'load:' + i);
    observeHeight(el);
  });
});
// Align the agent drawer's top with the first content cell (as positioned when scrolled
// to the top), so the drawer never covers the menu bar and lines up with the notebook.
// Measured off the real first cell — robust to topbar height, page padding, cell margins,
// font size and zoom. --topbar-h is the pre-measure fallback (see .agentpanel CSS).
function syncAgentTop() {
  const tb = document.querySelector('.topbar');
  if (tb) document.documentElement.style.setProperty('--topbar-h', tb.offsetHeight + 'px');
  // Document-flow top of the first cell (rect.top + scrollY) == its viewport position at
  // scroll 0, which is exactly the fixed drawer's `top`. Fall back to the cells container.
  const ref = document.querySelector('#nb .cell') || document.getElementById('nb');
  if (ref) {
    const top = Math.round(ref.getBoundingClientRect().top + window.scrollY);
    document.documentElement.style.setProperty('--agent-top', top + 'px');
  }
}
// Laid-out width of an element's visible direct children, gaps included. Measured this way rather than
// from scrollWidth, which would count a pill's absolutely-positioned popup menu as phantom content.
function _rowWidth(el) {
  const gap = parseFloat(getComputedStyle(el).columnGap || getComputedStyle(el).gap) || 0;
  const kids = [...el.children].filter(c => c.getBoundingClientRect().width > 0);
  let w = gap * Math.max(0, kids.length - 1);
  for (const c of kids) w += c.getBoundingClientRect().width;
  return w;
}
// Collapse the status pills in stages, but only as much as the row truly needs - measured, not pinned
// to fixed widths. The pills give way before the title does, and only as far as needed, so the change
// is monotonic: narrowing the row never makes the title grow back. The measurement holds the title at
// full width and the pills rigid, then picks the lowest collapse level whose content still fits; once
// the pills are icons and it still does not fit, the title truncates on its own. `data-pills` drives
// notebook.css. This shrinks nothing on screen - the trial sizing runs synchronously with no paint.
function fitTopbarPills() {
  const tb = document.querySelector('.topbar');
  const lead = tb && tb.querySelector('.topbar-lead');
  const title = document.getElementById('title');
  if (!tb || !lead || !tb.clientWidth) return;
  const cs = getComputedStyle(tb);
  const avail = tb.clientWidth - parseFloat(cs.paddingLeft) - parseFloat(cs.paddingRight);
  const tFlex = title ? title.style.flex : '';
  if (title) title.style.flex = '0 0 auto';   // measure with the whole title present and rigid
  let level = '2';
  for (const lv of ['0', '1', '2']) {
    tb.dataset.pills = lv;
    if (_rowWidth(lead) <= avail) { level = lv; break; }
  }
  if (title) title.style.flex = tFlex;
  tb.dataset.pills = level;
}
// Drop the action-button labels to icons (and the brand wordmark to its logo, via notebook.css) when
// the buttons with their labels would not fit on one row, so a narrow bar stays two rows rather than
// spilling onto a third. Measured, like the pills: `data-actions` reflects the full-label width.
function fitTopbarActions() {
  const tb = document.querySelector('.topbar');
  const actions = tb && tb.querySelector('.topbar-actions');
  if (!tb || !actions || !tb.clientWidth) return;
  const cs = getComputedStyle(tb);
  const avail = tb.clientWidth - parseFloat(cs.paddingLeft) - parseFloat(cs.paddingRight);
  tb.dataset.actions = 'full';   // measure the buttons with their labels present
  // The command-search field gives way first: when the lead and the full action group would not share
  // one row, it drops to its icon, so the bar only wraps where it would without the field.
  tb.dataset.search = 'full';
  const lead = tb.querySelector('.topbar-lead');
  const gap = parseFloat(cs.columnGap) || 0;
  if (lead && _rowWidth(lead) + gap + _rowWidth(actions) > avail) tb.dataset.search = 'icon';
  tb.dataset.actions = _rowWidth(actions) > avail ? 'icons' : 'full';
}
// One relayout pass: set the collapse for the current width, then re-measure the drawer offsets against
// the resulting bar height. Actions first (dropping the wordmark changes the lead), then the pills.
// Coalesced into an animation frame so a drag-resize does not force a synchronous measure inside every
// resize or ResizeObserver callback.
function relayoutTopbar() { fitTopbarActions(); fitTopbarPills(); syncAgentTop(); }
let _tbRaf = 0;
function scheduleTopbar() { if (_tbRaf) return; _tbRaf = requestAnimationFrame(() => { _tbRaf = 0; relayoutTopbar(); }); }
window.addEventListener('load', relayoutTopbar);
window.addEventListener('resize', scheduleTopbar);
(() => {
  const tb = document.querySelector('.topbar');
  if (!tb) return;
  // Width changes (window or the DAG panel) and content changes (a pill appearing, disappearing or
  // rewording) both change what fits. The collapse only hides text - it never mutates the DOM or the
  // topbar's own width - so it cannot feed back into either observer.
  if (window.ResizeObserver) new ResizeObserver(scheduleTopbar).observe(tb);
  if (window.MutationObserver) new MutationObserver(scheduleTopbar).observe(tb,
    { childList: true, subtree: true, characterData: true });
})();
relayoutTopbar();
// Every render of the notebook asks for this, and reading the layout right after a render forces the
// browser to lay out the whole page; requests within a frame are answered once, in the frame.
let _agentTopPending = false;
window.syncAgentTopSoon = () => {
  if (_agentTopPending) return;
  _agentTopPending = true;
  requestAnimationFrame(() => { _agentTopPending = false; syncAgentTop(); });
};

// Julia indexes source by UTF-8 *byte* offset (REPLCompletions), but CodeMirror
// works in UTF-16 char positions. Convert both ways so completion stays correct
// once the cell contains unicode (π, etc.) — otherwise the replace range drifts.
const _enc = new TextEncoder(), _dec = new TextDecoder();
const _byteLen = s => _enc.encode(s).length;
const _charFromByte = (code, b) => _dec.decode(_enc.encode(code).slice(0, b)).length;

// don't run cells (chat, completion, rename, agent log) are excluded.
let _busy = 0;
const _noBusy = /\/(chat|agent-log|complete|cell-rename)/;
const setBusy = () => document.getElementById('wdot').classList.toggle('busy', _busy > 0);
async function api(method, path, body) {
  const track = method === 'POST' && !_noBusy.test(path);
  if (track) { _busy++; setBusy(); }
  try {
    const r = await fetch(_apipath(path), {
      method, headers: {'Content-Type': 'application/json'},
      body: body ? JSON.stringify(body) : undefined
    });
    return r.json();
  } catch (e) {
    _showDisconnect();          // network error → the server is unreachable; surface it (don't fail silently)
    throw e;
  } finally { if (track) { _busy--; setBusy(); } }
}
// While disconnected, in-flight api() calls reject (a cell mid-run, a poll, …). The modal already
// explains it, so swallow those rejections rather than spamming the console with red noise.
window.addEventListener('unhandledrejection', e => { if (typeof _connDown !== 'undefined' && _connDown) e.preventDefault(); });


// ── Clicking a record field points at the source that produced it ──────────────────────────────
// The grid renders values, not code, so a field is a dead end unless it can say where it came
// from. The hub answers from the cell's own text (`/api/{id}/recordspan`): the variable that was
// put in, or the tuple itself when the field was written as a literal and there is no variable to
// point at. A matrix field is excluded — that click already opens the matrix.
// The TITLE is the click target, not the whole card: a field has two questions attached to it and
// one card cannot answer both. The name asks "where did this come from" and answers here; the value
// is left free to ask "what is this" (a matrix opens its rendering).
document.addEventListener('click', e => {
  if (!e.target.closest) return;
  const k = e.target.closest('.srec-k');
  if (!k) return;
  const f = k.parentElement && k.parentElement.closest('.srec-f');
  if (!f || !f.dataset.field) return;
  const cellEl = f.closest('[id^="cell-"]');
  if (!cellEl) return;
  const cellId = cellEl.id.slice(5);
  api('POST', '/api/recordspan', { cell: cellId, field: f.dataset.field })
    .then(r => { if (r && r.found && window.flashRange) window.flashRange(cellId, r.from, r.to); })
    .catch(() => {});
});

// ── A record's rows field, fanned out ──────────────────────────────────────────────────────────
// A vector of same-shaped NamedTuples renders as a stack of cards (record_display.jl). Clicking deals
// them into a strip you can swipe through, or into a table — the two answer different questions, so
// the choice is the reader's and is remembered. Escape or a click on the backdrop gathers them.
//
// The strip is on a FIXED layer, not in the field. A field is a cell in a record grid: laid out there
// the cards are clipped by it and bounded by its width, and anything growing in flow makes every
// sibling card in the row grow too. Lifting them off also makes the strip scrollable.
//
// The table is built HERE, from the cards, rather than shipped beside them: every value is already in
// the markup, and sending it twice would double what crosses the websocket and lands in the memo on
// every render for a view that may never be opened.
//
// Delegated from the document so it survives Preact re-renders; no round-trip.
const _SREC_VIEW_KEY = 'slate.recRowsView';
function _srecRowsTable(cards) {
  const keys = [...cards[0].querySelectorAll('.srec-ck')].map(k => k.textContent);
  const t = document.createElement('table');
  t.className = 'srec-tbl';
  t.innerHTML = '<thead><tr><th class="srec-tbl-i"></th>' +
    keys.map(k => '<th></th>').join('') + '</tr></thead><tbody></tbody>';
  [...t.querySelectorAll('thead th')].slice(1).forEach((th, i) => { th.textContent = keys[i]; });
  const body = t.querySelector('tbody');
  cards.forEach(c => {
    const tr = document.createElement('tr');
    const idx = document.createElement('td');
    idx.className = 'srec-tbl-i';
    idx.textContent = (c.querySelector('.srec-ci') || {}).textContent || '';
    tr.appendChild(idx);
    c.querySelectorAll('.srec-cv').forEach(v => {
      const td = document.createElement('td'); td.textContent = v.textContent; tr.appendChild(td);
    });
    body.appendChild(tr);
  });
  return t;
}
document.addEventListener('click', e => {
  const host = e.target.closest && e.target.closest('.srec-rows-open');
  if (!host || host.classList.contains('fan')) return;
  const cards = [...host.querySelectorAll('.srec-card')];
  if (cards.length < 2) return;
  e.preventDefault(); e.stopPropagation();

  // One fan at a time, and a hard sweep rather than a check: this also clears a panel left behind by
  // a page whose output was replaced while it was open, which otherwise sits over the notebook with
  // its own backdrop swallowing every click.
  document.querySelectorAll('.srec-fanovl, .srec-fanpanel').forEach(n => n.remove());
  document.querySelectorAll('.srec-rows-open.fan').forEach(n => n.classList.remove('fan'));

  const from = cards.map(c => c.getBoundingClientRect());
  const ovl = document.createElement('div');
  ovl.className = 'srec-fanovl';
  const panel = document.createElement('div');
  panel.className = 'srec-fanpanel';
  // Anchored where the pile is, not full-bleed: the expansion belongs to the field you clicked, and a
  // table that opens at the left edge of the window makes you re-find which field it came from. Left
  // edge at the pile, right edge at the window, so the strip still has room to scroll — and pulled
  // back only if the pile sits too near the right to leave any.
  // DOCUMENT coordinates, not viewport: the panel is absolutely positioned so it scrolls with the
  // page. Fixed, it stayed pinned while the notebook moved underneath — the table drifted away from
  // the field it belongs to, and anything taller than the window could not be scrolled into view.
  const _MIN_W = 340;
  const vw = document.documentElement.clientWidth;
  const left = Math.max(8, Math.min(from[0].left - 14, vw - _MIN_W));
  panel.style.top = (from[0].top + window.scrollY - 34) + 'px';
  panel.style.left = (left + window.scrollX) + 'px';
  panel.style.width = (vw - left - 8) + 'px';

  const bar = document.createElement('div');
  bar.className = 'srec-fanbar';
  const name = document.createElement('span');
  name.className = 'srec-fanname';
  const fcard = host.closest('.srec-f');
  name.textContent = (host.getAttribute('data-rowsfield') || '') +
    (fcard && fcard.querySelector('.srec-n') ? '  ' + fcard.querySelector('.srec-n').textContent : '');
  const toggle = document.createElement('button');
  toggle.className = 'srec-fantoggle';
  bar.appendChild(name); bar.appendChild(toggle);
  panel.appendChild(bar);

  const strip = document.createElement('div');
  strip.className = 'srec-fanstrip';
  cards.forEach(c => {
    const d = c.cloneNode(true);
    d.className = 'srec-card srec-fancard';
    d.style.position = 'static';
    strip.appendChild(d);
  });
  panel.appendChild(strip);
  // SIBLINGS, not nested: an absolutely positioned child of a fixed element is placed against that
  // element, so a panel inside the backdrop would still hang in the viewport. On `body` it is placed
  // against the document and travels with the page.
  document.body.appendChild(ovl);
  document.body.appendChild(panel);
  host.classList.add('fan');

  const clones = [...strip.children];
  let table = null;
  const setView = v => {
    localStorage.setItem(_SREC_VIEW_KEY, v);
    toggle.textContent = v === 'table' ? '▤ table' : '▦ cards';
    if (v === 'table') {
      if (!table) { table = _srecRowsTable(clones); panel.appendChild(table); }
      table.style.display = ''; strip.style.display = 'none';
    } else {
      if (table) table.style.display = 'none';
      strip.style.display = '';
    }
  };
  const start = localStorage.getItem(_SREC_VIEW_KEY) === 'table' ? 'table' : 'cards';
  toggle.addEventListener('click', ev => {
    ev.stopPropagation();
    setView(localStorage.getItem(_SREC_VIEW_KEY) === 'table' ? 'cards' : 'table');
  });

  // FLIP, cards view only: put them where flex does, measure, invert onto the pile, release. The
  // layout stays the real one — which is what lets it scroll — while the flight starts at the pile.
  if (start === 'cards') {
    const to = clones.map(d => d.getBoundingClientRect());
    clones.forEach((d, i) => {
      const f = from[Math.min(i, from.length - 1)];
      d.style.transition = 'none';
      d.style.transform = 'translate(' + (f.left - to[i].left) + 'px, ' + (f.top - to[i].top) + 'px)';
    });
    requestAnimationFrame(() => {
      ovl.classList.add('on');
      clones.forEach((d, i) => { d.style.transition = ''; d.style.transitionDelay = (i * 35) + 'ms'; d.style.transform = ''; });
    });
  } else {
    requestAnimationFrame(() => ovl.classList.add('on'));
  }
  setView(start);

  const drop = () => { ovl.remove(); panel.remove(); host.classList.remove('fan'); };
  const unbind = () => { document.removeEventListener('keydown', onKey); gone.disconnect(); };
  const closeNow = () => { unbind(); drop(); };
  const close = () => {
    unbind();
    ovl.classList.remove('on');
    if (strip.style.display !== 'none') {
      const now = clones.map(d => d.getBoundingClientRect());
      clones.forEach((d, i) => {
        const f = from[Math.min(i, from.length - 1)];
        d.style.transitionDelay = ((clones.length - 1 - i) * 25) + 'ms';
        d.style.transform = 'translate(' + (f.left - now[i].left) + 'px, ' + (f.top - now[i].top) + 'px)';
      });
    }
    setTimeout(drop, 440);
  };
  // A re-run replaces the output, so the pile these cards flew out of stops existing. Take the panel
  // down with it, and without the return flight: there is no longer a rectangle to fly back to.
  // Watched on `.cellslot` rather than `.cell`, because a re-render swaps the whole `.cell` out and an
  // observer attached to it would be watching a detached node.
  const gone = new MutationObserver(() => { if (!host.isConnected) closeNow(); });
  gone.observe(host.closest('.cellslot') || document.body, { childList: true, subtree: true });

  const onKey = ev => { if (ev.key === 'Escape') { ev.stopPropagation(); close(); } };
  // Anything that is not the content itself dismisses — the backdrop, and the panel's own empty space
  // beside and below the table, which reaches to the window edge so the strip has room to scroll.
  const maybeClose = ev => {
    if (!ev.target.closest('.srec-tbl, .srec-fancard, .srec-fanbar')) close();
  };
  ovl.addEventListener('click', maybeClose);
  panel.addEventListener('click', maybeClose);
  document.addEventListener('keydown', onKey);
});

// ── A cell output, full window ─────────────────────────────────────────────────────────────────
// A chart or a typeset equation opens window-sized from the ⤢ button in its corner, and a record's
// matrix field from its thumbnail. The large view is built again from the output's source (the
// chart's spec, the TeX) rather than by scaling the small one, so a downsampled heatmap gets real
// pixels per cell and the math stays sharp. Image outputs have their own view (imgzoom.js).
function slateOutputView(label) {
  const ovl = document.createElement('div');
  ovl.className = 'outview';
  ovl.setAttribute('role', 'dialog');
  ovl.setAttribute('data-slate-keys', '');            // the notebook's command keys stay out (keymap.js)
  ovl.innerHTML = '<div class="outview-bar"><span class="outview-label"></span>' +
    '<button type="button" title="Close (Esc)">✕</button></div><div class="outview-stage"></div>';
  const lab = ovl.querySelector('.outview-label'), stage = ovl.querySelector('.outview-stage');
  lab.textContent = label || '';
  const back = document.activeElement, cleanups = [];
  const onKey = ev => { if (ev.key === 'Escape') { ev.preventDefault(); ev.stopPropagation(); close(); } };
  function close() {
    if (!ovl.isConnected) return;
    for (const f of cleanups) { try { f(); } catch (_) {} }
    ovl.remove();
    document.removeEventListener('keydown', onKey, true);
    back && back.focus && back.focus({ preventScroll: true });
  }
  ovl.querySelector('.outview-bar button').addEventListener('click', close);
  // Only the empty space closes: a chart in the view is interactive (tooltip, zoom, brush).
  ovl.addEventListener('click', ev => { if (ev.target === ovl || ev.target === stage) close(); });
  document.addEventListener('keydown', onKey, true);
  document.body.appendChild(ovl);
  return { stage, close, isOpen: () => ovl.isConnected, setLabel: t => { lab.textContent = t; },
           onClose: f => cleanups.push(f) };
}
window.slateOutputView = slateOutputView;

// Width over height when the spec fixes both, as a matrix heatmap does to keep the matrix's shape.
function _fixedAspect(spec) {
  const sz = (spec && spec.__size) || spec || {};
  return typeof sz.width === 'number' && typeof sz.height === 'number' && sz.width > 0 && sz.height > 0
    ? sz.width / sz.height : 0;
}

function _outviewChart(v, spec) {
  const r = v.stage.getBoundingClientRect();
  let w = r.width, h = r.height;
  const a = _fixedAspect(spec);
  if (a) { w = Math.min(w, h * a); h = w / a; }
  const div = document.createElement('div');
  div.className = 'outview-chart';
  div.style.width = Math.floor(w) + 'px'; div.style.height = Math.floor(h) + 'px';
  v.stage.replaceChildren(div);
  let inst = null;
  v.onClose(() => { if (inst) try { inst.dispose(); } catch (_) {} });
  // A package-vendored lib must load before `init` (see `chartRuntime.scripts`).
  window.chartRuntime.scripts(spec).then(() => {
    if (!v.isOpen()) return;
    inst = _initChart(div, spec);
    return _ensurePrereqs(spec).then(() => v.isOpen() && _geoSafeSetOption(inst, spec));
  }).catch(() => {});
}

function _outviewTex(v, tex) {
  const d = document.createElement('div');
  d.className = 'outview-tex';
  v.stage.replaceChildren(d);
  try { katex.render(String(tex).trim().replace(/^\$\$|\$\$$/g, ''), d, slateKatexOpts({ displayMode: true })); }
  catch (_) { d.textContent = tex; return; }
  // Typeset at the base size, then scale the font so the expression fills the window.
  const r = v.stage.getBoundingClientRect();
  const k = Math.min(r.width / d.scrollWidth, r.height / d.scrollHeight, 4);
  if (k > 1) d.style.fontSize = (parseFloat(getComputedStyle(d).fontSize) * k * 0.92) + 'px';
}

const _cellIdOf = el => { const c = el.closest('[id^="cell-"]'); return c ? c.id.slice(5) : ''; };

// The corner button, added on first hover. A chart's div is re-filled by ECharts on a re-init, and a
// latex display by a re-render, so a button that went with them is made again.
document.addEventListener('pointerover', e => {
  const t = e.target && e.target.closest ? e.target.closest('.echarts > .echart, .disp.latex') : null;
  if (!t || (t._outexp && t._outexp.isConnected) || t.closest('.outview')) return;
  const b = document.createElement('button');
  b.type = 'button'; b.className = 'outexp'; b.title = 'Open full size'; b.textContent = '⤢';
  b.addEventListener('pointerdown', ev => ev.stopPropagation());
  b.addEventListener('click', ev => {
    ev.preventDefault(); ev.stopPropagation();
    const v = slateOutputView(_cellIdOf(t));
    if (t.classList.contains('echart')) t.__spec && _outviewChart(v, t.__spec);
    else _outviewTex(v, t.getAttribute('data-tex') || '');
  });
  t.appendChild(b); t._outexp = b;
}, true);

// A record's matrix field: the thumbnail's larger SVG (record_display.jl, in a <template>) shows at
// once, then the kernel that holds the value renders it with `slate_matrix`, the renderer a bare
// matrix gets. Delegated from the document so it keeps working across Preact re-renders.
document.addEventListener('click', e => {
  const host = e.target.closest && e.target.closest('.srec-mat-open');
  if (!host) return;
  const tpl = host.querySelector('template.srec-mat-full');
  if (!tpl) return;
  e.preventDefault(); e.stopPropagation();
  const label = tpl.getAttribute('data-label') || '';
  const v = slateOutputView(label);
  v.stage.appendChild(tpl.content.cloneNode(true));
  const cellId = _cellIdOf(host), field = host.getAttribute('data-matfield') || '';
  if (!cellId || !field) return;
  api('POST', '/api/matrix', { cell: cellId, field })
    .then(r => {
      if (!v.isOpen() || !r) return;
      if (r.error) { v.setLabel(label + '  (' + r.error + ')'); return; }
      if (r.label) v.setLabel(r.label);
      if (r.kind === 'echart' && r.option && window.echarts) _outviewChart(v, r.option);
      else if (r.kind === 'latex' && r.tex && typeof katex !== 'undefined') _outviewTex(v, r.tex);
    })
    .catch(() => {});                                     // the thumbnail stays up; nothing to say
});
