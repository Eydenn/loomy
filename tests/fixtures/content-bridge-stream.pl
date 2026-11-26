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
use Time::HiRes qw(sleep clock_gettime CLOCK_PROCESS_CPUTIME_ID);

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
        # Scratch-free availability probes request only the stream, with no -o file.
        if (length($outfile)) {
            sysopen my $last,$outfile,O_WRONLY|O_CREAT|O_TRUNC|O_NOFOLLOW,0600 or die "producer output open failed\n";
            repeat_bytes($last,$size,0); close($last) or die "producer output close failed\n";
        }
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
if (($ARGV[0]//'') eq '--transport-without-owner') {
    # Fresh interpreter: there are no stale PerlIO objects for these closed FDs.
    POSIX::close($_) for 3..255;
    my ($answer,$diagnostics)=('','');
    my $status=eval { Loomy::BridgeStream::_transport([$^X,'-e','print "OK"'],
        sub { $answer.=$_[0] },sub { $diagnostics.=$_[0] },undef,3) };
    exit 2 if $@;
    emit(\*STDOUT,$JSON->encode({status=>$status,answer=>$answer,diagnostics=>$diagnostics}));
    close(STDOUT) or exit 2; exit 0;
}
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
    local *Loomy::BridgeStream::_birth=sub { my ($p)=@_; return $p =~ /\A[1-9][0-9]*\z/ && kill(0,$p) ? "linux:$p" : undef };
    local *Loomy::BridgeStream::_account_home=sub { $ENV{HOME}//die "missing synthetic home\n" };
    my $cleanup=\&Loomy::BridgeStream::_cleanup;
    local *Loomy::BridgeStream::_cleanup=sub {
        die "synthetic cleanup failure\n" if ($ENV{LOOMY_FIXTURE_FAULT}//'') eq 'cleanup';
        return $cleanup->(@_);
    };
    if (($ARGV[0]//'') eq 'run' && length($ENV{LOOMY_FIXTURE_HELPER_PID}//'')) {
        sysopen my $pid_file,$ENV{LOOMY_FIXTURE_HELPER_PID},O_WRONLY|O_CREAT|O_EXCL|O_NOFOLLOW,0600
            or die "synthetic helper PID open failed\n";
        emit($pid_file,"$$\n"); close($pid_file) or die "synthetic helper PID close failed\n";
    }
    local $SIG{PIPE}='IGNORE'; local $SIG{XFSZ}='IGNORE';
    my $rc=eval {Loomy::BridgeStream::_cli()};
    if ($@) { print STDERR "Synthetic execution stream failed safely.\n"; exit 1 }
    exit($rc//1);
}

my ($repo,$work)=@ARGV; die "usage: fixture REPO WORK\n" unless defined $work;
$repo=abs_path($repo)//die "missing repo\n"; die "wrong repo\n" unless $repo eq $REPO;
make_path($work,{mode=>0700}); my $count=0;
my $synthetic_home="$work/synthetic-home"; mkdir($synthetic_home,0700) or die $!;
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
    local *Loomy::BridgeStream::_account_home=sub { $synthetic_home };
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
    my ($lproject,$lbase)=@_; local $ENV{TMPDIR}=$lbase; delete $ENV{TMPDIR} unless defined $lbase; my $sponsor=$$; pipe(my $read,my $write) or die $!; my $maker=fork(); die $! unless defined $maker;
    if (!$maker) { close $read; open STDOUT,'>&',$write or exit 1; close $write; my $rc=eval {Loomy::BridgeStream::create($lproject,$sponsor)}; exit($@ ? 1 : $rc) }
    close $write; my $d=<$read>; die 'create failed' unless defined $d; chomp $d; close($read); waitpid($maker,0);
    sysopen my $own,"$d/lock",O_RDWR|O_NOFOLLOW or die $!; flock($own,LOCK_EX|LOCK_NB) or die 'claim failed';
    return ($d,$own);
}
# --- R2-INT: base selection when TMPDIR is unset or names the shared system temp root ---
{
    no warnings qw(redefine once);
    local *Loomy::BridgeStream::_machine=sub {{host=>'fixture-host',boot=>'fixture-boot',namespace=>'fixture-pid-namespace'}};
    local *Loomy::BridgeStream::_birth=sub { my ($p)=@_; return kill(0,$p) ? "linux:$p" : undef };
    local *Loomy::BridgeStream::_account_home=sub { $synthetic_home };
    my $bproject="$work/base-project"; mkdir($bproject,0700) or die $!;
    my $refused=sub { my @a=@_; my $ok=eval {Loomy::BridgeStream::_base(@a);1}; return !$ok && $@ eq "unsafe execution scratch\n" };
    my $chosen=sub { my @r=Loomy::BridgeStream::_base(@_); close($r[1]); return $r[0] };
    # Synthetic stand-in for the Linux /tmp: the seam keeps the suite out of the real /tmp/loomy-<uid>.
    my $stmp="$work/system-tmp"; mkdir($stmp,0700) or die $!;
    my $runtime="$work/xdg-runtime"; mkdir($runtime,0700) or die $!;
    {
        delete local $ENV{TMPDIR};
        local $ENV{XDG_RUNTIME_DIR}=$runtime;
        check($chosen->($bproject,$stmp,'linux') eq abs_path($runtime) && !-e "$stmp/loomy-$<",'Linux, TMPDIR unset: a private XDG_RUNTIME_DIR is the base');
        chmod(0755,$runtime) or die $!;
        check($chosen->($bproject,$stmp,'linux') eq abs_path("$stmp/loomy-$<"),'Linux: a non-private XDG_RUNTIME_DIR is skipped for the per-user /tmp child');
        chmod(0700,$runtime) or die $!;
        my @s=lstat("$stmp/loomy-$<");
        check(@s && S_ISDIR($s[2]) && $s[4]==$< && ($s[2]&07777)==0700,'per-user /tmp child is created 0700 and owned');
        local $ENV{XDG_RUNTIME_DIR}='relative/runtime';
        check($chosen->($bproject,$stmp,'linux') eq abs_path("$stmp/loomy-$<"),'Linux: a relative XDG_RUNTIME_DIR is ignored');
        delete local $ENV{XDG_RUNTIME_DIR};
        check($chosen->($bproject,$stmp,'linux') eq abs_path("$stmp/loomy-$<"),'Linux, XDG_RUNTIME_DIR absent: the verified per-user /tmp child is the base');
        # Fresh lease per delegation under the default base, never reused, removed by cleanup.
        my $orig=\&Loomy::BridgeStream::_base;
        local *Loomy::BridgeStream::_base=sub { $orig->($_[0],$stmp,'linux') };
        my ($d1,$o1)=make_lease($bproject,undef); my ($d2,$o2)=make_lease($bproject,undef);
        my @l=lstat($d1);
        check(index($d1,abs_path("$stmp/loomy-$<").'/execution-')==0 && $d1 ne $d2 && S_ISDIR($l[2]) && $l[4]==$< && ($l[2]&07777)==0700,
            'TMPDIR unset: each delegation gets its own fresh 0700 lease under the per-user child');
        for ([$d1,$o1],[$d2,$o2]) { my $c=Loomy::BridgeStream::_metadata($_->[0],1); Loomy::BridgeStream::_cleanup($c); close($_->[1]); close($c->{lock}) }
        check(!-e $d1 && !-e $d2,'TMPDIR unset: leases under the default base are cleaned');
        *Loomy::BridgeStream::_base=$orig;
        # A replaced per-user child is never followed or repaired.
        rename("$stmp/loomy-$<","$stmp/moved") or die $!;
        symlink("$stmp/moved","$stmp/loomy-$<") or die $!;
        check($refused->($bproject,$stmp,'linux'),'a symlinked per-user /tmp child refuses');
        unlink("$stmp/loomy-$<") or die $!; mkdir("$stmp/loomy-$<",0700) or die $!; chmod(0755,"$stmp/loomy-$<") or die $!;
        check($refused->($bproject,$stmp,'linux'),'a non-private per-user /tmp child refuses');
        chmod(0700,"$stmp/loomy-$<") or die $!;
        # Native default for this OS (macOS: per-user DARWIN_USER_TEMP_DIR; Linux: XDG runtime or /tmp/loomy-<uid>).
        # Hermetic: a private XDG_RUNTIME_DIR makes the Linux default the runtime dir, so the real /tmp/loomy-<uid> is never created.
        local $ENV{XDG_RUNTIME_DIR}=$runtime;
        my $native=eval { $chosen->($bproject) };
        check(defined($native),"native default base accepted with TMPDIR unset ($^O)");
        if (defined $native) {
            for my $shared ('/tmp','/tmp/','//tmp',($^O eq 'darwin' ? '/private/tmp' : ())) {
                local $ENV{TMPDIR}=$shared;
                check(($chosen->($bproject)//'') eq $native,"TMPDIR=$shared (shared sticky system temp) selects the same private default");
            }
        }
    }
    # A set TMPDIR that is private stays the base; any other unsafe value still refuses without fallback.
    my $private="$work/tmpdir-private"; mkdir($private,0700) or die $!;
    { local $ENV{TMPDIR}=$private; check($chosen->($bproject) eq abs_path($private),'TMPDIR set and private is the base'); }
    for my $mode (0777,01777,0770,0750,0711) {
        my $u="$work/tmpdir-".sprintf('%o',$mode); mkdir($u,0700) or die $!; chmod($mode,$u) or die $!;
        local $ENV{TMPDIR}=$u;
        check($refused->($bproject) && $refused->($bproject,$stmp,'linux'),sprintf('TMPDIR set and %04o refuses (no fallback)',$mode));
    }
    { local $ENV{TMPDIR}=''; check($refused->($bproject),'empty TMPDIR refuses'); }
    { local $ENV{TMPDIR}="$work/missing"; check($refused->($bproject),'missing TMPDIR refuses'); }
    symlink($private,"$work/tmpdir-link") or die $!;
    { local $ENV{TMPDIR}="$work/tmpdir-link"; check($refused->($bproject),'symlinked TMPDIR refuses'); }
    # machine-id(5): empty or "uninitialized" means no identity yet (container images), not a malformed one.
    for my $case (['',undef],["uninitialized\n",undef],['uninitialized',undef],[('a'x32)."\n",('a'x32)."\n"],["garbage\n","garbage\n"]) {
        my $f="$work/machine-id"; unlink($f); open my $h,'>',$f or die $!; print {$h} $case->[0]; close($h) or die $!;
        my $got=Loomy::BridgeStream::_machine_id_file($f);
        check((defined($got) ? $got : '<undef>') eq (defined($case->[1]) ? $case->[1] : '<undef>'),
            'machine-id file '.($case->[0] eq '' ? 'empty' : $case->[0] =~ s/\n/\\n/r).' read as '.(defined($case->[1]) ? 'an identity' : 'unavailable'));
    }
    check(Loomy::BridgeStream::_linux_host('fixture-host',undef,'b'x32) eq 'linux:'.('b'x32),'an unavailable /etc/machine-id falls back to the D-Bus machine-id');
}
# Identity must survive hostname, time zone and clock changes made while a delegation runs.
my $native_identity=eval { Loomy::BridgeStream::_machine(); die "missing native process birth\n" unless defined(Loomy::BridgeStream::_birth($$)); 1 };
if (!$native_identity) {
    print "# NOT VERIFIED: native machine and process identity probes are unavailable in this venue; localized regressions still run.\n";
} else {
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
# --- R2-T2d: inherited TMPDIR must stay outside every recognized sync root ---
{
    no warnings 'redefine';
    local $^O='darwin';
    my $home="$work/sync-home"; my $sync_project="$work/sync-project";
    mkdir($home,0700) && mkdir($sync_project,0700) or die $!;
    my $account_home=$home; my $icloud_marker='';
    local *Loomy::BridgeStream::_account_home=sub { $account_home };
    local *Loomy::BridgeStream::_local_filesystem=sub { 1 };
    local *Loomy::BridgeStream::_has_acl=sub { 0 };
    local *Loomy::BridgeStream::_command=sub {
        my ($limit,@args)=@_;
        die "unexpected synthetic sync-policy command\n" unless $args[0] eq '/usr/bin/xattr';
        return (0,$args[-1] eq $icloud_marker ? "user.unrelated\nCom.Apple.iCloud\n" : "user.unrelated\n");
    };
    my $base_allowed=sub {
        my ($candidate)=@_; local $ENV{TMPDIR}=$candidate; my @answer;
        my $ok=eval { @answer=Loomy::BridgeStream::_base($sync_project); 1 };
        close($answer[1]) or die $! if $ok;
        return $ok ? 1 : 0;
    };
    for my $root ('Library/Mobile Documents','Library/CloudStorage','Nextcloud','Sync','Box','pCloudDrive','Dropbox',
            'OneDrive','OneDrive - Personal','OneDriveCompany','Google Drive','Google Drive - Workspace','Google DriveTeam') {
        my $candidate="$home/$root/runtime"; make_path($candidate,{mode=>0700});
        check(!$base_allowed->($candidate),"inherited TMPDIR under $root refuses without fallback");
    }
    for my $root ('Local Runtime','Nextcloudish','Syncing','Boxed','Dropboxish') {
        my $candidate="$home/$root/runtime"; make_path($candidate,{mode=>0700});
        check($base_allowed->($candidate),"ordinary private $root directory stays eligible");
    }
    check(Loomy::BridgeStream::_icloud_xattr_listing("user.unrelated\ncom.apple.icloud\n")
        && Loomy::BridgeStream::_icloud_xattr_listing("user.unrelated\nCOM.APPLE.CLOUDDOCS\n")
        && !Loomy::BridgeStream::_icloud_xattr_listing("user.unrelated\nuser.com.apple.icloud\n"),
        'iCloud xattr names are matched case-insensitively on any complete listing line');
    for my $root ('Desktop','Documents') {
        my $candidate="$home/$root/runtime"; make_path($candidate,{mode=>0700});
        $icloud_marker=''; check($base_allowed->($candidate),"unmarked local $root is eligible");
        $icloud_marker="$home/$root";
        check(Loomy::BridgeStream::_icloud_directory($icloud_marker),"$root iCloud xattr is detected by the native probe adapter");
        check(!$base_allowed->($candidate),"inherited TMPDIR in iCloud $root refuses without fallback");
    }
    $icloud_marker='';
    my $linked="$work/linked-sync-home"; mkdir($linked,0700) or die $!;
    for my $root ('Desktop','Documents') {
        my $target="$linked/Library/Mobile Documents/com~apple~CloudDocs/$root";
        make_path("$target/runtime",{mode=>0700});
        my $link=$root eq 'Desktop' ? $target : "Library/Mobile Documents/com~apple~CloudDocs/$root";
        symlink($link,"$linked/$root") or die $!;
        check(Loomy::BridgeStream::_icloud_directory("$linked/$root"),"$root Mobile Documents symlink target is detected");
        $account_home=$linked;
        check(!$base_allowed->("$linked/$root/runtime") && !$base_allowed->("$target/runtime"),
            "inherited TMPDIR through $root symlink or its canonical iCloud target refuses");
    }
    check(Loomy::BridgeStream::_sync_path_blocked('/synthetic/icloud/runtime',$home,
        sub { $_[0] eq "$home/Desktop" ? '/synthetic/icloud' : undef },sub { () },sub { $_[0] eq "$home/Desktop" }),
        'iCloud policy rejects the canonical Desktop target even outside the usual named roots');
}
# The full Linux identity branch runs on any venue using localized native probes.
{
    no warnings 'redefine';
    local $^O='linux';
    local *Loomy::BridgeStream::_birth=sub { my ($p)=@_; return defined($p) && $p =~ /\A[1-9][0-9]*\z/ && kill(0,$p) ? "linux:$p" : undef };
    local *Loomy::BridgeStream::_account_home=sub { $synthetic_home };
    local *Loomy::BridgeStream::_local_filesystem=sub { 1 };
    local *Loomy::BridgeStream::_has_acl=sub { 0 };
    local *Loomy::BridgeStream::_icloud_directory=sub { 0 };
    for my $source ('etc','dbus') {
        my $nodename='fixture-before-network-change';
        my $machine_id=$source eq 'etc' ? '0123456789ABCDEF0123456789ABCDEF' : 'FEDCBA9876543210FEDCBA9876543210';
        my $boot='11111111-2222-3333-4444-555555555555'; my @probes;
        local *Loomy::BridgeStream::uname=sub { ('Linux',$nodename,'','','') };
        local *Loomy::BridgeStream::_machine_id_file=sub {
            my ($path)=@_; push @probes,$path;
            return $source eq 'etc' ? "$machine_id\n" : undef if $path eq '/etc/machine-id';
            return $machine_id if $path eq '/var/lib/dbus/machine-id';
            die "unexpected synthetic machine-id path\n";
        };
        local *Loomy::BridgeStream::_bounded_file=sub {
            die "unexpected synthetic boot-id path\n" unless $_[0] eq '/proc/sys/kernel/random/boot_id' && $_[1]==256;
            return "$boot\n";
        };
        local *Loomy::BridgeStream::_pid_namespace=sub { 'pid:[424242]' };
        my $before=Loomy::BridgeStream::_machine();
        check($before->{host} eq 'linux:'.lc($machine_id) && $before->{boot} eq $boot && $before->{namespace} eq 'pid:[424242]',
            "Linux $source machine-id, boot_id and PID namespace form the native identity");
        check(join(',',@probes) eq ($source eq 'etc' ? '/etc/machine-id' : '/etc/machine-id,/var/lib/dbus/machine-id'),
            "Linux $source identity uses the expected machine-id path sequence");
        my $lbase="$work/linux-$source-base"; my $lproject="$work/linux-$source-project";
        mkdir($lbase,0700) && mkdir($lproject,0700) or die $!;
        my ($dir,$own)=make_lease($lproject,$lbase); my $ctx=Loomy::BridgeStream::_metadata($dir,1);
        $nodename='fixture-after-network-change';
        my $after=Loomy::BridgeStream::_machine();
        my $again=eval { Loomy::BridgeStream::_metadata($dir,1) };
        check($JSON->encode($before) eq $JSON->encode($after) && $again && $again->{meta}{host} eq $before->{host},
            "Linux $source machine-id lease survives a hostname change");
        $boot='aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee';
        my $wrong_boot=eval { Loomy::BridgeStream::_metadata($dir,1); 1 };
        check(!$wrong_boot,"Linux $source machine-id does not hide a changed boot_id");
        $boot='11111111-2222-3333-4444-555555555555';
        Loomy::BridgeStream::_cleanup($ctx); close($own); close($ctx->{lock}); close($again->{lock}) if $again;
        check(!-e $dir,"Linux $source synthetic identity lease cleaned");
    }
    check(Loomy::BridgeStream::_linux_host('fixture-host',undef,undef) eq 'linux:no-machine-id' && Loomy::BridgeStream::_linux_host('other-host',undef,undef) eq 'linux:no-machine-id','without any machine-id the Linux host is a constant: a hostname change does not alter the identity');
    for my $bad ('','invalid-id',('a'x32)."\n\n",('a'x31)) {
        my $ok=eval { Loomy::BridgeStream::_linux_host('fixture-host',$bad,'b'x32); 1 };
        check(!$ok,'a present malformed primary machine-id refuses instead of using another identity');
    }
}
# --- R2-T2d: bounded diagnostic filtering and linear invalid-byte handling ---
{
    for my $encoded ("\xc3\xa9","\xe6\x97\xa5","\xf0\x9f\x9a\x80") {
        for my $split (1..length($encoded)-1) {
            my $state={carry=>''};
            my $head=substr($encoded,0,$split);
            my $out=Loomy::BridgeStream::_clean_diag($state,"a$head",0);
            check($out eq 'a' && $state->{carry} eq $head,'incomplete UTF-8 prefix is carried without replacement');
            $out.=Loomy::BridgeStream::_clean_diag($state,substr($encoded,$split)."b\0\t\r\n\x7f\xc2\x9b",1);
            check($out eq "a${encoded}b\t\n" && $state->{carry} eq '','completed UTF-8 is preserved and terminal controls are removed');
        }
    }
    my $state={carry=>''};
    my $invalid=Loomy::BridgeStream::_clean_diag($state,"\xff\xc0\xaf\xed\xa0\x80\xf4\x90\x80\x80",1);
    check($invalid eq '?'x10 && $state->{carry} eq '','each invalid UTF-8 byte has one printable replacement');
    $state={carry=>''};
    my $tail=Loomy::BridgeStream::_clean_diag($state,"\xe6\x97",0);
    $tail.=Loomy::BridgeStream::_clean_diag($state,'',1);
    check($tail eq '??' && $state->{carry} eq '','final truncated UTF-8 is flushed without losing bytes');

    my $relay="$work/diagnostic-relay"; mkdir($relay,0700) or die $!;
    my $input=newfile($relay,'input',"\xff"x(3*$Loomy::BridgeStream::ERROR_LIMIT));
    my $output=newfile($relay,'output');
    Loomy::BridgeStream::_sanitize_stream($input,$output);
    check(contents($output) eq '?'x$Loomy::BridgeStream::ERROR_LIMIT,'diagnostic relay has a default 64 KiB raw-input and printable-output bound');
    check(sysseek($input,0,1)==$Loomy::BridgeStream::ERROR_LIMIT,'diagnostic relay stops reading at its byte limit');
    seek($input,0,0) or die $!; truncate($output,0) && seek($output,0,0) or die $!;
    Loomy::BridgeStream::_sanitize_stream($input,$output,31);
    check(contents($output) eq '?'x31 && sysseek($input,0,1)==31,'explicit diagnostic relay bound applies before reading or filtering');
    seek($input,0,0) or die $!; truncate($output,0) && seek($output,0,0) or die $!;
    Loomy::BridgeStream::_sanitize_stream($input,$output,0);
    check(contents($output) eq '' && sysseek($input,0,1)==0,'zero diagnostic relay bound does not read the provider stream');

    # Process CPU time avoids scheduler pauses. Cumulative batches keep the
    # smaller baseline measurable; medians tolerate one noisy sample.
    my $small="\xff"x65536; my $large="\xff"x1048576;
    my $measure=sub {
        my ($bytes,$repetitions)=@_; my $last='';
        my $start=clock_gettime(CLOCK_PROCESS_CPUTIME_ID);
        for (1..$repetitions) { $last=Loomy::BridgeStream::_clean_diag({carry=>''},$bytes,1) }
        my $seconds=(clock_gettime(CLOCK_PROCESS_CPUTIME_ID)-$start)/$repetitions;
        check($last eq '?'x length($bytes),'timed invalid-byte filtering preserves every replacement');
        return $seconds;
    };
    local $SIG{ALRM}=sub { die "FAIL invalid-byte diagnostic filtering exceeded the 20-second safety deadline\n" };
    alarm 20;
    my $warm=$measure->($small,1);
    my $repetitions=int(0.12/($warm || 0.000001))+1;
    $repetitions=128 if $repetitions>128; $repetitions=2 if $repetitions<2;
    my $large_repetitions=int($repetitions/16)+1;
    my (@short,@long);
    for (1..3) { push @short,$measure->($small,$repetitions); push @long,$measure->($large,$large_repetitions) }
    alarm 0;
    @short=sort {$a<=>$b} @short; @long=sort {$a<=>$b} @long;
    my $growth=$long[1]/($short[1] || 0.000001);
    printf "# Invalid UTF-8 diagnostic CPU: 64 KiB %.6fs; 1 MiB %.6fs; growth %.2fx (16x input).\n",$short[1],$long[1],$growth;
    check($growth<64,'invalid-byte diagnostic filtering scales below quadratic growth');
    check($long[1]<5,'one MiB of invalid diagnostics has a bounded CPU cost');
}
# With no owner lock on FD 9, the launch gate itself can receive that descriptor.
{
    open my $report,'-|',$^X,abs_path(__FILE__),'--transport-without-owner' or die $!;
    my $wire=do { local $/; <$report> }; my $closed=close($report);
    my $facts=eval { $JSON->decode($wire) };
    check($closed && $facts && $facts->{status}{transport_ok} && $facts->{status}{quiescent}
        && $facts->{status}{provider_status}==0 && $facts->{answer} eq 'OK' && $facts->{diagnostics} eq '',
        'scratch-free transport with FD 9 initially absent preserves its allocated launch gate');
}
# Quiescence is a fixed-size in-place record; provider group proof; residue recovery; disk-full run.
{
    no warnings qw(redefine once);
    local *Loomy::BridgeStream::_machine=sub {{host=>'fixture-host',boot=>'fixture-boot',namespace=>'fixture-pid-namespace'}};
    local *Loomy::BridgeStream::_birth=sub { my ($p)=@_; return defined($p) && $p =~ /\A[1-9][0-9]*\z/ && kill(0,$p) ? "linux:$p" : undef };
    local *Loomy::BridgeStream::_account_home=sub { $synthetic_home };
    my $qbase="$work/q-base"; my $qproject="$work/q-project"; mkdir($qbase,0700) or die $!; mkdir($qproject,0700) or die $!;
    my ($dir,$own)=make_lease($qproject,$qbase); my $ctx=Loomy::BridgeStream::_metadata($dir,1);
    Loomy::BridgeStream::_set_quiescent($ctx,0); my $size0=(stat("$dir/quiescent"))[7];
    Loomy::BridgeStream::_set_quiescent($ctx,1); check($size0==(stat("$dir/quiescent"))[7] && Loomy::BridgeStream::_quiescent($ctx),'quiescence marker is rewritten in place at a fixed size');
    Loomy::BridgeStream::_set_quiescent($ctx,0);
    check(!Loomy::BridgeStream::_provider_gone(undef),'an absent provider record never proves workers gone');
    check(!Loomy::BridgeStream::_prove_quiescent($ctx,0) && !Loomy::BridgeStream::_quiescent($ctx),
        'RUNNING with an empty provider record remains unprovable');
    check(!Loomy::BridgeStream::_stale_quiescent($ctx),'stale cleanup cannot infer quiescence from an empty provider record');
    Loomy::BridgeStream::_provider_starting($ctx);
    my $starting=Loomy::BridgeStream::_provider_record($ctx);
    check(($starting->{state}//'') eq 'starting' && !Loomy::BridgeStream::_provider_gone($starting),'a starting provider record never proves workers gone');
    check(!Loomy::BridgeStream::_prove_quiescent($ctx,0) && !Loomy::BridgeStream::_quiescent($ctx),
        'RUNNING with a starting provider record remains unprovable');
    check(!Loomy::BridgeStream::_stale_quiescent($ctx),'stale cleanup preserves a starting provider record');

    # Test-only synchronization stops a real helper at each launch boundary.
    # The provider may create a canary only after exec; it must remain gated
    # if the helper dies before the watchdog and running record are complete.
    for my $phase ('after-fork','after-watchdog','empty-record') {
        my $kbase="$work/kill-$phase-base"; my $kproject="$work/kill-$phase-project";
        mkdir($kbase,0700) && mkdir($kproject,0700) or die $!;
        my ($kdir,$kown)=make_lease($kproject,$kbase); my $kctx=Loomy::BridgeStream::_metadata($kdir,1);
        my $canary="$work/kill-$phase-executed"; my $argv="$work/kill-$phase-args";
        my $args=newfile($work,"kill-$phase-args",join("\0",$^X,'-e',
            'open my $h,">",$ARGV[0] or die $!; print $h "executed\n"; close $h; sleep 30',$canary)."\0");
        close($args) or die $!;
        pipe(my $notice_r,my $notice_w) && pipe(my $pause_r,my $pause_w) or die $!;
        my $helper=fork(); die $! unless defined $helper;
        if (!$helper) {
            close($notice_r); close($pause_w);
            my ($provider,$watchdog,$recording)=(0,0,0); my $helper_pid=$$;
            my $stop=sub {
                emit($notice_w,"$provider $watchdog\n");
                my $byte=''; sysread($pause_r,$byte,1);
                die "synthetic launch pause released\n";
            };
            my $open_member=\&Loomy::BridgeStream::_open_member;
            my $record_started=\&Loomy::BridgeStream::_provider_record_started;
            local *Loomy::BridgeStream::setpgid=sub {
                my $rc=POSIX::setpgid(@_);
                if ($$==$helper_pid && $_[0]>0) { $provider=$_[0]; $stop->() if $phase eq 'after-fork' }
                return $rc;
            };
            local *Loomy::BridgeStream::_provider_record_started=sub {
                my ($c,$p,$wd)=@_; ($provider,$watchdog)=($p,$wd);
                $stop->() if $phase eq 'after-watchdog';
                $recording=1; my $rc=$record_started->(@_); $recording=0; return $rc;
            };
            local *Loomy::BridgeStream::_open_member=sub {
                my ($c,$name,$write)=@_; my $h=$open_member->(@_);
                $stop->() if $$==$helper_pid && $phase eq 'empty-record' && $recording && $name eq 'provider' && $write;
                return $h;
            };
            open(STDIN,'<',$argv) or POSIX::_exit(2);
            my $rc=eval { Loomy::BridgeStream::run('text',$kctx) };
            POSIX::_exit($@ ? 2 : $rc);
        }
        close($notice_w); close($pause_r);
        my @ready=IO::Select->new($notice_r)->can_read(8);
        my $notice=@ready ? <$notice_r> : undef;
        unless (defined($notice) && $notice =~ /\A([1-9][0-9]*) ([0-9]+)\n\z/) {
            kill('KILL',$helper); waitpid($helper,0); die "FAIL helper did not reach $phase launch boundary\n";
        }
        my ($provider,$watchdog)=($1,$2);
        sleep 0.15;
        my $executed_before=-e $canary;
        kill('KILL',$helper)==1 or die "helper SIGKILL failed\n";
        waitpid($helper,0)==$helper or die "helper wait failed\n";
        my $helper_status=$?;
        close($notice_r); close($pause_w);
        sleep 0.15;
        my $executed_after=-e $canary;
        # Teardown addresses only the exact synthetic PIDs learned above;
        # stop them before assertions so a detected regression cannot leak a worker.
        kill('KILL',-$provider); kill('KILL',$provider); kill('KILL',$watchdog) if $watchdog;
        sleep 0.05;
        check(($helper_status&127)==9,"$phase injection kills the actual helper with SIGKILL");
        check(!$executed_before && !$executed_after,"$phase helper SIGKILL prevents provider exec");
        my $record=Loomy::BridgeStream::_provider_record($kctx);
        check($phase eq 'empty-record' ? !defined($record) : (($record->{state}//'') eq 'starting'),
            "$phase leaves the expected uncommitted provider record");
        check(!Loomy::BridgeStream::_prove_quiescent($kctx,0) && !Loomy::BridgeStream::_quiescent($kctx)
            && !Loomy::BridgeStream::_stale_quiescent($kctx),"$phase helper SIGKILL cannot authorize scratch cleanup");
        # Absent launch evidence stays unprovable even after those PIDs are stopped.
        Loomy::BridgeStream::_cleanup($kctx); close($kown); close($kctx->{lock});
        check(!-e $kdir,"$phase synthetic scratch removed after the refusal assertions");
    }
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
