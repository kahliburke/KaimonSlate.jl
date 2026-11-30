// Remotes MODAL SHELL — Preact island for #remotesbg (the home-page "Remotes" manager). Owns the
// whole modal: host input + transport/ports, the "Test & prime" SSH preflight (an SSE stream of steps),
// the known-remotes list, the data-transfer settings, and — when a host is focused — the region focus
// view (the exported `Focus` component from remotes-focus.js). Coordinates with the activity monitor +
// focus view purely through shared signals (stores.js); the host store lives in hoststore.js. This
// retires the old inline vanilla shell and every window.__slate*/slate* remotes bridge.
//
// It also mounts the two run-on pickers (open-notebook bar + import dialog) and kicks the initial
// ssh-hosts load, since those pickers share the same host store — the whole remotes/run-on surface is
// owned here.
import { html, render } from 'htm/preact';
import { signal } from '@preact/signals';
import { useEffect } from 'preact/hooks';
import { modalOpen, focusHost, editRegion, regions, loadRegions } from './stores.js';
import { RunOnPicker, loadRunon, rememberRemote, forgetHost, setDefaultHost, allHosts, visibleHosts,
         hiddenHosts, hideHost, unhideHost, sshHosts, sshGlobal } from './hoststore.js';
import { Focus } from './remotes-focus.js';
import { Clusters, loadClusters, clusters, closeClusterForm } from './clusters.js';

// ── host-setup form state ──────────────────────────────────────────────────────────────
const host = signal('');           // #rthost value
const tr = signal('tunnel');       // transport radio
const port = signal('');           // :direct main port (blank = auto)
const stream = signal('');         // :direct stream port
// Preflight stream state: { note, rows:[{name,status,ms,detail}], verdict:{ok,text}|null, err }.
const steps = signal(null);
const tab = signal('hosts');        // which pane the modal is showing (see TABS)
const showHidden = signal(false);   // reveal hidden hosts so one can be put back
let _es = null;                     // live preflight EventSource (closed on retest / modal close)

// ── data-transfer settings ──────────────────────────────────────────────────────────────
const xfer = signal(null);         // /api/transfer-settings payload (values + effective placeholders)
function loadXfer() { fetch('/api/transfer-settings').then(r => r.json()).then(d => xfer.value = d).catch(() => {}); }
// Commit all three knobs together, read from the live inputs (like the vanilla shell) so a fast edit to
// one never reverts another from a stale echo. confirm_s='' → -1 (previews off is a real 0, blank = default).
function commitXfer() {
  const c = document.getElementById('rtxchunk'), k = document.getElementById('rtxcarry'), f = document.getElementById('rtxconfirm');
  if (!c || !k || !f) return;
  fetch('/api/transfer-settings', { method: 'POST', headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ chunk_mb: c.value || 0, carry_max_s: k.value || 0, confirm_s: f.value === '' ? -1 : f.value }) })
    .then(r => r.json()).then(d => xfer.value = d).catch(() => {});
}

// ── preflight (SSE) ────────────────────────────────────────────────────────────────────
// "host[,transport[,port,stream]]" — ports only for :direct, blank = auto. Remembered on success.
function spec() { if (tr.value !== 'direct') return host.value; const p = (port.value || '').trim(), s = (stream.value || '').trim(); return p ? host.value + ',direct,' + p + (s ? ',' + s : '') : host.value + ',direct'; }
function closeES() { if (_es) { try { _es.close(); } catch (_) {} _es = null; } }
function runTest() {
  const h = (host.value || '').trim();
  if (!h) { steps.value = { note: null, rows: [], verdict: null, err: null, empty: 'Enter a host to test.' }; return; }
  const t = tr.value;
  closeES();
  steps.value = { note: 'Testing ' + h + ' (' + t + ')… a first-time host provisions Julia deps and can take a few minutes.', rows: [], verdict: null, err: null };
  const es = new EventSource('/api/preflight-stream?host=' + encodeURIComponent(h) + '&transport=' + encodeURIComponent(t));
  _es = es;
  es.addEventListener('step', e => {
    let s; try { s = JSON.parse(e.data); } catch (_) { return; }
    const rows = steps.value.rows.slice(), i = rows.findIndex(r => r.name === s.name);
    if (i >= 0) rows[i] = s; else rows.push(s);
    steps.value = { ...steps.value, rows };
  });
  es.addEventListener('done', e => {
    let d = {}; try { d = JSON.parse(e.data); } catch (_) {}
    closeES();
    steps.value = { ...steps.value, note: null, verdict: { ok: !!d.ok, text: d.ok ? 'All checks passed — host is primed and ready.' : 'Some checks failed — see above.' } };
    if (d.ok) rememberRemote(spec());   // the picker + host list follow the knownRemotes signal automatically
  });
  es.addEventListener('failed', e => { closeES(); steps.value = { ...steps.value, note: null, err: e.data }; });
}

