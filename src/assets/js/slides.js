// Presentation mode — the notebook as a slide deck.
//
// Slides are segmented from the live `nbState.cells` with the SAME rules as the Julia
// `_slide_segments` (export_typst.jl): a markdown heading at depth ≤ `slideLevel` starts a slide, a
// `slide`-tagged cell starts one explicitly, a `notes`-tagged cell becomes speaker notes for its
// slide, and `collapsed` cells are skipped.
//
// To keep everything LIVE (charts animate, @bind widgets work, cells stay reactive) the current
// slide's actual `#cell-<id>` DOM nodes are MOVED onto a fixed-aspect canvas and moved back on exit —
// never cloned. The canvas is sized to the window and every length on it is a multiple of `--u`
// (one 1920th of its width for 16:9), so a slide lays out the same at any size and stays crisp.
//
// Slide configuration rides on cell tags (the first cell that sets a key wins):
//   layout=title|section|center|cover   bg=<preset|colour|gradient|image|video>   bgdim=0.5
//   transition=fade|slide|zoom|rise|none   auto=<seconds>   class=<css class>
// A cell tagged `step` (or `step=N`) is itself a build step.
//
// Builds: a slide has a step counter 0…S. Inside markdown, `::: step` blocks, `::: incremental`
// lists and `. . .` pauses each take a step; `step=N` on a block or cell orders it explicitly. A
// `@bind k SlideSteps(n)` on the slide follows the same counter, so a figure can build from
// computed state. Moving forward walks the steps, then the slides.
//
// A presenter window (`?present=1`) follows the position over a BroadcastChannel and shows previews
// of the current position and the next click, notes, a timer and rehearsal pacing; it drives the deck
// by sending it `nav` requests. It is a notebook page of its own, so its previews are built from its
// own up-to-date cells (charts as snapshots), with no second connection to the hub per preview.

