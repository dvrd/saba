// JSX constructs real nodes once. Tracked bindings update their owning DOM positions.
export const Fragment = Symbol("Fragment");
let activeScope = null;
// The scopes rooted on a node: one scope, or a Set of several, kept on the
// node itself.
const scopesKey = Symbol("saba.scopes");
// Set on a node that has had scopes, cleanups, refs or an empty Text kept on
// it, and on a node made while a keyed row was built or updated. Disposal
// reads this one property on every other node. Its value is that row, or
// true.
const ownedKey = Symbol("saba.owned");

// A keyed row's nodes are released with its scope: everything its own
// scopes attached to them stops with that scope, so removing the row needs no
// walk over its nodes. Something from outside the row can still attach to
// them: a node made elsewhere and handed to the row, a ref owned by another
// component, or update(), mount() and template attachment on one of its
// elements. Each of those marks the row foreign, and a foreign row is walked.
//
// The row being built or updated where the current code runs, or null.
// A lazy scope (a function) carries the row it belongs to as .row.
const UNKNOWN_ROW = Object.freeze({foreign: true});
// Set once a node is handed to a row from code whose row is unknown: from
// then on every row is walked.
let everyRowForeign = false;

function contextRow() {
  const scope = activeScope;
  if (scope === null || scope === undefined) return null;
  if (typeof scope === "function") return scope.row === undefined ? UNKNOWN_ROW : scope.row;
  if (scope.lazyScope === true) return scope.owner ? scope.owner.row : null;
  return scope.row === undefined ? null : scope.row;
}

function markOwned(node) {
  if (node[ownedKey] === undefined) node[ownedKey] = true;
}

// Stamp a node made here with the row it belongs to.
function stampRow(node) {
  const row = contextRow();
  if (row !== null && row !== UNKNOWN_ROW) node[ownedKey] = row;
}

// A node handed to append(): one made outside the current row marks the row.
function checkHandedNode(node) {
  const row = contextRow();
  if (row === null) return;
  if (row === UNKNOWN_ROW) everyRowForeign = true;
  else if (node[ownedKey] !== row) row.foreign = true;
}

// Work attached from outside to a node: mark every row the node is in.
function markRowsAround(node) {
  for (let current = node; current; current = current.parentNode) {
    const scopes = current[scopesKey];
    if (scopes === undefined) continue;
    if (scopes instanceof Set) {
      for (const scope of scopes) if (scope.row) scope.row.foreign = true;
    } else if (scopes.row) scopes.row.foreign = true;
  }
}

function rowNeedsWalk(row) {
  return row.foreign || everyRowForeign;
}
const nodeRefs = new WeakMap();
const references = new WeakMap();
const styles = new Map();

// Work that ends when its node is removed: one item, or a Set of several,
// kept on the node itself. An item is a function or has stop().
const cleanupsKey = Symbol("saba.cleanups");
// An element's owned empty Text that normalize() may have detached.
const emptyTextKey = Symbol("saba.emptyText");
const rangeEnds = new WeakMap();
const bindingType = Symbol("binding");
const childType = Symbol("child");
const keyedType = Symbol("keyed");
const cloneType = Symbol("clone");
const html = "http://www.w3.org/1999/xhtml";
const svg = "http://www.w3.org/2000/svg";
const math = "http://www.w3.org/1998/Math/MathML";
let position = null;
let activation = null;
// While a keyed row is built: its scope, and the element whose sole child is
// its text binding, if any.
let preparingRow = null;
let preparingText = null;
// Whether the keyed list whose rows are being built is in the document's
// own tree, where every event on its nodes passes the document first.
let rowsInDocument = false;
const slotRows = new WeakMap();
const slotOwnerWatches = new WeakMap();
// Whether any slot window has watched a node. Until one has, attaching work
// to a node needs no lookup.
let slotWatching = false;
let describingSlot = false;

// Compiler metadata is attached to the actual row function so imports and
// aliases keep the same implementation. An ordinary call still builds JSX.
export function registerSlotRow(row, descriptor) {
  slotRows.set(row, Object.freeze({
    tag: descriptor.tag,
    attrs: Object.freeze({...descriptor.attrs}),
    fields: Object.freeze([...descriptor.fields]),
    write: descriptor.write,
  }));
}

export function getSlotRow(row) {
  return slotRows.get(row);
}

// Ownership can change without a DOM mutation (for example a template scope
// attached to an existing element). Notify its window at registration time.
export function watchSlotOwner(node, callback) {
  if (callback) {
    slotWatching = true;
    slotOwnerWatches.set(node, callback);
  }
  else slotOwnerWatches.delete(node);
}

function addRootOwner(node, scope) {
  addNodeScope(node, scope);
  if (slotWatching && !scope.slotBinding) slotOwnerWatches.get(node)?.();
}

function addNodeScope(node, scope) {
  const scopes = node[scopesKey];
  markOwned(node);
  if (scopes === undefined) node[scopesKey] = scope;
  else if (scopes instanceof Set) scopes.add(scope);
  else if (scopes !== scope) node[scopesKey] = new Set([scopes, scope]);
}

function removeNodeScope(node, scope) {
  const scopes = node[scopesKey];
  if (scopes === scope) node[scopesKey] = undefined;
  else if (scopes instanceof Set) scopes.delete(scope);
}

// Generated attachment queues mutations until every instance has finished
// synchronous setup. Work queued by an abandoned branch is skipped.
function afterSetup(phase, callback) {
  if (!activation) return callback();
  const owner = scopeHere();
  activation[phase].push(() => {
    if (!owner?.disposed) callback();
  });
}

// A claimed binding stages its writes in the activation that claimed it, and
// only until that activation has committed them. A later evaluation writes
// directly, even while an unrelated template is being activated: that other
// activation may roll back and would take the queued write with it.
function stageWrite(transaction, owner, write) {
  if (!transaction || transaction.committed) return write();
  transaction.writes.push(() => {
    if (!owner?.disposed) write();
  });
}

function newTransaction() {
  return { writes: [], listeners: [], ready: [], effects: [], committed: false };
}

// Errors that have no caller to receive them still have to be visible.
function report(error) {
  try {
    if (typeof reportError === "function") reportError(error);
    else console.error(error);
  } catch {
    // A failing reporter must not break the scheduler.
  }
}

const CLEAN = 0, CHECK = 1, DIRTY = 2;
const FLUSH_PASS_LIMIT = 100;
let tracking = null;
let revision = 0;
let batchDepth = 0;
let flushing = false;
let runningEffect = null;
let runningComputed = null;
let flushId = 0;
let flushPass = 0;
const pendingEffects = new Set();

function scopeHere() {
  const scope = activeScope;
  if (typeof scope === "function") return scope();
  // A range that makes its branch scope only when something asks for one.
  if (scope !== null && scope.lazyScope === true) return scope.stageScope();
  return scope;
}

function withContext(scope, parent, callback) {
  const previousScope = activeScope;
  const previousPosition = position;
  activeScope = scope;
  position = parent;
  try {
    return callback();
  } finally {
    activeScope = previousScope;
    position = previousPosition;
  }
}

// An effect attached to an element also stops when update() removes that
// element while the declaring component remains mounted.
function own(dispose, scope, node) {
  let live = true;
  const stop = () => {
    if (!live) return;
    live = false;
    if (scope) disown(scope, stop);
    if (node) removeCleanup(node, stop);
    dispose();
  };
  adopt(stop, scope, node);
  return stop;
}

// Register owned work with its scope and node.
function adopt(item, scope, node) {
  if (scope) {
    // A scope's owned work: an array while it is short, as a row's is, and a
    // Set once it is long.
    // One item is kept as itself.
    const owned = scope.owned;
    if (owned === null || owned === undefined) scope.owned = item;
    else if (Array.isArray(owned)) {
      if (owned.length < 8) owned.push(item);
      else scope.owned = new Set([...owned, item]);
    } else if (owned instanceof Set) owned.add(item);
    else scope.owned = [owned, item];
  }
  if (node) {
    if (slotWatching && !scope?.slotBinding) slotOwnerWatches.get(node)?.();
    const cleanups = node[cleanupsKey];
    markOwned(node);
    if (cleanups === undefined) node[cleanupsKey] = item;
    else if (cleanups instanceof Set) cleanups.add(item);
    else node[cleanupsKey] = new Set([cleanups, item]);
  }
}

function disown(scope, item) {
  const owned = scope.owned;
  if (owned === item) scope.owned = null;
  else if (Array.isArray(owned)) {
    const index = owned.indexOf(item);
    if (index >= 0) owned.splice(index, 1);
  } else if (owned instanceof Set) owned.delete(item);
}

function removeCleanup(node, item) {
  const cleanups = node[cleanupsKey];
  if (cleanups === item) node[cleanupsKey] = undefined;
  else if (cleanups instanceof Set) cleanups.delete(item);
}

function stopOwned(item) {
  if (typeof item === "function") item();
  else item.stop();
}

// A source is a signal or a computation. Its readers (sinks) are a Set made on
// first use. A computation keeps what it read in two arrays, in read order, and
// reuses them: an evaluation that reads the same sources in the same order, as
// almost every one does, allocates nothing for them.
let evaluations = 0;
// A computation's dependencies before its first read. Never written.
const NO_DEPS = Object.freeze([]);

function observe(source) {
  const node = tracking;
  if (!node || node.disposed) return;
  // Read before in this evaluation. A nested evaluation can take the mark;
  // the source is then listed twice, which changes nothing.
  if (source.mark === node.mark) return;
  source.mark = node.mark;
  const index = node.depCount++;
  let deps = node.deps;
  // Most computations read one source. It is kept as deps itself, with its
  // version as depVersions; a second source turns both into arrays.
  if (index === 0 && !Array.isArray(deps)) {
    if (deps === source) {
      node.depVersions = source.version;
      return;
    }
    (node.replaced ||= []).push(deps);
    node.deps = source;
    node.depVersions = source.version;
  } else if (deps === NO_DEPS) {
    node.deps = source;
    node.depVersions = source.version;
  } else {
    if (!Array.isArray(deps)) {
      node.deps = deps = [deps];
      node.depVersions = [node.depVersions];
    }
    if (index < deps.length) {
      if (deps[index] === source) {
        node.depVersions[index] = source.version;
        return;
      }
      (node.replaced ||= []).push(deps[index]);
      deps[index] = source;
      node.depVersions[index] = source.version;
    } else {
      deps.push(source);
      node.depVersions.push(source.version);
    }
  }
  if (node.effect || node.sinks !== null) connect(source, node);
}

// Drop what the last evaluation no longer read.
function settleDeps(node) {
  const deps = node.deps, count = node.depCount;
  let removed = node.replaced;
  node.replaced = null;
  if (Array.isArray(deps)) {
    if (deps.length > count) {
      removed = removed ? removed.concat(deps.slice(count)) : deps.slice(count);
      deps.length = count;
      node.depVersions.length = count;
    }
  } else if (count === 0) {
    (removed ||= []).push(deps);
    node.deps = NO_DEPS;
    node.depVersions = NO_DEPS;
  }
  if (removed) {
    const kept = node.deps;
    for (const source of removed) {
      if (Array.isArray(kept) ? !kept.includes(source) : kept !== source) disconnect(source, node);
    }
  }
}

// Each source a computation read: deps is one source or an array.
function connectDeps(node) {
  const deps = node.deps;
  if (Array.isArray(deps)) for (const input of deps) connect(input, node);
  else connect(deps, node);
}

function disconnectDeps(node) {
  const deps = node.deps;
  if (Array.isArray(deps)) for (const input of deps) disconnect(input, node);
  else disconnect(deps, node);
}

// A source's readers: null, the one reader, or a Set of several. Most
// sources have one reader and need no Set.
function connect(source, sink) {
  const sinks = source.sinks;
  if (sinks === null) {
    source.sinks = sink;
    if (source.deps !== undefined && !source.disposed) {
      connectDeps(source);
    }
  } else if (sinks instanceof Set) {
    sinks.add(sink);
  } else if (sinks !== sink) {
    source.sinks = new Set([sinks, sink]);
  }
}

function disconnect(source, sink) {
  const sinks = source.sinks;
  if (sinks === sink) source.sinks = null;
  else if (sinks instanceof Set && sinks.delete(sink)) {
    if (sinks.size === 0) source.sinks = null;
  } else return;
  if (source.sinks !== null) return;
  if (source.deps !== undefined) disconnectDeps(source);
  // A selector's entry for a key nobody reads any more leaves its map.
  else if (source.selection !== undefined) source.selection.delete(source.key);
}

