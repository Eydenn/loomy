#!/usr/bin/env bash
# Targeted native Codex lifecycle, rendering, bounded-read and privacy regressions.
set -euo pipefail
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=fixtures/watchdog.sh
source "$REPO/tests/fixtures/watchdog.sh"
WORK="$(mktemp -d "/tmp/loomy-native-tests.XXXXXX")"
# shellcheck source=lib/guard.sh
source "$REPO/tests/lib/guard.sh"
OWNER=""
test_guard_cleanup() { [[ -z "$OWNER" ]] || { kill "$OWNER" 2>/dev/null || true; wait "$OWNER" 2>/dev/null || true; }; }
trap 'exit 143' TERM HUP
trap 'exit 130' INT
mkdir -p "$WORK/tmp"
export TMPDIR="$WORK/tmp"
export HOME="$WORK/home" XDG_CONFIG_HOME="$WORK/config" CODEX_HOME="$WORK/codex"
export PATH="$REPO/tests/stubs:$LOOMY_TEST_TOOLS:/usr/bin:/bin:/usr/sbin:/sbin"
export NO_COLOR=1 LOOMY_LANG=en LOOMY_NO_AUTOUPDATE=1 LOOMY_CATALOG_CHECK=0 LOOMY_HOME="$REPO"
# Existing title/rendering cases exercise explicit compatibility. Structural
# writers and granted native labels are covered separately in content-writers.sh.
export LOOMY_FIXTURE_CONTENT=legacy-excerpts
unset LOOMY_DELEGATION LOOMY_PROJECT_ROOT CODEX_THREAD_ID LOOMY_JOURNAL LOOMY_JOURNAL_TASKS LOOMY_SCREEN_OWNER LOOMY_PAGE_OUT AI_ROUTE_ENV LOOMY_WATCH_TOOL LOOMY_UI_LANG LOOMY_FIXTURE_NOW
mkdir -p "$HOME" "$XDG_CONFIG_HOME"
ROOT="$WORK/project"; J="$ROOT/.loomy/logs/events.jsonl"
PASS=0
check() { local title="$1"; shift; if test_step "$@"; then PASS=$(( PASS + 1 )); printf 'ok %s\n' "$title"; else printf 'FAIL %s\n' "$title" >&2; exit 1; fi; }
fixture() { perl "$REPO/tests/fixtures/codex-native.pl" "$1" "$ROOT" "$CODEX_HOME/sessions" "${OWNER:-$$}"; }
poll() { perl "$REPO/scripts/lib/codex-native.pl" "$ROOT" "$CODEX_HOME/sessions"; }
json_check() {
  perl -MJSON::PP -e 'my $test=shift; my @all; while (<>) { my $d=eval{decode_json($_)}; push @all,$d if ref($d) eq "HASH" } my @native=grep {($_->{bridge}//"") eq "codex-native"} @all; eval $test; die $@ if $@;' "$1" "$J"
}
count_start() { json_check 'die unless (grep {$_->{type} eq "delegation_start"} @native)==3'; }
drain_root() {
  perl -MJSON::PP -e 'my ($module,$root,$sessions)=@ARGV; require $module; for(1..256){Loomy::CodexNative::poll($root,$sessions); open my $h,"<","$root/.loomy/logs/structural-v1/codex-native.idx" or die; my $s=decode_json(do{local $/;<$h>}); for my $path(keys %{$s->{files}}){my $f=$s->{files}{$path}; next if $f->{meta}{parent} || $f->{meta}{id}!~/000001$/; exit 0 if $f->{at_eof} && $f->{offset}==(-s $path)}} die "root did not finish bounded catch-up\n";' "$REPO/scripts/lib/codex-native.pl" "$ROOT" "$CODEX_HOME/sessions"
}
# Reproduce the old UTC-midnight failure without waiting or changing the host clock.
ROOT="$WORK/midnight"; export CODEX_HOME="$WORK/midnight-codex"
LOOMY_FIXTURE_NOW=1791849599 fixture seed
LOOMY_FIXTURE_NOW=1791849601 fixture root-context
check 'fixture append retains the seeded UTC date across midnight' perl -MJSON::PP -e '
  my ($root,$sessions)=@ARGV; open my $f,"<","$root/.fixture-clock" or die;
  die unless <$f> == 1791849599;
  my @paths=glob "$sessions/*/*/*/rollout-fixture-00000000-0000-4000-8000-000000000001.jsonl";
  die unless @paths==1; open my $r,"<",$paths[0] or die;
  my @rows=map {decode_json($_)} <$r>;
  die unless @rows==3 && $rows[-1]{type} eq "turn_context" && $rows[-1]{timestamp} eq "2026-10-12T23:59:19Z";
' "$ROOT" "$CODEX_HOME/sessions"
ROOT="$WORK/project"; J="$ROOT/.loomy/logs/events.jsonl"; export CODEX_HOME="$WORK/codex"
fixture seed
check 'first poll discovers three agents' poll
check 'three distinct starts' count_start
check 'real model and effort, owner identity only, no usage or private content' json_check 'my %c=map {$_->{agent_id}=>1} grep {$_->{type} eq "delegation_activity" && ($_->{model}//"") eq "gpt-6-luna" && ($_->{effort}//"") eq "max"} @native; die unless keys(%c)==3; for(@native){die if exists($_->{pid}) || !$_->{owner_pid} || $_->{pid_role} ne "owner" || exists($_->{tokens_in}) || exists($_->{cost_usd})} die if grep {($_->{type}//"") eq "usage"} @all; die if encode_json(\@all)=~/PRIVATE_|Excluded|Unrelated|nonexistent-fixture/;'
cp "$J" "$WORK/before-restart"
check 'restart poll' poll
check 'restart appends nothing' cmp "$J" "$WORK/before-restart"
rm "$ROOT/.loomy/logs/structural-v1/codex-native.idx"
check 'lost checkpoint recovers stable journal keys' poll
check 'lost checkpoint replay appends nothing' cmp "$J" "$WORK/before-restart"
check 'checkpoint and journal are private' perl -e 'for(@ARGV){die if ((stat($_))[2]&0777)!=0600}' "$J" "$ROOT/.loomy/logs/structural-v1/codex-native.idx"
for layout in live tree diagram status; do
  case "$layout" in
    live) COLUMNS=170 LINES=65 bash "$REPO/scripts/loomy-tree.sh" --root "$ROOT" --once >"$WORK/$layout" 2>&1 ;;
    tree|diagram) LOOMY_TREE="$([[ "$layout" == tree ]] && echo list || echo diagram)" COLUMNS=170 LINES=65 bash "$REPO/scripts/loomy-tree.sh" --root "$ROOT" >"$WORK/$layout" 2>&1 ;;
    status) COLUMNS=170 LINES=65 bash "$REPO/scripts/loomy-status.sh" --root "$ROOT" >"$WORK/$layout" 2>&1 ;;
  esac
  check "$layout shows three distinct task identities" perl -0777 -e 'my $s=<>; for(qw(consolidation enrichment review)){die unless $s=~/\b\Q$_\E\b/} die if $s=~/Excluded|Unrelated|PRIVATE_/' "$WORK/$layout"
done
check 'live view explicitly marks unknown native usage' grep -q 'native usage unknown' "$WORK/live"
fixture finish; check 'finish/abort/partial poll' poll
check 'terminal states do not confer review approval' json_check 'my @e=grep {$_->{type} eq "delegation"} @native; die unless @e==3; die unless (grep {$_->{outcome} eq "done"} @e)==1 && (grep {$_->{outcome} eq "interrupted"} @e)==1 && (grep {$_->{outcome} eq "partial"} @e)==1; die if grep {exists($_->{approved}) || exists($_->{review_approved})} @e;'
fixture later; check 'later turn poll' poll
check 'later turn uses new identity and observable waiting state' json_check 'die unless (grep {$_->{type} eq "delegation_start"} @native)==4; die unless grep {($_->{activity}//"") eq "waiting" && ($_->{state}//"") eq "waiting"} @native;'
fixture supersede; check 'missing terminal predecessor poll' poll
check 'superseded turn is unknown, not successful' json_check 'die unless grep {$_->{type} eq "delegation" && ($_->{status}//"") eq "unknown" && $_->{outcome} eq "unknown"} @native;'
fixture unknown; fixture blocked; check 'unknown and blocked poll' poll
check 'unknown final text remains unknown; blocked stays blocked' json_check 'die unless grep {$_->{type} eq "delegation" && $_->{outcome} eq "unknown" && $_->{status} eq "ok"} @native; die unless grep {$_->{type} eq "delegation" && $_->{outcome} eq "blocked"} @native;'
COLUMNS=170 LINES=65 bash "$REPO/scripts/loomy-stats.sh" --root "$ROOT" >"$WORK/native-stats" 2>&1
check 'native-only stats show unknown usage, not measured model/duration rows' perl -0777 -e 'my $s=<>; die unless $s=~/native usage unknown/; die if $s=~/BY MODEL|BY ROLE|in total .*on average|nothing logged yet/;' "$WORK/native-stats"
fixture bridge-stats
COLUMNS=170 LINES=65 bash "$REPO/scripts/loomy-stats.sh" --root "$ROOT" >"$WORK/mixed-stats" 2>&1
check 'mixed stats retain bridge aggregates and exclude native turns' perl -0777 -e 'my $s=<>; die unless $s=~/native usage unknown/ && $s=~/fixture-model/ && $s=~/10 s in total .*10 s on average/; die if $s=~/gpt-6-luna/;' "$WORK/mixed-stats"

