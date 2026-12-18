import test from 'node:test';
import assert from 'node:assert/strict';
import { load, reported } from './load.mjs';

const { batch, computed, effect, linkedSignal, onCleanup, selector, signal, untrack } = await load('dom.js');

test('each evaluation of an effect owns what it created', () => {
  const key = signal(0), other = signal(0);
  let innerRuns = 0, cleanups = 0, returned = 0, derived = 0;
  const stop = effect(() => {
    key();
    effect(() => { other(); innerRuns++; });
    const twice = computed(() => { derived++; return other() * 2; });
    effect(() => { twice(); });
    onCleanup(() => cleanups++);
    return () => returned++;
  });
  for (let n = 1; n <= 5; n++) key.set(n);
  assert.equal(cleanups, 5, 'onCleanup of every finished evaluation ran before the next one');
  assert.equal(returned, 5, 'the returned cleanup ran before the next evaluation');

  const before = innerRuns, derivedBefore = derived;
  other.set(1);
  assert.equal(innerRuns - before, 1, 'only the current nested effect is still subscribed');
  assert.equal(derived - derivedBefore, 1, 'only the current computed is still live');

  stop();
  assert.equal(cleanups, 6);
  assert.equal(returned, 6);
  other.set(2);
  assert.equal(innerRuns - before, 1, 'stopping the effect stops what its last evaluation created');
});

test('a cleanup does not subscribe the effect to what it reads', () => {
  const source = signal(0), incidental = signal(0);
  let runs = 0;
  const stop = effect(() => { source(); runs++; return () => { incidental(); }; });
  source.set(1);
  incidental.set(1);
  assert.equal(runs, 2);
  stop();
});

test('an effect error is reported and does not reach the writer', () => {
  const source = signal(0);
  let healthy = 0;
  reported.length = 0;
  const stopBroken = effect(() => { if (source() === 1) throw new Error('broken effect'); });
  const stopHealthy = effect(() => { source(); healthy++; });
  assert.doesNotThrow(() => source.set(1));
  assert.equal(healthy, 2, 'the other effect still ran');
  assert.deepEqual(reported.map(error => error.message), ['broken effect']);
  source.set(2);
  assert.equal(healthy, 3, 'the scheduler keeps working');
  stopBroken(); stopHealthy();
});

test('batch rethrows its own exception, not an effect error', () => {
  const source = signal(0);
  reported.length = 0;
  const stop = effect(() => { if (source()) throw new Error('effect error'); });
  assert.throws(() => batch(() => { source.set(1); throw new Error('original'); }), /original/);
  assert.deepEqual(reported.map(error => error.message), ['effect error']);
  stop();
});

test('a non-settling flush is reported and bystanders see the final values', () => {
  const value = signal(0), loop = signal(0);
  const seen = [];
  let armed = false;
  const stopReader = effect(() => { seen.push(value()); });
  const stopLoop = effect(() => {
    const n = loop();
    if (armed) { value.set(n); loop.set(n + 1); }
  });
  armed = true;
  assert.throws(() => loop.set(1), /pass limit/);
  armed = false;
  assert.equal(seen.at(-1), untrack(value), 'the reading effect was not left stale');

  const independent = signal(0);
  let runs = 0;
  const stopIndependent = effect(() => { independent(); runs++; });
  independent.set(1);
  assert.equal(runs, 2, 'later writes still flush');
  stopReader(); stopLoop(); stopIndependent();
});

test('writing the value a signal already holds wakes nothing', () => {
  const count = signal(1), missing = signal(NaN);
  let runs = 0;
  const stop = effect(() => { count(); missing(); runs++; });
  count.set(1);
  missing.set(NaN);
  assert.equal(runs, 1, 'an equal write, NaN included, is not a change');
  count.set(2);
  assert.equal(runs, 2);
  stop();
});

test('a computed that recomputes to the same value does not rerun its readers', () => {
  const count = signal(0);
  let derived = 0, runs = 0;
  const parity = computed(() => { derived++; return count() % 2; });
  const stop = effect(() => { parity(); runs++; });
  count.set(2);
  assert.equal(derived, 2, 'the computed saw the new input');
  assert.equal(runs, 1, 'its reader did not run for an unchanged result');
  count.set(3);
  assert.equal(runs, 2);
  stop();
});

