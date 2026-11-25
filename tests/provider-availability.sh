#!/usr/bin/env bash
# shellcheck disable=SC2016  # Single-quoted programs expand in the child Bash.
# Provider availability regressions, isolated from real accounts and without network/tokens.
set -uo pipefail
TEST_RESTRICTED=0
[[ "${1:-}" != --restricted ]] || TEST_RESTRICTED=1
umask 077
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"
WORK="$(mktemp -d "/tmp/loomy-provider-tests.XXXXXX")"
# shellcheck source=lib/guard.sh
source "$REPO/tests/lib/guard.sh"
if (( TEST_RESTRICTED )); then
  test_guard_exit() {
    local status="$1"
    (( BASH_SUBSHELL == 0 )) || return 0
    trap - EXIT
    [[ ! -s "$LOOMY_TEST_GUARD_LOG" ]] || status=1
    rm -rf "$WORK"
    printf 'NOT VERIFIED: full bridge suite and shared process/tmux census (restricted venue).\n' >&2
    (( status != 0 )) || status=77
    exit "$status"
  }
fi
# shellcheck source=lib/content-grant.sh
source "$REPO/tests/lib/content-grant.sh"
for v in $(env | sed -nE 's/^((LOOMY|AI|DELEGATE|STUB)_[A-Z0-9_]*|CLAUDE_PROJECT_DIR|CODEX_HOME)=.*/\1/p'); do case "$v" in LOOMY_TEST_GUARD|LOOMY_TEST_STUBS|LOOMY_TEST_GUARD_LOG) continue ;; esac; unset "$v"; done
# All current wall-clock reads share STUB_NOW; monotonic timeout clocks stay real.
unset LOOMY_NATIVE_NOW
mkdir -p "$WORK/bin" "$WORK/clock" "$WORK/tmp" "$WORK/home" "$WORK/config/loomy" "$WORK/project/.loomy" "$WORK/codex/sessions"
export HOME="$WORK/home" XDG_CONFIG_HOME="$WORK/config" CODEX_HOME="$WORK/codex" TMPDIR="$WORK/tmp"
export PATH="$WORK/bin:$HERE/stubs:/usr/bin:/bin:/usr/sbin:/sbin" LOOMY_CODEX_BIN="$HERE/stubs/codex"
export LOOMY_HOME="$REPO" LOOMY_LANG=en NO_COLOR=1 LOOMY_CATALOG_CHECK=0 LOOMY_NO_AUTOUPDATE=1 LOOMY_START_WATCH=0
export TZ=UTC
export STUB_LOG="$WORK/calls" STUB_NOW=1791885600
cat >"$WORK/bin/date" <<'DATE'
#!/usr/bin/env bash
for arg in "$@"; do case "$arg" in -r|-d|-f) exec /bin/date "$@" ;; esac; done
case "$(/usr/bin/uname -s)" in
  Darwin) exec /bin/date -r "${STUB_NOW:?}" "$@" ;;
  *) exec /bin/date -d "@${STUB_NOW:?}" "$@" ;;
