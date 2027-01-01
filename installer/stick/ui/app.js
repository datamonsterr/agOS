'use strict';
// The page of the installer. What happens is decided in flow.py: this shows its state and sends answers.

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
let step = 0; // of the form
let zones = [];
let sizes = { ready: false, gone: {} };
// The answers of the form. They stay when somebody goes back.
const form = { name: null, zone: null, zoneChanged: false, disk: null, bundle: null, keys: null, reading: null, tailscale: '' };

// Parts that more than one page has.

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
  // An answer makes what was wrong old.
  for (const change of ['input', 'change']) node.addEventListener(change, () => { if (noteLine.classList.contains('wrong')) node.say(''); });
  node.say = (message, wrong = true) => { noteLine.textContent = message.slice(0, 1).toUpperCase() + message.slice(1); noteLine.classList.toggle('wrong', wrong && !!message); };
  return node;
}

// One button works at a time, and an error is shown beside it.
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
const back = action => Object.assign(button('Back', action), { back: true });
const go = (label, action) => button(label, action, { class: 'go', id: 'go' });
const erase = (label, action) => button(label, action, { class: 'erase', id: 'go' });

function row(kind, group, checked, content, side, change) {
  const input = $('input', { type: kind, name: group, checked });
  input.addEventListener('change', () => change(input.checked));
  return $('label', { class: 'row' }, input, $('span', {}, content), side ? $('span', { class: 'side' }, side) : null);
}

const amount = bytes => bytes >= 1e9 ? (bytes / 1e9).toFixed(1) + ' GB' : Math.ceil(bytes / 1e6) + ' MB';
function download(ids) {
  if (!sizes.ready) return null;
  const names = new Set(ids.flatMap(id => sizes.needs[id] || []));
  return [...names].reduce((sum, name) => sum + sizes.sizes[name], 0);
}

// The servers come from their makers when the machine starts for the first time.
function downloadText(ids) {
  const now = download(ids);
  if (now === null) return 'Counting the download';
  const later = state.bundle.flatMap(g => g.items).filter(i => ids.includes(i.id)).reduce((sum, i) => sum + (i.first_start_mb || 0), 0);
  return (now ? `${amount(now)} to download` : 'All of it is on the stick') + (later ? `, and about ${amount(later * 1e6)} at the first start` : '');
}

const chosenText = () => `${form.bundle.size} of ${state.bundle.flatMap(g => g.items).length} chosen`;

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

function wifiPanel() {
  const list = $('div', { class: 'list' });
  const secret = $('div');
  const node = $('div', { class: 'list' }, $('h2', {}, 'Wi-Fi'), list, secret);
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
        : [$('p', { class: 'help' }, found.card ? 'Looking for networks' : 'This computer has no Wi-Fi card that works here. Plug in a network cable.')]));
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
    // Seen only when this disk is chosen.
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
// What the owner agrees to is the disks as this page has shown them.
const marks = () => state.disks.map(d => d.mark);
const diskOf = path => state.disks.find(d => d.path === path);

// The questions of the first machine.

const STEPS = [
  { name: 'Check', view: checksView },
  { name: 'Machine', view: machineView },
  { name: 'Disk', view: diskView },
  { name: 'Software', view: bundleView },
  { name: 'Access', view: accessView, when: () => form.bundle.has('ssh') || form.bundle.has('tailscale') },
  { name: 'Install', view: summaryView },
];
function move(by) {
  do step += by; while (STEPS[step].when && !STEPS[step].when());
  show();
}

