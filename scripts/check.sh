#!/usr/bin/env bash
# Local verification entrypoint mirroring CI's offline, lint, and network gates.
# Usage: bash scripts/check.sh [--offline] [--lint] [--network]

set -Eeuo pipefail

ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd -P)
cd "$ROOT"

run_offline=0
run_lint=0
run_network=0

if [[ $# -eq 0 ]]; then
  run_offline=1
else
  while [[ $# -gt 0 ]]; do
    case $1 in
      --offline) run_offline=1 ;;
      --lint) run_lint=1 ;;
      --network) run_network=1 ;;
      --help|-h)
        printf 'Usage: %s [--offline] [--lint] [--network]\n' "$0"
        exit 0 ;;
      *)
        printf 'Unknown option: %s\n' "$1" >&2
        exit 2 ;;
    esac
    shift
  done
fi

if [[ $(uname -s) == Darwin ]]; then
  BASH_BIN=/bin/bash
  PY_BIN=/usr/bin/python3
else
  BASH_BIN=$(command -v bash)
  PY_BIN=$(command -v python3)
fi

check_readme_bootstrap() {
  # The README's command must fetch this repository's bootstrap.sh from
  # master, and that script must parse with the Bash a new Mac has.
  # shellcheck disable=SC2016  # the literal command, $(...) included
  grep -qF 'bash -c "$(curl -fsSL https://raw.githubusercontent.com/foxhatleo/leos-profiles/master/bootstrap.sh)"' README.md
  "$BASH_BIN" -n bootstrap.sh
}

check_starship_toml() {
  local py="" candidate
  for candidate in python3 python3.15 python3.14 python3.13 python3.12 python3.11; do
    command -v "$candidate" >/dev/null 2>&1 || continue
    if "$candidate" -c 'import tomllib' 2>/dev/null; then
      py=$candidate
      break
    fi
  done
  if [[ -z $py ]]; then
    printf 'SKIP: Starship TOML validation (no Python >= 3.11 with tomllib on PATH)\n'
    return 0
  fi
  "$py" -I - zsh/starship.toml zsh/starship-plain.toml <<'PY'
import sys, tomllib
for path in sys.argv[1:]:
    with open(path, "rb") as handle:
        tomllib.load(handle)
PY
}

if (( run_offline )); then
  printf '==> Syntax checks (%s, zsh)\n' "$BASH_BIN"
  for script in install.sh bootstrap.sh installer/*.sh scripts/*.sh tests/*.sh; do
    "$BASH_BIN" -n "$script"
  done
  for script in zsh/*.zsh zsh/path/*.zsh zsh/completions/_* tests/*.zsh; do
    zsh -n "$script"
  done

  printf '==> Python compile, Starship TOML & README bootstrap checks\n'
  "$PY_BIN" -m py_compile util/rmdsstore.py
  if [[ -f tests/startup_benchmark.py ]]; then
    "$PY_BIN" -m py_compile tests/startup_benchmark.py
  fi
  check_starship_toml
  check_readme_bootstrap

  printf '==> Offline unit & runtime suites\n'
  if [[ $(uname -s) == Darwin ]]; then
    "$PY_BIN" -I tests/rmdsstore_test.py
  else
    "$PY_BIN" tests/rmdsstore_test.py
  fi
  "$BASH_BIN" tests/install-test.sh
  "$BASH_BIN" tests/credentials-test.sh
  if [[ -f tests/credentials-gpg-test.sh ]]; then
    "$BASH_BIN" tests/credentials-gpg-test.sh
  fi
  "$BASH_BIN" tests/node-test.sh
  "$BASH_BIN" tests/migration-test.sh
  zsh tests/profile-test.zsh
  zsh tests/runtime-cache-test.zsh
  "$BASH_BIN" tests/apply-dryrun-test.sh
  "$BASH_BIN" tests/readonly-test.sh
  printf '==> Offline checks: PASS\n'
fi

if (( run_lint )); then
  printf '==> Lint checks\n'
  lint_ran=0
  if command -v shellcheck >/dev/null 2>&1; then
    shellcheck -s bash -x install.sh bootstrap.sh installer/*.sh scripts/*.sh tests/*.sh
    lint_ran=$((lint_ran + 1))
  else
    printf 'SKIP: shellcheck not installed\n' >&2
  fi
  if command -v ruff >/dev/null 2>&1; then
    ruff check --no-cache util tests
    lint_ran=$((lint_ran + 1))
  else
    printf 'SKIP: ruff not installed\n' >&2
  fi
  if command -v actionlint >/dev/null 2>&1; then
    actionlint
    lint_ran=$((lint_ran + 1))
  else
    printf 'SKIP: actionlint not installed\n' >&2
  fi
  if command -v zizmor >/dev/null 2>&1; then
    zizmor --no-progress .github
    lint_ran=$((lint_ran + 1))
  else
    printf 'SKIP: zizmor not installed\n' >&2
  fi
  if (( lint_ran == 0 )); then
    printf 'No lint tools installed locally.\n' >&2
  fi
fi

if (( run_network )); then
  printf '==> Network integration tests\n'
  "$BASH_BIN" tests/plugins-test.sh
  "$BASH_BIN" tests/release-artifacts-test.sh
fi