function invalidateSinks(sinks, level) {
  if (sinks === null) return;
  if (sinks instanceof Set) for (const sink of sinks) invalidate(sink, level);
  else invalidate(sinks, level);
}

function invalidate(node, level) {
  if (node.disposed || node.state >= level) return;
  node.state = level;
  if (node.effect) pendingEffects.add(node);
  else invalidateSinks(node.sinks, CHECK);
}

function evaluate(node) {
  const previous = tracking;
  const previousEffect = runningEffect;
  const previousComputed = runningComputed;
  tracking = node;
  if (node.effect) runningEffect = node;
  runningComputed = node.effect ? null : node;
  node.mark = ++evaluations;
  node.depCount = 0;
  node.running = true;
  node.state = CLEAN;
  try {
    const previousScope = activeScope, previousPosition = position;
    activeScope = node.owner;
    position = node.position;
    try {
      return node.run();
    } finally {
      activeScope = previousScope;
      position = previousPosition;
    }
  } finally {
    settleDeps(node);
    node.running = false;
    tracking = previous;
    runningEffect = previousEffect;
    runningComputed = previousComputed;
  }
}

function refresh(node) {
  if (node.running) throw new Error("Reactive dependency cycle.");
  if (node.disposed) return;
  if (node.state === CLEAN && (node.sinks !== null || node.epoch === revision)) return;
  if (node.state !== DIRTY) {
    node.state = CLEAN;
    node.epoch = revision;
    let changed = false;
    const deps = node.deps, versions = node.depVersions;
    if (Array.isArray(deps)) {
      for (let i = 0; i < deps.length; i++) {
        const input = deps[i];
        if (input.deps !== undefined) refresh(input);
        if (input.version !== versions[i]) {
          changed = true;
          break;
        }
      }
    } else {
      if (deps.deps !== undefined) refresh(deps);
      changed = deps.version !== versions;
    }
    if (!changed) return;
  }
  if (node.effect) {
    evaluate(node);
  } else {
    try {
      const value = evaluate(node);
      if (!node.ready || !Object.is(node.value, value)) node.version++;
      node.value = value;
      node.ready = true;
      node.epoch = revision;
      node.failed = false;
      node.error = undefined;
    } catch (error) {
      node.failed = true;
      node.error = error;
      node.ready = false;
      node.version++;
      node.epoch = revision;
    }
  }
}

// A compiler-created binding reports its failure to the writer, which can
// then rely on the committed DOM being unchanged (a rejected keyed snapshot,
// for example). An authored effect has no such contract: its failure is
// reported globally and never reaches the code that wrote the signal. Only
// the first binding error is thrown; any others are reported.
function flush() {
  if (batchDepth || flushing) return;
  flushing = true;
  flushId++;
  let failure, failed = false, overflow = null;
  try {
    let passes = 0, limit = FLUSH_PASS_LIMIT;
    while (pendingEffects.size) {
      if (++passes > limit) {
        // The effects still writing signals are the ones that cannot settle.
        // Retire those, then let every other pending effect observe the
        // final values instead of leaving it marked clean and stale.
        const stuck = overflow ? [] : [...pendingEffects].filter(node =>
          node.wroteFlush === flushId && node.wrotePass >= passes - 2);
        overflow ||= new Error(`Reactive flush exceeded the pass limit (${FLUSH_PASS_LIMIT}).`);
        if (!stuck.length) {
          for (const node of pendingEffects) node.state = CLEAN;
          pendingEffects.clear();
          break;
        }
        for (const node of stuck) {
          node.state = CLEAN;
          pendingEffects.delete(node);
        }
        limit = passes + FLUSH_PASS_LIMIT;
        continue;
      }
      flushPass = passes;
      const wave = [...pendingEffects];
      pendingEffects.clear();
      for (const node of wave) {
        if (node.disposed || node.state === CLEAN) continue;
        try {
          refresh(node);
        } catch (error) {
          if (node.user || failed) report(error);
          else {
            failure = error;
            failed = true;
          }
        }
      }
    }
  } finally {
    flushing = false;
    flushPass = 0;
  }
  if (overflow) {
    if (failed) report(failure);
    throw overflow;
  }
  if (failed) throw failure;
}

export function batch(callback) {
  batchDepth++;
  let threw = false;
  try {
    return callback();
  } catch (error) {
    threw = true;
    throw error;
  } finally {
    batchDepth--;
    if (!threw) flush();
    else {
      // The callback's own exception is the one its caller must see.
      try { flush(); } catch (error) { report(error); }
    }
  }
}

export function untrack(callback) {
  const previous = tracking;
  tracking = null;
  try {
    return callback();
  } finally {
    tracking = previous;
  }
}

// A computed describes a value; writing state from one would make the graph
// change while it is being read. Effects and event handlers may write.
function changed(source) {
  if (runningComputed) {
    throw new Error("A computed cannot write a signal. Write it from an effect or an event handler.");
  }
  source.version++;
  revision++;
  if (runningEffect) {
    runningEffect.wroteFlush = flushId;
    runningEffect.wrotePass = flushPass;
  }
  invalidateSinks(source.sinks, DIRTY);
  flush();
}

export function signal(value) {
  const source = { version: 0, sinks: null, mark: 0 };
  const read = () => {
    observe(source);
    return value;
  };
  read.set = (next) => {
    if (Object.is(next, value)) return;
    value = next;
    changed(source);
  };
  return read;
}

// A signal whose value starts as compute() and goes back to it whenever that
// value changes. set() overrides it until then: a draft that follows its
// source, such as a row's local edit of a record the server may replace.
export function linkedSignal(compute) {
  const node = computation(compute, false, scopeHere());
  const local = { version: 0, sinks: null, mark: 0 };
  let override = null;
  const current = () => {
    refresh(node);
    if (node.failed) throw node.error;
    return override && override.version === node.version ? override.value : node.value;
  };
  const read = () => {
    const value = current();
    observe(node);
    observe(local);
    return value;
  };
  read.set = (next) => {
    const now = untrack(current);
    if (Object.is(next, now)) return;
    override = { value: next, version: node.version };
    changed(local);
  };
  return read;
}

// is(key) is true for the one key source() names. When source() changes only
// the bindings that asked about the old or the new key run again, so a list of
// n rows that each ask "am I selected?" does two updates instead of n.
export function selector(source) {
  // One entry per key that something reads; an entry leaves when its last
  // reader does (see disconnect), so the map holds only live keys.
  const keys = new Map();
  let current, started = false;
  const wake = (key) => {
    const entry = keys.get(key);
    if (entry === undefined) return;
    if (entry.sinks !== null) changed(entry);
    else keys.delete(key);
  };
  track(() => {
    const next = source();
    if (started && Object.is(next, current)) return;
    const previous = current;
    current = next;
    if (!started) { started = true; return; }
    wake(previous);
    wake(next);
  });
  return (key) => {
    let entry = keys.get(key);
    if (entry === undefined) keys.set(key, entry = { version: 0, sinks: null, mark: 0, selection: keys, key });
    observe(entry);
    return Object.is(key, untrack(source));
  };
}

// A computed or an effect. It registers itself with its scope and node, so
// stopping it needs no closure of its own.
class Computation {
  constructor(callback, effect, owner, target) {
    this.callback = callback;
    this.effect = effect;
    this.owner = owner;
    this.target = target;
    this.position = position;
    this.deps = NO_DEPS;
    this.depVersions = NO_DEPS;
    this.depCount = 0;
    this.replaced = null;
    this.mark = 0;
    this.sinks = null;
    this.state = DIRTY;
    this.epoch = -1;
    this.disposed = false;
    this.running = false;
    this.user = false;
    this.wroteFlush = 0;
    this.wrotePass = 0;
    adopt(this, owner, target);
  }

  run() {
    const callback = this.callback;
    return callback();
  }

  stop() {
    if (this.disposed) return;
    this.disposed = true;
    if (this.owner) disown(this.owner, this);
    if (this.target) removeCleanup(this.target, this);
    pendingEffects.delete(this);
    disconnectDeps(this);
    if (this.replaced) for (const input of this.replaced) disconnect(input, this);
    this.deps = NO_DEPS;
    this.depVersions = NO_DEPS;
    this.replaced = null;
    this.callback = null;
    this.owner = null;
    this.target = null;
    this.position = null;
  }
}

// A computed is also a source: it keeps its value, and a version its readers
// compare. An effect has neither.
class Computed extends Computation {
  constructor(callback, owner) {
    super(callback, false, owner, undefined);
    this.version = 0;
    this.ready = false;
    this.value = undefined;
    this.failed = false;
    this.error = undefined;
  }
}

function computation(callback, effect, owner, target) {
  return effect ? new Computation(callback, true, owner, target) : new Computed(callback, owner);
}

export function computed(callback) {
  const node = computation(callback, false, scopeHere());
  return () => {
    refresh(node);
    observe(node);
    if (node.failed) throw node.error;
    return node.value;
  };
}

function subscribe(callback, target, user = false) {
  const node = track(callback, target, user);
  return () => node.stop();
}

// subscribe() for the runtime's own bindings, which never stop one by hand.
function track(callback, target, user = false) {
  const node = new Computation(callback, true, scopeHere(), target);
  node.user = user;
  return runFirst(node);
}

// The first evaluation of a new effect, in a batch.
function runFirst(node) {
  // Inside a batch or a flush, as a list's new rows are, the enclosing one
  // runs whatever this evaluation queues.
  if (batchDepth > 0 || flushing) {
    try {
      evaluate(node);
    } catch (error) {
      node.stop();
      throw error;
    }
    return node;
  }
  batchDepth++;
  let threw = false;
  try {
    refresh(node);
  } catch (error) {
    threw = true;
    node.stop();
    throw error;
  } finally {
    batchDepth--;
    if (!threw) flush();
    else {
      try { flush(); } catch (error) { report(error); }
    }
  }
  return node;
}

// Each evaluation of an authored effect owns what it creates: cleanups,
// nested effects, computeds, child components and resource subscriptions are
// released before the next evaluation and when the effect stops. A function
// returned by the callback is that evaluation's cleanup.
function ownedEffect(callback) {
  const owner = scopeHere();
  let scope = null, cleanup = null;
  const release = () => {
    const errors = [];
    const done = cleanup, previous = scope;
    cleanup = scope = null;
    if (done) {
      try { untrack(done); } catch (error) { errors.push(error); }
    }
    if (previous) disposeScope(previous, errors);
    return errors;
  };
  let stopped = false;
  // An evaluation that stops its own effect, or disposes the component that
  // declared it, keeps that component's scope current until it returns.
  const current = () => {
    if (scope) return scope;
    if (stopped || owner?.disposed) return owner;
    return scope = createScope(owner);
  };
  current.row = owner ? owner.row ?? null : null;
  const stopRun = own(() => {
    stopped = true;
    const errors = release();
    if (errors.length) throw new AggregateError(errors, "Effect cleanup failed.");
  }, owner);
  let stopEffect;
  try {
    stopEffect = subscribe(() => {
      for (const error of release()) report(error);
      const result = withContext(current, position, callback);
      if (typeof result === "function") {
        if (stopped) untrack(result);
        else cleanup = result;
      }
    }, undefined, true);
  } catch (error) {
    try { stopRun(); } catch (failure) { report(failure); }
    throw error;
  }
  return () => {
    stopEffect();
    stopRun();
  };
}

export function effect(callback) {
  if (activation || preparingRow) {
    const owner = scopeHere(), parent = position;
    let stop = null, cancelled = false;
    const startEffect = () => {
      if (!cancelled) stop = withContext(owner, parent, () => ownedEffect(callback));
    };
    if (activation) afterSetup("effects", startEffect);
    else enqueue(owner, startEffect);
    return () => {
      cancelled = true;
      stop?.();
    };
  }
  return ownedEffect(callback);
}

// Only compiler descriptors install tracked bindings or defer JSX construction.
// An ordinary function remains a value even if it returns a DOM node.
export function binding(read) {
  return { type: bindingType, read };
}
export function textBinding(read) {
  return { type: bindingType, read, textOnly: true };
}
// Compiler-private. A tracked DOM write that starts synchronously in every
// context, as a binding does. effect() defers its first run during row
// preparation and template activation, so it cannot own a first paint.
export function paint(write) {
  return subscribe(write);
}
export function child(tag, props, ...children) {
  return { type: childType, tag, props, children };
}

