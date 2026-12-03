# Plan 026: A development rebuild does not compress the linker input

> **Executor instructions**: Follow this plan step by step. Run every
> verification command and confirm the expected result before moving to the
> next step. If anything in the "STOP conditions" section occurs, stop and
> report — do not improvise. When done, update the status row for this plan
> in `plans/README.md` — unless a reviewer dispatched you and told you they
> maintain the index.
>
> **Drift check (run first)**: `git diff --stat 6eaa651..HEAD -- src/application/application.odin src/modules/modules.odin src/pages/pages.odin src/pages/build.odin src/core/content_coding.odin tests/unit/modules tests/unit/pages`
> On a mismatch, STOP.

## Status

- **Priority**: P2
- **Effort**: M
- **Risk**: MED
- **Depends on**: none
- **Category**: perf
- **Planned at**: commit `6eaa651`, 2026-12-02
- **Executor**: `claude:sonnet` — one flag on module prepare, and the development page generation uses the dynamic Brotli level
- **Fallback executor**: `codex`

## Why this matters

A development rebuild compiles every module, Brotli-encodes each one at the prepared level, then the page linker keeps only `rep.body` and throws the encodings away. The page generation encodes the linked output again. With no archive directory it also clones the previous generation's identity, gzip, and Brotli bytes into the new arena before destroying the old one. This plan stops the rebuild from compressing linker input, and it compresses the development generation at the dynamic Brotli level. Production startup encoding stays. The arena clone stays.

## Current state

`src/application/application.odin` `rebuild_pages` (about 331–371):

```odin
mounts, ok := modules_api.prepare_module_mounts(state.config.modules, false, allocator, state.config.module_limits)
// ...
next, ready := pages_api.prepare_pages(state.config.pages, true, allocator, mounts)
```

The `false` is `development`. In `prepare_module_mounts` (`src/modules/modules.odin` about 405–474):

```odin
if !development && !compile_module_directory(&prepared[index], allocator, l, &counts) {
    return nil, false
}
```

`development == true` skips `compile_module_directory`. Do not pass `true` from `rebuild_pages`. The rebuild must still compile JSX.

`compile_module_directory` calls `assets.prepare_encoded_representation` (about 586–591) at the default level. `BROTLI_PREPARED_LEVEL` is 11 (`src/core/content_coding.odin` line 20). Gzip in `encode_smaller` uses `GZIP_PREPARED_LEVEL` (Best) and ignores the level argument (line 62). Do not change `encode_smaller`.

The linker (`src/pages/build.odin` about 208–213) copies `string(rep.body)` into `linker.input` and does not read `rep.gzip` or `rep.brotli`.

`prepare_pages` (`src/pages/pages.odin` line 37) takes `development: bool` and calls `prepare_templates` without passing it. `prepare_templates` (build.odin line 179) then encodes HTML and linked JavaScript at the default level (about 416 and 426):

```odin
doc.variants[document.language], _ = assets.prepare_encoded_representation(
    transmute([]u8)html,
    "text/html; charset=utf-8",
    allocator,
)
// ...
build.files[fmt.aprintf("%s%s%s", BUILD_PATH, id, key)], _ = assets.prepare_encoded_representation(
    transmute([]u8)source,
    build_content_type(key),
    allocator,
)
```

`BROTLI_DYNAMIC_LEVEL` is 4 (content_coding.odin line 19).

Other `prepare_module_mounts` callers must keep encoding. In particular `application.odin` about line 134 (startup, `config.development`) and about line 141 (`false`, the production build modules). Only `rebuild_pages` passes the new flag.

The clone of the previous generation (application.odin about 347–371) is out of scope. Do not remove it. `RETAINED_BROTLI_LEVEL` (5) is the archive level, not this path.

`prepare_encoded_representation`'s `level` parameter already exists. Pass it by name.

Tabs. No whole-file `odinfmt`. Compiler: `/Users/kakurega/dev/oss/Odin/odin`. If it is missing, STOP.

## Commands you will need

| Purpose | Command | Expected on success |
| --- | --- | --- |
| Modules and pages | `ODIN=/Users/kakurega/dev/oss/Odin/odin task test -- unit/modules unit/pages -- -define:ODIN_TEST_THREADS=1` | exit 0 |
| Rebuild flag | `rg "encode = false" src/application/application.odin` | one match, inside `rebuild_pages` |
| Dynamic level | `rg "BROTLI_DYNAMIC_LEVEL" src/pages/build.odin` | matches on the development branch of both generation encodes |

## Scope

**In scope**

- `src/modules/modules.odin` — an encode flag on `prepare_module_mounts` and `compile_module_directory`
- `src/application/application.odin` — the `rebuild_pages` call only
- `src/pages/pages.odin` and `src/pages/build.odin` — pass `development` into `prepare_templates` and use it at the two generation encodes
- `tests/unit/modules/` — one test that the flag stores identity

