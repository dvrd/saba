# Plan 010: CI runs the suites that compile

> **Executor instructions**: Follow this plan step by step. Run every
> verification command and confirm the expected result before moving to the
> next step. If anything in the "STOP conditions" section occurs, stop and
> report — do not improvise. When done, update the status row for this plan
> in `plans/README.md` — unless a reviewer dispatched you and told you they
> maintain the index.
>
> **Drift check (run first)**: `git diff --stat 6eaa651..HEAD -- .github/workflows/test.yml Taskfile.yml`
> On a mismatch, STOP.

## Status

- **Priority**: P2
- **Effort**: M
- **Risk**: MED
- **Depends on**: plans/009-jsx-tests-without-facade.md
- **Category**: dx
- **Planned at**: commit `6eaa651`, 2026-12-02
- **Executor**: `codex` — CI workflow and toolchain scripting
- **Fallback executor**: `claude:sonnet`

## Why this matters

Nothing runs `task test` on a push. Tags v0.1.0 through v0.3.0 exist with no workflow. A full `task test` cannot go green while aws v0.6.0 fails to typecheck, because the facade imports it. CI should run the suites that compile and leave the facade suites out until that pin builds.

## Current state

There is no `.github` directory. `Taskfile.yml` task `test` runs `tests/run.odin`. Selectors are suite paths: `unit/core`, not `--package`.

Suites that import `shared:saba` or `shared:aws` and must stay out of CI until aws builds:

- `unit/saba`, `integration/saba`, `unit/s3`, `integration/s3`, `unit/http_parity`
- e2e programs that import the facade: `keep_alive` (the fixture app), `file_ranges`, `drain`, `observability`, and `interop/https`, `interop/http3` when their server imports `shared:saba`

Suites that compile without the facade, and that this workflow must run:

- `unit/core`, `unit/assets`, `unit/modules`, `unit/pages`, `unit/websocket`, `unit/jsx` (after plan 009), `unit/distribution`, `unit/offload`
- `integration/core`, `integration/upstream`, `integration/offload`, `integration/development`, `integration/application` if that suite does not import the facade. Check its imports. If it imports `shared:saba`, drop it from the list.
- `javascript` (skips with a notice when node is absent; install Node in CI so it runs)

Do not add a second test runner. Do not edit `.krs/packages.json`.

The compiler is the dvrd Odin fork, https://github.com/dvrd/Odin , not upstream Odin. `krs` is https://github.com/dvrd/krs . This repo does not pin an Odin commit. The workflow clones the fork's default branch and builds `odin`. That build is long. Cache the binary on the lockfile of the Odin repo plus a weekly key, not on Saba's source.

## Commands you will need

| Purpose | Command | Expected on success |
| --- | --- | --- |
| Help | `task test -- --help` | exit 0, usage text mentions `unit/core` |
| YAML | `python3 -c "import pathlib; p=pathlib.Path('.github/workflows/test.yml'); t=p.read_text(); assert 'task test' in t and 'unit/saba' not in t"` | exit 0 |

You cannot execute GitHub Actions from here. Do not push.

## Scope

**In scope**

- `.github/workflows/test.yml` (create)

**Out of scope**

- `Taskfile.yml` unless the workflow cannot pass `ODIN` through the environment. `tests/run.odin` reads `ODIN` from the environment. It can.
- Facade suites, the lock file, aws

## Git workflow

- Branch: `advisor/010-ci-compiling-suites`
- Commit: `ci: run the suites that compile on each push`
- Do not push

## Steps

### Step 1: Write the workflow

Create `.github/workflows/test.yml`:

- Triggers: `push` to `develop` and `main`, and `pull_request` against those branches.
- One job, `ubuntu-latest`.
- Steps: checkout Saba; checkout `dvrd/Odin` into a sibling directory. The Odin README only links out and has no build command. The fork's own CI (`.github/workflows/ci.yml`, job step "Build Odin", after "Download LLVM (Ubuntu)") is the command to paste. On `ubuntu-latest` that is LLVM 22 via `llvm.sh`, then `libcurl4-openssl-dev` and `libmbedtls-dev`, then `./build_odin.sh release` from the Odin checkout. Do not use `make`, `make release`, or `make release-native`. Put the resulting `odin` binary on `PATH` and set `ODIN` to its absolute path. Cache that binary on the Odin commit SHA. There is no Odin lockfile, so do not add a weekly suffix.
- Install Task with the go-task installer: `sh -c "$(curl --location https://taskfile.dev/install.sh)" -- -d -b /usr/local/bin`. If that URL is a 404, STOP.
- krs has no `README.md` and its GitHub release is a macOS arm64 archive, so do not download that archive on `ubuntu-latest`. `AGENTS.md` says `KRS_INSTALL_DIR=/usr/local/bin task install`. Before that, install `libgit2-dev`, `libsqlite3-dev`, and `pkg-config`, and copy the `src/` of the kakunou tag named in the krs checkout's `.krs/packages.json` into the built compiler's `shared/kakunou/`. The pin read on 2026-12-02 is `v0.2.8` (`dc698e2b4dbd39fd861c445e674bc44105c46982`). If the cloned default branch records a different tag, use the cloned lock. Then run `KRS_INSTALL_DIR=/usr/local/bin task install` with `ODIN` pointing at the compiler just built.
- Install Node 22 (`actions/setup-node` with `node-version: 22`) so `javascript` runs.
- Run, from the Saba checkout:

```sh
task test -- unit/core unit/assets unit/modules unit/pages unit/websocket unit/jsx unit/distribution unit/offload integration/core integration/upstream integration/offload integration/development javascript -- -define:ODIN_TEST_THREADS=1
```

Remove any selector from that list whose `_test.odin` or `main.odin` imports `shared:saba` or `shared:aws`. Add `integration/application` only after you confirm it does not.

Set `timeout-minutes` to 90 because building Odin is slow.

The workflow must not mention `unit/saba`, `unit/s3`, or `integration/saba`.

**Verify**: the python check above exits 0. `task test -- --help` exits 0. `git status` shows only the workflow and `plans/README.md`.

## Test plan

No Odin test. The machine check is the Python assert and a local `task test -- --help`. A green GitHub run is for the operator after push, which this plan does not do.

## Done criteria

- [ ] `.github/workflows/test.yml` exists and contains `task test` and `ODIN_TEST_THREADS=1`
- [ ] The file does not list `unit/saba`, `unit/s3`, or `integration/saba`
- [ ] `task test -- --help` exits 0
- [ ] `plans/README.md` row updated

## STOP conditions

- Plan 009 has not landed, so `unit/jsx` does not exist. Drop `unit/jsx` from the command and say so in the commit. Do not block the workflow on it.
- `dvrd/Odin` `.github/workflows/ci.yml` no longer has `./build_odin.sh release`, or krs `AGENTS.md` no longer has `task install`. STOP and quote the file. Do not invent a replacement.
- You need to weaken `-warnings-as-errors` or edit the lock to make CI conceivable. STOP.

## Maintenance notes

When aws v0.6.0's successor typechecks, add the facade suites back in one change. Until then a red `unit/saba` is the dependency, not a Saba regression. Building Odin on every cold cache will dominate the bill; the cache key is the point to review.
