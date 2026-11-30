// ── Consent-gated region introduction (PEER_TUNNEL_PLAN §5.1) ────────────────────────────────────────
// When a region is added to this notebook (via the region picker OR an MCP `region_on`/tag) and it forms a
// cross-host pair that isn't meshed yet, the hub pushes a `mesh-consent:` SSE frame (panels.js →
// window.onMeshConsent); a tab that loaded AFTER the push picks the same payload up from GET
// /api/<nb>/mesh-consent below. We surface a popup that spells out EXACTLY what arming installs and where;
// only on the user's grant does POST /api/<nb>/mesh-introduce touch any ~/.ssh file. Declining routes
// cross-region transfers through the hub relay instead — correctness never needs the mesh, it's a speed path.
//
// Preact/ESM island (imported by app.js), same shape as health.js: an imperative SSE/fetch handler assigns
// a signal and the component follows. Uses window.api (core.js — already scopes to this notebook) and
// window.toast; repaints the DAG overlay via window._dagFetchRoutes after a successful arm.
import { html, render } from 'htm/preact';
import { signal, effect } from '@preact/signals';

const consent = signal(null);      // mesh_consent_status payload while the popup is up, else null
const busy = signal(false);        // true while arming (POST mesh-introduce in flight)
const buildStatus = signal('');    // live "i/n" keygen/grant progress pushed over SSE while arming

// ── styles (injected once so notebook.css stays untouched — same pattern as health.js) ──────────────────
const style = document.createElement('style');
style.textContent = `
  .meshbg{position:fixed;inset:0;z-index:140;display:flex;align-items:center;justify-content:center;
    background:rgba(6,8,14,.6);backdrop-filter:blur(2px);}
  .meshcard{width:min(560px,92vw);max-height:88vh;overflow:auto;background:var(--bg2);border:1px solid var(--border);
    border-radius:14px;box-shadow:0 18px 54px rgba(0,0,0,.55);padding:18px 20px;color:var(--text);}
  .meshcard h3{margin:0 0 4px;font-size:1.02rem;color:var(--hi);display:flex;align-items:center;gap:8px;}
  .meshcard h3 .meshicon{color:var(--info);}
  .meshcard .meshp{font-size:.82rem;line-height:1.45;color:var(--text);margin:6px 0 10px;}
  .meshcard .meshsec{font-size:.66rem;text-transform:uppercase;letter-spacing:.05em;color:var(--text2);margin:12px 0 4px;}
  .meshpairs{list-style:none;margin:0;padding:0;display:flex;flex-direction:column;gap:5px;}
  .meshpairs li{background:var(--bg3);border:1px solid var(--border2);border-radius:8px;padding:7px 10px;font-size:.86rem;}
  .meshpairs b{color:var(--hi);font-weight:600;}
  .meshhost{color:var(--text2);font-size:.74rem;font-family:Menlo,monospace;}
  .meshamp{color:var(--info);margin:0 6px;}
  .meshinstalls{margin:0;padding-left:18px;display:flex;flex-direction:column;gap:3px;font-size:.8rem;line-height:1.4;color:var(--text);}
  .meshinstalls b{color:var(--hi);font-weight:600;}
  .meshwarn{margin:10px 0 0;font-size:.78rem;color:var(--warn);background:color-mix(in srgb, var(--warn) 10%, transparent);
    border:1px solid color-mix(in srgb, var(--warn) 28%, transparent);border-radius:8px;padding:7px 10px;}
  .meshdim{font-size:.76rem;color:var(--dim);line-height:1.4;margin:12px 0 0;}
  .meshbuild{display:flex;align-items:center;gap:8px;margin-top:14px;font-size:.8rem;color:var(--text);
    font-family:Menlo,ui-monospace,monospace;background:color-mix(in srgb, var(--accent) 10%, transparent);border:1px solid color-mix(in srgb, var(--accent) 30%, transparent);
    border-radius:8px;padding:7px 10px;}
  .meshacts{display:flex;justify-content:flex-end;gap:9px;margin-top:16px;}
  .meshbtn{font-size:.82rem;padding:7px 15px;border-radius:9px;cursor:pointer;border:1px solid var(--border);
    background:var(--bg3);color:var(--text);}
  .meshbtn:hover{background:var(--border2);}
  .meshbtn.primary{background:var(--accent);border-color:var(--accent);color:#fff;font-weight:600;}
  .meshbtn.primary:hover{background:color-mix(in srgb, var(--accent) 85%, var(--strong));}
  .meshbtn[disabled]{opacity:.55;cursor:default;}
  .meshspin{display:inline-block;width:12px;height:12px;border:2px solid rgba(255,255,255,.4);
    border-top-color:#fff;border-radius:50%;animation:meshspin .7s linear infinite;vertical-align:-2px;margin-right:6px;}
  @keyframes meshspin{to{transform:rotate(360deg);}}`;
document.head.appendChild(style);

// Ordered source→puller pairs → unordered "A ↔ B" rows, one per host-pair.
function pairRows(pairs) {
  const seen = new Set(), rows = [];
  for (const p of (pairs || [])) {
    const key = [p.source, p.puller].sort().join(' ');
    if (seen.has(key)) continue; seen.add(key);
    rows.push(p);
  }
  return rows;
}

