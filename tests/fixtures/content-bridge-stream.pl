# Hermetic producers and module-only tests; never invokes a provider.
use strict;
use warnings;
use Cwd qw(abs_path);
use Digest::SHA ();
use Fcntl qw(:DEFAULT :flock :mode O_NOFOLLOW);
use File::Path qw(make_path);
use File::Temp qw(tempdir tempfile);
use FindBin;
use JSON::PP ();
use POSIX ();
use Time::HiRes qw(sleep);

my $REPO=abs_path("$FindBin::Bin/../..");
require "$REPO/scripts/lib/bridge-stream.pl";
my $JSON=JSON::PP->new->utf8->canonical;
my $chunk=65536;
sub emit { Loomy::BridgeStream::_write($_[0],$_[1]) }
sub repeat_bytes {
    my ($h,$size,$split)=@_; my $block='x'x($split ? 7 : $chunk);
    while ($size) { my $n=$size<length($block) ? $size : length($block); emit($h,substr($block,0,$n)); $size-=$n }
}
sub produce {
    my ($family,$size,$scenario,$outfile)=@_; $scenario//='success';
    die "invalid producer size\n" unless defined($size) && $size =~ /\A[0-9]+\z/ && $size<=134217728;
    local $SIG{PIPE}='IGNORE';
    if ($scenario eq 'stderr-large') { repeat_bytes(\*STDERR,200000,0); return 1 }
    if ($scenario eq 'ansi' || $scenario eq 'ansi-ok') {
        # Terminal control sequences (ESC/OSC/BEL, a raw C1 byte and an encoded C1) in provider diagnostics.
        emit(\*STDERR,"\e]0;pwned\a\e[31mred\e[0m \x9b31m \xc2\x9b end\n");
        if ($scenario eq 'ansi') {
            emit(\*STDOUT,$family eq 'claude'
                ? "{\"type\":\"result\",\"subtype\":\"error_during_execution\",\"is_error\":true,\"result\":\"fail \\u001b[31mred\\u001b[0m \\u009b \\u0007\"}\n"
                : "{\"type\":\"turn.failed\",\"error\":{\"message\":\"fail \\u001b[31mred\\u001b[0m \\u009b\"}}\n");
            return 1;
        }
        $scenario='success';
    }
    if ($scenario eq 'quota') {
        emit(\*STDOUT,$family eq 'claude'
            ? "{\"type\":\"result\",\"is_error\":true,\"result\":\"workspace_member_credits_depleted\"}\n"
            : "{\"type\":\"turn.failed\",\"error\":{\"message\":\"workspace_member_credits_depleted\"}}\n");
        return 75;
    }
    if ($family eq 'codex') {
        die "missing producer outfile\n" unless defined $outfile;
        sysopen my $last,$outfile,O_WRONLY|O_CREAT|O_TRUNC|O_NOFOLLOW,0600 or die "producer output open failed\n";
        repeat_bytes($last,$size,0); close($last) or die "producer output close failed\n";
        emit(\*STDOUT,"{\"type\":\"thread.started\",\"thread_id\":\"synthetic-session\"}\n");
        if ($scenario eq 'oversize-meta') { emit(\*STDOUT,'{"'.('k'x257).'":0}'); return 0 }
        emit(\*STDOUT,'{"type":"item.completed","item":{"type":"agent_message","text":"');
        repeat_bytes(\*STDOUT,$size,$scenario eq 'split');
        if ($scenario eq 'malformed') { emit(\*STDOUT,'\\u12'); return 0 }
        emit(\*STDOUT,"\"}}\n");
        if ($scenario eq 'late-fail') { emit(\*STDOUT,"{\"type\":\"turn.failed\",\"error\":{\"message\":\"simulated late failure\"}}\n"); return 1 }
        emit(\*STDOUT,"{\"type\":\"turn.completed\",\"usage\":{\"input_tokens\":1000,\"cached_input_tokens\":400,\"output_tokens\":200}}\n");
    } elsif ($family eq 'claude') {
        if ($scenario eq 'oversize-meta') { emit(\*STDOUT,'{"'.('k'x257).'":0}'); return 0 }
        emit(\*STDOUT,'{"type":"result","result":"'); repeat_bytes(\*STDOUT,$size,$scenario eq 'split');
        if ($scenario eq 'malformed') { emit(\*STDOUT,'\\u12'); return 0 }
        my $failed=$scenario eq 'late-fail';
        emit(\*STDOUT,'","subtype":"'.($failed ? 'error_during_execution' : 'success').'","is_error":'.($failed ? 'true' : 'false').',"total_cost_usd":0.0123,"usage":{"input_tokens":120,"cache_creation_input_tokens":0,"cache_read_input_tokens":80,"output_tokens":40}}' . "\n");
        return $failed ? 1 : 0;
    } else { die "unsupported producer family\n" }
    return 0;
}
sub newfile {
    my ($dir,$name,$bytes)=@_; sysopen my $h,"$dir/$name",O_RDWR|O_CREAT|O_EXCL|O_NOFOLLOW,0600 or die $!;
    emit($h,$bytes) if defined $bytes; seek($h,0,0) or die $!; return $h;
}
sub contents {
    my ($h)=@_; seek($h,0,0) or die $!; my $s=''; while (defined(my $b=Loomy::BridgeStream::_read_chunk($h))) { $s.=$b } return $s;
}
sub parse_case {
    my ($dir,$name,$family,$bytes,$last,$status,$stderr)=@_; my $case="$dir/$name"; mkdir($case,0700) or die $!;
    my $e=newfile($case,'events',$bytes); my $l=newfile($case,'last',$last//''); my $s=newfile($case,'stderr',$stderr//'');
    my $r=newfile($case,'result'); my $x=newfile($case,'error');
    my $facts=Loomy::BridgeStream::parse_handles($family,$e,$l,$s,$r,$x,$status//0);
    return ($facts,contents($r),contents($x));
}
sub parse_bench {
    my ($family,$size,$capture)=@_; die "invalid capture\n" unless defined($capture) && $capture =~ /\A[01]\z/;
    my $dir=tempdir('loomy-parser-bench-XXXXXXXX',DIR=>abs_path('/tmp'),CLEANUP=>1);
    my $last=newfile($dir,'last'); my $result=newfile($dir,'result'); my $error=newfile($dir,'error'); my $stderr=newfile($dir,'stderr');
    my $pid=open my $events,'-|'; die $! unless defined $pid;
    if (!$pid) { my $rc=produce($family,$size,'success',"$dir/last"); close STDOUT or exit 1; exit $rc }
    my $facts=Loomy::BridgeStream::parse_handles($family,$events,$last,$stderr,$result,$error,0);
    close($events) or die "synthetic producer failed\n";
    seek($result,0,0) or die $!; my $sha=Digest::SHA->new(256); my $capture_buffer='';
    while (defined(my $b=Loomy::BridgeStream::_read_chunk($result))) {
        $sha->add($b);
        if ($capture && length($capture_buffer)<1048577) {
            my $room=1048577-length($capture_buffer); $capture_buffer.=substr($b,0,$room);
        }
    }
    # This exercises a real bounded synthetic buffer, not the granted private-results store.
    my $captured=length($capture_buffer);
    print $JSON->encode({status=>$facts->{failed} ? 1 : 0,result_bytes=>$facts->{result_bytes},result_sha256=>$sha->hexdigest,
        max_read_bytes=>$facts->{max_read_bytes},error_window_bytes=>$facts->{error_window_bytes},capture_bytes=>$captured,
        capture_available=>$capture && $size<=1048576 ? 1 : 0,capture_mode=>'synthetic-buffer',metadata_max_bytes=>$facts->{metadata_max_bytes}}),"\n";
}
if (($ARGV[0]//'') eq '--produce') { shift @ARGV; my $rc=produce(@ARGV); close STDOUT or exit 1; exit $rc }
if (($ARGV[0]//'') eq '--parse-bench') { shift @ARGV; parse_bench(@ARGV); exit 0 }
if (($ARGV[0]//'') eq '--identity-cli') {
    shift @ARGV;
    my $script=shift @ARGV;
    # Only this private test launcher replaces native identity functions. Other
    # Perl calls use the actual interpreter and no production flag is added.
    if (!defined($script) || $script ne "$REPO/scripts/lib/bridge-stream.pl") {
        exec '/usr/bin/perl', (defined($script) ? ($script,@ARGV) : @ARGV);
        die "real Perl exec failed\n";
    }
    no warnings 'redefine';
    local *Loomy::BridgeStream::_machine=sub {{host=>'fixture-host',boot=>'fixture-boot',namespace=>'fixture-pid-namespace'}};
    local *Loomy::BridgeStream::_birth=sub { my ($p)=@_; return $p =~ /\A[1-9][0-9]*\z/ && kill(0,$p) ? "fixture:$p" : undef };
    my $cleanup=\&Loomy::BridgeStream::_cleanup;
    local *Loomy::BridgeStream::_cleanup=sub {
        die "synthetic cleanup failure\n" if ($ENV{LOOMY_FIXTURE_FAULT}//'') eq 'cleanup';
        return $cleanup->(@_);
    };
    local $SIG{PIPE}='IGNORE'; local $SIG{XFSZ}='IGNORE';
    my $rc=eval {Loomy::BridgeStream::_cli()};
    if ($@) { print STDERR "Synthetic execution stream failed safely.\n"; exit 1 }
    exit($rc//1);
}

my ($repo,$work)=@ARGV; die "usage: fixture REPO WORK\n" unless defined $work;
$repo=abs_path($repo)//die "missing repo\n"; die "wrong repo\n" unless $repo eq $REPO;
make_path($work,{mode=>0700}); my $count=0;
sub check { my ($ok,$label)=@_; die "FAIL $label\n" unless $ok; ++$count }
my $valid='{"type":"result","is_error":false,"result":"hello\\n\\u65e5\\ud83d\\ude80","usage":{"input_tokens":120,"cache_read_input_tokens":80,"output_tokens":40},"total_cost_usd":0.0123}';
my ($f,$out,$err)=parse_case($work,'unicode','claude',$valid);
check($f->{parse_ok} && !$f->{failed} && $out eq "hello\n\xe6\x97\xa5\xf0\x9f\x9a\x80",'Unicode escapes and exact no-newline result');
check($f->{tokens_in}==120 && $f->{tokens_cached}==80 && $f->{tokens_out}==40 && $f->{cost_usd}==0.0123,'usage and cost facts');
for my $case (
    ['empty',''],['wrong-type','{"type":"assistant","is_error":false,"result":"x"}'],
    ['missing-is-error','{"type":"result","result":"x"}'],['truncated','{"type":"result","is_error":false,"result":"\\u12'],
    ['duplicate','{"type":"result","is_error":false,"result":"x","result":"y"}'],
    ['fractional','{"type":"result","is_error":false,"result":"x","usage":{"input_tokens":1.5}}'],
    ['exponent','{"type":"result","is_error":false,"result":"x","usage":{"input_tokens":1e2}}'],
    ['string-token','{"type":"result","is_error":false,"result":"x","usage":{"input_tokens":"12"}}'],
    ['object-token','{"type":"result","is_error":false,"result":"x","usage":{"input_tokens":{}}}'],
    ['string-is-error','{"type":"result","is_error":"false","result":"x"}'],
    ['trailing-garbage','{"type":"result","is_error":false,"result":"x"} extra'],
    ['oversize-key','{"'.('k'x257).'":0}'], ['depth',('['x65).'0'.(']'x65)],
    ['surrogate','{"type":"result","is_error":false,"result":"\\ud800x"}'],
    ['invalid-utf8','{"type":"result","is_error":false,"result":"'."\xc0\xaf".'"}'],
) { my ($v)=parse_case($work,$case->[0],'claude',$case->[1]); check(!$v->{parse_ok} && $v->{failed},"refuse $case->[0]") }
($f,$out,$err)=parse_case($work,'stderr-refusal','claude','','',1,'workspace_member_credits_depleted');
check($f->{parse_ok} && $f->{failed} && $err eq 'workspace_member_credits_depleted','stderr-only failed CLI remains provider refusal');
($f)=parse_case($work,'missing-terminal','codex','{"type":"thread.started"}','x');
check(!$f->{parse_ok} && $f->{failed},'Codex requires terminal success event');
($f,$out)=parse_case($work,'codex-ok','codex',"{\"type\":\"error\",\"message\":\"nonfatal\"}\n{\"type\":\"turn.completed\",\"usage\":{\"input_tokens\":1000,\"cached_input_tokens\":400,\"output_tokens\":200}}\n","last\n\n");
check($f->{parse_ok} && !$f->{failed} && $out eq "last\n\n" && $f->{tokens_in}==1000,'Codex exact last file and nonfatal errors');
($f,$out,$err)=parse_case($work,'late-error','claude','{"type":"result","result":"'.('e'x200000).'","is_error":true}');
check($f->{failed} && length($out)==200000 && length($err)==65536,'late error window bounded independently of full result');
my $fanout=join(',',map {'"node'.$_.'":{"costBasis":"unknown"}'} 1..2000);
my $deep=('{"'.('p'x256).'":')x58;
($f)=parse_case($work,'deep-cost-fanout','claude','{"type":"result","is_error":false,"result":"x","metadata":'.$deep.'{'.$fanout.'}'.('}'x58).'}');
check($f->{parse_ok} && $f->{cost_unknown} && $f->{metadata_max_bytes}<=1048576,'deep cost fanout normalizes state instead of retaining long paths');
my $split="$work/split"; mkdir($split,0700) or die $!;
my $last=newfile($split,'last'); my $stderr=newfile($split,'stderr'); my $result=newfile($split,'result'); my $error=newfile($split,'error');
my $pid=open my $events,'-|'; die $! unless defined $pid;
if (!$pid) { for my $b (split //,$valid) { emit(\*STDOUT,$b); sleep 0.0002 } exit 0 }
$f=Loomy::BridgeStream::parse_handles('claude',$events,$last,$stderr,$result,$error,0); close($events) or die 'split producer failed';
check($f->{parse_ok} && contents($result) eq "hello\n\xe6\x97\xa5\xf0\x9f\x9a\x80",'chunk-split JSON and escapes');
($f,$out)=parse_case($work,'raw-unicode-nul','claude','{"type":"result","is_error":false,"result":"'."\xe6\x97\xa5\xf0\x9f\x9a\x80".'\\u0000"}');
check($f->{parse_ok} && $out eq "\xe6\x97\xa5\xf0\x9f\x9a\x80\0",'raw UTF-8 and escaped NUL preserve bytes');

# Native probes are deliberately localized only in this test process. Production has no bypass.
my $base="$work/private-base"; my $project="$work/project"; mkdir($base,0700) or die $!; mkdir($project,0700) or die $!;
{
    no warnings 'redefine';
    local *Loomy::BridgeStream::_machine=sub {{host=>'fixture-host',boot=>'fixture-boot',namespace=>'fixture-pid-namespace'}};
    local *Loomy::BridgeStream::_birth=sub { my ($p)=@_; return kill(0,$p) ? "linux:$p" : undef };
    local $ENV{TMPDIR}=$base;
    my $sponsor=$$; pipe(my $read,my $write) or die $!; my $maker=fork(); die $! unless defined $maker;
    if (!$maker) { close $read; open STDOUT,'>&',$write or exit 1; close $write; my $rc=eval {Loomy::BridgeStream::create($project,$sponsor)}; exit($@ ? 1 : $rc) }
    close $write; my $dir=<$read>; die 'create failed' unless defined $dir; chomp $dir; close($read); waitpid($maker,0);
    # The sponsor (this process) takes the lifetime lock exactly like the shell's FD 9.
    sysopen my $own,"$dir/lock",O_RDWR|O_NOFOLLOW or die $!; flock($own,LOCK_EX|LOCK_NB) or die 'claim failed';
    my $ctx=Loomy::BridgeStream::_metadata($dir,1);
    check((-d $dir) && ($ctx->{meta}{pid}==$sponsor),'lease metadata and lifetime lock');
    my $h=Loomy::BridgeStream::_open_member($ctx,'events',1); emit($h,'synthetic-canary'); Loomy::BridgeStream::_finish_member($ctx,'events',$h);
    $h=Loomy::BridgeStream::_open_member($ctx,'events',0); check(contents($h) eq 'synthetic-canary','checked owned writer and reader'); Loomy::BridgeStream::_finish_member($ctx,'events',$h);
    check(((stat("$dir/events"))[2]&07777)==0600,'private scratch file mode');
    Loomy::BridgeStream::_cleanup($ctx); close($own); close($ctx->{lock}); check(!-e $dir,'cleanup after workers reaped removes all scratch');
    local $ENV{TMPDIR}=$project; my $unsafe=eval {Loomy::BridgeStream::_base($project);1}; check(!$unsafe,'in-project inherited TMPDIR refuses without fallback');
}

# --- R2-T2c: provider failure envelopes, diagnostics filter, base policy, identity, disk-full, group proof ---
($f,$out,$err)=parse_case($work,'max-turns','claude',qq({"type":"result","subtype":"error_max_turns","is_error":true,"message":"max turns reached"}\n),'',1);
check($f->{parse_ok} && $f->{failed} && $f->{is_error} && $err eq 'error_max_turns: max turns reached','Claude error_max_turns envelope without result is a provider failure with subtype and message');
($f,$out,$err)=parse_case($work,'during-exec','claude',qq({"type":"result","subtype":"error_during_execution"}\n),'',1);
check($f->{parse_ok} && $f->{failed} && $err eq 'error_during_execution','error subtype alone (no is_error) is a provider failure');
($f)=parse_case($work,'still-garbage','claude','{"type":"result","subtype":"error_max_turns","is_error":tru',1);
check(!$f->{parse_ok} && $f->{failed},'a real parser failure stays distinct (parse_ok=0)');

{
    my $st={carry=>''};
    check(Loomy::BridgeStream::_clean_diag($st,"a\e]0;x\a\e[31mb\x9b\xc2\x9bc\td\r\n",1) eq "a]0;x[31mb?c\td\n",'C0, DEL and C1 controls stripped except tab and newline');
    $st={carry=>''}; my $o=Loomy::BridgeStream::_clean_diag($st,"x\xc2",0); $o.=Loomy::BridgeStream::_clean_diag($st,"\x9by\xe6\x97",0); $o.=Loomy::BridgeStream::_clean_diag($st,"\xa5z",1);
    check($o eq "xy\xe6\x97\xa5z",'C1 and multibyte sequences split across chunks are handled');
    check(Loomy::BridgeStream::_clean_diag({carry=>''},"\x1b[2J\x1b]52;c;QQ==\x07",1) !~ /[\x00-\x08\x0b-\x1f\x7f]/,'no raw escape survives');
}
{
    my $table="/dev/disk3s1s1 on / (apfs, sealed, local, read-only, journaled)\nserver:/share on /Users/x/nfs (nfs, nodev, nosuid, mounted by user)\n//u\@host/s on /Users/x/smb (smbfs, nodev, nosuid, mounted by user)\n";
    check(Loomy::BridgeStream::_mount_is_local('/private/var/folders/aa/T',$table),'local APFS base accepted');
    check(!Loomy::BridgeStream::_mount_is_local('/Users/x/nfs/tmp',$table) && !Loomy::BridgeStream::_mount_is_local('/Users/x/smb',$table),'NFS and SMB bases rejected');
    check(!Loomy::BridgeStream::_mount_is_local('/x',''),'no mount table entry is not local');
    check(Loomy::BridgeStream::_fstype_is_local('ext2/ext3') && Loomy::BridgeStream::_fstype_is_local('tmpfs') && !Loomy::BridgeStream::_fstype_is_local('nfs') && !Loomy::BridgeStream::_fstype_is_local('fuseblk'),'Linux filesystem allowlist');
    check(Loomy::BridgeStream::_acl_listing("drwx------+ 2 u s 64 Nov 10 .\n 0: user:x allow list\n") && !Loomy::BridgeStream::_acl_listing("drwx------@ 2 u s 64 Nov 10 .\n"),'ACL listing detected');
    if ($^O eq 'darwin') {
        my $acl="$work/acl-base"; mkdir($acl,0700) or die $!;
        check(!Loomy::BridgeStream::_has_acl($acl),'plain directory has no ACL');
        system('/bin/chmod','+a','everyone deny delete',$acl)==0 or die 'chmod +a failed';
        check(Loomy::BridgeStream::_has_acl($acl),'macOS ACL on the base is detected');
        local $ENV{TMPDIR}=$acl; my $ok=eval {Loomy::BridgeStream::_base($project);1}; check(!$ok,'ACL-bearing TMPDIR refuses without fallback');
        system('/bin/chmod','-N',$acl);
    }
}
sub make_lease {
    my ($lproject,$lbase)=@_; local $ENV{TMPDIR}=$lbase; my $sponsor=$$; pipe(my $read,my $write) or die $!; my $maker=fork(); die $! unless defined $maker;
    if (!$maker) { close $read; open STDOUT,'>&',$write or exit 1; close $write; my $rc=eval {Loomy::BridgeStream::create($lproject,$sponsor)}; exit($@ ? 1 : $rc) }
    close $write; my $d=<$read>; die 'create failed' unless defined $d; chomp $d; close($read); waitpid($maker,0);
    sysopen my $own,"$d/lock",O_RDWR|O_NOFOLLOW or die $!; flock($own,LOCK_EX|LOCK_NB) or die 'claim failed';
    return ($d,$own);
}
# Identity must survive hostname, time zone and clock changes made while a delegation runs.
{
    my $rbase="$work/real-base"; my $rproject="$work/real-project"; mkdir($rbase,0700) or die $!; mkdir($rproject,0700) or die $!;
    my ($dir,$own)=make_lease($rproject,$rbase);
    my $ctx=Loomy::BridgeStream::_metadata($dir,1);
    check($ctx->{meta}{pid}==$$,'real lease identity (no localized probes)');
    if ($^O eq 'darwin') {
        check($ctx->{meta}{boot} =~ /\A[0-9a-f-]{36}\z/ && $ctx->{meta}{host} =~ /\Adarwin:[0-9a-f-]{36}\z/,'Darwin identity is the boot-session UUID and kernel host UUID');
        no warnings qw(redefine once);
        local *Loomy::BridgeStream::uname=sub { return ('Darwin','renamed-after-network-change','','','') };
        local $ENV{TZ}='Pacific/Kiritimati';
        my $again=eval {Loomy::BridgeStream::_metadata($dir,1)};
        check($again && $again->{meta}{host} eq $ctx->{meta}{host},'hostname and time-zone change mid-delegation keep the lease valid');
        open my $src,'<',"$REPO/scripts/lib/bridge-stream.pl" or die $!; my $text=do {local $/; <$src>};
        check($text !~ /kern\.boottime/,'no wall-clock derived boot time (clock step cannot invalidate the lease)');
    }
    my ($b1,$b2); { local $ENV{TZ}='Asia/Tokyo'; $b1=Loomy::BridgeStream::_birth($$) } { local $ENV{TZ}='America/Los_Angeles'; $b2=Loomy::BridgeStream::_birth($$) }
    check(defined($b1) && $b1 eq $b2,'process birth is independent of the time zone');
    Loomy::BridgeStream::_cleanup($ctx); close($own); close($ctx->{lock}); check(!-e $dir,'real lease cleaned');
}
# Quiescence is a fixed-size in-place record; provider group proof; residue recovery; disk-full run.
{
    no warnings 'redefine';
    local *Loomy::BridgeStream::_machine=sub {{host=>'fixture-host',boot=>'fixture-boot',namespace=>'fixture-pid-namespace'}};
    local *Loomy::BridgeStream::_birth=sub { my ($p)=@_; return defined($p) && $p =~ /\A[1-9][0-9]*\z/ && kill(0,$p) ? "linux:$p" : undef };
    my $qbase="$work/q-base"; my $qproject="$work/q-project"; mkdir($qbase,0700) or die $!; mkdir($qproject,0700) or die $!;
    my ($dir,$own)=make_lease($qproject,$qbase); my $ctx=Loomy::BridgeStream::_metadata($dir,1);
    Loomy::BridgeStream::_set_quiescent($ctx,0); my $size0=(stat("$dir/quiescent"))[7];
    Loomy::BridgeStream::_set_quiescent($ctx,1); check($size0==(stat("$dir/quiescent"))[7] && Loomy::BridgeStream::_quiescent($ctx),'quiescence marker is rewritten in place at a fixed size');
    # A leader that exited is proven gone; a live group is not.
    my $gone=fork(); die unless defined $gone; if (!$gone) { POSIX::setpgid(0,0); POSIX::_exit(0) } waitpid($gone,0);
    check(Loomy::BridgeStream::_provider_gone({pid=>$gone,pgid=>$gone,birth=>"linux:$gone"}),'exited provider group proven gone (ESRCH)');
    my $live=fork(); die unless defined $live; if (!$live) { POSIX::setpgid(0,0); sleep 30; POSIX::_exit(0) } POSIX::setpgid($live,$live); sleep 0.1;
    check(!Loomy::BridgeStream::_provider_gone({pid=>$live,pgid=>$live,birth=>"linux:$live"}),'live provider group is not gone');
    check(Loomy::BridgeStream::_provider_gone({pid=>$live,pgid=>$live,birth=>"linux:0"}),'leader with a different birth means the group id was reused (original gone)');
    kill('KILL',-$live); waitpid($live,0);
    Loomy::BridgeStream::_set_quiescent($ctx,0);
    my $h=Loomy::BridgeStream::_open_member($ctx,'provider',1); emit($h,$JSON->encode({version=>1,pid=>$live,pgid=>$live,watchdog=>$live,birth=>"linux:$live"})); Loomy::BridgeStream::_finish_member($ctx,'provider',$h);
    check(Loomy::BridgeStream::_prove_quiescent($ctx,0) && Loomy::BridgeStream::_quiescent($ctx),'cleanup proves the dead group before marking quiescent');
    Loomy::BridgeStream::_cleanup($ctx); close($own); close($ctx->{lock}); check(!-e $dir,'proven lease removed');

    # Half-created or half-deleted leftovers are recovered only when no one holds the lock.
    my $rb="$work/residue-base"; mkdir($rb,0700) or die $!; my $leaf='execution-'.('a'x32);
    mkdir("$rb/$leaf",0700) or die $!; sysopen my $lk,"$rb/$leaf/lock",O_RDWR|O_CREAT|O_EXCL|O_NOFOLLOW,0600 or die $!;
    flock($lk,LOCK_EX|LOCK_NB) or die; check(!Loomy::BridgeStream::_residue($rb,$leaf) && -d "$rb/$leaf",'residue with a held lock is never removed (live creator)');
    close($lk); check(Loomy::BridgeStream::_residue($rb,$leaf) && !-e "$rb/$leaf",'lock-only residue of a dead owner is removed');
    mkdir("$rb/$leaf",0700) or die $!; check(!Loomy::BridgeStream::_residue($rb,$leaf) && -d "$rb/$leaf",'a fresh empty directory (creation window) is left alone');
    sysopen my $x,"$rb/$leaf/unknown",O_RDWR|O_CREAT|O_EXCL,0600 or die $!; close $x; check(!Loomy::BridgeStream::_residue($rb,$leaf),'unknown members are never removed');

    # Simulated full disk: provider writes fail until space is freed; the lease must stay reapable.
    for my $mode (qw(freed full)) {
        my $ebase="$work/e-base-$mode"; my $eproject="$work/e-project-$mode"; mkdir($ebase,0700) or die $!; mkdir($eproject,0700) or die $!;
        my ($edir,$eown)=make_lease($eproject,$ebase); my $ectx=Loomy::BridgeStream::_metadata($edir,1);
        my $armed=0; my $orig_write=\&Loomy::BridgeStream::_write; my $orig_open=\&Loomy::BridgeStream::_open_member; my $orig_finish=\&Loomy::BridgeStream::_finish_member;
        local *Loomy::BridgeStream::_write=sub {
            my ($fh,$bytes)=@_;
            if ($armed && fileno($fh)>2) { my $pos=sysseek($fh,0,1)+0; die "execution stream write failed\n" if $pos+length($bytes)>(stat($fh))[7] }
            return $orig_write->(@_);
        };
        local *Loomy::BridgeStream::_open_member=sub { my ($c,$n,$w,$k)=@_; $armed=0 if $mode eq 'freed' && $w && !$k && ($n eq 'events' || $n eq 'stderr') && $armed; return $orig_open->(@_) };
        local *Loomy::BridgeStream::_finish_member=sub { my ($c,$n,$fh)=@_; my @r=$orig_finish->(@_); $armed=1 if $n eq 'provider'; return @r };
        my $argv="$work/e-args-$mode"; open my $af,'>',$argv or die $!; print $af join("\0",$^X,'-e','print "x" x 70000; sleep 3'),"\0"; close $af;
        open(my $saved,'<&',\*STDIN) or die $!; open(STDIN,'<',$argv) or die $!;
        my $rc=Loomy::BridgeStream::run('text',$ectx); open(STDIN,'<&',$saved) or die $!;
        check($rc==1 && Loomy::BridgeStream::_quiescent($ectx),"disk-full ($mode): run reports failure and still records quiescence");
        check((stat("$edir/events"))[7]==0,"disk-full ($mode): raw output truncated first");
        if ($mode eq 'freed') { my $raw=''; open my $rs,'<',"$edir/run-status" or die; $raw=do {local $/; <$rs>}; check(($JSON->decode($raw)->{reason}//'') eq 'storage',"disk-full ($mode): status written after space was freed") }
        $armed=0; Loomy::BridgeStream::_cleanup($ectx); close($eown); close($ectx->{lock}); check(!-e $edir,"disk-full ($mode): scratch reapable and removed");
    }
}
print "PASS $count bridge-stream parser and localized lifecycle checks\n";
