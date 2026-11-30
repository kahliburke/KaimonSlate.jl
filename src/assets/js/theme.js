// ── Slate UI theme ──────────────────────────────────────────────────────────────
// The themes both pages offer (the notebook's Settings and the hub's front page). Each name except
// "midnight", the bare default, has an `html[data-slate-theme="<name>"]` palette block in theme.css.
// `dark` is advisory metadata. Keep this list in sync with those CSS blocks.
const SLATE_UI_THEMES = [
  { name: 'midnight', label: 'Midnight (default)', dark: true },
  { name: 'graphite', label: 'Graphite', dark: true },
  { name: 'nord', label: 'Nord', dark: true },
  { name: 'dracula', label: 'Dracula', dark: true },
  { name: 'solarized-dark', label: 'Solarized Dark', dark: true },
  { name: 'daylight', label: 'Daylight', dark: false },
  { name: 'solarized-light', label: 'Solarized Light', dark: false },
];
const _SLATE_THEME_NAMES = new Set(SLATE_UI_THEMES.map(t => t.name));
function curSlateTheme() {
  const n = localStorage.getItem('slateTheme');
  return (n && _SLATE_THEME_NAMES.has(n)) ? n : 'midnight';
}
function setSlateTheme(name) {
  if (!_SLATE_THEME_NAMES.has(name)) return;
  localStorage.setItem('slateTheme', name);
  if (name === 'midnight') delete document.documentElement.dataset.slateTheme;
  else document.documentElement.dataset.slateTheme = name;
  // Charts read their palette from the CSS vars this just swapped — restyle them to match.
  try { window._onSlateThemeChange && window._onSlateThemeChange(); } catch (_) {}
}
// A theme picked in another tab (a notebook's Settings, the front page's) repaints this one too.
window.addEventListener('storage', e => {
  if (e.key !== 'slateTheme') return;
  const n = curSlateTheme();
  if (n === 'midnight') delete document.documentElement.dataset.slateTheme;
  else document.documentElement.dataset.slateTheme = n;
  try { window._onSlateThemeChange && window._onSlateThemeChange(); } catch (_) {}
});
