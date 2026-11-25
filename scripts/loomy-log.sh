#!/usr/bin/env bash
# Loomy project log, readable. Bash 3.2 compatible.
#   loomy-log.sh [-n N]        the last N events (20 by default), in local time
#   loomy-log.sh -f            then follows the log continuously
#   loomy-log.sh --raw         structural JSON lines, including legacy events
#   loomy-log.sh --raw --legacy-excerpts   bounded excerpts with project or human consent
#   loomy-log.sh --since YYYY-MM-DD   from that date (monthly archives included)
#   loomy-log.sh --csv         costs as CSV (delegations and Claude Code work, without the task text)
#   loomy-log.sh --root <dir>  works on another project folder
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/ui.sh
source "$SCRIPT_DIR/lib/ui.sh"
# shellcheck source=lib/models.sh
source "$SCRIPT_DIR/lib/models.sh"
# shellcheck source=lib/journal.sh
source "$SCRIPT_DIR/lib/journal.sh"
# shellcheck source=lib/phases.sh
source "$SCRIPT_DIR/lib/phases.sh"
# shellcheck source=lib/usage.sh
source "$SCRIPT_DIR/lib/usage.sh"

ROOT=""; N=20; FOLLOW=0; RAW=0; SINCE=""; CSV=0; LEGACY=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --root) ROOT="${2:-}"; shift ;;
    -n) N="${2:-20}"; shift ;;
    -f|--follow) FOLLOW=1 ;;
    --raw) RAW=1 ;;
    --legacy-excerpts) LEGACY=1 ;;
    --since) SINCE="${2:-}"; shift ;;
    --csv) CSV=1 ;;
    -h|--help) sed -n '2,9p' "$0" | sed 's/^# \{0,1\}//; s/loomy-log.sh/loomy log/' | i18n_lines; exit 0 ;;
    *) t "Unknown argument: %s" "$1" >&2; echo >&2; exit 2 ;;
  esac
  shift
done
[[ "$N" =~ ^[0-9]+$ ]] || { t "-n: a number" >&2; echo >&2; exit 2; }
[[ -z "$SINCE" || "$SINCE" =~ ^[0-9]{4}-[0-9]{2}(-[0-9]{2})?$ ]] || { t "--since: a YYYY-MM-DD date" >&2; echo >&2; exit 2; }
if (( LEGACY && (! RAW || CSV) )); then
  t "--legacy-excerpts requires --raw without --csv." >&2; echo >&2; exit 2
fi
ROOT="$(cd "${ROOT:-$(ai_project_root)}" && pwd)"
FILE="$(ai_journal_file "$ROOT")"
[[ -f "$FILE" ]] || { t "No log in this project (%s)." "${FILE/#$HOME/~}" >&2; echo >&2; exit 1; }

# Selected events: the whole history (archives included) from --since; the last N without --since.
# The canonical encoder (strict event schema) does not keep "ts" first: select by the field, not by the line start.
since_filter() { awk -v s="$SINCE" 'match($0, /"ts":"[0-9TZ:.+-]*"/) { if (substr($0, RSTART + 6, length(s)) >= s) print }'; }
events() {
  if [[ -n "$SINCE" ]]; then ai_journal_all "$ROOT" | ai_journal_canonical | since_filter
  else ai_journal_all "$ROOT" | ai_journal_canonical | tail -n "$N"; fi
}

if (( CSV )); then
  tv LOOMY_EXPORT_UNAVAILABLE "Read-only policy unavailable: missing or invalid project identity."
  tv LOOMY_EXPORT_READ_FAILED "Export failed: journal could not be read safely."
  tv LOOMY_CONTENT_UI_UNSAFE_DIRECTORY "unsafe directory: %s (group/world writable)"
  tv LOOMY_CONTENT_UI_UNSAFE_DIRECTORY_HINT "Fix: chmod g-w,o-w %s (it must belong to you and not be group or world writable)"
  tv LOOMY_EXPORT_INPUT_TOO_LARGE "Display refused: input exceeds 1 MiB."
  export LOOMY_CONTENT_UI_UNSAFE_DIRECTORY LOOMY_CONTENT_UI_UNSAFE_DIRECTORY_HINT LOOMY_EXPORT_INPUT_TOO_LARGE
  export LOOMY_EXPORT_UNAVAILABLE LOOMY_EXPORT_READ_FAILED
  perl "$SCRIPT_DIR/lib/content-export.pl" check "$ROOT" structural
  # Project before canonical accounting; unknown nested data never reaches its readers.
  if [[ -n "$SINCE" ]]; then
    perl "$SCRIPT_DIR/lib/content-export.pl" history "$ROOT" | ai_journal_canonical | since_filter
  else
    perl "$SCRIPT_DIR/lib/content-export.pl" history "$ROOT" | ai_journal_canonical
  fi | perl "$SCRIPT_DIR/lib/content-export.pl" csv "$ROOT"
  exit 0