function checksView() {
  const rows = $('div', { class: 'list checks' });
  const wifi = $('div');
  const next = go('Continue', () => move(1));
  const node = page('Is this computer ready?', '', [state.problem && $('p', { class: 'notice' }, state.problem + '. So here are the questions again.'), rows, wifi], [next]);
  let waited = 0, last = '';
  node.update = () => {
    const c = state.checks;
    const usable = usableDisks();
    const net = c.network;
    const lines = [
      [c.memory.state === 'ok' ? 'ok' : 'wrong', 'Memory', `${c.memory.gb} GB` + { ok: '', little: '. agOS wants 4 GB, so agents have little room', bad: '. This is not enough for agOS' }[c.memory.state]],
      [usable.length ? 'ok' : 'wrong', 'Disk', usable.map(d => `${d.model}, ${d.size}`).join(' and ') || 'None that agOS can use'],
      ['ok', 'Firmware', c.firmware === 'uefi' ? 'UEFI' : 'BIOS'],
      [{ ok: 'ok', bad: 'wrong' }[net.state] || 'wait', 'Network', { ok: `Online, ${net.addresses.join(' and ')}`, bad: net.error, none: 'Plug in a cable, or choose a Wi-Fi below', waiting: 'Looking for a network' }[net.state]],
      [net.state === 'ok' ? 'ok' : 'wait', 'Clock', net.state === 'ok' ? `${c.clock.time} UTC${c.clock.corrected ? ', corrected' : ''}` : 'Set from the network'],
    ];
    if (JSON.stringify(lines) !== last) {
      last = JSON.stringify(lines);
      rows.replaceChildren(...lines.map(([mark, name, text]) => $('div', { class: 'row plain' },
        $('span', { class: `mark ${mark}` }, { ok: '✓', wrong: '!', wait: '…' }[mark]), $('b', {}, name), $('span', {}, text))),
      ...(usable.length ? [] : [noDisk()]));
    }
    waited++;
    const offline = net.state !== 'ok' && waited > 6;
    if (offline && !wifi.firstChild) wifi.append(wifiPanel());
    if (net.state === 'ok') wifi.replaceChildren();
    const ready = net.state === 'ok' && usable.length && c.memory.state !== 'bad';
    if (next.disabled === !!ready) {
      next.disabled = !ready;
      if (ready) next.focus();
    }
  };
  return node;
}

function machineView() {
  form.name ??= state.name;
  if (!form.zoneChanged) form.zone = state.zone;
  const name = $('input', { type: 'text', value: form.name, maxLength: 63, spellcheck: false, id: 'name' });
  name.addEventListener('input', () => { form.name = name.value.trim(); });
  const zone = $('select', {}, zones.map(z => $('option', { value: z }, z.replaceAll('_', ' '))));
  zone.value = form.zone;
  zone.addEventListener('change', () => { form.zone = zone.value; form.zoneChanged = true; });
  const node = page('Name and time zone', '', [
    $('div', { class: 'two' }, $('label', { class: 'field' }, 'Name', name), $('label', { class: 'field' }, 'Time zone', zone)),
  ], [back(() => move(-1)), go('Continue', () => {
    if (!/^[a-z0-9]([a-z0-9-]*[a-z0-9])?$/.test(form.name)) { name.focus(); throw Error('A name has a-z, 0-9 and -, with no - at the start or end'); }
    move(1);
  })]);
  // The guess from the network can come later than this page. An open list stays as it is.
  node.update = () => { if (!form.zoneChanged && document.activeElement !== zone) zone.value = form.zone = state.zone; };
  return node;
}

const WHOLE_DISK = 'agOS uses the whole disk. Everything on it is erased. It cannot share a disk with another system.';

function diskView() {
  const list = $('div', { class: 'list' });
  const node = page('Which disk?', WHOLE_DISK, [list], [back(() => move(-1)), go('Continue', () => {
    if (!form.disk) throw Error('Choose a disk');
    move(1);
  })]);
  let last = '';
  node.update = () => {
    const now = JSON.stringify([state.disks, state.no_choice]);
    if (now === last) return;
    last = now;
    const usable = usableDisks();
    // Only an empty disk is chosen before somebody has looked at it, and only when there is no other one.
    if (!usable.some(d => d.path === form.disk)) form.disk = usable.length === 1 && !usable[0].content ? usable[0].path : null;
    list.replaceChildren(...diskRows(d => { form.disk = d.path; }), ...(usable.length ? [] : [noDisk()]));
  };
  return node;
}

