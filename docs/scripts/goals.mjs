// The goals of docs/goals: reads the two files, refuses broken data and gives each goal its status.
// The build uses all of it, and the browser uses isOld. So nothing here may need Node.

const units = ['ms', 'x', 'count', 'MiB', '%'];
const hosts = ['reference', 'other', 'github'];
const resultsFile = 'docs/goals/results.jsonl';

/** Worst first. A goal has the worst status of its metrics. */
export const statuses = ['missed', 'unknown', 'close', 'met'];
export const words = { missed: 'Missed', unknown: 'Not measured', close: 'Close', met: 'Met' };

const isText = value => typeof value === 'string' && value !== '';
const isNumber = value => typeof value === 'number' && Number.isFinite(value) && value >= 0;

export function parseGoals(text) {
  const goals = JSON.parse(text);
  const ids = new Set();
  for (const goal of goals) {
    const refuse = why => { throw Error(`docs/goals/goals.json, ${goal.id}: ${why}`); };
    if (!/^G\d+$/.test(goal.id) || ids.has(goal.id)) refuse('the ID must be G and a number, and used once');
    ids.add(goal.id);
    if (!isText(goal.title)) refuse('it has no title');
    if (!isText(goal.page) || !goal.page.startsWith(goal.id + '-')) refuse(`the page must start with ${goal.id}-`);
    if (!/^\d{4}-\d\d-\d\d$/.test(goal.due) || Number.isNaN(Date.parse(goal.due))) refuse('due must be a date like 2027-02-21');
    if (!Array.isArray(goal.spec)) refuse('spec must be a list of criteria');
    if (!goal.metrics?.length) refuse('it has no metrics');
    const keys = new Set();
    for (const metric of goal.metrics) {
      if (!isText(metric.key) || keys.has(metric.key)) refuse('each metric needs a key of its own');
      keys.add(metric.key);
      if (!isText(metric.label)) refuse(`${metric.key} has no label`);
      if (!units.includes(metric.unit)) refuse(`${metric.key} has the unit "${metric.unit}", not one of ${units.join(', ')}`);
      if (!isNumber(metric.target)) refuse(`${metric.key} needs a target of 0 or more`);
      if (!Number.isInteger(metric.samples) || metric.samples < 1) refuse(`${metric.key} needs "samples", the smallest number that counts`);
      if (!['p95', 'median', 'max', undefined].includes(metric.of)) refuse(`${metric.key} has "of": "${metric.of}"`);
    }
  }
  return goals;
}

/** p95 is the nearest rank, as in dev/vm metric. The median of an even number is the middle of the two. */
export function fromSamples(samples, of = 'p95') {
  const sorted = samples.toSorted((a, b) => a - b);
  const n = sorted.length;
  if (of === 'max') return sorted[n - 1];
  if (of === 'median') return (sorted[Math.ceil(n / 2) - 1] + sorted[Math.floor(n / 2)]) / 2;
  return sorted[Math.ceil(n * 95 / 100) - 1];
}