fi

if (( RAW )); then
  tv LOOMY_EXPORT_UNAVAILABLE "Read-only policy unavailable: missing or invalid project identity."
  tv LOOMY_EXPORT_REFUSED "Export refused: legacy excerpts require an existing grant for this project or direct human confirmation."
  tv LOOMY_EXPORT_READ_FAILED "Export failed: journal could not be read safely."
  tv LOOMY_EXPORT_LEGACY_LIMITS "Legacy export: task (200), excerpt (60), why (200), nickname (40), relative cwd (256); no grant is saved."
  tv LOOMY_EXPORT_CONFIRM "Allow bounded legacy excerpts for this export only? [y/N]"
  export LOOMY_EXPORT_UNAVAILABLE LOOMY_EXPORT_REFUSED LOOMY_EXPORT_READ_FAILED LOOMY_EXPORT_LEGACY_LIMITS LOOMY_EXPORT_CONFIRM
  tv LOOMY_CONTENT_UI_UNSAFE_DIRECTORY "unsafe directory: %s (group/world writable)"
  tv LOOMY_CONTENT_UI_UNSAFE_DIRECTORY_HINT "Fix: chmod g-w,o-w %s (it must belong to you and not be group or world writable)"
  tv LOOMY_EXPORT_INPUT_TOO_LARGE "Display refused: input exceeds 1 MiB."
  export LOOMY_CONTENT_UI_UNSAFE_DIRECTORY LOOMY_CONTENT_UI_UNSAFE_DIRECTORY_HINT LOOMY_EXPORT_INPUT_TOO_LARGE
  mode=structural; (( ! LEGACY )) || mode="legacy-excerpts"
  exec perl "$SCRIPT_DIR/lib/content-export.pl" raw "$ROOT" "$mode" "$N" "$SINCE" "$FOLLOW"
fi

