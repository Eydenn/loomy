#!/usr/bin/env bash
# R2-T4 exports: isolated synthetic history, no provider, network or census.
set -euo pipefail
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
if [[ "${1:-}" != --isolated ]]; then
  [[ $# == 0 ]] || { printf 'usage: %s\n' "$0" >&2; exit 2; }
  exec env -i PATH=/usr/bin:/bin:/usr/sbin:/sbin LC_ALL=C \
    /bin/bash "$REPO/tests/content-exports.sh" --isolated
fi
[[ $# == 1 ]] || exit 2

# guard.sh performs a teardown census. This suite owns and waits for its exact
# synthetic children in the Perl fixture, and removes only this private root.
umask 077
WORK="$(mktemp -d /tmp/loomy-content-exports.XXXXXX)"
WORK="$(cd "$WORK" && pwd -P)"
trap 'rm -rf "$WORK"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP
export WORK
export HOME="$WORK/home" XDG_CONFIG_HOME="$WORK/config" XDG_STATE_HOME="$WORK/state"
export XDG_CACHE_HOME="$WORK/cache" XDG_RUNTIME_DIR="$WORK/runtime" TMPDIR="$WORK/tmp"
export CODEX_HOME="$WORK/codex" CLAUDE_CONFIG_DIR="$WORK/claude" LOOMY_SOCKET_DIR="$WORK/sockets"
export LOOMY_HOME="$REPO" LOOMY_LANG=en LOOMY_UI_LANG=en NO_COLOR=1 TERM=dumb
export LOOMY_NO_AUTOUPDATE=1 LOOMY_CATALOG_CHECK=0 LOOMY_NO_CLEAR=1
export LOOMY_TEST_GUARD=1 LOOMY_TEST_STUBS="$WORK/bin"
export PATH="$WORK/bin:/usr/bin:/bin:/usr/sbin:/sbin"
mkdir -p "$HOME" "$XDG_CONFIG_HOME" "$XDG_STATE_HOME" "$XDG_CACHE_HOME" \
  "$XDG_RUNTIME_DIR" "$TMPDIR" "$CODEX_HOME" "$CLAUDE_CONFIG_DIR" "$LOOMY_SOCKET_DIR" "$WORK/bin"
perl "$REPO/tests/fixtures/content-exports.pl" "$REPO" "$WORK"