esac
DATE
chmod +x "$WORK/bin/date"
cat >"$WORK/clock/LoomyProviderClock.pm" <<'PERL'
package LoomyProviderClock;
BEGIN {
  no warnings 'redefine';
  *CORE::GLOBAL::time=sub () {0+$ENV{STUB_NOW}};
  *CORE::GLOBAL::gmtime=sub (;$) {@_ ? CORE::gmtime($_[0]) : CORE::gmtime($ENV{STUB_NOW})};
  *CORE::GLOBAL::localtime=sub (;$) {@_ ? CORE::localtime($_[0]) : CORE::localtime($ENV{STUB_NOW})};
  require Time::HiRes;
  *Time::HiRes::time=sub () {0+$ENV{STUB_NOW}};
}
1;
PERL
export PERL5OPT="-I$WORK/clock -MLoomyProviderClock"
cd "$WORK/project" || exit 1
PASS=0; FAIL=0; OUT="$WORK/out"
ok() { PASS=$(( PASS + 1 )); printf '  ✓ %s\n' "$1"; }
ko() { FAIL=$(( FAIL + 1 )); printf '  ✗ %s\n' "$1"; tail -12 "$OUT"; }
run() { local d="$1"; shift; if "$@" >"$OUT" 2>&1; then ok "$d"; else ko "$d (code $?)"; fi; }
fails() { local d="$1" want="$2"; shift 2; "$@" >"$OUT" 2>&1; local got=$?; if [[ "$got" == "$want" ]]; then ok "$d"; else ko "$d (code $got, expected $want)"; fi; }
has() { if grep -qE -- "$2" "$OUT"; then ok "$1"; else ko "$1"; fi; }
file_has() { if grep -qE -- "$3" "$2" 2>/dev/null; then ok "$1"; else ko "$1"; fi; }
event_has() {
  local title="$1" path="$2" predicate="$3"
  if perl -MJSON::PP -e '
    my $predicate=shift; my $found=0;
    while (<>) {
      my $e=eval {decode_json($_)}; next unless ref($e) eq "HASH";
      local $_=$e; my $match=eval $predicate; die $@ if $@; $found=1 if $match;
    }
    exit($found ? 0 : 1);
  ' "$predicate" "$path"; then ok "$title"; else ko "$title"; fi
}
no_ko() { ! grep -q '=ko' "$XDG_CONFIG_HOME/loomy/models.state" 2>/dev/null; }
reset_case() {
  rm -f "$XDG_CONFIG_HOME"/loomy/* "$WORK/project/.loomy/logs/events.jsonl" "$WORK/project/.loomy/logs/content-policy.conf" "$CODEX_HOME/sessions/quota.jsonl"
  printf 'plan_claude=pro\nplan_codex=business\n' >"$XDG_CONFIG_HOME/loomy/config"
  : >"$STUB_LOG"
  unset STUB_CODEX_CREDITS_DEPLETED STUB_CODEX_ERROR STUB_CODEX_ERROR_EXIT STUB_CLAUDE_ERROR STUB_UNKNOWN_MODELS STUB_FAIL STUB_CODEX_TEXT STUB_CODEX_NONFATAL STUB_CLAUDE_TEXT STUB_CLAUDE_RESULT_ERROR STUB_CLAUDE_ERROR_EXIT STUB_WRITE STUB_SLEEP LOOMY_MODEL_PROBE_TIMEOUT
}
allow_results() { test_content_grant "$REPO" "$WORK/project"; }
resume_matches() {
  python3 - "$WORK/project" "$@" <<'PYRESUME'
import json, pathlib, sys
p=pathlib.Path(sys.argv[1])/'.loomy/memory'
role, provider, model, effort, sandbox, why, task=sys.argv[2:]
for f in (p/'receipts-v1').glob('*.json'):
 r=json.loads(f.read_text())
 if r['status']!='paused' or 'result_ref' not in r: continue
 b=json.loads((p/f'private-results-v1/{r["id"]}.json').read_text())
 d=b['resume']
 if b['task']!=task: continue
 assert (d['role'],d['provider'],d['model'],d['effort'],d['sandbox'])==(role,provider,model,effort,sandbox), d
 assert d['options']['why']==why and 'Resume:' not in json.dumps(b)
 break
else: raise AssertionError('authorized paused result missing')
PYRESUME
}
bridge() { bash "$REPO/scripts/loomy-delegate-$1.sh" reviewer "bounded review"; }
journal="$WORK/project/.loomy/logs/events.jsonl"

if (( TEST_RESTRICTED )); then
  reset_case
  # These guarded provider doubles exercise the real bounded, scratch-free probe.
  # Native scratch identity and the full bridge lifecycle are separate gates.
  for family in claude codex; do
    model=claude-sonnet-5-5; [[ "$family" != codex ]] || model=gpt-6.2-sol
    run "$family bounded probe accepts complete OK framing" bash -c 'source "$1/scripts/lib/models.sh"; ai_model_probe "$2" "$3"' _ "$REPO" "$family" "$model"
    fails "$family unknown model probe fails without model-state writes" 1 env STUB_UNKNOWN_MODELS="$model" bash -c 'source "$1/scripts/lib/models.sh"; ai_model_probe "$2" "$3"' _ "$REPO" "$family" "$model"
    run "$family large probe stays bounded and fails closed" env STUB_STREAM_BYTES=1048576 bash -c 'source "$1/scripts/lib/models.sh"; ! ai_model_probe "$2" "$3"; (( ${#AI_PROBE_OUTPUT} <= 65536 )); [[ "$AI_PROBE_STATUS" == 125 ]]' _ "$REPO" "$family" "$model"
    run "$family timeout returns 124 and reaps its known provider" env STUB_SLEEP=3 LOOMY_MODEL_PROBE_TIMEOUT=1 STUB_PID_FILE="$WORK/probe-$family.pid" bash -c 'source "$1/scripts/lib/models.sh"; ! ai_model_probe "$2" "$3"; [[ "$AI_PROBE_STATUS" == 124 ]]; read -r pid <"$4"; ! kill -0 "$pid" 2>/dev/null' _ "$REPO" "$family" "$model" "$WORK/probe-$family.pid"
  done
  run 'Codex probe does not request a result-file spool' bash -c '! grep -Eq "(^|[[:space:]])-o([[:space:]]|$)" "$1"' _ "$STUB_LOG"
  run 'probe calls leave model state and delegation journal absent' bash -c '[[ ! -e "$1/loomy/models.state" && ! -e "$2" ]]' _ "$XDG_CONFIG_HOME" "$journal"
  printf '\nBounded provider probe assertions: %s passed, %s failed; full bridge suite not run.\n' "$PASS" "$FAIL"
  (( FAIL == 0 )) || exit 1
  exit 77
fi

reset_case
export STUB_CODEX_CREDITS_DEPLETED=1
run 'credits depleted hands role to Claude' bridge codex
run 'credits never writes ko' no_ko
file_has 'one Codex call only' "$STUB_LOG" '^codex.*-m.gpt-6.2-sol'
file_has 'Claude gets the routed model' "$STUB_LOG" '--model.claude-sonnet-5-5'
file_has 'handover has a terminal event' "$journal" '"status":"handed_over"'
event_has 'successful other provider has failover metadata' "$journal" '$_->{type} eq "delegation" && ($_->{status}//"") eq "ok" && ($_->{failover_from}//"") eq "codex"'
run 'same-second handover has distinct lifecycle IDs' bash -c '[[ $(sed -n "s/.*\"id\":\"\([^\"]*\).*/\1/p" "$1" | sort -u | wc -l | tr -d " ") == 2 ]]' _ "$journal"

reset_case
export STUB_CODEX_ERROR='You have hit your usage limit' STUB_CLAUDE_ERROR='rate_limit_error: usage limit reached retry_after: 600'
fails 'two real refusals pause after one handover' 75 bridge codex
has 'pause is explicit' 'PAUSED: provider claude'
run 'neither provider poisons model cache' no_ko
event_has 'pause carries outcome and expected reset' "$journal" '$_->{type} eq "delegation" && ($_->{status}//"") eq "paused" && ($_->{outcome}//"") eq "waiting_for_reset" && ($_->{resume_at}//0)==1791885900'
run 'exactly two calls, no same-provider retry' bash -c '[[ $(grep -Ec "^(codex.*exec|claude.*-p)" "$STUB_LOG") == 2 ]]'

for variant in 'Your workspace is out of credits' 'insufficient credits' 'You are out of credits' 'Credit balance is too low' 'HTTP 402 Payment Required' 'billing_hard_limit_reached: check your billing details' 'insufficient_quota' 'You have exhausted your credits' 'You exhausted the credits'; do
  reset_case
  export STUB_CODEX_ERROR="$variant" STUB_CLAUDE_ERROR="$variant"
  fails "credits variant '$variant' exits 69, never 75" 69 bridge codex
  has "credits message is action-first ($variant)" 'OUT OF CREDITS: provider claude'
  event_has "credits event has outcome credits and no resume_at ($variant)" "$journal" '$_->{type} eq "delegation" && ($_->{outcome}//"") eq "credits" && !exists($_->{resume_at})'
  run "credits never writes ko ($variant)" no_ko
  run "credits makes no same-provider retry ($variant)" bash -c '[[ $(grep -Ec "^(codex.*exec|claude.*-p)" "$STUB_LOG") == 2 ]]'
done
reset_case
export STUB_CODEX_ERROR='Your workspace is out of credits' STUB_CLAUDE_ERROR='Credit balance is too low'
fails 'both providers out of credits: Claude bridge alone also exits 69' 69 bridge claude
reset_case
export STUB_CODEX_ERROR='Your workspace is out of credits'
run 'Codex credits hands role to Claude once' bridge codex
file_has 'credits handover has a terminal event' "$journal" '"status":"handed_over"'
reset_case
export STUB_CODEX_ERROR='You have hit your usage limit. Try again in 10 minutes' STUB_CLAUDE_ERROR='usage limit reached retry_after: 600'
fails 'rate limits on both providers still pause with 75' 75 bridge codex

reset_case
export STUB_CLAUDE_ERROR='usage limit reached'
run 'Claude refusal hands role to Codex' bridge claude
run 'Claude quota refusal never writes ko' no_ko
file_has 'reverse failover uses Codex current model' "$STUB_LOG" '^codex.*-m.gpt-6.2-sol'

reset_case
printf 'five_hour_pct=100\nfive_hour_reset=1791886500\n' >"$XDG_CONFIG_HOME/loomy/claude-limits"
printf '%s\n' '{"rate_limits":{"primary":{"window_minutes":300,"used_percent":100,"resets_at":1791886200},"secondary":{"window_minutes":10080,"used_percent":100,"resets_at":1791886800}}}' >"$CODEX_HOME/sessions/quota.jsonl"
fails 'both quota readings pause before any CLI call' 75 bridge codex
file_has 'resume waits for all blocked windows of earliest provider' "$journal" '"resume_at":1791886500'
run 'preflight pause makes zero calls' test ! -s "$STUB_LOG"
run 'doctor reports providers despite compact output' bash "$REPO/scripts/loomy-doctor.sh" --root "$WORK/project" --compact
has 'doctor names paused Codex and Claude' 'Provider codex: PAUSED'
has 'doctor includes expected reset' 'until .*epoch 1791886800'

reset_case
export STUB_UNKNOWN_MODELS='gpt-6.2-sol'
run 'unknown Codex model crosses provider' bridge codex
file_has 'only unknown model receives timestamped ko' "$XDG_CONFIG_HOME/loomy/models.state" '^gpt-6.2-sol=ko:1791885600$'
run 'ko blocks until hour boundary' bash -c 'source "$1/scripts/lib/models.sh"; ! ai_model_usable gpt-6.2-sol codex' _ "$REPO"
export STUB_NOW=1791889200
run 'hour boundary drops ko at load' bash -c 'source "$1/scripts/lib/models.sh"; ai_model_usable gpt-6.2-sol codex' _ "$REPO"
run 'expiry at load is read-only' test ! -e "$XDG_CONFIG_HOME/loomy/models.state.reprobe"
unset STUB_UNKNOWN_MODELS
run 'non-live doctor makes no model calls' bash "$REPO/scripts/loomy-doctor.sh" --root "$WORK/project" --compact
run 'non-live doctor kept model state' bash -c 'grep -q "=ko:" "$1"' _ "$XDG_CONFIG_HOME/loomy/models.state"
run 'live doctor probes current chains' bash "$REPO/scripts/loomy-doctor.sh" --root "$WORK/project" --compact --live
file_has 'successful probe records ok' "$XDG_CONFIG_HOME/loomy/models.state" '^gpt-6.2-sol=ok$'

reset_case
printf 'claude-sonnet-5-5=ko:%s\n' "$STUB_NOW" >"$XDG_CONFIG_HOME/loomy/models.state"
printf '%s\n' '---' 'name: provider tests' 'ai_mode: ORCHESTRATED' 'ai_lead: codex' '---' >"$WORK/project/.loomy/brief.md"
run 'session entry point reprobes fresh ko' bash "$REPO/scripts/loomy-start.sh" --root "$WORK/project" --new --lead codex --no-watch
rm -f "$WORK/project/.loomy/brief.md"
attempt=0
until grep -q '^claude-sonnet-5-5=ok$' "$XDG_CONFIG_HOME/loomy/models.state" || (( attempt >= 5 )); do attempt=$(( attempt+1 )); sleep 0.1; done
file_has 'session start clears fresh refusal after success' "$XDG_CONFIG_HOME/loomy/models.state" '^claude-sonnet-5-5=ok$'

reset_case
export STUB_UNKNOWN_MODELS='claude-sonnet-5-5'
run 'unknown Claude model crosses provider' bridge claude
file_has 'Claude rejection gets timestamped ko' "$XDG_CONFIG_HOME/loomy/models.state" '^claude-sonnet-5-5=ko:[0-9]+$'
run 'doctor prominently reports unavailable model' bash "$REPO/scripts/loomy-doctor.sh" --root "$WORK/project" --compact
has 'doctor unavailable provider/model' 'Provider model unavailable: claude-sonnet-5-5'

reset_case
export STUB_CODEX_ERROR='network connection failed'
fails 'transport failures remain errors' 1 bridge codex
run 'network failure never marks ko' no_ko
run 'transport failure never retries' bash -c '[[ $(grep -Ec "^(codex.*exec|claude.*-p)" "$STUB_LOG") == 1 ]]'

reset_case
export STUB_CODEX_CREDITS_DEPLETED=1
run 'doctor live tolerates provider refusal without ko' bash "$REPO/scripts/loomy-doctor.sh" --root "$WORK/project" --compact --live
has 'doctor live warns handover provider' 'Provider codex: HANDOVER to claude'
[[ $(grep -c 'Provider codex:' "$OUT") == 1 ]] && ok 'doctor shows one verdict per provider' || ko 'doctor repeats provider verdict'
run 'doctor live quota does not write ko' no_ko

reset_case
run 'chains contain only validated current models' bash -c '
source "$1/scripts/lib/models.sh"
[[ "$AI_CHAIN_CODEX_TOP|$AI_CHAIN_CODEX_MID|$AI_CHAIN_CODEX_FAST|$AI_CHAIN_CLAUDE_TOP|$AI_CHAIN_CLAUDE_MID|$AI_CHAIN_CLAUDE_FAST" == "gpt-6.2-sol|gpt-6.2-sol|gpt-6-luna|claude-opus-5-5|claude-sonnet-5-5|claude-haiku-5-5" ]]
' _ "$REPO"
run 'published chains match validated set' bash -c '[[ $(sed -n "s/^model\.[^=]*=//p" "$1/catalog/models.conf" | paste -sd "|" -) == "claude-opus-5-5|claude-sonnet-5-5|claude-haiku-5-5|gpt-6.2-sol|gpt-6.2-sol|gpt-6-luna" ]]' _ "$REPO"
run 'on-demand Astra: validated for explicit use, absent from every chain' bash -c '
source "$1/scripts/lib/models.sh"
case " $AI_VALIDATED_CODEX_TOP " in *" gpt-6.2-astra "*) ;; *) exit 1 ;; esac
for c in "$AI_CHAIN_CODEX_TOP" "$AI_CHAIN_CODEX_MID" "$AI_CHAIN_CODEX_FAST"; do case "$c" in *astra*|*gpt-6.1-sol*) exit 1 ;; esac; done
! ai_chain_valid codex top gpt-6.2-astra 2>/dev/null && ! ai_chain_valid codex top gpt-6.1-sol 2>/dev/null && ai_chain_valid codex top gpt-6.2-sol
' _ "$REPO"
run 'on-demand Astra: repository catalog matches built-in list' bash -c 'source "$1/scripts/lib/models.sh"; [[ "$(sed -n "s/^ondemand\.codex=//p" "$1/catalog/models.conf")" == "$AI_ONDEMAND_CODEX" ]]' _ "$REPO"
run 'on-demand Astra: bridge model check accepts it' bash -c 'source "$1/scripts/lib/models.sh"; source "$1/scripts/lib/launch.sh"; LOOMY_CLI_PROBE=0; LOOMY_CLI_BIN=/bin/true; ai_provider_saturated() { return 1; }; ai_model_usable() { return 0; }; _loomy_cli_check codex developer gpt-6.2-astra' _ "$REPO"
run 'on-demand Astra: repository catalog price matches built-in' bash -c 'source "$1/scripts/lib/models.sh"; [[ "$(sed -n "s/^price\.gpt-6\.2-astra=//p" "$1/catalog/models.conf")" == "$(ai_price gpt-6.2-astra)" && -n "$(ai_price gpt-6.2-astra)" ]]' _ "$REPO"
# Downloaded (newer) catalog: ondemand.codex is authoritative and sanitised.
cat_case() { reset_case; printf 'date=2099-01-01\n%s\n' "$1" >"$XDG_CONFIG_HOME/loomy/catalog.conf"; }
cat_case 'ondemand.codex=gpt-6.2-astra --yolo'
run 'downloaded catalog: leading-dash on-demand line ignored' bash -c 'source "$1/scripts/lib/models.sh"; [[ -z "$AI_ONDEMAND_CODEX" && "$AI_VALIDATED_CODEX_TOP" == "gpt-6.2-sol" ]]' _ "$REPO"
cat_case 'ondemand.codex=gpt-x; touch '"$WORK"'/pwned $(touch '"$WORK"'/pwned2) `id`'
run 'downloaded catalog: shell metacharacters ignored, nothing executed' bash -c 'source "$1/scripts/lib/models.sh"; [[ -z "$AI_ONDEMAND_CODEX" && ! -e "$2/pwned" && ! -e "$2/pwned2" ]]' _ "$REPO" "$WORK"
cat_case 'model.codex.top=gpt-6.2-sol'
run 'downloaded catalog: absent on-demand line revokes the built-in model' bash -c 'source "$1/scripts/lib/models.sh"; [[ -z "$AI_ONDEMAND_CODEX" ]] && ! ai_chain_valid codex top gpt-6.2-astra 2>/dev/null' _ "$REPO"
cat_case 'ondemand.codex='
run 'downloaded catalog: empty on-demand line revokes the built-in model' bash -c 'source "$1/scripts/lib/models.sh"; [[ -z "$AI_ONDEMAND_CODEX" ]]' _ "$REPO"
cat_case 'ondemand.codex=gpt-7-astra'
run 'downloaded catalog: valid on-demand model accepted but in no chain' bash -c '
source "$1/scripts/lib/models.sh"
case " $AI_VALIDATED_CODEX_TOP " in *" gpt-7-astra "*) ;; *) exit 1 ;; esac
for c in "$AI_CHAIN_CODEX_TOP" "$AI_CHAIN_CODEX_MID" "$AI_CHAIN_CODEX_FAST"; do case "$c" in *gpt-7-astra*) exit 1 ;; esac; done
' _ "$REPO"
cat_case 'ondemand.codex=gpt-6.2-astra'
fails 'config set chain refuses an on-demand model' 2 bash "$REPO/bin/loomy" config set chain.codex.top gpt-6.2-astra
has 'chain refusal points to the explicit route' 'on-demand only.*--model.*model\.codex\.top'
run 'refused chain key was not written' bash -c '! grep -q "^chain.codex.top=" "$XDG_CONFIG_HOME/loomy/config"'
run 'chain key still accepts a chain model' bash "$REPO/bin/loomy" config set chain.codex.top gpt-6.2-sol
# Glob characters are plain text: never expanded to file names, never a match.
mkdir -p "$WORK/globdir"; : >"$WORK/globdir/gpt-6.2-sol"; : >"$WORK/globdir/gpt-6.2-astra"
fails 'config set chain refuses a bare *' 2 bash "$REPO/bin/loomy" config set chain.codex.top '*'
fails 'config set chain refuses gpt-6.2-*' 2 bash "$REPO/bin/loomy" config set chain.codex.top 'gpt-6.2-*'
run 'chain validation: * is refused even when a file named like a valid model sits in the directory' bash -c 'cd "$2" && source "$1/scripts/lib/models.sh" && ! ai_chain_valid codex top "*" 2>/dev/null && ! ai_chain_valid codex top "gpt-6.2-*" 2>/dev/null && ! ai_chain_valid codex top "gpt-6.2-sol,*" 2>/dev/null && ai_chain_valid codex top "gpt-6.2-sol" 2>/dev/null' _ "$REPO" "$WORK/globdir"
for glob in '*' 'gpt-6.2-*' 'gpt-6.2-so?' '[gG]pt-6.2-sol'; do
  fails "bridge model check refuses --model $glob" 2 bash -c 'cd "$2" && source "$1/scripts/lib/models.sh"; source "$1/scripts/lib/launch.sh"; LOOMY_CLI_PROBE=0; LOOMY_CLI_BIN=/bin/true; ai_provider_saturated() { return 1; }; ai_model_usable() { return 0; }; _loomy_cli_check codex developer "$3"' _ "$REPO" "$WORK/globdir" "$glob"
