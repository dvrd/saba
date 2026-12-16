import test from 'node:test';
import assert from 'node:assert/strict';
import { deferred, load, pageEvents, reported, tick, unhandled } from './load.mjs';

const page = pageEvents();
const { effect, signal } = await load('dom.js');
const { createDataCache } = await load('data.js');

function heldLoader() {
  const requests = [];
  const loader = (key, abort) => {
    const request = { key, abort, ...deferred() };
    requests.push(request);
    return request.promise;
  };
  return { requests, loader };
}
const denied = status => Object.assign(new Error('denied'), { status });

test('a denied key is denied alone unless the application declares groups', async () => {
  const { requests, loader } = heldLoader();
  const cache = createDataCache({ load: loader });
  const owner = new AbortController();
  const lamp = cache.watch(['item', '42'], { owner: owner.signal }), desk = cache.watch(['item', '43'], { owner: owner.signal });
  await tick();
  requests[1].resolve({ id: '43' });
  await tick();
  requests[0].reject(denied(404));
  await tick();
  assert.equal(lamp.state().status, 'denied');
  assert.equal(desk.state().status, 'ready', 'a sibling record of the same operation stayed readable');
  assert.deepEqual(desk.state().value, { id: '43' });
  cache.close();

  const shared = heldLoader();
  const groups = createDataCache({ load: shared.loader, groupOf: () => 'items' });
  const first = groups.watch(['item', '42'], { owner: owner.signal }), second = groups.watch(['search', 'la'], { owner: owner.signal });
  await tick();
  shared.requests[1].resolve(['42']);
  await tick();
  shared.requests[0].reject(denied(403));
  await tick();
  assert.equal(first.state().status, 'denied');
  assert.equal(second.state().status, 'denied', 'a declared family is still retired together');
  groups.close();
});

test('a failing subscriber cannot turn a publication into an unhandled rejection', async () => {
  const { requests, loader } = heldLoader();
  const cache = createDataCache({ load: loader });
  const owner = new AbortController();
  const handle = cache.watch(['item', '1'], { owner: owner.signal });
  const loop = signal(0);
  reported.length = 0; unhandled.length = 0;
  // A non-settling flush is thrown to whoever wrote the signal: here, the read.
  const stop = effect(() => { const n = loop(); if (handle.state().status === 'ready') loop.set(n + 1); });
  await tick();
  requests[0].resolve('value');
  await tick(); await tick();
  assert.equal(handle.state().status, 'ready');
  assert.equal(unhandled.length, 0);
  assert.ok(reported.some(error => /pass limit/.test(error.message)), 'the failure was reported');
  stop();
  cache.close();
});

test('remembered revisions are bounded and watched keys are never forgotten', async () => {
  let answer = { revision: 5 };
  const cache = createDataCache({ load: async () => answer, revisionOf: (_, value) => value.revision, revisionLimit: 2 });
  const owner = new AbortController();
  const watched = cache.watch(['item', 'watched'], { owner: owner.signal });
  await tick();
  assert.equal(watched.state().status, 'ready');
  for (let n = 0; n < 50; n++) await cache.publishSaved(['item', 'closed-' + n], { revision: 9 });

  // A key nobody watches is eventually forgotten: its older answer is accepted again.
  const temporary = new AbortController();
  answer = { revision: 1 };
  const forgotten = cache.watch(['item', 'closed-0'], { owner: temporary.signal });
  await tick();
  assert.equal(forgotten.state().status, 'ready', 'the oldest unwatched revision was dropped');
  temporary.abort();

  // The watched key still rejects a stale replica answer after all of that.
  answer = { revision: 4 };
  await watched.reload();
  assert.equal(watched.state().status, 'failed');
  assert.equal(watched.state().value.revision, 5);
  cache.close();
});