// ── components ──────────────────────────────────────────────────────────────────────────
function TestSteps() {
  const s = steps.value;
  if (!s) return null;
  if (s.empty) return html`<div class="pddim">${s.empty}</div>`;
  const mark = st => st === 'run' ? html`<span class="hydspin"></span>` : st === 'ok' ? '✓' : st === 'skip' ? '–' : '✗';
  return html`
    ${s.note ? html`<div class="rtnote"><span class="hydspin"></span> ${s.note}</div>` : null}
    ${s.verdict ? html`<div class=${'rtverdict ' + (s.verdict.ok ? 'ok' : 'fail')}>${s.verdict.ok ? html`<svg class="ic"><use href="#i-circle-check"/></svg>` : html`<svg class="ic"><use href="#i-circle-x"/></svg>`} ${s.verdict.text}</div>` : null}
    <div>${s.rows.map(r => html`<div class=${'rtstep ' + (r.status === 'run' ? 'run' : r.status)}>
      <span class="rtmark">${mark(r.status)}</span> <b>${r.name}</b> <span class="rtms">${r.status === 'run' ? '…' : window.slateDuration(r.ms)}</span>
      ${r.detail ? html`<div class="rtdetail">${r.detail}</div>` : null}</div>`)}</div>
    ${s.err ? html`<div class="rtnote err">${s.err}</div>` : null}`;
}

// The list has TWO sources: `~/.ssh/config`, which is nearly every row, and a host you typed into the
// box above and tested. Only the second is marked, because a label on every row says nothing. The
// source also decides what ✕ does: a remembered host is forgotten, a config host is only hidden.
function KnownHosts() {
  const all = allHosts.value, glob = sshGlobal.value, ssh = sshHosts.value, regs = regions.value, cls = clusters.value;
  if (!all.length) return html`<div class="rthosts"><div class="pddim" style="margin-top:6px">No remotes yet — test one above to add it.</div></div>`;
  const nreg = h => regs.filter(r => r.host === h).length;
  const ncl = h => cls.filter(c => c.host === h).length;   // batch targets submitting through this host
  const hid = hiddenHosts.value, shown = showHidden.value ? all : visibleHosts.value;
  const nhid = all.length - visibleHosts.value.length;
  return html`<div class="rthosts"><div class="rthhead">Known remotes</div>
    ${shown.map(h => {
      const isDef = h === glob, remembered = ssh.indexOf(h) < 0, n = nreg(h), nc = ncl(h);
      const isHidden = hid.indexOf(h) >= 0;
      return html`<div class=${'rthrow' + (isDef ? ' isdef' : '') + (isHidden ? ' ishidden' : '')}>
        <span class="rthname" role="button" title="use this remote" onClick=${() => host.value = h}>${isDef ? html`<svg class="ic"><use href="#i-star"/></svg>` : html`<svg class="ic"><use href="#i-server"/></svg>`} ${h}${isDef ? html` <em>(default)</em>` : null}${n ? html` <em>· ${n} region${n > 1 ? 's' : ''}</em>` : null}${nc ? html` <em>· ${nc} ⎈</em>` : null}</span>
        ${remembered ? html`<span class="rthsrc mem" title="Tested here; not in ~/.ssh/config">added here</span>` : null}
        <span class="rthbtns">
          <button class="rthexp" title="Regions and live workers" onClick=${() => { editRegion.value = null; focusHost.value = h; }}>Regions ›</button>
          ${/* Gold belongs to the ONE default. The button on every other row is an offer, and making
                it the same gold as the default's marker left no way to tell which host was the default. */ null}
          ${isDef
            ? html`<button class="rthexp" title="New notebooks run locally" onClick=${() => setDefaultHost('')}>Unset default</button>`
            : html`<button class="rthexp" title="Default for new notebooks" onClick=${() => setDefaultHost(h)}><svg class="ic"><use href="#i-star"/></svg> Set default</button>`}
          ${isHidden
            ? html`<button class="rthexp" title="Show in list" onClick=${() => unhideHost(h)}>↩ Unhide</button>`
            : isDef ? null
            : html`<button class="rthforget" title=${remembered ? 'Forget' : 'Hide from list'}
                onClick=${() => remembered ? forgetHost(h) : hideHost(h)}>✕</button>`}
        </span></div>`;
    })}
    ${nhid ? html`<div class="rthfoot"><button class="rthlink" onClick=${() => showHidden.value = !showHidden.value}>${showHidden.value ? 'Hide hidden' : 'Show hidden (' + nhid + ')'}</button></div>` : null}
    </div>`;
}