# Compaction repeats the live owner start; its original boundary still owns earlier child turns.
ROOT="$WORK/compact-before"; J="$ROOT/.loomy/logs/events.jsonl"; export CODEX_HOME="$WORK/compact-before-codex"
fixture compact-seed; fixture compact
check 'compact before first native ingestion poll' poll
check 'precompact child turns remain associated with the original owner' json_check 'my @s=grep {$_->{type} eq "delegation_start"} @native; die unless @s==3 && !grep {($_->{session}//"") ne "00000000-0000-4000-8000-000000000001"} @s;'
check 'compact owner index keeps its initial live boundary' perl -MJSON::PP -e 'my ($index,$journal)=@ARGV; open my $i,"<",$index or die; my $s=decode_json(do{local $/;<$i>}); my @o=values %{$s->{owners}}; open my $j,"<",$journal or die; my @e=map {decode_json($_)} <$j>; my ($first)=grep {($_->{type}//"") eq "session" && ($_->{event}//"") eq "start"} @e; die unless @o==1 && $o[0]{ts} eq $first->{ts} && $o[0]{session} eq $first->{session};' "$ROOT/.loomy/logs/structural-v1/codex-native.idx" "$J"

ROOT="$WORK/compact-active"; J="$ROOT/.loomy/logs/events.jsonl"; export CODEX_HOME="$WORK/compact-active-codex"
fixture compact-seed; check 'initial active native ingestion' poll
fixture compact; check 'compact after active native ingestion' poll
check 'compact preserves active native rows without replay duplicates' json_check 'die unless (grep {$_->{type} eq "delegation_start"} @native)==3 && (grep {$_->{type} eq "delegation_activity"} @native)==6 && !grep {$_->{type} eq "delegation"} @native;'
fixture claude-later
AI_LEAD=claude LOOMY_WATCH_TOOL=codex AI_ROUTE_ENV=claude COLUMNS=170 LINES=65 bash "$REPO/scripts/loomy-tree.sh" --root "$ROOT" --once >"$WORK/compact-tree-codex" 2>&1
check 'Codex watch filter wins over stale Claude route with both sessions open' perl -0777 -e 'my $s=<>; die unless $s=~/3 running/; for(qw(consolidation enrichment review)){die unless $s=~/\b\Q$_\E\b/} die if $s=~/No roles running/;' "$WORK/compact-tree-codex"
AI_LEAD=codex LOOMY_WATCH_TOOL=claude AI_ROUTE_ENV=codex COLUMNS=170 LINES=65 bash "$REPO/scripts/loomy-tree.sh" --root "$ROOT" --once >"$WORK/compact-tree-claude" 2>&1
check 'Claude watch filter wins over stale Codex route' perl -0777 -e 'my $s=<>; die unless $s=~/No roles running/; die if $s=~/3 running|consolidation|enrichment|review/;' "$WORK/compact-tree-claude"
env -u LOOMY_WATCH_TOOL -u AI_ROUTE_ENV AI_LEAD=codex COLUMNS=170 LINES=65 bash "$REPO/scripts/loomy-tree.sh" --root "$ROOT" --once >"$WORK/compact-tree-default" 2>&1
check 'unset watch filter shows both tool groups despite stale AI_ROUTE_ENV' perl -0777 -e 'my $s=<>; die unless $s=~/3 running/;' "$WORK/compact-tree-default"
env -u AI_ROUTE_ENV AI_LEAD=codex LOOMY_WATCH_TOOL=invalid COLUMNS=170 LINES=65 bash "$REPO/scripts/loomy-tree.sh" --root "$ROOT" --once >"$WORK/compact-tree-invalid" 2>&1
check 'invalid watch filter shows all tool groups' perl -0777 -e 'my $s=<>; die unless $s=~/3 running/;' "$WORK/compact-tree-invalid"
check 'app orchestrator fallback clears route and watch-only selector' grep -qF 'env -u AI_ROUTE_ENV -u LOOMY_WATCH_TOOL bash' "$REPO/scripts/loomy-start.sh"
check 'terminal orchestrator fallback clears route and watch-only selector' grep -qE 'env -u LOOMY_SCREEN_OWNER -u LOOMY_PAGE_OUT -u AI_ROUTE_ENV -u LOOMY_WATCH_TOOL ([$][{]renv\[@\][+]"[$][{]renv\[@\]\}"[}] )?LOOMY_START_IN=terminal bash' "$REPO/scripts/loomy-start.sh"

# Journal generations carry only live turn snapshots; history remains deduplicated.
ROOT="$WORK/rotation"; J="$ROOT/.loomy/logs/events.jsonl"; export CODEX_HOME="$WORK/rotation-codex"
fixture seed; poll
cp "$J" "$WORK/legacy-before"; fixture legacy-index; poll
check 'legacy checkpoint migration does not append duplicate starts' cmp "$J" "$WORK/legacy-before"
COLUMNS=170 LINES=65 bash "$REPO/scripts/loomy-tree.sh" --root "$ROOT" --once >"$WORK/rotation-before" 2>&1
cp "$J" "$WORK/rotation-source"
fixture rotate; poll
check 'new journal generation restores three stable starts with original source timestamps' perl -MJSON::PP -e 'my @logs; for my $file(@ARGV){open my $f,"<",$file or die; push @logs,[map {decode_json($_)} <$f>]} my %starts=map {$_->{id}=>$_} grep {$_->{type} eq "delegation_start"} @{$logs[0]}; my %activity; for(@{$logs[0]}){$activity{$_->{id}}=$_ if $_->{type} eq "delegation_activity"} my @s=grep {$_->{type} eq "delegation_start"} @{$logs[1]}; my @a=grep {$_->{type} eq "delegation_activity"} @{$logs[1]}; die unless @s==3 && @a==3; for(@s){die unless $starts{$_->{id}} && $_->{ts} eq $starts{$_->{id}}{ts} && $_->{turn_id} eq $starts{$_->{id}}{turn_id}} for(@a){die unless $_->{ts} eq $activity{$_->{id}}{ts} && $_->{activity} eq $activity{$_->{id}}{activity} && $_->{model} eq "gpt-6-luna" && $_->{effort} eq "max"} die if grep {$_->{type} eq "delegation" || $_->{type} eq "usage" || exists($_->{cost_usd}) || exists($_->{tokens_in})} @{$logs[1]};' "$WORK/rotation-source" "$J"
COLUMNS=170 LINES=65 bash "$REPO/scripts/loomy-tree.sh" --root "$ROOT" --once >"$WORK/rotation-after" 2>&1
check 'rendered three-agent list survives inode replacement' perl -0777 -e 'for(@ARGV){open my $f,"<",$_ or die; local $/; my $s=<$f>; die unless $s=~/3 running/; for(qw(consolidation enrichment review)){die unless $s=~/\b\Q$_\E\b/} die if $s=~/No roles running/;}' "$WORK/rotation-before" "$WORK/rotation-after"
cp "$J" "$WORK/rotation-restored"
check 'restart after restoration' poll
check 'unchanged restart after restoration appends nothing' cmp "$J" "$WORK/rotation-restored"
fixture truncate-journal; poll
check 'same-inode truncation restores three current turns' count_start
COLUMNS=170 LINES=65 bash "$REPO/scripts/loomy-tree.sh" --root "$ROOT" --once >"$WORK/truncation-after" 2>&1
check 'rendered list survives same-inode truncation' grep -q '3 running' "$WORK/truncation-after"
cp "$J" "$WORK/truncation-restored"; poll
check 'next poll after same-inode restoration appends nothing' cmp "$J" "$WORK/truncation-restored"

