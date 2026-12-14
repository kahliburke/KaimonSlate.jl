// Watchdog health — the browser-visible surface of the hub's 5s watchdog (server: _watchdog_scan!),
// which judges memory against the limit that applies and CPU by whether anything is running. Shows a
// topbar BADGE when something is wrong (red = critical, amber = warning, blue = for information) and
// a click-out PANEL listing each alert with a RECOVERY action where one helps: "Stop run"
// (/api/cancel, a graceful interrupt) for a cell, "Restart" (/api/restart, a fresh worker) for a kernel.
//
// MIGRATED to Preact/ESM (imported by app.js). The health payload is a signal; the panel is a
// component derived from it, so a poll just assigns the signal and the UI follows — no manual
// renderBadge()/renderPanel() calls. The topbar badge is a single pre-existing element whose OWN
// class/text change, so it's driven by an effect() rather than a component (same split as the TOC's
// scroll-spy). `window.__healthToggle` stays for the badge's inline onclick.
import { html, render } from 'htm/preact';
import { signal, effect } from '@preact/signals';

const POLL_MS = 4000;
const health = signal({ status: 'ok', alerts: [], src_stale: false, revise: null });   // latest /api/health payload

// "2m ago" for the Revise timestamps below. Relative, because the useful question is whether a pass
// happened AFTER the edit you just made, not what o'clock it was.
function _hAgo(sec) {
  if (!sec) return '';
  const s = Math.max(0, Date.now() / 1000 - sec);
  return s < 5 ? 'just now' : s < 60 ? Math.floor(s) + 's ago'
       : s < 3600 ? Math.floor(s / 60) + 'm ago' : Math.floor(s / 3600) + 'h ago';
}
const panelOpen = signal(false);
let timer = null, inflight = false;

// Per-alert presentation: icon + label read at a glance. Keys match the server's alert `kind`s; the
// severity comes with each alert (the same kind can be a warning or critical), an unknown kind
// degrading to a neutral warning icon. `icon` names a sprite symbol (js/icons.js).
const KIND = {
  'memory-low':      { icon: 'cpu', label: 'memory low' },
  'memory-pressure': { icon: 'cpu', label: 'memory pressure' },
  'busy-idle':       { icon: 'flame', label: 'busy, nothing running' },
  'no-activity':     { icon: 'hourglass', label: 'no activity' },
  'gc-thrash':       { icon: 'refresh', label: 'gc thrash' },
  'gpu-memory':      { icon: 'blocks', label: 'gpu memory' },
  'gpu-throttle':    { icon: 'blocks', label: 'gpu held back' },
  'unreachable':     { icon: 'radio', label: 'unreachable' },
};
const fmtAge = (s) => (s = +s || 0, s < 60 ? Math.round(s) + 's' : Math.round(s / 60) + 'm');
const jumpTo = (id) => { try { window.selectCell && window.selectCell(id, true); } catch (_) {} };

