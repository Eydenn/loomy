#!/usr/bin/env bash
# R2 T1: structural checkpoint generations, historical adoption, durability and usage cursors.
# Synthetic sources only; no provider, tmux or process census.
set -euo pipefail
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="$(mktemp -d /tmp/loomy-content-checkpoints.XXXXXX)"
WORK="$(cd "$WORK" && pwd -P)"
trap 'rm -rf "$WORK"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
export HOME="$WORK/home" XDG_CONFIG_HOME="$WORK/config" CODEX_HOME="$WORK/codex" CLAUDE_CONFIG_DIR="$WORK/claude"
export LOOMY_TEST_GUARD=1 LOOMY_HOME="$REPO" LOOMY_LANG=en NO_COLOR=1 LOOMY_NO_AUTOUPDATE=1 LOOMY_CATALOG_CHECK=0
export PATH="$REPO/tests/stubs:/usr/bin:/bin:/usr/sbin:/sbin"
unset LOOMY_JOURNAL LOOMY_JOURNAL_CONTENT LOOMY_CONTENT_PROJECT LOOMY_JOURNAL_TASKS LOOMY_PROJECT_ROOT LOOMY_NATIVE_NOW LOOMY_FIXTURE_NOW
mkdir -p "$HOME" "$XDG_CONFIG_HOME" "$CODEX_HOME" "$CLAUDE_CONFIG_DIR"
perl "$REPO/tests/fixtures/content-checkpoints.pl" "$REPO" "$WORK"

# R2 T1 display transport: native rows, labels and session logs travel in memory, never through a here-string
# (bash 3.2 backs a here-string with a temporary file); the in-memory helpers behave like the reads they replace.
bash -c '
set -u
source "$1/scripts/lib/journal.sh"
fail() { printf "not ok - %s\n" "$1"; exit 1; }
text=$'"'"'a|b\n\nlast|row'"'"'; out=""; rest="$text"
while ai_next_line rest line; do out="$out[$line]"; done
[[ "$out" == "[a|b][][last|row]" ]] || fail "ai_next_line walks every line, keeping empty ones, without a final newline"
rest=""; ! ai_next_line rest line || fail "ai_next_line stops on empty text"
ai_split_pipe "a|b|c|d e|f" w x y z; [[ "$w,$x,$y,$z" == "a,b,c,d e|f" ]] || fail "the last variable takes the rest"
ai_split_pipe "a|b" w x y; [[ "$w,$x,$y" == "a,b," ]] || fail "missing fields are empty"
ai_split_pipe "|b" w x; [[ "$w,$x" == ",b" ]] || fail "leading empty field kept"
printf "ok - in-memory line helpers keep read semantics\n"
' _ "$REPO"
for f in scripts/loomy-status.sh scripts/loomy-tree.sh; do
  if grep -nE '<<<"\$(native_row|sl|rows|nsrow|log_rows)"' "$REPO/$f" >/dev/null; then echo "not ok - $f still feeds native rows or session logs through a here-string"; exit 1; fi
done
printf 'ok - native rows, labels and session logs use no here-string in the status and tree views\n'