ROOT="$WORK/mixed-rotation"; J="$ROOT/.loomy/logs/events.jsonl"; export CODEX_HOME="$WORK/mixed-rotation-codex"
fixture seed; poll; fixture finish; poll; fixture later; poll
cp "$J" "$WORK/mixed-rotation-source"; fixture rotate; poll
# The poll first replays the archived suffix it had not read yet (its own latest appends), then moves to the new journal.
poll
check 'rotation restores only active later turn and keeps waiting state' json_check 'my @s=grep {$_->{type} eq "delegation_start"} @native; my @a=grep {$_->{type} eq "delegation_activity"} @native; die unless @s==1 && @a==1 && $s[0]{turn_id} eq "00000000-0000-4000-8000-000000000022" && $a[0]{activity} eq "waiting" && $a[0]{state} eq "waiting"; die if grep {$_->{type} eq "delegation" || $_->{type} eq "usage" || exists($_->{tokens_in}) || exists($_->{cost_usd})} @native;'
check 'archived historical completion keys remain deduplicated' perl -MJSON::PP -e 'my ($history,$index)=@ARGV; open my $f,"<",$history or die; my @e=map {decode_json($_)} <$f>; open my $h,"<",$index or die; my $s=decode_json(do{local $/;<$h>}); for(grep {$_->{type} eq "delegation" && ($_->{bridge}//"") eq "codex-native"} @e){die unless $s->{seen}{$_->{native_key}}}' "$WORK/mixed-rotation-source" "$ROOT/.loomy/logs/structural-v1/codex-native.idx"
COLUMNS=170 LINES=65 bash "$REPO/scripts/loomy-stats.sh" --root "$ROOT" >"$WORK/rotation-stats" 2>&1
check 'restored snapshots do not duplicate historical statistics' grep -q 'native usage unknown.*3 finished' "$WORK/rotation-stats"
cp "$J" "$WORK/mixed-rotation-restored"; poll
check 'mixed rotation restart is append-free' cmp "$J" "$WORK/mixed-rotation-restored"

check 'activity_value keeps every domain value including the terminal turn states and reads a foreign one as unknown' perl -e '
  require $ARGV[0]; for my $v (qw(start running busy idle waiting tool thinking output done failed interrupted)) {die "lost $v" unless Loomy::CodexNative::activity_value($v) eq $v}
  die "foreign value kept" unless Loomy::CodexNative::activity_value("PRIVATE_TEXT") eq "unknown" && Loomy::CodexNative::activity_value("") eq "unknown" && Loomy::CodexNative::activity_value(undef) eq "unknown";
  require $ARGV[1]; my $ctx={project_id=>"p".("a" x 64),source_roots=>["/x"],workspace_roots=>["/x"],policy_generation=>0};
  for my $v (qw(done failed interrupted)) {eval {Loomy::ContentPolicy::_checkpoint_primitive("activity",$v,$ctx); 1} or die "domain lacks $v"}
' "$REPO/scripts/lib/codex-native.pl" "$REPO/scripts/lib/content-policy.pl"

# R2 T1 fix (M2): rollback / re-upgrade of the native checkpoint. While an older Loomy runs (it never reads or writes the
# structural generation) the journal advances with the same stable-keyed events; on re-upgrade the structural generation is
# the older one and must neither re-emit what is already in the journal nor lose a cursor.
ROOT="$WORK/rollback"; J="$ROOT/.loomy/logs/events.jsonl"; export CODEX_HOME="$WORK/rollback-codex"
IDX="$ROOT/.loomy/logs/structural-v1/codex-native.idx"
fixture seed; poll
cp "$IDX" "$WORK/rollback-gen-before"
fixture finish; poll
cp "$J" "$WORK/rollback-journal"; cp "$IDX" "$WORK/rollback-gen-after"
check 'the generation kept before the rollback is older than the one written after it' bash -c '! cmp -s "$1" "$2"' _ "$WORK/rollback-gen-before" "$WORK/rollback-gen-after"
cp "$WORK/rollback-gen-before" "$IDX"; rm -f "$IDX.bak"
poll; poll
check 're-upgrade from an older structural generation appends nothing (no double emit)' cmp "$J" "$WORK/rollback-journal"
check 're-upgrade keeps every source cursor and the journal cursor at or past the older generation (no lost cursor)' perl -MJSON::PP -e '
  my ($before,$after,$now)=map {open my $f,"<",$_ or die; decode_json(do {local $/;<$f>})} @ARGV;
  for my $p (keys %{$after->{files}}) {die "cursor lost for $p" unless exists $now->{files}{$p} && $now->{files}{$p}{offset}>=$after->{files}{$p}{offset} && $now->{files}{$p}{offset}>=$before->{files}{$p}{offset}}
  die "journal cursor lost" unless $now->{journal}{offset}>=$after->{journal}{offset};
  die "seen keys lost" if grep {!exists $now->{seen}{$_}} keys %{$after->{seen}};
' "$WORK/rollback-gen-before" "$WORK/rollback-gen-after" "$IDX"
cp "$WORK/rollback-gen-after" "$IDX"; poll
check 'a second re-upgrade from the newest generation is append-free as well' cmp "$J" "$WORK/rollback-journal"

# R2 T1 fix (H1): the structural checkpoint keeps no task text, so in legacy-excerpts mode a title must come back from the
# rollout head after a fresh process, a journal rotation and the first start after an upgrade (adoption of a legacy index).
titled_new_turn() { json_check 'die unless grep {$_->{type} =~ /\Adelegation_(?:start|activity)\z/ && ($_->{task}//"") eq "consolidation" && ($_->{turn_id}//"") =~ /000000000022\z/} @native;'; }
ROOT="$WORK/title-restart"; J="$ROOT/.loomy/logs/events.jsonl"; export CODEX_HOME="$WORK/title-restart-codex"
fixture seed; poll
check 'restart: the checkpoint on disk holds no task text' perl -0777 -e 'for(@ARGV){open my $f,"<",$_ or die; local $/; my $s=<$f>; die if $s=~/consolidation|enrichment|Native[234]/}' "$ROOT/.loomy/logs/structural-v1/codex-native.idx"
fixture later; poll
check 'legacy excerpts: a new turn after a fresh process still carries its title' titled_new_turn
ROOT="$WORK/title-rotation"; J="$ROOT/.loomy/logs/events.jsonl"; export CODEX_HOME="$WORK/title-rotation-codex"
fixture seed; poll; fixture rotate; fixture later; poll; poll
check 'legacy excerpts: titles survive a journal rotation followed by a fresh process and a new turn' titled_new_turn
check 'legacy excerpts: the restored three agents keep their titles after rotation' json_check 'my %t=map {($_->{task}//"")=>1} grep {$_->{type} eq "delegation_start"} @native; die unless $t{consolidation} && $t{enrichment} && $t{review};'
ROOT="$WORK/title-adopt"; J="$ROOT/.loomy/logs/events.jsonl"; export CODEX_HOME="$WORK/title-adopt-codex"
fixture seed; poll
perl -e 'my ($lib,$root)=@ARGV; require $lib; open my $f,"<","$root/.loomy/logs/structural-v1/codex-native.idx" or die; my $s=JSON::PP::decode_json(do {local $/;<$f>}); delete $s->{content_policy}; delete $s->{policy_generation}; Loomy::LiveState::checkpoint_save("$root/.loomy/logs/codex-native.idx",$s);' "$REPO/scripts/lib/live-state.pl" "$ROOT"
rm -rf "$ROOT/.loomy/logs/structural-v1"
check 'first start after an upgrade has a historical index and no structural generation' bash -c 'test -f "$1/.loomy/logs/codex-native.idx" && test ! -e "$1/.loomy/logs/structural-v1"' _ "$ROOT"
fixture later; poll
check 'legacy excerpts: the first start after an upgrade (adoption) still carries titles on a new turn' titled_new_turn

# R2 T1 fix2 (R1): with many in-scope rollouts that emit nothing and the live ones sorting last, fresh-process discovery
# must still pass the first 32 entries and the first start row that needs a title must carry it.
ROOT="$WORK/title-many"; J="$ROOT/.loomy/logs/events.jsonl"; export CODEX_HOME="$WORK/title-many-codex"
fixture seed
MANY_DIR="$(ls -d "$CODEX_HOME"/sessions/*/*/*)"
for i in $(seq 1 40); do
  perl -MJSON::PP -e 'my ($f,$i,$root)=@ARGV; my $id=sprintf("00000000-0000-4000-8000-%012d",1000+$i); my $ts="2026-01-01T00:00:00Z";
    open my $h,">",$f or die; print $h encode_json({timestamp=>$ts,type=>"session_meta",payload=>{id=>$id,cwd=>$root,timestamp=>$ts,source=>{subagent=>{thread_spawn=>{parent_thread_id=>"00000000-0000-4000-8000-000000000001",depth=>1,agent_role=>"worker",agent_nickname=>"X$i",agent_path=>"/root/old$i"}}},agent_role=>"worker",agent_nickname=>"X$i"}}),"\n"; close $h' "$MANY_DIR/rollout-aaa-$i.jsonl" "$i" "$ROOT"