// ── styles (injected once, so notebook.css stays untouched) ─────────────────────────────────
const style = document.createElement('style');
style.textContent = `
  .healthbadge{display:none;align-items:center;gap:4px;font-size:.72rem;font-weight:600;
    padding:2px 8px;border-radius:9px;cursor:pointer;user-select:none;white-space:nowrap;}
  .healthbadge.warn{color:var(--warn);background:color-mix(in srgb, var(--warn) 14%, transparent);border:1px solid color-mix(in srgb, var(--warn) 30%, transparent);}
  .healthbadge.crit{color:var(--red);background:color-mix(in srgb, var(--red) 15%, transparent);border:1px solid color-mix(in srgb, var(--red) 35%, transparent);
    animation:healthpulse 1.6s ease-in-out infinite;}
  .healthbadge.info{color:var(--info);background:color-mix(in srgb, var(--info) 12%, transparent);border:1px solid color-mix(in srgb, var(--info) 30%, transparent);}
  @keyframes healthpulse{0%,100%{opacity:1}50%{opacity:.55}}
  .healthpanel{display:none;position:fixed;top:44px;right:12px;z-index:60;width:340px;max-width:92vw;
    background:var(--bg2);border:1px solid var(--border);border-radius:11px;padding:8px;
    box-shadow:0 10px 34px rgba(0,0,0,.5);}
  .healthpanel.open{display:block;}
  .hphdr{display:flex;align-items:center;justify-content:space-between;padding:2px 6px 8px;
    color:var(--text);font-size:.82rem;}
  .hpclose{cursor:pointer;color:var(--text2);font-size:.9rem;}
  .hpok{color:var(--dim);font-size:.78rem;padding:6px 6px 8px;}
  .hprow{display:grid;grid-template-columns:auto minmax(0,1fr) auto;align-items:center;gap:9px;
    padding:7px 6px;border-top:1px solid color-mix(in srgb, var(--border) 60%, transparent);}
  .hprow:first-of-type{border-top:none;}
  .hprow.crit .hpico{color:var(--red);} .hprow.warn .hpico{color:var(--warn);} .hprow.info .hpico{color:var(--info);}
  .hpico{font-size:.95rem;}
  .hpmain{min-width:0;color:var(--text);font-size:.76rem;line-height:1.3;}
  .hpmain b{font-weight:600;}
  .hprow[data-cid]{cursor:pointer;} .hprow[data-cid]:hover{background:color-mix(in srgb, var(--info) 6%, transparent);}
  .hpdetail{display:block;color:var(--text2);font-size:.7rem;font-family:Menlo,monospace;}
  .hpact{flex:0 0 auto;font-size:.7rem;padding:3px 9px;border-radius:7px;cursor:pointer;
    background:var(--bg3);color:var(--text);border:1px solid var(--border);white-space:nowrap;}
  .hpact:hover{background:var(--border2);}
  .hpact.danger{color:var(--red);border-color:color-mix(in srgb, var(--red) 40%, transparent);}
  .hpact.danger:hover{background:color-mix(in srgb, var(--red) 12%, transparent);}`;
document.head.appendChild(style);

// ── recovery actions ────────────────────────────────────────────────────────────────────────
async function cancelRun() {
  try { await window.api('POST', '/api/cancel'); poll(); } catch (_) {}
}
// side omitted / "local" → restart the MAIN kernel (clears the namespace). A region name → restart
// JUST that region worker (its cells re-run on a fresh worker; main + other regions stay up).
async function restartWorker(side) {
  const region = side && side !== 'local';
  const msg = region
    ? ('Restart the `' + side + '` region worker?\n\nIts cells re-run on a fresh worker; the main kernel and other regions stay up.')
    : 'Restart the worker?\n\nThis clears the namespace — every value recomputes on the next run. Use it when a kernel is wedged (runaway / unreachable) and a graceful stop can\'t reach it.';
  if (!confirm(msg)) return;
  try { await window.api('POST', '/api/restart', region ? { side } : undefined); poll(); } catch (_) {}
}
function toggle() { panelOpen.value = !panelOpen.value; }
window.__healthToggle = toggle;          // the badge's inline onclick calls this
window.__healthCancel = cancelRun;       // kept exposed for compat (no current external caller)
window.__healthRestart = restartWorker;

// ── badge (single pre-existing element — drive its own class/text from the signal) ────────────
effect(() => {
  const b = document.getElementById('healthbadge'); if (!b) return;
  const h = health.value, a = h.alerts || [];
  const alerting = a.length && h.status !== 'ok';
  if (!alerting && !h.src_stale) {                       // nothing to show
    b.style.display = 'none';
    if (panelOpen.peek()) panelOpen.value = false;       // peek: don't subscribe the badge to panel state
    return;
  }
  if (alerting) {                                        // a watchdog alert wins the badge; ↻ if also stale
    const sev = h.status === 'critical' ? 'crit' : h.status === 'warning' ? 'warn' : 'info';
    b.className = 'healthbadge ' + sev;
    b.innerHTML = window._ic(sev === 'crit' ? 'ban' : sev === 'warn' ? 'alert' : 'info') + ' ' + a.length + (h.src_stale ? ' ↻' : '');
  } else {                                               // only "server source changed" — a passive info nudge
    b.className = 'healthbadge info';
    // The arrow always shows; the topbar drops the qualifier (hb-detail) then the verb (hb-key) as it
    // narrows (notebook.css). Keep any reworded/localized text inside these spans so it still collapses.
    b.innerHTML = '↻<span class="hb-key"> restart</span><span class="hb-detail"> to apply</span>';
  }
  b.style.display = 'inline-flex';
});

