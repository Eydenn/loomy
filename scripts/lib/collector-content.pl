# Content restriction admission for native collectors (CONTENT release 2, T1).
# Implements Loomy::CollectorContent::admit(request, lock_attestation) from
# Loomy::ContentPolicy::collector_admission_contract(). Ownership evidence comes only from the
# supported MAINFIRST-LOCK API (Loomy::CollectorOwner): this module neither elects, fences nor kills
# a collector, and its transient claim is neither a grant nor a policy-generation change.
#
# A claim is a typed, private (0600) record scoped to project + collector pid + process birth + the LOCK
# record epoch. It says which restriction the live collector was admitted under; it is trusted only while
# the same collector (pid, birth and epoch) holds the LOCK lifetime lock, and never outlives it.
package Loomy::CollectorContent;
use strict;
use warnings;
use JSON::PP ();
use Fcntl qw(O_RDONLY O_WRONLY O_CREAT O_EXCL O_NOFOLLOW O_NONBLOCK);
use Scalar::Util qw(blessed);

my $json=JSON::PP->new->utf8->canonical;
sub _scalar { defined $_[0] && !ref($_[0]) }
sub _uint { _scalar($_[0]) && $_[0] =~ /\A(?:0|[1-9][0-9]{0,15})\z/ }
sub _bool { return JSON::PP::is_bool($_[0]) || (_scalar($_[0]) && $_[0] =~ /\A[01]\z/) }
sub _flag { return $_[0] ? 1 : 0 }
sub _birth { _scalar($_[0]) && $_[0] =~ /\A[A-Za-z0-9][A-Za-z0-9_.:+ -]{0,126}\z/ }
my @REQUEST=qw(protocol_version project_id requester_pid requester_birth policy_generation journal_enabled tasks_restricted);
my @ATTEST=qw(protocol_version project_id requester_pid requester_birth collector_pid collector_birth state owner_scope journal_enabled tasks_restricted);

sub _closed {
    my ($h,$keys)=@_; return 0 unless ref($h) eq 'HASH' && keys(%$h)==@$keys;
    return !grep {!exists $h->{$_}} @$keys;
}
sub _request_ok {
    my ($r)=@_; return 0 unless _closed($r,\@REQUEST);
    return 0 unless _scalar($r->{protocol_version}) && $r->{protocol_version} eq '1';
    return 0 unless _scalar($r->{project_id}) && $r->{project_id} =~ /\Ap[0-9a-f]{64}\z/;
    return 0 unless _uint($r->{requester_pid}) && $r->{requester_pid}>=2 && _birth($r->{requester_birth});
    return 0 unless _uint($r->{policy_generation}) && _bool($r->{journal_enabled}) && _bool($r->{tasks_restricted});
    return 1;
}
sub _attest_ok {
    my ($a)=@_; return 0 unless _closed($a,\@ATTEST);
    return 0 unless _scalar($a->{protocol_version}) && $a->{protocol_version} eq '1';
    return 0 unless _scalar($a->{state}) && $a->{state} =~ /\A(?:new|live|quiescent|unknown)\z/;
    return 0 unless _scalar($a->{owner_scope}) && $a->{owner_scope} =~ /\A(?:requester|owned-descendant|other|unknown)\z/;
    return 0 unless _scalar($a->{project_id}) && _uint($a->{requester_pid}) && _birth($a->{requester_birth}) && _bool($a->{journal_enabled}) && _bool($a->{tasks_restricted});
    if ($a->{state} eq 'new' || $a->{state} eq 'quiescent') {
        return 0 unless !defined($a->{collector_pid}) || (_uint($a->{collector_pid}) && $a->{collector_pid}>=2);
        return 0 if defined($a->{collector_pid}) != defined($a->{collector_birth});
    } else {
        return 0 unless _uint($a->{collector_pid}) && $a->{collector_pid}>=2 && _birth($a->{collector_birth});
    }
    return 1;
}
sub _result {
    my ($decision,$reason,$request,$pid,$birth)=@_;
    my $req=ref($request) eq 'HASH' && _request_ok($request) ? {map {$_=>($_ =~ /\A(?:journal_enabled|tasks_restricted)\z/ ? _flag($request->{$_}) ? JSON::PP::true : JSON::PP::false : $request->{$_})} @REQUEST} : undef;
    return {protocol_version=>1,decision=>$decision,reason=>$reason,request=>$req,
        collector_pid=>$decision eq 'admitted' ? $pid : undef,collector_birth=>$decision eq 'admitted' ? $birth : undef};
}