(function () {
  const NBID = decodeURIComponent((location.pathname.match(/^\/n\/([^\/]+)/) || ['', ''])[1]);
  const IS_PRESENTER = new URLSearchParams(location.search).get('present') === '1';

  // ── Segmentation (mirrors export_typst.jl `_first_heading_depth` / `_slide_segments`) ──
  function _firstHeadingDepth(src) {
    if (typeof src !== 'string') return null;
    let inFence = false;
    for (const ln of src.split('\n')) {
      if (/^\s*(```|~~~)/.test(ln)) { inFence = !inFence; continue; }
      if (inFence) continue;
      const m = ln.match(/^(#{1,6})\s+\S/);
      if (m) return m[1].length;
    }
    return null;
  }
  // A cell's `key=value` tags as an object; a bare tag maps to `true`.
  function _tagMap(c) {
    const m = {};
    for (const t of (c && c.tags) || []) {
      const i = t.indexOf('=');
      if (i > 0) m[t.slice(0, i)] = t.slice(i + 1); else m[t] = true;
    }
    return m;
  }
  const _SLIDE_KEYS = ['layout', 'bg', 'bgdim', 'transition', 'auto', 'class'];
  function buildSlides() {
    const cells = (typeof nbState !== 'undefined' && nbState && nbState.cells) || [];
    const level = (nbState && nbState.slideLevel) || 2;
    const slides = [];
    let cur = { ids: [], notes: [], cfg: {} };
    const flush = () => { if (cur.ids.length || cur.notes.length) { slides.push(cur); cur = { ids: [], notes: [], cfg: {} }; } };
    for (const c of cells) {
      if (c.collapsed) continue;
      if (c.notes) { cur.notes.push(c.id); continue; }
      const d = kindInfo(c.kind).prose ? _firstHeadingDepth(c.source) : null;
      const starts = c.slide || (d != null && d <= level);
      if (starts) flush();
      cur.ids.push(c.id);
      const tm = _tagMap(c);
      for (const k of _SLIDE_KEYS) if (tm[k] != null && cur.cfg[k] == null) cur.cfg[k] = tm[k];
    }
    flush();
    return slides;
  }
  // A slide's title is its first block when that block is an ATX heading of any depth (up to three
  // leading spaces; a closing `#` run only after a space). A slide that starts with anything else has none.
  function _titleOf(src) {
    if (typeof src !== 'string') return null;
    const ln = src.split('\n').find(l => l.trim());
    const m = ln && ln.match(/^ {0,3}(#{1,6})[ \t]+(\S.*?)[ \t]*$/);
    return m ? m[2].replace(/[ \t]+#+$/, '') : null;
  }
  function _slideTitle(slide) {
    const c = slide && ((nbState && nbState.cells) || []).find(x => x.id === slide.ids[0]);
    return c && kindInfo(c.kind).prose ? _titleOf(c.source) : null;
  }
  const _isHeading = el => !!el && /^H[1-6]$/.test(el.tagName);
  // Move the heading that starts the slide's first cell into the slide's own `.slide-title`, outside the
  // scaled body, so a stylesheet can place it. `src` is the cell's markdown source, or null when the
  // first cell is not prose. The heading's place is kept on the slide for `_restoreTitle`. Safe to
  // repeat: a cell that draws its markdown again brings a new heading, which takes the title's place.
  function _hoistTitle(slide, cell, src) {
    const t = slide.querySelector('.slide-title');
    if (_titleOf(src) == null) { if (t) t.remove(); slide._titleHome = null; return; }
    const md = cell.querySelector('.md'), h = md && md.children[0];
    if (!_isHeading(h)) return;                      // not drawn yet, or already moved
    const box = t || document.createElement('div');
    if (!t) {
      box.className = 'slide-title md';
      box.dataset.deckRegion = 'title';              // the title region of the slide, for the layout checks
      slide.insertBefore(box, slide.querySelector('.slide-body'));
    }
    box.classList.toggle('role-title', cell.classList.contains('role-title'));   // keeps the document-title look
    slide._titleHome = { h, parent: md, next: h.nextSibling };
    [...box.children].forEach(c => c.remove());
    box.appendChild(h);
  }
  // Put the moved heading back where it was, unless its cell drew new content since.
  function _restoreTitle(slide) {
    const home = slide._titleHome;
    if (!home) return;
    const { h, parent, next } = home;
    if (next ? next.parentNode === parent : !parent.children.length) parent.insertBefore(h, next);
    slide._titleHome = null;
  }
  function _syncTitle(slide, sld, el) {
    const c = el && ((nbState && nbState.cells) || []).find(x => x.id === sld.ids[0]);
    if (c) _hoistTitle(slide, el, kindInfo(c.kind).prose ? c.source : null);
  }
  // The slide canvas for the notebook's aspect ratio; the same sizes as `deck_canvas` (server_deckshot.jl).
  function _canvasSize() {
    const r = (nbState && nbState.slideRatio) || '16:9';
    return r === '4:3' ? [1440, 1080] : r === '16:10' ? [1920, 1200] : [1920, 1080];
  }

  // ── Shared deck state ───────────────────────────────────────────────────────
  const D = {
    open: false, idx: 0, step: 0, total: 0, slides: [], restore: [], showCode: false, fs: false,
    items: [], reactive: [], auto: null, autoplay: false, paused: false, laser: false, draw: false,
    goto: '', mo: null, swapPending: false, vt: null, queue: [],
  };
  const bc = ('BroadcastChannel' in window) ? new BroadcastChannel('slate-deck-' + NBID) : null;

  function _emit(type) {
    const detail = { type, idx: D.idx, step: D.step, steps: D.total, title: _slideTitle(D.slides[D.idx]) };
    try { window.dispatchEvent(new CustomEvent('slate-deck', { detail })); } catch (e) {}
  }

  // ════════════════════════════════════════════════════════════════════════════
  //  Audience deck (the presenting tab)
  // ════════════════════════════════════════════════════════════════════════════
  function _buildDeckDom() {
    if (document.getElementById('deck')) return;
    const deck = document.createElement('div');
    deck.id = 'deck'; deck.className = 'deck'; deck.style.display = 'none';
    deck.innerHTML =
      '<div class="deck-stage" id="deckstage"></div>' +
      '<canvas class="deck-ink" id="deckink"></canvas>' +
      '<div class="deck-laser" id="decklaser"></div>' +
      '<div class="deck-black" id="deckblack"></div>' +
      '<div class="deck-goto" id="deckgoto"></div>' +
      '<div class="deck-help" id="deckhelp"></div>' +
      '<button class="deck-edge deck-prev" title="previous (←)" onclick="slidePrev()">‹</button>' +
      '<button class="deck-edge deck-next" title="next (→)" onclick="slideNext()">›</button>' +
      '<div class="deck-hud">' +
        '<span class="deck-progress" id="deckpos"></span>' +
        '<button title="toggle code (c)" onclick="slideToggleCode()">&lt;/&gt;</button>' +
        '<button title="laser pointer (l)" onclick="deckLaser()">◉</button>' +
        '<button title="draw on the slide (d · x clears)" onclick="deckDraw()">✎</button>' +
        '<button class="hud-auto" title="autoplay (a)" onclick="deckAutoplay()">' + _ic('play') + '</button>' +
        '<button title="record (r · ⇧R chooses audio)" onclick="window.deckRecordOptions && deckRecordOptions()">' + _ic('circle') + '</button>' +
        '<button title="camera bubble (v)" onclick="window.deckCameraToggle && deckCameraToggle()">◎</button>' +
        '<button title="presenter view (s)" onclick="openPresenter()">' + _ic('presentation') + '</button>' +
        '<button title="fullscreen (f)" onclick="slideFullscreen()">' + _ic('maximize') + '</button>' +
        '<button title="keys (?)" onclick="deckHelp()">?</button>' +
        '<button title="exit (Esc)" onclick="exitPresent()">✕</button>' +
      '</div>';
    document.body.appendChild(deck);
    _wireLaser(deck);
    _wireInk(deck);
  }

  // Mirror of notebook.js `_cellColumn`: a `column=N` tag (N≥2) rows a cell beside its predecessor.
  function _slideCellColumn(c) {
    for (const t of (c && c.tags) || []) { const m = /^column=(\d+)$/.exec(t); if (m) return Math.max(1, parseInt(m[1], 10) || 1); }
    return 1;
  }

  // ── Backgrounds ─────────────────────────────────────────────────────────────
  const _BG_PRESETS = ['aurora', 'nebula', 'midnight', 'ember', 'ocean', 'paper', 'slate'];
  function _mediaUrl(v) {
    if (/^(https?:|data:|blob:|\/)/.test(v)) return v;
    return (window.Slate && Slate.assetUrl) ? Slate.assetUrl(v) : v;
  }
  function _paintBg(bgEl, slide, cfg) {
    const v = cfg.bg;
    bgEl.innerHTML = ''; bgEl.className = 'slide-bg'; bgEl.style.background = '';
    slide.classList.remove('bg-media', 'bg-preset', 'has-bg');
    if (!v || v === true) return;
    slide.classList.add('has-bg');
    if (_BG_PRESETS.includes(v)) { bgEl.classList.add('bg-' + v); slide.classList.add('bg-preset', 'bgp-' + v); }
    else if (/\.(mp4|m4v|webm|mov|ogv)(\?.*)?$/i.test(v)) {
      const vid = document.createElement('video');
      vid.src = _mediaUrl(v); vid.muted = true; vid.loop = true; vid.playsInline = true; vid.autoplay = true;
      vid.className = 'slide-bg-media'; bgEl.appendChild(vid); slide.classList.add('bg-media');
    } else if (/\.(png|jpe?g|gif|webp|avif|svg)(\?.*)?$/i.test(v)) {
      const img = document.createElement('img');
      img.src = _mediaUrl(v); img.alt = ''; img.className = 'slide-bg-media';
      bgEl.appendChild(img); slide.classList.add('bg-media');
    } else bgEl.style.background = v;      // a colour or a (space-free) gradient
    // The dimming is a translucent fill rather than an `opacity` layer. A PDF of the deck draws an
    // `opacity` layer as a transparency group, which a viewer may soften at the page edge, so the
    // undimmed background shows there as a light line.
    const dim = parseFloat(cfg.bgdim);
    if (dim > 0) { const s = document.createElement('div'); s.className = 'slide-bg-dim'; s.style.background = 'rgba(0, 0, 0, ' + Math.min(dim, 1) + ')'; bgEl.appendChild(s); }
  }

  // The deck style gives every slide without its own `bg` a background; content slides get it dimmed
  // so text and figures stay readable, while title and section slides show it at full strength.
  function _deckStyle() { const s = nbState && nbState.deckStyle; return s && _BG_PRESETS.includes(s) ? s : ''; }
  function _effCfg(cfg, i) {
    const st = _deckStyle();
    if (cfg.bg || !st) return cfg;
    const lay = cfg.layout;
    const strong = lay === 'title' || lay === 'section' || i === 0;
    return Object.assign({}, cfg, { bg: st, bgdim: cfg.bgdim || (strong || st === 'paper' ? 0 : 0.45) });
  }

  // ── Mount / unmount ─────────────────────────────────────────────────────────
  // A slide element for slide `i`: canvas, background, body holding `nodes` (cell elements, live or
  // cloned) in their column rows, and the slide number. Cells tagged `step` are marked as build items.
  function _buildSlide(i, nodes) {
    const sld = D.slides[i] || { ids: [], cfg: {} };
    const cfg = _effCfg(sld.cfg || {}, i);
    const slide = document.createElement('div');
    slide.className = 'deck-slide' + (D.showCode ? ' show-code' : '') + (cfg.class && cfg.class !== true ? ' ' + cfg.class : '');
    slide.dataset.layout = (cfg.layout && cfg.layout !== true) ? cfg.layout : 'default';
    const bg = document.createElement('div');
    _paintBg(bg, slide, cfg);
    const body = document.createElement('div'); body.className = 'slide-body';
    const num = document.createElement('div'); num.className = 'slide-num'; num.textContent = String(i + 1);
    slide.append(bg, body, num);
    const cells = (nbState && nbState.cells) || [];
    // `title` cell role: a stylesheet can match the slide that opens the document.
    if (sld.ids.some(id => { const c = cells.find(x => x.id === id); return c && c.roleTitle; })) slide.dataset.role = 'title';
    // `column=N` cells live inside a `.cell-row` flex wrapper in the notebook (see notebook.js). Moving
    // the bare cell nodes would drop that wrapper and stack them, so the rows are rebuilt here.
    let row = null;
    nodes.forEach(({ id, el }, j) => {
      const c = cells.find(x => x.id === id);
      const tm = _tagMap(c);
      if (tm.step) { el.classList.add('step', 'deck-cellstep'); if (tm.step !== true) el.dataset.step = tm.step; }
      const col = c ? _slideCellColumn(c) : 1;
      if (col >= 2 && row) { row.appendChild(el); return; }
      const nextC = nodes[j + 1] && cells.find(x => x.id === nodes[j + 1].id);
      if (nextC && _slideCellColumn(nextC) >= 2) {
        row = document.createElement('div'); row.className = 'cell-row';
        row.appendChild(el); body.appendChild(row);
      } else { row = null; body.appendChild(el); }
    });
    _syncTitle(slide, sld, nodes[0] && nodes[0].id === sld.ids[0] ? nodes[0].el : null);
    _applySplit(slide);
    return slide;
  }
  // Mount slide `i` on the deck. The live cells move (never clone); each one's home is remembered.
  function _mountSlide(i) {
    _unmount();
    const stage = document.getElementById('deckstage');
    const sld = D.slides[i] || { ids: [], cfg: {} };
    const nodes = [];
    for (const id of sld.ids) {
      const el = document.getElementById('cell-' + id);
      if (!el) continue;
      D.restore.push({ el, slot: el.parentNode });
      nodes.push({ id, el });
    }
    const slide = _buildSlide(i, nodes);
    // The notebook's "double-click to edit" hint means nothing on a slide.
    slide.querySelectorAll('.md[title]').forEach(m => { m.dataset.deckTitle = m.title; m.removeAttribute('title'); });
    stage.appendChild(slide);
    _typesetSlide(slide);
    _collectSteps(slide, sld);
    _fit();
    _watch(slide);
    requestAnimationFrame(() => _relayout(slide));
  }
  function _unmount() {
    if (D.mo) { D.mo.disconnect(); D.mo = null; }
    for (const c of (D.chartSteps || [])) _applyChartStep(c, 0, false);
    D.chartSteps = [];
    _clearAuto();
    _inkClear();
    const stage = document.getElementById('deckstage');
    const old = stage && stage.querySelector('.deck-slide');
    if (old) old.querySelectorAll('video, audio').forEach(m => { m._deckPlayed = false; try { m.pause(); } catch (e) {} });
    if (old) _restoreTitle(old);
    for (const r of D.restore) {
      r.el.classList.remove('slide-split', 'step', 'deck-cellstep', 'on', 'current');
      delete r.el.dataset.step;
      r.el.style.removeProperty('view-transition-name');
      r.el.querySelectorAll('[style*="view-transition-name"]').forEach(n => n.style.removeProperty('view-transition-name'));
      r.el.querySelectorAll('.deck-ctl-hidden').forEach(n => n.classList.remove('deck-ctl-hidden'));
      r.el.querySelectorAll('[style*="--fitw"]').forEach(n => n.style.removeProperty('--fitw'));
      r.el.querySelectorAll('[style*="--natw"]').forEach(n => n.style.removeProperty('--natw'));
      r.el.querySelectorAll('[style*="--fitk"]').forEach(n => { n.style.removeProperty('--fitk'); n.style.removeProperty('--fith'); });
      r.el.querySelectorAll('[data-deck-title]').forEach(m => { m.title = m.dataset.deckTitle; delete m.dataset.deckTitle; });
      _restoreCellCharts(r.el);
      if (r.slot.isConnected) r.slot.appendChild(r.el);
      else r.el.remove();                      // its cell is gone (see `_deckSettle`)
    }
    D.restore = [];
    D.items = []; D.reactive = [];
    if (stage) stage.innerHTML = '';
  }
  // A cell re-rendered while on the slide (a reactive step redraws its markdown, a chart replaces its
  // output) comes back without the step classes; re-collect so the build state holds.
  function _watch(slide) {
    const body = slide.querySelector('.slide-body');
    let pending = false;
    D.mo = new MutationObserver(() => {
      if (pending) return;
      pending = true;
      requestAnimationFrame(() => {
        pending = false;
        if (!D.open || !slide.isConnected) return;
        _syncTitle(slide, D.slides[D.idx], document.getElementById('cell-' + D.slides[D.idx].ids[0]));
        _collectSteps(slide, D.slides[D.idx], true);
        _relayout(slide);
      });
    });
    D.mo.observe(body, { childList: true, subtree: true });
  }
  // notebook.js calls this when a `MemoCell` unmounts. A slide cell whose `.cellslot` left #nb was
  // deleted, or preact mounted it again in a new slot. After the render, put the new node in the old
  // one's place on the slide, or take the deleted cell off the slide.
  let _settling = false;
  function _deckSettle() {
    if (!D.open || _settling) return;
    _settling = true;
    queueMicrotask(() => {
      _settling = false;
      const nb = document.getElementById('nb');
      let changed = false;
      D.restore = D.restore.filter(r => {
        if (r.slot.isConnected) return true;
        changed = true;
        const el = nb && nb.querySelector('#' + CSS.escape(r.el.id));
        if (!el) { r.el.remove(); return false; }
        r.slot = el.parentNode;
        r.el.replaceWith(el);
        r.el = el;
        return true;
      });
      if (changed) requestAnimationFrame(() => _relayout());
    });
  }

  // ── Builds ──────────────────────────────────────────────────────────────────
  // Every build item on the slide, in document order, each with the step it appears on. Items without
  // an explicit `step=N` take the next number; a pause's group shares one.
  function _scanSteps(body, sld, sentOf) {
    // `. . .` → everything after the marker, among its siblings, is one group.
    body.querySelectorAll('.pause').forEach((m, k) => {
      const g = 'p' + k + '-' + Math.random().toString(36).slice(2, 7);
      for (let n = m.nextElementSibling; n; n = n.nextElementSibling) {
        if (n.classList.contains('pause')) break;
        n.classList.add('step'); n.dataset.stepGroup = g;
      }
    });
    // `::: derive` — a sequence of equations shown one at a time in one place; each after the first is
    // a step, and stepping turns the current equation into the next (see `_applyStep`).
    body.querySelectorAll('.derive').forEach(dv => {
      [...dv.children].forEach((eq, k) => { eq.classList.add('derive-eq'); if (k > 0) eq.classList.add('step'); });
    });
    body.querySelectorAll('.incremental').forEach(inc => {
      const fx = [...inc.classList].filter(x => x !== 'incremental');
      const lists = inc.querySelectorAll(':scope > ul > li, :scope > ol > li');
      const kids = lists.length ? lists : inc.children;
      for (const li of kids) { li.classList.add('step', ...fx); }
    });
    const items = [];
    let c = 0;
    const groups = {};
    for (const el of body.querySelectorAll('.step')) {
      let explicit = parseInt(el.dataset.step || el.getAttribute('step') || '', 10);
      if (!(explicit > 0)) for (const c of el.classList) if (c.startsWith('stepat-')) explicit = parseInt(c.slice(7), 10);
      let idx;
      if (el.dataset.stepGroup && groups[el.dataset.stepGroup] != null) idx = groups[el.dataset.stepGroup];
      else if (explicit > 0) idx = explicit;
      else idx = ++c;
      if (el.dataset.stepGroup) groups[el.dataset.stepGroup] = idx;
      items.push({ el, idx });
    }
    // `SlideSteps` controls on this slide: hidden here, driven by the counter.
    const reactive = [];
    const cells = (nbState && nbState.cells) || [];
    for (const id of (sld ? sld.ids : [])) {
      const cell = cells.find(x => x.id === id);
      for (const b of (cell && cell.binds) || []) {
        const p = b.params || {};
        if (!p.slidesteps) continue;
        reactive.push({ name: b.name, n: parseInt(p.max, 10) || 0, sent: sentOf ? sentOf(b.name) : null });
      }
    }
    for (const ctl of body.querySelectorAll('[data-name]')) {
      if (!reactive.some(r => r.name === ctl.dataset.name)) continue;
      const box = ctl.closest('.control, .widget, .bindrow') || ctl;
      box.classList.add('deck-ctl-hidden');
    }
    body.querySelectorAll('.cell').forEach(cel => {
      const binds = cel.querySelector(':scope > .binds');
      const onlyHidden = binds && binds.querySelector('.deck-ctl-hidden') &&
        ![...binds.querySelectorAll('[data-name]')].some(x => !x.closest('.deck-ctl-hidden'));
      cel.classList.toggle('deck-bindonly', !!onlyHidden && !_hasVisibleOutput(cel));
    });
    return { items, reactive, total: Math.max(0, ...items.map(x => x.idx), ...reactive.map(r => r.n)) };
  }
  function _collectSteps(slide, sld, keepStep) {
    const r = _scanSteps(slide.querySelector('.slide-body'), sld, keepStep ? _reactiveSent : null);
    D.items = r.items; D.reactive = r.reactive; D.total = r.total;
    // Charts with `steps` windows: each step moves the figure to the next one (see `_applyChartStep`).
    const prev = new Map((D.chartSteps || []).map(c => [c.inst, c]));
    D.chartSteps = [];
    for (const rr of D.restore) for (const inst of _cellCharts(rr.el)) {
      const spec = _specOf(inst), steps = spec && spec.__steps;
      if (!steps || !steps.length) continue;
      const old = prev.get(inst);
      // A re-rendered chart is drawn at its base view again, so its window must be re-applied.
      const fresh = !old || old.sig !== inst.__slateOptSig;
      D.chartSteps.push({ inst, spec, steps, sig: inst.__slateOptSig, cur: fresh ? 0 : old.cur });
      D.total = Math.max(D.total, steps.length);
    }
    _applyStep(keepStep ? Math.min(D.step, D.total) : D.step, true);
  }
  function _reactiveSent(name) { const r = D.reactive.find(x => x.name === name); return r ? r.sent : null; }
  // One request in flight per bound value, and the latest value always goes last: clicking through a
  // build faster than the figure recomputes must land on the step the presenter stopped at, and
  // overlapping requests can be applied out of order.
  const _inflight = new Map();   // name → { busy, want }
  function _sendReactive(r, v) {
    if (r.sent === v || !window.slateSetBind) return;
    r.sent = v;
    let q = _inflight.get(r.name);
    if (!q) { q = { busy: false, want: null }; _inflight.set(r.name, q); }
    if (q.busy) { q.want = v; return; }
    const send = val => {
      q.busy = true;
      Promise.resolve(slateSetBind(r.name, val)).catch(() => {}).finally(() => {
        q.busy = false;
        if (q.want !== null && q.want !== val) { const nv = q.want; q.want = null; send(nv); }
        else q.want = null;
      });
    };
    send(v);
  }
  function _hasVisibleOutput(cel) {
    for (const sel of [':scope > .output', ':scope > .echarts', ':scope > .tables', ':scope > .md', ':scope > .anim'])
      for (const n of cel.querySelectorAll(sel)) if (n.childNodes.length && n.textContent.trim() + n.querySelectorAll('canvas,img,svg,video').length) return true;
    return false;
  }
  function _stepClasses(s) {
    for (const it of D.items) {
      it.el.classList.toggle('on', it.idx <= s);
      it.el.classList.toggle('current', it.idx === s);
    }
    _spotlight();
    for (const dv of _derives()) { const eq = _deriveTarget(dv, s); for (const c of dv.children) c.classList.toggle('derive-cur', c === eq); }
    _lightTerms(document.querySelector('#deckstage .deck-slide .slide-body'));
  }
  // A current step that names math terms (`data-terms` from a `slide_figure` step's `terms`, or a
  // `terms="…"` attribute on a markdown step) lights those terms wherever they are on the slide, so a
  // cycle in a figure and its symbol in an equation are picked out together.
  function _lightTerms(body) {
    if (!body) return;
    const names = new Set();
    for (const el of body.querySelectorAll('.current[data-terms], .current[terms]'))
      for (const n of (el.dataset.terms || el.getAttribute('terms') || '').split(/[\s,]+/)) if (n) names.add(n);
    for (const t of body.querySelectorAll('.katex .term'))
      t.classList.toggle('lit-term', names.has(window.slateTermName ? slateTermName(t) : ''));
  }
  // A `focus` item on its step dims everything else on the slide, except what arrives on that same step
  // (its caption, say). At each level from a lit item up to the slide body its siblings dim, so the item
  // stays at full strength inside a dimmed equation or list.
  function _spotlight() {
    const body = document.querySelector('#deckstage .deck-slide .slide-body');
    if (!body) return;
    body.querySelectorAll('.spot-dim').forEach(n => n.classList.remove('spot-dim'));
    const focus = body.querySelector('.focus.current');
    body.classList.toggle('spotlit', !!focus);
    if (!focus) return;
    const lit = [...body.querySelectorAll('.current')];
    const keep = new Set();
    for (const el of lit) for (let n = el; n && n !== body; n = n.parentElement) keep.add(n);
    for (const n of keep) for (const sib of (n.parentElement ? n.parentElement.children : []))
      if (!keep.has(sib) && !lit.some(l => sib.contains(l) || l.contains(sib))) sib.classList.add('spot-dim');
  }
  function _derives() {
    const slide = document.querySelector('#deckstage .deck-slide');
    return slide ? [...slide.querySelectorAll('.slide-body .derive')] : [];
  }
  // The equation a derive block shows at step `s`: the last one whose step has come.
  function _deriveTarget(dv, s) {
    let cur = dv.children[0];
    for (const c of dv.children) {
      const it = D.items.find(x => x.el === c);
      if (c === dv.children[0] || (it && it.idx <= s)) cur = c;
    }
    return cur;
  }
  // Terms of one equation, keyed by name and occurrence, so the second ω of one equation pairs with the
  // second ω of the next.
  function _termKeys(root) {
    const out = new Map(), seen = {};
    for (const t of root.querySelectorAll('.katex .term')) {
      const n = window.slateTermName ? slateTermName(t) : null; if (!n) continue;
      const k = (seen[n] = (seen[n] || 0) + 1);
      out.set('t:' + n + '#' + k, t);
    }
    return out;
  }
  function _applyStep(s, quiet) {
    s = Math.max(0, Math.min(s, D.total));
    const prevStep = D.step;
    // A derive block that changes equation on this step transforms in place: terms both equations name
    // glide to their new places, the rest crossfades.
    const moving = [];
    for (const dv of _derives()) {
      const from = _deriveTarget(dv, D.step), to = _deriveTarget(dv, s);
      if (from !== to) moving.push([from, to]);
    }
    D.step = s;
    const reduce = window.matchMedia('(prefers-reduced-motion: reduce)').matches;
    if (!quiet && moving.length && document.startViewTransition && !reduce && !D.swapPending) {
      const pairs = [];
      for (const [from, to] of moving) {
        const a = _termKeys(from), b = _termKeys(to);
        for (const [k, el] of a) if (b.has(k)) pairs.push([k, el, b.get(k)]);
      }
      pairs.forEach(([k, el]) => { el.style.viewTransitionName = 'dt-' + _hash(k); });
      const root = document.documentElement;
      root.dataset.deckTrans = 'derive';
      D.swapPending = true;
      const vt = D.vt = document.startViewTransition(() => {
        D.swapPending = false; D.vt = null;
        pairs.forEach(([, el]) => el.style.removeProperty('view-transition-name'));
        _stepClasses(s);
        pairs.forEach(([k, , el]) => { el.style.viewTransitionName = 'dt-' + _hash(k); });
        if (D.queue.length) setTimeout(_drain, 0);
      });
      vt.ready.catch(() => {}); vt.updateCallbackDone.catch(() => {});
      vt.finished.catch(() => {}).finally(() => {
        delete root.dataset.deckTrans;
        pairs.forEach(([, , el]) => el.style.removeProperty('view-transition-name'));
      });
    } else _stepClasses(s);
    for (const c of (D.chartSteps || [])) _applyChartStep(c, Math.min(s, c.steps.length), !quiet);
    _slideFigureClips(prevStep, s, quiet);
    for (const r of D.reactive) _sendReactive(r, Math.min(s, r.n));
    _playVisibleMedia();
    _syncHud();
    if (_trackPos()) _scheduleAuto();
    if (!quiet) { _emit('step'); _broadcast(); }
  }
  // A `slide_figure` step rendered as a clip plays when the deck steps forward onto it; reached any other
  // way (stepping back, entering the slide at its end) it shows its last frame, the state it leads to.
  function _slideFigureClips(prev, s, quiet) {
    const slide = document.querySelector('#deckstage .deck-slide'); if (!slide) return;
    for (const v of slide.querySelectorAll('.slidefig > video.sf-anim')) {
      const it = D.items.find(x => x.el === v); if (!it) continue;
      if (it.idx > s) _clipAt(v, 'start');
      else if (it.idx === s && s === prev + 1 && !quiet) {
        v._sfWant = 'play';
        try { v.currentTime = 0; v.play().catch(() => _clipAt(v, 'end')); } catch (e) {}
      } else if (v.paused) _clipAt(v, 'end');
    }
  }
  // Hold a clip at its first or last frame. The wish is remembered and applied again whenever the
  // video (re)loads, since its source is set once the asset resolves, which resets it to the start.
  function _clipAt(v, where) {
    v._sfWant = where;
    const apply = () => {
      try {
        if (v._sfWant === 'start') { v.pause(); v.currentTime = 0; }
        else if (v._sfWant === 'end' && v.paused && isFinite(v.duration) && v.duration > 0) v.currentTime = Math.max(0, v.duration - 0.04);
      } catch (e) {}
    };
    if (!v._sfHooked) {
      v._sfHooked = true;
      v.addEventListener('loadedmetadata', apply);
      v.addEventListener('durationchange', apply);
    }
    if (v.readyState >= 1) apply();
  }
  function _playVisibleMedia() {
    const slide = document.querySelector('#deckstage .deck-slide');
    if (!slide) return;
    for (const m of slide.querySelectorAll('.slide-body [data-autoplay]')) {
      const hidden = m.closest('.step:not(.on)');
      if (hidden) { if (!m.paused) m.pause(); continue; }
      // With sound if the browser allows it (it does after a keypress); muted rather than not at all.
      if (m.paused && !m._deckPlayed) {
        m._deckPlayed = true; m.currentTime = 0;
        m.play().catch(() => { m.muted = true; m.play().catch(() => {}); });
      }
    }
  }

  // ── Code split (code left, output right, while code is shown) ───────────────
  function _applySplit(slide) {
    let any = false;
    for (const el of slide.querySelectorAll('.slide-body > .cell.code, .slide-body > .cell.bind')) {
      let hasOut = false;
      el.querySelectorAll(':scope > .output, :scope > .tables, :scope > .echarts, :scope > .anim')
        .forEach(n => { if (n.childNodes.length) hasOut = true; });
      el.classList.toggle('slide-split', hasOut);
      any = any || hasOut;
    }
    slide.classList.toggle('has-split', any);
  }

  // ── Fit ─────────────────────────────────────────────────────────────────────
  // The charts of a cell: those of its output (`window.charts`), then the charts of the `{{ }}`
  // values of its markdown, which live on their `.ichart` nodes.
  function _cellCharts(el) {
    const own = (window.charts && window.charts[el.id.replace(/^cell-/, '')]) || [];
    const inline = Array.from(el.querySelectorAll('.md .ichart'), e => e.__inst).filter(Boolean);
    return inline.length ? own.concat(inline) : own;
  }
  // A chart's natural size is its size in the notebook, recorded while the notebook is on screen: once
  // presenting, the notebook is hidden and a chart measured there has no real width. A chart first
  // seen on a slide (a cell re-ran while it was up) takes its size there, unless that is degenerate.
  // Keyed by element: a palette change draws a new chart into the same element.
  const _natural = new WeakMap();   // chart element → [w, h]
  // The notebook's own inline sizing of a chart element, saved before the deck first changes it. Keyed
  // by element: a cell that re-runs may draw a new chart into the same element.
  const _origStyle = new WeakMap(); // chart element → [inline width, inline height]
  function _recordNatural(inst) {
    const w = inst.getWidth(), h = inst.getHeight();
    _natural.set(inst.getDom(), (w >= 240 && h >= 120) ? [w, h] : [900, 450]);
  }
  function _slideCharts() {
    const out = [];
    for (const r of D.restore) for (const inst of _cellCharts(r.el)) {
      const dom = inst.getDom && inst.getDom(); if (!dom || !dom.isConnected) continue;
      if (!_natural.has(dom)) _recordNatural(inst);
      const [natW, natH] = _natural.get(dom);
      out.push({ inst, dom, natW, natH });
    }
    return out;
  }
  // A chart on a slide is read from across a room or through a compressed screen share. Its text is
  // set in slide units, lines and points are heavier unless the cell chose a size, and the plot keeps
  // room for its labels. Applied on top of the cell's option, and undone when the cell goes home.
  function _presentChart(inst, u) {
    if (_morphing(inst)) return;            // folded into the morph's own option (see `_applyCarry`)
    const spec = _specOf(inst); if (!spec) return;
    try { inst.setOption(_presentOpts(spec, u)); inst.__deckStyled = true; } catch (e) {}
  }
  function _presentOpts(spec, u) {
    const px = n => Math.round(n * u);
    // Family names in single quotes: the computed value has double quotes, and the SVG renderer of an
    // export writes the stack into a double-quoted `style="…"` attribute without escaping (as core.js
    // `_slateEchartsThemeFrom` does for the theme font).
    const font = getComputedStyle(document.querySelector('.deck') || document.body).getPropertyValue('--deck-font').trim()
      .replace(/"/g, "'");
    const axes = (a, vertical) => (Array.isArray(a) ? a : [a || {}]).map(ax => ({
      axisLabel: { fontSize: px(20), margin: px(12) },
      // A y-axis name sits above the axis, centred on it, and `containLabel` leaves no room for it:
      // set from the axis line rightwards it stays on the canvas.
      nameTextStyle: Object.assign({ fontSize: px(22) },
        vertical && (!ax.nameLocation || ax.nameLocation === 'end') && !(ax.nameTextStyle && ax.nameTextStyle.align) ? { align: 'left' } : {}),
      axisTick: { length: px(6) },
    }));
    const series = (spec.series || []).map(x => {
      const o = {};
      if ((x.type === 'line' || !x.type) && !(x.lineStyle && x.lineStyle.width)) o.lineStyle = { width: Math.max(2, px(4)) };
      if (x.type === 'scatter' && x.symbolSize == null) o.symbolSize = Math.max(6, px(13));
      return o;
    });
    const opt = {
      textStyle: font ? { fontFamily: font } : {},
      xAxis: axes(spec.xAxis, false), yAxis: axes(spec.yAxis, true), series,
      tooltip: { textStyle: { fontSize: px(18) } },
    };
    // Only a legend the chart has: setting one where the cell turned it off would add it.
    if (spec.legend && spec.legend !== false && spec.legend.show !== false)
      opt.legend = { textStyle: { fontSize: px(20) }, itemWidth: px(28), itemHeight: px(14) };
    if (!spec.grid && spec.xAxis) opt.grid = { containLabel: true, left: px(16), right: px(28), top: px(36), bottom: px(16) };
    if (!spec.xAxis) delete opt.xAxis;
    if (!spec.yAxis) delete opt.yAxis;
    return opt;
  }
  // The slide styling of a chart at `--u` 1, where 1 px is 1 u: the chart picture of a slides export
  // (core.js `_renderInterpChartSvg`). The deck element holds `--deck-font`, so it is built first: a
  // tab that has not shown the deck has none, and its export would take the page font.
  window._deckChartOpts = spec => { _buildDeckDom(); return _presentOpts(spec, 1); };
  // The chart of the code cell `cellId` as SVG for a slides export: the size and the slide styling
  // that the deck gives it at figure scale 1 (`_fitBody`). That is its natural size scaled to fill
  // `width` px, the width of its column, and at most `height` px, the figure cap. '' when the cell
  // has no chart on this page.
  window._renderSlideChartSvg = function (cellId, themeName, width, height) {
    const cells = ((window.__slateState || window.nbState || {}).cells) || [];
    const cell = cells.find(c => c.id === cellId);
    const spec = cell && cell.echarts && cell.echarts[0];
    const inst = window.charts && window.charts[cellId] && window.charts[cellId][0];
    if (!spec || !inst) return '';
    if (!_natural.has(inst.getDom())) _recordNatural(inst);
    const [natW, natH] = _natural.get(inst.getDom());
    const k = Math.min(width / natW, height / natH);
    return _chartSvg(spec, themeName, natW * k, natH * k, window._deckChartOpts(spec));
  };
  // Plain-object deep merge (arrays merge by index), for laying slide styling over a chart's option.
  function _merge(a, b) {
    if (Array.isArray(b)) {
      const base = Array.isArray(a) ? a : (a && typeof a === 'object' ? [a] : []);
      return b.map((x, i) => _merge(base[i], x)).concat(base.slice(b.length));
    }
    if (b && typeof b === 'object') {
      const out = Object.assign({}, a && typeof a === 'object' && !Array.isArray(a) ? a : {});
      for (const k of Object.keys(b)) out[k] = _merge(out[k], b[k]);
      return out;
    }
    return b === undefined ? a : b;
  }
  // A chart mid-morph is left alone: any other update to it ends the animation where it stands.
  function _morphing(inst) { return inst.__morphUntil && performance.now() < inst.__morphUntil; }
  // Box a chart at `w` × `h`; `_fitBody` draws it at its final size once the search ends.
  function _sizeChart(c, w, h) {
    if (_morphing(c.inst)) return;
    w = Math.max(80, Math.round(w)); h = Math.max(60, Math.round(h));
    if (!_origStyle.has(c.dom)) _origStyle.set(c.dom, [c.dom.style.width, c.dom.style.height]);
    c.dom.style.width = w + 'px'; c.dom.style.height = h + 'px';
  }
  // Size the canvas to the stage, then fit the content to the canvas (`_fitBody`). Below the text
  // floor the body scrolls.
  function _fit() {
    const stage = document.getElementById('deckstage');
    const slide = stage && stage.querySelector('.deck-slide');
    if (!slide) return;
    _sizeCanvas(slide, stage.clientWidth, stage.clientHeight);
    const body = slide.querySelector('.slide-body');
    slide.style.setProperty('--shrink', 1);
    body.classList.remove('scroll');
    const charts = _slideCharts();
    const u = parseFloat(slide.style.getPropertyValue('--u')) || 1;
    for (const c of charts) { _presentChart(c.inst, u); _ghostStart(c.inst); }
    // A scroll bar makes the body narrower: the tables with `widths` take the new width.
    if (_fitBody(body, charts)) { body.classList.add('scroll'); _tableWidths(body); }
  }
  // The fit parameters of a slide, from the custom properties of the slide (`_fitSettings`). `textFloor`
  // and `figCap` are the deck settings `fit.text-floor` and `fit.figure-cap`; `figFloor` and `mathFloor`
  // are fixed (deck_settings.jl `_FIT_FIG_FLOOR`, `_FIT_MATH_FLOOR`). The PDF deck reads the same
  // numbers. `figCap` is a share of the slide height; `_sizeCanvas` writes it to `--figcap` for
  // notebook.css.
  const FIT = { textFloor: NaN, figFloor: NaN, figCap: NaN, mathFloor: NaN };
  function _fitSettings(slide) {
    const cs = getComputedStyle(slide);
    FIT.textFloor = parseFloat(cs.getPropertyValue('--deck-fit-text-floor'));
    FIT.figFloor = parseFloat(cs.getPropertyValue('--deck-fit-figure-floor'));
    FIT.figCap = parseFloat(cs.getPropertyValue('--deck-fit-figure-cap'));
    FIT.mathFloor = parseFloat(cs.getPropertyValue('--deck-fit-math-floor'));
  }
  // The fit search, the same as the PDF deck's `fit`. `over(s, f)` lays the slide out at text scale
  // `s` and figure scale `f` (all figures share it) and returns how far it overflows, in px.
  // 1. Try `s = 1`, `f = 1`.
  // 2. Bisect `s` over [textFloor, 1] in 6 steps, each at `f = (1 + s) / 2`: the figures give up
  //    height at half the rate of the text.
  // 3. At that `s`, take the largest `f` in [(1 + s) / 2, 1].
  // 4. When the slide does not fit at the text floor, keep the floor and take `f` down to figFloor.
  //    When it does not fit there either, it is at the floor (`atFloor`). Its figures keep `f = 1` if
  //    a smaller `f` gains no height (a figure beside a taller column of text).
  function _fitSearch(over) {
    const fits = (s, f) => over(s, f) <= 1, tie = s => (1 + s) / 2;
    const bestF = (s, lo) => {
      if (fits(s, 1)) return 1;
      let a = lo, b = 1;
      for (let i = 0; i < 6; i++) { const m = (a + b) / 2; if (fits(s, m)) a = m; else b = m; }
      return a;
    };
    if (fits(1, 1)) return { s: 1, f: 1, atFloor: false };
    let lo = FIT.textFloor, hi = 1;
    if (!fits(lo, tie(lo))) {
      const f = bestF(lo, FIT.figFloor);
      if (fits(lo, f)) return { s: lo, f, atFloor: false };
      return { s: lo, f: over(lo, f) < over(lo, 1) - 1 ? f : 1, atFloor: true };
    }
    for (let i = 0; i < 6; i++) { const m = (lo + hi) / 2; if (fits(m, tie(m))) lo = m; else hi = m; }
    return { s: lo, f: bestF(lo, tie(lo)), atFloor: false };
  }
  // A markdown picture with a size of its own (a PNG, an SVG with an absolute `width` or `height`) is
  // as many slide units wide as it has CSS px, as in the slides PDF (export_typst.jl `natural-w`), so it
  // takes the same share of the slide at each window size. `--natw` holds that width and notebook.css
  // draws the picture at `--natw` × `--u`. Only the layout tells the two kinds of SVG apart: with no
  // size rule, a picture with a size of its own is `naturalWidth` wide, and an SVG with only a
  // `viewBox` fills its column (its `naturalWidth` comes from a default height of 150 px). A picture with a
  // `{width=…}` or `{height=…}` of the author keeps it. The `--fitw` of the last fit caps the width with
  // `!important`, so it goes before the probe; the fit pass sets it again.
  function _markNatural(img) {
    img.style.removeProperty('--natw');
    img.style.removeProperty('--fitw');
    if (img.tagName !== 'IMG' || !img.naturalWidth || img.style.width || img.style.height) return;
    const s = img.style, keep = s.cssText;
    s.width = 'auto'; s.height = 'auto'; s.maxWidth = 'none'; s.maxHeight = 'none';
    const w = img.offsetWidth;
    s.cssText = keep;
    if (Math.abs(w - img.naturalWidth) < 0.5) s.setProperty('--natw', img.naturalWidth);
  }
  // Fit a slide body: set the text scale (`--shrink`) and the figure scale of its pictures (slide
  // figures, image outputs, markdown images, the chart snapshots of a preview), of its HTML figures
  // and of its `charts`. At figure scale `f` a figure is `f` of the size that fills its column, capped
  // at `FIT.figCap` of the slide height; a picture keeps its aspect, so `--fitw` (notebook.css) caps
  // its width. True when the slide is at the floor.
  // An HTML figure is an HTML output that draws an SVG or a canvas and holds no table (a Plotly plot,
  // a widget). Its size is its own, so it gets `--fitk`: notebook.css scales it, text included, as
  // the slides PDF scales the picture of its figure hook. A transform keeps the layout synchronous,
  // so the search measures each step, and the plot does not redraw: its hover and zoom map the
  // pointer through the transform.
  function _fitBody(body, charts) {
    const slide = body.parentNode;
    _fitSettings(slide);
    _fitMath(body);
    const tables = _tableWidths(body);
    const capH = FIT.figCap * slide.clientHeight;
    const figs = [...body.querySelectorAll('.slidefig, :is(.output, .md, .snap) :is(img, video)')]
      .filter(e => !e.closest('.slidefig > *') && getComputedStyle(e).position !== 'absolute');
    const htmls = [...body.querySelectorAll('.output .disp.html:has(svg, canvas):not(:has(table))')]
      .filter(e => !e.closest('.slidefig') && getComputedStyle(e).position !== 'absolute');
    figs.forEach(e => e.closest('.md') && _markNatural(e));
    const over = (s, f) => {
      slide.style.setProperty('--shrink', s);
      figs.forEach(e => e.style.removeProperty('--fitw'));
      htmls.forEach(e => e.style.removeProperty('--fitk'));
      tables.forEach(_tableCols);
      for (const c of charts) {
        const hw = (c.dom.parentElement && c.dom.parentElement.clientWidth) || c.natW;
        const k = f * Math.min(hw / c.natW, capH / c.natH);
        _sizeChart(c, c.natW * k, c.natH * k);
      }
      // The full width of a picture is the width it draws at: an image that the figure cap limits
      // is the cap height times its aspect wide. Chrome gives an image that both `max-width: 100%`
      // and `max-height` limit the full column width and stretches it, so such an image gets
      // `--fitw` at `f = 1` too. The slides PDF sizes a picture the same way (`drawfig`).
      const full = figs.map(e => e.tagName === 'IMG' && e.naturalHeight && e.clientHeight
        ? Math.min(e.clientWidth, e.clientHeight * e.naturalWidth / e.naturalHeight) : e.clientWidth);
      figs.forEach((e, i) => { if (f < 1 || full[i] < e.clientWidth - 0.5) e.style.setProperty('--fitw', full[i] * f + 'px'); });
      const nat = htmls.map(e => [e.scrollWidth, e.offsetHeight, e.clientWidth]);
      htmls.forEach((e, i) => {
        const [w, h, hw] = nat[i], k = f * Math.min(1, capH / h, hw / w);
        if (h && k < 0.999) { e.style.setProperty('--fitk', k); e.style.setProperty('--fith', h + 'px'); }
      });
      return body.scrollHeight - body.clientHeight;
    };
    const r = _fitSearch(over);
    over(r.s, r.f);
    for (const c of charts) {
      const w = parseFloat(c.dom.style.width), h = parseFloat(c.dom.style.height);
      if (!_morphing(c.inst) && (c.inst.getWidth() !== w || c.inst.getHeight() !== h)) {
        try { c.inst.resize({ width: w, height: h }); } catch (e) {}
      }
    }
    return r.atFloor;
  }
  // Display math does not wrap, so an equation wider than the slide would run off its edge: set it
  // smaller until it fits, down to `FIT.mathFloor`. The size is in `em`, so it follows `--shrink`. The
  // equations of a `::: derive` block share one size, so the sequence does not change scale as it
  // transforms.
  function _fitMath(body) {
    const cs = getComputedStyle(body);
    const avail = body.clientWidth - parseFloat(cs.paddingLeft) - parseFloat(cs.paddingRight);
    const groups = new Map();
    for (const k of body.querySelectorAll('.katex-display > .katex')) {
      k.style.fontSize = '';
      const dv = k.closest('.derive');
      const key = dv || k;
      if (!groups.has(key)) groups.set(key, []);
      groups.get(key).push(k);
    }
    for (const ks of groups.values()) {
      let f = 1;
      for (const k of ks) {
        const html = k.querySelector('.katex-html');
        const need = html ? html.getBoundingClientRect().width : k.scrollWidth;
        // An equation in a column (text beside a figure) fits the column, not the slide.
        const row = k.closest('.cell-row > .cell');
        const room = row ? row.getBoundingClientRect().width : avail;
        if (need > room && room > 0) f = Math.min(f, room / need);
      }
      if (f < 1) for (const k of ks) {
        const em = parseFloat(getComputedStyle(k).fontSize) / parseFloat(getComputedStyle(k.parentNode).fontSize);
        k.style.fontSize = (em * Math.max(FIT.mathFloor, f * 0.98)) + 'em';
      }
    }
  }
  // A table in a `::: {.table widths="auto 3 1 1"}` fence (`<slate-table widths>`, block_kinds.jl) has
  // the columns of the slides PDF (`base-table`, a Typst table with `auto` and `fr` columns). Measure
  // the width of each column of each such table at its content width, in em of the table, and keep it
  // on the host with the table width. `_tableCols` then sets the columns for the text scale in force.
  // Returns the hosts.
  function _tableWidths(body) {
    const hosts = [];
    for (const host of body.querySelectorAll('slate-table[widths]')) {
      const t = host.querySelector(':scope > table');
      if (!t || !t.rows.length) continue;
      const ws = host.getAttribute('widths').split(' ');
      let cg = t.querySelector(':scope > colgroup');
      if (!cg || cg.children.length !== ws.length) {
        if (cg) cg.remove();
        cg = document.createElement('colgroup');
        ws.forEach(() => cg.appendChild(document.createElement('col')));
        t.prepend(cg);
      }
      t.classList.add('tw-measure');
      const nat = [...t.rows[0].cells].map(c => c.getBoundingClientRect().width);
      t.classList.remove('tw-measure');
      const em = parseFloat(getComputedStyle(t).fontSize);
      host._tw = { t, cg, ws, nat: nat.map(w => w / em), W: host.clientWidth };
      _tableCols(host);
      hosts.push(host);
    }
    return hosts;
  }
  // Set the columns of a measured table (`_tableWidths`) for its text size now. The widths go on the
  // `<colgroup>` as `--w`, which notebook.css reads on a slide only. A cell of an `auto` column that
  // keeps its width has `tw-auto` and does not wrap, as in Typst: its text is not exactly in
  // proportion to the text size, so at another text scale the measured width can be short by a
  // fraction of a pixel.
  function _tableCols(host) {
    const { t, cg, ws, nat, W } = host._tw;
    const { w, wrap } = _colWidths(ws, nat, W / parseFloat(getComputedStyle(t).fontSize));
    w.forEach((x, i) => cg.children[i].style.setProperty('--w', x + 'em'));
    for (const r of t.rows) [...r.cells].forEach((c, i) => c.classList.toggle('tw-auto', ws[i] === 'auto' && !wrap[i]));
  }
  // The column widths of Typst for the `widths` entries `ws`, the content widths `nat` of the columns
  // and the table width `W`, all in em. An `auto` column takes its content width and the numbers share
  // the rest in proportion. When the `auto` columns are wider than the table, the number columns get 0
  // and the `auto` columns share the table width as Typst shares it: a column narrower than an equal
  // share keeps its width, and each other column gets an equal share of the rest and wraps (`wrap`).
  function _colWidths(ws, nat, W) {
    const auto = ws.map(x => x === 'auto');
    let sumA = 0, sumN = 0;
    ws.forEach((x, i) => { if (auto[i]) sumA += nat[i]; else sumN += parseFloat(x); });
    const w = ws.map((x, i) => auto[i] ? nat[i] : sumA <= W ? (W - sumA) * parseFloat(x) / sumN : 0);
    const wrap = ws.map(() => false);
    if (sumA <= W) return { w, wrap };
    let fair = -Infinity, rest = W, n = auto.filter(Boolean).length, changed = true;
    while (changed && n > 0) {
      changed = false;
      const last = fair;
      fair = rest / n;
      ws.forEach((_, i) => { if (auto[i] && nat[i] <= fair && nat[i] > last) { rest -= nat[i]; n--; changed = true; } });
    }
    ws.forEach((_, i) => { if (auto[i] && nat[i] > fair) { w[i] = fair; wrap[i] = true; } });
    return { w, wrap };
  }
  function _sizeCanvas(slide, vw, vh) {
    const [W, H] = _canvasSize();
    _fitSettings(slide);
    const s = Math.min(vw / W, vh / H);
    slide.style.width = Math.round(W * s) + 'px';
    slide.style.height = Math.round(H * s) + 'px';
    slide.style.setProperty('--u', s + 'px');
    slide.style.setProperty('--figcap', FIT.figCap * H * s + 'px');
  }
  function _relayout(slide) {
    slide = slide || document.querySelector('#deckstage .deck-slide');
    if (!slide) return;
    _reviewSplitFit(slide);
    _fit();
  }
  function _reviewSplitFit(slide) {
    _applySplit(slide);
    const body = slide.querySelector('.slide-body');
    const maxH = body ? body.clientHeight : 900;
    for (const el of slide.querySelectorAll('.slide-body > .cell.slide-split')) {
      const src = el.querySelector(':scope > .srchost, :scope > .srcedit');
      if (D.showCode && src && src.scrollHeight > maxH) el.classList.remove('slide-split');
    }
    slide.classList.toggle('has-split', !!slide.querySelector('.slide-body > .cell.slide-split'));
  }
  // Put a chart back to its notebook sizing. Its home is hidden while presenting, so it is measured
  // again only once the notebook is back on screen (`exitPresent`).
  function _restoreCellCharts(el) {
    for (const inst of _cellCharts(el)) {
      inst.__ghostPrev = null; inst.__ghostSpec = null;
      // Left mid-morph: the chart still holds the previous slide's figure.
      if (inst.__morphing) { cancelAnimationFrame(inst.__morphing); inst.__morphing = 0; inst.__deckStyled = true; }
      inst.__morphUntil = 0;
      if (inst.__deckStyled) {
        const sp = _specOf(inst);
        if (sp) try { inst.setOption(sp, { notMerge: true }); window.slateColorSeries && slateColorSeries(inst); } catch (e) {}
        inst.__deckStyled = false;
      }
      const dom = inst.getDom && inst.getDom(), orig = dom && _origStyle.get(dom); if (!orig) continue;
      dom.style.width = orig[0]; dom.style.height = orig[1];
      _origStyle.delete(dom);
      if (!D.open) try { inst.resize({ width: 'auto', height: 'auto' }); } catch (e) {}
    }
  }
  function _typesetSlide(slide) {
    if (window.typeset) try { window.typeset(slide); } catch (e) {}
  }
  function _syncHud() {
    const pos = document.getElementById('deckpos');
    if (pos) pos.textContent = (D.idx + 1) + ' / ' + D.slides.length + (D.total ? '  ·  ' + D.step + '/' + D.total : '');
  }

  // ── Transitions ─────────────────────────────────────────────────────────────
  // The View Transitions API animates between the outgoing and incoming slide. An element present on
  // both (a heading with the same text, an image with the same source, or anything marked
  // `::: {.morph name=x}` / tagged `morph=x`) is given one shared name, so it moves and resizes into
  // its new place while the rest of the slide transitions around it.
  function _transKind(i) {
    const cfg = (D.slides[i] && D.slides[i].cfg) || {};
    const t = (cfg.transition && cfg.transition !== true) ? cfg.transition : ((nbState && nbState.slideTransition) || 'fade');
    if (window.matchMedia('(prefers-reduced-motion: reduce)').matches) return 'none';
    return t;
  }
  function _hash(s) { let h = 5381; for (let i = 0; i < s.length; i++) h = ((h << 5) + h + s.charCodeAt(i)) | 0; return (h >>> 0).toString(36); }
  function _morphKeys(root) {
    const out = new Map(), dup = new Set();
    const put = (k, el) => { if (out.has(k)) dup.add(k); else out.set(k, el); };
    root.querySelectorAll('h1, h2, h3').forEach(h => { const t = h.textContent.trim(); if (t) put('h:' + t, h); });
    root.querySelectorAll('img').forEach(im => { if (im.getAttribute('src')) put('i:' + im.getAttribute('src'), im); });
    root.querySelectorAll('.morph[name], [data-morph]').forEach(el => put('m:' + (el.getAttribute('name') || el.dataset.morph), el));
    for (const [k, el] of _termKeys(root)) put(k, el);
    for (const k of dup) out.delete(k);
    return out;
  }
  function _cellMorphKeys(ids) {
    const all = new Map(), dup = new Set();
    const cells = (nbState && nbState.cells) || [];
    for (const id of ids) {
      const el = document.getElementById('cell-' + id); if (!el) continue;
      const c = cells.find(x => x.id === id), tm = _tagMap(c);
      if (tm.morph && tm.morph !== true) { const k = 'm:' + tm.morph; all.has(k) ? dup.add(k) : all.set(k, el); }
      for (const [k, v] of _morphKeys(el)) all.has(k) ? dup.add(k) : all.set(k, v);
    }
    for (const k of dup) all.delete(k);
    return all;
  }
  // A view transition swaps the slide a frame or two after it starts, so until then the deck's position
  // is still the outgoing slide's. Navigation that arrives in that window is held, the transition is
  // cut short, and the held moves replay against the slide that is actually up.
  function _held(fn) {
    if (!D.swapPending) return false;
    D.queue.push(fn);
    try { D.vt && D.vt.skipTransition(); } catch (e) {}
    return true;
  }
  function _drain() {
    const q = D.queue.splice(0);
    for (const f of q) f();
  }
  function _go(i, dir, atEnd, fromRemote) {
    if (!D.open) return;
    if (_held(() => _go(i, dir, atEnd, fromRemote))) return;
    const ov = document.getElementById('deckoverview'); if (ov) ov.remove();
    i = Math.max(0, Math.min(i, D.slides.length - 1));
    if (i === D.idx && D.restore.length) return;
    dir = dir != null ? dir : (i > D.idx ? 1 : -1);
    const kind = _transKind(dir > 0 ? i : D.idx);
    // Announced from inside the swap: with a view transition the swap runs after this function
    // returns, and listeners must hear the slide that is actually up.
    const carry = _chartCarry(D.idx, i);
    const swap = () => {
      D.swapPending = false; D.vt = null;
      D.idx = i; D.step = 0;
      _mountSlide(i);
      _applyCarry(carry);
      if (atEnd) _applyStep(D.total, true);
      _emit('slide');
      if (!fromRemote) _broadcast();
      if (D.queue.length) setTimeout(_drain, 0);
    };
    const stage = document.getElementById('deckstage');
    const oldSlide = stage && stage.querySelector('.deck-slide');
    if (!oldSlide || kind === 'none' || !document.startViewTransition) {
      swap();
      _fallbackEnter(kind, dir);
    } else {
      const oldKeys = new Map([..._cellMorphKeys(D.slides[D.idx].ids)].filter(([, el]) => oldSlide.contains(el)));
      const newKeys = _cellMorphKeys(D.slides[i].ids);
      const shared = [...oldKeys.keys()].filter(k => newKeys.has(k));
      shared.forEach(k => { oldKeys.get(k).style.viewTransitionName = 'dm-' + _hash(k); });
      const root = document.documentElement;
      root.dataset.deckTrans = kind; root.dataset.deckDir = dir > 0 ? 'next' : 'prev';
      D.swapPending = true;
      const vt = D.vt = document.startViewTransition(() => {
        oldKeys.forEach(el => el.style.removeProperty('view-transition-name'));
        swap();
        shared.forEach(k => { const el = newKeys.get(k); if (el) el.style.viewTransitionName = 'dm-' + _hash(k); });
      });
      // Skipping (above, or by a newer transition) rejects these; that is expected, not an error.
      vt.ready.catch(() => {}); vt.updateCallbackDone.catch(() => {});
      vt.finished.catch(() => {}).finally(() => {
        delete root.dataset.deckTrans; delete root.dataset.deckDir;
        newKeys.forEach(el => el.style.removeProperty('view-transition-name'));
      });
    }
  }
  // Move a chart to its window for step `k` (0 = the figure as drawn): the axes animate to the new range,
  // or with `band` the view stays and that stretch of x is shaded.
  function _axis0(a) { return Array.isArray(a) ? (a[0] || {}) : (a || {}); }
  function _applyChartStep(c, k, animate) {
    if (c.cur === k) return;
    c.cur = k;
    const bx = _axis0(c.spec.xAxis), by = _axis0(c.spec.yAxis);
    const st = k > 0 ? c.steps[k - 1] : null;
    const view = st && !st.band ? st : {};
    const band = st && st.band && st.x;
    const accent = getComputedStyle(document.documentElement).getPropertyValue('--accent').trim() || '#58a6ff';
    try {
      c.inst.setOption({
        animation: true, animationDurationUpdate: animate ? 950 : 0, animationEasingUpdate: 'cubicInOut',
        xAxis: { min: view.x ? view.x[0] : (bx.min != null ? bx.min : null), max: view.x ? view.x[1] : (bx.max != null ? bx.max : null) },
        yAxis: { min: view.y ? view.y[0] : (by.min != null ? by.min : null), max: view.y ? view.y[1] : (by.max != null ? by.max : null) },
        series: [{ markArea: band
          ? { silent: true, itemStyle: { color: accent, opacity: 0.16 }, data: [[{ xAxis: band[0] }, { xAxis: band[1] }]] }
          : { data: [] } }],
      });
    } catch (e) {}
  }

  window._onChartRendered = inst => {
    if (!D.open) return;
    const c = (D.chartSteps || []).find(x => x.inst === inst);
    if (!c) return;
    const k = c.cur;
    c.spec = _specOf(inst) || c.spec; c.sig = inst.__slateOptSig; c.cur = 0;
    _applyChartStep(c, k, false);
  };
  const _restyle = window._onChartRendered;
  window._onChartRendered = inst => {
    const home = D.open && D.restore.find(r => _cellCharts(r.el).includes(inst));
    if (home) {
      const slide = document.querySelector('#deckstage .deck-slide');
      _presentChart(inst, parseFloat(slide && slide.style.getPropertyValue('--u')) || 1);
    }
    _restyle(inst);
    if (home) _ghost(inst, home.el);
  };

  // Ghost. A chart cell tagged `ghost` keeps, while presented, a faint copy of how it looked before the
  // current change, so a value dragged during a talk reads as a comparison. The copy is the last SETTLED
  // state: renders that follow each other quickly (a drag) all compare against where the drag began.
  const _GHOST_SETTLE = 700;
  function _ghost(inst, cellEl) {
    const cells = (nbState && nbState.cells) || [];
    if (!_tagMap(cells.find(c => 'cell-' + c.id === cellEl.id)).ghost) return;
    const cur = _specOf(inst); if (!cur) return;
    const now = performance.now(), prev = inst.__ghostPrev;
    if (prev && now - prev.t > _GHOST_SETTLE && prev.sig !== inst.__slateOptSig) inst.__ghostSpec = prev.spec;
    inst.__ghostPrev = { spec: cur, sig: inst.__slateOptSig, t: now };
    const g = inst.__ghostSpec; if (!g) return;
    const dim = getComputedStyle(document.querySelector('.deck') || document.body).getPropertyValue('--deck-dim').trim() || '#8891a5';
    const ghosts = (g.series || []).map((x, i) => Object.assign({}, x, {
      id: '__ghost' + i, name: '', silent: true, z: 1, animation: false, showSymbol: false,
      tooltip: { show: false }, emphasis: { disabled: true }, label: { show: false },
      lineStyle: Object.assign({}, x.lineStyle, { color: dim, opacity: 0.5 }),
      itemStyle: Object.assign({}, x.itemStyle, { color: dim, opacity: 0.3 }),
      areaStyle: x.areaStyle ? { color: dim, opacity: 0.08 } : undefined,
      markArea: undefined, markLine: undefined, markPoint: undefined,
    }));
    try { inst.setOption({ series: (cur.series || []).map(() => ({})).concat(ghosts) }); } catch (e) {}
  }
  // The state a ghost compares against starts as the chart as it came up on the slide.
  function _ghostStart(inst) {
    if (!inst.__ghostPrev) inst.__ghostPrev = { spec: _specOf(inst), sig: inst.__slateOptSig, t: -1e9 };
  }

  // Data morph. Chart cells on consecutive slides tagged with the same `morph=name` are one figure
  // changing form: the incoming chart is first drawn with the outgoing chart's option, then given its own
  // with ECharts' universal transition, so marks travel to their new places (points gathering into bars,
  // a line becoming columns). Marks pair up by series `id`, or across series by `groupId` on data items.
  function _chartCarry(from, to) {
    const cells = (nbState && nbState.cells) || [];
    const keyOf = id => { const t = _tagMap(cells.find(x => x.id === id)).morph; return t && t !== true ? t : null; };
    const want = new Map();
    for (const id of (D.slides[to] || { ids: [] }).ids) { const k = keyOf(id); if (k) want.set(k, id); }
    const out = [];
    for (const id of (D.slides[from] || { ids: [] }).ids) {
      const k = keyOf(id), dest = k && want.get(k);
      const opt = dest && _specOf((window.charts && window.charts[id] || [])[0]);
      if (opt) out.push({ dest, opt });
    }
    return out;
  }
  // The option the page last applied to a chart (core.js `_geoSafeSetOption` keeps it as JSON). The
  // instance's own `getOption()` is its internal model, which cannot be handed back to `setOption`.
  function _specOf(inst) {
    if (!inst || !inst.__slateOptSig) return null;
    try { return JSON.parse(inst.__slateOptSig); } catch (e) { return null; }
  }
  function _withMorph(opt, anim) {
    const o = Object.assign({}, opt, { animation: anim, animationDurationUpdate: 1100, animationEasingUpdate: 'cubicInOut' });
    o.series = (opt.series || []).map(x => Object.assign({}, x, { universalTransition: { enabled: true, divideShape: 'split' } }));
    return o;
  }
  function _applyCarry(carry) {
    for (const { dest, opt } of carry) {
      const inst = (window.charts && window.charts[dest] || [])[0];
      if (!inst) continue;
      const own = _specOf(inst); if (!own) continue;
      const slide = document.querySelector('#deckstage .deck-slide');
      const u = parseFloat(slide && slide.style.getPropertyValue('--u')) || 1;
      try {
        inst.setOption(_merge(_withMorph(opt, false), _presentOpts(opt, u)), { notMerge: true });
        inst.__morphing = requestAnimationFrame(() => {
          inst.__morphing = 0;
          inst.__morphUntil = performance.now() + 1250;
          try {
            inst.setOption(_merge(_withMorph(own, true), _presentOpts(own, u)), { notMerge: true });
            inst.__deckStyled = true;
          } catch (e) {}
          setTimeout(() => {
            inst.__morphUntil = 0;
            if (window.slateColorSeries) slateColorSeries(inst);
            if (D.open) _relayout();
          }, 1300);
        });
      } catch (e) {}
    }
  }
  function _fallbackEnter(kind, dir) {
    const slide = document.querySelector('#deckstage .deck-slide');
    if (!slide || kind === 'none' || D.slides.length <= 1) return;
    const cls = kind === 'slide' ? (dir < 0 ? 'enter-prev' : 'enter-next') : kind === 'zoom' ? 'enter-zoom' : 'enter-fade';
    slide.classList.add(cls);
    requestAnimationFrame(() => requestAnimationFrame(() => slide.classList.remove(cls)));
  }
  function slideNext() {
    if (_held(slideNext)) return;
    if (D.step < D.total) _applyStep(D.step + 1);
    else if (D.idx < D.slides.length - 1) _go(D.idx + 1, 1);
  }
  function slidePrev() {
    if (_held(slidePrev)) return;
    if (D.step > 0) _applyStep(D.step - 1);
    else if (D.idx > 0) _go(D.idx - 1, -1, true);
  }

  function _slideJump(d) { if (!_held(() => _slideJump(d))) _go(D.idx + d, d); }

  // ── Timing ──────────────────────────────────────────────────────────────────
  // `auto=N` advances that slide (each step, then on to the next slide) every N seconds. Autoplay (a)
  // does the same for every slide, at the slide's own `auto` or the deck default.
  const _AUTO_DEFAULT = 8;
  function _clearAuto() { if (D.auto) { clearTimeout(D.auto); D.auto = null; } _autoBar(0); }
  function _scheduleAuto() {
    _clearAuto();
    if (!D.open || D.paused || D.rehearse) return;
    const cfg = (D.slides[D.idx] && D.slides[D.idx].cfg) || {};
    let secs = parseFloat(cfg.auto);
    if (D.autoplay) {
      const t = _timings()[_posKey()];
      secs = t > 0 ? t : secs > 0 ? secs : (parseFloat(nbState && nbState.slideAuto) || _AUTO_DEFAULT);
    }
    if (!(secs > 0)) return;
    // A step that plays a clip (a slide figure's move) is held until the clip has run, and a beat more.
    const slide = document.querySelector('#deckstage .deck-slide');
    for (const v of slide ? slide.querySelectorAll('.slidefig > video.sf-anim.current') : [])
      if (isFinite(v.duration) && v.duration > 0) secs = Math.max(secs, v.duration - v.currentTime + 0.8);
    if (D.step >= D.total && D.idx >= D.slides.length - 1) {
      if (D.autoplay) { D.autoplay = false; _syncAutoButton(); _broadcast(); }   // played to the end
      return;
    }
    _autoBar(secs);
    D.auto = setTimeout(() => { D.auto = null; slideNext(); }, secs * 1000);
  }
  function _autoBar(secs) {
    const slide = document.querySelector('#deckstage .deck-slide');
    let bar = slide && slide.querySelector('.slide-autobar');
    if (!secs) { if (bar) bar.remove(); return; }
    if (!slide) return;
    if (bar) bar.remove();
    bar = document.createElement('div'); bar.className = 'slide-autobar';
    bar.style.animationDuration = secs + 's';
    slide.appendChild(bar);
  }
  function deckAutoplay() {
    D.autoplay = !D.autoplay; D.paused = false;
    _flash(D.autoplay ? 'autoplay on' : 'autoplay off');
    _syncAutoButton();
    _scheduleAuto();
    _broadcast();
  }
  // The autoplay button is a stop button while autoplay runs.
  function _syncAutoButton() {
    const b = document.querySelector('#deck .hud-auto'); if (!b) return;
    b.innerHTML = _ic(D.autoplay ? 'square' : 'play');
    b.title = D.autoplay ? 'stop autoplay (a)' : 'autoplay (a)';
    b.classList.toggle('on', D.autoplay);
  }
  function _togglePause() {
    D.paused = !D.paused;
    _flash(D.paused ? 'paused' : 'resumed');
    _scheduleAuto();
  }

  // ── Rehearsal ───────────────────────────────────────────────────────────────
  // A position is keyed by its slide's first cell id and the step, so timings survive slides being
  // added or reordered elsewhere in the notebook. Rehearsing (t) times every position as you click
  // through; stopping saves them to the notebook, where autoplay and the presenter's pacing read them.
  function _slideKey(i) { const sl = D.slides[i]; return sl && sl.ids.length ? sl.ids[0] : 's' + i; }
  function _posKey() { return _slideKey(D.idx) + ':' + D.step; }
  function _parseTimings(str) {
    const out = {};
    for (const part of String(str || '').split(',')) {
      const m = /^([A-Za-z0-9_]+:\d+)=(\d+(?:\.\d+)?)$/.exec(part.trim());
      if (m) out[m[1]] = parseFloat(m[2]);
    }
    return out;
  }
  function _timings() { return _parseTimings(nbState && nbState.slideTimings); }
  function _trackPos() {
    const k = _posKey(), now = performance.now();
    if (k === D.posKey) return false;
    if (D.rehearse && D.posKey) D.rehearse[D.posKey] = Math.round((now - D.posT) / 100) / 10;
    D.posKey = k; D.posT = now;
    return true;
  }
  function deckRehearse() {
    if (!D.rehearse) {
      D.rehearse = {}; D.posKey = null; _trackPos();
      _clearAuto();
      _flash('rehearsing: timing every step');
    } else {
      const now = performance.now();         // close the position on screen
      if (D.posKey) D.rehearse[D.posKey] = Math.round((now - D.posT) / 100) / 10;
      D.posT = now;
      const t = Object.assign(_timings(), D.rehearse);
      D.rehearse = null;
      const str = Object.entries(t).map(([k, v]) => k + '=' + v).join(',');
      fetch('/api/' + encodeURIComponent(NBID) + '/slideconfig', { method: 'POST',
        headers: { 'Content-Type': 'application/json' }, body: JSON.stringify({ timings: str }) })
        .then(r => r.ok ? r.json() : null)
        .then(st => { if (st && st.meta) nbState.slideTimings = st.meta.slideTimings; else nbState.slideTimings = str;
                      _flash('timings saved'); _broadcast(); })
        .catch(() => _flash('could not save timings'));
      _scheduleAuto();
    }
    _broadcast();
  }

  // ── Pointer, ink, blackout, go-to, help ─────────────────────────────────────
  function _wireLaser(deck) {
    const dot = deck.querySelector('#decklaser');
    deck.addEventListener('pointermove', e => {
      if (!D.laser) return;
      dot.style.transform = 'translate(' + e.clientX + 'px,' + e.clientY + 'px)';
    });
  }
  function deckLaser() {
    D.laser = !D.laser;
    if (D.laser && D.draw) deckDraw();
    document.getElementById('deck').classList.toggle('laser-on', D.laser);
  }
  let _ink = null;
  function _wireInk(deck) {
    const cv = deck.querySelector('#deckink');
    const ctx = cv.getContext('2d');
    let drawing = false, last = null;
    const size = () => {
      const r = window.devicePixelRatio || 1;
      cv.width = innerWidth * r; cv.height = innerHeight * r;
      ctx.setTransform(r, 0, 0, r, 0, 0);
    };
    size(); addEventListener('resize', size);
    cv.addEventListener('pointerdown', e => { drawing = true; last = [e.clientX, e.clientY]; cv.setPointerCapture(e.pointerId); });
    cv.addEventListener('pointermove', e => {
      if (!drawing) return;
      ctx.strokeStyle = getComputedStyle(deck).getPropertyValue('--deck-ink').trim() || '#ff4d6d';
      ctx.lineWidth = 4; ctx.lineCap = 'round'; ctx.lineJoin = 'round';
      ctx.beginPath(); ctx.moveTo(last[0], last[1]); ctx.lineTo(e.clientX, e.clientY); ctx.stroke();
      last = [e.clientX, e.clientY];
    });
    cv.addEventListener('pointerup', () => { drawing = false; });
    _ink = { cv, ctx };
  }
  function _inkClear() { if (_ink) _ink.ctx.clearRect(0, 0, _ink.cv.width, _ink.cv.height); }
  function deckDraw() {
    D.draw = !D.draw;
    if (D.draw && D.laser) deckLaser();
    document.getElementById('deck').classList.toggle('draw-on', D.draw);
  }
  function _blackout() { document.getElementById('deck').classList.toggle('black-on'); }
  let _flashT = null;
  function _flash(msg, ms) {
    const g = document.getElementById('deckgoto'); if (!g) return;
    g.textContent = msg; g.classList.add('on');
    clearTimeout(_flashT); _flashT = setTimeout(() => g.classList.remove('on'), ms || 1100);
  }
  const _HELP = [
    ['→  space', 'next step / slide'], ['←', 'previous'], ['⇧→  ⇧←', 'next / previous slide'],
    ['Home  End', 'first / last slide'], ['3 ⏎', 'go to slide 3'], ['a', 'autoplay'], ['p', 'pause timing'],
    ['?', 'this list'], ['b', 'black screen'], ['l', 'laser pointer'], ['d', 'draw · x clears'], ['c', 'show code'],
    ['o', 'overview'], ['t', 'rehearse timings'], ['r  ⇧R', 'record · choose audio'], ['v', 'camera bubble'],
    ['s', 'presenter window'], ['f', 'fullscreen'], ['Esc', 'exit'],
  ];
  // Every slide as a card (number, title, first line), on its own background. Click or type a number
  // to jump; o or Esc closes.
  function deckOverview() {
    const deck = document.getElementById('deck');
    let ov = document.getElementById('deckoverview');
    if (ov) { ov.remove(); return; }
    ov = document.createElement('div'); ov.id = 'deckoverview'; ov.className = 'deck-overview';
    // Each card is the slide itself at its last step, drawn the way the presenter draws its previews.
    const [W, H] = _canvasSize();
    const grid = document.createElement('div'); grid.className = 'deck-ov-grid';
    const thumbs = [];
    D.slides.forEach((sl, i) => {
      const card = document.createElement('button');
      card.className = 'deck-ov-card' + (i === D.idx ? ' on' : '');
      card.style.aspectRatio = W + ' / ' + H;
      card.setAttribute('aria-label', (i + 1) + '. ' + (_slideTitle(sl) || 'slide'));
      const thumb = document.createElement('div'); thumb.className = 'deck-ov-thumb';
      const n = document.createElement('span'); n.className = 'n'; n.textContent = String(i + 1);
      card.append(thumb, n);
      card.onclick = () => { ov.remove(); _go(i, null, false); };
      grid.appendChild(card);
      thumbs.push([thumb, i]);
    });
    ov.appendChild(grid);
    deck.appendChild(ov);
    const cur = grid.children[D.idx]; if (cur) cur.scrollIntoView({ block: 'center' });
    // A few per frame, so the overview opens at once and fills in.
    const draw = () => {
      if (!ov.isConnected) return;
      for (const [thumb, i] of thumbs.splice(0, 4)) _previewInto(thumb, i, Infinity);
      if (thumbs.length) requestAnimationFrame(draw);
    };
    requestAnimationFrame(draw);
  }
  function deckHelp() {
    const h = document.getElementById('deckhelp');
    if (!h.innerHTML) {
      h.innerHTML = '<div class="deck-help-card">' +
        _HELP.map(([k, v]) => '<div><kbd>' + k + '</kbd><span>' + v + '</span></div>').join('') + '</div>';
      h.addEventListener('click', e => { if (e.target === h) h.classList.remove('on'); });
    }
    h.classList.toggle('on');
  }

  // ── Enter / exit ────────────────────────────────────────────────────────────
  function enterPresent(at) {
    if (D.open) return;
    if (typeof nbState === 'undefined' || !nbState || !nbState.cells) return;
    _buildDeckDom();
    D.slides = buildSlides();
    if (!D.slides.length) { window.alertDark ? alertDark('No slides yet — add markdown headings (## …) or tag a cell `slide`.') : alert('No slides.'); return; }
    D.open = true; D.idx = Math.max(0, Math.min(at || 0, D.slides.length - 1)); D.step = 0; D.posKey = null;
    Object.values(window.charts || {}).flat().forEach(inst => { if (inst.getDom && inst.getDom().offsetWidth) _recordNatural(inst); });
    document.body.classList.add('presenting');
    const deck = document.getElementById('deck');
    deck.style.display = '';
    deck.dataset.style = _deckStyle();
    _mountSlide(D.idx);
    window._syncChartPalette();   // the charts take the deck's figure palette
    // The deck font can come in after the first fit (`font-display: swap`): fit again once it is in.
    document.fonts.ready.then(() => { if (D.open) _relayout(); });
    _emit('enter');
    _broadcast();
  }
  // Present from the slide that holds the selected cell.
  function enterPresentHere() {
    const slides = buildSlides();
    const sel = document.querySelector('#nb .cell.selected');
    const id = sel ? sel.id.replace(/^cell-/, '') : null;
    const at = id ? Math.max(0, slides.findIndex(s => s.ids.includes(id) || s.notes.includes(id))) : 0;
    enterPresent(at);
  }
  function exitPresent() {
    if (!D.open) return;
    if (D.rehearse) deckRehearse();
    D.queue = []; D.swapPending = false; D.vt = null;
    _emit('exit');
    _unmount();
    D.open = false; D.autoplay = false; D.paused = false;
    _syncAutoButton();
    if (D.laser) deckLaser();
    if (D.draw) deckDraw();
    document.body.classList.remove('presenting');
    window._syncChartPalette();   // the charts go back to the UI theme
    const deck = document.getElementById('deck');
    if (deck) { deck.style.display = 'none'; deck.classList.remove('black-on'); }
    if (D.fs && document.exitFullscreen) { try { document.exitFullscreen(); } catch (e) {} D.fs = false; }
    if (window.typesetSoon) try { typesetSoon(document.getElementById('nb'), '__all__'); } catch (e) {}
    // `auto`, not a bare resize(): a chart the deck sized explicitly keeps that size until told to
    // measure its container again. The inline charts of markdown (`.ichart`) too.
    requestAnimationFrame(() => Object.values(window.charts || {}).flat()
      .concat(Array.from(document.querySelectorAll('#nb .ichart'), e => e.__inst).filter(Boolean))
      .forEach(inst => { try { inst.resize({ width: 'auto', height: 'auto' }); } catch (e) {} }));
  }
  function slideToggleCode() {
    D.showCode = !D.showCode;
    const s = document.querySelector('#deckstage .deck-slide');
    if (s) { s.classList.toggle('show-code', D.showCode); _relayout(s); }
  }
  function slideFullscreen() {
    const deck = document.getElementById('deck');
    if (!document.fullscreenElement) { deck.requestFullscreen && deck.requestFullscreen(); D.fs = true; }
    else { document.exitFullscreen && document.exitFullscreen(); D.fs = false; }
  }

  // ── BroadcastChannel sync (audience ⇄ presenter) ────────────────────────────
  function _broadcast() {
    if (!bc || IS_PRESENTER || !D.open) return;
    bc.postMessage({ type: 'goto', idx: D.idx, step: D.step, steps: D.total, total: D.slides.length,
                     rehearse: !!D.rehearse, autoplay: D.autoplay, from: 'deck' });
  }
  if (bc) bc.addEventListener('message', ev => {
    const m = ev.data || {};
    if (IS_PRESENTER) {
      if (m.type === 'goto') {
        Object.assign(P, { idx: m.idx, step: m.step, steps: m.steps, total: m.total, rehearse: m.rehearse, autoplay: m.autoplay });
        _renderPresenter();
      }
      return;
    }
    if (m.type === 'hello') { _broadcast(); return; }
    if (!D.open) return;
    if (m.type === 'nav') {
      if (m.dir > 0) slideNext(); else if (m.dir < 0) slidePrev();
      else if (m.idx != null) _go(m.idx, null, false);
    } else if (m.type === 'rehearse') deckRehearse();
    else if (m.type === 'autoplay') deckAutoplay();
  });
  function openPresenter() {
    const w = window.open(location.pathname + '?present=1', 'slate-presenter-' + NBID, 'width=1180,height=760');
    if (w) w.focus();
  }

  // ── Keyboard (active only while the deck or presenter is up) ─────────────────
  // Deck navigation is not in the keymap: these keys mean something only while the deck is on screen,
  // where it owns the whole window. What ENTERS the deck is the `view.present` command, so that chord
  // is configurable like every other.
  document.addEventListener('keydown', e => {
    if (IS_PRESENTER) { _presenterKey(e); return; }
    if (!D.open) return;
    const tag = (e.target && e.target.tagName) || '';
    if (/INPUT|TEXTAREA/.test(tag) || (e.target && e.target.isContentEditable)) {   // let editors type
      if (e.key === 'Escape' && tag === 'INPUT') { const t = e.target; setTimeout(() => { if (document.activeElement === t) t.blur(); }); }
      return;
    }
    if (e.metaKey || e.ctrlKey || e.altKey) return;
    if (['Shift', 'Control', 'Alt', 'Meta', 'CapsLock'].includes(e.key)) return;
    // A held key auto-repeats; for a toggle that flips it on and off many times a second. Only the
    // navigation keys repeat, which is how holding → pages through.
    if (e.repeat && !['ArrowRight', 'ArrowLeft', 'ArrowDown', 'ArrowUp', 'PageDown', 'PageUp', ' '].includes(e.key)) { e.preventDefault(); return; }
    if (/^[0-9]$/.test(e.key)) { D.goto += e.key; _flash('go to ' + D.goto); e.preventDefault(); return; }
    if (e.key === 'Enter' && D.goto) { const n = parseInt(D.goto, 10); D.goto = ''; if (n > 0) _go(n - 1, null, false); e.preventDefault(); return; }
    D.goto = '';
    const help = document.getElementById('deckhelp');
    if (help && help.classList.contains('on') && e.key !== '?') { help.classList.remove('on'); if (e.key === 'Escape') { e.preventDefault(); return; } }
    switch (e.key) {
      case 'ArrowRight': case 'PageDown': case ' ': case 'ArrowDown':
        e.preventDefault(); if (e.shiftKey) _slideJump(1); else slideNext(); break;
      case 'ArrowLeft': case 'PageUp': case 'ArrowUp':
        e.preventDefault(); if (e.shiftKey) _slideJump(-1); else slidePrev(); break;
      case 'Home': e.preventDefault(); _go(0, -1); break;
      case 'End': e.preventDefault(); _go(D.slides.length - 1, 1); break;
      case 'Escape':
        e.preventDefault();
        if (document.getElementById('deckoverview')) deckOverview();
        else if (D.draw) deckDraw(); else if (D.laser) deckLaser(); else exitPresent();
        break;
      case 'o': case 'O': deckOverview(); break;
      case 't': case 'T': deckRehearse(); break;
      case 'f': case 'F': slideFullscreen(); break;
      case 'c': case 'C': slideToggleCode(); break;
      case 's': case 'S': openPresenter(); break;
      case 'a': case 'A': deckAutoplay(); break;
      case 'p': case 'P': _togglePause(); break;
      case 'b': case 'B': case '.': _blackout(); break;
      case 'l': case 'L': deckLaser(); break;
      case 'd': case 'D': deckDraw(); break;
      case 'x': case 'X': _inkClear(); break;
      case 'r': case 'R':
        if (e.shiftKey ? window.deckRecordOptions : window.deckRecordToggle) (e.shiftKey ? deckRecordOptions : deckRecordToggle)();
        break;
      case 'v': case 'V': if (window.deckCameraToggle) deckCameraToggle(); break;
      case '?': deckHelp(); break;
    }
  }, true);
  addEventListener('resize', () => { if (D.open) _relayout(); });

  // ════════════════════════════════════════════════════════════════════════════
  //  Presenter window (?present=1) — live previews, notes, timer, pacing
  // ════════════════════════════════════════════════════════════════════════════
  const P = { idx: 0, step: 0, steps: 0, total: 0, started: Date.now(), rehearse: false, autoplay: false };
  function _presenterKey(e) {
    if (['ArrowRight', 'PageDown', ' ', 'ArrowDown'].includes(e.key)) { e.preventDefault(); _presenterNav(1); }
    else if (['ArrowLeft', 'PageUp', 'ArrowUp'].includes(e.key)) { e.preventDefault(); _presenterNav(-1); }
  }
  function _presenterNav(dir) { if (bc) bc.postMessage({ type: 'nav', dir }); }
  function _notesHtml(slide) {
    const cells = (nbState && nbState.cells) || [];
    let h = '';
    for (const id of (slide ? slide.notes : [])) {
      const c = cells.find(x => x.id === id);
      if (c && c.output) h += '<div class="pn-note">' + c.output + '</div>';
    }
    return h || '<div class="pv-empty">No notes for this slide.</div>';
  }
  const _mmss = secs => { const a = Math.abs(Math.round(secs)); return (secs < 0 ? '-' : '') + Math.floor(a / 60) + ':' + String(a % 60).padStart(2, '0'); };
  // Where the rehearsal says the talk should be by now: the time of every position before this one.
  function _pace(slides) {
    const t = _parseTimings(nbState && nbState.slideTimings);
    const keys = Object.keys(t);
    if (!keys.length) return null;
    const order = {}; slides.forEach((sl, i) => { if (sl.ids.length) order[sl.ids[0]] = i; });
    let before = 0, total = 0;
    for (const k of keys) {
      const [sid, st] = k.split(':'); const i = order[sid];
      if (i == null) continue;
      total += t[k];
      if (i < P.idx || (i === P.idx && +st < P.step)) before += t[k];
    }
    return { before, total };
  }
  function _renderPresenter() {
    const root = document.getElementById('presenter'); if (!root) return;
    const slides = buildSlides();
    P.total = slides.length;
    const cur = slides[P.idx];
    root.querySelector('.pp-notes').innerHTML = _notesHtml(cur);
    root.querySelector('.pp-pos').textContent = (P.idx + 1) + ' / ' + P.total;
    const st = root.querySelector('.pp-steps');
    st.innerHTML = P.steps ? Array.from({ length: P.steps }, (_, k) => '<i class="' + (k < P.step ? 'on' : '') + '"></i>').join('') : '';
    const t = P.step < P.steps ? 'step ' + (P.step + 1) + ' of ' + P.steps
            : slides[P.idx + 1] ? (_slideTitle(slides[P.idx + 1]) || 'next slide') : 'end';
    root.querySelector('.pp-nexttitle').textContent = '→ ' + t;
    _renderPreviews();
    root.querySelector('.pp-rehearse').classList.toggle('on', !!P.rehearse);
    const ap = root.querySelector('.pp-autoplay');
    ap.classList.toggle('on', !!P.autoplay);
    // Rewritten only on a change: this runs on every presenter update, and the label carries an icon.
    if (ap.dataset.on !== String(!!P.autoplay)) {
      ap.dataset.on = String(!!P.autoplay);
      ap.innerHTML = P.autoplay ? _ic('square') + ' stop autoplay' : _ic('play') + ' autoplay';
    }
    _renderPace();
    if (window.typeset) try { window.typeset(root.querySelector('.pp-notes')); } catch (e) {}
  }
  // A cell as it looks now, for a preview: a deep copy with each chart replaced by a snapshot of its
  // canvas, since a copied chart is an empty box. Media are kept from loading or playing.
  function _snapshotCell(el) {
    const insts = _cellCharts(el);
    insts.forEach((inst, k) => { const d = inst.getDom && inst.getDom(); if (d) d.dataset.snap = k; });
    const c = el.cloneNode(true);
    c.removeAttribute('id');
    insts.forEach((inst, k) => {
      const d = inst.getDom && inst.getDom(); if (!d) return;
      delete d.dataset.snap;
      const t = c.querySelector('[data-snap="' + k + '"]'); if (!t) return;
      t.removeAttribute('data-snap'); t.classList.add('snap');
      let url = ''; try { url = inst.getDataURL({ pixelRatio: 1.5 }); } catch (e) {}
      t.innerHTML = url ? '<img alt="" src="' + url + '">' : '';
    });
    c.querySelectorAll('video, audio').forEach(m => { m.removeAttribute('data-autoplay'); m.autoplay = false; m.preload = 'metadata'; });
    _uniqueIds(c);
    return c;
  }
  // Give the ids in a copy a suffix of their own, and point the copy's references at them. An SVG
  // refers to its own markers, gradients and clip paths by id (`url(#…)`, `href="#…"`, `#…` in its
  // <style>); with the original's ids those resolve to the original, which the print hides.
  let _copyN = 0;
  const _ID_LISTS = ['aria-labelledby', 'aria-describedby', 'aria-controls', 'aria-owns', 'for'];
  function _uniqueIds(root) {
    const ids = new Map(), sfx = '-pv' + (++_copyN);
    root.querySelectorAll('[id]').forEach(el => { ids.set(el.id, el.id + sfx); el.id += sfx; });
    if (!ids.size) return;
    const refs = s => s.replace(/#([A-Za-z_][\w.:-]*)/g, (m, id) => ids.has(id) ? '#' + ids.get(id) : m);
    root.querySelectorAll('*').forEach(el => {
      for (const a of Array.from(el.attributes)) {
        const v = _ID_LISTS.includes(a.name) ? a.value.split(/\s+/).map(t => ids.get(t) || t).join(' ')
                : a.value.includes('#') ? refs(a.value) : a.value;
        if (v !== a.value) el.setAttribute(a.name, v);
      }
    });
    root.querySelectorAll('style').forEach(st => { st.textContent = refs(st.textContent); });
  }
  // Slide `i` at step `step`, drawn into `host` the way the deck draws it. Returns the slide's number
  // of steps.
  function _previewInto(host, i, step) {
    host.innerHTML = '';
    if (i >= D.slides.length) { host.innerHTML = '<div class="pv-end">end of deck</div>'; return 0; }
    const sld = D.slides[i];
    const nodes = sld.ids.map(id => document.getElementById('cell-' + id)).filter(Boolean)
      .map(el => ({ id: el.id.replace(/^cell-/, ''), el: _snapshotCell(el) }));
    const slide = _buildSlide(i, nodes);
    slide.classList.add('deck-preview');
    host.appendChild(slide);
    _typesetSlide(slide);         // a cell copied before the page typeset it carries raw math and unresolved images
    _sizeCanvas(slide, host.clientWidth, host.clientHeight);
    const { items, total } = _scanSteps(slide.querySelector('.slide-body'), sld, null);
    // A step past the last (`Infinity`) is the slide at its end, whose last step is current, as on the deck.
    const now = Math.min(step, total);
    for (const it of items) { it.el.classList.toggle('on', it.idx <= step); it.el.classList.toggle('current', it.idx === now); }
    for (const dv of slide.querySelectorAll('.derive')) {
      let cur = dv.children[0];
      for (const c of dv.children) { const it = items.find(x => x.el === c); if (it && it.idx <= step) cur = c; }
      for (const c of dv.children) c.classList.toggle('derive-cur', c === cur);
    }
    // The same fitting and lighting as the deck, so the preview is what the audience sees. The host
    // keeps the slide number and whether the slide is at the fit floor: the hub reads both from a
    // deck print for its fit report (server_deckshot.jl `deck_pdf_report`).
    _lightTerms(slide.querySelector('.slide-body'));
    host.dataset.slide = i + 1;
    _fitPreview(slide);
    return total;
  }
  // Fit a drawn preview to its canvas, the way the deck fits a slide, and mark its host when the slide
  // is at the fit floor. Call it again when the images of the slide have loaded: the copy of an image
  // has no size when it is drawn, so the first fit sees a slide that is shorter than it will be.
  function _fitPreview(slide) {
    const body = slide.querySelector('.slide-body');
    slide.style.setProperty('--shrink', 1);
    const host = slide.parentNode;
    if (_fitBody(body, [])) host.dataset.atFloor = '1'; else delete host.dataset.atFloor;
  }
  // Fit every slide drawn into `root` again.
  function _refitPreviews(root) {
    root.querySelectorAll('.deck-preview').forEach(_fitPreview);
  }
  // ── Rendering the deck to a video ───────────────────────────────────────────
  // The renderer (server_deckshot.jl `deck_render`) steps the deck with `slideNext` and, after each
  // step, asks whether it has settled and what the step showed: the words it brought in and the clip
  // it played, from which the video's length is shared out, and any rehearsed time for it.
  function _settled() {
    if (D.swapPending || D.vt) return false;
    const slide = document.querySelector('#deckstage .deck-slide'); if (!slide) return false;
    // Endless animations (a background's drift) never finish; everything else must have.
    const moving = document.getAnimations().some(a => a.playState === 'running' &&
      (a.effect && a.effect.getComputedTiming ? a.effect.getComputedTiming().iterations !== Infinity : true));
    if (moving) return false;
    for (const v of slide.querySelectorAll('.slidefig > video.sf-anim')) if (!v.paused && !v.ended) return false;
    return true;
  }
  // Words a step brings onto the slide (on step 0, everything shown before any build). Display math
  // counts as a short sentence and inline math as a couple of words.
  function _stepWords(s) {
    const body = document.querySelector('#deckstage .deck-slide .slide-body'); if (!body) return 0;
    const stepOf = n => {
      for (let e = n.nodeType === 1 ? n : n.parentElement; e && e !== body; e = e.parentElement) {
        if (!e.classList.contains('step')) continue;
        const it = D.items.find(x => x.el === e); if (it) return it.idx;
      }
      return 0;
    };
    const skip = '.katex, .srcedit, .srchost, .cm-editor, .slide-num, .slidefig, .deck-ctl-hidden, .cellhead, .cellmove';
    // Only what the slide displays: the cells' notebook chrome is in the DOM but not shown.
    const shown = el => el.checkVisibility ? el.checkVisibility() : !!el.offsetParent;
    let words = 0;
    const walk = document.createTreeWalker(body, NodeFilter.SHOW_TEXT);
    for (let n; (n = walk.nextNode());) {
      const p = n.parentElement;
      if (!p || p.closest(skip) || stepOf(n) !== s || !shown(p)) continue;
      words += (n.textContent.match(/\S+/g) || []).length;
    }
    for (const k of body.querySelectorAll('.katex'))
      if (!k.closest('.srcedit, .srchost') && stepOf(k) === s) words += k.closest('.katex-display') ? 8 : 2;
    return words;
  }
  function _stepClip(s) {
    let d = 0;
    const slide = document.querySelector('#deckstage .deck-slide');
    for (const v of slide ? slide.querySelectorAll('.slidefig > video.sf-anim') : []) {
      const it = D.items.find(x => x.el === v);
      if (it && it.idx === s && isFinite(v.duration)) d = Math.max(d, v.duration);
    }
    return d;
  }
  // Whether step `s` changes a figure: a slide figure's state, a chart's window, a reactive build.
  function _stepFigure(s) {
    if (s <= 0) return false;
    const slide = document.querySelector('#deckstage .deck-slide');
    for (const l of slide ? slide.querySelectorAll('.slidefig > .sf-layer') : []) {
      const it = D.items.find(x => x.el === l); if (it && it.idx === s) return true;
    }
    return (D.chartSteps || []).some(c => c.steps.length >= s) || D.reactive.some(r => r.n >= s);
  }
  window.deckRenderInfo = () => ({
    slide: D.idx, slides: D.slides.length, step: D.step, total: D.total,
    title: _slideTitle(D.slides[D.idx]) || '', words: _stepWords(D.step), clip: _stepClip(D.step),
    figure: _stepFigure(D.step),
    timing: _timings()[_posKey()] || null, settled: _settled(),
    end: D.idx >= D.slides.length - 1 && D.step >= D.total,
  });

  // The sheet and the print copy each chart as it stands. Animation is turned off, and the copy waits
  // for every chart to report that it has drawn everything (ECharts' `finished`), or `cap` ms: an entry
  // animation already running when the copy is taken would come out half drawn.
  function _stillCharts(cap = 3000) {
    const waits = [];
    document.querySelectorAll('#nb .cell').forEach(el => _cellCharts(el).forEach(inst => {
      waits.push(new Promise(res => {
        const t = setTimeout(res, cap);
        const fin = () => { clearTimeout(t); try { inst.off('finished', fin); } catch (e) {} res(); };
        try { inst.on('finished', fin); inst.setOption({ animation: false }); } catch (e) { fin(); }
      }));
    }));
    return Promise.all(waits);
  }
  // Every slide at its last step, numbered, in a grid over the page.
  function _contactSheet(done, whenLoaded) {
    _stillCharts().then(() => _drawSheet(done, whenLoaded));
  }
  function _drawSheet(done, whenLoaded) {
    D.slides = buildSlides();
    document.documentElement.classList.add('deck-sheet-mode');
    const [W, H] = _canvasSize();
    const grid = document.createElement('div');
    grid.className = 'deck-sheet';
    grid.style.setProperty('--sheet-ar', W + '/' + H);
    document.body.appendChild(grid);
    D.slides.forEach((sl, i) => {
      const host = document.createElement('div'); host.className = 'deck-sheet-cell';
      grid.appendChild(host);
      _previewInto(host, i, Infinity);
      const n = document.createElement('span'); n.className = 'deck-sheet-n'; n.textContent = String(i + 1);
      host.appendChild(n);
    });
    whenLoaded(grid, () => { _refitPreviews(grid); done(); });
  }
  // The deck one page per slide at the slide's own size (`--u: 1px`), for the hub's PDF of the deck
  // as presented (server_deckshot.jl `deck_pdf_report`). Each slide is at its last step, or with `&steps=all`
  // on a page for every step from its first, marked by a row of step dots.
  function _printDeck(done, whenLoaded) {
    _stillCharts().then(() => _drawPrint(done, whenLoaded));
  }
  function _drawPrint(done, whenLoaded) {
    D.slides = buildSlides();
    const [W, H] = _canvasSize();
    const every = new URLSearchParams(location.search).get('steps') === 'all';
    const root = document.createElement('div');
    root.className = 'deck-print';
    const page = document.createElement('style');
    page.textContent = '@page { size: ' + W + 'px ' + H + 'px; margin: 0; }';
    root.appendChild(page);
    document.body.appendChild(root);
    const newHost = () => {
      const host = document.createElement('div'); host.className = 'deck-print-page';
      host.style.width = W + 'px'; host.style.height = H + 'px';
      return root.appendChild(host);
    };
    const pages = [];
    D.slides.forEach((_, i) => {
      if (!every) return pages.push({ host: newHost(), i, step: Infinity, total: 0 });
      const first = newHost(), total = _previewInto(first, i, 0);
      for (let k = 0; k <= total; k++) pages.push({ host: k ? newHost() : first, i, step: k, total });
    });
    const dots = (p) => {
      const row = document.createElement('div'); row.className = 'deck-print-steps';
      for (let k = 1; k <= p.total; k++) row.appendChild(document.createElement('i')).className = k <= p.step ? 'on' : '';
      p.host.appendChild(row);
    };
    const draw = () => pages.forEach(p => { _previewInto(p.host, p.i, p.step); if (p.total) dots(p); });
    // The first drawing fits each slide before its images and the deck's fonts have loaded. The
    // second copies the cells again with them in place, and fits again once the new copies have
    // loaded: a copied image has no size before that (`_fitPreview`). The notebook is hidden only
    // after the last fit: a hidden chart shrinks to nothing, and its snapshot with it.
    draw();
    whenLoaded(root, () => document.fonts.ready.then(() => {
      draw();
      // The page behind the slides takes the slides' colour. A viewer that scales a page to a size
      // that falls between two pixels shows a sliver of it at the edge, which would otherwise be white.
      const sl = root.querySelector('.deck-slide');
      const under = sl ? getComputedStyle(sl).backgroundColor : '';
      if (under) document.documentElement.style.setProperty('--deck-print-under', under);
      whenLoaded(root, () => {
        _refitPreviews(root);
        document.documentElement.classList.add('deck-print-mode');
        done();
      });
    }));
  }
  function _renderPreviews() {
    const root = document.getElementById('presenter'); if (!root) return;
    D.slides = buildSlides();
    _previewInto(root.querySelector('.pp-cur'), P.idx, P.step);
    const nx = P.step < P.steps ? [P.idx, P.step + 1] : [P.idx + 1, 0];
    _previewInto(root.querySelector('.pp-next'), nx[0], nx[1]);
  }
  // Redraw the previews when the notebook changes under them (a cell re-ran, an output arrived). A
  // chart animates into its new state, so draw again once it has settled.
  function _watchNotebook() {
    const nb = document.getElementById('nb'); if (!nb) return;
    let t1 = null, t2 = null;
    new MutationObserver(muts => {
      if (muts.every(m => m.target.closest && m.target.closest('#presenter'))) return;
      clearTimeout(t1); clearTimeout(t2);
      t1 = setTimeout(_renderPreviews, 250);
      t2 = setTimeout(_renderPreviews, 1400);
    }).observe(nb, { subtree: true, childList: true, attributes: true, attributeFilter: ['class'] });
    addEventListener('resize', () => _renderPreviews());
  }
  function _renderPace() {
    const root = document.getElementById('presenter'); if (!root) return;
    const el = root.querySelector('.pp-pace');
    const p = _pace(buildSlides());
    if (!p || P.rehearse) { el.textContent = P.rehearse ? 'rehearsing' : ''; el.className = 'pp-pace'; return; }
    const d = (Date.now() - P.started) / 1000 - p.before;
    el.textContent = 'plan ' + _mmss(p.total) + ' · ' + (Math.abs(d) < 15 ? 'on pace' : _mmss(Math.abs(d)) + (d > 0 ? ' behind' : ' ahead'));
    el.className = 'pp-pace ' + (d > 60 ? 'behind' : d < -60 ? 'ahead' : '');
  }
  function _buildPresenterDom() {
    document.body.classList.add('is-presenter');
    const root = document.createElement('div');
    root.id = 'presenter';
    root.innerHTML =
      '<div class="pp-main">' +
        '<div class="pp-left">' +
          '<div class="pp-frame pp-cur"></div>' +
          '<div class="pp-steps"></div>' +
        '</div>' +
        '<div class="pp-side">' +
          '<div class="pp-clock"><span class="pp-elapsed">00:00</span><button class="pp-reset" title="restart the timer">↺</button><span class="pp-wall"></span></div>' +
          '<div class="pp-pace"></div>' +
          '<div class="pp-nexthd"><span class="pp-nexttitle">→ next</span><span class="pp-pos"></span></div>' +
          '<div class="pp-frame pp-next"></div>' +
          '<div class="pp-noteshd">Speaker notes</div>' +
          '<div class="pp-notes"></div>' +
          '<div class="pp-tools"><button class="pp-rehearse" title="time every step as you rehearse">' + _ic('timer') + ' rehearse</button>' +
            '<button class="pp-autoplay" title="advance on the rehearsed timings">' + _ic('play') + ' autoplay</button></div>' +
          '<div class="pp-nav"><button onclick="__presPrev()">‹ prev</button><button onclick="__presNext()">next ›</button></div>' +
        '</div>' +
      '</div>';
    document.body.appendChild(root);
    window.__presPrev = () => _presenterNav(-1);
    window.__presNext = () => _presenterNav(1);
    root.querySelector('.pp-reset').onclick = () => { P.started = Date.now(); _renderPace(); };
    root.querySelector('.pp-rehearse').onclick = () => { if (!P.rehearse) P.started = Date.now(); bc && bc.postMessage({ type: 'rehearse' }); };
    root.querySelector('.pp-autoplay').onclick = () => bc && bc.postMessage({ type: 'autoplay' });
    const two = n => (n < 10 ? '0' : '') + n;
    setInterval(() => {
      const s = Math.floor((Date.now() - P.started) / 1000);
      const el = root.querySelector('.pp-elapsed'); if (el) el.textContent = two(Math.floor(s / 60)) + ':' + two(s % 60);
      const d = new Date(), w = root.querySelector('.pp-wall'); if (w) w.textContent = two(d.getHours()) + ':' + two(d.getMinutes());
      _renderPace();
    }, 1000);
  }

  // ── Bootstrap ────────────────────────────────────────────────────────────────
  function _waitForCells(cb, tries) {
    tries = tries || 0;
    if (typeof nbState !== 'undefined' && nbState && nbState.cells && document.querySelector('#nb .cell')) cb();
    else if (tries < 100) setTimeout(() => _waitForCells(cb, tries + 1), 100);
  }
  // `?deck=S.K` opens the page presenting slide S (from 1) at step K (`end`, or omitted, for its last
  // step), with any clip shown at its end, so a headless browser can capture exactly what the
  // audience sees; `&shot=1` also hides the deck's controls. The page marks
  // `<html data-deck-shot="ready">` once the slide and its images are in.
  // `?deck=sheet` lays every slide out at its last step, as a contact sheet of the whole deck;
  // `?deck=print` lays them out one per printed page.
  // `&render=1` is the video renderer's mode (server_deckshot.jl `deck_render`): the controls are
  // hidden, but transitions run, since they are what it records.
  const DECK_AT = new URLSearchParams(location.search).get('deck');
  // A deck page (the open deck, a capture, the sheet, the print, the presenter window) draws its
  // charts in the deck's figure palette (core.js `_syncChartPalette`). The state can come in before
  // this file runs, so the palette is synced here too.
  window._onDeck = () => D.open || !!DECK_AT || IS_PRESENTER;
  window._syncChartPalette();
  if (DECK_AT && !IS_PRESENTER) {
    const q = new URLSearchParams(location.search);
    if (q.get('shot') === '1') document.documentElement.classList.add('deck-shot');
    if (q.get('render') === '1') document.documentElement.classList.add('deck-render');
    // A cell with images fills its markdown or output only after the images decode (`_swapOutput`,
    // view.js): until then its host is empty. A swap is pending while `__slateSwapSeq` is ahead of
    // `__slateHoldSeq`. A capture taken before then copies the empty host.
    const settled = () => !document.querySelector('#nb .cell.state-running, #nb .cell.state-queued')
      && ![...document.querySelectorAll('#nb .md, #nb .output')].some(o => o.__slateSwapSeq !== o.__slateHoldSeq);
    const whenLoaded = (root, done, n = 0) => {
      const loaded = [...root.querySelectorAll('img, video')].every(m => m.tagName === 'IMG' ?
        (!m.getAttribute('src') || m.complete) : (m.readyState >= 2 && !m.seeking) || !m.getAttribute('src'));
      if (!loaded && n < 100) return setTimeout(() => whenLoaded(root, done, n + 1), 100);
      done();
    };
    const mark = () => setTimeout(() => { document.documentElement.dataset.deckShot = 'ready'; }, 600);
    // The sheet and the print copy the cells once. A front-end component renders on its own after its
    // cell has run (a diagram loads its library, then draws), so the copy waits until nothing has been
    // added to or removed from the notebook for `calm` ms, or `cap` ms in all.
    const quiet = (done, calm = 500, cap = 15000) => {
      const nb = document.getElementById('nb');
      if (!nb) return done();
      let t = null, fin = false;
      const end = () => { if (fin) return; fin = true; ob.disconnect(); clearTimeout(t); clearTimeout(c); done(); };
      const ob = new MutationObserver(() => { clearTimeout(t); t = setTimeout(end, calm); });
      ob.observe(nb, { childList: true, subtree: true });
      t = setTimeout(end, calm);
      const c = setTimeout(end, cap);
    };
    const go = (tries = 0) => {
      if (!settled() && tries < 600) return setTimeout(() => go(tries + 1), 100);
      if (DECK_AT === 'sheet') return quiet(() => _contactSheet(mark, whenLoaded));
      if (DECK_AT === 'print') return quiet(() => _printDeck(mark, whenLoaded));
      const [s, k] = DECK_AT.split('.');
      enterPresent(Math.max(0, (parseInt(s, 10) || 1) - 1));
      _applyStep(k == null || k === 'end' ? D.total : Math.max(0, parseInt(k, 10) || 0), true);
      const slide = document.querySelector('#deckstage .deck-slide');
      if (!slide) return mark();
      whenLoaded(slide, () => { _relayout(slide); mark(); });
    };
    document.addEventListener('DOMContentLoaded', () => _waitForCells(() => setTimeout(go, 300)));
  }
  if (IS_PRESENTER) {
    document.addEventListener('DOMContentLoaded', () => _waitForCells(() => {
      _buildPresenterDom();
      _renderPresenter();
      _watchNotebook();
      if (bc) bc.postMessage({ type: 'hello' });   // ask the audience tab for its current position
    }));
  }
  // Zen / reading mode — toggle `body.zen` (CSS hides code + chrome, leaving markdown + rendered
  // output). Unlike Present (a slide deck), zen is the same scrollable page, just distraction-free.
  // Esc or the floating ✕ exits.
  // Subtle cross-fade: `display:none` chrome can't animate, so fade the notebook down, swap the mode
  // under cover of the dip, then fade back up — the chrome appears/vanishes without a jarring pop.
  let _zenAnim = null;
  function toggleZen(on) {
    const want = (on === undefined) ? !document.body.classList.contains('zen') : !!on;
    if (want === document.body.classList.contains('zen')) return;
    const nb = document.getElementById('nb');
    if (!nb) { document.body.classList.toggle('zen', want); return; }
    clearTimeout(_zenAnim);
    nb.classList.add('zen-fading');                    // → opacity 0 (CSS transition)
    _zenAnim = setTimeout(() => {
      document.body.classList.toggle('zen', want);     // swap while invisible (reflow hidden)
      requestAnimationFrame(() => nb.classList.remove('zen-fading'));   // → fade back up
    }, 180);
  }
  // …except in an APP, which wears `zen` to reuse the reading view but has no authoring mode to
  // return to: dropping it there uncovers the topbar, the add-cell affordances and the cell chrome
  // of a document the server will refuse to change. Same reason `body.app .zenexit` is hidden — this
  // is the keyboard half of that. Escape still propagates, so dismissing a panel or a completion
  // popup keeps working.
  // Same rule as the dep-focus view: an Escape that belongs to a cell editor or a control is not a
  // request to leave zen — it leaves that layer first, and the next press leaves zen.
  document.addEventListener('keydown', (e) => {
    if (e.key !== 'Escape' || (window.slateKeymap && window.slateKeymap.ownsKeyEvent(e))) return;
    if (document.body.classList.contains('zen') && !document.body.classList.contains('app')) toggleZen(false);
  });
  window.toggleZen = toggleZen;
  window.exitZen = () => toggleZen(false);

  // Exports onto the shared global scope (classic scripts) for inline handlers + palette/keys.
  window.enterPresent = enterPresent;
  window.enterPresentHere = enterPresentHere;
  window.exitPresent = exitPresent;
  window.slideNext = slideNext;
  window.slidePrev = slidePrev;
  window.slideToggleCode = slideToggleCode;
  window.slideFullscreen = slideFullscreen;
  window.openPresenter = openPresenter;
  window.deckLaser = deckLaser;
  window.deckDraw = deckDraw;
  window.deckAutoplay = deckAutoplay;
  window.deckHelp = deckHelp;
  window.deckOverview = deckOverview;
  window.deckRehearse = deckRehearse;
  window._deckSettle = _deckSettle;
  window._deckOpen = () => D.open;
  // A message for whoever is presenting: page toasts sit behind the deck, and outside it in fullscreen.
  window.deckNotice = (msg, ms) => { if (!D.open) return false; _flash(msg, ms || 6000); return true; };
  window._deckPos = () => ({ idx: D.idx, step: D.step, title: _slideTitle(D.slides[D.idx]) });
})();