// ── panel (reactive component) ────────────────────────────────────────────────────────────────
function AlertRow({ al }) {
  const k = { sev: al.sev || 'warn', ...(KIND[al.kind] || { icon: 'alert', label: al.kind }) };
  const isCell = al.scope === 'cell';
  const target = isCell ? ('cell ' + al.target) : (al.target + ' kernel');
  // A GPU held back by heat or a power brake is the hardware's doing: a restart would not change it.
  const act = isCell
    ? html`<button class="hpact" onClick=${(e) => { e.stopPropagation(); cancelRun(); }}>Stop run</button>`
    : al.kind === 'gpu-throttle' ? null
    : html`<button class="hpact danger" onClick=${(e) => { e.stopPropagation(); restartWorker(al.target); }}>Restart ${al.target === 'local' ? 'worker' : al.target}</button>`;
  return html`<div class="hprow ${k.sev}" data-cid=${isCell ? al.target : null}
                   onClick=${isCell ? () => jumpTo(al.target) : null}>
    <span class="hpico"><svg class="ic"><use href=${'#i-' + k.icon}/></svg></span>
    <span class="hpmain"><b>${k.label}</b> · ${target}<span class="hpdetail">${al.detail} · ${fmtAge(al.age)}</span></span>
    ${act}</div>`;
}

function Panel() {
  const h = health.value, a = h.alerts || [];
  // "server source changed" is a PASSIVE nudge — no action button, because the fix is a manual restart
  // of the Slate server (hot-reloading it in place is fragile; Revise handles function edits).
  // The SHA says the source CHANGED since this process started; Revise says what became of it.
  // When Revise has caught up (`covers`), a restart is no longer the default answer — only the
  // changes it cannot apply need one — so that case drops to an informational row rather than a
  // warning. Anything else (no Revise, a failed pass, edits not yet applied) keeps the warning,
  // because then the running server really is behind its source.
  const rv = h.revise || {};
  const stale = !h.src_stale ? null
    : rv.error
      ? html`<div class="hprow warn"><span class="hpico">↻</span>
          <span class="hpmain"><b>Revise failed</b> ${_hAgo(rv.errorAt)}
            <span class="hpdetail">${rv.error}<br/>RESTART the Slate server</span></span></div>`
    : rv.covers
      ? html`<div class="hprow"><span class="hpico">✓</span>
          <span class="hpmain"><b>source changed — Revise applied it</b> ${_hAgo(rv.last)}
            <span class="hpdetail">Restart only for what Revise can't do: new routes, <code>const</code>s, or a struct whose live objects predate the change</span></span></div>`
    : rv.active
      ? html`<div class="hprow warn"><span class="hpico">↻</span>
          <span class="hpmain"><b>server source changed</b> since it started
            <span class="hpdetail">Revise is watching but hasn't applied these yet — it revises on the next request</span></span></div>`
      : html`<div class="hprow warn"><span class="hpico">↻</span>
          <span class="hpmain"><b>server source changed</b> since it started
            <span class="hpdetail">Revise is not active here — RESTART the Slate server to apply</span></span></div>`;
  return html`
    <div class="hphdr"><b>Watchdog health</b><span class="hpclose" onClick=${toggle}>✕</span></div>
    ${stale}
    ${a.length ? a.map((al) => html`<${AlertRow} al=${al} />`) : (stale ? null : html`<div class="hpok">✓ all clear</div>`)}`;
}

const _panelHost = document.getElementById('healthpanel');
if (_panelHost) render(html`<${Panel} />`, _panelHost);
effect(() => { const p = document.getElementById('healthpanel'); if (p) p.classList.toggle('open', panelOpen.value); });

// ── poll loop (imperative; assigns the signal, UI follows) ────────────────────────────────────
async function poll() {
  if (inflight || document.hidden) return;
  inflight = true;
  try {
    const r = await window.api('GET', '/api/health');
    health.value = (r && Array.isArray(r.alerts)) ? r : { status: 'ok', alerts: [] };
  } catch (_) {
    // network blip → leave the last known state up rather than flapping the badge off
  } finally { inflight = false; }
}
document.addEventListener('visibilitychange', () => { if (!document.hidden) poll(); });
// The hub PUSHES health over the page WebSocket (server: `_ws_health!` on each watchdog scan + on
// connect), so there's no interval poll — no constant GET /api/health in the network tab. We keep one
// initial `poll()` for the very first paint (before the socket is up) and the visibility one-shot above.
function start() {
  poll();
  window.onSlateHealth = (payload) => {
    health.value = (payload && Array.isArray(payload.alerts)) ? payload : { status: 'ok', alerts: [] };
  };
}
start();
