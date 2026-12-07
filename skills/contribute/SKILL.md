---
name: contribute
description: Ship a change to SMG. Run the local gate before pushing, then verify the open PR's review comments, CI and functional tests on the latest commit. Use when asked to address comments, verify a PR or report readiness.
---

# SMG Contribution Gate

**Rule:** no PR without the gate's table from this session. "Should pass" is not output.

## Run it

```bash
bash "${CLAUDE_PLUGIN_ROOT}/scripts/gate.sh"                          # from anywhere inside the SMG checkout
bash "${CLAUDE_PLUGIN_ROOT}/scripts/gate.sh" --fix                    # let rustfmt / ruff / pre-commit rewrite files
bash "${CLAUDE_PLUGIN_ROOT}/scripts/gate.sh" --skip-tests --only fmt,clippy,vocab,names   # while iterating
GATE_TEST_ARGS="--lib" bash "${CLAUDE_PLUGIN_ROOT}/scripts/gate.sh" --only test           # narrow the test run further
bash "${CLAUDE_PLUGIN_ROOT}/scripts/gate.sh" --scope workspace        # clippy and tests on every crate (CI's clippy; main's whole test matrix)
bash "${CLAUDE_PLUGIN_ROOT}/scripts/gate.sh" --dry-run                # print the gate's scope (the wasm-example rule included) and the commands instead of running them
python3 "${CLAUDE_PLUGIN_ROOT}/scripts/crate_scope.py"                # the crates your diff touches by their paths; `--dry-run` above shows the gate's own scope
```

The last run before a push is a plain `gate.sh`. It prints one row per step (`fmt`, `clippy`, `test`, `hooks`, `python`, `go`, `lock`, `vocab`, `names`, `lanes`): **PASS**, **FAIL** (fix and re-run), **WARN** (generated-sounding wording or a missing `Cargo.lock` change: reword or stage), **SKIP** (a tool you lack; CI runs that lane, so say so in the PR), **INFO** (the PR-title regex, the lanes this diff triggers). The `clippy` and `test` rows are **scoped to the crates the diff touches**: the package whose `Cargo.toml` is the nearest ancestor of each changed file, one `-p` per crate, named in the row (`2 crates: smg, smg-symphony`). A change to the workspace `Cargo.toml`, `Cargo.lock`, `.cargo/`, `clippy.toml` or `rust-toolchain.toml` widens both rows to the whole workspace, `--scope workspace` asks for that explicitly, and a diff under no crate skips them. The whole-workspace runs are CI's, never the gate's: `rust-lint` runs clippy on every crate for every pull request; `rust-tests` runs the test shards a pull request's paths can affect (`detect-changes` picks them) and every shard on main. `fmt` stays workspace-wide because it costs seconds. The steps follow `CONTRIBUTING.md` ("The pre-PR gate"), whose table still names the workspace-wide clippy and test forms: the gate scopes those two rows on the maintainers' direction, and `--scope workspace` gives the table's form. Without the script, run that section's commands by hand in the same order, with `-p` for the crates you touched. Paste the table under the PR's `## Test Plan`.

The `python` row's harness unit tests (`python3 -m pytest -q --noconftest e2e_test/infra e2e_test/fixtures`) run in the `python3` on `PATH`, the interpreter the row's two checks read before pytest. The harness's dependency set: without `bash scripts/ci_install_e2e_deps.sh` (`pip install e2e_test/ clients/python/`) every module errors at import, so the row is a SKIP naming that command. The gateway's Python package: a test file that imports `smg.serve` fails without the built extension (`make python-dev`), so the gate leaves such files out of the collection with a WARN naming them, and the row judges the harness and not the host; an import failure of any other kind is a FAIL with the error's text. CI's `python-unit-tests` job has both. An interpreter whose loader cannot find the system libssl builds the extension with `(cd bindings/python && maturin develop --features vendored-openssl)`, the feature `make python-build` uses.

The `hooks` row runs SMG's hooks over every file, the unit-test layout hook among them. A package that holds a `tests/unit` folder keeps no unit test under `src`. A package in mid-move, which says so by `tests/unit/MOVING.md`, may still hold the tests that have not moved. `skills/craft/structure.md` ("Where code and tests go") has the rule. One `pre-commit install` sets up the pre-commit, commit-msg and pre-push hooks.

## What CI and the review bots add

### Verify an open PR

After opening a PR and after every push, read inline conversations, whole-PR reviews
and discussion comments. Check each finding against the current diff, including
comments GitHub marks outdated. Fix valid findings and run the regression test.
Reply with the commit and evidence, or explain a disagreement. Resolve a thread
after its finding is addressed. Leave decisions that need a reviewer open.

Run the changed behavior through its normal entry point. For image changes, use
a build-only run of the intended source on each supported architecture. Respect
any maintainer approval required for publishing. Pick a check that exercises
the change, a functional Actions run, or a local test on the clean PR head.

```bash
bash "${CLAUDE_PLUGIN_ROOT}/scripts/gate.sh" --pr <PR> --check '<workflow> / <job>'
bash "${CLAUDE_PLUGIN_ROOT}/scripts/gate.sh" --pr <PR> --run <build-run-id> '<job> / <build step>'
bash "${CLAUDE_PLUGIN_ROOT}/scripts/gate.sh" --pr <PR> --test <command> <args>
```

