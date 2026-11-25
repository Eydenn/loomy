#!/usr/bin/env bash
# Hermetic CONTENT R2 setup/UI/triage/census checks. Trusted stubs only; no provider, network or process census.
# shellcheck disable=SC2034  # typed setup values are consumed by the extracted production function
set -euo pipefail
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MODE="${1:---all}"
case "$MODE" in --all|--shell-only|--launch-integration) ;; *) printf 'usage: %s [--all|--shell-only|--launch-integration]\n' "$0" >&2; exit 2 ;; esac
if [[ "${2:-}" != --isolated ]]; then
  exec env -i PATH=/usr/bin:/bin:/usr/sbin:/sbin LC_ALL=C \
    /bin/bash "$REPO/tests/content-ui-scratch.sh" "$MODE" --isolated
fi

# guard.sh invokes pgrep/tmux on teardown; this task prohibits those calls. Keep its fail-closed launch boundary,
# private environment and trusted PATH, and wait for known children in the Perl fixture instead of weakening it.
umask 077
WORK="$(mktemp -d /tmp/loomy-content-ui.XXXXXX)"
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
  "$XDG_RUNTIME_DIR" "$TMPDIR" "$CODEX_HOME" "$CLAUDE_CONFIG_DIR" "$LOOMY_SOCKET_DIR" "$WORK/bin"

if [[ "$MODE" == --all ]]; then
  printf '# UI stream and child-lifetime checks\n'
  mkdir -p "$WORK/ui"
  perl "$REPO/tests/fixtures/content-ui-scratch.pl" "$WORK/ui" "$REPO"
fi

PASS=0; FAIL=0
ok() { printf 'ok %s\n' "$1"; PASS=$((PASS+1)); }
ko() { printf 'not ok %s\n' "$1" >&2; FAIL=$((FAIL+1)); }
expect_equal() { if [[ "$2" == "$3" ]]; then ok "$1"; else ko "$1"; fi; }
expect_has() { if builtin printf '%s' "$2" | grep -E -- "$3" >/dev/null; then ok "$1"; else ko "$1"; fi; }
expect_lacks() { if builtin printf '%s' "$2" | grep -E -- "$3" >/dev/null; then ko "$1"; else ok "$1"; fi; }

if [[ "$MODE" == --launch-integration ]]; then
  printf '# Real launch.sh transport with trusted executable stubs; no quota or journal effects\n'
  source "$REPO/scripts/lib/models.sh"
  source "$REPO/scripts/lib/journal.sh"
  source "$REPO/scripts/lib/feedback-triage.sh"
  # Keep the actual resolver, trusted-stub guard, validated model check, loomy_cli_run and stream reader. Only
  # quota/model-availability lookups are doubled; a transport defect must not be hidden by a function provider.
  ai_provider_saturated() { return 1; }
  ai_model_usable() { return 0; }
  export LOOMY_JOURNAL=0 LOOMY_JOURNAL_TASKS=0 LOOMY_TEST_STUBS="$WORK/bin:$LOOMY_TEST_STUBS"
  export LOOMY_CODEX_BIN="$WORK/bin/codex" TEST_LAUNCH_EFFECTS="$WORK/launch-effects"
  export PATH="$WORK/bin:$PATH"
  ROOT="$WORK/launch-root"; mkdir -p "$ROOT"
  builtin printf '%s\n' '#!/usr/bin/perl' 'use JSON::PP;' \
    'my $tool=$0 =~ /codex$/ ? "codex" : "claude";' \
    'exit 99 if grep {/R2_LAUNCH_PROMPT_CANARY/} @ARGV;' \
    'local $/; my $prompt=<STDIN>//""; my $ok=$prompt eq "R2_LAUNCH_PROMPT_CANARY";' \
    'open my $log,">>",$ENV{TEST_LAUNCH_EFFECTS} or exit 99;' \
    'print {$log} "$tool:",($ok ? "present" : length($prompt) ? "changed" : "empty"),"\n"; close $log or exit 99;' \
    'exit 23 unless $ok;' \
    'my $reply="21|cause|P2|question|reply";' \
    'if ($tool eq "codex") {print encode_json({type=>"item.completed",item=>{type=>"agent_message",text=>$reply}}),"\n",encode_json({type=>"turn.completed"}),"\n"}' \
    'else {print $reply}' >"$WORK/bin/codex"
  cp "$WORK/bin/codex" "$WORK/bin/claude"
  chmod 0700 "$WORK/bin/codex" "$WORK/bin/claude"
  : >"$TEST_LAUNCH_EFFECTS"
  RC=0; OUT="$(builtin printf '%s' R2_LAUNCH_PROMPT_CANARY | LOOMY_TRIAGE_AI=auto _fb_ai)" || RC=$?
  printf '# Codex-path exit %s; trusted calls: %s\n' "$RC" "$(tr '\n' ',' <"$TEST_LAUNCH_EFFECTS")"
  expect_equal 'real launcher returns the expected proposal' 0 "$RC"
  expect_equal 'real Codex JSON launch receives the unchanged stdin prompt without fallback' codex:present "$(cat "$TEST_LAUNCH_EFFECTS")"
  expect_equal 'real launcher preserves completed-agent-message output' '21|cause|P2|question|reply' "$OUT"
  : >"$TEST_LAUNCH_EFFECTS"
  RC=0; OUT="$(builtin printf '%s' R2_LAUNCH_PROMPT_CANARY | LOOMY_TRIAGE_AI=claude _fb_ai)" || RC=$?
  expect_equal 'real Claude launch receives the unchanged stdin prompt' claude:present "$(cat "$TEST_LAUNCH_EFFECTS")"
  expect_equal 'real Claude launch preserves the plain proposal' '21|cause|P2|question|reply' "$OUT"
  printf '# Launch integration: %s passed, %s failed\n' "$PASS" "$FAIL"
  (( FAIL == 0 )); exit $?
fi

printf '# Typed setup recommendations and pipe-only call sites\n'
# Source only the pure planning function: running the wizard would install skills and write a real brief.
source "$REPO/scripts/lib/skills.sh"
eval "$(sed -n '/^plan_skills() {$/,/^}/p' "$REPO/scripts/loomy-init-wizard.sh")"
skills_policy() { builtin printf '%s' "${TEST_SK_POLICY:-auto}"; }
skills_auto_for() { return 99; }
mktemp() { return 99; }
TYPE=web; TRAITS=auth,payments; DETAIL1=vercel
plan_skills
expect_equal 'setup uses frozen typed matcher with unchanged recommendations' \
  "$(skills_auto_for_values web auth,payments vercel)" "$SK_PLAN"
TYPE=web; TRAITS='auth,R2_SETUP_DETAIL_CANARY'; DETAIL1='vercel,R2_SETUP_DETAIL_CANARY'
plan_skills
expect_equal 'setup keeps literal unknown detail out of recommendations' \
  "$(skills_auto_for_values web auth vercel)" "$SK_PLAN"
TEST_SK_POLICY=off; plan_skills
expect_equal 'setup off policy avoids matching' '' "$SK_PLAN"
unset TEST_SK_POLICY
unset -f mktemp
expect_equal 'setup creates no synthetic brief or planning scratch' '' \
  "$(find "$TMPDIR" -type f -o -type d -name 'loomy-plan.*')"
for script in scripts/loomy-init-wizard.sh scripts/lib/feedback-triage.sh scripts/loomy-assess.sh; do
  if grep '<<<' "$REPO/$script" >/dev/null; then ko "$script has no content here-string"; else ok "$script has no content here-string"; fi
done

printf '# Triage bounded proposals and approval workflow\n'
source "$REPO/scripts/lib/feedback-triage.sh"
TEST_REPO="$REPO"; REPO=fixture/loomy
export TEST_EFFECTS="$WORK/gh-effects" TEST_PROVIDER_EFFECTS="$WORK/provider-effects"
: >"$TEST_EFFECTS"; : >"$TEST_PROVIDER_EFFECTS"
t() { local text="$1"; shift; if (( $# )); then builtin printf -- "$text" "$@"; else builtin printf '%s' "$text"; fi; }
ui_section() { builtin printf '%s\n' "$@"; }
ui_ok() { builtin printf '%s\n' "$@"; }
ui_warn() { builtin printf '%s\n' "$@"; }
ui_info() { builtin printf '%s\n' "$@"; }
ui_kv() { builtin printf '%s\n' "$@"; }
ui_end() { builtin printf '%s\n' "$@"; }
ui_is_interactive() { [[ "${TEST_INTERACTIVE:-0}" == 1 ]]; }
ui_choose() { IFS= read -r UI_INDEX; }
ui_input() { IFS= read -r UI_VALUE; }
gh() {
  case "${1:-} ${2:-}" in
    'issue list')
      case "${TEST_ISSUES:-normal}" in
        empty) return 0 ;;
        fail) return 3 ;;
        oversize) perl -e 'print "x" x 1048577'; return ;;
        too-many) perl -e 'print "$_\tFeedback: item\ttext\n" for 1..101'; return ;;
      esac
      builtin printf '21\tFeedback: R2_TRIAGE_ISSUE_CANARY freezes\tR2_TRIAGE_BODY_CANARY\n22\tFeedback: tree too wide\tthe tree overflows\n' ;;
    'label create') builtin printf 'label\n' >>"$TEST_EFFECTS" ;;
    'issue edit') builtin printf 'edit:%s\n' "$3" >>"$TEST_EFFECTS" ;;
    'issue comment')
      [[ " $* " == *' --body-file - '* && -p /dev/fd/0 ]] || return 99
      builtin printf 'comment:%s:' "$3" >>"$TEST_EFFECTS"
      perl -MDigest::SHA=sha256_hex -e 'local $/; print sha256_hex(<STDIN>//""),"\n"' >>"$TEST_EFFECTS" ;;
    *) return 99 ;;
  esac
}
ai_codex_bin() { builtin printf '/trusted/stub/codex'; }
_loomy_launch_load() { :; }
loomy_cli_run() {
  local tool="$1" prompt arg
  for arg in "$@"; do case "$arg" in *R2_TRIAGE*|-o) return 99 ;; esac; done
  [[ -p /dev/fd/0 ]] || return 99
  prompt="$(_fb_capture)" || return $?
  [[ "$prompt" == *R2_TRIAGE_BODY_CANARY* ]] || return 99
  builtin printf '%s\n' "$tool" >>"$TEST_PROVIDER_EFFECTS"
  if [[ "${TEST_AI:-normal}" == oversize && "$tool" == codex ]]; then
    perl -e 'print "x" x 1048577'; return
  fi
  if [[ "${TEST_AI:-normal}" == nul && "$tool" == codex ]]; then builtin printf '\0'; return; fi
  if [[ "${TEST_AI:-normal}" == fail && "$tool" == codex ]]; then return 3; fi
  if [[ "${TEST_AI:-normal}" == too-many ]]; then
    perl -MJSON::PP -e 'print encode_json({type=>"item.completed",item=>{type=>"agent_message",text=>join("\n",map {"$_|cause|P2|question|reply"} 1..101)}}),"\n",encode_json({type=>"turn.completed"}),"\n"'; return
  fi
  if [[ "$tool" == claude ]]; then
    builtin printf '21|fallback|P2|question|R2_TRIAGE_REPLY_CANARY\n22|fallback|P3|question|Reply two'
  else
    builtin printf '%s' $'21|cause|P1|bug,untrusted|Merci é 東京 R2_TRIAGE_REPLY_CANARY \\ literal\n22|cause|P3|question|Reply two' |
      perl -MJSON::PP -MEncode=decode -e 'local $/; my $answer=decode("UTF-8",<STDIN>); print encode_json({type=>"item.completed",item=>{type=>"agent_message",text=>$answer}}),"\n",encode_json({type=>"turn.completed"}),"\n"'
  fi
}

