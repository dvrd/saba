import { batch, lifetime, signal, untrack } from "./dom.js";

const closed = Object.freeze({status: "closed"});
const pending = Object.freeze({status: "pending"});
const suspended = Object.freeze({status: "suspended"});
const moreAvailable = Object.freeze({status: "available"});
const morePending = Object.freeze({status: "pending"});
const moreEnd = Object.freeze({status: "end"});
const REVISION_LIMIT = 1024;

// A state is busy while an answer it is waiting for has not arrived.
const busy = state => state.status === "pending" || state.status === "refreshing"
  || state.more?.status === "pending";

function snapshotKey(input) {
  if (!Array.isArray(input) || typeof input[0] !== "string" || !input[0].length) {
    throw new TypeError("A resource key must begin with an operation name.");
  }
  const key = [];
  for (let i = 0; i < input.length; i++) {
    const value = input[i];
    if (!Object.hasOwn(input, i) || (value !== null && typeof value !== "string"
      && typeof value !== "boolean" && !Number.isSafeInteger(value))) {
      throw new TypeError("Resource key parts must be strings, safe integers, booleans or null.");
    }
    key.push(value === 0 ? 0 : value);
  }
  return Object.freeze(key);
}

function report(error) {
  try {
    if (typeof reportError === "function") reportError(error);
    else console.error(error);
  } catch {
    // Reporting is best effort.
  }
}

