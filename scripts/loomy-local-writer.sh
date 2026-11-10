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
child=""; TMP=""; JOURNAL_STARTED=0; ID=""; BODY=""; STARTED=0
_loomy_local_finish() {
  local status="$1" cleanup=0
  trap - EXIT INT TERM HUP QUIT ALRM USR1 USR2
  if [[ -n "$child" ]]; then
    # The transport helper stops and reaps its provider group before returning.
    kill -TERM "$child" 2>/dev/null || true
    wait "$child" 2>/dev/null || true
    child=""
  fi
  if [[ -n "$TMP" ]]; then perl "$SCRATCH_LIB" cleanup "$TMP" || cleanup=$?; TMP=""; fi
  exec 9>&-
  if (( cleanup != 0 )); then
    t "Execution scratch cleanup incomplete; retry cleanup on the next bridge start." >&2; echo >&2
    (( status != 0 )) || status=1
  fi
  if (( JOURNAL_STARTED )); then
    local result=ok
    (( status == 0 )) || result=error
    (( status < 128 )) || result=interrupted
    loomy_cli_end "$ROOT" "\"type\":\"delegation\",$BODY,\"status\":\"$result\",\"duration_s\":$(( $(date +%s)-STARTED )),\"profile\":\"-\",\"sandbox\":\"text-only\",\"tokens_in\":0,\"tokens_out\":0,\"cost_usd\":0,\"cost_source\":\"local\",\"files_changed\":0"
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
tv LOOMY_BRIDGE_UI_CREATE_HINT "Hint: TMPDIR, when set, must be a private (0700), local, ACL-free directory outside the project."
tv LOOMY_BRIDGE_UI_LEFT "Unverifiable execution scratch was left untouched."
tv LOOMY_BRIDGE_UI_HOLD "Execution scratch cleanup is pending verified worker quiescence."
tv LOOMY_BRIDGE_UI_STREAM "Execution stream failed safely."
export LOOMY_BRIDGE_UI_CREATE LOOMY_BRIDGE_UI_CREATE_HINT LOOMY_BRIDGE_UI_LEFT LOOMY_BRIDGE_UI_HOLD LOOMY_BRIDGE_UI_STREAM
loomy_cli_check local documenter "$MODEL" || exit $?
# TMP and TASK never reach the provider through an inherited export attribute; it gets the user's own
# TMPDIR (when set) via the helper, never the private scratch.
export -n TMP TASK PROMPT 2>/dev/null || true
if [[ -n "${TMPDIR+x}" ]]; then export LOOMY_PROVIDER_TMPDIR="$TMPDIR"; else unset LOOMY_PROVIDER_TMPDIR; fi
TMP="$(perl "$SCRATCH_LIB" create "$ROOT" "$$")" && [[ -n "$TMP" ]] || exit 1
exec 9<>"$TMP/lock" || exit 1
perl "$SCRATCH_LIB" claim "$TMP" || exit 1
export -n TMPDIR
TMPDIR="$TMP"
# The provider has a fresh configuration folder inside the owned scratch lease.
perl "$SCRATCH_LIB" mkdir "$TMP" config || exit 1
CFG="$TMP/config"
source "$SCRIPT_DIR/lib/journal.sh"
ID="${LOOMY_CLI_ID:-$(perl -e 'printf "d%d-%d-%06x",time,$$,rand(2**24)')}"
export LOOMY_DELEGATION=1 LOOMY_PARENT_ID="${LOOMY_PARENT_ID:-$ID}" LOOMY_ATTEMPT="${LOOMY_ATTEMPT:-$ID}"
STARTED="$(date +%s)"
BODY="\"id\":$(ai_json_str "$ID"),\"bridge\":\"local\",\"family\":\"local\",\"role\":\"documenter\",\"model\":$(ai_json_str "$MODEL"),\"effort\":$(ai_json_str "${EFFORT:-${LOOMY_CLI_EFFORT:-}}")"
export ANTHROPIC_BASE_URL="$URL" ANTHROPIC_AUTH_TOKEN="$TOKEN" ANTHROPIC_API_KEY="" CLAUDE_CONFIG_DIR="$CFG"
export CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1 CLAUDE_CODE_MAX_CONTEXT_TOKENS=60000
printf '%s\0' "$LOOMY_CLI_BIN" -p --model "$MODEL" --tools "" --strict-mcp-config "$TASK" \
  | perl "$SCRATCH_LIB" run local "$TMP" 2>/dev/null &
child=$!
loomy_cli_end "$ROOT" "\"type\":\"delegation_start\",$BODY,\"pid\":$child"
JOURNAL_STARTED=1
rc=0; wait "$child" || rc=$?; child=""
(( rc == 0 )) || { echo "local model failed (code $rc)" >&2; exit 1; }
rc="$(perl "$SCRATCH_LIB" status "$TMP")" || exit 1
size="$(perl "$SCRATCH_LIB" size "$TMP" events trim-final-lfs)" || exit 1
(( rc == 0 && size > 0 )) || { echo "local model failed (code $rc)" >&2; exit 1; }
perl "$SCRATCH_LIB" finish "$TMP" events trim-final-lfs 4>&1 >/dev/null || exit 1
TMP=""
exec 9>&-
