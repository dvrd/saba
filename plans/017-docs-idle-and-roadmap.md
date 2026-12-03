# Plan 017: The system page and the UI roadmap match the tree

> **Executor instructions**: Follow this plan step by step. Run every
> verification command and confirm the expected result before moving to the
> next step. If anything in the "STOP conditions" section occurs, stop and
> report — do not improvise. When done, update the status row for this plan
> in `plans/README.md` — unless a reviewer dispatched you and told you they
> maintain the index.
>
> **Drift check (run first)**: `git diff --stat 6eaa651..HEAD -- docs/system.html docs/SABA_UI_ROADMAP.md README.md`
> On a mismatch, STOP. Paste the replacement text below only where the live
> sentence is still the one quoted here.

## Status

- **Priority**: P3
- **Effort**: S
- **Risk**: LOW
- **Depends on**: none. Plan 009 may move `tests/unit/saba/jsx_test.odin`. Link whichever of the two paths exists.
- **Category**: docs
- **Planned at**: commit `6eaa651`, 2026-12-02
- **Executor**: `claude:haiku` — the replacement sentences are fixed; do not invent figures
- **Fallback executor**: `claude:sonnet`

## Why this matters

`docs/system.html` still tells an operator that an idle connection holds 74 KiB over TLS and 196 KiB on HTTP/2, and that HTTP/3 retries above a half-full table. The README and `http3.odin` say otherwise. The UI roadmap sends readers to `task test -- --package ui`, which selects nothing, and to a pull request that has already merged. After this plan those pages quote the current numbers and the current commands.

## Current state

Idle bytes, `README.md` lines 111–115:

> An idle connection holds nothing of that budget on plain HTTP/1.1, about 25 KiB over TLS and about 128 KiB on HTTP/2, plus under 1 KiB for each further stream an HTTP/2 connection has had open at once. The default budget therefore has room for about 10500 idle TLS connections or 2000 idle HTTP/2 connections.

`docs/system.html` line 645 still says: "An idle connection holds about 74 KiB of the server's 256 MiB over TLS and about 196 KiB on HTTP/2."

HTTP/3 Retry, `README.md` lines 136–140 and `src/core/http3.odin` lines 171–175: without tokens the listener keeps its own Retry key and challenges a new connection when the table is under pressure; `retry_above` of -1 turns that off. With tokens, `retry_above` is the threshold and the default is half the table. `docs/system.html` line 391 says "Retry above half full".

`docs/system.html` line 337, inside the async box: "websocket (next tag)". Line 660 already says the RFC 6455 codec ships as `shared:async/websocket`. `src/websocket/websocket.odin` line 5 imports `shared:async/websocket`.

`docs/system.html` line 542 (the FIG. 06 description) says "page-entry and attach check every marker". Line 609 says "2 page-entry · attach" and the next line says the step checks the generation. The check is `src/pages/template-entry.js` lines 8–12 (`host.dataset.generation`). `src/modules/page-entry.js` does not check a generation. `src/pages/build.odin` line 23 loads `template-entry.js`, and line 343 imports `startPage` from it. Line 345 of `system.html` lists `page-entry.js` in the browser-runtime strip. That file still exists. Leave the strip.

`docs/SABA_UI_ROADMAP.md`:

- Line 5 already says the browser tests run in Chromium, Firefox, and WebKit, and that Safari itself is not exercised. Leave line 5.
- Line 30 links `tests/distribution/lock_test.odin`. The file is `tests/unit/distribution/lock_test.odin`.
- Line 36 says "No other browser engine is supported by the suite" and documents `task test -- --package ui` and `task test -- --package ui_store`. `tests/run.odin` selects a kind or a suite path (`unit/core`, `browser`, `e2e/ui_store`). There is no `--package ui`.
- `tests/README.md` lines 17 and 64–66, and `tests/browser/engines.odin` lines 11–18, run Firefox and WebKit through Playwright. Benchmarks stay on Chromium.
- Line 52 points at `https://github.com/dvrd/saba/pull/1` for slot-window performance and browser coverage. That pull request merged as v0.2.0 (`5c073c5`). Slot-window performance stays open. Playwright WebKit does not restore the back/forward cache (`tests/browser/browser_test.odin` lines 456–459). That is not a new engine project.
- Lines 20 and 60 link `tests/unit/saba/jsx_test.odin`.

Do not copy protocol numbers from memory. The sentences below are the ones to paste. Do not edit `README.md`.

## Commands you will need

| Purpose | Command | Expected on success |
| --- | --- | --- |
| Old figures gone | `rg "74 KiB|196 KiB|next tag|--package ui" docs/system.html docs/SABA_UI_ROADMAP.md` | no matches |
| New idle figure | `rg "about 25 KiB" docs/system.html` | one match |
| Commands | `rg "task test -- browser" docs/SABA_UI_ROADMAP.md` | one match |

No test suite. These are documentation files.

## Scope

**In scope**

- `docs/system.html` — the sentences named below, and no other diagram
- `docs/SABA_UI_ROADMAP.md` — the lines named below

**Out of scope**

