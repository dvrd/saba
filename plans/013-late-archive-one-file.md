# Plan 013: A late build archive encodes the file that was requested

> **Executor instructions**: Follow this plan step by step. Run every
> verification command and confirm the expected result before moving to the
> next step. If anything in the "STOP conditions" section occurs, stop and
> report — do not improvise. When done, update the status row for this plan
> in `plans/README.md` — unless a reviewer dispatched you and told you they
> maintain the index.
>
> **Drift check (run first)**: `git diff --stat 6eaa651..HEAD -- src/pages/build.odin src/assets/assets.odin tests/unit/pages/archive_test.odin`
> If any in-scope file changed since this plan was written, compare the
> "Current state" excerpts against the live code before proceeding; on a
> mismatch, treat it as a STOP condition.

## Status

- **Priority**: P2
- **Effort**: M
- **Risk**: MED
- **Depends on**: none
- **Category**: perf
- **Planned at**: commit `6eaa651`, 2026-12-02
- **Executor**: `claude:sonnet` — one request-path loop, with the representation type already able to hold an identity body
- **Fallback executor**: `codex`

## Why this matters

A request for a build generation this process did not prepare calls `late_build_file` on the request thread, under `late.mu`. That function Brotli-encodes every file in the archive at `RETAINED_BROTLI_LEVEL` before it returns the one URL the client asked for. One cache miss therefore compresses a whole retired generation while every other late lookup waits. After this plan, the miss encodes the requested file only. The other files stay identity bytes until a later request asks for one of them, and that request encodes that one file.

## Current state

`src/pages/build.odin` `late_build_file` (about lines 793–857) holds `late.mu` for the whole load. On a cache miss it reads one archive, then:

```odin
for key, previous in archive.files {
    owned_url := fmt.aprintf("%s%s%s", BUILD_PATH, id, key, allocator = storage)
    source, clone_err := strings.clone(previous, storage)
    // ...
    late.files[owned_url], _ = assets.prepare_encoded_representation(
        transmute([]u8)source,
        build_content_type(key),
        storage,
        level = assets.RETAINED_BROTLI_LEVEL,
    )
}
```

`serve_build_asset` (about 868–870) calls `late_build_file` only when `cache.build.files` does not contain the path.

`src/assets/assets.odin`:

- `Prepared_Representation` has `body`, optional `gzip` and `brotli`, and `prepared`. An unencoded body is representable: `body` set, both variants nil.
- `prepare_representation` fills `body` and the identity tag and leaves `prepared` false.
- `prepare_encoded_representation` sets `prepared` true and adds a variant only when it is smaller than the original.
- `prepared_representation_response` sets `response.uncoded = representation.prepared`. Identity with `prepared == true` is served as identity and is not compressed again by `content_coding_prepare`.
- `RETAINED_BROTLI_LEVEL` is 5. The startup loop around `build.odin:688` uses that level for archives loaded during preparation. Leave that loop alone.

`tests/unit/pages/*.odin` are `package saba_pages_test`. Do not add a `package saba_pages` file beside them. `odin test` compiles one package per directory.

Tabs. Do not run `odinfmt` on a whole file. The compiler, when this plan was written, is `/Users/kakurega/dev/oss/Odin/odin`. If that binary is missing, STOP. Do not use upstream `odin`.

## Commands you will need

| Purpose | Command | Expected on success |
| --- | --- | --- |
| Page suites | `ODIN=/Users/kakurega/dev/oss/Odin/odin task test -- unit/pages -- -define:ODIN_TEST_THREADS=1` | exit 0 |
| Encode-once check | the Python in Step 2 | exit 0 |

`task test` copies the checkout and does not modify the working tree.

## Scope

**In scope**

- `src/pages/build.odin` — `late_build_file` and fields on `Late_Generations` it needs
- `tests/unit/pages/archive_test.odin` — one client-visible regression

**Out of scope**

- The preparation loop around `build.odin:688` (startup, not a request miss)
- `RETAINED_BROTLI_LEVEL` — do not lower it
- `src/assets/assets.odin` — do not change `prepare_encoded_representation`
- Moving this work onto the offload pool, or spawning a thread
- `src/application/application.odin` archive cloning

