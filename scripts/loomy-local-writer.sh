#!/usr/bin/env bash
# Drafts text with a local model served by LM Studio: nothing leaves the machine. Bash 3.2 compatible.
#   loomy-local-writer.sh --check          prints the local model and exits 0 when a local server answers
#   loomy-local-writer.sh "<task>"         prints the draft (text only: no tools, no MCP, no plugins)
# Runs Claude Code against LM Studio's Anthropic-compatible API, stripped down (the light setup measured in
# docs/LOCAL_MODEL_TEST.md). Used by loomy audit as the writer only when Codex is not available.
# Server: LOOMY_LOCAL_URL (http://127.0.0.1:1234 by default); token: LM_API_TOKEN when the server requires one.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/models.sh
source "$SCRIPT_DIR/lib/models.sh"
# shellcheck source=lib/launch.sh
source "$SCRIPT_DIR/lib/launch.sh"

ROOT=""; CHECK=0; TASK=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --root) ROOT="${2:-}"; shift ;;
    --check) CHECK=1 ;;
    -h|--help) sed -n '2,8p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) TASK="$1" ;;
  esac
  shift
done
URL="${LOOMY_LOCAL_URL:-http://127.0.0.1:1234}"
# Local addresses only: the point is that nothing leaves the machine.
case "$URL" in http://127.0.0.1:*|http://localhost:*|http://\[::1\]:*) ;; *) echo "LOOMY_LOCAL_URL must be a local address" >&2; exit 2 ;; esac
TOKEN="${LM_API_TOKEN:-lmstudio}"
# curl documents stdin config and quoted backslash escapes; credentials never enter its argv.
case "$TOKEN" in *$'\r'*|*$'\n'*) t "local model token contains an invalid header character" >&2; echo >&2; exit 2 ;; esac
_loomy_local_headers() {
  local escaped="$TOKEN"
  escaped="${escaped//\\/\\\\}"; escaped="${escaped//\"/\\\"}"
  escaped="${escaped//$'\t'/\\t}"; escaped="${escaped//$'\v'/\\v}"
  printf 'header = "Authorization: Bearer %s"\n' "$escaped"
}

# First loaded chat model (embedding models skipped).
MODEL="$(_loomy_local_headers | curl -q -s -m 2 --config - "$URL/v1/models" 2>/dev/null \
  | grep -o '"id"[[:space:]]*:[[:space:]]*"[^"]*"' | sed 's/.*"\([^"]*\)"$/\1/' | grep -vi 'embed' | head -1)"
[[ "$MODEL" =~ ^[A-Za-z0-9][A-Za-z0-9._/:-]*$ ]] || MODEL=""
if (( CHECK )); then [[ -n "$MODEL" ]] && { echo "$MODEL"; exit 0; }; exit 1; fi
[[ -n "$MODEL" ]] || { echo "no local model answering at $URL" >&2; exit 1; }
[[ -n "$TASK" ]] || { echo "usage: loomy-local-writer.sh \"<task>\"" >&2; exit 2; }
command -v claude >/dev/null 2>&1 || { echo "claude CLI not found" >&2; exit 1; }
[[ -n "$ROOT" ]] || ROOT="$(ai_project_root)"

SCRATCH_LIB="$SCRIPT_DIR/lib/bridge-stream.pl"
SCRATCH_PID=""; child=""; TMP=""
_loomy_local_finish() {
  local status="$1" cleanup=0
  trap - EXIT INT TERM HUP QUIT ALRM USR1 USR2
  if [[ -n "$child" ]]; then
    # The launch runner stops and reaps its provider group before returning.
    kill -TERM "$child" 2>/dev/null || true
    wait "$child" 2>/dev/null || true
    child=""
  fi
  exec 9<&-
  if [[ -n "$SCRATCH_PID" ]]; then wait "$SCRATCH_PID" || cleanup=$?; SCRATCH_PID=""; fi
  if (( cleanup != 0 )); then
    t "Execution scratch cleanup incomplete; retry cleanup on the next bridge start." >&2; echo >&2
    (( status != 0 )) || status=1
  fi
  exit "$status"
}
trap '_loomy_local_finish "$?"' EXIT
trap '_loomy_local_finish 130' INT
trap '_loomy_local_finish 143' TERM
trap '_loomy_local_finish 129' HUP
trap '_loomy_local_finish 131' QUIT
trap '_loomy_local_finish 142' ALRM
trap '_loomy_local_finish "$((128+$(kill -l USR1)))"' USR1
trap '_loomy_local_finish "$((128+$(kill -l USR2)))"' USR2
trap '' PIPE XFSZ
ulimit -c 0 || exit 1

tv LOOMY_BRIDGE_UI_CREATE "Execution scratch could not be created safely; delegation not started."
tv LOOMY_BRIDGE_UI_LEFT "Unverifiable execution scratch was left untouched."
tv LOOMY_BRIDGE_UI_HOLD "Execution scratch cleanup is pending verified worker quiescence."
tv LOOMY_BRIDGE_UI_STREAM "Execution stream failed safely."
export LOOMY_BRIDGE_UI_CREATE LOOMY_BRIDGE_UI_LEFT LOOMY_BRIDGE_UI_HOLD LOOMY_BRIDGE_UI_STREAM
exec 9< <(perl "$SCRATCH_LIB" lease "$ROOT" "$$")
SCRATCH_PID=$!
IFS= read -r TMP <&9 && [[ -n "$TMP" ]] || exit 1
export -n TMPDIR
TMPDIR="$TMP"
# The provider has a fresh configuration folder inside the owned scratch lease.
perl "$SCRATCH_LIB" mkdir "$TMP" config 9<&- || exit 1
CFG="$TMP/config"
ANTHROPIC_BASE_URL="$URL" ANTHROPIC_AUTH_TOKEN="$TOKEN" ANTHROPIC_API_KEY="" CLAUDE_CONFIG_DIR="$CFG" \
  CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1 CLAUDE_CODE_MAX_CONTEXT_TOKENS=60000 LOOMY_CLI_OUTPUT_DIR="$TMP" \
  loomy_cli_run local documenter "$MODEL" -- -p --model "$MODEL" --tools "" --strict-mcp-config "$TASK" </dev/null 9<&- 2>/dev/null &
child=$!
rc=0; wait "$child" || rc=$?; child=""
size="$(perl "$SCRATCH_LIB" size "$TMP" output trim-final-lfs 9<&-)" || exit 1
(( rc == 0 && size > 0 )) || { echo "local model failed (code $rc)" >&2; exit 1; }
perl "$SCRATCH_LIB" read "$TMP" output trim-final-lfs 9<&- || exit 1
printf '\n'
