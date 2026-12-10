import test from 'node:test';
import assert from 'node:assert/strict';
import { deferred, load, pageEvents, reported, tick, unhandled } from './load.mjs';

const page = pageEvents();
const { effect, signal } = await load('dom.js');
const { createReadPartition } = await load('reads.js');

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

test('a denied read retires only its own key unless the application declares families', async () => {
  const { requests, loader } = heldLoader();
  const partition = createReadPartition(loader);
  const owner = new AbortController();
  const lamp = partition.read(['item', '42'], owner.signal), desk = partition.read(['item', '43'], owner.signal);
  await tick();
  requests[1].resolve({ id: '43' });
  await tick();
  requests[0].reject(denied(404));
  await tick();
  assert.equal(lamp.state().status, 'forbidden');
  assert.equal(desk.state().status, 'ready', 'a sibling record of the same operation stayed readable');
  assert.deepEqual(desk.state().value, { id: '43' });
  partition.dispose();

  const shared = heldLoader();
  const families = createReadPartition(shared.loader, { familyFor: () => 'items' });
  const first = families.read(['item', '42'], owner.signal), second = families.read(['search', 'la'], owner.signal);
  await tick();
  shared.requests[1].resolve(['42']);
  await tick();
  shared.requests[0].reject(denied(403));
  await tick();
  assert.equal(first.state().status, 'forbidden');
  assert.equal(second.state().status, 'forbidden', 'a declared family is still retired together');
  families.dispose();
});

test('a failing subscriber cannot turn a publication into an unhandled rejection', async () => {
  const { requests, loader } = heldLoader();
  const partition = createReadPartition(loader);
  const owner = new AbortController();
  const handle = partition.read(['item', '1'], owner.signal);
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
  partition.dispose();
});

test('remembered revisions are bounded and watched keys are never forgotten', async () => {
  let answer = { revision: 5 };
  const partition = createReadPartition(async () => answer, { revisionOf: (_, value) => value.revision, revisionLimit: 2 });
  const owner = new AbortController();
  const watched = partition.read(['item', 'watched'], owner.signal);
  await tick();
  assert.equal(watched.state().status, 'ready');
  for (let n = 0; n < 50; n++) await partition.confirm(['item', 'closed-' + n], { revision: 9 });

  // A key nobody watches is eventually forgotten: its older answer is accepted again.
  const temporary = new AbortController();
  answer = { revision: 1 };
  const forgotten = partition.read(['item', 'closed-0'], temporary.signal);
  await tick();
  assert.equal(forgotten.state().status, 'ready', 'the oldest unwatched revision was dropped');
  temporary.abort();

  // The watched key still rejects a stale replica answer after all of that.
  answer = { revision: 4 };
  await watched.refresh();
  assert.equal(watched.state().status, 'error');
  assert.equal(watched.state().value.revision, 5);
  partition.dispose();
});

test('confirm keeps its published key and refreshes other live family members', async () => {
  const { requests, loader } = heldLoader();
  const partition = createReadPartition(loader, {
    familyFor: () => 'items',
    revisionOf: (_, value) => value.revision,
  });
  const owner = new AbortController();
  const first = partition.read(['item', 'first'], owner.signal);
  const second = partition.read(['item', 'second'], owner.signal);
  await tick();
  requests[0].resolve({ revision: 1, label: 'first' });
  requests[1].resolve({ revision: 3, label: 'second' });
  await tick();

  const confirmed = { revision: 2, label: 'confirmed' };
  const confirmation = partition.confirm(['item', 'first'], confirmed);
  await tick();
  assert.equal(first.state().status, 'ready');
  assert.deepEqual(first.state().value, confirmed);
  assert.equal(requests.filter(request => request.key[1] === 'first').length, 1,
    'the published key was not loaded again');
  assert.equal(requests.filter(request => request.key[1] === 'second').length, 2,
    'the other live family member was loaded again');
  assert.equal(second.state().status, 'refreshing');

  requests[2].resolve({ revision: 4, label: 'refreshed second' });
  await confirmation;
  await tick();
  assert.deepEqual(first.state().value, confirmed);
  assert.deepEqual(second.state().value, { revision: 4, label: 'refreshed second' });
  partition.dispose();
});

