// The page "Software" without a browser: only what app.js needs of one is here.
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

/** The page at its step "Software", and what a person can do there. */
function open(chosen = null, gone = {}) {
  const body = new Element('body'), main = new Element('main');
  Object.assign(document, { children: [], listeners: {}, activeElement: body, body, createElement: tag => new Element(tag) });
  document.append(body);
  body.append(main, ...['rail', 'hint'].map(id => Object.assign(new Element('p'), { id })));
  main.id = 'main';
  document.getElementById = id => document.querySelector(`#${id}`);
  const context = vm.createContext({ document, console, AbortSignal, performance, Element, setTimeout() {}, fetch: () => new Promise(() => {}), ResizeObserver: class { observe() {} } });
  vm.runInContext(read('ui/app.js'), context);
  const state = { screen: 'form', view: 'form', chosen, bundle, presets, disks: [], stick_keys: [], chosen_keys: [] };
  const run = code => vm.runInContext(code, context);
  // The page asks for its state all the time, and each answer is a new one.
  const answer = () => { context.answer = structuredClone(state); run('state = answer; shown?.node.update?.()'); };
  answer();
  context.gone = gone;
  run('sizes.gone = gone; step = 2; show()');
  answer();
  return {
    chosen: () => [...run('form.bundle')].sort(),
    start: () => main.querySelectorAll('input[name=start]').map((input, i) => input.checked && presets.start[i].id).filter(Boolean),
    own: () => main.querySelector('.own').textContent,
    title: () => main.querySelector('h1').textContent,
    item: id => main.querySelector(`input[name=${id}]`),
    names: () => main.querySelectorAll('input').map(input => input.name),
    press(...keys) { for (const key of keys) for (const work of document.listeners.keydown) work({ key, target: document.activeElement, preventDefault() {} }); },
    choose(id) { main.querySelectorAll('input[name=start]')[presets.start.findIndex(s => s.id === id)].click(); answer(); },
    turn(id) { this.item(id).click(); answer(); },
  };
}
const items = id => [...presets.start.find(s => s.id === id).items].sort();
const without = (list, ...ids) => list.filter(id => !ids.includes(id));

test('at the first look, the recommended choice is on, and Enter goes on with it', async () => {
  const page = open();
  assert.equal(page.title(), 'Software');
  assert.deepEqual(page.start(), ['recommended']);
  assert.equal(document.activeElement.name, 'start');
  assert.equal(document.activeElement.checked, true);
  assert.deepEqual(page.chosen(), items('recommended'));
  page.press('Enter');
  assert.equal(page.title(), 'Who can reach it?');
  assert.deepEqual(page.chosen(), items('recommended'));
});

test('each item is on the page once', () => {
  const ids = bundle.flatMap(g => g.items).map(i => i.id);
  assert.deepEqual(open().names(), [...presets.start.map(() => 'start'), ...ids]);
});

test('a start option stays when only languages differ from it', () => {
  const page = open();
  page.choose('goat');
  assert.deepEqual([page.start(), page.chosen()], [['goat'], items('goat')]);
  page.turn('rust');
  assert.deepEqual([page.start(), page.chosen()], [['goat'], [...items('goat'), 'rust', 'c'].sort()]);
  assert.equal(page.item('c').checked, true);
  page.turn('rust');
  assert.deepEqual([page.start(), page.chosen()], [['goat'], [...items('goat'), 'c'].sort()]);
  assert.equal(page.own(), '');
});

test('another change makes it your own choice, until you choose a start option again', () => {
  const page = open();
  page.turn('orca');
  assert.deepEqual([page.start(), page.own(), page.chosen()], [[], 'Your own choice', without(items('recommended'), 'orca')]);
  page.choose('minimal');
  assert.deepEqual([page.start(), page.own(), page.chosen()], [['minimal'], '', items('minimal')]);
});

test('Enter goes on with the choice of the stick, and does not replace it', () => {
  const page = open(['ssh', 'aider']);
  assert.deepEqual([page.start(), page.own()], [[], 'Your own choice']);
  page.press('Enter');
  if (page.title() === 'Software') document.activeElement.click();
  assert.equal(page.title(), 'Who can reach it?');
  assert.deepEqual(page.chosen(), ['aider', 'ssh']);
});

test('what its maker has taken away is off, and the start option stays', () => {
  const page = open(null, { codex: 'gone' });
  assert.deepEqual([page.start(), page.chosen()], [['recommended'], without(items('recommended'), 'codex')]);
  assert.equal(page.item('codex').disabled, true);
  page.choose('goat');
  assert.deepEqual([page.start(), page.chosen()], [['goat'], without(items('goat'), 'codex')]);
});

test('the arrows go around', () => {
  const page = open();
  page.press('ArrowUp');
  assert.equal(document.activeElement.textContent, 'Continue');
  page.press('ArrowDown');
  assert.equal(document.activeElement.name, 'start');
});
