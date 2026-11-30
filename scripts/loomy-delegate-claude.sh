#!/usr/bin/env bash
# shellcheck disable=SC2034  # START_MODEL/FINAL_WRITTEN are read by the shared lifecycle.
# Hands a role to the Claude Code CLI (claude -p). Bash 3.2 compatible.
# Used by a Codex lead agent in hybrid mode: Claude inspects and reports, its editing tools disabled.
# Roles that write (executor, developer, documenter) only come here when the Codex quota is nearly exhausted
# (LOOMY_FAILOVER_FROM=codex): edits accepted, commands only inside Claude Code's sandbox.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/models.sh
source "$SCRIPT_DIR/lib/models.sh"
# shellcheck source=lib/journal.sh
source "$SCRIPT_DIR/lib/journal.sh"
# shellcheck source=lib/memory.sh
source "$SCRIPT_DIR/lib/memory.sh"
# shellcheck source=lib/usage.sh
source "$SCRIPT_DIR/lib/usage.sh"
# shellcheck source=lib/launch.sh
source "$SCRIPT_DIR/lib/launch.sh"

ROLE="${1:-}"; [[ $# -gt 0 ]] && shift
ai_delegate_bridge_opts claude "$@" || exit 2

if [[ "$ROLE" == "-h" || "$ROLE" == "--help" || -z "$ROLE" || -z "$TASK" ]]; then
  t "Usage: %s <architect|debugger|security|reviewer|explorer> [options] \"task\"" "$0" >&2; echo >&2
  t "Options: --model <claude-* id|opus|sonnet|haiku>, --effort <low|medium|high|xhigh|max>, --write (only during a quota failover) | --read-only, --why \"reason\"; they win over the environment variables." >&2; echo >&2
  t '--task-label "..." (explicit-lead)' >&2; echo >&2
  t "Old names accepted: architecture, debug, review, research." >&2; echo >&2
  t "Possible overrides: DELEGATE_CLAUDE_MODEL, DELEGATE_CLAUDE_EFFORT, DELEGATE_CLAUDE_MAX_TURNS, AI_ROUTE_PROFILE" >&2; echo >&2
  exit 2
fi

case "$ROLE" in
  review) ROLE="reviewer" ;; research) ROLE="explorer" ;; debug) ROLE="debugger" ;; architecture) ROLE="architect" ;;
esac

if [[ "$O_SANDBOX" == "write" && -z "${LOOMY_FAILOVER_FROM:-}" ]]; then
  t "Error: --write is refused on the Claude bridge (headless claude -p is read-only by design; roles that write go through Codex or a native subagent), except during a quota failover." >&2; echo >&2
  exit 2
fi

if ! command -v claude >/dev/null 2>&1; then
  t "Error: the Claude Code CLI ('claude') is not in the PATH. Run loomy doctor." >&2; echo >&2
  exit 127
fi

# This bridge is the one of a Codex lead. A Claude lead has native subagents (.claude/agents/), which keep its
# permissions and can run commands; here, claude -p is headless and refuses any shell command that isn't pre-approved.
# A warning only: audits and the quota failover legitimately come through here (LOOMY_BRIDGE_OK, LOOMY_FAILOVER_FROM).
if [[ -z "${LOOMY_BRIDGE_OK:-}" && -z "${LOOMY_FAILOVER_FROM:-}" ]] \
   && [[ "$(_ai_brief_get "$(ai_project_root)/.loomy/brief.md" ai_lead)" == "claude" ]]; then
  t "loomy-delegate-claude: this project's lead agent is Claude Code. Use the subagent .claude/agents/%s.md (Agent tool, in the foreground) instead: this bridge runs claude -p, where shell commands that aren't pre-approved are refused." "$ROLE" >&2; echo >&2
fi