test('confirm does not reload its only live key', async () => {
  const { requests, loader } = heldLoader();
  const partition = createReadPartition(loader, { revisionOf: (_, value) => value.revision });
  const owner = new AbortController();
  const handle = partition.read(['item', 'only'], owner.signal);
  await tick();
  requests[0].resolve({ revision: 1, label: 'initial' });
  await tick();

  const confirmed = { revision: 2, label: 'confirmed' };
  const confirmation = partition.confirm(['item', 'only'], confirmed);
  await tick();
  await confirmation;
  assert.equal(handle.state().status, 'ready');
  assert.deepEqual(handle.state().value, confirmed);
  assert.equal(requests.length, 1, 'confirm did not load the published key again');
  partition.dispose();
});

test('a rejected confirm revision still reloads its key', async () => {
  const { requests, loader } = heldLoader();
  const partition = createReadPartition(loader, { revisionOf: (_, value) => value.revision });
  const owner = new AbortController();
  const handle = partition.read(['item', 'versioned'], owner.signal);
  await tick();
  requests[0].resolve({ revision: 5, label: 'current' });
  await tick();

  const confirmation = partition.confirm(['item', 'versioned'], { revision: 4, label: 'stale' });
  await tick();
  assert.equal(handle.state().status, 'refreshing');
  assert.deepEqual(handle.state().value, { revision: 5, label: 'current' },
    'the rejected value was not published');
  assert.equal(requests.length, 2);
  assert.deepEqual(requests[1].key, ['item', 'versioned']);

  requests[1].resolve({ revision: 6, label: 'fresh' });
  await confirmation;
  await tick();
  assert.equal(handle.state().status, 'ready');
  assert.deepEqual(handle.state().value, { revision: 6, label: 'fresh' });
  partition.dispose();
});

test('a restored document shows nothing until its identity is verified', async () => {
  const { requests, loader } = heldLoader();
  let who = { session: 'alice', tenant: 'acme' }, checks = 0, changed = null;
  const partition = createReadPartition(loader, {
    identity: { session: 'alice', tenant: 'acme' },
    verifyIdentity: async () => { checks++; if (!who) throw new Error('offline'); return who; },
    onIdentityChanged: next => { changed = next; },
  });
  const owner = new AbortController();
  const handle = partition.read(['item', '42'], owner.signal);
  await tick();
  requests[0].resolve('private');
  await tick();
  assert.equal(handle.state().value, 'private');

  page.dispatch('pagehide', { persisted: false });
  assert.equal(handle.state().status, 'ready', 'an ordinary exit is left to the owning scope');

  page.dispatch('pagehide', { persisted: true });
  assert.equal(handle.state().status, 'suspended');
  assert.equal(handle.state().value, undefined, 'the confirmed value is hidden while suspended');

  who = null;
  page.dispatch('pageshow', { persisted: true });
  await tick();
  assert.equal(handle.state().status, 'suspended', 'a failed check keeps the partition suspended');
  who = { session: 'alice', tenant: 'acme' };
  assert.equal(await partition.restore(), true, 'the check can be tried again');
  assert.equal(handle.state().status, 'refreshing');
  assert.equal(handle.state().value, 'private');
  assert.equal(requests.length, 2, 'the record is read again after restoration');
  requests[1].resolve('fresh');
  await tick();
  assert.equal(handle.state().value, 'fresh');

  partition.suspend();
  who = { session: 'bob', tenant: 'acme' };
  assert.equal(await partition.restore(), false);
  assert.equal(handle.state().status, 'closed', 'another identity never sees the previous values');
  assert.deepEqual(changed, who);
  assert.equal(requests.length, 2, 'no request was issued for the other identity');
  assert.equal(page.count('pagehide') + page.count('pageshow'), 0, 'a closed partition removes its page listeners');
  assert.ok(checks >= 3);
});

