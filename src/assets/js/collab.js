// Writing a notebook together (see collab.jl). The browsers of the people editing a notebook meet in
// its room at a knowledge base: a WebSocket there carries their WebRTC handshake, and relays the
// notebook's updates between browsers that cannot connect directly. Each browser keeps the shared
// document (Yjs) in step with its own hub: the cells, their order, kinds and tags, and their text,
// typed into live in the editors of those who have a cell open. A commit (Shift-Enter, or a run) is
// committed on the others' hubs: a markdown cell is rendered there, any other saved without running.
// Nothing the others write runs on this machine until someone here runs it.
//
// Modes: `auto` connects directly and relays for a peer it cannot reach; `direct` never relays the
// document; `relay` never connects directly. The panel shows, for each peer, how it is reached.
(function () {
  'use strict';
  const ICE = [{ urls: 'stun:stun.cloudflare.com:3478' }, { urls: 'stun:stun.l.google.com:19302' }];
  const COLORS = ['#e06c75', '#61afef', '#98c379', '#e5c07b', '#c678dd', '#56b6c2', '#d19a66', '#f78fd2'];
  const MSG_SYNC = 0, MSG_AWARENESS = 1;
  const RELAY_AFTER_MS = 5000;           // how long a direct connection gets before the relay carries a peer
  const saved = () => { try { return JSON.parse(localStorage.getItem('slateCollab') || '{}'); } catch (_) { return {}; } };
  let S = null;                          // the session while in a room
  // Which room this tab is in, kept for the tab alone (sessionStorage), so a reload rejoins it.
  const inRoomKey = () => 'slateCollab:in:' + (typeof NB_ID !== 'undefined' ? NB_ID : location.pathname);
  // The panel and the marks on cells, in the theme's own colours.
  const style = document.createElement('style');
  style.textContent = `
#collabpanel{position:fixed;right:16px;top:56px;z-index:900;width:370px;max-height:calc(100vh - 80px);overflow:auto;
  background:var(--bg2,#141828);color:var(--text,#d4d8e8);border:1px solid var(--border,#2a2e40);border-radius:10px;
  box-shadow:0 14px 40px rgba(0,0,0,.45);font:13px/1.45 system-ui,-apple-system,"Segoe UI",sans-serif}
#collabpanel .cw-head{display:flex;align-items:center;gap:8px;padding:10px 12px;border-bottom:1px solid var(--border,#2a2e40)}
#collabpanel .cw-title{flex:1;font-weight:600;color:var(--strong,#fff)}
#collabpanel .cw-x{background:none;border:0;color:var(--dim,#6a7090);cursor:pointer;font-size:14px;padding:1px 5px;border-radius:5px}
#collabpanel .cw-x:hover{color:var(--text,#d4d8e8);background:var(--bg3,#1a1e2e)}
#collabpanel .cw-body{display:flex;flex-direction:column;gap:11px;padding:11px 12px 12px}
#collabpanel .cw-field{display:flex;flex-direction:column;gap:3px}
#collabpanel .cw-label{color:var(--dim,#6a7090);font-size:10.5px;text-transform:uppercase;letter-spacing:.05em}
#collabpanel .cw-in{box-sizing:border-box;width:100%;padding:5px 8px;font:inherit;color:var(--text,#d4d8e8);
  background:var(--bg,#0d1120);border:1px solid var(--border,#2a2e40);border-radius:6px}
#collabpanel .cw-in:focus{outline:none;border-color:var(--accent,#569cd6)}
#collabpanel .cw-actions{display:flex;gap:8px;justify-content:flex-end}
:is(#collabpanel,#cw-grantmenu,#setkbs,#cw-asks) .cw-btn{padding:5px 14px;font:inherit;color:var(--text,#d4d8e8);background:var(--bg3,#1a1e2e);
  border:1px solid var(--border,#2a2e40);border-radius:7px;cursor:pointer}
:is(#collabpanel,#cw-grantmenu,#setkbs,#cw-asks) .cw-btn:hover{border-color:var(--dim,#6a7090)}
:is(#collabpanel,#cw-grantmenu,#setkbs,#cw-asks) .cw-btn.go{color:var(--strong,#fff);border-color:var(--accent,#569cd6);
  background:color-mix(in srgb,var(--accent,#569cd6) 22%,transparent)}
:is(#collabpanel,#cw-grantmenu,#setkbs,#cw-asks) .cw-btn.go:hover{background:color-mix(in srgb,var(--accent,#569cd6) 34%,transparent)}
:is(#collabpanel,#cw-grantmenu,#setkbs,#cw-asks) .cw-btn.leave:hover{color:var(--red,#e57575);border-color:var(--red,#e57575)}
#collabpanel .cw-msg{padding:6px 9px;border-left:3px solid var(--accent,#569cd6);border-radius:4px;
  background:color-mix(in srgb,var(--accent,#569cd6) 10%,transparent)}
#collabpanel .cw-msg.warn{border-left-color:var(--gold,#ffd700);background:color-mix(in srgb,var(--gold,#ffd700) 10%,transparent)}
#collabpanel .cw-room{font:11.5px/1.35 Menlo,Consolas,monospace;color:var(--dim,#6a7090);word-break:break-all}
#collabpanel .cw-stats,#collabpanel .cw-people{display:flex;flex-wrap:wrap;gap:6px}
#collabpanel .cw-chip{display:inline-flex;align-items:center;gap:5px;padding:1px 8px;font-size:11.5px;color:var(--dim,#6a7090);
  background:var(--bg3,#1a1e2e);border:1px solid var(--border,#2a2e40);border-radius:10px}
#collabpanel .cw-chip b{font-weight:600;color:var(--text,#d4d8e8)}
#collabpanel .cw-chip.warn{color:var(--gold,#ffd700);border-color:color-mix(in srgb,var(--gold,#ffd700) 45%,transparent)}
#collabpanel .cw-dot{flex:0 0 auto;width:7px;height:7px;border-radius:50%;background:var(--dim,#6a7090)}
#collabpanel .cw-dot.ok{background:var(--green,#56d364)} #collabpanel .cw-dot.wait{background:var(--gold,#ffd700)}
#collabpanel .cw-dot.bad{background:var(--red,#e57575)}
#collabpanel .cw-person{display:inline-flex;align-items:center;gap:6px;padding:2px 9px 2px 3px;font-size:12px;
  background:var(--bg3,#1a1e2e);border-radius:12px}
#collabpanel .cw-person i{display:grid;place-items:center;width:18px;height:18px;border-radius:50%;background:var(--c);
  color:#111;font:700 10px/1 system-ui,sans-serif}
#collabpanel .cw-person small{color:var(--dim,#6a7090)}
#collabpanel .cw-swatches{display:flex;gap:6px}
#collabpanel .cw-swatches button{width:18px;height:18px;padding:0;border-radius:50%;border:0;background:var(--c);cursor:pointer}
#collabpanel .cw-swatches button.on{outline:2px solid var(--text,#d4d8e8);outline-offset:2px}
#collabpanel .cw-peers{width:100%;border-collapse:collapse;font-size:12px}
#collabpanel .cw-peers th{padding:0 4px 4px;text-align:left;font-weight:500;font-size:10.5px;color:var(--dim,#6a7090);
  text-transform:uppercase;letter-spacing:.05em;border-bottom:1px solid var(--border,#2a2e40)}
#collabpanel .cw-peers td{padding:5px 4px;white-space:nowrap;border-bottom:1px solid color-mix(in srgb,var(--border,#2a2e40) 50%,transparent)}
#collabpanel .cw-peers td:first-child{max-width:120px;overflow:hidden;text-overflow:ellipsis}
#collabpanel .cw-peers .n{text-align:right;font-variant-numeric:tabular-nums;color:var(--dim,#6a7090)}
#collabpanel .cw-peers .none{text-align:center;color:var(--dim,#6a7090);padding:9px}
#collabpanel .cw-how{display:inline-flex;align-items:center;gap:6px}
#collabpanel .cw-how small{color:var(--dim,#6a7090)}
.collab-who{display:inline-flex;gap:4px;margin-left:8px;vertical-align:middle}
.collab-who .cw-tag{padding:0 7px;font-size:10.5px;white-space:nowrap;color:var(--c);border-radius:9px;
  border:1px solid color-mix(in srgb,var(--c) 55%,transparent);background:color-mix(in srgb,var(--c) 12%,transparent)}
.collab-who .cw-tag.unshared{--c:var(--dim,#6a7090);border-style:dashed}
.collab-who .cw-tag.cw-by{--c:var(--dim,#6a7090);border-color:transparent} .cell:not(:hover) .collab-who .cw-by{display:none}
.cw-waiting{max-width:900px;margin:14px auto;padding:10px 14px;border:1px dashed var(--dim,#6a7090);border-radius:8px;color:var(--dim,#6a7090);font-size:13px}
#cowrite-status{display:inline-flex;align-items:center;gap:0;padding-right:8px}
#cowrite-status .cw-dot{width:7px;height:7px;margin-right:7px;border-radius:50%;background:var(--dim,#6a7090)}
#cowrite-status .cw-dot.ok{background:var(--green,#56d364)} #cowrite-status .cw-dot.wait{background:var(--gold,#ffd700)}
#cowrite-status .cw-dot.bad{background:var(--red,#e57575)}
#cowrite-status i{display:grid;place-items:center;width:20px;height:20px;margin-left:-4px;border-radius:50%;background:var(--c);
  color:#111;font:700 10.5px/1 system-ui,sans-serif;font-style:normal;box-shadow:0 0 0 2px var(--bg,#0d1120)}
#cowrite-status i:first-of-type{margin-left:0}
#cowrite-status i.me{outline:1px solid color-mix(in srgb,var(--text,#d4d8e8) 50%,transparent);outline-offset:1px}
.collab-compute{display:inline-flex;gap:4px;margin-left:8px;vertical-align:middle}
.collab-compute .cw-tag{padding:0 7px;font:10.5px/16px system-ui,sans-serif;white-space:nowrap;cursor:pointer;color:var(--c);border-radius:9px;
  border:1px solid color-mix(in srgb,var(--c) 55%,transparent);background:color-mix(in srgb,var(--c) 12%,transparent)}
.collab-compute .cw-where{--c:var(--accent,#7aa2f7)}
.collab-compute .cw-where.away{--c:var(--gold,#ffd700);border-style:dashed}
.collab-compute .cw-where.add{--c:var(--dim,#6a7090)} .cell:not(:hover) .collab-compute .cw-where.add{display:none}
#cw-grantmenu{position:absolute;z-index:1000;min-width:220px;padding:6px;background:var(--bg2,#141826);color:var(--text,#d4d8e8);
  border:1px solid var(--border,#2a2e40);border-radius:8px;box-shadow:0 8px 24px #0008;font:12px system-ui,sans-serif}
#cw-grantmenu .cw-mh{padding:3px 6px 6px;color:var(--dim,#6a7090);font-size:11px}
#cw-grantmenu label{display:flex;align-items:center;gap:7px;padding:4px 6px;border-radius:5px;cursor:pointer}
#cw-grantmenu label:hover{background:var(--bg3,#1a1e2e)} #cw-grantmenu label.off{opacity:.5;cursor:default}
#cw-grantmenu small{color:var(--dim,#6a7090)}
#cw-grantmenu button{margin:6px 6px 2px;font:12px system-ui,sans-serif}
.collab-compute .cw-ask{--c:var(--accent,#569cd6);animation:cw-pulse 1.6s ease-in-out infinite}
@keyframes cw-pulse{50%{background:color-mix(in srgb,var(--c) 30%,transparent)}}
#cw-grantmenu.cw-askmenu{max-width:560px}
#cw-grantmenu .cw-diff{margin:4px 6px;padding:6px 8px;max-height:260px;overflow:auto;background:var(--bg,#0d1120);border-radius:5px;
  font:12px/1.45 var(--mono,ui-monospace,monospace);white-space:pre}
#cw-grantmenu .cw-diff .add{color:var(--green,#56d364)} #cw-grantmenu .cw-diff .del{color:var(--red,#e57575)}
#cw-grantmenu .cw-row{display:flex;gap:6px;justify-content:flex-end}
#collabpanel .cw-card{display:flex;flex-wrap:wrap;gap:6px 12px;font-size:12px}
#collabpanel .cw-card select{font:12px system-ui,sans-serif;background:var(--bg,#0d1120);color:inherit;border:1px solid var(--border,#2a2e40);border-radius:5px;padding:2px 4px}
#cw-asks{position:fixed;right:16px;bottom:64px;z-index:1001;display:flex;flex-direction:column;gap:8px;max-width:min(560px,calc(100vw - 32px))}
.cw-ask-toast{padding:8px;background:var(--bg2,#141826);color:var(--text,#d4d8e8);border:1px solid var(--border,#2a2e40);border-left:3px solid var(--accent,#569cd6);border-radius:8px;
  box-shadow:0 8px 28px rgba(0,0,0,.45);font:12.5px system-ui,sans-serif}
.cw-ask-toast .cw-ask-top{display:flex;align-items:center;gap:6px;padding:0 6px 4px;color:var(--text,#d4d8e8);font-weight:600}
.cw-ask-toast .cw-go{margin-left:auto;background:none;border:0;color:var(--dim,#6a7090);cursor:pointer;font:12px var(--mono,ui-monospace,monospace)}
.cw-ask-toast .cw-go:hover{color:var(--text,#d4d8e8)}
.cw-ask-toast .cw-mh{padding:3px 6px 6px;color:var(--dim,#6a7090);font-size:11.5px}
.cw-ask-toast .cw-diff{margin:4px 6px;padding:6px 8px;max-height:220px;overflow:auto;background:var(--bg,#0d1120);border-radius:5px;
  font:12px/1.45 var(--mono,ui-monospace,monospace);white-space:pre}
.cw-ask-toast .cw-diff .add{color:var(--green,#56d364)} .cw-ask-toast .cw-diff .del{color:var(--red,#e57575)}
.cw-ask-toast .cw-row{display:flex;gap:6px;justify-content:flex-end;padding:2px 4px}
.cw-err{color:var(--red,#e57575)!important}
#cw-grantmenu .cw-mpeople{max-height:180px;overflow:auto;margin-left:18px}#cw-grantmenu .cw-mperson small{margin-left:auto}
#cw-grantmenu.cw-memenu select{font:12px system-ui,sans-serif;color:inherit;background:var(--bg,#0d1120);border:1px solid var(--border,#2a2e40);border-radius:5px;padding:2px 4px}#cw-grantmenu.cw-memenu a{color:var(--accent,#569cd6);text-decoration:none}#cw-grantmenu.cw-memenu a:hover{text-decoration:underline}#cw-grantmenu.cw-memenu .cw-btn{padding:4px 12px}#cw-grantmenu.cw-memenu{min-width:280px;max-width:360px;padding:8px}#cw-grantmenu .cw-mtitle{display:flex;align-items:center;gap:8px;padding:4px 6px 8px;font-weight:600;font-size:13px}#cw-grantmenu .cw-msec{padding:8px 6px 3px;color:var(--dim,#6a7090);font-size:10.5px;text-transform:uppercase;letter-spacing:.05em}#cw-grantmenu .cw-mrow{display:flex;align-items:center;gap:8px;padding:3px 6px}#cw-grantmenu .cw-mrow button{margin:2px 0}#cw-grantmenu .cw-mhost{flex:1;overflow-wrap:anywhere}#cw-grantmenu .cw-mrow select{margin-left:auto;max-width:220px}#cw-grantmenu .cw-mtitle i,#cowrite-status i.anon{display:inline-grid;place-items:center;width:20px;height:20px;border-radius:50%;background:var(--c,#3a3f55);color:#fff;font:600 9.5px system-ui,sans-serif;font-style:normal}#cowrite-status i.anon{background:var(--bg3,#2a2e40);color:var(--dim,#9aa3c0)}
#setkbs{flex-direction:column;align-items:stretch;gap:6px}#setkbs .kbrow{display:flex;align-items:center;gap:10px}#setkbs .kburl{flex:1;overflow-wrap:anywhere}#setkbs .kbadd{display:flex;gap:8px}#setkbs .kbadd input{flex:1}#setkbs .kbmsg:empty{display:none}
.md[data-collab-preview]{outline:1px dashed color-mix(in srgb,var(--gold,#ffd700) 60%,transparent);outline-offset:4px}
#cowrite-chat{display:inline-flex;align-items:center;gap:4px;position:relative}#cowrite-chat.on{color:var(--accent,#569cd6)}
#cowrite-chat b{min-width:15px;height:15px;padding:0 4px;box-sizing:border-box;border-radius:8px;background:var(--accent,#569cd6);color:#fff;font:600 9.5px/15px system-ui,sans-serif;text-align:center}
#cw-chat{position:fixed;right:16px;bottom:16px;z-index:905;width:360px;height:min(480px,calc(100vh - 90px));display:flex;flex-direction:column;
  font:13px/1.4 system-ui,sans-serif;color:var(--text,#d4d8e8);background:var(--bg2,#141826);border:1px solid var(--border,#2a2e40);border-radius:10px;
  box-shadow:0 10px 30px rgba(0,0,0,.45);resize:both;overflow:hidden;min-width:280px;min-height:260px}
#cw-chat .cw-head{display:flex;align-items:center;gap:8px;padding:8px 10px;border-bottom:1px solid var(--border,#2a2e40)}
#cw-chat .cw-title{font-weight:600;color:var(--strong,#fff)}#cw-chat .cw-chat-seg{flex:1;display:flex;justify-content:center}
#cw-chat .cw-chat-seg button b{color:var(--accent,#569cd6);font-weight:600}
#cw-chat .cw-x{background:none;border:0;color:var(--dim,#6a7090);cursor:pointer;font-size:13px;padding:1px 5px;border-radius:5px}
#cw-chat .cw-chat-list{flex:1;overflow-y:auto;display:flex;flex-direction:column;gap:6px;padding:9px 10px}
#cw-chat .cw-chat-empty{margin:auto;color:var(--dim,#6a7090);text-align:center}
#cw-chat .cw-chat-earlier{align-self:center;background:none;border:0;color:var(--accent,#569cd6);cursor:pointer;font:inherit;font-size:12px}
#cw-chat .cw-chat-msg{max-width:90%;align-self:flex-start;padding:4px 9px 5px;border-radius:9px;background:var(--bg3,#1a1e2e);border:1px solid var(--border,#2a2e40)}
#cw-chat .cw-chat-msg.mine{align-self:flex-end;background:color-mix(in srgb,var(--accent,#569cd6) 16%,var(--bg3,#1a1e2e))}
#cw-chat .cw-chat-msg.deleted{opacity:.55;font-style:italic}
#cw-chat .cw-chat-meta{display:flex;align-items:baseline;gap:6px;font-size:11px;color:var(--dim,#6a7090)}#cw-chat .cw-chat-meta b{color:var(--text,#d4d8e8)}
#cw-chat .cw-chat-meta span{margin-left:auto}
#cw-chat .cw-chat-cellref{font:10.5px Menlo,Consolas,monospace;padding:0 5px;border-radius:4px;border:1px solid var(--border,#2a2e40);background:none;color:var(--accent,#569cd6);cursor:pointer}
#cw-chat .cw-chat-del{background:none;border:0;padding:0 2px;color:var(--dim,#6a7090);cursor:pointer;font-size:10.5px}#cw-chat .cw-chat-del:hover{color:var(--red,#e57575)}
#cw-chat .cw-chat-text{white-space:pre-wrap;overflow-wrap:anywhere}
#cw-chat .cw-chat-form{display:flex;flex-direction:column;gap:5px;padding:8px 10px 10px;border-top:1px solid var(--border,#2a2e40)}
#cw-chat textarea.cw-in{box-sizing:border-box;width:100%;resize:none;padding:6px 8px;font:inherit;color:var(--text,#d4d8e8);background:var(--bg,#0d1120);border:1px solid var(--border,#2a2e40);border-radius:6px}
#cw-chat .cw-chat-row{display:flex;align-items:center;gap:8px}#cw-chat .cw-chat-cell{flex:1;font-size:11.5px;color:var(--dim,#6a7090)}
#cw-chat .cw-btn{padding:4px 14px;font:inherit;color:var(--strong,#fff);background:color-mix(in srgb,var(--accent,#569cd6) 22%,transparent);border:1px solid var(--accent,#569cd6);border-radius:6px;cursor:pointer}
.cell.cw-flash{outline:2px solid var(--accent,#569cd6);outline-offset:3px;transition:outline-color 1.4s}
.cell:not(:hover) .collab-compute .cw-discuss{display:none}`;
  document.head.appendChild(style);

  const loadBundle = () => window.SlateY ? Promise.resolve(window.SlateY) : new Promise((ok, no) => {
    const s = document.createElement('script');
    s.src = '/assets/js/collab.bundle.js';
    s.onload = () => ok(window.SlateY);
    s.onerror = () => no(new Error('collab.bundle.js did not load'));
    document.head.appendChild(s);
  });
  const toB64 = u8 => { let s = ''; for (let i = 0; i < u8.length; i += 0x8000) s += String.fromCharCode.apply(null, u8.subarray(i, i + 0x8000)); return btoa(s); };
  const fromB64 = b => Uint8Array.from(atob(b), c => c.charCodeAt(0));
  const esc = s => window.slateEscHtml(s);

  // ── The room: signaling, direct connections and the relay ───────────────────────────────────────
  class Room {
    constructor(SY, { ws, room, doc, awareness, mode, onChange, onEnded, onKnock, onChat, onOpen }) {
      Object.assign(this, { SY, url: ws, room, relayTopic: room + '#relay', doc, awareness, mode, onChange, onEnded, onKnock, onChat, onOpen });
      this.me = Math.random().toString(36).slice(2, 12);
      this.peers = new Map();
      this.removed = new Set();          // pages the knowledge base took out of the room: never met again
      this.closed = false; this.sock = null; this.sockState = 'connecting'; this.retry = 0;
      this._onUpdate = (u, origin) => { if (origin !== this) this.broadcast(this.encUpdate(u)); };
      this._onAware = ({ added, updated, removed }, origin) => {
        if (origin === 'local') this.broadcast(this.encAware(added.concat(updated, removed)));
      };
      this._onAwareChange = ({ added, updated }, origin) => {
        if (origin && origin.clients) for (const c of added.concat(updated)) origin.clients.add(c);
        this.onChange();
      };
      doc.on('update', this._onUpdate);
      awareness.on('update', this._onAware);
      awareness.on('change', this._onAwareChange);
      // Each page says it is here every 20 s; one not heard from for a minute, and not reached directly, has
      // gone without saying so (a closed laptop, a killed tab) and is dropped.
      this.timers = [setInterval(() => this.stats(), 3000), setInterval(() => this.sendSig({ type: 'ping' }), 25000),
                     setInterval(() => { this.publish(this.room, { type: 'here', from: this.me }); this.prune(); }, 20000)];
      this._bye = () => this.publish(this.room, { type: 'bye', from: this.me });
      window.addEventListener('beforeunload', this._bye);
      this.connect();
    }
    connect() {
      if (this.closed) return;
      const sock = this.sock = new WebSocket(this.url);
      sock.onopen = () => {
        this.retry = 0; this.sockState = 'open';
        this.sendSig({ type: 'subscribe', topics: [this.room, this.relayTopic, this.room + '#chat'] });
        this.publish(this.room, { type: 'announce', from: this.me });
        this.onOpen && this.onOpen();
        this.onChange();
      };
      sock.onmessage = ev => {
        let m; try { m = JSON.parse(ev.data); } catch (_) { return; }
        if (m.type === 'publish') this.onPublish(m.topic, m.data);
        // From the knowledge base itself (the others' messages reach here only as `publish`): pages whose
        // person no longer reaches the project, dropped with any direct connection to them.
        else if (m.type === 'removed' && Array.isArray(m.ids)) for (const id of m.ids) { this.removed.add(id); this.drop(id); }
        // Someone of the project asks to join (Working now), or the ask was answered by someone here.
        else if ((m.type === 'knock' || m.type === 'knock-answered') && this.onKnock) this.onKnock(m);
        // The project's chat: messages, deletions, a thread so far, a refusal (project_chat.jl).
        else if (typeof m.type === 'string' && m.type.startsWith('chat') && this.onChat) this.onChat(m);
      };
      sock.onclose = ev => {
        if (this.sock !== sock) return;
        this.sockState = 'closed'; this.onChange();
        // This page's person no longer reaches the project: no coming back.
        if (ev.code === 4403) { this.close(); this.onEnded && this.onEnded(ev.reason || 'You can no longer write here'); return; }
        if (!this.closed) setTimeout(() => this.connect(), Math.min(30000, 1000 * 2 ** this.retry++));
      };
    }
    sendSig(m) { if (this.sock && this.sock.readyState === 1) this.sock.send(JSON.stringify(m)); }
    publish(topic, data) { this.sendSig({ type: 'publish', topic, data }); }
    onPublish(topic, data) {
      if (!data || data.from === this.me || (data.to && data.to !== this.me) || this.removed.has(data.from)) return;
      const known = this.peers.get(data.from);
      if (known) known.heard = Date.now();
      if (topic === this.room) {
        if (data.type === 'announce' || data.type === 'here') this.meet(data.from, data.type === 'announce' && !data.to);
        else if (data.type === 'signal') this.signal(data.from, data.signal);
        else if (data.type === 'bye') this.drop(data.from);
      } else if (topic === this.relayTopic && typeof data.m === 'string') {
        if (this.mode === 'direct') return;
        const p = this.meet(data.from, false);
        if (p.state === 'direct' && this.mode === 'auto') return;      // it reaches us directly: this is a copy
        if (p.state !== 'direct') p.state = 'relay';
        this.receive(p, fromB64(data.m), 'relay');
      }
    }
    // A peer announced, or was heard from: known from now on, and called if it is ours to call.
    meet(id, answer) {
      let p = this.peers.get(id);
      if (p) return p;
      p = { id, state: 'connecting', kind: '', rtt: null, direct: 0, relayed: 0, clients: new Set(), since: Date.now(), pc: null, dc: null, pending: [] };
      this.peers.set(id, p);
      if (answer) this.publish(this.room, { type: 'announce', from: this.me, to: id });
      if (this.mode !== 'relay' && this.me < id) this.call(p);
      if (this.mode !== 'direct') {
        setTimeout(() => { if (this.peers.get(id) === p && p.state !== 'direct') this.relaySync(p); },
                   this.mode === 'relay' ? 0 : RELAY_AFTER_MS);
      }
      this.onChange();
      return p;
    }
    prune() {
      const now = Date.now();
      for (const p of [...this.peers.values()]) if (p.state !== 'direct' && now - (p.heard || p.since) > 60000) this.drop(p.id);
    }
    drop(id) {
      const p = this.peers.get(id); if (!p) return;
      this.peers.delete(id);
      try { p.pc && p.pc.close(); } catch (_) {}
      this.SY.awareness.removeAwarenessStates(this.awareness, [...p.clients], this);
      this.onChange();
    }
    relaySync(p) {
      if (p.state !== 'direct') p.state = 'relay';
      this.sendTo(p, this.encStep1(), 'relay');
      this.sendTo(p, this.encAware([this.awareness.clientID]), 'relay');
      this.onChange();
    }
    lost(p) {
      if (p.state !== 'direct') return;
      p.state = this.mode === 'direct' ? 'lost' : 'relay';
      if (this.mode !== 'direct') this.relaySync(p);
      this.onChange();
    }
    makePc(p) {
      const pc = p.pc = new RTCPeerConnection({ iceServers: ICE });
      pc.onicecandidate = e => { if (e.candidate) this.publish(this.room, { type: 'signal', from: this.me, to: p.id, signal: { candidate: e.candidate.toJSON() } }); };
      pc.onconnectionstatechange = () => { if (['failed', 'closed', 'disconnected'].includes(pc.connectionState)) this.lost(p); };
      pc.ondatachannel = e => this.channel(p, e.channel);
      return pc;
    }
    async call(p) {
      try {
        const pc = this.makePc(p);
        this.channel(p, pc.createDataChannel('yjs'));
        await pc.setLocalDescription(await pc.createOffer());
        this.publish(this.room, { type: 'signal', from: this.me, to: p.id, signal: { sdp: pc.localDescription.toJSON() } });
      } catch (e) { console.warn('collab: could not call a peer', e); }
    }
    async signal(from, s) {
      if (this.mode === 'relay' || !s) return;
      const p = this.meet(from, false);
      try {
        if (s.sdp) {
          const pc = p.pc || this.makePc(p);
          await pc.setRemoteDescription(s.sdp);
          if (s.sdp.type === 'offer') {
            await pc.setLocalDescription(await pc.createAnswer());
            this.publish(this.room, { type: 'signal', from: this.me, to: p.id, signal: { sdp: pc.localDescription.toJSON() } });
          }
          for (const c of p.pending.splice(0)) await pc.addIceCandidate(c);
        } else if (s.candidate) {
          if (p.pc && p.pc.remoteDescription) await p.pc.addIceCandidate(s.candidate);
          else p.pending.push(s.candidate);
        }
      } catch (e) { console.warn('collab: signaling failed', e); }
    }
    channel(p, dc) {
      p.dc = dc; dc.binaryType = 'arraybuffer';
      dc.onopen = () => {
        p.state = 'direct';
        this.sendTo(p, this.encStep1(), 'direct');
        this.sendTo(p, this.encAware([this.awareness.clientID]), 'direct');
        this.stats();
      };
      dc.onmessage = e => this.receive(p, new Uint8Array(e.data), 'direct');
      dc.onclose = () => this.lost(p);
    }
    sendTo(p, bytes, via) {
      if (via === 'direct' && p.dc && p.dc.readyState === 'open') p.dc.send(bytes);
      else if (this.mode !== 'direct') this.publish(this.relayTopic, { from: this.me, to: p.id, m: toB64(bytes) });
    }
    broadcast(bytes) {
      let relay = false;
      for (const p of this.peers.values()) {
        if (p.dc && p.dc.readyState === 'open') p.dc.send(bytes);
        else relay = true;
      }
      if (relay && this.mode !== 'direct') this.publish(this.relayTopic, { from: this.me, m: toB64(bytes) });
    }
    encUpdate(u) { const { encoding: e, sync } = this.SY; const enc = e.createEncoder(); e.writeVarUint(enc, MSG_SYNC); sync.writeUpdate(enc, u); return e.toUint8Array(enc); }
    encStep1() { const { encoding: e, sync } = this.SY; const enc = e.createEncoder(); e.writeVarUint(enc, MSG_SYNC); sync.writeSyncStep1(enc, this.doc); return e.toUint8Array(enc); }
    encAware(ids) {
      const { encoding: e, awareness: a } = this.SY; const enc = e.createEncoder();
      e.writeVarUint(enc, MSG_AWARENESS); e.writeVarUint8Array(enc, a.encodeAwarenessUpdate(this.awareness, ids));
      return e.toUint8Array(enc);
    }
    // A message from peer `p`, by `via`: applied, and what it asks for answered the same way.
    receive(p, data, via) {
      p.heard = Date.now();
      const { encoding: e, decoding: d, sync, awareness: a } = this.SY;
      try {
        const dec = d.createDecoder(data), enc = e.createEncoder();
        const t = d.readVarUint(dec);
        if (t === MSG_SYNC) {
          e.writeVarUint(enc, MSG_SYNC);
          sync.readSyncMessage(dec, enc, this.doc, this);
          if (e.length(enc) > 1) this.sendTo(p, e.toUint8Array(enc), via);
        } else if (t === MSG_AWARENESS) {
          a.applyAwarenessUpdate(this.awareness, d.readVarUint8Array(dec), p);
        }
      } catch (err) { console.warn('collab: a message could not be read', err); return; }
      via === 'direct' ? p.direct++ : p.relayed++;
    }
    // How each direct connection is made (host, srflx, prflx or relay candidates) and its round trip.
    async stats() {
      for (const p of this.peers.values()) {
        if (!p.pc || p.state !== 'direct') continue;
        try {
          const r = await p.pc.getStats(); let pair = null;
          r.forEach(s => { if (s.type === 'transport' && s.selectedCandidatePairId) pair = r.get(s.selectedCandidatePairId); });
          if (!pair) r.forEach(s => { if (s.type === 'candidate-pair' && s.state === 'succeeded' && (s.nominated || s.selected)) pair = s; });
          if (pair) {
            const l = r.get(pair.localCandidateId), rm = r.get(pair.remoteCandidateId);
            p.kind = (l && l.candidateType || '?') + '↔' + (rm && rm.candidateType || '?');
            p.rtt = pair.currentRoundTripTime != null ? Math.round(pair.currentRoundTripTime * 1000) : null;
          }
        } catch (_) {}
      }
      this.onChange();
    }
    close() {
      this.closed = true;
      this._bye();
      window.removeEventListener('beforeunload', this._bye);
      this.timers.forEach(clearInterval);
      this.doc.off('update', this._onUpdate);
      this.awareness.off('update', this._onAware);
      this.awareness.off('change', this._onAwareChange);
      for (const p of this.peers.values()) { try { p.pc && p.pc.close(); } catch (_) {} }
      this.peers.clear();
      try { this.sock && this.sock.close(); } catch (_) {}
    }
  }

  // ── The notebook in the room ────────────────────────────────────────────────────────────────────
  // The room's document holds the notebook: `order` (the cells' ids), `meta` (each cell's kind and
  // tags), `text` (each cell's text, typed into live) and `committed` (each cell's text as last
  // committed, Shift-Enter or a run). Each browser keeps its hub in step with it. Changes are found by
  // comparing this hub's notebook and the room's with `base`, what both last agreed on: what differs
  // here from `base` was done here and goes to the room; what differs in the room was done by the
  // others and is applied here, through the hub's `collab/apply`, which runs nothing. Cells this copy
  // had and the room did not when it joined stay out of it (`unshared`).
  const cells = () => ((window.__slateState || window.nbState || {}).cells) || [];
  const isProse = kind => !!(window.kindInfo && window.kindInfo(kind).prose);
  const srcEq = (a, b) => window.slateStore && window.slateStore.srcEq ? window.slateStore.srcEq(a, b) : a === b;
  const bindAll = () => document.dispatchEvent(new CustomEvent('slate:collab'));
  const metaOf = c => ({ kind: c.kind, tags: [...(c.tags || [])].sort() });
  const metaEq = (a, b) => !!a && !!b && a.kind === b.kind && a.tags.join('\u0000') === b.tags.join('\u0000');
  const listEq = (a, b) => a.length === b.length && a.every((x, i) => x === b[i]);

  function localNb() {
    const order = [], meta = {}, source = {};
    for (const c of cells()) {
      if (S.unshared.has(c.id)) continue;
      order.push(c.id); meta[c.id] = metaOf(c); source[c.id] = c.source || '';
    }
    return { order, meta, source };
  }
  function roomNb() {
    const order = S.order.toArray(), meta = {};
    for (const id of order) { const m = S.meta.get(id); if (m) meta[id] = { kind: m.kind, tags: [...(m.tags || [])] }; }
    return { order, meta };
  }

  // Who added a cell first, as this hub's person has it (their notebook's sidecar), else unknown.
  const addedBy = id => (S.provenance && S.provenance[id]) || '';
  // Put cell `id` into the room after `after` (first when not in the room), with who added it (`by`).
  function roomInsert(id, meta, source, after, by) {
    const { Y } = S.SY;
    const at = after == null ? -1 : S.order.toArray().indexOf(after);
    S.order.insert(at + 1, [id]);
    S.meta.set(id, by ? { ...meta, by } : meta);
    S.texts.set(id, new Y.Text(source));
    S.committed.set(id, source);
  }
  function roomDelete(id) {
    const i = S.order.toArray().indexOf(id);
    if (i >= 0) S.order.delete(i, 1);
    S.meta.delete(id); S.texts.delete(id); S.committed.delete(id);
  }

  // A copy opened to join a room is empty until someone in the room sends the notebook: it says so,
  // and that the project's hub is starting when the knowledge base started it to send it.
  function waitForRoom(hubStarting) {
    let el = document.getElementById('cw-waiting');
    const nb = document.getElementById('nb');
    if (!el && nb) { el = document.createElement('div'); el.id = 'cw-waiting'; el.className = 'cw-waiting'; nb.parentNode.insertBefore(el, nb); }
    if (!el) return;
    el.textContent = hubStarting ? "Waiting for the notebook: its project's hub is starting, which takes a minute or two."
                                 : 'Waiting for the notebook from the others in its room…';
    clearTimeout(S.waitTimer);
    S.waitTimer = setTimeout(() => {
      const e = document.getElementById('cw-waiting');
      if (e) e.textContent = 'No one in the room has sent this notebook yet. It fills when someone who has it open is in the room.';
    }, hubStarting ? 300000 : 45000);
  }
  function doneWaiting() {
    if (S) clearTimeout(S.waitTimer);
    const e = document.getElementById('cw-waiting');
    if (e) e.remove();
  }

  // A joined copy runs from its room's repository: what that could not bring is said above the notebook
  // (collab_source.jl). The hub follows the room's repository in the background, so this asks again later.
  async function showSource() {
    if (!S || HOSTED) return;
    let s;
    try { s = await api('GET', '/api/collab/source'); } catch (_) { return; }
    const notes = s && s.joined && Array.isArray(s.notes) ? s.notes : [];
    let el = document.getElementById('cw-source');
    if (!notes.length) { if (el) el.remove(); return; }
    const nb = document.getElementById('nb');
    if (!el && nb) { el = document.createElement('div'); el.id = 'cw-source'; el.className = 'cw-waiting'; nb.parentNode.insertBefore(el, nb); }
    if (!el) return;
    el.replaceChildren(...notes.map(n => { const d = document.createElement('div'); d.textContent = n; return d; }));
  }

  // Start the room from this notebook, unless someone already has.
  function seed() {
    if (S.order.length > 0) return false;
    S.doc.transact(() => {
      let prev = null;
      for (const c of cells()) { roomInsert(c.id, metaOf(c), c.source || '', prev, addedBy(c.id)); prev = c.id; }
    }, 'local');
    S.base = roomNb();
    return true;
  }

  // Joining a room that has a notebook: what both have is agreed; the room's cells this copy lacks
  // are added here by the first reconcile; this copy's cells the room lacks stay out of it.
  function adopt() {
    const R = roomNb(), here = new Set(cells().map(c => c.id));
    S.unshared = new Set([...here].filter(id => !(id in R.meta)));
    const order = R.order.filter(id => here.has(id)), meta = {};
    for (const id of order) meta[id] = R.meta[id];
    S.base = { order, meta };
  }

  // Pages of one hub share its notebook: several people on a hosted hub, or one person's tabs. Each
  // sees the hub's changes, whoever made them, so the hub names one of them to carry its changes to the
  // room and the room's to the hub (collab.jl). Were each to carry them, a new cell would be put in the
  // room once per page, each time with a fresh text in place of the one being typed into. A page not
  // named keeps `base` at what the room and the hub both have, ready to carry on when it is.
  const PAGE = Math.random().toString(36).slice(2) + Date.now().toString(36);
  const carrier = () => !!S && S.carrier === PAGE;
  const inRoom = on => window.slateSocketSend && window.slateSocketSend({ t: 'room', page: PAGE, in: on }).catch(() => {});
  window.onSlateCarrier = m => {
    if (!S) return;
    const was = carrier();
    S.carrier = m.page; S.hubPages = m.pages;
    S.awareness.setLocalStateField('carries', carrier());
    if (!was && carrier() && S.base) reconcileSoon();
  };
  document.addEventListener('slate:socket-open', () => { if (S) inRoom(true); });   // again, after a reconnect
  function follow() {
    const R = roomNb(), here = new Set(cells().map(c => c.id));
    const order = R.order.filter(id => here.has(id)), meta = {};
    for (const id of order) meta[id] = R.meta[id];
    S.base = { order, meta };
    bindAll();
    decorate();
    ui.render();
  }

  // On a hosted hub, an agent adds cells through the hub, which records them as its own: asked for
  // before new cells go to the room, so the room names the agent rather than this page's person.
  async function hubProvenance() {
    const R = roomNb(), B = S.base;
    const fresh = cells().some(c => !S.unshared.has(c.id) && !(c.id in B.meta) && !(c.id in R.meta) && !addedBy(c.id));
    if (!fresh) return;
    const r = await api('GET', '/api/collab/provenance').catch(() => null);
    if (S && r && !r.error) S.provenance = { ...r, ...S.provenance };
  }

  let pending = null;
  function reconcileSoon() {
    if (!S || !S.base) return;
    clearTimeout(pending);
    pending = setTimeout(reconcile, 120);
  }

  async function reconcile() {
    if (!S || !S.base) return;
    if (S.applying) { S.again = true; return; }
    if (!carrier()) return follow();
    if (HOSTED) { await hubProvenance(); if (!S || !S.base || !carrier()) return; }
    const L = localNb(), B = S.base;
    // What was done here goes to the room.
    S.doc.transact(() => {
      let R = roomNb();
      L.order.forEach((id, i) => {
        if (id in B.meta || id in R.meta) return;
        let after = null;
        for (let j = i - 1; j >= 0; j--) if (L.order[j] in R.meta) { after = L.order[j]; break; }
        roomInsert(id, L.meta[id], L.source[id], after, addedBy(id) || S.name);
        R = roomNb();
      });
      for (const id of B.order) if (!(id in L.meta) && id in R.meta) roomDelete(id);
      R = roomNb();
      const common = new Set(L.order.filter(id => id in R.meta && id in B.meta));
      const Lc = L.order.filter(id => common.has(id)), Bc = B.order.filter(id => common.has(id));
      if (!listEq(Lc, Bc)) {
        // Moved here: the room takes this order, its cells this copy lacks kept after the cell before them.
        const next = [];
        const rest = R.order.filter(id => !common.has(id));
        const placed = new Set();
        for (const id of Lc) {
          next.push(id); placed.add(id);
          for (const r of rest) if (!placed.has(r) && R.order[R.order.indexOf(r) - 1] === id) { next.push(r); placed.add(r); }
        }
        for (const r of rest) if (!placed.has(r)) next.push(r);
        if (!listEq(next, R.order)) { S.order.delete(0, S.order.length); S.order.insert(0, next); }
      }
      for (const id of common) if (!metaEq(L.meta[id], B.meta[id]) && !metaEq(L.meta[id], R.meta[id])) {
        const by = (S.meta.get(id) || {}).by;
        S.meta.set(id, by ? { ...L.meta[id], by } : L.meta[id]);
      }
    }, 'local');
    bindAll();                         // an editor opened before its cell was in the room binds now
    // What the others did comes here.
    const R = roomNb(), ops = [];
    const have = new Set(L.order);
    R.order.forEach((id, i) => {
      if (have.has(id) || id in B.meta || S.unshared.has(id)) return;
      const yt = S.texts.get(id);
      ops.push({ op: 'insert', id, kind: R.meta[id].kind, tags: R.meta[id].tags, source: yt ? yt.toString() : '',
                 after: i > 0 ? R.order[i - 1] : '' });
      have.add(id);
    });
    for (const id of B.order) if (!(id in R.meta) && id in L.meta) ops.push({ op: 'delete', id });
    const common = R.order.filter(id => id in L.meta && id in B.meta);
    const Lc = L.order.filter(id => common.includes(id)), Bc = B.order.filter(id => common.includes(id));
    if (listEq(Lc, Bc) && !listEq(common, Bc)) {
      common.forEach((id, i) => { if (Lc.indexOf(id) !== i) ops.push({ op: 'move', id, after: i > 0 ? common[i - 1] : '' }); });
    }
    for (const id of common) {
      const r = R.meta[id], l = L.meta[id], b = B.meta[id];
      if (metaEq(l, b) && !metaEq(r, b)) {
        if (r.kind !== l.kind) ops.push({ op: 'kind', id, kind: r.kind });
        if (r.tags.join('\u0000') !== l.tags.join('\u0000')) ops.push({ op: 'tags', id, tags: r.tags });
      }
    }
    S.base = R;
    if (ops.length) {
      S.applying = true;
      try {
        const st = await api('POST', '/api/collab/apply', { ops });
        if (st && st.cells && window.renderAll) window.renderAll(st);
      } catch (e) { console.warn('collab: the room\'s changes were not applied', e); }
      S.applying = false;
      bindAll();
    }
    decorate();
    ui.render();
    if (S && S.again) { S.again = false; reconcileSoon(); }
  }

  // Another's commit of cell `id`, committed here: a markdown cell is rendered (as Shift-Enter does),
  // any other cell's text is saved without running it.
  async function applyCommit(id) {
    if (!S || !carrier()) return;
    const src = S.committed.get(id);
    const c = cells().find(x => x.id === id);
    if (typeof src !== 'string' || !c || srcEq(src, c.source || '')) return;
    try {
      if (isProse(c.kind)) {
        window.srcMap[id] = src;
        window.applyAck && window.applyAck(await api('POST', '/api/cell/' + id, { source: src }));
      } else {
        const st = await api('POST', '/api/collab/apply', { ops: [{ op: 'source', id, source: src }] });
        if (st && st.cells && window.renderAll) window.renderAll(st);
      }
    } catch (e) { console.warn('collab: could not commit ' + id, e); }
    const el = document.querySelector('#cell-' + CSS.escape(id) + ' .md');
    if (el) delete el.dataset.collabPreview;
  }

  // A markdown cell another is typing in, rendered as they type (at most every PREVIEW_MS, and once
  // when they stop), when it is not open here.
  const PREVIEW_MS = 400;
  const previewTimers = {};
  function previewSoon(id) {
    if (previewTimers[id]) return;     // one already due: it reads the text as it is then
    previewTimers[id] = setTimeout(async () => {
      delete previewTimers[id];
      if (!S || S.bound.has(id) || !S.texts.has(id)) return;
      const c = cells().find(x => x.id === id);
      if (!c || !isProse(c.kind)) return;
      const source = S.texts.get(id).toString();
      if (srcEq(source, c.source || '')) return;
      try {
        const r = await api('POST', '/api/collab/render', { id, source });
        const el = document.querySelector('#cell-' + CSS.escape(id) + ' .md');
        if (el && r && typeof r.html === 'string') {
          el.innerHTML = r.html;
          el.dataset.collabPreview = '1';
          el.title = 'Being written by others: not committed yet';
        }
      } catch (_) {}
    }, PREVIEW_MS);
  }

  // ── The person's initials in the top bar, and their menu ─────────────────────────────────────────
  // Always there. Before a knowledge base is added it offers to add one; signed in, it shows the person
  // by their initials and shares this notebook with one of their projects; in a room, the others in it
  // follow, and the menu says how the notebook is seen and joined, and leaves the room. Another
  // person's initials open the room's details (the panel below).
  let ME = { name: '', kbs: [] };
  async function loadMe() {
    const kbs = await (window.slateKbs ? window.slateKbs() : Promise.resolve([])).catch(() => []);
    const k = kbs.find(x => x.signed_in && x.name);
    ME = { name: k ? k.name : '', kbs };
    topbar();
  }
  window.addEventListener('focus', () => loadMe());          // back from signing in, in another tab
  setTimeout(loadMe, 0);
  const initials = n => (String(n || '').trim().split(/\s+/).filter(Boolean).map(w => w.charAt(0)).join('').slice(0, 2) || '?').toUpperCase();
  const host = u => String(u || '').replace(/^https?:\/\//, '');
  const PERSON = '<svg width="12" height="12" viewBox="0 0 16 16" fill="currentColor" aria-hidden="true"><circle cx="8" cy="5" r="3"/><path d="M2.5 14c.6-3 2.8-4.5 5.5-4.5s4.9 1.5 5.5 4.5z"/></svg>';

  function topbar() {
    let el = document.getElementById('cowrite-status');
    if (!el) {
      const bar = document.querySelector('.topbar-actions');
      if (!bar) return;
      el = document.createElement('button');
      el.id = 'cowrite-status';
      el.onmousedown = e => e.preventDefault();   // the focus stays put, so nothing is drawn again under the press
      el.onclick = e => { e.stopPropagation(); e.target.closest('i[data-other]') ? ui.open() : meMenu(el); };
      bar.insertBefore(el, bar.querySelector('.menuwrap'));
    }
    if (!S) {
      el.title = ME.name ? `${ME.name}: your knowledge bases, and writing this notebook together` : 'Write notebooks together with your groups';
      el.innerHTML = ME.name ? `<i class="me" style="--c:#5b7bd5">${esc(initials(ME.name))}</i>` : `<i class="me anon">${PERSON}</i>`;
      return;
    }
    const p = S.provider, peers = [...p.peers.values()];
    const level = p.sockState !== 'open' && !peers.some(x => x.state === 'direct') ? 'bad'
                : peers.some(x => x.state !== 'direct') ? 'wait' : 'ok';
    const people = [];
    S.awareness.getStates().forEach((st, c) => { if (st && st.user) people.push({ ...st.user, me: c === S.awareness.clientID }); });
    people.sort((a, b) => b.me - a.me);
    const how = peers.map(x => x.state === 'direct' ? `direct ${x.kind}${x.rtt != null ? ', ' + x.rtt + ' ms' : ''}` : x.state);
    el.title = `Writing together: ${S.room}\n` + people.map(x => x.name + (x.me ? ' (you)' : '')).join(', ') +
               (how.length ? '\n' + how.join('; ') : '');
    el.innerHTML = `<span class="cw-dot ${level}"></span>` +
      people.map(x => `<i style="--c:${esc(x.color || '#888')}"${x.me ? ' class="me"' : ' data-other="1"'} title="${esc(x.name || '')}${x.me ? ' (you)' : ': the room'}">` +
                      `${esc(initials(x.name))}</i>`).join('');
  }

  async function meMenu(anchor) {
    const open = document.getElementById('cw-grantmenu');
    if (open && open.classList.contains('cw-memenu')) return closeMenu();
    closeMenu();
    const m = document.createElement('div');
    m.id = 'cw-grantmenu'; m.className = 'cw-memenu';
    m.innerHTML = '<div class="cw-mh">…</div>';
    document.body.appendChild(m);
    const place = () => {
      const rc = anchor.getBoundingClientRect();
      m.style.left = Math.max(8, Math.min(rc.right + scrollX - m.offsetWidth, scrollX + innerWidth - m.offsetWidth - 8)) + 'px';
      m.style.top = (rc.bottom + scrollY + 6) + 'px';
    };
    place();
    m.onclick = e => e.stopPropagation();
    m.onmousedown = e => { if (!e.target.closest('select,input')) e.preventDefault(); };
    setTimeout(() => document.addEventListener('click', closeMenu), 0);
    const getJSON = path => fetch(path, { headers: { 'Content-Type': 'application/json' } }).then(r => r.json()).catch(() => null);
    const [kbs, here, working, rec] = await Promise.all([
      (window.slateKbs ? window.slateKbs() : Promise.resolve([])).catch(() => []),
      S ? Promise.resolve(null) : api('GET', '/api/collab/projects').catch(() => null),
      getJSON('/api/kbs/working'),
      HOSTED ? Promise.resolve(null) : api('GET', '/api/collab/record').catch(() => null)]);
    if (!document.body.contains(m)) return;
    const signedIn = kbs.filter(k => k.signed_in);
    const me = signedIn.find(k => k.name);
    let h = me ? `<div class="cw-mtitle"><i class="me" style="--c:#5b7bd5">${esc(initials(me.name))}</i>${esc(me.name)}</div>` : '';
    h += '<div class="cw-msec">Knowledge bases</div>' +
      (kbs.length ? kbs.map(k => `<div class="cw-mrow"><span class="cw-mhost" title="${esc(k.url)}">${esc(host(k.url))}</span>` +
        (k.signed_in ? `<small>signed in${k.name ? ' as ' + esc(k.name) : ''}</small>` : `<button class="cw-btn go" data-signin="${esc(k.url)}">Sign in</button>`) + '</div>').join('')
                  : '<div class="cw-mh">None yet. Add your group\'s to write notebooks together with its people.</div>') +
      '<div class="cw-mrow"><button class="cw-btn" data-kbs>Knowledge bases…</button></div>';
    h += '<div class="cw-msec">This notebook</div>';
    if (S) {
      const c = S.card || {};
      h += `<div class="cw-mrow">Shared with <b>${esc(S.project)}</b><small>on ${esc(host(S.kb))}</small></div>` +
        (HOSTED ? '' :
          `<label class="cw-mrow">Seen <select data-card="show">${[['', 'as its people choose'], ['off', 'not listed'], ['visible', 'visible'], ['details', 'with details']]
            .map(([v, l]) => `<option value="${v}"${(c.show || '') === v ? ' selected' : ''}>${l}</option>`).join('')}</select></label>` +
          `<label class="cw-mrow">Joined <select data-card="drop_in">${[['', 'as its people choose'], ['no', 'no'], ['ask', 'ask first'], ['open', 'open']]
            .map(([v, l]) => `<option value="${v}"${(c.drop_in || '') === v ? ' selected' : ''}>${l}</option>`).join('')}</select></label>`) +
        '<div class="cw-mrow"><button class="cw-btn" data-room>Room details…</button><button class="cw-btn leave" data-leave>Leave the room</button></div>';
    } else if (!S && rec && rec.kb && rec.project) {
      // Its file says which room it was shared into: that one first.
      const ok = kbs.some(k => k.url === rec.kb && k.signed_in);
      h += `<div class="cw-mrow">Shared with <b>${esc(rec.project)}</b><small>on ${esc(host(rec.kb))}</small></div>` +
        (ok ? '<div class="cw-mrow"><button class="cw-btn go" data-recjoin>Join its room</button></div>'
            : `<div class="cw-mh">Sign in to ${esc(host(rec.kb))} to join its room.</div>`);
      m._rec = rec;
    } else if (HOSTED) {
      h += '<div class="cw-mh">Its project\'s people write it together here.</div><div class="cw-mrow"><button class="cw-btn go" data-hjoin>Join the room</button></div>';
    } else if (here && (here.kbs || []).some(k => (k.projects || []).length)) {
      const opts = here.kbs.flatMap(k => (k.projects || []).map(p => ({ kb: k.url, p, multi: here.kbs.length > 1 })));
      const pick = opts.find(o => o.p.codebase) || opts[0];
      h += (pick.p.codebase ? `<div class="cw-mh">This notebook's repository is ${esc(pick.p.name)}'s codebase.</div>` : '') +
        `<label class="cw-mrow">Project <select data-project>${opts.map((o, i) => `<option value="${i}"${o === pick ? ' selected' : ''}>` +
          `${esc(o.p.name)} (${esc(o.p.key)})${o.multi ? ' · ' + esc(host(o.kb)) : ''}${o.p.codebase ? ' · this repository' : ''}</option>`).join('')}</select></label>` +
        '<div data-who></div>' +
        '<div class="cw-mrow"><button class="cw-btn go" data-share title="They can join it, as each of them chooses to be seen and joined">Share</button></div>';
      m._opts = opts;
    }
    if (S && !HOSTED) {
      h += `<label class="cw-mrow" title="Code others in this room write is not held for you: it waits for a run like your own edits. For this notebook, on this computer; turn it off to be asked again.">` +
           `<input type="checkbox" data-trust${rec && rec.trust ? ' checked' : ''}>Run code from this room like my own</label>`;
      h += '<div data-who></div>';
    }
    // Nothing to offer: no project to share it with yet, or no knowledge base signed in to.
    if (!S && !HOSTED && !(rec && rec.kb) && !(here && (here.kbs || []).some(k => (k.projects || []).length)))
      h += signedIn.length ? '<div class="cw-mh">You write notebooks in none of your knowledge bases\' projects yet.</div>'
                           : '<div class="cw-mh">Sign in to a knowledge base to share this notebook with a project\'s people.</div>';
    const busy = ((working && working.kbs) || []).filter(w => w.people > 0);
    if (busy.length) h += '<div class="cw-msec">Working now</div>' + busy.map(w => `<div class="cw-mrow"><a href="${esc(w.page)}" target="_blank" rel="noopener">` +
      `${w.people === 1 ? '1 person' : w.people + ' people'} in ${w.notebooks === 1 ? '1 notebook' : w.notebooks + ' notebooks'}</a>` +
      (busy.length > 1 || kbs.length > 1 ? `<small>${esc(host(w.url))}</small>` : '') + '</div>').join('');
    m.innerHTML = h;
    place();
    m.querySelectorAll('[data-signin]').forEach(b => b.onclick = async () => {
      const r = await fetch('/api/kbs/signin', { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify({ kb: b.dataset.signin }) })
        .then(x => x.json()).catch(() => null);
      if (r && r.to) window.open(r.to, '_blank', 'noopener');
      closeMenu();
    });
    const kb = m.querySelector('[data-kbs]'); if (kb) kb.onclick = () => { closeMenu(); window.openSettings && window.openSettings('global', 'Knowledge bases'); };
    m.querySelectorAll('[data-card]').forEach(x => x.onchange = () => setCard(x.dataset.card, x.value));
    const room = m.querySelector('[data-room]'); if (room) room.onclick = () => { closeMenu(); ui.open(); };
    const lv = m.querySelector('[data-leave]'); if (lv) lv.onclick = () => { closeMenu(); leave(); };
    const tr = m.querySelector('[data-trust]');
    if (tr) tr.onchange = async () => {
      const r = await api('POST', '/api/collab/trust', { on: tr.checked }).catch(() => null);
      if (!r) tr.checked = !tr.checked;
    };
    const rj = m.querySelector('[data-recjoin]'); if (rj) rj.onclick = () => { closeMenu(); join({ kb: m._rec.kb, project: m._rec.project, mode: 'auto' }); };
    const hj = m.querySelector('[data-hjoin]'); if (hj) hj.onclick = () => { closeMenu(); join({ mode: 'auto' }); };
    // Who it is shared with: everyone in the project, or chosen people of it.
    const who = m.querySelector('[data-who]');
    const drawWho = (members, chosen, editable) => {
      if (!who) return;
      const all = !chosen.length;
      who.innerHTML = `<label class="cw-mrow"><input type="radio" name="cw-who" value="all"${all ? ' checked' : ''}${editable ? '' : ' disabled'}>Everyone in the project</label>` +
        `<label class="cw-mrow"><input type="radio" name="cw-who" value="some"${all ? '' : ' checked'}${editable ? '' : ' disabled'}>Chosen people</label>` +
        `<div class="cw-mpeople"${all ? ' hidden' : ''}>` + members.map(p => `<label class="cw-mrow cw-mperson"><input type="checkbox" value="${p.user_id}"` +
          `${chosen.includes(p.user_id) ? ' checked' : ''}${editable ? '' : ' disabled'}>${esc(p.name)} <small>${esc(p.role)}</small></label>`).join('') + '</div>';
      who.querySelectorAll('[name="cw-who"]').forEach(r => r.onchange = () => { who.querySelector('.cw-mpeople').hidden = r.value === 'all' && r.checked; });
    };
    const chosenNow = () => who && who.querySelector('[name="cw-who"][value="some"]').checked
      ? [...who.querySelectorAll('.cw-mpeople input:checked')].map(x => +x.value) : [];
    const sh = m.querySelector('[data-share]');
    if (sh) {
      const sel = m.querySelector('[data-project]');
      const redraw = () => drawWho(m._opts[+sel.value].p.members || [], [], true);
      sel.onchange = redraw; redraw();
      sh.onclick = () => {
        const o = m._opts[+sel.value], members = chosenNow();
        closeMenu();
        join({ kb: o.kb, project: o.p.key, mode: 'auto', members });
      };
    }
    if (S && !HOSTED && who) {
      // In the room: as its knowledge base says; its owner (or a maintainer) may change it.
      Promise.all([api('GET', '/api/collab/members').catch(() => null), api('GET', '/api/collab/projects').catch(() => null)]).then(([a, ps]) => {
        if (!a || a.error || !document.body.contains(m)) return;
        const proj = ((ps && ps.kbs) || []).flatMap(k => k.url === S.kb ? (k.projects || []) : []).find(p => p.key === S.project);
        drawWho((proj && proj.members) || [], a.members || [], !!a.may_change);
        if (a.may_change) {
          const save = document.createElement('div'); save.className = 'cw-mrow';
          save.innerHTML = '<button class="cw-btn">Save who it is shared with</button>';
          who.appendChild(save);
          save.querySelector('button').onclick = async () => {
            const r = await api('POST', '/api/collab/members', { members: chosenNow() });
            if (r && r.error) window.toast && window.toast(r.error, 5000, 'error'); else closeMenu();
          };
        }
        place();
      });
    }
  }
  window.slateMeMenu = () => { const el = document.getElementById('cowrite-status'); if (el) meMenu(el); };

  // The cells others in the room wrote that wait here until this person runs them: one notice for them
  // all, to go through them or to take the room's code as it is now and run it. Put away, it comes back
  // when more arrive.
  let heldSeen = 0, heldAt = -1;
  // A cell someone asks to run here is answered in that ask: allowing it runs it in this notebook.
  function heldCells() {
    const asked = new Set(((S && S.hubs && S.hubs.asks) || []).map(a => a.cell));
    return cells().filter(c => window._heldHere && window._heldHere(c) && !asked.has(c.id));
  }
  function heldNotice() {
    const held = heldCells();
    let box = document.getElementById('cw-asks');
    let t = box && box.querySelector(':scope > .cw-held');
    if (held.length <= heldSeen) { heldSeen = Math.min(heldSeen, held.length); if (t) t.remove(); return; }
    const n = held.length;
    const text = n === 1 ? '1 cell others wrote is waiting.' : `${n} cells others wrote are waiting.`;
    if (t) { t.querySelector('.cw-held-n').textContent = text; return; }
    if (!box) { box = document.createElement('div'); box.id = 'cw-asks'; document.body.appendChild(box); }
    t = document.createElement('div');
    t.className = 'cw-ask-toast cw-held';
    t.innerHTML = '<div class="cw-ask-top">⏸ <span>OK to run cells from the shared notebook?</span>' +
      '<button class="cw-go" data-x title="Put away until more arrive">✕</button></div>' +
      `<div class="cw-mh cw-held-n">${esc(text)}</div>` +
      '<div class="cw-row"><button class="cw-btn" data-show>Show me</button>' +
      '<button class="cw-btn" data-always title="Run code from this room like your own from now on, for this notebook: change it in the menu under your initials">Always for this notebook</button>' +
      '<button class="cw-btn go" data-all>Run them all</button></div>';
    t.onmousedown = e => e.preventDefault();
    t.querySelector('[data-x]').onclick = () => { heldSeen = heldCells().length; t.remove(); };
    t.querySelector('[data-show]').onclick = () => {
      const ids = heldCells().map(c => c.id);
      if (!ids.length) return;
      heldAt = (heldAt + 1) % ids.length;
      const el = document.getElementById('cell-' + ids[heldAt]);
      if (el) el.scrollIntoView({ block: 'center', behavior: 'smooth' });
    };
    t.querySelector('[data-always]').onclick = async () => {
      t.remove();
      const st = await api('POST', '/api/collab/trust', { on: true }).catch(() => null);
      if (!st && window.toast) window.toast('Could not change it', 4000, 'error');
    };
    t.querySelector('[data-all]').onclick = async () => {
      t.remove();
      try {
        const st = await api('POST', '/api/collab/run-held', {});
        if (st && st.cells && window.renderAll) window.renderAll(st);
      } catch (e) { console.warn('collab: the held cells did not run', e); }
    };
    box.appendChild(t);
  }

  function decorate() {
    heldNotice();
    recolor();
    topbar();
    document.querySelectorAll('.collab-who').forEach(el => el.remove());
    if (!S) { document.querySelectorAll('[data-collab-preview]').forEach(el => delete el.dataset.collabPreview); return; }
    const by = {};
    S.awareness.getStates().forEach((st, client) => {
      if (client === S.awareness.clientID || !st.cell || !st.user) return;
      (by[st.cell] = by[st.cell] || []).push(st.user);
    });
    const tag = (id, html) => {
      const cell = document.querySelector('#cell-' + CSS.escape(id));
      const head = cell && (cell.querySelector('.cellhdr-lead') || cell.querySelector('.cellhead'));
      if (!head) return;
      const span = document.createElement('span');
      span.className = 'collab-who';
      span.innerHTML = html;
      head.appendChild(span);
    };
    for (const [id, users] of Object.entries(by)) tag(id, users.map(u => `<span class="cw-tag" style="--c:${esc(u.color)}">✎ ${esc(u.name)}</span>`).join(''));
    for (const id of S.unshared) tag(id, '<span class="cw-tag unshared" title="In this copy, not in the room">not shared</span>');
    S.order.toArray().forEach(id => { const m = S.meta.get(id); if (m && m.by) tag(id, `<span class="cw-tag cw-by" title="${esc(m.by)} added this cell">＋ ${esc(m.by)}</span>`); });
    compute();
  }

  // ── Compute: where each cell runs (collab_peer.jl) ──────────────────────────────────────────────
  // A code cell's header says where it runs for this person: here, or on the worker of another hub in
  // the room whose key the knowledge base vouches for. The choice is theirs alone, kept by their hub.
  // Running such a cell sends its text to that hub, whose owner is asked unless they allowed it
  // already; what the run gives back is shown under the cell, apart from its own output, with whose
  // worker it came from. On the owner's page an ask shows on the cell, with the code and what changed
  // since that person last ran it there, and four answers.
  const sha256 = async text => [...new Uint8Array(await crypto.subtle.digest('SHA-256', new TextEncoder().encode(text)))]
    .map(x => x.toString(16).padStart(2, '0')).join('');

  // Lines of `a` and `b`, marked ' ' kept, '-' gone, '+' new (longest common subsequence; a long cell is shown whole).
  function lineDiff(a, b) {
    const A = a.split('\n'), B = b.split('\n'), n = A.length, m = B.length;
    if (n * m > 250000) return [...A.map(x => ['-', x]), ...B.map(x => ['+', x])];
    const L = Array.from({ length: n + 1 }, () => new Array(m + 1).fill(0));
    for (let i = n - 1; i >= 0; i--) for (let j = m - 1; j >= 0; j--) L[i][j] = A[i] === B[j] ? L[i + 1][j + 1] + 1 : Math.max(L[i + 1][j], L[i][j + 1]);
    const out = []; let i = 0, j = 0;
    while (i < n && j < m) {
      if (A[i] === B[j]) { out.push([' ', A[i]]); i++; j++; }
      else if (L[i + 1][j] >= L[i][j + 1]) out.push(['-', A[i++]]);
      else out.push(['+', B[j++]]);
    }
    while (i < n) out.push(['-', A[i++]]);
    while (j < m) out.push(['+', B[j++]]);
    return out;
  }
  let computeTimer = null;
  const computeSoon = () => { clearTimeout(computeTimer); computeTimer = setTimeout(compute, 250); };

  // Where cell `id` runs for this person, when not here: `{ pref: {key, name}, hub }`, `hub` the hub in
  // the room with that key, or null while its person is away (the cell then runs here).
  function region(id) {
    const pref = S && S.runsOn && S.runsOn[id];
    if (!pref) return null;
    const hub = ((S.hubs && S.hubs.peers) || []).find(p => p.key === pref.key && p.state === 'open') || null;
    return { pref, hub };
  }
  function compute() {
    const h = S && S.hubs;
    if (!S) { document.querySelectorAll('.collab-compute, #cw-asks').forEach(el => el.remove()); return; }
    if (!h) document.querySelectorAll('#cw-asks').forEach(el => el.remove());
    const kept = new Set();
    const asks = new Map();
    for (const a of (h && h.asks) || []) (asks.get(a.cell) || asks.set(a.cell, []).get(a.cell)).push(a);
    const others = ((h && h.peers) || []).some(x => x.state === 'open' && x.vouched);
    document.querySelectorAll('.cell.code').forEach(cell => {
      const id = cell.dataset.cid, head = cell.querySelector('.cellhdr-lead') || cell.querySelector('.cellhead');
      if (!id || !head) return;
      // The hub runs the cell where its person chose (a person away: here until they are back).
      const r = region(id), busy = /state-running/.test(cell.className);
      let html = '';
      if (r) html += `<button class="cw-tag cw-where${r.hub ? '' : ' away'}" data-where="${esc(id)}" title="${esc(r.hub
        ? (busy ? 'Running on ' + r.pref.name + "'s worker, or waiting for them to allow it" : 'Runs on ' + r.pref.name + "'s worker")
        : r.pref.name + ' is not in the room: it runs here until they are back')}">` +
        `${busy && r.hub ? '…' : '▸'} ${esc(r.pref.name)}${r.hub ? '' : ' · away'}</button>`;
      else if (others) html += `<button class="cw-tag cw-where add" data-where="${esc(id)}" title="Where this cell runs for you">▸ here</button>`;
      for (const a of asks.get(id) || [])
        html += `<button class="cw-tag cw-ask" data-ask="${esc(id)}" data-peer="${esc(a.peer)}" title="${esc(a.name)} asks to run this cell on your worker">${_ic('user')} ${esc(a.name)} asks</button>`;
      html += `<button class="cw-tag cw-discuss" data-discuss="${esc(id)}" title="Discuss this cell in the notebook's chat">discuss</button>`;
      // Kept as it is when nothing in it changed: a chip drawn again under a press would lose its click.
      const had = head.querySelector(':scope > .collab-compute');
      if (had && had.dataset.html === html) { kept.add(had); return; }
      if (had) had.remove();
      const span = document.createElement('span');
      span.className = 'collab-compute';
      span.innerHTML = html;
      span.dataset.html = html;
      kept.add(span);
      // The header's lead takes a press for selecting and dragging the cell: not these. A press keeps the
      // focus where it is: an editor losing it saves and draws the cell again, chips included, before the click.
      span.onpointerdown = e => e.stopPropagation();
      span.onmousedown = e => { e.stopPropagation(); e.preventDefault(); };
      span.querySelectorAll('[data-where]').forEach(b => b.onclick = e => { e.stopPropagation(); whereMenu(b, b.dataset.where); });
      span.querySelectorAll('[data-ask]').forEach(b => b.onclick = e => { e.stopPropagation(); askMenu(b, b.dataset.ask, b.dataset.peer); });
      span.querySelectorAll('[data-discuss]').forEach(b => b.onclick = e => { e.stopPropagation(); chatAbout(b.dataset.discuss); });
      head.appendChild(span);
    });
    document.querySelectorAll('.collab-compute').forEach(el => kept.has(el) || el.remove());
    if (h) askToasts();
  }

  // An ask, on the owner's page: who asks to run which cell, and the answers. The code is shown only where
  // it is not what the owner already sees: what changed since its asker last ran the cell here, or how it
  // differs from the cell as it is on this page. A first ask for the cell as it stands needs no copy of it.
  function askHtml(a) {
    const id = a.cell, yt = S.texts.get(id), c = cells().find(x => x.id === id);
    const here = yt ? yt.toString() : (c ? c.source || '' : null);
    const base = a.was || here;
    const same = base != null && srcEq(base, a.source);
    const why = a.was ? (same ? ' The code they last ran here.' : ' What changed since they last ran it here:')
              : (same ? ' The cell as it stands here.' : ' It differs from the cell here:');
    // It computes in this notebook's namespace: the cell here takes its result when it is the same code.
    const lands = c && srcEq(c.source || '', a.source) ? ' Its result shows in your notebook too.'
                : ' It computes into your notebook, so your cell waits to run again.';
    return `<div class="cw-mh"><b>${esc(a.name)}</b> wants to run <b>${esc(id)}</b> on your worker.${why}${same ? lands : ''}</div>` +
      (same ? '' : `<pre class="cw-diff">${(base != null ? lineDiff(base, a.source) : a.source.split('\n').map(x => ['+', x]))
        .map(([k, l]) => `<span class="${k === '+' ? 'add' : k === '-' ? 'del' : ''}">${k} ${esc(l)}</span>`).join('\n')}</pre>`) +
      '<div class="cw-row">' +
      '<button class="cw-btn go" data-answer="once" title="This run only">Once</button>' +
      `<button class="cw-btn" data-answer="code" title="This exact code, whenever ${esc(a.name)} runs it">This code</button>` +
      `<button class="cw-btn" data-answer="always" title="Anything ${esc(a.name)} runs, until you take it back in the panel">Always</button>` +
      '<button class="cw-btn" data-answer="deny">Deny</button></div>';
  }
  // The answers in `el` answer ask `a`; `done` once one is taken.
  function bindAnswers(el, a, done) {
    el.querySelectorAll('[data-answer]').forEach(b => b.onclick = async () => {
      const res = await api('POST', '/api/collab/answer', { peer: a.peer, who: a.who || '', cell: a.cell, answer: b.dataset.answer });
      if (res && res.error) { const d = document.createElement('div'); d.className = 'cw-mh cw-err'; d.textContent = res.error; el.appendChild(d); return; }
      await pollHubs(); done && done();
    });
  }

  // From the cell's header chip.
  function askMenu(anchor, id, peer) {
    closeMenu();
    const a = ((S.hubs && S.hubs.asks) || []).find(x => x.cell === id && x.peer === peer);
    if (!a) return;
    const m = document.createElement('div');
    m.id = 'cw-grantmenu'; m.className = 'cw-askmenu';
    m.innerHTML = askHtml(a);
    document.body.appendChild(m);
    const rc = anchor.getBoundingClientRect();
    m.style.left = Math.max(8, Math.min(rc.left + scrollX, scrollX + innerWidth - m.offsetWidth - 8)) + 'px';
    m.style.top = (rc.bottom + scrollY + 4) + 'px';
    m.onclick = e => e.stopPropagation();
    bindAnswers(m, a, closeMenu);
    setTimeout(() => document.addEventListener('click', closeMenu), 0);
  }

  // Someone of the project asks to join this notebook: a toast with the answers, until someone here answers.
  function knocked(m) {
    let box = document.getElementById('cw-asks');
    if (m.type === 'knock-answered') {
      const t = box && box.querySelector(`:scope > .cw-knock[data-id="${CSS.escape(String(m.id))}"]`);
      if (t) t.remove();
      if (m.answer === 'yes' && window.toast) window.toast(`${m.by} let them in`, 4000);
      return;
    }
    if (!box) { box = document.createElement('div'); box.id = 'cw-asks'; document.body.appendChild(box); }
    const t = document.createElement('div');
    t.className = 'cw-ask-toast cw-knock'; t.dataset.id = String(m.id);
    t.innerHTML = `<div class="cw-ask-top">${_ic('user')} <span>${esc(m.name)} asks to join this notebook</span></div>` +
      '<div class="cw-mh">They join its room as themselves, with what their role allows. Their code waits for you before it runs here.</div>' +
      '<div class="cw-row"><button class="cw-btn go" data-knock="yes">Let them in</button><button class="cw-btn" data-knock="no">Not now</button></div>';
    t.onmousedown = e => e.preventDefault();
    t.querySelectorAll('[data-knock]').forEach(b => b.onclick = () => {
      if (S && S.provider) S.provider.sendSig({ type: 'knock-answer', id: m.id, answer: b.dataset.knock });
      t.remove();
    });
    box.appendChild(t);
    setTimeout(() => t.remove(), 300000);              // the ask lapses at the knowledge base by then
  }

  // The notebook's latest figure, small, as a JPEG: the last image or canvas among its cells' outputs.
  async function latestFigure() {
    const outs = [...document.querySelectorAll('.cell .output img, .cell .output canvas')]
      .filter(el => (el.naturalWidth || el.width) >= 120 && (el.naturalHeight || el.height) >= 80);
    const el = outs[outs.length - 1];
    if (!el) return null;
    const w = el.naturalWidth || el.width, h = el.naturalHeight || el.height, k = Math.min(1, 640 / w);
    const c = document.createElement('canvas');
    c.width = Math.round(w * k); c.height = Math.round(h * k);
    const g = c.getContext('2d');
    g.fillStyle = getComputedStyle(document.body).backgroundColor || '#0d1117';
    g.fillRect(0, 0, c.width, c.height);
    try { g.drawImage(el, 0, 0, c.width, c.height); } catch (_) { return null; }
    return await new Promise(ok => c.toBlob(ok, 'image/jpeg', 0.8));
  }
  async function sendCard() {
    if (!S || !S.base || !carrier()) return;
    api('POST', '/api/collab/card', {}).then(() => setTimeout(showSource, 5000)).catch(() => {});
    try {
      const blob = await latestFigure();
      if (!blob || blob.size > 300000) return;
      const bytes = new Uint8Array(await blob.arrayBuffer());
      let h = 7; for (let i = 0; i < bytes.length; i += 97) h = (h * 31 + bytes[i]) >>> 0;
      if (h === S.shotHash) return;
      S.shotHash = h;
      await fetch(_apipath('/api/collab/shot'), { method: 'POST', headers: { 'Content-Type': 'image/jpeg' }, body: blob });
    } catch (_) {}
  }
  async function setCard(field, value) {
    if (!S) return;
    const r = await api('POST', '/api/collab/card', { ...(S.card || {}), [field]: value });
    if (r && r.error) ui.say(r.error);
    S.card = { ...(S.card || {}), [field]: value };
  }

  // Each ask also stands in a corner of the page until it is answered, wherever its cell is scrolled to.
  function askToasts() {
    const asks = (S && S.hubs && S.hubs.asks) || [];
    let box = document.getElementById('cw-asks');
    if (!asks.length) { if (box) box.querySelectorAll(':scope > .cw-ask-toast:not(.cw-knock):not(.cw-held)').forEach(t => t.remove()); return; }
    if (!box) { box = document.createElement('div'); box.id = 'cw-asks'; document.body.appendChild(box); }
    const key = a => `${a.peer} ${a.cell} ${a.hash}`;
    const want = new Set(asks.map(key));
    const shown = new Set();
    box.querySelectorAll(':scope > .cw-ask-toast:not(.cw-knock):not(.cw-held)').forEach(t => want.has(t.dataset.key) ? shown.add(t.dataset.key) : t.remove());
    for (const a of asks) {
      if (shown.has(key(a))) continue;
      const t = document.createElement('div');
      t.className = 'cw-ask-toast'; t.dataset.key = key(a);
      t.innerHTML = '<div class="cw-ask-top">' + _ic('play') + ' <span>Run on your worker?</span>' +
        `<button class="cw-go" title="Go to the cell">${esc(a.cell)} ↗</button></div>` + askHtml(a);
      t.onmousedown = e => e.preventDefault();   // the editor keeps its focus, so nothing is drawn again under the press
      t.querySelector('.cw-go').onclick = () => {
        const el = document.getElementById('cell-' + a.cell);
        if (el) el.scrollIntoView({ block: 'center', behavior: 'smooth' });
      };
      bindAnswers(t, a, () => t.remove());
      box.appendChild(t);
    }
  }


  function closeMenu() { const m = document.getElementById('cw-grantmenu'); if (m) m.remove(); document.removeEventListener('click', closeMenu); }

  // The people in the room as regions (dag.js): a zone for each hub the knowledge base vouches for, in its
  // person's colour, and for anyone away whom a cell still names; a cell is in a person's zone when this
  // person runs it there. `{ names: [{ name, label, key, here, hue }], of: cell id → zone name }`.
  window.slatePeopleRegions = () => {
    if (!S || !S.hubs) return null;
    const hueOf = name => { let c = null; S.awareness.getStates().forEach(st => { if (st && st.user && st.user.name === name) c = st.user.color; }); return c; };
    const zones = new Map();
    for (const x of S.hubs.peers || [])
      if (x.state === 'open' && x.vouched && x.key) zones.set(x.key, { name: '@' + x.vouched, label: x.vouched, key: x.key, here: true, hue: hueOf(x.vouched) });
    const of = {};
    for (const [id, p] of Object.entries(S.runsOn || {})) {
      if (!zones.has(p.key)) zones.set(p.key, { name: '@' + p.name, label: p.name, key: p.key, here: false, hue: null });
      of[id] = zones.get(p.key).name;
    }
    return { names: [...zones.values()], of };
  };
  // Run cell `id` on hub `key`'s worker (its person `name`) for this person, or here when `key` is empty.
  window.slateRunOnPerson = async (id, key, name) => {
    const r = await api('POST', '/api/collab/runs-on', { cell: id, key, name });
    if (r && !r.error && S) S.runsOn = r;
    compute();
    document.dispatchEvent(new CustomEvent('slate:regions'));
  };

  // Where cell `id` runs for this person: here, or one of the hubs in the room the knowledge base vouches for.
  function whereMenu(anchor, id) {
    closeMenu();
    const h = S.hubs || {}, pref = S.runsOn && S.runsOn[id];
    const hubs = (h.peers || []).filter(x => x.state === 'open' && x.vouched && x.key);
    const row = (key, name, note) => `<label data-key="${esc(key)}" data-name="${esc(name)}"><input type="radio" name="cw-where"` +
      `${(pref ? pref.key : '') === key ? ' checked' : ''}>${esc(name)}${note ? ` <small>${esc(note)}</small>` : ''}</label>`;
    // On a hosted hub the choice is the notebook's, for everyone on its project's server.
    const rows = [HOSTED ? row('', HOSTED.project + ' server', 'the project\'s hub') : row('', 'Here', 'your worker')];
    for (const x of hubs) rows.push(row(x.key, x.vouched, x.vouched !== x.name ? x.name : ''));
    if (pref && !hubs.some(x => x.key === pref.key)) rows.push(row(pref.key, pref.name, 'away'));
    const m = document.createElement('div');
    m.id = 'cw-grantmenu';
    m.innerHTML = `<div class="cw-mh">${HOSTED ? 'Where this cell runs, for everyone here' : 'Where this cell runs for you'}</div>` + rows.join('');
    document.body.appendChild(m);
    const rc = anchor.getBoundingClientRect();
    m.style.left = Math.max(8, Math.min(rc.left + scrollX, scrollX + innerWidth - m.offsetWidth - 8)) + 'px';
    m.style.top = (rc.bottom + scrollY + 4) + 'px';
    m.onclick = e => e.stopPropagation();
    m.querySelectorAll('[data-key]').forEach(l => l.onclick = async () => {
      closeMenu();
      await window.slateRunOnPerson(id, l.dataset.key, l.dataset.name);
    });
    setTimeout(() => document.addEventListener('click', closeMenu), 0);
  }

  // A cell's editor (markdown or code; not a web cell's panes), bound to the cell's text in the room.
  const editorExtension = ctx => {
    if (!ctx || !ctx.cellId || ctx.lang || !window.CM6) return [];
    const { ViewPlugin, Compartment, Transaction, Prec, keymap } = window.CM6;
    const comp = new Compartment(), id = ctx.cellId;
    return [comp.of([]), ViewPlugin.define(view => {
      let undo = null, gone = false;
      const bind = () => {
        if (gone || undo || !S || !S.texts.has(id)) return;
        const SY = S.SY, yt = S.texts.get(id);
        const text = yt.toString(), cur = view.state.doc.toString();
        // Typed here before the cell reached the room: the room's text is still the hub's, and takes what was typed.
        const c = cells().find(x => x.id === id), hub = c ? c.source || '' : null;
        if (cur !== text && hub !== null && srcEq(text, hub) && !srcEq(cur, hub)) {
          S.doc.transact(() => { yt.delete(0, yt.length); yt.insert(0, cur); }, 'local');
        }
        undo = new SY.Y.UndoManager(yt);
        const shared = yt.toString();
        // One transaction: the editor takes the shared text, and the binding starts on it.
        view.dispatch({
          changes: cur === shared ? undefined : { from: 0, to: cur.length, insert: shared },
          effects: comp.reconfigure([SY.yCollab(yt, S.awareness, { undoManager: undo }), Prec.high(keymap.of(SY.yUndoManagerKeymap))]),
          annotations: Transaction.addToHistory.of(false),
        });
        S.bound.set(id, view);
        const md = document.querySelector('#cell-' + CSS.escape(id) + ' .md');
        if (md) delete md.dataset.collabPreview;
        if (view.hasFocus) S.awareness.setLocalStateField('cell', id);   // focused before it was bound
      };
      const unbind = () => {
        if (!undo) return;
        try { view.dispatch({ effects: comp.reconfigure([]) }); } catch (_) {}
        undo.destroy(); undo = null;
      };
      const onSession = () => queueMicrotask(() => {
        if (!S) return unbind();
        if (undo && S.bound.get(id) !== view) unbind();   // a new room: bind again to its text
        bind();
      });
      const focus = on => () => { if (S && undo) S.awareness.setLocalStateField('cell', on ? id : null); };
      const fin = focus(true), fout = focus(false);
      document.addEventListener('slate:collab', onSession);
      view.dom.addEventListener('focusin', fin);
      view.dom.addEventListener('focusout', fout);
      queueMicrotask(bind);
      return {
        destroy() {
          gone = true;
          document.removeEventListener('slate:collab', onSession);
          view.dom.removeEventListener('focusin', fin);
          view.dom.removeEventListener('focusout', fout);
          if (undo) undo.destroy();
          if (S && S.bound.get(id) === view) { S.bound.delete(id); S.awareness.setLocalStateField('cell', null); }
        },
      };
    })];
  };
  window.slateRegisterEditorExtension && window.slateRegisterEditorExtension(editorExtension);

  // An editor bound to a shared text follows the text: the hub's source is only a commit of it.
  window.slateCollabBound = id => !!(S && S.bound.has(id));
  document.addEventListener('slate:source-committed', e => {
    if (!S || !S.base || !e.detail || !S.texts.has(e.detail.id)) return;
    S.committed.set(e.detail.id, e.detail.source);
  });
  document.addEventListener('slate:state', () => { if (S && S.base && !S.applying) reconcileSoon(); decorate(); });

  // Until the room's notebook has arrived from the others: at once when nobody else is there, at
  // most a few seconds otherwise (the relay takes over a peer not reached directly after five).
  function whenSynced(done) {
    const t0 = Date.now();
    // Everyone else here a page of this hub (the hub says how many are in the room): none of them has
    // a copy of its own to wait for.
    const ownHubOnly = () => {
      let others = 0;
      S.awareness.getStates().forEach((st, c) => { if (c !== S.awareness.clientID && st && st.user) others++; });
      return S.hubPages > 1 && others === S.hubPages - 1;
    };
    // Several hubs reaching an empty room together: the carrier there first starts it, by when it
    // joined (then its client id), and the others take it from there.
    const firstCarrier = () => {
      if (!carrier()) return false;
      const me = S.awareness.getLocalState(), mine = [me.user.since, S.awareness.clientID];
      let first = true;
      S.awareness.getStates().forEach((st, c) => {
        if (c === S.awareness.clientID || !st || !st.carries || !st.user) return;
        const theirs = [st.user.since, c];
        if (theirs[0] < mine[0] || (theirs[0] === mine[0] && theirs[1] < mine[1])) first = false;
      });
      return first;
    };
    const check = () => {
      if (!S) return;
      const waited = Date.now() - t0, peers = S.provider.peers.size;
      if (S.order.length > 0 || (peers === 0 && waited > 2000) || (waited > 1500 && (ownHubOnly() || firstCarrier())) || waited > 9000) done();
      else setTimeout(check, 200);
    };
    check();
  }

  // A hub a knowledge base hosts (collab.jl): the page's viewer is the knowledge base's, and the page
  // asks it for their ticket, under the hub's own address.
  const HOSTED = window.__SLATE_HOSTED__ || null;
  async function hostedTicket() {
    const r = await fetch('/.zemi/ticket', { method: 'POST', headers: { 'Content-Type': 'application/json' },
                                             body: JSON.stringify({ document: HOSTED.document }) });
    const t = await r.json().catch(() => ({}));
    return r.ok ? { ok: true, ws: t.ws, room: t.room, name: t.name, rooms: t.rooms || [] }
                : { ok: false, status: r.status, error: t.error || 'The knowledge base gave no ticket' };
  }

  async function join({ kb, project, mode, members }) {
    if (S) leave();
    if (HOSTED) { kb = ''; project = HOSTED.project; }
    else localStorage.setItem('slateCollab', JSON.stringify({ kb, project, mode }));
    ui.say(HOSTED ? 'Joining…' : 'Asking ' + kb + ' for a ticket…');
    let t;
    // `members`: shared with chosen people of the project from the start (account ids).
    try { t = HOSTED ? await hostedTicket() : await api('POST', '/api/collab/ticket', Array.isArray(members) ? { kb, project, members } : { kb, project }); }
    catch (e) { ui.say('The hub did not answer'); return; }
    if (!t.ok && window.toast) window.toast(t.error || 'No ticket', 6000, 'error');
    if (!t.ok) { ui.say(t.error || 'No ticket', t.signin ? kb : null, t.status === 401 || t.status === 403 ? { kb, project, mode } : null); return; }
    let SY;
    try { SY = await loadBundle(); } catch (e) { ui.say(String(e.message || e)); return; }
    const doc = new SY.Y.Doc();
    const awareness = new SY.awareness.Awareness(doc);
    // A colour by name, so a person keeps theirs across visits and two people rarely share one.
    const nameHash = [...(t.name || '')].reduce((h, ch) => (h * 31 + ch.charCodeAt(0)) >>> 0, 7);
    // The colour a person prefers: one they chose, else their name's. `since` settles who keeps a colour two prefer.
    const chosen = localStorage.getItem('slateCollabColor');
    const color = chosen && COLORS.includes(chosen) ? chosen : COLORS[nameHash % COLORS.length];
    awareness.setLocalStateField('user', { name: t.name || 'Someone', color, colorLight: color + '33', since: Date.now() });
    S = { SY, doc, awareness, order: doc.getArray('order'), meta: doc.getMap('meta'), texts: doc.getMap('text'),
          committed: doc.getMap('committed'), bound: new Map(), unshared: new Set(), runs: new Map(), asking: new Map(), base: null, applying: false, pref: color,
          kb, project, mode, room: t.room, name: t.name, others: t.rooms || [], started: Date.now() };
    chatReset();
    S.provider = new Room(SY, { ws: t.ws, room: t.room, doc, awareness, mode, onChange: () => { decorate(); ui.render(); chatButton(); },
                                onEnded: why => { leave(); ui.say(why); window.toast && window.toast(why, 10000, 'error'); },
                                onKnock: knocked, onChat, onOpen: () => { chatHistory('notebook'); chatHistory('project'); } });
    inRoom(true);
    sessionStorage.setItem(inRoomKey(), JSON.stringify({ kb, project, mode }));
    S.hubTimer = setInterval(pollHubs, 3000);
    if (t.source) setTimeout(showSource, 5000);
    // The carrier page keeps the notebook's card at the knowledge base current: its title and outline,
    // and its latest figure when it has a new one (see collab.jl's collab_push_card).
    if (!HOSTED) {
      api('GET', '/api/collab/card').then(c => { if (S && c && !c.error) { S.card = c; ui.render(); } }).catch(() => {});
      S.cardTimer = setInterval(sendCard, 60000);
      setTimeout(sendCard, 8000);
    }
    awareness.on('change', recolor);
    S.committed.observe(ev => { if (!ev.transaction.local && S.base) for (const id of ev.keysChanged) applyCommit(id); });
    api('GET', '/api/collab/runs-on').then(r => { if (S && r && !r.error) { S.runsOn = r; compute(); document.dispatchEvent(new CustomEvent('slate:regions')); } }).catch(() => {});
    // Who added each cell: kept by this hub too, so it outlasts the room.
    S.provenance = {};
    api('GET', '/api/collab/provenance').then(r => { if (S && r && !r.error) { S.provenance = { ...r, ...S.provenance }; decorate(); } }).catch(() => {});
    S.meta.observe(ev => {
      const add = {};
      for (const id of ev.keysChanged) { const by = (S.meta.get(id) || {}).by; if (by && !S.provenance[id]) add[id] = S.provenance[id] = by; }
      if (Object.keys(add).length && !HOSTED) api('POST', '/api/collab/provenance', { cells: add }).catch(() => {});
    });
    S.texts.observeDeep(evs => {
      if (!S.base || evs.every(e => e.transaction.local)) return;
      for (const e of evs) { const id = e.path && e.path[0]; if (typeof id === 'string') previewSoon(id); }
      bindAll();
    });
    const roomChanged = ev => { if (S.order.length > 0) doneWaiting(); if (!ev.transaction.local && S.base) reconcileSoon(); };
    S.order.observe(roomChanged);
    S.meta.observe(roomChanged);
    ui.say('Joining ' + t.room + '…');
    whenSynced(function begin() {
      if (!S) return;
      // An empty room is started by the carrier among this hub's pages; the others take it from there.
      if (S.order.length === 0 && !carrier()) { setTimeout(begin, 200); return; }
      const empty = cells().length === 0;
      const started = seed();
      if (!started) adopt();
      ui.say(started && !empty ? 'You started the room from this copy.' : '');
      if (empty && S.order.length === 0 && !HOSTED) waitForRoom(t.hub_starting === true);
      bindAll();
      reconcile();
    });
  }

  // Colours are settled on each screen: everyone sees themselves in the colour they chose (or their
  // name's), and the others in theirs unless that one is already shown here (their own, or someone's
  // there before them), when they are shown in the free colour farthest in hue from those shown. The
  // colour a person sends stays in `sent`; `color`, which the editors' cursors read, is this screen's.
  const hue = c => { const [r, g, b] = [1, 3, 5].map(i => parseInt(c.slice(i, i + 2), 16) / 255), mx = Math.max(r, g, b), d = mx - Math.min(r, g, b);
                     return d === 0 ? 0 : (60 * (mx === r ? ((g - b) / d + 6) % 6 : mx === g ? (b - r) / d + 2 : (r - g) / d + 4)); };
  const apart = (a, b) => { const x = Math.abs(hue(a) - hue(b)); return Math.min(x, 360 - x); };
  const farthest = shown => COLORS.filter(c => !shown.includes(c))
    .sort((a, b) => Math.min(...shown.map(u => apart(b, u))) - Math.min(...shown.map(u => apart(a, u))))[0];
  function recolor() {
    if (!S) return;
    const me = S.awareness.clientID, myName = (S.awareness.getLocalState().user || {}).name;
    const others = [...S.awareness.getStates()].filter(([c, st]) => c !== me && st && st.user);
    for (const [, st] of others) if (!st.user.sent) st.user = { ...st.user, sent: st.user.color };
    others.sort(([ca, a], [cb, b]) => (a.user.since || 0) - (b.user.since || 0) || ca - cb);
    const shown = [S.pref], byName = new Map([[myName, S.pref]]);   // another tab of the same person: one colour
    for (const [, st] of others) {
      const u = st.user;
      let color = byName.get(u.name);
      if (!color) {
        color = shown.includes(u.sent) ? (farthest(shown) || u.sent) : u.sent;
        shown.push(color); byName.set(u.name, color);
      }
      if (u.color !== color) st.user = { ...u, color, colorLight: color + '33' };
    }
  }

  function leave() {
    sessionStorage.removeItem(inRoomKey());
    if (!S) return;
    doneWaiting();
    document.getElementById('cw-source')?.remove();
    const s = S;
    S = null;
    inRoom(false);
    bindAll();                         // editors let go of the shared texts
    s.provider.close();
    clearInterval(s.hubTimer);
    if (s.cardTimer) clearInterval(s.cardTimer);
    api('POST', '/api/collab/leave').catch(() => {});
    s.awareness.destroy();
    s.doc.destroy();
    chatReset();
    if (CHAT.el) CHAT.el.style.display = 'none';
    CHAT.open = false;
    chatButton();
    decorate();
    ui.render();
  }

  // ── The chat: the project's, kept by its knowledge base (project_chat.jl) ─────────────────────────
  // This notebook's thread and its project's own, over the room's socket: written as the person the
  // ticket is for. A panel of its own, built once and added to as messages come, so what is being
  // typed is never drawn over. The toolbar's chat button shows what is unread.
  const CHAT = { open: false, thread: 'notebook', cell: '', el: null,
                 msgs: { notebook: new Map(), project: new Map() }, more: { notebook: false, project: false }, unread: { notebook: 0, project: 0 } };
  const chatKey = th => th === '' ? 'project' : 'notebook';
  const wire = k => k === 'project' ? '' : 'notebook';
  function chatReset() {
    CHAT.msgs = { notebook: new Map(), project: new Map() };
    CHAT.more = { notebook: false, project: false };
    CHAT.unread = { notebook: 0, project: 0 };
    CHAT.cell = '';
  }
  function chatHistory(k, before = 0) { if (S) S.provider.sendSig({ type: 'chat-history', thread: wire(k), before }); }
  // Whether this page's person wrote it, or an agent for them.
  const chatMine = m => !!(S && S.name) && (m.author === S.name || m.author === 'Claude for ' + S.name);
  function onChat(m) {
    if (!S) return;
    if (m.type === 'chat-history') {
      const k = chatKey(m.thread);
      for (const x of m.messages || []) CHAT.msgs[k].set(x.id, x);
      CHAT.more[k] = !!m.more;
      if (m.unread) CHAT.unread = { project: m.unread.project || 0, notebook: m.unread.notebook || 0 };
    } else if (m.type === 'chat' || m.type === 'chat-deleted') {
      const x = m.message, k = chatKey(x.thread), had = CHAT.msgs[k].has(x.id);
      CHAT.msgs[k].set(x.id, x);
      if (m.type === 'chat' && !had && !chatMine(x)) {
        CHAT.unread[k]++;
        if (!(CHAT.open && CHAT.thread === k && !document.hidden) && window.toast)
          window.toast(`${x.author}: ${x.text.length > 120 ? x.text.slice(0, 120) + '…' : x.text}`, 5000);
      }
    } else if (m.type === 'chat-error') { window.toast && window.toast(m.error || 'The chat refused that', 6000, 'error'); }
    chatSeen();
    chatDraw();
  }
  // What the person can see now is read.
  function chatSeen() {
    const k = CHAT.thread;
    if (!S || !CHAT.open || document.hidden || !CHAT.unread[k]) return;
    const last = Math.max(0, ...CHAT.msgs[k].keys());
    if (last) S.provider.sendSig({ type: 'chat-seen', thread: wire(k), id: last });
    CHAT.unread[k] = 0;
  }
  document.addEventListener('visibilitychange', () => { chatSeen(); chatDraw(); });
  function chatPanel() {
    if (CHAT.el) return CHAT.el;
    const el = CHAT.el = document.createElement('div');
    el.id = 'cw-chat';
    el.style.display = 'none';
    el.innerHTML = '<div class="cw-head"><span class="cw-title">Chat</span><div class="slate-seg cw-chat-seg">' +
      '<button type="button" data-th="notebook" title="About this notebook: its people, here and on the project page">This notebook<b></b></button>' +
      '<button type="button" data-th="project" title="Everyone in the project">Project<b></b></button></div>' +
      '<button class="cw-x" data-act="close" title="Close">✕</button></div>' +
      '<div class="cw-chat-list"></div>' +
      '<form class="cw-chat-form"><textarea class="cw-in" rows="2" maxlength="4000" placeholder="Message (Enter sends, Shift+Enter a new line)"></textarea>' +
      '<div class="cw-chat-row"><span class="cw-chat-cell"></span><button class="cw-btn" type="submit">Send</button></div></form>';
    document.body.appendChild(el);
    el.querySelector('[data-act="close"]').onclick = () => chatToggle(false);
    el.querySelectorAll('[data-th]').forEach(b => b.onclick = () => { CHAT.thread = b.dataset.th; chatSeen(); chatDraw(true); });
    const ta = el.querySelector('textarea'), form = el.querySelector('form');
    ta.onkeydown = e => { if (e.key === 'Enter' && !e.shiftKey && !e.isComposing) { e.preventDefault(); form.requestSubmit(); } };
    form.onsubmit = e => {
      e.preventDefault();
      const text = ta.value.trim();
      if (!text || !S) return;
      S.provider.sendSig({ type: 'chat', thread: wire(CHAT.thread), text, cell: CHAT.thread === 'notebook' ? CHAT.cell : '' });
      ta.value = ''; CHAT.cell = '';
      chatDraw(true);
    };
    // A press in the list: a cell it names, the earlier messages, a message of one's own to delete.
    el.querySelector('.cw-chat-list').onclick = e => {
      const c = e.target.closest('[data-cell]'); if (c) return goCell(c.dataset.cell);
      if (e.target.closest('[data-earlier]')) return chatHistory(CHAT.thread, Math.min(...CHAT.msgs[CHAT.thread].keys()));
      const d = e.target.closest('[data-del]'); if (d && S) S.provider.sendSig({ type: 'chat-delete', id: Number(d.dataset.del) });
    };
    el.querySelector('.cw-chat-cell').onclick = e => { if (e.target.closest('[data-uncell]')) { CHAT.cell = ''; chatDraw(); } };
    return el;
  }
  function goCell(id) {
    const cell = document.querySelector('.cell[data-cid="' + CSS.escape(id) + '"]');
    if (!cell) { window.toast && window.toast('This copy has no cell ' + id, 4000); return; }
    cell.scrollIntoView({ behavior: 'smooth', block: 'center' });
    cell.classList.add('cw-flash');
    setTimeout(() => cell.classList.remove('cw-flash'), 1600);
  }
  function chatDraw(scroll = false) {
    chatButton();
    const el = CHAT.el;
    if (!el || !CHAT.open) return;
    const k = CHAT.thread, list = el.querySelector('.cw-chat-list');
    el.querySelectorAll('[data-th]').forEach(b => {
      b.classList.toggle('on', b.dataset.th === k);
      const n = CHAT.unread[b.dataset.th];
      b.querySelector('b').textContent = n ? ' ' + n : '';
    });
    const atEnd = list.scrollHeight - list.scrollTop - list.clientHeight < 40;
    const ms = [...CHAT.msgs[k].values()].sort((a, b) => a.id - b.id);
    const when = s => { const d = new Date(s); return isNaN(d) ? '' : d.toLocaleString([], { month: 'short', day: 'numeric', hour: '2-digit', minute: '2-digit' }); };
    list.innerHTML = (CHAT.more[k] ? '<button class="cw-chat-earlier" data-earlier="1">Earlier messages</button>' : '') +
      (ms.length ? '' : `<div class="cw-chat-empty">No messages ${k === 'notebook' ? 'about this notebook' : 'in ' + esc(S ? S.project : '')} yet.</div>`) +
      ms.map(m => `<div class="cw-chat-msg${chatMine(m) ? ' mine' : ''}${m.deleted ? ' deleted' : ''}"><div class="cw-chat-meta"><b>${esc(m.author)}</b>` +
        (m.cell ? `<button class="cw-chat-cellref" data-cell="${esc(m.cell)}" title="Go to the cell">${esc(m.cell)}</button>` : '') +
        `<span>${esc(when(m.sent_at))}</span>` +
        (chatMine(m) && !m.deleted ? `<button class="cw-chat-del" data-del="${m.id}" title="Delete">✕</button>` : '') +
        `</div><div class="cw-chat-text">${m.deleted ? 'Deleted' : esc(m.text)}</div></div>`).join('');
    if (scroll || atEnd) list.scrollTop = list.scrollHeight;
    el.querySelector('.cw-chat-cell').innerHTML = CHAT.cell && k === 'notebook'
      ? `About cell <b>${esc(CHAT.cell)}</b> <button type="button" class="cw-x" data-uncell="1" title="Not about a cell">✕</button>` : '';
  }
  function chatToggle(open = !CHAT.open) {
    CHAT.open = open && !!S;
    const el = chatPanel();
    el.style.display = CHAT.open ? '' : 'none';
    if (CHAT.open) { chatSeen(); chatDraw(true); el.querySelector('textarea').focus(); }
    chatButton();
  }
  // "Discuss": the chat on this notebook's thread, about cell `id`.
  function chatAbout(id) { CHAT.thread = 'notebook'; CHAT.cell = id; chatToggle(true); chatDraw(true); }
  const CHAT_ICON = '<svg width="14" height="14" viewBox="0 0 24 24" fill="currentColor" aria-hidden="true"><path d="M20 2H4a2 2 0 0 0-2 2v18l4-4h14a2 2 0 0 0 2-2V4a2 2 0 0 0-2-2Z"/></svg>';
  function chatButton() {
    let b = document.getElementById('cowrite-chat');
    if (!S) { if (b) b.remove(); return; }
    if (!b) {
      const st = document.getElementById('cowrite-status');
      if (!st) return;
      b = document.createElement('button');
      b.id = 'cowrite-chat';
      b.onmousedown = e => e.preventDefault();
      b.onclick = e => { e.stopPropagation(); chatToggle(); };
      st.insertAdjacentElement('afterend', b);
    }
    const n = CHAT.unread.notebook + CHAT.unread.project;
    const html = CHAT_ICON + (n ? `<b>${n > 99 ? '99+' : n}</b>` : '');
    if (b.innerHTML !== html) b.innerHTML = html;
    b.title = n ? `Chat: ${n} unread` : `Chat with ${S.project || 'the project'}'s people`;
    b.classList.toggle('on', CHAT.open);
  }

  // The hubs this one is connected to (collab_hub.jl): the channels code and values will travel over.
  function hubRows() {
    const h = S && S.hubs;
    if (!h || !h.peers || !h.peers.length) return '';
    const vouch = x => x.vouched ? `<small title="The knowledge base vouches for this hub's key as ${esc(x.vouched)}'s">✓ key</small>`
                                 : (x.key ? '<small title="Its key is not one the knowledge base vouches for">key not vouched</small>' : '');
    const row = x => `<tr><td>${esc(x.name || x.id)} ${vouch(x)}</td><td>${esc(x.state === 'open' ? `direct ${x.local}↔${x.remote}` : x.state)}` +
                     `${x.rtt_ms != null ? ' <small>· ' + esc(x.rtt_ms) + ' ms</small>' : ''}</td></tr>`;
    // Who may run code on this hub's worker without asking, each with a button to take it back.
    const allowed = (h.allowed || []).map(a => `<tr><td>${esc(a.name)}</td><td>${a.always ? 'anything' : esc(a.codes) + (a.codes === 1 ? ' code' : ' codes')}` +
      ` <button class="cw-x" data-disallow="${esc(a.key)}" data-who="${esc(a.who || '')}" title="Take it back: ${esc(a.name)} is asked again">✕</button></td></tr>`).join('');
    return '<table class="cw-peers"><tr><th>Hub</th><th>Reached</th></tr>' + h.peers.map(row).join('') + '</table>' +
      (allowed ? '<table class="cw-peers"><tr><th>Runs on your worker</th><th>Allowed</th></tr>' + allowed + '</table>' : '');
  }
  // A hub that restarted has left the room while this page stayed in it: a ticket asked for again
  // (which the hub takes as joining) puts it back.
  // The hub says when the room's hubs, or the asks on it, changed.
  window.onCollabHubs = () => { if (S) pollHubs(); };
  async function pollHubs() {
    if (!S) return;
    try {
      S.hubs = await api('GET', '/api/collab/hubs');
      const here = (S.hubs.peers || []).filter(x => x.state === 'open' && x.vouched).map(x => x.key).sort().join(',');
      // Where cells run comes with the room's hubs: on a hosted hub it is the notebook's, and another may change it.
      const where = JSON.stringify(S.hubs.runs_on || {});
      if (S.hubs.runs_on && where !== JSON.stringify(S.runsOn || {})) S.runsOn = S.hubs.runs_on;
      if (here !== S.peopleHere || where !== S.whereSeen) { S.peopleHere = here; S.whereSeen = where; document.dispatchEvent(new CustomEvent('slate:regions')); }
      if (!HOSTED && S && S.base && S.hubs && S.hubs.room !== S.room && !S.rejoiningHub) {
        S.rejoiningHub = true;
        try { await api('POST', '/api/collab/ticket', { kb: S.kb, project: S.project }); } finally { if (S) S.rejoiningHub = false; }
      }
      ui.render();
      compute();
    } catch (_) {}
  }

  // ── The panel ───────────────────────────────────────────────────────────────────────────────────
  const ui = {
    el: null, msg: '', signinKb: null, tokenFor: null,
    open() {
      if (!this.el) {
        this.el = document.createElement('div');
        this.el.id = 'collabpanel';
        document.body.appendChild(this.el);
        // Drawn again on every poll (its counts move), but not under a press: a button replaced between
        // the press and the release would lose its click.
        this.el.addEventListener('pointerdown', () => { this.pressing = true; });
        document.addEventListener('pointerup', () => {
          if (!this.pressing) return;
          this.pressing = false;
          setTimeout(() => this.render(), 0);
        }, true);
      }
      this.el.style.display = '';
      this.render();
    },
    close() { if (this.el) this.el.style.display = 'none'; },
    // `tokenFor`: the join that failed for want of a token, tried again once one is given.
    say(msg, signinKb = null, tokenFor = null) { this.msg = msg; this.signinKb = signinKb; this.tokenFor = tokenFor; this.render(); },
    render() {
      const el = this.el; if (!el || el.style.display === 'none' || this.pressing) return;
      const sock = S && S.provider ? S.provider.sockState : '';
      const head = '<div class="cw-head">' +
        (S ? `<span class="cw-dot ${sock === 'open' ? 'ok' : sock === 'closed' ? 'bad' : 'wait'}" title="signaling ${esc(sock)}"></span>` : '') +
        '<span class="cw-title">Write together</span><button class="cw-x" data-act="close" title="Close">✕</button></div>';
      const msg = this.msg ? `<div class="cw-msg">${esc(this.msg)}</div>` : '';
      const signin = (this.signinKb ? `<div class="cw-actions"><button class="cw-btn go" data-act="signin">Sign in to ${esc(this.signinKb)}</button></div>` : '') +
        (this.tokenFor ? `<label class="cw-field"><span class="cw-label">API token for ${esc(this.tokenFor.kb)}</span>` +
                         '<input class="cw-in" data-f="token" type="password" autocomplete="off"></label>' +
                         '<div class="cw-actions"><button class="cw-btn go" data-act="token">Save and join</button></div>' : '');
      if (!S) {
        const v = saved(), mode = v.mode || 'auto';
        el.innerHTML = head + '<div class="cw-body">' +
          `<label class="cw-field"><span class="cw-label">Knowledge base</span><input class="cw-in" data-f="kb" value="${esc(v.kb || 'http://localhost:8000')}"></label>` +
          `<label class="cw-field"><span class="cw-label">Project</span><input class="cw-in" data-f="project" value="${esc(v.project || '')}"></label>` +
          '<div class="cw-field"><span class="cw-label">Connect</span><div class="slate-seg">' +
          ['auto', 'direct', 'relay'].map(m => `<button type="button" data-mode="${m}"${m === mode ? ' class="on"' : ''}>${m}</button>`).join('') +
          `</div><input type="hidden" data-f="mode" value="${esc(mode)}"></div>` +
          '<div class="cw-actions"><button class="cw-btn go" data-act="join" title="The first in starts the room from this copy; the others take its cells">Join</button></div>' +
          msg + signin + '</div>';
        el.querySelectorAll('[data-mode]').forEach(b => b.onclick = () => {
          el.querySelector('[data-f="mode"]').value = b.dataset.mode;
          el.querySelectorAll('[data-mode]').forEach(x => x.classList.toggle('on', x === b));
        });
      } else {
        const p = S.provider, states = S.awareness.getStates();
        const userOf = peer => { for (const c of peer.clients) { const st = states.get(c); if (st && st.user) return st.user; } return null; };
        const rows = [...p.peers.values()].map(peer => {
          const u = userOf(peer), who = u ? u.name : peer.id;
          const cls = peer.state === 'direct' ? 'ok' : peer.state === 'relay' ? 'wait' : peer.state === 'lost' ? 'bad' : '';
          const how = peer.state === 'direct' ? `direct <small>${esc(peer.kind || '')}${peer.rtt != null ? ' · ' + peer.rtt + ' ms' : ''}</small>` : esc(peer.state);
          return `<tr><td>${u ? `<span style="color:${esc(u.color)}">●</span> ` : ''}${esc(who)}</td>` +
                 `<td><span class="cw-how"><span class="cw-dot ${cls}"></span>${how}</span></td>` +
                 `<td class="n">${peer.direct} / ${peer.relayed}</td></tr>`;
        }).join('') || '<tr><td class="none" colspan="3">No peers</td></tr>';
        const people = [];
        states.forEach((st, c) => {
          if (!st || !st.user) return;
          const me = c === S.awareness.clientID, n = String(st.user.name || '?');
          people.push(`<span class="cw-person" style="--c:${esc(st.user.color || '#888')}"><i>${esc(n.charAt(0).toUpperCase())}</i>` +
                      `${esc(n)}${me ? ' <small>you</small>' : ''}</span>`);
        });
        // Others of the project in another room: a copy whose document id differs is a different room.
        const elsewhere = (S.others || []).filter(r => r.room !== S.room).flatMap(r => r.people.map(x => `${x.name} (${r.document.slice(0, 8)}…)`));
        el.innerHTML = head + '<div class="cw-body">' +
          `<div class="cw-room" title="Project and this notebook's document id">${esc(S.room)}</div>` +
          '<div class="cw-stats">' +
          `<span class="cw-chip"><b>${esc(S.mode)}</b></span>` +
          `<span class="cw-chip">signaling <b>${esc(p.sockState)}</b></span>` +
          `<span class="cw-chip"><b>${S.order.length}</b> cells in the room</span>` +
          (S.unshared.size ? `<span class="cw-chip warn"><b>${S.unshared.size}</b> here not shared</span>` : '') + '</div>' +
          `<div class="cw-field"><span class="cw-label">In the room</span><div class="cw-people">${people.join('') || '—'}</div></div>` +
          `<div class="cw-field"><span class="cw-label">Your colour</span><div class="cw-swatches">` +
          COLORS.map(c => `<button type="button" data-color="${c}" style="--c:${c}"${c === S.pref ? ' class="on"' : ''}></button>`).join('') +
          '</div></div>' +
          (HOSTED ? '' : `<div class="cw-field"><span class="cw-label">This notebook on ${esc(S.kb)}</span><div class="cw-card">` +
            `<label>Seen <select data-card="show">${[['', 'as its people choose'], ['off', 'not listed'], ['visible', 'visible'], ['details', 'with details']]
              .map(([v, l]) => `<option value="${v}"${((S.card || {}).show || '') === v ? ' selected' : ''}>${l}</option>`).join('')}</select></label>` +
            `<label>Joined <select data-card="drop_in">${[['', 'as its people choose'], ['no', 'no'], ['ask', 'ask first'], ['open', 'open']]
              .map(([v, l]) => `<option value="${v}"${((S.card || {}).drop_in || '') === v ? ' selected' : ''}>${l}</option>`).join('')}</select></label>` +
            '</div></div>') +
          (elsewhere.length ? `<div class="cw-msg warn" title="A copy with another document id is another room">In another copy's room: ${esc(elsewhere.join(', '))}</div>` : '') +
          '<table class="cw-peers"><tr><th>Peer</th><th>Reached</th><th class="n" title="Messages received directly / through the relay">Msgs</th></tr>' +
          rows + '</table>' + hubRows() +
          msg + '<div class="cw-actions"><button class="cw-btn leave" data-act="leave">Leave</button></div></div>';
      }
      el.querySelectorAll('[data-color]').forEach(b => b.onclick = () => {
        const color = b.dataset.color, u = S.awareness.getLocalState().user;
        localStorage.setItem('slateCollabColor', S.pref = color);
        S.awareness.setLocalStateField('user', { ...u, color, colorLight: color + '33' });
        this.render();
      });
      el.querySelectorAll('[data-act]').forEach(b => b.onclick = () => this.act(b.dataset.act));
      el.querySelectorAll('[data-card]').forEach(x => x.onchange = () => setCard(x.dataset.card, x.value));
      el.querySelectorAll('[data-disallow]').forEach(b => b.onclick = async () => { await api('POST', '/api/collab/disallow', { key: b.dataset.disallow, who: b.dataset.who || '' }); pollHubs(); });
    },
    field(f) { const i = this.el.querySelector(`[data-f="${f}"]`); return i ? i.value.trim() : ''; },
    async act(a) {
      if (a === 'close') return this.close();
      if (a === 'leave') return leave();
      if (a === 'token') {
        const j = this.tokenFor, token = this.field('token');
        if (!j || !token) return;
        const r = await api('POST', '/api/collab/token', { kb: j.kb, token });
        if (!r || !r.ok) return this.say((r && r.error) || 'The token was not kept');
        return join(j);
      }
      if (a === 'signin') {
        const r = await api('POST', '/api/collab/signin', { kb: this.signinKb });
        if (r && r.to) window.open(r.to, '_blank'); else this.say((r && r.error) || 'Signing in failed');
        return;
      }
      if (HOSTED) return join({ mode: this.field('mode') || 'auto' });
      const kb = this.field('kb').replace(/\/+$/, ''), project = this.field('project').toUpperCase(), mode = this.field('mode') || 'auto';
      if (!kb || !project) return this.say('Give the knowledge base and the project');
      join({ kb, project, mode });
    },
  };
  window.openCollab = () => window.slateMeMenu();
  window.slateCollab = { join, leave, get session() { return S; } };

  // A tab in a room goes back into it after a reload, once the notebook has loaded; Leave stops that.
  (function rejoin() {
    let r = null;
    // Opened to join a room (the hub's /collab/join): its knowledge base and project are in the address.
    const q = new URLSearchParams(location.search);
    let fromLink = false;
    if (q.get('collab_kb') && q.get('collab_project')) {
      fromLink = true;
      r = { kb: q.get('collab_kb'), project: q.get('collab_project'), mode: 'auto' };
      // A notebook made for a project's chosen people (the front page's New notebook): who they are.
      if (q.has('collab_members')) r.members = q.get('collab_members').split(',').filter(Boolean).map(Number);
      q.delete('collab_kb'); q.delete('collab_project'); q.delete('collab_members');
      history.replaceState(null, '', location.pathname + (q.toString() ? '?' + q : '') + location.hash);
    }
    // A copy opened to join a room starts empty: it waits for the page, not for a cell of its own.
    const loaded = () => typeof api === 'function' && (fromLink || cells().length > 0);
    // On a hosted hub every notebook is its project's, and its page goes into its room.
    if (HOSTED) { const go = () => (loaded() ? join({ mode: 'auto' }) : setTimeout(go, 300)); return go(); }
    try { r = r || JSON.parse(sessionStorage.getItem(inRoomKey()) || 'null'); } catch (_) {}
    if (r && r.kb && r.project) { const go = () => (loaded() ? join(r) : setTimeout(go, 300)); return go(); }
    // Opened afresh: a notebook its person keeps shared goes back into its room, when this hub is signed
    // in at its knowledge base (collab.jl's record of it).
    const fresh = async () => {
      if (!loaded()) return setTimeout(fresh, 300);
      const rec = await api('GET', '/api/collab/record').catch(() => null);
      if (!rec || !rec.joined || !rec.kb || !rec.project || S) return;
      const kbs = await (window.slateKbs ? window.slateKbs() : Promise.resolve([])).catch(() => []);
      if (kbs.some(k => k.url === rec.kb && k.signed_in)) join({ kb: rec.kb, project: rec.project, mode: 'auto' });
    };
    fresh();
  })();
})();

// ── This hub's knowledge bases (Settings) ─────────────────────────────────────────────────────────
// The knowledge bases its person belongs to, kept with the hub (collab.jl): each with whether the hub
// is signed in there and as whom, signing in (in a new tab, by the site's own page), and taking one
// off, which signs out there too.
(() => {
  const esc = s => window.slateEscHtml(s == null ? '' : String(s));
  const call = async (method, path, body) => {
    const r = await fetch(path, { method, headers: { 'Content-Type': 'application/json' }, body: body ? JSON.stringify(body) : undefined });
    return r.json();
  };
  window.slateKbs = () => call('GET', '/api/kbs').then(r => (r && r.kbs) || []);
  window.slateKbsSettings = async (el) => {
    if (!el) return;
    const list = el.querySelector('.kblist'), note = el.querySelector('.kbmsg'), input = el.querySelector('[data-kbadd]');
    const draw = (kbs, msg) => {
      list.innerHTML = kbs.map(k => `<div class="kbrow"><span class="kburl" title="${esc(k.url)}">${esc(k.url.replace(/^https?:\/\//, ''))}</span>` +
        (k.signed_in ? `<span class="pubdim">signed in${k.name ? ' as ' + esc(k.name) : ''}</span>`
                     : `<button class="cw-btn go" data-signin="${esc(k.url)}">Sign in</button>`) +
        (k.error ? `<span class="pubdim" title="${esc(k.error)}">${_ic('alert', 'warn')} it did not answer</span>` : '') +
        `<button class="cw-btn" data-remove="${esc(k.url)}" title="Take it off, and sign out there">Remove</button></div>`).join('');
      note.textContent = msg || '';
      list.querySelectorAll('[data-signin]').forEach(b => b.onclick = async () => {
        const r = await call('POST', '/api/kbs/signin', { kb: b.dataset.signin });
        if (r && r.to) { window.open(r.to, '_blank', 'noopener'); watch(); } else draw(kbs, (r && r.error) || 'Could not start signing in');
      });
      list.querySelectorAll('[data-remove]').forEach(b => b.onclick = async () => {
        const r = await call('POST', '/api/kbs', { remove: b.dataset.remove });
        draw((r && r.kbs) || kbs, r && r.error);
      });
    };
    const add = async () => {
      const v = input.value.trim(); if (!v) return;
      const r = await call('POST', '/api/kbs', { add: v });
      if (r && r.kbs) input.value = '';
      draw((r && r.kbs) || [], r && r.error);
    };
    el.querySelector('[data-add]').onclick = add;
    input.onkeydown = e => { if (e.key === 'Enter') add(); };
    // After a sign-in tab is opened: ask again until it is done there, for a few minutes at most.
    let watching = null;
    const watch = () => {
      clearInterval(watching);
      const t0 = Date.now();
      watching = setInterval(async () => {
        if (!document.body.contains(el) || Date.now() - t0 > 300000) return clearInterval(watching);
        const kbs = await window.slateKbs().catch(() => null);
        if (kbs) { draw(kbs); if (kbs.every(k => k.signed_in)) clearInterval(watching); }
      }, 2500);
    };
    draw(await window.slateKbs().catch(() => []));
  };
})();
