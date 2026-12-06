# Leo's Profiles — interactive stack: plugins, completion, Starship.
# start.zsh loads this after the PATH/environment layer and local/private.zsh,
# and sources only local/private-interactive.zsh after it.

# Every other file reads flags from $LEOS_PROFILES, but this one is also sourced
# standalone by the test suite with only LEOS_PROFILES_ZSH set. Derive the root
# once from either, so a flag cannot resolve against a different root here than
# it does everywhere else.
typeset -g _leos_root=${LEOS_PROFILES:-${LEOS_PROFILES_ZSH:h}}

_leos_plugin() {
  [[ -e $LEOS_PROFILES_ZSH/plugins/$1 ]] || return 0
  source "$LEOS_PROFILES_ZSH/plugins/$1"
}

# Pin the keymap before any plugin binds a key. Without this zsh picks the
# initial keymap from $VISUAL/$EDITOR, so a machine that exports EDITOR=vim
# silently starts in vi mode — with none of the plugins or the prompt set up for
# it. This states today's behaviour (env.zsh defaults EDITOR to nano) explicitly
# instead of leaving it to inherited environment.
#
# Unguarded on purpose: verified that `bindkey -e` returns 0 and prints nothing
# even when the shell has no line editor, so there is nothing to guard against.
bindkey -e

# Navigation keys, bound again in the emacs keymap: `bindkey -e` drops whatever
# a system zshrc bound in another keymap (macOS binds Home/End/Delete into viins
# when EDITOR is vim), and some distributions bind none of them. terminfo gives
# the keypad-transmit sequence; the literal fallbacks cover the normal cursor
# mode zle actually runs in, since it never sends smkx.
#
# Up/Down search history for lines starting with what is already typed. The
# widgets exist before zsh-autosuggestions and zsh-syntax-highlighting load,
# so both wrap them (autosuggestions also clears its suggestion on them).
autoload -Uz up-line-or-beginning-search down-line-or-beginning-search
zle -N up-line-or-beginning-search
zle -N down-line-or-beginning-search
() {
  emulate -L zsh
  zmodload zsh/terminfo 2>/dev/null
  local widget seq
  local -a seqs
  for widget in beginning-of-line end-of-line delete-char backward-word forward-word \
      up-line-or-beginning-search down-line-or-beginning-search; do
    case $widget in
      beginning-of-line) seqs=("${terminfo[khome]-}" $'\e[H' $'\eOH' $'\e[1~' $'\e[7~') ;;
      end-of-line)       seqs=("${terminfo[kend]-}" $'\e[F' $'\eOF' $'\e[4~' $'\e[8~') ;;
      delete-char)       seqs=("${terminfo[kdch1]-}" $'\e[3~') ;;
      backward-word)     seqs=("${terminfo[kLFT5]-}" $'\e[1;5D' $'\e[5D') ;;   # Ctrl-Left
      forward-word)      seqs=("${terminfo[kRIT5]-}" $'\e[1;5C' $'\e[5C') ;;   # Ctrl-Right
      up-line-or-beginning-search)   seqs=("${terminfo[kcuu1]-}" $'\e[A' $'\eOA') ;;
      down-line-or-beginning-search) seqs=("${terminfo[kcud1]-}" $'\e[B' $'\eOB') ;;
    esac
    for seq in $seqs; do
      bindkey -M emacs -- "$seq" "$widget"
    done
  done
}

# zsh-completions must extend fpath BEFORE compinit. So must the profile's own
# completions (zsh/completions: compsys replacements for tools that ship only
# compctl ones), which come first.
[[ -d $LEOS_PROFILES_ZSH/plugins/zsh-completions/src ]] && \
  fpath=("$LEOS_PROFILES_ZSH/plugins/zsh-completions/src" $fpath)
[[ -d $LEOS_PROFILES_ZSH/completions ]] && \
  fpath=("$LEOS_PROFILES_ZSH/completions" $fpath)