test('without a verifier a restored partition drops its values and reads again', async () => {
  const { requests, loader } = heldLoader();
  const partition = createReadPartition(loader);
  const owner = new AbortController();
  const handle = partition.read(['item', '42'], owner.signal);
  await tick();
  requests[0].resolve('before');
  await tick();
  page.dispatch('pagehide', { persisted: true });
  page.dispatch('pageshow', { persisted: true });
  await tick();
  assert.equal(handle.state().status, 'pending');
  assert.equal(requests.length, 2);
  partition.dispose();
});

// follow(): a read whose key changes, that may keep its previous value and
// may append cursor pages.

const pageOf = (rows, next = null) => ({ rows, next });
const paging = { nextCursor: page => page.next, join: pages => pages.flatMap(page => page.rows) };

test('a followed read keeps its previous value while the next key loads and drops a late answer', async () => {
  const { requests, loader } = heldLoader();
  const partition = createReadPartition(loader);
  const owner = new AbortController();
  const list = partition.follow(['search', 'a'], owner.signal, { keepPrevious: true });
  await tick();
  requests[0].resolve(['ada', 'alan']);
  await tick();
  assert.deepEqual(list.state().value, ['ada', 'alan']);

  list.select(['search', 'ad']);
  await tick();
  assert.equal(requests.length, 2);
  assert.equal(list.state().status, 'pending');
  assert.equal(list.state().previous, true);
  assert.deepEqual(list.state().value, ['ada', 'alan'], 'the list blanked while the filter changed');
  assert.ok(Object.isFrozen(list.state()));

  // A third key before the second answers keeps the same previous value and
  // retires the second request.
  list.select(['search', 'ada']);
  await tick();
  assert.ok(requests[1].abort.aborted, 'the superseded key was not cancelled');
  assert.deepEqual(list.state().value, ['ada', 'alan']);
  requests[1].resolve(['late']);
  await tick();
  assert.deepEqual(list.state().value, ['ada', 'alan'], 'a superseded key published');
  requests[2].resolve(['ada']);
  await tick();
  assert.equal(list.state().status, 'ready');
  assert.equal(list.state().previous, undefined);
  assert.deepEqual(list.state().value, ['ada']);

  // Once the new key has answered, a later refresh of it shows its own value.
  const refreshed = list.refresh();
  await tick();
  assert.equal(list.state().status, 'refreshing');
  assert.deepEqual(list.state().value, ['ada']);
  requests[3].resolve(['ada', 'adam']);
  assert.deepEqual((await refreshed).value, ['ada', 'adam']);

  // Without keepPrevious a new key starts empty.
  const plain = partition.follow(['search', 'b'], owner.signal);
  await tick();
  requests[4].resolve(['bob']);
  await tick();
  plain.select(['search', 'bo']);
  assert.equal(plain.state().status, 'pending');
  assert.equal(plain.state().value, undefined);
  partition.dispose();
  assert.equal(list.state().status, 'closed');
});

