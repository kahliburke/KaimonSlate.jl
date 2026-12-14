// The ECharts instance of an inline `{{ echart }}` chart is stored on its `.ichart` node as `__inst`
// (`chartRuntime.init` in core.js). Two readers must look for that name:
//
//   - `_chartsUnchanged` skips a cell only when every placeholder holds an instance. Read under the
//     wrong name, no cell with an inline chart is ever skipped.
//   - the deck's `_cellCharts` returns the charts a cell fits to its slide. The inline charts must be
//     among them, or a chart drawn while its slide was hidden keeps a width of 0.
//
//   node test/js/inline_chart_inst.mjs      # exit 0 = pass, 1 = mismatch, 2 = extraction failure
import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { dirname, join } from 'node:path';
import { El } from './minidom.mjs';

const here = dirname(fileURLToPath(import.meta.url));
const JS = join(here, '..', '..', 'src', 'assets', 'js');

let bad = 0;
const fail = m => { console.error('inline_chart_inst: ' + m); bad++; };
const ok = (c, m) => { if (!c) fail(m); };

function extract(file, re, what) {
  const m = readFileSync(join(JS, file), 'utf8').match(re);
  if (!m) { console.error(`inline_chart_inst: ${what} is gone from ${file}`); process.exit(2); }
  return m[0];
}
// The functions close at their own indent: column 0 in core.js, two spaces in the slides.js closure.
const unchangedSrc = extract('core.js', /\nfunction _chartsUnchanged\(c\) \{[\s\S]*?\n\}/, '_chartsUnchanged');
const cellChartsSrc = extract('slides.js', /\n  function _cellCharts\(el\) \{[\s\S]*?\n  \}/, '_cellCharts');

const chartDiv = inst => { const e = new El('div', { class: 'ichart' }); if (inst) e.__inst = inst; return e; };
const cellEl = (id, ...kids) => {
  const root = new El('div'); root.id = 'cell-' + id;
  const md = new El('div', { class: 'md' }); kids.forEach(k => md.appendChild(k));
  root.appendChild(md);
  return root;
};

// ── _chartsUnchanged ──────────────────────────────────────────────────────────────────────────
{
  const specs = [{}];
  const mk = (...inline) => {
    const lastCharts = new Map([['a', { specs, gen: 1 }]]);
    const document = { querySelectorAll: sel => sel === '#cell-a .ichart' ? inline : [] };
    const window = { chartRuntime: { gen: 1 } };
    const fn = (0, eval)('(function (window, document, _lastCharts) {' + unchangedSrc + '\nreturn _chartsUnchanged; })')(window, document, lastCharts);
    return fn({ id: 'a', echarts: specs });
  };
  ok(mk(chartDiv({})) === true, 'a cell whose inline chart holds an instance should be skipped');
  ok(mk(chartDiv(null)) === false, 'a cell with an empty inline placeholder should be drawn');
  ok(mk() === true, 'a cell with no inline chart should be skipped');
}

// ── _cellCharts ───────────────────────────────────────────────────────────────────────────────
{
  const win = { charts: {} };
  const fn = (0, eval)('(function (window) {' + cellChartsSrc + '\nreturn _cellCharts; })')(win);
  const own = { name: 'own' }, a = { name: 'a' }, b = { name: 'b' };

  ok(fn(cellEl('c1', chartDiv(a), chartDiv(null), chartDiv(b))).join() === [a, b].join(),
    'an inline chart should be returned, an empty placeholder left out');
  ok(fn(cellEl('c1', chartDiv(a)))[0] === a, 'the instance itself should be returned');
  win.charts.c2 = [own];
  const both = fn(cellEl('c2', chartDiv(a)));
  ok(both.length === 2 && both[0] === own && both[1] === a, 'the charts of the output come first, then the inline ones');
  ok(fn(cellEl('c3')).length === 0, 'a cell with no chart should give an empty list');
}

if (bad) { console.error(`inline_chart_inst: ${bad} mismatch(es)`); process.exit(1); }
console.log('inline_chart_inst: ok');
