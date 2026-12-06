#!/usr/bin/env bash
# Sourced by install.sh; shares the installer context.
# shellcheck disable=SC2034

# credential_package_candidates: on Linux, the packages credentials need
# (gh, plus the SSH and GPG clients the selected modes use), one per line;
# fails on any other family. macOS has its own rule (system OpenSSH, Homebrew
# gh/gnupg) in install_credential_prerequisites.
credential_package_candidates() {
  local gh=gh ssh gpg=gnupg
  case $OS_FAMILY in
    apt) ssh=openssh-client ;;
    fedora) ssh=openssh-clients; gpg=gnupg2 ;;
    arch) gh=github-cli; ssh=openssh ;;
    *) return 1 ;;
  esac
  printf '%s\n' "$gh"
  [[ $SSH_MODE == skip ]] || printf '%s\n' "$ssh"
  [[ $GPG_MODE == skip ]] || printf '%s\n' "$gpg"
}

# credential_prerequisites_missing: on Linux, the credential packages this
# host lacks, space-separated (they install as root).
credential_prerequisites_missing() {
  [[ $SSH_MODE == skip && $GPG_MODE == skip ]] && return 0
  local package candidates missing=""
  candidates=$(credential_package_candidates) || return 0
  while IFS= read -r package; do
    package_installed "$package" || missing+=" $package"
  done <<< "$candidates"
  printf '%s' "${missing# }"
}