test('publishSaved keeps its published key and reloads the rest of its group', async () => {
  const { requests, loader } = heldLoader();
  const cache = createDataCache({
    load: loader,
    groupOf: () => 'items',
    revisionOf: (_, value) => value.revision,
  });
  const owner = new AbortController();
  const first = cache.watch(['item', 'first'], { owner: owner.signal });
  const second = cache.watch(['item', 'second'], { owner: owner.signal });
  await tick();
  requests[0].resolve({ revision: 1, label: 'first' });
  requests[1].resolve({ revision: 3, label: 'second' });
  await tick();

  const confirmed = { revision: 2, label: 'confirmed' };
  const confirmation = cache.publishSaved(['item', 'first'], confirmed);
  await tick();
  assert.equal(first.state().status, 'ready');
  assert.deepEqual(first.state().value, confirmed);
  assert.equal(requests.filter(request => request.key[1] === 'first').length, 1,
    'the published key was not loaded again');
  assert.equal(requests.filter(request => request.key[1] === 'second').length, 2,
    'the other live family member was loaded again');
  assert.equal(second.state().status, 'reloading');

  requests[2].resolve({ revision: 4, label: 'refreshed second' });
  await confirmation;
  await tick();
  assert.deepEqual(first.state().value, confirmed);
  assert.deepEqual(second.state().value, { revision: 4, label: 'refreshed second' });
  cache.close();
});

test('publishSaved does not reload its only watched key', async () => {
  const { requests, loader } = heldLoader();
  const cache = createDataCache({ load: loader, revisionOf: (_, value) => value.revision });
  const owner = new AbortController();
  const handle = cache.watch(['item', 'only'], { owner: owner.signal });
  await tick();
  requests[0].resolve({ revision: 1, label: 'initial' });
  await tick();

  const confirmed = { revision: 2, label: 'confirmed' };
  const confirmation = cache.publishSaved(['item', 'only'], confirmed);
  await tick();
  await confirmation;
  assert.equal(handle.state().status, 'ready');
  assert.deepEqual(handle.state().value, confirmed);
  assert.equal(requests.length, 1, 'confirm did not load the published key again');
  cache.close();
});

test('a saved value with an older revision is not published, and its key reloads', async () => {
  const { requests, loader } = heldLoader();
  const cache = createDataCache({ load: loader, revisionOf: (_, value) => value.revision });
  const owner = new AbortController();
  const handle = cache.watch(['item', 'versioned'], { owner: owner.signal });
  await tick();
  requests[0].resolve({ revision: 5, label: 'current' });
  await tick();

  const confirmation = cache.publishSaved(['item', 'versioned'], { revision: 4, label: 'stale' });
  await tick();
  assert.equal(handle.state().status, 'reloading');
  assert.deepEqual(handle.state().value, { revision: 5, label: 'current' },
    'the rejected value was not published');
  assert.equal(requests.length, 2);
  assert.deepEqual(requests[1].key, ['item', 'versioned']);

  requests[1].resolve({ revision: 6, label: 'fresh' });
  await confirmation;
  await tick();
  assert.equal(handle.state().status, 'ready');
  assert.deepEqual(handle.state().value, { revision: 6, label: 'fresh' });
  cache.close();
});