# The decision table. Default is hold: nothing is admitted without verified supported evidence.
sub admit {
    my ($request,$attestation)=@_;
    return _result('refused','invalid-request',$request) unless _request_ok($request);
    return _result('hold','attestation-missing',$request) unless defined $attestation;
    return _result('hold','attestation-unverified',$request) unless ref($attestation) eq 'HASH' && $attestation->{__verified} && _attest_ok({map {$_=>$attestation->{$_}} grep {$_ ne '__verified'} keys %$attestation});
    for my $k (qw(project_id requester_pid requester_birth)) {
        my $reason=$k eq 'project_id' ? 'project-mismatch' : 'process-mismatch';
        return _result('refused',$reason,$request) unless "$attestation->{$k}" eq "$request->{$k}";
    }
    # A disabled journal admits no collector write.
    return _result('refused','invalid-request',$request) unless _flag($request->{journal_enabled}) == _flag($attestation->{journal_enabled});
    my ($state,$scope)=@$attestation{qw(state owner_scope)};
    return _result('hold','unsupported-collector',$request) if $state eq 'unknown';
    my $want=_flag($request->{tasks_restricted}); my $have=_flag($attestation->{tasks_restricted});
    if ($state eq 'new') {
        return _result('refused','ownership-mismatch',$request) unless $scope eq 'requester' || $scope eq 'owned-descendant';
        return _result('admitted','new-owned',$request,$attestation->{collector_pid}//$request->{requester_pid},$attestation->{collector_birth}//$request->{requester_birth});
    }
    if ($state eq 'quiescent') {
        # Verified LOCK quiescence, then an owned claim by the requester.
        return _result('hold','unsupported-collector',$request) unless $scope eq 'requester' || $scope eq 'owned-descendant';
        return _result('admitted','verified-quiescent',$request,$attestation->{collector_pid}//$request->{requester_pid},$attestation->{collector_birth}//$request->{requester_birth});
    }
    # live
    return _result('hold','unsupported-collector',$request) if $scope eq 'unknown';
    # A live writer is reusable only while it is at least as restrictive as the request: it must not
    # carry task text into a request that restricts it. A less restrictive owner is refused before effects.
    return _result('refused','incompatible-live-writer',$request) if $want && !$have;
    return _result('admitted','compatible-owned',$request,$attestation->{collector_pid},$attestation->{collector_birth});
}

# ---- claim records (transient, per collector lifetime) ---------------------------------------------
# A claim is tied to the LOCK record of the collector that wrote it: pid, birth AND the record's random epoch (new at
# every acquisition, so a reused pid or a restarted collector never matches an old claim). It is trusted only while the
# live record carries the same epoch, and it is unlinked when the owner releases or starts draining.
sub claim_path { return "$_[0]/collector-content-v1.json" }
sub _epoch { _scalar($_[0]) && $_[0] =~ /\A[0-9a-f]{64}\z/ }
sub _read_claim {
    my ($logs)=@_; my $p=claim_path($logs);
    my @l=lstat($p); return unless @l && -f _;
    sysopen my $f,$p,O_RDONLY|O_NOFOLLOW|O_NONBLOCK or return;   # never blocks on a swapped FIFO
    my @s=stat($f); return unless @s && -f $f && $s[4]==$< && ($s[2]&07777)==0600 && $s[3]==1 && $s[7]<=1024 && $s[0]==$l[0] && $s[1]==$l[1];
    my $raw=''; my $n=sysread($f,$raw,1025); return unless defined $n && $n<=1024;
    my $c=eval {$json->decode($raw)}; return unless ref($c) eq 'HASH';
    for my $k (qw(project_id collector_pid collector_birth collector_epoch tasks_restricted journal_enabled)) {return unless exists $c->{$k}}
    return unless _scalar($c->{project_id}) && _uint($c->{collector_pid}) && _epoch($c->{collector_epoch}) && (!defined($c->{collector_birth}) || _birth($c->{collector_birth}));
    return $c;
}
# The LOCK record of this very process, read through the supported API (a second open description of the held lock reads
# busy/locked together with the record). undef when this process does not hold the lifetime lock.
sub _own_record {
    my ($guard,$context)=@_;
    return unless blessed($guard) && ref($context) eq 'HASH' && defined $context->{root};
    return unless eval {Loomy::CollectorOwner::assert_owner($guard,'write'); 1};
    eval {Loomy::CollectorOwner::enrich_identity($guard); 1};   # fills birth where election left it null; never affects authority
    my $facts=eval {Loomy::CollectorOwner::inspect($context)}; return unless ref($facts) eq 'HASH';
    return unless ($facts->{status}//'') eq 'busy' && ($facts->{reason}//'') eq 'locked' && ref($facts->{record}) eq 'HASH';
    my $rec=$facts->{record}; return unless _scalar($rec->{pid}) && $rec->{pid}==$$ && _epoch($rec->{epoch});
    return $rec;
}
# The owner records the restriction it was admitted under, bound to its LOCK record. Replaced atomically, 0600, no-follow.
sub write_claim {
    my ($guard,$context,$request)=@_;
    return 0 unless _request_ok($request); my $rec=_own_record($guard,$context) or return 0;
    my $birth=$rec->{birth}; $birth=undef unless defined $birth && _birth($birth);
    my $logs="$context->{root}/.loomy/logs"; my $p=claim_path($logs); my $tmp="$p.tmp.$$"; return 0 if -l $p || -l $tmp;
    my $raw=$json->encode({protocol_version=>1,project_id=>$request->{project_id},collector_pid=>0+$$,collector_birth=>$birth,collector_epoch=>$rec->{epoch},
        journal_enabled=>_flag($request->{journal_enabled}),tasks_restricted=>_flag($request->{tasks_restricted})})."\n";
    my $old=umask 0077; my $ok=eval {
        unlink $tmp; sysopen my $f,$tmp,O_WRONLY|O_CREAT|O_EXCL|O_NOFOLLOW,0600 or die;
        print $f $raw or die; $f->flush or die; $f->sync or die; close $f or die; rename $tmp,$p or die; 1;
    }; umask $old; unlink $tmp unless $ok; return $ok ? 1 : 0;
}
# Removes this owner's claim: the one carrying its LOCK epoch, or any claim written by this process (a fenced guard can
# no longer prove its epoch, but the process is the same). Another collector's claim is never removed here.
sub retire_claim {
    my ($guard,$context)=@_; return 0 unless ref($context) eq 'HASH' && defined $context->{root};
    my $logs="$context->{root}/.loomy/logs"; my $p=claim_path($logs); return 1 unless -e $p || -l $p;
    my $claim=_read_claim($logs) or return 0;
    my $rec=_own_record($guard,$context);
    return 0 unless $claim->{collector_pid}==$$ || ($rec && $claim->{collector_epoch} eq $rec->{epoch});
    return unlink($p) ? 1 : 0;
}
# The long-lived owner records its own restriction right after it wins the election (never for a one-shot guard).
sub claim {
    my ($guard,$context,$root)=@_; my $request=request_for($root) or return 0;
    return write_claim($guard,$context,$request);
}
# Release and drain go through the claim: it never outlives the lifetime lock or its collecting phase.
sub release {
    my ($guard,$context)=@_; retire_claim($guard,$context); return Loomy::CollectorOwner::release($guard);
}
sub begin_drain {
    my ($guard,$context)=@_; retire_claim($guard,$context); return Loomy::CollectorOwner::begin_drain($guard);
}

# Builds a verified attestation from the supported LOCK API. Returns undef when evidence is missing.
# $context is the resolved runtime context (Loomy::RuntimePaths::resolve); $guard an elected owner guard.
sub attest {
    my ($request,$context,$guard)=@_;
    return unless _request_ok($request) && ref($context) eq 'HASH' && defined $context->{logs};
    my %a=(__verified=>1,protocol_version=>1,project_id=>$request->{project_id},requester_pid=>$request->{requester_pid},requester_birth=>$request->{requester_birth},
        journal_enabled=>_flag($request->{journal_enabled}),tasks_restricted=>_flag($request->{tasks_restricted}));
    my $logs="$context->{root}/.loomy/logs";
    # A claim speaks for a live collector only when pid, birth and epoch all equal that collector's LOCK record.
    my $same=sub {
        my ($claim,$rec)=@_;
        return $claim && $rec && $claim->{project_id} eq $request->{project_id} && $claim->{collector_pid}==$rec->{pid}
            && _epoch($claim->{collector_epoch}) && _epoch($rec->{epoch}) && $claim->{collector_epoch} eq $rec->{epoch}
            && defined($claim->{collector_birth}) && defined($rec->{birth}) && $claim->{collector_birth} eq $rec->{birth} ? 1 : 0;
    };
    if (defined $guard) {
        # The requester itself holds the lifetime lock: a verified owner of this very process.
        return unless blessed($guard) && eval {Loomy::CollectorOwner::assert_owner_quick($guard,'write'); 1};
        my $rec=_own_record($guard,$context);
        my $claim=_read_claim($logs);
        return {%a,state=>'live',owner_scope=>'requester',collector_pid=>$$,collector_birth=>$request->{requester_birth},
            tasks_restricted=>($same->($claim,$rec) ? _flag($claim->{tasks_restricted}) : _flag($request->{tasks_restricted}))};
    }
    my $facts=eval {Loomy::CollectorOwner::inspect($context)} or return;
    return unless ref($facts) eq 'HASH';
    my ($status,$reason)=@$facts{qw(status reason)};
    return {%a,state=>'quiescent',owner_scope=>'requester',collector_pid=>undef,collector_birth=>undef} if ($status//'') eq 'unavailable' && ($reason//'') eq 'free';
    return unless ($status//'') eq 'busy' && ($reason//'') eq 'locked' && ref($facts->{record}) eq 'HASH';
    my $rec=$facts->{record}; my $pid=$rec->{pid};
    return {%a,state=>'live',owner_scope=>'unknown',collector_pid=>$pid,collector_birth=>$rec->{birth}//'unknown'} unless _uint($pid);
    my $claim=_read_claim($logs);
    # The requester owns the collector only when pid AND birth match; a reused pid or a missing birth is unknown evidence.
    my $mine=($pid==$request->{requester_pid} && defined($request->{requester_birth}) && defined($rec->{birth}) && $request->{requester_birth} eq $rec->{birth}) ? 1 : 0;
    # A live collector without a claim tied to its LOCK record (pid, birth and epoch; a missing epoch or birth counts as
    # no evidence) is a preprotocol/unknown one: held, never replaced.
    return {%a,state=>'live',owner_scope=>($mine ? 'requester' : 'unknown'),collector_pid=>0+$pid,collector_birth=>$rec->{birth}//'unknown'} unless $same->($claim,$rec);
    return {%a,state=>'live',owner_scope=>($mine ? 'requester' : $pid==$request->{requester_pid} ? 'unknown' : 'other'),collector_pid=>0+$pid,
        collector_birth=>$claim->{collector_birth},tasks_restricted=>_flag($claim->{tasks_restricted})};
}

# Request for the current process from the noncreating policy snapshot (never invents identity).
sub request_for {
    my ($root)=@_;
    my $p=eval {Loomy::ContentPolicy::policy_snapshot($root)} or return;
    return unless ($p->{identity_state}//'') eq 'present' && ($p->{project_id}//'') =~ /\Ap[0-9a-f]{64}\z/;
    my $birth=eval {Loomy::CollectorOwner::_probe_identity($$,0)->{birth}} // "pid:$$";
    return {protocol_version=>1,project_id=>$p->{project_id},requester_pid=>$$,requester_birth=>$birth,
        policy_generation=>($p->{policy_generation}//0)+0,journal_enabled=>_flag($p->{journal_enabled} && ($ENV{LOOMY_JOURNAL}//'1') ne '0'),
        tasks_restricted=>_flag(($ENV{LOOMY_JOURNAL_TASKS}//'1') eq '0')};
}
# Same-process recheck: a changed restriction or policy generation invalidates the earlier admission.
sub recheck {
    my ($root,$request)=@_; my $now=request_for($root) or return 0;
    return $now->{project_id} eq $request->{project_id} && $now->{requester_pid}==$request->{requester_pid}
        && _flag($now->{tasks_restricted}) == _flag($request->{tasks_restricted}) && _flag($now->{journal_enabled}) == _flag($request->{journal_enabled})
        && $now->{policy_generation}==$request->{policy_generation} ? 1 : 0;
}

# ---- the launcher's one decision (called by scripts/lib/launch.sh for a launch that restricts task text) ----------------
# Returns "<token> <reason>": admitted | skip | hold | refused. skip is explicit and only for a project that has no identity or
# whose own policy disables the journal (no collector writes then); anything unexpected is the caller's hold.
# A holder that is only passing through (another launcher's transient election, a one-shot collector, a bootstrap) lets go
# within moments: a hold is retried a bounded number of times (6 tries, 100-250 ms jittered sleeps) before it stands. A refusal is never retried.
sub _retrying {
    my ($code)=@_; require Time::HiRes; my $d;
    for my $try (0..5) {
        $d=$code->(); last unless ref($d) eq 'HASH' && $d->{decision} eq 'hold' && $try<5;
        Time::HiRes::sleep(0.10+rand(0.15));    # jitter: parallel launchers must not collide again in lockstep
    }
    return $d;
}
# A holder whose LOCK record names another launcher's transient election is passing through, not a watch.
sub _transient_holder {
    my ($context)=@_; my $f=eval {Loomy::CollectorOwner::inspect($context)};
    return ref($f) eq 'HASH' && ref($f->{record}) eq 'HASH' && ($f->{record}{build}//'') eq 'launch-admission' ? 1 : 0;
}
sub _decide_nearest {
    my ($root,$request)=@_;
    my $context=eval {Loomy::RuntimePaths::resolve($root)};
    my ($attestation,$guard);
    if (ref($context) eq 'HASH') {
        # A transient election proves nobody else collects (verified free slot); a lost one is judged from the live record.
        my $won=eval {Loomy::CollectorOwner::try_acquire($context,'launch-admission')};
        $guard=$won->{guard} if ref($won) eq 'HASH' && ($won->{status}//'') eq 'owned';
        $attestation=eval {attest($request,$context,$guard)};
    }
    my $d=admit($request,$attestation);
    eval {release($guard,$context)} if $guard;
    $d={%$d,reason=>'transient-holder'} if $d->{decision} eq 'hold' && ref($context) eq 'HASH' && _transient_holder($context);
    return $d;
}
# An enclosing project's collector can own this cwd by path prefix (its roots contain nested folders). It is only read, never
# elected: no collector there (no lock yet, or free) is fine, a live one must carry a claim at least as restrictive. A hold
# carries its own reason ("enclosing:...") and the project's folder name, so the message can name it.
sub _decide_ancestor {
    my ($root,$request,$nearest)=@_;
    my $context=eval {Loomy::RuntimePaths::resolve($root)};
    my $d;
    if (ref($context) ne 'HASH') { $d=admit($request,undef) }
    else {
        my $facts=eval {Loomy::CollectorOwner::inspect($context)};
        if (ref($facts) eq 'HASH' && ($facts->{status}//'') eq 'unavailable' && ($facts->{reason}//'') =~ /\A(?:missing-runtime|free|disabled)\z/) { $d={decision=>'admitted',reason=>'no-collector'} }
        else { $d=admit($request,eval {attest($request,$context)}) }
        if ($d->{decision} eq 'hold') { $d={%$d,reason=>'transient-holder'} if _transient_holder($context) }
    }
    if (!$nearest && $d->{decision} ne 'admitted' && $d->{reason} ne 'transient-holder') {
        my ($name)=$root =~ m{([^/]+)\z}; $name=undef unless defined $name && $name =~ /\A[A-Za-z0-9._-]{1,60}\z/;
        $d={%$d,reason=>"enclosing:$d->{reason}",(defined $name ? (name=>$name) : ())};
    }
    return $d;
}
sub _enclosing {
    my ($root,$own)=@_; my $home=$ENV{HOME}; $home=Cwd::abs_path($home)//$home if defined $home && length $home;
    my (@out,%seen); my $dir=$root;
    for (1..32) {
        last if $dir eq '/' || (defined $home && $dir eq $home);
        $dir =~ s{/[^/]+\z}{}; $dir='/' if $dir eq '';
        if (lstat("$dir/.loomy")) {
            my $ctx=eval {Loomy::RuntimePaths::resolve($dir)};
            if (ref($ctx) eq 'HASH' && $ctx->{loomy} && $ctx->{logs} && defined $ctx->{root}) {
                my $owner=$ctx->{root}; push @out,{root=>$owner} unless $seen{$owner}++ || (defined $own && $owner eq $own);
            } elsif (-l "$dir/.loomy" || -l "$dir/.loomy/logs") { push @out,{unresolved=>1} }
        }
        last if $dir eq '/';
    }
    return @out;
}
sub launch_gate {
    my ($root)=@_;
    require Cwd; $root=Cwd::abs_path($root)//$root;
    # The requester's LOOMY_JOURNAL says nothing about the project's policy: inspect without it, never elect when it is off.
    my $requester_off=(($ENV{LOOMY_JOURNAL}//'1') eq '0') ? 1 : 0;
    local $ENV{LOOMY_JOURNAL}; delete $ENV{LOOMY_JOURNAL};
    my @all; my $nearest;
    my $request=request_for($root);
    if (!$request) { $nearest={decision=>'skip',reason=>'no-identity'} }
    elsif (!$request->{journal_enabled}) { $nearest={decision=>'skip',reason=>'journal-off'} }
    # A requester that turned its own journal off writes nothing: it only reads the evidence (no election, no record write).
    elsif ($requester_off) { $nearest=_retrying(sub {_decide_ancestor($root,$request,1)}) }
    else { $nearest=_retrying(sub {_decide_nearest($root,$request)}) }
    push @all,$nearest;
    # Whatever the nearest decision was (no identity or journal off included), a collector of an enclosing project can own
    # this folder by path prefix.
    my $own=eval {Loomy::RuntimePaths::resolve($root)}; $own=ref($own) eq 'HASH' ? $own->{root} : undef;
    for my $outer (_enclosing($root,$own)) {
        if ($outer->{unresolved}) { push @all,{decision=>'hold',reason=>'enclosing:unresolved'}; next }
        my $r=request_for($outer->{root}) or next;      # no identity there: no claim can exist for it
        next unless $r->{journal_enabled};
        push @all,_retrying(sub {_decide_ancestor($outer->{root},$r)});
    }
    my %rank=(skip=>0,admitted=>0,hold=>1,refused=>2);
    my ($worst)=sort {$rank{$b->{decision}}<=>$rank{$a->{decision}}} @all;
    return "$worst->{decision} $worst->{reason}".(defined $worst->{name} ? " $worst->{name}" : "");
}
1;
