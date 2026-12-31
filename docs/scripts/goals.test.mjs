// The numbers here are made up. Real ones are only in docs/goals/results.jsonl.
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { appendFileSync, copyFileSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';
import { fromSamples, isOld, parseGoals, parseResults, statusOf, summarize } from './goals.mjs';

const metric = (key, target, more) => ({ key, label: key, unit: 'ms', target, samples: 1, ...more });
const goal = (id, ...metrics) => ({ id, title: id, page: id + '-page', due: '2027-02-21', spec: [], metrics });
const goals = [
  goal('G1', metric('a', 100), metric('b', 100)),
  goal('G2', metric('left', 0, { unit: 'count', of: 'max' })),
];
const A = 'aaaaaaaaaaaa', B = 'bbbbbbbbbbbb';
const result = (value, more = {}) => ({
  time: '2027-01-01T00:00:00Z', commit: '1234567', eval: A, host: 'reference', goal: 'G1', metric: 'a', unit: 'ms',
  value, samples: [value], ...more,
});
const lines = (...results) => results.map(r => JSON.stringify(r)).join('\n') + '\n';
const summary = (id, ...results) => summarize(goals, parseResults(lines(...results), goals)).find(g => g.id === id);
const first = (...results) => summary('G1', ...results).metrics[0];

test('a metric is met, close or missed at the exact limits', () => {
  assert.equal(statusOf(100, 100), 'met');
  assert.equal(statusOf(100.1, 100), 'close');
  assert.equal(statusOf(125, 100), 'close');
  assert.equal(statusOf(125.1, 100), 'missed');
  assert.equal(statusOf(undefined, 100), 'unknown');
});

test('a target of 0 is met or missed, never close', () => {
  assert.equal(statusOf(0, 0), 'met');
  assert.equal(statusOf(1, 0), 'missed');
});

test('the newest reference result decides, and other computers do not count', () => {
  assert.equal(first(result(200), result(90)).status, 'met');
  assert.equal(first(result(200), result(90, { host: 'other' }), result(90, { host: 'github' })).status, 'missed');
  assert.equal(first(result(90, { host: 'github' })).status, 'unknown');
});

test('a goal has the worst status of its metrics: missed, unknown, close, met', () => {
  const b = value => result(value, { metric: 'b' });
  assert.equal(summary('G1', result(90), b(90)).status, 'met');
  assert.equal(summary('G1', result(90), b(110)).status, 'close');
  assert.equal(summary('G1', result(110)).status, 'unknown');
  assert.equal(summary('G1', result(200)).status, 'missed');
});

test('lost: it was met with the same eval, and now it is not', () => {
  assert.equal(first(result(90), result(110)).lost, true);
  assert.equal(first(result(90), result(110), result(95)).lost, false);
  assert.equal(first(result(200), result(110)).lost, false);
  assert.equal(summary('G1', result(90), result(110)).lost, true);
});

test('a new eval hash breaks the line, and nothing is lost across it', () => {
  const { history, lost } = first(result(90), result(95), result(110, { eval: B }), result(120, { eval: B }));
  assert.deepEqual(history.map(r => r.newEval), [false, false, true, false]);
  assert.equal(lost, false);
});

test('old: more than 14 days, and a goal is as old as its oldest metric', () => {
  const now = Date.parse('2027-01-15T00:00:00Z');
  assert.equal(isOld('2027-01-01T00:00:00Z', now), false);
  assert.equal(isOld('2026-12-31T23:59:59Z', now), true);
  const late = result(90, { metric: 'b', time: '2027-01-09T00:00:00Z' });
  assert.equal(summary('G1', result(90), late).measured, '2027-01-01T00:00:00Z');
});

test('an empty results file gives goals that are not measured', () => {
  const all = summarize(goals, parseResults('', goals));
  assert.deepEqual(all.map(g => [g.status, g.lost, g.measured, g.recent]), Array(2).fill(['unknown', false, undefined, []]));
});

test('the worst goal is first, and the table has the last 10 results', () => {
  const left = value => result(value, { goal: 'G2', metric: 'left', unit: 'count' });
  const order = (...results) => summarize(goals, parseResults(lines(...results), goals)).map(g => g.id);
  assert.deepEqual(order(result(200), left(0)), ['G1', 'G2']);
  assert.deepEqual(order(result(90), left(3)), ['G2', 'G1']);
  assert.deepEqual(order(result(200), left(3)), ['G2', 'G1']);
  const { recent } = summary('G1', ...Array.from({ length: 12 }, (_, i) => result(i)));
  assert.deepEqual(recent.map(r => r.value), [11, 10, 9, 8, 7, 6, 5, 4, 3, 2]);
});

test('two missed targets of 0 are both infinitely far, and are in order with the others', () => {
  const zero = id => goal(id, metric('left', 0, { unit: 'count', of: 'max' }));
  const three = [goal('G1', metric('a', 100)), zero('G2'), zero('G3')];
  const left = id => result(3, { goal: id, metric: 'left', unit: 'count' });
  const results = parseResults(lines(result(200), left('G2'), left('G3')), three);
  for (const list of [three, [three[1], three[0], three[2]], [three[1], three[2], three[0]]]) {
    assert.deepEqual(summarize(list, results).map(g => g.id), ['G2', 'G3', 'G1']);
  }
});

test('the time decides which result is the newest, not the line', () => {
  const late = result(90, { time: '2027-01-02T00:00:00Z' });
  assert.equal(first(late, result(200)).latest.value, 90);
  assert.deepEqual(summary('G1', late, result(200), result(300)).recent.map(r => r.value), [90, 300, 200]);
});

test('two branches that both append a result can be rebased', t => {
  const repo = mkdtempSync(join(tmpdir(), 'goals-'));
  t.after(() => rmSync(repo, { recursive: true }));
  const env = Object.fromEntries(Object.entries(process.env).filter(([name]) => !name.startsWith('GIT_')));
  const git = (...args) => execFileSync('git', ['-c', 'user.name=t', '-c', 'user.email=t@example.com', '-c', 'commit.gpgsign=false',
    '-c', 'core.hooksPath=/dev/null', ...args], { cwd: repo, env, stdio: 'pipe' });
  const file = join(repo, 'docs/goals/results.jsonl');
  const append = (...results) => { appendFileSync(file, lines(...results)); git('commit', '-qam', 'result'); };
  git('init', '-q', '-b', 'main');
  mkdirSync(join(repo, 'docs/goals'), { recursive: true });
  copyFileSync(new URL('../../.gitattributes', import.meta.url), join(repo, '.gitattributes'));
  writeFileSync(file, lines(result(200)));
  git('add', '.');
  git('commit', '-qm', 'start');
  git('switch', '-qc', 'other');
  append(result(150, { time: '2027-01-02T00:00:00Z' }), result(151, { time: '2027-01-02T00:00:00Z', metric: 'b' }));
  git('switch', '-q', 'main');
  append(result(120, { time: '2027-01-03T00:00:00Z' }));
  git('rebase', 'main', 'other');
  assert.deepEqual(parseResults(readFileSync(file, 'utf8'), goals).map(r => r.value), [200, 150, 151, 120]);
});

test('a value is p95 by nearest rank, the median or the maximum', () => {
  const samples = Array.from({ length: 20 }, (_, i) => 20 - i);
  assert.equal(fromSamples(samples), 19);
  assert.equal(fromSamples(samples, 'median'), 10.5);
  assert.equal(fromSamples([3, 1, 2], 'median'), 2);
  assert.equal(fromSamples(samples, 'max'), 20);
  assert.equal(fromSamples([7]), 7);
});

test('broken results are refused with their line', () => {
  const refused = (more, message) =>
    assert.throws(() => parseResults(lines(result(90), result(90, more)), goals), error => {
      assert.match(error.message, /results\.jsonl, line 2: /);
      assert.match(error.message, message);
      return true;
    });
  refused({ goal: 'G9' }, /unknown goal "G9"/);
  refused({ metric: 'z' }, /no metric "z"/);
  refused({ unit: 's' }, /unit of G1 a is ms, not s/);
  refused({ samples: [80, 91] }, /p95 of its samples is 91/);
  refused({ samples: undefined }, /no samples/);
  refused({ samples: [] }, /list of numbers/);
  refused({ host: 'my-laptop' }, /reference, other, github/);
  refused({}, /same as line 1/);
  refused({ time: 'yesterday' }, /time must be like/);
  refused({ commit: 'main' }, /not a commit/);
  refused({ eval: 'new' }, /hash of eval/);
  refused({ value: '90' }, /must be a number/);
  assert.throws(() => parseResults(lines(result(90)) + '{"time":', goals), /line 2: /);
  refused({ eval: 'probe' }, /hash of eval/);
});

test('a result with fewer samples than its metric asks for is refused', () => {
  const three = [goal('G1', metric('a', 100, { samples: 3 }))];
  assert.throws(() => parseResults(lines(result(90, { samples: [90, 90] })), three), /line 1: it has 2 samples, and G1 a needs 3/);
  assert.equal(parseResults(lines(result(90, { samples: [90, 90, 90] })), three).length, 1);
});

test('broken goals are refused with their ID', () => {
  const refused = (bad, message) => assert.throws(() => parseGoals(JSON.stringify([bad])), message);
  assert.equal(parseGoals(JSON.stringify(goals)).length, 2);
  refused(goal('G1', metric('a', 1, { unit: 's' })), /G1: a has the unit "s"/);
  refused(goal('G1', metric('a', -1)), /G1: a needs a target/);
  refused(goal('G1', metric('a', 1), metric('a', 1)), /G1: each metric needs a key/);
  for (const samples of [undefined, 0, 2.5, '3']) refused(goal('G1', metric('a', 1, { samples })), /G1: a needs "samples"/);
  refused(goal('G1', metric('a', 1, { unit: 'MB' })), /G1: a has the unit "MB"/);
  assert.equal(parseGoals(JSON.stringify([{ ...goal('G1', metric('a', 1, { unit: 'MiB' })), spec: [] }])).length, 1);
  refused({ ...goal('G1', metric('a', 1)), spec: undefined }, /G1: spec must be a list/);
  refused(goal('G1'), /G1: it has no metrics/);
  refused({ ...goal('G1', metric('a', 1)), page: 'G2-x' }, /G1: the page must start with G1-/);
});