test('a restored document shows nothing until its identity is verified', async () => {
  const { requests, loader } = heldLoader();
  let who = { session: 'alice', tenant: 'acme' }, checks = 0, changed = null;
  const cache = createDataCache({
    load: loader,
    identity: { session: 'alice', tenant: 'acme' },
    verifyIdentity: async () => { checks++; if (!who) throw new Error('offline'); return who; },
    onIdentityChanged: next => { changed = next; },
  });
  const owner = new AbortController();
  const handle = cache.watch(['item', '42'], { owner: owner.signal });
  await tick();
  requests[0].resolve('private');
  await tick();
  assert.equal(handle.state().value, 'private');

  page.dispatch('pagehide', { persisted: false });
  assert.equal(handle.state().status, 'ready', 'an ordinary exit is left to the owning scope');

  page.dispatch('pagehide', { persisted: true });
  assert.equal(handle.state().status, 'paused');
  assert.equal(handle.state().value, undefined, 'the value is hidden while paused');

  who = null;
  page.dispatch('pageshow', { persisted: true });
  await tick();
  assert.equal(handle.state().status, 'paused', 'a failed check keeps the cache paused');
  who = { session: 'alice', tenant: 'acme' };
  assert.equal(await cache.resume(), true, 'the check can be tried again');
  assert.equal(handle.state().status, 'reloading');
  assert.equal(handle.state().value, 'private');
  assert.equal(requests.length, 2, 'the record is read again after restoration');
  requests[1].resolve('fresh');
  await tick();
  assert.equal(handle.state().value, 'fresh');

  cache.pause();
  who = { session: 'bob', tenant: 'acme' };
  assert.equal(await cache.resume(), false);
  assert.equal(handle.state().status, 'stopped', 'another identity never sees the earlier values');
  assert.deepEqual(changed, who);
  assert.equal(requests.length, 2, 'no request was issued for the other identity');
  assert.equal(page.count('pagehide') + page.count('pageshow'), 0, 'a closed cache removes its page listeners');
  assert.ok(checks >= 3);
});

test('without a verifier a restored cache drops its values and loads again', async () => {
  const { requests, loader } = heldLoader();
  const cache = createDataCache({ load: loader });
  const owner = new AbortController();
  const handle = cache.watch(['item', '42'], { owner: owner.signal });
  await tick();
  requests[0].resolve('before');
  await tick();
  page.dispatch('pagehide', { persisted: true });
  page.dispatch('pageshow', { persisted: true });
  await tick();
  assert.equal(handle.state().status, 'loading');
  assert.equal(requests.length, 2);
  cache.close();
});

// watch() with a key that changes, an old value kept while loading, and pages.

const pageOf = (rows, next = null) => ({ rows, next });
const paging = { nextCursor: page => page.next, join: pages => pages.flatMap(page => page.rows) };

test('keep-old-value keeps the old value, marked stale, while the next key loads and drops a late answer', async () => {
  const { requests, loader } = heldLoader();
  const cache = createDataCache({ load: loader });
  const owner = new AbortController();
  const list = cache.watch(['search', 'a'], { owner: owner.signal, whileLoading: 'keep-old-value' });
  await tick();
  requests[0].resolve(['ada', 'alan']);
  await tick();
  assert.deepEqual(list.state().value, ['ada', 'alan']);

  list.setKey(['search', 'ad']);
  await tick();
  assert.equal(requests.length, 2);
  assert.equal(list.state().status, 'loading');
  assert.equal(list.state().stale, true);
  assert.deepEqual(list.state().value, ['ada', 'alan'], 'the list blanked while the filter changed');
  assert.ok(Object.isFrozen(list.state()));

  // A third key before the second answers keeps the same previous value and
  // retires the second request.
  list.setKey(['search', 'ada']);
  await tick();
  assert.ok(requests[1].abort.aborted, 'the superseded key was not cancelled');
  assert.deepEqual(list.state().value, ['ada', 'alan']);
  requests[1].resolve(['late']);
  await tick();
  assert.deepEqual(list.state().value, ['ada', 'alan'], 'a superseded key published');
  requests[2].resolve(['ada']);
  await tick();
  assert.equal(list.state().status, 'ready');
  assert.equal(list.state().stale, undefined);
  assert.deepEqual(list.state().value, ['ada']);

  // Once the new key has answered, a later refresh of it shows its own value.
  const refreshed = list.reload();
  await tick();
  assert.equal(list.state().status, 'reloading');
  assert.deepEqual(list.state().value, ['ada']);
  requests[3].resolve(['ada', 'adam']);
  assert.deepEqual((await refreshed).value, ['ada', 'adam']);

  // Without keep-old-value a new key starts empty.
  const plain = cache.watch(['search', 'b'], { owner: owner.signal });
  await tick();
  requests[4].resolve(['bob']);
  await tick();
  plain.setKey(['search', 'bo']);
  assert.equal(plain.state().status, 'loading');
  assert.equal(plain.state().value, undefined);
  cache.close();
  assert.equal(list.state().status, 'stopped');
});

