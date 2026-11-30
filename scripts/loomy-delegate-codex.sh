#!/usr/bin/env bash
# shellcheck disable=SC2034  # START_MODEL/FINAL_WRITTEN are read by the shared lifecycle.
# Hands a role to the Codex CLI (codex exec). Bash 3.2 compatible.
# Used by a Claude Code lead agent in hybrid mode, or by a Codex lead agent to run a role on its routed model.
#   Roles that write (executor, developer, documenter): workspace-write sandbox, changes land in the working tree.
#   Read-only roles (reviewer, explorer, debugger, architect, security): read-only sandbox, findings only.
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
ai_delegate_bridge_opts codex "$@" || exit 2

if [[ "$ROLE" == "-h" || "$ROLE" == "--help" || -z "$ROLE" || -z "$TASK" ]]; then
  t "Usage: %s <executor|developer|documenter|reviewer|explorer|debugger|architect|security> [options] \"task\"" "$0" >&2; echo >&2
  t "Options: --model <id>, --effort <low|medium|high|xhigh|max>, --write | --read-only (override the role's sandbox), --why \"reason\"; they win over the environment variables." >&2; echo >&2
  t '--task-label "..." (explicit-lead)' >&2; echo >&2
  t "Possible overrides: DELEGATE_CODEX_MODEL, DELEGATE_CODEX_EFFORT, AI_ROUTE_PROFILE (econome|equilibre|qualite)" >&2; echo >&2
  exit 2
fi

case "$ROLE" in
  review) ROLE="reviewer" ;; research) ROLE="explorer" ;; debug) ROLE="debugger" ;;
  architecture) ROLE="architect" ;; exec|implement) ROLE="executor" ;;
esac

case "$ROLE" in
  executor)
    GUIDANCE="$(t "You are the Executor. Do exactly the bounded task below, within the given scope. Follow the repository's conventions, add or update tests for the changed behaviour, run the relevant checks, then stop. Don't refactor anything outside the scope. If the task turns out to be ambiguous, cross-cutting or risky, stop without modifying any file and explain why it must be escalated.")" ;;
  developer)
    GUIDANCE="$(t "You are the Developer. Implement the feature or fix below within the given scope, following the repository's conventions, with tests. Run the relevant checks and give the exact commands and their results. Stop and report if the change becomes cross-cutting or risky.")" ;;
  documenter)
    GUIDANCE="$(t "You are the Documenter. Only update the documentation the task points to. Be accurate: check every statement against the code. Don't modify source code.")" ;;
  reviewer)
    GUIDANCE="$(t "You are an independent Reviewer. Review the diff or files given in the task. Only report concrete defects: regressions, missed edge cases, security issues, missing tests, needless complexity, each with severity, file reference and evidence. Don't modify any file. \"No findings\" is a valid answer.")" ;;
  explorer)
    GUIDANCE="$(t "You are the Explorer. Only answer the question asked, with short facts and path:line references. Don't propose rewrites. Don't modify any file.")" ;;
  debugger)
    GUIDANCE="$(t "You are the Debugger. Examine the evidence, rank the cause hypotheses, and propose the smallest, most discriminating checks or fixes. Don't modify any file.")" ;;
  architect)
    GUIDANCE="$(t "You are the Architect. Critique the design against the task and the repository's constraints: trade-offs, coupling, simpler alternatives. Don't modify any file.")" ;;
  security)
    GUIDANCE="$(t "You are the Security reviewer. Only inspect the given scope. Report concrete weaknesses with their exploitability, evidence and fix, separating confirmed issues from hypotheses. Don't modify any file.")" ;;
  *) t "Error: unsupported role '%s'." "$ROLE" >&2; echo >&2; exit 2 ;;
esac

FAILOVER_JSON=""; [[ -n "${LOOMY_FAILOVER_FROM:-}" ]] && FAILOVER_JSON=",\"failover_from\":\"$LOOMY_FAILOVER_FROM\""

CODEX="$(ai_codex_bin)" || { t "Error: Codex CLI not found (PATH, Codex.app or ChatGPT.app). Run loomy doctor." >&2; echo >&2; exit 127; }

ROOT="$(ai_project_root)"
ai_detect_env "$ROOT"
ai_route "$ROLE" codex "$AI_PROFILE"
MODEL="${O_MODEL:-${DELEGATE_CODEX_MODEL:-$R_MODEL}}"
LOOMY_REQUESTED_MODEL="${LOOMY_REQUESTED_MODEL:-${O_MODEL:-${DELEGATE_CODEX_MODEL:-}}}"
EFFORT="${O_EFFORT:-${DELEGATE_CODEX_EFFORT:-$R_EFFORT}}"

