// The numbers here are made up. Real ones are only in docs/goals/results.jsonl.
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { appendFileSync, copyFileSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';
import { describe, fromSamples, isOld, metBy, parseGoals, parseResults, statusOf, summarize, tally } from './goals.mjs';

const metric = (key, target, more) => ({ key, label: key, unit: 'ms', target, samples: 1, of: 'p95', ...more });
const goal = (id, ...metrics) => ({ id, title: id, page: id + '-page', due: '2027-02-21', spec: [], metrics });
const goals = [
  goal('G1', metric('a', 100), metric('b', 100)),
  goal('G2', metric('left', 0, { unit: 'count', of: 'max' })),
];
const A = 'aaaaaaaaaaaa', B = 'bbbbbbbbbbbb';
const result = (value, more = {}) => ({
  commit: '1234567', eval: A, host: 'reference', goal: 'G1', metric: 'a', unit: 'ms', of: 'p95', value, samples: [value], ...more,
});
const left = (value, more) => result(value, { goal: 'G2', metric: 'left', unit: 'count', of: 'max', ...more });
// Each line is a day later than the one before it, unless it has a time of its own.
const lines = (...results) => results.map((r, i) =>
  JSON.stringify({ time: `2027-01-${String(i + 1).padStart(2, '0')}T00:00:00Z`, ...r }) + '\n').join('');
const summary = (id, ...results) => summarize(goals, parseResults(lines(...results))).find(g => g.id === id);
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
  const all = summarize(goals, parseResults(''));
  assert.deepEqual(all.map(g => [g.status, g.lost, g.measured, g.recent]), Array(2).fill(['unknown', false, undefined, []]));
});

test('the worst goal is first, and the table has the last 10 results', () => {
  const order = (...results) => summarize(goals, parseResults(lines(...results))).map(g => g.id);
  assert.deepEqual(order(result(200), left(0)), ['G1', 'G2']);
  assert.deepEqual(order(result(90), left(3)), ['G2', 'G1']);
  assert.deepEqual(order(result(200), left(3)), ['G2', 'G1']);
  const { recent } = summary('G1', ...Array.from({ length: 12 }, (_, i) => result(i + 1)));
  assert.deepEqual(recent.map(r => r.value), [12, 11, 10, 9, 8, 7, 6, 5, 4, 3]);
});

test('two missed targets of 0 are both infinitely far, and are in order with the others', () => {
  const zero = id => goal(id, metric('left', 0, { unit: 'count', of: 'max' }));
  const three = [goal('G1', metric('a', 100)), zero('G2'), zero('G3')];
  const results = parseResults(lines(result(200), left(3), left(3, { goal: 'G3' })));
  for (const list of [three, [three[1], three[0], three[2]], [three[1], three[2], three[0]]]) {
    assert.deepEqual(summarize(list, results).map(g => g.id), ['G2', 'G3', 'G1']);
  }
});

test('the time decides which result is the newest, not the line', () => {
  const late = result(90, { time: '2027-02-01T00:00:00Z' });
  assert.equal(first(late, result(200)).latest.value, 90);
  assert.deepEqual(summary('G1', late, result(200), result(300)).recent.map(r => r.value), [90, 300, 200]);
  const same = [result(1, { time: late.time, metric: 'b' }), late];
  assert.deepEqual(parseResults(lines(...same)), parseResults(lines(...same.toReversed())));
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
  assert.deepEqual(parseResults(readFileSync(file, 'utf8')).map(r => r.value), [200, 150, 151, 120]);
});

test('a value is p95 by nearest rank, the median or the maximum', () => {
  const samples = Array.from({ length: 20 }, (_, i) => 20 - i);
  assert.equal(fromSamples(samples, 'p95'), 19);
  assert.equal(fromSamples(samples, 'median'), 10.5);
  assert.equal(fromSamples([3, 1, 2], 'median'), 2);
  assert.equal(fromSamples(samples, 'max'), 20);
  assert.equal(fromSamples([7], 'p95'), 7);
});