export function parseResults(text, goals) {
  const results = [];
  const seen = new Map();
  for (const [i, line] of text.split('\n').entries()) {
    if (!line.trim()) continue;
    const refuse = why => { throw Error(`${resultsFile}, line ${i + 1}: ${why}`); };
    if (seen.has(line.trim())) refuse(`it is the same as line ${seen.get(line.trim())}`);
    seen.set(line.trim(), i + 1);
    let result;
    try { result = JSON.parse(line); } catch (error) { refuse(error.message); }
    if (!result || typeof result !== 'object') refuse('it is not a JSON object');

    const goal = goals.find(g => g.id === result.goal) ?? refuse(`unknown goal "${result.goal}"`);
    const metric = goal.metrics.find(m => m.key === result.metric) ?? refuse(`${goal.id} has no metric "${result.metric}"`);
    if (result.unit !== metric.unit) refuse(`the unit of ${goal.id} ${metric.key} is ${metric.unit}, not ${result.unit}`);
    if (!hosts.includes(result.host)) refuse(`the host must be ${hosts.join(', ')}. This repository is public`);
    if (!/^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ$/.test(result.time) || Number.isNaN(Date.parse(result.time))) {
      refuse(`the time must be like 2027-01-01T02:00:00Z, not ${result.time}`);
    }
    if (!/^[0-9a-f]{7,40}$/.test(result.commit)) refuse(`"${result.commit}" is not a commit`);
    if (!/^[0-9a-f]{12}$/.test(result.eval)) refuse('eval must be the 12 first characters of the hash of eval');
    if (!isNumber(result.value)) refuse('the value must be a number of 0 or more');
    if (result.note !== undefined && !isText(result.note)) refuse('the note must be a sentence');

    const { samples } = result;
    if (samples === undefined) refuse('it has no samples');
    if (!Array.isArray(samples) || !samples.length || !samples.every(isNumber)) refuse('samples must be a list of numbers');
    if (samples.length < metric.samples) refuse(`it has ${samples.length} samples, and ${goal.id} ${metric.key} needs ${metric.samples}`);
    const expected = fromSamples(samples, metric.of);
    if (Math.abs(result.value - expected) > 1e-9 * Math.max(1, expected)) {
      refuse(`the value is ${result.value}, and the ${metric.of ?? 'p95'} of its samples is ${expected}`);
    }
    results.push(result);
  }
  // Agents append at the same time, and Git joins their lines in any order. Equal times keep the order of the file.
  return results.sort((a, b) => a.time < b.time ? -1 : a.time > b.time ? 1 : 0);
}

export function statusOf(value, target) {
  if (value === undefined) return 'unknown';
  if (value <= target) return 'met';
  return value <= 1.25 * target ? 'close' : 'missed';
}

function summarizeMetric(metric, results) {
  // Only the reference box counts. A new eval cannot be compared with the one before it.
  const history = results.filter(r => r.host === 'reference').map((r, i, all) => ({
    ...r, newEval: i > 0 && r.eval !== all[i - 1].eval,
  }));
  const latest = history.at(-1);
  const status = statusOf(latest?.value, metric.target);
  const lost = latest !== undefined && status !== 'met' &&
    history.some(r => r.eval === latest.eval && statusOf(r.value, metric.target) === 'met');
  return { ...metric, history, latest, status, lost };
}

/** How many times the target the worst metric is. */
const distance = goal => Math.max(...goal.metrics.map(({ latest, target }) =>
  !latest ? 0 : latest.value === 0 ? 0 : latest.value / target));

/** Compares, because the distance from a target of 0 is infinite, and Infinity - Infinity is not a number. */
function further(a, b) {
  const [left, right] = [distance(a), distance(b)];
  return left > right ? -1 : left < right ? 1 : 0;
}

/** All that the pages show, except "old", which depends on the day somebody looks. Worst goal first. */
export function summarize(goals, results) {
  return goals.map(goal => {
    const own = results.filter(r => r.goal === goal.id);
    const metrics = goal.metrics.map(m => summarizeMetric(m, own.filter(r => r.metric === m.key)));
    return {
      ...goal, metrics,
      status: statuses.find(s => metrics.some(m => m.status === s)),
      lost: metrics.some(m => m.lost),
      // A goal is as old as its oldest metric.
      measured: metrics.flatMap(m => m.latest?.time ?? []).sort()[0],
      recent: own.slice(-10).reverse(),
    };
  }).sort((a, b) => statuses.indexOf(a.status) - statuses.indexOf(b.status) || further(a, b));
}

export function isOld(time, now = Date.now()) {
  return now - Date.parse(time) > 14 * 24 * 60 * 60 * 1000;
}

export function show(value, unit) {
  const number = value.toLocaleString('en', { maximumFractionDigits: 2 });
  if (unit === 'count') return number;
  return number + (unit === 'x' || unit === '%' ? unit : ' ' + unit);
}

export function day(time) {
  return new Date(time).toLocaleDateString('en-GB', { day: 'numeric', month: 'short', year: 'numeric', timeZone: 'UTC' });
}
