#!/usr/bin/env bash
# shellcheck disable=SC2034  # library sourced by loomy-feedback.sh
# Maintainer triage of the testers' feedback (loomy feedback triage): the open feedback issues not triaged yet are
# grouped by cause, given a priority, labels and a proposed reply by a fast model (GPT-6-Luna through Codex, or Claude
# Haiku; LOOMY_TRIAGE_AI=none: no model, one group per issue), written to a Markdown report, then reviewed one by
# one: nothing is posted to GitHub without the maintainer's approval. Bash 3.2.

# All incidental text is bounded RAM, transported through pipes. Only the requested final Markdown report is
# retained. A capture above 1 MiB is unavailable, never a truncated set of suggestions.
_fb_capture() { perl "${BASH_SOURCE[0]%/*}/ui-stream.pl" collect 1048576; }

# _fb_codex_answer: the existing exec --json completed-agent-message frame, not provider prose or diagnostics.
# Input has already passed _fb_capture; parsing and the retained last answer are separately bounded by that cap.
_fb_codex_answer() {
  perl -MJSON::PP -e '
    binmode STDOUT,":encoding(UTF-8)";
    local $/; my $raw=<STDIN>; my ($answer,$complete);
    for my $line (split /\n/,$raw//"") {
      next unless length $line;
      my $event=eval {decode_json($line)}; exit 1 unless ref($event) eq "HASH";
      exit 1 if ($event->{type}//"") eq "turn.failed";
      $complete=1 if ($event->{type}//"") eq "turn.completed";
      my $item=$event->{item};
      $answer=$item->{text} if ($event->{type}//"") eq "item.completed" && ref($item) eq "HASH"
        && ($item->{type}//"") eq "agent_message" && defined($item->{text}) && !ref($item->{text});
    }
    exit 1 unless $complete && defined($answer) && length($answer);
    print $answer or exit 91;
  '
}

# _fb_ai: stdin prompt -> stdout proposal; no model can act (read-only Codex, Claude without tools).
# Replaying the bounded prompt for the existing fallback stays in memory. No proposal/output path is passed to a CLI.
_fb_ai() {
  local codex claude prompt answer raw rc=0
  case "${LOOMY_TRIAGE_AI:-auto}" in none) return 1 ;; esac
  prompt="$(_fb_capture)" || return $?
  codex="$(ai_codex_bin 2>/dev/null || true)"
  if [[ -n "$codex" && "${LOOMY_TRIAGE_AI:-auto}" != claude ]]; then
    _loomy_launch_load
    raw="$(builtin printf '%s' "$prompt" | loomy_cli_run codex triage "${AI_MODEL_CODEX_FAST:-gpt-6-luna}" -- exec -m "${AI_MODEL_CODEX_FAST:-gpt-6-luna}" -c model_reasoning_effort=medium -s read-only \
      --skip-git-repo-check --ephemeral --json - 2>/dev/null | _fb_capture)" || rc=$?
    if (( rc == 0 )); then
      answer="$(builtin printf '%s' "$raw" | _fb_codex_answer)" || rc=$?
      if (( rc == 0 )); then builtin printf '%s' "$answer"; return 0; fi
    fi
    case "$rc" in 90|91|92) return "$rc" ;; esac
  fi
  claude="$(command -v claude 2>/dev/null || true)"
  if [[ -n "$claude" ]]; then
    _loomy_launch_load
    # No tool at all (the issues are untrusted text): it can only write the proposal.
    rc=0
    answer="$(builtin printf '%s' "$prompt" | loomy_cli_run claude triage "${AI_MODEL_CLAUDE_FAST:-claude-haiku-5-5}" -- -p --model "${AI_MODEL_CLAUDE_FAST:-claude-haiku-5-5}" --tools "" --strict-mcp-config 2>/dev/null | _fb_capture)" || rc=$?
    if (( rc == 0 )) && [[ -n "$answer" ]]; then builtin printf '%s' "$answer"; return 0; fi
    case "$rc" in 90|91|92) return "$rc" ;; esac
  fi
  return 1
}

# _fb_rows <group-priority|group|priority>: bounded in-memory sorting; external sort may spill issue text to disk.
_fb_rows() {
  perl -e '
    my $order=shift; local $/; my $text=<STDIN>//""; my @rows;
    while ($text =~ /^([0-9]+\|[^\n]*)/mg) {
      push @rows,[split /\|/,$1,5]; exit 90 if @rows>100;
    }
    @rows=sort { $order eq "priority" ? (($a->[2]//"") cmp ($b->[2]//""))
      : (($a->[1]//"") cmp ($b->[1]//"") || ($order eq "group-priority" ? (($a->[2]//"") cmp ($b->[2]//"")) : 0)) } @rows;
    print join("|",@$_),"\n" for @rows;
  ' "$1"
}

fb_triage() {
  local issues proposal n title grp pri labels reply report report_dir i=0 total ans rc=0
  # number <TAB> title <TAB> feedback text (the part the tester wrote, without the attached context), one line each.
  issues="$(gh issue list -R "$REPO" --state open --search "Feedback in:title -label:triaged" --limit 100 --json number,title,body \
    --jq '.[] | "\(.number)\t\(.title)\t\(.body | split("\n## ")[0] | gsub("[\t\r\n]+"; " ") | .[0:600])"' 2>/dev/null | _fb_capture)" || rc=$?
  if (( rc )); then
    case "$rc" in
      90) ui_warn "$(t "Feedback triage unavailable: issues exceed the 1 MiB memory limit.")" "" ;;
      *) ui_warn "$(t "Feedback triage unavailable: issues could not be read.")" "" ;;
    esac
    return 1
  fi
  total="$(builtin printf '%s' "$issues" | grep -c . || true)"
  # The requested GitHub response is a maximum of 100 issues. Reject a malformed larger response before it can
  # multiply into neutral replies or an oversized review; the source capture remains at most 1 MiB.
  if (( ${total:-0} > 100 )); then
    ui_warn "$(t "Feedback triage unavailable: issues could not be read.")" ""; return 1
  fi
  ui_section "$(t "FEEDBACK TRIAGE")" "$REPO · $(t "%s open, not triaged" "${total:-0}")"
  if [[ "${total:-0}" == 0 ]]; then ui_ok "$(t "Nothing to triage")" ""; return 0; fi

  # Proposal: the model groups by cause and drafts; without a model, one group per issue and a neutral reply.
  ui_info "$(t "grouping by cause and drafting replies (fast model)…")"
  if [[ "${LOOMY_TRIAGE_AI:-auto}" == none ]]; then rc=1
  else proposal="$( {
    echo "GOAL: Triage user feedback issues of Loomy, a CLI that sets up and orchestrates AI coding agents (Claude Code, Codex)."
    echo "OUTPUT: one line per issue, same order, nothing else: number|group|priority|labels|reply"
    echo "- group: a short name of the underlying cause (2 to 5 words); issues with the same cause share the same group name."
    echo "- priority: P1 (blocks work, data or security), P2 (annoying, workaround exists), P3 (idea, polish)."
    echo "- labels: comma separated among bug, enhancement, documentation, question."
    echo "- reply: 1 to 3 sentences to the tester, in the language of the issue, thanking them, saying what is understood and what happens next; no promise of a date. No | character."
    echo "ISSUES (number TAB title TAB text):"
    builtin printf '%s\n' "$issues"
  } | _fb_ai)" || rc=$?; fi
  # A model must return at most the requested 100 rows. Refuse an oversized proposal rather than reviewing a prefix.
  if (( rc == 0 )); then
    proposal="$(builtin printf '%s' "$proposal" | _fb_rows priority)" || rc=$?
    if (( rc == 0 )) && [[ -z "$proposal" ]]; then rc=1; fi
  fi
  if (( rc )); then
    case "$rc" in 90|91|92) ui_warn "$(t "Feedback suggestions unavailable: output exceeds the memory limit or could not be captured; using neutral replies.")" "" ;; esac
    ui_info "$(t "no model available: one group per issue, neutral reply")"
    proposal="$(while IFS=$'\t' read -r n title _; do
      printf '%s|%s|P2|%s|%s\n' "$n" "${title#Feedback: }" "question" "$(t "Thanks for this feedback! It is noted and will be looked at; we'll update this issue.")"
    done < <(builtin printf '%s\n' "$issues"))"
  fi
  # Report, grouped by cause then priority (kept for the maintainer, outside any project).
  report_dir="$(umask 077; mktemp -d "${TMPDIR:-/tmp}/loomy-triage.XXXXXX")" || return 1
  report="$report_dir/triage-$(date +%Y%m%d-%H%M%S).md"
  (umask 077; {
    echo "# Loomy feedback triage — $(date '+%Y-%m-%d %H:%M')"
    echo
    builtin printf '%s' "$proposal" | _fb_rows group-priority | awk -F'|' '
      $2 != g { g = $2; print ""; print "## " g; print "" }
      { printf "- #%s · %s · %s — %s\n", $1, $3, $4, $5 }'
  } >"$report") || return 1
  ui_kv "$(t "Report")" "$report"
  builtin printf '%s' "$proposal" | _fb_rows group | awk -F'|' '$2 != g { g = $2; c[g] = 0; order[++n] = g } { c[$2]++ } END { for (i = 1; i <= n; i++) printf "%s|%d\n", order[i], c[order[i]] }' \
    | while IFS='|' read -r grp n; do ui_kv "$grp" "$(t "%s issue(s)" "$n")"; done
  if ! ui_is_interactive; then ui_end "$(t "nothing was posted (run it in a terminal to review each reply)")"; return 0; fi

  # One by one: post (reply + labels + triaged), labels only, edit the reply, skip, stop.
  gh label create triaged -R "$REPO" --color C5DEF5 --description "Seen by the maintainer" >/dev/null 2>&1 || true
  while IFS='|' read -r n grp pri labels reply <&3; do
    [[ "$n" =~ ^[0-9]+$ ]] || continue
    # Only the issues fetched above (a number made up by the model is ignored); labels limited to the known ones.
    builtin printf '%s\n' "$issues" | awk -F'\t' -v n="$n" '$1 == n { f = 1 } END { exit !f }' || continue
    [[ "$pri" =~ ^P[123]$ ]] || pri="P2"
    labels="$(printf '%s' "$labels" | tr ',' '\n' | tr -d ' ' | grep -xE 'bug|enhancement|documentation|question' | paste -sd ',' -)"
    i=$(( i + 1 ))
    title="$(builtin printf '%s\n' "$issues" | awk -F'\t' -v n="$n" '$1 == n { print $2 }')"
    ui_section "#$n · $pri · $grp" "$i/$total"
    ui_kv "$(t "Feedback")" "${title#Feedback: }"
    ui_kv "$(t "Labels")" "$labels"
    ui_kv "$(t "Reply")" "$reply"
    UI_LABEL="#$n"
    UI_DESCS=("$(t "Posts this reply, adds the labels, the priority and triaged.")" "$(t "Labels, priority and triaged only, no reply.")" "$(t "Write your own reply, then post it.")" "$(t "Leaves this issue as it is.")" "$(t "Ends the triage here.")")
    ui_choose "$(t "What to do with #%s?" "$n")" 0 "$(t "Post the reply")" "$(t "Labels only")" "$(t "Edit the reply")" "$(t "Skip")" "$(t "Stop")"
    ans="${UI_INDEX:-3}"
    if [[ "$ans" == 2 ]]; then
      ui_input "$(t "Your reply")" "$reply"; reply="$UI_VALUE"; ans=0
    fi
    case "$ans" in
      0|1)
        gh label create "$pri" -R "$REPO" --color FBCA04 >/dev/null 2>&1 || true
        gh issue edit "$n" -R "$REPO" --add-label "triaged,$pri${labels:+,$labels}" >/dev/null 2>&1 || ui_warn "$(t "Labels not set")" "#$n"
        if [[ "$ans" == 0 && -n "$reply" ]]; then
          builtin printf '%s' "$reply" | gh issue comment "$n" -R "$REPO" --body-file - >/dev/null 2>&1 && ui_ok "$(t "Reply posted")" "#$n" || ui_warn "$(t "Reply not posted")" "#$n"
        else ui_ok "$(t "Triaged")" "#$n"; fi ;;
      4) break ;;
      *) ui_info "$(t "issue #%s skipped" "$n")" ;;
    esac
  done 3< <(builtin printf '%s' "$proposal" | _fb_rows priority)
  ui_end "$(t "fix, then: loomy feedback mark <n> <version>; at release: loomy feedback close <version>")"
}