done
# One persistent process discovers and checkpoints every fixture agent first (fresh one-shot polls would not reach the live
# ones), so the later fresh process really restores them without text and the title must come from the lazy re-read.
perl -e 'my ($lib,$root,$s)=@ARGV; require $lib; for (1..10) {Loomy::CodexNative::poll($root,$s)}' "$REPO/scripts/lib/codex-native.pl" "$ROOT" "$CODEX_HOME/sessions"
check 'many rollouts: fresh-process discovery covers every agent' perl -MJSON::PP -e 'my $s=decode_json(do{local $/;<>}); die scalar(keys %{$s->{files}}) unless keys(%{$s->{files}})>=43' "$ROOT/.loomy/logs/structural-v1/codex-native.idx"
fixture later; poll
check 'many rollouts (legacy excerpts): the first poll that emits a start carries the title' titled_new_turn

# R2 T1 fix3 (R3): restart matrix. At every restart point a fresh process restores the agent without text, and the next
# start row must carry task and nickname (legacy excerpts); in default mode nothing changes (no title text at all).
no_titles() { json_check 'die if grep {($_->{task}//"") =~ /consolidation|enrichment|review|latework/ || ($_->{nickname}//"") ne ""} @native;'; }
matrix_root() { ROOT="$WORK/matrix-$1"; J="$ROOT/.loomy/logs/events.jsonl"; export CODEX_HOME="$WORK/matrix-$1-codex"; }
matrix_root running; fixture seed; poll; fixture later; poll
check 'restart matrix: running agent, fresh process, next start carries its title' titled_new_turn
matrix_root finished; fixture seed; poll; fixture finish; poll; poll; fixture later; poll
check 'restart matrix: finished agent starts a new turn after a fresh process with its title' titled_new_turn
matrix_root rotation; fixture seed; poll; fixture rotate; poll; fixture later; poll; poll
check 'restart matrix: after a journal rotation the next start carries its title' titled_new_turn
matrix_root meta; fixture seed
MD="$(ls -d "$CODEX_HOME"/sessions/*/*/*)"; MTS="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
printf '{"timestamp":"%s","type":"session_meta","payload":{"id":"00000000-0000-4000-8000-000000000077","cwd":"%s","timestamp":"%s","source":{"subagent":{"thread_spawn":{"parent_thread_id":"00000000-0000-4000-8000-000000000001","depth":1,"agent_role":"worker","agent_nickname":"Late","agent_path":"/root/latework"}}},"agent_role":"worker","agent_nickname":"Late"}}\n' "$MTS" "$ROOT" "$MTS" >"$MD/rollout-zzz-late.jsonl"
poll; poll
printf '{"timestamp":"%s","type":"event_msg","payload":{"type":"task_started","turn_id":"00000000-0000-4000-8000-000000000099"}}\n' "$MTS" >>"$MD/rollout-zzz-late.jsonl"
poll
check 'restart matrix: a child checkpointed with metadata only starts its first turn with its title' json_check 'die unless grep {$_->{type} eq "delegation_start" && ($_->{agent_id}//"") =~ /77\z/ && ($_->{task}//"") eq "latework" && ($_->{nickname}//"") eq "Late"} @native;'
matrix_root adopt; fixture seed; poll
perl -e 'my ($lib,$root)=@ARGV; require $lib; open my $f,"<","$root/.loomy/logs/structural-v1/codex-native.idx" or die; my $s=JSON::PP::decode_json(do {local $/;<$f>}); delete $s->{content_policy}; delete $s->{policy_generation}; Loomy::LiveState::checkpoint_save("$root/.loomy/logs/codex-native.idx",$s);' "$REPO/scripts/lib/live-state.pl" "$ROOT"
rm -rf "$ROOT/.loomy/logs/structural-v1"; fixture later; poll
check 'restart matrix: first start after adoption carries its title' titled_new_turn
SAVED_CONTENT="$LOOMY_FIXTURE_CONTENT"; unset LOOMY_FIXTURE_CONTENT
matrix_root default; fixture seed; poll; fixture finish; poll; poll; fixture later; poll
check 'restart matrix: default mode emits no title text after the same restarts' no_titles
check 'restart matrix: default mode still emits the new turn start' json_check 'die unless grep {$_->{type} eq "delegation_start" && ($_->{turn_id}//"") =~ /000000000022\z/} @native;'
export LOOMY_FIXTURE_CONTENT="$SAVED_CONTENT"

# Bounded replay persists progress even before the journal owner record is reached.
ROOT="$WORK/large-journal"; J="$ROOT/.loomy/logs/events.jsonl"; export CODEX_HOME="$WORK/large-codex"
fixture seed; fixture large-journal
check 'large journal poll one' poll
check 'large journal checkpoint advances' perl -MJSON::PP -e 'my $s=decode_json(do{local $/;<>}); die unless $s->{journal}{offset}>0' "$ROOT/.loomy/logs/structural-v1/codex-native.idx"
check 'large journal poll two' poll
check 'large journal eventually discovers all children' count_start

ROOT="$WORK/huge-child"; J="$ROOT/.loomy/logs/events.jsonl"; export CODEX_HOME="$WORK/huge-codex"
fixture seed; fixture huge-terminal
check 'oversized child first bounded poll' poll
fixture end-owner
check 'oversized child second poll after owner end' poll
check 'no premature interruption while terminal still unread' json_check 'die if grep {$_->{type} eq "delegation" && ($_->{task}//"") eq "consolidation"} @native;'
for (( catchup=0; catchup<8; catchup++ )); do
  poll
  if json_check 'die unless grep {$_->{type} eq "delegation" && ($_->{task}//"") eq "consolidation"} @native;' 2>/dev/null; then break; fi
done
check 'completion beyond oversized record survives owner exit' json_check 'my @e=grep {$_->{type} eq "delegation" && ($_->{task}//"") eq "consolidation"} @native; die unless @e==1 && $e[0]{outcome} eq "done";'

ROOT="$WORK/huge-no-end"; J="$ROOT/.loomy/logs/events.jsonl"; export CODEX_HOME="$WORK/no-end-codex"
fixture seed; fixture huge-child; poll; fixture end-owner; poll
check 'missing terminal is not synthesized before EOF' json_check 'die if grep {$_->{type} eq "delegation" && ($_->{task}//"") eq "consolidation"} @native;'
for (( catchup=0; catchup<8; catchup++ )); do
  poll
  if json_check 'die unless grep {$_->{type} eq "delegation" && ($_->{task}//"") eq "consolidation"} @native;' 2>/dev/null; then break; fi
done
check 'owner exit without terminal interrupts only after EOF' json_check 'my @e=grep {$_->{type} eq "delegation" && ($_->{task}//"") eq "consolidation"} @native; die unless @e==1 && $e[0]{outcome} eq "interrupted" && !defined($e[0]{duration_s});'

ROOT="$WORK/nine"; J="$ROOT/.loomy/logs/events.jsonl"; export CODEX_HOME="$WORK/nine-codex"
fixture seed; fixture nine; poll; fixture nine-grow; fixture end-owner; poll
check 'budget-skipped ninth child cannot reuse stale EOF' json_check 'die if grep {$_->{type} eq "delegation" && ($_->{task}//"") eq "nine10"} @native;'
poll
check 'rotating budget reaches ninth child valid completion next poll' json_check 'my @e=grep {$_->{type} eq "delegation" && ($_->{task}//"") eq "nine10"} @native; die unless @e==1 && $e[0]{outcome} eq "done";'

ROOT="$WORK/growing"; J="$ROOT/.loomy/logs/events.jsonl"; export CODEX_HOME="$WORK/growing-codex"
fixture seed; fixture malformed; fixture incomplete; poll
check 'malformed and incomplete records do not imply success' json_check 'die if grep {$_->{type} eq "delegation"} @native;'
fixture complete-line; poll
check 'completed append is retried successfully' json_check 'die unless (grep {$_->{type} eq "delegation" && $_->{outcome} eq "done"} @native)==1;'
fixture truncate; poll
check 'truncation cannot duplicate starts or terminal events' count_start

ROOT="$WORK/resume"; J="$ROOT/.loomy/logs/events.jsonl"; export CODEX_HOME="$WORK/resume-codex"
fixture seed; fixture resume; fixture tomorrow; poll
check 'resume recovery and tomorrow date directory' count_start
ROOT="$WORK/ambiguous"; J="$ROOT/.loomy/logs/events.jsonl"; export CODEX_HOME="$WORK/ambiguous-codex"
fixture seed; fixture ambiguous; poll
check 'ambiguous launcher pairing never gates discovery or invents an owner' json_check 'my @s=grep {$_->{type} eq "delegation_start"} @native; die unless @s==3; die if grep {($_->{owner_pid}//0)>0} @s;'