case "$ROLE" in
  reviewer)
    ROLE_GUIDANCE="$(t "Act as a senior, independent code reviewer. Inspect the repository or the diff the task is about. Only report concrete defects: regressions, missing tests, dangerous assumptions or needless complexity. Don't modify any file. Give concise findings, ranked by severity, with file references and evidence.")" ;;
  architect)
    ROLE_GUIDANCE="$(t "Act as an independent software architect. Critique the proposed or current architecture against the task and the repository's constraints: key trade-offs, coupling, maintainability, scaling and simpler alternatives. Don't modify any file. Give concise, justified recommendations.")" ;;
  debugger)
    ROLE_GUIDANCE="$(t "Act as an independent debugging specialist. Examine the evidence available in the repository and the logs. Identify the likely causes, rank the hypotheses and propose the smallest, most discriminating checks or fixes. Don't modify any file. Avoid lists of speculative fixes.")" ;;
  security)
    ROLE_GUIDANCE="$(t "Act as an independent security reviewer. Only inspect the scope the task is about. Identify concrete security weaknesses with their exploitation context, evidence, affected files and recommended fix. Don't modify any file. Separate confirmed issues from hypotheses.")" ;;
  executor|developer|documenter)
    if [[ "${LOOMY_FAILOVER_FROM:-}" != "codex" ]]; then
      t "Error: unsupported role '%s'. Roles that write go through Codex (loomy-delegate-codex.sh) or a native subagent." "$ROLE" >&2; echo >&2; exit 2
    fi
    case "$ROLE" in
      executor) ROLE_GUIDANCE="$(t "You are the Executor. Do exactly the bounded task below, within the given scope. Follow the repository's conventions, add or update tests for the changed behaviour, run the relevant checks, then stop. Don't refactor anything outside the scope. If the task turns out to be ambiguous, cross-cutting or risky, stop without modifying any file and explain why it must be escalated.")" ;;
      developer) ROLE_GUIDANCE="$(t "You are the Developer. Implement the feature or fix below within the given scope, following the repository's conventions, with tests. Run the relevant checks and give the exact commands and their results. Stop and report if the change becomes cross-cutting or risky.")" ;;
      *) ROLE_GUIDANCE="$(t "You are the Documenter. Only update the documentation the task points to. Be accurate: check every statement against the code. Don't modify source code.")" ;;
    esac ;;
  explorer)
    ROLE_GUIDANCE="$(t "Act as a focused technical researcher. Only study the question asked, favour reference evidence available in the environment, and give concise findings, uncertainties and the recommended action. Don't modify any file.")" ;;
  *)
    t "Error: unsupported role '%s'. Roles that write go through Codex (loomy-delegate-codex.sh) or a native subagent." "$ROLE" >&2; echo >&2
    exit 2 ;;
esac

WRITES=0; ai_role_writes "$ROLE" && WRITES=1
case "$O_SANDBOX" in write) WRITES=1 ;; read) WRITES=0 ;; esac
if (( WRITES )) && ! ai_role_writes "$ROLE"; then
  ROLE_GUIDANCE="$ROLE_GUIDANCE $(t "For this task you may create or modify the files it asks for, within its scope.")"
elif (( ! WRITES )) && ai_role_writes "$ROLE"; then
  ROLE_GUIDANCE="$ROLE_GUIDANCE $(t "For this task the sandbox is read-only: don't modify any file.")"
fi
SANDBOX="read-only"; (( WRITES )) && SANDBOX="workspace-write"
FAILOVER_JSON=""; [[ -n "${LOOMY_FAILOVER_FROM:-}" ]] && FAILOVER_JSON=",\"failover_from\":\"$LOOMY_FAILOVER_FROM\""

