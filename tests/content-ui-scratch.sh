#!/usr/bin/env bash
# Hermetic CONTENT R2 setup/UI/triage/census checks. Trusted stubs only; no provider, network or process census.
# shellcheck disable=SC2034  # typed setup values are consumed by the extracted production function
set -euo pipefail
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MODE="${1:---all}"
case "$MODE" in --all|--shell-only) ;; *) printf 'usage: %s [--all|--shell-only]\n' "$0" >&2; exit 2 ;; esac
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
git() {
  case "${1:-} ${2:-}" in
    'rev-parse --is-inside-work-tree') builtin printf 'true\n' ;;
    'rev-parse --show-toplevel') builtin printf '%s\n' "$TEST_CENSUS_ROOT" ;;
    'ls-files '*)
      case "${TEST_CENSUS_CASE:-large}" in
        large) perl -e 'print "source-$_\.ts\0" for 1..100000' ;;
        path-overflow) perl -e 'print "x" x 4097,"\0"' ;;
        directory-limit) perl -e 'print "dir$_/file.ts\0" for 1..4097' ;;
        directory-bytes) perl -e 'print "d$_", "x" x 250,"/file.ts\0" for 1..1100' ;;
      esac ;;
    *) return 1 ;;
  esac
}
export -f git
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
unset -f git
printf '# Shell cases: %s passed, %s failed\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