OUT="$(LOOMY_TRIAGE_AI=none fb_triage)"
expect_has 'neutral triage counts fetched issues' "$OUT" '2 open, not triaged'
expect_has 'noninteractive triage retains its final report' "$OUT" 'triage-[0-9-]+\.md'
expect_equal 'noninteractive triage performs no remote mutation' '' "$(cat "$TEST_EFFECTS")"
expect_equal 'triage creates only requested final report files' '' \
  "$(find "$TMPDIR" -type f ! -name 'triage-*.md')"
REPORTS="$(find "$TMPDIR" -name 'triage-*.md' -type f)"
while IFS= read -r report_path; do
  [[ -n "$report_path" ]] || continue
  report_mode="$(perl -e 'printf "%04o",(stat($ARGV[0]))[2]&0777' "$report_path")"
  expect_equal 'requested report is private from creation' 0600 "$report_mode"
done < <(builtin printf '%s\n' "$REPORTS")
OUT="$(TEST_INTERACTIVE=1 LOOMY_TRIAGE_AI=none fb_triage < <(builtin printf '3\n4\n'))"
expect_has 'approval review keeps keyboard separate from issue rows' "$OUT" '#22 · P2'
expect_lacks 'skip and stop do not post or relabel issues' "$(cat "$TEST_EFFECTS")" '^(edit|comment):'
: >"$TEST_EFFECTS"
OUT="$(TEST_INTERACTIVE=1 LOOMY_TRIAGE_AI=none fb_triage < <(builtin printf '1\n4\n'))"
expect_equal 'labels-only approval changes only the approved issue' $'label\nlabel\nedit:21' "$(cat "$TEST_EFFECTS")"
: >"$TEST_EFFECTS"
OUT="$(TEST_INTERACTIVE=1 LOOMY_TRIAGE_AI=none fb_triage < <(builtin printf '2\nR2_APPROVED_REPLY_CANARY\n4\n'))"
EXPECT_SHA="$(builtin printf '%s' R2_APPROVED_REPLY_CANARY | perl -MDigest::SHA=sha256_hex -e 'local $/; print sha256_hex(<STDIN>)')"
expect_has 'edited reply is posted only after its approval and through stdin' "$(cat "$TEST_EFFECTS")" "^comment:21:$EXPECT_SHA$"
: >"$TEST_PROVIDER_EFFECTS"
OUT="$(LOOMY_TRIAGE_AI=auto fb_triage)"
expect_has 'Codex suggestions retain accented and Japanese reply text' "$OUT" 'grouping by cause'
ALL_REPORTS="$(find "$TMPDIR" -name 'triage-*.md' -type f -exec cat {} +)"
expect_has 'Unicode proposal round-trip remains UTF-8' "$ALL_REPORTS" 'Merci é 東京 R2_TRIAGE_REPLY_CANARY'
expect_equal 'normal proposal invokes only trusted Codex function' codex "$(cat "$TEST_PROVIDER_EFFECTS")"
: >"$TEST_PROVIDER_EFFECTS"
OUT="$(TEST_AI=oversize LOOMY_TRIAGE_AI=auto fb_triage)"
expect_has 'oversized proposal explains neutral fallback' "$OUT" 'Feedback suggestions unavailable'
expect_equal 'oversized proposal never starts a paid fallback' codex "$(cat "$TEST_PROVIDER_EFFECTS")"
: >"$TEST_PROVIDER_EFFECTS"
OUT="$(TEST_AI=nul LOOMY_TRIAGE_AI=auto fb_triage)"
expect_has 'NUL proposal is unavailable rather than truncated' "$OUT" 'Feedback suggestions unavailable'
expect_equal 'invalid text capture never starts a paid fallback' codex "$(cat "$TEST_PROVIDER_EFFECTS")"
: >"$TEST_PROVIDER_EFFECTS"
OUT="$(TEST_AI=fail LOOMY_TRIAGE_AI=auto fb_triage)"
expect_equal 'ordinary provider failure retains the existing fallback' $'codex\nclaude' "$(cat "$TEST_PROVIDER_EFFECTS")"
OUT="$(TEST_AI=too-many LOOMY_TRIAGE_AI=auto fb_triage)"
expect_has 'oversized proposal row set is unavailable rather than a prefix' "$OUT" 'Feedback suggestions unavailable'
OUT=""; RC=0; OUT="$(TEST_ISSUES=oversize LOOMY_TRIAGE_AI=none fb_triage)" || RC=$?
expect_equal 'oversized issue fetch is unavailable' 1 "$RC"
expect_has 'oversized issue fetch reports the memory limit' "$OUT" 'issues exceed the 1 MiB memory limit'
OUT=""; RC=0; OUT="$(TEST_ISSUES=fail LOOMY_TRIAGE_AI=none fb_triage)" || RC=$?
expect_equal 'failed issue fetch is not mistaken for no issues' 1 "$RC"
OUT=""; RC=0; OUT="$(TEST_ISSUES=too-many LOOMY_TRIAGE_AI=none fb_triage)" || RC=$?
expect_equal 'malformed issue response above API limit is unavailable' 1 "$RC"
OUT="$(TEST_ISSUES=empty LOOMY_TRIAGE_AI=none fb_triage)"
expect_has 'empty issue fetch keeps the existing no-work result' "$OUT" 'Nothing to triage'
REPO="$TEST_REPO"

