#!/usr/bin/env bash
# Real GPG/SSH cryptography & Git signing fixture in an isolated keyring/config.
# Fails closed in CI when required binaries (gpg, gpgconf, ssh-keygen) are absent.
# shellcheck disable=SC1091,SC2034,SC2329

set -Eeuo pipefail

if [[ ${LEOS_CRED_GPG_ISOLATED:-} != 1 ]]; then
  exec env -i PATH=/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin \
    HOME="${HOME:-/tmp}" TMPDIR="${TMPDIR:-/tmp}" GITHUB_ACTIONS="${GITHUB_ACTIONS:-}" \
    LEOS_CRED_GPG_ISOLATED=1 "${BASH:-/bin/bash}" "$0" ${1+"$@"}
fi

if ! command -v gpg >/dev/null 2>&1 || ! command -v gpgconf >/dev/null 2>&1 || ! command -v ssh-keygen >/dev/null 2>&1; then
  if [[ ${GITHUB_ACTIONS:-} == true ]]; then
    printf 'FAIL: real credential fixtures require gpg, gpgconf and ssh-keygen in CI.\n' >&2
    exit 1
  fi
  printf 'SKIP: real credential fixtures require gpg, gpgconf and ssh-keygen.\n'
  exit 0
fi

ROOT=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
# shellcheck source=../installer/state.sh
source "$ROOT/installer/state.sh"
# shellcheck source=../installer/credentials.sh
source "$ROOT/installer/credentials.sh"

fixture=$(mktemp -d /tmp/leos-credentials-gpg.XXXXXX)
cleanup_gpg() {
  if [[ -d ${GNUPGHOME:-} ]]; then
    command gpgconf --homedir "$GNUPGHOME" --kill gpg-agent >/dev/null 2>&1 || true
  fi
  rm -rf -- "$fixture"
}
trap cleanup_gpg EXIT

export HOME="$fixture/home"
export TMPDIR="$fixture"
export GNUPGHOME="$fixture/g"
export GIT_CONFIG_GLOBAL="$fixture/gitconfig" GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_COUNT=0
mkdir -p "$HOME" "$fixture/local" "$fixture/profile"
mkdir -m 700 "$GNUPGHOME"

LOCAL_DIR="$fixture/local"
PROFILE_FILE="$LOCAL_DIR/profile"
TARGET="$fixture/profile"
DRY_RUN=0 COMMAND=apply
SSH_MODE=generate SSH_PASSPHRASE_MODE=empty
GPG_MODE=generate GPG_PASSPHRASE_MODE=empty
SSH_KEY_PATH="$fixture/real-ssh"
GPG_KEY_ID=""
GIT_NAME='Credential Fixture'
GIT_EMAIL='test@example.com'
TEMP_PATHS=()

say() { :; }
warn() { printf '%s\n' "$*" >&2; }
die() { warn "$*"; exit 1; }
run() { "$@"; }
track_temp() { TEMP_PATHS+=("$1"); }
prepare_local_dir() { mkdir -p "$LOCAL_DIR"; }
write_profile() { printf '%s\t%s\n%s\t%s\n' "$SSH_MODE" "$SSH_KEY_PATH" "$GPG_MODE" "$GPG_KEY_ID" > "$PROFILE_FILE"; }
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }

api_keys=''
api_gpg=''
gh() {
  local IFS=' '
  case "$*" in
    'auth status --hostname github.com') return 0 ;;
    'api --hostname github.com user --jq .login') echo tester ;;
    'api --hostname github.com --paginate user/keys --jq .[].key') printf '%s' "$api_keys" ;;
    'api --hostname github.com --paginate user/gpg_keys --jq .[].key_id') printf '%s' "$api_gpg" ;;
    'api --hostname github.com user/emails --jq '*) echo test@example.com ;;
    'api --hostname github.com meta --jq .ssh_keys[]') echo 'ssh-ed25519 AAAATEST' ;;
    *) fail "unexpected gh call: $*" ;;
  esac
}
ssh() {
  printf "Hi tester! You've successfully authenticated, but GitHub does not provide shell access.\n"
  return 1
}
ensure_github_known_hosts() { :; }

expect_exit() {
  local expected=$1 actual=0
  shift
  set +e
  (set -e; "$@") > "$fixture/output" 2> "$fixture/error"
  actual=$?
  set -e
  [[ $actual == "$expected" ]] || fail "expected exit $expected, got $actual: $(cat "$fixture/error")"
}

command git config --global user.name "$GIT_NAME"
command git config --global user.email "$GIT_EMAIL"
command git config --global core.hooksPath /dev/null

expect_exit 3 provision_ssh
[[ -s $SSH_KEY_PATH && -s $SSH_KEY_PATH.pub ]] || fail 'real SSH generation failed'
api_keys=$(command ssh-keygen -y -f "$SSH_KEY_PATH")
SSH_MODE=reuse
expect_exit 0 provision_ssh

expect_exit 3 provision_gpg
GPG_KEY_ID=$(command gpg --batch --with-colons --list-secret-keys 2>/dev/null | awk -F: '/^fpr:/{print $10; exit}')
[[ -n $GPG_KEY_ID && -s $LOCAL_DIR/gpg-public-$GPG_KEY_ID.asc ]] || fail 'real public GPG artifact missing'
if command git config --global --get commit.gpgsign >/dev/null 2>&1; then
  fail 'real signing enabled before registration'
fi
GPG_MODE=reuse
api_gpg=${GPG_KEY_ID: -16}
expect_exit 0 provision_gpg
[[ $(command git config --global --get commit.gpgsign) == true ]] || fail 'real signing verification failed'
! grep -q 'PRIVATE KEY' "$fixture/output" || fail 'private key material leaked to stdout'

printf 'Real GPG/SSH credential tests: PASS\n'