install_credential_prerequisites() {
  [[ $SSH_MODE == skip && $GPG_MODE == skip ]] && return 0
  local tool
  local -a missing=()
  case $OS_FAMILY in
    macos)
      if [[ $SSH_MODE != skip ]]; then
        for tool in ssh ssh-keygen ssh-keyscan; do
          [[ -x /usr/bin/$tool ]] || die "macOS system SSH tool is missing: /usr/bin/$tool"
        done
      fi
      command -v gh >/dev/null 2>&1 || missing+=(gh)
      if [[ $GPG_MODE != skip ]] && ! command -v gpg >/dev/null 2>&1; then missing+=(gnupg); fi
      pkg_install ${missing[@]+"${missing[@]}"}
      return ;;
    apt|fedora|arch) ;;
    *) die "Unsupported credential package family: $OS_FAMILY" ;;
  esac
  IFS=' ' read -r -a missing <<< "$(credential_prerequisites_missing)"
  (( ${#missing[@]} > 0 )) || return 0
  ensure_sudo
  pkg_install "${missing[@]}"
}

ensure_git_identity() {
  local existing_name existing_email
  existing_name=$(git config --global user.name || true)
  existing_email=$(git config --global user.email || true)
  if [[ -z $existing_name ]]; then
    [[ -n $GIT_NAME ]] || die "GPG provisioning needs a Git name; pass --git-name"
    run git config --global user.name "$GIT_NAME"
    existing_name=$GIT_NAME
  fi
  if [[ -z $existing_email ]]; then
    [[ -n $GIT_EMAIL ]] || die "GPG provisioning needs a Git email; pass --git-email"
    run git config --global user.email "$GIT_EMAIL"
    existing_email=$GIT_EMAIL
  fi
  GIT_NAME=$existing_name
  GIT_EMAIL=$existing_email
}

ssh_public_material() {
  awk 'NF >= 2 { print $1 " " $2; exit }' "$1"
}

# github_key_scopes: the read scopes listing the selected keys needs. A
# default `gh auth login` grants neither.
github_key_scopes() {
  local scopes=""
  [[ $SSH_MODE == skip ]] || scopes=read:public_key
  [[ $GPG_MODE == skip ]] || scopes="${scopes:+$scopes,}read:gpg_key"
  printf '%s\n' "$scopes"
}

# github_key_list <endpoint> <jq> <SSH|GPG>: GITHUB_KEY_LIST becomes the
# account's keys from that endpoint. GitHub answers 404 (or 403) when the
# token lacks the read scope: that is the github-key-scope manual action with
# the exact `gh auth refresh`. Any other failure dies rather than guess that a
# key is unregistered. Runs in the current shell (a manual action exits 3).
GITHUB_KEY_LIST=""
github_key_list() {
  local endpoint=$1 jq=$2 kind=$3 output errors refresh
  output=$(mktemp)
  errors=$(mktemp)
  track_temp "$output"
  track_temp "$errors"
  while :; do
    if gh api --hostname github.com --paginate "$endpoint" --jq "$jq" > "$output" 2> "$errors"; then
      GITHUB_KEY_LIST=$(cat "$output")
      return 0
    fi
    grep -Eq 'HTTP 40[34]|needs the "(read|admin):' "$errors" || break
    refresh="gh auth refresh -h github.com -s $(github_key_scopes)"
    MANUAL_ACTION_OFFER=$refresh
    credential_manual_action github-key-scope '' "$refresh" \
      "GitHub CLI may not read your $kind keys: its token lacks the scope (a default gh auth login does not grant it). Grant read access yourself with: $refresh, then rerun."
  done
  cat "$errors" >&2
  die "Could not list GitHub $kind keys; refusing to guess (check network and gh auth)"
}

github_ssh_key_present() {
  local public_key=$1 material
  material=$(ssh_public_material "$public_key")
  [[ -n $material ]] || return 1
  github_key_list user/keys '.[].key' SSH
  awk 'NF >= 2 { print $1 " " $2 }' <<< "$GITHUB_KEY_LIST" | grep -qxF "$material"
}

# Manual actions end the run with status 3. A component that needs one (a
# missing chsh, a font to install on the Windows side of WSL) queues it and
# the run goes on; finish_manual_actions then prints every queued
# `manual-action` record on stdout, repeats the explanations and exits 3. A
# credential pause queues its own action and finishes at once (ONB-4).
PENDING_MANUAL_ACTIONS=""
PENDING_MANUAL_EXPLANATIONS=""
STEP_AWAITS_MANUAL_ACTION=0

# At a terminal in setup (INTERACTIVE_MANUAL=1) a credential manual action
# does not end the run: await_manual_action shows what to do and waits, and
# the caller checks again (`until <check>; do credential_manual_action ...;
# done`). MANUAL_ACTION_OFFER, when set for one action, is a command setup
# offers to run for the user (gh auth login or refresh); it is word-split.
INTERACTIVE_MANUAL=0
MANUAL_ACTION_OFFER=""

# await_manual_action <explanation>: with INTERACTIVE_MANUAL=1, ask whether
# the action is done. Succeeds when the user says it is (the caller checks
# again), or after running MANUAL_ACTION_OFFER for them; fails when they stop,
# or without a terminal, and the caller then ends the run with exit 3.
await_manual_action() {
  local explanation=$1 offer=$MANUAL_ACTION_OFFER
  local -a options=() command=()
  MANUAL_ACTION_OFFER=""
  [[ $INTERACTIVE_MANUAL -eq 1 ]] || return 1
  ui_section "Action needed"
  ui_note "$(waiting_explanation "$explanation")"
  if [[ -n $offer ]]; then
    IFS=' ' read -r -a command <<< "$offer"
    options+=("Run it for me now: $offer")
  fi
  options+=("Done: check again" "Stop here and finish later (exit 3)")
  ui_choose "Continue when it is done" 0 "${options[@]}"
  case $UI_REPLY in
    "Run it for me now: "*)
      "${command[@]}" || warn "$offer did not succeed"
      return 0 ;;
    "Done: check again") return 0 ;;
    *) return 1 ;;
  esac
}