printf '# One-pass filename census and TODO parity\n'
PROJECT="$WORK/project"
mkdir -p "$PROJECT/src/auth" "$PROJECT/tests" "$PROJECT/docs/adr" "$PROJECT/.loomy" "$PROJECT/.claude"
builtin printf '%s\n' '{' '  "dependencies": {' '    "react": "1"' '  },' '  "devDependencies": {' '    "vitest": "1"' '  },' '  "scripts": {' '    "test": "vitest",' '    "build": "vite build"' '  }' '}' >"$PROJECT/package.json"
builtin printf 'TODO FIXME same line\nnotTODO TODOX\nHACK' >"$PROJECT/src/auth/login.ts"
builtin printf 'TODO\n\0' >"$PROJECT/binary.dat"
perl -e 'print " " x 65535,"TODO\n", "x" x 65533," XXX\n"' >"$PROJECT/chunk.txt"
builtin printf 'éTODO 東京TODO\nTODO é\n' >"$PROJECT/unicode.txt"
builtin printf '# test\n' >"$PROJECT/tests/check.test.ts"
builtin printf '# ADR\n' >"$PROJECT/docs/adr/0001.md"
builtin printf 'ignored TODO\n' >"$PROJECT/.loomy/raw-input.txt"
builtin printf '{}\n' >"$PROJECT/.claude/settings.json"
builtin printf 'secret source\n' >"$PROJECT/.env"
builtin printf 'source only\n' >"$PROJECT/src/R2_FILENAME_CANARY.ts"

# These wrappers detect the old filename argv transport or a new explicit scratch file. The production commands
# still run locally against the synthetic project; wrapper logs contain only finite structural codes.
for tool in perl awk grep sed sort tr wc xargs; do
  builtin printf '%s\n' '#!/usr/bin/env bash' 'for arg in "$@"; do' \
    '  case "$arg" in *R2_FILENAME_CANARY*) printf "raw-filename-argv\n" >>"$TEST_CENSUS_LOG"; exit 99 ;; esac' \
    'done' "exec /usr/bin/$tool \"\$@\"" >"$WORK/bin/$tool"
  chmod 0700 "$WORK/bin/$tool"
done
builtin printf '%s\n' '#!/usr/bin/env bash' 'printf "regular-scratch\n" >>"$TEST_CENSUS_LOG"; exit 99' >"$WORK/bin/mktemp"
chmod 0700 "$WORK/bin/mktemp"
export TEST_CENSUS_LOG="$WORK/census-effects"
: >"$TEST_CENSUS_LOG"
OUT="$(PATH="$WORK/bin:$PATH" bash "$REPO/scripts/loomy-assess.sh" --root "$PROJECT" --print)"
expect_has 'assessment keeps language and test recommendations' "$OUT" 'Languages: TypeScript \(3\)'
expect_has 'assessment keeps framework detection' "$OUT" 'Detected: react, vitest'
expect_has 'assessment keeps declared test command' "$OUT" '`npm run test`'
expect_has 'assessment keeps sensitive-path and secret risk' "$OUT" 'estimated risk: HIGH'
expect_has 'assessment keeps source filenames in the explicit report only' "$OUT" 'src/auth/login.ts'
expect_has 'TODO counts matching lines once, binary exclusions, Unicode and chunk boundaries' "$OUT" 'TODO / FIXME / HACK markers: 5'
expect_lacks 'assessment excludes Loomy input from its census' "$OUT" 'raw-input.txt'
expect_equal 'assessment creates no scratch and passes no raw filename argv' '' "$(cat "$TEST_CENSUS_LOG")"
expect_equal 'assessment --print writes no assessment artifact' '' "$(find "$PROJECT/.loomy" -name assessment.md)"

