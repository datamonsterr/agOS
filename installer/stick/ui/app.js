'use strict';
// Zero-option single-screen installer. Everything is preinstalled by default; the user only confirms the disk.

const main = document.getElementById('main');
const $ = (tag, props = {}, ...children) => {
  const node = document.createElement(tag);
  for (const [key, value] of Object.entries(props)) {
    if (key === 'class') node.className = value;
    else if (key in node) node[key] = value;
    else node.setAttribute(key, value);
  }
  node.append(...children.flat().filter(child => child !== null && child !== undefined && child !== false));
  return node;
};

async function api(path, body) {
  const options = body === undefined ? { signal: AbortSignal.timeout(15000) } : { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify(body) };
  const answer = await fetch('/api/' + path, options);
  const value = path === 'log' ? await answer.text() : await answer.json();
  if (!answer.ok) throw Error(value.error);
  return value;
}

let state = null; // the last answer of api/state
let shown = null; // the view on the screen, and its name
const form = { disk: null };

function page(title, text, body, buttons, note = '') {
  const noteLine = $('p', { class: 'note', role: 'status' }, note);
  const node = $('form', { autocomplete: 'off', noValidate: true },
    $('header', {}, $('h1', {}, title), text && $('p', {}, text)),
    $('div', { class: 'body' }, body),
    $('footer', {}, buttons.filter(b => b.back), noteLine, buttons.filter(b => !b.back)));
  node.addEventListener('submit', event => event.preventDefault());
  const scroller = node.querySelector('.body');
  const more = () => scroller.classList.toggle('more', scroller.scrollHeight - scroller.scrollTop - scroller.clientHeight > 4);
  scroller.addEventListener('scroll', more);
  new ResizeObserver(more).observe(scroller);
  for (const child of scroller.children) new ResizeObserver(more).observe(child);
  for (const change of ['input', 'change']) node.addEventListener(change, () => { if (noteLine.classList.contains('wrong')) node.say(''); });
  node.say = (message, wrong = true) => { noteLine.textContent = message.slice(0, 1).toUpperCase() + message.slice(1); noteLine.classList.toggle('wrong', wrong && !!message); };
  return node;
}

function button(label, action, props = {}) {
  const node = $('button', { type: 'button', ...props }, label);
  node.addEventListener('click', async () => {
    if (node.disabled) return;
    const own = node.closest('form');
    node.disabled = true;
    own.say('');
    try { await action(own); } catch (error) { own.say(error.message); }
    if (node.isConnected) { node.disabled = false; if (document.activeElement === document.body) node.focus(); }
  });
  return node;
}
const go = (label, action) => button(label, action, { class: 'go', id: 'go' });
const erase = (label, action) => button(label, action, { class: 'erase', id: 'go' });

function row(kind, group, checked, content, side, change) {
  const input = $('input', { type: kind, name: group, checked });
  input.addEventListener('change', () => change(input.checked));
  return $('label', { class: 'row' }, input, $('span', {}, content), side ? $('span', { class: 'side' }, side) : null);
}

function secretField(label, value, change, help) {
  const input = $('input', { type: 'password', value, spellcheck: false, autocomplete: 'off' });
  input.addEventListener('input', () => change(input.value));
  const show = $('button', { type: 'button' }, 'Show');
  show.addEventListener('click', () => {
    input.type = input.type === 'text' ? 'password' : 'text';
    show.textContent = input.type === 'text' ? 'Hide' : 'Show';
  });
  return { input, node: $('div', { class: 'with' }, $('label', { class: 'field' }, label, input), show, help && $('p', { class: 'help' }, help)) };
}