## Git workflow

- Branch: `advisor/013-late-archive-one-file`
- One commit: `perf(pages): a late archive encodes the file that was requested`
- Do not push or open a PR.
- Do not mention an AI tool in the commit message. Do not add a Co-Authored-By or Generated-with trailer.

## Steps

### Step 1: Encode one file per late lookup

`Prepared_Representation` can represent an unencoded body. Do not STOP for that.

On `Late_Generations`, add a map from URL to bool, allocated with the same arena allocator as `late.files`, meaning "stored as identity, not yet passed through `prepare_encoded_representation`".

In `late_build_file`, still under the existing mutex:

- A URL already in `late.files` and not in that map returns the stored value, as today.
- A URL in the map is encoded now: call `assets.prepare_encoded_representation` on its existing `body` at `level = assets.RETAINED_BROTLI_LEVEL`, store that result, and remove the URL from the map. The input body stays allocated in the arena. Do not `delete` it.
- A miss that reads an archive stores every file except the requested URL with `assets.prepare_representation`, then sets `prepared = true` on that value and records the URL in the map. The requested URL is stored with `assets.prepare_encoded_representation` at `RETAINED_BROTLI_LEVEL` and is not recorded in the map.

A file that encodes to nothing larger-or-equal still leaves the map, so a later request does not compress it again.

Do not encode the whole archive on the miss. Do not drop `prepared = true` on the identity copies: `prepared_representation_response` would otherwise let `content_coding_prepare` compress them at the dynamic level.

**Verify**: `late_build_file` still returns `(rep, found)` for the requested URL, and `serve_build_asset` is unchanged aside from what `late_build_file` now stores.

### Step 2: Lock the shape and the client-visible contract

Add a case to `tests/unit/pages/archive_test.odin`, beside the existing `serve_build_asset` cases. Use a retired archive that contains at least two compressible text files. Request each URL with `Accept-Encoding: br`. Each response is Brotli and decodes to that file. A request with no `Accept-Encoding` is identity for a file that was already encoded. Follow the fixture style already in that file.

Then run:

```sh
python3 -c "
import pathlib
text = pathlib.Path('src/pages/build.odin').read_text()
start = text.index('late_build_file ::')
end = text.index('serve_build_asset ::')
body = text[start:end]
assert body.count('prepare_encoded_representation') == 1, body.count('prepare_encoded_representation')
assert 'prepare_representation' in body
"
```

Exit 0. The single `prepare_encoded_representation` call is the per-URL encode, not a call inside the `for key, previous in archive.files` loop. `prepare_representation` is the call for the other files.

**Verify**: `ODIN=/Users/kakurega/dev/oss/Odin/odin task test -- unit/pages -- -define:ODIN_TEST_THREADS=1` exits 0.

## Test plan

- New archive case: two compressible files, each requested URL comes back encoded, identity is still available after an encoded sibling was stored.
- The Python check above is the proof that a miss does not encode every file. The page tests are black-box and cannot see `late.files`.

## Done criteria

- [ ] A late miss calls `prepare_encoded_representation` for the requested URL only
- [ ] Other files from that archive are stored as identity with `prepared == true` and encoded on the later request that names them
- [ ] The startup loop around line 688 is unchanged
- [ ] `RETAINED_BROTLI_LEVEL` is still 5
- [ ] `task test -- unit/pages` exits 0
- [ ] No files outside the in-scope list are modified (`git status`)
- [ ] `plans/README.md` status row updated

## STOP conditions

- The code at the locations in "Current state" does not match the excerpts.
- `prepare_representation` no longer fills `body`, or `prepared_representation_response` no longer sets `uncoded` from `prepared`.
- The only way to remember "not yet encoded" is a new field on `Prepared_Representation`. Do not change that struct. Use the side map.
- A step's verification fails twice after a reasonable fix attempt.
- The fix appears to require touching an out-of-scope file.

## Maintenance notes

The mutex is still held across the one encode. A generation with one huge file still stalls other late lookups for that encode. Do not "fix" that by encoding on the HTTP/3 listener or by adding a thread pool. The startup retain path is a different cost and stays at level 5.
