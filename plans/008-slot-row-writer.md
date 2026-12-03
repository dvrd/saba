# Plan 008: Plain slot records use the registered row writer

> **Executor instructions**: Follow this plan step by step. Run every
> verification command and confirm the expected result before moving to the
> next step. If anything in the "STOP conditions" section occurs, stop and
> report — do not improvise. When done, update the status row for this plan
> in `plans/README.md` — unless a reviewer dispatched you and told you they
> maintain the index.
>
> **Drift check (run first)**: `git diff --stat 6eaa651..HEAD -- src/modules/slot-window.js src/modules/scalar-records.js tests/javascript`
> On a mismatch, STOP.

## Status

- **Priority**: P2
- **Effort**: M
- **Risk**: MED
- **Depends on**: none
- **Category**: perf
- **Planned at**: commit `6eaa651`, 2026-12-02
- **Executor**: `claude:sonnet` — a gate in one function, with a Node test
- **Fallback executor**: `codex`

## Why this matters

`replace` builds a reactive scope for every changed slot whose record is not already in the scalar WeakSet. A record that is a plain object of strings and finite numbers still pays for bindings. The fair benchmark passes those records and does not call `scalarRecord`. The direct writer `descriptor.write` already exists for the scalar path. Getters and proxies must stay on the binding path.

## Current state

`src/modules/slot-window.js` `replace`, around 194:

```javascript
for (let i = 0; i < records.length; i++) {
  const slot = plan.next[i], record = records[i];
  if (slot.record === record) continue;
  if (isScalarRecord(record) && descriptor.fields.every(field => Object.hasOwn(record, field))) continue;
  bindings ||= new Map();
  bindings.set(slot, prepareSlotBindings(slot.element, slot.text, renderRow, record, trackedWrite));
}
```

Later, a slot without a binding calls `descriptor.write(slot.element, slot.text, record)`.

`src/modules/scalar-records.js` lines 1-20: `isScalarRecord` is true only for objects registered in a WeakSet. A frozen caller object is not enough. Read that file and reuse its property check if it has one; do not copy a second definition of "string or finite number" if a function already exists. If the only export is the WeakSet membership test, add a function in `scalar-records.js` such as `plainRecord(record, fields)` that returns true when every `fields` entry is an own data property whose value is a string or a finite number, and false for getters, proxies that hide descriptors, null, and arrays. Export it. `slot-window.js` already imports from that module; add the name to the existing import.

Do not lower the window in `src/jsx/closed.odin`. The comment there says the runtime host rules cannot be proved. This plan only changes `replace`.

JavaScript tests: `tests/javascript/*.test.mjs`, run by `tests/javascript/node_test.odin` via `node --test`. There is no existing slot-window test. Add `tests/javascript/slot-window.test.mjs` using `node:test`. The modules are browser files; import them the way `tests/javascript/reads.test.mjs` imports a runtime module. If they need DOM, follow that file's stub. If `slot-window.js` cannot be imported under Node because it touches `document` at load, test `plainRecord` in `scalar-records.js` and test the branch by exporting the decision helper rather than loading the whole window. Do not add jsdom.

## Commands you will need

| Purpose | Command | Expected on success |
| --- | --- | --- |
| JavaScript | `ODIN=/Users/kakurega/dev/oss/Odin/odin task test -- javascript -- -define:ODIN_TEST_THREADS=1` | exit 0, node reports `fail 0` |

If `ODIN` is missing, STOP. If `node` is missing, the suite skips; that is a STOP for this plan because the new test would not run. Install nothing. Report that node is missing.

## Scope

**In scope**

- `src/modules/scalar-records.js`
- `src/modules/slot-window.js`
- `tests/javascript/slot-window.test.mjs` (create) or an existing `*.test.mjs` if one already imports these modules

**Out of scope**

- `src/jsx/closed.odin`, `benchmarks/`, `src/modules/dom.js`
- Do not require callers to call `scalarRecord`

## Git workflow

- Branch: `advisor/008-slot-row-writer`
- Commit: `perf(modules): plain slot records use the row writer`
- Do not push

## Steps

### Step 1: Decide plain records without the WeakSet

Add the predicate in `scalar-records.js`. A record is plain for `fields` when `Object.getOwnPropertyDescriptors` shows every field as an own data property (no get/set) and each value is a string or a finite number. Anything else, including a proxy that throws from `getOwnPropertyDescriptor`, is not plain.

A forwarding proxy is not a reason to stop. `Object.getOwnPropertyDescriptors` on `new Proxy({id: "a"}, {})` returns a data descriptor, because a transparent proxy forwards that trap. Browser JavaScript has no portable way to detect that proxy. Classify it by the descriptors you observe: that record is plain. A proxy that throws, or that returns an accessor, is not plain.

In `replace`, skip `prepareSlotBindings` when `isScalarRecord(record)` is true (keep today's check) or the new predicate is true. The existing write loop already calls `descriptor.write` when no binding was prepared.

**Verify**: `node --test tests/javascript/slot-window.test.mjs` from `tests/javascript` exits 0. Then the `task test -- javascript` command exits 0.

### Step 2: Tests

Cover:

- `{id: "a", n: 1}` with fields `id`, `n` is plain and does not need a binding.
- A getter on `id` is not plain.
- `NaN` and a number object are not plain.
- Missing field is not plain.
- A proxy that throws from `getOwnPropertyDescriptor` is not plain.
- A forwarding proxy whose own target fields are a string and a finite number is plain.

**Verify**: `task test -- javascript` exits 0.

## Test plan

New Node test file. Pattern: `tests/javascript/reads.test.mjs` for imports and `node:test`.

## Done criteria

- [ ] A plain data record does not call `prepareSlotBindings`
- [ ] A getter record still does
- [ ] `task test -- javascript` exits 0
- [ ] `src/jsx` is unchanged
- [ ] `plans/README.md` row updated

## STOP conditions

- `descriptor.write` is absent or does not accept `(element, text, record)`.
- Importing `slot-window.js` under Node pulls a DOM dependency you cannot stub in a few lines. Test the predicate only, and keep the `replace` change. Say that in the commit.
- The predicate treats a getter, a missing field, `NaN`, a number object, or a proxy whose `getOwnPropertyDescriptor` throws or returns an accessor as plain. Do not stop because a forwarding proxy looks like its target. That is the language behavior, and the predicate is supposed to follow the descriptors.

## Maintenance notes

A lowering of slot windows in the compiler must keep this predicate's rules. Reviewers should check foreign-mutation recovery still clears slots: `replace` already calls `clear` when `recover` is set; do not skip that.
