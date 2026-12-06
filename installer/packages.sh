#!/usr/bin/env bash
# Sourced by install.sh; shares the installer context.
# shellcheck disable=SC2034

# SUDO: the prefix for every command that needs root, empty when the
# installer already runs as root (containers), so nothing there depends on a
# sudo binary (CQ-7). run_root and the /etc/shells edit in config.sh use it.
SUDO=sudo
[[ $EUID -ne 0 ]] || SUDO=""

# sudo resets the environment, which drops a proxy the package managers need
# behind a corporate or regional proxy (ONB-10). When any of these is set,
# run_root asks sudo to keep them all.
sudo_preserve_proxy_flag() {
  local name list=""
  for name in http_proxy https_proxy no_proxy HTTP_PROXY HTTPS_PROXY NO_PROXY ALL_PROXY all_proxy; do
    list="${list:+$list,}$name"
  done
  for name in http_proxy https_proxy no_proxy HTTP_PROXY HTTPS_PROXY NO_PROXY ALL_PROXY all_proxy; do
    if [[ -n ${!name-} ]]; then
      printf -- '--preserve-env=%s\n' "$list"
      return 0
    fi
  done
  return 1
}

# run_root <command...>: `run` with the root prefix.
run_root() {
  local preserve
  if [[ -z $SUDO ]]; then
    run "$@"
  elif preserve=$(sudo_preserve_proxy_flag); then
    run "$SUDO" "$preserve" "$@"
  else
    run "$SUDO" "$@"
  fi
}

# Homebrew through the USTC mirror: the same three variables as
# __leos_brew_china_export in zsh/path/brew.zsh, which a test keeps equal.
# `--brew-mirror china` applies them to this run (including a Homebrew
# bootstrap) and sets the runtime flag that brew.zsh reads; `none` clears it.
# Without the option, the existing flag decides, so reconcile follows it.
BREW_CHINA_GIT_REMOTE="https://mirrors.ustc.edu.cn/brew.git"
BREW_CHINA_BOTTLE_DOMAIN="https://mirrors.ustc.edu.cn/homebrew-bottles"
BREW_CHINA_API_DOMAIN="https://mirrors.ustc.edu.cn/homebrew-bottles/api"
brew_mirror_effective() {
  case $BREW_MIRROR in
    china|none) printf '%s\n' "$BREW_MIRROR" ;;
    *) if [[ -f $LOCAL_DIR/flags/brew-china ]]; then printf 'china\n'; else printf 'none\n'; fi ;;
  esac
}

apply_brew_mirror() {
  [[ $OS_FAMILY == macos ]] || return 0
  if [[ $BREW_MIRROR == china ]]; then
    if [[ $DRY_RUN -eq 1 ]]; then
      say "Would set the Homebrew mirror flag $LOCAL_DIR/flags/brew-china"
    else
      prepare_local_dir
      : > "$LOCAL_DIR/flags/brew-china"
      chmod 600 "$LOCAL_DIR/flags/brew-china"
    fi
  elif [[ $BREW_MIRROR == none && -e $LOCAL_DIR/flags/brew-china ]]; then
    if [[ $DRY_RUN -eq 1 ]]; then
      say "Would remove the Homebrew mirror flag $LOCAL_DIR/flags/brew-china"
    else
      rm -f -- "$LOCAL_DIR/flags/brew-china"
    fi
  fi
  if [[ $(brew_mirror_effective) == china ]]; then
    say "Using the USTC Homebrew mirror for brew.git, metadata and bottles"
    export HOMEBREW_BREW_GIT_REMOTE=$BREW_CHINA_GIT_REMOTE
    export HOMEBREW_BOTTLE_DOMAIN=$BREW_CHINA_BOTTLE_DOMAIN
    export HOMEBREW_API_DOMAIN=$BREW_CHINA_API_DOMAIN
  fi
}

ensure_sudo() {
  [[ $OS_FAMILY == macos ]] && return 0
  [[ $DRY_RUN -eq 1 || -z $SUDO ]] && return 0
  command -v sudo >/dev/null 2>&1 || die "Install sudo or run with package-manager privileges before setup"
  sudo -v
}

# sudo's cached login outlives a few minutes only, and the Ruby compile takes
# longer. Before it, refresh_sudo renews the login (sudo -n -v while it is
# still cached, else sudo -v at a terminal) and sudo_keepalive_start keeps it
# fresh in the background until sudo_keepalive_stop, so a root action after
# the compile (chsh, credential packages) neither prompts mid-run nor fails
# unattended. Only when the plan runs anything through sudo (SUDO_PLANNED,
# set by preflight).
SUDO_PLANNED=0
SUDO_KEEPALIVE_PID=""
refresh_sudo() {
  [[ $SUDO_PLANNED -eq 1 && $DRY_RUN -eq 0 && -n $SUDO ]] || return 0
  if sudo -n -v 2>/dev/null; then return 0; fi
  if stdin_is_terminal; then
    say "Renewing sudo's login before a long step; root is needed again after it"
    sudo -v || die "sudo authentication failed"
  fi
}

sudo_keepalive_start() {
  refresh_sudo
  [[ $SUDO_PLANNED -eq 1 && $DRY_RUN -eq 0 && -n $SUDO && -z $SUDO_KEEPALIVE_PID ]] || return 0
  sudo -n true 2>/dev/null || return 0
  (
    trap - ERR
    while sleep 50; do
      kill -0 "$INSTALLER_PID" 2>/dev/null || exit 0
      sudo -n -v 2>/dev/null || exit 0
    done
  ) >/dev/null 2>&1 &
  SUDO_KEEPALIVE_PID=$!
}

sudo_keepalive_stop() {
  [[ -n $SUDO_KEEPALIVE_PID ]] || return 0
  kill "$SUDO_KEEPALIVE_PID" 2>/dev/null || true
  wait "$SUDO_KEEPALIVE_PID" 2>/dev/null || true
  SUDO_KEEPALIVE_PID=""
}

# apt indexes are refreshed once per run, before the first apt-get operation.
APT_INDEX_UPDATED=0
apt_update_once() {
  [[ $APT_INDEX_UPDATED -eq 0 ]] || return 0
  run_root apt-get update
  APT_INDEX_UPDATED=1
}

# apt_get <arguments...>: apt-get as root, never stopping at a prompt. A
# changed configuration file keeps the local version unless the package's
# default is to replace an unmodified one (BP-7), as unattended upgrades do.
apt_get() {
  run_root env DEBIAN_FRONTEND=noninteractive apt-get \
    -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold "$@"
}

# GitHub CLI's own apt repository, for dev-tools on Debian/Ubuntu: the
# distributions' gh is years old (2.4 on Ubuntu 22.04, 2.23 on Debian 12).
# This follows cli/cli's docs/install_linux.md: the binary keyring in
# /etc/apt/keyrings (mode 644) and a one-line source naming it. The keyring is
# checked against the SHA-256 GitHub publishes there; it holds the signing
# keys 2C6106201985B60E6C7AC87323F3D4EA75716059 and
# 7F38BBB59D064DBCB3D84D725612B36462313325. tests/release-artifacts-test.sh
# checks the digest against the live file. Like Fedora's RPM Fusion, the
# repository is added only when the packages step runs the package manager,
# and never twice: a correct existing setup, or any other enabled apt source
# that already names the repository (which a second Signed-By would make apt
# reject), is left alone. A source that names it but is disabled (a deb822
# stanza with `Enabled: no`, or a commented-out one-line entry) does not
# count: apt ignores it, so it cannot conflict with ours, and skipping setup
# would leave the distribution's old gh in place. APT_ETC moves /etc/apt for
# tests.
GH_APT_REPOSITORY="https://cli.github.com/packages"
GH_APT_KEYRING_URL="https://cli.github.com/packages/githubcli-archive-keyring.gpg"
GH_APT_KEYRING_SHA256="6084d5d7bd8e288441e0e94fc6275570895da18e6751f70f057485dc2d1a811b"
APT_ETC=/etc/apt
gh_apt_keyring() { printf '%s/keyrings/githubcli-archive-keyring.gpg\n' "$APT_ETC"; }
gh_apt_list() { printf '%s/sources.list.d/github-cli.list\n' "$APT_ETC"; }
gh_apt_source_line() {
  printf 'deb [arch=%s signed-by=%s] %s stable main\n' \
    "$(dpkg --print-architecture)" "$(gh_apt_keyring)" "$GH_APT_REPOSITORY"
}

