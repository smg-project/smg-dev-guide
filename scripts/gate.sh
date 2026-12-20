#!/usr/bin/env bash
# The SMG pre-PR gate as one command. Mirrors CONTRIBUTING.md ("The pre-PR gate") and what
# .github/workflows/pr-test-rust.yml and pr-naming-check.yml enforce, so an agent runs this once,
# reads a PASS/FAIL table, and fixes what failed instead of reciting the checks from memory.
#
# Usage: gate.sh [--fix] [--skip-tests] [--only STEPS] [--base REF] [--scope changed|workspace] [--dry-run]
#   --fix         let rustfmt / ruff / pre-commit rewrite files instead of only checking
#   --skip-tests  skip `cargo test` (fine while iterating; never for the last run before a push)
#   --only STEPS  comma list from: fmt,clippy,test,hooks,python,go,lock,vocab,comments,names,lanes   (default: all)
#   --base REF    base for change detection and commit checks (default: origin/main)
#   --scope       changed (default): clippy and test run on the crates the diff touches (`-p` per crate, derived by
#                 scripts/crate_scope.py; a workspace-level file widens it); workspace: every crate, what CI runs
#   --dry-run     print the scope and the commands each step would run, then exit
# Env:
#   GATE_TEST_ARGS   extra args for cargo test after the scope's -p list, e.g. "--lib" or "-p smg" to add a crate
#
# Exit status: 0 when every applicable step passed, 1 otherwise.
set -u
# shellcheck source-path=SCRIPTDIR
# shellcheck source=lib/detect_smg.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/lib/detect_smg.sh"

fix=0; skip_tests=0; only=""; base="origin/main"; scope="changed"; dry=0
while [ $# -gt 0 ]; do
  case "$1" in
    --fix) fix=1;;
    --skip-tests) skip_tests=1;;
    --only) only="$2"; shift;;
    --base) base="$2"; shift;;
    --scope) scope="$2"; shift;;
    --dry-run) dry=1;;
    -h|--help) sed -n '2,17p' "$0"; exit 0;;
    *) echo "unknown argument: $1" >&2; exit 2;;
  esac
  shift
done
case "$scope" in changed|workspace) ;; *) echo "--scope takes changed or workspace, not '$scope'" >&2; exit 2;; esac

root="$(smg_root "$PWD")" || { echo "gate.sh: run this inside an SMG checkout" >&2; exit 2; }
cd "$root" || exit 2
guide="$(guide_root)"
branch_regex="$(python3 "$guide/scripts/rules.py" smg branch_regex 2>/dev/null)"
title_regex="$(python3 "$guide/scripts/rules.py" smg pr_title_regex 2>/dev/null)"
ai_regex="$(python3 "$guide/scripts/rules.py" smg ai_trailer_regex 2>/dev/null)"
body_headers="$(python3 "$guide/scripts/rules.py" smg pr_body_headers 2>/dev/null)"

want() { [ -z "$only" ] || [[ ",$only," == *",$1,"* ]]; }
results=(); notes=()
record() { results+=("$1|$2"); notes+=("${3:-}"); }

# Changed files relative to the base (committed + staged + unstaged + untracked, and both paths of a rename: a moved
# file is a change to the crate it left as much as to the one it joined), for lane applicability and the Rust scope.
merge_base="$(git merge-base "$base" HEAD 2>/dev/null || true)"
if [ -n "$merge_base" ]; then
  # core.quotePath=false: git would otherwise print a path with a non-ASCII character quoted and escaped, which no crate matches
  changed="$( { git -c core.quotePath=false diff --name-only --no-renames "$merge_base" HEAD; git -c core.quotePath=false diff --name-only --no-renames; git -c core.quotePath=false diff --name-only --no-renames --cached; git -c core.quotePath=false ls-files --others --exclude-standard; } 2>/dev/null | sort -u)"
  detect_note=""
else
  changed="$(git -c core.quotePath=false ls-files)"
  detect_note="(base $base not found: treating every file as changed)"
fi
touched() { printf '%s\n' "$changed" | grep -qE "$1"; }