# A trusted Git-list function can generate a very large census without creating files/indexes. All remaining
# history calls intentionally report no HEAD; no provider, repository mutation or raw filename argv is involved.
# Loomy's hardened git helper (loomy_git) bypasses shell functions, so the trusted list generator is a PATH executable.
mkdir -p "$WORK/gitstub"
cat >"$WORK/gitstub/git" <<'GITSTUB'
#!/bin/bash
while [[ "${1:-}" == -c || "${1:-}" == --no-optional-locks || "${1:-}" == --no-pager ]]; do
  if [[ "$1" == -c ]]; then shift 2; else shift; fi
done
case "${1:-} ${2:-}" in
  'rev-parse --is-inside-work-tree') printf 'true\n' ;;
  'rev-parse --show-toplevel') printf '%s\n' "$TEST_CENSUS_ROOT" ;;
  'ls-files '*)
    case "${TEST_CENSUS_CASE:-large}" in
      large) perl -e 'print "source-$_\.ts\0" for 1..100000' ;;
      path-overflow) perl -e 'print "x" x 4097,"\0"' ;;
      directory-limit) perl -e 'print "dir$_/file.ts\0" for 1..4097' ;;
      directory-bytes) perl -e 'print "d$_", "x" x 250,"/file.ts\0" for 1..1100' ;;
    esac ;;
  *) exit 1 ;;
esac
GITSTUB
chmod 0700 "$WORK/gitstub/git"
export PATH="$WORK/gitstub:$PATH"
export TEST_CENSUS_ROOT="$WORK/census-project"
mkdir -p "$TEST_CENSUS_ROOT"
OUT="$(bash "$REPO/scripts/loomy-assess.sh" --root "$TEST_CENSUS_ROOT" --print)"
expect_has '100,000 filenames stream into exact counters without list capture' "$OUT" 'Files: 100000 · size: LARGE'
for TEST_CENSUS_CASE in path-overflow directory-limit directory-bytes; do
  export TEST_CENSUS_CASE
  RC=0; OUT="$(bash "$REPO/scripts/loomy-assess.sh" --root "$TEST_CENSUS_ROOT" --print 2>&1)" || RC=$?
  expect_equal "census $TEST_CENSUS_CASE fails closed" 1 "$RC"
  expect_has "census $TEST_CENSUS_CASE explains unavailable result" "$OUT" 'filename census exceeds its in-memory limits'
  expect_lacks "census $TEST_CENSUS_CASE emits no partial recommendations" "$OUT" 'For the lead agent'
done
export PATH="${PATH#$WORK/gitstub:}"