// The start option that gives this choice, with any languages. None: somebody made it by hand.
function startOf(chosen) {
  const { start, languages } = state.presets;
  const others = state.bundle.flatMap(g => g.items).map(i => i.id).filter(id => !(id in languages) && !sizes.gone[id]);
  return start.find(option => others.every(id => option.items.includes(id) === chosen.has(id)))?.id;
}

function bundleView() {
  const total = $('span'), own = $('span', { class: 'own', role: 'status' }), draws = [];
  const choice = (kind, group, item, change, draw) => {
    const node = row(kind, group, false, [$('b', {}, item.title), $('small', {}, item.why)], '', on => { change(on); node.closest('form').update(); });
    draws.push(() => draw(node.firstChild, node));
    return node;
  };
  const starts = state.presets.start.map(option => choice('radio', 'start', option,
    () => { form.bundle = new Set(option.items); }, input => { input.checked = startOf(form.bundle) === option.id; }));
  const take = (id, on) => {
    form.bundle[on ? 'add' : 'delete'](id);
    // Rust needs the linker of C. Without Rust, C stays: it can be there for something else.
    if (on) for (const needed of state.presets.languages[id] || []) form.bundle.add(needed);
  };
  const groups = state.bundle.map(group => $('section', {}, $('h2', {}, group.title),
    $('div', { class: 'sheet items' }, group.items.map(item => choice('checkbox', item.id, item, on => take(item.id, on), (input, node) => {
      const gone = sizes.gone[item.id];
      Object.assign(input, { checked: form.bundle.has(item.id), disabled: !!gone });
      node.classList.toggle('off', !!gone);
      if (gone) node.querySelector('small').textContent = `Cannot be downloaded: ${gone}`;
    })))));
  const node = page('Software', '', [
    $('section', {}, $('h2', {}, 'Start with', own), $('div', { class: 'sheet starts', role: 'radiogroup', 'aria-label': 'Start with' }, starts)),
    ...groups], [back(() => move(-1)), go('Continue', () => move(1))]);
  node.querySelector('.note').append(total);
  node.update = () => {
    // What its maker has taken away cannot be chosen.
    for (const id of Object.keys(sizes.gone)) form.bundle.delete(id);
    for (const draw of draws) draw();
    own.textContent = startOf(form.bundle) ? '' : 'Your own choice';
    total.textContent = `${chosenText()}. ${downloadText([...form.bundle])}`;
  };
  return node;
}

function keyRow(key, list) {
  const on = form.keys.get(key.key)?.on ?? true;
  form.keys.set(key.key, { ...key, on });
  if ([...list.children].some(child => child.dataset.key === key.key)) return;
  const node = row('checkbox', 'key', on, [$('b', {}, key.comment || 'Key without a name'),
    $('small', {}, key.type + (key.file ? ` from ${key.file} on the stick` : '')), $('small', { class: 'mono' }, key.fingerprint)], '',
    checked => { form.keys.get(key.key).on = checked; });
  node.dataset.key = key.key;
  list.append(node);
}

