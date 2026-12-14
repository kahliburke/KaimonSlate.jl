// Bring-up narration — the structured counterpart to the raw `bringup:` line stream. Rendered in the
// starting worker's panel (workers.js) for a notebook, and in the top banner for an app or a bundle.
//
// A cold notebook open (deps not precompiled — Makie is the canonical case) used to read as a frozen
// "Running 0/N": the precompile happened invisibly under the first cell's output capture. The worker
// (local) and the provisioner (remote) now stream a structured status on `prepare:` — phase, k/N, the
// current package, elapsed — which this module renders INSIDE the hydrating banner (built by view.js
// updateChrome), with the raw Pkg output tucked into a collapsible "build log". Banner-only by design:
// the running cell keeps its normal spinner; this narrates the one-time cost up top so it never looks hung.
//
// Driven by two SSE events (wired in panels.js): `prepare:<json>` → onPrepare (structured), and the
// existing `bringup:<line>` → _prepPushRaw (raw detail). Re-rendered whenever the banner is rebuilt
// (view.js calls window.renderPrepare) and patched live between rebuilds.
(function () {
  let prep = null;           // latest parsed status {phase,k,n,pkg,installed,recent,secs,err,note}
  const raw = [];            // raw Pkg output lines (the collapsible build log), bounded
  const RAW_MAX = 300;

  const esc = s => window.slateEscHtml(s);

  // A structured status frame arrived.
  window.onPrepare = function (json) {
    try { prep = JSON.parse(json); } catch (_) { return; }
    renderPrepare();
    window.wpPrepTick && window.wpPrepTick();   // the starting worker's pill shows the step it is on
  };

  // The current step in a few words, for a pill: "precompiling 12/80", the stage, or "" when there is none.
  window.slatePrepShort = function () {
    if (!prep) return '';
    if (prep.phase === 'precompile') return 'precompiling ' + (prep.n > 0 ? (prep.k | 0) + '/' + prep.n : (prep.k | 0));
    if (prep.phase === 'resolve' || prep.phase === 'install') return 'installing packages';
    if (prep.stage) return String(prep.stage).replace(/\s+—.*$/, '').replace(/…$/, '').toLowerCase();
    return '';
  };

  // Whether packages are being installed or precompiled right now (not finished, not failed).
  window.slatePrepActive = function () {
    return !!prep && (prep.phase === 'precompile' || prep.phase === 'resolve' || prep.phase === 'install');
  };

  // A raw bring-up line arrived (worker boot output / remote provision stream) → the build log.
  window._prepPushRaw = function (line) {
    const s = String(line || '').trim();
    if (!s) return;
    if (s.startsWith('@@SLATE_PREP')) return;   // control markers drive the structured banner — never show them raw
    raw.push(s);
    if (raw.length > RAW_MAX) raw.splice(0, raw.length - RAW_MAX);
    renderRaw();
  };

  // Hydration ended (or errored) → drop everything so a later open starts clean. A precompile still
  // under way is kept: the notebook's first cells wait on it after the banner has gone, and its own
  // last frame (done or error) ends it.
  window.clearPrepare = function () {
    if (window.slatePrepActive()) return;
    prep = null; raw.length = 0;
  };

  function renderRaw() {
    const pre = document.getElementById('hydrawpre'), det = document.getElementById('hydraw');
    if (!pre || !det) return;
    if (!raw.length) { det.style.display = 'none'; return; }
    det.style.display = '';
    // Surface the latest raw line right on the collapsed summary — live activity at a glance without
    // expanding (dim, truncated). Hidden while open, where the full log below already shows it.
    const last = document.getElementById('hydrawlast');
    // The summary line is plain text (it sits inside a <summary>, where markup would fight the
    // chrome) — so strip the styling rather than render it.
    // A multi-line log record arrives as several lines (┌ head, │ middle, └ last); a continuation
    // alone reads as noise ("└ ms = 610.3"), so the summary shows the newest line that starts one.
    let li = raw.length - 1;
    while (li > 0 && /^[│└]/.test(window.slateAnsiText(raw[li]).trimStart())) li--;
    if (last) last.textContent = det.open ? '' : window.slateAnsiText(raw[li]).replace(/^┌\s*/, '');
    // Keep the last ~120 lines in view — the build log is a debugging aid, not the headline.
    // Rendered as HTML so Pkg's colour survives: its ✓/✗ marks and package names are much easier to
    // scan in colour, which is most of the point of this panel.
    pre.innerHTML = raw.slice(-120).map(window.slateAnsiHtml).join('\n');
    if (det.open) pre.scrollTop = pre.scrollHeight;
  }

  // Fill #hydprep (the structured progress line) from `prep`. Called by view.js after it (re)builds the
  // banner, and by onPrepare between rebuilds. No-ops cleanly if the banner isn't up.
  function renderPrepare() {
    renderRaw();
    const box = document.getElementById('hydprep');
    if (!box) return;
    const active = prep && (prep.stage || (prep.phase && prep.phase !== ''));
    // The structured line IS the headline once we have status — hide the generic message so the banner
    // stays compact (one status line + the collapsed build log) instead of stacking a redundant sentence.
    const gm = document.getElementById('hydmsg');
    if (gm) gm.style.display = active ? 'none' : '';
    if (!active) { box.innerHTML = ''; return; }
    const secs = prep.secs > 0 ? ` · ${prep.secs}s` : '';
    let html = '';
    // ONE status line (mutually exclusive), kept compact. A progress BAR appears ONLY when there's a real
    // k/N to fill (precompile with a known total) — the banner spinner already signals "working", so an
    // indeterminate pulsing bar on the uncertain phases (resolve/install, boot stages) is just noise.
    if (prep.phase === 'precompile') {
      const n = prep.n | 0, k = prep.k | 0;
      const determinate = n > 0;
      const bar = determinate
        ? `<span class="hydbar"><span style="width:${Math.min(100, Math.round((k / n) * 100))}%"></span></span>`
        : '';
      const count = determinate ? `<b>${k}</b>/<b>${n}</b>` : `<b>${k}</b> done`;
      const pkg = prep.pkg ? ` · <span class="hydpkg">${esc(prep.pkg)}</span>` : '';
      html = `<div class="hydprepline">${bar}<span class="hydpreplabel">Precompiling ${count}${pkg}${secs}</span></div>`
        + `<div class="hydprepnote">One-time precompile — future opens are fast. You can keep editing.</div>`;
    } else if (prep.stage) {
      html = `<div class="hydprepline"><span class="hydpreplabel">${esc(prep.stage)}${secs}</span></div>`;
    } else if (prep.phase === 'resolve' || prep.phase === 'install') {
      const inst = prep.installed > 0 ? ` · ${prep.installed} installed` : '';
      html = `<div class="hydprepline"><span class="hydpreplabel">Resolving &amp; installing packages…${inst}${secs}</span></div>`;
    } else if (prep.phase === 'done') {
      html = `<div class="hydprepline done"><span class="hydprepmark">✓</span><span class="hydpreplabel">${esc(prep.note || 'Packages ready')}</span></div>`;
    } else if (prep.phase === 'error' || prep.err) {
      html = `<div class="hydprepline err"><span class="hydprepmark">${_ic('alert')}</span><span class="hydpreplabel">${esc(prep.note || 'Precompilation failed — see the build log')}</span></div>`;
    }
    box.innerHTML = html;
  }
  window.renderPrepare = renderPrepare;
  window._prepRawToggle = renderRaw;   // <details> open/close → refresh the inline last-line summary
})();
