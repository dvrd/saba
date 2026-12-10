# Plan 028: A page that fails to compile answers 503 on its own

> **Executor instructions**: Follow this plan step by step. Run every
> verification command and confirm the expected result before moving to the
> next step. If anything in the "STOP conditions" section occurs, stop and
> report — do not improvise. When done, update the status row for this plan
> in `plans/README.md`.
>
> **Drift check (run first)**: `git diff --stat HEAD -- src/pages src/application/application.odin tests/unit/pages`
> On a change to `prepare_templates` or `serve_document` since this plan, re-read both before step 1.

## Status

- **Priority**: P1 (Mesa report, point 9; blocks adoption)
- **Effort**: M
- **Risk**: MED (it changes what a broken deploy does)
- **Depends on**: 027 only if both touch the variant loop at the same time; otherwise none
- **Category**: robustness
- **Executor**: `claude:opus`

## Why this matters

In `prepare_templates` (`src/pages/build.odin`), every failure does `log.errorf` and `return false`, and the server does not start. One page with a JSX error takes down every route, including the API, which has nothing to do with it. Mesa wants that page logged and its route answering 503 while everything else serves.

## Two kinds of failure

| Kind | Examples in `prepare_templates` | After this plan |
|---|---|---|
| Configuration | invalid or duplicate path, ambiguous routes, revalidate without Vary, no variants, missing language or recovery label, bad module URL, generated module collision, page/variant/byte limits | Still fatal. These are programming errors in the Odin code that the next build would also hit. |
| Content | `assets.read_limited` of `source_file`, `jsx.compile_page_template`, `link_module` | The page is marked failed when `Template_Build.isolate_page_failures` is true. Otherwise fatal, as now. |

Opt-in is the decision for now: a strict deploy that refuses to start stays the default. If the operator wants isolation by default, flip it at step 1 and say so in the commit.

## Steps

1. Add `isolate_page_failures: bool` to `Template_Build`, with a comment naming the content failures above.
2. Add `failed: bool` to `Compiled_Document`. When isolation is on and a content failure hits any variant, log at error level (keep today's message, and add "; the route answers 503"), skip the rest of that page's variants, drop its pending documents, and record the pattern as failed. The route must still be registered in `configs`, so it answers 503 instead of matching a fallback or 404.
3. Linker state: before linking a page, check whether a failed `link_module` can leave partial entries in `linker.input` or `linker.output`. If it can, remove the page's own generated keys (`view`, `start`) and any outputs only that page reached. If that can't be done cleanly, STOP (see below).
4. Hash the failed patterns into the generation id (`hash_text(&hasher, "failed:" + pattern)` in sorted order), so a fix always names a new generation.
5. `serve_document`: if `doc.failed`, return 503 with `Cache-Control: no-store`, `Retry-After: 60`, `Content-Type: text/plain; charset=utf-8`, `assets.NOSNIFF`, body `Service Unavailable`. Run `authorize` first, so a failed private page does not reveal itself to an unauthorized caller.
6. Development (`rebuild_pages` in `src/application/application.odin`): with isolation, a rebuild that only has page failures is ready and replaces the previous build. The developer sees the 503 and the log. Without isolation, behaviour stays as it is.
7. Tests in `tests/unit/pages/build_test.odin`:
   - Two pages, one with a JSX syntax error, isolation on: prepare succeeds, the good page serves 200, the broken route serves 503 with the headers above, and an unauthorized request to the broken route gets the denial.
   - The same with isolation off: prepare fails.
   - A configuration error with isolation on still fails prepare.
   - Fixing the broken page changes the generation id.
   - An unreadable `source_file` is isolated the same way.
8. README.md: document the field and the two kinds of failure.

## Verification

`task test -- unit/pages`, `task test -- integration/core` and `task test -- browser` pass with `-define:ODIN_TEST_THREADS=1`.

## STOP conditions

- `link_module` failure leaves shared linker state (a module another page imports) half-written and there is no clean way to roll it back.
- Module mount compilation (`compile_module_directory` in `src/modules/modules.odin`) is also asked to isolate. That is a different failure (a module shared by many pages) and needs its own plan.

Commit: `feat(pages): a page that fails to compile answers 503 instead of stopping the server`
