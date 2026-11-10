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
print "PASS $count bridge-stream parser and localized lifecycle checks\n";