function accessView() {
  const ssh = form.bundle.has('ssh'), tailscale = form.bundle.has('tailscale');
  const list = $('div', { class: 'list' });
  const parts = [];
  let user;
  if (ssh) {
    form.keys ??= new Map();
    for (const key of form.keys.values()) keyRow(key, list);
    const files = new Map(state.stick_keys.map(k => [k.key, k.file]));
    const keys = [...new Set([...files.keys(), ...state.chosen_keys])];
    form.reading ??= keys.length ? api('keys/show', { keys }) : Promise.resolve([]);
    form.reading.then(found => found.forEach(k => keyRow({ ...k, file: files.get(k.key) }, list))).catch(error => { form.reading = null; node.say(error.message); });
    user = $('input', { type: 'text', spellcheck: false, id: 'github' });
    const typed = $('input', { type: 'text', spellcheck: false, id: 'typed', placeholder: 'ssh-ed25519 AAAA…' });
    const get = button('Get keys', async () => {
      if (!user.value.trim()) { user.focus(); throw Error('Type a GitHub user name'); }
      (await api('keys/github', { user: user.value })).forEach(k => keyRow(k, list));
    });
    const add = button('Add', async () => {
      (await api('keys/show', { keys: [typed.value] })).forEach(k => keyRow(k, list));
      typed.value = '';
    });
    // Enter in a field means the button beside it, and not the end of the page.
    for (const [input, beside] of [[user, get], [typed, add]]) input.addEventListener('keydown', event => { if (event.key === 'Enter') { event.preventDefault(); event.stopPropagation(); beside.click(); } });
    parts.push($('h2', {}, 'Keys that can log in with SSH'), list,
      $('div', { class: 'with' }, $('label', { class: 'field' }, 'From a GitHub user', user), get),
      $('div', { class: 'with' }, $('label', { class: 'field' }, 'Or type a public key', typed), add),
      $('p', { class: 'help' }, 'Your computer shows the same fingerprint with ', $('code', {}, 'ssh-keygen -lf KEY.pub'), '. A file *.pub on this stick is in the list by itself.'));
  }
  if (tailscale) {
    parts.push($('h2', {}, 'Tailscale'), secretField('Auth key, if you have one', form.tailscale, value => { form.tailscale = value; },
      'Use a reusable key for more than one machine. Without a key, the screen of the machine shows a link to sign in after the first start.').node);
  }
  const node = page('Who can reach it?', '', parts, [back(() => move(-1)), go('Continue', async () => {
    // Enter can come before the keys of the stick are here.
    await form.reading;
    if (!node.isConnected) return;
    if (ssh && ![...form.keys.values()].some(k => k.on)) { user.focus(); throw Error('SSH needs a key. Add one, or go back and turn SSH off'); }
    move(1);
  })]);
  return node;
}

function summaryView() {
  const disk = diskOf(form.disk);
  if (!disk) { step = STEPS.findIndex(s => s.view === diskView); return diskView(); }
  const keys = form.bundle.has('ssh') ? [...form.keys.values()].filter(k => k.on) : [];
  const titles = state.bundle.flatMap(g => g.items).filter(i => form.bundle.has(i.id)).map(i => i.title);
  const software = $('small'), warning = $('div');
  api('warnings', { bundle: [...form.bundle] }).then(lines => { if (lines.length) warning.append($('p', { class: 'notice' }, lines.join(' '))); }).catch(() => {});
  const seen = marks();
  const node = page('Ready to install', '', [
    disk.content ? $('p', { class: 'notice' }, $('b', {}, `${disk.model} has ${disk.content}.`), ' All of it is lost.') : null,
    warning,
    $('dl', {},
      $('dt', {}, 'Disk'), $('dd', {}, `${disk.model}, ${disk.size}`, $('small', {}, [disk.device, disk.serial].filter(Boolean).join(', '))),
      $('dt', {}, 'Name'), $('dd', {}, form.name, $('small', {}, form.zone.replaceAll('_', ' '))),
      $('dt', {}, 'Software'), $('dd', {}, chosenText(), software),
      $('dt', {}, 'Log in'), $('dd', {}, keys.length ? `SSH with ${keys.length} key${keys.length > 1 ? 's' : ''}` : 'Only at its own keyboard', $('small', {}, keys.map(k => k.comment || k.type).join(', ')))),
  ], [back(() => move(-1)), erase(`Erase ${disk.model} and install`, () => api('install', {
    seen, name: form.name, disk: form.disk, timezone: form.zone, bundle: [...form.bundle], ssh_keys: keys.map(k => k.key),
    ...(form.bundle.has('tailscale') ? { tailscale_key: form.tailscale } : {}),
  }))]);
  node.update = () => { software.textContent = `${titles.join(', ')}. ${downloadText([...form.bundle])}`; };
  return node;
}