function copyProps(destination, source, reserved) {
  if (source == null) return;
  source = Object(source);
  for (const name of Reflect.ownKeys(source)) {
    if (reserved && (name === "ref" || name === "children")) continue;
    const descriptor = Object.getOwnPropertyDescriptor(source, name);
    if (!descriptor?.enumerable) continue;
    const property = "value" in descriptor
      ? { value: descriptor.value, writable: true }
      : { get: descriptor.get?.bind(source), set: descriptor.set?.bind(source) };
    Object.defineProperty(destination, name, { ...property, enumerable: true, configurable: true });
  }
}

export function mergeProps(...sources) {
  const props = {};
  for (const source of sources) copyProps(props, source, false);
  return props;
}

export function liveProp(name, read) {
  return Object.defineProperty({}, name, { get: read, enumerable: true, configurable: true });
}

// While a hole of a cloned subtree is filled, its marker. A child appended to
// the marker's parent goes before it; any other parent appends as usual.
let anchor = null;

function put(parent, first, second) {
  if (anchor !== null && anchor.parentNode === parent) {
    if (second === undefined) anchor.before(first);
    else anchor.before(first, second);
  } else if (second === undefined) parent.append(first);
  else parent.append(first, second);
}

// Compiler-private. A static subtree of intrinsic HTML elements, built once and
// cloned for each use. spec is [tag, attributes, ...children]: attributes is a
// flat name, value list, or null for an element whose props come at clone
// time; a child is a string (text), 0 (a hole) or a nested spec. Sites are the
// elements with props and the holes, in source order.
export function cloneTemplate(spec) {
  return { spec, proto: null, sites: null };
}

function specNode(spec, doc, space) {
  if (typeof spec === "string") return doc.createTextNode(spec);
  if (spec === 0) return doc.createComment("");
  const node = space === html ? doc.createElement(spec[0]) : doc.createElementNS(space, spec[0]);
  const attributes = spec[1];
  if (attributes) {
    for (let i = 0; i < attributes.length; i += 2) node.setAttribute(attributes[i], attributes[i + 1]);
  }
  for (let i = 2; i < spec.length; i++) node.append(specNode(spec[i], doc, space));
  return node;
}

function specSites(spec, path, sites) {
  const index = sites.length;
  if (spec[1] === null) sites.push({ hole: false, path, end: 0 });
  for (let i = 2; i < spec.length; i++) {
    const child = spec[i];
    if (child === 0) sites.push({ hole: true, path: [...path, i - 2], end: 0 });
    else if (Array.isArray(child)) specSites(child, [...path, i - 2], sites);
  }
  if (spec[1] === null) sites[index].end = sites.length;
  return sites;
}

let inertDocument = null;

// Built in a document with no browsing context, so a prototype loads nothing.
function prepareTemplate(t) {
  inertDocument ||= document.implementation.createHTMLDocument("");
  t.proto = specNode(t.spec, inertDocument, html);
}

function siteNode(root, path) {
  let node = root;
  for (const index of path) {
    node = node.firstChild;
    for (let i = 0; i < index; i++) node = node.nextSibling;
  }
  return node;
}

// Compiler-private. The element jsx() would build from the same spec and
// values: each element's props apply as jsx() applies them, its holes fill
// in order, and its live properties follow its children.
export function clone(t, values) {
  if (!t.proto) prepareTemplate(t);
  t.sites ||= specSites(t.spec, [], []);
  // A prototype's root is an HTML element, which stays HTML under an HTML parent.
  const space = position === null || position.namespaceURI === html ? html : namespaceFor(t.spec[0], position);
  const root = space === html ? document.importNode(t.proto, true) : specNode(t.spec, document, space);
  stampRow(root);
  const sites = t.sites;
  const nodes = new Array(sites.length);
  for (let i = 0; i < sites.length; i++) nodes[i] = siteNode(root, sites[i].path);
  try {
    finishSites(sites, nodes, values, 0, sites.length);
    return root;
  } catch (error) {
    disposeNodes([root], []);
    throw error;
  }
}

export function cloneChild(t, values) {
  return { type: cloneType, template: t, values };
}

// Compiler-private. A clone whose builder the compiler wrote: build(root)
// reaches each node with work by a fixed path and applies its attributes,
// events and holes in source order, through the functions below.
export function cloneBuilt(t, build) {
  if (!t.proto) prepareTemplate(t);
  // A prototype's root is an HTML element, which stays HTML under an HTML parent.
  const space = position === null || position.namespaceURI === html ? html : namespaceFor(t.spec[0], position);
  const root = space === html ? document.importNode(t.proto, true) : specNode(t.spec, document, space);
  stampRow(root);
  try {
    build(root);
    return root;
  } catch (error) {
    disposeNodes([root], []);
    throw error;
  }
}

export function cloneAttr(node, name, value) {
  attachAttribute(node, name, value, false);
}

export function cloneAttrFn(node, name, read) {
  bindAttribute(node, name, read, null);
}

export function cloneOn(node, name, listener) {
  attachListener(node, name, listener, false);
}

// An element whose props need jsx()'s object handling, such as a spread.
export function cloneProps(node, props) {
  const reference = props.ref;
  if (reference != null && !references.has(reference)) {
    throw new TypeError("ref must be an object created by ref(name).");
  }
  return elementAttributes(node, props, false);
}

export function cloneAfter(node, inputs, props) {
  for (const [name, value] of inputs) attachAttribute(node, name, value);
  captureRef(props.ref, node);
}

export function cloneRef(node, reference) {
  if (reference != null && !references.has(reference)) {
    throw new TypeError("ref must be an object created by ref(name).");
  }
  captureRef(reference, node);
}

// A hole that is its element's only child fills the element.
// The element's only child is the empty Text the clone carries for it.
export function cloneInsert(parent, value) {
  const placeholder = parent.firstChild;
  if (isText(value)) {
    const text = String(value);
    if (text !== "") placeholder.data = text;
    else placeholder.remove();
    return;
  }
  placeholder.remove();
  if (value == null || typeof value === "boolean") return;
  const savedPosition = position, savedAnchor = anchor;
  position = parent;
  anchor = null;
  try {
    append(parent, value);
  } finally {
    position = savedPosition;
    anchor = savedAnchor;
  }
}

export function cloneInsertFn(parent, text, read) {
  const savedPosition = position, savedAnchor = anchor;
  position = parent;
  anchor = null;
  try {
    if (text) appendText(parent, read, null, parent.firstChild);
    else runFirst(new SoleRange(parent, read, parent.firstChild));
  } finally {
    position = savedPosition;
    anchor = savedAnchor;
  }
}

// A hole among other children fills in place of its marker.
export function cloneHole(marker, value) {
  if (isText(value)) {
    marker.replaceWith(String(value));
    return;
  }
  fillHole(marker, value);
}

export function cloneHoleFn(marker, text, read) {
  const parent = marker.parentNode;
  const savedPosition = position, savedAnchor = anchor;
  position = parent;
  anchor = marker;
  try {
    if (text) appendText(parent, read);
    else appendRange(parent, read);
  } finally {
    position = savedPosition;
    anchor = savedAnchor;
  }
  marker.remove();
}

function finishSites(sites, nodes, values, from, to) {
  for (let i = from; i < to;) {
    const site = sites[i], node = nodes[i];
    if (site.hole) {
      fillHole(node, values[i]);
      i++;
      continue;
    }
    const props = values[i];
    const reference = props.ref;
    if (reference != null && !references.has(reference)) {
      throw new TypeError("ref must be an object created by ref(name).");
    }
    const inputs = elementAttributes(node, props, false);
    withContext(activeScope, node, () => finishSites(sites, nodes, values, i + 1, site.end));
    for (const [name, value] of inputs) attachAttribute(node, name, value);
    captureRef(reference, node);
    i = site.end;
  }
}

function fillHole(marker, value) {
  const parent = marker.parentNode;
  const saved = anchor;
  anchor = marker;
  try {
    withContext(activeScope, parent, () => append(parent, value));
  } finally {
    anchor = saved;
  }
  marker.remove();
}

function isText(value) {
  return typeof value === "string" || typeof value === "number" || typeof value === "bigint";
}

function append(parent, value) {
  if (value == null || typeof value === "boolean") return;
  if (Array.isArray(value)) {
    for (const item of value) append(parent, item);
  } else if (value instanceof Node) {
    checkHandedNode(value);
    put(parent, value);
  } else if (isText(value)) {
    put(parent, document.createTextNode(String(value)));
  } else if (value.type === childType) {
    append(parent, jsx(value.tag, value.props, ...value.children));
  } else if (value.type === cloneType) {
    append(parent, clone(value.template, value.values));
  } else if (value.type === bindingType) {
    if (value.textOnly) appendText(parent, value.read);
    else appendRange(parent, value.read);
  } else if (value.type === keyedType) {
    return appendKeyed(parent, value);
  } else {
    throw new TypeError("JSX children must be nodes, text, numbers, or arrays.");
  }
}

// The compiler proves the result is a string. Evaluating it can still read
// other signals or create owned work through a getter or coercion.
// placeholder: an empty Text already in place, used as the binding's node.
function appendText(parent, read, claimedText = null, placeholder = null) {
  if (preparingRow !== null && activeScope === preparingRow) preparingText = parent;
  const text = claimedText || placeholder || document.createTextNode("");
  if (!claimedText && !placeholder) put(parent, text);
  const owner = scopeHere();
  let releaseBranch;
  let indexed = false;
  track(() => {
    let staged, value;
    try {
      const stage = () => staged ||= createScope(owner);
      stage.row = owner ? owner.row ?? null : null;
      value = withContext(stage, position, read);
    } catch (error) {
      if (staged) disposeScope(staged, []);
      throw error;
    }
    try {
      // As in a structural range, a plain scalar write updates the existing
      // branch. Replace its owned work only when a new branch was prepared.
      if (staged) {
        const previous = releaseBranch;
        releaseBranch = own(() => {
          const errors = [];
          disposeScope(staged, errors);
          if (errors.length) throw new AggregateError(errors, "Child cleanup failed.");
        }, owner, text);
        previous?.();
      }
    } finally {
      if (claimedText) owner.slotBinding(() => writeText(value));
      else writeText(value);
    }
  }, text);
  function writeText(value) {
    // normalize() may have detached the sole empty Text. Keep that position
    // owned until the next nonempty value or a managed replacement.
    if (!value && !indexed) {
      markOwned(parent);
      parent[emptyTextKey] = text;
      indexed = true;
    } else if (value && indexed && (text.parentNode || !parent.firstChild)) {
      parent[emptyTextKey] = undefined;
      indexed = false;
      if (!text.parentNode) parent.append(text);
    }
    if (text.data !== value) text.data = value;
  }
}

function clearRange(start, end, errors) {
  if (!start.parentNode || start.parentNode !== end.parentNode) return;
  while (start.nextSibling && start.nextSibling !== end) {
    const node = start.nextSibling;
    disposeNodes([node], errors);
    node.remove();
  }
}