# Local UTC offset in minutes (the log is in UTC; macOS awk has neither mktime nor strftime).
z="$(date +%z)"; sign=1; [[ "${z:0:1}" == "-" ]] && sign=-1
OFFSET=$(( sign * (10#${z:1:2} * 60 + 10#${z:3:2}) ))
PHASEMAP=""; i=0
for p in $LOOMY_PHASES "done"; do i=$(( i + 1 )); PHASEMAP="$PHASEMAP$p=$i:$(loomy_phase_label "$p")|"; done

# mawk (the default awk on Debian/Ubuntu) reads a pipe in blocks: a followed log would stay silent until it fills.
LOG_AWK=(awk)
if (( FOLLOW )) && awk -W version </dev/null 2>/dev/null | grep -q '^mawk'; then LOG_AWK=(awk -W interactive); fi

pretty() {
  # Subscription: tokens for each piece of work; API: its cost.
  local pc=0 px=0; loomy_on_plan claude && pc=1; loomy_on_plan codex && px=1
  ai_display_context_events "$ROOT" pretty | "${LOG_AWK[@]}" -v pc="$pc" -v px="$px" -v off="$OFFSET" -v pm="$PHASEMAP" -v R="$C_RAIL" -v Z="$C_RESET" -v D="$C_DIM" -v B="$C_BOLD" \
      -v G="$C_GREEN" -v Y="$C_YELLOW" -v E="$C_RED" -v P="$C_BRAND" \
      -v T_START="$(t "starts")" -v T_IN="$(t "in ")" -v T_FAIL="$(t "failed after ")" -v T_DONE="$(t "Bootstrap done")" \
      -v T_PHASE="$(t "Phase")" -v T_REPLIES="$(t "reply(ies)")" -v T_SUB="$(t "sub-agent")" \
      -v T_REVIEW="$(t "review without TRIED")" \
      -v T_OPEN="$(t "Session opened")" -v T_CLOSED="$(t "Session closed")" "$AI_DISPLAY_FIELD_AWK"'
    BEGIN { n = split(pm, a, "|"); for (i = 1; i <= n; i++) if (a[i] != "") { split(a[i], kv, "="); split(kv[2], il, ":"); idx[kv[1]] = il[1]; lab[kv[1]] = il[2] } }
    function field(k,   v) { if (match($0, "\"" k "\":\"([^\"\\\\]|\\\\.)*\"")) { v = substr($0, RSTART, RLENGTH); sub("^\"" k "\":\"", "", v); sub("\"$", "", v); gsub(/\\"/, "\"", v); return v } return "" }
    function num(k,   v) { if (match($0, "\"" k "\":[0-9.]+")) { v = substr($0, RSTART, RLENGTH); sub("^\"" k "\":", "", v); return v + 0 } return 0 }
    function hm(ts,   h, m, t) { h = substr(ts, 12, 2) + 0; m = substr(ts, 15, 2) + 0; t = (h * 60 + m + off + 1440) % 1440; return sprintf("%02d:%02d", int(t / 60), t % 60) }
    function dur(s) { s = int(s + 0.5); return s < 60 ? s " s" : int(s / 60) " min " sprintf("%02d", s % 60) " s" }
    function cut(s, w) { return length(s) > w ? substr(s, 1, w - 1) "…" : s }
    function tool(t) { return t == "codex" ? "Codex" : "Claude Code" }
    function tk(n) { return n >= 1e6 ? sprintf("%.1fM", n / 1e6) : (n >= 1e3 ? sprintf("%.1fk", n / 1e3) : sprintf("%d", n)) }
    function val() { return ((field("family") == "codex" ? px : pc) + 0) ? sprintf("%7s tk", tk(num("tokens_in") + num("tokens_out"))) : sprintf("%10s", sprintf("$%.4f", num("cost_usd"))) }
    {
      t = D hm(field("ts")) Z; ty = field("type"); if (ty == "agent_alias") next
      if (ty == "delegation_start" || ty == "delegation") {
        identity = field("session") "|" (field("turn_id") != "" ? field("turn_id") : field("id")) "|" ty
        if ((field("bridge") == "subagent" || field("bridge") == "claude-native") && seen[identity]++) next
      }
      if (ty == "delegation_start") printf "%s  %s◐%s %-10s %s%-16s%s %s%s%s  %s%s%s\n", t, Y, Z, field("role"), D, field("model"), Z, D, T_START, Z, D, (display_task() != "" ? display_task() : cut(field("task"), 48)), Z
      else if (ty == "delegation") {
        ok = field("status") == "ok"; oc = field("outcome")
        mk = ok ? G "✓" Z : E "✗" Z; if (ok && oc == "partial") mk = Y "◐" Z; if (ok && oc == "blocked") mk = Y "■" Z
        printf "%s  %s %-10s %s%-16s%s %s%s%s  %s%s%s  %s%s%s%s\n", t, mk, field("role"), D, field("model"), Z, (ok ? "" : E), (ok ? T_IN : T_FAIL) dur(num("duration_s")), Z, D, val(), Z, D, (field("failover_from") != "" ? "⇄ " : "") (display_task() != "" ? display_task() : cut(field("task"), 36)), Z, (field("review") == "incomplete" ? " · " Y T_REVIEW Z : "")
      }
      else if (ty == "phase") { ph = field("phase"); if (ph == "done") printf "%s  %s✦ %s%s\n", t, G B, T_DONE, Z; else printf "%s  %s▲ %s %s/10 · %s%s\n", t, P, T_PHASE, idx[ph], lab[ph], Z }
      else if (ty == "usage") {
        if (field("scope") == "lead") printf "%s  %s◆%s %-10s %s%-16s%s %s%d %s%s  %s%s%s\n", t, P, Z, "lead", D, field("model"), Z, D, num("messages"), T_REPLIES, Z, D, val(), Z
        else printf "%s  %s◇%s %-10s %s%-16s%s %s%s%s  %s%s%s\n", t, P, Z, cut(field("agent"), 10), D, field("model"), Z, D, T_SUB, Z, D, val(), Z
      }
      else if (ty == "session") printf "%s  %s %s\n", t, (field("event") == "start" ? G "●" Z " " T_OPEN : D "○ " T_CLOSED Z), D "(" tool(field("tool")) ")" Z
      else printf "%s  %s· %s%s\n", t, D, ty, Z
      fflush()
    }'
}

if (( FOLLOW )); then tail -n "$N" -f "$FILE" | pretty; else events | pretty; fi
