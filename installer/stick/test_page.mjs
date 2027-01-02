// Tests for the zero-option single-screen installer page without a browser.
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { test } from 'node:test';
import vm from 'node:vm';

const here = new URL('.', import.meta.url);
const read = name => readFileSync(new URL(name, here), 'utf8');
const bundle = JSON.parse(read('../bundle.json')), presets = JSON.parse(read('../presets.json'));

class Element {
  constructor(tag) { Object.assign(this, { tag, children: [], parent: null, className: '', dataset: {}, style: {}, listeners: {}, disabled: false, checked: false, offsetParent: true }); }
  get classList() {
    const names = () => this.className.split(' ').filter(Boolean);
    const toggle = (name, on = !names().includes(name)) => { this.className = [...names().filter(n => n !== name), ...(on ? [name] : [])].join(' '); };
    return { toggle, add: name => toggle(name, true), remove: name => toggle(name, false), contains: name => names().includes(name) };
  }
  get firstChild() { return this.children[0]; }
  get textContent() { return this.children.map(c => c.textContent ?? c).join(''); }
  set textContent(text) { this.replaceChildren(text); }
  get isConnected() { return true; }
  setAttribute(name, value) { this[name] = value; }
  append(...nodes) { for (const node of nodes) { if (node instanceof Element) node.parent = this; this.children.push(node); } }
  replaceChildren(...nodes) { this.children = []; this.append(...nodes); }
  addEventListener(name, work) { (this.listeners[name] ??= []).push(work); }
  matches(selectors) {
    return selectors.split(',').some(selector => selector.trim().match(/:not\(.*?\)|[.#:]?[\w-]+|\[.*?\]/g).every(part => {
      if (part.startsWith(':not')) return !this.matches(part.slice(5, -1));
      if (part[0] === '[') { const [name, value] = part.slice(1, -1).split('='); return this[name] === value; }
      if (part[0] === '.') return this.classList.contains(part.slice(1));
      if (part[0] === '#') return this.id === part.slice(1);
      return part === ':checked' ? this.checked : part === ':enabled' ? !this.disabled : part[0] === ':' ? false : this.tag === part;
    }));
  }
  querySelectorAll(selector) { return this.children.filter(c => c instanceof Element).flatMap(c => [...(c.matches(selector) ? [c] : []), ...c.querySelectorAll(selector)]); }
  querySelector(selector) { return this.querySelectorAll(selector)[0] ?? null; }
  closest(selector) { return this.matches(selector) ? this : this.parent?.closest(selector) ?? null; }
  focus() { document.activeElement = this; }
  fire(name) { for (let node = this; node; node = node.parent) for (const work of node.listeners[name] || []) work({ target: this, preventDefault() {}, stopPropagation() {} }); }
  click() {
    if (this.tag === 'input') { this.checked = this.type === 'radio' || !this.checked; this.fire('change'); }
    this.fire('click');
  }
}

const document = new Element('document');

const disk = (path, content = null, more = {}) => ({
  path, device: path, model: `Model ${path}`, serial: '', size: '500 GB', kind: 'SSD', content,
  partitions: content ? [{ name: 'p1', size: '1 GB', holds: 'NTFS', label: 'Photos' }] : [],
  refused: null, mark: `mark-${path}`, name: 'agos-1', ...more,
});