// A range of children that follows read(), between two comments. The
// functions it uses are made once per range, so an update that writes text
// allocates nothing.
function appendRange(parent, read, start, end) {
  const claimed = start !== undefined;
  if (!claimed) {
    start = document.createComment("saba");
    end = document.createComment("/saba");
    put(parent, start, end);
  }
  rangeEnds.set(start, end);
  const owner = scopeHere();
  const insertion = position;
  const transaction = claimed ? activation : null;
  let branch = null;
  let committed = !claimed;
  let text =
    claimed && start.nextSibling?.nodeType === Node.TEXT_NODE && start.nextSibling.nextSibling === end
      ? start.nextSibling
      : null;
  let list = null;
  const errors = [];
  const fail = () => {
    if (errors.length) {
      const failures = errors.splice(0);
      throw new AggregateError(failures, "Child cleanup failed.");
    }
  };
  const clear = () => clearRange(start, end, errors);
  const insert = (node) => end.before(node);
  const connected = () => end.isConnected;
  own(
    () => {
      if (branch) disposeScope(branch, errors);
      if (committed) clear();
      fail();
    },
    owner,
    start,
  );
  // One evaluation's state. Evaluations of one range never overlap.
  let staged = null, fragment, value, nextList, freshText;
  const stage = () => staged ||= createScope(owner);
  stage.row = owner ? owner.row ?? null : null;
  const build = () => {
    fragment = document.createDocumentFragment();
    nextList = untrack(() => append(fragment, value));
  };
  const evaluateRead = () => {
    value = read();
    if (isText(value) && text && !staged) return;
    if (list && value?.type === keyedType && !staged) return;
    // Text needs no fragment, branch or activation.
    if (isText(value) && !staged) {
      freshText = document.createTextNode(String(value));
      return;
    }
    build();
  };
  const write = (planned, plannedValue, plannedFragment, plannedList, plannedText) => {
    committed = true;
    if (plannedText) {
      if (branch) disposeScope(branch, errors);
      clear();
      branch = null;
      list = null;
      text = plannedText;
      insert(plannedText);
      fail();
      return;
    }
    if (!plannedFragment) {
      if (list && plannedValue?.type === keyedType) {
        list.set(plannedValue);
        return;
      }
      if (text && isText(plannedValue)) {
        const next = String(plannedValue);
        if (text.data !== next) text.data = next;
        return;
      }
      // An earlier staged write replaced the text or list this one was
      // planned against. Build the content it would have built.
      staged = planned;
      value = plannedValue;
      withContext(stage, insertion, build);
      planned = staged;
      plannedFragment = fragment;
      plannedList = nextList;
    }
    if (branch) disposeScope(branch, errors);
    clear();
    branch = planned;
    list = plannedList;
    text = isText(plannedValue) ? plannedFragment.firstChild : null;
    const nodes = waitingScopes ? [...plannedFragment.childNodes] : null;
    insert(plannedFragment);
    if (nodes && connected()) activate(nodes);
    fail();
  };
  track(() => {
    staged = null;
    fragment = undefined;
    value = undefined;
    nextList = undefined;
    freshText = null;
    try {
      withContext(stage, insertion, evaluateRead);
    } catch (error) {
      if (staged) disposeScope(staged, errors);
      if (fragment) disposeNodes([...fragment.childNodes], errors);
      errors.length = 0;
      throw error;
    }
    const planned = staged, plannedValue = value, plannedFragment = fragment;
    const plannedList = nextList, plannedText = freshText;
    if (!transaction || transaction.committed) {
      write(planned, plannedValue, plannedFragment, plannedList, plannedText);
    } else {
      stageWrite(transaction, owner, () => write(planned, plannedValue, plannedFragment, plannedList, plannedText));
    }
  }, start);
}

// A range that is all of an element's children, which the compiler proves
// nothing else writes, so it needs no boundary comments. Its nodes leave with
// the element, and whoever removes the element releases what is attached to
// them. One object per range: its evaluation and writes are methods.
class SoleRange extends Computation {
  // placeholder: the empty Text the clone carries, which text fills.
  constructor(parent, read, placeholder) {
    super(read, true, scopeHere(), parent);
    this.parent = parent;
    this.branch = null;
    this.staged = null;
    this.text = placeholder;
    this.list = null;
    this.lazyScope = true;
  }

  // While read() runs this range is the active scope: a component it builds
  // gets the branch scope made here.
  stageScope() {
    return this.staged ||= createScope(this.owner);
  }

  run() {
    this.staged = null;
    let value;
    try {
      value = withContext(this, this.parent, this.callback);
    } catch (error) {
      if (this.staged) disposeScope(this.staged, []);
      throw error;
    }
    if (this.staged === null) {
      if (isText(value)) {
        const next = String(value);
        if (this.text) {
          if (this.text.data !== next) this.text.data = next;
          return;
        }
        this.replace(document.createTextNode(next), null, null);
        return;
      }
      if (this.list && value?.type === keyedType) {
        this.list.set(value);
        return;
      }
    }
    const fragment = document.createDocumentFragment();
    let list;
    try {
      withContext(this, this.parent, () => {
        list = untrack(() => append(fragment, value));
      });
    } catch (error) {
      const errors = [];
      if (this.staged) disposeScope(this.staged, errors);
      disposeNodes([...fragment.childNodes], errors);
      throw error;
    }
    this.replace(fragment, this.staged, list, isText(value) ? fragment.firstChild : null);
  }

  // Put content in place of the current content. content is a Text when
  // text is not given.
  replace(content, branch, list, text = content) {
    if (this.branch === null && this.parent.firstChild === null && content.nodeType === Node.TEXT_NODE) {
      // The first fill of an empty element: nothing to release.
      this.list = list ?? null;
      this.text = text;
      this.parent.append(content);
      return;
    }
    const errors = [];
    this.release(errors);
    this.branch = branch;
    this.list = list ?? null;
    this.text = text;
    const nodes = waitingScopes && content.nodeType === Node.DOCUMENT_FRAGMENT_NODE ? [...content.childNodes] : null;
    this.parent.append(content);
    if (nodes && this.parent.isConnected) activate(nodes);
    if (errors.length) throw new AggregateError(errors, "Child cleanup failed.");
  }

  release(errors) {
    if (this.branch) disposeScope(this.branch, errors);
    this.branch = null;
    const parent = this.parent;
    if (parent.firstChild) {
      disposeNodes(childrenToDispose(parent), errors);
      parent.textContent = "";
    }
  }

  stop() {
    if (this.disposed) return;
    const branch = this.branch;
    this.branch = null;
    super.stop();
    if (branch) {
      const errors = [];
      disposeScope(branch, errors);
      if (errors.length) throw new AggregateError(errors, "Child cleanup failed.");
    }
  }
}

export function keyed(items, keyOf, renderRow) {
  return { type: keyedType, items, keyOf, renderRow };
}

// Template components. None renders markup of its own: each only chooses which
// of the elements written inside it appear, so the page's HTML stays in the
// component that uses them.
//
//   <Status of={user}>
//     <Loading><p>Loading…</p></Loading>
//     <Failed><p>{messageFor(user.error())}</p></Failed>
//     <Denied><p>You don't have access.</p></Denied>
//     <Ready><h1>{user.value().name}</h1></Ready>
//   </Status>
//
//   <Each of={rows()} key="id">{row => <li>{row().title}</li>}</Each>
//
//   <Show when={items().length > 0}>
//     <Table/>
//     <Else><p>Nothing yet.</p></Else>
//   </Show>

// A branch is a marker its parent reads; it is never rendered on its own.
function branchMarker(name, parent) {
  const marker = () => {
    throw new TypeError(`<${name}> belongs directly inside <${parent}>.`);
  };
  Object.defineProperty(marker, "name", { value: name });
  return marker;
}
export const Loading = branchMarker("Loading", "Status");
export const Ready = branchMarker("Ready", "Status");
export const Failed = branchMarker("Failed", "Status");
export const Denied = branchMarker("Denied", "Status");
export const Else = branchMarker("Else", "Show");

const statusBranches = new Map([[Loading, "Loading"], [Ready, "Ready"], [Failed, "Failed"], [Denied, "Denied"]]);
// Which branch each data state shows. A stopped watch shows nothing.
const branchOfStatus = {
  loading: "Loading", paused: "Loading",
  ready: "Ready", reloading: "Ready",
  failed: "Failed", denied: "Denied",
  stopped: null,
};

const blank = (child) => child == null || child === false || child === true ||
  (typeof child === "string" && !child.trim());

function warnInDevelopment(message) {
  if (globalThis.__sabaDevelopment) console.warn(message);
}

// Shows the branch for the watch's state. A branch is built when its state
// begins and kept while the state stays in it: <Ready> stays mounted through
// a reload, and later values reach it through the watch's value().
export function Status(props) {
  const watch = props.of;
  if (typeof watch?.state !== "function") {
    throw new TypeError("<Status of={...}> needs a watch from createDataCache().watch().");
  }
  const branches = new Map();
  for (const child of props.children) {
    if (blank(child)) continue;
    const name = child?.type === childType ? statusBranches.get(child.tag) : undefined;
    if (!name) throw new TypeError("<Status> takes only <Loading>, <Ready>, <Failed> and <Denied>.");
    if (branches.has(name)) throw new TypeError(`<Status> has two <${name}> branches.`);
    branches.set(name, child.children);
  }
  const branch = computed(() => {
    const status = watch.state().status;
    if (!Object.hasOwn(branchOfStatus, status)) throw new TypeError(`Unknown data state: ${status}`);
    return branchOfStatus[status];
  });
  const warned = new Set();
  return jsx(Fragment, null, binding(() => {
    const name = branch();
    if (name === null) return null;
    if (branches.has(name)) return branches.get(name);
    if (!warned.has(name)) {
      warned.add(name);
      warnInDevelopment(`<Status> has no <${name}> branch for a ${untrack(watch.state).status} state, so it shows nothing.`);
    }
    return null;
  }));
}

// Where a form shows a refused field's message: the form's own message when
// name is left out. It renders <output data-saba-error={name}>, which a
// form's action fills in, with script or (in a compiled page) without it.
export function FieldError(props) {
  if (props.children.some((child) => !blank(child))) {
    throw new TypeError("<FieldError> takes no children: the message comes from the action.");
  }
  const name = props.name ?? "";
  if (typeof name !== "string") throw new TypeError("<FieldError name> must be a field name.");
  return jsx("output", { "data-saba-error": name, "aria-live": "polite" });
}

// What a layout shares with the pages it shows, made on first use. The page
// entry (navigation.js) keeps it; a layout reads it through the accessors.
let place = null;
export function layoutPlace() {
  return place ??= {
    path: signal(location.pathname), params: signal(Object.freeze({})), navigating: signal(false),
    open: false, outlet: null,
    // What onLeave registered, in order, and whether the layout itself is
    // being built, which registers none.
    leaving: new Set(), building: false,
  };
}

// Where the reader is: the path of the page shown. In a layout it changes as
// a page of the same layout opens in place.
export function currentPath() {
  return layoutPlace().path();
}

// Whether a page of the layout is on its way, while the one before still shows.
export function navigating() {
  return layoutPlace().navigating();
}

// Where a layout's page goes: two comments, with the page's nodes between
// them. A compiled layout's are in the served document, so this runs only for
// a layout the browser builds.
export function Page(props) {
  if (props.children.some((child) => !blank(child))) {
    throw new TypeError("<Page> takes no children: it is where the layout's page goes.");
  }
  if (!place?.open) throw new Error("<Page> belongs in a layout: a component named by Template_Build.layouts.");
  if (place.outlet) throw new Error("A layout has one <Page>.");
  const start = document.createComment("saba-page"), end = document.createComment("/saba-page");
  place.outlet = { start, end };
  const nodes = document.createDocumentFragment();
  nodes.append(start, end);
  return nodes;
}

// A form's action may be a server action from saba/actions: anything with a
// url under /__saba/actions/ and a submit(form, submitter) method. The form
// then posts to that url, and one listener on the document hands its
// submissions to the action, unless a handler of the form's own prevented
// them first.
const formActions = new Map();

function formAction(value) {
  if (typeof value !== "function" || typeof value.url !== "string" || typeof value.submit !== "function" ||
      !value.url.startsWith("/__saba/actions/")) return null;
  if (!formActions.size) document.addEventListener("submit", submitAction);
  formActions.set(value.url, value);
  return value.url;
}

function submitAction(event) {
  const form = event.target;
  if (event.defaultPrevented || !(form instanceof HTMLFormElement)) return;
  const submitter = event.submitter;
  const target = submitter?.hasAttribute("formaction") ? submitter.getAttribute("formaction") : form.getAttribute("action");
  const action = formActions.get(target);
  if (!action) return;
  event.preventDefault();
  action.submit(form, submitter);
}

// Repeats its one child function for each item, keyed so that a row whose key
// stays keeps its DOM, focus and local state. key is a property name or a
// function of the item. The row function receives the item as an accessor.
export function Each(props) {
  const rows = props.children.filter((child) => !blank(child));
  if (rows.length !== 1 || typeof rows[0] !== "function") {
    throw new TypeError("<Each> takes one child: a function from an item to its row, such as {item => <li>…</li>}.");
  }
  const key = props.key;
  const keyOf = typeof key === "function" ? key
    : typeof key === "string" ? (item) => item[key]
    : null;
  if (!keyOf) throw new TypeError('<Each> needs key: a property name such as key="id", or a function of the item.');
  const renderRow = rows[0];
  return jsx(Fragment, null, binding(() => keyed(props.of ?? [], keyOf, renderRow)));
}

