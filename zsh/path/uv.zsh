# uv and uvx completions — loaded from interactive.zsh, AFTER compinit: each
# generated `#compdef <name>` file is stored in the validated completion cache
# on fpath and autoloaded lazily on first use, avoiding eager 100KB+ evals.
# When the cache is unavailable or a generator emits non-#compdef code, falls
# back to leos-source-cached-warn without re-running the binary.
__leos_load_uv_completion() {
  local name=$1 bin=$2
  shift 2
  local status_=0
  __leos_ensure_completion_file "$name" "$bin" "$@" || status_=$?
  case $status_ in
    0)
      if (( $+functions[compdef] )); then
        autoload -Uz "_$name" && compdef "_$name" "$name"
      fi
      ;;
    1)
      leos-source-cached-warn \
        "$name did not produce a Zsh completion script; skipping its completions. Run leos-refresh-init-cache to retry." \
        "${name}-completion" "$bin" "$@"
      ;;
    *)
      __leos_puts_err "$name did not produce a Zsh completion script; skipping its completions. Run leos-refresh-init-cache to retry."
      ;;
  esac
  return 0
}

if whence -p uv >/dev/null; then
  __leos_load_uv_completion uv $commands[uv] generate-shell-completion zsh
fi
if whence -p uvx >/dev/null; then
  __leos_load_uv_completion uvx $commands[uvx] --generate-shell-completion zsh
fi
unset -f __leos_load_uv_completion 2>/dev/null || true

:
