// Working now, on the hub's front page: the notebooks people of this person's projects are working on,
// at each knowledge base the hub is signed in to (Settings → Knowledge bases), as its Working now page
// shows them. Each is joined from here in one press: an open one at once, one whose people ask first by
// asking them, and one already open here by opening it. Refreshed while the page is open.
(() => {
  const box = document.getElementById('working');
  if (!box) return;
  const esc = s => window.slateEscHtml(s == null ? '' : String(s));
  const host = u => String(u || '').replace(/^https?:\/\//, '');
  const asks = {};                                      // room → 'waiting' | 'no' | 'gone' | 'error'
  const plural = (n, one, many) => n === 1 ? '1 ' + one : n + ' ' + (many || one + 's');

  // Join card `c` of knowledge base `kb` here: the hub's own join page takes it from there.
  function join(kb, c) {
    const f = document.createElement('form');
    f.method = 'POST'; f.action = '/collab/join';
    for (const [k, v] of Object.entries({ kb, project: c.project, document: c.document, title: c.title || '' })) {
      const i = document.createElement('input'); i.type = 'hidden'; i.name = k; i.value = v; f.appendChild(i);
    }
    document.body.appendChild(f); f.submit();
  }
  async function ask(kb, c) {
    asks[c.room] = 'waiting'; draw();
    const r = await fetch('/api/kbs/knock', { method: 'POST', headers: { 'Content-Type': 'application/json' },
                                               body: JSON.stringify({ kb, project: c.project, document: c.document }) }).then(x => x.json()).catch(() => null);
    if (!r || !r.id) { asks[c.room] = 'error'; return draw(); }
    const t0 = Date.now();
    const poll = async () => {
      const a = await fetch('/api/kbs/knock?kb=' + encodeURIComponent(kb) + '&id=' + encodeURIComponent(r.id)).then(x => x.json()).catch(() => null);
      const ans = a && a.answer;
      if (ans === 'yes') { delete asks[c.room]; return join(kb, c); }
      if (ans === 'no' || ans === 'gone' || Date.now() - t0 > 300000) { asks[c.room] = ans === 'no' ? 'no' : 'gone'; return draw(); }
      setTimeout(poll, 2000);
    };
    poll();
  }

  let last = [];
  function card(kb, c, many) {
    const who = (c.people || []).map(p => p.name).concat(c.others ? [plural(c.others, 'other')] : []).join(', ');
    const outline = c.details && c.details.outline && c.details.outline.length
      ? '<ol class="wkout">' + c.details.outline.slice(0, 5).map(h => `<li>${esc(h)}</li>`).join('') + '</ol>' : '';
    const said = { waiting: 'Asked; waiting for an answer…', no: 'Not this time.', gone: 'Nobody answered.', error: 'Could not ask.' }[asks[c.room]];
    const act = c.here ? `<a class="wkbtn" href="/n/${encodeURIComponent(c.here)}">Open</a>`
              : said ? `<span class="wkdim">${esc(said)}</span>`
              : c.drop_in === 'open' ? `<button class="wkbtn wkbtn-go" data-join="${esc(c.room)}">Join</button>`
              : c.drop_in === 'ask' ? `<button class="wkbtn wkbtn-go" data-ask="${esc(c.room)}">Ask to join</button>` : '';
    return `<div class="wkcard"><div class="wkhead"><span class="wktitle">${esc(c.title || c.document)}</span>` +
      `<span class="wkproj" title="${esc(host(kb))}">${esc(c.project)}</span></div>` +
      `<div class="wkwho"><span class="wkdot"></span>${esc(who)}${many ? ` <span class="wkdim">· ${esc(host(kb))}</span>` : ''}</div>` +
      outline + (act ? `<div class="wkact">${act}</div>` : '') + '</div>';
  }
  function draw() {
    const all = last.flatMap(k => (k.cards || []).map(c => ({ kb: k.url, c })));
    if (!all.length) { box.innerHTML = ''; return; }
    const many = last.length > 1;
    box.innerHTML = '<h2 class="sect">Working now</h2><div class="wkcards">' + all.map(x => card(x.kb, x.c, many)).join('') + '</div>';
    const find = room => all.find(x => x.c.room === room);
    box.querySelectorAll('[data-join]').forEach(b => b.onclick = () => { const x = find(b.dataset.join); x && join(x.kb, x.c); });
    box.querySelectorAll('[data-ask]').forEach(b => b.onclick = () => { const x = find(b.dataset.ask); x && ask(x.kb, x.c); });
  }
  async function load() {
    const r = await fetch('/api/kbs/working?cards=1', { cache: 'no-store' }).then(x => x.json()).catch(() => null);
    if (r && r.kbs) { last = r.kbs; draw(); }
  }
  load();
  setInterval(() => { if (!document.hidden) load(); }, 20000);
})();