test('a stale value is never shown once its key is denied or the identity is doubted', async () => {
  const { requests, loader } = heldLoader();
  const cache = createDataCache({ load: loader });
  const owner = new AbortController();
  const list = cache.watch(['search', 'a'], { owner: owner.signal, whileLoading: 'keep-old-value' });
  await tick();
  requests[0].resolve(['private a']);
  await tick();

  // The new key is denied: nothing of the previous key stays on screen.
  list.setKey(['search', 'ab']);
  assert.deepEqual(list.state().value, ['private a']);
  await tick();
  requests[1].reject(denied(403));
  await tick();
  assert.equal(list.state().status, 'denied');
  assert.equal(list.state().value, undefined);
  list.setKey(['search', 'abc']);
  assert.equal(list.state().value, undefined, 'a denied view had no previous value to keep');
  await tick();
  requests[2].resolve(['private abc']);
  await tick();

  // The key the previous value came from is denied to another reader while
  // the next key loads.
  const other = cache.watch(['search', 'abc'], { owner: owner.signal });
  list.setKey(['search', 'abcd']);
  assert.deepEqual(list.state().value, ['private abc']);
  await tick();
  other.reload();
  await tick();
  requests[4].reject(denied(404));
  await tick();
  assert.equal(other.state().status, 'denied');
  assert.equal(list.state().status, 'loading');
  assert.equal(list.state().value, undefined, 'a revoked previous value stayed on screen');
  requests[3].resolve(['abcd']);
  await tick();

  // A denial elsewhere leaves an unrelated previous value alone.
  list.setKey(['search', 'z']);
  const unrelated = cache.watch(['item', '9'], { owner: owner.signal });
  await tick();
  requests[6].reject(denied(404));
  await tick();
  assert.deepEqual(list.state().value, ['abcd']);
  requests[5].resolve(['z']);
  await tick();

  // A restored page nobody vouched for drops its previous values too.
  list.setKey(['search', 'zz']);
  page.dispatch('pagehide', { persisted: true });
  assert.equal(list.state().status, 'paused');
  assert.equal(list.state().value, undefined);
  page.dispatch('pageshow', { persisted: true });
  await tick();
  assert.equal(list.state().status, 'loading');
  assert.equal(list.state().value, undefined, 'an unverified restoration showed the previous value');
  unrelated.stop();
  cache.close();
});

test('a stale value survives a verified resume and stops with a changed identity', async () => {
  const { requests, loader } = heldLoader();
  let who = { session: 'alice', tenant: 'acme' };
  const cache = createDataCache({
    load: loader,
    identity: { session: 'alice', tenant: 'acme' }, verifyIdentity: async () => who,
  });
  const owner = new AbortController();
  const list = cache.watch(['search', 'a'], { owner: owner.signal, whileLoading: 'keep-old-value' });
  await tick();
  requests[0].resolve(['alice a']);
  await tick();
  list.setKey(['search', 'ab']);
  cache.pause();
  assert.equal(await cache.resume(), true);
  assert.equal(list.state().status, 'loading');
  assert.deepEqual(list.state().value, ['alice a']);
  cache.pause();
  who = { session: 'bob', tenant: 'acme' };
  assert.equal((await list.untilSettled()).status, 'paused', 'a paused watch is not waited on');
  assert.equal(await cache.resume(), false);
  assert.equal(list.state().status, 'stopped');
  assert.equal(list.state().value, undefined);
});