ROOT="$WORK/private-labels"; J="$ROOT/.loomy/logs/events.jsonl"; export CODEX_HOME="$WORK/private-codex"
fixture seed
LOOMY_JOURNAL_TASKS=0 poll
check 'task privacy suppresses path labels and nicknames in journal and checkpoint' perl -0777 -e 'for(@ARGV){open my $f,"<",$_ or die; local $/; my $s=<$f>; die if $s=~/consolidation|enrichment|review|Native[234]|\/root\//;}' "$J" "$ROOT/.loomy/logs/structural-v1/codex-native.idx"
LOOMY_JOURNAL_TASKS=0 LOOMY_TREE=list COLUMNS=170 LINES=65 bash "$REPO/scripts/loomy-tree.sh" --root "$ROOT" >"$WORK/private-tree" 2>&1
check 'private tree keeps distinct safe role/id identities' perl -0777 -e 'my $s=<>; for(qw(00000002 00000003 00000004)){die unless $s=~/\Q$_\E/} die if $s=~/consolidation|enrichment|Native[234]/;' "$WORK/private-tree"
ROOT="$WORK/disabled"; J="$ROOT/.loomy/logs/events.jsonl"; export CODEX_HOME="$WORK/disabled-codex"
fixture seed; cp "$J" "$WORK/disabled-original"
check 'disabled one-shot ingester does not write' env LOOMY_JOURNAL=0 perl "$REPO/scripts/lib/codex-native.pl" "$ROOT" "$CODEX_HOME/sessions"
check 'disabled in-process sampler does not write' env LOOMY_JOURNAL=0 perl -e 'require shift; Loomy::CodexNative::poll(@ARGV)' "$REPO/scripts/lib/codex-native.pl" "$ROOT" "$CODEX_HOME/sessions"
check 'disabled tracking leaves journal unchanged and no checkpoint' bash -c 'cmp "$1" "$2" && test ! -e "$3"' _ "$J" "$WORK/disabled-original" "$ROOT/.loomy/logs/structural-v1/codex-native.idx"

ROOT="$WORK/dead-owner"; J="$ROOT/.loomy/logs/events.jsonl"; export CODEX_HOME="$WORK/dead-codex"
sleep 30 & OWNER=$!
fixture seed; poll; kill "$OWNER"; wait "$OWNER" 2>/dev/null || true; poll
check 'verified owner process exit interrupts all active agents' json_check 'die unless (grep {$_->{type} eq "delegation" && $_->{outcome} eq "interrupted"} @native)==3;'
OWNER=""

ROOT="$WORK/security"; J="$ROOT/.loomy/logs/events.jsonl"; export CODEX_HOME="$WORK/security-codex"
fixture seed; cp "$J" "$WORK/journal-target"; rm "$J"; ln -s "$WORK/journal-target" "$J"; cp "$WORK/journal-target" "$WORK/journal-original"
check 'journal symlink rejected' poll
check 'journal symlink target untouched' cmp "$WORK/journal-target" "$WORK/journal-original"
rm "$J"; cp "$WORK/journal-original" "$J"; mkdir -p "$ROOT/.loomy/logs/structural-v1"; chmod 700 "$ROOT/.loomy/logs/structural-v1"; ln -s "$WORK/journal-target" "$ROOT/.loomy/logs/structural-v1/codex-native.idx"
check 'checkpoint symlink rejected' poll
check 'checkpoint symlink target untouched' cmp "$WORK/journal-target" "$WORK/journal-original"
rm "$ROOT/.loomy/logs/structural-v1/codex-native.idx"
check 'locked journal poll stays bounded' perl -MFcntl=:flock -e 'my ($file,$script,$root,$sessions)=@ARGV; open my $f,"+<",$file or die $!; flock($f,LOCK_EX); local $SIG{ALRM}=sub{die "journal lock blocked watch\n"}; alarm 2; system($^X,$script,$root,$sessions)==0 or die; alarm 0;' "$J" "$REPO/scripts/lib/codex-native.pl" "$ROOT" "$CODEX_HOME/sessions"
check 'recovery after lock contention' poll
check 'recovery after contention sees three agents' count_start

# Measure the actual in-process sampler path, not shell startup time.
check '100 unchanged polls stay below five CPU seconds and append nothing' perl -MTime::HiRes=clock_gettime,CLOCK_PROCESS_CPUTIME_ID -e 'my ($module,$root,$sessions,$journal)=@ARGV; require $module; my $size=-s $journal; my $begin=clock_gettime(CLOCK_PROCESS_CPUTIME_ID); for(1..100){Loomy::CodexNative::poll($root,$sessions)} my $elapsed=clock_gettime(CLOCK_PROCESS_CPUTIME_ID)-$begin; printf "100 polls: %.3f s\n",$elapsed; die if $elapsed>5 || (-s $journal)!=$size;' "$REPO/scripts/lib/codex-native.pl" "$ROOT" "$CODEX_HOME/sessions" "$J"

# Root metadata is observed, refreshed and owner-scoped; it never becomes fake usage/activity.
ROOT="$WORK/root-context"; J="$ROOT/.loomy/logs/events.jsonl"; export CODEX_HOME="$WORK/root-context-codex"
fixture compact-seed; fixture root-context; fixture root-large; poll
check 'bounded head recovers actual root model/effort with explicit catch-up freshness' json_check 'my @c=grep {$_->{type} eq "session_context"} @native; die unless @c==1 && $c[0]{model} eq "gpt-6.2-sol" && $c[0]{effort} eq "high" && $c[0]{context_freshness} eq "catching_up"; die if grep {$_->{type} eq "usage" || exists($_->{tokens_in}) || exists($_->{cost_usd})} @all; die if encode_json(\@all)=~/PRIVATE_ROOT/;'
COLUMNS=170 LINES=65 bash "$REPO/scripts/loomy-tree.sh" --root "$ROOT" --once >"$WORK/root-live" 2>&1
check 'live root uses observed Sol 6.2/high and names catch-up' grep -q '6.2-sol high.*catching up' "$WORK/root-live"
fixture root-update; poll
check 'new tail context updates model/effort before historical catch-up completes' json_check 'my @c=grep {$_->{type} eq "session_context"} @native; die unless $c[-1]{model} eq "gpt-6-sol" && $c[-1]{effort} eq "max" && $c[-1]{context_freshness} eq "current";'
for (( catchup=0; catchup<3; catchup++ )); do poll; done
check 'older incremental head cannot overwrite newer tail context' json_check 'my @c=grep {$_->{type} eq "session_context"} @native; die unless $c[-1]{model} eq "gpt-6-sol";'
cp "$J" "$WORK/root-stable"; poll
check 'unchanged root context is append-free' cmp "$J" "$WORK/root-stable"
fixture compact; poll
check 'compaction keeps observed root and original owner boundary' json_check 'my @c=grep {$_->{type} eq "session_context"} @native; die unless $c[-1]{model} eq "gpt-6-sol" && $c[-1]{session} eq "00000000-0000-4000-8000-000000000001";'
fixture root-context; poll
check 'subsequent model change after compaction remains observable' json_check 'my @c=grep {$_->{type} eq "session_context"} @native; die unless $c[-1]{model} eq "gpt-6.2-sol" && $c[-1]{effort} eq "high";'
fixture root-incomplete; poll
check 'incomplete newest root record does not invent model change' json_check 'die if grep {($_->{model}//"") eq "gpt-incomplete"} @native;'
fixture root-complete-line; poll
check 'completed root append is retried' json_check 'my @c=grep {$_->{type} eq "session_context"} @native; die unless $c[-1]{model} eq "gpt-incomplete";'
fixture root-truncate; poll
check 'same-inode root truncation discards higher cached context position' json_check 'my @c=grep {$_->{type} eq "session_context"} @native; die unless $c[-1]{model} eq "gpt-truncated" && $c[-1]{effort} eq "low";'
fixture root-truncate-empty; poll
check 'truncation without valid context clears stale model evidence' json_check 'my @c=grep {$_->{type} eq "session_context"} @native; die if defined($c[-1]{model}); die unless $c[-1]{effort} eq "unknown";'
fixture root-no-effort; poll
COLUMNS=170 LINES=65 bash "$REPO/scripts/loomy-tree.sh" --root "$ROOT" --once >"$WORK/root-no-effort" 2>&1
check 'missing observed root effort is named unknown, not configured routing effort' grep -q '6.2-sol unknown' "$WORK/root-no-effort"
fixture root-stale-sessionless
COLUMNS=170 LINES=65 bash "$REPO/scripts/loomy-tree.sh" --root "$ROOT" --once >"$WORK/root-selected-owner" 2>&1
check 'same-PID sessionless stale context cannot overwrite the selected explicit owner' perl -0777 -e 'my $s=<>; die unless $s=~/6.2-sol unknown/; die if $s=~/stale-owner/;' "$WORK/root-selected-owner"