test('a previous value is never shown once a read is denied or the identity is doubted', async () => {
  const { requests, loader } = heldLoader();
  const partition = createReadPartition(loader);
  const owner = new AbortController();
  const list = partition.follow(['search', 'a'], owner.signal, { keepPrevious: true });
  await tick();
  requests[0].resolve(['private a']);
  await tick();

  // The new key is denied: nothing of the previous key stays on screen.
  list.select(['search', 'ab']);
  assert.deepEqual(list.state().value, ['private a']);
  await tick();
  requests[1].reject(denied(403));
  await tick();
  assert.equal(list.state().status, 'forbidden');
  assert.equal(list.state().value, undefined);
  list.select(['search', 'abc']);
  assert.equal(list.state().value, undefined, 'a denied view had no previous value to keep');
  await tick();
  requests[2].resolve(['private abc']);
  await tick();

  // The key the previous value came from is denied to another reader while
  // the next key loads.
  const other = partition.read(['search', 'abc'], owner.signal);
  list.select(['search', 'abcd']);
  assert.deepEqual(list.state().value, ['private abc']);
  await tick();
  other.refresh();
  await tick();
  requests[4].reject(denied(404));
  await tick();
  assert.equal(other.state().status, 'forbidden');
  assert.equal(list.state().status, 'pending');
  assert.equal(list.state().value, undefined, 'a revoked previous value stayed on screen');
  requests[3].resolve(['abcd']);
  await tick();

  // A denial elsewhere leaves an unrelated previous value alone.
  list.select(['search', 'z']);
  const unrelated = partition.read(['item', '9'], owner.signal);
  await tick();
  requests[6].reject(denied(404));
  await tick();
  assert.deepEqual(list.state().value, ['abcd']);
  requests[5].resolve(['z']);
  await tick();

  // A restored page nobody vouched for drops its previous values too.
  list.select(['search', 'zz']);
  page.dispatch('pagehide', { persisted: true });
  assert.equal(list.state().status, 'suspended');
  assert.equal(list.state().value, undefined);
  page.dispatch('pageshow', { persisted: true });
  await tick();
  assert.equal(list.state().status, 'pending');
  assert.equal(list.state().value, undefined, 'an unverified restoration showed the previous value');
  unrelated.release();
  partition.dispose();
});

test('a previous value survives a verified restoration and closes with a changed identity', async () => {
  const { requests, loader } = heldLoader();
  let who = { session: 'alice', tenant: 'acme' };
  const partition = createReadPartition(loader, {
    identity: { session: 'alice', tenant: 'acme' }, verifyIdentity: async () => who,
  });
  const owner = new AbortController();
  const list = partition.follow(['search', 'a'], owner.signal, { keepPrevious: true });
  await tick();
  requests[0].resolve(['alice a']);
  await tick();
  list.select(['search', 'ab']);
  partition.suspend();
  assert.equal(await partition.restore(), true);
  assert.equal(list.state().status, 'pending');
  assert.deepEqual(list.state().value, ['alice a']);
  partition.suspend();
  who = { session: 'bob', tenant: 'acme' };
  assert.equal((await list.settled()).status, 'suspended', 'a suspended read is not waited on');
  assert.equal(await partition.restore(), false);
  assert.equal(list.state().status, 'closed');
  assert.equal(list.state().value, undefined);
});

test('settled() resolves with the first answer and never waits on a released read', async () => {
  const { requests, loader } = heldLoader();
  const partition = createReadPartition(loader);
  const owner = new AbortController();
  const handle = partition.read(['item', '1'], owner.signal);
  const first = handle.settled();
  await tick();
  requests[0].resolve('one');
  const answered = await first;
  assert.equal(answered.status, 'ready');
  assert.equal(answered.value, 'one');
  assert.equal((await handle.settled()).value, 'one', 'a settled read resolves at once');

  // A refresh that fails settles with the error and the confirmed value.
  handle.refresh();
  const failing = handle.settled();
  await tick();
  requests[1].reject(new Error('offline'));
  const failed = await failing;
  assert.equal(failed.status, 'error');
  assert.equal(failed.value, 'one');

  // Released before its answer: resolves closed.
  const doomed = partition.read(['item', '2'], owner.signal);
  const abandoned = doomed.settled();
  doomed.release();
  assert.equal((await abandoned).status, 'closed');

  // A followed read waits through a key change for the newest key's answer.
  const list = partition.follow(['search', 'a'], owner.signal);
  const waiting = list.settled();
  await tick();
  list.select(['search', 'b']);
  await tick();
  assert.equal(requests.length, 4, 'a read released before dispatch was loaded');
  requests[2].resolve('stale');
  requests[3].resolve('b');
  const result = await waiting;
  assert.equal(result.status, 'ready');
  assert.equal(result.value, 'b');

  // Released, or its partition closed, while waiting: resolves closed.
  const next = list.select(['search', 'c']);
  list.release();
  assert.equal((await next).status, 'closed');
  const loose = partition.follow(['search', 'd'], owner.signal);
  const orphan = loose.settled();
  partition.dispose();
  assert.equal((await orphan).status, 'closed');
  assert.equal((await loose.select(['search', 'e'])).status, 'closed');
  assert.equal(unhandled.length, 0);
});