test('untilSettled() resolves with the first answer and never waits on a stopped watch', async () => {
  const { requests, loader } = heldLoader();
  const cache = createDataCache({ load: loader });
  const owner = new AbortController();
  const handle = cache.watch(['item', '1'], { owner: owner.signal });
  const first = handle.untilSettled();
  await tick();
  requests[0].resolve('one');
  const answered = await first;
  assert.equal(answered.status, 'ready');
  assert.equal(answered.value, 'one');
  assert.equal((await handle.untilSettled()).value, 'one', 'a settled read resolves at once');

  // A refresh that fails settles with the error and the confirmed value.
  handle.reload();
  const failing = handle.untilSettled();
  await tick();
  requests[1].reject(new Error('offline'));
  const failed = await failing;
  assert.equal(failed.status, 'failed');
  assert.equal(failed.value, 'one');

  // Released before its answer: resolves closed.
  const doomed = cache.watch(['item', '2'], { owner: owner.signal });
  const abandoned = doomed.untilSettled();
  doomed.stop();
  assert.equal((await abandoned).status, 'stopped');

  // A watch waits through a key change for the newest key's answer.
  const list = cache.watch(['search', 'a'], { owner: owner.signal });
  const waiting = list.untilSettled();
  await tick();
  list.setKey(['search', 'b']);
  await tick();
  assert.equal(requests.length, 4, 'a read released before dispatch was loaded');
  requests[2].resolve('stale');
  requests[3].resolve('b');
  const result = await waiting;
  assert.equal(result.status, 'ready');
  assert.equal(result.value, 'b');

  // Released, or its cache closed, while waiting: resolves closed.
  const next = list.setKey(['search', 'c']);
  list.stop();
  assert.equal((await next).status, 'stopped');
  const loose = cache.watch(['search', 'd'], { owner: owner.signal });
  const orphan = loose.untilSettled();
  cache.close();
  assert.equal((await orphan).status, 'stopped');
  assert.equal((await loose.setKey(['search', 'e'])).status, 'stopped');
  assert.equal(unhandled.length, 0);
});

test('paged watches append pages, never ask twice and drop a page for an older query', async () => {
  const { requests, loader } = heldLoader();
  const cache = createDataCache({ load: loader });
  const owner = new AbortController();
  const list = cache.watch(['search', 'a'], { owner: owner.signal, ...paging });
  await tick();
  requests[0].resolve(pageOf(['a1', 'a2'], 'c2'));
  await tick();
  assert.deepEqual(list.state().value, ['a1', 'a2']);
  assert.equal(list.state().next, 'available');

  const loading = list.loadMore();
  list.loadMore();
  await tick();
  assert.equal(requests.length, 2, 'a load-more in flight was asked for twice');
  assert.deepEqual(requests[1].key, ['search', 'a', 'c2']);
  assert.equal(list.state().status, 'ready');
  assert.equal(list.state().next, 'loading');
  assert.deepEqual(list.state().value, ['a1', 'a2'], 'the loaded rows stayed while the next page loaded');
  requests[1].resolve(pageOf(['a3'], 'c3'));
  const appended = await loading;
  assert.deepEqual(appended.value, ['a1', 'a2', 'a3']);
  assert.equal(appended.next, 'available');

  // A page that fails is reported on next and asked for again.
  list.loadMore();
  await tick();
  requests[2].reject(new Error('offline'));
  await tick();
  assert.equal(list.state().status, 'ready');
  assert.equal(list.state().next, 'failed');
  assert.deepEqual(list.state().value, ['a1', 'a2', 'a3']);
  list.loadMore();
  await tick();
  assert.deepEqual(requests[3].key, ['search', 'a', 'c3']);
  requests[3].resolve(pageOf(['a4']));
  await tick();
  assert.deepEqual(list.state().value, ['a1', 'a2', 'a3', 'a4']);
  assert.equal(list.state().next, 'end');
  list.loadMore();
  await tick();
  assert.equal(requests.length, 4, 'the last page asked for more');

  // The query changes while a page is loading: the late page is dropped.
  const changed = cache.watch(['search', 'b'], { owner: owner.signal, ...paging });
  await tick();
  requests[4].resolve(pageOf(['b1'], 'b2'));
  await tick();
  changed.loadMore();
  await tick();
  changed.setKey(['search', 'bo']);
  await tick();
  assert.ok(requests[5].abort.aborted, 'the old query\'s page was not cancelled');
  requests[5].resolve(pageOf(['b2 for the old query'], 'b3'));
  requests[6].resolve(pageOf(['bo1'], 'o2'));
  await tick();
  assert.deepEqual(changed.state().value, ['bo1']);
  changed.loadMore();
  await tick();
  assert.deepEqual(requests[7].key, ['search', 'bo', 'o2']);
  cache.close();
});