function wifiPanel(heading = 'Wi-Fi') {
  const list = $('div', { class: 'list' });
  const secret = $('div');
  const node = $('div', { class: 'list' }, $('h2', {}, heading), list, secret);
  let last = '', chosen = null, password = '';
  const join = go('Connect', async own => {
    if (!chosen) return;
    own.say(`Connecting to ${chosen.ssid}`, false);
    await api('wifi', { ssid: chosen.ssid, password });
    own.say('');
  });
  const choose = network => {
    chosen = network;
    password = '';
    const known = ['open', 'psk'].includes(network.security);
    const field = network.security === 'psk' && secretField(`Password of ${network.ssid}`, '', value => { password = value; });
    secret.replaceChildren($('div', { class: 'list' },
      known ? field && field.node : $('p', { class: 'notice' }, 'This network wants a user name of a company, and the installer cannot use it.'),
      known && $('div', {}, join)));
    if (field) field.input.focus();
  };
  const look = async () => {
    if (!node.isConnected) return;
    const found = await api('wifi').catch(() => null);
    const now = JSON.stringify(found && [found.card, found.networks.map(n => [n.ssid, n.bars])]);
    if (found && now !== last && !list.contains(document.activeElement)) {
      last = now;
      list.replaceChildren(...(found.networks.length
        ? found.networks.map(n => row('radio', 'wifi', chosen?.ssid === n.ssid, [$('b', {}, n.ssid)],
          `${n.security === 'open' ? 'Open, ' : ''}signal ${n.bars} of 4`, () => choose(n)))
        : [$('p', { class: 'help' }, found.card ? 'Looking for networks' : 'No Wi-Fi card detected. Install works offline; connect Ethernet or Wi-Fi after reboot.')]));
    }
    if (found?.card) api('wifi/scan', {}).catch(() => {});
    setTimeout(look, 4000);
  };
  setTimeout(look);
  return node;
}

const usableDisks = () => state.disks.filter(d => !d.refused);

function diskRows(change) {
  const rows = [...state.disks, ...state.no_choice.disks].map(d => {
    const text = [$('b', {}, d.model), $('small', {}, [d.kind, d.device, d.serial].filter(Boolean).join(', '))];
    const side = [d.size, $('br'), d.content ? $('span', { class: 'data' }, d.content[0].toUpperCase() + d.content.slice(1)) : d.refused ? '' : 'Empty'];
    if (d.refused) return $('div', { class: 'row off' }, $('span'), $('span', {}, text, $('small', {}, `${d.refused}.`)), $('span', { class: 'side' }, side));
    const node = row('radio', 'disk', form.disk === d.path, text, side, () => change(d));
    if (d.partitions.length) node.append($('span', { class: 'parts' }, d.partitions.flatMap(p => [p.name, p.size, p.holds, p.label].map(t => $('span', {}, t)))));
    return node;
  });
  return state.no_choice.removable ? [...rows, $('p', { class: 'help' }, 'USB disks and cards are not shown.')] : rows;
}

function noDisk() {
  const refused = state.disks.filter(d => d.refused && !d.too_small);
  return $('div', { class: 'notice' }, $('p', {}, $('b', {}, 'There is no disk that agOS can use.')),
    $('p', {}, state.raid
      ? 'The firmware hides the disks behind a RAID controller. Restart, open its settings, and change the mode of the disks from RAID, RST or Optane to AHCI.'
      : refused.length ? refused.map(d => `${d.model}: ${d.refused}.`).join(' ') : 'It needs an internal disk with 20 GB or more. USB disks and cards are not offered.'));
}

const marks = () => state.disks.map(d => d.mark);
const diskOf = path => state.disks.find(d => d.path === path);
const WHOLE_DISK = 'Everything is preinstalled with auto-updates enabled. Choose a disk to erase and install.';

// Single zero-option setup screen.

