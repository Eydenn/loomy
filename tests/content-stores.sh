#!/usr/bin/env bash
# R2-T5 acceptance: synthetic local stores only, with no process census/providers.
set -euo pipefail
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
if [[ "${1:-}" != --isolated ]]; then
  exec env -i PATH=/usr/bin:/bin:/usr/sbin:/sbin LC_ALL=C \
    /bin/bash "$REPO/tests/content-stores.sh" --isolated
fi
umask 077
WORK="$(mktemp -d /tmp/loomy-content-stores.XXXXXX)"
WORK="$(cd "$WORK" && pwd -P)"
trap 'rm -rf "$WORK"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP
export HOME="$WORK/home" XDG_CONFIG_HOME="$WORK/config" XDG_STATE_HOME="$WORK/state"
export XDG_CACHE_HOME="$WORK/cache" XDG_RUNTIME_DIR="$WORK/runtime" TMPDIR="$WORK/tmp"
export CODEX_HOME="$WORK/codex" CLAUDE_CONFIG_DIR="$WORK/claude" LOOMY_SOCKET_DIR="$WORK/sockets"
export LOOMY_HOME="$REPO" LOOMY_LANG=en NO_COLOR=1 LOOMY_NO_AUTOUPDATE=1 LOOMY_CATALOG_CHECK=0
export LOOMY_TEST_GUARD=1 LOOMY_TEST_STUBS="$REPO/tests/stubs"
export PATH="$REPO/tests/stubs:/usr/bin:/bin:/usr/sbin:/sbin"
mkdir -p "$HOME" "$XDG_CONFIG_HOME" "$XDG_STATE_HOME" "$XDG_CACHE_HOME" \
  "$XDG_RUNTIME_DIR" "$TMPDIR" "$CODEX_HOME" "$CLAUDE_CONFIG_DIR" "$LOOMY_SOCKET_DIR"
# Shell writers stamp wall-clock UTC. Do not pin LOOMY_NATIVE_NOW around them:
# a pinned earlier month can rotate away successful wall-stamped events.
unset LOOMY_NATIVE_NOW LOOMY_FIXTURE_NOW
perl "$REPO/tests/fixtures/watchdog.pl" 60 \
  /usr/bin/perl "$REPO/tests/fixtures/content-stores.pl" "$REPO" "$WORK/fixture"
perl "$REPO/tests/fixtures/watchdog.pl" 60 \
  /usr/bin/perl "$REPO/tests/fixtures/content-skills-fixes.pl" "$REPO" "$WORK/skills-fixes"
perl "$REPO/tests/fixtures/watchdog.pl" 60 \
  /usr/bin/perl "$REPO/tests/fixtures/content-relay-fixes.pl" "$REPO" "$WORK/relay-fixture"
