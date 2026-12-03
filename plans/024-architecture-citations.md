# Plan 024: Architecture excerpts cite the lines they show

> **Executor instructions**: Follow this plan step by step. Run every
> verification command and confirm the expected result before moving to the
> next step. If anything in the "STOP conditions" section occurs, stop and
> report — do not improvise. When done, update the status row for this plan
> in `plans/README.md` — unless a reviewer dispatched you and told you they
> maintain the index.
>
> **Drift check (run first)**: `git diff --stat 6eaa651..HEAD -- docs/architecture.html docs/features.html src/core/http2.odin src/core/http3.odin src/offload/response.odin src/upstream/response.odin src/jsx/jsx.odin src/core/request.odin README.md`
> On a mismatch, re-read the source. The line numbers below were taken at
> `6eaa651`. If a quoted string is not in the file at all, STOP.

## Status

- **Priority**: P3
- **Effort**: M
- **Risk**: LOW
- **Depends on**: none
- **Category**: docs
- **Planned at**: commit `6eaa651`, 2026-12-02
- **Executor**: `claude:sonnet` — each excerpt is re-read against the source; do not add a constant to every line number
- **Fallback executor**: `codex`

## Why this matters

`docs/architecture.html` says repository excerpts keep their line numbers. Several scenes quote procedures that have moved, and the offload scene still names `pool.Error`, `pool.submit_scoped`, `pool.poll`, and `signal.wake`. Those identifiers are gone. A reader who opens the cited line is not looking at the code the caption describes. This plan updates the scenes that drifted and leaves every excerpt whose text still matches.

## Current state

`docs/architecture.html` about line 2592: "Repository excerpts keep their line numbers on develop." Leave that sentence.

Scenes to update. The source at `6eaa651` is:

HTTP/2, `open.h2` (architecture.html about 2626) quotes `src/core/http2.odin` 1893–1898. The same text is at 1917–1922:

```odin
task.request.body = task.request.body[:request.body_len]
request.response_deadline = time.tick_add(time.tick_now(), task.runtime.timeouts.response)
response := dispatch_request(task)

if !h2_queue_response(task, response) {
    request.failed = true
```

HTTP/3, `open.h3` (about 2627–2644) quotes a cast at 478 and `call_request_handler` at 513. In `http3_poll` the cast is line 547, `http3_create_request` is line 550, and `call_request_handler` is line 582. Rebuild that scene's line list from the current `http3_poll` through the handler call. Keep the three stops aimed at "read the pointer", "create the request", and "call the handler".

Offload, `defer.pool` and `resume.pool` (about 2695 and 2776). The file is `src/offload/response.odin`. Current identifiers:

- `start` at line 88 returns `async.Offload_Error`, not `pool.Error`
- `async.offload_submit_scoped` at line 102, not `pool.submit_scoped`
- `async.offload_poll` at line 132, not `pool.poll`
- `wake` at lines 79–81 calls `async.signal_wake`, not `signal.wake`

Replace those quoted lines with the current source text and the current line numbers. Keep each stop's explanation unless it names `pool`.

Upstream, `defer.surf` and `resume.surf` (about 2667 and 2745). `src/upstream/response.odin`:

- `state.dispatcher, state.build, state.lease = d, build, lease` is line 207, not 208. The following lines in that scene are one lower than the quotes. Re-read each quoted string and set its number to the line that contains that string.
- `state.wake, ok = async.signal_retain(io.wake)` is line 330. The scene quotes `signal.retain` at 331.
- `wake, _ := async.signal_retain(state.wake)` is line 276. The resume scene quotes `signal.retain` at 277.
- `async.signal_wake` is line 283. `async.signal_release` is line 285. The scene quotes `signal.wake` and `signal.release`.

`src/jsx/jsx.odin` `transform_jsx` starts at line 396. The architecture scene about line 2840 quotes it at 393. For each line in that scene, find the quoted text in the current file and store that line number. `compile_module(source, file, false, allocator, nil, source_map)` is line 404.

Do not edit a scene whose quoted text is still exactly the source at the quoted number. Checked at plan time and still matching: `open.h1` (`dispatch_request` at `src/core/server.odin` 1188–1193), the template-entry scene (`startPage` at `src/pages/template-entry.js` line 8), and the module-compile scene that quotes `transform_jsx(output, resolved, allocator)` at `src/modules/modules.odin` line 557. Re-check before skipping. If one of those has moved, update it the same way. Do not bulk-edit the rest of the file.

`docs/features.html`:

- The map entry `"README.md:53"` (about line 4260) quotes `` `krs install --frozen` into a private root, so it tests the locked ``. That sentence is `README.md` line 50. The walkthrough references the key at about line 1314 (`"README.md:53"`). Change the key and that reference to `README.md:50`. Search `README.md:53` in this file and update every occurrence. Do not change the quoted sentence.
- `"src/core/request.odin#match_route"` (about line 4678) has `"line": 168`. `match_route` starts at `src/core/request.odin` line 170. The excerpt text still matches the procedure. Set `"line"` to 170. If a second anchor points at 168 for this procedure, update it too.
- `"src/jsx/jsx.odin#transform_jsx"` in `currentFunctions` already says line 396 and the excerpt matches. Do not edit it.
- Other feature-library anchors whose quoted text still matches the file must not be edited. Do not re-stamp the whole map.

The scene arrays use a two-space indent inside the quoted source strings, not a tab. Match the neighboring entries when you replace a line. Do not reflow the HTML.

No test suite. Compiler is irrelevant. Do not run `odinfmt`.

## Commands you will need

| Purpose | Command | Expected on success |
| --- | --- | --- |
| Old offload names | `rg "pool\\.(Error|submit_scoped|poll|Notification)|signal\\.(retain|wake|release)" docs/architecture.html` | no matches |
| README anchor | `rg "README.md:53" docs/features.html` | no matches |
| match_route line | `rg "\"line\": 170" docs/features.html` | a match on the match_route entry |

## Scope

**In scope**

- `docs/architecture.html` — the scenes named above, plus any of the three "still matching" scenes that no longer match
- `docs/features.html` — the `README.md:53` key and the `match_route` line field

**Out of scope**

- `docs/system.html` and `docs/SABA_UI_ROADMAP.md` (plan 017)
- `docs/WEBTOOLS_DISTRIBUTION.md` (plan 025)
- Editing Odin or JavaScript source so the old line numbers become true
- Scenes whose quoted text still sits on the quoted line

## Git workflow

- Branch: `advisor/024-architecture-citations`
- One commit: `docs: architecture excerpts cite the current lines`
- Do not push.
- Do not mention an AI tool in the commit message. Do not add a Co-Authored-By or Generated-with trailer.

## Steps

### Step 1: Re-read, then replace

For each scene in "Current state", open the source file and the scene. Replace a line number when the quoted text now lives elsewhere. Replace the quoted text when the identifier changed (`pool.` to `async.offload_`, `signal.` to `async.signal_`). Keep the stop explanations, retargeted at the new line numbers.

Do not add the same offset to every number in the file.

**Verify**: the three rg checks in the table. Then pick one updated HTTP/2 line and one updated offload line and confirm the string at that number in the Odin file contains the quoted text.

### Step 2: features.html anchors

Update `README.md:53` to `README.md:50` everywhere in `docs/features.html`. Set the `match_route` entry's `"line"` to the current start of `match_route`. Leave `transform_jsx`'s `currentFunctions` entry alone if it already says 396 and the excerpt matches.

**Verify**: `rg "README.md:53" docs/features.html` prints nothing. `rg -n "match_route" -A 6 docs/features.html` shows `"line": 170` (or whatever line `match_route :: proc` is on now).

## Test plan

No runtime test. The rg checks plus one manual line comparison per updated scene are the verification. Do not open the HTML in a browser unless you want to; the check is textual.

## Done criteria

- [ ] `open.h2`, `open.h3`, both offload scenes, and both upstream scenes quote text that exists at those line numbers in the source
- [ ] `pool.Error`, `pool.submit_scoped`, `pool.poll`, and `signal.retain` / `signal.wake` / `signal.release` are gone from `docs/architecture.html`
- [ ] `README.md:53` is gone from `docs/features.html`; the key is the line that contains the frozen-install sentence
- [ ] `match_route`'s `"line"` is the procedure's current line
- [ ] Excerpts that already matched were not rewritten
- [ ] No source file under `src/` is modified
- [ ] `plans/README.md` status row updated

## STOP conditions

- A scene's quoted procedure no longer exists (`dispatch_request`, `http3_poll`, `offload_submit_scoped`, `transform_jsx`, `match_route`). Report it. Do not point the scene at a different feature.
- Updating one scene requires reflowing unrelated scenes to keep the walkthrough timings. Update line numbers and quoted source only.
- The README sentence is not the frozen-install sentence anymore. STOP and report the new line. Do not attach the key to a different sentence.

## Maintenance notes

These pages drift whenever the quoted procedures move. A reviewer should open one cited line per scene and see the quoted statement, not merely a nearby procedure. The sentence at architecture.html about line 2592 stays the policy.