function installView() {
  const checks = $('div', { class: 'list checks' });
  const list = $('div', { class: 'list' });
  const summary = $('dl');
  const warning = $('div');
  const wifi = $('div');
  const start = erase('Erase disk and install', () => {
    if (!form.disk) throw Error('Choose a disk');
    const disk = diskOf(form.disk);
    const seen = marks();
    const chosen = disk ? disk.path : form.disk;
    return api('install', { disk: chosen, seen });
  });
  const node = page('Install agOS', WHOLE_DISK, [
    state.problem && $('p', { class: 'notice' }, state.problem + '.'),
    checks,
    $('h2', {}, 'Disk'),
    list,
    warning,
    summary,
    wifi,
  ], [start]);

  let waited = 0, lastChecks = '', lastDisks = '', lastSummary = '';
  const updateButton = () => {
    const disk = diskOf(form.disk);
    const usable = usableDisks();
    const ready = usable.length > 0 && state.checks.memory.state !== 'bad';
    start.textContent = disk ? `Erase ${disk.model} and install` : 'Erase disk and install';
    start.disabled = !ready;
    warning.replaceChildren(...(disk?.content
      ? [$('p', { class: 'notice' }, $('b', {}, `${disk.model} has ${disk.content}.`), ' All of it will be erased.')]
      : []));
  };

  node.update = () => {
    const c = state.checks;
    const usable = usableDisks();
    const net = c.network;
    const lines = [
      [c.memory.state === 'ok' ? 'ok' : 'wrong', 'Memory', `${c.memory.gb} GB` + { ok: '', little: '. agOS wants 4 GB, so agents have little room', bad: '. This is not enough for agOS' }[c.memory.state]],
      ['ok', 'Firmware', c.firmware === 'uefi' ? 'UEFI' : 'BIOS'],
      [net.state === 'ok' ? 'ok' : 'wait', 'Network', { ok: `Online, ${net.addresses.join(' and ')}`, bad: 'Offline (install runs locally; connect after reboot)', none: 'Offline (install runs locally; optional Wi-Fi below)', waiting: 'Checking network (install works offline)' }[net.state]],
    ];
    if (JSON.stringify(lines) !== lastChecks) {
      lastChecks = JSON.stringify(lines);
      checks.replaceChildren(...lines.map(([mark, name, text]) => $('div', { class: 'row plain' },
        $('span', { class: `mark ${mark}` }, { ok: '✓', wrong: '!', wait: '…' }[mark]), $('b', {}, name), $('span', {}, text))));
    }

    const nowDisks = JSON.stringify([state.disks, state.no_choice]);
    if (nowDisks !== lastDisks) {
      lastDisks = nowDisks;
      if (!usable.some(d => d.path === form.disk)) {
        form.disk = usable.length === 1 && !usable[0].content ? usable[0].path : null;
      }
      list.replaceChildren(...diskRows(d => { form.disk = d.path; updateButton(); start.focus(); }), ...(usable.length ? [] : [noDisk()]));
    }

    const disk = diskOf(form.disk);
    const machineName = disk?.name || state.name || 'agos-1';
    const keyCount = state.stick_keys.length;
    const access = keyCount
      ? `SSH enabled (${keyCount} key${keyCount > 1 ? 's' : ''} from AGOS-STICK) + Tailscale`
      : 'Local console + Tailscale (add *.pub to AGOS-STICK to enable SSH)';
    const nowSummary = JSON.stringify([machineName, state.zone, access]);
    if (nowSummary !== lastSummary) {
      lastSummary = nowSummary;
      summary.replaceChildren(
        $('dt', {}, 'Defaults'), $('dd', {}, `${machineName}, ${state.zone.replaceAll('_', ' ')}, auto-updates on`),
        $('dt', {}, 'Agents'), $('dd', {}, 'GOAT 2, Codex, Claude Code, Antigravity (agy), Copilot, DeepSeek (dsh), OpenCode, Gemini, Pi, Qwen, Goose, Aider'),
        $('dt', {}, 'MCP & tools'), $('dd', {}, 'Context7, agOS & Box MCP, Git, GitHub CLI, Node/Bun, Python/uv, C/C++, Chromium, Podman'),
        $('dt', {}, 'Access'), $('dd', {}, access),
      );
    }

    waited++;
    const offline = net.state !== 'ok' && waited > 4;
    if (offline && !wifi.firstChild) wifi.append(wifiPanel('Wi-Fi (optional — saved for first boot)'));
    if (net.state === 'ok') wifi.replaceChildren();

    updateButton();
  };
  return node;
}