function open({ disks = [disk('a')], no_choice = { disks: [], removable: false }, network = { state: 'ok', addresses: ['192.0.2.15'] }, stick_keys = [], memory = { gb: 8, state: 'ok' } } = {}) {
  const body = new Element('body'), main = new Element('main');
  Object.assign(document, { children: [], listeners: {}, activeElement: body, body, createElement: tag => new Element(tag) });
  document.append(body);
  body.append(main, ...['rail', 'hint'].map(id => Object.assign(new Element('p'), { id })));
  main.id = 'main';
  document.getElementById = id => document.querySelector(`#${id}`);
  const calls = [];
  const fetch = (url, options = {}) => {
    if (!options.method) return new Promise(() => {});
    calls.push({ url, body: options.body ? JSON.parse(options.body) : null });
    return Promise.resolve({ ok: true, json: async () => ({}), text: async () => '' });
  };
  const context = vm.createContext({ document, console, AbortSignal, performance, Element, setTimeout() {}, fetch, ResizeObserver: class { observe() {} } });
  vm.runInContext(read('ui/app.js'), context);
  const state = {
    screen: 'form', view: 1, problem: null, bundle, presets, disks, no_choice, raid: false,
    stick_keys, chosen_keys: [], name: 'agos-1', zone: 'Asia/Ho_Chi_Minh',
    checks: { memory, firmware: 'uefi', network, clock: { time: '2027-01-02 00:00', corrected: false } },
  };
  const run = code => vm.runInContext(code, context);
  const answer = () => { context.answer = structuredClone(state); run('state = answer; shown ? shown.node.update?.() : show()'); };
  answer();
  return {
    calls,
    disk: () => run('form.disk'),
    now(change) { Object.assign(state, change); answer(); },
    text: selector => main.querySelectorAll(selector).map(node => node.textContent),
    title: () => main.querySelector('h1').textContent,
    names: () => main.querySelectorAll('input').map(input => input.name),
    go: () => document.getElementById('go'),
    press(...keys) {
      for (const key of keys) {
        const target = document.activeElement;
        for (const work of document.listeners.keydown) work({ key, target, preventDefault() {} });
        if (key === 'Enter' && target.tag === 'button') target.click();
      }
    },
  };
}

test('single empty disk is preselected on the one install screen, and Enter starts installing immediately', () => {
  for (const disks of [[disk('a')], [disk('a'), disk('b', null, { refused: 'Too small', too_small: true })]]) {
    const page = open({ disks });
    assert.equal(page.title(), 'Install agOS');
    assert.equal(page.disk(), 'a');
    assert.equal(page.go().disabled, false);
    assert.equal(document.activeElement.id, 'go');
    const summary = page.text('dd').join(' ');
    assert.ok(summary.includes('auto-updates on'), summary);
    assert.ok(summary.includes('GOAT 2'), summary);
    assert.ok(summary.includes('DeepSeek'), summary);
    assert.ok(summary.includes('Context7'), summary);
    assert.ok(summary.includes('Local console + Tailscale'), summary);
    page.press('Enter');
    assert.deepEqual(page.calls, [{ url: '/api/install', body: { disk: 'a', seen: disks.map(d => d.mark) } }]);
  }
});

test('stick SSH keys are auto-imported and shown in the summary', () => {
  const page = open({ stick_keys: [{ file: 'me.pub', key: 'ssh-ed25519 AAAA' }] });
  const summary = page.text('dd').join(' ');
  assert.ok(summary.includes('SSH enabled (1 key from AGOS-STICK)'), summary);
});

test('offline install is allowed without waiting for internet', () => {
  const page = open({ network: { state: 'none', addresses: [] } });
  assert.equal(page.go().disabled, false);
  page.press('Enter');
  assert.equal(page.calls.length, 1);
  assert.equal(page.calls[0].url, '/api/install');
});

test('with several disks, or with data on the only one, a person must choose before installing', () => {
  for (const disks of [[disk('a', 'Windows')], [disk('a'), disk('b')], [disk('a'), disk('b', 'Linux')]]) {
    const page = open({ disks });
    assert.equal(page.disk(), null);
    page.go().click();
    assert.equal(page.calls.length, 0);
    page.press('Enter');
    assert.equal(page.disk(), 'a');
    assert.equal(page.calls.length, 0);
    page.press('Enter');
    assert.equal(page.calls.length, 1);
    assert.equal(page.calls[0].body.disk, 'a');
  }
});

test('a disk that cannot be used is there with its reason, and cannot be chosen', () => {
  const page = open({
    disks: [disk('a', 'Linux'), disk('b', null, { refused: 'In use' })],
    no_choice: { disks: [disk('c', null, { refused: 'Read-only' })], removable: true },
  });
  assert.equal(page.names().length, 1);
  const rows = page.text('.row').join();
  for (const text of ['In use.', 'Read-only.', 'Photos']) assert.ok(rows.includes(text), text);
  assert.ok(page.text('.help').join().includes('USB disks and cards are not shown'));
  assert.deepEqual(open({ disks: [disk('a')] }).text('.help'), []);
});

test('the arrows wrap around visible controls', () => {
  const page = open({ disks: [disk('a'), disk('b')] });
  assert.equal(document.activeElement.name, 'disk');
  page.press('ArrowUp');
  assert.equal(document.activeElement.id, 'go');
  page.press('ArrowDown');
  assert.equal(document.activeElement.name, 'disk');
});
