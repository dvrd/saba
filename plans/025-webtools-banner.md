# Plan 025: The distribution note says it is not this tree's import map

> **Executor instructions**: Follow this plan step by step. Run every
> verification command and confirm the expected result before moving to the
> next step. If anything in the "STOP conditions" section occurs, stop and
> report — do not improvise. When done, update the status row for this plan
> in `plans/README.md` — unless a reviewer dispatched you and told you they
> maintain the index.
>
> **Drift check (run first)**: `git diff --stat 6eaa651..HEAD -- docs/WEBTOOLS_DISTRIBUTION.md src/core/response.odin src/core/http2.odin src/core/http3.odin`
> On a mismatch, STOP. Do not rewrite the catalog from this plan if the
> three Saba rows have already been corrected.

## Status

- **Priority**: P3
- **Effort**: S
- **Risk**: LOW
- **Depends on**: none. The roadmap link fix is plan 017, not this file.
- **Category**: docs
- **Planned at**: commit `6eaa651`, 2026-12-02
- **Executor**: `claude:haiku` — a banner and three table cells, pasted as written
- **Fallback executor**: `claude:sonnet`

## Why this matters

`docs/WEBTOOLS_DISTRIBUTION.md` calls itself a current inventory dated 2026-11-09 and places the HTTP codecs at `shared:http`. This tree imports `shared:async/http`, `shared:async/http/v2`, and `shared:async/http/v3`. The Saba rows also describe `shared:saba/core` as a lean HTTP/1 listener and list a `shared:saba/paths` package that does not exist. A reader who follows the note will not find the packages this repository builds. A banner and those three cells are enough. The rest of the note is someone else's catalog.

## Current state

Line 3: "Current implementation inventory, 2026-11-09."

Lines 46–54 and 69–70 place codecs at `shared:http` and `shared:http/v1`, `v2`, and `v3`. Do not rewrite those rows. The banner tells the reader they are not this tree.

This tree's imports:

- `src/core/response.odin` imports `shared:async/http` and `shared:async/http/v1`
- `src/core/http2.odin` imports `shared:async/http/v2`
- `src/core/http3.odin` imports `shared:async/http/v3`

`src/core` contains `http2.odin` and `http3.odin`. It is not HTTP/1 only.

There is no `src/paths` directory and no `shared:saba/paths` import in this repository.

The Saba rows, lines 80–82:

```markdown
| `shared:saba/application` | Database-free composition of core, assets, modules, pages and development. Applications register core handlers and configure reusable routing/reload infrastructure directly. |
| `shared:saba/core` | Lean HTTP/1 task/listener with optional native TLS 1.3, routing, request/response lifecycle, keep-alive, deadlines, observability and drain. It reuses HTTP codecs and shared async; it imports no auth/database/assets/pages/JSX implementation. |
| `shared:saba/assets`, `modules`, `pages`, `jsx`, `paths` | Import-selected asset/module/page preparation, transformations and path utilities. Filesystem/transform work keeps its documented latency/ownership policy. |
```

Leave the auth rows, the Mesa sentences, the `ci/` sentences, and the `shared:http` rows. Plan 017 edits `docs/SABA_UI_ROADMAP.md`, not this file.

## Commands you will need

| Purpose | Command | Expected on success |
| --- | --- | --- |
| Banner | `rg "not this tree's import map" docs/WEBTOOLS_DISTRIBUTION.md` | one match |
| paths gone from the Saba row | `rg "jsx\`, \`paths\`" docs/WEBTOOLS_DISTRIBUTION.md` | no matches |
| HTTP/1-only claim gone | `rg "Lean HTTP/1" docs/WEBTOOLS_DISTRIBUTION.md` | no matches |
| Catalog otherwise intact | `rg "shared:auth/core" docs/WEBTOOLS_DISTRIBUTION.md` | one match |

No test suite.

## Scope

**In scope**

- `docs/WEBTOOLS_DISTRIBUTION.md` — the banner at the top and the three Saba rows at lines 80–82

**Out of scope**

- The `shared:http`, `shared:surf`, `shared:aws`, auth, Mesa, and `ci/` sections
- Renaming imports in `src/`
- `docs/SABA_UI_ROADMAP.md`

## Git workflow

- Branch: `advisor/025-webtools-banner`
- One commit: `docs: the distribution note is not this tree's import map`
- Do not push.
- Do not mention an AI tool in the commit message. Do not add a Co-Authored-By or Generated-with trailer.

## Steps

### Step 1: Banner

Immediately after the line "Current implementation inventory, 2026-11-09.", add this paragraph:

```markdown
This note is not this tree's import map. Saba imports HTTP codecs as `shared:async/http`, `shared:async/http/v2`, and `shared:async/http/v3`. The `shared:http` rows below describe an older layout.
```

Leave the date and the Linear link.

### Step 2: Three Saba rows

Replace the `shared:saba/core` cell's description with:

`HTTP/1, HTTP/2, and HTTP/3 task and listener, with optional TLS, routing, request and response lifecycle, keep-alive, deadlines, observability, and drain. It uses the async HTTP codecs. It does not import auth, a database, assets, pages, or JSX.`

Replace the next row's import cell so it no longer lists `paths`:

`` `shared:saba/assets`, `modules`, `pages`, `jsx` ``

Replace that row's description with:

`Import-selected asset, module, and page preparation, and the JSX transform. There is no shared:saba/paths package in this tree. Filesystem and transform work keeps its documented latency and ownership policy.`

Do not edit `shared:saba/application` beyond leaving it as it is. Do not edit any later row.

**Verify**: the four commands in the table. `git diff --stat -- docs/WEBTOOLS_DISTRIBUTION.md` shows one file. `rg "OKAMI-108|shared:auth/core|shared:http/v3" docs/WEBTOOLS_DISTRIBUTION.md` still matches.

## Test plan

No runtime test. The rg checks are the verification.

## Done criteria

- [ ] The banner is the paragraph in Step 1, placed under the date line
- [ ] `shared:saba/core` is described as HTTP/1, HTTP/2, and HTTP/3
- [ ] The package list no longer includes `paths`
- [ ] Auth, Mesa, `ci/`, and the `shared:http` rows are unchanged
- [ ] No other file is modified
- [ ] `plans/README.md` status row updated

## STOP conditions

- The three Saba rows are no longer next to each other or no longer say "Lean HTTP/1" and `paths`. Report the new text. Do not rewrite a different section to compensate.
- The edit would change a `shared:http` row, an auth row, or a Mesa sentence.

## Maintenance notes

This file will stay wrong as a catalog on purpose. The banner is the correction. A replacement inventory is a separate document, not a continuation of this plan.