// A stick that knows what to install.

function countdownView() {
  const seconds = $('p', { class: 'seconds', role: 'timer' });
  const node = page('Installing agOS on this computer', '', [seconds,
    $('p', { class: 'hero' }, `${state.disk.name || state.name} on ${state.disk.model}, ${state.disk.size}`),
    $('p', {}, state.disk.content ? `The disk has ${state.disk.content}. All of it will be erased.` : 'The disk is empty.')],
  [go('Stop', () => api('stop', {}))], 'It starts by itself. Press Enter to stop.');
  node.update = () => { seconds.textContent = state.seconds; };
  return node;
}

function askView() {
  const usable = usableDisks();
  form.disk = usable.length === 1 ? usable[0].path : null;
  const start = erase('', () => { if (!form.disk) throw Error('Choose a disk'); return api('install', { disk: form.disk, seen }); });
  const name = $('b');
  const label = () => {
    const disk = diskOf(form.disk);
    start.textContent = disk ? `Erase ${disk.model} and install` : 'Erase the disk and install';
    name.textContent = disk ? disk.name : state.name;
  };
  label();
  const seen = marks();
  return page('Erase this computer and install agOS?', WHOLE_DISK, [
    state.notice && $('p', { class: 'notice' }, state.notice, '.'),
    $('p', {}, 'It gets the name ', name, ' with all default coding agents, GOAT 2, MCP servers, and auto-updates.'),
    $('div', { class: 'list' }, diskRows(d => { form.disk = d.path; label(); start.focus(); })),
    usable.length === 1 && $('p', { class: 'help' }, 'Press Enter to erase it and install.')],
  [Object.assign(button('Back to overview', change), { back: true }), start]);
}

async function change() {
  form.disk = null;
  await api('change', {});
}

function networkView() {
  return page('This computer needs a network', 'Plug in a cable, or choose a Wi-Fi. Then the install goes on by itself.', [wifiPanel()],
    [Object.assign(button('Back to overview', change), { back: true })]);
}

function noDiskView() {
  return page('Nothing to install on', '', [noDisk()], [Object.assign(button('Back to overview', change), { back: true }), go('Look again', () => api('disks', {}))]);
}

function sticksView() {
  return page('Two sticks with agOS', 'Nothing was changed.', [
    $('p', { class: 'hero' }, 'Pull out one of them. The computer restarts by itself.'),
    $('p', {}, 'Each stick has its own configuration, and this computer cannot know which one you want.')], []);
}

function agosView() {
  return page('This computer has agOS already', 'Nothing was changed.', [
    $('p', { class: 'hero' }, 'Pull out the stick. The computer restarts by itself.')],
  [Object.assign(button('Install it again', () => api('again', {})), { back: true })], 'Press Tab for this.');
}

// The install and its end.

function logPart() {
  const text = $('pre', { id: 'log', hidden: true, tabIndex: 0 });
  const toggle = $('button', { type: 'button', class: 'small' }, 'Show the log');
  const fill = async () => {
    if (text.hidden || !text.isConnected) return;
    const end = text.scrollHeight - text.scrollTop - text.clientHeight < 40;
    text.textContent = await api('log').catch(() => text.textContent);
    if (end) text.scrollTop = text.scrollHeight;
    setTimeout(fill, 1000);
  };
  toggle.addEventListener('click', () => { text.hidden = !text.hidden; toggle.textContent = text.hidden ? 'Show the log' : 'Hide the log'; fill(); });
  return [$('div', {}, toggle), text];
}

function workingView() {
  const bar = $('i'), text = $('p'), steps = $('ol', { class: 'steps' });
  const node = page('Installing agOS', 'Copying agOS to the disk. Leave the stick in.', [
    $('div', { class: 'bar', role: 'progressbar' }, bar), text, steps, ...logPart()], []);
  let last = '';
  node.update = () => {
    bar.style.width = `${state.percent}%`;
    bar.parentNode.setAttribute('aria-valuenow', state.percent);
    text.textContent = state.text || ' ';
    const now = JSON.stringify(state.steps);
    if (now === last) return;
    last = now;
    steps.replaceChildren(...state.steps.map(s => $('li', { class: s.done ? '' : 'now' }, $('span', { class: `mark ${s.done ? '' : 'wait'}` }, s.done ? '✓' : '…'), s.name)));
  };
  return node;
}