test('paged reads append pages, never ask twice and drop a page for an older query', async () => {
  const { requests, loader } = heldLoader();
  const partition = createReadPartition(loader);
  const owner = new AbortController();
  const list = partition.follow(['search', 'a'], owner.signal, paging);
  await tick();
  requests[0].resolve(pageOf(['a1', 'a2'], 'c2'));
  await tick();
  assert.deepEqual(list.state().value, ['a1', 'a2']);
  assert.equal(list.state().more.status, 'available');

  const loading = list.more();
  list.more();
  await tick();
  assert.equal(requests.length, 2, 'a load-more in flight was asked for twice');
  assert.deepEqual(requests[1].key, ['search', 'a', 'c2']);
  assert.equal(list.state().status, 'ready');
  assert.equal(list.state().more.status, 'pending');
  assert.deepEqual(list.state().value, ['a1', 'a2'], 'the loaded rows stayed while the next page loaded');
  requests[1].resolve(pageOf(['a3'], 'c3'));
  const appended = await loading;
  assert.deepEqual(appended.value, ['a1', 'a2', 'a3']);
  assert.equal(appended.more.status, 'available');

  // A page that fails is reported on more and asked for again.
  list.more();
  await tick();
  requests[2].reject(new Error('offline'));
  await tick();
  assert.equal(list.state().status, 'ready');
  assert.equal(list.state().more.status, 'error');
  assert.deepEqual(list.state().value, ['a1', 'a2', 'a3']);
  list.more();
  await tick();
  assert.deepEqual(requests[3].key, ['search', 'a', 'c3']);
  requests[3].resolve(pageOf(['a4']));
  await tick();
  assert.deepEqual(list.state().value, ['a1', 'a2', 'a3', 'a4']);
  assert.equal(list.state().more.status, 'end');
  list.more();
  await tick();
  assert.equal(requests.length, 4, 'the last page asked for more');

  // The query changes while a page is loading: the late page is dropped.
  const changed = partition.follow(['search', 'b'], owner.signal, paging);
  await tick();
  requests[4].resolve(pageOf(['b1'], 'b2'));
  await tick();
  changed.more();
  await tick();
  changed.select(['search', 'bo']);
  await tick();
  assert.ok(requests[5].abort.aborted, 'the old query\'s page was not cancelled');
  requests[5].resolve(pageOf(['b2 for the old query'], 'b3'));
  requests[6].resolve(pageOf(['bo1'], 'o2'));
  await tick();
  assert.deepEqual(changed.state().value, ['bo1']);
  changed.more();
  await tick();
  assert.deepEqual(requests[7].key, ['search', 'bo', 'o2']);
  partition.dispose();
});