ROOT="$WORK/root-repeated-clear"; J="$ROOT/.loomy/logs/events.jsonl"; export CODEX_HOME="$WORK/root-repeated-clear-codex"
fixture compact-seed; fixture root-context
root_rollouts=("$CODEX_HOME"/sessions/*/*/*/rollout-fixture-00000000-0000-4000-8000-000000000001.jsonl)
cp "${root_rollouts[0]}" "$ROOT/root-snapshot.jsonl"
poll; fixture root-truncate-empty; poll; fixture root-restore-identical; poll
check 'identical root context restores after a clear despite identical identity/position' json_check 'my @c=grep {$_->{type} eq "session_context"} @native; die unless @c==3 && $c[1]{model} eq "" && $c[2]{model} eq "gpt-6.2-sol";'
fixture root-truncate-empty; poll
check 'second identical truncation emits a second clear instead of retaining stale model' json_check 'my @c=grep {$_->{type} eq "session_context"} @native; die unless @c==4 && $c[-1]{model} eq "";'
fixture root-restore-identical; poll
check 'second identical restoration uses a new persisted root revision' json_check 'my @c=grep {$_->{type} eq "session_context"} @native; die unless @c==5 && $c[-1]{model} eq "gpt-6.2-sol";'
cp "$J" "$WORK/root-before-checkpoint-loss"
rm "$ROOT/.loomy/logs/structural-v1/codex-native.idx"; poll
check 'unchanged root recovery after checkpoint loss is append-free' cmp "$J" "$WORK/root-before-checkpoint-loss"
fixture root-truncate-empty; poll
check 'journal-recovered revision permits a fresh clear after checkpoint loss' json_check 'my @c=grep {$_->{type} eq "session_context"} @native; die unless @c==6 && $c[-1]{model} eq "" && $c[-1]{context_revision}>$c[-2]{context_revision};'
fixture root-restore-identical; poll
check 'identical root restoration after checkpoint loss is observable' json_check 'my @c=grep {$_->{type} eq "session_context"} @native; die unless @c==7 && $c[-1]{model} eq "gpt-6.2-sol";'
cp "$J" "$WORK/root-before-checkpoint-corruption"
fixture root-corrupt-index; poll
check 'unchanged root recovery after checkpoint corruption is append-free' cmp "$J" "$WORK/root-before-checkpoint-corruption"
fixture root-truncate-empty; poll; fixture root-restore-identical; poll
check 'corrupted checkpoint cannot suppress subsequent clear or identical restoration' json_check 'my @c=grep {$_->{type} eq "session_context"} @native; die unless @c==9 && $c[-2]{model} eq "" && $c[-1]{model} eq "gpt-6.2-sol" && $c[-2]{context_revision}>$c[-3]{context_revision}; for(@c){die unless exists($_->{context_revision}) && ($_->{parent_session}//"") eq "00000000-0000-4000-8000-000000000001";}'
fixture root-truncate-empty; rm "$ROOT/.loomy/logs/structural-v1/codex-native.idx"; poll
check 'lost checkpoint with already-truncated root clears the last journal snapshot' json_check 'my @c=grep {$_->{type} eq "session_context"} @native; die unless @c==10 && $c[-1]{model} eq "";'
fixture root-restore-identical; poll; fixture root-legacy-journal
# The journal was rewritten in place: lose the backup too, or recovery from it depends on how many bytes the rewrite removed.
rm -f "$ROOT/.loomy/logs/structural-v1/codex-native.idx" "$ROOT/.loomy/logs/structural-v1/codex-native.idx.bak"; poll
check 'legacy revisionless root journal receives a conservative recovered snapshot' json_check 'my @c=grep {$_->{type} eq "session_context"} @native; die unless @c==12 && exists($c[-1]{context_revision}) && $c[-1]{context_revision}>=11 && $c[-1]{model} eq "gpt-6.2-sol";'
cp "$J" "$WORK/root-legacy-recovered"; rm "$ROOT/.loomy/logs/structural-v1/codex-native.idx"; poll
check 'legacy snapshot makes the next lost-checkpoint recovery append-free' cmp "$J" "$WORK/root-legacy-recovered"

ROOT="$WORK/root-freshness-cycle"; J="$ROOT/.loomy/logs/events.jsonl"; export CODEX_HOME="$WORK/root-freshness-cycle-codex"
fixture compact-seed; fixture root-context; poll; fixture root-large; poll
check 'growing root changes current to catching-up without losing actual model' json_check 'my @c=grep {$_->{type} eq "session_context"} @native; die unless @c==2 && $c[0]{context_freshness} eq "current" && $c[1]{context_freshness} eq "catching_up" && $c[1]{model} eq "gpt-6.2-sol" && $c[1]{context_revision}>$c[0]{context_revision};'
cp "$J" "$WORK/root-freshness-before-upgrade"; fixture root-legacy-freshness-index; poll
check 'old checkpoint recovers its last freshness from bounded journal replay without appending' cmp "$J" "$WORK/root-freshness-before-upgrade"
check 'root completes first bounded catch-up' drain_root
check 'current-catching-up-current cycle emits its final current observation' json_check 'my @c=grep {$_->{type} eq "session_context"} @native; die unless @c==3 && $c[-1]{context_freshness} eq "current" && $c[-1]{context_revision}>$c[-2]{context_revision};'
cp "$J" "$WORK/root-freshness-stable"; poll
check 'unchanged completed catch-up is append-free' cmp "$J" "$WORK/root-freshness-stable"
fixture root-large; poll
check 'second growth emits a new catching-up transition' json_check 'my @c=grep {$_->{type} eq "session_context"} @native; die unless @c==4 && $c[-1]{context_freshness} eq "catching_up" && $c[-1]{context_revision}>$c[-2]{context_revision};'
cp "$J" "$WORK/root-freshness-mid-catchup"; poll
check 'restart during catch-up leaves unchanged freshness append-free' cmp "$J" "$WORK/root-freshness-mid-catchup"
rm "$ROOT/.loomy/logs/structural-v1/codex-native.idx"; poll
check 'checkpoint loss during catch-up recovers highest revision and last flag without appending' cmp "$J" "$WORK/root-freshness-mid-catchup"
check 'root completes catch-up after checkpoint loss' drain_root
check 'repeated freshness cycle after checkpoint loss emits its final current observation' json_check 'my @c=grep {$_->{type} eq "session_context"} @native; die unless @c==5 && $c[-1]{context_freshness} eq "current"; for my $i(1..$#c){die unless $c[$i]{context_revision}>$c[$i-1]{context_revision}} die if grep {$_->{type} eq "usage"} @all;'
fixture root-large; poll; cp "$J" "$WORK/root-freshness-mid-corruption"; fixture root-corrupt-index; poll
check 'corrupted checkpoint during catch-up recovers unchanged flag without appending' cmp "$J" "$WORK/root-freshness-mid-corruption"
check 'root completes catch-up after checkpoint corruption' drain_root
check 'freshness completion after checkpoint corruption is observable' json_check 'my @c=grep {$_->{type} eq "session_context"} @native; die unless @c==7 && $c[-1]{context_freshness} eq "current" && $c[-1]{context_revision}>$c[-2]{context_revision};'

ROOT="$WORK/root-freshness-migration"; J="$ROOT/.loomy/logs/events.jsonl"; export CODEX_HOME="$WORK/root-freshness-migration-codex"
fixture compact-seed; fixture root-context; poll; fixture root-large; poll
fixture root-large-journal; fixture root-legacy-freshness-index; cp "$J" "$WORK/root-freshness-large-journal"; poll
check 'old freshness checkpoint migration advances within its bounded journal block' perl -MJSON::PP -e 'my ($idx,$journal)=@ARGV; open my $f,"<",$idx or die; my $s=decode_json(do{local $/;<$f>}); die unless $s->{journal}{offset}>0 && $s->{journal}{offset}<=2097152 && $s->{journal}{offset}<(-s $journal);' "$ROOT/.loomy/logs/structural-v1/codex-native.idx" "$J"
poll
check 'multi-block freshness replay finishes without resetting its cursor or appending duplicates' cmp "$J" "$WORK/root-freshness-large-journal"
check 'root completes catch-up after bounded legacy freshness migration' drain_root
check 'legacy freshness migration still emits the final current transition' json_check 'my @c=grep {$_->{type} eq "session_context"} @native; die unless @c==3 && $c[-1]{context_freshness} eq "current" && $c[-1]{context_revision}>$c[-2]{context_revision};'