# Rust scope: the workspace packages the diff touches (one -p per crate: the package whose Cargo.toml is the
# nearest ancestor of a changed file), or the whole workspace when a workspace-level file changed (Cargo.toml,
# Cargo.lock, .cargo/, clippy.toml, rust-toolchain.toml) or --scope workspace asked for it. The whole-workspace
# clippy and test runs are CI's (rust-lint, rust-tests); the row names the scope it ran on.
pkgs=(); target_args=(--workspace); scope_note="whole workspace (--scope workspace)"
if [ "$scope" = changed ]; then
  if ! command -v python3 >/dev/null 2>&1; then
    scope=workspace; scope_note="whole workspace (no python3 to derive the touched crates)"
  else
    scope_in="$changed"
    # the wasm guest examples are fixtures of crates/wasm's tests: a change there is a change to that crate
    touched '^examples/wasm/' && scope_in="$scope_in"$'\n'"crates/wasm/Cargo.toml"
    if ! scope_out="$(printf '%s\n' "$scope_in" | python3 "$guide/scripts/crate_scope.py" --smg "$root" - 2>/dev/null)"; then
      scope=workspace; scope_note="whole workspace (crate_scope.py failed; run it by hand to see why)"
    elif [ "$scope_out" = workspace ]; then
      scope=workspace; scope_note="whole workspace (a workspace-level file changed)"
    else
      while read -r p; do [ -n "$p" ] && pkgs+=("$p"); done <<<"$scope_out"
      target_args=()
      for p in ${pkgs[@]+"${pkgs[@]}"}; do target_args+=(-p "$p"); done
      joined="$(printf '%s, ' ${pkgs[@]+"${pkgs[@]}"})"; joined="${joined%, }"
      scope_note="${#pkgs[@]} crate$([ "${#pkgs[@]}" = 1 ] || printf s): $joined"
      [ "${#pkgs[@]}" = 0 ] && scope_note="no crate touched"
    fi
  fi
fi
[ "$dry" = 1 ] && printf '%-8s %s\n' scope "$scope_note"

run() {  # run <step> <description> <command...>
  local step="$1" desc="$2"; shift 2
  if [ "$dry" = 1 ]; then printf '%-8s %s\n   $ %s\n' "$step" "$desc" "$*"; return 0; fi
  echo; echo "==> [$step] $desc"; echo "    $ $*"
  local start; start=$(date +%s)
  if "$@"; then record "$step" PASS "$desc ($(( $(date +%s) - start ))s)"; return 0
  else record "$step" FAIL "$desc"; return 1; fi
}
skip() { record "$1" SKIP "$2"; [ "$dry" = 1 ] && printf '%-8s SKIP: %s\n' "$1" "$2"; return 0; }
need() { command -v "$1" >/dev/null 2>&1; }

# 1. fmt ---------------------------------------------------------------------------------------
if want fmt; then
  if ! need cargo; then skip fmt "cargo not installed"; else
    if [ "$fix" = 1 ]; then run fmt "rustfmt (rewriting)" cargo +nightly fmt --all
    else run fmt "rustfmt --check" cargo +nightly fmt --all -- --check; fi
    if [ -f crates/symphony/fuzz/Cargo.toml ]; then
      if [ "$fix" = 1 ]; then run fmt "rustfmt symphony fuzz workspace (rewriting)" cargo +nightly fmt --manifest-path crates/symphony/fuzz/Cargo.toml --all
      else run fmt "rustfmt symphony fuzz workspace --check" cargo +nightly fmt --manifest-path crates/symphony/fuzz/Cargo.toml --all -- --check; fi
    fi
  fi
fi

# 2. clippy ------------------------------------------------------------------------------------
if want clippy; then
  if ! need cargo; then skip clippy "cargo not installed"
  elif [ "$scope" = changed ] && [ "${#pkgs[@]}" = 0 ]; then skip clippy "no crate touched (nothing under a workspace package changed); CI's rust-lint lints the whole workspace"
  else
    if (need pkg-config && pkg-config --exists opencv4 2>/dev/null) || [ -d /usr/include/opencv4 ] || [ -d /usr/local/include/opencv4 ] || [ -d /opt/homebrew/include/opencv4 ]; then
      run clippy "clippy, all features, $scope_note (CI's all-features leg runs it on the whole workspace)" cargo clippy "${target_args[@]}" --all-targets --all-features -- -D warnings
    else
      run clippy "clippy, default features, $scope_note (no system OpenCV here; CI's all-features leg lints the whole workspace with the opencv-video feature: install with bash scripts/install_opencv.sh)" cargo clippy "${target_args[@]}" --all-targets -- -D warnings
    fi
  fi
fi

# 3. test --------------------------------------------------------------------------------------
if want test; then
  if [ "$skip_tests" = 1 ]; then skip test "--skip-tests given; run without it before pushing"
  elif ! need cargo; then skip test "cargo not installed"
  elif [ "$scope" = changed ] && [ "${#pkgs[@]}" = 0 ]; then skip test "no crate touched (nothing under a workspace package changed); CI's rust-tests runs the shards the changed paths can affect, which may be none"
  else
    if touched '^(crates/wasm/|examples/wasm/)' && [ -f crates/wasm/tests/fixtures/build_fixtures.sh ]; then
      run test "build WASM guest fixtures (wasm paths changed; without them the guest tests skip silently)" bash crates/wasm/tests/fixtures/build_fixtures.sh || true
    fi
    # shellcheck disable=SC2086
    run test "cargo test, $scope_note ${GATE_TEST_ARGS:-}" cargo test "${target_args[@]}" ${GATE_TEST_ARGS:-}
  fi
fi

# 4. hooks -------------------------------------------------------------------------------------
if want hooks; then
  if need pre-commit; then
    SKIP="rustfmt,rustfmt-symphony-fuzz,clippy,dco-check,branch-name-check,no-ai-co-author" \
      run hooks "pre-commit run --all-files (codespell, whitespace, yaml/toml, symlinks, ruff, the unit-test layout; rustfmt/clippy already ran above)" pre-commit run --all-files --show-diff-on-failure
  else
    skip hooks "pre-commit not installed (pip install pre-commit && pre-commit install: the one install sets up the pre-commit, commit-msg and pre-push hooks)"
  fi
fi

# 5. python ------------------------------------------------------------------------------------
if want python; then
  if touched '^(model_gateway/src/config/|crates/protocols/|bindings/|e2e_test/|scripts/|grpc_servicer/)'; then
    if need ruff; then
      run python "ruff check e2e_test/ bindings/python/ scripts/" ruff check e2e_test/ bindings/python/ scripts/
      if [ "$fix" = 1 ]; then run python "ruff format" ruff format e2e_test/ bindings/python/ scripts/
      else run python "ruff format --check" ruff format --check e2e_test/ bindings/python/ scripts/; fi
    else skip python "ruff not installed (pip install ruff)"; fi
    if need mypy; then
      run python "mypy e2e_test/" mypy e2e_test/ --config-file mypy.ini
      run python "mypy bindings/python/" mypy bindings/python/ --config-file mypy.ini
    else skip python "mypy not installed (pip install mypy)"; fi
    if ! python3 -c 'import pytest' >/dev/null 2>&1; then skip python "pytest not installed in python3 (python3 -m pip install pytest)"
    elif ! python3 -c 'import importlib.metadata as m; m.distribution("smg-e2e-tests")' >/dev/null 2>&1; then
      skip python "e2e harness not installed in this Python, every module would error at import: install it into the python3 this gate runs (bash scripts/ci_install_e2e_deps.sh activates .venv when the repository has one, so activate it before the gate, or python3 -m pip install e2e_test/ clients/python/ here), then re-run; CI's python-unit-tests job runs the harness unit tests"
    else
      # A test file that imports the gateway's Python package (smg.serve: the zmq handshake port, the
      # launchers) fails on a host without the built extension, for the host's reason and not the
      # change's: leave those files out of the collection (--ignore reads a path, where --deselect
      # reads a node id relative to pytest's rootdir, e2e_test/ here) and say so, so the row judges the harness.
      # The probe runs in the environment the pytest line below runs in; the host's case is the package
      # or its compiled module (smg.smg_rs) missing, nothing else.
      harness_args=(); import_err=""
      if import_err="$(PYTHONPATH=e2e_test python3 -c 'import smg.serve' 2>&1)"; then import_err=""; else import_err="${import_err##*$'\n'}"; fi
      if [[ "$import_err" == "ModuleNotFoundError: No module named 'smg'" || "$import_err" == "ModuleNotFoundError: No module named 'smg.smg_rs'" ]]; then
        binding_tests="$(grep -rlE '^[[:space:]]*(from|import) smg\b' --include='test_*.py' --include='*_test.py' e2e_test/infra e2e_test/fixtures 2>/dev/null | sort | tr '\n' ' ')"
        binding_tests="${binding_tests% }"
        # shellcheck disable=SC2086
        for f in $binding_tests; do harness_args+=("--ignore=$f"); done
        record python WARN "smg extension not importable here: ${binding_tests:-no test file} left out (make python-dev, then re-run for the whole row; CI's python-unit-tests job has the wheel)"
      elif [ -n "$import_err" ]; then
        # Any other failure is the package's, not the host's (a library the build linked against, a syntax
        # error, a source module of the package missing from a broken installation).
        # The row is red with the error's own text; the suite still runs with nothing left out, so the test
        # that imports the package shows the same cause.
        record python FAIL "import smg.serve failed for a reason other than the missing extension: $import_err"
      fi
      PYTHONPATH=e2e_test run python "e2e harness unit tests (CPU gate)" python3 -m pytest -q --noconftest ${harness_args[@]+"${harness_args[@]}"} e2e_test/infra e2e_test/fixtures
    fi
    if touched '^(model_gateway/src/config/|crates/protocols/|bindings/python/)'; then
      if need maturin; then
        run python "make python-dev (rebuild the wheel: a new config field must reach Router/router_args.py)" make python-dev
        if need pytest; then
          ( cd bindings/python && run python "bindings unit tests with coverage gate" pytest -q tests --cov=smg --cov-config=.coveragerc --cov-fail-under=80 )
        fi
      else skip python "maturin not installed (pip install maturin); CI's build-wheel + python-unit-tests jobs will run it"; fi
    fi
  else
    skip python "no python-lane paths changed (config/, protocols/, bindings/, e2e_test/, scripts/, grpc_servicer/)"
  fi
fi

# 6. go ----------------------------------------------------------------------------------------
if want go; then
  if touched '^bindings/golang/'; then
    if need go; then run go "Go SDK tests" make -C bindings/golang test; else skip go "go not installed"; fi
  else skip go "bindings/golang/ unchanged"; fi
fi

# 7. lock --------------------------------------------------------------------------------------
if want lock; then
  if touched '(^|/)Cargo\.toml$'; then
    if need cargo; then run lock "Cargo.lock is in sync (CI runs cargo metadata --locked first)" cargo metadata --locked --format-version 1 --quiet >/dev/null
    else skip lock "cargo not installed"; fi
    if ! touched '^Cargo\.lock$' && [ "$dry" = 0 ]; then record lock WARN "a Cargo.toml changed but Cargo.lock did not; if cargo updated it, stage it (it is tracked)"; fi
  else skip lock "no Cargo.toml changed"; fi
fi

# 8. vocabulary --------------------------------------------------------------------------------
if want vocab; then
  if [ -n "$merge_base" ] && command -v python3 >/dev/null 2>&1; then
    if [ "$dry" = 1 ]; then printf '%-8s vocabulary (PD terms, generated-sounding prose) over the diff and commit messages\n   $ git diff %s | python3 %s/scripts/check_vocabulary.py --diff --strict\n' vocab "$merge_base" "$guide"; else
      vout="$( { git diff "$merge_base" --; git diff --cached; } | python3 "$guide/scripts/check_vocabulary.py" --diff --strict --quiet-warn 2>&1; echo "rc=$?")"
      cout="$(python3 "$guide/scripts/check_vocabulary.py" --commits "$merge_base..HEAD" --strict --quiet-warn 2>&1; echo "rc=$?")"
      echo "$vout" | grep -E '^(ERROR|WARN)' | head -20; echo "$cout" | grep -E '^(ERROR|WARN)' | head -10
      if echo "$vout$cout" | grep -q 'rc=1'; then record vocab FAIL "a term SMG's docs reject (PD 'leg' / 'arm'): see data/vocabulary.json in the guide and CONTRIBUTING.md"
      elif echo "$vout$cout" | grep -qE 'WARN|[1-9][0-9]* warn-level'; then record vocab WARN "generated-sounding wording flagged above; reword or justify"
      else record vocab PASS "no banned terms in the diff or commit messages"; fi
    fi
  else skip vocab "no merge base or python3"; fi
fi

# 9. comments ----------------------------------------------------------------------------------
# SMG's own check of the comment limits (skills/craft/writing.md, "Doc comments"). CI warns at first; the gate
# fails over a limit, since it runs for the author before the push.
if want comments; then
  if [ ! -f scripts/check_comment_limit.py ]; then skip comments "this checkout has no scripts/check_comment_limit.py (a branch older than the check): comment limits not checked"
  elif [ -z "$merge_base" ] || ! need python3; then skip comments "no merge base with $base or no python3"
  else run comments "comment limits against $base (net new comment lines, block lengths)" python3 scripts/check_comment_limit.py "$merge_base"
  fi
fi

# 10. names ------------------------------------------------------------------------------------
if want names; then
  branch="$(git rev-parse --abbrev-ref HEAD 2>/dev/null)"
  if [ "$dry" = 1 ]; then printf '%-8s branch/commit/PR-title rules from data/rules.json (no command; checked in-script)\n' names; else
    ok=1
    if [ "$branch" = "main" ] || [ "$branch" = "master" ]; then
      record names FAIL "on $branch: SMG's pre-commit forbids committing to it; create <type>/<desc>"; ok=0
    elif [ -n "$branch_regex" ] && ! [[ "$branch" =~ $branch_regex ]]; then
      record names FAIL "branch '$branch' must match <type>/<desc> or <username>/<desc>, lowercase (CI closes the PR otherwise)"; ok=0
    fi
    if [ -n "$merge_base" ]; then
      while read -r sha; do
        [ -z "$sha" ] && continue
        subj="$(git log -1 --format=%s "$sha")"; body="$(git log -1 --format=%B "$sha")"
        author="$(git log -1 --format='%an <%ae>' "$sha")"; committer="$(git log -1 --format='%cn <%ce>' "$sha")"
        if [ -n "$title_regex" ] && ! [[ "$subj" =~ $title_regex ]]; then
          record names FAIL "commit ${sha:0:10} subject is not conventional: '$subj'"; ok=0; fi
        if ! grep -qxF "Signed-off-by: $author" <<<"$body"; then
          record names FAIL "commit ${sha:0:10} lacks 'Signed-off-by: $author' (git commit -s as the author: the DCO check compares the trailer with the commit's author)"; ok=0; fi
        if [ "$committer" != "$author" ]; then
          record names WARN "commit ${sha:0:10} is authored by $author and committed by $committer (a rebase under another identity rewrites the committer; the DCO check reads the author)"; fi
        if [ -n "$ai_regex" ] && grep -qiE "$ai_regex" <<<"$body"; then
          record names FAIL "commit ${sha:0:10} carries an AI attribution trailer; CI rejects it"; ok=0; fi
      done < <(git rev-list --no-merges "$merge_base..HEAD")
    else
      record names WARN "could not resolve $base; commit messages not checked"
    fi
    [ "$ok" = 1 ] && record names PASS "branch '$branch' and $(git rev-list --count --no-merges "${merge_base:-HEAD}..HEAD" 2>/dev/null || echo 0) commit(s) follow the naming, DCO and attribution rules"
    record names INFO "PR title regex: $title_regex ; PR body headers: $body_headers"
  fi
fi

# 11. lanes ------------------------------------------------------------------------------------
if want lanes && [ "$dry" = 0 ] && command -v python3 >/dev/null 2>&1; then
  # the paths go in on stdin, one per line (`-`): xargs would read a quote character in a path as shell quoting
  lanes_out="$([ -n "$changed" ] && printf '%s\n' "$changed" | python3 "$guide/scripts/lanes.py" - 2>/dev/null | tail -3 | tr '\n' ' ')"
  [ -n "$lanes_out" ] && record lanes INFO "$lanes_out"
fi

[ "$dry" = 1 ] && exit 0
echo; echo "================ SMG pre-PR gate ================"
[ -n "$detect_note" ] && echo "$detect_note"
fail=0
for i in "${!results[@]}"; do
  IFS='|' read -r step status <<<"${results[$i]}"
  printf '%-8s %-5s %s\n' "$step" "$status" "${notes[$i]}"
  [ "$status" = FAIL ] && fail=1
done
echo "================================================="
if [ "$fail" = 1 ]; then echo "RESULT: FAIL — fix the FAIL rows above and re-run. Do not open the PR yet."; exit 1
else echo "RESULT: PASS — paste this table under the PR's Test Plan; SKIP rows name what CI still runs for you; the lanes row says which."; exit 0; fi