test('a paged refresh starts over and a first page that moved drops the pages after it', async () => {
  const { requests, loader } = heldLoader();
  const partition = createReadPartition(loader);
  const owner = new AbortController();
  const list = partition.follow(['search', 'a'], owner.signal, { ...paging, keepPrevious: true });
  await tick();
  requests[0].resolve(pageOf(['a1'], 'c2'));
  await tick();
  list.more();
  await tick();
  requests[1].resolve(pageOf(['a2'], 'c3'));
  await tick();
  assert.deepEqual(list.state().value, ['a1', 'a2']);

  const refreshed = list.refresh();
  await tick();
  assert.equal(requests.length, 3);
  assert.equal(list.state().status, 'refreshing');
  assert.deepEqual(list.state().value, ['a1', 'a2'], 'a forced refresh shrank the list before its answer');
  requests[2].resolve(pageOf(['new a1'], 'n2'));
  const fresh = await refreshed;
  assert.deepEqual(fresh.value, ['new a1'], 'the refresh kept a page of the older result');
  assert.equal(fresh.more.status, 'available');

  // The family is invalidated: page two now continues a cursor that moved.
  list.more();
  await tick();
  assert.deepEqual(requests[3].key, ['search', 'a', 'n2']);
  requests[3].resolve(pageOf(['new a2'], 'n3'));
  await tick();
  const invalidated = partition.invalidate('search');
  await tick();
  requests[4].resolve(pageOf(['moved a1'], 'm2'));
  requests[5].resolve(pageOf(['new a2 again'], 'n3'));
  await invalidated;
  assert.deepEqual(list.state().value, ['moved a1'], 'a page for an older cursor was appended');
  list.more();
  await tick();
  assert.deepEqual(requests.at(-1).key, ['search', 'a', 'm2']);
  partition.dispose();
});

test('a denied page closes the whole paged result', async () => {
  const { requests, loader } = heldLoader();
  const partition = createReadPartition(loader);
  const owner = new AbortController();
  const list = partition.follow(['search', 'a'], owner.signal, paging);
  await tick();
  requests[0].resolve(pageOf(['a1'], 'c2'));
  await tick();
  const denial = list.more();
  await tick();
  requests[1].reject(denied(403));
  const result = await denial;
  assert.equal(result.status, 'forbidden');
  assert.equal(result.value, undefined);
  owner.abort();
  assert.equal(list.state().status, 'closed');
  partition.dispose();
});

test('a suspended followed read keeps its pages for the restoration', async () => {
  const { requests, loader } = heldLoader();
  const partition = createReadPartition(loader, {
    identity: { session: 'a', tenant: 't' },
    verifyIdentity: async () => ({ session: 'a', tenant: 't' }),
  });
  const owner = new AbortController();
  const list = partition.follow(['search', 'a'], owner.signal, paging);
  await tick();
  requests[0].resolve(pageOf(['a1', 'a2'], 'c2'));
  await tick();
  const loading = list.more();
  await tick();
  requests[1].resolve(pageOf(['a3'], 'c3'));
  await loading;
  assert.deepEqual(list.state().value, ['a1', 'a2', 'a3']);

  page.dispatch('pagehide', { persisted: true });
  const asked = requests.length;
  list.more();
  list.refresh();
  await tick();
  assert.equal(requests.length, asked, 'nothing is asked for while suspended');

  assert.equal(await partition.restore(), true);
  const again = key => requests.slice(asked).filter(request => JSON.stringify(request.key) === JSON.stringify(key));
  assert.equal(again(['search', 'a']).length, 1, 'page 1 is read again');
  assert.equal(again(['search', 'a', 'c2']).length, 1, 'page 2 is read again');
  again(['search', 'a'])[0].resolve(pageOf(['a1', 'a2'], 'c2'));
  again(['search', 'a', 'c2'])[0].resolve(pageOf(['a3'], 'c3'));
  await tick();
  assert.deepEqual(list.state().value, ['a1', 'a2', 'a3']);
  owner.abort();
  partition.dispose();
});

test('settled() resolves with an error state when a paging callback throws', async () => {
  const { requests, loader } = heldLoader();
  const partition = createReadPartition(loader);
  const owner = new AbortController();
  unhandled.length = 0;
  const list = partition.follow(['search', 'a'], owner.signal, {
    nextCursor: () => { throw new Error('bad cursor'); },
  });
  await tick();
  requests[0].resolve(pageOf(['a1'], 'c2'));
  await tick();
  const result = await list.settled();
  assert.equal(result.status, 'error');
  assert.equal(result.error.message, 'bad cursor');
  await tick();
  assert.equal(unhandled.length, 0);
  owner.abort();
  partition.dispose();
});