test('an effect stops following a signal its latest evaluation did not read', () => {
  const useFirst = signal(true), first = signal(0), second = signal(0);
  let runs = 0;
  const stop = effect(() => { (useFirst() ? first : second)(); runs++; });
  useFirst.set(false);
  assert.equal(runs, 2);
  first.set(1);
  assert.equal(runs, 2, 'the branch it left no longer wakes it');
  second.set(1);
  assert.equal(runs, 3);
  stop();
});

test('a failing computed throws to every reader until its input recovers', () => {
  const input = signal(0);
  const checked = computed(() => {
    if (input() < 0) throw new RangeError('negative');
    return input();
  });
  input.set(-1);
  assert.throws(() => checked(), RangeError);
  assert.throws(() => checked(), RangeError, 'the cached failure is thrown again, not undefined');
  input.set(2);
  assert.equal(checked(), 2);
});

test('the cleanup of an evaluation that stopped its own effect still runs', () => {
  const go = signal(0);
  let cleaned = 0, stop;
  stop = effect(() => {
    if (!go()) return;
    stop();
    return () => cleaned++;
  });
  go.set(1);
  assert.equal(cleaned, 1);
});

test('cleanups run in the reverse of the order they were declared', () => {
  const key = signal(0);
  const order = [];
  const stop = effect(() => {
    key();
    onCleanup(() => order.push('first'));
    onCleanup(() => order.push('second'));
  });
  key.set(1);
  assert.deepEqual(order, ['second', 'first']);
  stop();
  assert.deepEqual(order, ['second', 'first', 'second', 'first']);
});

test('a computed that writes a signal throws, even untracked; an effect may write', () => {
  const input = signal(1), target = signal(0);
  const bad = computed(() => { untrack(() => target.set(input())); return input(); });
  assert.throws(bad, /computed cannot write a signal/);
  const stop = effect(() => { target.set(input() * 10); });
  assert.equal(target(), 10);
  input.set(2);
  assert.equal(target(), 20);
  stop();
});

test('a linked signal follows its source until set, and resets when the source changes', () => {
  const record = signal({ title: 'a' });
  const draft = linkedSignal(() => record().title);
  const seen = [];
  const stop = effect(() => { seen.push(draft()); });
  assert.equal(draft(), 'a');
  draft.set('typed');
  assert.equal(draft(), 'typed', 'set overrides the source');
  record.set({ title: 'a' });
  assert.equal(draft(), 'typed', 'a source value equal to the last one keeps the override');
  record.set({ title: 'server' });
  assert.equal(draft(), 'server', 'a new source value replaces the override');
  draft.set('server');
  assert.deepEqual(seen, ['a', 'typed', 'server'], 'every change reached the effect once, equal writes none');
  stop();
});

test('a selector wakes only the rows for the old and the new key', () => {
  const selected = signal(1);
  const isSelected = selector(selected);
  const runs = new Map();
  const stops = [];
  for (let id = 1; id <= 100; id++) {
    runs.set(id, 0);
    stops.push(effect(() => { isSelected(id); runs.set(id, runs.get(id) + 1); }));
  }
  const total = () => [...runs.values()].reduce((a, b) => a + b, 0);
  assert.equal(total(), 100);
  selected.set(7);
  assert.equal(total(), 102, 'rows 1 and 7 ran again, nothing else');
  assert.equal(untrack(() => isSelected(7)), true);
  assert.equal(untrack(() => isSelected(1)), false);
  batch(() => { selected.set(8); selected.set(9); });
  assert.equal(runs.get(8), 1, 'a key selected and left inside one batch did not run');
  assert.equal(runs.get(9), 2);
  for (const stop of stops) stop();
});

test('a selector forgets a key nobody reads and wakes a later reader of it', () => {
  const selected = signal(0);
  const isSelected = selector(selected);
  // Rows come and go, as a list does: none of the old ones may wake.
  for (let round = 0; round < 5; round++) {
    const stops = [];
    for (let id = 1; id <= 50; id++) stops.push(effect(() => { isSelected(round * 50 + id); }));
    for (const stop of stops) stop();
  }
  let woke = 0;
  const stop = effect(() => { isSelected(3); woke++; });
  selected.set(3);
  assert.equal(woke, 2, 'a reader of a forgotten key still wakes');
  selected.set(4);
  assert.equal(woke, 3);
  stop();
  selected.set(3);
  assert.equal(woke, 3, 'a stopped reader does not wake');
});