# waiting_explanation <explanation>: the explanation as setup shows it while
# it waits in place. The explanations are written for a run that ends with
# exit 3 ("then rerun", "resume with reconcile"); here the run continues once
# the user is done, so those endings point to the choice below instead. The
# queued explanation (the checklist after "Stop here") keeps the original.
waiting_explanation() {
  local text=$1 from to
  from=', then rerun.'; to=', then choose "Done: check again" below.'
  text=${text//$from/$to}
  from=' Then rerun reconcile;'; to=' Then choose "Done: check again" below;'
  text=${text//$from/$to}
  from=' Resume with reconcile when no key generation remains pending.'; to=' Then choose "Done: check again" below.'
  text=${text//$from/$to}
  printf '%s\n' "$text"
}

# queue_manual_action <action> <public path> <destination> <explanation>
queue_manual_action() {
  local action=$1 public_path=$2 destination=$3 explanation=$4 field
  for field in "$action" "$public_path" "$destination"; do
    [[ $field != *$'\t'* && $field != *$'\n'* && $field != *$'\r'* ]] ||
      die "Manual-action fields may not contain tabs or newlines"
  done
  [[ $action =~ ^[a-z][a-z-]+$ ]] || die "Invalid manual action name"
  PENDING_MANUAL_ACTIONS+=$(printf 'manual-action\t%s\t%s\t%s' "$action" "$public_path" "$destination")$'\n'
  PENDING_MANUAL_EXPLANATIONS+="${explanation//$'\n'/ }"$'\n'
  warn "$explanation"
}

# finish_manual_actions [final]: print every queued manual action and exit 3.
# In setup the actions are a checklist instead of records, and at the end of
# a run (`final`) setup lists them and returns: what is left is for the user
# to do by hand (a missing chsh, a font on the Windows side of WSL).
finish_manual_actions() {
  [[ -n $PENDING_MANUAL_ACTIONS ]] || return 0
  if [[ ${COMMAND:-} == setup ]]; then
    printf '\n%s\n' "Still to do by hand:" >&2
    printf '%s' "$PENDING_MANUAL_EXPLANATIONS" | sed 's/^/  [ ] /' >&2
    [[ ${1:-} != final ]] || return 0
    # shellcheck disable=SC2153  # TARGET is defined in install.sh
    warn "Setup stopped for the action above (exit 3). Once it is done, finish with: bash $TARGET/install.sh setup (choose the saved choices)"
    exit 3
  fi
  printf '%s' "$PENDING_MANUAL_ACTIONS"
  if [[ $PENDING_MANUAL_ACTIONS == *$'manual-action\trun-in-terminal\t'* ]]; then
    # Preflight stopped before any change and before the profile was saved, so
    # there is nothing for reconcile to resume: the command itself is the fix.
    warn "Manual action required (exit 3). Nothing was changed; run the command above in your own terminal. There is nothing to resume."
  else
    # shellcheck disable=SC2153  # TARGET is defined in install.sh
    warn "Manual action required (exit 3). Complete each manual-action record above, then resume with: bash $TARGET/install.sh reconcile --yes"
  fi
  printf '%s' "$PENDING_MANUAL_EXPLANATIONS" | sed 's/^/  - /' >&2
  exit 3
}

credential_manual_action() {
  local action=$1 public_path=$2 destination=$3 explanation=$4 field material
  for field in "$action" "$public_path" "$destination"; do
    [[ $field != *$'\t'* && $field != *$'\n'* && $field != *$'\r'* ]] ||
      die "Manual-action fields may not contain tabs or newlines"
  done
  [[ $action =~ ^[a-z][a-z-]+$ ]] || die "Invalid manual action name"
  case $action in
    register-ssh-key)
      material=$(ssh_public_material "$public_path")
      [[ $material == ssh-* || $material == ecdsa-* || $material == sk-* ]] || die "Invalid SSH public material"
      printf 'SSH public key:\n%s\nFingerprint:\n' "$material" >&2
      ssh-keygen -lf "$public_path" >&2 || die "Could not fingerprint public SSH key" ;;
    register-gpg-key)
      if ! grep -qx -- '-----BEGIN PGP PUBLIC KEY BLOCK-----' "$public_path" ||
         ! grep -qx -- '-----END PGP PUBLIC KEY BLOCK-----' "$public_path" ||
         grep -q -- 'PRIVATE KEY' "$public_path"; then die "Invalid public GPG export"; fi
      [[ $GPG_KEY_ID =~ ^[A-Fa-f0-9]{40}$ || $GPG_KEY_ID =~ ^[A-Fa-f0-9]{64}$ ]] || die "Invalid GPG fingerprint"
      printf 'GPG public key (fingerprint %s):\n' "$GPG_KEY_ID" >&2
      cat "$public_path" >&2 ;;
  esac
  if await_manual_action "$explanation"; then return 0; fi
  queue_manual_action "$action" "$public_path" "$destination" "$explanation"
  if [[ ${SSH_MODE:-skip} == generate || ${GPG_MODE:-skip} == generate ]]; then
    warn "Key generation is still pending. After completing the manual action, resume apply with the original approved choices; select reuse for every key already created (SSH: --ssh reuse --ssh-key '$SSH_KEY_PATH' when present). Reconcile will not generate the pending key. Obtain new approval only if the choices change."
  fi
  finish_manual_actions
}

# github_login_scopes: what a gh auth login setup offers asks for, so the
# key and email checks below need no refresh afterwards.
github_login_scopes() {
  local scopes
  scopes=$(github_key_scopes)
  [[ $GPG_MODE == skip ]] || scopes="${scopes:+$scopes,}user:email"
  printf '%s\n' "$scopes"
}

ensure_github_auth() {
  until gh auth status --hostname github.com >/dev/null 2>&1; do
    MANUAL_ACTION_OFFER="gh auth login --hostname github.com --scopes $(github_login_scopes)"
    credential_manual_action github-login '' https://github.com/login \
      "Authenticate GitHub CLI yourself with gh auth login --hostname github.com, then rerun."
  done
}

verify_github_api() {
  GITHUB_LOGIN=$(gh api --hostname github.com user --jq '.login') || die "GitHub API authentication/connectivity verification failed"
  [[ $GITHUB_LOGIN =~ ^[A-Za-z0-9-]+$ ]] || die "GitHub API returned an invalid account login"
}

github_email_is_verified() {
  local email=$1 verified
  until verified=$(gh api --hostname github.com user/emails --jq '.[] | select(.verified == true) | .email' 2>/dev/null); do
    MANUAL_ACTION_OFFER="gh auth refresh --hostname github.com -s user:email"
    credential_manual_action github-email-scope '' https://github.com/settings/emails \
      "Grant GitHub CLI email-read access yourself with gh auth refresh --hostname github.com -s user:email, then rerun."
  done
  grep -qxiF "$email" <<< "$verified"
}

ensure_github_known_hosts() {
  local approved scanned verified known_file known_tmp host key_type key material existing
  approved=$(mktemp)
  scanned=$(mktemp)
  verified=$(mktemp)
  track_temp "$approved"
  track_temp "$scanned"
  track_temp "$verified"
  gh api --hostname github.com meta --jq '.ssh_keys[]' > "$approved" || die "Could not obtain GitHub's published SSH host keys"
  ssh-keyscan -T 15 -t rsa,ecdsa,ed25519 github.com > "$scanned" 2>/dev/null ||
    die "Could not scan GitHub SSH host keys"
  # ssh-keyscan output is space-separated; say so explicitly rather than rely
  # on whatever IFS the caller has.
  while IFS=$' \t' read -r host key_type key _; do
    material="$key_type $key"
    grep -qxF "$material" "$approved" && printf '%s %s %s\n' "$host" "$key_type" "$key" >> "$verified"
  done < "$scanned"
  [[ -s $verified ]] || die "GitHub SSH host keys did not match GitHub's published metadata"
  mkdir -p "$HOME/.ssh"
  chmod 700 "$HOME/.ssh"
  # A symlinked known_hosts (dotfile managers do this) is updated where it
  # points, keeping the link: the new file replaces the target, in the
  # target's directory.
  known_file=$(resolve_config_path "$HOME/.ssh/known_hosts")
  [[ ! -e $known_file || -f $known_file ]] || die "$HOME/.ssh/known_hosts is not a regular file: $known_file"
  [[ -d $(dirname -- "$known_file") ]] ||
    die "$HOME/.ssh/known_hosts links to $known_file, whose directory does not exist; create it or remove the link"
  known_tmp=$(mktemp "$(dirname -- "$known_file")/.known-hosts.tmp.XXXXXX")
  track_temp "$known_tmp"
  if [[ -f $known_file ]]; then cp "$known_file" "$known_tmp"; fi
  while IFS=$' \t' read -r host key_type key; do
    material="$key_type $key"
    existing=$(ssh-keygen -F "$host" -f "$known_tmp" 2>/dev/null | awk 'NF >= 3 && $1 !~ /^#/ { print $2 " " $3 }' || true)
    grep -qxF "$material" <<< "$existing" || printf '%s %s %s\n' "$host" "$key_type" "$key" >> "$known_tmp"
  done < "$verified"
  chmod 600 "$known_tmp"
  mv -f "$known_tmp" "$known_file"
}

provision_ssh() {
  [[ $SSH_MODE == skip ]] && return 0
  if [[ $DRY_RUN -eq 1 ]]; then
    say "Would prepare the selected SSH key, check registration, and verify selected-key and ordinary GitHub SSH authentication; missing registration requires manual action"
    return 0
  fi
  if [[ $COMMAND == reconcile && $SSH_MODE == generate ]]; then
    credential_manual_action select-ssh-key '' "$PROFILE_FILE" \
      "Reconciliation will not generate credentials. Explicitly select an existing SSH key or approve generation through apply."
  fi
  command -v gh >/dev/null 2>&1 || die "SSH provisioning requires gh; install/authenticate it first"
  ensure_github_auth
  verify_github_api
  local key=${SSH_KEY_PATH:-$HOME/.ssh/id_ed25519}
  if [[ $SSH_MODE == reuse ]]; then
    [[ -n $SSH_KEY_PATH && -f $key ]] || die "Chosen SSH private key does not exist: $key"
  else
    [[ ! -e $key && ! -L $key && ! -e $key.pub && ! -L $key.pub ]] ||
      die "Refusing to replace or silently reuse an existing SSH key; select it explicitly with --ssh reuse --ssh-key $key"
    run mkdir -p "$(dirname -- "$key")"
    if [[ $(dirname -- "$key") == "$HOME/.ssh" ]]; then chmod 700 "$HOME/.ssh"; fi
    if [[ $SSH_PASSPHRASE_MODE == prompt ]]; then
      run ssh-keygen -t ed25519 -f "$key"
    else
      warn "Generating $key WITHOUT a passphrase (--ssh-passphrase empty). Anyone who can read the file can use the key."
      run ssh-keygen -t ed25519 -f "$key" -N "" -q
    fi
  fi
  local derived_public
  derived_public=$(mktemp)
  track_temp "$derived_public"
  ssh-keygen -y -f "$key" > "$derived_public"
  if [[ ! -e $key.pub && ! -L $key.pub ]]; then
    mv -f "$derived_public" "$key.pub"
    chmod 644 "$key.pub"
  elif [[ ! -f $key.pub || $(ssh_public_material "$derived_public") != "$(ssh_public_material "$key.pub")" ]]; then
    die "Existing public key does not match the selected private key: $key.pub"
  fi
  SSH_KEY_PATH=$key
  SSH_MODE=reuse
  write_profile
  until github_ssh_key_present "$key.pub"; do
    credential_manual_action register-ssh-key "$key.pub" https://github.com/settings/ssh/new \
      "Register this public SSH key yourself on GitHub account $GITHUB_LOGIN (https://github.com/settings/ssh/new): $key.pub. Resume with reconcile when no key generation remains pending."
  done
  ensure_github_known_hosts
  local ssh_output expected="Hi $GITHUB_LOGIN! You've successfully authenticated"
  # BatchMode: a probe never prompts (for a passphrase, a password or a host
  # key); a key that needs one fails the probe and gets the manual action.
  until ssh_output=$(ssh -i "$key" -F /dev/null -o BatchMode=yes -o IdentitiesOnly=yes -o ConnectTimeout=15 -o StrictHostKeyChecking=yes -T git@github.com 2>&1 || true)
    [[ $ssh_output == *"$expected"* ]]; do
    credential_manual_action verify-ssh-key "$key.pub" https://github.com/settings/keys \
      "The selected SSH key did not authenticate as $GITHUB_LOGIN. Check the selected key and GitHub account, then rerun."
  done
  until ssh_output=$(ssh -o BatchMode=yes -o ConnectTimeout=15 -o StrictHostKeyChecking=yes -T git@github.com 2>&1 || true)
    [[ $ssh_output == *"$expected"* ]]; do
    warn "Effective ordinary SSH settings for github.com:"
    ssh -G github.com 2>/dev/null | awk '$1 == "identityfile" || $1 == "identitiesonly" || $1 == "hostname" || $1 == "user"' >&2 || true
    credential_manual_action configure-ssh-key "$key.pub" "$HOME/.ssh/config" \
      "Ordinary SSH did not authenticate as $GITHUB_LOGIN. Configure github.com IdentityFile for $key and IdentitiesOnly yes yourself (or your agent), then rerun. No SSH or Git protocol configuration was changed."
  done
}

# Emit "<sec|ssb>\t<fpr>" while draining all gpg output to avoid SIGPIPE.
gpg_secret_key_record() {
  local target=$1
  gpg --batch --with-colons --list-secret-keys "$target" 2>/dev/null | awk -F: -v want="$target" '
    BEGIN { want=toupper(want); kind=""; match_kind=""; fpr="" }
    /^(sec|ssb):/ { kind=$1; next }
    /^fpr:/ {
      if (toupper($10) == want && fpr == "") { fpr=$10; match_kind=kind }
    }
    END {
      if (fpr == "") exit 1
      printf "%s\t%s\n", match_kind, fpr
    }
  '
}

gpg_secret_fingerprint() {
  local kind fpr
  IFS=$'\t' read -r kind fpr <<< "$(gpg_secret_key_record "$1")" || return 1
  [[ $kind == sec ]] || return 1
  printf '%s\n' "$fpr"
}

gpg_key_has_email() {
  local fingerprint=$1 email=$2
  gpg --batch --with-colons --list-keys "$fingerprint" 2>/dev/null | awk -F: -v email="<$email>" '
    BEGIN { email=tolower(email) }
    /^uid:/ && index(tolower($10), email) { found=1 }
    END { exit !found }
  '
}

github_gpg_key_present() {
  local fingerprint=$1
  github_key_list user/gpg_keys '.[].key_id' GPG
  awk -v fingerprint="$fingerprint" '
    BEGIN { fingerprint=toupper(fingerprint) }
    {
      remote=toupper($0)
      if (remote ~ /^[0-9A-F]+$/ && length(remote) == 16 && length(remote) <= length(fingerprint) &&
          substr(fingerprint, length(fingerprint) - length(remote) + 1) == remote) found=1
    }
    END { exit !found }
  ' <<< "$GITHUB_KEY_LIST"
}

# previously_generated_gpg_key <email>: print the key an earlier run generated
# (GPG_GENERATED_KEY, kept in the saved profile) when its secret key is still
# in the keyring with a user ID for <email>.
previously_generated_gpg_key() {
  local email=$1 recorded=${GPG_GENERATED_KEY:-} found
  [[ $recorded =~ ^[A-Fa-f0-9]{40}$ || $recorded =~ ^[A-Fa-f0-9]{64}$ ]] || return 1
  found=$(gpg_secret_fingerprint "$recorded") || return 1
  [[ $(printf '%s' "$found" | tr '[:lower:]' '[:upper:]') == "$(printf '%s' "$recorded" | tr '[:lower:]' '[:upper:]')" ]] || return 1
  gpg_key_has_email "$found" "$email" || return 1
  printf '%s\n' "$found"
}

provision_gpg() {
  [[ $GPG_MODE == skip ]] && return 0
  if [[ $DRY_RUN -eq 1 ]]; then
    say "Would prepare the selected GPG key, verify signing and registration, and enable commit signing; missing registration requires manual action"
    return 0
  fi
  if [[ $COMMAND == reconcile && $GPG_MODE == generate ]]; then
    credential_manual_action select-gpg-key '' "$PROFILE_FILE" \
      "Reconciliation will not generate credentials. Explicitly select an existing GPG fingerprint or approve generation through apply."
  fi
  command -v gpg >/dev/null 2>&1 || die "GPG provisioning requires gpg; install it first"
  command -v gh >/dev/null 2>&1 || die "GPG provisioning requires gh; install/authenticate it first"
  ensure_github_auth
  verify_github_api
  ensure_git_identity
  local name email keyid="" creation_output exported_key
  name=$(git config --global user.name || true)
  email=$(git config --global user.email || true)
  [[ -n $name && -n $email ]] || die "Set global git user.name and user.email before GPG provisioning"
  github_email_is_verified "$email" || die "Git email is not verified on the authenticated GitHub account: $email"
  if [[ $GPG_MODE == reuse ]]; then
    [[ $GPG_KEY_ID =~ ^[A-Fa-f0-9]{40}$ || $GPG_KEY_ID =~ ^[A-Fa-f0-9]{64}$ ]] || die "Select a full GPG fingerprint"
    # gpg exits 2 for a key it does not have; that is the "not found" below.
    keyid=$(gpg_secret_fingerprint "$GPG_KEY_ID") || keyid=""
    [[ -n $keyid ]] || die "The selected GPG secret key was not found: $GPG_KEY_ID"
    [[ $(printf '%s' "$keyid" | tr '[:lower:]' '[:upper:]') == "$(printf '%s' "$GPG_KEY_ID" | tr '[:lower:]' '[:upper:]')" ]] || die "GPG returned a different key from the selected fingerprint"
  elif keyid=$(previously_generated_gpg_key "$email"); then
    # A retried generate (after the registration pause, say) must not create
    # a second key: the one this profile generated is still here.
    say "Reusing the GPG key an earlier run generated: $keyid"
  else
    if [[ $GPG_PASSPHRASE_MODE == prompt ]]; then
      creation_output=$(gpg --status-fd 1 --quick-generate-key "$name <$email>" ed25519 sign never)
    else
      warn "Creating a GPG signing key WITHOUT a passphrase (--gpg-passphrase empty). Anyone who can read your keyring can sign as you."
      creation_output=$(gpg --batch --status-fd 1 --pinentry-mode loopback --passphrase '' --quick-generate-key "$name <$email>" ed25519 sign never)
    fi
    keyid=$(awk '$2 == "KEY_CREATED" {print $4; exit}' <<< "$creation_output")
    GPG_GENERATED_KEY=$keyid
  fi
  [[ $keyid =~ ^[A-Fa-f0-9]{40}$ || $keyid =~ ^[A-Fa-f0-9]{64}$ ]] || die "No valid GPG fingerprint found"
  gpg_key_has_email "$keyid" "$email" || die "Selected GPG key has no user ID for the Git email $email"
  # Save the fingerprint before signing/upload verification so a partial
  # failure retries this exact key instead of creating another one.
  GPG_KEY_ID=$keyid
  GPG_MODE=reuse
  write_profile
  local temp_repo
  temp_repo=$(mktemp -d)
  track_temp "$temp_repo"
  git -C "$temp_repo" init -q
  git -C "$temp_repo" config user.name "$name"
  git -C "$temp_repo" config user.email "$email"
  git -C "$temp_repo" config gpg.format openpgp
  git -C "$temp_repo" config user.signingkey "$keyid"
  git -C "$temp_repo" config commit.gpgsign true
  if ! git -c core.hooksPath=/dev/null -c core.fsmonitor=false -C "$temp_repo" commit --allow-empty -S -m 'Verify Leo profiles signing setup' >/dev/null; then
    rm -rf "$temp_repo"
    die "GPG key cannot sign a Git commit"
  fi
  rm -rf "$temp_repo"
  if ! github_gpg_key_present "$keyid"; then
    prepare_local_dir
    exported_key="$LOCAL_DIR/gpg-public-$keyid.asc"
    local export_tmp
    export_tmp=$(mktemp "$LOCAL_DIR/.gpg-public.XXXXXX")
    track_temp "$export_tmp"
    gpg --armor --export "$keyid" > "$export_tmp"
    [[ -s $export_tmp ]] || die "GPG did not export public key material"
    chmod 600 "$export_tmp"
    mv -f "$export_tmp" "$exported_key"
    until github_gpg_key_present "$keyid"; do
      credential_manual_action register-gpg-key "$exported_key" https://github.com/settings/gpg/new \
        "Register this public GPG key yourself on GitHub account $GITHUB_LOGIN (https://github.com/settings/gpg/new): $exported_key. Then rerun reconcile; global commit signing is not enabled until registration is verified."
    done
  fi
  git config --global user.signingkey "$keyid"
  git config --global gpg.format openpgp
  git config --global commit.gpgsign true
}
