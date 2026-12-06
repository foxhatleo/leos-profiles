# Leo's Profiles — cached tool initialisation and shim upkeep.
# Sourced by start.zsh before any path/ entry runs, so every entry can use it.

# Deterministic tool scripts are cached privately. Homebrew shellenv and fnm
# env are deliberately not cached: their output depends on the invoking shell.
# The identity includes the launcher, arguments, HOME and version-manager roots,
# plus the launcher's (and any declared implementation file's) device, inode,
# size and mtime, compared for equality: package managers such as dpkg and rpm
# keep a file's build-time mtime, so an upgraded launcher can be OLDER than the
# entry. Use leos-refresh-init-cache after upgrades that change only an
# undeclared implementation file; the package checkups do.
#
# Every cache hit runs during shell startup, so the hit path stays fork-free:
# the directory is fully validated once per shell and memoized, entries are
# named in-process, and each entry's first line records its full identity,
# which is compared before the entry is used.

# A user-private group (useradd's USERGROUPS_ENAB default, often paired with
# umask 002) grants nobody else write access. It must be the user's primary
# group, carry the user's name and list no other members. One lookup per shell.
__leos_private_group() {
  emulate -L zsh
  local gid=$1 entry
  local -a fields
  (( gid == GID )) || return 1
  if [[ -z ${__leos_private_gid-} ]]; then
    typeset -g __leos_private_gid=-1
    entry=$(command getent group "$gid" 2>/dev/null) || return 1
    fields=("${(@s.:.)entry}")
    [[ ${fields[1]-} == "$USERNAME" && ${fields[3]-} == "$gid" ]] || return 1
    [[ -z ${fields[4]-} || ${fields[4]} == "$USERNAME" ]] || return 1
    __leos_private_gid=$gid
  fi
  (( __leos_private_gid == gid ))
}

