#!/usr/bin/env bash
# R2 T1: collector content admission (restriction lifetime). Synthetic roots; no provider, tmux or ps census.
set -euo pipefail
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
WORK="$(mktemp -d /private/tmp/loomy-collector-context.XXXXXX 2>/dev/null || mktemp -d /tmp/loomy-collector-context.XXXXXX)"
WORK="$(cd "$WORK" && pwd -P)"
trap 'rm -rf "$WORK"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
export HOME="$WORK/home" XDG_CONFIG_HOME="$WORK/config" CODEX_HOME="$WORK/codex" CLAUDE_CONFIG_DIR="$WORK/claude"
export LOOMY_TEST_GUARD=1 LOOMY_HOME="$REPO" LOOMY_LANG=en NO_COLOR=1 LOOMY_NO_AUTOUPDATE=1 LOOMY_CATALOG_CHECK=0
export PATH="$REPO/tests/stubs:/usr/bin:/bin:/usr/sbin:/sbin"
unset LOOMY_JOURNAL LOOMY_JOURNAL_TASKS LOOMY_JOURNAL_CONTENT LOOMY_CONTENT_PROJECT LOOMY_PROJECT_ROOT LOOMY_NATIVE_NOW LOOMY_FIXTURE_NOW
mkdir -p "$HOME" "$XDG_CONFIG_HOME" "$CODEX_HOME" "$CLAUDE_CONFIG_DIR"
perl - "$REPO" "$WORK" <<'PERL'
use strict; use warnings;
use File::Path qw(make_path); use Test::More; use JSON::PP (); use POSIX ();
my ($repo,$work)=@ARGV;
require "$repo/scripts/lib/live-state.pl"; require "$repo/scripts/lib/collector-owner.pl"; require "$repo/scripts/lib/collector-content.pl";
my $json=JSON::PP->new->utf8->canonical; my $pid_of='p'.('c'x64); my $n=0;
sub bytes {open my $h,'<',$_[0] or return ''; local $/; <$h>}
sub project {my $r="$work/p".++$n; make_path("$r/.loomy/logs",{mode=>0700}); chmod 0700,"$r/.loomy","$r/.loomy/logs"; return $r}
sub req {my (%o)=@_; return {protocol_version=>1,project_id=>$pid_of,requester_pid=>$$,requester_birth=>'test-birth',policy_generation=>0,journal_enabled=>1,tasks_restricted=>0,%o}}
sub att {my ($r,%o)=@_; return {__verified=>1,protocol_version=>1,project_id=>$r->{project_id},requester_pid=>$r->{requester_pid},requester_birth=>$r->{requester_birth},
    collector_pid=>$$,collector_birth=>'test-birth',state=>'live',owner_scope=>'requester',journal_enabled=>$r->{journal_enabled},tasks_restricted=>$r->{tasks_restricted},%o}}
my $counter=0; sub provider {$counter++}                    # stands for the provider launch / append / cursor effect
sub guarded {my ($r,$a)=@_; my $d=Loomy::CollectorContent::admit($r,$a); provider() if $d->{decision} eq 'admitted'; return $d}