done
fails 'delegate refuses --model *' 2 bash "$REPO/scripts/loomy-delegate-codex.sh" developer --model '*' --effort high 'bounded task'

reset_case
printf 'chain.codex.top=gpt-6-astra, gpt-6-sol, gpt-6.1-sol\nchain.claude.fast=claude-haiku-4-5\n' >>"$XDG_CONFIG_HOME/loomy/config"
run 'obsolete local chains cannot restore retired fallbacks' bash -c 'source "$1/scripts/lib/models.sh"; [[ "$AI_CHAIN_CODEX_TOP|$AI_CHAIN_CLAUDE_FAST" == "gpt-6.2-sol|claude-haiku-5-5" ]]' _ "$REPO"

reset_case
printf '%s\n' '{"rate_limits":{"primary":{"window_minutes":300,"used_percent":100,"resets_at":1791889500},"rate_limit_reached_type":"primary"}}' >"$CODEX_HOME/sessions/quota.jsonl"
export STUB_NOW=1791889500
run 'quota reached stops blocking at its reset' bash -c 'source "$1/scripts/lib/models.sh"; source "$1/scripts/lib/usage.sh"; ! ai_provider_saturated codex' _ "$REPO"
run 'delegation can retry after reset' bridge codex

reset_case
export STUB_CODEX_ERROR='unknown model: credits depleted retry_after: 60'
run 'quota takes precedence over mixed model wording' bridge codex
run 'mixed error does not write ko' no_ko
file_has 'explicit Retry-After controls provider state' "$XDG_CONFIG_HOME/loomy/codex-availability" '^resume_at=1791889560$'