function Modal() {
  const open = modalOpen.value, focused = !!focusHost.value;
  const close = () => { modalOpen.value = false; focusHost.value = ''; editRegion.value = null; steps.value = null; };
  // Manage the backdrop's .show class + Esc / click-outside on the #remotesbg container, and load the
  // registry / xfer / ssh hosts when the modal opens (works for both entry points — topbar + activity).
  useEffect(() => {
    const bg = document.getElementById('remotesbg');
    if (!bg) return;
    bg.classList.toggle('show', open);
    if (!open) { closeES(); return; }
    loadRegions(); loadXfer(); loadRunon(); loadClusters();
    if (!focusHost.value && tab.value === 'hosts') { const hi = document.getElementById('rthost'); hi && hi.focus(); }
    const onKey = e => {
      if (e.key !== 'Escape') return;   // the worker-detail popup (activity.js) handles its own Esc first (capture-phase)
      if (focusHost.value) { e.stopPropagation(); focusHost.value = ''; editRegion.value = null; }
      else close();
    };
    const onDown = e => { if (e.target === bg) close(); };
    document.addEventListener('keydown', onKey);
    bg.addEventListener('mousedown', onDown);
    return () => { document.removeEventListener('keydown', onKey); bg.removeEventListener('mousedown', onDown); };
  }, [open]);

  const t = tab.value;
  // A fixed header over a scrolling body: the tabs and ✕ stay put however long a tab's content runs.
  return html`<div class=${'modal remotesmodal' + (focused ? ' focusmode' : t === 'clusters' ? ' widemode' : '')}>
    <div class="rthead">
      <div class="slate-tabs">
        ${TABS.map(([k, label, title]) => html`<button class=${t === k ? 'on' : ''} title=${title}
          onClick=${() => tab.value = k}>${label}${k === 'clusters' && clusters.value.length ? html`<span class="n">${clusters.value.length}</span>` : null}</button>`)}
      </div>
      <button class="modalx" title="Close (Esc)" onClick=${close}>✕</button>
    </div>
    <div class="rtbody">
      ${t === 'hosts' ? html`<${HostsTab}/>` : t === 'clusters' ? html`<${Clusters}/>` : html`<${TransferTab}/>`}
      <div class="rtfocus"><${Focus}/></div>
    </div>
  </div>`;
}

// The three things this modal is actually for. They were one scrolling column, which put a host
// you are setting up, a cluster's queue defaults, and a global transfer knob in one field of view —
// none of which have anything to do with each other.
const TABS = [
  ['hosts',    html`<svg class="ic"><use href="#i-server"/></svg> Hosts`, 'machines you can run a notebook or a region on'],
  ['clusters', '⎈ Machines',  'where regions run and job cells submit'],
  ['transfer', '⇄ Transfer',  'how data moves between this machine and a worker'],
];

function HostsTab() {
  return html`<div>
    <div class="msg"><strong>Remote hosts</strong><span style="display:block;margin-top:3px;font-size:.78rem;color:var(--dim);font-weight:400">Machines to run notebooks on. Any SSH host you can reach; password and 2FA are asked for once.</span></div>
    <div class="imrow"><label>Host</label><input id="rthost" spellcheck="false" autocomplete="off" placeholder="ssh_host (or user@host)"
      value=${host.value} onInput=${e => host.value = e.target.value} onKeyDown=${e => { if (e.key === 'Enter') { e.preventDefault(); runTest(); } }}/></div>
    <div class="imrow"><label>Transport</label>
      <span class="rttr">
        <label><input type="radio" name="rttr" value="tunnel" checked=${tr.value === 'tunnel'} onChange=${() => tr.value = 'tunnel'}/> SSH tunnel</label>
        <label><input type="radio" name="rttr" value="direct" checked=${tr.value === 'direct'} onChange=${() => tr.value = 'direct'}/> Direct · CURVE</label></span></div>
    ${tr.value === 'direct' ? html`<div class="imrow"><label>Ports</label>
      <span class="rttr"><input class="rtportin" type="number" min="1024" max="65535" placeholder="main" title="remote main/REP port — blank = auto (9100+)" value=${port.value} onInput=${e => port.value = e.target.value}/>
      <input class="rtportin" type="number" min="1024" max="65535" placeholder="stream" title="remote stream/PUB port — blank = main+1" value=${stream.value} onInput=${e => stream.value = e.target.value}/>
      <span class="pddim">blank = auto</span></span></div>` : null}
    <div class="rtactions"><button class="primary" onClick=${runTest}><svg class="ic"><use href="#i-activity"/></svg> Test & prime</button></div>
    <div class="rtsteps"><${TestSteps}/></div>
    <${KnownHosts}/>
  </div>`;
}