**Out of scope**

- Passing `development = true` to `prepare_module_mounts` from `rebuild_pages`
- `encode_smaller` and gzip's prepared level
- The arena clone at `application.odin` about 347–371
- `RETAINED_BROTLI_LEVEL` and `late_build_file` (plan 013)
- Startup calls at `application.odin` about 134 and 141
- Benchmarks

## Git workflow

- Branch: `advisor/026-dev-rebuild-encoding`
- One commit: `perf(pages): a development rebuild does not compress linker input`
- Do not push.
- Do not mention an AI tool in the commit message. Do not add a Co-Authored-By or Generated-with trailer.

## Steps

### Step 1: Identity-only linker input

Add `encode := true` after the defaulted `limits` parameter of `prepare_module_mounts`. Odin requires a default on every parameter after the first defaulted one. Thread `encode` into `compile_module_directory`.

When `encode` is false, store the module with `assets.prepare_representation` and set `prepared = true`. Do not call `prepare_encoded_representation`. The body is what the linker reads. `prepared = true` keeps a later serve of that cache from compressing it again at request time.

When `encode` is true, keep the current `prepare_encoded_representation` call.

In `rebuild_pages`, change only the `prepare_module_mounts` call so it passes `encode = false`. Leave the `false` development argument as `false`.

**Verify**: `rg "encode = false" src/application/application.odin` matches once, in `rebuild_pages`. `rg "prepare_module_mounts" src/application/application.odin` shows the startup calls without `encode = false`. If your edit would replace `false` with `true` as the development argument, STOP. That skips compilation.

### Step 2: Dynamic Brotli for the development generation

`prepare_pages` already has `development`. Pass it into `prepare_templates` as `development := false` so other callers stay on the prepared level.

At the two `prepare_encoded_representation` calls around lines 416 and 426, pass `level = core.BROTLI_DYNAMIC_LEVEL` when `development` is true. When it is false, omit `level` so the default remains `BROTLI_PREPARED_LEVEL`.

Do not pass a gzip level. `encode_smaller` ignores it and uses Best. Leave that function alone.

**Verify**: `rg "BROTLI_DYNAMIC_LEVEL" src/pages/build.odin` shows both generation encodes on the development branch, and a production call without that argument still exists for `development == false`.

### Step 3: Test the flag

Add a test in `tests/unit/modules/` next to `serving_test.odin` (`package` as that file's package). Prepare one small compressible module twice: default `encode` true, and `encode = false`.

The default mount's JavaScript representation has a non-nil `brotli.body` or `gzip.body` when the source is at least `core.GZIP_MIN_BYTES` (1024). Use a source larger than that and smaller than 1 MiB, with a text content type the encoder accepts (the compiler output is `text/javascript`).

The `encode = false` mount stores the same source text in `body` and has nil `gzip.body` and nil `brotli.body`.

Do not assert a byte size for level 4 versus level 11. Level 4 is not observable from the outside without decoding internals. The rg check in Step 2 is the development-generation check.

**Verify**: `task test -- unit/modules unit/pages` exits 0.

## Test plan

One modules test, two mounts, as in Step 3. Existing page tests cover a development build still serving. Do not add a timing test.

## Done criteria

- [ ] `rebuild_pages` still calls `prepare_module_mounts` with `development = false` and with `encode = false`
- [ ] `encode = false` stores identity bytes and no gzip or Brotli variant
- [ ] Startup `prepare_module_mounts` calls do not pass `encode = false`
- [ ] A development `prepare_templates` passes `BROTLI_DYNAMIC_LEVEL` at both generation encodes
- [ ] A production `prepare_templates` still uses the default prepared level
- [ ] `encode_smaller` and the arena clone are unmodified
- [ ] `task test -- unit/modules unit/pages` exits 0
- [ ] No files outside the in-scope list are modified
- [ ] `plans/README.md` status row updated

## STOP conditions

- The way to skip the discarded encodings is to pass `development = true` into `prepare_module_mounts`. That skips JSX compilation. STOP.
- `prepare_representation` cannot represent the module body the linker assigns to `linker.input`. STOP and report. Do not keep calling `prepare_encoded_representation` and deleting the variants.
- `encode_smaller` would have to grow a gzip-level parameter for this plan. Do not change it. Brotli is the level this plan switches.
- A step's verification fails twice after a reasonable fix attempt.

## Maintenance notes

`encode = false` is for linker input during a rebuild, not for modules the server serves as precompressed files. A reviewer should check the startup call at `application.odin` about line 141 still encodes. The previous-generation clone in `rebuild_pages` still copies gzip and Brotli bytes; that cost is a lifetime question and was left out on purpose. `RETAINED_BROTLI_LEVEL` remains the archive level.