async function arm() {
  if (busy.value) return;
  busy.value = true;
  buildStatus.value = 'starting key exchange…';
  try {
    const r = await window.api('POST', '/api/mesh-introduce', {});
    if (r && r.ok) {
      window.toast && window.toast(`Regions connected — ${r.installed || 0} grant${r.installed === 1 ? '' : 's'} installed`, 4500, 'ok');
      consent.value = null;
      try { window._dagFetchRoutes && window._dagFetchRoutes(); } catch (_) {}   // repaint the overlay verdicts
    } else {
      window.toast && window.toast('Could not connect the regions: ' + ((r && r.error) || 'unknown error'), 7000, 'err');
    }
  } catch (_) {
    window.toast && window.toast('Could not reach the hub to connect the regions.', 6000, 'err');
  } finally { busy.value = false; buildStatus.value = ''; }
}

async function dismiss() {
  const c = consent.value; consent.value = null;
  if (c) { try { await window.api('POST', '/api/mesh-dismiss', {}); } catch (_) {} }
}

function MeshConsent() {
  const c = consent.value;
  if (!c || c.connected || !(c.pairs && c.pairs.length)) return null;
  const rows = pairRows(c.pairs), unreachable = (c.unreachable || []).filter(Boolean);
  const b = busy.value;
  // Backdrop click / Escape = "decide later" (no dismiss persisted; re-offers on reload). The buttons act.
  const onBg = e => { if (e.target === e.currentTarget && !b) consent.value = null; };
  return html`<div class="meshbg" onClick=${onBg}>
    <div class="meshcard" role="dialog" aria-modal="true">
      <h3><span class="meshicon">⇄</span> Connect these regions for direct transfer?</h3>
      <p class="meshp">They run on different hosts. To move boundary values worker‑to‑worker over an
        SSH‑bridged link — instead of relaying every byte through this hub — Slate needs to exchange keys between them:</p>
      <ul class="meshpairs">${rows.map(p => html`<li>
        <b>${p.source}</b> <span class="meshhost">${p.source_host}</span>
        <span class="meshamp">↔</span>
        <b>${p.puller}</b> <span class="meshhost">${p.puller_host}</span></li>`)}</ul>
      <div class="meshsec">What this installs</div>
      <ul class="meshinstalls">
        <li>an <b>ed25519 key</b> on each host — the private half is generated on‑host and never leaves it</li>
        <li>a locked‑down <b>grant</b> on the source authorizing a forward to <b>only</b> its blob port — no shell, no other ports</li>
        <li>a <b>host‑key pin</b> so the bridge never trusts a host on first sight</li>
      </ul>
      ${unreachable.length ? html`<div class="meshwarn"><svg class="ic"><use href="#i-alert"/></svg> currently unreachable over SSH: ${unreachable.join(', ')} — arming will fail until it's back.</div>` : null}
      <p class="meshdim">Decline and transfers still work — they route through the hub relay, just slower. You can
        connect later from the DAG's <b>⇄ peer routing plan</b>.</p>
      ${b ? html`<div class="meshbuild"><span class="meshspin"></span>${buildStatus.value || 'connecting…'}</div>` : null}
      <div class="meshacts">
        <button class="meshbtn" disabled=${b} onClick=${dismiss}>Not now</button>
        <button class="meshbtn primary" disabled=${b} onClick=${arm}>${b ? 'Connecting…' : 'Connect & exchange keys'}</button>
      </div>
    </div></div>`;
}

// Mount into a body-appended host (no notebook.html change needed for the overlay node).
const host = document.createElement('div');
host.id = 'meshconsentbg';
document.body.appendChild(host);
render(html`<${MeshConsent} />`, host);

// Escape closes (decide later) — only while the popup is up and not mid-arm.
document.addEventListener('keydown', e => {
  if (e.key === 'Escape' && consent.value && !busy.value) { e.stopPropagation(); consent.value = null; }
}, true);

// Live push from the hub (panels.js SSE dispatch).
window.onMeshConsent = status => { consent.value = status; };

// Live per-pair keygen/grant progress while arming (panels.js SSE dispatch) — drives the popup status line so
// the slowest step (SSH key exchange + scoped grants across every host-pair) shows which pair + how far along.
window.onMeshBuild = m => {
  if (!m || !m.phase) return;
  buildStatus.value = m.phase === 'run' ? `exchanging keys · ${m.src} → ${m.puller}  (${m.i}/${m.n})`
                    : m.phase === 'complete' ? 'finishing up…' : buildStatus.value;
};

// A tab that loaded AFTER the hub raised a pending consent (missed the live SSE) still shows it.
// Not on an app: the peer mesh is an authoring facility, the route is refused there, and a reader
// would just get a 403 in the console 800ms after every load.
setTimeout(async () => {
  if (typeof SLATE_IS_APP !== 'undefined' && SLATE_IS_APP) return;
  try {
    const d = await window.api('GET', '/api/mesh-consent');
    if (d && d.pending) consent.value = d;
  } catch (_) {}
}, 800);
