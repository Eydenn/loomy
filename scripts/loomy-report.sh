#!/usr/bin/env bash
# Project report: bootstrap, tasks, delegations by role and model, time, tokens and cost. Bash 3.2 compatible.
#   loomy-report.sh              this project, in the terminal
#   loomy-report.sh --all        every Loomy project on this machine, side by side
#   loomy-report.sh --md [dir]   also writes it as Markdown, to keep in the repository (docs/reports/ by default)
# Figures come from the project log (.loomy/logs); costs are estimates at list price, tokens are exact.
# The Markdown file holds a derived project ID, task IDs and structural figures, never names or task titles.
set -uo pipefail
# Caller-exported variables must not turn local display content into a child
# process environment after assignment.
export -n NAME name id st phase title 2>/dev/null || true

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

tv LOOMY_EXPORT_UNAVAILABLE "Read-only policy unavailable: missing or invalid project identity."
tv LOOMY_EXPORT_READ_FAILED "Export failed: journal could not be read safely."
tv LOOMY_CONTENT_UI_UNSAFE_DIRECTORY "unsafe directory: %s (group/world writable)"
tv LOOMY_CONTENT_UI_UNSAFE_DIRECTORY_HINT "Fix: chmod g-w,o-w %s (it must belong to you and not be group or world writable)"
tv LOOMY_EXPORT_INPUT_TOO_LARGE "Display refused: input exceeds 1 MiB."
export LOOMY_EXPORT_UNAVAILABLE LOOMY_EXPORT_READ_FAILED LOOMY_CONTENT_UI_UNSAFE_DIRECTORY LOOMY_CONTENT_UI_UNSAFE_DIRECTORY_HINT LOOMY_EXPORT_INPUT_TOO_LARGE

ROOT=""; ALL=0; MD=0; MD_DIR=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --root) [[ -n "${2:-}" && "$2" != -* ]] || { t "--root requires a directory" >&2; echo >&2; exit 2; }; ROOT="$2"; shift ;;
    --all) ALL=1 ;;
    --md) MD=1; if [[ -n "${2:-}" && "${2:-}" != -* ]]; then MD_DIR="$2"; shift; fi ;;
    -h|--help) sed -n '2,7p' "$0" | sed 's/^# \{0,1\}//; s/loomy-report.sh/loomy report/g' | i18n_lines; exit 0 ;;
    *) t "Unknown argument: %s (loomy report --help)" "$1" >&2; echo >&2; exit 2 ;;
  esac
  shift
done
[[ -n "$ROOT" ]] || ROOT="$(ai_project_root)"
ROOT="$(cd "$ROOT" 2>/dev/null && pwd -P)" || ROOT=""
if (( ! ALL )) && [[ -z "$ROOT" || ! -d "$ROOT/.loomy" ]]; then
  t "No Loomy project here: loomy report --all for every project, or loomy init." >&2; echo >&2; exit 1
fi

# Local display may keep useful authored names and titles. Content reaches the
# formatter on stdin, never in external process arguments or an export row.
safe_display() { perl "$SCRIPT_DIR/lib/content-export.pl" display; }
report_field() {
  perl "$SCRIPT_DIR/lib/content-export.pl" field "$1" "$2" 2>/dev/null || {
    t "Report refused: project metadata could not be read safely." >&2; echo >&2; return 1;
  }
}
project_name() {
  local name
  name="$(report_field "$1/.loomy/brief.md" name 2>/dev/null | safe_display)" || name=""
  if [[ -n "$name" ]]; then printf '%s' "$name"; else printf '%s' "$(basename "$1")" | safe_display; fi   # no trailing LF: display would turn it into a space
}
report_phase() {
  case "$1" in
    brief|discover|interview|propose|approve|build|verify|document|commit|retire|done|plan|review|audit|report|scope|analyze|validate|fix|unknown) printf '%s' "$1" ;;
    *) printf '%s' unknown ;;
  esac
}
# A short derived label, never the persistent project identity or its salt: this
# value may reach a committable Markdown file. The helper names unsafe directories.
report_project_id() { perl "$SCRIPT_DIR/lib/content-export.pl" report-id "$1" || return 1; }