reset_case
export STUB_CODEX_ERROR='workspace_member_credits_depleted resets_at: 1791890500'
run 'provider epoch reset is preserved' bridge codex
file_has 'structured epoch stored' "$XDG_CONFIG_HOME/loomy/codex-availability" '^resume_at=1791890500$'

reset_case
export STUB_CODEX_CREDITS_DEPLETED=1
run 'writer failover preserves permission and explicit effort' bash "$REPO/scripts/loomy-delegate-codex.sh" developer --write --effort high --why 'quota test' 'bounded implementation'
file_has 'destination accepts scoped edits' "$STUB_LOG" '--permission-mode.acceptEdits'
file_has 'destination retains requested effort' "$STUB_LOG" '--effort.high'

reset_case
export STUB_CODEX_ERROR='not have access to repository'
fails 'repository access error is not a model refusal' 1 bridge codex
run 'repository access failure never marks ko' no_ko

reset_case
printf 'five_hour_pct=100\nfive_hour_reset=1791890500\n' >"$XDG_CONFIG_HOME/loomy/claude-limits"
export STUB_CODEX_ERROR='You have hit your usage limit'
allow_results
fails 'opted-in pause retains full task for orchestrator resume' 75 bash "$REPO/scripts/loomy-delegate-codex.sh" reviewer 'Full paused task with options and instructions for later resumption'
run 'resume task held in private results with structured options' resume_matches reviewer codex gpt-6.2-sol high read-only '' 'Full paused task with options and instructions for later resumption'

