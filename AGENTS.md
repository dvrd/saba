# Agents

Saba is an Odin HTTP/1.1, HTTP/2 and HTTP/3 server and a build-time JSX UI. It builds only with the dvrd Odin fork, not upstream Odin.

## Toolchain

- Compiler: set `ODIN` to the dvrd fork. On this machine that is `/Users/kakurega/dev/oss/Odin/odin` when that binary exists.
- Dependencies: `krs install --frozen` from `.krs/packages.json`. Do not edit that lock unless the operator asked.
- Tests: `ODIN=... task test -- <selector> -- -define:ODIN_TEST_THREADS=1`
- Vet: `ODIN=... task vet` checks every package with the strict flags suite programs use (seconds). Run it before committing Odin changes.
- Selectors are kinds or suite paths: `unit/core`, `integration/core`, `e2e/ui_store`, `browser`, `javascript`. There is no `--package ui`.
- `WEBTOOLS_SHARED` or `task test -- --shared PATH` uses an existing collection.
- Browser suite: Chromium, plus Firefox and WebKit through Playwright. `SABA_CHROME`, `SABA_NODE`.
- Do not run `odinfmt` across the tree. Odin sources use tabs.

## Behavior that is decided

- Handlers must not block a worker.
- `context.allocator` in a handler is the request heap unless `handler_allocator` is set on the core server. The facade must pass that field through.
- A final response carries Date unless the handler set one.
- HTTP/3 zero on retry, request-idle, response min-rate, and unproductive frames means the engine default. Negative turns that limit off.
- Upstream refuses non-global-unicast addresses unless the application sets another policy.
- aws and surf are pinned by the lock; do not patch them inside this repository. Report a dependency fault instead.
- Operator truth is README.md and tests/README.md. docs/WEBTOOLS_DISTRIBUTION.md and parts of docs/system.html and docs/SABA_UI_ROADMAP.md can lag.

## Git

- Commit subjects look like `fix(core): an idle HTTP/2 connection holds 200 KiB, down from 284`.
- Do not mention an AI tool, and do not add a Co-Authored-By or Generated-with trailer.
- `develop` merges to `main` by pull request, as a merge commit with GitHub's default subject (`gh pr merge N --merge`); a squash, rebase or edited subject publishes nothing. The merge publishes the release and its tag (`.github/workflows/release.yml`, the same as surf); never tag by hand.