// Shows its children while when is truthy, otherwise its <Else> branch. A
// branch is rebuilt only when the condition flips.
export function Show(props) {
  const main = [], otherwise = [];
  let sawElse = false;
  for (const child of props.children) {
    if (child?.type === childType && child.tag === Else) {
      if (sawElse) throw new TypeError("<Show> has two <Else> branches.");
      sawElse = true;
      otherwise.push(...child.children);
    } else {
      main.push(child);
    }
  }
  const on = computed(() => Boolean(props.when));
  return jsx(Fragment, null, binding(() => on() ? main : otherwise));
}

function passiveTextRoot(value, scope, effectsBefore) {
  if (!value || value !== preparingText || value.nodeType !== Node.ELEMENT_NODE ||
      value.parentNode || value.firstChild !== value.lastChild || value.firstChild?.nodeType !== Node.TEXT_NODE) {
    return false;
  }
  // The text subscription must be the row's only owned work. An observed
  // lifetime, including a deferred startup/effect, keeps its original range root.
  const owned = scope.owned;
  return owned != null && (Array.isArray(owned) ? owned.length === 1 : !(owned instanceof Set) || owned.size === 1) &&
    !scope.lifetime && !scope.children?.size &&
    !scope.cleanup?.length && !scope.pending?.length && !scope.refs?.size &&
    activation?.effects.length === effectsBefore;
}

function freshElementRoot(value) {
  return value?.nodeType === Node.ELEMENT_NODE && !value.parentNode;
}

// A keyed row. It is also the source its record is read from: the row
// function gets read(), and a kept row whose record changes is written with
// setRecord().
// A keyed row is also its own scope, so a row costs one object. It starts
// with the scope fields every row uses; the rest (controller, lifetime,
// children, refs, cleanup, pending, mounted) read as absent until a row needs
// one. Its list disposes it; its owner does not list it among its children.
class Row {
  constructor(record, owner) {
    this.parent = owner;
    this.roots = NO_ROOTS;
    this.owned = null;
    this.disposed = false;
    this.row = this;
    this.first = null;
    this.last = null;
    this.key = undefined;
    // The keyed update that last saw this row, and its place among the kept
    // rows of that update's middle.
    this.pass = 0;
    this.position = 0;
    // Something from outside the row has attached to its nodes.
    this.foreign = false;
    this.value = record;
    this.version = 0;
    this.sinks = null;
    this.mark = 0;
  }
}

function setRecord(row, record) {
  if (Object.is(row.value, record)) return;
  row.value = record;
  changed(row);
}

function prepareRow(record, renderRow, owner) {
  const row = new Row(record, owner);
  const scope = row;
  const read = () => {
    observe(row);
    return row.value;
  };
  let fragment;
  const previous = preparingRow, previousText = preparingText;
  const previousScope = activeScope;
  const effectsBefore = activation?.effects.length;
  preparingRow = scope;
  preparingText = null;
  try {
    activeScope = scope;
    let value;
    try {
      value = renderRow(read);
    } finally {
      activeScope = previousScope;
    }
    // One element built by the row bounds it without range markers.
    if (passiveTextRoot(value, scope, effectsBefore) || freshElementRoot(value)) {
      scope.roots = [value];
      addRootOwner(value, scope);
      row.first = row.last = value;
      return row;
    }
    const first = document.createComment("row");
    const last = document.createComment("/row");
    // A row of several nodes is walked when it goes.
    row.foreign = true;
    rangeEnds.set(first, last);
    fragment = document.createDocumentFragment();
    fragment.append(first);
    withContext(scope, position, () => append(fragment, value));
    fragment.append(last);
    scope.roots = [first, last];
    markOwned(first);
    first[scopesKey] = scope;
    row.first = first;
    row.last = last;
    return row;
  } catch (error) {
    disposeScope(scope, []);
    if (fragment) disposeNodes([...fragment.childNodes], []);
    throw error;
  } finally {
    preparingRow = previous;
    preparingText = previousText;
  }
}

// A row's scope and node owners are released; its nodes stay where they are.
function releaseRow(row, errors) {
  disposeScope(row, errors);
  if (!rowNeedsWalk(row)) return;
  if (row.first === row.last) {
    disposeNodes([row.first], errors);
    return;
  }
  const nodes = [];
  for (let node = row.first; node;) {
    nodes.push(node);
    if (node === row.last) break;
    node = node.nextSibling;
  }
  disposeNodes(nodes, errors);
}

// Every node between two boundaries, removed in one operation. When the
// parent holds little else, such as the boundaries of enclosing ranges, the
// parent is emptied and those few nodes put back, which is the fastest way.
function removeBetween(first, last) {
  const parent = first.parentNode;
  if (first.nextSibling === last) return;
  const before = [], after = [];
  let few = true;
  for (let node = parent.firstChild; node !== first; node = node.nextSibling) {
    if (before.push(node) > 8) { few = false; break; }
  }
  if (few) {
    for (let node = last.nextSibling; node; node = node.nextSibling) {
      if (after.push(node) > 8) { few = false; break; }
    }
  }
  if (few) {
    parent.textContent = "";
    parent.append(...before, first, last, ...after);
    return;
  }
  const range = document.createRange();
  range.setStartAfter(first);
  range.setEndBefore(last);
  range.deleteContents();
}

function removeRow(row, errors) {
  disposeScope(row, errors);
  if (row.first === row.last) {
    if (rowNeedsWalk(row)) disposeNodes([row.first], errors);
    row.first.remove();
    return;
  }
  clearRange(row.first, row.last, errors);
  row.first.remove();
  row.last.remove();
}

// New rows from..to-1 go in, in order, before a node. Each goes straight to
// its place: through a fragment every node would be moved twice. They are
// activated together once all are in.
function insertRows(rows, from, to, before) {
  const parent = before.parentNode;
  const inserted = waitingScopes ? [] : null;
  for (let i = from; i < to; i++) {
    const row = rows[i];
    for (let node = row.first; node;) {
      const following = node.nextSibling;
      parent.insertBefore(node, before);
      if (inserted) inserted.push(node);
      if (node === row.last) break;
      node = following;
    }
  }
  if (inserted && before.isConnected) activate(inserted);
}

function placeRow(row, before, added) {
  if (row.last.nextSibling === before) return;
  const parent = before.parentNode;
  const inserted = added && waitingScopes ? [] : null;
  for (let node = row.first; node;) {
    const next = node.nextSibling;
    if (inserted) inserted.push(node);
    if (!added && parent.moveBefore) parent.moveBefore(node, before);
    else parent.insertBefore(node, before);
    if (node === row.last) break;
    node = next;
  }
  if (inserted && before.isConnected) activate(inserted);
}

// positions[i] is the previous index of the row requested at i, or -1 for a
// new row. Mark a longest increasing subsequence: those rows keep their place.
function stableRows(positions) {
  const count = positions.length;
  const settled = new Uint8Array(count);
  let ordered = true, highest = -1;
  for (let i = 0; i < count && ordered; i++) {
    if (positions[i] < 0) continue;
    ordered = positions[i] > highest;
    highest = positions[i];
  }
  if (ordered) {
    for (let i = 0; i < count; i++) settled[i] = positions[i] >= 0 ? 1 : 0;
    return settled;
  }
  const tails = [], link = new Int32Array(count);
  for (let i = 0; i < count; i++) {
    const value = positions[i];
    if (value < 0) continue;
    let low = 0, high = tails.length;
    while (low < high) {
      const middle = (low + high) >> 1;
      if (positions[tails[middle]] < value) low = middle + 1;
      else high = middle;
    }
    link[i] = low ? tails[low - 1] : -1;
    tails[low] = i;
  }
  for (let i = tails.length ? tails[tails.length - 1] : -1; i >= 0; i = link[i]) settled[i] = 1;
  return settled;
}

// Bumped by each keyed update, to mark the rows it has seen.
let keyedPass = 0;
// The row of a new key while its update is checked.
const PENDING_ROW = Object.freeze({pass: 0});

function appendKeyed(parent, descriptor) {
  const first = document.createComment("keyed");
  const last = document.createComment("/keyed");
  rangeEnds.set(first, last);
  put(parent, first, last);
  const owner = scopeHere();
  // Key to row, and the rows in order. Both persist between updates: an
  // update changes only what it adds, removes or moves.
  const rows = new Map();
  let order = [];
  const configuration = signal(descriptor);
  own(
    () => {
      const errors = [];
      for (const row of order) removeRow(row, errors);
      rows.clear();
      order = [];
      if (errors.length) throw new AggregateError(errors, "Keyed row cleanup failed.");
    },
    owner,
    first,
  );
  track(() => {
    const { items, keyOf, renderRow } = configuration();
    const source = typeof items === "function" ? items() : items;
    const records = Array.isArray(source) ? source : Array.from(source);
    const count = records.length;
    const keys = new Array(count);
    for (let i = 0; i < count; i++) {
      const key = keyOf(records[i]);
      if (typeof key !== "string" && !Number.isFinite(key)) {
        throw new TypeError("A row key must be a string or finite number.");
      }
      keys[i] = key;
    }
    untrack(() => reconcileKeyed(records, keys, renderRow));
  }, first);
  return configuration;

  function reconcileKeyed(records, keys, renderRow) {
    const old = order, count = keys.length;
    // Rows that stay at the start or the end, and pairs swapped across the
    // ends, need no lookup. Their keys equal distinct old keys, so they are
    // distinct; only the middle is checked for duplicates.
    let start = 0, oldEnd = old.length - 1, newEnd = count - 1, swaps = null;
    while (start <= oldEnd && start <= newEnd) {
      if (old[start].key === keys[start]) start++;
      else if (old[oldEnd].key === keys[newEnd]) {
        oldEnd--;
        newEnd--;
      } else if (start < oldEnd && old[start].key === keys[newEnd] && old[oldEnd].key === keys[start]) {
        (swaps ||= []).push(start, oldEnd, newEnd);
        start++;
        oldEnd--;
        newEnd--;
      } else break;
    }
    const pass = ++keyedPass;
    for (let i = start; i <= oldEnd; i++) old[i].pass = pass;
    // Validate the middle before anything changes. A new key is entered as
    // pending, so a second copy of it is found, and taken out again if the
    // update is refused.
    let fresh = 0;
    for (let i = start; i <= newEnd; i++) {
      const key = keys[i];
      const row = rows.get(key);
      if (row === undefined) {
        rows.set(key, PENDING_ROW);
        fresh++;
      } else if (row.pass === pass) {
        row.pass = -pass;
      } else {
        // A row outside the old middle is already placed at the ends, and
        // one seen twice is asked for twice.
        for (let j = start; j < i; j++) if (rows.get(keys[j]) === PENDING_ROW) rows.delete(keys[j]);
        throw new Error(`Duplicate row key: ${key}`);
      }
    }

    const middle = newEnd - start + 1;
    const placed = new Array(middle);
    const errors = [];
    if (fresh) {
      const previousInDocument = rowsInDocument;
      rowsInDocument = first.isConnected && first.getRootNode() === document;
      try {
        for (let i = start; i <= newEnd; i++) {
          if (fresh !== middle && rows.get(keys[i]) !== PENDING_ROW) continue;
          const row = prepareRow(records[i], renderRow, owner);
          row.key = keys[i];
          placed[i - start] = row;
        }
      } catch (error) {
        for (let i = start; i <= newEnd; i++) if (rows.get(keys[i]) === PENDING_ROW) rows.delete(keys[i]);
        for (const row of placed) if (row) removeRow(row, errors);
        throw error;
      } finally {
        rowsInDocument = previousInDocument;
      }
    }

    const focused = document.activeElement;
    const selection = focused?.selectionStart != null
      ? [focused.selectionStart, focused.selectionEnd, focused.selectionDirection]
      : null;
    batch(() => {
      // Rows of the old middle that the new one does not ask for go.
      const keptInMiddle = middle - fresh;
      if (keptInMiddle === 0 && start === 0 && oldEnd === old.length - 1 && old.length > 0) {
        // No row stays: release them all and take their nodes out at once.
        for (const row of old) releaseRow(row, errors);
        removeBetween(first, last);
        rows.clear();
      } else {
        for (let i = start; i <= oldEnd; i++) {
          const row = old[i];
          if (row.pass === pass) {
            removeRow(row, errors);
            rows.delete(row.key);
          }
        }
      }
      for (const row of placed) if (row) rows.set(row.key, row);
      if (keptInMiddle > 0) {
        for (let j = 0; j < middle; j++) if (!placed[j]) placed[j] = rows.get(keys[start + j]);
      }

      const next = new Array(count);
      for (let i = 0; i < start; i++) next[i] = old[i];
      for (let j = 0; j < middle; j++) next[start + j] = placed[j];
      for (let i = newEnd + 1, o = oldEnd + 1; i < count; i++, o++) next[i] = old[o];
      if (swaps) {
        for (let s = 0; s < swaps.length; s += 3) {
          next[swaps[s]] = old[swaps[s + 1]];
          next[swaps[s + 2]] = old[swaps[s]];
        }
      }

      if (swaps) {
        for (let s = 0; s < swaps.length; s += 3) {
          const a = old[swaps[s]], b = old[swaps[s + 1]];
          // b takes a's place and a takes b's.
          const afterB = b.last.nextSibling;
          placeRow(b, a.first, false);
          if (afterB !== a.first) placeRow(a, afterB, false);
        }
      }

      // The middle: kept rows already in order stay; the others move, and
      // consecutive new rows go in together.
      if (middle > 0 && keptInMiddle === 0) {
        insertRows(placed, 0, middle, newEnd + 1 < count ? next[newEnd + 1].first : last);
      } else if (middle > 0) {
        for (let i = start, k = 0; i <= oldEnd; i++) if (old[i].pass === -pass) old[i].position = k++;
        const positions = new Int32Array(middle);
        for (let j = 0; j < middle; j++) positions[j] = placed[j].pass === -pass ? placed[j].position : -1;
        const settled = stableRows(positions);
        let before = newEnd + 1 < count ? next[newEnd + 1].first : last;
        let runStart = -1;
        for (let j = middle - 1; j >= 0; j--) {
          const row = placed[j];
          if (positions[j] < 0) {
            if (runStart < 0) runStart = j;
            if (j === 0 || positions[j - 1] >= 0) {
              if (runStart === j) placeRow(row, before, true);
              else insertRows(placed, j, runStart + 1, before);
              runStart = -1;
              before = row.first;
            }
            continue;
          }
          if (!settled[j]) placeRow(row, before, false);
          before = row.first;
        }
      }

      for (let i = 0; i < count; i++) setRecord(next[i], records[i]);
      order = next;
    });
    if (focused?.isConnected) {
      if (document.activeElement !== focused) focused.focus({ preventScroll: true });
      if (
        selection && (focused.selectionStart !== selection[0] ||
          focused.selectionEnd !== selection[1] || focused.selectionDirection !== selection[2])
      ) {
        focused.setSelectionRange(...selection);
      }
    }
    if (errors.length) throw new AggregateError(errors, "Keyed row cleanup failed.");
  }
}