- `README.md`
- `docs/architecture.html` and `docs/features.html` (plan 024)
- `docs/WEBTOOLS_DISTRIBUTION.md` (plan 025)
- Rewriting the roadmap's milestone list or its benchmark numbers
- `src/jsx/closed.odin` slot windows

## Git workflow

- Branch: `advisor/017-docs-idle-and-roadmap`
- One commit: `docs: idle bytes and the test commands match the tree`
- Do not push.
- Do not mention an AI tool in the commit message. Do not add a Co-Authored-By or Generated-with trailer.

## Steps

### Step 1: system.html

Replace only these strings.

Line 645, the idle clause. Replace:

`An idle connection holds about 74 KiB of the server's 256 MiB over TLS and about 196 KiB on HTTP/2.`

with:

`An idle connection holds about 25 KiB of the server's 256 MiB over TLS and about 128 KiB on HTTP/2, plus under 1 KiB for each further HTTP/2 stream. That budget has room for about 10500 idle TLS connections or about 2000 idle HTTP/2 connections.`

Leave the rest of the table cell.

Line 391. Replace `Retry above half full` with `Retry under pressure; half full with tokens`.

Line 337. Replace `websocket (next tag)` with `websocket, shipped in async`.

FIG. 06 description (line 542). Replace `page-entry and attach check every marker` with `template-entry and attach check the generation and every marker`.

Line 609. Replace `2 page-entry · attach` with `2 template-entry · attach`. Leave the following line that says the step checks the generation.

Do not remove `page-entry.js` from the browser-runtime strip on line 345.

**Verify**: `rg "74 KiB|196 KiB|next tag" docs/system.html` prints nothing. `rg "about 25 KiB" docs/system.html` prints the new cell. `rg "template-entry" docs/system.html` prints the two edits.

### Step 2: SABA_UI_ROADMAP.md

Line 30. Replace `tests/distribution/lock_test.odin` with `tests/unit/distribution/lock_test.odin`.

Lines 20 and 60. If `tests/unit/jsx/jsx_test.odin` exists, link that. If it does not, leave `tests/unit/saba/jsx_test.odin`.

Replace the test-entry paragraph that contains `--package ui` (line 36) with:

`Run task test with Odin and Krs on PATH. Each run copies the checkout into a temporary directory, then uses krs install --frozen with the project lock in a fresh Odin root. In the Krs user config, set source_directories to the parent of the tagged local Webtools repositories listed in the lock. For Kessel use the tagged checkout or configure libs.kessel with {"source":"github","target":"dvrd/kessel"}. For development, --shared PATH or WEBTOOLS_SHARED explicitly selects an existing collection. The browser suite looks for Google Chrome or Chromium in /Applications on macOS and otherwise runs chromium from PATH, or accepts a Chromium-based executable via SABA_CHROME. Firefox and WebKit run the same suite through Playwright. Benchmarks stay on Chromium. Safari itself is not exercised. Playwright's WebKit build does not restore the back/forward cache; that is a limit of the test browser, not a request for another engine. task test -- browser runs the browser suite. task test -- e2e/ui_store exercises real server crashes and competing writes against SQLite. task test -- unit/distribution checks the lock.`

Keep the three links that already end that paragraph (`Dependency lock`, `Taskfile`, `Test runner`).

Replace the sentence on line 52 that points at `dvrd/saba#1` with:

`Slot-window performance is still open. Browser coverage beyond Chromium is Firefox and WebKit through Playwright, in tests/browser. Pull request 1 merged as v0.2.0.`

Leave the rest of that paragraph, including the sentence that build generations do not carry source maps.

**Verify**: `rg "\\-\\-package ui|dvrd/saba#1|tests/distribution/lock_test" docs/SABA_UI_ROADMAP.md` prints nothing. `rg "task test -- browser|task test -- e2e/ui_store|task test -- unit/distribution" docs/SABA_UI_ROADMAP.md` prints those three commands. `rg "Slot-window performance is still open" docs/SABA_UI_ROADMAP.md` prints the new sentence.

## Test plan

No runtime test. The rg checks are the verification. Do not restyle either document.

## Done criteria

- [ ] `docs/system.html` no longer says 74 KiB, 196 KiB, "Retry above half full", or "websocket (next tag)"
- [ ] The generation check is attributed to template-entry
- [ ] `page-entry.js` remains in the browser-runtime strip
- [ ] The roadmap no longer documents `--package ui` or pull request 1 as open browser coverage
- [ ] Slot-window performance is still described as open
- [ ] The JSX test link points at a file that exists
- [ ] No files outside the in-scope list are modified
- [ ] `plans/README.md` status row updated

## STOP conditions

- A quoted sentence is no longer in the file. Do not search-and-replace a fragment that now sits in a different claim.
- `README.md` lines 111–115 no longer say about 25 KiB and about 128 KiB. STOP and report the new figures. Do not invent a third number.
- The edit would rewrite a diagram other than the two text nodes named above.

## Maintenance notes

Idle ceilings in code are slack above a measured size. Do not "correct" this page back to a measured byte. HTTP/3 zero on retry, request-idle, response min-rate, and unproductive frames means the engine default. This page does not need those sentences; the README already has them.