ROOT="$WORK/root-resume"; J="$ROOT/.loomy/logs/events.jsonl"; export CODEX_HOME="$WORK/root-resume-codex"
fixture compact-seed; fixture root-context; poll
sleep 30 & OWNER=$!
fixture root-reopen; poll
check 'new owner PID cannot reuse pre-owner context' json_check 'my @c=grep {$_->{type} eq "session_context" && $_->{owner_pid}!='"$$"'} @native; die if @c;'
fixture root-resumed-context; poll
check 'new owner receives its own subsequent observed context' json_check 'my @c=grep {$_->{type} eq "session_context"} @native; die unless $c[-1]{model} eq "gpt-resumed" && $c[-1]{owner_pid}!='"$$"';'
kill "$OWNER"; wait "$OWNER" 2>/dev/null || true; OWNER=""

ROOT="$WORK/root-budget"; J="$ROOT/.loomy/logs/events.jsonl"; export CODEX_HOME="$WORK/root-budget-codex"
fixture seed; fixture root-context; fixture root-large; fixture nine; poll
check 'root history read advances by at most its bounded head slice' perl -MJSON::PP -e 'my $s=decode_json(do{local $/;<>}); my ($r)=grep {!$_->{meta}{parent} && $_->{meta}{id}=~/000001$/} values %{$s->{files}}; die unless $r->{offset}<=131072 && $r->{read_bytes}<=131072;' "$ROOT/.loomy/logs/structural-v1/codex-native.idx"
fixture nine-grow; fixture end-owner
check 'root and children consume no more than the shared 2 MiB lifecycle budget' perl -e 'my ($module,$root,$sessions)=@ARGV; require $module; my $bytes=0; my $lines=\&Loomy::CodexNative::lines; my $context=\&Loomy::CodexNative::root_context; no warnings "redefine"; local *Loomy::CodexNative::lines=sub {my @r=$lines->(@_); $bytes+=$_[1]{read_bytes}//0 unless $_[0]=~/events\.jsonl$/; return @r}; local *Loomy::CodexNative::root_context=sub {my $before=$bytes; my $n=$context->(@_); $bytes+=$n-($bytes-$before); return $n}; Loomy::CodexNative::poll($root,$sessions); die if $bytes>2097152; printf "Lifecycle read: %d bytes\n",$bytes;' "$REPO/scripts/lib/codex-native.pl" "$ROOT" "$CODEX_HOME/sessions"
for (( catchup=0; catchup<4; catchup++ )); do poll; done
check 'root catch-up cannot starve ninth child completion' json_check 'die unless grep {$_->{type} eq "delegation" && ($_->{task}//"") eq "nine10" && $_->{outcome} eq "done"} @native;'
if [[ "${LOOMY_TEST_NATIVE_PTY:-1}" == 0 ]]; then
  printf 'SKIP native watch PTY: explicitly disabled (lead must run on the Mac)\n'
elif command -v expect >/dev/null 2>&1; then
  check 'real watch sampler displays identities and refreshes terminal outcomes' expect "$REPO/tests/fixtures/native-watch.exp"
  check 'real watch PTY keeps the native list and tree colours (no NO_COLOR, no forced colour)' expect "$REPO/tests/fixtures/native-colour.exp"