function rootsOf(node) {
  if (!(node instanceof DocumentFragment)) return [node];
  const roots = [];
  for (let root = node.firstChild; root; root = root.nextSibling) {
    roots.push(root);
    const end = rangeEnds.get(root);
    if (end) {
      roots.push(end);
      root = end;
    }
  }
  return roots;
}

function namespaceFor(tag, parent) {
  let space = parent?.namespaceURI || html;
  const name = parent?.localName;
  if (space === svg && ["foreignObject", "desc", "title"].includes(name)) space = html;
  if (space === math) {
    if (["mi", "mo", "mn", "ms", "mtext"].includes(name) && !["mglyph", "malignmark"].includes(tag)) {
      space = html;
    }
    if (
      name === "annotation-xml" &&
      (tag === "svg" || /^(text\/html|application\/xhtml\+xml)$/i.test(parent.getAttribute("encoding")))
    ) space = html;
  }
  if (space === html && tag === "svg") return svg;
  if (space === html && tag === "math") return math;
  return space;
}

const attributeSpaces = {
  xlink: "http://www.w3.org/1999/xlink",
  xml: "http://www.w3.org/XML/1998/namespace",
  xmlns: "http://www.w3.org/2000/xmlns/",
};
const liveProperties = new Set(["value", "checked", "selected", "muted"]);
const enumerated = new Set([
  "contenteditable",
  "draggable",
  "spellcheck",
  "translate",
  "autocapitalize",
  "enterkeyhint",
  "inputmode",
  "popover",
]);

function setStyle(node, current, previous) {
  const set = (name, value) => {
    if (name.startsWith("--") || name.includes("-")) node.style.setProperty(name, value ?? "");
    else node.style[name] = value ?? "";
  };
  if (typeof current === "string") {
    node.style.cssText = current;
    return;
  }
  if (typeof previous === "string") node.style.cssText = "";
  else if (previous) {
    for (const name of Object.keys(previous)) {
      if (!current || !Object.hasOwn(current, name)) set(name, "");
    }
  }
  if (current) { for (const [name, value] of Object.entries(current)) set(name, value); }
}

function attributeText(value, stringValue) {
  if (value == null || (value === false && !stringValue)) return null;
  return value === true && !stringValue ? "" : String(value);
}

const trustedType = Symbol("trusted");
const urlAttributes = new Set(["href", "src", "action", "formaction", "xlink:href"]);

// Opt in to a value the runtime otherwise refuses: a javascript: URL in a
// navigation attribute, or markup for an iframe's srcdoc. The caller vouches
// that the value does not come from another user or an unchecked server field.
export function trusted(value) {
  return Object.freeze({ type: trustedType, value });
}

// The URL parser removes tabs and newlines and ignores leading control
// characters and spaces before it reads the scheme.
function normalizedURL(text) {
  return text.replace(/[\t\n\r]/g, "").replace(/^[\u0000- ]+/, "");
}

function scriptURL(text) {
  return /^javascript:/i.test(normalizedURL(text));
}

// Exported for compiled code that writes attributes without the runtime.
export function checkedAttribute(name, value, tag = "") {
  if (value?.type === trustedType) return value.value;
  const key = name.toLowerCase();
  if ((key === "action" || key === "formaction") && typeof value === "function") {
    const url = formAction(value);
    if (url) return url;
  }
  // Anything but an absent or boolean value is written as its string.
  if (key === "srcdoc" && value != null && typeof value !== "boolean") {
    throw new TypeError("srcdoc is markup. Pass trusted(markup) if its source is trusted.");
  }
  if (urlAttributes.has(key) && value != null && typeof value !== "boolean") {
    const text = String(value);
    if (scriptURL(text)) {
      throw new TypeError(`Refusing a javascript: URL in ${name}. Use an event handler, or trusted(url).`);
    }
    const normalized = normalizedURL(text);
    if (/^vbscript:/i.test(normalized)) {
      throw new TypeError(`Refusing a vbscript: URL in ${name}. Use trusted(url) if its source is trusted.`);
    }
    const documentSource = key === "href" || key === "action" || key === "formaction" ||
      key === "xlink:href" || (key === "src" && ["iframe", "embed", "object"].includes(tag.toLowerCase()));
    if (documentSource && /^data:/i.test(normalized)) {
      throw new TypeError(`Refusing a data: URL in ${name}. Use trusted(url) if its source is trusted.`);
    }
  }
  return value;
}

// A name that takes a string as it is: no URL or markup check, no live
// property, no namespace and no rename.
const plainNames = new Map();

function plainAttribute(name) {
  let plain = plainNames.get(name);
  if (plain === undefined) {
    const key = name.toLowerCase();
    plain = name !== "style" && name !== "className" && name !== "htmlFor" && key !== "srcdoc" &&
      !urlAttributes.has(key) && !liveProperties.has(name) && !name.includes(":") && name !== "xmlns";
    if (plainNames.size < 1024) plainNames.set(name, plain);
  }
  return plain;
}

function writeAttribute(node, name, value, previous) {
  if (typeof value === "string" && plainAttribute(name)) {
    node.setAttribute(name, value);
    return;
  }
  if (name === "style") {
    setStyle(node, value, previous);
    return;
  }
  if (name === "className") name = "class";
  if (name === "htmlFor") name = "for";
  if (name === "action" && node.localName === "form" && typeof value === "function" && formAction(value)) {
    node.setAttribute("method", "post");
    node.setAttribute("data-saba-form", value.actionName ?? "");
  }
  value = checkedAttribute(name, value, node.localName);
  if (node.namespaceURI === html && liveProperties.has(name) && name in node) {
    const desired = name === "value" ? String(value ?? "") : Boolean(value);
    if (node[name] !== desired) node[name] = desired;
    return;
  }
  const prefix = name.includes(":") || name === "xmlns" ? name.split(":")[0] : "";
  const namespace = node.namespaceURI !== html && Object.hasOwn(attributeSpaces, prefix) &&
    attributeSpaces[prefix];
  const stringValue = name.startsWith("aria-") || name.startsWith("data-") ||
    enumerated.has(name.toLowerCase()) || node.namespaceURI !== html;
  const text = attributeText(value, stringValue);
  if (text === null) {
    if (namespace) node.removeAttributeNS(namespace, name.split(":").pop());
    else node.removeAttribute(name);
  } else {
    if (namespace) node.setAttributeNS(namespace, name, text);
    else node.setAttribute(name, text);
  }
}

function attachAttribute(node, name, value, claimed) {
  if (value?.type === bindingType) {
    const slotWrite = claimed && scopeHere()?.slotBinding;
    if (slotWrite) {
      // Only passive HTML attributes reach this path. Coercion may execute
      // user code, read signals or throw, so finish it in the subscription.
      const stringValue = name.startsWith("aria-") || name.startsWith("data-");
      track(() => {
        const text = attributeText(value.read(), stringValue);
        slotWrite(() => {
          if (text === null) node.removeAttribute(name);
          else node.setAttribute(name, text);
        });
      }, node);
      return;
    }
    bindAttribute(node, name, value.read, claimed ? activation : null);
  } else if (claimed) afterSetup("writes", () => writeAttribute(node, name, value));
  else writeAttribute(node, name, value);
}

function bindAttribute(node, name, read, transaction) {
  runFirst(new AttributeBinding(node, name, read, transaction));
}

// An attribute that follows read(). One object per binding: its evaluation
// and write are methods.
class AttributeBinding extends Computation {
  constructor(node, name, read, transaction) {
    super(read, true, scopeHere(), node);
    this.element = node;
    this.name = name;
    this.transaction = transaction;
    this.previous = undefined;
  }

  run() {
    const read = this.callback;
    const next = read();
    const transaction = this.transaction;
    if (!transaction || transaction.committed) this.write(next);
    else stageWrite(transaction, this.owner, () => this.write(next));
  }

  write(next) {
    writeAttribute(this.element, this.name, next, this.previous);
    this.previous = this.name === "style" && next && typeof next === "object" ? { ...next } : next;
  }
}

// JSX event props use onClick/onPointerDown; DOM listeners use click/pointerdown.
const eventNames = new Map();

function domEventName(eventProp) {
  let name = eventNames.get(eventProp);
  if (name === undefined) {
    name = eventProp.slice(2).toLowerCase();
    if (eventNames.size < 256) eventNames.set(eventProp, name);
  }
  return name;
}

export function jsx(tag, properties, ...children) {
  if (describingSlot) return {properties, children};
  const props = properties || {};
  const reference = props.ref;
  if (reference != null && !references.has(reference)) {
    throw new TypeError("ref must be an object created by ref(name).");
  }
  if (typeof tag === "function") {
    const scope = createScope(scopeHere());
    try {
      const input = { children };
      copyProps(input, props, true);
      const node = withContext(scope, position, () => untrack(() => tag(input)));
      if (!(node instanceof Node)) {
        throw new TypeError("Components must synchronously return a DOM node.");
      }
      if (node instanceof DocumentFragment && !node.childNodes.length) {
        node.append(document.createComment(""));
      }
      scope.roots = rootsOf(node);
      for (const root of scope.roots) addRootOwner(root, scope);
      captureRef(reference, node);
      return node;
    } catch (error) {
      disposeScope(scope, []);
      throw error;
    }
  }
  const space = namespaceFor(tag, position);
  const node = tag === Fragment
    ? document.createDocumentFragment()
    : space === html
    ? document.createElement(tag)
    : document.createElementNS(space, tag);
  stampRow(node);
  try {
    const inputs = elementAttributes(node, props, false);
    withContext(activeScope, tag === Fragment ? position : node, () => {
      for (const value of children) append(node, value);
    });
    for (const [name, value] of inputs) attachAttribute(node, name, value);
    captureRef(reference, node);
    return node;
  } catch (error) {
    disposeNodes([node], []);
    throw error;
  }
}

