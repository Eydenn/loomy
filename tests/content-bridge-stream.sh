#!/usr/bin/env bash
# R2-T2 synthetic checks; no provider quota, process census or tmux server.
set -euo pipefail
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MODE="${1:---all}"
case "$MODE" in --all|--static-only|--unit-only|--require-integration) ;; *) printf 'usage: %s [--all|--static-only|--unit-only|--require-integration]\n' "$0" >&2; exit 2 ;; esac
if [[ "${2:-}" != --isolated ]]; then
  exec env -i PATH=/usr/bin:/bin:/usr/sbin:/sbin LC_ALL=C \
    /bin/bash "$REPO/tests/content-bridge-stream.sh" "$MODE" --isolated
fi
umask 077
WORK="$(mktemp -d /tmp/loomy-content-bridge.XXXXXX)"
WORK="$(cd "$WORK" && pwd -P)"
CHILD=""
cleanup() {
  if [[ -n "$CHILD" ]]; then kill -TERM "$CHILD" 2>/dev/null || true; wait "$CHILD" 2>/dev/null || true; fi
  rm -rf "$WORK"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP
export HOME="$WORK/home" XDG_CONFIG_HOME="$WORK/config" XDG_STATE_HOME="$WORK/state"
export XDG_CACHE_HOME="$WORK/cache" XDG_RUNTIME_DIR="$WORK/runtime" TMPDIR="$WORK/tmp"
export CODEX_HOME="$WORK/codex" CLAUDE_CONFIG_DIR="$WORK/claude"
export LOOMY_HOME="$REPO" LOOMY_LANG=en LOOMY_UI_LANG=en NO_COLOR=1
export LOOMY_NO_AUTOUPDATE=1 LOOMY_NO_REPAIR=1 LOOMY_CATALOG_CHECK=0 LOOMY_START_WATCH=0
export LOOMY_TEST_GUARD=1 LOOMY_TEST_STUBS="$REPO/tests/stubs"
export LOOMY_CODEX_BIN="$REPO/tests/stubs/codex" LOOMY_TEST_GUARD_LOG="$WORK/guard.log"
export PATH="$REPO/tests/stubs:/usr/bin:/bin:/usr/sbin:/sbin"
mkdir -p "$HOME" "$XDG_CONFIG_HOME/loomy" "$XDG_STATE_HOME" "$XDG_CACHE_HOME" \
  "$XDG_RUNTIME_DIR" "$TMPDIR" "$CODEX_HOME" "$CLAUDE_CONFIG_DIR" "$WORK/project/.loomy"
printf 'plan_claude=pro\nplan_codex=business\n' >"$XDG_CONFIG_HOME/loomy/config"

printf '# Static bridge transport and cleanup contract\n'
perl - "$REPO" <<'PERL'
use strict;
use warnings;
use Test::More;
my $repo=shift;
open my $shared,'<',"$repo/scripts/lib/usage.sh" or die $!;
my $lifecycle=do {local $/; <$shared>};
for my $provider (qw(claude codex)) {
  my $file="$repo/scripts/loomy-delegate-$provider.sh";
  open my $fh,'<',$file or die $!;
  my $source=do {local $/; <$fh>};
  my $boundary="$source\n$lifecycle";
  unlike($source,qr/<</,"$provider: no here-string or here-document");
  unlike($lifecycle,qr/<</,"$provider: shared lifecycle has no here-string or here-document");
  like($boundary,qr/ulimit\s+-c\s+0/,"$provider: core dumps disabled");
  like($boundary,qr/export\s+-n\s+TMPDIR/,"$provider: inherited TMPDIR export removed");
  like($boundary,qr/trap\s+['"]{2}\s+(?:PIPE\s+XFSZ|XFSZ\s+PIPE)/,
       "$provider: PIPE and XFSZ enter checked-write failure paths");
  for my $signal (qw(EXIT INT TERM HUP QUIT ALRM USR1 USR2)) {
    like($boundary,qr/^\s*trap\s+[^\n]*\b$signal\b/m,"$provider: $signal cleanup installed");
  }
  unlike($source,qr/\bmktemp\b/,"$provider: no separate incidental spool allocator");
  unlike($source,qr/^\s*exec\s+(?:claude|["']?\$CODEX\b)/m,
         "$provider: trap owner does not exec a provider");
}
done_testing;
PERL
[[ "$MODE" != --static-only ]] || exit 0

printf '# Bounded stdin classification and review contract\n'
# shellcheck source=../scripts/lib/models.sh
source "$REPO/scripts/lib/models.sh"
check_equal() {
  local label="$1" expected="$2" got="$3"
  if [[ "$expected" == "$got" ]]; then printf 'ok %s\n' "$label"
  else printf 'not ok %s (expected %s; got %s)\n' "$label" "$expected" "$got" >&2; exit 1; fi
}
check_equal 'quota refusal classified through stdin' saturated \
  "$(printf '%s' 'workspace_member_credits_depleted' | ai_model_error_class_stdin)"
check_equal 'model refusal classified through stdin' model \
  "$(printf '%s' 'model_not_found' | ai_model_error_class_stdin)"
check_equal 'transport failure keeps ordinary error class' other \
  "$(printf '%s' 'network connection failed' | ai_model_error_class_stdin)"
check_equal 'missing TRIED preserves blocked and flags incomplete review' \
  ',"format":"structured","outcome":"blocked","review":"incomplete"' \
  "$(printf 'STATUS: blocked\nSUMMARY: synthetic result\nFINDINGS:\n- none\nNEXT: inspect\n' | ai_result_json_stdin reviewer)"
check_equal 'TRIED evidence preserves partial without incomplete flag' \
  ',"format":"structured","outcome":"partial"' \
  "$(printf 'STATUS: partial\nSUMMARY: synthetic result\nFINDINGS:\n- none\nTRIED:\n- parser limits -> passed\nNEXT: inspect\n' | ai_result_json_stdin security)"
check_equal 'concrete findings do not require TRIED' \
  ',"format":"structured","outcome":"done"' \
  "$(printf 'STATUS: done\nSUMMARY: synthetic result\nFINDINGS:\n- [low] a:1 evidence\nNEXT: inspect\n' | ai_result_json_stdin reviewer)"
check_equal 'unformatted result remains explicit' ',"format":"structured","outcome":"unformatted"' \
  "$(printf 'ordinary result without fields' | ai_result_json_stdin reviewer)"

printf '# Production parser and scratch unit fixtures\n'
perl "$REPO/tests/fixtures/content-bridge-stream.pl" "$REPO" "$WORK/unit"
[[ "$MODE" != --unit-only ]] || exit 0

# The current candidate requires observable exit status for every lease/writer.
# Bash 3.2 cannot wait for process-substitution PIDs; fail this release gate
# explicitly, even when the parser tests above pass in a restricted venue.
printf '# Required shell child-status gate\n'
wait_status=0
/bin/bash -c 'exec 9< <(printf "ready\n"); owned=$!; IFS= read -r ready <&9; exec 9<&-; wait "$owned"' \
  >"$WORK/wait.out" 2>"$WORK/wait.err" || wait_status=$?
if (( wait_status != 0 )); then
  printf 'not ok required Bash cannot wait for the candidate lease/writer children (exit %s)\n' "$wait_status" >&2
  cat "$WORK/wait.err" >&2
  printf '# NOT INTEGRABLE: replace the lifecycle process transport after lead review\n' >&2
  exit 1
fi

# No forged identity environment is accepted to make a restricted test venue
# look native. A blocked identity probe must refuse before the trusted stub.
cd "$WORK/project"
export STUB_LOG="$WORK/provider-calls" STUB_STREAM_BYTES=0
status=0
bash "$REPO/scripts/loomy-delegate-codex.sh" reviewer 'synthetic lease preflight' \
  >"$WORK/preflight.out" 2>"$WORK/preflight.err" || status=$?
if (( status != 0 )); then
  if grep -Fq 'Execution scratch could not be created safely; delegation not started.' "$WORK/preflight.err" \
     && [[ ! -s "$STUB_LOG" && ! -s "$WORK/preflight.out" ]]; then
    printf 'ok restricted native identity fails closed before provider launch\n'
    printf '# NOT RUN: native lease, signals, KILL/reaping, handover and bridge RSS matrix; identity probes unavailable\n'
    [[ "$MODE" != --require-integration ]] || exit 1
    exit 0
  fi
  cat "$WORK/preflight.err" >&2
  printf 'not ok unexpected bridge preflight failure (exit %s)\n' "$status" >&2
  exit 1
fi
printf '# Native bridge bytes, capture, usage, cleanup and RSS matrix\n'
python3 "$REPO/tests/bench/content-scratch.py"
[[ ! -s "$LOOMY_TEST_GUARD_LOG" ]]