test('a paged reload starts over and a first page that moved drops the pages after it', async () => {
  const { requests, loader } = heldLoader();
  const cache = createDataCache({ load: loader });
  const owner = new AbortController();
  const list = cache.watch(['search', 'a'], { owner: owner.signal, ...paging, whileLoading: 'keep-old-value' });
  await tick();
  requests[0].resolve(pageOf(['a1'], 'c2'));
  await tick();
  list.loadMore();
  await tick();
  requests[1].resolve(pageOf(['a2'], 'c3'));
  await tick();
  assert.deepEqual(list.state().value, ['a1', 'a2']);

  const refreshed = list.reload();
  await tick();
  assert.equal(requests.length, 3);
  assert.equal(list.state().status, 'reloading');
  assert.deepEqual(list.state().value, ['a1', 'a2'], 'a forced refresh shrank the list before its answer');
  requests[2].resolve(pageOf(['new a1'], 'n2'));
  const fresh = await refreshed;
  assert.deepEqual(fresh.value, ['new a1'], 'the refresh kept a page of the older result');
  assert.equal(fresh.next, 'available');

  // The group reloads: page two now continues a cursor that moved.
  list.loadMore();
  await tick();
  assert.deepEqual(requests[3].key, ['search', 'a', 'n2']);
  requests[3].resolve(pageOf(['new a2'], 'n3'));
  await tick();
  const invalidated = cache.reloadGroup('search');
  await tick();
  requests[4].resolve(pageOf(['moved a1'], 'm2'));
  requests[5].resolve(pageOf(['new a2 again'], 'n3'));
  await invalidated;
  assert.deepEqual(list.state().value, ['moved a1'], 'a page for an older cursor was appended');
  list.loadMore();
  await tick();
  assert.deepEqual(requests.at(-1).key, ['search', 'a', 'm2']);
  cache.close();
});

test('a denied page denies the whole paged result', async () => {
  const { requests, loader } = heldLoader();
  const cache = createDataCache({ load: loader });
  const owner = new AbortController();
  const list = cache.watch(['search', 'a'], { owner: owner.signal, ...paging });
  await tick();
  requests[0].resolve(pageOf(['a1'], 'c2'));
  await tick();
  const denial = list.loadMore();
  await tick();
  requests[1].reject(denied(403));
  const result = await denial;
  assert.equal(result.status, 'denied');
  assert.equal(result.value, undefined);
  owner.abort();
  assert.equal(list.state().status, 'stopped');
  cache.close();
});

test('a paused watch keeps its pages for the resume', async () => {
  const { requests, loader } = heldLoader();
  const cache = createDataCache({
    load: loader,
    identity: { session: 'a', tenant: 't' },
    verifyIdentity: async () => ({ session: 'a', tenant: 't' }),
  });
  const owner = new AbortController();
  const list = cache.watch(['search', 'a'], { owner: owner.signal, ...paging });
  await tick();
  requests[0].resolve(pageOf(['a1', 'a2'], 'c2'));
  await tick();
  const loading = list.loadMore();
  await tick();
  requests[1].resolve(pageOf(['a3'], 'c3'));
  await loading;
  assert.deepEqual(list.state().value, ['a1', 'a2', 'a3']);

  page.dispatch('pagehide', { persisted: true });
  const asked = requests.length;
  list.loadMore();
  list.reload();
  await tick();
  assert.equal(requests.length, asked, 'nothing is asked for while paused');

  assert.equal(await cache.resume(), true);
  const again = key => requests.slice(asked).filter(request => JSON.stringify(request.key) === JSON.stringify(key));
  assert.equal(again(['search', 'a']).length, 1, 'page 1 is read again');
  assert.equal(again(['search', 'a', 'c2']).length, 1, 'page 2 is read again');
  again(['search', 'a'])[0].resolve(pageOf(['a1', 'a2'], 'c2'));
  again(['search', 'a', 'c2'])[0].resolve(pageOf(['a3'], 'c3'));
  await tick();
  assert.deepEqual(list.state().value, ['a1', 'a2', 'a3']);
  owner.abort();
  cache.close();
});