# compinit — rebuild and audit at most once a day, else the fast path.
#
# Fast path: the dump was (re)written or confirmed in the last 24 hours and was
# built from the same fpath directories, each with the same mtime (adding or
# removing a completion file changes its directory's mtime, so a new `_tool`
# is picked up by the next shell). `compinit -C` then just loads it, with
# no audit and no scan of every fpath file. Slow path, otherwise: compaudit
# first, then a full compinit, which rebuilds the dump if its file count no
# longer matches. compinit leaves an up-to-date dump untouched, so the dump is
# touched afterwards, as Prezto does; without that its mtime stays old and every
# later shell would take the slow path again. If the host exposes insecure
# completion directories, ignore those directories (-i) instead of asking an
# interactive question during shell startup.
#
# The dump lives in the same validated, private cache root as the init cache,
# named per Zsh version so an upgrade never reads an older version's dump. If
# that storage is unsafe it falls back to Zsh's usual ${ZDOTDIR:-$HOME}. The
# fpath the dump was built from (one `directory<TAB>mtime` line per entry) is
# kept beside it in the cache root only.
autoload -Uz compinit compaudit
() {
  # Localize options so the freshness qualifier below (which needs EXTENDED_GLOB,
  # normally enabled in env.zsh) works regardless of the ambient option set.
  emulate -L zsh
  setopt extended_glob
  local dump insecure stamp fpath_record= comp_dir= fresh=0 dir fpath_state=
  local -a legacy fpath_lines mtime
  local -A info
  if (( $+functions[__leos_cache_dir] )) && __leos_cache_dir; then
    comp_dir=${REPLY:h}/completions
    if [[ ! -L $comp_dir ]]; then
      [[ -d $comp_dir ]] || command mkdir -m 700 -- "$comp_dir" 2>/dev/null || true
      if [[ -d $comp_dir && ! -L $comp_dir && -O $comp_dir ]]; then
        zmodload -F zsh/stat b:zstat 2>/dev/null
        if zstat -H info -- "$comp_dir" 2>/dev/null; then
          if (( info[mode] & 8#22 )); then
            local -a cstale=("$comp_dir"/*(N))
            (( ! $#cstale )) || rm -f -- "${cstale[@]}" 2>/dev/null || true
          fi
          (( (info[mode] & 8#777) == 8#700 )) || chmod 700 "$comp_dir" 2>/dev/null || true
        fi
        (( ${fpath[(Ie)$comp_dir]} )) || fpath=("$comp_dir" $fpath)
      fi
    fi
    dump=${REPLY:h}/zcompdump-$ZSH_VERSION
    fpath_record=$dump.fpath
    # Never let compinit source a dump or .zwc that is unsafe (symlink, foreign
    # owner, or group/world writable).
    if [[ -e $dump || -L $dump ]] && {
      (( $+functions[__leos_cache_safe_file] )) && ! __leos_cache_safe_file "$dump" ||
      [[ ! -f $dump || -L $dump || ! -O $dump ]]
    }; then
      rm -f -- "$dump" "$dump.zwc" 2>/dev/null
    fi
    if [[ -e $dump.zwc || -L $dump.zwc ]] && {
      (( $+functions[__leos_cache_safe_file] )) && ! __leos_cache_safe_file "$dump.zwc" ||
      [[ ! -f $dump.zwc || -L $dump.zwc || ! -O $dump.zwc ]]
    }; then
      rm -f -- "$dump" "$dump.zwc" 2>/dev/null
    fi
    # Once: remove the dumps earlier versions of this profile left in HOME
    # (only regular files this user owns, and only these names).
    stamp=${REPLY:h}/zcompdump-legacy-removed
    if [[ ! -e $stamp ]]; then
      legacy=(${ZDOTDIR:-$HOME}/.zcompdump(N.U) ${ZDOTDIR:-$HOME}/.zcompdump.zwc(N.U)
              ${ZDOTDIR:-$HOME}/.zcompdump-*(N.U))
      (( ! $#legacy )) || rm -f -- $legacy 2>/dev/null
      : > "$stamp" 2>/dev/null
    fi
  else
    dump=${ZDOTDIR:-$HOME}/.zcompdump
  fi
  if [[ -n $fpath_record ]]; then
    # zstat is a builtin: one stat per fpath entry, no fork. A missing
    # directory records `-`.
    zmodload -F zsh/stat b:zstat 2>/dev/null
    for dir in $fpath; do
      mtime=(-)
      zstat -A mtime +mtime -- "$dir" 2>/dev/null || mtime=(-)
      fpath_lines+=("$dir"$'\t'"$mtime[1]")
    done
    fpath_state=${(pj:\n:)fpath_lines}
  fi
  if [[ -n $dump(#qN.mh-24) ]]; then
    fresh=1
    # A tool that added an fpath directory since (rbenv, heroku, a new plugin),
    # or a completion file to one, must not wait a day for its completions.
    # `$(<file)` reads in-process.
    if [[ -n $fpath_record ]]; then
      [[ -f $fpath_record && ! -L $fpath_record && "$(<$fpath_record)" == "$fpath_state" ]] || fresh=0
    fi
  fi
  if (( fresh )); then
    compinit -C -d "$dump" || { __leos_puts_err "Cached Zsh completion initialization failed; retrying safely."; compinit -i -d "$dump" || return 0; }
  else
    # Whether the compiled dump matches the dump now, and the dump's mtime: if
    # compinit leaves it as it is, the .zwc is touched with it below rather
    # than recompiled.
    local zwc_current=0 old_mtime=
    zmodload -F zsh/stat b:zstat 2>/dev/null
    if [[ -f $dump && -f $dump.zwc && ! -L $dump.zwc && -O $dump.zwc && ! $dump -nt $dump.zwc ]] &&
        zstat -H info -- "$dump" 2>/dev/null; then
      zwc_current=1
      old_mtime=$info[mtime]
    fi
    insecure=$(compaudit 2>/dev/null) || true
    if [[ -n $insecure ]]; then
      __leos_puts_err "Ignoring insecure Zsh completion path(s): ${(j:, :)${(f)insecure}}"
      compinit -i -d "$dump" || { __leos_puts_err "Zsh completion initialization failed; continuing without completion."; return 0; }
    else
      compinit -d "$dump" || { __leos_puts_err "Zsh completion initialization failed; continuing without completion."; return 0; }
    fi
    # Mark the dump as confirmed today, even when compinit found nothing to
    # rewrite. Only this user's regular file is touched.
    if [[ -f $dump && ! -L $dump && -O $dump ]]; then
      if (( zwc_current )) && zstat -H info -- "$dump" 2>/dev/null && [[ $info[mtime] == $old_mtime ]]; then
        command touch -- "$dump" "$dump.zwc" 2>/dev/null || true
      else
        command touch -- "$dump" 2>/dev/null || true
      fi
    fi
    if [[ -n $fpath_record ]]; then
      # The directory is private; still, never write through anything but this
      # user's own regular file.
      if [[ -e $fpath_record || -L $fpath_record ]] &&
          [[ ! -f $fpath_record || -L $fpath_record || ! -O $fpath_record ]]; then
        rm -f -- "$fpath_record" 2>/dev/null
      fi
      print -r -- "$fpath_state" > "$fpath_record" 2>/dev/null || true
    fi
  fi
  # Compile the dump so later shells map it instead of re-parsing ~60KB of Zsh
  # source; compinit prefers a .zwc that is newer than its origin.
  if [[ -s $dump && ( ! -s $dump.zwc || $dump -nt $dump.zwc ) ]]; then
    ( umask 077 && zcompile -R "$dump" ) 2>/dev/null && chmod 600 "$dump.zwc" 2>/dev/null || true
  fi
  return 0
}

# These all register completions with `compdef`, so they must load after
# compinit — during the PATH phase their registrations silently no-op.
# fzf specifically must also come before fzf-tab, per fzf-tab's docs.
#
# heroku stays first: current CLIs skip their own compinit once compdef exists
# (heroku/cli#3839), but an older CLI's zsh_setup still runs a second compinit,
# which would discard every compdef registered before it — including zoxide's
# `z` completion.
__leos_entry "path/heroku"
__leos_entry "path/fzf"
__leos_entry "path/zoxide"
__leos_entry "path/uv"

# fzf-tab must load after compinit but BEFORE plugins that wrap ZLE widgets.
_leos_plugin fzf-tab/fzf-tab.plugin.zsh

# Suggest from history first, then from the completion system, so a command
# typed for the first time still gets a suggestion. The size cap switches off
# EVERY strategy once the line is longer, not just the completion one, so it is
# set well above ordinary command lengths; it still keeps a large paste from
# running the completion strategy on every keystroke. User settings win.
(( $+ZSH_AUTOSUGGEST_STRATEGY )) || ZSH_AUTOSUGGEST_STRATEGY=(history completion)
: ${ZSH_AUTOSUGGEST_BUFFER_MAX_SIZE:=100}
# The completion strategy runs the real completer in a background pty. These
# completers start a Node, Ruby or Bash program, or walk every ref of a large
# repository, for each suggestion (20-55 ms of CPU apiece), so lines that start
# with them get history suggestions only. Tab completion is unaffected.
: ${ZSH_AUTOSUGGEST_COMPLETION_IGNORE:='(brew|npm|npx|pnpm|yarn|bun|heroku|pyenv|rbenv|gcloud|git (checkout|switch|restore|log|show|diff|rebase|merge|cherry-pick|branch)) *'}
# Wrap the widgets once, at the first prompt, instead of re-wrapping all of
# them (600+) before every prompt, which cost ~8 ms per Enter. The first prompt
# comes after everything else here, zsh-syntax-highlighting and
# local/private-interactive.zsh included, so autosuggestions still wraps
# outermost. A widget created later needs `_zsh_autosuggest_bind_widgets`.
: ${ZSH_AUTOSUGGEST_MANUAL_REBIND:=1}
_leos_plugin zsh-autosuggestions/zsh-autosuggestions.zsh

# Custom completions (after compinit).
if (( $+functions[compdef] )); then
  compdef _directories mkcdir
  _leos_bye() {
    _values 'option' \
      '--no-exit[Do not quit the terminal]' \
      '--wipe-history[Also clear shell and REPL history files]' \
      '--non-interactive[Run upgrades without confirmation prompts]' \
      '--aggressive-history[Wipe history, plus legacy history and HSTS matches]' \
      '--purge-recycle-bins[Permit removal of macOS recycle-bin directories]' \
      '--shutdown-wsl[Shut down WSL after maintenance]'
  }
  compdef _leos_bye bye

  # npm/pnpm completions (cached; defined in path/node.zsh).
  (( $+functions[leos-node-completions] )) && leos-node-completions
fi

# Syntax highlighting is the final plugin, after completion definitions.
# Prompt initialization follows below; start.zsh then sources
# local/private-interactive.zsh.
_leos_plugin zsh-syntax-highlighting/zsh-syntax-highlighting.zsh   # MUST be last

# Starship prompt. The built-in fallback is used whenever Starship cannot drive
# the prompt, whether because it is absent or because its init produced nothing.
if [[ -n ${NO_COLOR:-} || ${TERM:-} == dumb ]]; then
  typeset -g _leos_fallback_prompt='%n@%m %~ %# '
else
  typeset -g _leos_fallback_prompt='%F{cyan}%n@%m%f %F{blue}%~%f %# '
fi

# `whence -p`, not `command -v`: a function named starship must not count. The
# cached init below then takes the binary's path from $commands.
if whence -p starship >/dev/null; then
  # Keep Leo's established themed prompt as the default.  The plain prompt is
  # an explicit fallback for terminals without Nerd Font support, and the
  # automatic one on the Linux virtual console, whose font has no Nerd Font
  # glyphs. A STARSHIP_CONFIG the user already set (environment or
  # local/private.zsh) wins over both; one of these two files inherited from a
  # parent shell does not, so `LEOS_PLAIN_PROMPT=1 zsh` still switches.
  if [[ -z ${STARSHIP_CONFIG:-} ||
        $STARSHIP_CONFIG == "$LEOS_PROFILES_ZSH"/starship(|-plain).toml ]]; then
    if [[ ${LEOS_PLAIN_PROMPT:-0} == 1 || ${TERM:-} == linux ]]; then
      STARSHIP_CONFIG=$LEOS_PROFILES_ZSH/starship-plain.toml
    else
      STARSHIP_CONFIG=$LEOS_PROFILES_ZSH/starship.toml
    fi
  fi
  export STARSHIP_CONFIG
  # Cached: the init script is deterministic, and the part that must vary per
  # shell (the session key) is expanded when it is sourced. The filter below
  # turns the script's `PROMPT2="$(starship prompt --continuation)"`, a
  # starship run on every shell start (~5 ms), into the same command in single
  # quotes: PROMPT_SUBST (which the script sets) then runs it only when a
  # continuation prompt is actually shown.
  __leos_starship_init_filter() {
    emulate -L zsh
    local -a lines=("${(@f)REPLY}")
    local i
    for (( i = 1; i <= $#lines; i++ )); do
      if [[ $lines[i] == 'PROMPT2="$('*')"' && $lines[i] != *\'* ]]; then
        lines[i]="PROMPT2='${lines[i][10,-2]}'"
      fi
    done
    REPLY=${(F)lines}
  }
  typeset -g _leos_starship_status=0
  __leos_init_filter=__leos_starship_init_filter \
    leos-source-cached starship-init $commands[starship] init zsh || _leos_starship_status=$?
  if (( ! _leos_starship_status )) && [[ ${RPROMPT-} == *starship* ]]; then
    # The script also draws a right prompt before every prompt: a second
    # starship run (~5 ms per Enter) that prints nothing unless the active
    # configuration has a right_format, and neither bundled one does. Keep
    # its template, and use it only while the configuration (re-read in-process
    # before each prompt, so a later STARSHIP_CONFIG change is honoured)
    # defines one, or cannot be read.
    typeset -g __leos_starship_rprompt=$RPROMPT
    __leos_starship_right() {
      [[ -z ${RPROMPT-} || $RPROMPT == "$__leos_starship_rprompt" ]] || return 0
      if [[ -r ${STARSHIP_CONFIG:-} && "$(<$STARSHIP_CONFIG)" != *right_format* ]]; then
        RPROMPT=
      else
        RPROMPT=$__leos_starship_rprompt
      fi
    }
    autoload -Uz add-zsh-hook
    add-zsh-hook precmd __leos_starship_right
  fi
  if (( _leos_starship_status )); then
    # Only warn on a fresh failure (1); 2 means an earlier shell already said so.
    (( _leos_starship_status == 1 )) &&
      __leos_puts_err "starship init produced no output; using the built-in fallback prompt."
    # Actually install that fallback, rather than leaving the prompt unset.
    PROMPT=$_leos_fallback_prompt
  fi
  unset _leos_starship_status
else
  if [[ ! -f $_leos_root/local/flags/no-starship-warning ]]; then
    __leos_puts_err "Starship is not installed; using the built-in fallback prompt. Run the installer starship step to restore it, or touch local/flags/no-starship-warning under the profile root to silence this."
  fi
  PROMPT=$_leos_fallback_prompt
fi
unset _leos_fallback_prompt

# An init script or plugin sourced above that runs a plain (non-local)
# `emulate zsh` re-enables every pattern env.zsh disabled; disable them again.
disable -p '^' '#'

# Tool init scripts above may have prepended PATH/fpath entries again.
typeset -gU path fpath
path=($path)

unset _leos_root

:
