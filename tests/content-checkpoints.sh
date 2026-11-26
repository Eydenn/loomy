#!/usr/bin/env bash
# R2 T1: structural checkpoint generations, historical adoption, durability and usage cursors.
# Synthetic sources only; no provider, tmux or process census.
set -euo pipefail
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="$(mktemp -d /tmp/loomy-content-checkpoints.XXXXXX)"
WORK="$(cd "$WORK" && pwd -P)"
trap 'rm -rf "$WORK"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
export HOME="$WORK/home" XDG_CONFIG_HOME="$WORK/config" CODEX_HOME="$WORK/codex" CLAUDE_CONFIG_DIR="$WORK/claude"
export LOOMY_TEST_GUARD=1 LOOMY_HOME="$REPO" LOOMY_LANG=en NO_COLOR=1 LOOMY_NO_AUTOUPDATE=1 LOOMY_CATALOG_CHECK=0
export PATH="$REPO/tests/stubs:/usr/bin:/bin:/usr/sbin:/sbin"
unset LOOMY_JOURNAL LOOMY_JOURNAL_CONTENT LOOMY_CONTENT_PROJECT LOOMY_JOURNAL_TASKS LOOMY_PROJECT_ROOT LOOMY_NATIVE_NOW LOOMY_FIXTURE_NOW
mkdir -p "$HOME" "$XDG_CONFIG_HOME" "$CODEX_HOME" "$CLAUDE_CONFIG_DIR"
perl "$REPO/tests/fixtures/content-checkpoints.pl" "$REPO" "$WORK"

# R2 T1 display transport: native rows, labels and session logs travel in memory, never through a here-string
# (bash 3.2 backs a here-string with a temporary file); the in-memory helpers behave like the reads they replace.
bash -c '
set -u
source "$1/scripts/lib/journal.sh"
fail() { printf "not ok - %s\n" "$1"; exit 1; }
text=$'"'"'a|b\n\nlast|row'"'"'; out=""; rest="$text"
while ai_next_line rest line; do out="$out[$line]"; done
[[ "$out" == "[a|b][][last|row]" ]] || fail "ai_next_line walks every line, keeping empty ones, without a final newline"
rest=""; ! ai_next_line rest line || fail "ai_next_line stops on empty text"
ai_split_pipe "a|b|c|d e|f" w x y z; [[ "$w,$x,$y,$z" == "a,b,c,d e|f" ]] || fail "the last variable takes the rest"
ai_split_pipe "a|b" w x y; [[ "$w,$x,$y" == "a,b," ]] || fail "missing fields are empty"
ai_split_pipe "|b" w x; [[ "$w,$x" == ",b" ]] || fail "leading empty field kept"
printf "ok - in-memory line helpers keep read semantics\n"
' _ "$REPO"
for f in scripts/loomy-status.sh scripts/loomy-tree.sh; do
  if grep -nE '<<<"\$(native_row|sl|rows|nsrow|log_rows)"' "$REPO/$f" >/dev/null; then echo "not ok - $f still feeds native rows or session logs through a here-string"; exit 1; fi
done
printf 'ok - native rows, labels and session logs use no here-string in the status and tree views\n'