# R2 T1 fix (H2): a non-ASCII transcript root records its usage events and advances its cursor (no endless "deferred").
uhome="$WORK/h$(printf '\303\266')me"; uproj="$WORK/uproj"
mkdir -p "$uhome/.claude/projects/x" "$uproj/.loomy/logs"; chmod 700 "$uproj/.loomy" "$uproj/.loomy/logs"
perl -e 'require $ARGV[0]; my $p=Loomy::ContentPolicy::defaults(); print "$_=$p->{$_}\n" for sort keys %$p;' "$REPO/scripts/lib/content-policy.pl" >"$uproj/.loomy/logs/content-policy.conf"
chmod 600 "$uproj/.loomy/logs/content-policy.conf"; perl "$REPO/scripts/lib/policy-record.pl" record "$uproj"
utr="$uhome/.claude/projects/x/t.jsonl"
printf '{"type":"assistant","message":{"id":"msg_u1","model":"claude-haiku-5-5","usage":{"input_tokens":10,"cache_creation_input_tokens":0,"cache_read_input_tokens":0,"output_tokens":5}}}\n' >"$utr"
usage_run() { HOME="$uhome" bash -c 'source "$1/scripts/lib/models.sh"; source "$1/scripts/lib/journal.sh"; ai_price_long_list() { :; }; ai_price() { printf "1 2 .1"; }; ai_usage_record "$2" "$3" lead' _ "$REPO" "$uproj" "$utr" 2>&1; }
out="$(usage_run)"
[[ "$out" != *deferred* ]] || { echo "not ok - non-ASCII transcript root: usage deferred: $out"; exit 1; }
n="$(grep -c '"type":"usage"' "$uproj/.loomy/logs/events.jsonl" || true)"
[[ "$n" == 1 ]] || { echo "not ok - non-ASCII transcript root records one usage event (got $n)"; exit 1; }
printf '{"type":"assistant","message":{"id":"msg_u2","model":"claude-haiku-5-5","usage":{"input_tokens":10,"cache_creation_input_tokens":0,"cache_read_input_tokens":0,"output_tokens":5}}}\n' >>"$utr"
out="$(usage_run)"
[[ "$out" != *deferred* ]] || { echo "not ok - non-ASCII transcript root: second batch deferred: $out"; exit 1; }
n="$(grep -c '"type":"usage"' "$uproj/.loomy/logs/events.jsonl" || true)"
[[ "$n" == 2 ]] || { echo "not ok - non-ASCII transcript root records the second batch (got $n)"; exit 1; }
out="$(usage_run)"; n="$(grep -c '"type":"usage"' "$uproj/.loomy/logs/events.jsonl" || true)"
[[ "$n" == 2 ]] || { echo "not ok - an unchanged transcript records nothing more (got $n)"; exit 1; }
printf 'ok - non-ASCII transcript root: usage recorded once per batch, no deferral\n'

# R2 T1 fix (M1/F4): a transcript outside the approved roots (here, next to the project) is still counted once, under a
# digest key, across batches and calls; a second transcript directory never loses or double counts the first.
otr="$WORK/outside-t.jsonl"; otr2="$WORK/outside2/t2.jsonl"; mkdir -p "$WORK/outside2"
line() { printf '{"type":"assistant","message":{"id":"msg_%s","model":"claude-haiku-5-5","usage":{"input_tokens":10,"cache_creation_input_tokens":0,"cache_read_input_tokens":0,"output_tokens":5}}}\n' "$1"; }
usage_for() { HOME="$uhome" bash -c 'source "$1/scripts/lib/models.sh"; source "$1/scripts/lib/journal.sh"; ai_price_long_list() { :; }; ai_price() { printf "1 2 .1"; }; ai_usage_record "$2" "$3" lead' _ "$REPO" "$uproj" "$1" 2>&1; }
count_usage() { grep -c '"type":"usage"' "$uproj/.loomy/logs/events.jsonl" || true; }
base="$(count_usage)"
line o1 >"$otr"; line p1 >"$otr2"
usage_for "$otr" >/dev/null; usage_for "$otr2" >/dev/null
[[ "$(count_usage)" == "$(( base + 2 ))" ]] || { echo "not ok - two out-of-root transcripts are each counted once"; exit 1; }
line o2 >>"$otr"; usage_for "$otr" >/dev/null; usage_for "$otr2" >/dev/null; usage_for "$otr" >/dev/null
[[ "$(count_usage)" == "$(( base + 3 ))" ]] || { echo "not ok - a later batch of one out-of-root transcript is counted once, the other is not recounted (got $(( $(count_usage) - base )))"; exit 1; }
grep -q '^sha256:' "$uproj/.loomy/logs/structural-v1/usage.idx" || { echo "not ok - out-of-root transcripts are kept under digest keys"; exit 1; }
! grep -q 'outside' "$uproj/.loomy/logs/structural-v1/usage.idx" || { echo "not ok - no out-of-root path is stored"; exit 1; }
printf 'ok - out-of-root transcripts are counted once under digest keys, without loss or double count\n'

