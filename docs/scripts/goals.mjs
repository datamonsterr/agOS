// The goals of docs/goals: reads the two files, refuses broken data and gives each goal its status.
// The build uses all of it, and the browser uses isOld. So nothing here may need Node.

const units = ['ms', 'x', 'count', 'MiB', '%'];
const ofs = ['p95', 'median', 'max'];
const hosts = ['reference', 'other', 'github'];
const resultsFile = 'docs/goals/results.jsonl';

/** Worst first. A goal has the worst status of its metrics. Only a goal can be mixed: all is met, but not by one commit and eval. */
export const statuses = ['missed', 'unknown', 'mixed', 'close', 'met'];
export const words = { missed: 'Missed', unknown: 'Not measured', mixed: 'Measure again', close: 'Close', met: 'Met' };

const isText = value => typeof value === 'string' && value !== '';
const isNumber = value => typeof value === 'number' && Number.isFinite(value) && value >= 0;
/** Only a count of things can be 0. A time, a size or a share of 0 means that nothing was measured. */
const isSample = unit => value => isNumber(value) && (value > 0 || unit === 'count');
/** One form only, because times are sorted as text. And JavaScript takes 2027-02-31 for a day in March. This century,
 * because dev/eval counts nanoseconds and knows only some years. */
const isTime = time => isText(time) && /^20\d\d-\d\d-\d\dT\d\d:\d\d:\d\dZ$/.test(time) &&
  !Number.isNaN(Date.parse(time)) && new Date(time).toISOString() === time.replace('Z', '.000Z');

/** The first name that is there twice, or is written with a backslash. JSON.parse takes the last of two without a word,
 * and dev/eval refuses the line. */
function badKey(line) {
  const seen = [new Set()];
  const tokens = [...line.matchAll(/"(?:[^"\\]|\\.)*"|[{}[\]:]/g)].map(([token]) => token);
  for (const [i, token] of tokens.entries()) {
    if (token === '{' || token === '[') seen.push(new Set());
    else if (token === '}' || token === ']') seen.pop();
    else if (token !== ':' && tokens[i + 1] === ':') {
      if (seen.at(-1).has(token) || token.includes('\\')) return token;
      seen.at(-1).add(token);
    }
  }
}

export function parseGoals(text) {
  const goals = JSON.parse(text);
  const ids = new Set();
  for (const goal of goals) {
    const refuse = why => { throw Error(`docs/goals/goals.json, ${goal.id}: ${why}`); };
    if (!/^G\d+$/.test(goal.id) || ids.has(goal.id)) refuse('the ID must be G and a number, and used once');
    ids.add(goal.id);
    if (!isText(goal.title)) refuse('it has no title');
    if (!isText(goal.page) || !goal.page.startsWith(goal.id + '-')) refuse(`the page must start with ${goal.id}-`);
    if (!isTime(goal.due + 'T00:00:00Z')) refuse('due must be a date like 2027-02-21');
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
      metric.of ??= 'p95';
      if (!ofs.includes(metric.of)) refuse(`${metric.key} has "of": "${metric.of}"`);
    }
  }
  return goals;
}

/** p95 is the nearest rank, as in dev/vm metric. The median of an even number is the middle of the two. */
export function fromSamples(samples, of) {
  const sorted = samples.toSorted((a, b) => a - b);
  const n = sorted.length;
  if (of === 'max') return sorted[n - 1];
  if (of === 'median') return (sorted[Math.ceil(n / 2) - 1] + sorted[Math.floor(n / 2)]) / 2;
  return sorted[Math.ceil(n * 95 / 100) - 1];
}

