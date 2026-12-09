// The live deck gives a table in a `::: {.table widths="…"}` fence the column widths that Typst gives
// it in the slides PDF (`base-table`). The real `_colWidths` is extracted from slides.js and run on
// widths in em.
//
//   node test/js/table_widths.mjs      # exit 0 = pass, 1 = mismatch, 2 = extraction failure
import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { dirname, join } from 'node:path';

const here = dirname(fileURLToPath(import.meta.url));
const src = readFileSync(join(here, '..', '..', 'src', 'assets', 'js', 'slides.js'), 'utf8');
const m = src.match(/\n  function _colWidths\([\s\S]*?\n  \}/);
if (!m) { console.error('table_widths: _colWidths is gone from slides.js'); process.exit(2); }
const _colWidths = (0, eval)('(function () {' + m[0] + '\nreturn _colWidths; })')();

let bad = 0;
const near = (a, b) => a.length === b.length && a.every((x, i) => Math.abs(x - b[i]) < 1e-9);
const ok = (cond, msg) => { if (!cond) { console.error('table_widths: ' + msg); bad++; } };

// The `auto` column takes its content width, and the numbers share the rest in proportion.
let r = _colWidths(['auto', '3', '1'], [5, 2, 2], 25);
ok(near(r.w, [5, 15, 5]) && r.wrap.every(x => !x), 'auto and numbers: ' + JSON.stringify(r));

// `auto` columns wider than the table: the numbers get 0. A column narrower than an equal share keeps
// its width; the other columns share the rest equally and wrap (Typst 0.14 gives 2, 4, 4, 0 cm for
// columns of 2, 5 and 6 cm in a 10 cm table).
r = _colWidths(['auto', 'auto', 'auto', '1'], [2, 5, 6, 0], 10);
ok(near(r.w, [2, 4, 4, 0]) && JSON.stringify(r.wrap) === '[false,true,true,false]', 'auto wider than the table: ' + JSON.stringify(r));

// One very wide `auto` column next to a narrow one (Typst: 2 and 8 cm in 10 cm).
r = _colWidths(['auto', 'auto', '1', '2'], [2, 40, 1, 1], 10);
ok(near(r.w, [2, 8, 0, 0]) && JSON.stringify(r.wrap) === '[false,true,false,false]', 'one wide auto column: ' + JSON.stringify(r));

if (bad) process.exit(1);
console.log('table_widths: ok');