# R2 T1 fix (F6): a corrupt historical offset far above the transcript length must not silence usage recording.
htr="$uhome/.claude/projects/x/hist.jsonl"; line h1 >"$htr"
printf '%s\t%s\n' "$htr" 99999999999 >>"$uproj/.loomy/logs/usage.idx"; chmod 600 "$uproj/.loomy/logs/usage.idx"
base="$(count_usage)"; out="$(usage_for "$htr")"
[[ "$(count_usage)" == "$(( base + 1 ))" ]] || { echo "not ok - a huge historical offset silences usage recording: $out"; exit 1; }
[[ "$out" == *"historical offset above the transcript length was ignored"* ]] || { echo "not ok - the ignored historical offset is reported: $out"; exit 1; }
out="$(usage_for "$htr")"; [[ "$(count_usage)" == "$(( base + 1 ))" ]] || { echo "not ok - the ignored offset is not counted twice"; exit 1; }
printf 'ok - a historical offset above the transcript line count is ignored, reported, and nothing is counted twice\n'

# R2 T1 fix (lead 4): validating a pure-ASCII path loads no codec (cold-start CPU); non-ASCII is still decoded strictly.
perl -e 'require $ARGV[0]; for my $p ("/a/b/c.jsonl","/tmp/x y/z") {die "ascii rejected: $p" unless Loomy::ContentPolicy::_checkpoint_decode_path($p) eq $p}
  die "Encode loaded for ASCII paths" if exists $INC{"Encode.pm"};
  for my $p ("rel","/","/a/./b","/a//b","/a/../b","/a\tb","/a\nb","/".("x" x 4100)) {die "accepted: ".substr($p,0,20) if Loomy::ContentPolicy::_checkpoint_decode_path($p)}
  die "Encode loaded by rejections" if exists $INC{"Encode.pm"};
  my $d=Loomy::ContentPolicy::_checkpoint_decode_path("/h\xc3\xb6me"); die "non-ASCII not decoded" unless defined $d && $d eq "/h\x{f6}me";
  die "invalid UTF-8 accepted" if Loomy::ContentPolicy::_checkpoint_decode_path("/h\xffme");
  die "long non-ASCII accepted" if Loomy::ContentPolicy::_checkpoint_decode_path("/".("\xc3\xb6" x 2100));
  die "surrogate-range bytes accepted" if Loomy::ContentPolicy::_checkpoint_decode_path("/\xed\xa0\x80");' "$REPO/scripts/lib/content-policy.pl" || { echo "not ok - ASCII fast path of the checkpoint path decoder"; exit 1; }
printf 'ok - the checkpoint path decoder loads no codec for pure-ASCII paths and keeps its strict rules\n'

# R2 T1 fix2 (R2/S3): the pre-read and the committer share one reader, so a historical usage.idx that the reader refuses
# (hard-linked, symlinked, oversize, a FIFO swapped in) can never make them disagree: usage keeps recording, never blocks.
two_lines() { line "$1a"; line "$1b"; }
hist_case() {
  local name="$1" make="$2" tr="$uhome/.claude/projects/x/hist-$1.jsonl" hist="$uproj/.loomy/logs/usage.idx" before out
  two_lines "$name" >"$tr"; rm -f "$hist" "$hist.other"
  # shellcheck disable=SC2086
  $make "$hist" "$tr"
  before="$(count_usage)"
  out="$(perl -e 'alarm 20; exec @ARGV' bash -c 'source "$1/scripts/lib/models.sh"; source "$1/scripts/lib/journal.sh"; ai_price_long_list() { :; }; ai_price() { printf "1 2 .1"; }; HOME="$2" ai_usage_record "$3" "$4" lead' _ "$REPO" "$uhome" "$uproj" "$tr" 2>&1)" || { echo "not ok - $name historical usage index: recording failed or blocked: $out"; exit 1; }
  [[ "$(count_usage)" == "$(( before + 1 ))" ]] || { echo "not ok - $name historical usage index silences usage recording: $out"; exit 1; }
  grep -q "\"messages\":2" "$uproj/.loomy/logs/events.jsonl" || { echo "not ok - $name: both lines are counted"; exit 1; }
  rm -f "$hist" "$hist.other"; printf 'ok - %s historical usage index: usage keeps recording\n' "$name"
}
mk_hard() { printf '%s\t1\n' "$2" >"$1"; chmod 600 "$1"; ln "$1" "$1.other"; }
mk_big() { printf '%s\t1\n' "$2" >"$1"; chmod 600 "$1"; perl -e 'truncate($ARGV[0],40*1024*1024) or die' "$1"; }
mk_fifo() { perl -MPOSIX -e 'POSIX::mkfifo($ARGV[0],0600) or die' "$1"; }
# A symlinked usage.idx is refused earlier, by the journal preparation itself (main's rule, journal.sh), and is covered in the
# Perl fixture; the cases below pass journal preparation and used to disagree between the awk pre-read and the Perl committer.
hist_case hardlinked mk_hard; hist_case oversize mk_big; hist_case fifo mk_fifo

