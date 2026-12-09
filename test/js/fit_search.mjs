// The live deck and the PDF deck fit a slide with one search: the text scale `s` first, then the
// figure scale `f`, with `f >= (1 + s) / 2` above the text floor. The real `FIT` and `_fitSearch`
// are extracted from slides.js and run on a model slide. The text floor and the figure cap are deck
// settings, and the figure floor and the math floor are fixed in deck_settings.jl: the live deck
// reads all four from the custom properties of the slide, and the slides PDF from its `FIT`.
//
//   node test/js/fit_search.mjs      # exit 0 = pass, 1 = mismatch, 2 = extraction failure
import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { dirname, join } from 'node:path';

const here = dirname(fileURLToPath(import.meta.url));
const src = readFileSync(join(here, '..', '..', 'src', 'assets', 'js', 'slides.js'), 'utf8');
const jl = readFileSync(join(here, '..', '..', 'src', 'deck_settings.jl'), 'utf8');
const toml = readFileSync(join(here, '..', '..', 'src', 'assets', 'deck-settings.toml'), 'utf8');

let bad = 0;
const ok = (cond, m) => { if (!cond) { console.error('fit_search: ' + m); bad++; } };
const grab = (s, re, where) => { const m = s.match(re); if (!m) { console.error('fit_search: ' + re + ' is gone from ' + where); process.exit(2); } return m; };

// `_fitSettings` reads the parameters from the computed style of a slide: a stub gives it the custom
// properties of the deck CSS.
const props = {};
const code = grab(src, /\n  const FIT = [^\n]*/, 'slides.js')[0] + grab(src, /\n  function _fitSettings\([\s\S]*?\n  \}/, 'slides.js')[0] +
  grab(src, /\n  function _fitSearch\([\s\S]*?\n  \}/, 'slides.js')[0];
const { FIT, _fitSettings, _fitSearch } =
  (0, eval)('(function (getComputedStyle) {' + code + '\nreturn { FIT, _fitSettings, _fitSearch }; })')(() => ({ getPropertyValue: k => props[k] }));

// ── the same numbers as the PDF deck ──
// The text floor and the figure cap of the deck settings, the figure floor and the math floor of
// deck_settings.jl. The live deck reads all four from the deck CSS.
const fit = grab(toml, /\n\[fit\]\ntext-floor = ([\d.]+)\nfigure-cap = ([\d.]+)\n/, 'deck-settings.toml');
const fixed = grab(jl, /\nconst _FIT_FIG_FLOOR = ([\d.]+)\nconst _FIT_MATH_FLOOR = ([\d.]+)\n/, 'deck_settings.jl');
Object.assign(props, { '--deck-fit-text-floor': fit[1], '--deck-fit-figure-cap': fit[2],
                       '--deck-fit-figure-floor': fixed[1], '--deck-fit-math-floor': fixed[2] });
_fitSettings({});
ok(FIT.textFloor === +fit[1] && FIT.figCap === +fit[2] && FIT.figFloor === +fixed[1] && FIT.mathFloor === +fixed[2],
   'the fit parameters are not the custom properties of the slide: ' + JSON.stringify(FIT));

// A model slide: text `T` tall at s = 1 and figures `F` tall at f = 1, stacked (or side by side) in
// a body `R` tall. `over` returns the overflow, as `_fitBody` does.
const stacked = (T, F, R) => (s, f) => T * s + F * f - R;
const beside = (T, F, R) => (s, f) => Math.max(T * s, F * f) - R;
const tie = s => (1 + s) / 2;

let r = _fitSearch(stacked(500, 300, 900));
ok(r.s === 1 && r.f === 1 && !r.atFloor, 'a slide that fits keeps full size: ' + JSON.stringify(r));

const tall = stacked(600, 600, 900);
r = _fitSearch(tall);
ok(r.s >= FIT.textFloor && r.s < 1 && r.f >= tie(r.s) && !r.atFloor, 'a tall slide shrinks above the floor: ' + JSON.stringify(r));
ok(tall(r.s, r.f) <= 1, 'the result fits');
ok(tall(r.s + 0.01, tie(r.s + 0.01)) > 1, 'the text scale is the largest that fits (6 steps): ' + r.s);

r = _fitSearch(stacked(600, 1200, 900));
ok(r.s === FIT.textFloor && r.f < tie(r.s) && r.f >= FIT.figFloor && !r.atFloor,
   'at the text floor the figures shrink below the tie: ' + JSON.stringify(r));

r = _fitSearch(stacked(1600, 400, 900));
ok(r.s === FIT.textFloor && r.f === FIT.figFloor && r.atFloor, 'a slide that cannot fit is at the floor: ' + JSON.stringify(r));

r = _fitSearch(stacked(2000, 0, 900));
ok(r.atFloor && r.f === 1, 'at the floor, figures that gain nothing keep full size: ' + JSON.stringify(r));

r = _fitSearch(beside(1200, 500, 900));
ok(r.s < 1 && r.f === 1 && !r.atFloor, 'a figure beside a taller column of text keeps full size: ' + JSON.stringify(r));

// Fixed text (`fit.text = "fixed"`) is a text floor of 1: the text keeps full size, the figures still
// get smaller, and a slide that its figures cannot save is at the floor.
props['--deck-fit-text-floor'] = '1';
_fitSettings({});
r = _fitSearch(stacked(600, 600, 900));
ok(r.s === 1 && r.f < 1 && r.f >= FIT.figFloor && !r.atFloor, 'with fixed text the figures shrink: ' + JSON.stringify(r));
r = _fitSearch(stacked(1000, 300, 900));
ok(r.s === 1 && r.atFloor, 'with fixed text a slide of too much text is at the floor: ' + JSON.stringify(r));

if (bad) process.exit(1);
console.log('fit_search: ok');
