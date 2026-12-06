# fnm — fast Node version manager with per-directory auto-switch
#
# ~/.local/bin (where the installer puts fnm) is added by path/bin.zsh, which
# loads earlier on purpose; re-adding it here would move it back in front of
# fnm's own shim directory and defeat per-directory switching.
if whence -p fnm >/dev/null; then
  # NOT cached: `fnm env` mints a unique FNM_MULTISHELL_PATH per invocation, so
  # a cached copy would make every shell share one version-switching sandbox.
  # `--shell zsh` because fnm otherwise guesses from the parent process tree and
  # can fall back to POSIX output — which omits the zsh chpwd hook --use-on-cd
  # relies on — when zsh is started by something that is not a shell.
  #
  # Capture output before stripping inherited multishell paths so a failing
  # `fnm env` does not leave nested shells without their inherited Node PATH.
  () {
    local fnm_env
    if fnm_env=$(fnm env --use-on-cd --shell zsh) && [[ -n $fnm_env ]]; then
      path=(${path:#*/fnm_multishells/*/bin})
      eval "$fnm_env"
      # fnm never deletes those per-shell links; prune dead ones once a day.
      if [[ ${FNM_MULTISHELL_PATH:-} == */fnm_multishells/* ]]; then
        __leos_fnm_prune_daily "${FNM_MULTISHELL_PATH:h}"
      fi
    else
      __leos_puts_err "fnm env failed; keeping existing fnm paths."
    fi
  }
fi

:
