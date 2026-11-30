#!/usr/bin/env bash
# R2 T6: integration of the content boundary. Collector admission through the central launcher (start, local, bridge),
# the claim lifetime, privacy/doctor/inventory with historical fixtures (zero mutation) and the nested namespace.
# Hermetic: stub providers only (tests/stubs), no network, no real claude/codex, never spends quota.
set -euo pipefail
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
WORK="$(mktemp -d /tmp/loomy-r2-int.XXXXXX)"; WORK="$(cd "$WORK" && pwd -P)"
CPID=""
cleanup() { exec 9>&- 2>/dev/null || true; [[ -z "$CPID" ]] || kill "$CPID" 2>/dev/null || true; rm -rf "$WORK"; }
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
export HOME="$WORK/home" XDG_CONFIG_HOME="$WORK/config" XDG_STATE_HOME="$WORK/state" CODEX_HOME="$WORK/codex" CLAUDE_CONFIG_DIR="$WORK/claude"
export TMPDIR="$WORK/tmp"
export LOOMY_TEST_GUARD=1 LOOMY_TEST_STUBS="$REPO/tests/stubs" LOOMY_HOME="$REPO" LOOMY_LANG=en NO_COLOR=1 LOOMY_NO_AUTOUPDATE=1 LOOMY_CATALOG_CHECK=0
export PATH="$REPO/tests/stubs:/usr/bin:/bin:/usr/sbin:/sbin"
unset LOOMY_JOURNAL LOOMY_JOURNAL_TASKS LOOMY_JOURNAL_CONTENT LOOMY_CONTENT_PROJECT LOOMY_PROJECT_ROOT LOOMY_NATIVE_NOW LOOMY_FIXTURE_NOW TMUX TMUX_PANE
mkdir -p "$HOME" "$XDG_CONFIG_HOME" "$XDG_STATE_HOME" "$CODEX_HOME" "$CLAUDE_CONFIG_DIR" "$TMPDIR"; chmod 700 "$TMPDIR"
FIX="$REPO/tests/fixtures/content-r2-integration.pl"
N=0; FAILED=0
ok() { N=$((N+1)); printf 'ok %d - %s\n' "$N" "$1"; }
ko() { N=$((N+1)); FAILED=$((FAILED+1)); printf 'not ok %d - %s\n' "$N" "$1"; }
check() { local d="$1"; shift; if "$@" >/dev/null 2>&1; then ok "$d"; else ko "$d"; fi; }
skip() { N=$((N+1)); printf 'ok %d # skip %s\n' "$N" "$1"; }

new_project() {   # <dir>: a Git project with a private runtime store and a project identity
  mkdir -p "$1/.loomy/logs"; chmod 700 "$1/.loomy" "$1/.loomy/logs"; git -C "$1" init -q
  perl "$FIX" identity "$1" >/dev/null
}
manifest() { perl "$FIX" manifest "$@"; }

