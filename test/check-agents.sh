#!/usr/bin/env bash
# Run from the repository root with absolute -L dependency paths.
set -euo pipefail
work=$(mktemp -d /tmp/herdrel-agents.XXXXXXXX)
unset HC_SOCKET HC_SCOPE HC_TERMINAL_ID HC_TERMINAL_SOCKET
export HC_SESSION="herdrel-agents-$$"
export XDG_RUNTIME_DIR="$work/r" XDG_CONFIG_HOME="$work/c" XDG_STATE_HOME="$work/s"
mkdir -m 700 "$work"/{r,c,s}
cleanup() {
  hc server stop >/dev/null 2>&1 || true
  rm -rf "$work"
}
trap cleanup EXIT
"${EMACS:-emacs}" -Q -L "$PWD" "$@" -l "$PWD/test/herdrel-columns-test.el" \
  -l "$PWD/test/agents-font.el" \
  -f herdrel-test-agents-and-exit
