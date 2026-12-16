// Server data for one signed-in session, watched by key.
//
//   const data = createDataCache({load: (key, signal) => http.get(urlFor(key), {signal})});
//   const user = data.watch(["user", id]);
//   user.state()   // one of the states below, and reactive
//
// States, each a frozen object with a status:
//   {status: "loading"}                  no answer yet
//   {status: "ready", value}
//   {status: "reloading", value}         showing the last answer while a new one comes
//   {status: "failed", error, value?}    value is the last good answer, if there was one
//   {status: "denied", error}            the server answered 403 or 404; nothing is shown
//   {status: "paused"}                   the page came back from the back/forward cache
//                                        and the session is being checked again
//   {status: "stopped"}                  the watch, its owner or the cache has ended
// A watch that keeps its old value while a new key loads marks it stale: true.
// A paged watch adds next: "available" | "loading" | "end" | "failed" (with nextError).
import { batch, lifetime, signal, untrack } from "./dom.js";
import { isResult } from "./http.js";

const stopped = Object.freeze({status: "stopped"});
const loading = Object.freeze({status: "loading"});
const paused = Object.freeze({status: "paused"});
const REVISION_LIMIT = 1024;
// How long an answer nobody watches stays, so a view that comes back soon,
// such as a tab or a dialog opened again, shows it at once while it reloads.
const KEEP_UNWATCHED_MS = 30_000;
// How old an answer must be before the page coming back into view, or the
// network coming back, loads it again.
const REFRESH_AFTER_MS = 30_000;

// A state is busy while an answer it is waiting for has not arrived.
const busy = state => state.status === "loading" || state.status === "reloading"
  || state.next === "loading";

// The HTTP status behind a failed load: from an http.js result, or from an
// error the loader threw with a numeric status.
const httpStatusOf = error => error?.httpStatus ?? (typeof error?.status === "number" ? error.status : undefined);