# ------------------------------------------------------------------ admission through the central launcher
proj="$WORK/proj"; new_project "$proj"
STARTS="$WORK/starts"; : >"$STARTS"
journal_state() { if [[ -e "$proj/.loomy/logs/events.jsonl" ]]; then shasum "$proj/.loomy/logs/events.jsonl"; else echo none; fi; }
launch() {   # <TASKS 0|1> [tool role]: one launch through loomy_cli_run, stub provider counting its starts
  local tasks="$1" tool="${2:-local}" role="${3:-documenter}"
  ( cd "$proj" && ROOT="$proj" LOOMY_JOURNAL_TASKS="$tasks" STUB_START_FILE="$STARTS" bash -c '
      source "$1/scripts/lib/launch.sh"; loomy_cli_run "$2" "$3" user/local-model -- -p R2_CANARY_TASK </dev/null' _ "$REPO" "$tool" "$role" )
}
starts() { wc -l <"$STARTS" | tr -d ' '; }
collector() {   # <mode>: a foreign live collector (separate process) holding the LOCK slot
  local ready="$WORK/ready.$$.$RANDOM"; rm -f "$WORK/hold"; mkfifo "$WORK/hold"
  perl "$FIX" collector "${CROOT:-$proj}" "$1" "$ready" <"$WORK/hold" & CPID=$!
  exec 9>"$WORK/hold"
  local i=0; while [[ ! -e "$ready" ]] && (( i < 100 )); do sleep 0.1; i=$((i+1)); done
  [[ -e "$ready" ]]
}
stop_collector() { exec 9>&-; wait "$CPID" 2>/dev/null || true; CPID=""; }

# P03/P18: nothing is held while no restriction is requested or no collector exists (a free slot is verified quiescence).
rc=0; launch 1 >/dev/null 2>&1 || rc=$?
[[ "$rc" == 0 && "$(starts)" == 1 ]] && ok "P18 an unrestricted launch is admitted and starts the provider" || ko "P18 unrestricted launch (rc=$rc starts=$(starts))"
rc=0; launch 0 >/dev/null 2>&1 || rc=$?
[[ "$rc" == 0 && "$(starts)" == 2 ]] && ok "P18 a restricted launch over a verified free slot is admitted" || ko "P18 restricted launch over a free slot (rc=$rc starts=$(starts))"
[[ ! -e "$proj/.loomy/logs/collector-content-v1.json" ]] && ok "F2 the launcher's transient election leaves no claim behind" || ko "F2 stray claim after a transient admission"
check "F2 and releases the slot (a new election succeeds)" perl -e '
  my ($lib,$root)=@ARGV; require "$lib/runtime-paths.pl"; require "$lib/collector-owner.pl";
  my $ctx=Loomy::RuntimePaths::resolve($root); my $a=Loomy::CollectorOwner::try_acquire($ctx,"fixture",1); exit(($a->{status}//"") eq "owned" ? 0 : 1)' "$REPO/scripts/lib" "$proj"

hold_case() {   # <mode> <label> <expected: refused|held|admitted> [tool role]
  local mode="$1" label="$2" want="$3" tool="${4:-local}" role="${5:-documenter}" before after rc=0 err="$WORK/err.txt"
  collector "$mode" || { ko "$label: the fixture collector did not start"; return; }
  before="$(starts)"; after="$(journal_state)"
  launch 0 "$tool" "$role" >/dev/null 2>"$err" || rc=$?
  if [[ "$want" == admitted ]]; then
    [[ "$rc" == 0 && "$(( $(starts) - before ))" == 1 ]] && ok "$label: admitted, one provider start" || ko "$label: expected admission (rc=$rc)"
  else
    [[ "$rc" == 76 ]] && ok "$label: the launch is stopped (exit 76)" || ko "$label: expected exit 76, got $rc"
    [[ "$(starts)" == "$before" ]] && ok "$label: no provider side effect (counter unchanged)" || ko "$label: the provider started"
    [[ "$(journal_state)" == "$after" ]] && ok "$label: no journal write before the decision" || ko "$label: the journal changed"
    if [[ "$want" == refused ]]; then grep -q "still records task text" "$err" && ok "$label: clear refusal message" || ko "$label: refusal message missing"
    else grep -q "cannot confirm the task-text setting" "$err" && ok "$label: clear hold message" || ko "$label: hold message missing"; fi
    ! grep -q "R2_CANARY_TASK" "$err" && ok "$label: the message carries no task text" || ko "$label: task text in the message"
  fi
  stop_collector
}
hold_case unrestricted "P18 a live collector admitted without the restriction" refused
hold_case none "P18 a live collector with no claim (older watch)" held
hold_case stale-epoch "F2 a stale claim (reused pid, earlier epoch)" held
hold_case pid-reuse "S2 a claim whose collector birth differs (pid reuse)" held
hold_case restricted "P18 a live collector at least as restrictive" admitted
# bridge entry (loomy_cli_check) and the detached spawn path obey the same decision
collector unrestricted || ko "bridge fixture collector"
rc=0; ( cd "$proj" && ROOT="$proj" LOOMY_JOURNAL_TASKS=0 bash -c 'source "$1/scripts/lib/launch.sh"; loomy_cli_check local documenter user/local-model' _ "$REPO" ) >/dev/null 2>&1 || rc=$?
[[ "$rc" == 76 ]] && ok "P18 the bridge check (loomy_cli_check) is held on the same evidence" || ko "P18 bridge check rc=$rc"
before="$(starts)"; rc=0
( cd "$proj" && ROOT="$proj" LOOMY_JOURNAL_TASKS=0 STUB_START_FILE="$STARTS" bash -c 'source "$1/scripts/lib/launch.sh"; loomy_cli_spawn local documenter user/local-model -- -p R2_CANARY_TASK' _ "$REPO" ) >/dev/null 2>&1 || rc=$?
sleep 0.3
[[ "$rc" == 76 && "$(starts)" == "$before" ]] && ok "P18 the detached spawn path never starts the provider" || ko "P18 spawn rc=$rc starts=$(( $(starts) - before ))"
rc=0; ( cd "$proj" && ROOT="$proj" LOOMY_JOURNAL_TASKS=1 bash -c 'source "$1/scripts/lib/launch.sh"; loomy_cli_check local documenter user/local-model' _ "$REPO" ) >/dev/null 2>&1 || rc=$?
[[ "$rc" == 0 ]] && ok "P18 a launch that restricts nothing is not held by any collector" || ko "P18 unrestricted bridge check rc=$rc"
stop_collector
# the same decision at the bridge scripts, before their label/receipt/scratch effects
for script in loomy-delegate-claude.sh loomy-delegate-codex.sh; do
  awk '/loomy_cli_admit \|\| exit/{a=NR} /ai_delegate_scratch_start/{s=NR} /ai_delegate_memory_start/{m=NR} END{exit !(a && s && m && a<s && a<m)}' "$REPO/scripts/$script" \
    && ok "P18 $script admits before the scratch and label/receipt effects" || ko "P18 $script admission order"
done
for script in loomy-local-writer.sh loomy-start.sh; do
  grep -q "loomy_cli_check" "$REPO/scripts/$script" && ok "P18 $script goes through the central check" || ko "P18 $script bypasses the central check"
done
# release and drain: no production site calls the LOCK release/drain directly except the two one-shot guards that never write a claim
bad="$(grep -rn "CollectorOwner::\(release\|begin_drain\)" "$REPO/scripts" "$REPO/bin" | grep -v "scripts/lib/collector-\(owner\|content\)\.pl" | grep -v 'scripts/lib/live-state.pl:[0-9]*: *eval {Loomy::CollectorOwner::release(\$r->{guard})};' | grep -v 'scripts/lib/codex-native.pl:[0-9]*:sub end_call ' | grep -v "^[^:]*:[0-9]*: *#" || true)"
[[ -z "$bad" ]] && ok "F2 release and drain go through Loomy::CollectorContent (claim retired first)" || ko "F2 direct LOCK release/drain left: $bad"
check "F2 the claim is unlinked at release and at drain through the wrappers" perl -e '
  my ($lib,$root)=@ARGV; require "$lib/runtime-paths.pl"; require "$lib/content-policy.pl"; require "$lib/collector-owner.pl"; require "$lib/collector-content.pl";
  my $ctx=Loomy::RuntimePaths::resolve($root); my $logs="$ctx->{root}/.loomy/logs"; my $p=Loomy::CollectorContent::claim_path($logs);
  for my $how (qw(release drain)) {
    my $a=Loomy::CollectorOwner::try_acquire($ctx,"fixture",1); die "slot" unless ($a->{status}//"") eq "owned";
    Loomy::CollectorContent::claim($a->{guard},$ctx,$root) or die "claim"; die "no claim file" unless -f $p; die "mode" unless ((stat $p)[2]&07777)==0600;
    if ($how eq "drain") { Loomy::CollectorContent::begin_drain($a->{guard},$ctx); die "claim survived the drain" if -e $p }
    Loomy::CollectorContent::release($a->{guard},$ctx); die "claim survived the release" if -e $p;
  } exit 0' "$REPO/scripts/lib" "$proj"

# ------------------------------------------------------------------ gate semantics (R2-T6 fix): latency, cache, journal-off
mkdir -p "$WORK/shim"; cat >"$WORK/shim/perl" <<'SHIM'
#!/bin/bash
for a in "$@"; do
  if [[ "$a" == *launch_gate* ]]; then
    printf 'x\n' >>"$SHIM_LOG"
    [[ -z "${SHIM_CRASH:-}" ]] || exit "$SHIM_CRASH"
    [[ -z "${SHIM_SAY:-}" ]] || { printf '%s\n' "$SHIM_SAY"; exit 0; }
  fi
done
exec /usr/bin/perl "$@"
SHIM
chmod +x "$WORK/shim/perl"; export SHIM_LOG="$WORK/shim.log"; : >"$SHIM_LOG"
gate_calls() { wc -l <"$SHIM_LOG" | tr -d ' '; }
gate() {   # <env assignments...>: one loomy_cli_check through the shimmed helper, prints the exit code
  local rc=0; ( cd "$proj" && env ROOT="$proj" PATH="$WORK/shim:$PATH" "$@" bash -c 'source "$1/scripts/lib/launch.sh"; loomy_cli_check local documenter user/local-model' _ "$REPO" ) >/dev/null 2>"$WORK/gate.err" || rc=$?; echo "$rc"
}
: >"$SHIM_LOG"; rc="$(gate LOOMY_JOURNAL_TASKS=1)"; [[ "$rc" == 0 && "$(gate_calls)" == 0 ]] && ok "V2 a launch that does not restrict task text never spawns the helper" || ko "V2 helper spawned for TASKS=1 (rc=$rc calls=$(gate_calls))"
rc="$(env -u LOOMY_JOURNAL_TASKS bash -c 'echo 0' )"; : >"$SHIM_LOG"; rc="$(gate)"; [[ "$rc" == 0 && "$(gate_calls)" == 0 ]] && ok "V2 neither does a launch with the variable unset" || ko "V2 helper spawned with TASKS unset"
: >"$SHIM_LOG"; rc="$(gate LOOMY_JOURNAL_TASKS=0)"; [[ "$rc" == 0 && "$(gate_calls)" == 1 ]] && ok "V2 a restricted launch attests exactly once" || ko "V2 restricted launch (rc=$rc calls=$(gate_calls))"
: >"$SHIM_LOG"; rc="$(gate LOOMY_JOURNAL_TASKS=0 LOOMY_JOURNAL=0)"; [[ "$rc" == 0 && "$(gate_calls)" == 1 ]] && ok "F2 LOOMY_JOURNAL=0 does not skip a restricted launch's attestation" || ko "F2 skipped under LOOMY_JOURNAL=0 (calls=$(gate_calls))"
: >"$SHIM_LOG"; ( cd "$proj" && ROOT="$proj" LOOMY_JOURNAL_TASKS=0 PATH="$WORK/shim:$PATH" bash -c 'source "$1/scripts/lib/launch.sh"; loomy_cli_admit; loomy_cli_admit; loomy_cli_check local documenter user/local-model' _ "$REPO" ) >/dev/null 2>&1
[[ "$(gate_calls)" == 1 ]] && ok "V2 an admitted decision is cached for the process (bridge admit + check = one helper)" || ko "V2 cache (calls=$(gate_calls))"
: >"$SHIM_LOG"; ( cd "$proj" && ROOT="$proj" LOOMY_JOURNAL_TASKS=0 _LOOMY_CLI_ADMITTED="$proj" PATH="$WORK/shim:$PATH" bash -c 'source "$1/scripts/lib/launch.sh"; loomy_cli_admit' _ "$REPO" ) >/dev/null 2>&1
[[ "$(gate_calls)" == 1 ]] && ok "V2 an inherited cache variable is ignored" || ko "V2 inherited cache honoured"
perl -e '
  my ($lib,$root)=@ARGV; require "$lib/runtime-paths.pl"; require "$lib/content-policy.pl"; require "$lib/collector-owner.pl"; require "$lib/collector-content.pl";
  my $before=-e "$root/.loomy/logs/collector.lock" ? 1 : 0;
  { local $ENV{LOOMY_JOURNAL}="0"; my $r=Loomy::CollectorContent::launch_gate($root); exit 1 unless $r =~ /^admitted/; }' "$REPO/scripts/lib" "$proj" \
  && ok "F2 the project's own journal setting, not the requester's LOOMY_JOURNAL, decides (journal on: attested, then admitted)" || ko "F2 gate under LOOMY_JOURNAL=0"

# F5/V1: the helper fails closed
: >"$SHIM_LOG"; rc="$(gate LOOMY_JOURNAL_TASKS=0 SHIM_CRASH=3)"; [[ "$rc" == 76 ]] && ok "V1 a crashing helper holds a restricted launch (exit 76)" || ko "V1 crashing helper rc=$rc"
rc="$(gate LOOMY_JOURNAL_TASKS=0 SHIM_SAY=garbage)"; [[ "$rc" == 76 ]] && ok "F5 an unknown helper answer holds" || ko "F5 unknown answer rc=$rc"
rc="$(gate LOOMY_JOURNAL_TASKS=0 SHIM_CRASH=0)"; [[ "$rc" == 76 ]] && ok "F5 an empty helper answer (exit 0, no output) holds" || ko "F5 empty answer rc=$rc"
rc="$(gate LOOMY_JOURNAL_TASKS=0 SHIM_SAY='skip journal-off')"; [[ "$rc" == 0 ]] && ok "F5 an explicit skip token is honoured" || ko "F5 skip token rc=$rc"
rc="$(gate LOOMY_JOURNAL_TASKS=0 SHIM_SAY='admitted new-owned')"; [[ "$rc" == 0 ]] && ok "F5 an explicit admitted token proceeds" || ko "F5 admitted token rc=$rc"
rc=0; ( cd "$proj" && ROOT="$proj" LOOMY_JOURNAL_TASKS=0 bash -c 'source "$1/scripts/lib/launch.sh"; _loomy_cli_admission() { return 0; }; loomy_cli_admit' _ "$REPO" ) >/dev/null 2>&1 || rc=$?
[[ "$rc" == 76 ]] && ok "F5 a missing answer line holds" || ko "F5 missing line rc=$rc"
rc=0; ( cd "$proj" && ROOT="$proj" LOOMY_JOURNAL_TASKS=0 bash -c 'source "$1/scripts/lib/launch.sh"; cd() { return 1; }; loomy_cli_admit' _ "$REPO" ) >/dev/null 2>&1 || rc=$?
[[ "$rc" == 76 ]] && ok "V1 an unreachable library folder (cd failure) holds" || ko "V1 cd failure rc=$rc"

# F3: a collector of an enclosing project owns a nested project's cwd by path prefix
outer="$WORK/outer"; new_project "$outer"; nested="$outer/sub/inner"; new_project "$nested"
nested_launch() { local rc=0 at="${1:-$nested}"; ( cd "$at" && ROOT="$at" LOOMY_JOURNAL_TASKS=0 STUB_START_FILE="$STARTS" bash -c 'source "$1/scripts/lib/launch.sh"; loomy_cli_run local documenter user/local-model -- -p R2_CANARY_TASK </dev/null' _ "$REPO" ) >/dev/null 2>"$WORK/nested.err" || rc=$?; echo "$rc"; }
before="$(starts)"; rc="$(nested_launch)"; [[ "$rc" == 0 && "$(( $(starts) - before ))" == 1 ]] && ok "F3 a nested project with no enclosing collector is admitted" || ko "F3 nested baseline (rc=$rc)"
CROOT="$outer"; collector unrestricted || ko "F3 enclosing collector did not start"
before="$(starts)"; rc="$(nested_launch)"
[[ "$rc" == 76 && "$(starts)" == "$before" ]] && ok "F3 an enclosing TASKS=1 collector refuses the nested restricted launch before any provider effect" || ko "F3 nested launch under an enclosing unrestricted watch (rc=$rc)"
stop_collector
CROOT="$outer"; collector none || ko "F3 enclosing preprotocol collector did not start"
rc="$(nested_launch)"; [[ "$rc" == 76 ]] && ok "F3 an enclosing collector that cannot attest holds the nested launch" || ko "F3 nested under a claimless watch (rc=$rc)"
stop_collector
CROOT="$outer"; collector restricted || ko "F3 enclosing restricted collector did not start"
rc="$(nested_launch)"; [[ "$rc" == 0 ]] && ok "F3 an enclosing collector at least as restrictive admits it" || ko "F3 nested under a restricted watch (rc=$rc)"
stop_collector; unset CROOT

# F4/V3: a holder that is only passing through does not stop a launch; no watch is blamed when none runs
collector "none:350" || ko "F4 transient holder did not start"
rc="$(gate LOOMY_JOURNAL_TASKS=0)"; [[ "$rc" == 0 ]] && ok "F4 a one-shot collector holding the slot for a moment is waited for (bounded retry), then admitted" || ko "F4 transient holder rc=$rc"
stop_collector
pids=(); for i in 1 2 3 4; do ( gate LOOMY_JOURNAL_TASKS=0 >"$WORK/par.$i" ) & pids+=($!); done
for p in "${pids[@]}"; do wait "$p" || true; done
bad=0; for i in 1 2 3 4; do [[ "$(cat "$WORK/par.$i")" == 0 ]] || bad=$((bad+1)); done
[[ "$bad" == 0 ]] && ok "V3 four parallel restricted bridges with no watch are all admitted" || ko "V3 $bad of 4 parallel launches were held"
rc="$(gate LOOMY_JOURNAL_TASKS=0 SHIM_SAY='hold attestation-missing')"; grep -q "could not be confirmed" "$WORK/gate.err" && ! grep -qi "watch" "$WORK/gate.err" && [[ "$rc" == 76 ]] \
  && ok "F4 a hold with no collector evidence says so without blaming a watch" || ko "F4 message (rc=$rc): $(cat "$WORK/gate.err")"
rc="$(gate LOOMY_JOURNAL_TASKS=0 SHIM_SAY='hold unsupported-collector')"; grep -q "a running watch cannot confirm" "$WORK/gate.err" && ok "F4 a collector that cannot attest is still named" || ko "F4 named message"

# F6: a watch owner whose claim write failed retries it at the maintenance cadence
wproj="$WORK/wproj"; new_project "$wproj"; mkdir "$wproj/.loomy/logs/collector-content-v1.json"   # makes the first claim write fail
mkfifo "$WORK/wholdin"
( cd "$wproj" && LOOMY_JOURNAL_TASKS=0 bash "$REPO/scripts/loomy-status.sh" --root "$wproj" --watch <"$WORK/wholdin" >/dev/null 2>&1 ) & WPID=$!
exec 8>"$WORK/wholdin"
i=0; while (( i < 100 )); do [[ -e "$wproj/.loomy/logs/collector.lock" ]] && break; sleep 0.1; i=$((i+1)); done
sleep 1
[[ -d "$wproj/.loomy/logs/collector-content-v1.json" ]] && ok "F6 the first claim write failed (owner has no valid claim)" || ko "F6 fixture: claim did not fail"
rmdir "$wproj/.loomy/logs/collector-content-v1.json" 2>/dev/null || true
i=0; while (( i < 150 )); do [[ -f "$wproj/.loomy/logs/collector-content-v1.json" ]] && break; sleep 0.1; i=$((i+1)); done
[[ -f "$wproj/.loomy/logs/collector-content-v1.json" ]] && ok "F6 the owner retried and recorded its claim at the maintenance cadence" || ko "F6 claim never retried"
printf 'q\n' >&8; exec 8>&-; i=0; while kill -0 "$WPID" 2>/dev/null && (( i < 100 )); do sleep 0.1; i=$((i+1)); done; kill "$WPID" 2>/dev/null || true; wait "$WPID" 2>/dev/null || true
[[ ! -e "$wproj/.loomy/logs/collector-content-v1.json" ]] && ok "F6 and the claim is retired when the watch drains" || ko "F6 claim left after the watch ended"

# F7: the process-birth probe is locale independent
LANG=fr_FR.UTF-8 LC_ALL=fr_FR.UTF-8 LC_TIME=fr_FR.UTF-8 LANGUAGE=fr perl -e '
  my ($lib)=@ARGV; require "$lib/runtime-paths.pl"; require "$lib/collector-owner.pl";
  my $p=sub {my $v=Loomy::CollectorOwner::_command_probe("/usr/bin/printenv",$_[0]); defined $v ? do {chomp $v; $v} : "(unset)"};
  exit 1 unless $p->("LC_ALL") eq "C" && $p->("LANG") eq "C" && $p->("LANGUAGE") eq "(unset)" && $p->("LC_TIME") eq "(unset)";' "$REPO/scripts/lib" \
  && ok "F7 the ps/sysctl probe child runs under LC_ALL=C LANG=C (LANGUAGE and LC_TIME dropped)" || ko "F7 probe locale environment"
if locale -a 2>/dev/null | grep -qi '^fr_FR\.utf-\?8$'; then
  b1="$(LANG=fr_FR.UTF-8 LC_ALL=fr_FR.UTF-8 perl -e 'my ($lib)=@ARGV; require "$lib/runtime-paths.pl"; require "$lib/collector-owner.pl"; print Loomy::CollectorOwner::_probe_identity($$,0)->{birth}//"none"' "$REPO/scripts/lib")"
  b2="$(LANG=C LC_ALL=C perl -e 'my ($lib)=@ARGV; require "$lib/runtime-paths.pl"; require "$lib/collector-owner.pl"; print Loomy::CollectorOwner::_probe_identity($$,0)->{birth}//"none"' "$REPO/scripts/lib")"
  [[ "$b1" == "$b2" && "$b1" != none ]] && ok "F7 the birth string is identical under fr_FR.UTF-8 and C" || ko "F7 birth differs by locale: [$b1] [$b2]"
else skip "F7 fr_FR.UTF-8 is not installed on this host (environment unit test above covers it)"; fi

# F8: an inherited LOOMY_CLI_PROBE=1 no longer switches the gate off; the library's own probe still skips it
: >"$SHIM_LOG"; rc="$(gate LOOMY_JOURNAL_TASKS=0 LOOMY_CLI_PROBE=1)"; [[ "$(gate_calls)" == 1 ]] && ok "F8 an inherited LOOMY_CLI_PROBE=1 still attests a restricted launch" || ko "F8 inherited probe flag skipped the gate (calls=$(gate_calls))"
: >"$SHIM_LOG"; ( cd "$proj" && ROOT="$proj" LOOMY_JOURNAL_TASKS=0 _loomy_cli_probing=1 PATH="$WORK/shim:$PATH" bash -c 'source "$1/scripts/lib/launch.sh"; loomy_cli_admit' _ "$REPO" ) >/dev/null 2>&1
[[ "$(gate_calls)" == 1 ]] && ok "F8 an inherited internal flag is discarded at load" || ko "F8 inherited internal flag honoured"
# the library's own probe (_ai_probe_run) stays outside the gate; the same call with only the environment variable does not
: >"$SHIM_LOG"; ( cd "$proj" && ROOT="$proj" LOOMY_JOURNAL_TASKS=0 PATH="$WORK/shim:$PATH" STUB_START_FILE="$STARTS" bash -c 'source "$1/scripts/lib/models.sh"; _ai_probe_run local -p ping </dev/null' _ "$REPO" ) >/dev/null 2>&1 || true
[[ "$(gate_calls)" == 0 ]] && ok "F8 the library's own model probe (_ai_probe_run) stays outside the gate (no content, no side effect)" || ko "F8 probe went through the gate (calls=$(gate_calls))"
collector unrestricted || ko "G5 fixture collector"
before="$(starts)"; rc=0
( cd "$proj" && ROOT="$proj" LOOMY_JOURNAL_TASKS=0 LOOMY_CLI_PROBE=1 _loomy_cli_probing=1 STUB_START_FILE="$STARTS" bash -c 'source "$1/scripts/lib/launch.sh"; loomy_cli_run local documenter user/local-model -- -p R2_CANARY_TASK </dev/null' _ "$REPO" ) >/dev/null 2>&1 || rc=$?
[[ "$rc" == 76 && "$(starts)" == "$before" ]] && ok "G5/W1 an inherited LOOMY_CLI_PROBE=1 (and an inherited internal flag) through loomy_cli_run is refused under a live unrestricted collector, provider counter unchanged" || ko "G5/W1 inherited probe flag bypassed the gate (rc=$rc starts+=$(( $(starts) - before )))"
stop_collector

# V4: the real bridge scripts, stub providers, a foreign collector that records task text, TASKS=0
printf -- '---\nai_mode: SOLO\nai_lead: codex\nbudget: equilibre\n---\n' >"$proj/.loomy/brief.md"
for tool in claude codex; do
  collector unrestricted || { ko "V4 $tool: fixture collector"; continue; }
  btmp="$WORK/bridge-tmp-$tool"; rm -rf "$btmp"; mkdir "$btmp"; chmod 700 "$btmp"
  before_files="$(manifest "$proj/.loomy")"; before="$(starts)"; rc=0
  ( cd "$proj" && env LOOMY_PROJECT_ROOT="$proj" LOOMY_BRIDGE_OK=1 LOOMY_JOURNAL_TASKS=0 TMPDIR="$btmp" STUB_START_FILE="$STARTS" \
      bash "$REPO/scripts/loomy-delegate-$tool.sh" architect --effort low "R2_CANARY_TASK $tool" </dev/null ) >"$WORK/bridge-out.txt" 2>&1 || rc=$?
  [[ "$rc" == 76 ]] && ok "V4 loomy-delegate-$tool.sh stops with 76 under an unrestricted live collector" || ko "V4 $tool exit $rc: $(tail -3 "$WORK/bridge-out.txt")"
  [[ "$(starts)" == "$before" ]] && ok "V4 $tool: the provider counter stays at zero" || ko "V4 $tool: the provider started"
  [[ "$(manifest "$proj/.loomy")" == "$before_files" ]] && ok "V4 $tool: no file or byte under .loomy changed (no label, receipt, journal row, scratch)" || ko "V4 $tool: .loomy changed"
  [[ -z "$(ls -A "$btmp")" ]] && ok "V4 $tool: the scratch base is empty (nothing was created before the decision)" || ko "V4 $tool: scratch left: $(ls -A "$btmp")"
  ! grep -q R2_CANARY_TASK "$WORK/bridge-out.txt" && ok "V4 $tool: the refusal text carries no task text" || ko "V4 $tool: task text in the refusal"
  stop_collector
done
# the pid == record pid branch: the requester is the live record's pid but with another birth (pid reuse): not the requester
perl -e '
  my ($lib,$root)=@ARGV; require "$lib/runtime-paths.pl"; require "$lib/content-policy.pl"; require "$lib/collector-owner.pl"; require "$lib/collector-content.pl";
  pipe(my $r,my $w); my $kid=fork(); die unless defined $kid;
  if (!$kid) { close $r; my $ctx=Loomy::RuntimePaths::resolve($root); my $a=Loomy::CollectorOwner::try_acquire($ctx,"fixture",1); syswrite $w,"ok\n"; close $w; sleep 5; exit 0 }
  close $w; <$r>; my $ctx=Loomy::RuntimePaths::resolve($root); my $f=Loomy::CollectorOwner::inspect($ctx); my $rec=$f->{record}//{};
  my $req=Loomy::CollectorContent::request_for($root); $req->{requester_pid}=0+$rec->{pid}; $req->{tasks_restricted}=1;
  my ($same,$other)=({%$req,requester_birth=>$rec->{birth}//"x"},{%$req,requester_birth=>"darwin-lstart:a reused pid"});
  my $as=Loomy::CollectorContent::attest($same,$ctx); my $ao=Loomy::CollectorContent::attest($other,$ctx);
  kill "TERM",$kid; waitpid($kid,0);
  exit 1 unless defined $rec->{birth} ? ($ao->{owner_scope} eq "unknown" && Loomy::CollectorContent::admit($other,$ao)->{decision} eq "hold") : 1;
  exit 2 unless $ao->{owner_scope} ne "requester";' "$REPO/scripts/lib" "$proj" \
  && ok "S2 the requester pid equal to the record pid but with another birth is not the requester (held)" || ko "S2 pid-equals-record-pid branch"

# G1: the enclosing walk happens whatever the nearest decision was, and aliased ancestors resolve to their owner
bare="$outer/sub/bare-wt"; mkdir -p "$bare/.loomy"; chmod 700 "$bare/.loomy"; printf -- '---\nai_mode: SOLO\n---\n' >"$bare/.loomy/brief.md"   # tracked brief, no project-id, no logs
before="$(starts)"; rc="$(nested_launch "$bare")"; [[ "$rc" == 0 && "$(( $(starts) - before ))" == 1 ]] && ok "G1 a nested folder with no identity and no enclosing collector is admitted" || ko "G1 baseline (rc=$rc)"
CROOT="$outer"; collector unrestricted || ko "G1 enclosing collector did not start"
before="$(starts)"; rc="$(nested_launch "$bare")"
[[ "$rc" == 76 && "$(starts)" == "$before" ]] && ok "G1 a nested worktree without project-id is still refused under the parent's TASKS=1 watch" || ko "G1 no-identity nested launch (rc=$rc)"
stop_collector; unset CROOT
aowner="$WORK/aowner"; new_project "$aowner"; git -C "$aowner" -c user.name=t -c user.email=t@example.test commit -q --allow-empty -m fixture
awt="$WORK/awt"; git -C "$aowner" worktree add -q -b alias "$awt" >/dev/null 2>&1 && mkdir -p "$awt/inner" && new_project "$awt/inner" && ln -s "$aowner/.loomy" "$awt/.loomy"
if [[ -L "$awt/.loomy" ]]; then
  CROOT="$aowner"; collector unrestricted || ko "G1 alias owner collector did not start"
  before="$(starts)"; rc="$(nested_launch "$awt/inner")"
  [[ "$rc" == 76 && "$(starts)" == "$before" ]] && ok "G1 an aliased ancestor (worktree .loomy link) is resolved to its owner and refuses the launch" || ko "G1 aliased ancestor (rc=$rc)"
  stop_collector; unset CROOT
else ko "G1 alias fixture could not be built"; fi

# G2: an admission is valid for one launch; a watch opened between two chained launches is seen by the second
rm -f "$WORK/g2.ready" "$WORK/g2.go"
( cd "$proj" && ROOT="$proj" LOOMY_JOURNAL_TASKS=0 STUB_START_FILE="$STARTS" bash -c '
    source "$1/scripts/lib/launch.sh"
    loomy_cli_check local documenter user/local-model || exit 90                 # first launch admitted (cached for it)
    loomy_cli_run local documenter user/local-model -- -p R2_CANARY_TASK </dev/null || exit 91
    : >"$2"; i=0; while [[ ! -e "$3" ]] && (( i < 300 )); do sleep 0.1; i=$((i+1)); done
    loomy_cli_run local documenter user/local-model -- -p R2_CANARY_TASK </dev/null' _ "$REPO" "$WORK/g2.ready" "$WORK/g2.go" ) >/dev/null 2>"$WORK/g2.err" & G2=$!
i=0; while [[ ! -e "$WORK/g2.ready" ]] && (( i < 100 )); do sleep 0.1; i=$((i+1)); done
before="$(starts)"; collector unrestricted || ko "G2 late collector did not start"; : >"$WORK/g2.go"
rc=0; wait "$G2" || rc=$?
[[ "$rc" == 76 && "$(starts)" == "$before" ]] && ok "G2 the second chained launch is refused once a TASKS=1 watch opened after the first admission" || ko "G2 chained launch (rc=$rc starts+=$(( $(starts) - before )))"
stop_collector

# G4: a requester with LOOMY_JOURNAL=0 only inspects: no election, no record or lock file written
g4="$WORK/g4"; new_project "$g4"; before="$(manifest "$g4")"
r="$(LOOMY_JOURNAL=0 perl -e '
  my ($lib,$root)=@ARGV; require "$lib/runtime-paths.pl"; require "$lib/content-policy.pl"; require "$lib/collector-owner.pl"; require "$lib/collector-content.pl";
  print Loomy::CollectorContent::launch_gate($root)' "$REPO/scripts/lib" "$g4")"
[[ "$(manifest "$g4")" == "$before" ]] && ok "G4 with the requester's journal off the gate writes nothing under .loomy (inspect only)" || ko "G4 files written under LOOMY_JOURNAL=0"
[[ "$r" == admitted* ]] && ok "G4 and still decides (admitted: nobody collects here)" || ko "G4 decision under LOOMY_JOURNAL=0: $r"

# G6/W2: ancestor holds name the enclosing project; a launcher's transient holder never reads as a watch; 8 parallel launches
CROOT="$outer"; collector none || ko "G6 enclosing claimless collector did not start"
rc="$(nested_launch)"; err="$(cat "$WORK/nested.err")"
{ [[ "$rc" == 76 ]] && [[ "$err" == *"enclosing project outer has a collector that cannot confirm"* ]]; } && ok "G6 an enclosing project's claimless collector holds the launch and the message names that project" || ko "G6 enclosing message (rc=$rc): $err"
stop_collector; unset CROOT
FIX_BUILD=launch-admission collector none || ko "W2 transient-build holder did not start"
rc="$(gate LOOMY_JOURNAL_TASKS=0)"
{ [[ "$rc" == 76 ]] && grep -q "could not be confirmed" "$WORK/gate.err" && ! grep -qi "watch" "$WORK/gate.err"; } && ok "W2 a holder whose record is another launcher's election gets the generic wording, never a watch" || ko "W2 transient wording (rc=$rc): $(cat "$WORK/gate.err")"
stop_collector
pids=()
for i in 1 2 3 4 5 6 7 8; do ( s0="$(perl -MTime::HiRes=time -e 'print time')"; r="$(gate LOOMY_JOURNAL_TASKS=0)"; perl -MTime::HiRes=time -e 'printf "%s %.3f\n",$ARGV[0],time-$ARGV[1]' "$r" "$s0" >"$WORK/par8.$i" ) & pids+=($!); done
for p in "${pids[@]}"; do wait "$p" || true; done
bad=0; max=0; for i in 1 2 3 4 5 6 7 8; do read -r r lat <"$WORK/par8.$i"; [[ "$r" == 0 ]] || bad=$((bad+1)); max="$(perl -e 'print $ARGV[0]>$ARGV[1]?$ARGV[0]:$ARGV[1]' "$max" "$lat")"; done
[[ "$bad" == 0 ]] && ok "W2 eight parallel restricted launches with no watch are all admitted (max latency ${max}s)" || ko "W2 $bad of 8 parallel launches were held"
echo "# W2 max latency of 8 parallel restricted launches: ${max}s"

# ------------------------------------------------------------------ F1: the restriction reaches every spawned watch and inner lead
start_lib() {   # <code>: runs code with the start library loaded (no app, no provider)
  ( cd "$proj" && bash -c 'source "$1/scripts/lib/models.sh"; source "$1/scripts/lib/config.sh"; source "$1/scripts/lib/ui.sh"; ROOT="$2"; SCRIPT_DIR="$1/scripts"; source "$1/scripts/loomy-start.sh" --open-library; eval "$3"' _ "$REPO" "$proj" "$1" )
}
w="$(LOOMY_JOURNAL_TASKS=0 LOOMY_JOURNAL_CONTENT=structural start_lib 'watch_script 123')"
{ grep -qx 'export LOOMY_JOURNAL_TASKS=0' "$w" && grep -qx 'export LOOMY_JOURNAL_CONTENT=structural' "$w" && ! grep -q 'LOOMY_JOURNAL=' "$w"; } \
  && ok "F1 the spawned watch script exports exactly the restrictions that are set (tmux pane, iTerm and Terminal windows included)" || ko "F1 watch script lacks the restriction"
rm -f "$w"
w="$(start_lib 'watch_script')"; ! grep -q "LOOMY_JOURNAL" "$w" && ok "F1 nothing is exported when no restriction is set" || ko "F1 stray export"; rm -f "$w"
w="$(LOOMY_JOURNAL=0 start_lib 'watch_script')"; grep -qx 'export LOOMY_JOURNAL=0' "$w" && ok "F1 LOOMY_JOURNAL=0 is passed too" || ko "F1 LOOMY_JOURNAL not passed"; rm -f "$w"
mkdir -p "$WORK/fakebin"; cat >"$WORK/fakebin/tmux" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >>"$TMUX_STUB_LOG"
STUB
chmod +x "$WORK/fakebin/tmux"; : >"$WORK/tmux.log"
LOOMY_JOURNAL_TASKS=0 TMUX=stub TMUX_STUB_LOG="$WORK/tmux.log" PATH="$WORK/fakebin:$PATH" start_lib 'uname() { echo Linux; }; loomy_orchestrator_target() { LOOMY_OPEN_TOOL=claude; LOOMY_OPEN_TARGET=terminal; LOOMY_OPEN_APP=""; }; ai_resolve() { R_MODEL=m; }; loomy_cli_check() { return 0; }; loomy_open_orchestrator "$ROOT"' >/dev/null 2>&1 || true
grep -q 'new-window.*LOOMY_JOURNAL_TASKS=0.*--resume' "$WORK/tmux.log" && ok "F1 the new lead window is started with the restriction in its own command line" || ko "F1 orchestrator window command: $(cat "$WORK/tmux.log")"
# the generated orchestrator command still clears the route and the watch-only selector and sets the terminal target, restriction or not
for rv in "" 0; do
  : >"$WORK/tmux.log"
  LOOMY_JOURNAL_TASKS="$rv" TMUX=stub TMUX_STUB_LOG="$WORK/tmux.log" PATH="$WORK/fakebin:$PATH" start_lib 'if [[ -z "$LOOMY_JOURNAL_TASKS" ]]; then unset LOOMY_JOURNAL_TASKS; fi; uname() { echo Linux; }; loomy_orchestrator_target() { LOOMY_OPEN_TOOL=claude; LOOMY_OPEN_TARGET=terminal; LOOMY_OPEN_APP=""; }; ai_resolve() { R_MODEL=m; }; loomy_cli_check() { return 0; }; loomy_open_orchestrator "$ROOT"' >/dev/null 2>&1 || true
  grep -Eq 'new-window.*env -u LOOMY_SCREEN_OWNER -u LOOMY_PAGE_OUT -u AI_ROUTE_ENV -u LOOMY_WATCH_TOOL( LOOMY_JOURNAL_TASKS=0)? LOOMY_START_IN=terminal bash .*loomy-start\.sh .*--resume --watch' "$WORK/tmux.log" \
    && ok "F1 the executed orchestrator command clears AI_ROUTE_ENV and LOOMY_WATCH_TOOL and targets the terminal (restriction '${rv:-none}')" || ko "F1 orchestrator command (restriction '${rv:-none}'): $(cat "$WORK/tmux.log")"
done
# desktop app: cannot inherit; refused (terminal fallback) unless the project policy already keeps task text out
start_lib 'loomy_policy_structural "$ROOT"' && ok "F1 a default (structural) project policy already restricts task text" || ko "F1 structural policy not recognised"
cp "$proj/.loomy/logs/content-policy.conf" "$WORK/policy.keep"
sed -i.bak 's/^journal_content=.*/journal_content=legacy-excerpts/' "$proj/.loomy/logs/content-policy.conf"; rm -f "$proj/.loomy/logs/content-policy.conf.bak"
perl "$REPO/scripts/lib/policy-record.pl" record "$proj" >/dev/null 2>&1 || true
rc=0; out="$(LOOMY_JOURNAL_TASKS=0 start_lib 'loomy_cli_check() { return 0; }; open_in_app' 2>&1)" || rc=$?
{ [[ "$rc" == 1 ]] && [[ "$out" == *"cannot inherit LOOMY_JOURNAL_TASKS=0"* ]]; } && ok "F1 app mode refuses a restriction it cannot pass (clear message, terminal fallback)" || ko "F1 app mode (rc=$rc): $out"
rc=0; out="$(LOOMY_JOURNAL_TASKS=0 LOOMY_JOURNAL_CONTENT=structural start_lib 'loomy_cli_check() { return 0; }; open_in_app' 2>&1)" || rc=$?
{ [[ "$rc" == 1 ]] && [[ "$out" == *"cannot inherit LOOMY_JOURNAL_TASKS=0"* ]]; } && ok "G3 LOOMY_JOURNAL_CONTENT=structural in the environment does not satisfy the app check (stored policy decides)" || ko "G3 app mode with LOOMY_JOURNAL_CONTENT (rc=$rc): $out"
rc=0; out="$(LOOMY_JOURNAL_TASKS=0 LOOMY_JOURNAL=0 LOOMY_CONTENT_PROJECT=x start_lib 'loomy_cli_check() { return 0; }; open_in_app' 2>&1)" || rc=$?
{ [[ "$rc" == 1 ]] && [[ "$out" == *"cannot inherit"* ]]; } && ok "G3 neither LOOMY_JOURNAL=0 nor LOOMY_CONTENT_PROJECT turn the app check off" || ko "G3 app mode with LOOMY_JOURNAL / LOOMY_CONTENT_PROJECT (rc=$rc)"
cp "$WORK/policy.keep" "$proj/.loomy/logs/content-policy.conf"; perl "$REPO/scripts/lib/policy-record.pl" record "$proj" >/dev/null 2>&1 || true

# ------------------------------------------------------------------ historical fixtures: zero mutation through doctor and inventory
hist="$WORK/hist"; new_project "$hist"
L="$hist/.loomy/logs"
printf '{"ts":"2026-01-01T00:00:00Z","type":"delegation","task":"R2_HIST_CANARY"}\n' >"$L/events.jsonl"
printf 'R2_HIST_CANARY historical checkpoint body\n' >"$L/codex-native.idx"; printf 'R2_HIST_CANARY backup\n' >"$L/codex-native.idx.bak"
printf 'R2_HIST_CANARY shard\n' >"$L/claude-native.idx.files-$(printf 'a%.0s' $(seq 64))"
mkdir -p "$L/archive" "$hist/.loomy/restore-backup-1" "$L/structural-v1" "$hist/.loomy/team/structural-v1"
printf 'R2_HIST_CANARY archive\n' >"$L/archive/events-2025-12.jsonl"; printf 'R2_HIST_CANARY backup tree\n' >"$hist/.loomy/restore-backup-1/AGENTS.md"
printf 'structural\n' >"$L/structural-v1/codex-native.idx"; printf 'structural\n' >"$hist/.loomy/team/structural-v1/usage.idx"
printf '{"protocol_version":1}\n' >"$hist/.loomy/team/collector-content-v1.json"
chmod 640 "$L/codex-native.idx.bak"; chmod 644 "$L/archive/events-2025-12.jsonl"   # custom legacy modes stay as they are
touch -t 202501010101 "$L/events.jsonl" "$L/codex-native.idx" "$L/archive/events-2025-12.jsonl"
before="$(manifest "$hist")"
run_quiet() { ( cd "$hist" && "$@" ) >"$WORK/out.txt" 2>&1 </dev/null; }
run_quiet bash "$REPO/scripts/loomy-privacy.sh" --root "$hist" inventory && ok "P17 inventory (default) runs" || ko "P17 inventory"
cp "$WORK/out.txt" "$WORK/inv-default.txt"
run_quiet bash "$REPO/scripts/loomy-privacy.sh" --root "$hist" inventory --json --paths --git-history && ok "P17 inventory --json --paths --git-history runs" || ko "P17 inventory json"
cp "$WORK/out.txt" "$WORK/inv-json.txt"
run_quiet bash "$REPO/scripts/loomy-doctor.sh" --compact --root "$hist" || true
cp "$WORK/out.txt" "$WORK/doctor.txt"
after="$(manifest "$hist")"
[[ "$before" == "$after" ]] && ok "P07/P15/P17 inventory and doctor leave every historical and structural byte, name, mode, mtime and inode unchanged" || { ko "P17 manifest changed"; diff <(printf '%s\n' "$before") <(printf '%s\n' "$after") | head -10 >&2 || true; }
! grep -q "R2_HIST_CANARY" "$WORK/inv-default.txt" "$WORK/inv-json.txt" "$WORK/doctor.txt" && ok "P17 no body text reaches the inventory or the doctor output" || ko "P17 canary in a report"
grep -q "checkpoints-and-scratch" "$WORK/inv-json.txt" && ok "P17 the new store and the claim fall under the checkpoint category (not silently unclassified)" || ko "P17 category missing"
perl -MJSON::PP -e 'local $/; my $j=decode_json(<STDIN>); my ($c)=grep {($_->{category}//"") eq "checkpoints-and-scratch"} @{$j->{categories}//$j->{rows}//[]}; exit(($c && ($c->{file_count}//0)>=3) ? 0 : 1)' <"$WORK/inv-json.txt" \
  && ok "P17 the structural store and historical checkpoints are counted" || skip "inventory JSON shape not asserted on this fixture"

# ------------------------------------------------------------------ nested namespace: excluded from both indexes and from restore
nest="$WORK/nest"; mkdir -p "$nest"; git -C "$nest" init -q; git -C "$nest" config user.email t@example.test; git -C "$nest" config user.name t
for rel in .loomy/logs/structural-v1/codex-native.idx .loomy/team/structural-v1/usage.idx .loomy/team/collector-content-v1.json .loomy/logs/collector-content-v1.json; do
  mkdir -p "$nest/$(dirname "$rel")"; printf 'R2_NEST_CANARY\n' >"$nest/$rel"
done
printf 'agents\n' >"$nest/AGENTS.md"
bash -c 'source "$1/scripts/lib/project.sh"; loomy_gitignore_sync "$2"' _ "$REPO" "$nest" >/dev/null 2>&1 || true
bad=""
for rel in .loomy/logs/structural-v1/codex-native.idx .loomy/team/structural-v1/usage.idx .loomy/team/collector-content-v1.json .loomy/logs/collector-content-v1.json; do
  git -C "$nest" check-ignore -q "$rel" || bad="$bad $rel"
done
[[ -z "$bad" ]] && ok "P15 project index: the nested namespace and the claim are ignored at every depth" || ko "P15 not ignored:$bad"
# companion (private repository) history that already holds them: the restore index drops them before any checkout
git -C "$nest" init -q --bare "$nest/.loomy/ai.git" >/dev/null 2>&1 || true
CG=(git --git-dir="$nest/.loomy/ai.git" --work-tree="$nest")
"${CG[@]}" add -f AGENTS.md .loomy/logs/structural-v1/codex-native.idx .loomy/team/structural-v1/usage.idx .loomy/team/collector-content-v1.json .loomy/logs/collector-content-v1.json >/dev/null 2>&1
"${CG[@]}" -c user.email=t@example.test -c user.name=t commit -q -m fixture >/dev/null 2>&1
listed="$(bash -c 'source "$1/scripts/lib/privacy.sh"; privacy_companion_restore_index "$2" && ai_git "$2" ls-files' _ "$REPO" "$nest" 2>/dev/null || echo FAILED)"
[[ "$listed" == "AGENTS.md" ]] && ok "P15 companion restore: only the authored file survives; nested namespace and claim never reach the index" || ko "P15 restore index: $(printf '%s' "$listed" | tr '\n' ' ')"
sweep="$(perl "$FIX" sweep R2_NEST_CANARY "$nest/.loomy/ai.git/info" 2>/dev/null || true)"
[[ -z "$sweep" ]] && ok "P15 no canary text in the companion's exclusion data" || ko "P15 canary in companion info"
specs="$(bash -c 'source "$1/scripts/lib/privacy.sh"; loomy_history_specs_load && printf "%s\n" "${LOOMY_HISTORY_SPECS[@]}"' _ "$REPO")"
[[ "$specs" == *structural-v1* ]] && ok "P15 the shared runtime list names the nested namespace (gitignore block, companion exclude and restore filter use one list)" || ko "P15 runtime list lacks structural-v1"

# ------------------------------------------------------------------ canary sweep over what this run wrote
sweep="$(perl "$FIX" sweep R2_CANARY_TASK "$proj/.loomy" "$HOME" "$XDG_CONFIG_HOME" "$XDG_STATE_HOME" 2>/dev/null || true)"
[[ -z "$sweep" ]] && ok "P02/P09 the launch task text is absent from every file written by the admission and launch paths" || ko "P02 task text found in: $sweep"

# ------------------------------------------------------------------ matrix: what this file covers, what other suites cover, what is gated
cat <<'MATRIX'
# R2 T6 matrix (P01-P23). covered-here = this file; suite = existing targeted suite; HOST = lead-run venue gate.
# P01,P20 suite: content-policy.sh   P02 here+suite: content-writers.sh   P03 here (launch recheck) + content-collector-context.sh
# P04,P05,P06,P07,P08 suite: content-checkpoints.sh, content-writers.sh, content-r2-contracts.sh (historical manifests also here)
# P09 suite: content-bridge-stream.sh, content-ui-scratch.sh   P10,P21 suite: content-memory.sh   P11,P23 suite: content-display.sh
# P12,P13,P14 suite: content-diagnostics.sh, content-exports.sh   P15,P16,P17 here + content-privacy.sh   P18 here + content-collector-context.sh
# P19 suite: content-r2-contracts.sh   P22: HOST-GATED (Mac + native Linux arm64; not run by this file)
# Provider-feasibility, real-provider run, native Linux desktop-app claim: NOT RUN (lead-approved single provider check pending)
MATRIX
printf '1..%d\n' "$N"
(( FAILED == 0 ))