ROOT="$(ai_project_root)"
ai_detect_env "$ROOT"
ai_route "$ROLE" claude "$AI_PROFILE"
# Deliberately not CLAUDE_MODEL/CLAUDE_EFFORT: Claude Code exports CLAUDE_EFFORT in its own sessions.
MODEL="${O_MODEL:-${DELEGATE_CLAUDE_MODEL:-$R_MODEL}}"
LOOMY_REQUESTED_MODEL="${LOOMY_REQUESTED_MODEL:-${O_MODEL:-${DELEGATE_CLAUDE_MODEL:-}}}"
EFFORT="${O_EFFORT:-${DELEGATE_CLAUDE_EFFORT:-$R_EFFORT}}"
REQUESTED=0
[[ -n "$O_MODEL$O_EFFORT$O_SANDBOX$O_WHY${DELEGATE_CLAUDE_MODEL:-}${DELEGATE_CLAUDE_EFFORT:-}${LOOMY_REQUESTED_MODEL:-}" ]] && REQUESTED=1
OFF_ROUTING="$(ai_delegate_off_routing "$ROLE" claude "$MODEL" "$EFFORT" "$SANDBOX" "${LOOMY_FAILOVER_FROM:-}")"
WHY_JSON=",\"requested_model\":$(ai_json_str "${LOOMY_REQUESTED_MODEL:-}"),\"requested\":$([[ $REQUESTED == 1 ]] && echo true || echo false),\"off_routing\":\"$OFF_ROUTING\",\"why\":$(ai_json_str "$(ai_task_excerpt "$O_WHY")")"
MAX_TURNS="${DELEGATE_CLAUDE_MAX_TURNS:-${CLAUDE_MAX_TURNS:-8}}"
# strict by default: verified on Claude Code 2.1.296 with subscription auth (no project MCP server, no project hook).
ISOLATION="${LOOMY_CLAUDE_ISOLATION:-strict}"
case "$ISOLATION" in
  off|bare|strict) ;;
  *) t "Invalid LOOMY_CLAUDE_ISOLATION: %s (expected off, bare or strict)" "$ISOLATION" >&2; echo >&2; exit 2 ;;
esac

case "$ROLE" in reviewer|security) ROLE_GUIDANCE="$ROLE_GUIDANCE
$(ai_review_tried_rule)" ;; esac

PROMPT="$ROLE_GUIDANCE

$(t "Task handed over by the lead agent:")
$TASK

$( (( WRITES )) && t "You are a specialist. Don't take over the project. Give the lead agent a concise result: what you did or found, the files involved, the checks run and their results, the open risks. Reply in English." || t "You are a specialist. Don't take over the project. Don't modify any file in the repository. Give your result only to the lead agent. Reply in English.")"

# Structured delegations: the answer comes back as fixed fields the lead agent (and this bridge) can check.
DFORMAT="$(ai_delegation_format "$ROOT")"
[[ "$DFORMAT" == "structured" ]] && PROMPT="$PROMPT

$(ai_result_contract)"