else printf 'SKIP native watch PTY: expect unavailable\n'; fi
# v2 uses synthetic paginated histories, including a 36 MiB lead in an older date.
ROOT="$WORK/v2"; J="$ROOT/.loomy/logs/events.jsonl"; export CODEX_HOME="$WORK/v2-codex"
export LOOMY_FIXTURE_NOW=1791939600 LOOMY_NATIVE_NOW=1791939600
v2_fixture() { perl "$REPO/tests/fixtures/codex-v2-sessions.pl" "$1" "$ROOT" "$CODEX_HOME/sessions"; }
v2_fixture seed
check 'v2 first poll finds all five agents with bounded head/tail reads' perl -e '
 my ($module,$root,$sessions)=@ARGV; require $module;
 my $s=Loomy::CodexNative::poll($root,$sessions); my $bytes=0;
 die unless keys(%{$s->{files}})==6;
 for my $f(values %{$s->{files}}) {$bytes+=$f->{read_bytes}//0; die if ($f->{read_bytes}//0)>262144}
 die if $bytes>2097152;
 my ($lead)=grep {!$_->{meta}{parent}} values %{$s->{files}};
 die unless $lead->{offset}<=131072 && Loomy::CodexNative::epoch($lead->{last_evidence_ts})==1791939599;
 printf "v2 lifecycle read: %d bytes for >46 MiB of history\n",$bytes;
' "$REPO/scripts/lib/codex-native.pl" "$ROOT" "$CODEX_HOME/sessions"
check 'v2 parents, top-level fields, workspace-only and session fallback are structural' json_check '
 my @s=grep {$_->{type} eq "delegation_start"} @native; die unless @s==5;
 die unless (grep {$_->{session_key} eq "codex:00000000-0000-4000-8000-000000100001"} @s)==5;
 my ($nested)=grep {$_->{agent_id}=~/100006$/} @s;
 die unless $nested->{parent_agent_id}=~/100002$/;
 for my $suffix (100003,100004,100005) {die unless grep {$_->{agent_id}=~/$suffix$/} @s}
 die unless grep {$_->{task} eq "Lyra explorer inventory" && $_->{nickname} eq "Lyra"} @s;
 die if encode_json(\@all)=~/Excluded|fixture_padding|summary_text|raw_content|input_tokens/;
'
v2_fixture legacy-index; poll
check 'v2 metadata upgrade preserves legacy cursors, native turn identities and start deduplication' json_check '
 die unless (grep {$_->{type} eq "delegation_start"} @native)==5;
 die unless (grep {$_->{type} eq "agent_link" && ($_->{multi_agent_version}//"") eq "v2"} @native)==5;
'
v2_fixture finish; LOOMY_NATIVE_NOW=1791939603 poll
check 'v2 terminal in newest bytes closes immediately with exact real end timestamps' json_check '
 my @ends=grep {$_->{type} eq "delegation"} @native; die unless @ends==2;
 my ($done)=grep {$_->{agent_id}=~/100002$/} @ends; my ($aborted)=grep {$_->{agent_id}=~/100003$/} @ends;
 die unless $done->{status} eq "ok" && $done->{outcome} eq "done" && $done->{ts} eq "2026-10-14T01:00:01Z" && $done->{duration_s}==51;
 die unless $aborted->{status} eq "interrupted" && $aborted->{ts} eq "2026-10-14T01:00:02Z";
'
v2_fixture post-finish; v2_fixture final-item; LOOMY_NATIVE_NOW=1791939604 poll
check 'v2 trailing usage/messages cannot revive a terminal and final items do not end a turn' json_check '
 die unless (grep {$_->{type} eq "delegation"} @native)==2;
 die if grep {$_->{type} eq "delegation" && $_->{agent_id}=~/100004$/} @native;
'
cp "$J" "$WORK/v2-before-catchup"
for (( catchup=0; catchup<5; catchup++ )); do LOOMY_NATIVE_NOW=1791939604 poll; done
check 'v2 historical catch-up cannot overwrite or duplicate latest lifecycle evidence' cmp "$J" "$WORK/v2-before-catchup"
check 'v2 idle restart retains terminal states and exact end times in reducer rows' perl -e '
 my ($module,$adapter,$root,$sessions)=@ARGV; require $module; require $adapter;
 my $n=Loomy::CodexNative::poll($root,$sessions); my $s=Loomy::LiveState->new;
 $s->read_journal("$root/.loomy/logs/events.jsonl"); $s->source_evidence($n); my @r=$s->projections(1791939604);
 die unless grep {/^N\|A\|codex:.*100002\|[^|]*\|[^|]*\|done\|.*\|1791939601\|51\|done\|/} @r;
 die unless grep {/^N\|A\|codex:.*100003\|[^|]*\|[^|]*\|interrupted\|.*\|1791939602\|/} @r;
' "$REPO/scripts/lib/live-state.pl" "$REPO/scripts/lib/codex-native.pl" "$ROOT" "$CODEX_HOME/sessions"
v2_fixture evidence-turn; LOOMY_NATIVE_NOW=1791939605 poll
check 'v2 token usage with a new turn identity activates a resumed agent before head catch-up' json_check '
 die unless grep {$_->{type} eq "delegation_start" && $_->{agent_id}=~/100005$/ && $_->{turn_id}=~/100045$/} @native;
'
v2_fixture terminal-turn; LOOMY_NATIVE_NOW=1791939606 poll
check 'v2 completion-only unseen turn retains its protocol start and true end' json_check '
 my ($e)=grep {$_->{type} eq "delegation" && ($_->{turn_id}//"")=~/100055$/} @native;
 die unless $e && $e->{ts} eq "2026-10-14T01:00:06Z" && $e->{outcome} eq "done" && $e->{duration_s}==11;
'
check 'v2 oversized historical line cannot mask valid newest tail activity' env LOOMY_NATIVE_NOW=1791939606 perl -e '
 my ($repo,$root,$sessions)=@ARGV; require "$repo/scripts/lib/codex-native.pl";
 Loomy::CodexNative::poll($root,$sessions);
 system($^X,"$repo/tests/fixtures/codex-v2-sessions.pl","oversized-child",$root,$sessions)==0 or die;
 my $s=Loomy::CodexNative::poll($root,$sessions);
 my ($f)=grep {$_->{meta}{id}=~/100004$/} values %{$s->{files}};
 die unless $f->{activity} eq "running" && $f->{last_observed_ts} eq "2026-10-14T01:00:06Z";
 die if $f->{read_bytes}>262144;
' "$REPO" "$ROOT" "$CODEX_HOME/sessions"
v2_fixture mtime-only
check 'old-date lead stays live from recent writes even with an oversized newest record' env LOOMY_NATIVE_NOW=1791939605 perl -e '
 my ($module,$adapter,$root,$sessions)=@ARGV; require $module; require $adapter;
 my $n=Loomy::CodexNative::poll($root,$sessions); my ($f)=grep {!$_->{meta}{parent}} values %{$n->{files}};
 $f->{last_evidence_ts}="2026-10-12T01:00:00Z";
 my $s=Loomy::LiveState->new; $s->read_journal("$root/.loomy/logs/events.jsonl");
 $s->{sessions}{"codex:00000000-0000-4000-8000-000000100001"}{seen}=1791766800;
 # Isolate the lead: child evidence must not mask the mtime regression.
 $n->{files}={lead=>$f}; $s->source_evidence($n);
 die unless grep {/^N\|G\|codex:.*100001\|.*\|live\|/} $s->projections(1791939605);
 die unless grep {/^N\|G\|codex:.*100001\|.*\|stale\|/} $s->projections(1791939730);
' "$REPO/scripts/lib/live-state.pl" "$REPO/scripts/lib/codex-native.pl" "$ROOT" "$CODEX_HOME/sessions"
ROOT="$WORK/v2-private"; J="$ROOT/.loomy/logs/events.jsonl"; export CODEX_HOME="$WORK/v2-private-codex"
v2_fixture seed; LOOMY_JOURNAL_TASKS=0 poll
check 'v2 private labels never persist nicknames, slugs or unrelated workspace roots' perl -0777 -e '
 for(@ARGV) {open my $f,"<",$_ or die; my $s=do{local $/;<$f>}; die if $s=~/Lyra|Orion|inventory|verification|\/root\/|nonexistent-v2|fixture_padding/}
' "$J" "$ROOT/.loomy/logs/structural-v1/codex-native.idx"
ROOT="$WORK/v2-backlog"; export CODEX_HOME="$WORK/v2-backlog-codex"
v2_fixture seed; v2_fixture backlog
check 'v2 active sources and their old-date lead precede a cold historical backlog' perl -e '
 my ($module,$root,$sessions)=@ARGV; require $module; my $s=Loomy::CodexNative::poll($root,$sessions);
 my %files=map {$_->{meta}{id}=>$_} values %{$s->{files}};
 for my $n (2..6) {my $id=sprintf "00000000-0000-4000-8000-%012d",100000+$n; die "active $n starved" unless $files{$id}{id} && $files{$id}{activity} eq "running"}
 my ($lead)=grep {!$_->{meta}{parent}} values %{$s->{files}};
 die unless $lead && Loomy::CodexNative::epoch($lead->{last_evidence_ts})==1791939599;
 my $bytes=0; $bytes+=$_->{read_bytes}//0 for values %{$s->{files}}; die if $bytes>2097152;
 die unless $s->{discovering}>0;
' "$REPO/scripts/lib/codex-native.pl" "$ROOT" "$CODEX_HOME/sessions"
# Real v2 sequence: a turn first seen mid tool call in the tail, a turn that completed inside the history gap,
# and a lead whose newest turn_context lies far behind its tail.
ROOT="$WORK/v2mid"; J="$ROOT/.loomy/logs/events.jsonl"; export CODEX_HOME="$WORK/v2mid-codex"
v2_fixture midflight
for (( catchup=0; catchup<14; catchup++ )); do poll; done
check 'v2 turn first seen mid tool call recovers its exact start, model and the previous turn exact end' json_check '
 my @c=grep {$_->{agent_id}=~/100008$/} @native;
 my ($s2)=grep {$_->{type} eq "delegation_start" && $_->{turn_id}=~/100028$/} @c; die "start" unless $s2 && $s2->{ts} eq "2026-10-14T00:38:30Z" && $s2->{model} eq "gpt-6-luna";
 my ($e1)=grep {$_->{type} eq "delegation" && $_->{turn_id}=~/100018$/} @c; die "end" unless $e1 && $e1->{status} eq "ok" && $e1->{outcome} eq "done" && $e1->{ts} eq "2026-10-14T00:38:20Z";
 die "unknown end" if grep {$_->{type} eq "delegation" && $_->{status} eq "unknown"} @c;
 die "running" if grep {$_->{type} eq "delegation" && $_->{turn_id}=~/100028$/} @c;
 my @act=grep {$_->{type} eq "delegation_activity" && $_->{turn_id}=~/100028$/} @c; die "activity" unless @act && $act[-1]{activity} eq "running" && $act[-1]{model} eq "gpt-6-luna";
'
check 'v2 lead finds its newest turn_context behind a busy tail and reports it current' json_check '
 my @x=grep {$_->{type} eq "session_context" && $_->{session_key}=~/100001$/} @all; die unless @x;
 die unless $x[-1]{model} eq "gpt-6-luna" && $x[-1]{effort} eq "max" && $x[-1]{context_freshness} eq "current" && $x[-1]{turn_id}=~/100111$/;
'
# A turn that completed while no watch ran must end with its recorded state and time, not "unknown".
ROOT="$WORK/v2gap"; J="$ROOT/.loomy/logs/events.jsonl"; export CODEX_HOME="$WORK/v2gap-codex"
v2_fixture gap-seed
for (( catchup=0; catchup<3; catchup++ )); do poll; done
check 'v2 gap fixture: turn 1 is seen running before the gap' json_check 'die unless grep {$_->{type} eq "delegation_start" && $_->{turn_id}=~/100019$/} @native;'
v2_fixture gap-finish
for (( catchup=0; catchup<14; catchup++ )); do poll; done
check 'v2 turn completed inside an unwatched gap ends done at its recorded time, never unknown' json_check '
 my @c=grep {$_->{agent_id}=~/100009$/} @native;
 my ($e1)=grep {$_->{type} eq "delegation" && $_->{turn_id}=~/100019$/} @c;
 die "no end" unless $e1; die "end ".join(",",map {"$_=".($e1->{$_}//"")} qw(status outcome ts)) unless $e1->{status} eq "ok" && $e1->{outcome} eq "done" && $e1->{ts} eq "2026-10-14T00:38:20Z";
 die "unknown end" if grep {$_->{type} eq "delegation" && $_->{status} eq "unknown"} @c;
 die "second turn lost" unless grep {$_->{type} eq "delegation_start" && $_->{turn_id}=~/100029$/} @c;
'
# One-time repair of an "unknown" end written by an older build: a newer real end from the rollout wins.
perl -MJSON::PP -e 'my ($idx,$j)=@ARGV; open my $f,"<",$idx or die; my $s=decode_json(do{local $/;<$f>}); close $f; delete $s->{unknown_repair_v1};
 open $f,">",$idx or die; print $f encode_json($s); close $f;
 open $f,"<",$j or die; my @l=<$f>; close $f;
 for (@l) { my $d=decode_json($_); next unless ($d->{type}//"") eq "delegation" && ($d->{turn_id}//"")=~/100019$/;
  @$d{qw(status outcome ts native_key)}=("unknown","unknown","2026-10-14T00:30:00Z","legacy-wrong-end"); $_=encode_json($d)."\n" }
 open $f,">",$j or die; print $f @l; close $f;' "$ROOT/.loomy/logs/structural-v1/codex-native.idx" "$J"
poll; poll
check 'a stale unknown end from an older build is superseded by the rollout terminal record' json_check '
 my @e=grep {$_->{type} eq "delegation" && $_->{turn_id}=~/100019$/} @native; die scalar(@e) unless @e==2;
 my ($fix)=grep {($_->{status}//"") eq "ok"} @e; die "no repair" unless $fix && $fix->{outcome} eq "done" && $fix->{ts} eq "2026-10-14T00:38:20Z" && $fix->{duration_s}==1690;
'
check 'the reducer shows the repaired turn as done with the exact end' bash -c 'out="$(perl "$1/scripts/lib/live-state.pl" "$2" "" 2>/dev/null)"; grep -Eq "^N\\|T\\|[^|]*100019[^|]*\\|[^|]*\\|[^|]*\\|done\\|" <<<"$out"' _ "$REPO" "$ROOT"
printf '%s native Codex checks passed\n' "$PASS"