test('untilSettled() resolves with a failed state when a paging callback throws', async () => {
  const { requests, loader } = heldLoader();
  const cache = createDataCache({ load: loader });
  const owner = new AbortController();
  unhandled.length = 0;
  const list = cache.watch(['search', 'a'], {
    owner: owner.signal,
    nextCursor: () => { throw new Error('bad cursor'); },
  });
  await tick();
  requests[0].resolve(pageOf(['a1'], 'c2'));
  await tick();
  const result = await list.untilSettled();
  assert.equal(result.status, 'failed');
  assert.equal(result.error.message, 'bad cursor');
  await tick();
  assert.equal(unhandled.length, 0);
  owner.abort();
  cache.close();
});

test('a loader may return http results: ok is the value, 401, 403 and 404 keep their meaning', async () => {
  const http = await load('http.js');
  const original = globalThis.fetch;
  const replies = new Map();
  globalThis.fetch = async url => replies.get(url)();
  let lost = null;
  const cache = createDataCache({
    load: (key, signal) => http.get('/api/' + key.join('/'), { signal }),
    onSessionLost: result => { lost = result; },
  });
  const owner = new AbortController();
  try {
    replies.set('/api/item/1', () => Response.json({ title: 'one' }));
    replies.set('/api/item/2', () => Response.json({ error: 'hidden' }, { status: 404 }));
    replies.set('/api/item/3', () => { throw new TypeError('network'); });
    replies.set('/api/item/4', () => Response.json({ status: 'not an http result' }));
    const one = cache.watch(['item', 1], { owner: owner.signal });
    const two = cache.watch(['item', 2], { owner: owner.signal });
    const three = cache.watch(['item', 3], { owner: owner.signal });
    const four = cache.watch(['item', 4], { owner: owner.signal });
    assert.equal(one.busy(), true);
    await one.untilSettled(); await two.untilSettled(); await three.untilSettled(); await four.untilSettled();
    assert.deepEqual(one.state(), { status: 'ready', value: { title: 'one' } });
    assert.deepEqual(one.value(), { title: 'one' });
    assert.equal(one.busy(), false);
    assert.equal(one.hasMore(), false, 'a watch without pages has no more');
    assert.equal(two.state().status, 'denied');
    assert.equal(two.error().httpStatus, 404);
    assert.equal(three.state().status, 'failed');
    assert.equal(http.messageFor(three.error()), 'We couldn’t connect. Check your connection and try again.');
    assert.deepEqual(four.value(), { status: 'not an http result' }, 'data with a status field is still data');

    replies.set('/api/item/1', () => Response.json({ error: 'expired' }, { status: 401 }));
    one.reload();
    await one.untilSettled();
    assert.equal(one.state().status, 'stopped', 'a lost session closes the cache');
    assert.equal(lost.httpStatus, 401);
  } finally {
    globalThis.fetch = original;
    cache.close();
  }
});

test('watch options are checked by name', () => {
  const cache = createDataCache({ load: async () => null });
  const owner = new AbortController();
  assert.throws(() => cache.watch(['item', 1], { owner: owner.signal, whileLoading: 'keep' }), /whileLoading must be/);
  assert.throws(() => createDataCache({}), /needs load/);
  assert.throws(() => cache.watch(['item', 1.5], { owner: owner.signal }), /Data key parts/);
  cache.close();
});