reset_case
export STUB_CODEX_ERROR='{"type":"turn.failed","error":{"message":"workspace_member_credits_depleted"}}' STUB_CODEX_ERROR_EXIT=0
run 'structured refusal still switches when CLI exits zero' bridge codex
run 'zero-exit refusal does not poison model state' no_ko

reset_case
run 'doctor warns prominently on replaced chain head' env COLUMNS=200 AI_MODEL_CODEX_TOP=gpt-6-luna bash "$REPO/scripts/loomy-doctor.sh" --root "$WORK/project" --compact
has 'doctor identifies downgraded provider' 'Provider codex: DOWNGRADED'

reset_case
run 'refused head never selects a sibling even in a custom chain' bash -c '
source "$1/scripts/lib/models.sh"
AI_CHAIN_CODEX_TOP="gpt-6.2-sol gpt-6-luna"
ai_model_mark gpt-6.2-sol ko
[[ "$(ai_model_pick codex top)" == gpt-6.2-sol && -z "$(ai_model_next codex gpt-6.2-sol)" ]]
' _ "$REPO"

reset_case
printf 'claude-sonnet-5-5=ko:%s\n' "$STUB_NOW" >"$XDG_CONFIG_HOME/loomy/models.state"
run 'start help has no provider side effects' bash "$REPO/scripts/loomy-start.sh" --help
run 'help made no CLI call' test ! -s "$STUB_LOG"


# V1: successful agent text and transient stream errors are never refusals.
for prose in 'rate limit' 'unknown model' 'Credit balance is too low'; do
  reset_case
  export STUB_CODEX_TEXT="Review quotes: $prose"
  run "Codex success quoting $prose stays successful" bridge codex
  run 'successful quotation never poisons model state' no_ko
  run 'successful quotation never blocks provider' test ! -e "$XDG_CONFIG_HOME/loomy/codex-availability"
  run 'successful quotation made one model call' bash -c '[[ $(grep -Ec "^(codex.*exec|claude.*-p)" "$STUB_LOG") == 1 ]]'
done
reset_case
export STUB_CODEX_NONFATAL='Reconnecting... rate limit'
run 'nonfatal stream error before turn.completed is successful' bridge codex
run 'nonfatal stream error never blocks provider' test ! -e "$XDG_CONFIG_HOME/loomy/codex-availability"
reset_case
export STUB_CLAUDE_TEXT='Review quotes unknown model and rate limit'
run 'Claude successful result quoting errors stays successful' bridge claude
run 'Claude quotation never poisons cache' no_ko
run 'Claude quotation never blocks provider' test ! -e "$XDG_CONFIG_HOME/loomy/claude-availability"
reset_case
export STUB_CLAUDE_RESULT_ERROR='Credit balance is too low' STUB_CLAUDE_ERROR_EXIT=0
run 'Claude is_error result at exit zero hands over' bridge claude
file_has 'Claude failed result has handover event' "$journal" '"status":"handed_over"'
reset_case
export STUB_CODEX_ERROR='{"type":"item.completed","item":{"type":"agent_message","text":"rate limit unknown model"}}' STUB_CODEX_ERROR_EXIT=1
fails 'failed process cannot classify agent prose as refusal' 1 bridge codex
run 'failed agent prose never poisons cache' no_ko
run 'failed agent prose never blocks provider' test ! -e "$XDG_CONFIG_HOME/loomy/codex-availability"

# V5/V11: Claude wording, parsed deadlines and monotonic saved resets.
reset_case
run 'Claude session/weekly/credit texts saturate the provider' bash -c '
source "$1/scripts/lib/models.sh"; shift
for s in "$@"; do [[ $(ai_model_error_class "$s") == saturated ]] || exit 1; done' _ "$REPO" "You've hit your session limit · resets 3pm" "5-hour limit reached ∙ resets 3pm" "Weekly limit reached ∙ resets Oct 20" "Credit balance is too low"
run 'Claude hour reset is parsed' bash -c 'source "$1/scripts/lib/models.sh"; source "$1/scripts/lib/usage.sh"; ai_provider_refusal claude "5-hour limit reached ∙ resets 3pm"; [[ $(ai_provider_reset claude) == $(perl -MTime::Local -e '\''@t=localtime($ARGV[0]); print timelocal(0,0,15,$t[3],$t[4],$t[5])'\'' "$STUB_NOW") ]]' _ "$REPO"
reset_case
run 'Claude date reset is parsed' bash -c 'source "$1/scripts/lib/models.sh"; source "$1/scripts/lib/usage.sh"; ai_provider_refusal claude "Weekly limit reached ∙ resets Oct 20"; [[ $(ai_provider_reset claude) == 1792454400 ]]' _ "$REPO"
reset_case
run 'relative reset seconds are parsed' bash -c 'source "$1/scripts/lib/models.sh"; source "$1/scripts/lib/usage.sh"; ai_provider_refusal codex "rate limit resets_in_seconds: 60"; [[ $(ai_provider_reset codex) == $(( STUB_NOW+60 )) ]]' _ "$REPO"
reset_case
run 'epoch suffix is parsed' bash -c 'source "$1/scripts/lib/models.sh"; source "$1/scripts/lib/usage.sh"; ai_provider_refusal codex "rate limit |1791990000"; [[ $(ai_provider_reset codex) == 1791990000 ]]' _ "$REPO"
run 'short epoch cannot shorten saved refusal' bash -c 'source "$1/scripts/lib/models.sh"; source "$1/scripts/lib/usage.sh"; ai_provider_refusal codex "rate limit resets_at: 1791890000"; [[ $(ai_provider_reset codex) == 1791990000 ]]' _ "$REPO"
run 'short relative reset cannot shorten saved refusal' bash -c 'source "$1/scripts/lib/models.sh"; source "$1/scripts/lib/usage.sh"; ai_provider_refusal codex "rate limit retry_after: 1"; [[ $(ai_provider_reset codex) == 1791990000 ]]' _ "$REPO"
reset_case
run 'unparsable reset uses five-minute estimate' bash -c 'source "$1/scripts/lib/models.sh"; source "$1/scripts/lib/usage.sh"; ai_provider_refusal claude "Credit balance is too low"; [[ $(ai_provider_reset claude) == $(( STUB_NOW+300 )) ]]' _ "$REPO"

# V6: read-only doctor, current chains and bounded model calls.
reset_case
printf 'gpt-6-astra=ko:%s\ngpt-6.2-sol=ko:%s\n' "$STUB_NOW" "$STUB_NOW" >"$XDG_CONFIG_HOME/loomy/models.state"
cp "$XDG_CONFIG_HOME/loomy/models.state" "$WORK/before-state"
run 'ordinary doctor is read-only for rejected models' bash "$REPO/scripts/loomy-doctor.sh" --root "$WORK/project" --compact
run 'ordinary doctor preserves models.state bytes' cmp "$WORK/before-state" "$XDG_CONFIG_HOME/loomy/models.state"
run 'ordinary doctor calls no provider models' bash -c '! grep -Eq "^(codex.*exec|claude.*-p)" "$STUB_LOG"'
run 'reprobe accepts current chain models only' bash -c 'source "$1/scripts/lib/models.sh"; ai_models_reprobe' _ "$REPO"
run 'retired Astra was never called' bash -c '! grep -q -- "-m.gpt-6-astra" "$STUB_LOG"'
file_has 'retired rejection remains untouched' "$XDG_CONFIG_HOME/loomy/models.state" '^gpt-6-astra=ko:'
reset_case
export LOOMY_MODEL_PROBE_TIMEOUT=1 STUB_SLEEP=10
SECONDS=0
fails 'hung Codex probe is bounded' 1 bash -c 'source "$1/scripts/lib/models.sh"; ai_model_probe codex gpt-6.2-sol' _ "$REPO"
(( SECONDS < 5 )) && ok 'probe timeout kills process group promptly' || ko 'probe timeout took too long'
fails 'hung Claude probe is bounded' 1 bash -c 'source "$1/scripts/lib/models.sh"; ai_model_probe claude claude-sonnet-5-5' _ "$REPO"
run 'timeouts never poison cache' no_ko

# V7: both providers at 95-99 percent can still serve, stale reached can refresh.
reset_case
printf 'five_hour_pct=97\nfive_hour_reset=%s\n' $(( STUB_NOW+3600 )) >"$XDG_CONFIG_HOME/loomy/claude-limits"
printf '{"rate_limits":{"primary":{"window_minutes":300,"used_percent":99.6,"resets_at":%s}}}\n' $(( STUB_NOW+3600 )) >"$CODEX_HOME/sessions/quota.jsonl"
run '95-99 percent readings still permit a real Codex attempt' bridge codex
run '95-99 percent readings still permit a real Claude attempt' bridge claude
run 'both near quota providers stay available' bash -c 'source "$1/scripts/lib/models.sh"; source "$1/scripts/lib/usage.sh"; ! ai_provider_saturated codex && ! ai_provider_saturated claude' _ "$REPO"
reset_case
printf '{"rate_limits":{"rate_limit_reached_type":"primary"}}\n' >"$CODEX_HOME/sessions/quota.jsonl"
run 'stale reached without reset permits a fresh attempt' bash -c 'source "$1/scripts/lib/models.sh"; source "$1/scripts/lib/usage.sh"; STUB_NOW=$(( $(stat -c %Y "$2" 2>/dev/null || stat -f %m "$2")+301 )); export STUB_NOW; ! ai_provider_saturated codex' _ "$REPO" "$CODEX_HOME/sessions/quota.jsonl"
reset_case
run 'unknown chain model is explicitly refused' bash -c '"$1/bin/loomy" config set chain.codex.top gpt-9-test; [[ $? == 2 ]]' _ "$REPO"
run 'validated local chain is accepted' "$REPO/bin/loomy" config set chain.codex.top gpt-6.2-sol
fails 'retired thrifty option is explicitly refused' 2 "$REPO/bin/loomy" models --thrifty on
has 'retired thrifty option explains current routing' 'retired.*validated'

