// The dependency graph's draft cells (dag.js): which cells are drafts (editor text that differs from
// the saved source), and the graph's cells with the hub's draft links in place, each draft marked.
//
//   node test/js/dag_drafts.mjs      # exit 0 = pass, 1 = mismatch, 2 = extraction failure
import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { dirname, join } from 'node:path';

const here = dirname(fileURLToPath(import.meta.url));
const src = readFileSync(join(here, '..', '..', 'src', 'assets', 'js', 'dag.js'), 'utf8');
let bad = 0;
const fail = m => { console.error('dag_drafts: ' + m); bad++; };

function sliceFn(name) {
  const start = src.indexOf('function ' + name + '(');
  if (start < 0) { console.error('dag_drafts: could not locate ' + name); process.exit(2); }
  let depth = 0;
  for (let i = src.indexOf('{', start); i < src.length; i++) {
    if (src[i] === '{') depth++;
    else if (src[i] === '}' && --depth === 0) return src.slice(start, i + 1);
  }
  console.error('dag_drafts: unbalanced braces in ' + name); process.exit(2);
}

// The page's editors: `a` as saved, `b` changed, `c` with only trailing whitespace added; `d` has no editor.
const texts = { a: 'a = 1', b: 'b = a * 2\nz = b', c: 'c = 3\n\n' };
const window = { editors: { a: {}, b: {}, c: {} }, edText: id => texts[id] };
const cells = [
  { id: 'a', source: 'a = 1', deps: [], defs: ['a'] },
  { id: 'b', source: 'b = 2', deps: [], defs: ['b'] },
  { id: 'c', source: 'c = 3', deps: [], defs: ['c'] },
  { id: 'd', source: 'd = c', deps: ['c'], defs: ['d'], opaque: true },
];

const drafts = new Function('window', sliceFn('_dagCurrentDrafts') + '; return _dagCurrentDrafts;')(window)(cells);
if (JSON.stringify(drafts) !== JSON.stringify({ b: 'b = a * 2\nz = b' }))
  fail('the drafts are the cells whose editor text differs from the saved source: ' + JSON.stringify(drafts));

// The hub's answer for those drafts: b now reads a and defines z; d is no longer opaque.
const links = { a: { deps: [], defs: ['a'], opaque: false }, b: { deps: ['a'], defs: ['b', 'z'], opaque: false },
                c: { deps: [], defs: ['c'], opaque: false }, d: { deps: ['c'], defs: ['d'], opaque: false } };
const withDrafts = new Function('_dagDraftLinks', '_dagDraftIds', sliceFn('_dagWithDrafts') + '; return _dagWithDrafts;');
const out = withDrafts(links, new Set(['b']))(cells);
const b = out.find(c => c.id === 'b'), d = out.find(c => c.id === 'd'), a = out.find(c => c.id === 'a');
if (!(b.draft && JSON.stringify(b.deps) === '["a"]' && JSON.stringify(b.defs) === '["b","z"]'))
  fail('a draft takes the links the hub gave for its text, and is marked: ' + JSON.stringify(b));
if (a.draft) fail('a saved cell is not marked a draft');
if ('opaque' in d) fail('a cell the drafts made transparent loses its opaque flag');
if (cells[1].deps.length !== 0 || cells[1].draft) fail("the page's own cells are left as they were");
if (withDrafts(null, new Set())(cells) !== cells) fail('with no drafts the cells are drawn as saved');

if (bad) process.exit(1);
console.log('dag_drafts: ok');