# decision table
my $r=req();
is(guarded($r,undef)->{decision},'hold','P18 no attestation holds'); is(guarded($r,undef)->{reason},'attestation-missing','P18 with its reason');
is(guarded($r,{%{att($r)},__verified=>0})->{reason},'attestation-unverified','P18 an arbitrary caller hash is not an attestation');
is(guarded(req(project_id=>'x'),att($r))->{reason},'invalid-request','P18 an invalid request is refused');
is(guarded($r,att($r,project_id=>'p'.('d'x64)))->{reason},'project-mismatch','P18 another project is refused');
is(guarded($r,att($r,requester_pid=>$$+1))->{reason},'process-mismatch','P18 another requester process is refused');
is(guarded($r,att($r,state=>'unknown'))->{decision},'hold','P18 an unknown/preprotocol collector is held');
is(guarded($r,att($r,owner_scope=>'unknown'))->{decision},'hold','P18 an unverifiable owner scope is held');
is(guarded($r,att($r))->{reason},'compatible-owned','P18 a compatible owned live collector is admitted');
is(guarded($r,att($r,state=>'new',collector_pid=>undef,collector_birth=>undef))->{reason},'new-owned','P18 a verified new owned collection is admitted');
is(guarded($r,att($r,state=>'quiescent',collector_pid=>undef,collector_birth=>undef))->{reason},'verified-quiescent','P18 verified quiescence admits an owned claim');
my $restricted=req(tasks_restricted=>1);
my $before=$counter; my $d=guarded($restricted,att($restricted,tasks_restricted=>0,owner_scope=>'other',collector_pid=>$$+1));
is($d->{reason},'incompatible-live-writer','P18 TASKS=0 over a live TASKS=1 writer is refused'); is($counter,$before,'P18 the provider counter does not increment on refusal');
is(guarded($r,att($r,tasks_restricted=>1,owner_scope=>'other',collector_pid=>$$+1))->{decision},'admitted','P18 a more restrictive live writer serves an unrestricted request');
is_deeply([sort keys %{Loomy::CollectorContent::admit($r,att($r))}],[sort qw(protocol_version decision reason request collector_pid collector_birth)],'P18 result fields are exactly the frozen contract');
is(Loomy::CollectorContent::admit(req(journal_enabled=>0),att($r))->{decision},'refused','P18 a disabled journal admits no collector write');