loomy_guard_real_cli claude claude || exit $?
# Content admission before the label/receipt/scratch effects below (the pause check later stays where it was).
loomy_cli_admit || exit $?
DELEG_ID="$(ai_delegation_id)"
# A same-second handover must have a distinct lifecycle ID.
[[ -z "${LOOMY_FAILOVER_FROM:-}" ]] || DELEG_ID="$DELEG_ID-claude"
export LOOMY_EVENT_PARENT_ID="${LOOMY_PARENT_ID:-}"
export LOOMY_PARENT_ID="$DELEG_ID" LOOMY_ATTEMPT="$DELEG_ID"
export LOOMY_CLI_MANAGED=1 LOOMY_CLI_ID="$DELEG_ID"
STARTED="$(date +%s)"; START_MODEL="$MODEL"
ai_delegate_scratch_start claude || exit 1
LOOMY_CLI_SESSION_ID="$(perl -e 'printf "%08x-%04x-4%03x-8%03x-%012x",rand(2**32),rand(2**16),rand(2**12),rand(2**12),rand(2**48)')"
export LOOMY_CLI_SESSION_ID
run_claude() {
  local isolation_args=() settings='{"sandbox":{"enabled":true,"autoAllowBashIfSandboxed":true}}'
  case "$ISOLATION" in
    bare) isolation_args=(--bare) ;;
    strict)
      # Keep the user's auth store; block inherited settings/hooks and allow only Loomy's empty MCP set.
      isolation_args=(--strict-mcp-config --mcp-config '{"mcpServers":{}}' --setting-sources "")
      if (( WRITES )); then settings='{"disableAllHooks":true,"sandbox":{"enabled":true,"autoAllowBashIfSandboxed":true}}'
      else isolation_args+=(--settings '{"disableAllHooks":true}'); fi
      ;;
  esac
  if (( WRITES )); then
    # Like Codex's workspace-write sandbox: file edits accepted in the project, shell commands only inside Claude
    # Code's sandbox (filesystem limited to the project, no network); anything else is refused, never asked.
    ai_delegate_run claude "$LOOMY_CLI_BIN" -p "$PROMPT" --session-id "$LOOMY_CLI_SESSION_ID" --output-format json --max-turns "$MAX_TURNS" \
      --model "$1" --effort "$EFFORT" --permission-mode acceptEdits \
      --settings "$settings" ${isolation_args[@]+"${isolation_args[@]}"}
  else
    ai_delegate_run claude "$LOOMY_CLI_BIN" -p "$PROMPT" --session-id "$LOOMY_CLI_SESSION_ID" --output-format json --max-turns "$MAX_TURNS" \
      --model "$1" --effort "$EFFORT" \
      --disallowedTools "Edit,Write,NotebookEdit" ${isolation_args[@]+"${isolation_args[@]}"}
  fi
}
{ t "loomy-delegate-claude: role=%s model=%s effort=%s max_turns=%s profile=%s" "$ROLE" "$MODEL" "$EFFORT" "$MAX_TURNS" "$AI_PROFILE"; ai_delegate_banner_extra "$REQUESTED" "${O_WHY:-${LOOMY_REQUESTED_MODEL:-}}" "$OFF_ROUTING"; echo; } >&2

ai_delegate_memory_start claude
if [[ "$SANDBOX" == workspace-write ]] && loomy_git -C "$ROOT" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  ai_delegate_file_snapshot | ai_bridge_stream write "$TMP" before-files
  SNAPSHOT_READY=1
fi
loomy_cli_check claude "$ROLE" "$MODEL" || exit $?
loomy_cli_link "$ROOT" claude "$LOOMY_CLI_SESSION_ID"
run_claude "$MODEL"
PARSE_STATUS=0
ai_bridge_stream parse claude "$TMP" "$STATUS" || PARSE_STATUS=$?
ai_delegate_stream_facts || { TRANSPORT_FAILED=1; PARSE_STATUS=1; }
# The provider's own diagnostics reach the terminal only through the controls filter. A success relays them
# in full (checked, chunked); a failure shows the bounded 64 KiB error window, never an arbitrary-size stderr.
if [[ $STATUS -ne 0 || "$AI_ERROR_FAILED" == 1 ]]; then ai_delegate_diag_text "$AI_ERROR_TEXT"
else ai_bridge_stream read "$TMP" stderr sanitize >&2 || true; fi
ERROR_CLASS=other
# Internal transport/parser failures never poison provider state or pay for a retry.
if (( TRANSPORT_FAILED != 0 )); then
  (( STATUS != 0 )) || STATUS=1; AI_ERROR_FAILED=1
  t "Execution scratch write failed; complete output unavailable." >&2; echo >&2
elif (( PARSE_STATUS != 0 )); then
  (( STATUS != 0 )) || STATUS=1; AI_ERROR_FAILED=1
  t "Provider output could not be parsed; complete output unavailable." >&2; echo >&2
elif [[ "$AI_ERROR_FAILED" == 1 ]]; then
  (( STATUS != 0 )) || STATUS=1
  if printf '%s' "$AI_ERROR_TEXT" | ai_credits_error_stdin; then ERROR_CLASS=credits
  else ERROR_CLASS="$(printf '%s' "$AI_ERROR_TEXT" | ai_model_error_class_stdin)"; fi