Use the authenticated GitHub CLI. Monitor pending checks, inspect failed job
logs, fix the cause and repeat the verification on the new head. Read the run's
steps or output to confirm it actually exercised the behavior. Report the head
SHA and job URL or test result. A nonzero result keeps the PR pending. If only
a maintainer review or merge remains, name it explicitly and leave it to them.
This command reads GitHub state and never merges a PR or resolves a thread.
For a scheduled or default-branch event that first runs after merge, track the
first applicable run on the merged revision. Check its trigger, job and expected
effect. A startup failure or a skipped job leaves that behavior unverified.
When it lists discussion links, read the comments and review bodies, address
their findings, then include the acknowledgment option and value it prints.
A new head or edited discussion requires another read. Place the acknowledgment
before a local test command.

- CI's `rust-tests` runs each gateway integration shard a second time, with Grand Central placing the requests. The gate does not, so a gateway integration test must pass both ways.
- To run that second pass, or the layout hook, alone: `SMG_TEST_GRAND_CENTRAL=on cargo test -p smg --test <binary>` (the test harness reads `SMG_TEST_GRAND_CENTRAL`) and `python3 scripts/check_unit_test_layout.py` (the hook `unit-test-layout`, one line a fault).
- If you have write access, push your branch to `smg-project/smg` so Claude and Codex can review your PR, including drafts. A fork PR from an author with write access receives a warning. The hourly check closes it once the warning is seven days old if the author still has write access. Contributors without write access use forks.
- A pull request that edits `.github/workflows/claude-code-review.yml` gets no automatic Claude review. The workflow must match its copy on `main`, so the action skips with a warning. A comment's run reads the workflow from `main`.
- A pull request that changes only `.md` or `.lock` files at the repository's root starts neither bot by itself (`paths-ignore` in both workflows): ask with the comment below.
- Each bot requests changes when it finds something 🔴 Important, and a later push that settles the findings lifts the request. `@claude review` or `@codex review` in a comment asks for a full review (`REVIEW.md`, "Bots").

## Rules SMG's CI enforces

<!-- render:rules -->
- **Branch**: <type>/<description> or <username>/<description>, lowercase (a `dependabot/` branch keeps the tool's own case); regex `^([a-z0-9]([a-z0-9._-]*[a-z0-9])?(/[a-z0-9._-]+)+|dependabot/[A-Za-z0-9._-]+(/[A-Za-z0-9._-]+)+)$`. SMG keeps the rule in one script, scripts/branch-name-check.sh, which its pre-push hook and its pull-request workflow both run. Never commit on `main`, `master` (pre-commit `no-commit-to-branch`); CI closes PRs from other branch names.
- **Commit subject**: `type(scope): summary` with type in `feat`, `fix`, `chore`, `docs`, `refactor`, `test`, `ci`, `perf`, `lint`, `style`, `revert`, `build`, lowercase scope.
- **DCO**: `git commit -s`; the `Signed-off-by` trailer must equal the commit's author, `name <email>` exactly (`scripts/dco-check.sh` reads the identity the commit is made with, so `git -c user.name=... -c user.email=... commit -s` passes; the DCO check and the gate's `names` row compare the trailer with the author afterwards). Never `--no-verify`.
- **No AI attribution**: a `Co-authored-by` or `Signed-off-by` line matching `^(Co-authored-by|Signed-off-by):.*(Claude|noreply@anthropic\.com)` fails the `no-ai-co-author` hook and CI.
- **PR title**: regex `^(feat|fix|chore|docs|refactor|test|ci|perf|lint|style|revert|build)(\([a-z0-9_./-]+\))?!?: .+`.
- **PR body**: the template headers `## Description`, `### Problem`, `### Solution`, `## Changes`, `## Test Plan`, each filled; the review bot posts the gaps otherwise.
<!-- /render -->

Clippy and style rules live upstream: `Cargo.toml [workspace.lints]`, `clippy.toml`, and smg-docs `code-style.md`. The four that surprise: `#[expect(lint, reason = "...")]` not `#[allow]`; `tracing` not `println!`; `Uuid::now_v7` not `new_v4`; HTTP clients only through the crate's client factory, never `reqwest::Client::new` (the TLS provider is installed there). `tokio::spawn` only for tasks that may die at shutdown, justified at the call site. A fifth is Grand Central's: the guard of a decision slot is dropped before an `.await` (the await-holding-invalid-types list of `clippy.toml` names the type).

## The three agent rules (CONTRIBUTING.md)

1. You own the PR, not the agent: read every line before opening.
2. Show the gate output; paste real `cargo fmt` / `clippy` / `test` output.
3. No AI attribution in commits, PR bodies or review replies.

## Non-negotiables

- A `Cargo.toml` change ships with its `Cargo.lock` diff (CI starts every Rust job with `cargo metadata --locked`).
- A new `RouterConfig` field ships with its Python chain (the gate runs the lane whenever config, protocols or bindings changed).
- Reviewers run `smg:review-pr`; run it on your own diff first, then `smg:craft`'s review questions.
- The PR body carries a `## Release note` section after the Test Plan. SMG's PR template now holds the section. It is one sentence on what a user gets, written to be pasted into the release page as it stands, or `none` with the reason. The release tool reads it from every merged PR when the notes are drafted; a PR without one costs the release author a sentence (`skills/craft/release-notes.md`).
