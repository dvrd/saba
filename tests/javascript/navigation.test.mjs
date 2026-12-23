// The navigation runtime's decisions, against the least document it needs:
// which links open in place, and when a move becomes an ordinary navigation.
import assert from 'node:assert/strict';
import { afterEach, test } from 'node:test';
import { deferred, load, loadFresh, pageEvents, tick, unhandled } from './load.mjs';

// What the modules look for as they load.
pageEvents();
globalThis.document = { querySelector: () => null };

const saved = {};
for (const name of ['Node', 'Element', 'DocumentFragment', 'NodeFilter', 'document', 'location', 'history', 'sessionStorage',
  'fetch', 'getComputedStyle', 'matchMedia', 'pageNode', 'ResizeObserver']) saved[name] = globalThis[name];
afterEach(() => {
  for (const [name, value] of Object.entries(saved)) {
    if (value === undefined) delete globalThis[name];
    else globalThis[name] = value;
  }
  assert.deepEqual(unhandled.splice(0), []);
});

const table = {
  routes: [['/', [0]], ['/items/new', []], ['/items/:id', [0]], ['/other', [1]], ['/docs/*rest', [0, 1]]],
  reserved: ['/docs/api/', '/logout'], quiet: ['/items/quiet'], warm: true, transitions: false,
};

function link(href, attributes = {}) {
  return {
    localName: 'a', href: new URL(href, 'https://app.test/').href, isContentEditable: false,
    hasAttribute: (name) => name === 'href' || name in attributes,
    getAttribute: (name) => attributes[name] ?? null,
  };
}

const press = (target, event = {}) => ({
  type: 'click', button: 0, metaKey: false, ctrlKey: false, shiftKey: false, altKey: false, defaultPrevented: false,
  composedPath: () => [{}, target], preventDefault() { this.defaultPrevented = true; }, ...event,
});

test('a link opens in place only for a page the server would show in the same layout', async () => {
  globalThis.location = new URL('https://app.test/');
  const { opensInPlace, frameAt } = await load('navigation.js');
  const opens = (href, attributes) => opensInPlace(link(href, attributes), table, 0);
  for (const href of ['/', '/items/7', '/items/7?tab=2#part', '/docs/guide/a%20b']) assert.ok(opens(href), href);
  assert.ok(opens('/items/7', { target: '_self' }));
  for (const [href, attributes] of [
    ['https://elsewhere.test/items/7'], ['mailto:a@app.test'], ['/items/7', { target: '_blank' }],
    ['/items/7', { download: '' }], ['/items/7', { rel: 'nofollow external' }], ['/items/7', { 'data-saba-reload': '' }],
    ['/', { 'data-saba-recover': '' }],
    ['/other'], ['/unknown'], ['/items/'], ['/items/a%2Fb'], ['/items/%E0%A4%A'], ['/logout'], ['/docs/api/x'],
    ['/__saba/build/x'], ['/docs'],
  ]) assert.equal(opens(href, attributes), false, `${href} ${JSON.stringify(attributes ?? {})}`);
  // A literal route wins over a capture, as on the server.
  assert.deepEqual(frameAt(table, '/items/new'), []);
  assert.equal(opens('/items/new'), false);
  assert.equal(opensInPlace(link('/other'), table, 1), true);
});

test('a modified, secondary or prevented press stays the browser\'s', async () => {
  const { plainPress } = await load('navigation.js');
  assert.equal(plainPress(press()), true);
  for (const event of [{ button: 1 }, { metaKey: true }, { ctrlKey: true }, { shiftKey: true }, { altKey: true }, { defaultPrevented: true }]) {
    assert.equal(plainPress(press(null, event)), false, JSON.stringify(event));
  }
});