// Create one partition for a verified session and tenant. The application owns
// its loader, collection membership and the lifetime of that verified identity.
//
// familyFor groups keys for invalidation. An application that supplies it also
// opts into family-wide revocation: a 403 or opaque 404 for one member retires
// every member. Without it a denied read retires only its own key.
//
// identity and verifyIdentity cover history restoration. A document restored
// from the back/forward cache shows no confirmed value until the current
// session has been checked against the one this partition was created for.
export function createReadPartition(load, {
  familyFor, revisionOf, onSessionLost, identity, verifyIdentity, onIdentityChanged,
  revisionLimit = REVISION_LIMIT,
} = {}) {
  const entries = new Map();
  const revisions = new Map();
  const paused = signal(false);
  const sharedFamilies = typeof familyFor === "function";
  const family = sharedFamilies ? familyFor : key => key[0];
  const page = typeof addEventListener === "function" && typeof removeEventListener === "function";
  let disposed = false, restoring;

  // Revocations, for previous values that a view keeps on screen. A previous
  // value is shown only while no read it came from has been denied since, and
  // only if it was captured after the floor (a reset that trusts nothing).
  const revocations = signal(0);
  const revokedAt = new Map();
  let trustFloor = 0;
  function distrust(scope) {
    const serial = untrack(revocations) + 1;
    if (scope === undefined || revokedAt.size >= revisionLimit) {
      revokedAt.clear();
      trustFloor = serial;
    } else {
      revokedAt.delete(scope);
      revokedAt.set(scope, serial);
    }
    revocations.set(serial);
  }
  const scopeOf = entry => sharedFamilies ? entry.family : entry.id;

  // Promises waiting for a state that is no longer busy. Checked after every
  // publication; held back while a view rearranges its reads.
  const waiters = new Set();
  let quiet = 0;
  function wake() {
    if (quiet || !waiters.size) return;
    for (const check of Array.from(waiters)) check();
  }
  function hush(callback) {
    quiet++;
    try {
      batch(callback);
    } catch (error) {
      report(error);
    } finally {
      quiet--;
      wake();
    }
  }
  function waitFor(state) {
    return new Promise(resolve => {
      const check = () => {
        try {
          const now = untrack(state);
          if (busy(now)) return;
          waiters.delete(check);
          resolve(now);
        } catch (error) {
          waiters.delete(check);
          report(error);
          resolve(Object.freeze({status: "error", error}));
        }
      };
      waiters.add(check);
      check();
    });
  }

  // A binding that throws while it renders a new state must not turn into an
  // unhandled rejection or stop the other entries from settling.
  function publish(entry, value) {
    if (!busy(value)) entry.settles++;
    try { entry.state.set(value); } catch (error) { report(error); }
    wake();
  }

  function cancel(entry) {
    const previous = entry.controller;
    entry.controller = null;
    previous?.abort();
  }

  function dispose() {
    if (disposed) return;
    disposed = true;
    if (page) {
      removeEventListener("pagehide", hide);
      removeEventListener("pageshow", show);
    }
    const retired = Array.from(entries.values());
    entries.clear();
    revisions.clear();
    try {
      batch(() => {
        for (const entry of retired) {
          entry.confirmed = undefined;
          entry.settles++;
          entry.state.set(closed);
          cancel(entry);
        }
      });
    } catch (error) { report(error); }
    wake();
  }

  function revoke(denied, error) {
    try {
      batch(() => {
        for (const entry of entries.values()) {
          if (sharedFamilies ? entry.family !== denied.family : entry !== denied) continue;
          entry.confirmed = undefined;
          entry.settles++;
          cancel(entry);
          entry.state.set({status: "forbidden", error});
        }
        distrust(scopeOf(denied));
      });
    } catch (failure) { report(failure); }
    wake();
  }

  function issue(entry) {
    if (untrack(paused)) return;
    const old = entry.controller;
    const controller = new AbortController();
    entry.controller = controller;
    const current = () => entries.get(entry.id) === entry && entry.controller === controller;
    old?.abort();
    if (!current()) return;
    publish(entry, entry.confirmed ? {status: "refreshing", value: entry.confirmed.value} : pending);
    // Re-check at dispatch as well as publication. Setup can dispose a scope
    // synchronously, before this request gets a chance to start.
    return Promise.resolve().then(async () => {
      if (!current()) return;
      let value;
      try {
        value = await load(entry.key, controller.signal);
        if (!current()) return;
        if (!acceptRevision(entry.id, entry.key, value)) {
          throw new Error("The read returned an older revision. Refresh to try again.");
        }
      } catch (error) {
        if (!current()) return;
        entry.controller = null;
        if (error?.status === 401) {
          dispose();
          try { onSessionLost?.(error); } catch (failure) { report(failure); }
        } else if (error?.status === 403 || error?.status === 404) {
          revoke(entry, error);
        } else {
          publish(entry, {status: "error", value: entry.confirmed?.value, error});
        }
        return;
      }
      if (!current()) return;
      entry.controller = null;
      entry.confirmed = {status: "ready", value};
      publish(entry, entry.confirmed);
    });
  }

  // The entry behind a live handle, for views built from handles.
  const handles = new WeakMap();

  function read(input, owner = lifetime().abort) {
    const key = snapshotKey(input);
    const id = JSON.stringify(key);
    if (disposed || owner.aborted) throw new Error("Cannot subscribe from a closed lifetime.");
    let entry = entries.get(id);
    const fresh = !entry;
    if (fresh) {
      entry = {id, key, family: family(key), state: signal(pending), subscribers: 0,
        controller: null, confirmed: undefined, settles: 0};
      entries.set(id, entry);
    }
    entry.subscribers++;
    const active = signal(true);
    function release() {
      if (!entry) return;
      const retired = entry;
      entry = null;
      owner.removeEventListener("abort", release);
      if (--retired.subscribers === 0 && entries.get(id) === retired) {
        entries.delete(id);
        cancel(retired);
      }
      try { active.set(false); } catch (error) { report(error); }
      wake();
    }
    function state() {
      if (!active() || !entry) return closed;
      const value = entry.state();
      return value !== closed && paused() ? suspended : value;
    }
    owner.addEventListener("abort", release, {once: true});
    if (fresh) issue(entry);
    const handle = {
      state,
      refresh: () => !disposed && entry ? issue(entry) : undefined,
      // Resolves with the first state that is not waiting for an answer:
      // ready, error, forbidden, suspended or closed. It never rejects.
      settled: () => waitFor(state),
      release,
    };
    handles.set(handle, () => entry);
    return handle;
  }

  // A read whose key can change, that can keep showing its previous value
  // while the next one loads, and that can append cursor pages. Page n + 1 is
  // read under the key [...key, cursor] where cursor = nextCursor(page n).
  function follow(input, owner = lifetime().abort, {keepPrevious = false, nextCursor, join} = {}) {
    if (nextCursor !== undefined && typeof nextCursor !== "function") {
      throw new TypeError("nextCursor must be a function.");
    }
    if (join !== undefined && typeof join !== "function") throw new TypeError("join must be a function.");
    let key = snapshotKey(input);
    if (disposed || owner.aborted) throw new Error("Cannot subscribe from a closed lifetime.");
    const scope = new AbortController();
    const shape = signal(0);
    let base = read(key, scope.signal), pages = [], previous = null, released = false, memo = null;

    const cursorAfter = value => {
      const cursor = nextCursor(value);
      return cursor === undefined || cursor === null ? null : cursor;
    };
    const entryOf = handle => handles.get(handle)?.();
    const reshape = () => shape.set(untrack(shape) + 1);

    // Pages are kept only while each one continues the page before it. A
    // page read for an older cursor, or after a first page that has since
    // changed, is left out.
    function walk() {
      const top = base.state();
      const path = {top, values: [], kept: 0, more: undefined, denied: null, inputs: [top]};
      if (top.value === undefined || !nextCursor) return path;
      path.values.push(top.value);
      for (const page of pages) {
        const expected = cursorAfter(path.values.at(-1));
        if (expected === null || page.cursor !== expected) break;
        const now = page.handle.state();
        path.inputs.push(now);
        path.kept++;
        if (now.value !== undefined) { path.values.push(now.value); continue; }
        if (now.status === "pending") path.more = morePending;
        else if (now.status === "error") path.more = Object.freeze({status: "error", error: now.error});
        else path.denied = now;
        break;
      }
      path.more ??= cursorAfter(path.values.at(-1)) === null ? moreEnd : moreAvailable;
      return path;
    }

    function usable(kept, top) {
      if (!kept || entryOf(base)?.settles !== kept.settles) return false;
      if (top.status !== "pending" && !(top.status === "refreshing" && kept.refresh)) return false;
      return kept.serial >= trustFloor && kept.scopes.every(at => (revokedAt.get(at) ?? 0) <= kept.serial);
    }

    function state() {
      const version = shape();
      if (released) return closed;
      const serial = revocations();
      const path = walk();
      const {top} = path;
      const keep = usable(previous, top) ? previous : null;
      const inputs = [version, serial, keep, ...path.inputs];
      if (memo && memo.inputs.length === inputs.length && memo.inputs.every((input, i) => input === inputs[i])) {
        return memo.state;
      }
      let next;
      if (top.status === "closed" || top.status === "suspended" || top.status === "forbidden") next = top;
      else if (path.denied) next = path.denied;
      else if (keep) next = Object.freeze({status: top.status, value: keep.value, previous: true});
      else if (top.value === undefined || !nextCursor) next = top;
      else {
        const value = join ? join(Object.freeze(path.values.slice())) : Object.freeze(path.values);
        next = Object.freeze(top.status === "error"
          ? {status: "error", value, error: top.error, more: path.more}
          : {status: top.status, value, more: path.more});
      }
      memo = {inputs, state: next};
      return next;
    }

    // What this view shows now, kept as the previous value of what it shows
    // next. Only values this partition still trusts are kept.
    function capture(refresh) {
      if (!keepPrevious) return null;
      const now = untrack(state);
      if (now.value === undefined || now.status === "forbidden") return null;
      if (now.previous) return {...previous, refresh};
      const scopes = [base, ...pages.map(page => page.handle)].map(entryOf).filter(Boolean).map(scopeOf);
      return {value: now.value, scopes, serial: untrack(revocations), refresh};
    }
    function keepUntilSettled(kept) {
      previous = kept && busy(untrack(base.state)) ? {...kept, settles: entryOf(base)?.settles} : null;
    }

    function release() {
      if (released) return;
      released = true;
      owner.removeEventListener("abort", release);
      hush(() => {
        previous = null;
        pages = [];
        scope.abort();
        reshape();
      });
    }
    owner.addEventListener("abort", release, {once: true});

    const settled = () => waitFor(state);
    return {
      state,
      // Resolves with the first state that is not waiting for an answer,
      // including a page asked for with more(). It never rejects.
      settled,
      // Read another key. Its pages start over. With keepPrevious the current
      // value stays, marked previous, until the new key's first answer.
      select(next) {
        const nextKey = snapshotKey(next);
        if (released || disposed || JSON.stringify(nextKey) === JSON.stringify(key)) return settled();
        hush(() => {
          const kept = capture(false);
          const retired = [base, ...pages.map(page => page.handle)];
          base = read(nextKey, scope.signal);
          key = nextKey;
          pages = [];
          for (const handle of retired) handle.release();
          keepUntilSettled(kept);
          reshape();
        });
        return settled();
      },
      // Read the first page again and drop the rest.
      refresh() {
        // While suspended there is nothing to read; restoration reads every page again.
        if (released || disposed || untrack(paused)) return settled();
        hush(() => {
          const kept = capture(true);
          for (const page of pages.splice(0)) page.handle.release();
          base.refresh();
          keepUntilSettled(kept);
          reshape();
        });
        return settled();
      },
      // Read the page after the last one. A page already on its way is not
      // asked for twice; a page that failed is asked for again.
      more() {
        if (released || disposed || !nextCursor) return settled();
        hush(() => {
          const path = untrack(walk);
          if (path.top.status === "suspended") return;
          for (const page of pages.splice(path.kept)) page.handle.release();
          if (path.denied || path.top.value === undefined) return;
          if (path.more === moreAvailable) {
            const cursor = cursorAfter(path.values.at(-1));
            pages.push({cursor, handle: read([...key, cursor], scope.signal)});
          } else if (path.more.status === "error") {
            pages.at(-1).handle.refresh();
          }
          reshape();
        });
        return settled();
      },
      release,
    };
  }

  function invalidate(name, skipId = null) {
    return batch(() => Promise.all(Array.from(entries.values())
      .filter(entry => entry.family === name && entry.id !== skipId)
      .map(issue)));
  }

  // Remember the newest revision of recently confirmed keys, including keys
  // nobody is watching now. The oldest unwatched keys are forgotten first.
  function acceptRevision(id, key, value) {
    const version = revisionOf?.(key, value);
    if (version === undefined) return true;
    if (!Number.isSafeInteger(version) || version < 0) throw new TypeError("Invalid resource revision.");
    if (version < revisions.get(id)) return false;
    revisions.delete(id);
    revisions.set(id, version);
    if (revisions.size > revisionLimit) {
      for (const old of revisions.keys()) {
        if (revisions.size <= revisionLimit) break;
        if (old !== id && !entries.has(old)) revisions.delete(old);
      }
    }
    return true;
  }

  // Call only for an authorized, terminal mutation in this partition. Record
  // the revision even if its detail view is closed; a later stale replica
  // response must not become the next editor's baseline.
  function confirm(input, value) {
    if (disposed) return;
    const key = snapshotKey(input);
    const id = JSON.stringify(key);
    const entry = entries.get(id);
    return batch(() => {
      const published = acceptRevision(id, key, value) && entry;
      if (published) {
        entry.confirmed = {status: "ready", value};
        publish(entry, entry.confirmed);
      }
      return invalidate(family(key), published ? id : null);
    });
  }

  // Hide every confirmed value and stop its transport. Subscribers read
  // "suspended" until restore() admits the current identity.
  function suspend() {
    if (disposed || untrack(paused)) return;
    try {
      batch(() => {
        paused.set(true);
        for (const entry of entries.values()) cancel(entry);
      });
    } catch (error) { report(error); }
    wake();
  }

  // Resolves true once the partition is live again. A failed check leaves it
  // suspended so the caller can try again. A different identity closes it.
  function restore() {
    if (disposed) return Promise.resolve(false);
    if (!untrack(paused)) return Promise.resolve(true);
    if (restoring) return restoring;
    const work = (async () => {
      if (verifyIdentity) {
        let now;
        try { now = await verifyIdentity(); } catch { return false; }
        if (disposed) return false;
        if (identity && (now?.session !== identity.session || now?.tenant !== identity.tenant)) {
          dispose();
          try { onIdentityChanged?.(now); } catch (error) { report(error); }
          return false;
        }
      } else {
        // Nobody vouched for the reader. Show only what the server sends now.
        for (const entry of entries.values()) entry.confirmed = undefined;
        try { distrust(); } catch (error) { report(error); }
      }
      try {
        batch(() => {
          paused.set(false);
          for (const entry of entries.values()) issue(entry);
        });
      } catch (error) { report(error); }
      wake();
      return true;
    })().finally(() => { if (restoring === work) restoring = undefined; });
    restoring = work;
    return work;
  }

  function hide(event) { if (event.persisted) suspend(); }
  function show(event) { if (event.persisted) void restore(); }
  if (page) {
    addEventListener("pagehide", hide);
    addEventListener("pageshow", show);
  }

  return {read, follow, invalidate, confirm, dispose, suspend, restore};
}