# gh_apt_source_status <file>: `enabled` when an apt source in <file> names
# GitHub CLI's repository and apt would use it, `disabled` when only disabled
# entries name it, `none` otherwise. A *.sources file is deb822: stanzas
# separated by blank lines, field names case-insensitive, `Enabled:` with one
# of apt's false values switching a stanza off, and only a stanza whose URIs
# field holds the repository counting. Anything else is one-line format: `#`
# starts a comment, so a commented-out entry is disabled, as apt reads it, and
# only the URI after `deb`/`deb-src` and any [options] counts.
gh_apt_source_status() {
  local format=one-line
  [[ $1 == *.sources ]] && format=deb822
  awk -v repo="$GH_APT_REPOSITORY" -v format="$format" '
    function norm(uri) { sub(/\/+$/, "", uri); return uri }
    function names_repo(uris,   n, i, parts) {
      n = split(uris, parts, /[ \t\r]+/)
      for (i = 1; i <= n; i++) if (parts[i] != "" && norm(parts[i]) == repo) return 1
      return 0
    }
    function end_stanza(   enabled) {
      if (in_stanza && names_repo(fields["uris"])) {
        enabled = tolower(fields["enabled"])
        gsub(/[ \t\r]/, "", enabled)
        if (enabled ~ /^(no|false|off|0|without|disable)$/) found_disabled = 1
        else found_enabled = 1
      }
      split("", fields)
      in_stanza = 0
      current = ""
    }
    format == "deb822" {
      if ($0 ~ /^[ \t\r]*$/) { end_stanza(); next }
      if ($0 ~ /^[ \t]*#/) next
      if ($0 ~ /^[ \t]/) {
        if (current != "") fields[current] = fields[current] " " $0
        next
      }
      colon = index($0, ":")
      if (colon == 0) next
      current = tolower(substr($0, 1, colon - 1))
      gsub(/[ \t]/, "", current)
      fields[current] = substr($0, colon + 1)
      in_stanza = 1
      next
    }
    {
      line = $0
      hash = index(line, "#")
      if (hash) line = substr(line, 1, hash - 1)
      lb = index(line, "[")
      rb = index(line, "]")
      if (lb && rb > lb) line = substr(line, 1, lb - 1) " " substr(line, rb + 1)
      sub(/^[ \t]+/, "", line)
      n = split(line, words, /[ \t\r]+/)
      if (n >= 2 && (words[1] == "deb" || words[1] == "deb-src") && norm(words[2]) == repo) found_enabled = 1
      else if ($0 ~ /^[ \t]*#/ && index($0, repo)) found_disabled = 1
    }
    END {
      if (format == "deb822") end_stanza()
      print found_enabled ? "enabled" : (found_disabled ? "disabled" : "none")
    }
  ' "$1"
}

# gh_apt_other_sources: a `<status>\t<file>` line for each apt source file
# other than our own list whose status is not `none`.
gh_apt_other_sources() {
  local list file status
  list=$(gh_apt_list)
  for file in "$APT_ETC/sources.list" "$APT_ETC"/sources.list.d/*.list "$APT_ETC"/sources.list.d/*.sources; do
    [[ -f $file && $file != "$list" ]] || continue
    status=$(gh_apt_source_status "$file")
    [[ $status == none ]] || printf '%s\t%s\n' "$status" "$file"
  done
}

# gh_apt_repository_state: `configured` (our source line and the pinned
# keyring are in place), `other` (another enabled apt source names the
# repository), `disabled` (only disabled sources name it, so ours is added) or
# `missing`.
gh_apt_repository_state() {
  local list keyring others
  list=$(gh_apt_list)
  keyring=$(gh_apt_keyring)
  if [[ -f $list && -f $keyring ]] && [[ $(cat "$list") == "$(gh_apt_source_line)" ]] &&
    [[ $(sha256 "$keyring") == "$GH_APT_KEYRING_SHA256" ]]; then
    printf 'configured\n'
    return 0
  fi
  others=$(gh_apt_other_sources)
  case $'\n'"$others" in
    *$'\n'enabled$'\t'*) printf 'other\n' ;;
    *$'\n'disabled$'\t'*) printf 'disabled\n' ;;
    *) printf 'missing\n' ;;
  esac
}

gh_apt_repository_needed() {
  [[ $OS_FAMILY == apt ]] || return 1
  has_csv_item "$SELECTED_GROUPS" dev-tools || return 1
  case $(gh_apt_repository_state) in
    missing|disabled) return 0 ;;
    *) return 1 ;;
  esac
}

# gh_apt_disabled_source: when the repository is being added although a
# disabled source names it, the first such file; fails otherwise.
gh_apt_disabled_source() {
  gh_apt_repository_needed || return 1
  local others
  others=$(gh_apt_other_sources)
  [[ $'\n'"$others" == *$'\n'disabled$'\t'* ]] || return 1
  others=${others#*disabled$'\t'}
  printf '%s\n' "${others%%$'\n'*}"
}

ensure_gh_apt_repository() {
  gh_apt_repository_needed || return 0
  local keyring list temp disabled
  keyring=$(gh_apt_keyring)
  list=$(gh_apt_list)
  say "Adding GitHub CLI's apt repository ($GH_APT_REPOSITORY): the distribution's gh is outdated"
  if disabled=$(gh_apt_disabled_source); then
    say "The disabled apt source for it in $disabled is left as it is"
  fi
  temp=$(mktemp -d "${TMPDIR:-/tmp}/leos-gh-apt.XXXXXX")
  track_temp "$temp"
  download_verified "$GH_APT_KEYRING_URL" "$GH_APT_KEYRING_SHA256" "$temp/keyring.gpg"
  say "GitHub CLI keyring SHA-256: $GH_APT_KEYRING_SHA256"
  gh_apt_source_line > "$temp/github-cli.list"
  run_root install -d -m 755 "${keyring%/*}" "${list%/*}"
  run_root install -m 644 "$temp/keyring.gpg" "$keyring"
  run_root install -m 644 "$temp/github-cli.list" "$list"
  # The next apt-get install must see the new repository's index.
  APT_INDEX_UPDATED=0
}

# apt_zoxide_outdated: on Debian/Ubuntu with dev-tools, the one-line warning
# when apt's zoxide candidate predates 0.8 (Debian 12 and Ubuntu 22.04 carry
# 0.4.3) and no other zoxide is on PATH; fails silently otherwise, including
# when apt-cache knows no candidate.
zoxide_on_path() { type -P zoxide 2>/dev/null; }
apt_zoxide_outdated() {
  [[ $OS_FAMILY == apt ]] || return 1
  has_csv_item "$SELECTED_GROUPS" dev-tools || return 1
  local existing key value rest candidate="" version major minor
  existing=$(zoxide_on_path) || existing=""
  [[ -z $existing || $existing == /usr/bin/zoxide ]] || return 1
  while read -r key value rest; do
    if [[ $key == Candidate: ]]; then candidate=$value; break; fi
  done < <(apt-cache policy zoxide 2>/dev/null)
  [[ -n $candidate && $candidate != "(none)" ]] || return 1
  version=${candidate#*:}
  major=${version%%.*}
  minor=${version#*.}
  minor=${minor%%[!0-9]*}
  [[ $major =~ ^[0-9]+$ && $minor =~ ^[0-9]+$ ]] || return 1
  (( major == 0 && minor < 8 )) || return 1
  printf 'apt'"'"'s zoxide %s predates 0.8, so z and zi may behave differently; for a current one, run cargo install zoxide --locked or put zoxide'"'"'s release binary in ~/.local/bin\n' "$candidate"
}

# pkg_install <packages...>: install packages with the host package manager.
# The bootstrap, the packages step and the credential prerequisites all use
# this one definition (CQ-3).
#
# Arch never installs against a stale sync database: Arch does not support
# partial upgrades, and an old database names package versions the mirrors no
# longer carry. Whenever anything is missing it syncs and upgrades the whole
# system in the same transaction (BP-8); inspect discloses this.
pkg_install() {
  (( $# )) || return 0
  case $OS_FAMILY in
    macos)
      ensure_brew
      run brew install "$@" ;;
    apt)
      apt_update_once
      apt_get install -y "$@" ;;
    fedora) run_root dnf install -y "$@" ;;
    arch) run_root pacman -Syu --needed --noconfirm "$@" ;;
    *) die "Unsupported package family: $OS_FAMILY" ;;
  esac
}

# Fedora ships ffmpeg-free; the media group's full ffmpeg comes from RPM
# Fusion. Everything else installs normally. ffmpeg alone then replaces
# ffmpeg-free with `dnf swap ... --allowerasing`, RPM Fusion's documented
# method, so package removal is scoped to that swap (SEC-4). Without
# ffmpeg-free, Fedora's split libraries (libswresample-free, libavcodec-free,
# ...) can still be installed as other packages' dependencies, and they
# conflict with RPM Fusion's ffmpeg-libs; the plain install then needs the
# same scoped --allowerasing to replace them.
verify_rpm_signature() {
  local rpm_file=$1 out
  out=$(rpmkeys --checksig "$rpm_file" 2>&1) || return 1
  [[ $out != *"NOT OK"* ]] || return 1
  [[ $out == *signatures* || $out == *pgp* || $out == *gpg* ]]
}

FEDORA_FFMPEG_SWAP=(dnf swap -y ffmpeg-free ffmpeg --allowerasing)
FEDORA_FFMPEG_INSTALL=(dnf install -y --allowerasing ffmpeg)
fedora_install_media() {
  local package
  local -a others=()
  for package in "$@"; do
    [[ $package == ffmpeg ]] || others+=("$package")
  done
  if ! package_installed rpmfusion-free-release; then
    local release_ver key_file rpm_url rpm_tmp local_rpm
    release_ver=$(rpm -E %fedora)
    key_file="/usr/share/distribution-gpg-keys/rpmfusion/RPM-GPG-KEY-rpmfusion-free-fedora-$release_ver"
    rpm_url="https://mirrors.rpmfusion.org/free/fedora/rpmfusion-free-release-$release_ver.noarch.rpm"
    pkg_install distribution-gpg-keys
    if [[ $DRY_RUN -eq 1 ]]; then
      say "Would verify $rpm_url against $key_file and install it"
    else
      [[ -r $key_file ]] || die "Missing RPM Fusion GPG key in distribution-gpg-keys: $key_file"
      rpm_tmp=$(mktemp -d)
      track_temp "$rpm_tmp"
      local_rpm="$rpm_tmp/rpmfusion-free-release-$release_ver.noarch.rpm"
      curl --proto '=https' --tlsv1.2 --silent --show-error --fail --location \
        --connect-timeout 15 --max-time 120 --retry 3 -o "$local_rpm" "$rpm_url" ||
        die "Could not download RPM Fusion release package from $rpm_url"
      run_root rpm --import "$key_file"
      verify_rpm_signature "$local_rpm" || die "RPM Fusion release package failed GPG signature verification: $local_rpm"
      run_root dnf install -y "$local_rpm"
    fi
  fi
  pkg_install ${others[@]+"${others[@]}"}
  # The RPM Fusion package is named ffmpeg; Fedora's is ffmpeg-free.
  if [[ $DRY_RUN -eq 1 ]] || ! rpm -q ffmpeg >/dev/null 2>&1; then
    if [[ $DRY_RUN -eq 1 ]] || rpm -q ffmpeg-free >/dev/null 2>&1; then
      run_root "${FEDORA_FFMPEG_SWAP[@]}"
    else
      run_root "${FEDORA_FFMPEG_INSTALL[@]}"
    fi
  fi
}

ensure_brew() {
  command -v brew >/dev/null 2>&1 && return 0
  local installer candidate
  for candidate in /opt/homebrew/bin/brew /usr/local/bin/brew; do
    if [[ -x $candidate ]]; then
      eval "$("$candidate" shellenv bash)"
      return 0
    fi
  done
  if [[ $DRY_RUN -eq 0 ]] && ! xcode-select -p >/dev/null 2>&1; then
    die "Install macOS Command Line Tools with xcode-select --install, then retry setup"
  fi
  installer=$(mktemp "${TMPDIR:-/tmp}/leos-homebrew-install.XXXXXX")
  track_temp "$installer"
  say "Installing Homebrew from a pinned, SHA-256-verified script"
  download_verified "$HOMEBREW_INSTALL_URL" "$HOMEBREW_INSTALL_SHA256" "$installer"
  # NONINTERACTIVE: the plan was approved already, so the installer neither
  # waits for RETURN nor asks for sudo itself; preflight has validated sudo
  # (and would have stopped without a terminal to ask in).
  run env NONINTERACTIVE=1 /bin/bash "$installer"
  [[ $DRY_RUN -eq 0 ]] || return 0
  for candidate in /opt/homebrew/bin/brew /usr/local/bin/brew; do
    if [[ -x $candidate ]]; then
      eval "$("$candidate" shellenv bash)"
      break
    fi
  done
  command -v brew >/dev/null 2>&1 || die "Homebrew installation did not put brew on PATH"
}

# bootstrap_missing: the bootstrap packages this host lacks, space-separated.
bootstrap_missing() {
  local executable missing=""
  # macOS /usr/bin/git can be a CLT stub, so test execution, not just PATH.
  if ! command -v git >/dev/null 2>&1 || ! git --version >/dev/null 2>&1; then missing+=" git"; fi
  command -v curl >/dev/null 2>&1 || missing+=" curl"
  if [[ $OS_FAMILY != macos ]]; then
    for executable in unzip tar gzip; do
      command -v "$executable" >/dev/null 2>&1 || missing+=" $executable"
    done
    # GNU tar runs xz for the Nerd Fonts .tar.xz archives.
    if ! command -v xz >/dev/null 2>&1; then
      if [[ $OS_FAMILY == apt ]]; then missing+=" xz-utils"; else missing+=" xz"; fi
    fi
    package_installed ca-certificates || missing+=" ca-certificates"
  fi
  printf '%s' "${missing# }"
}

bootstrap_tools() {
  local -a missing=()
  IFS=' ' read -r -a missing <<< "$(bootstrap_missing)"
  if [[ $OS_FAMILY == macos ]]; then
    ensure_brew
    pkg_install ${missing[@]+"${missing[@]}"}
    return 0
  fi
  if (( ${#missing[@]} == 0 )); then
    say "Git, curl, TLS certificates and archive tools are already present; skipping bootstrap"
    return 0
  fi
  ensure_sudo
  pkg_install "${missing[@]}"
}

# dev-tools carries the GitHub CLI and jq on every family (MI-8), and what
# ruby-build's suggested build environment lists for a current Ruby: a C
# toolchain, autoconf, OpenSSL, libyaml (psych), zlib, libffi (fiddle), GMP
# (fast Integer), and rustc, so the Ruby the rbenv step compiles has YJIT
# (ONB-3). Ruby 3.3 and later no longer build against readline or ncurses.
# macOS takes libffi from the SDK. CPython comes prebuilt from uv, so the
# Python-only build dependencies pyenv needed (bz2, lzma, sqlite3, tk, xml2,
# gdbm, uuid, nsl; clang and llvm on apt) are gone; already-installed copies
# stay.
#
# macOS names are canonical Homebrew formula names, not aliases: `brew list
# --formula` prints those, and an alias can move. pkgconf is what the
# pkg-config alias resolves to. python is the versioned formula on purpose:
# the `python`/`python3` aliases follow Homebrew's newest minor release, so
# each move made reconcile install another Python next to the old one. Change
# python@3.15 here deliberately.
# eza is in every dev-tools map but apt's: Debian 13 and Ubuntu 24.04+ package
# it, Debian 12 and Ubuntu 22.04 do not, and the apt map is one list for
# every release (the per-image package-map gate would fail there). The
# profile falls back to ls where eza is missing.
# heroku is a macOS-only, opt-in group: the formula is in homebrew/core (no
# third-party tap), but no Linux distribution packages the CLI. It has no
# members elsewhere, and main() refuses it there.
#
# There is no `languages` group any more (schema 4): Node, Python and Ruby
# come from fnm, uv and rbenv at their newest stable lines on every OS.
package_list_for_group() {
  local group=$1
  case "$OS_FAMILY:$group" in
    macos:core-utils) printf '%s\n' 'bash coreutils diffutils ed findutils gnu-indent gnu-sed gnu-tar gnu-which grep gawk gzip less nano' ;;
    macos:shell) printf '%s\n' 'zsh' ;;
    macos:dev-tools) printf '%s\n' 'autoconf bat direnv eza fd fzf gh git gmp jq libyaml pkgconf openssl@3 ripgrep rust vim xz zlib zoxide' ;;
    macos:python) printf '%s\n' 'python@3.15' ;;
    macos:media) printf '%s\n' 'ffmpeg imagemagick' ;;
    macos:network) printf '%s\n' 'wget rclone' ;;
    macos:heroku) printf '%s\n' 'heroku' ;;
    macos:system) printf '%s\n' 'smartmontools' ;;
    apt:core-utils) printf '%s\n' 'bash coreutils diffutils ed findutils grep gawk gzip less nano' ;;
    apt:shell) printf '%s\n' 'zsh' ;;
    apt:dev-tools) printf '%s\n' 'autoconf bat build-essential direnv fd-find fzf gcc gh git jq libffi-dev libgmp-dev libssl-dev libyaml-dev ripgrep rustc vim xz-utils zlib1g-dev zoxide' ;;
    apt:python) printf '%s\n' 'python3' ;;
    apt:media) printf '%s\n' 'ffmpeg imagemagick' ;;
    apt:network) printf '%s\n' 'wget rclone' ;;
    apt:system) printf '%s\n' 'smartmontools' ;;
    fedora:core-utils) printf '%s\n' 'bash coreutils diffutils ed findutils grep gawk gzip less nano' ;;
    fedora:shell) printf '%s\n' 'zsh' ;;
    fedora:dev-tools) printf '%s\n' 'autoconf bat bzip2 direnv eza fd-find fzf gcc gh git gmp-devel jq libffi-devel libyaml-devel make openssl-devel patch ripgrep rust sqlite vim zlib-devel zoxide' ;;
    fedora:python) printf '%s\n' 'python3' ;;
    fedora:media) printf '%s\n' 'ImageMagick ffmpeg' ;;
    fedora:network) printf '%s\n' 'wget rclone' ;;
    fedora:system) printf '%s\n' 'smartmontools' ;;
    arch:core-utils) printf '%s\n' 'bash coreutils diffutils ed findutils grep gawk gzip less nano' ;;
    arch:shell) printf '%s\n' 'zsh' ;;
    arch:dev-tools) printf '%s\n' 'base-devel bat direnv eza fd fzf git github-cli gmp jq libffi libyaml openssl ripgrep rust vim xz zlib zoxide' ;;
    arch:python) printf '%s\n' 'python' ;;
    arch:media) printf '%s\n' 'ffmpeg imagemagick' ;;
    arch:network) printf '%s\n' 'wget rclone' ;;
    arch:system) printf '%s\n' 'smartmontools' ;;
  esac
}

# component_os_packages <step>: OS packages a selected component needs at run
# time, independent of the package groups. Official Node binaries for Linux
# link libatomic, which minimal Debian/Ubuntu/Fedora installs lack (Arch has it
# through gcc-libs), so fnm's Node would not start without it.
component_os_packages() {
  case "$OS_FAMILY:$1" in
    apt:fnm) printf '%s\n' 'libatomic1' ;;
    fedora:fnm) printf '%s\n' 'libatomic' ;;
  esac
}

# SELECTED_PACKAGES: every member of the selected groups, in group order, then
# what the selected components need (component_os_packages), each package once.
collect_selected_packages() {
  local group step package seen=" "
  local -a groups=() steps=() group_packages=()
  SELECTED_PACKAGES=()
  csv_split groups "$SELECTED_GROUPS"
  for group in ${groups[@]+"${groups[@]}"}; do
    IFS=' ' read -r -a group_packages <<< "$(package_list_for_group "$group")"
    for package in ${group_packages[@]+"${group_packages[@]}"}; do
      [[ $seen != *" $package "* ]] || continue
      seen="$seen$package "
      SELECTED_PACKAGES+=("$package")
    done
  done
  csv_split steps "$SELECTED_STEPS"
  for step in ${steps[@]+"${steps[@]}"}; do
    IFS=' ' read -r -a group_packages <<< "$(component_os_packages "$step")"
    for package in ${group_packages[@]+"${group_packages[@]}"}; do
      [[ $seen != *" $package "* ]] || continue
      seen="$seen$package "
      SELECTED_PACKAGES+=("$package")
    done
  done
}

package_installed() {
  local package=$1
  case $OS_FAMILY in
    macos)
      # One `brew list --formula -1` answers every check (see
      # load_brew_formulae); callers clear BREW_FORMULAE after installing.
      [[ -n $BREW_FORMULAE ]] || load_brew_formulae || return 1
      brew_formula_installed "$package" ;;
    apt) dpkg-query -W -f='${Status}' "$package" 2>/dev/null | grep -qx 'install ok installed' ;;
    fedora) rpm -q --whatprovides "$package" >/dev/null 2>&1 ;;
    arch) pacman -Q "$package" >/dev/null 2>&1 ;;
  esac
}

# macOS: every selected package is checked against one `brew list --formula -1`
# call (about 0.3 s) instead of a `brew list --versions` per package (about
# 0.25 s each). The package map uses canonical formula names, which that list
# prints. A name that is not in it can still be an alias or an old name of an
# installed formula: Homebrew keeps an opt/<name> link for each of those, so
# that link counts as installed. Asking brew to resolve the alias instead
# would follow wherever the alias points today (`python` moving to a new minor
# version) rather than what is installed. Casks are not consulted: the map
# holds formulae only.
BREW_FORMULAE=""
BREW_FORMULAE_PREFIX=""
load_brew_formulae() {
  local listed
  listed=$(brew list --formula -1 2>/dev/null) || return 1
  BREW_FORMULAE=$'\n'"$listed"$'\n'
  BREW_FORMULAE_PREFIX=${HOMEBREW_PREFIX:-}
  [[ -n $BREW_FORMULAE_PREFIX ]] || BREW_FORMULAE_PREFIX=$(brew --prefix 2>/dev/null) || BREW_FORMULAE_PREFIX=""
  return 0
}

brew_formula_installed() {
  local package=$1
  case $BREW_FORMULAE in
    *$'\n'"$package"$'\n'*) return 0 ;;
  esac
  [[ -n $BREW_FORMULAE_PREFIX && $package != */* && -d $BREW_FORMULAE_PREFIX/opt/$package ]]
}

