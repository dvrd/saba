import {createDataCache} from "/__saba/data.js";

function check(condition, message) {
  if (!condition) throw new Error(message);
}

export async function observeData() {
  const requests = [];
  let sessionLosses = 0;
  const partition = createDataCache({load: (key, signal) => {
    const request = Promise.withResolvers();
    requests.push({...request, key, signal});
    return request.promise;
  }, groupOf: () => "items", onSessionLost: () => sessionLosses++});
  const a = new AbortController();
  const b = new AbortController();
  const key = ["item", 4];
  const first = partition.watch(key, {owner: a.signal});
  key[1] = 99;
  const second = partition.watch(["item", 4], {owner: b.signal});
  await Promise.resolve();
  check(requests.length === 1 && requests[0].key[1] === 4, "equal immutable keys must share a request");
  a.abort();
  check(!requests[0].signal.aborted && first.state().status === "stopped", "releasing one subscriber stopped a shared request");
  requests[0].resolve("initial");
  await Promise.resolve();
  check(second.state().value === "initial", "the remaining subscriber lost its value");

  const retired = second.reload();
  await Promise.resolve();
  check(second.state().status === "reloading" && second.state().value === "initial", "reload lost the confirmed value");
  b.abort();
  const owner = new AbortController();
  const replacement = partition.watch(["item", 4], {owner: owner.signal});
  await Promise.resolve();
  check(requests[1].signal.aborted, "the last release did not cancel");
  requests[1].reject(Object.assign(new Error("late"), {status: 401}));
  await retired;
  check(sessionLosses === 0 && replacement.state().status === "loading", "a retired error settled the replacement or logged it out");
  const winning = replacement.reload();
  await Promise.resolve();
  requests[3].resolve("newer");
  await winning;
  requests[2].resolve("stale");
  await Promise.resolve();
  check(replacement.state().value === "newer", "a superseded generation overwrote the winner");

  const related = partition.watch(["search", "4"], {owner: owner.signal});
  await Promise.resolve();
  requests[4].resolve(["private"]);
  await Promise.resolve();
  const denied = replacement.reload();
  await Promise.resolve();
  requests[5].reject(Object.assign(new Error("denied"), {status: 403}));
  await denied;
  check(replacement.state().status === "denied" && related.state().value === undefined,
    "revocation did not clear protected data from related reads");
  const refreshAll = partition.reloadGroup("items");
  await Promise.resolve();
  check(requests.length === 8, "collection invalidation did not refresh both readers");
  requests[6].reject(Object.assign(new Error("signed out"), {status: 401}));
  requests[7].resolve(["private again"]);
  await refreshAll;
  check(sessionLosses === 1 && replacement.state().status === "stopped" && related.state().status === "stopped",
    "the retired identity published a completion");
  owner.abort();

  const other = createDataCache({load: () => { throw new Error("unexpected loader invocation"); }});
  const signal = new AbortController().signal;
  for (const invalid of [[], [""], ["a", undefined], ["a", {}], ["a", Infinity], ["a", , 1]]) {
    let rejected = false;
    try { other.read(invalid, signal); } catch (error) { rejected = error instanceof TypeError; }
    check(rejected, "accepted an invalid resource key");
  }
  other.close();

  let replicaRevision = 9;
  const versioned = createDataCache({
    load: async () => ({revision: replicaRevision}),
    revisionOf: (_key, value) => value.revision,
    // Reopened below as a key nobody watched, with no answer kept.
    keepUnwatchedFor: 0,
  });
  const detail = versioned.watch(["item", 42], {owner: signal});
  await detail.reload();
  replicaRevision = 8;
  await versioned.publishSaved(["item", 42], {revision: 10});
  // publishSaved publishes the committed value without loading its own key again.
  check(detail.state().status === "ready" && detail.state().value.revision === 10, "publishSaved did not publish the committed detail");
  await detail.reload();
  check(detail.state().status === "failed" && detail.state().value.revision === 10, "a stale replica replaced the committed detail");
  detail.stop();
  const reopened = versioned.watch(["item", 42], {owner: signal});
  await reopened.reload();
  check(reopened.state().status === "failed" && reopened.state().value === undefined, "a stale replica became the reopened baseline");
  replicaRevision = 11;
  await reopened.reload();
  check(reopened.state().value.revision === 11, "a fresh revision could not recover");
  versioned.close();
  return true;
}