SANDBOX="read-only"
if ai_role_writes "$ROLE"; then SANDBOX="workspace-write"; fi
case "$O_SANDBOX" in write) SANDBOX="workspace-write" ;; read) SANDBOX="read-only" ;; esac
REQUESTED=0
[[ -n "$O_MODEL$O_EFFORT$O_SANDBOX$O_WHY${DELEGATE_CODEX_MODEL:-}${DELEGATE_CODEX_EFFORT:-}${LOOMY_REQUESTED_MODEL:-}" ]] && REQUESTED=1
OFF_ROUTING="$(ai_delegate_off_routing "$ROLE" codex "$MODEL" "$EFFORT" "$SANDBOX" "${LOOMY_FAILOVER_FROM:-}")"
WHY_JSON=",\"requested_model\":$(ai_json_str "${LOOMY_REQUESTED_MODEL:-}"),\"requested\":$([[ $REQUESTED == 1 ]] && echo true || echo false),\"off_routing\":\"$OFF_ROUTING\",\"why\":$(ai_json_str "$(ai_task_excerpt "$O_WHY")")"
# The sandbox asked for differs from the role's default: the prompt must not contradict it.
if [[ "$SANDBOX" == "workspace-write" ]] && ! ai_role_writes "$ROLE"; then
  GUIDANCE="$GUIDANCE $(t "For this task you may create or modify the files it asks for, within its scope.")"
elif [[ "$SANDBOX" == "read-only" ]] && ai_role_writes "$ROLE"; then
  GUIDANCE="$GUIDANCE $(t "For this task the sandbox is read-only: don't modify any file.")"
fi

case "$ROLE" in reviewer|security) GUIDANCE="$GUIDANCE
$(ai_review_tried_rule)" ;; esac

PROMPT="$GUIDANCE

$(t "Task handed over by the lead agent:")
$TASK

$(t "You are a specialist. Don't take over the project. Give the lead agent a concise result: what you did or found, the files involved, the checks run and their results, the open risks. Reply in English.")"

# Structured delegations: the answer comes back as fixed fields the lead agent (and this bridge) can check.
DFORMAT="$(ai_delegation_format "$ROOT")"
[[ "$DFORMAT" == "structured" ]] && PROMPT="$PROMPT

$(ai_result_contract)"

loomy_guard_real_cli codex "$CODEX" || exit $?
# Content admission before the label/receipt/scratch effects below (the pause check later stays where it was).
loomy_cli_admit || exit $?
DELEG_ID="$(ai_delegation_id)"
# A same-second handover must have a distinct lifecycle ID.
[[ -z "${LOOMY_FAILOVER_FROM:-}" ]] || DELEG_ID="$DELEG_ID-codex"
export LOOMY_EVENT_PARENT_ID="${LOOMY_PARENT_ID:-}"
export LOOMY_PARENT_ID="$DELEG_ID" LOOMY_ATTEMPT="$DELEG_ID"
export LOOMY_CLI_MANAGED=1 LOOMY_CLI_ID="$DELEG_ID"
STARTED="$(date +%s)"; START_MODEL="$MODEL"
ai_delegate_scratch_start codex || exit 1

{ t "loomy-delegate-codex: role=%s model=%s effort=%s sandbox=%s profile=%s" "$ROLE" "$MODEL" "$EFFORT" "$SANDBOX" "$AI_PROFILE"; ai_delegate_banner_extra "$REQUESTED" "${O_WHY:-${LOOMY_REQUESTED_MODEL:-}}" "$OFF_ROUTING"; echo; } >&2

ai_delegate_memory_start codex
if [[ "$SANDBOX" == workspace-write ]] && loomy_git -C "$ROOT" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  ai_delegate_file_snapshot | ai_bridge_stream write "$TMP" before-files
  SNAPSHOT_READY=1
fi
loomy_cli_check codex "$ROLE" "$MODEL" || exit $?
run_codex() {
  ai_delegate_run codex "$LOOMY_CLI_BIN" exec -m "$1" -c "model_reasoning_effort=$EFFORT" -s "$SANDBOX" -C "$ROOT" \
    --skip-git-repo-check --ephemeral --json -o "$TMP/last" "$PROMPT"
}
# Preserve the existing provider-file protocol inside the owned scratch only.
ai_bridge_stream write "$TMP" last </dev/null
unset LOOMY_BRIDGE_LINK_FILE
if ai_journal_enabled "$ROOT" && ai_journal_prepare "$ROOT"; then
  LOOMY_BRIDGE_LINK_FILE="$(ai_journal_file "$ROOT")"; export LOOMY_BRIDGE_LINK_FILE
fi
run_codex "$MODEL"
PARSE_STATUS=0
ai_bridge_stream parse codex "$TMP" "$STATUS" || PARSE_STATUS=$?
ai_delegate_stream_facts || { TRANSPORT_FAILED=1; PARSE_STATUS=1; }
ERROR_CLASS=other
# Storage/framing failures are never provider refusals and never trigger a paid retry.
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
T_IN="${T_IN:-0}"; T_CACHED="${T_CACHED:-0}"; T_OUT="${T_OUT:-0}"
COST="$(ai_cost_estimate "$MODEL" "$(( T_IN - T_CACHED ))" "$T_CACHED" "$T_OUT")"
case "$ERROR_CLASS" in
  credits) ai_delegate_provider_guard codex credits ;;
  saturated) ai_provider_refusal codex "$AI_ERROR_TEXT"; ai_delegate_provider_guard codex saturated ;;
  model) ai_model_mark "$MODEL" ko; ai_delegate_provider_guard codex model ;;
esac
# A failed run reports no file count (as before): only a finished run is compared with the snapshot.
CHANGED=0
if [[ $STATUS -eq 0 ]]; then ai_delegate_changed_files; fi
RESULT="ok"; [[ $STATUS -eq 0 ]] || RESULT="error"
FORMAT_JSON=""
if [[ "$DFORMAT" == structured && "$RESULT" == ok ]]; then
  FORMAT_JSON="$(ai_bridge_stream read "$TMP" result | ai_result_json_stdin "$ROLE")"
fi
if [[ $STATUS -ne 0 ]]; then
  t "loomy-delegate-codex: codex exec failed (code %s). Last log lines:" "$STATUS" >&2; echo >&2
  # The parser keeps a separate 64 KiB diagnostic window, including stderr.
  # `tail -20` could allocate an arbitrary single-line provider frame.
  ai_delegate_diag_text "$AI_ERROR_TEXT"
  (( PARSE_STATUS == 0 )) || ai_bridge_stream write "$TMP" result </dev/null
fi
TRAILER=""
if [[ "$SANDBOX" == workspace-write && "$SNAPSHOT_READY" == 1 && $STATUS -eq 0 ]]; then
  ai_delegate_changed_trailer "loomy-delegate-codex: the working tree changed — review with 'git diff' before accepting:" || exit 1
fi
# No success receipt or terminal event exists until delivery and cleanup pass. As before, the answer
# comes first; then the changed-file list and the cost line on stderr (a failure prints neither).
if [[ "$RESULT" == ok ]]; then ai_delegate_deliver result raw ok 0 "$TRAILER" || exit 1
else ai_delegate_deliver none raw error || exit 1; fi
if [[ "$RESULT" == ok ]]; then
  if [[ "$SANDBOX" == workspace-write && "$SNAPSHOT_READY" == 1 && "$CHANGED" == 0 ]]; then
    t "loomy-delegate-codex: no file modified." >&2; echo >&2
  fi
  t "loomy-delegate-codex: %ss · input tokens %s (%s cached), output %s · estimated cost \$%s" "$DURATION" "$T_IN" "$T_CACHED" "$T_OUT" "${COST:-?}" >&2; echo >&2
fi
loomy_cli_end "$ROOT" "\"type\":\"delegation\",\"id\":\"$DELEG_ID\",\"bridge\":\"codex\",\"role\":\"$ROLE\",\"family\":\"codex\",\"model\":\"$MODEL\",\"effort\":\"$EFFORT\",\"profile\":\"$AI_PROFILE\",\"sandbox\":\"$SANDBOX\",\"status\":\"$RESULT\",\"duration_s\":$DURATION,\"tokens_in\":$T_IN,\"tokens_cached\":$T_CACHED,\"tokens_out\":$T_OUT,\"cost_usd\":${COST:-0},\"cost_source\":\"estimate\",\"files_changed\":$CHANGED$FAILOVER_JSON$FORMAT_JSON$WHY_JSON,\"task\":$(ai_json_str "$(ai_task_excerpt "$TASK")")"
FINAL_WRITTEN=1; delegate_release
exit "$STATUS"