fi
DURATION=$(( $(date +%s) - STARTED ))
T_IN="${T_IN:-0}"; T_CACHED="${T_CACHED:-0}"; T_CWRITE="${T_CWRITE:-0}"; T_OUT="${T_OUT:-0}"
COST="${COST:-0}"; COST_SRC=reported
# Retain the existing list-price estimate for a CLI with unknown model pricing.
if [[ "${COST_UNKNOWN:-0}" == 1 ]]; then
  T_W5="${T_W5:-0}"; PRICE="$(ai_price "$MODEL")"
  if [[ -n "$PRICE" ]]; then
    COST="$(awk -v p="$PRICE" -v a="$T_IN" -v w="$T_CWRITE" -v f="$T_W5" -v r="$T_CACHED" -v o="$T_OUT" 'BEGIN { split(p, q, " "); printf "%.6f", (a * q[1] + f * q[1] * 1.25 + (w - f) * q[1] * 2 + r * q[3] + o * q[2]) / 1000000 }')"
    COST_SRC=estimate
  fi
fi
case "$ERROR_CLASS" in
  credits) ai_delegate_provider_guard claude credits ;;
  saturated) ai_provider_refusal claude "$AI_ERROR_TEXT"; ai_delegate_provider_guard claude saturated ;;
  model) ai_model_mark "$MODEL" ko; ai_delegate_provider_guard claude model ;;
esac
RESULT=ok; [[ $STATUS -eq 0 ]] || RESULT=error
FORMAT_JSON=""
if [[ "$DFORMAT" == structured && "$RESULT" == ok ]]; then
  FORMAT_JSON="$(ai_bridge_stream read "$TMP" result | ai_result_json_stdin "$ROLE")"
fi
ai_delegate_changed_files
t "loomy-delegate-claude: %ss · input tokens %s (%s cached), output %s · cost \$%s" "$DURATION" "$(( T_IN + T_CACHED + T_CWRITE ))" "$T_CACHED" "$T_OUT" "$(awk -v c="$COST" 'BEGIN { printf "%.4f", c }')" >&2; echo >&2
(( PARSE_STATUS == 0 )) || ai_bridge_stream write "$TMP" result </dev/null
TRAILER=""
if (( WRITES )) && [[ "$SNAPSHOT_READY" == 1 ]]; then
  ai_delegate_changed_trailer "loomy-delegate-claude: the working tree changed — review with 'git diff' before accepting:" || exit 1
fi
# Preserve raw Claude envelopes and the existing text-only handover result; a failure keeps the base
# behaviour of printing the (bounded) JSON envelope on stdout. Checked delivery and cleanup precede every
# terminal success record; the changed-file list follows the answer on stderr as before.
if [[ "$RESULT" != ok ]]; then ai_delegate_deliver events envelope error 0 "$TRAILER" || exit 1
elif [[ "${LOOMY_FAILOVER_FROM:-}" == codex ]]; then ai_delegate_deliver result raw ok 0 "$TRAILER" || exit 1
else ai_delegate_deliver events trim-final-lfs ok 0 "$TRAILER" || exit 1; fi
if (( WRITES )) && [[ "$SNAPSHOT_READY" == 1 && "$CHANGED" == 0 ]]; then t "loomy-delegate-claude: no file modified." >&2; echo >&2; fi
loomy_cli_end "$ROOT" "\"type\":\"delegation\",\"id\":\"$DELEG_ID\",\"bridge\":\"claude\",\"role\":\"$ROLE\",\"family\":\"claude\",\"model\":\"$MODEL\",\"effort\":\"$EFFORT\",\"profile\":\"$AI_PROFILE\",\"sandbox\":\"$SANDBOX\",\"status\":\"$RESULT\",\"duration_s\":$DURATION,\"tokens_in\":$(( T_IN + T_CACHED + T_CWRITE )),\"tokens_cached\":$T_CACHED,\"tokens_out\":$T_OUT,\"cost_usd\":$COST,\"cost_source\":\"$COST_SRC\",\"files_changed\":$CHANGED$FAILOVER_JSON$FORMAT_JSON$WHY_JSON,\"task\":$(ai_json_str "$(ai_task_excerpt "$TASK")")"
FINAL_WRITTEN=1; delegate_release
exit "$STATUS"