test('an answer nobody watches is kept for a while, shown at once and loaded again', async () => {
  const { requests, loader } = heldLoader();
  const cache = createDataCache({ load: loader, keepUnwatchedFor: 30 });
  let owner = new AbortController();
  cache.watch(['user', 1], { owner: owner.signal });
  await tick();
  requests[0].resolve({ name: 'Ada' });
  await tick();
  owner.abort();

  owner = new AbortController();
  const again = cache.watch(['user', 1], { owner: owner.signal });
  assert.equal(again.state().status, 'reloading', 'the kept answer was not shown at once');
  assert.deepEqual(again.state().value, { name: 'Ada' });
  await tick();
  assert.equal(requests.length, 2, 'the kept answer was not loaded again');
  requests[1].resolve({ name: 'Ada L.' });
  await tick();
  assert.deepEqual(again.state().value, { name: 'Ada L.' });
  owner.abort();

  await new Promise(resolve => setTimeout(resolve, 60));
  owner = new AbortController();
  const later = cache.watch(['user', 1], { owner: owner.signal });
  assert.equal(later.state().status, 'loading', 'an expired answer was shown');

  // A group reload drops the answers nobody watches instead of loading them.
  const other = new AbortController();
  cache.watch(['user', 2], { owner: other.signal });
  await tick();
  requests.at(-1).resolve({ name: 'Grace' });
  await tick();
  other.abort();
  const before = requests.length;
  void cache.reloadGroup('user');
  await tick();
  assert.equal(requests.length, before + 1, 'only the watched key loads again');
  const back = cache.watch(['user', 2], { owner: new AbortController().signal });
  assert.equal(back.state().status, 'loading', 'a group reload kept an unwatched answer');
  cache.close();
});

test('the page coming back loads old and failed answers again, keeping them on screen', async () => {
  const listening = page.count('visibilitychange') + page.count('online');
  const { requests, loader } = heldLoader();
  const cache = createDataCache({ load: loader, refreshAfter: 0 });
  const owner = new AbortController();
  const ready = cache.watch(['user', 1], { owner: owner.signal });
  const failing = cache.watch(['user', 2], { owner: owner.signal });
  const waiting = cache.watch(['user', 3], { owner: owner.signal });
  await tick();
  requests[0].resolve({ name: 'Ada' });
  requests[1].reject(new Error('offline'));
  await tick();
  assert.equal(failing.state().status, 'failed');

  page.dispatch('visibilitychange');
  await tick();
  assert.equal(requests.length, 5, 'the ready and failed keys load again; the waiting one is not asked twice');
  assert.equal(ready.state().status, 'reloading');
  assert.deepEqual(ready.state().value, { name: 'Ada' });
  assert.equal(waiting.state().status, 'loading');

  requests[3].resolve({ name: 'Ada' });
  requests[4].resolve({ name: 'Grace' });
  requests[2].resolve({ name: 'Linus' });
  await tick();
  page.dispatch('online');
  await tick();
  assert.equal(requests.length, 8, 'coming back online loads again too');
  cache.close();
  assert.equal(page.count('visibilitychange') + page.count('online'), listening, 'a closed cache still listens');

  // A fresh answer, or refreshAfter: Infinity, is left alone.
  const quiet = heldLoader();
  const fresh = createDataCache({ load: quiet.loader });
  const never = createDataCache({ load: quiet.loader, refreshAfter: Infinity });
  fresh.watch(['a'], { owner: owner.signal });
  never.watch(['b'], { owner: owner.signal });
  await tick();
  quiet.requests[0].resolve(1);
  quiet.requests[1].resolve(2);
  await tick();
  page.dispatch('visibilitychange');
  await tick();
  assert.equal(quiet.requests.length, 2);
  fresh.close();
  never.close();
  assert.throws(() => createDataCache({ load: quiet.loader, keepUnwatchedFor: -1 }), TypeError);
});