/** Checks each line against itself only, so an old line stays right when goals.json changes. */
export function parseResults(text) {
  const results = new Map();
  for (const [i, line] of text.split('\n').entries()) {
    if (!line.trim()) continue;
    const refuse = why => { throw Error(`${resultsFile}, line ${i + 1}: ${why}`); };
    let result;
    try { result = JSON.parse(line); } catch (error) { refuse(error.message); }
    if (!result || typeof result !== 'object') refuse('it is not a JSON object');
    const bad = badKey(line);
    if (bad) refuse(`${bad} is there twice, or has a backslash`);

    const { time, host, goal, metric, unit, of, commit, value, samples, note } = result;
    if (!isTime(time)) refuse(`the time must be like 2027-01-01T02:00:00Z, not ${time}`);
    if (!hosts.includes(host)) refuse(`the host must be ${hosts.join(', ')}. This repository is public`);
    if (!isText(goal) || !isText(metric)) refuse('it needs a goal and a metric');
    if (!units.includes(unit)) refuse(`unknown unit "${unit}"`);
    if (!ofs.includes(of)) refuse(`"of" must be ${ofs.join(', ')}`);
    if (!isText(commit) || !/^[0-9a-f]{7,40}$/.test(commit)) refuse(`${commit} is not a commit in quotes`);
    if (!isText(result.eval) || !/^[0-9a-f]{12}$/.test(result.eval)) refuse('eval must be the 12 first characters of the hash of eval');
    if (!isNumber(value)) refuse('the value must be a number of 0 or more');
    if (note !== undefined && !isText(note)) refuse('the note must be a sentence');
    if (!Array.isArray(samples) || !samples.length || !samples.every(isSample(unit))) refuse('samples must be a list of numbers, and only a count can be 0');
    const expected = fromSamples(samples, of);
    if (Math.abs(value - expected) > 1e-9 * Math.max(1, expected)) {
      refuse(`the value is ${value}, and the ${of} of its samples is ${expected}`);
    }

    const key = [time, host, goal, metric].join(' ');
    if (results.has(key)) refuse(`it has the same time, host, goal and metric as line ${results.get(key).line}`);
    results.set(key, { line: i + 1, result: { ...result, value: expected } });
  }
  // Git joins the lines of two branches in any order. The keys begin with the time, and no two are equal.
  return [...results].sort(([a], [b]) => a < b ? -1 : 1).map(([, { result }]) => result);
}

/** An older definition of a metric cannot be compared with its target of today. */
const counts = (result, metric) =>
  result.unit === metric.unit && result.of === metric.of && result.samples.length >= metric.samples;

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
    const counted = own.flatMap(r => {
      const metric = goal.metrics.find(m => m.key === r.metric && counts(r, m));
      return metric ? { ...r, shown: show(r.value, r.unit, metric.target) } : [];
    });
    const metrics = goal.metrics.map(m => summarizeMetric(m, counted.filter(r => r.metric === m.key)));
    const worst = statuses.find(s => metrics.some(m => m.status === s));
    const [{ latest }] = metrics;
    const mixed = worst === 'met' && metrics.some(m => m.latest.commit !== latest.commit || m.latest.eval !== latest.eval);
    const status = mixed ? 'mixed' : worst;
    return {
      ...goal, metrics, status,
      commit: status === 'met' ? latest.commit : undefined,
      older: own.length - counted.length,
      lost: metrics.some(m => m.lost),
      // A goal is as old as its oldest metric.
      measured: metrics.flatMap(m => m.latest?.time ?? []).sort()[0],
      recent: counted.slice(-10).reverse(),
    };
  }).sort((a, b) => statuses.indexOf(a.status) - statuses.indexOf(b.status) || further(a, b));
}

/** The commit that meets all goals with one eval, if there is one. */
export function metBy(goals) {
  const [{ commit, metrics: [{ latest }] }] = goals;
  return goals.every(g => g.commit && g.commit === commit && g.metrics[0].latest.eval === latest.eval) ? commit : undefined;
}

export function isOld(time, now = Date.now()) {
  return now - Date.parse(time) > 14 * 24 * 60 * 60 * 1000;
}

/** The goals of each status, in words that are right for 0, 1 and more. */
export function tally(goals) {
  const parts = statuses.toReversed().map(s => `${goals.filter(g => g.status === s).length} ${words[s]}`);
  return `${goals.length} goals: ${parts.join(', ')}.`;
}

/** Two decimals, and as many more as it takes to see that a value is not its target. Without a target: all decimals. */
export function show(value, unit, target) {
  const format = (n, digits) => n.toLocaleString('en', { maximumFractionDigits: digits });
  let digits = target === undefined || target === value ? 20 : 2;
  while (digits < 20 && format(value, digits) === format(target, 20)) digits++;
  const number = format(value, digits);
  if (unit === 'count') return number;
  return number + (unit === 'x' || unit === '%' ? unit : ' ' + unit);
}

export function day(time) {
  return new Date(time).toLocaleDateString('en-GB', { day: 'numeric', month: 'short', year: 'numeric', timeZone: 'UTC' });
}

/** What a screen reader says for a dot. The label of a new eval in the picture is hidden from it. */
export function describe({ shown, time, commit, note, newEval }) {
  return `${newEval ? 'new eval, ' : ''}${shown}, ${day(time)}, commit ${commit.slice(0, 7)}${note ? '. ' + note : ''}`;
}
