import { readFile } from 'node:fs/promises';
import test from 'node:test';
import assert from 'node:assert/strict';

const source = await readFile(new URL('../../src/modules/dom.js', import.meta.url), 'utf8');
const runtime = await import(`data:text/javascript;base64,${Buffer.from(source).toString('base64')}`);
const httpSource = await readFile(new URL('../../src/modules/http.js', import.meta.url), 'utf8');
const http = await import(`data:text/javascript;base64,${Buffer.from(httpSource).toString('base64')}`);

// No application modules or DOM globals are needed to load the shared runtime.
test('query parameters preserve fragment precedence and duplicate values', () => {
  globalThis.location = { search: '?token=search&tag=a&tag=b', hash: '#token=hash&tag=c' };
  assert.equal(runtime.queryParams().get('token'), 'hash');
  assert.deepEqual(runtime.queryParams().getAll('tag'), ['c', 'a', 'b']);
  assert.equal(runtime.queryParams('search').get('token'), 'search');
  assert.equal(runtime.queryParams('hash').get('token'), 'hash');
  assert.throws(() => runtime.queryParams('invalid'), TypeError);
});

test('session storage distinguishes missing state from valid falsy JSON values', () => {
  const values = new Map();
  globalThis.sessionStorage = {
    getItem: key => values.get(key) ?? null,
    setItem: (key, value) => values.set(key, value),
  };
  assert.equal(runtime.readSessionData('missing'), null);
  for (const value of [false, 0, '', { token: 'saved' }]) {
    runtime.writeSessionData('state', value);
    assert.deepEqual(runtime.readSessionData('state'), value);
  }
  values.set('state', '{broken');
  assert.equal(runtime.readSessionData('state'), null);
});

test('storage read failures are optional and required writes fail visibly', () => {
  globalThis.sessionStorage = {
    getItem() { throw new Error('blocked'); },
    setItem() { throw new Error('quota'); },
  };
  assert.equal(runtime.readSessionData('state'), null);
  assert.throws(() => runtime.writeSessionData('state', {}), /Allow site storage/);
});

test('password validation counts characters and limits encoded bytes', () => {
  assert.match(runtime.validatePassword('short', { newPassword: true }), /12/);
  assert.equal(runtime.validatePassword('😀'.repeat(12), { newPassword: true }), '');
  assert.equal(runtime.validatePassword('short'), '');
  assert.match(runtime.validatePassword('😀'.repeat(257)), /too long/);
});

test('a javascript: URL is refused in every spelling the URL parser still reads as one', () => {
  for (const url of ['javascript:alert(1)', 'JavaScript:alert(1)', ' \u0000javascript:alert(1)',
    'java\tscript:alert(1)', 'java\nscript:alert(1)', 'javascript\r:alert(1)']) {
    assert.throws(() => runtime.checkedAttribute('href', url), /javascript: URL/, JSON.stringify(url));
  }
  assert.throws(() => runtime.checkedAttribute('formAction', 'java\tscript:x'), /javascript: URL/);
  assert.equal(runtime.checkedAttribute('href', '/javascript:docs'), '/javascript:docs');
  assert.equal(runtime.checkedAttribute('title', 'javascript:x'), 'javascript:x');
  assert.equal(runtime.checkedAttribute('href', runtime.trusted('javascript:void 0')), 'javascript:void 0');
});

test('document URL schemes are refused while image and media data URLs remain allowed', () => {
  for (const attribute of ['href', 'action', 'formaction', 'xlink:href']) {
    assert.throws(() => runtime.checkedAttribute(attribute, 'data:text/html,hi'), /data: URL/);
  }
  for (const tag of ['iframe', 'embed', 'object', 'IFRAME']) {
    assert.throws(() => runtime.checkedAttribute('src', 'data:text/html,hi', tag), /data: URL/);
  }
  for (const tag of ['img', 'video']) {
    assert.equal(runtime.checkedAttribute('src', 'data:image/png,hi', tag), 'data:image/png,hi');
  }
  assert.equal(runtime.checkedAttribute('src', 'data:image/png,hi'), 'data:image/png,hi');
  assert.throws(() => runtime.checkedAttribute('href', 'vbscript:x'), /vbscript: URL/);
  assert.throws(() => runtime.checkedAttribute('src', 'vbscript:x', 'img'), /vbscript: URL/);
  assert.equal(runtime.checkedAttribute('href', runtime.trusted('data:text/html,hi')), 'data:text/html,hi');
});

