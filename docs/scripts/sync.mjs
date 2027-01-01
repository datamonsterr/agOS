import { mkdirSync, readdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { parseGoals, parseResults, summarize } from './goals.mjs';

const read = file => readFileSync(new URL('../../' + file, import.meta.url), 'utf8').trim();
const src = new URL('../src/', import.meta.url);
for (const dir of ['content/docs/project', 'content/docs/goals', 'data']) mkdirSync(new URL(dir, src), { recursive: true });
function write(file, value) {
  writeFileSync(new URL(file, src), (typeof value === 'string' ? value : JSON.stringify(value, null, 2)) + '\n');
}

const spec = read('SPEC.md');
const specTags = ['spec', 'milestones', 'architecture', 'boxes', 'blood', 'nix', 'ci'];
const sections = [];
const criteria = [];
const milestones = [];
const plain = text => text.replaceAll('`', '');
for (const line of read('docs/milestones.md').split('\n')) {
  if (!line.startsWith('| **M')) continue;
  const match = line.match(/^\| \*\*(M\d+) (.+)\*\* \| ([\d-]+) \| (.+) \|$/);
  if (!match) throw Error('Malformed milestone in docs/milestones.md: ' + line);
  const [, id, title, date, scope] = match;
  milestones.push({ id, title, date, scope });
}
for (const line of spec.split('\n')) {
  const heading = line.match(/^## (S\d+)\. (.+)$/);
  if (heading) sections.push({ id: heading[1], title: plain(heading[2]), done: 0, total: 0 });
  if (!/^\| S\d+\./.test(line)) continue;
  const match = line.match(/^\| (S\d+\.\d+) \| (.+) \| (✅|✋|⬜) \|$/);
  if (!match) throw Error('Malformed criterion in SPEC.md: ' + line);
  const [, id, text, mark] = match;
  const section = sections.at(-1);
  if (section.id !== id.split('.')[0]) throw Error('Wrong section for ' + id);
  const done = mark !== '⬜';
  section.total++;
  if (done) section.done++;
  criteria.push({ id, section: section.id, sectionTitle: section.title, text: plain(text), done, mark, anchor: id.toLowerCase().replace('.', '-') });
}

// Use the same inclusive ranges and whole sections as dev/goals.
const boards = milestones.map(({ scope, ...milestone }) => {
  const members = new Set();
  for (const part of scope.split(', ')) {
    const [first, last = first] = part.split(' to ');
    const [section, start] = first.split('.');
    const ids = start ? Array.from({ length: Number(last.split('.')[1]) - Number(start) + 1 },
      (_, i) => section + '.' + (Number(start) + i)) : criteria.filter(c => c.section === section).map(c => c.id);
    if (!ids.length) throw Error('Empty milestone group ' + part);
    for (const id of ids) {
      const criterion = criteria.find(c => c.id === id);
      if (!criterion) throw Error('Unknown criterion ' + id);
      members.add(criterion);
    }
  }
  const total = members.size;
  const done = [...members].filter(c => c.done).length;
  return { ...milestone, done, total, pct: Math.round(100 * done / total), ids: [...members].map(c => c.id) };
});
write('data/status.json', {
  version: read('version.txt'), milestones: boards, sections, specTags,
  totalDone: criteria.filter(c => c.done).length, totalCriteria: criteria.length,
});
write('data/criteria-index.json', criteria);

function projectPage(kind, file, description, tags, order, body) {
  const title = kind[0].toUpperCase() + kind.slice(1);
  const header = [
    '---', 'title: ' + title, 'description: ' + description, 'kind: ' + kind, 'section: project',
    'tags: [' + tags + ']', 'sidebar: { order: ' + order + ' }',
    'editUrl: https://github.com/datamonsterr/agOS/edit/main/' + file, '---', '',
  ];
  write('content/docs/project/' + kind + '.md', [...header, body.replace(/^# .*?\n+/, '')].join('\n'));
}
const anchored = spec.replace(/^\| (S\d+\.\d+) \|/gm, (_, id) =>
  '| <span id="' + criteria.find(c => c.id === id).anchor + '">' + id + '</span> |');
projectPage('specification', 'SPEC.md', 'User stories and their acceptance criteria.',
  specTags.join(', '), 1, anchored);
projectPage('changelog', 'CHANGELOG.md', 'Changes in each agOS release.', 'releases, changelog', 2, read('CHANGELOG.md'));

const goals = parseGoals(read('docs/goals/goals.json'));
for (const { id, spec: ids } of goals) {
  for (const s of ids) if (!criteria.some(c => c.id === s)) throw Error(`docs/goals/goals.json, ${id}: SPEC.md has no ${s}`);
}
const goalPages = readdirSync(new URL('../goals/', import.meta.url)).filter(file => file.endsWith('.md'));
for (const file of goalPages) {
  if (!goals.some(g => g.page + '.md' === file)) throw Error(`docs/goals/${file} belongs to no goal in goals.json`);
}
write('data/goals.json', summarize(goals, parseResults(read('docs/goals/results.jsonl'))));
// A page that got another name must not stay.
const goalsOut = new URL('content/docs/goals/', src);
for (const file of readdirSync(goalsOut)) if (/^g\d.*\.md$/.test(file)) rmSync(new URL(file, goalsOut));
for (const { id, title, page } of goals) {
  const file = `docs/goals/${page}.md`;
  write(`content/docs/goals/${page.toLowerCase()}.md`, [
    '---', 'title: ' + JSON.stringify(title), 'description: ' + JSON.stringify(`Goal ${id}: ${title}. Its target, results and ideas.`),
    'goal: ' + id, 'kind: explanation', 'section: goals', 'tags: [goals, speed]',
    `sidebar: { order: ${id.slice(1)} }`, 'editUrl: https://github.com/datamonsterr/agOS/edit/main/' + file, '---', '',
    // A number in a table stays on one line with its unit.
    // The charts and the table go here (MarkdownContent.astro): after what is measured, before the first section.
    (read(file).replace(/^# .*?\n+/, '') + '\n').replace(/^(?=## )|(?![^])/m, '<goal-results></goal-results>\n\n')
      .replace(/^ *\|.*/gm, row => row.replace(/(\d) (?=(ms|s|MB|GB|MiB|GiB)\b)/g, '$1\u00a0')),
  ].join('\n'));
}