test('broken results are refused with their line', () => {
  const refused = (more, message) =>
    assert.throws(() => parseResults(lines(result(90), result(90, more))), error => {
      assert.match(error.message, /results\.jsonl, line 2: /);
      assert.match(error.message, message);
      return true;
    });
  refused({ goal: undefined }, /needs a goal/);
  refused({ metric: '' }, /needs a goal/);
  refused({ unit: 's' }, /unknown unit "s"/);
  refused({ of: 'p99' }, /"of" must be p95, median, max/);
  refused({ of: undefined }, /"of" must be p95, median, max/);
  refused({ samples: [80, 90], of: 'median' }, /median of its samples is 85/);
  refused({ samples: [80, 91] }, /p95 of its samples is 91/);
  refused({ samples: undefined }, /list of numbers/);
  refused({ samples: [] }, /list of numbers/);
  refused({ host: 'my-laptop' }, /reference, other, github/);
  refused({ value: 80, samples: [80], commit: '7654321', time: '2027-01-01T00:00:00Z' }, /same time, host, goal and metric as line 1/);
  refused({ time: 'yesterday' }, /time must be like/);
  refused({ time: '2027-02-31T00:00:00Z' }, /time must be like/);
  refused({ time: ['2027-01-05T00:00:00Z'] }, /time must be like/);
  refused({ commit: 'main' }, /not a commit/);
  refused({ commit: 1234567 }, /not a commit/);
  refused({ eval: 123456789012 }, /hash of eval/);
  refused({ eval: 'new' }, /hash of eval/);
  refused({ value: '90' }, /must be a number/);
  assert.throws(() => parseResults(lines(result(90)) + '{"time":'), /line 2: /);
  refused({ eval: 'probe' }, /hash of eval/);
});