// A compiler-recognized row has a single intrinsic return. Capturing its
// ordinary descriptors preserves each original getter and JS coercion when
// an untrusted record is bound to an already-mounted physical slot.
export function prepareSlotBindings(element, text, renderRow, record, write) {
  const previous = describingSlot;
  let row;
  try {
    describingSlot = true;
    row = renderRow(() => record);
  } finally { describingSlot = previous; }
  const scope = createScope(null);
  let pending = [];
  scope.slotBinding = callback => {
    if (pending) pending.push(callback);
    else write(callback);
  };
  const saved = activation;
  const transaction = newTransaction();
  activation = transaction;
  try {
    withContext(scope, element, () => untrack(() => {
      templateElement(element, row.properties || {});
      appendText(element, row.children[0].read, text);
    }));
  } catch (error) {
    disposeScope(scope, []);
    throw error;
  } finally { activation = saved; }
  return {
    commit() {
      scope.roots = [element];
      addRootOwner(element, scope);
      for (let n = 0; n < transaction.writes.length; n++) transaction.writes[n]();
      transaction.committed = true;
      const prepared = pending;
      pending = null;
      for (const callback of prepared) write(callback);
    },
    activate() {
      for (const callback of transaction.listeners) callback();
      for (const callback of transaction.ready) callback();
      start(scope);
      for (const callback of transaction.effects) callback();
    },
    dispose(errors) { disposeScope(scope, errors); },
  };
}

export function ownSlotWindow(host, dispose) {
  markRowsAround(host);
  return own(dispose, scopeHere(), host);
}

export function releaseSlotNodes(nodes, errors) {
  disposeNodes(nodes, errors);
}

function elementAttributes(node, props, claimed) {
  const inputs = [];
  for (const name of Object.keys(props)) {
    if (name === "children" || name === "ref") continue;
    if (name === "innerHTML" || name === "outerHTML" || name === "textContent") {
      throw new TypeError(`Use JSX children instead of ${name}.`);
    }
    // HTML attribute names are case-insensitive, so ONCLICK="…" set as an
    // attribute would install an inline handler. Every spelling is an event.
    if (name.length > 2 && /^on/i.test(name)) {
      attachListener(node, name, props[name], claimed);
      continue;
    }
    const descriptor = Object.getOwnPropertyDescriptor(props, name);
    const value = descriptor.get ? binding(() => props[name]) : descriptor.value;
    if (liveProperties.has(name)) inputs.push([name, value]);
    else attachAttribute(node, name, value, claimed);
  }
  return inputs;
}

function attachListener(node, name, listener, claimed) {
  if (listener == null) return;
  if (typeof listener !== "function") {
    throw new TypeError(`${name} must be an event handler function.`);
  }
  const event = domEventName(name);
  const owner = scopeHere();
  // A handler that writes several signals updates the page once, after
  // it returns. It still reads its own writes: values change at once.
  // Once its scope is disposed the handler does nothing, so it needs no
  // removal of its own; a node built outside any scope removes it.
  //
  // The listener and its scope are kept on the node, read by one native
  // listener per event type, so no function is made per element. A second
  // handler of the same type on one node gets its own function.
  const key = eventKey(event);
  if (node[key.listener] === undefined && node[key.pending] === undefined) {
    node[key.owner] = owner;
    // A keyed row of a list in the document registers nothing yet: the
    // first event of this type that passes the document adds the listener
    // to the nodes on its path, before the event reaches them. The DOM reads
    // a node's listeners when the event arrives there, so the handler runs
    // in its native place. Most rows never see most events.
    if (!claimed && owner && preparingRow !== null && rowsInDocument) {
      node[key.pending] = listener;
      if (!key.installing) {
        key.installing = true;
        document.addEventListener(event, key.install, true);
      }
      return;
    }
    node[key.listener] = listener;
    if (claimed) afterSetup("listeners", () => listen(node, event, key.handler, owner, key));
    else listen(node, event, key.handler, owner, key);
    return;
  }
  const handler = owner
    ? function (event) {
      if (owner.disposed) return;
      return batch(() => listener.call(this, event));
    }
    : function (event) {
      return batch(() => listener.call(this, event));
    };
  if (claimed) {
    afterSetup("listeners", () => listen(node, event, handler, owner));
  } else listen(node, event, handler, owner);
}

function listen(node, event, handler, owner, key) {
  node.addEventListener(event, handler);
  if (!owner) {
    own(() => {
      node.removeEventListener(event, handler);
      if (key) node[key.listener] = node[key.owner] = undefined;
    }, owner, node);
  }
}

const eventKeys = new Map();

function eventKey(type) {
  let key = eventKeys.get(type);
  if (!key) {
    const listener = Symbol(`saba.on.${type}`), owner = Symbol(`saba.scope.${type}`);
    const pending = Symbol(`saba.pending.${type}`);
    key = {
      listener,
      owner,
      pending,
      installing: false,
      install(event) {
        for (let node = event.target; node; node = node.parentNode) {
          const waiting = node[pending];
          if (waiting === undefined) continue;
          node[pending] = undefined;
          node[listener] = waiting;
          node.addEventListener(type, key.handler);
        }
      },
      handler(event) {
        const scope = this[owner];
        if (scope?.disposed) return;
        const run = this[listener];
        return batch(() => run.call(this, event));
      },
    };
    eventKeys.set(type, key);
  }
  return key;
}

// The template entry preflights all markers before invoking these bridges.
export function templateElement(element, props = {}) {
  markRowsAround(element);
  const inputs = elementAttributes(element, props, true);
  for (const [name, value] of inputs) attachAttribute(element, name, value, true);
  captureRef(props.ref, element);
  return element;
}

export function templateRange(start, end, value) {
  const read = value?.type === bindingType ? value.read : () => value;
  markRowsAround(start);
  withContext(activeScope, start.parentNode, () => appendRange(start.parentNode, read, start, end));
}

export function templateRoot(host, setup, ready) {
  markRowsAround(host);
  const scope = createScope(scopeHere());
  scope.roots = [host];
  addRootOwner(host, scope);
  const parent = activation;
  const transaction = parent || newTransaction();
  activation = transaction;
  try {
    withContext(scope, host, () => untrack(setup));
    if (ready) afterSetup("ready", ready);
    if (!parent) {
      batch(() => {
        // A write can itself stage another (a getter that writes a signal).
        for (let n = 0; n < transaction.writes.length; n++) transaction.writes[n]();
        transaction.committed = true;
        for (const listen of transaction.listeners) listen();
        for (const enable of transaction.ready) enable();
      });
    }
  } catch (error) {
    disposeScope(scope, []);
    throw error;
  } finally {
    activation = parent;
  }
  if (!parent) {
    activate([host]);
    for (const startEffect of transaction.effects) {
      try {
        startEffect();
      } catch (error) {
        reportError(error);
      }
    }
  }
  return () => {
    const errors = [];
    disposeScope(scope, errors);
    if (errors.length) throw new AggregateError(errors, "Template cleanup failed.");
  };
}

function currentScope() {
  const scope = scopeHere();
  if (!scope) {
    throw new Error(
      "Component lifetimes must be declared while a component is constructed.",
    );
  }

  return scope;
}

// A scope's collections are created on first use: most scopes, such as a
// keyed row's, never hold refs, cleanups or pending work.
const NO_ROOTS = [];

function createScope(parent) {
  const scope = {
    parent,
    controller: null,
    lifetime: null,
    roots: NO_ROOTS,
    children: null,
    refs: null,
    cleanup: null,
    owned: null,
    pending: null,
    mounted: false,
    disposed: false,
    // The keyed row this scope belongs to, or null.
    row: parent ? parent.row ?? null : null,
  };
  if (parent) (parent.children ||= new Set()).add(scope);
  return scope;
}

function scopeLifetime(scope) {
  if (scope.lifetime) return scope.lifetime;
  const controller = new AbortController();
  scope.controller = controller;
  if (scope.disposed) controller.abort();
  scope.lifetime = Object.freeze({
    abort: controller.signal,
    get root() {
      return scope.roots[0] || null;
    },
    run: (callback) => schedule(scope, callback),
  });

  return scope.lifetime;
}

// Every declaration belongs to one component instance, including repeated fields.
export function ref(name) {
  const scope = currentScope();

  if (typeof name !== "string" || !/^[A-Za-z_$][\w$]*$/.test(name)) {
    throw new TypeError("ref requires a nonempty identifier name.");
  }

  if (scope.refs?.has(name)) {
    throw new Error(`Duplicate component reference: ${name}`);
  }

  const state = { owner: scope, node: null };

  const reference = Object.freeze({
    name,
    get current() {
      return state.node;
    },
  });

  references.set(reference, state);
  (scope.refs ||= new Map()).set(name, state);

  return reference;
}

export function uiRefs(...names) {
  currentScope();
  return Object.freeze(
    Object.fromEntries(names.map((name) => [name, ref(name)])),
  );
}

function captureRef(reference, node) {
  if (reference == null) return;

  const state = references.get(reference);

  if (!(node instanceof Element)) {
    throw new TypeError("A ref must identify one DOM element.");
  }

  if (state.owner.disposed) {
    throw new Error("Cannot bind a disposed component reference.");
  }

  if (state.node) {
    throw new Error(`Reference is already bound: ${reference.name}`);
  }

  state.node = node;
  markOwned(node);
  // A ref owned outside the row it is bound in.
  const row = contextRow();
  if (row === UNKNOWN_ROW) everyRowForeign = true;
  else if (row !== null && state.owner.row !== row) row.foreign = true;
  markRowsAround(node);
  if (!nodeRefs.has(node)) {
    nodeRefs.set(node, new Set());
  }

  nodeRefs.get(node).add(state);
  if (slotWatching) slotOwnerWatches.get(node)?.();
}

export function lifetime() {
  return scopeLifetime(currentScope());
}

// Startup is registered during construction and begins after DOM insertion.
export function run(callback) {
  schedule(currentScope(), callback);
}

function schedule(scope, callback) {
  if (typeof callback !== "function") {
    throw new TypeError("run requires a function.");
  }

  enqueue(scope, () => callback(scopeLifetime(scope)));
}

// A scope without root nodes (a binding's branch, one evaluation of an effect)
// starts with the nearest ancestor that has them.
function startAnchor(scope) {
  let anchor = scope;
  while (anchor && !anchor.roots.length) anchor = anchor.parent;
  return anchor;
}

// Scopes holding callbacks that wait for their nodes to be connected. While
// there are none, inserted nodes need no activation walk.
let waitingScopes = 0;

function enqueue(scope, callback) {
  if (scope.disposed) return;
  if (!scope.pending?.length) waitingScopes++;
  (scope.pending ||= []).push(callback);

  // Nodes already in the document start at once; others when inserted.
  const anchor = startAnchor(scope);
  if (anchor && (anchor.mounted || anchor.roots.some((node) => node.isConnected))) {
    queueMicrotask(() => start(anchor));
  }
}

function start(scope) {
  if (scope.disposed || !scope.roots.some((node) => node.isConnected)) return;

  startPending(scope, scope.roots[0]?.parentNode);
}

function startPending(scope, parent) {
  scope.mounted = true;

  if (scope.pending?.length) waitingScopes--;
  if (scope.pending) for (const callback of scope.pending.splice(0)) {
    Promise.resolve()
      .then(() => {
        if (!scope.disposed) {
          return withContext(scope, parent, () => untrack(callback));
        }
      })
      .then((cleanup) => {
        if (typeof cleanup !== "function") return;
        if (scope.disposed) cleanup();
        else (scope.cleanup ||= []).push(cleanup);
      })
      .catch((error) => {
        if (!scope.disposed) reportError(error);
      });
  }

  if (scope.children) for (const child of scope.children) {
    if (!child.disposed && !child.roots.length) startPending(child, parent);
  }
}

function activate(nodes) {
  if (waitingScopes === 0) return;
  for (const node of nodes) activateNode(node);
}