test('http sends JSON bodies and accepts empty or non-JSON replies', async () => {
  const original = globalThis.fetch;
  try {
    globalThis.fetch = async (path, options) => {
      assert.equal(path, '/example');
      assert.equal(options.method, 'POST');
      assert.equal(options.credentials, 'same-origin');
      assert.equal(options.headers['Content-Type'], 'application/json');
      assert.equal(options.body, '{"value":1}');
      return Response.json({ saved: true });
    };
    assert.deepEqual(await http.send('POST', '/example', { value: 1 }), { status: 'ok', httpStatus: 200, data: { saved: true } });
    globalThis.fetch = async () => new Response(null, { status: 204 });
    assert.deepEqual(await http.get('/empty'), { status: 'ok', httpStatus: 204, data: null });
    globalThis.fetch = async () => new Response('plain text');
    assert.equal((await http.get('/text')).data, null);
  } finally { globalThis.fetch = original; }
});

test('http sends URLSearchParams as a form', async () => {
  const original = globalThis.fetch;
  const body = new URLSearchParams({ value: 'one two' });
  try {
    globalThis.fetch = async (path, options) => {
      assert.equal(options.body, body);
      assert.equal(options.headers['Content-Type'], 'application/x-www-form-urlencoded');
      return Response.json({});
    };
    assert.equal((await http.send('POST', '/example', body)).status, 'ok');
  } finally { globalThis.fetch = original; }
});

test('every http failure is a result, and its message is asked for separately', async () => {
  const original = globalThis.fetch;
  try {
    globalThis.fetch = async () => Response.json({ error: 'denied' }, { status: 403 });
    const rejected = await http.get('/example');
    assert.deepEqual(rejected, { status: 'rejected', httpStatus: 403, code: 'denied', data: { error: 'denied' } });
    assert.equal(http.messageFor(rejected, { denied: 'Project-specific message' }), 'Project-specific message');
    assert.match(http.messageFor(rejected), /couldn’t complete/);
    globalThis.fetch = async () => new Response('not JSON', { headers: { 'Content-Type': 'application/json' } });
    const unreadable = await http.get('/example');
    assert.deepEqual(unreadable, { status: 'unreadable', httpStatus: 200 });
    assert.match(http.messageFor(unreadable), /couldn’t read/);
    globalThis.fetch = async () => { throw new TypeError('network'); };
    const offline = await http.get('/example');
    assert.equal(offline.status, 'offline');
    assert.match(http.messageFor(offline), /couldn’t connect/);
  } finally { globalThis.fetch = original; }
});

test('http reports a timeout and a cancellation with the caller reason', async () => {
  const original = globalThis.fetch;
  try {
    globalThis.fetch = (path, options) => new Promise((_, reject) => {
      options.signal.addEventListener('abort', () => reject(options.signal.reason));
    });
    assert.deepEqual(await http.get('/slow', { timeoutMs: 5 }), { status: 'timeout', timeoutMs: 5 });
    const controller = new AbortController();
    const reason = new Error('component disposed');
    const pending = http.get('/slow', { signal: controller.signal });
    controller.abort(reason);
    const cancelled = await pending;
    assert.equal(cancelled.status, 'cancelled');
    assert.equal(cancelled.reason, reason);
    assert.equal(http.messageFor(cancelled), '');
    const already = await http.get('/slow', { signal: controller.signal });
    assert.equal(already.reason, reason, 'an aborted signal never starts the request');
  } finally { globalThis.fetch = original; }
});