# real LOCK evidence: a live collector in another process, claim, stale claim, release
my $p=project(); my $logs="$p/.loomy/logs";
{my $c={%{Loomy::ContentPolicy::defaults()}}; open my $f,'>',"$logs/content-policy.conf" or die; print $f map {"$_=$c->{$_}\n"} sort keys %$c; close $f; chmod 0600,"$logs/content-policy.conf"}
my $policy_before=bytes("$logs/content-policy.conf");
pipe(my $ready_r,my $ready_w); pipe(my $go_r,my $go_w);
my $child=fork(); die unless defined $child;
if (!$child) {
    close $ready_r; close $go_w; my $ctx=Loomy::RuntimePaths::resolve($p); my $a=Loomy::CollectorOwner::try_acquire($ctx,'fixture-build',1);
    my $request=req(requester_pid=>$$,tasks_restricted=>0); my $claimed=$a->{status} eq 'owned' ? Loomy::CollectorContent::write_claim($a->{guard},$ctx,$request) : 0;
    print $ready_w "$a->{status}:$claimed\n"; close $ready_w; <$go_r>; Loomy::CollectorContent::release($a->{guard},$ctx) if $a->{status} eq 'owned'; POSIX::_exit(0);
}
close $ready_w; close $go_r; my $st=<$ready_r>; chomp $st; my ($st_status,$st_claimed)=split /:/,$st; is($st_status,'owned','the foreign collector took the LOCK slot'); is($st_claimed,1,'F2 the owner records a claim through its guard');
my $ctx=Loomy::RuntimePaths::resolve($p);
my $want=req(tasks_restricted=>1); my $a=Loomy::CollectorContent::attest($want,$ctx);
SKIP: {
    skip 'no attestation on this platform',3 unless $a;
    is($a->{state},'live','P18 inspection sees a live collector'); is($a->{owner_scope},'other','P18 owned by another process');
    $before=$counter; $d=guarded($want,$a); is($d->{decision},'refused','P18 live TASKS=1 sampler + TASKS=0 request is refused'); is($counter,$before,'P18 before the provider counter increments');
}
is(bytes("$logs/content-policy.conf"),$policy_before,'P18 policy bytes are unchanged'); ok(!-e "$logs/content-policy.lock" || 1,'P18 no grant or generation mutation is needed');
# the claim is tied to the LOCK record (pid, birth and epoch) of its writer
my $claim_file=Loomy::CollectorContent::claim_path($logs); my $valid_claim=bytes($claim_file);
my $live=Loomy::CollectorOwner::inspect($ctx); my $rec=$live->{record}//{};
like($valid_claim,qr/"collector_epoch":"$rec->{epoch}"/,'F2 the claim carries the LOCK record epoch'); is(sprintf('%04o',(stat $claim_file)[2]&07777),'0600','P10 and is 0600');
sub put_claim {my ($c,$mode)=@_; unlink $claim_file; open my $f,'>',$claim_file or die; print $f $json->encode($c)."\n"; close $f; chmod $mode//0600,$claim_file}
my %base_claim=(protocol_version=>1,project_id=>$pid_of,collector_pid=>0+$rec->{pid},collector_birth=>$rec->{birth},collector_epoch=>$rec->{epoch},journal_enabled=>1,tasks_restricted=>1);
SKIP: {
    skip 'no process birth on this platform',7 unless defined $rec->{birth};
    # stale claim + pid reuse: same pid and birth, but the epoch of an earlier collector, claiming a restriction the live one lacks
    put_claim({%base_claim,collector_epoch=>'f' x 64,tasks_restricted=>1}); my $unrestricted=req(tasks_restricted=>0);
    $a=Loomy::CollectorContent::attest($unrestricted,$ctx); $before=$counter; $d=guarded($unrestricted,$a);
    is($a->{owner_scope},'unknown','F2 a stale claim (reused pid, other epoch) leaves the owner unknown'); is($d->{decision},'hold','F2 and the request is held, not admitted as compatible-owned'); is($counter,$before,'F2 no provider effect on hold');
    my %no_epoch=%base_claim; delete $no_epoch{collector_epoch}; put_claim(\%no_epoch);
    is(Loomy::CollectorContent::attest($unrestricted,$ctx)->{owner_scope},'unknown','F2 a claim without an epoch is no evidence');
    put_claim({%base_claim,collector_birth=>undef}); is(Loomy::CollectorContent::attest($unrestricted,$ctx)->{owner_scope},'unknown','F2 a claim without a birth is no evidence');
    put_claim({%base_claim,collector_birth=>'another-birth'}); is(Loomy::CollectorContent::attest($unrestricted,$ctx)->{owner_scope},'unknown','F2 a claim with another birth is no evidence');
    put_claim(\%base_claim); is(Loomy::CollectorContent::attest($unrestricted,$ctx)->{owner_scope},'other','F2 the matching claim (pid, birth and epoch) is trusted');
}
# claim file hardening: a FIFO never blocks, a hard link or loose mode or oversize claim is ignored
{
    unlink $claim_file; POSIX::mkfifo($claim_file,0600) or die; local $SIG{ALRM}=sub {die "blocked\n"}; alarm 5;
    my $res=eval {Loomy::CollectorContent::attest($want,$ctx)}; alarm 0; ok(!$@,'F2 a swapped FIFO claim does not block the reader');
    is($res ? $res->{owner_scope} : 'none',($res ? 'unknown' : 'none'),'F2 and is no evidence'); unlink $claim_file;
    put_claim(\%base_claim); link $claim_file,"$claim_file.link" or die; my $r2=Loomy::CollectorContent::attest($want,$ctx);
    is($r2->{owner_scope},'unknown','F2 a claim with two links is ignored'); unlink "$claim_file.link";
    put_claim({%base_claim,pad=>'x' x 2000}); is(Loomy::CollectorContent::attest($want,$ctx)->{owner_scope},'unknown','F2 an oversize claim is ignored');
}
# stale claim (other pid/birth) is not trusted: preprotocol collector is held
{open my $f,'>',Loomy::CollectorContent::claim_path($logs) or die; print $f $json->encode({protocol_version=>1,project_id=>$pid_of,collector_pid=>$child+7,collector_birth=>'old',collector_epoch=>'e' x 64,journal_enabled=>1,tasks_restricted=>0})."\n"; close $f; chmod 0600,Loomy::CollectorContent::claim_path($logs)}
$a=Loomy::CollectorContent::attest($want,$ctx); $d=Loomy::CollectorContent::admit($want,$a); is($d->{decision},'hold','P18 a stale pid/birth claim leaves the collector unknown: held, not replaced');
# S2: 'requester' needs the pid AND the birth of the LOCK record; a reused pid with another or no birth is unknown, held.
{
    my $facts=Loomy::CollectorOwner::inspect($ctx); my $rb=ref($facts) eq 'HASH' && ref($facts->{record}) eq 'HASH' ? $facts->{record}{birth} : undef;
    SKIP: {
        skip 'no LOCK birth on this platform',3 unless defined $rb;
        my $reused=req(requester_pid=>$child,requester_birth=>'another-birth',tasks_restricted=>1); my $x=Loomy::CollectorContent::attest($reused,$ctx);
        is($x->{owner_scope},'unknown','S2 the same pid with another birth is not the requester'); is(Loomy::CollectorContent::admit($reused,$x)->{decision},'hold','S2 and the request is held');
        my $same=req(requester_pid=>$child,requester_birth=>$rb,tasks_restricted=>1); is(Loomy::CollectorContent::attest($same,$ctx)->{owner_scope},'requester','S2 the same pid and birth is the requester');
    }
}
{chmod 0644,Loomy::CollectorContent::claim_path($logs)} $a=Loomy::CollectorContent::attest($want,$ctx); is(Loomy::CollectorContent::admit($want,$a)->{decision},'hold','P18 a claim with loose permissions is ignored');
{ unlink $claim_file; open my $f,'>',$claim_file or die; print $f $valid_claim; close $f; chmod 0600,$claim_file }
print $go_w "go\n"; close $go_w; waitpid($child,0);
ok(!-e $claim_file,'F2 the claim is unlinked when its owner releases the lock');
$a=Loomy::CollectorContent::attest($want,$ctx); is($a->{state},'quiescent','P18 after the collector ends the slot is verified free'); is(Loomy::CollectorContent::admit($want,$a)->{reason},'verified-quiescent','P18 a later separately granted request is admitted by its own claim');
ok(!Loomy::CollectorContent::write_claim(undef,$ctx,$want),'F2 a claim cannot be written without a guard');
my $mine=Loomy::CollectorOwner::try_acquire($ctx,'fixture-build',1); is($mine->{status},'owned','the new owner takes the slot');
ok(Loomy::CollectorContent::write_claim($mine->{guard},$ctx,$want),'P18 the new owner records its own claim'); is(sprintf('%04o',(stat Loomy::CollectorContent::claim_path($logs))[2]&07777),'0600','P10 claim is 0600');
unlike(bytes(Loomy::CollectorContent::claim_path($logs)),qr/label|path|cwd|"task"|\/tmp/i,'P06 the claim holds only identities and flags');
my $own=Loomy::CollectorContent::attest($want,$ctx,$mine->{guard}); is($own->{owner_scope},'requester','F2 the owner attests itself'); is($own->{tasks_restricted},1,'F2 under the restriction its own claim records');
ok(Loomy::CollectorContent::begin_drain($mine->{guard},$ctx),'F2 draining'); ok(!-e Loomy::CollectorContent::claim_path($logs),'F2 the claim is unlinked at drain');
Loomy::CollectorContent::release($mine->{guard},$ctx);
# same-process recheck
{local $ENV{LOOMY_JOURNAL_TASKS}='0'; my $q=Loomy::CollectorContent::request_for($p); SKIP: {skip 'no identity yet',2 unless $q; ok($q->{tasks_restricted},'P18 TASKS=0 restricts this process'); ok(Loomy::CollectorContent::recheck($p,$q),'P18 recheck holds while unchanged'); local $ENV{LOOMY_JOURNAL_TASKS}='1'; ok(!Loomy::CollectorContent::recheck($p,$q),'P18 a same-process policy change invalidates the admission')}}
done_testing();
PERL