# V11/V8: partial writes survive terminal availability events and are visible apart from errors.
reset_case
git init -q "$WORK/project"
printf '.loomy/\n' >"$WORK/project/.gitignore"
export STUB_CODEX_ERROR='rate limit retry_after: 60' STUB_WRITE=1
run 'partial writer refusal hands over' bash "$REPO/scripts/loomy-delegate-codex.sh" developer --write 'bounded implementation'
event_has 'handover records partial changed count without paths' "$journal" '$_->{type} eq "delegation" && ($_->{status}//"") eq "handed_over" && ($_->{files_changed}//0)==1 && !exists($_->{changed_files})'
has 'handover shows partial paths before leaving the attempt, capture off' '^- "partial.txt"$'
run 'handover display is distinct from failed' bash -c 'source "$1/scripts/lib/models.sh"; source "$1/scripts/lib/journal.sh"; ai_journal_display_events "$2"' _ "$REPO" "$journal"
has 'timeline names handover' 'handed over'
run 'stats counts handover separately' bash "$REPO/scripts/loomy-stats.sh" --root "$WORK/project"
has 'stats handover is not a failure' '0 paused.*1 handed over'
rm -f "$WORK/project/partial.txt"
reset_case
printf 'five_hour_pct=100\nfive_hour_reset=%s\n' $(( STUB_NOW+3600 )) >"$XDG_CONFIG_HOME/loomy/claude-limits"
export STUB_CODEX_ERROR='rate limit retry_after: 60' STUB_WRITE=1
allow_results
fails 'partial writer refusal pauses when other is blocked' 75 bash "$REPO/scripts/loomy-delegate-codex.sh" developer --write --effort high --why 'writer pause' 'bounded implementation'
event_has 'pause records partial changed count without paths' "$journal" '$_->{type} eq "delegation" && ($_->{status}//"") eq "paused" && ($_->{files_changed}//0)==1 && !exists($_->{changed_files})'
has 'pause shows partial paths before leaving the attempt, capture on' '^- "partial.txt"$'
run 'pause retains partial paths in the authorized private result' python3 - "$WORK/project" <<'PYPARTIAL'
import json, pathlib, sys
memory=pathlib.Path(sys.argv[1])/'.loomy/memory'
receipts=[json.loads(p.read_text()) for p in (memory/'receipts-v1').glob('*.json')]
paused=[r for r in receipts if r['status']=='paused' and r['files_changed']==1 and 'result_ref' in r]
assert paused
assert any('partial.txt' in json.loads((memory/'private-results-v1'/f'{r["id"]}.json').read_text())['result'] for r in paused)
assert all('partial.txt' not in json.dumps(r) for r in receipts)
PYPARTIAL
run 'pause memory contains exact structured role/options' resume_matches developer codex gpt-6.2-sol high workspace-write 'writer pause' 'bounded implementation'
run 'display formatter shows paused without failure' bash -c 'source "$1/scripts/lib/models.sh"; source "$1/scripts/lib/journal.sh"; ai_journal_display_events "$2"' _ "$REPO" "$journal"
has 'display formatter includes pause deadline' 'paused.*until [0-9]{2}:[0-9]{2}'
printf '%s\n' '---' 'name: availability view' 'ai_mode: ORCHESTRATED' 'ai_lead: codex' '---' >"$WORK/project/.loomy/brief.md"
run 'watch displays explicit paused deadline' bash "$REPO/scripts/loomy-tree.sh" --root "$WORK/project" --once
has 'watch paused until HH:MM' 'paused until [0-9]{2}:[0-9]{2}'
run 'stats counts pause separately' bash "$REPO/scripts/loomy-stats.sh" --root "$WORK/project"
has 'stats paused separate from failures' '1 paused.*0 handed over'
run 'status counts pause separately' bash "$REPO/scripts/loomy-status.sh" --root "$WORK/project"
has 'status paused separate from failures' '1 paused.*0 handed over'
run 'report counts pause separately' bash "$REPO/scripts/loomy-report.sh" --root "$WORK/project"
has 'report pause is not an error' '0 failed.*1 paused.*0 handed over'
reset_case
run 'watch identifies downgraded chain prominently' env COLUMNS=200 AI_MODEL_CODEX_TOP=gpt-6-luna bash "$REPO/scripts/loomy-tree.sh" --root "$WORK/project" --once
has 'watch downgraded chain head' 'codex.top: DOWNGRADED.*gpt-6.2-sol.*gpt-6-luna'


reset_case
export STUB_CLAUDE_RESULT_ERROR='This CLI does not support this model'
run 'old Claude CLI refusal crosses provider without an alias retry' bridge claude
file_has 'old Claude CLI refusal is model class' "$XDG_CONFIG_HOME/loomy/models.state" '^claude-sonnet-5-5=ko:'
run 'old Claude CLI made no alias call' bash -c '! grep -Eq -- "--model.(opus|sonnet|haiku)([[:space:]]|$)" "$STUB_LOG"'
reset_case
printf 'existing partial work\n' >"$WORK/project/partial.txt"
printf 'five_hour_pct=100\nfive_hour_reset=%s\n' $(( STUB_NOW+3600 )) >"$XDG_CONFIG_HOME/loomy/claude-limits"
export STUB_CODEX_ERROR='rate limit' STUB_WRITE=1
fails 'writer refusal detects a write to an already dirty file' 75 bash "$REPO/scripts/loomy-delegate-codex.sh" developer --write 'bounded implementation'
event_has 'already dirty file is counted in paused event' "$journal" '$_->{type} eq "delegation" && ($_->{status}//"") eq "paused" && ($_->{files_changed}//0)==1 && !exists($_->{changed_files})'
has 'already dirty partial paths remain visible, capture off' '^- "partial.txt"$'
reset_case
printf '{"rate_limits":{"primary":{"window_minutes":300,"used_percent":100,"resets_at":%s}}}\n' $(( STUB_NOW+3600 )) >"$CODEX_HOME/sessions/quota.jsonl"
run 'ordinary doctor can read a quota without updating its cache' bash "$REPO/scripts/loomy-doctor.sh" --root "$WORK/project" --compact
run 'ordinary doctor created no quota cache' test ! -e "$XDG_CONFIG_HOME/loomy/codex-limits"

reset_case
printf 'claude-sonnet-5-5=ko:%s\n' "$STUB_NOW" >"$XDG_CONFIG_HOME/loomy/models.state"
run 'start print makes no model calls' bash "$REPO/scripts/loomy-start.sh" --root "$WORK/project" --print
run 'start print left providers untouched' bash -c '! grep -Eq "^(codex.*exec|claude.*-p)" "$STUB_LOG"'

reset_case
rm -rf "$WORK/project/.loomy/memory"
export STUB_CODEX_ERROR='rate limit' STUB_CLAUDE_ERROR='rate limit'
allow_results
fails 'writer paused after a handover keeps a valid resumption bridge' 75 bash "$REPO/scripts/loomy-delegate-codex.sh" developer --write --model gpt-6.2-sol --effort high 'bounded implementation'
run 'resumption keeps original provider/model/permissions without a shell string' resume_matches developer codex gpt-6.2-sol high workspace-write '' 'bounded implementation'

printf '\nProvider availability: %s passed, %s failed\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