function snapshotKey(input) {
  if (!Array.isArray(input) || typeof input[0] !== "string" || !input[0].length) {
    throw new TypeError("A data key must begin with a name, such as [\"user\", 42].");
  }
  const key = [];
  for (let i = 0; i < input.length; i++) {
    const value = input[i];
    if (!Object.hasOwn(input, i) || (value !== null && typeof value !== "string"
      && typeof value !== "boolean" && !Number.isSafeInteger(value))) {
      throw new TypeError("Data key parts must be strings, safe integers, booleans or null.");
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

// Create one cache for a verified session and tenant; never share one between
// two signed-in identities. The application owns the loader and the lifetime
// of that identity.
//
// load(key, signal) returns an http.js result, or the value itself, or throws.
// A 401 closes the cache and calls onSessionLost. A 403 or 404 denies the key.
//
// groupOf(key) names the group reloadGroup(name) reloads; it defaults to the
// key's first part. A cache given groupOf also denies a whole group together:
// a 403 or 404 for one key denies every key in its group.
//
// revisionOf(key, value) lets the cache drop an answer older than one it has
// already shown, such as a stale replica's.
//
// identity and verifyIdentity cover the back/forward cache: a restored page
// shows nothing until the current session has been checked against identity.
//
// keepUnwatchedFor (ms) keeps a key's settled answer after its last watch
// ends; one still loading is cancelled. A watch of the key within that time
// shows the answer at once, as reloading, and loads it again. 0 forgets it
// at once.
//
// refreshAfter (ms): when the page becomes visible again, or the browser
// comes back online, every watch whose answer is at least this old, or
// failed, loads again, keeping its value on screen. Infinity turns it off.
export function createDataCache({
  load, groupOf, revisionOf, onSessionLost, identity, verifyIdentity, onIdentityChanged,
  revisionLimit = REVISION_LIMIT, keepUnwatchedFor = KEEP_UNWATCHED_MS, refreshAfter = REFRESH_AFTER_MS,
} = {}) {
  if (typeof load !== "function") throw new TypeError("createDataCache needs load(key, signal).");
  if (!(keepUnwatchedFor >= 0) || !(refreshAfter >= 0)) {
    throw new TypeError("keepUnwatchedFor and refreshAfter are milliseconds, 0 or more.");
  }
  const entries = new Map();
  // Every live watch, for loading again when the page comes back.
  const live = new Set();
  const revisions = new Map();
  const isPaused = signal(false);
  const sharedFamilies = typeof groupOf === "function";
  const family = sharedFamilies ? groupOf : key => key[0];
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
          resolve(Object.freeze({status: "failed", error}));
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

  // Drop an entry nobody watches.
  function forget(entry) {
    clearTimeout(entry.expiry);
    entry.expiry = 0;
    if (entry.subscribers === 0 && entries.get(entry.id) === entry) {
      entries.delete(entry.id);
      cancel(entry);
    }
  }
  const unwatched = entry => entry.subscribers === 0;

  function dispose() {
    if (disposed) return;
    disposed = true;
    if (page) {
      removeEventListener("pagehide", hide);
      removeEventListener("pageshow", show);
      removeEventListener("visibilitychange", visible);
      removeEventListener("online", refresh);
    }
    const retired = Array.from(entries.values());
    for (const entry of retired) clearTimeout(entry.expiry);
    entries.clear();
    live.clear();
    revisions.clear();
    try {
      batch(() => {
        for (const entry of retired) {
          entry.confirmed = undefined;
          entry.settles++;
          entry.state.set(stopped);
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
          entry.state.set(Object.freeze({status: "denied", error}));
        }
        distrust(scopeOf(denied));
      });
    } catch (failure) { report(failure); }
    wake();
  }

  function issue(entry) {
    if (untrack(isPaused)) return;
    const old = entry.controller;
    const controller = new AbortController();
    entry.controller = controller;
    const current = () => entries.get(entry.id) === entry && entry.controller === controller;
    old?.abort();
    if (!current()) return;
    publish(entry, entry.confirmed ? Object.freeze({status: "reloading", value: entry.confirmed.value}) : loading);
    // Re-check at dispatch as well as publication. Setup can dispose a scope
    // synchronously, before this request gets a chance to start.
    return Promise.resolve().then(async () => {
      if (!current()) return;
      let value;
      try {
        value = await load(entry.key, controller.signal);
        if (!current()) return;
        if (isResult(value)) {
          if (value.status !== "ok") throw value;
          value = value.data;
        }
        if (!acceptRevision(entry.id, entry.key, value)) {
          throw new Error("The read returned an older revision. Refresh to try again.");
        }
      } catch (error) {
        if (!current()) return;
        entry.controller = null;
        const status = httpStatusOf(error);
        if (status === 401) {
          dispose();
          try { onSessionLost?.(error); } catch (failure) { report(failure); }
        } else if (status === 403 || status === 404) {
          revoke(entry, error);
        } else {
          publish(entry, Object.freeze({status: "failed", value: entry.confirmed?.value, error}));
        }
        return;
      }
      if (!current()) return;
      entry.controller = null;
      entry.confirmed = Object.freeze({status: "ready", value});
      entry.answeredAt = Date.now();
      publish(entry, entry.confirmed);
    });
  }

  // The entry behind a live handle, for views built from handles.
  const handles = new WeakMap();

  // One key, shared with every other watch of it. watch() is built on this.
  function read(input, owner) {
    const key = snapshotKey(input);
    const id = JSON.stringify(key);
    if (disposed || owner.aborted) throw new Error("Cannot subscribe from a closed lifetime.");
    let entry = entries.get(id);
    const fresh = !entry;
    if (fresh) {
      entry = {id, key, family: family(key), state: signal(loading), subscribers: 0,
        controller: null, confirmed: undefined, settles: 0, expiry: 0, answeredAt: 0};
      entries.set(id, entry);
    }
    // A kept answer shows at once and loads again behind it.
    const revived = !fresh && entry.subscribers === 0;
    clearTimeout(entry.expiry);
    entry.expiry = 0;
    entry.subscribers++;
    const active = signal(true);
    // keep: false forgets the answer at once, for a page a reload dropped.
    function release(keep = true) {
      if (!entry) return;
      const retired = entry;
      entry = null;
      owner.removeEventListener("abort", release);
      if (--retired.subscribers === 0 && entries.get(id) === retired) {
        // Only a settled answer is kept: a load nobody waits for is cancelled.
        if (keep !== false && keepUnwatchedFor > 0 && !disposed && !busy(untrack(retired.state))) {
          retired.expiry = setTimeout(() => forget(retired), keepUnwatchedFor);
        } else {
          forget(retired);
        }
      }
      try { active.set(false); } catch (error) { report(error); }
      wake();
    }
    function state() {
      if (!active() || !entry) return stopped;
      const value = entry.state();
      return value !== stopped && isPaused() ? paused : value;
    }
    owner.addEventListener("abort", release, {once: true});
    if (fresh || (revived && !busy(untrack(entry.state)))) issue(entry);
    const handle = {
      state,
      refresh: () => !disposed && entry ? issue(entry) : undefined,
      release,
    };
    handles.set(handle, () => entry);
    return handle;
  }

  // Watch a key. The watch ends with the component that started it, or with
  // owner (an AbortSignal) when one is given, or with stop().
  //
  // whileLoading: "show-loading" (the default) shows loading while a new key
  // loads; "keep-old-value" keeps the last value on screen, marked stale.
  //
  // nextCursor(page) names the page after page; null or undefined means it is
  // the last. Page n + 1 is read under the key [...key, cursor]. join(pages)
  // turns the pages into one value; without it the value is the page array.
  function watch(input, {owner, whileLoading = "show-loading", nextCursor, join} = {}) {
    if (whileLoading !== "show-loading" && whileLoading !== "keep-old-value") {
      throw new TypeError('whileLoading must be "show-loading" or "keep-old-value".');
    }
    if (nextCursor !== undefined && typeof nextCursor !== "function") {
      throw new TypeError("nextCursor must be a function.");
    }
    if (join !== undefined && typeof join !== "function") throw new TypeError("join must be a function.");
    owner ??= lifetime().abort;
    const keepPrevious = whileLoading === "keep-old-value";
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
      const path = {top, values: [], kept: 0, next: undefined, nextError: undefined, denied: null, inputs: [top]};
      if (top.value === undefined || !nextCursor) return path;
      path.values.push(top.value);
      for (const page of pages) {
        const expected = cursorAfter(path.values.at(-1));
        if (expected === null || page.cursor !== expected) break;
        const now = page.handle.state();
        path.inputs.push(now);
        path.kept++;
        if (now.value !== undefined) { path.values.push(now.value); continue; }
        if (now.status === "loading") path.next = "loading";
        else if (now.status === "failed") { path.next = "failed"; path.nextError = now.error; }
        else path.denied = now;
        break;
      }
      path.next ??= cursorAfter(path.values.at(-1)) === null ? "end" : "available";
      return path;
    }

    function usable(kept, top) {
      if (!kept || entryOf(base)?.settles !== kept.settles) return false;
      if (top.status !== "loading" && !(top.status === "reloading" && kept.refresh)) return false;
      return kept.serial >= trustFloor && kept.scopes.every(at => (revokedAt.get(at) ?? 0) <= kept.serial);
    }

    function state() {
      const version = shape();
      if (released) return stopped;
      const serial = revocations();
      const path = walk();
      const {top} = path;
      const keep = usable(previous, top) ? previous : null;
      const inputs = [version, serial, keep, ...path.inputs];
      if (memo && memo.inputs.length === inputs.length && memo.inputs.every((input, i) => input === inputs[i])) {
        return memo.state;
      }
      let next;
      if (top.status === "stopped" || top.status === "paused" || top.status === "denied") next = top;
      else if (path.denied) next = path.denied;
      else if (keep) next = Object.freeze({status: top.status, value: keep.value, stale: true});
      else if (top.value === undefined || !nextCursor) next = top;
      else {
        const value = join ? join(Object.freeze(path.values.slice())) : Object.freeze(path.values);
        const pages = path.next === "failed" ? {next: "failed", nextError: path.nextError} : {next: path.next};
        next = Object.freeze(top.status === "failed"
          ? {status: "failed", value, error: top.error, ...pages}
          : {status: top.status, value, ...pages});
      }
      memo = {inputs, state: next};
      return next;
    }

    // What this view shows now, kept as the previous value of what it shows
    // next. Only values this partition still trusts are kept.
    function capture(refresh) {
      if (!keepPrevious) return null;
      const now = untrack(state);
      if (now.value === undefined || now.status === "denied") return null;
      if (now.stale) return {...previous, refresh};
      const scopes = [base, ...pages.map(page => page.handle)].map(entryOf).filter(Boolean).map(scopeOf);
      return {value: now.value, scopes, serial: untrack(revocations), refresh};
    }
    function keepUntilSettled(kept) {
      previous = kept && busy(untrack(base.state)) ? {...kept, settles: entryOf(base)?.settles} : null;
    }

    function release() {
      if (released) return;
      released = true;
      live.delete(registration);
      owner.removeEventListener("abort", release);
      hush(() => {
        previous = null;
        pages = [];
        scope.abort();
        reshape();
      });
    }
    owner.addEventListener("abort", release, {once: true});

    const untilSettled = () => waitFor(state);
    const view = {
      state,
      // Readers of state(), each reactive.
      value: () => state().value,
      error: () => state().error,
      busy: () => busy(state()),
      hasMore: () => state().next === "available",
      // Resolves with the first state that is not waiting for an answer,
      // including a page asked for with loadMore(). It never rejects.
      untilSettled,
      // Watch another key. Its pages start over. With "keep-old-value" the
      // current value stays, marked stale, until the new key's first answer.
      setKey(next) {
        const nextKey = snapshotKey(next);
        if (released || disposed || JSON.stringify(nextKey) === JSON.stringify(key)) return untilSettled();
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
        return untilSettled();
      },
      // Load the first page again and drop the rest.
      reload() {
        // While paused there is nothing to load; resuming loads every page again.
        if (released || disposed || untrack(isPaused)) return untilSettled();
        hush(() => {
          const kept = capture(true);
          for (const page of pages.splice(0)) page.handle.release(false);
          base.refresh();
          keepUntilSettled(kept);
          reshape();
        });
        return untilSettled();
      },
      // Load the page after the last one. A page already on its way is not
      // asked for twice; a page that failed is asked for again.
      loadMore() {
        if (released || disposed || !nextCursor) return untilSettled();
        hush(() => {
          const path = untrack(walk);
          if (path.top.status === "paused") return;
          for (const page of pages.splice(path.kept)) page.handle.release();
          if (path.denied || path.top.value === undefined) return;
          if (path.next === "available") {
            const cursor = cursorAfter(path.values.at(-1));
            pages.push({cursor, handle: read([...key, cursor], scope.signal)});
          } else if (path.next === "failed") {
            pages.at(-1).handle.refresh();
          }
          reshape();
        });
        return untilSettled();
      },
      stop: release,
    };
    // Loaded again when the page comes back, if its answer is old or failed.
    const registration = {
      due(now) {
        const entry = entryOf(base);
        if (!entry || busy(untrack(base.state))) return false;
        const status = untrack(entry.state).status;
        return status === "failed" || (status === "ready" && now - entry.answeredAt >= refreshAfter);
      },
      reload: () => view.reload(),
    };
    live.add(registration);
    return view;
  }

  // Load every watched key of a group again. Resolves when they have answered.
  function reloadGroup(name, skipId = null) {
    return batch(() => {
      const group = Array.from(entries.values()).filter(entry => entry.family === name && entry.id !== skipId);
      // An answer nobody watches is dropped rather than loaded again.
      for (const entry of group.filter(unwatched)) forget(entry);
      return Promise.all(group.filter(entry => !unwatched(entry)).map(issue));
    });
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

  // Publish the value a save returned, then reload the rest of its group. Call
  // only for an authorized, finished save in this session. The revision is
  // recorded even if nobody watches the key, so a later stale replica answer
  // cannot become the next editor's baseline.
  function publishSaved(input, value) {
    if (disposed) return;
    const key = snapshotKey(input);
    const id = JSON.stringify(key);
    const entry = entries.get(id);
    return batch(() => {
      const published = acceptRevision(id, key, value) && entry;
      if (published) {
        entry.confirmed = Object.freeze({status: "ready", value});
        entry.answeredAt = Date.now();
        publish(entry, entry.confirmed);
      }
      return reloadGroup(family(key), published ? id : null);
    });
  }

  // Hide every value and stop every load. Watches read "paused" until resume()
  // admits the current identity. The page calls this itself on pagehide.
  function pause() {
    if (disposed || untrack(isPaused)) return;
    try {
      batch(() => {
        isPaused.set(true);
        for (const entry of entries.values()) cancel(entry);
      });
    } catch (error) { report(error); }
    wake();
  }

  // Resolves true once the cache is live again. A failed check leaves it
  // paused so the caller can try again. A different identity closes it.
  function resume() {
    if (disposed) return Promise.resolve(false);
    if (!untrack(isPaused)) return Promise.resolve(true);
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
          isPaused.set(false);
          for (const entry of Array.from(entries.values())) {
            if (unwatched(entry)) forget(entry);
            else issue(entry);
          }
        });
      } catch (error) { report(error); }
      wake();
      return true;
    })().finally(() => { if (restoring === work) restoring = undefined; });
    restoring = work;
    return work;
  }

  function hide(event) { if (event.persisted) pause(); }
  function show(event) { if (event.persisted) void resume(); }

  // The page came back into view, or the network came back.
  function refresh() {
    if (disposed || untrack(isPaused) || refreshAfter === Infinity) return;
    const now = Date.now();
    const due = Array.from(live).filter(view => view.due(now));
    if (due.length) hush(() => { for (const view of due) view.reload(); });
  }
  function visible() { if (globalThis.document?.visibilityState !== "hidden") refresh(); }
  if (page) {
    addEventListener("pagehide", hide);
    addEventListener("pageshow", show);
    addEventListener("visibilitychange", visible);
    addEventListener("online", refresh);
  }

  return {watch, reloadGroup, publishSaved, pause, resume, close: dispose};
}