function failedView() {
  return page('The install did not finish', '', [
    $('p', { class: 'notice' }, state.error.text),
    $('p', {}, state.error.saved ? 'The log is on the stick, in agos/install.log.' : 'The log could not be saved on the stick.'), ...logPart()],
  [Object.assign(button('Back to overview', async () => { await api('change', {}); }), { back: true }),
    go('Try again', () => api('install', { disk: state.disk.path }))]);
}

function doneView() {
  const { done } = state;
  const boxes = {};
  const wait = $('span');
  const has = id => done.bundle.includes(id);
  const saved = $('p', { role: 'status' });
  let writing = 0;
  const box = (name, title, why) => {
    const node = row('checkbox', name, state.kept[name], [$('b', {}, title), $('small', {}, why)], '', keep);
    boxes[name] = node.firstChild;
    return node;
  };
  const keep = async () => {
    writing++;
    await api('keep', { secrets: !!boxes.secrets?.checked, erase: boxes.erase.checked }).catch(error => node.say(error.message));
    state = await api('state').catch(() => state);
    writing--;
    node.update();
  };
  const old = $('p', { class: 'help' });
  const node = page(`${done.name} is ready`, '', [
    $('dl', {},
      $('dt', {}, 'Log in'), has('ssh')
        ? $('dd', {}, ...done.addresses.map(a => $('div', {}, $('code', {}, `ssh agent@${a}`))), $('small', {}, 'Its address can change after the restart. Its screen shows the new one.'))
        : $('dd', {}, 'At its own keyboard (auto-login, no password).', $('small', {}, 'Add an SSH key in ~/agos/config/machines.blood or on AGOS-STICK.')),
      $('dt', {}, 'First boot'), $('dd', {}, 'GOAT 2, Claude Code, Antigravity (agy) and Copilot finish installing in the background',
        $('small', {}, 'Auto-updates are on. Run agos hello to check addresses, Tailscale sign-in, and download status.'))),
    ...(state.unattended ? [state.kept.error && $('p', { class: 'notice' }, state.kept.text)] : [
      $('h2', {}, 'Use this stick for your other machines'),
      saved,
      done.has_secrets && box('secrets', 'Keep the Wi-Fi password and the Tailscale key on the stick', 'Whoever finds the stick can then join your Wi-Fi and your Tailscale network.'),
      old,
      box('erase', 'Erase the disk of other machines without asking', 'A computer with one disk is erased 30 seconds after it starts from this stick, whatever is on it.'),
    ]),
  ], [go('Restart now', () => api('restart', {}))]);
  node.querySelector('.note').append(wait);
  node.update = () => {
    wait.textContent = state.seconds === null ? 'Pull out the stick, and it restarts by itself.' : `Pull out the stick. It restarts by itself in ${state.seconds} s.`;
    if (!writing) for (const [name, input] of Object.entries(boxes)) input.checked = state.kept[name];
    old.textContent = state.kept.ever && !state.kept.secrets ? 'This stick had a password or a key before. Its memory can still hold a copy, so make a new Tailscale key and take back the old one.' : '';
    old.hidden = !old.textContent;
    saved.textContent = state.kept.text;
  };
  return node;
}

function startingView() {
  const now = $('p', { class: 'hero', role: 'status' });
  const node = page('Looking at this computer', 'Nothing is changed on it.', [now], []);
  node.update = () => { now.textContent = `${state.text}.`; };
  return node;
}

function troubleView() {
  return page('The installer had an error', '', [
    $('p', { class: 'notice' }, state.error.text), wayOut()], [go('Look again', () => api('disks', {}))]);
}