# R2 T1 fix3 (R5): the usage reader does not judge the store directory mode, so a group-writable structural-v1 that the
# committer's preparation repairs can never make the pre-read return 0 and count a message twice.
gtr="$uhome/.claude/projects/x/gw.jsonl"; line g1 >"$gtr"
base="$(count_usage)"; usage_for "$gtr" >/dev/null
chmod 775 "$uproj/.loomy/logs/structural-v1"; line g2 >>"$gtr"; usage_for "$gtr" >/dev/null
[[ "$(count_usage)" == "$(( base + 2 ))" ]] || { echo "not ok - a group-writable store directory changed the number of usage events (got $(( $(count_usage) - base )))"; exit 1; }
[[ "$(grep '"type":"usage"' "$uproj/.loomy/logs/events.jsonl" | tail -n 1)" == *'"messages":1,'* ]] || { echo "not ok - a group-writable store directory double counted the first message in the second batch"; exit 1; }
usage_for "$gtr" >/dev/null; [[ "$(count_usage)" == "$(( base + 2 ))" ]] || { echo "not ok - nothing more is counted afterwards"; exit 1; }
printf 'ok - a group-writable usage store directory never double counts\n'

# R2 P22 fix: the pure-Perl JSON path (no JSON::XS, as on the Linux CI image) is exercised on every host. The whole Perl
# fixture runs with JSON::XS hidden, and the stored bytes of four workloads are identical on both paths.
HW="$(mktemp -d /tmp/loomy-content-checkpoints-pp.XXXXXX)"; HW="$(cd "$HW" && pwd -P)"; chmod 700 "$HW"
LOOMY_TEST_HIDE_XS=1 perl "$REPO/tests/fixtures/content-checkpoints.pl" "$REPO" "$HW" >"$HW/pp-fixture.out" 2>&1 || { tail -20 "$HW/pp-fixture.out"; echo "not ok - checkpoint fixture with JSON::XS hidden"; exit 1; }
grep -q 'JSON::XS hidden' "$HW/pp-fixture.out" || { echo "not ok - the fixture really ran with JSON::XS hidden"; exit 1; }
printf 'ok - the checkpoint fixture passes with JSON::XS hidden (pure-Perl JSON path)\n'
for wl in small calls-1k paginated-missing shards-64; do
  perl "$REPO/tests/fixtures/content-checkpoints-parity.pl" "$REPO" "$HW" "$wl" >"$HW/xs-$wl.out" 2>&1 || { cat "$HW/xs-$wl.out"; echo "not ok - $wl workload (JSON::XS path)"; exit 1; }
  LOOMY_TEST_HIDE_XS=1 perl "$REPO/tests/fixtures/content-checkpoints-parity.pl" "$REPO" "$HW" "$wl" >"$HW/pp-$wl.out" 2>&1 || { cat "$HW/pp-$wl.out"; echo "not ok - $wl workload (pure-Perl path)"; exit 1; }
  cmp -s "$HW/xs-$wl.out" "$HW/pp-$wl.out" || { diff "$HW/xs-$wl.out" "$HW/pp-$wl.out" | head; echo "not ok - $wl stored bytes differ between the JSON::XS and pure-Perl paths"; exit 1; }
  [[ "$(wc -l <"$HW/pp-$wl.out")" -ge 6 ]] || { echo "not ok - $wl produced no digests"; exit 1; }
  printf 'ok - %s: stored bytes after adopt and four saves are identical with and without JSON::XS\n' "$wl"
done
