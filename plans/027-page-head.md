# Plan 027: A compiled page declares its own head

> **Executor instructions**: Follow this plan step by step. Run every
> verification command and confirm the expected result before moving to the
> next step. If anything in the "STOP conditions" section occurs, stop and
> report — do not improvise. When done, update the status row for this plan
> in `plans/README.md`.
>
> **Drift check (run first)**: `git diff --stat HEAD -- src/pages/build.odin src/saba.odin tests/unit/pages`
> Plan written against the commit that adds `Page_Host` and `RECOVERY_STYLE`. On a mismatch in the document `aprintf`, STOP.

## Status

- **Priority**: P1 (Mesa report, point 1; blocks adoption)
- **Effort**: M
- **Risk**: LOW-MED
- **Depends on**: none
- **Category**: feature
- **Executor**: `claude:opus`

## Why this matters

Saba writes the whole `<head>` of a compiled page. An application cannot add a stylesheet, `color-scheme`, a favicon, a font preload or a script that must run before first paint. Mesa's pilot loads its CSS from JavaScript, so the first paint shows the browser's default colours. Mesa also renders the document in one of several languages, so the head can differ per variant (for example a localized `<meta name="description">`).

## Current state

`src/pages/build.odin`, `prepare_templates`, builds each variant's document in one `fmt.aprintf`. The head is: charset, viewport, `<title>` from the template's `title` export, `RECOVERY_STYLE`, then `preload_tags(&linker, start)`. The whole document goes into the generation hash (`hash_generation_text`) and is prepared once per variant. Nothing is per request.

## Design (decided)

- `Template_Build.head: string`: HTML for every compiled page.
- `Compiled_Page.head: string`: HTML for this page, after the build's.
- `Template_Variant.head: string`: HTML for this variant, after the page's.
- Order inside `<head>`: charset, viewport, title, build head, page head, variant head, `RECOVERY_STYLE`, module preloads. Stylesheets and pre-paint scripts come before the module preloads, so they are discovered first.
- The text is trusted application configuration, like `recovery_label`, but it is markup, so it is not escaped. Refuse it at prepare time (log an error, return false), case-insensitively, if it contains `<title`, `<base`, `<meta charset`, `</head`, `<body` or `<html`, or if together the three heads exceed 64 KiB for one variant. Saba owns those elements.
- Nothing changes when all three are empty: the bytes must be identical to today's, so generation ids stay the same for existing apps.

## Steps

1. Add the three fields with comments that state the order and the refused elements.
2. Add `head_ok :: proc(text: string) -> bool` beside `module_url_ok`, and call it during validation for the build head once, and for each page and variant head.
3. Concatenate the three heads (`strings.concatenate`, with the prepare allocator) and add a `%s` before `RECOVERY_STYLE` in the document format.
4. Facade: `src/saba.odin` already re-exports `Template_Build`, `Compiled_Page` and `Template_Variant`. Nothing to add.
5. Tests in `tests/unit/pages/build_test.odin`:
   - All three heads appear in order, before the first `modulepreload`, and after `</title>`.
   - Two variants with different heads produce different documents. The generation id changes when a head changes.
   - Each refused element fails `prepare_pages`.
   - A build with no heads produces exactly the same document as before (compare against a document prepared without the fields).
6. Browser: in the template delivery fixture (`tests/fixtures/ui_template`), add `<style>body{background:rgb(1,2,3)}</style>` as the build head, and check the computed background before the entry runs.
7. Docs: add the fields to the compiled-pages section of README.md.

## Verification

`ODIN=... task test -- unit/pages -- -define:ODIN_TEST_THREADS=1` and `task test -- browser -- -define:ODIN_TEST_THREADS=1` pass.

## STOP conditions

- The prepared document for an app without heads changes by one byte.
- A head would need per-request content. That is point 2 of the report, and it is a separate design.

Commit: `feat(pages): a compiled page declares its own head`