const wayOut = () => $('p', {}, 'If this stays, restart the computer. For the cause, press Ctrl+Alt+F2 and type ', $('code', {}, 'journalctl -b -u agos-installer -u agos-screen'), '.');

function noView(title, error) {
  console.error(error?.stack || error);
  const text = error?.message === 'Failed to fetch' ? 'The program behind this page has stopped.' : String(error?.message || error);
  if (shown === null && main.dataset.trouble === title + text) return;
  shown = null;
  main.dataset.trouble = title + text;
  main.replaceChildren($('form', {}, $('header', {}, $('h1', {}, title), $('p', {}, 'It tries again by itself.')),
    $('div', { class: 'body' }, $('p', { class: 'notice' }, text), wayOut())));
}

const VIEWS = {
  form: installView, starting: startingView, trouble: troubleView, countdown: countdownView, ask: askView,
  network: networkView, 'no-disk': noDiskView, 'two-sticks': sticksView, agos: agosView,
  working: workingView, failed: failedView, done: doneView,
};
const RAIL = [{ name: 'Install' }, { name: 'Installing' }, { name: 'Restart' }];

function show() {
  const node = VIEWS[state.screen]();
  node.update?.();
  main.replaceChildren(node);
  delete main.dataset.trouble;
  shown = { view: state.view, node };
  const now = { form: 0, ask: 0, countdown: 0, working: 1, failed: 1, done: 2 }[state.screen] ?? -1;
  document.getElementById('rail').replaceChildren(...RAIL.map((s, i) =>
    $('li', { class: i === now ? 'now' : i < now ? 'past' : '', ...(i === now ? { 'aria-current': 'step' } : {}) }, s.name)));
  document.getElementById('hint').textContent = state.screen === 'form' ? 'Arrows or Tab move, Space selects, Enter installs' : '';
  if (state.screen === 'agos') return;
  const open = node.querySelector('input[name=disk]') && !node.querySelector('input[name=disk]:checked');
  (open ? node.querySelector('input[name=disk]') : node.querySelector('#go:enabled') || node.querySelector('button:enabled'))?.focus();
}

let answered = performance.now();
async function loop() {
  let now = null;
  try {
    now = await api('state');
    answered = performance.now();
  } catch (error) {
    if (performance.now() - answered > 4000) noView(error.name === 'Error' ? 'The installer has a problem' : 'The installer does not answer', error);
  }
  if (now) {
    state = now;
    try {
      if (shown?.view !== state.view) show(); else shown.node.update?.();
    } catch (error) { noView('This page has an error', error); }
  }
  setTimeout(loop, 400);
}

document.addEventListener('keydown', event => {
  if (state?.screen === 'done') api('stay', {}).catch(() => {});
  document.body.classList.add('keys');
  if (event.target.matches?.('select:open')) return;
  const field = event.target.matches?.('input, select');
  if (event.key === 'Enter' && (field || event.target === document.body)) {
    event.preventDefault();
    if (event.target.matches('input[type=radio]:not(:checked)')) event.target.click(); else document.getElementById('go')?.click();
  }
  if (event.key.startsWith('Arrow') && event.target.matches('input[type=radio], select')) event.preventDefault();
  if ((event.key === 'ArrowDown' || event.key === 'ArrowUp') && event.target.id !== 'log') {
    event.preventDefault();
    const all = [...main.querySelectorAll('input, button, select')].filter(node => !node.disabled && node.offsetParent);
    const at = all.indexOf(event.target);
    (event.key === 'ArrowDown' ? all[at + 1] || all[0] : all[at - 1] || all.at(-1))?.focus();
  }
});
document.addEventListener('pointerdown', () => { if (state?.screen === 'done') api('stay', {}).catch(() => {}); });
document.body.classList.add('keys');
document.addEventListener('pointermove', event => { if (event.movementX || event.movementY) document.body.classList.remove('keys'); });
document.addEventListener('contextmenu', event => event.preventDefault());

loop();