selected_packages_installed() {
  local package
  collect_selected_packages
  (( ${#SELECTED_PACKAGES[@]} > 0 )) || return 0
  if [[ $OS_FAMILY == macos ]]; then
    load_brew_formulae || return 1
    for package in "${SELECTED_PACKAGES[@]}"; do
      brew_formula_installed "$package" || return 1
    done
    return 0
  fi
  for package in "${SELECTED_PACKAGES[@]}"; do
    package_installed "$package" || return 1
  done
}

apt_compat_links() {
  [[ $OS_FAMILY == apt ]] || return 0
  local pair name provider
  for pair in fd:fdfind bat:batcat; do
    name=${pair%:*}; provider=${pair#*:}
    if ! command -v "$name" >/dev/null 2>&1 && command -v "$provider" >/dev/null 2>&1; then
      run mkdir -p "$HOME/.local/bin"
      run ln -sf "$(command -v "$provider")" "$HOME/.local/bin/$name"
    fi
  done
}

apt_compat_links_valid() {
  [[ $OS_FAMILY == apt ]] || return 0
  local pair name provider
  for pair in fd:fdfind bat:batcat; do
    name=${pair%:*}; provider=${pair#*:}
    if ! command -v "$name" >/dev/null 2>&1 && command -v "$provider" >/dev/null 2>&1; then
      [[ -L $HOME/.local/bin/$name && $(readlink "$HOME/.local/bin/$name") == "$(command -v "$provider")" ]] || return 1
    fi
  done
}

install_os_packages() {
  collect_selected_packages
  (( ${#SELECTED_PACKAGES[@]} > 0 )) || return 0
  local package
  local -a requested=()
  # Start from a fresh formula list (macOS); without a usable brew every
  # package is requested.
  BREW_FORMULAE=""
  for package in "${SELECTED_PACKAGES[@]}"; do
    if [[ $FULL_UPGRADE -eq 1 ]] || ! package_installed "$package"; then requested+=("$package"); fi
  done
  if [[ $FULL_UPGRADE -eq 0 && ${#requested[@]} -eq 0 ]]; then
    say "All selected packages are installed"
    apt_compat_links
    return 0
  fi
  ensure_sudo
  # Full upgrades stay within the configured OS release/repositories.
  case $OS_FAMILY in
    macos)
      ensure_brew
      if [[ $FULL_UPGRADE -eq 1 ]]; then
        run brew update
        # A bare `brew upgrade` covers outdated casks too, so name formulae.
        # Casks are GUI apps, often updating themselves, and some cask
        # upgrades run installers that ask for sudo: only on request.
        run brew upgrade --formula
        if [[ $UPGRADE_CASKS -eq 1 ]]; then run brew upgrade --cask; fi
      fi
      pkg_install "${requested[@]}"
      BREW_FORMULAE="" ;;
    apt)
      ensure_gh_apt_repository
      apt_update_once
      [[ $FULL_UPGRADE -eq 0 ]] || apt_get upgrade -y
      pkg_install "${requested[@]}"
      apt_compat_links ;;
    fedora)
      [[ $FULL_UPGRADE -eq 0 ]] || run_root dnf upgrade -y
      if has_csv_item "$SELECTED_GROUPS" media; then
        fedora_install_media "${requested[@]}"
      else
        pkg_install "${requested[@]}"
      fi ;;
    arch)
      # pkg_install's -Syu is the full upgrade too: with FULL_UPGRADE every
      # selected package is requested, so there is always something to pass.
      pkg_install "${requested[@]}" ;;
  esac
}
