# Plan 023: confirm refreshes the rest of the family

> **Executor instructions**: Follow this plan step by step. Run every
> verification command and confirm the expected result before moving to the
> next step. If anything in the "STOP conditions" section occurs, stop and
> report — do not improvise. When done, update the status row for this plan
> in `plans/README.md` — unless a reviewer dispatched you and told you they
> maintain the index.
>
> **Drift check (run first)**: `git diff --stat 6eaa651..HEAD -- src/modules/reads.js tests/javascript/reads.test.mjs`
> On a mismatch, STOP.

## Status

- **Priority**: P3
- **Effort**: S
- **Risk**: LOW
- **Depends on**: none
- **Category**: bug
- **Planned at**: commit `6eaa651`, 2026-12-02
- **Executor**: `claude:sonnet` — skip one id inside the invalidation that already exists
- **Fallback executor**: `codex`

## Why this matters

`confirm` publishes an authorized result and then invalidates the key's family. `invalidate` calls `issue` on every live member, including the entry just published. `issue` sets that entry back to `refreshing` and starts another load. The mutation's own response is thrown away and the detail view fetches again. This plan refreshes the other members and leaves the entry that was just published.

## Current state

`src/modules/reads.js`:

```javascript
function issue(entry) {
  if (untrack(paused)) return;
  // aborts the previous load, publishes "refreshing" or pending, then calls load(entry.key)
}

function invalidate(name) {
  return batch(() => Promise.all(Array.from(entries.values())
    .filter(entry => entry.family === name)
    .map(issue)));
}

function confirm(input, value) {
  if (disposed) return;
  const key = snapshotKey(input);
  const id = JSON.stringify(key);
  const entry = entries.get(id);
  return batch(() => {
    if (acceptRevision(id, key, value) && entry) {
      entry.confirmed = {status: "ready", value};
      publish(entry, entry.confirmed);
    }
    return invalidate(family(key));
  });
}
```

`family` is `familyFor` when the caller supplied one, otherwise `key => key[0]` (line 51).

The comment above `confirm` (lines 202–204) says the caller promises an authorized terminal mutation. Skipping the published entry is right for that contract. It is wrong when `acceptRevision` rejects the value: nothing was published, and this key should still refresh with the others.

`issue` on a sibling must stay. Family invalidation must stay. List deltas (a membership diff instead of refetching every sibling) are out of scope.

The extra detail GET in `benchmarks/mesa/generated.jsx` is `editor.refresh()` in the page. Do not edit that file.

`tests/javascript/reads.test.mjs` already uses `createReadPartition`, `heldLoader`, and `partition.confirm` (the revision-limit test near line 74). Follow that file.

Node is `SABA_NODE`. If the javascript suite skips because Node is missing, STOP. That skip is not a pass.

## Commands you will need

| Purpose | Command | Expected on success |
| --- | --- | --- |
| Reads | `ODIN=/Users/kakurega/dev/oss/Odin/odin task test -- javascript -- -define:ODIN_TEST_THREADS=1` | exit 0 |

## Scope

**In scope**

- `src/modules/reads.js` — `confirm` and a small helper next to `invalidate` if that is cleaner than a flag on `invalidate`
- `tests/javascript/reads.test.mjs`

**Out of scope**

- `benchmarks/mesa/generated.jsx`
- Changing `issue`, `acceptRevision`, or the 403/404 family revoke path
- List deltas or partial family updates
- Dropping invalidation of the other members

## Git workflow

- Branch: `advisor/023-confirm-skip-self`
- One commit: `fix(modules): confirm refreshes the rest of the family`
- Do not push.
- Do not mention an AI tool in the commit message. Do not add a Co-Authored-By or Generated-with trailer.

## Steps

### Step 1: Skip the entry this call published

In `confirm`, remember whether this call published:

```javascript
const published = acceptRevision(id, key, value) && entry;
if (published) {
  entry.confirmed = {status: "ready", value};
  publish(entry, entry.confirmed);
}
return invalidateExcept(family(key), published ? id : null);
```

`invalidateExcept(name, skipId)` does what `invalidate` does, but it does not call `issue` on the entry whose `id === skipId`. A null `skipId` issues every member, which is today's `invalidate`.

You may implement that as a parameter on `invalidate` instead of a new function. Every existing `invalidate(...)` call must keep issuing every member. Grep `invalidate(` in `reads.js` before editing.

Do not skip a sibling that happens to share the family. Do not skip when `acceptRevision` returned false.

**Verify**: `rg "function confirm" -A 20 src/modules/reads.js` shows the published entry is not passed to `issue`, and a failed `acceptRevision` still refreshes that entry.

### Step 2: Tests

Add tests to `tests/javascript/reads.test.mjs`.

1. Two live keys in one family (`familyFor: () => 'items'`), both already resolved. `confirm` the first with a newer revision (`revisionOf` so `acceptRevision` accepts it). After a tick, the first entry is `ready` with the confirmed value, and `heldLoader` has no new request for that key. The second key has a new request.
2. `confirm` of a key whose family has no other live member does not call `load` again for that key. The entry stays `ready` with the confirmed value.
3. `confirm` with an older revision than the one `acceptRevision` stored (`revisionOf`, revision lower than the current one) does not publish that value, and it does issue a new load for that key.

Use `heldLoader` and `tick` the way the file already does. Do not assert a sub-millisecond delay.

**Verify**: `task test -- javascript` exits 0 and does not print a skip notice.

## Test plan

The three cases in Step 2. The existing revision-limit test calls `confirm` and must still pass.

## Done criteria

- [ ] A published confirm does not call `issue` on that entry
- [ ] Other live members of the family are still issued
- [ ] A rejected revision still issues this key
- [ ] `task test -- javascript` exits 0
- [ ] `benchmarks/` is unmodified
- [ ] No files outside the in-scope list are modified
- [ ] `plans/README.md` status row updated

## STOP conditions

- `confirm` is also used with a value that is not the canonical record, and skipping `issue` would leave a stale entry. The comment at lines 202–204 is the contract. If a caller in `src/modules` confirms a non-canonical value, STOP and name that caller.
- `invalidate` has a caller that depends on the confirmed key being reissued. Name it and STOP rather than changing that caller to compensate.
- Node is missing and the suite skips.

## Maintenance notes

Membership diffs for lists are a separate change. This helper should stay "every other live member". A reviewer should check case 3: a rejected confirm must not stick, and must not be the one path that skips the refresh.