// A started layout on "/", with every request and script held by the test.
async function started({ script = () => {}, table: routes = table } = {}) {
  const events = pageEvents();
  const listeners = new Map();
  class Node { static ELEMENT_NODE = 1; static TEXT_NODE = 3; static DOCUMENT_POSITION_FOLLOWING = 4; }
  class Element extends Node {}
  class DocumentFragment extends Node {}
  Object.assign(globalThis, { Node, Element, DocumentFragment, NodeFilter: { SHOW_COMMENT: 128 } });
  const main = { parentElement: null, parentNode: null };
  const end = { data: '/saba-page', parentNode: main, before() {} };
  const start = { data: 'saba-page', parentNode: main, parentElement: main, nextSibling: end };
  const host = {
    dataset: { generation: 'g1', route: '/' }, removeAttribute() {},
    ownerDocument: { createTreeWalker: () => { const nodes = [start, end]; return { nextNode: () => nodes.shift() ?? null }; } },
  };
  const element = () => ({ setAttribute() {}, style: {}, remove() {}, append() {} });
  const world = { sent: [], assigned: [], pushed: [], scripts: [], shown: [], events, navigating: null };
  globalThis.document = {
    title: 'Home', documentElement: { lang: 'en' }, visibilityState: 'visible', activeElement: null,
    scrollingElement: { scrollLeft: 0, scrollTop: 0, scrollTo() {} },
    body: element(),
    head: { append(node) { if (node.type === 'module') { world.scripts.push(node); script(node, world); } } },
    querySelector: (selector) => selector.includes('data-saba-host') ? host : selector.includes('recover') ? { style: {} } : null,
    getElementById: () => null,
    createElement: element,
    createDocumentFragment: () => Object.assign(new DocumentFragment(), { childNodes: [], append(...nodes) { this.childNodes.push(...nodes); } }),
    addEventListener: (type, listener) => listeners.set(type, listener),
  };
  const place = new URL('https://app.test/');
  globalThis.location = Object.assign(place, { assign: (href) => world.assigned.push(href), reload: () => world.assigned.push('reload') });
  globalThis.history = {
    state: null, replaceState(state) { this.state = state; },
    pushState(state, _, href) { this.state = state; world.pushed.push(href); place.href = href; },
  };
  globalThis.sessionStorage = { getItem: () => null, setItem() {} };
  globalThis.getComputedStyle = () => ({ overflow: 'visible' });
  globalThis.fetch = (url, init) => {
    const request = { url: String(url), init, ...deferred() };
    world.sent.push(request);
    init.signal?.addEventListener('abort', () => request.reject(new DOMException('aborted', 'AbortError')));
    return request.promise;
  };
  const navigation = await loadFresh('navigation.js');
  const dom = await load('dom.js');
  const page = (name) => () => {
    world.shown.push(name);
    return Object.assign(new Node(), { nodeType: 8, childNodes: [], remove() {} });
  };
  world.entry = (route, name) => ({
    generation: 'g1', route, language: 'en', frame: 0, table: routes, Page: page(name),
    attachLayout: () => () => {}, attachPage: () => () => world.shown.push('home left'),
  });
  world.openPage = navigation.openPage;
  world.navigating = dom.navigating;
  navigation.openPage(world.entry('/', 'home'));
  world.press = (href) => {
    const event = press(link(href));
    listeners.get('click')(event);
    return event;
  };
  return world;
}

const description = (fields = {}) => ({
  generation: 'g1', frame: 0, route: '/items/:id', language: 'en', entry: '/__saba/build/g1/entry-1-0.mjs',
  preload: [], title: 'Item', params: { id: '7' }, starts: [], ...fields,
});
const answer = (body, init = {}) => new Response(JSON.stringify(body), { headers: { 'Content-Type': 'application/json; charset=utf-8' }, ...init });

test('a move asks the server, sends the starts beside the module, then shows the page', async () => {
  const world = await started();
  const event = world.press('/items/7#part');
  assert.equal(event.defaultPrevented, true);
  assert.equal(world.navigating(), true);
  assert.equal(world.sent[0].url, 'https://app.test/items/7');
  assert.equal(world.sent[0].init.headers['Saba-Navigate'], '1');
  assert.equal(world.sent[0].init.redirect, 'manual');
  world.sent[0].resolve(answer(description({ starts: ['/api/items/7'] })));
  await tick(5);
  assert.equal(world.sent[1].url, '/api/items/7');
  assert.equal(world.scripts[0].src, '/__saba/build/g1/entry-1-0.mjs');
  assert.deepEqual([world.shown, world.pushed, document.title], [[], [], 'Home'], 'nothing changes before the module runs');
  world.openPage(world.entry('/items/:id', 'item'));
  world.scripts[0].onload();
  await tick(5);
  assert.deepEqual(world.shown, ['home left', 'item']);
  assert.deepEqual(world.pushed, ['https://app.test/items/7#part']);
  assert.equal(document.title, 'Item');
  assert.equal(world.navigating(), false);
  assert.deepEqual(world.assigned, []);
  world.sent[1].resolve(answer({}));
});