test('both readers take and refuse the same lines', () => {
  // The program of dev/eval is the other reader, and its test has the same list.
  const list = readFileSync(new URL('../../eval/results_cases_tests.blood', import.meta.url), 'utf8').match(/const CASES: str = r#"\n(.*?)"#/s)[1];
  const cases = [...list.matchAll(/^(good|bad) (.*?): (.*)$/gm)];
  assert.ok(cases.length > 40);
  const taken = line => { try { return parseResults(line).length === 1; } catch { return false; } };
  assert.deepEqual(cases.filter(([, kind, , line]) => taken(line) !== (kind === 'good')).map(([, , name]) => name), []);
});

test('a result with another definition is no error and does not count', () => {
  const strict = [goal('G1', metric('a', 100, { samples: 2 }), metric('b', 100))];
  const two = value => result(value, { samples: [value, value] });
  const [g1] = summarize(strict, parseResults(lines(two(200),
    result(90), // too few samples
    { ...two(90), unit: 'MiB' }, { ...two(90), of: 'max' }, { ...two(90), metric: 'gone' }, { ...two(90), goal: 'G9' })));
  assert.deepEqual(g1.metrics[0].history.map(r => r.value), [200]);
  assert.equal(g1.metrics[0].status, 'missed');
  assert.deepEqual(g1.recent.map(r => r.value), [200]);
  assert.equal(g1.older, 4);
});

test('met by different commits or evals means: measure again', () => {
  const b = (value, more) => result(value, { metric: 'b', ...more });
  assert.equal(summary('G1', result(90), b(90)).commit, '1234567');
  for (const other of [{ commit: '7654321' }, { eval: B }]) {
    const mixed = summary('G1', result(90), b(90, other));
    assert.equal(mixed.status, 'mixed');
    assert.equal(mixed.commit, undefined);
    assert.equal(summary('G1', result(90), b(110, other)).status, 'close');
    assert.equal(summary('G1', result(90), b(200, other)).status, 'missed');
    assert.equal(summary('G1', result(90), b(90, other), result(90, other)).status, 'met');
  }
  // The order: unknown, mixed, close.
  const list = [goal('G3', metric('a', 100)), goal('G2', metric('left', 0, { unit: 'count', of: 'max' })), goals[0]];
  const results = lines(result(90), b(90, { eval: B }), result(110, { goal: 'G3' }));
  assert.deepEqual(summarize(list, parseResults(results)).map(g => g.status), ['unknown', 'mixed', 'close']);
});

test('one commit meets all goals only with one eval', () => {
  const by = more => metBy(summarize(goals, parseResults(lines(result(90), result(90, { metric: 'b' }), left(0, more)))));
  assert.equal(by({}), '1234567');
  assert.equal(by({ commit: '7654321' }), undefined);
  assert.equal(by({ eval: B }), undefined);
  assert.equal(by({ value: 1, samples: [1] }), undefined);
});

test('the label of a dot says where a new eval begins', () => {
  const { history } = first(result(90), result(95, { eval: B, note: 'Why' }));
  assert.deepEqual(history.map(describe), ['90 ms, 1 Jan 2027, commit 1234567', 'new eval, 95 ms, 2 Jan 2027, commit 1234567. Why']);
});

test('a failure within the second of a pass is refused, and a second later it counts', () => {
  const real = parseGoals(readFileSync(new URL('../goals/goals.json', import.meta.url), 'utf8'));
  const line = (g, m, value, time) => result(value, {
    time, goal: g.id, metric: m.key, unit: m.unit, of: m.of, samples: Array(m.samples).fill(value) });
  const passing = real.flatMap(g => g.metrics.map(m => line(g, m, m.target, '2027-01-01T00:00:00Z')));
  const g8 = real.find(g => g.id === 'G8');
  const with8 = time => summarize(real, parseResults(lines(...passing, line(g8, g8.metrics[0], 60000, time))));
  assert.equal(metBy(summarize(real, parseResults(lines(...passing)))), '1234567');
  for (const time of ['2027-01-01T00:00:00.500Z', '+002027-01-01T00:00:00Z', '2027-01-01T00:00Z']) {
    assert.throws(() => with8(time), /line 19: the time must be like/);
  }
  const after = with8('2027-01-01T00:00:01Z');
  const { status, lost } = after.find(g => g.id === 'G8');
  assert.deepEqual([status, lost, metBy(after)], ['missed', true, undefined]);
});

test('the samples decide the status, not the value that was written', () => {
  assert.equal(first(result(100, { samples: [100.00000001] })).status, 'close');
  assert.equal(first(result(100.00000001, { samples: [100] })).status, 'met');
});

test('a value that is not its target never looks like it', () => {
  const cpu = [goal('G1', metric('a', 0.1, { unit: '%' }))];
  const shown = value => summarize(cpu, parseResults(lines(result(value, { unit: '%' }))))[0];
  const { recent, metrics: [{ latest, history }] } = shown(0.104);
  assert.deepEqual([latest.shown, recent[0].shown, describe(history[0])], ['0.104%', '0.104%', '0.104%, 1 Jan 2027, commit 1234567']);
  assert.equal(shown(0.1).recent[0].shown, '0.1%');
  assert.equal(shown(0.22222).recent[0].shown, '0.22%');
  assert.equal(first(result(100.00000001)).latest.shown, '100.00000001 ms');
  assert.equal(first(result(1456)).latest.shown, '1,456 ms');
});

test('the numbers of goals read well for 0, 1 and more', () => {
  const list = ['met', 'close', 'close'].map(status => ({ status }));
  assert.equal(tally(list), '3 goals: 1 Met, 2 Close, 0 Measure again, 0 Not measured, 0 Missed.');
});

test('broken goals are refused with their ID', () => {
  const refused = (bad, message) => assert.throws(() => parseGoals(JSON.stringify([bad])), message);
  assert.equal(parseGoals(JSON.stringify(goals)).length, 2);
  assert.equal(parseGoals(JSON.stringify([goal('G1', metric('a', 1, { of: undefined }))]))[0].metrics[0].of, 'p95');
  refused(goal('G1', metric('a', 1, { unit: 's' })), /G1: a has the unit "s"/);
  refused(goal('G1', metric('a', -1)), /G1: a needs a target/);
  refused(goal('G1', metric('a', 1), metric('a', 1)), /G1: each metric needs a key/);
  for (const samples of [undefined, 0, 2.5, '3']) refused(goal('G1', metric('a', 1, { samples })), /G1: a needs "samples"/);
  refused(goal('G1', metric('a', 1, { unit: 'MB' })), /G1: a has the unit "MB"/);
  assert.equal(parseGoals(JSON.stringify([{ ...goal('G1', metric('a', 1, { unit: 'MiB' })), spec: [] }])).length, 1);
  refused({ ...goal('G1', metric('a', 1)), spec: undefined }, /G1: spec must be a list/);
  refused({ ...goal('G1', metric('a', 1)), due: '2027-02-31' }, /G1: due must be a date/);
  refused(goal('G1'), /G1: it has no metrics/);
  refused({ ...goal('G1', metric('a', 1)), page: 'G2-x' }, /G1: the page must start with G1-/);
});