printf '# Bounded history/debt rankings and exact refusal boundaries\n'
eval "$(sed -n '/^_assess_ranked_names() {$/,/^}/p' "$REPO/scripts/loomy-assess.sh")"
for OFFSET in -1 0 1; do
  WANT=0; (( OFFSET <= 0 )) || WANT=90
  RC=0; OUT="$(perl -e 'print "x" x (4096+shift),"\0"' -- "$OFFSET" | _assess_ranked_names hot)" || RC=$?
  expect_equal "history name cap offset $OFFSET keeps its exact boundary" "$WANT" "$RC"
  RC=0; OUT="$(perl -e 'printf "p%05d\0",$_ for 1..(65536+shift)' -- "$OFFSET" | _assess_ranked_names hot)" || RC=$?
  expect_equal "history distinct-key cap offset $OFFSET keeps its exact boundary" "$WANT" "$RC"
  RC=0; OUT="$(perl -e '
    my $offset=shift;
    for (0..1023) {print sprintf("%04d",$_),"x" x (4092-($_==1023 && $offset<0 ? 1 : 0)),"\0"}
    print "z\0" if $offset>0;
  ' -- "$OFFSET" | _assess_ranked_names hot)" || RC=$?
  expect_equal "history aggregate-key-byte cap offset $OFFSET keeps its exact boundary" "$WANT" "$RC"
  RC=0; OUT="$(perl -e 'print "file\0",2147483647+shift,"\n"' -- "$OFFSET" | _assess_ranked_names todo)" || RC=$?
  expect_equal "debt counter cap offset $OFFSET keeps its exact boundary" "$WANT" "$RC"
done
RC=0; OUT="$(builtin printf 'a\0002147483646\nb\0001\n' | _assess_ranked_names todo)" || RC=$?
expect_equal 'debt total accepts exactly the counter cap across files' 0 "$RC"
RC=0; OUT="$(builtin printf 'a\0002147483646\nb\0002\n' | _assess_ranked_names todo)" || RC=$?
expect_equal 'debt total rejects overflow across files' 90 "$RC"
RC=0; OUT="$(_assess_ranked_names hot <"$WORK" 2>/dev/null)" || RC=$?
expect_equal 'history reader refuses a failed input descriptor' 91 "$RC"
RC=0; OUT="$(builtin printf 'file\000bad\n' | _assess_ranked_names todo)" || RC=$?
expect_equal 'debt reader refuses malformed counts' 91 "$RC"
RC=0; OUT="$(builtin printf 'file\0003' | _assess_ranked_names todo)" || RC=$?
expect_equal 'debt reader refuses an incomplete record' 91 "$RC"
OUT="$(perl -e 'printf "p%02d\0",$_ for 1..10' | _assess_ranked_names hot |
  perl -MJSON::PP -e 'local $/; print decode_json(<STDIN>)->{TOP}')"
expect_equal 'history retains exactly the highest eight paths in tie order' \
  '`p10` (1), `p09` (1), `p08` (1), `p07` (1), `p06` (1), `p05` (1), `p04` (1), `p03` (1)' "$OUT"
OUT="$(perl -e 'printf "p%d\0%d\n",$_,$_ for 1..7' | _assess_ranked_names todo |
  perl -MJSON::PP -e 'local $/; my $data=decode_json(<STDIN>); print "$data->{TOTAL}:$data->{TOP}"')"
expect_equal 'debt keeps the full total and exactly the highest five paths' \
  '28:`p7` (7), `p6` (6), `p5` (5), `p4` (4), `p3` (3)' "$OUT"

# Exercise the complete assessment history/debt branches without a Git index or commits. Any external sort is
# now forbidden here, including the old author-name sort; the executable wrapper records only a finite code.
builtin printf '%s\n' '#!/usr/bin/env bash' 'printf "external-sort\n" >>"$TEST_CENSUS_LOG"; exit 99' >"$WORK/bin/sort"
# Hardened loomy_git bypasses shell functions: the trusted history generator is a PATH executable.
mkdir -p "$WORK/gitstub2"
cat >"$WORK/gitstub2/git" <<'GITSTUB'
#!/bin/bash
while [[ "${1:-}" == -c || "${1:-}" == --no-optional-locks || "${1:-}" == --no-pager ]]; do
  if [[ "$1" == -c ]]; then shift 2; else shift; fi