test('any answer but the expected description opens the document', async () => {
  const cases = {
    'a refusal': (r) => r.resolve(answer({ error: 'forbidden' }, { status: 403 })),
    'a redirect': (r) => r.resolve({ ok: false, type: 'opaqueredirect', headers: new Headers(), body: null }),
    'a document': (r) => r.resolve(new Response('<!doctype html>', { headers: { 'Content-Type': 'text/html' } })),
    'other JSON': (r) => r.resolve(answer({ hello: 1 })),
    'broken JSON': (r) => r.resolve(new Response('{', { headers: { 'Content-Type': 'application/json' } })),
    'another build': (r) => r.resolve(answer(description({ generation: 'g2' }))),
    'another layout': (r) => r.resolve(answer(description({ frame: 1 }))),
    'an entry outside the build': (r) => r.resolve(answer(description({ entry: '/api/upload.js' }))),
    'no connection': (r) => r.reject(new TypeError('failed')),
  };
  for (const [name, settle] of Object.entries(cases)) {
    const world = await started();
    world.press('/items/7');
    settle(world.sent[0]);
    await tick(5);
    assert.deepEqual(world.assigned, ['https://app.test/items/7'], name);
    assert.deepEqual([world.pushed, world.shown, world.scripts.length], [[], [], 0], name);
    assert.equal(world.navigating(), false, name);
  }
});

test('a module that does not load, or throws as it runs, opens the document', async () => {
  for (const outcome of ['onerror', 'onload']) {
    const world = await started({ script: (node) => setTimeout(() => node[outcome]()) });
    world.press('/items/7');
    world.sent[0].resolve(answer(description()));
    await tick(10);
    assert.deepEqual([world.assigned, world.pushed, world.shown], [['https://app.test/items/7'], [], []], outcome);
  }
});

test('an answer that takes too long opens the document', async (t) => {
  t.mock.timers.enable({ apis: ['setTimeout'] });
  const world = await started();
  world.press('/items/7');
  t.mock.timers.tick(9_999);
  assert.deepEqual(world.assigned, []);
  t.mock.timers.tick(1);
  assert.deepEqual([world.assigned, world.sent[0].init.signal.aborted], [['https://app.test/items/7'], true]);
  t.mock.timers.reset();
  await tick(5);
  assert.deepEqual([world.assigned.length, world.pushed, world.shown], [1, [], []]);
});

test('a newer press cancels the one before, whose late answer changes nothing', async () => {
  const world = await started();
  world.press('/items/7');
  world.press('/items/7');
  assert.equal(world.sent.length, 1, 'a second press on the same link waits for the first');
  world.press('/items/8');
  assert.equal(world.sent[0].init.signal.aborted, true);
  world.sent[1].resolve(answer(description({ params: { id: '8' } })));
  await tick(5);
  world.openPage(world.entry('/items/:id', 'item'));
  world.scripts[0].onload();
  await tick(5);
  assert.deepEqual([world.pushed, world.assigned], [['https://app.test/items/8'], []]);
  assert.deepEqual(world.shown, ['home left', 'item']);
});

test('a layout kept by the back-forward cache stops its move and stays', async () => {
  const world = await started();
  world.press('/items/7');
  world.events.dispatch('pagehide', { persisted: true });
  assert.deepEqual([world.sent[0].init.signal.aborted, world.navigating(), world.shown], [true, false, []]);
  world.events.dispatch('pagehide', { persisted: false });
  assert.deepEqual(world.shown, ['home left']);
  await tick(5);
  assert.deepEqual(world.assigned, []);
});

test('get() takes an answer asked for ahead of it, once', async () => {
  globalThis.location = new URL('https://app.test/');
  const sent = [];
  globalThis.fetch = (url, init) => {
    const request = { url, init, ...deferred() };
    sent.push(request);
    init.signal.addEventListener('abort', () => request.reject(new DOMException('aborted', 'AbortError')));
    return request.promise;
  };
  const http = await load('http.js');
  http.askAhead('/api/a');
  const first = http.get('/api/a');
  assert.equal(sent.length, 1);
  sent[0].resolve(answer({ n: 1 }));
  assert.deepEqual((await first).data, { n: 1 });
  const second = http.get('/api/a');
  assert.equal(sent.length, 2, 'the answer was used twice');
  sent[1].resolve(answer({ n: 2 }));
  assert.deepEqual((await second).data, { n: 2 });
  // Cancelling the reader cancels the request it took.
  http.askAhead('/api/b');
  const controller = new AbortController();
  const cancelled = http.get('/api/b', { signal: controller.signal });
  controller.abort('gone');
  assert.equal((await cancelled).status, 'cancelled');
  assert.equal(sent[2].init.signal.aborted, true);
  // One nobody took is let go, and a request with its own headers takes none.
  http.askAhead('/api/c');
  const own = http.get('/api/c', { headers: { 'X-One': '1' } });
  assert.equal(sent.length, 5);
  sent[4].resolve(answer({}));
  await own;
  http.dropAhead();
  assert.equal(sent[3].init.signal.aborted, true);
});