// A stick that knows what to install.

function countdownView() {
  const seconds = $('p', { class: 'seconds', role: 'timer' });
  const node = page(`Installing agOS on this computer`, '', [seconds,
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
    $('p', {}, 'It gets the name ', name, ' and the software that you chose for this stick.'),
    $('div', { class: 'list' }, diskRows(d => { form.disk = d.path; label(); start.focus(); })),
    usable.length === 1 && $('p', { class: 'help' }, 'Press Enter to erase it and install.')],
  [Object.assign(button('Change the configuration', change), { back: true }), start]);
}

async function change() {
  Object.assign(form, { name: null, zone: null, zoneChanged: false, disk: null, bundle: null, keys: null, reading: null });
  step = 0;
  await api('change', {});
}

function networkView() {
  return page('This computer needs a network', 'Plug in a cable, or choose a Wi-Fi. Then the install goes on by itself.', [wifiPanel()],
    [Object.assign(button('Change the configuration', change), { back: true })]);
}

function noDiskView() {
  return page('Nothing to install on', '', [noDisk()], [Object.assign(button('Change the configuration', change), { back: true }), go('Look again', () => api('disks', {}))]);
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
  const node = page(`Installing ${state.unattended ? 'agOS' : form.name || 'agOS'}`, 'This takes some minutes. Leave the stick in.', [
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
  // A download can be the reason.
  counted();
  return page('The install did not finish', '', [
    $('p', { class: 'notice' }, state.error.text),
    $('p', {}, state.error.saved ? 'The log is on the stick, in agos/install.log.' : 'The log could not be saved on the stick.'), ...logPart()],
  [Object.assign(button('Change the answers', async () => { await api('change', {}); }), { back: true }),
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
  const signIn = has('tailscale') && !done.tailscale_key;
  const node = page(`${done.name} is ready`, '', [
    $('dl', {},
      $('dt', {}, 'Log in'), has('ssh') ? $('dd', {}, ...done.addresses.map(a => $('div', {}, $('code', {}, `ssh agent@${a}`))), $('small', {}, 'Its address can change after the restart. Its screen shows the new one.')) : $('dd', {}, 'At its own keyboard. It asks for no password.'),
      $('dt', {}, 'First start'), $('dd', {}, 'Its screen shows how to connect', $('small', {}, signIn ? 'It also shows the link to sign in to Tailscale, and the other sign-ins that are open.' : 'It also shows the sign-ins that are still open.'))),
    ...(state.unattended ? [state.kept.error && $('p', { class: 'notice' }, state.kept.text)] : [
      $('h2', {}, 'Use this stick for your other machines'),
      saved,
      done.has_secrets && box('secrets', 'Keep the Wi-Fi password and the Tailscale key on the stick', 'Whoever finds the stick can then join your Wi-Fi and your Tailscale network.' +
        (done.tailscale_key ? ' Use a reusable key for more than one machine.' : '')),
      old,
      box('erase', 'Erase the disk of other machines without asking', 'A computer with one disk is erased 30 seconds after it starts from this stick, whatever is on it.'),
    ]),
  ], [go('Restart now', () => api('restart', {}))]);
  node.querySelector('.note').append(wait);
  node.update = () => {
    wait.textContent = state.seconds === null ? 'Pull out the stick, and it restarts by itself.' : `Pull out the stick. It restarts by itself in ${state.seconds} s.`;
    // The boxes show what is on the stick, and not only what somebody wanted.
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

// The page is never empty: this needs no answer of the installer, and no other part of the page.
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
  starting: startingView, trouble: troubleView, countdown: countdownView, ask: askView, network: networkView, 'no-disk': noDiskView, 'two-sticks': sticksView,
  agos: agosView, working: workingView, failed: failedView, done: doneView,
};

// The loop.

function show() {
  if (state.screen === 'form') {
    form.bundle ??= new Set(state.chosen || state.bundle.flatMap(g => g.items).filter(i => i.default).map(i => i.id));
  }
  const node = state.screen === 'form' ? STEPS[step].view() : VIEWS[state.screen]();
  node.update?.(); // before it is on the screen: with an error in it, the page would be half empty
  main.replaceChildren(node);
  delete main.dataset.trouble;
  shown = { view: state.view, node };
  const install = STEPS.length - 1, restart = STEPS.length;
  const now = { form: step, working: install, failed: install, done: restart, ask: install, countdown: install }[state.screen] ?? -1;
  document.getElementById('rail').replaceChildren(...[...(state.unattended ? [STEPS[install]] : STEPS), { name: 'Restart' }].map((s, i, all) => {
    const at = i === all.length - 1 ? restart : state.unattended ? install : i;
    return $('li', { class: at === now ? 'now' : at < now ? 'past' : '', ...(at === now ? { 'aria-current': 'step' } : {}) }, s.name);
  }));
  document.getElementById('hint').textContent = state.screen === 'form' ? 'Arrows or Tab move, Space selects, Enter goes on, Esc goes back' : '';
  // With one disk, Enter goes on. With more, somebody has to choose first.
  // On a computer that has agOS, Enter does nothing: two of them would erase it.
  if (state.screen === 'agos') return;
  const open = node.querySelector('input[name=disk]') && !node.querySelector('input[name=disk]:checked');
  // The page for the software starts at its first question. Enter goes on from there too.
  (open ? node.querySelector('input[name=disk]') : node.querySelector('input[name=start]:checked') || node.querySelector('#go:enabled') || node.querySelector('button:enabled'))?.focus();
}

let answered = performance.now();
async function loop() {
  let now = null;
  try {
    now = await api('state');
    answered = performance.now();
  } catch (error) {
    // It starts again by itself when it ends, and that takes a moment.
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
  // An open list has its own keys.
  if (event.target.matches?.('select:open')) return;
  const field = event.target.matches?.('input, select');
  if (event.key === 'Enter' && (field || event.target === document.body)) {
    event.preventDefault();
    // On a disk that is not chosen, it chooses. It must not go on with another one.
    if (event.target.matches('input[type=radio]:not(:checked)')) event.target.click(); else document.getElementById('go')?.click();
  }
  if (event.key === 'Escape' && state?.screen === 'form' && step > 0) move(-1);
  // They only move. A browser would also choose another disk or time zone on the way.
  if (event.key.startsWith('Arrow') && event.target.matches('input[type=radio], select')) event.preventDefault();
  if ((event.key === 'ArrowDown' || event.key === 'ArrowUp') && event.target.id !== 'log') {
    event.preventDefault();
    const all = [...main.querySelectorAll('input, button, select')].filter(node => !node.disabled && node.offsetParent);
    // After the last one comes the first one: a long list has two ways to each end.
    const at = all.indexOf(event.target);
    (event.key === 'ArrowDown' ? all[at + 1] || all[0] : all[at - 1] || all.at(-1))?.focus();
  }
});
document.addEventListener('pointerdown', () => { if (state?.screen === 'done') api('stay', {}).catch(() => {}); });
// The arrow of the mouse shows only when somebody moves it.
document.body.classList.add('keys');
document.addEventListener('pointermove', event => { if (event.movementX || event.movementY) document.body.classList.remove('keys'); });
// A right click has no use here.
document.addEventListener('contextmenu', event => event.preventDefault());

async function counted() {
  sizes = await api('sizes').catch(() => sizes);
  if (!sizes.ready) setTimeout(counted, 2000);
}
async function named() {
  zones = await api('zones').catch(() => zones);
  if (!zones.length) setTimeout(named, 1000);
}
named();
counted();
loop();