function TransferTab() {
  const x = xfer.value || {};
  return html`<div>
    <div class="msg"><strong>Data transfer</strong><span style="display:block;margin-top:3px;font-size:.78rem;color:var(--dim);font-weight:400">How values move between this machine and a worker. Applies to every notebook.</span></div>
    <div class="imrow"><label title="MB sent per round-trip when cached results move to a remote worker. Transfers ride their own channel, so this never delays cell results — it sets the round-trip granularity: smaller chunks bound per-chunk timeouts and let an abort land sooner on a slow uplink; bigger ones move data faster on a good link. Blank = default.">Transfer chunk size</label>
      <span class="rttr"><input id="rtxchunk" class="rtportin" type="number" min="0.1" step="0.5" placeholder=${x.effective_chunk_mb} value=${x.chunk_mb > 0 ? x.chunk_mb : ''} onChange=${commitXfer}/> <span class="pddim">MB / round-trip</span></span></div>
    <div class="imrow"><label title="When a notebook attaches to a remote worker, cached results are carried over only when moving them beats recomputing them — and never if one entry would take longer than this to transfer (the cell just recomputes remotely). The sync_memo tool always pushes everything. Blank = default.">Carry time budget</label>
      <span class="rttr"><input id="rtxcarry" class="rtportin" type="number" min="1" step="5" placeholder=${x.effective_carry_max_s} value=${x.carry_max_s > 0 ? x.carry_max_s : ''} onChange=${commitXfer}/> <span class="pddim">s / entry on attach</span></span></div>
    <div class="imrow"><label title="A cell needing a value from the other side of a region boundary pauses with a preview (exact size + estimated time) when the transfer would take longer than this; running the cell again proceeds. 0 disables previews. Blank = default.">Confirm transfers over</label>
      <span class="rttr"><input id="rtxconfirm" class="rtportin" type="number" min="0" step="5" placeholder=${x.effective_confirm_s} value=${x.confirm_s >= 0 ? x.confirm_s : ''} onChange=${commitXfer}/> <span class="pddim">s (0 = never ask)</span></span></div>
  </div>`;
}

// ── mount + init ────────────────────────────────────────────────────────────────────────
const bg = document.getElementById('remotesbg');
if (bg) render(html`<${Modal}/>`, bg);

// Run-on pickers (open-notebook bar + import dialog) — same host store, mounted here.
const om = document.getElementById('openrunon-mount'); if (om) render(html`<${RunOnPicker} id="openrunon"/>`, om);
const im = document.getElementById('imrunon-mount'); if (im) render(html`<${RunOnPicker} id="imrunon"/>`, im);

loadRunon();   // populate the pickers on page load (independent of the modal being opened)

// Open on the topbar button (data loads in Modal's open-effect). Resets the setup form to a clean list view.
function openRemotes(which = 'hosts') {
  focusHost.value = ''; editRegion.value = null; steps.value = null;
  port.value = ''; stream.value = ''; host.value = '';
  closeClusterForm();
  tab.value = which;
  modalOpen.value = true;
}
const btn = document.getElementById('remotesbtn');
if (btn) btn.onclick = () => openRemotes();

// `/#remotes` (and `/#clusters`) open straight into the manager on that tab, so a notebook's ☰ menu
// can send you to the compute target a job cell names — configured with the machines, not in the
// notebook — and land on it rather than on a page to hunt through.
if (location.hash === '#remotes') openRemotes();
else if (location.hash === '#clusters') openRemotes('clusters');