# metrics <root>: allowlisted figures only. Keep the existing aggregation after
# forcing validation/projection, independently of any legacy journal grant.
metrics() {
  local r="$1" project_id="" phase tasks=0 tdone=0 audits=0 reviews=0 f st
  # The derived project label is only used by --md and --all. The plain terminal view of one project needs no identity.
  if (( ALL || MD )); then project_id="$(report_project_id "$r")" || return 1; fi
  phase="$(report_field "$r/.loomy/state" phase)" || return 1
  phase="$(report_phase "$phase")"
  for f in "$r"/.loomy/tasks/*.md; do
    [[ -f "$f" ]] || continue; tasks=$(( tasks + 1 ))
    st="$(report_field "$f" status)" || return 1
    [[ "$st" == "done" ]] && tdone=$(( tdone + 1 ))
  done
  for f in "$r"/.loomy/audits/*/; do [[ -d "$f" ]] && audits=$(( audits + 1 )); done
  for f in "$r"/.loomy/reviews/*.md; do [[ -f "$f" ]] && reviews=$(( reviews + 1 )); done
  { if (( ! ALL && ! MD )) && ai_journal_unwritten "$r"; then :; else perl "$SCRIPT_DIR/lib/content-export.pl" history "$r"; fi; } | ai_journal_canonical | awk -v project_id="$project_id" -v phase="$phase" -v tasks="$tasks" -v tdone="$tdone" -v audits="$audits" -v reviews="$reviews" '
    function field(k,   v) { if (match($0, "\"" k "\":\"[^\"]*\"")) { v = substr($0, RSTART, RLENGTH); sub("^\"" k "\":\"", "", v); sub("\"$", "", v); return v } return "" }
    function num(k,   v) { if (match($0, "\"" k "\":[0-9]+([.][0-9]+)?([eE][+-]?[0-9]+)?")) { v = substr($0, RSTART, RLENGTH); sub("^\"" k "\":", "", v); return v + 0 } return 0 }
    { ts = field("ts"); if (ts != "") { if (first == "") first = ts; last = ts } }
    index($0, "\"type\":\"phase\"") { if (bs == "") bs = ts; if (index($0, "\"phase\":\"done\"")) be = ts }
    index($0, "\"type\":\"delegation\",") {
      n++; st=field("status"); if (st == "paused") paused++; else if (st == "handed_over") handed++; else if (st != "ok") err++
      role[field("role")]++; model[field("model")]++; dur += num("duration_s")
      cost += num("cost_usd"); tok += num("tokens_in") + num("tokens_out") }
    index($0, "\"type\":\"usage\"") { cost += num("cost_usd"); tok += num("tokens_in") + num("tokens_out"); model[field("model")] += 0 }
    index($0, "\"type\":\"advisor\"") { cost += num("cost_usd"); tok += num("tokens_in") + num("tokens_out"); adv += num("calls") }
    END {
      roles = ""; for (k in role) if (k != "") roles = roles (roles == "" ? "" : ",") k ":" role[k]
      models = ""; for (k in model) if (k != "" && model[k] > 0) models = models (models == "" ? "" : ",") k ":" model[k]
      printf "project_id=%s\tphase=%s\tfirst=%s\tlast=%s\tbs=%s\tbe=%s\tn=%d\terr=%d\tdur=%d\tcost=%.2f\ttok=%d\ttasks=%d\ttdone=%d\taudits=%d\treviews=%d\troles=%s\tmodels=%s\tadv=%d\tpaused=%d\thanded=%d\n", \
        project_id, phase, first, last, bs, be, n, err, dur, cost, tok, tasks, tdone, audits, reviews, roles, models, adv, paused, handed }'
}
kv() { printf '%s\n' "$1" | tr '\t' '\n' | sed -n "s/^$2=//p" | head -1; }
# kvn <metrics> <key>: a whole number (digits only, else 0), safe for arithmetic.
kvn() { local v; v="$(kv "$1" "$2")"; if [[ "$v" =~ ^[0-9]{1,12}$ ]]; then printf '%s' "$(( 10#$v ))"; else printf 0; fi; }
# kvf <metrics> <key>: a plain decimal number, else 0.
kvf() { local v; v="$(kv "$1" "$2")"; if [[ "$v" =~ ^[0-9]{1,12}(\.[0-9]{1,6})?$ ]]; then printf '%s' "$v"; else printf 0; fi; }
# A model ID may contain colons; only the final colon separates its count.
dimension_rows() {
  tr ',' '\n' | awk 'match($0, /:[0-9]+$/) { print substr($0, RSTART + 1) "\t" substr($0, 1, RSTART - 1) }' | sort -k1,1rn
}
dur_label() { local d="${1:-0}"; if (( d >= 3600 )); then printf '%d h %02d min' $(( d / 3600 )) $(( d % 3600 / 60 )); elif (( d >= 60 )); then printf '%d min' $(( d / 60 )); else printf '%d s' "$d"; fi; }
span() { local a b; a="$(ai_ts_epoch "$1")"; b="$(ai_ts_epoch "$2")"; [[ -n "$a" && -n "$b" ]] && (( b >= a )) && dur_label $(( b - a )); }

# ---------------------------------------------------------------- projects
PROJECTS=()
if (( ALL )); then
  reg="$(loomy_xdg_path config "loomy/projects")"
  while IFS= read -r p; do [[ -n "$p" && -f "$p/.loomy/brief.md" ]] && PROJECTS+=("$p"); done < <(sort -u "$reg" 2>/dev/null)
  (( ${#PROJECTS[@]} )) || { t "No project recorded yet: they are recorded when you use loomy in them." >&2; echo >&2; exit 1; }
else
  PROJECTS=("$ROOT")
fi

ROWS=(); SKIPPED=(); OK_PROJECTS=()
for p in "${PROJECTS[@]}"; do
  if (( ALL )); then
    # One stale, unsafe or identity-less project must not block the machine report.
    row="$(metrics "$p" 2>/dev/null)" || { SKIPPED+=("$p"); continue; }
  else
    row="$(metrics "$p")" || exit 1
  fi
  ROWS+=("$row"); OK_PROJECTS+=("$p")
done
if (( ALL )); then
  if (( ${#ROWS[@]} == 0 )); then
    for p in ${SKIPPED[@]+"${SKIPPED[@]}"}; do
      t "Skipped %s: identity, policy or project files are missing, unsafe or unreadable." "$(printf '%s' "${p/#$HOME/~}" | safe_display)" >&2; echo >&2
    done
    t "No project could be reported." >&2; echo >&2; exit 1
  fi
  PROJECTS=("${OK_PROJECTS[@]}")
fi
TASK_FILES=()
if (( ! ALL )); then
  for f in "$ROOT"/.loomy/tasks/*.md; do [[ ! -f "$f" ]] || TASK_FILES+=("$f"); done
fi

ui_clear
if (( ALL )); then ui_banner "$(t "Report")" "${C_RESET}${C_TITLE}$(t "%s project(s)" "${#PROJECTS[@]}")${C_RESET}"
else ui_banner "$(t "Report")" "${C_RESET}${C_TITLE}$(project_name "$ROOT")${C_RESET}${C_DIM} · $(printf '%s' "${ROOT/#$HOME/~}" | safe_display)"; fi

if (( ALL )); then
  ui_section "$(t "PROJECTS")"
  for p in ${SKIPPED[@]+"${SKIPPED[@]}"}; do
    ui_warn "$(t "Skipped %s: identity, policy or project files are missing, unsafe or unreadable." "$(printf '%s' "${p/#$HOME/~}" | safe_display)")"
  done
  tn=0; tc=0; tt=0
  row_index=0
  for m in "${ROWS[@]}"; do
    ph="$(kv "$m" phase)"; [[ "$ph" == "done" ]] && ph="$(t "set up")" || ph="$(loomy_phase_label "$ph")"
    _ui_pad "$(project_name "${PROJECTS[$row_index]}")" 22
    row_index=$(( row_index + 1 ))
    ui_rail "${C_BOLD}${UI_PADDED}${C_RESET} $ph · $(t "%s task(s)" "$(kvn "$m" tasks)") · $(t "%s delegation(s)" "$(kvn "$m" n)") · $(ai_tokens_label "$(kvn "$m" tok)") $(t "tokens") · \$$(kvf "$m" cost) ${C_DIM}· $(t "last activity %s" "$(kv "$m" last | cut -c1-10)")${C_RESET}"
    tn=$(( tn + $(kvn "$m" n) )); tt=$(( tt + $(kvn "$m" tok) )); tc="$(awk -v a="$tc" -v b="$(kvf "$m" cost)" 'BEGIN { printf "%.2f", a + b }')"
  done
  ui_rail ""
  ui_rail "$(t "Total"): $(t "%s delegation(s)" "$tn") · $(ai_tokens_label "$tt") $(t "tokens") · \$$tc ${C_DIM}($(t "list price, estimate"))${C_RESET}"
else
  m="${ROWS[0]}"
  ui_section "$(t "PROJECT")"
  ph="$(kv "$m" phase)"
  if [[ "$ph" == "done" ]]; then ui_kv "Bootstrap" "${C_GREEN}$(t "done")${C_RESET}$(b="$(span "$(kv "$m" bs)" "$(kv "$m" be)")"; [[ -n "$b" ]] && printf ' · %s' "$(t "in %s" "$b")")"
  else ui_kv "Bootstrap" "$(loomy_phase_label "$ph")"; fi
  ui_kv "$(t "Activity")" "$(t "from %s to %s" "$(kv "$m" first | cut -c1-10)" "$(kv "$m" last | cut -c1-10)")"
  ui_kv "$(t "Tasks")" "$(t "%s, %s done" "$(kvn "$m" tasks)" "$(kvn "$m" tdone)")"
  ui_kv "$(t "Reviews")" "$(kvn "$m" reviews) · $(t "Audits"): $(kvn "$m" audits)"
  ui_section "$(t "DELEGATIONS")"
  ui_kv "$(t "Total")" "$(kvn "$m" n) · $(t "%s failed" "$(kvn "$m" err)") · $(t "%s paused" "$(kvn "$m" paused)") · $(t "%s handed over" "$(kvn "$m" handed)") · $(t "working time %s" "$(dur_label "$(kvn "$m" dur)")")"
  ui_kv "$(t "By role")" "$(kv "$m" roles | dimension_rows | head -6 | awk -F '\t' '{print $2 " " $1}' | paste -sd ',' - | sed 's/,/ · /g')"
  (( $(kvn "$m" adv) > 0 )) && ui_kv "$(t "Advisor")" "$(t "%s consultation(s)" "$(kvn "$m" adv)")"
  ui_kv "$(t "By model")" "$(kv "$m" models | dimension_rows | head -6 | awk -F '\t' '{print $2 " " $1}' | paste -sd ',' - | sed 's/,/ · /g')"
  ui_section "$(t "USAGE")"
  ui_kv "Tokens" "$(ai_tokens_label "$(kvn "$m" tok)")"
  ui_kv "$(t "Cost")" "\$$(kvf "$m" cost) ${C_DIM}($(t "list price, estimate; with a subscription, the quota is what counts: loomy stats"))${C_RESET}"
  if (( ${#TASK_FILES[@]} )); then
    ui_section "$(t "LATEST TASKS")"
    shown=0
    for (( task_index=${#TASK_FILES[@]}-1; task_index>=0 && shown<8; task_index-- )); do
      f="${TASK_FILES[$task_index]}"; shown=$(( shown + 1 ))
      st="$(report_field "$f" status)" || exit 1; st="$(report_phase "$st")"
      id="$(report_field "$f" id | safe_display)" || exit 1
      title="$(report_field "$f" title | safe_display)" || exit 1
      mk="${C_DIM}·${C_RESET}"; [[ "$st" == "done" ]] && mk="${C_GREEN}✓${C_RESET}"
      ui_rail "$mk #$id  $title  ${C_DIM}$(loomy_phase_label "$st")${C_RESET}"
    done
  fi
fi

# ---------------------------------------------------------------- Markdown file
# An explicit structural artifact, separate from the useful local human view.
if (( MD )); then
  if [[ -n "$MD_DIR" ]]; then out_dir="$MD_DIR"
  elif (( ALL )); then out_dir="$(loomy_xdg_path config "loomy/reports")"
  else out_dir="$ROOT/docs/reports"; fi
  [[ "$out_dir" == /* ]] || out_dir="${ROOT:-$PWD}/$out_dir"
  OUT="$out_dir/report-$(date +%Y-%m-%d)$( (( ALL )) && echo "-all").md"
  md_cell() {
    printf '%s' "$1" | perl -CSDA -pe 's/&/&amp;/g; s/</&lt;/g; s/>/&gt;/g; s/([\\`*_\[\]{}()|])/\\$1/g; s/[\r\n\t\x{2028}\x{2029}]/ /g'
  }
  render_markdown() {
    if (( ALL )); then
      echo "# $(t "Loomy projects")"; echo
      echo "_$(t "Loomy report") · $(date '+%Y-%m-%d %H:%M')_"; echo
      echo "| $(t "Project") | $(t "Phase") | $(t "Tasks") | $(t "Delegations") | Tokens | $(t "Cost (estimate)") | $(t "Last activity") |"
      echo "|---|---|---|---|---|---|---|"
      for m in "${ROWS[@]}"; do
        ph="$(kv "$m" phase)"; [[ "$ph" == "done" ]] && ph="$(t "set up")" || ph="$(loomy_phase_label "$ph")"
        echo "| $(md_cell "$(kv "$m" project_id)") | $(md_cell "$ph") | $(kvn "$m" tasks) | $(kvn "$m" n) | $(ai_tokens_label "$(kvn "$m" tok)") | \$$(kvf "$m" cost) | $(kv "$m" last | cut -c1-10) |"
      done
    else
      m="${ROWS[0]}"
      echo "# $(md_cell "$(kv "$m" project_id)") · $(t "Loomy report")"; echo
      echo "_$(date '+%Y-%m-%d %H:%M') · $(t "from %s to %s" "$(kv "$m" first | cut -c1-10)" "$(kv "$m" last | cut -c1-10)")_"; echo
      ph="$(kv "$m" phase)"; b="$(span "$(kv "$m" bs)" "$(kv "$m" be)")"
      echo "| | |"; echo "|---|---|"
      if [[ "$ph" == "done" ]]; then echo "| Bootstrap | $(t "done")${b:+ ($(t "in %s" "$b"))} |"; else echo "| Bootstrap | $(loomy_phase_label "$ph") |"; fi
      echo "| $(t "Tasks") | $(t "%s, %s done" "$(kvn "$m" tasks)" "$(kvn "$m" tdone)") |"
      echo "| $(t "Delegations") | $(kvn "$m" n) ($(t "%s failed" "$(kvn "$m" err)") · $(t "%s paused" "$(kvn "$m" paused)") · $(t "%s handed over" "$(kvn "$m" handed)")) |"
      echo "| $(t "Working time") | $(dur_label "$(kvn "$m" dur)") |"
      echo "| Tokens | $(ai_tokens_label "$(kvn "$m" tok)") |"
      echo "| $(t "Cost (estimate)") | \$$(kvf "$m" cost) |"
      echo "| $(t "Reviews · audits") | $(kvn "$m" reviews) · $(kvn "$m" audits) |"
      (( $(kvn "$m" adv) > 0 )) && echo "| $(t "Advisor") | $(t "%s consultation(s)" "$(kvn "$m" adv)") |"
      echo
      for dim in roles models; do
        [[ -n "$(kv "$m" "$dim")" ]] || continue
        if [[ "$dim" == roles ]]; then heading="$(t "By role")"; label="$(t "Role")"; else heading="$(t "By model")"; label="$(t "Model")"; fi
        echo "## $heading"; echo
        echo "| $label | $(t "Delegations") |"; echo "|---|---|"
        kv "$m" "$dim" | dimension_rows | while IFS=$'\t' read -r c k; do [[ -n "$k" ]] && echo "| $(md_cell "$k") | $c |"; done
        echo
      done
      if (( ${#TASK_FILES[@]} )); then
        echo "## $(t "Tasks")"; echo
        echo "| # | $(t "Phase") |"; echo "|---|---|"
        shown=0
        for (( task_index=${#TASK_FILES[@]}-1; task_index>=0 && shown<30; task_index-- )); do
          f="${TASK_FILES[$task_index]}"; shown=$(( shown + 1 ))
          # Authored task files use numeric IDs. An invalid ID or arbitrary
          # status cannot smuggle a title, path or Markdown into this export.
          id="$(report_field "$f" id)" || return 1; [[ "$id" =~ ^[0-9]{1,18}$ ]] || continue
          st="$(report_field "$f" status)" || return 1; st="$(report_phase "$st")"
          echo "| $id | $( [[ "$st" == "done" ]] && echo "✓ ")$(md_cell "$(loomy_phase_label "$st")") |"
        done
        echo
      fi
    fi
    echo "---"; echo
    echo "_$(t "Costs are estimates at list price; with a subscription, the quota is what counts. Generated by Loomy.")_"
  }

  # Recheck the existing identities before rendering. Snapshot reads never
  # create, repair or register a project, including on this explicit path.
  row_index=0
  for p in "${PROJECTS[@]}"; do
    project_id="$(report_project_id "$p")" || exit 1
    [[ "$project_id" == "$(kv "${ROWS[$row_index]}" project_id)" ]] || {
      t "Read-only policy unavailable: missing or invalid project identity." >&2; echo >&2; exit 1;
    }
    row_index=$(( row_index + 1 ))
  done
  MARKDOWN="$(render_markdown)" || exit 1

  # Walk and pin every directory through descriptors and verify the chain again.
  # Only directories this tool creates (private from creation), the target
  # directory and the target file are safety-checked; pre-existing project
  # ancestors (e.g. a 775 project under umask 002) are never judged. A same-day
  # report that Loomy owns (regular file, same uid, no-follow, one link) is
  # replaced atomically through a private temporary file and rename; anything
  # else at that name is refused untouched.
  rc=0
  tightened="$(printf '%s\n' "$MARKDOWN" | perl -MFcntl=:DEFAULT,:mode -e '
    use strict; use warnings;
    my ($dir,$name,$lib)=@ARGV; require "$lib/content-policy.pl";
    sub fail {die {code=>$_[0]}}   # 1 other, 3 existing file not ours, 4 unsafe directory, 5 existing report writable by others, 5 existing report writable by others
    fail(1) unless $dir =~ m{\A/} && $dir !~ /[\x00-\x1f\x7f]/
      && $name =~ /\Areport-\d{4}-\d\d-\d\d(?:-all)?\.md\z/;
    # macOS exposes these root-owned system aliases. No user-controlled link
    # or destination component is followed by the directory walk below.
    for my $alias (qw(tmp var)) {
      next unless $dir =~ m{\A/$alias(?:/|\z)} && -l "/$alias";
      my @s=lstat("/$alias"); my $to=readlink("/$alias")//"";
      fail(1) unless $s[4]==0 && ($to eq "private/$alias" || $to eq "/private/$alias");
      $dir =~ s{\A/$alias(?=/|\z)}{/private/$alias};
    }
    my @parts=grep {length && $_ ne "."} split m{/},$dir;
    fail(1) if grep {$_ eq ".."} @parts;
    my $body="";
    while (1) {my $n=sysread(STDIN,my $chunk,65536); fail(1) unless defined $n; last unless $n;
      $body.=$chunk; fail(1) if length($body)>8388608}
    my (@chain,@created,$tmp,$tmpname,$tmp_stat,$final,$tight); my $mask=umask 0077;
    sub same {my ($a,$b)=@_; return @$a && @$b && $a->[0]==$b->[0] && $a->[1]==$b->[1] && $a->[2]==$b->[2] && $a->[4]==$b->[4] && $a->[5]==$b->[5]}
    sub ident {my ($a,$b)=@_; return @$a && @$b && $a->[0]==$b->[0] && $a->[1]==$b->[1]}
    sub recheck {
      for my $link (@chain) {chdir $link->[0] or fail(1);
        my @s=lstat($link->[1]); fail(1) unless same(\@s,$link->[2])}
      chdir $final or fail(1);
    }
    my $ok=eval {
      sysopen my $parent,"/",O_RDONLY|O_NOFOLLOW or fail(1);
      chdir $parent or fail(1);
      for my $i (0..$#parts) {
        my $part=$parts[$i]; my @s=lstat($part); my $new=0;
        unless (@s) {mkdir $part,0700 or fail(1); @s=lstat($part); $new=1}
        fail(4) unless @s && S_ISDIR($s[2]);
        if ($i==$#parts) {
          # The target directory receives the file: ours, and not group/world writable
          # (group write only for the private group).
          fail(4) if $s[4]!=$< || Loomy::ContentPolicy::_dir_unsafe($s[2],$s[5],1);
        }
        sysopen my $child,$part,O_RDONLY|O_NOFOLLOW or fail(4);
        my @f=stat($child); fail(1) unless same(\@s,\@f);
        my $link=[$parent,$part,\@f]; push @chain,$link; push @created,$link if $new;
        chdir $child or fail(1); $parent=$child;
      }
      $final=$parent; recheck();
      my @t=lstat($name); my $exists=scalar(@t);
      if ($exists) {
        fail(3) unless S_ISREG($t[2]) && $t[3]==1 && $t[4]==$<;
        fail(5) if $t[2]&022;
        $tight=(($t[2]&0777)!=0600);
        sysopen my $old,$name,O_RDONLY|O_NOFOLLOW|O_NONBLOCK or fail(3);
        my @o=stat($old); fail(3) unless ident(\@t,\@o);
      }
      for my $try (1..16) {
        $tmpname=sprintf(".%s.%d.%d.tmp",$name,$$,int(rand(1e9)));
        last if sysopen($tmp,$tmpname,O_WRONLY|O_CREAT|O_EXCL|O_NOFOLLOW,0600);
        undef $tmpname; fail(1) if $try==16;
      }
      my @s=stat($tmp); $tmp_stat=\@s;
      fail(1) unless S_ISREG($s[2]) && $s[3]==1 && $s[4]==$< && ($s[2]&0777)==0600;
      my $at=0; while ($at<length($body)) {my $n=syswrite($tmp,$body,length($body)-$at,$at); fail(1) unless $n; $at+=$n}
      close $tmp or fail(1); undef $tmp;
      recheck();
      if ($exists) {rename($tmpname,$name) or fail(1)}
      else {link($tmpname,$name) or fail(-e $name ? 3 : 1); unlink $tmpname}
      undef $tmpname;
      my @f=lstat($name); fail(1) unless ident(\@f,$tmp_stat) && $f[3]==1;
      1;
    };
    my $err=$@;
    unless ($ok) {
      close $tmp if $tmp;
      if ($final && defined($tmpname) && chdir($final)) {my @s=lstat($tmpname); unlink $tmpname if $tmp_stat && ident(\@s,$tmp_stat)}
      for my $link (reverse @created) {next unless chdir($link->[0]); my @s=lstat($link->[1]); rmdir $link->[1] if same(\@s,$link->[2])}
      exit(ref($err) eq "HASH" ? $err->{code} : 1);
    }
    umask $mask;
    print "tightened\n" if $tight;
  ' "$out_dir" "${OUT##*/}" "$SCRIPT_DIR/lib" 2>/dev/null)" || rc=$?
  case "$rc" in
    0) ;;
    3) t "Markdown report refused: an existing report is not a regular file owned by you." >&2; echo >&2; exit 1 ;;
    5) t "Markdown report refused: existing report has unsafe permissions; fix: chmod g-w,o-w %s" "$(ui_shell_quote "$(printf '%s' "${OUT/#$HOME/~}" | safe_display)")" >&2; echo >&2; exit 1 ;;
    4) t "Markdown report refused: the destination directory is unsafe (not yours, or writable by others)." >&2; echo >&2; exit 1 ;;
    *) t "Markdown report refused: the destination could not be written." >&2; echo >&2; exit 1 ;;
  esac
  ui_rail ""
  [[ "$tightened" != tightened ]] || ui_rail "$(t "Existing report permissions tightened to 0600.")"
  ui_rail "$(t "Markdown report: %s" "$(printf '%s' "${OUT/#$HOME/~}" | safe_display)")"
fi
ui_end "$(t "details by day: loomy stats")"
