#!/usr/bin/env zsh
# Informational public-profile timing with real detected tools and isolated state.
# Private overrides and background shim maintenance are deliberately excluded.
#
#   zsh tests/startup-benchmark.zsh [--pty] [profile-checkout]
#
# Default: wall time of a non-terminal `zsh -dfi -c 'source start.zsh'`.
# --pty:   run an interactive shell on a pseudo-terminal, like zsh-bench, and
#          measure time to the first prompt and command lag (Enter on an empty
#          line until the next prompt is ready for input).
# Both modes measure cold (no cache, no completion dump), warm, and aged-dump
# (warm caches but a completion dump older than a day, which takes the full
# compinit path instead of `compinit -C`). Where strace exists (Linux), the
# non-pty mode also counts process creations in one warm startup.
emulate -L zsh
setopt err_return no_unset pipe_fail
mode=plain
if [[ ${1:-} == --pty ]]; then
  mode=pty
  shift
fi
root=${1:-${0:A:h:h}}
[[ $# -le 1 && -f $root/zsh/start.zsh ]] || {
  print -u2 'Usage: zsh tests/startup-benchmark.zsh [--pty] [profile-checkout]'; exit 2
}
python3 -I "${0:A:h}/startup_benchmark.py" "$mode" "$root" "${commands[zsh]}" "$PATH"
