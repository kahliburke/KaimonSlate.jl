// A hosted hub's front page (the one a knowledge base keeps for a project): the project's notebooks,
// newest first, each with who has it open, and a new one made from a title. The path box, the
// browser's recent paths, and the hub's sites, remote machines and publishing are for a hub of one's
// own, so they are put away here.
(() => {
  const box = document.getElementById('hostednbs');
  if (!box) return;
  const esc = s => window.slateEscHtml(s == null ? '' : String(s));
  const ago = t => { const s = Math.max(0, Date.now() / 1000 - t); return s < 90 ? 'just now' : s < 3600 ? Math.round(s / 60) + 'm ago'
                     : s < 86400 ? Math.round(s / 3600) + 'h ago' : Math.round(s / 86400) + 'd ago'; };
  let shown = false;
  async function load() {
    const r = await fetch('/api/hosted/notebooks', { cache: 'no-store' }).then(x => x.json()).catch(() => null);
    if (!r || !r.hosted) return;
    if (!shown) {
      shown = true;
      document.body.classList.add('hosted');
      box.innerHTML = `<h2 class="sect">${esc(r.project ? r.project + "'s notebooks" : 'Notebooks')}</h2>` +
        '<div class="hnnew"><input id="hntitle" type="text" placeholder="A new notebook\'s title" autocomplete="off" spellcheck="false">' +
        '<button id="hncreate" class="wkbtn wkbtn-go">New notebook</button><span id="hnmsg" class="hnmsg"></span></div><div id="hnlist" class="hnlist"></div>';
      const go = async () => {
        const t = document.getElementById('hntitle').value.trim();
        if (!t) return;
        const res = await fetch('/api/hosted/new', { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify({ title: t }) })
          .then(x => x.json()).catch(() => null);
        if (res && res.url) location.href = res.url;
        else document.getElementById('hnmsg').textContent = (res && res.error) || 'Could not make it';
      };
      document.getElementById('hncreate').onclick = go;
      document.getElementById('hntitle').onkeydown = e => { if (e.key === 'Enter') go(); };
      if (location.hash === '#new') document.getElementById('hntitle').focus();   // from the project's page's New notebook
    }
    const list = document.getElementById('hnlist');
    list.innerHTML = r.notebooks.length ? r.notebooks.map(n => `<a class="hnrow" href="${n.open ? '/n/' + encodeURIComponent(n.open) : '#'}" data-path="${esc(n.path)}">` +
        `<span class="hntitle">${esc(n.title || n.name)}</span><span class="hnname">${esc(n.name)}</span>` +
        `<span class="hnwho">${n.people.length ? '<span class="wkdot"></span>' + esc(n.people.join(', ')) : ''}</span>` +
        `<span class="hnwhen">${esc(ago(n.changed))}</span></a>`).join('')
      : '<p class="empty">No notebooks yet: give the first one a title above.</p>';
    list.querySelectorAll('.hnrow').forEach(a => a.onclick = e => {
      if (a.getAttribute('href') !== '#') return;
      e.preventDefault();
      fetch('/api/open', { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify({ path: a.dataset.path }) })
        .then(x => x.json()).then(d => { if (d && d.url) location.href = d.url; }).catch(() => {});
    });
  }
  load();
  setInterval(() => { if (!document.hidden) load(); }, 15000);
})();