// A build of files: the table names the file for each frame of a route.
const file = (name) => `/__saba/build/g1/${name}.json`;
const fileTable = {
  ...table,
  routes: [
    ['/', [0], [file('home')]], ['/items/new', [], []], ['/items/:id', [1, 0], [file('item-es'), file('item')]],
    ['/docs/*rest', [0], [file('docs')]], ['/all/*rest?', [0], [file('all')]],
  ],
  reserved: ['/docs/api/'],
};
const fileDescription = (fields = {}) => {
  const { params, starts, ...rest } = description(fields);
  return rest;
};

test('a build of files reads the description of the route in the shown frame', async () => {
  const world = await started({ table: fileTable });
  world.press('/items/7?tab=2#part');
  assert.equal(world.sent[0].url, file('item'));
  assert.equal(world.sent[0].init.headers['Saba-Navigate'], undefined);
  assert.equal(world.sent[0].init.cache, undefined, 'an immutable file may come from the cache');
  assert.equal(world.sent[0].init.redirect, 'manual');
  // As a plain static host types it.
  world.sent[0].resolve(new Response(JSON.stringify(fileDescription()), { headers: { 'Content-Type': 'application/json' } }));
  await tick(5);
  let props;
  world.openPage({ ...world.entry('/items/:id', 'item'), Page: (given) => { props = given; return Object.assign(new Node(), { nodeType: 8, childNodes: [], remove() {} }); } });
  world.scripts[0].onload();
  await tick(5);
  assert.deepEqual({ ...props.params }, { id: '7' });
  assert.ok(Object.isFrozen(props.params));
  assert.deepEqual([world.pushed, world.assigned, world.sent.length], [['https://app.test/items/7?tab=2#part'], [], 1]);
});

test('params read from the address are the ones the server sends', async () => {
  globalThis.location = new URL('https://app.test/');
  const { routeParams } = await load('template-entry.js');
  // The same addresses are asked of a server and of files in tests/browser.
  for (const [route, path, params] of [
    ['/items/:id', '/items/a%20b', { id: 'a b' }], ['/items/:id', '/items/caf%C3%A9', { id: 'caf\u00e9' }],
    ['/items/:id', '/items/50%25', { id: '50%' }], ['/items/:id', '/items/a+b', { id: 'a+b' }],
    ['/docs/*rest', '/docs/guide/a%20b', { rest: 'guide/a b' }], ['/all/*rest?', '/all', { rest: '' }],
    ['/all/*rest?', '/all/x/y', { rest: 'x/y' }],
  ]) assert.deepEqual({ ...routeParams(route, path) }, params, path);
  for (const [route, path] of [['/items/:id', '/items/a%2Fb'], ['/items/:id', '/items/7/'], ['/docs/*rest', '/docs'], ['/docs/*rest', '/docs/a//b']]) {
    assert.equal(routeParams(route, path), null, path);
  }
});

test('a missing file, a redirect or a page of HTML opens the document', async () => {
  const cases = {
    'a retired generation': (r) => r.resolve(new Response('Not Found', { status: 404, headers: { 'Content-Type': 'text/plain' } })),
    'an expired sign-in': (r) => r.resolve({ ok: false, type: 'opaqueredirect', headers: new Headers(), body: null }),
    'the fallback page of a host': (r) => r.resolve(new Response('<!doctype html>', { headers: { 'Content-Type': 'text/html' } })),
    'another build': (r) => r.resolve(answer(fileDescription({ generation: 'g2' }))),
    'null': (r) => r.resolve(answer(null)),
  };
  for (const [name, settle] of Object.entries(cases)) {
    const world = await started({ table: fileTable });
    world.press('/items/7');
    settle(world.sent[0]);
    await tick(5);
    assert.deepEqual([world.assigned, world.pushed, world.shown], [['https://app.test/items/7'], [], []], name);
  }
});