done
  case "${1:-} ${2:-}" in
    'rev-parse --is-inside-work-tree') printf 'true\n' ;;
    'rev-parse --show-toplevel') printf '%s\n' "$TEST_CENSUS_ROOT" ;;
    'rev-parse HEAD') printf 'fixture-head\n' ;;
    'ls-files '*) printf 'src/a.ts\000src/b.ts\000src/R2_FILENAME_CANARY.ts\000' ;;
    'rev-list --count') printf '3\n' ;;
    'log --reverse'|'log -1') printf '2026-01-01\n' ;;
    'log -200') printf 'feat: fixture\nfix: fixture\n' ;;
    'log -z')
      if [[ " $* " == *' --format=%aN '* ]]; then
        [[ "${TEST_HISTORY_CASE:-normal}" != authors-read-error ]] || exit 2
        printf 'Author A\000Author B\000Author A\000'
      else
        case "${TEST_HISTORY_CASE:-normal}" in
          hot-read-error) printf 'src/a.ts\000'; exit 2 ;;
          name-overflow) perl -e 'print "x" x 4097,"\0"'; return ;;
        esac
        printf 'src/a.ts\000src/z.ts\000src/b.ts\000src/z.ts\000src/b.ts\000src/z.ts\000src/a.ts\000src/R2_FILENAME_CANARY.ts\000space name.ts\000.loomy/ignored.md\000START.md\000'
      fi ;;
    'shortlog -sn') printf '2\tAuthor A\n1\tAuthor B\n' ;;
    'symbolic-ref --short') printf 'main\n' ;;
    'branch -a') printf '* main\n' ;;
    'grep -I')
      case "${TEST_HISTORY_CASE:-normal}" in todo-read-error) exit 2 ;; no-todos) exit 1 ;; esac
      printf 'src/a.ts\0002\nsrc/b.ts\0002\ncolon:part.ts\0003\n' ;;
    'remote -v'|'status --porcelain'|'ls-tree -r') exit 0 ;;
    *) exit 1 ;;
  esac

GITSTUB
chmod 0700 "$WORK/gitstub2/git"
export PATH="$WORK/gitstub2:$PATH"
: >"$TEST_CENSUS_LOG"
OUT="$(PATH="$WORK/bin:$PATH" bash "$REPO/scripts/loomy-assess.sh" --root "$TEST_CENSUS_ROOT" --print)"
expect_has 'history keeps the exact distinct author count' "$OUT" 'Authors: 2 \(most active: Author A \(2\), Author B \(1\)\)'
expect_has 'history keeps exact counts and reverse-path tie order' "$OUT" 'Most changed files \(180 days\): `src/z.ts` \(3\), `src/b.ts` \(2\), `src/a.ts` \(2\), `src/R2_FILENAME_CANARY.ts` \(1\), `space name.ts` \(1\)'
expect_has 'debt counts and tie order preserve colons in filenames' "$OUT" 'TODO / FIXME / HACK markers: 7 \(`colon:part.ts` \(3\), `src/b.ts` \(2\), `src/a.ts` \(2\)\)'
expect_lacks 'history still excludes Loomy-owned paths' "$OUT" 'ignored.md|`START.md`'
expect_equal 'history/debt use no external sort, regular scratch or raw filename argv' '' "$(cat "$TEST_CENSUS_LOG")"
OUT="$(TEST_HISTORY_CASE=no-todos PATH="$WORK/bin:$PATH" bash "$REPO/scripts/loomy-assess.sh" --root "$TEST_CENSUS_ROOT" --print)"
expect_has 'Git grep no-matches exit preserves the zero-debt result' "$OUT" 'TODO / FIXME / HACK markers: 0'
for TEST_HISTORY_CASE in authors-read-error hot-read-error todo-read-error name-overflow; do
  export TEST_HISTORY_CASE
  RC=0; OUT="$(PATH="$WORK/bin:$PATH" bash "$REPO/scripts/loomy-assess.sh" --root "$TEST_CENSUS_ROOT" --print 2>&1)" || RC=$?
  expect_equal "history/debt $TEST_HISTORY_CASE refuses the whole assessment" 1 "$RC"
  expect_has "history/debt $TEST_HISTORY_CASE explains the unavailable result" "$OUT" 'Assessment unavailable: project metadata'
  expect_lacks "history/debt $TEST_HISTORY_CASE emits no partial recommendation" "$OUT" 'For the lead agent'
done
unset TEST_HISTORY_CASE
export PATH="${PATH#$WORK/gitstub2:}"
printf '# Shell cases: %s passed, %s failed\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