// Starting a scope only queues microtasks, so the tree cannot change during
// the walk; the next sibling is still read before descending.
function activateNode(node) {
  const scopes = node[scopesKey];
  if (scopes instanceof Set) for (const scope of scopes) start(scope);
  else if (scopes !== undefined) start(scopes);
  // Connection can attach new work. Inspect the live child after starting
  // the element, including component scopes rooted on a Text node.
  const child = node.firstChild;
  if (!child) return;
  if (child.nodeType === Node.TEXT_NODE && !child.nextSibling && child[scopesKey] === undefined) return;
  for (let next = child; next;) {
    const current = next;
    next = current.nextSibling;
    activateNode(current);
  }
}

function clearRef(state) {
  if (!state.node) return;

  nodeRefs.get(state.node)?.delete(state);

  state.node = null;
}

function disposeScope(scope, errors) {
  if (scope.disposed) return;
  // An abort listener may write signals. Flush them after every descendant
  // has been revoked so queued work cannot reach its former DOM.
  if (batchDepth > 0) disposeScopeTree(scope, errors);
  else batch(() => disposeScopeTree(scope, errors));
}

function disposeScopeTree(scope, errors) {
  if (scope.disposed) return;
  scope.disposed = true;
  scope.controller?.abort();
  if (scope.pending?.length) {
    waitingScopes--;
    scope.pending.length = 0;
  }

  if (scope.children) for (const child of [...scope.children]) disposeScopeTree(child, errors);

  // Taken whole, so stopping an item does not change the list being walked.
  // Work added while stopping is taken in the next round.
  while (scope.owned) {
    const owned = scope.owned;
    scope.owned = null;
    if (Array.isArray(owned) || owned instanceof Set) {
      for (const item of owned) {
        try { stopOwned(item); } catch (error) { errors.push(error); }
      }
    } else {
      try { stopOwned(owned); } catch (error) { errors.push(error); }
    }
  }

  if (scope.cleanup) for (const callback of scope.cleanup.splice(0).reverse()) {
    try {
      callback();
    } catch (error) {
      errors.push(error);
    }
  }

  if (scope.refs) for (const state of scope.refs.values()) clearRef(state);

  for (const root of scope.roots) removeNodeScope(root, scope);

  scope.parent?.children?.delete(scope);
  scope.parent = null;
  scope.roots = NO_ROOTS;
  scope.refs?.clear();
}

function disposeNodes(nodes, errors) {
  if (batchDepth > 0) {
    if (nodes.length === 1) disposeNodeTree(nodes[0], errors);
    else disposeNodeTrees(nodes, errors);
    return;
  }
  batch(() => disposeNodeTrees(nodes, errors));
}

function childrenToDispose(parent) {
  const children = [];
  for (let child = parent.firstChild; child; child = child.nextSibling) children.push(child);
  const emptyText = parent[emptyTextKey];
  if (emptyText) {
    parent[emptyTextKey] = undefined;
    if (!emptyText.parentNode) children.push(emptyText);
  }
  return children;
}

function disposeNodeTrees(nodes, errors) {
  for (const node of nodes) disposeNodeTree(node, errors);
}

function disposeNodeTree(node, errors) {
  const child = node.firstChild;
  if (node[ownedKey] !== undefined && node[emptyTextKey]) {
    // The snapshot includes an owned empty Text detached by normalize().
    disposeNodeTrees(childrenToDispose(node), errors);
  } else if (child && child.nextSibling) {
    // Snapshot siblings before a cleanup can move them.
    disposeNodeTrees(childrenToDispose(node), errors);
  } else if (child) {
    // A sole child has no siblings to lose.
    if (child.nodeType === Node.TEXT_NODE) disposeNodeOwners(child, errors);
    else disposeNodeTree(child, errors);
  }
  disposeNodeOwners(node, errors);
}

function disposeNodeOwners(node, errors) {
  if (node[ownedKey] === undefined) return;
  const scopes = node[scopesKey];
  if (scopes instanceof Set) {
    for (const scope of [...scopes]) disposeScopeTree(scope, errors);
  } else if (scopes !== undefined) disposeScopeTree(scopes, errors);

  const cleanups = node[cleanupsKey];
  if (cleanups instanceof Set) {
    for (const item of [...cleanups]) {
      try { stopOwned(item); } catch (error) { errors.push(error); }
    }
  } else if (cleanups !== undefined) {
    try { stopOwned(cleanups); } catch (error) { errors.push(error); }
  }

  const refs = nodeRefs.get(node);
  if (refs?.size) for (const state of [...refs]) clearRef(state);
}

function resolveElement(target) {
  const state = references.get(target);
  if (state) {
    if (!state.node) {
      const reason = state.owner.disposed ? "disposed" : "unbound";
      throw new Error(`Cannot use ${reason} ref: ${target.name}`);
    }

    return state.node;
  }

  if (!(target instanceof Element)) {
    throw new TypeError("Expected a DOM element or a ref(name) reference.");
  }
  return target;
}

// Replacing a region disposes its previous components and mounts its new ones.
export function update(target, content) {
  target = resolveElement(target);
  markRowsAround(target);
  const fragment = document.createDocumentFragment();
  withContext(activeScope, target, () => append(fragment, content));

  const errors = [];
  disposeNodes(childrenToDispose(target), errors);

  target.replaceChildren(fragment);
  activate([...target.childNodes]);

  if (errors.length) {
    throw new AggregateError(errors, "Component cleanup failed.");
  }
}

// Releases and removes every node between two siblings.
export function emptyBetween(start, end) {
  const errors = [];
  clearRange(start, end, errors);
  if (errors.length) throw new AggregateError(errors, "Component cleanup failed.");
}

export function show(element, visible = true) {
  resolveElement(element).hidden = !visible;
}

export function hide(element) {
  show(element, false);
}

export function onCleanup(callback) {
  if (typeof callback !== "function")
    throw new TypeError("Cleanup must be a function.");
  const scope = currentScope();
  (scope.cleanup ||= []).push(callback);
}

// Asks before a move in place takes the page away. The callback returns true
// to go on or false to stay, or a promise of either. A document that unloads
// (a closed tab, a reload, a link to another document) asks only beforeunload.
export function onLeave(callback) {
  if (typeof callback !== "function") throw new TypeError("onLeave requires a function.");
  const { leaving, building } = layoutPlace();
  if (building) throw new Error("onLeave belongs in a page: its layout stays when the page is left.");
  const entry = { callback };
  onCleanup(() => leaving.delete(entry));
  leaving.add(entry);
}

export function mount(parent, Component, properties = {}) {
  return mountBefore(resolveElement(parent), null, Component, properties);
}

// mount(), before a node of the parent, or at its end when next is null.
export function mountBefore(parent, next, Component, properties) {
  markRowsAround(parent);

  const content = document.createDocumentFragment();
  withContext(activeScope, parent, () => append(content, jsx(Component, properties)));

  const nodes = [...content.childNodes];

  if (next) next.before(content);
  else parent.append(content);
  activate(nodes);

  let disposed = false;

  return () => {
    if (disposed) return;

    disposed = true;
    const errors = [];
    disposeNodes(nodes, errors);

    for (const node of nodes) node.remove();

    if (errors.length) {
      throw new AggregateError(errors, "Component cleanup failed.");
    }
  };
}

export function defineStyle(id, css) {
  if (styles.has(id)) {
    if (styles.get(id) !== css) {
      throw new Error(`Conflicting component style: ${id}`);
    }

    return;
  }

  const style = document.createElement("style");
  style.dataset.component = id;
  style.textContent = css;
  document.head.append(style);
  styles.set(id, css);
}

// Optional persisted state may be missing, malformed, or inaccessible.
export function readSessionData(key) {
  try {
    return JSON.parse(sessionStorage.getItem(key));
  } catch {
    return null;
  }
}

// Writes are required for flows such as OAuth; failure must stop the operation.
export function writeSessionData(key, value) {
  try {
    sessionStorage.setItem(key, JSON.stringify(value));
  } catch {
    throw new Error(
      "We couldn’t save your progress in this browser. Allow site storage and try again.",
    );
  }
}

// Hash values come first; repeated values remain available through getAll().
export function queryParams(source = "all") {
  if (source === "search") return new URLSearchParams(location.search);
  if (source === "hash") return new URLSearchParams(location.hash.slice(1));

  if (source !== "all") throw new TypeError('Unknown URL parameter source.');
  return new URLSearchParams([
    ...queryParams("hash"),
    ...queryParams("search"),
  ]);
}


// Return the field error, or an empty string when the password is valid.
export function validatePassword(value, { newPassword = false } = {}) {
  if (newPassword && [...value].length < 12) {
    return "Use at least 12 characters for your password.";
  }
  if (new TextEncoder().encode(value).length > 1024) {
    return "Your password is too long. Use a shorter one.";
  }
  return "";
}

function validate(field) {
  if (field.disabled) return true;

  let message = "";

  if (field.validity.valueMissing) {
    message =
      field.type === "email"
        ? "Enter your email address."
        : "Complete this field.";
  } else if (field.validity.typeMismatch) {
    message = "Enter a valid email address.";
  } else if (
    field.dataset.newPassword !== undefined ||
    field.autocomplete?.includes("password")
  ) {
    message = validatePassword(field.value, {
      newPassword: field.dataset.newPassword !== undefined,
    });
  }

  field.setAttribute("aria-invalid", String(Boolean(message)));

  const error = field.form?.querySelector(
    `#${CSS.escape(`${field.id}-error`)}`,
  );

  if (error) {
    error.textContent = message;
    error.hidden = !message;
  }

  return !message;
}

export function validateInput(event) {
  validate(event.currentTarget);
}

export function revalidateInput(event) {
  const field = event.currentTarget;
  if (field.getAttribute("aria-invalid") === "true") validate(field);
}

export function validateForm(form) {
  form = resolveElement(form);
  const fields = [...form.querySelectorAll("input")].filter(
    (field) => field.type !== "hidden",
  );

  fields
    .filter((field) => field.type === "email")
    .forEach((field) => {
      field.value = field.value.trim();
    });

  const valid = fields.map(validate);
  if (valid.includes(false)) {
    fields[valid.indexOf(false)].focus();
    return false;
  }

  return true;
}

export function notice(
  message,
  kind = "success",
  target = document.querySelector("#form-status"),
) {
  if (!target) return;
  target = resolveElement(target);
  target.textContent = message;
  target.dataset.kind = kind;
  target.hidden = false;

  if (target.isConnected) {
    target.focus();
  } else {
    queueMicrotask(() => {
      if (target.isConnected) target.focus();
    });
  }
}

// AbortSignal.any is missing before Safari 17.4 and Firefox 124. The fallback
// follows the first source to abort and then drops its other listeners.
function anySignal(signals) {
  if (typeof AbortSignal.any === "function") return AbortSignal.any(signals);
  const controller = new AbortController();
  const follow = event => {
    for (const signal of signals) signal.removeEventListener("abort", follow);
    controller.abort(event.target.reason);
  };
  for (const signal of signals) {
    if (signal.aborted) {
      follow({ target: signal });
      break;
    }
    signal.addEventListener("abort", follow, { once: true });
  }
  return controller.signal;
}

// Each caller gets its own lifetime; nested modules inherit the page's notice.
export function pageActions(parent) {
  const scope = lifetime();

  const abort = parent?.abort
    ? anySignal([scope.abort, parent.abort])
    : scope.abort;

  const showNotice = (message, kind) => {
    if (abort.aborted) return;

    const root = scope.root;
    const target = root?.matches?.("#form-status")
      ? root
      : root?.querySelector?.("#form-status");

    if (target) {
      notice(message, kind, target);
    } else {
      parent?.notice?.(message, kind);
    }
  };

  const run = (callback) => {
    return scope.run(async () => {
      if (abort.aborted) return;
      try {
        return await callback({ abort });
      } catch (error) {
        showNotice(error.message, "error");
      }
    });
  };

  const action =
    (callback, errorMessage = (error) => error.message) =>
    async (event) => {
      const button = event.currentTarget;
      if (abort.aborted || button.disabled) return;
      button.disabled = true;
      try {
        await callback(event);
      } catch (error) {
        showNotice(errorMessage(error), "error");
      } finally {
        if (!abort.aborted) button.disabled = false;
      }
    };

  return { abort, notice: showNotice, run, action };
}