# Validate every existing ancestor. Root-owned sticky temporary directories are
# safe ancestors: other users cannot replace a child owned by this user there.
# Allow root-owned platform aliases such as macOS /var, but reject symlinks
# at the supplied cache root or inside the profile-owned cache tree. The first
# rejected path is kept in __leos_cache_unsafe for the fallback warning.
__leos_cache_safe_path() {
  emulate -L zsh
  zmodload -F zsh/stat b:zstat || return 1
  # Lexical normalization can erase a symlink/.. pair before validation even
  # though the kernel follows the symlink first. Refuse these paths outright.
  [[ /$1/ != */../* ]] || { typeset -g __leos_cache_unsafe=$1; return 1; }
  local item origin rejected=
  local -A info
  # Check both chains: lexical parents protect the aliases themselves, while
  # physical parents protect root-owned aliases that point elsewhere.
  for origin in "${1:a}" "${1:A}"; do
    item=$origin
    while true; do
      if [[ -L $item ]]; then
        zstat -L -H info -- "$item" 2>/dev/null || { rejected=$item; break 2; }
        (( info[uid] == 0 )) || { rejected=$item; break 2; }
      fi
      zstat -H info -- "$item" 2>/dev/null || { rejected=$item; break 2; }
      (( info[uid] == EUID || info[uid] == 0 )) || { rejected=$item; break 2; }
      if (( info[mode] & 8#22 )); then
        # Allowed: a root-owned sticky directory, or one owned by this user and
        # writable only through the user's private group (never by others).
        if (( !((info[mode] & 8#1000) && info[uid] == 0 && (info[mode] & 8#170000) == 8#40000) )); then
          (( info[uid] == EUID && !(info[mode] & 8#2) )) &&
            __leos_private_group "$info[gid]" || { rejected=$item; break 2; }
        fi
      fi
      [[ $item != / ]] || break
      item=${item:h}
    done
  done
  [[ -n $rejected ]] || return 0
  typeset -g __leos_cache_unsafe=$rejected
  return 1
}

__leos_cache_safe_file() {
  emulate -L zsh
  zmodload -F zsh/stat b:zstat || return 1
  local -A info
  [[ -f $1 && ! -L $1 ]] || return 1
  zstat -H info -- "$1" 2>/dev/null || return 1
  (( info[uid] == EUID && !(info[mode] & 8#22) ))
}

# Full validation; __leos_cache_dir below memoizes its result per shell.
# Create only inside already-validated ancestors, with private permissions.
# REPLY receives the directory. Entries an earlier version named by digest are
# removed from it; unrelated or unsafe storage is untouched.
__leos_cache_dir_validate() {
  emulate -L zsh
  setopt extended_glob
  zmodload -F zsh/stat b:zstat || return 1
  local root=${XDG_CACHE_HOME:-$HOME/.cache} item ancestor insecure=0
  local dir=$root/leos-profiles/init
  local -a missing
  local -A info
  typeset -g __leos_cache_unsafe=
  [[ $root == /* && ! -L $root && /$root/ != */../* ]] || return 1
  ancestor=$root
  while [[ ! -e $ancestor ]]; do
    [[ ! -L $ancestor ]] || return 1
    missing=("$ancestor" $missing)
    ancestor=${ancestor:h}
  done
  __leos_cache_safe_path "$ancestor" || return 1
  # Create the missing levels one at a time, and only when missing: `mkdir -m
  # 700` sets the mode whatever the caller's umask, so there is no umask to
  # save and restore (reading it back costs a fork). A level another shell
  # created first is accepted here and validated with the whole chain below.
  for item in $missing; do
    command mkdir -m 700 -- "$item" 2>/dev/null || [[ -d $item && ! -L $item ]] || return 1
  done
  __leos_cache_safe_path "$root" || return 1
  for item in "$root/leos-profiles" "$root/leos-profiles/init"; do
    [[ ! -L $item ]] || return 1
    if [[ ! -d $item ]]; then
      command mkdir -m 700 -- "$item" 2>/dev/null || [[ -d $item && ! -L $item ]] || return 1
    fi
    [[ -O $item ]] || return 1
    zstat -H info -- "$item" 2>/dev/null || return 1
    (( !(info[mode] & 8#22) )) || insecure=1
    # Only these two profile-owned directories are repaired. Never chmod
    # the user's HOME, shared XDG root, or an unowned/symlink directory.
    if (( (info[mode] & 8#777) != 8#700 )); then
      chmod 700 "$item" 2>/dev/null || return 1
    fi
    __leos_cache_safe_path "$item" || return 1
  done
  if (( insecure )); then
    # Other accounts could have changed even owner-only files while their
    # containing directory was writable. Discard all executable cache bodies,
    # completion files, dumps, and negative/rehash markers only AFTER both
    # directories are private.
    local -a stale=(
      "$dir"/*.zsh(N) "$dir"/*.zwc(N) "$dir"/*.failed(N) "$dir"/*-rehash(N)
      "${dir:h}"/zcompdump-*(N) "${dir:h}"/zcompcache(N) "${dir:h}"/completions/*(N)
    )
    (( ! $#stale )) || rm -rf -- "${stale[@]}" 2>/dev/null || return 1
  fi
  # Earlier versions named entries by the SHA-256 of their identity. Nothing
  # looks those names up any more: remove them (regular files only). Remove
  # this sweep after 2027-04.
  local -a legacy=("$dir"/[0-9a-f](#c64).(zsh|zsh.zwc|failed)(N.))
  (( ! $#legacy )) || rm -f -- "${legacy[@]}" 2>/dev/null
  REPLY=$dir
}

# __leos_cache_dir_sig <path...>
# REPLY: owner, mode, inode and device of each path, not following symlinks.
__leos_cache_dir_sig() {
  emulate -L zsh
  zmodload -F zsh/stat b:zstat || return 1
  local item sig=
  local -A info
  for item in "$@"; do
    zstat -L -H info -- "$item" 2>/dev/null || return 1
    sig+="$info[uid]:$info[mode]:$info[inode]:$info[device]/"
  done
  REPLY=$sig
}

# The private init-cache directory: REPLY receives it, or the call fails and
# __leos_cache_unsafe names the first rejected path.
#
# Full validation walks every ancestor along two chains and costs several
# milliseconds, and one startup asks for the directory about a dozen times. The
# result is therefore memoized per shell, keyed on the cache root and EUID. A
# repeat call re-checks only the cache root and the two profile-owned levels,
# one lstat each: any change in their owner, mode or identity (a chmod, a
# replacement, a symlink) drops the memo and validates in full again. Further
# ancestors are trusted for the rest of this shell; every new shell validates
# them again. A failed validation is memoized the same way, so the fallback
# path does not re-walk the tree on every call; leos-refresh-init-cache and a
# changed root or EUID start over.
__leos_cache_dir() {
  emulate -L zsh
  local root=${XDG_CACHE_HOME:-$HOME/.cache} dir
  local memo="$EUID:$root"
  if [[ ${__leos_cache_memo_key-} == "$memo" ]]; then
    if [[ -z ${__leos_cache_memo_dir-} ]]; then
      typeset -g __leos_cache_unsafe=${__leos_cache_memo_unsafe-}
      return 1
    fi
    dir=$__leos_cache_memo_dir
    if [[ -d $dir && -O $dir && ! -L $dir ]] &&
        __leos_cache_dir_sig "$root" "${dir:h}" "$dir" &&
        [[ $REPLY == "$__leos_cache_memo_sig" ]]; then
      REPLY=$dir
      return 0
    fi
  fi
  __leos_cache_forget
  if __leos_cache_dir_validate; then
    dir=$REPLY
    # Without a signature there is nothing cheap to re-check: do not memoize.
    if __leos_cache_dir_sig "$root" "${dir:h}" "$dir"; then
      typeset -g __leos_cache_memo_key=$memo __leos_cache_memo_dir=$dir __leos_cache_memo_sig=$REPLY
    fi
    REPLY=$dir
    return 0
  fi
  typeset -g __leos_cache_memo_key=$memo __leos_cache_memo_unsafe=${__leos_cache_unsafe-}
  return 1
}

# Drop the memo, so the next __leos_cache_dir validates in full.
__leos_cache_forget() {
  typeset -g __leos_cache_memo_key= __leos_cache_memo_dir= __leos_cache_memo_sig= __leos_cache_memo_unsafe=
}

__leos_cache_warn_fallback() {
  [[ ${__leos_cache_fallback_warned:-0} == 1 ]] && return 0
  typeset -g __leos_cache_fallback_warned=1
  local hint=
  [[ -n ${__leos_cache_unsafe-} ]] &&
    hint=" Unsafe path: ${(q-)__leos_cache_unsafe}; if it should be private to you, run: chmod go-w ${(q-)__leos_cache_unsafe}"
  print -u2 -r -- "Leo's Profiles: init cache is unsafe or unavailable at ${XDG_CACHE_HOME:-$HOME/.cache}/leos-profiles/init; using freshly generated initialization for this shell.$hint"
}

# __leos_init_cache_identity <key> <real-launcher> [args...]
# REPLY: the identity line every cache entry (script or .failed marker) starts
# with. It holds the key, the resolved launcher, HOME, both version-manager
# roots and every argument. Each field is quoted with (q+), which renders
# newlines, NULs and other control characters as $'...' escapes and quotes
# spaces, so the line is always a single line and no field can fake a
# boundary or a second header.
__leos_init_cache_identity() {
  emulate -L zsh
  local key=$1 real=$2
  shift 2
  local -a fields=(v1 "$key" "$real" "$HOME" "${PYENV_ROOT:-}" "${RBENV_ROOT:-}"
                   "${__leos_init_filter-}" "$@")
  REPLY="# leos-id: ${(j: :)${(@q+)fields}}"
}

# __leos_init_cache_stat <file...>
# REPLY: `stat=` and then device:inode:size:mtime of each file (following
# symlinks), `-` for one that cannot be read. zstat is a builtin, so this costs
# no fork. It is appended to the identity line after a TAB, which (q+) never
# leaves unquoted inside the identity, so the two parts cannot run together.
__leos_init_cache_stat() {
  emulate -L zsh
  local f sig=stat=
  local -A info
  zmodload -F zsh/stat b:zstat 2>/dev/null || { REPLY=$sig; return 0; }
  for f in "$@"; do
    if [[ -n $f ]] && zstat -H info -- "$f" 2>/dev/null; then
      sig+="$info[device]:$info[inode]:$info[size]:$info[mtime] "
    else
      sig+="- "
    fi
  done
  REPLY=$sig
}

# __leos_init_cache_name <key> <identity-line>
# REPLY: the file stem for an entry, computed without a fork. The key is kept
# readable: every byte outside [A-Za-z0-9_-] becomes %XX (so `%` itself is
# always escaped and distinct keys can never share a stem), truncated to stay
# well inside filename limits. A 32-bit FNV-1a digest of the identity line
# follows, so different launchers, arguments and roots get separate entries
# instead of evicting each other. The digest only spreads entries: what makes
# an entry usable is its identity line, compared in full before every use.
__leos_init_cache_name() {
  emulate -L zsh
  setopt no_multibyte
  local key=$1 id=$2 c enc=
  integer h=2166136261
  if [[ $key == *[^A-Za-z0-9_-]* ]]; then
    for c in ${(s::)key}; do
      if [[ $c == [A-Za-z0-9_-] ]]; then
        enc+=$c
      else
        enc+=%${(l:2::0:)$(( [##16] #c ))}
      fi
    done
  else
    enc=$key
  fi
  for c in ${(s::)id}; do
    (( h = ((h ^ #c) * 16777619) & 16#FFFFFFFF ))
  done
  REPLY=${enc[1,160]}.${(l:8::0:)$(( [##16] h ))}
}

# __leos_init_cache <key> <bin> [args...]
# A caller may name a filter function for the generated text with a prefix
# assignment: `__leos_init_filter=fn leos-source-cached ...`. Bump the key when
# the filter's behaviour changes; its name alone is part of the identity.
# Likewise `__leos_init_deps=<file>` (newline-separated for several) names
# implementation files beside the launcher whose stat is part of the identity
# too, such as rbenv's libexec/rbenv-init.
# 0: REPLY is a verified script path; 1: REPLY is fresh text to eval;
# 2: fresh empty/failed generation; 3: a previously recorded empty or failed
# generation.
__leos_init_cache() {
  emulate -L zsh
  local key=$1 bin=$2
  shift 2
  local real=${bin:A} dir cache failed generated stage identity header line= rc=0
  local usable=0 untrusted=0 f
  local pregen_set=${__leos_cache_pregen_set:-0} pregen_body=${__leos_cache_pregen-}
  local -A info
  unset __leos_cache_pregen_set __leos_cache_pregen
  __leos_init_cache_identity "$key" "$real" "$@"
  identity=$REPLY
  # The file name comes from the identity alone, so a changed launcher
  # replaces its entry in place; the first line, compared in full, also
  # carries the stat part.
  __leos_init_cache_stat "$real" ${(f)__leos_init_deps-}
  header=$identity$'\t'$REPLY
  if __leos_cache_dir; then
    dir=$REPLY
    __leos_init_cache_name "$key" "$identity"
    cache=$dir/$REPLY.zsh
    failed=$dir/$REPLY.failed
    usable=1
    # Check even stale entries and compiled siblings: never follow an unsafe
    # destination while replacing it, and never let source choose hostile .zwc.
    for f in "$cache" "$cache.zwc" "$failed"; do
      if [[ -e $f || -L $f ]]; then
        if [[ ! -f $f || -L $f || ! -O $f ]]; then
          usable=0
          continue
        fi
        zstat -H info -- "$f" 2>/dev/null || { usable=0; continue; }
        (( !(info[mode] & 8#22) )) || untrusted=1
        if (( (info[mode] & 8#777) != 8#600 )); then
          chmod 600 "$f" 2>/dev/null || usable=0
        fi
      fi
    done
    if (( usable && untrusted )); then
      # Permission repair cannot establish the provenance of writable code.
      # Throw away the text, compiled sibling and marker as a single entry.
      rm -f -- "$cache" "$cache.zwc" "$failed" 2>/dev/null || usable=0
    fi
    if (( usable && ! pregen_set )); then
      # `read` from a redirection runs in this shell: the identity check costs
      # no fork. A different identity under the same stem (a digest collision),
      # or the same one with a changed launcher, is simply regenerated over.
      if [[ -s $cache ]] &&
          { IFS= read -r line || [[ -n $line ]]; } < "$cache" 2>/dev/null &&
          [[ $line == "$header" ]]; then
        REPLY=$cache
        return 0
      fi
      line=
      if [[ -f $failed ]] &&
          { IFS= read -r line || [[ -n $line ]]; } < "$failed" 2>/dev/null &&
          [[ $line == "$header" ]]; then
        return 3
      fi
    fi
  fi

  (( usable )) || __leos_cache_warn_fallback
  if (( pregen_set )); then
    generated=$pregen_body
  else
    generated=$("$bin" "$@" 2>/dev/null) || rc=$?
  fi
  # Failed generators may print diagnostics or partial code on stdout. Never
  # execute or persist that output. A failure is recorded like an empty
  # generation below: a generator that does not support the arguments (`fzf
  # --zsh` before fzf 0.48) would otherwise run again on every shell. The
  # marker carries the launcher's stat, so an upgrade retries.
  if (( rc )); then
    generated=
  elif [[ -n ${__leos_init_filter-} ]]; then
    # An optional filter function, named in the caller's __leos_init_filter (and
    # part of the identity), edits the output in REPLY before it is used or kept.
    (( $+functions[$__leos_init_filter] )) || return 2
    REPLY=$generated
    "$__leos_init_filter" || return 2
    generated=$REPLY
  fi
  if [[ -z $generated ]]; then
    if (( usable )); then
      # mktemp creates the staging file with mode 600 even under a permissive
      # umask. The marker carries the identity too: it only suppresses this
      # generator.
      stage=$(mktemp "$dir/.init.XXXXXXXX" 2>/dev/null) &&
        { print -r -- "$header" > "$stage" && mv -f -- "$stage" "$failed"; } 2>/dev/null ||
        { [[ -z $stage ]] || rm -f -- "$stage"; }
    fi
    return 2
  fi
  if (( ! usable )); then
    REPLY=$generated
    return 1
  fi

  stage=$(mktemp "$dir/.init.XXXXXXXX" 2>/dev/null) || {
    __leos_cache_warn_fallback
    REPLY=$generated; return 1
  }
  if ! print -rl -- "$header" "$generated" > "$stage"; then
    __leos_cache_warn_fallback
    rm -f -- "$stage"
    REPLY=$generated; return 1
  fi
  # Publish complete files only. Remove a previous compiled script before the
  # new text becomes visible, so source cannot select an older compiled body.
  if ! { rm -f -- "$cache.zwc" && mv -f -- "$stage" "$cache"; } 2>/dev/null; then
    __leos_cache_warn_fallback
    rm -f -- "$stage"
    REPLY=$generated; return 1
  fi
  rm -f -- "$failed" 2>/dev/null
  # Compilation is optional. Its private temporary directory also protects the
  # compiler's output before chmod, irrespective of the caller's umask.
  local compiled_dir
  compiled_dir=$(mktemp -d "$dir/.compile.XXXXXXXX")
  if [[ -n $compiled_dir ]]; then
    if zcompile -R "$compiled_dir/script.zwc" "$cache" 2>/dev/null; then
      chmod 600 "$compiled_dir/script.zwc" && mv -f -- "$compiled_dir/script.zwc" "$cache.zwc"
    fi
    rm -rf -- "$compiled_dir"
  fi
  REPLY=$cache
  return 0
}

# __leos_ensure_completion_file <name> <bin> [args...]
# Cache a lazy compsys `#compdef <name>` file in `$cache_root/completions/_<name>`
# alongside a `.meta-_<name>` identity+stat sidecar so startup avoids eager
# 100KB+ completion sourcing.
#   0: lazy completion file is verified on fpath.
#   1: caller should fall back to leos-source-cached (unsafe cache root,
#      non-#compdef output, or cached fallback entry; pregenerated text is passed
#      via __leos_cache_pregen to avoid spawning $bin twice).
#   2: generator binary exited non-zero.
__leos_ensure_completion_file() {
  emulate -L zsh
  setopt extended_glob
  zmodload -F zsh/stat b:zstat || return 1
  local name=$1 bin=$2
  shift 2
  local real=${bin:A} init_dir cache_root comp_dir comp_file meta_file init_stem
  local identity header line= first_line= generated=
  local stage_comp= stage_meta= usable=1 untrusted=0 rc=0 f
  local -A info

  __leos_cache_dir || return 1
  init_dir=$REPLY
  cache_root=${init_dir:h}
  comp_dir=$cache_root/completions
  comp_file=$comp_dir/_$name
  meta_file=$comp_dir/.meta-_$name

  [[ ! -L $comp_dir ]] || return 1
  if [[ ! -d $comp_dir ]]; then
    command mkdir -m 700 -- "$comp_dir" 2>/dev/null || [[ -d $comp_dir && ! -L $comp_dir ]] || return 1
  fi
  [[ -O $comp_dir ]] || return 1
  zstat -H info -- "$comp_dir" 2>/dev/null || return 1
  if (( info[mode] & 8#22 )); then
    local -a c_stale=("$comp_dir"/*(N))
    (( (info[mode] & 8#777) == 8#700 )) || chmod 700 "$comp_dir" 2>/dev/null || return 1
    (( ! $#c_stale )) || rm -f -- "${c_stale[@]}" 2>/dev/null || return 1
  elif (( (info[mode] & 8#777) != 8#700 )); then
    chmod 700 "$comp_dir" 2>/dev/null || return 1
  fi
  __leos_cache_safe_path "$comp_dir" || return 1
  (( ${fpath[(Ie)$comp_dir]} )) || fpath=("$comp_dir" $fpath)

  __leos_init_cache_identity "${name}-completion" "$real" "$@"
  identity=$REPLY
  __leos_init_cache_stat "$real" ${(f)__leos_init_deps-}
  header=$identity$'\t'$REPLY
  __leos_init_cache_name "${name}-completion" "$identity"
  init_stem=$init_dir/$REPLY

  for f in "$comp_file" "$meta_file"; do
    if [[ -e $f || -L $f ]]; then
      if ! __leos_cache_safe_file "$f"; then
        untrusted=1
        rm -f -- "$f" 2>/dev/null || usable=0
      else
        zstat -H info -- "$f" 2>/dev/null || { usable=0; continue; }
        if (( (info[mode] & 8#777) != 8#600 )); then
          chmod 600 "$f" 2>/dev/null || usable=0
        fi
      fi
    fi
  done
  if (( untrusted )); then
    rm -f -- "$comp_file" "$meta_file" 2>/dev/null || usable=0
  fi
  (( usable )) || return 1

  if [[ -s $comp_file && -s $meta_file ]] &&
      { IFS= read -r line || [[ -n $line ]]; } < "$meta_file" 2>/dev/null &&
      [[ $line == "$header" ]] &&
      { IFS= read -r first_line || [[ -n $first_line ]]; } < "$comp_file" 2>/dev/null &&
      [[ $first_line == "#compdef $name" || $first_line == "#compdef $name"[[:space:]]* ]]; then
    return 0
  fi

  # Reuse a cached fallback script/.failed marker in init_dir without re-spawning $bin.
  line=
  if [[ -s $init_stem.zsh ]] && __leos_cache_safe_file "$init_stem.zsh" &&
      { IFS= read -r line || [[ -n $line ]]; } < "$init_stem.zsh" 2>/dev/null &&
      [[ $line == "$header" ]]; then
    return 1
  fi
  line=
  if [[ -f $init_stem.failed ]] && __leos_cache_safe_file "$init_stem.failed" &&
      { IFS= read -r line || [[ -n $line ]]; } < "$init_stem.failed" 2>/dev/null &&
      [[ $line == "$header" ]]; then
    return 1
  fi

  generated=$("$bin" "$@" 2>/dev/null) || rc=$?
  (( rc == 0 )) || return 2
  if [[ -z $generated ]]; then
    typeset -g __leos_cache_pregen_set=1
    typeset -g __leos_cache_pregen=""
    return 1
  fi
  first_line=${generated%%$'\n'*}
  if [[ $first_line == "#compdef $name" || $first_line == "#compdef $name"[[:space:]]* ]]; then
    stage_comp=$(mktemp "$comp_dir/.comp.XXXXXXXX" 2>/dev/null) || {
      typeset -g __leos_cache_pregen_set=1
      typeset -g __leos_cache_pregen=$generated
      return 1
    }
    stage_meta=$(mktemp "$comp_dir/.meta.XXXXXXXX" 2>/dev/null) || {
      rm -f -- "$stage_comp"
      typeset -g __leos_cache_pregen_set=1
      typeset -g __leos_cache_pregen=$generated
      return 1
    }
    if print -r -- "$generated" > "$stage_comp" &&
        print -r -- "$header" > "$stage_meta" &&
        mv -f -- "$stage_comp" "$comp_file" &&
        mv -f -- "$stage_meta" "$meta_file"; then
      rm -f -- "$init_stem.zsh" "$init_stem.zsh.zwc" "$init_stem.failed" 2>/dev/null || true
      return 0
    fi
    rm -f -- "$stage_comp" "$stage_meta" 2>/dev/null
  fi
  typeset -g __leos_cache_pregen_set=1
  typeset -g __leos_cache_pregen=$generated
  return 1
}

# leos-source-cached <key> <bin> [args...]
# Status describes whether there was anything to source, NOT what the sourced
# script returned:
#   0  something was sourced.
#   1  nothing was available; the caller may fall back. Warn about it.
#   2  nothing was available and that was already reported on an earlier shell.
#
# Deliberately ignores the sourced script's own exit status. Several generators
# legitimately end in a false command — heroku's snippet ends in
# `test -f … && source …`, false on any machine that has not run
# `heroku autocomplete` — and treating that as failure would send callers like
# path/fzf.zsh down a fallback path that double-binds widgets.
#
# Deliberately NOT `emulate -L zsh`: sourced init scripts legitimately set
# options for the whole shell (starship needs PROMPT_SUBST), and `emulate -L`
# would scope those changes to this function and silently break them.
#
# Note this sources inside a function, so a generator emitting a bare top-level
# `local`/`typeset` would scope that name here. Every generator wired up today
# either avoids it or uses `typeset -g`; check any new one before adding it.
leos-source-cached() {
  # `|| status=$?` rather than a bare call: this function has no `emulate -L`,
  # so a caller's ERR_RETURN would otherwise return here before we could branch.
  local __leos_cache_status=0
  __leos_init_cache "$@" || __leos_cache_status=$?
  # `|| true` is what actually makes the "ignore the script's own status" promise
  # hold: without it, a cached script ending in a false command returns non-zero
  # from `source`, and under a caller's ERR_RETURN that returns from this function
  # before the `return 0` below is ever reached.
  case $__leos_cache_status in
    0) source "$REPLY" || true; return 0 ;;
    1) eval "$REPLY"  || true; return 0 ;;
    2) return 1 ;;
    *) return 2 ;;
  esac
}

# leos-source-cached-warn <message> <key> <bin> [args...]
# The form every startup file should use. As leos-source-cached, but:
#   - reports <message> the FIRST time the generator fails or yields nothing,
#     and stays quiet afterwards until its launcher changes (repeating it on
#     every shell would just be noise);
#   - always returns 0, so a bare call cannot abort the calling file under
#     ERR_RETURN. Note `(( guard )) && leos-source-cached …` is NOT safe: a
#     failing command on the right of && does trip ERR_RETURN.
leos-source-cached-warn() {
  local __leos_warn_msg=$1
  shift
  local __leos_warn_status=0
  leos-source-cached "$@" || __leos_warn_status=$?
  (( __leos_warn_status == 1 )) && __leos_puts_err "$__leos_warn_msg"
  return 0
}

# Drop every cached init script, forcing regeneration on the next shell. Needed
# after an upgrade that rewrites a tool's init logic without touching the
# launcher binary the cache is keyed on (see __leos_init_cache).
#
# It also recompiles the profile's own sources (see __leos_zcompile_profile),
# with this shell's Zsh: a .zwc from another Zsh version is ignored.
leos-refresh-init-cache() {
  # No sourcing happens here, so localizing options is safe and makes the globs
  # below behave regardless of the ambient option set.
  emulate -L zsh
  local dir=${XDG_CACHE_HOME:-$HOME/.cache}/leos-profiles/init
  [[ -z ${LEOS_PROFILES_ZSH-} ]] || __leos_zcompile_profile "$LEOS_PROFILES_ZSH" || true
  if [[ ! -d $dir ]]; then
    __leos_puts "No init cache to clear."
    return 0
  fi
  # Validate in full: the user may have just fixed (or broken) the permissions
  # this shell memoized.
  __leos_cache_forget
  if ! __leos_cache_dir; then
    __leos_puts_err "Refusing to clear an unsafe init cache: $dir"
    return 1
  fi
  # (N) is required, not decorative: with the default NOMATCH, a single pattern
  # matching nothing aborts the whole `rm` and silently clears nothing at all.
  local -a stale=($dir/*.zsh(N) $dir/*.zwc(N) $dir/*.failed(N) ${dir:h}/completions/_*(N) ${dir:h}/completions/.meta-_*(N))
  if (( $#stale )); then
    rm -f -- $stale
    __leos_puts "Cleared $#stale cached init/completion file(s) in ${dir:h}. Restart the shell to regenerate."
  else
    __leos_puts "Init cache in $dir is already empty."
  fi
  return 0
}

# __leos_zcompile_profile <zsh-dir>
# Compile the profile's startup files, and the plugin files they source, to a
# .zwc beside each one, so a shell maps bytecode instead of parsing ~300 KB of
# Zsh on every start (about 7 ms). Zsh reads file.zwc only when it is at least
# as new as file and was made by the same Zsh version, so a pulled or edited
# source is never shadowed by an older compilation; this only refreshes them.
# Run by the installer and by leos-refresh-init-cache, never at startup.
#
# A .zwc is written only into a directory this user owns that nobody else can
# write, through a private temporary directory, and only for regular files
# this user owns. Plugin checkouts get `*.zwc` in .git/info/exclude first, so
# they stay clean for the installer's checkout verification; a plugin
# whose exclude file cannot be updated is left uncompiled.
__leos_zcompile_profile() {
  emulate -L zsh
  setopt extended_glob
  zmodload -F zsh/stat b:zstat || return 1
  zmodload -F zsh/files b:zf_mkdir b:zf_mv b:zf_rm 2>/dev/null || return 1
  local zdir=${1:-} plugin src dir work exclude
  local -a sources plugin_files
  local -A info
  integer compiled=0
  [[ -n $zdir && -d $zdir ]] || return 1
  sources=($zdir/*.zsh(N.) $zdir/path/*.zsh(N.))
  for plugin in fzf-tab zsh-autosuggestions zsh-syntax-highlighting; do
    case $plugin in
      fzf-tab) plugin_files=($zdir/plugins/fzf-tab/fzf-tab(|.plugin).zsh(N.)) ;;
      zsh-autosuggestions) plugin_files=($zdir/plugins/$plugin/$plugin.zsh(N.)) ;;
      zsh-syntax-highlighting)
        plugin_files=($zdir/plugins/$plugin/$plugin.zsh(N.)
                      $zdir/plugins/$plugin/highlighters/*/*-highlighter.zsh(N.)) ;;
    esac
    (( $#plugin_files )) || continue
    if [[ -d $zdir/plugins/$plugin/.git ]]; then
      exclude=$zdir/plugins/$plugin/.git/info/exclude
      if [[ ! -f $exclude ]] || (( ! ${${(f)"$(<$exclude)"}[(Ie)*.zwc]} )); then
        [[ -d ${exclude:h} ]] || zf_mkdir -p -- "${exclude:h}" 2>/dev/null || continue
        print -r -- $'\n*.zwc' >> "$exclude" 2>/dev/null || continue
      fi
    fi
    sources+=($plugin_files)
  done
  for src in $sources; do
    dir=${src:h}
    [[ -O $src && ! -L $src ]] || continue
    zstat -H info -- "$dir" 2>/dev/null || continue
    (( info[uid] == EUID && !(info[mode] & 8#22) )) || continue
    work=$dir/.compile-$$-$RANDOM.zwc   # matches the ignore patterns too
    zf_mkdir -m 700 -- "$work" 2>/dev/null || continue
    if zcompile -R "$work/out.zwc" "$src" 2>/dev/null &&
        zf_mv -f -- "$work/out.zwc" "$src.zwc" 2>/dev/null; then
      (( ++compiled ))
    fi
    zf_rm -rf -- "$work" 2>/dev/null
  done
  REPLY=$compiled
  return 0
}

# __leos_daily_due <name>
# Succeeds at most once a day per name, recording the run in a private stamp
# file inside the cache root. Fails (does nothing) when that root is unsafe.
__leos_daily_due() {
  emulate -L zsh
  setopt extended_glob
  local stamp=${XDG_CACHE_HOME:-$HOME/.cache}/leos-profiles/init/$1 staging
  # The common case, a stamp from today, needs no directory validation at all:
  # this check can only ever decide NOT to run the job, so whoever wrote the
  # stamp, trusting it cannot make anything run.
  [[ -z $stamp(#qN.mh-24) ]] || return 1
  __leos_cache_dir || return 1
  stamp=$REPLY/$1
  [[ ! -e $stamp && ! -L $stamp ]] || __leos_cache_safe_file "$stamp" || return 1
  [[ -z $stamp(#qN.mh-24) ]] || return 1
  staging=$(mktemp "${stamp:h}/.stamp.XXXXXXXX") || return 1
  mv -f -- "$staging" "$stamp" || { rm -f -- "$staging"; return 1; }
  return 0
}

# __leos_rehash_daily <tool>
# Refresh a version manager's shims in the background, at most once a day.
#
# `<tool> init` is asked to skip its own rehash because that is a synchronous
# ~100ms+ shim rewrite on every single shell. The tools' own `install`
# commands rehash themselves, but `pip install` / `gem install` do not, so
# without this a newly installed console script would never appear. The shims
# directory is already on PATH — rehash only adds files inside it — so doing
# this detached, after the prompt is up, is enough.
__leos_rehash_daily() {
  emulate -L zsh
  local tool=$1
  __leos_daily_due "$tool-rehash" || return 0
  # Detach in a subshell to keep job notifications out of interactive startup.
  # Test fixtures disable this side effect rather than racing their cleanup.
  setopt no_bgnice
  (command "$tool" rehash &) >/dev/null 2>&1
  return 0
}

# __leos_fnm_prune <multishell-dir>
# `fnm env` creates one <pid>_<millis> symlink per shell and never removes it
# (Schniz/fnm#1085), so they accumulate by the thousand. Remove links older
# than a day whose shell is gone. A live shell keeps its link however old it
# is; a reused PID only delays removal. Only symlinks with that exact name
# shape inside a directory this user owns are touched.
__leos_fnm_prune() {
  emulate -L zsh
  setopt extended_glob
  local dir=$1 link pid
  [[ -n $dir && -d $dir && ! -L $dir && -O $dir ]] || return 0
  for link in $dir/[0-9]##_[0-9]##(N@mh+24); do
    pid=${${link:t}%%_*}
    kill -0 $pid 2>/dev/null && continue
    rm -f -- "$link"
  done
  return 0
}

# __leos_fnm_prune_daily <multishell-dir>: the above, detached, once a day.
__leos_fnm_prune_daily() {
  emulate -L zsh
  __leos_daily_due fnm-prune || return 0
  setopt no_bgnice
  (__leos_fnm_prune "$1" &) >/dev/null 2>&1
  return 0
}

:
