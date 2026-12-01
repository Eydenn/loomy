# Hermetic R2-T1 checkpoint-generation fixture. Synthetic state only; no provider.
use strict;
use warnings;
use Cwd qw(abs_path);
use Digest::SHA qw(sha256_hex);
use File::Path qw(make_path);
use Fcntl qw(:mode);
use JSON::PP ();
use Test::More;

my ($repo,$work)=@ARGV;
# LOOMY_TEST_HIDE_XS=1 makes JSON::XS unloadable, exercising the pure-Perl JSON path of hosts that have no JSON::XS (Linux CI).
BEGIN {unshift @INC,sub {die "JSON::XS hidden by LOOMY_TEST_HIDE_XS\n" if ($ENV{LOOMY_TEST_HIDE_XS}//'') eq '1' && $_[1] eq 'JSON/XS.pm'; return}}
require "$repo/scripts/lib/live-state.pl";
require "$repo/scripts/lib/content-checkpoint.pl";
my $json=JSON::PP->new->utf8->canonical;
my $pid='p'.('b'x64);
umask 0077;
my $n=0;
sub fresh {
    my $root="$work/p".++$n; make_path("$root/.loomy/logs","$root/src","$root/proj",{mode=>0700});
    for ($root,"$root/.loomy","$root/.loomy/logs") {chmod 0700,$_}
    return $root;
}
sub ctx {my $r=shift; return Loomy::ContentCheckpoint::context($pid,["$r/src"],["$r/proj"])}
sub bytes {my $p=shift; return undef unless -f $p; open my $h,'<',$p or die; binmode $h; local $/; return <$h>}
sub put {my ($p,$s,$m)=@_; open my $h,'>',$p or die; binmode $h; print $h $s; close $h; chmod $m//0600,$p}
# One stat tuple per file: name, bytes digest, mode, mtime, inode.
sub manifest {
    my ($dir)=@_; my %m; opendir my $d,$dir or return \%m;
    for my $e (sort grep {!/^\.\.?\z/} readdir $d) {
        my $p="$dir/$e"; my @s=lstat($p); next unless @s && -f _;
        $m{$e}=join('|',sha256_hex(bytes($p)),sprintf('%04o',$s[2]&07777),$s[9],$s[1]);
    }
    return \%m;
}
sub state {
    my ($r,%o)=@_;
    my %files=("$r/src/a.jsonl"=>{key=>'1:2',offset=>1071,read_sig=>'1:2:1071:1795706632.5',at_eof=>1,activity=>'idle',
        meta=>{id=>'agent-1',parent=>'lead-1',role=>'default',cwd=>"$r/proj",task=>'CANARY-TASK',nickname=>'CANARY-NICK',metadata_protocol=>2},
        buffer=>'CANARY-PARTIAL-LINE',read_bytes=>5,read_start=>3});
    return {version=>2,files=>\%files,seen=>{sha256_hex('k1')=>1700000000},
        sent=>{'start:cl:s1:c1'=>'1','end:cl:s1:c1'=>'2026-10-27T12:00:00Z:ok',
            'context:cl:s1:c1'=>$json->encode({state=>'running',task=>'CANARY-SENT-BODY'})},
        journal=>{key=>'3:4',offset=>7,at_eof=>1},rotation=>2,%o};
}
my $legacy=sub {"$_[0]/.loomy/logs/codex-native.idx"};
my $structural=sub {"$_[0]/.loomy/logs/structural-v1/codex-native.idx"};

# ---- R2 P22 fix: type-only input differences never change the projection or the stored bytes -------------------------
{
    diag('JSON::XS '.(eval {require JSON::XS; 1} ? 'present' : 'hidden'));
    my $retype=sub {my ($v,$mode)=@_; my $go; $go=sub {my $x=shift; return {map {($_=>$go->($x->{$_}))} keys %$x} if ref($x) eq 'HASH'; return [map {$go->($_)} @$x] if ref($x) eq 'ARRAY';
        return $x if !defined($x) || ref($x) || $x !~ /\A(?:0|[1-9][0-9]{0,15})(?:\.[0-9]+)?\z/; return $mode eq 'num' ? 0+$x : "$x"}; $go->($v)};
    my $r=fresh(); my $c=ctx($r); my %files; my %seen;
    for my $i (1..6) {$files{"$r/src/t$i.jsonl"}={key=>"1:$i",offset=>$i*10,read_sig=>"1:$i:".($i*10).":1795706632.5",at_eof=>1,activity=>'idle',source_mtime=>1795706632,
        meta=>{id=>''.(100+$i),parent=>'77',role=>'default',cwd=>"$r/proj",metadata_protocol=>2,v2=>1}}}
    $seen{sha256_hex("k$_")}=1795706632+$_ for 1..5;
    my $base={version=>2,files=>\%files,seen=>\%seen,sent=>{'start:cl:s1:c1'=>'1','end:cl:s1:c1'=>'2026-10-27T12:00:00Z:ok'},journal=>{key=>'3:4',offset=>7,at_eof=>1},rotation=>2};
    my $both=sub {my ($label)=@_; my @out;
        for my $mode (qw(num str)) {
            my $st=$retype->($base,$mode); my $proj=Loomy::ContentPolicy::project_checkpoint(Loomy::ContentCheckpoint::_project($st,$c),$c);
            push @out,[$mode,$json->encode($proj)];
        }
        is($out[0][1],$out[1][1],"P22 $label projection output is identical for numbers and numeric strings");
        like(JSON::PP->new->canonical->encode($out[0][1] ? Loomy::ContentCheckpoint::_project($retype->($base,'str'),$c) : {}),qr/"metadata_protocol":2[,}]/,"P22 $label a version number that went through string context stays a number");
        # stored bytes: a first save with one typing, then a save with the other (the memo may conflate them) must write the same file
        for my $mode (qw(num str)) {
            my $rr=fresh(); my $cc=ctx($rr); my %f2; for my $k (keys %files) {(my $k2=$k)=~s/\Q$r\E/$rr/; my $f=$retype->($files{$k},$mode); $f->{meta}{cwd}="$rr/proj"; $f2{$k2}=$f}
            my $st=$retype->({%$base,files=>\%f2},$mode);
            Loomy::ContentCheckpoint::save($legacy->($rr),$st,$cc); my $first=bytes($structural->($rr));
            my $other=$retype->({%$base,files=>\%f2},$mode eq 'num' ? 'str' : 'num'); Loomy::ContentCheckpoint::save($legacy->($rr),$other,$cc);
            is(bytes($structural->($rr)),$first,"P22 $label $mode then the other typing stores identical bytes"); }
    };
    $both->('x');
}
# ---- R2 P22 fix: a save does not decode the bytes this process just wrote, but still decodes anything else -----------
{
    my $r=fresh(); my $c=ctx($r); my $s=state($r); my $calls=0;
    no warnings 'redefine'; my $orig=\&Loomy::LiveState::checkpoint_decode;
    local *Loomy::LiveState::checkpoint_decode=sub {$calls++; goto &$orig};
    Loomy::ContentCheckpoint::save($legacy->($r),$s,$c); $s->{rotation}=3; Loomy::ContentCheckpoint::save($legacy->($r),$s,$c);
    my $before=$calls; $s->{rotation}=4; Loomy::ContentCheckpoint::save($legacy->($r),$s,$c); $s->{rotation}=5; Loomy::ContentCheckpoint::save($legacy->($r),$s,$c);
    is($calls,$before,'P22 saves after the first two re-decode neither the primary nor the backup this process wrote');
    # same bytes written by another writer (replace the file with a copy): still handled, and decoded when its bytes differ from ours
    my $own=bytes($structural->($r)); unlink $structural->($r); put($structural->($r),$own); $s->{rotation}=6;
    ok(eval {Loomy::ContentCheckpoint::save($legacy->($r),$s,$c)},'P22 a primary replaced by identical bytes is saved over normally');
    my $future=$own; $future=~s/"version":2/"version":9/; put($structural->($r),$future); $s->{rotation}=7;
    my $c0=$calls; ok(!eval {Loomy::ContentCheckpoint::save($legacy->($r),$s,$c); 1} && $@ =~ /unsupported checkpoint format/,'P22 externally replaced bytes (a future version) are decoded and refused, never overwritten'); ok($calls>$c0,'P22 and they were decoded');
    is(bytes($structural->($r)),$future,'P22 the unsupported primary is preserved');
    put($structural->($r),"not json{"); $s->{rotation}=8; ok(eval {Loomy::ContentCheckpoint::save($legacy->($r),$s,$c)},'P22 externally corrupted bytes are decoded as invalid and replaced without becoming the backup');
    my ($k)=Loomy::LiveState::_checkpoint_read($structural->($r)); is($k,'valid','P22 and the new primary reads back valid');
    # a source shard removed by someone else: the primary is no longer trustworthy as a backup
    my $r2=fresh(); my $c2=ctx($r2); my %f; $f{"$r2/src/s-$_-".('x'x120).".jsonl"}={key=>"1:$_",offset=>$_,meta=>{id=>"a$_",cwd=>"$r2/proj"}} for 1..9000;
    my $big={version=>2,files=>\%f,seen=>{}}; Loomy::ContentCheckpoint::save($legacy->($r2),$big,$c2); Loomy::ContentCheckpoint::save($legacy->($r2),$big,$c2);
    my ($shard)=glob("$r2/.loomy/logs/structural-v1/codex-native.idx.files-*"); unlink $shard;
    $big->{rotation}=2; ok(eval {Loomy::ContentCheckpoint::save($legacy->($r2),$big,$c2)},'P22 a shard deleted by another process is rewritten on the next save');
    my ($k2)=Loomy::LiveState::_checkpoint_read($structural->($r2)); is($k2,'valid','P22 and the sharded primary reads back valid');
}
# ---- fresh store layout, modes and closed content ------------------------------------------------
{
    my $r=fresh(); my $c=ctx($r); my $s=state($r);
    my ($loaded,$origin)=Loomy::ContentCheckpoint::load($legacy->($r),$c);
    is($origin,'fresh','P05 no state anywhere starts fresh'); is_deeply($loaded,{},'P05 fresh state is empty');
    ok(Loomy::ContentCheckpoint::save($legacy->($r),$s,$c),'P05 first save succeeds');
    my $dir="$r/.loomy/logs/structural-v1";
    is(sprintf('%04o',(stat $dir)[2]&07777),'0700','P10 new store directory is 0700');
    is(sprintf('%04o',(stat $structural->($r))[2]&07777),'0600','P10 primary is 0600');
    ok(!-e $legacy->($r),'P05 the historical name is never created');
    my $raw=bytes($structural->($r));
    unlike($raw,qr/CANARY/,'P06 no task, nickname, partial buffer or serialized body in the checkpoint');
    like($raw,qr/"content_policy":"structural-v1"/,'P05 container carries the policy marker');
    my $d=$json->decode($raw);
    is($d->{version},2,'P05 v2 container'); is($d->{files}{"$r/src/a.jsonl"}{offset},1071,'P11 source cursor kept');
    is($d->{sent}{'context:cl:s1:c1'} =~ /\Asha256:[0-9a-f]{64}\z/ ? 1 : 0,1,'P06 serialized signature body replaced by a digest');
    is($d->{sent}{'start:cl:s1:c1'},'1','P11 start marker kept'); is($d->{sent}{'end:cl:s1:c1'},'2026-10-27T12:00:00Z:ok','P11 end marker kept');
    ok(!exists $d->{files}{"$r/src/a.jsonl"}{buffer} && !exists $d->{files}{"$r/src/a.jsonl"}{read_bytes},'P06 raw buffers are never stored');
    my ($again,$o2)=Loomy::ContentCheckpoint::load($legacy->($r),$c);
    is($o2,'structural','P05 reload reads the structural generation'); is($again->{journal}{offset},7,'P11 journal cursor survives reload');
    # unchanged save: no rewrite, no backup
    my @before=(stat $structural->($r))[1,9];
    Loomy::ContentCheckpoint::save($legacy->($r),$again,$c);
    is_deeply([(stat $structural->($r))[1,9]],\@before,'P16 unchanged save rewrites nothing'); ok(!-e $structural->($r).'.bak','P16 and creates no backup');
    $again->{journal}{offset}=8; Loomy::ContentCheckpoint::save($legacy->($r),$again,$c);
    ok(-f $structural->($r).'.bak','P16 a changed save keeps the previous good generation as backup');
    is($json->decode(bytes($structural->($r).'.bak'))->{journal}{offset},7,'P16 the backup is that previous structural generation');
}

# ---- adoption of valid historical state: read-only, nothing copied ----------------------------------
{
    my $r=fresh(); my $c=ctx($r); my $s=state($r);
    Loomy::LiveState::checkpoint_save($legacy->($r),$s); Loomy::LiveState::checkpoint_save($legacy->($r),{%$s,journal=>{key=>'3:4',offset=>9,at_eof=>1}});
    utime(1700000000,1700000000,$_) for glob($legacy->($r).'*');
    my $before=manifest("$r/.loomy/logs");
    my ($st,$origin)=Loomy::ContentCheckpoint::load($legacy->($r),$c);
    is($origin,'adopted','P07 a valid legacy primary is adopted'); is($st->{journal}{offset},9,'P11 consumption offsets are adopted, not reset');
    is($st->{files}{"$r/src/a.jsonl"}{offset},1071,'P11 source cursor adopted'); ok(!exists $st->{files}{"$r/src/a.jsonl"}{meta}{task},'P06 adopted state has no task text');
    Loomy::ContentCheckpoint::save($legacy->($r),$st,$c);
    my $after=manifest("$r/.loomy/logs"); my $same=1;
    for my $k (keys %$before) {$same=0 unless defined $after->{$k} && $after->{$k} eq $before->{$k}}
    ok($same,'P07 every historical byte, name, mode, mtime and inode is unchanged by adoption and the first new save');
    unlike(bytes($structural->($r)),qr/CANARY/,'P06 the new generation holds no legacy content');
    ok(!-e $structural->($r).'.bak','P07 old bytes are never copied to the new backup');
}
# backup-only, both corrupt, unsupported, oversize
{
    my $r=fresh(); my $c=ctx($r); my $s=state($r);
    Loomy::LiveState::checkpoint_save($legacy->($r),$s); Loomy::LiveState::checkpoint_save($legacy->($r),{%$s,rotation=>3});
    put($legacy->($r),'{"version":'); utime(1700000000,1700000000,$legacy->($r),$legacy->($r).'.bak');
    my $before=manifest("$r/.loomy/logs");
    my ($st,$origin)=Loomy::ContentCheckpoint::load($legacy->($r),$c);
    is($origin,'adopted-backup','P07 backup-only history is adopted from the valid backup');
    is_deeply(manifest("$r/.loomy/logs"),$before,'P07 the corrupt primary and its backup stay byte-identical');
    put($legacy->($r).'.bak','{"version":');
    ($st,$origin)=Loomy::ContentCheckpoint::load($legacy->($r),$c);
    is($origin,'reconstruct','P07 both corrupt: rebuild from the journal'); ok($st->{reconstructing},'P07 reconstruction flag set');
    ok(!glob($legacy->($r).'*.invalid-*'),'P07 historical evidence is not renamed or quarantined');
    my $r2=fresh(); put($legacy->($r2),$json->encode({version=>99}));
    ok(!eval {Loomy::ContentCheckpoint::load($legacy->($r2),ctx($r2)); 1} && $@ =~ /\Aunsupported checkpoint format: unsupported-version\n/,'P07 an unknown-version historical file refuses, unchanged');
    my $r3=fresh(); put($legacy->($r3),$json->encode({version=>2,source_shards=>['zzz-'.('0'x64)]}));
    ok(!eval {Loomy::ContentCheckpoint::load($legacy->($r3),ctx($r3)); 1} && $@ =~ /unsupported-extension/,'P07 an unknown shard kind refuses, unchanged');
    my $r4=fresh(); open my $big,'>',$legacy->($r4) or die; truncate $big,33554433; close $big; chmod 0600,$legacy->($r4);
    ($st,$origin)=Loomy::ContentCheckpoint::load($legacy->($r4),ctx($r4));
    is($origin,'reconstruct','P07 an oversize historical file is never read whole'); is(-s $legacy->($r4),33554433,'P07 and stays untouched');
}
# historical shards are read, never pruned
{
    my $r=fresh(); my $c=ctx($r); my %files; $files{"$r/src/f$_.jsonl"}={key=>"1:$_",offset=>$_,meta=>{id=>"a$_",cwd=>"$r/proj"},pad=>'x'} for 1..3;
    my $s={version=>2,files=>{map {("$r/src/f$_.jsonl"=>{key=>"1:$_",offset=>$_,meta=>{id=>"a$_"}})} 1..3},seen=>{}};
    Loomy::LiveState::checkpoint_save($legacy->($r),$s);
    my $dir="$r/.loomy/logs"; put("$dir/codex-native.idx.files-".('a'x64),'{"x":1}'); put("$dir/codex-native.idx.invalid-1-2",'damaged');
    my $before=manifest($dir); my ($st)=Loomy::ContentCheckpoint::load($legacy->($r),$c); Loomy::ContentCheckpoint::save($legacy->($r),$st,$c);
    my $after=manifest($dir); my $same=1; for my $k (keys %$before) {$same=0 unless ($after->{$k}//'') eq $before->{$k}}
    ok($same,'P07 stray historical shards and invalid files are untouched');
}

# ---- failure injection: no acknowledgement of an unsaved generation -------------------------------------
{
    my $r=fresh(); my $c=ctx($r); my $s=state($r); Loomy::ContentCheckpoint::save($legacy->($r),$s,$c);
    my $good=bytes($structural->($r)); my $next=state($r,rotation=>5);
    for my $fault (qw(write flush sync rename)) {
        local $Loomy::ContentCheckpoint::FAULT={$fault=>1};
        ok(!eval {Loomy::ContentCheckpoint::save($legacy->($r),$next,$c); 1},"P16 $fault failure is reported to the caller");
        is(bytes($structural->($r)),$good,"P16 $fault failure leaves the durable primary unchanged");
        is(scalar(grep {/\.tmp\./} do {opendir my $d,"$r/.loomy/logs/structural-v1"; readdir $d}),0,"P16 $fault failure leaves no temporary");
    }
    my $fh; { local $Loomy::ContentCheckpoint::FAULT={}; ok(Loomy::ContentCheckpoint::save($legacy->($r),$next,$c),'P16 the next save succeeds'); }
    is($json->decode(bytes($structural->($r)))->{rotation},5,'P16 and publishes the new generation');
    # A flush list entry that fails syncs before any checkpoint byte is written.
    require IO::Handle; open my $j,'>',"$r/.loomy/logs/events.jsonl" or die; close $j; open my $closed,'<',"$r/.loomy/logs/events.jsonl"; close $closed;
    my $b2=bytes($structural->($r));
    ok(!eval {Loomy::ContentCheckpoint::save($legacy->($r),state($r,rotation=>6),$c,{flush=>[$closed]}); 1},'P16 a failed journal flush stops the checkpoint');
    is(bytes($structural->($r)),$b2,'P16 and the cursor is not advanced');
    # hostile structure cannot be saved
    my $bad=state($r); $bad->{files}{'/etc/outside.jsonl'}={key=>'1:1',offset=>1,meta=>{id=>'x'}};
    ok(!eval {Loomy::ContentCheckpoint::save($legacy->($r),$bad,$c); 1},'P06 a locator outside the approved roots is refused');
    my $bad2=state($r); $bad2->{files}{"$r/src/a.jsonl"}{unknown_text}='CANARY-UNKNOWN';
    ok(!eval {Loomy::ContentCheckpoint::save($legacy->($r),$bad2,$c); 1},'P06 an unknown field is refused, not stored');
    is(bytes($structural->($r)),$b2,'P06 refusals leave the durable generation unchanged');
    # a cwd outside the approved workspace roots is dropped, not stored
    my $s3=state($r,rotation=>7); $s3->{files}{"$r/src/a.jsonl"}{meta}{cwd}='/somewhere/else';
    Loomy::ContentCheckpoint::save($legacy->($r),$s3,$c); unlike(bytes($structural->($r)),qr{/somewhere/else},'P06 an unapproved workspace path is dropped');
}
# unsafe stores fail closed
{
    my $r=fresh(); my $c=ctx($r); my $s=state($r);
    symlink("$r/proj","$r/.loomy/logs/structural-v1") or die;
    ok(!eval {Loomy::ContentCheckpoint::save($legacy->($r),$s,$c); 1},'P10 a linked store directory is refused'); unlink "$r/.loomy/logs/structural-v1";
    mkdir "$r/.loomy/logs/structural-v1",0700; put("$r/target",'t'); symlink("$r/target",$structural->($r));
    ok(!eval {Loomy::ContentCheckpoint::save($legacy->($r),$s,$c); 1},'P10 a linked primary is refused'); is(bytes("$r/target"),'t','P10 and its target is untouched');
    unlink $structural->($r); put($structural->($r),'{}',0644);
    my ($k)=Loomy::LiveState::checkpoint_peek($legacy->($r))->{status}; isnt($k,'valid','P10 a group-readable primary is not a generation');
}
# shards and bounds
{
    my $r=fresh(); my $c=ctx($r); my %f;
    for my $i (1..9000) {$f{"$r/src/session-$i-".('x'x120).".jsonl"}={key=>"1:$i",offset=>$i,read_sig=>"1:$i:$i:1795706632.5",at_eof=>1,meta=>{id=>"agent-$i",cwd=>"$r/proj",role=>'default'},
        last_model=>'gpt-6-luna',last_effort=>'max',source_mtime=>1795706632,last_observed_ts=>'2026-10-13T00:59:40Z'}}
    my $s={version=>2,files=>\%f,seen=>{}};
    ok(Loomy::ContentCheckpoint::save($legacy->($r),$s,$c),'P17 a large inventory saves');
    my $core=$json->decode(bytes($structural->($r))); my @sh=@{$core->{source_shards}//[]};
    ok(@sh>0 && @sh<=64,'P17 the inventory is sharded within 64 shards'); ok(-s $structural->($r)<=2097152,'P17 core within 2 MiB');
    my $sp=$structural->($r); my $total=0; for my $name (@sh) {my $z=-s "$sp.$name"; $total+=$z; ok($z<=262144,'P17 shard within 256 KiB') if $name eq $sh[0]}
    ok($total<=16777216,'P17 shards within 16 MiB');
    my ($l,$o)=Loomy::ContentCheckpoint::load($legacy->($r),$c); is($o,'structural','P17 sharded load'); is(scalar(keys %{$l->{files}}),9000,'P11 every source cursor reloaded');
    # stale shards are pruned only from our own store
    my $s2={version=>2,files=>{map {($_=>$f{$_})} (sort keys %f)[0..9]},seen=>{}}; Loomy::ContentCheckpoint::save($legacy->($r),$s2,$c); Loomy::ContentCheckpoint::save($legacy->($r),{%$s2,rotation=>1},$c);
    is(scalar(grep {/\.files-/} do {opendir my $d,"$r/.loomy/logs/structural-v1"; readdir $d}),0,'P17 unreferenced shards are pruned from the structural store');
}
# follower peek: structural first, historical read-only fallback
{
    my $r=fresh(); my $c=ctx($r); my $s=state($r);
    Loomy::LiveState::checkpoint_save($legacy->($r),$s); my $before=manifest("$r/.loomy/logs");
    my $p=Loomy::LiveState::checkpoint_peek($legacy->($r)); is($p->{status},'valid','P18 a follower reads historical state read-only');
    is_deeply(manifest("$r/.loomy/logs"),$before,'P18 and mutates nothing'); ok(!-e "$r/.loomy/logs/structural-v1",'P18 and creates nothing');
    Loomy::ContentCheckpoint::save($legacy->($r),state($r,rotation=>9),$c); $p=Loomy::LiveState::checkpoint_peek($legacy->($r));
    is($p->{checkpoint}{rotation},9,'P18 the structural generation wins once it exists'); is($p->{generation},'structural','P18 and is labelled structural');
    put($structural->($r),$json->encode({version=>99})); $p=Loomy::LiveState::checkpoint_peek($legacy->($r)); is($p->{status},'unsupported','P18 an unknown structural version is unsupported, shown stale');
}
# usage cursors
{
    my $r=fresh(); my $logs="$r/.loomy/logs"; my $c=Loomy::ContentCheckpoint::context($pid,["$r/src"],[]); my $tr="$r/src/t.jsonl";
    is(Loomy::ContentCheckpoint::usage_offset($logs,$tr),0,'P11 no usage row starts at zero');
    put("$logs/usage.idx","$tr\t5\nother\t3\n"); utime(1700000000,1700000000,"$logs/usage.idx"); my $before=manifest($logs);
    is(Loomy::ContentCheckpoint::usage_offset($logs,$tr),5,'P11 the historical usage offset is honoured');
    Loomy::ContentCheckpoint::usage_commit($logs,$tr,8,$c);
    is(Loomy::ContentCheckpoint::usage_offset($logs,$tr),8,'P11 the new offset advances'); is_deeply(manifest($logs),{%$before,'usage.idx'=>$before->{'usage.idx'}},'P07 the historical usage file is untouched');
    is(sprintf('%04o',(stat "$logs/structural-v1/usage.idx")[2]&07777),'0600','P10 usage index is 0600');
    unlike(bytes("$logs/structural-v1/usage.idx"),qr/other/,'P06 historical rows outside the approved root are not copied');
    # Main counts every transcript; one outside the approved roots is still counted, under an opaque digest, never by its path.
    my $out="$r/elsewhere-t.jsonl"; put($out,"{}\n");
    ok(eval {Loomy::ContentCheckpoint::usage_commit($logs,$out,3,$c)},'M1 a transcript outside the approved roots is still counted') or diag($@);
    is(Loomy::ContentCheckpoint::usage_offset($logs,$out),3,'M1 and its cursor is kept'); unlike(bytes("$logs/structural-v1/usage.idx"),qr/elsewhere-t/,'P06 but its path is never stored');
    like(bytes("$logs/structural-v1/usage.idx"),qr/^sha256:[0-9a-f]{64}\t3$/m,'M1 it is kept under a digest key');
    Loomy::ContentCheckpoint::usage_commit($logs,$out,6,$c); is(Loomy::ContentCheckpoint::usage_offset($logs,$out),6,'M1 the digest cursor advances');
    is(Loomy::ContentCheckpoint::usage_offset($logs,$tr),8,'P11 and the approved cursor is untouched');
    put("$logs/usage.idx","$tr\t20\n"); is(Loomy::ContentCheckpoint::usage_offset($logs,$tr),20,'P18 an older Loomy that advanced further wins, so no line is counted twice');
}
# ---- non-ASCII roots (H2/L1): locators and roots are compared as decoded characters ---------------------------
{
    my $r=fresh(); my $logs="$r/.loomy/logs"; my $home="$r/h\xc3\xb6me"; make_path("$home/.claude/projects/x",{mode=>0700}); my $tr="$home/.claude/projects/x/t\xc3\xa9.jsonl"; put($tr,"{}\n");
    my $c=Loomy::ContentCheckpoint::context($pid,["$home/.claude/projects"],[]);
    ok(eval {Loomy::ContentCheckpoint::usage_commit($logs,$tr,4,$c)},'H2 a usage cursor under a non-ASCII approved root is recorded, not refused') or diag($@);
    is(Loomy::ContentCheckpoint::usage_offset($logs,$tr),4,'H2 and read back');
    ok(eval {Loomy::ContentCheckpoint::usage_commit($logs,$tr,9,$c)},'H2 a second batch advances the same cursor (no endless deferral)');
    is(Loomy::ContentCheckpoint::usage_offset($logs,$tr),9,'H2 the cursor advanced');
    my $r2=fresh(); my $proj="$r2/pr\xc3\xb6j"; make_path($proj,{mode=>0700}); my $c2=Loomy::ContentCheckpoint::context($pid,["$r2/src"],[$proj]);
    my $s=state($r2); $s->{files}{"$r2/src/a.jsonl"}{meta}{cwd}=$proj;
    ok(Loomy::ContentCheckpoint::save($legacy->($r2),$s,$c2),'L1 a state with a non-ASCII workspace cwd saves');
    my ($l1)=Loomy::ContentCheckpoint::load($legacy->($r2),$c2); my $want=$proj; utf8::decode($want);
    is($l1->{files}{"$r2/src/a.jsonl"}{meta}{cwd},$want,'L1 meta.cwd under a non-ASCII workspace root survives a restart');
    my ($l2)=Loomy::ContentCheckpoint::load($legacy->($r2),$c2); Loomy::ContentCheckpoint::save($legacy->($r2),$l2,$c2);
    ($l2)=Loomy::ContentCheckpoint::load($legacy->($r2),$c2);
    is($l2->{files}{"$r2/src/a.jsonl"}{meta}{cwd},$want,'L1 and survives a second save/reload cycle');
}
# ---- usage cursors across approved-root sets (M1/F4): one call never judges or drops another transcript's row -------------
{
    my $r=fresh(); my $logs="$r/.loomy/logs"; make_path("$r/dirA","$r/dirB",{mode=>0700});
    my ($ta,$tb)=("$r/dirA/a.jsonl","$r/dirB/b.jsonl"); put($ta,"{}\n"); put($tb,"{}\n");
    my $ca=Loomy::ContentCheckpoint::context($pid,["$r/dirA"],[]); my $cb=Loomy::ContentCheckpoint::context($pid,["$r/dirB"],[]);
    Loomy::ContentCheckpoint::usage_commit($logs,$ta,5,$ca); Loomy::ContentCheckpoint::usage_commit($logs,$tb,7,$cb);
    is(Loomy::ContentCheckpoint::usage_offset($logs,$ta),5,'M1 a commit under another root set keeps the first transcript cursor (no loss, no double count)');
    is(Loomy::ContentCheckpoint::usage_offset($logs,$tb),7,'M1 and records its own');
    Loomy::ContentCheckpoint::usage_commit($logs,$ta,9,$ca);
    is(Loomy::ContentCheckpoint::usage_offset($logs,$tb),7,'M1 advancing the first transcript leaves the second row as it was');
    my $idx=bytes("$logs/structural-v1/usage.idx"); like($idx,qr/^\Q$ta\E\t9$/m,'M1 both approved locators are stored as paths'); like($idx,qr/^\Q$tb\E\t7$/m,'M1 second row kept');
    # realpath containment: a link inside the approved root that points outside is not kept by path
    my $victim="$r/outside.jsonl"; put($victim,"{}\n"); symlink($victim,"$r/dirA/link.jsonl") or die;
    Loomy::ContentCheckpoint::usage_commit($logs,"$r/dirA/link.jsonl",2,$ca);
    unlike(bytes("$logs/structural-v1/usage.idx"),qr/link\.jsonl|outside\.jsonl/,'F4 a link leaving the approved root is counted under its digest, never by path');
    is(Loomy::ContentCheckpoint::usage_offset($logs,"$r/dirA/link.jsonl"),2,'F4 and its cursor is kept');
    # historical rows are read, never copied
    put("$logs/usage.idx","$tb\t11\nforeign\t4\n"); utime(1700000000,1700000000,"$logs/usage.idx"); my $before=manifest($logs);
    Loomy::ContentCheckpoint::usage_commit($logs,$ta,10,$ca);
    is(Loomy::ContentCheckpoint::usage_offset($logs,$tb),11,'M1 a larger historical offset still wins, so nothing is counted twice');
    unlike(bytes("$logs/structural-v1/usage.idx"),qr/foreign/,'P06 historical rows are not copied into the new store');
    is(manifest($logs)->{'usage.idx'},$before->{'usage.idx'},'P07 the historical usage file stays unchanged');
}
# ---- light reload must not launder (F1/C1/C2): a generation is trusted only under the context it was projected in ------
{
    my $r=fresh(); make_path("$r/src2",{mode=>0700}); my $both=Loomy::ContentCheckpoint::context($pid,["$r/src","$r/src2"],["$r/proj"]); my $only=ctx($r);
    my $s=state($r); $s->{files}{"$r/src2/b.jsonl"}={key=>'1:3',offset=>5,meta=>{id=>'agent-2',cwd=>"$r/proj"}};
    ok(Loomy::ContentCheckpoint::save($legacy->($r),$s,$both),'C1 a state spanning two source roots saves');
    like(bytes($structural->($r)),qr/"context_digest":"[0-9a-f]{64}"/,'C1 the generation carries its projection-context digest');
    my ($same,$o)=Loomy::ContentCheckpoint::load($legacy->($r),$both); is($o,'structural','C1 the same context reloads the generation'); ok(!exists $same->{context_digest},'C1 the digest is envelope, not state');
    ok(exists $same->{files}{"$r/src2/b.jsonl"},'C1 and keeps every entry');
    my ($narrow,$o2)=Loomy::ContentCheckpoint::load($legacy->($r),$only); is($o2,'structural','C1 a scope change still reloads the cursors');
    ok(!exists $narrow->{files}{"$r/src2/b.jsonl"},'C1 an entry outside the narrowed roots is dropped at load'); ok(exists $narrow->{files}{"$r/src/a.jsonl"},'C1 an in-scope entry is kept');
    ok(Loomy::ContentCheckpoint::save($legacy->($r),$narrow,$only),'C1 the narrowed state saves');
    unlike(bytes($structural->($r)),qr/src2/,'C1 an out-of-root entry is dropped at the next save, not carried forever');
    my $js=JSON::PP->new->utf8->canonical;
    # a planted cwd outside the workspace roots under a stale digest is dropped, never laundered by the light reload
    my $raw=$js->decode(bytes($structural->($r))); $raw->{files}{"$r/src/a.jsonl"}{meta}{cwd}='/planted/outside'; $raw->{context_digest}='0' x 64;
    put($structural->($r),$js->encode($raw));
    my ($lp)=Loomy::ContentCheckpoint::load($legacy->($r),$only); ok(!defined $lp->{files}{"$r/src/a.jsonl"}{meta}{cwd},'C1 a planted out-of-root cwd under a stale digest is dropped at load');
    Loomy::ContentCheckpoint::save($legacy->($r),$lp,$only); unlike(bytes($structural->($r)),qr{/planted/outside},'C1 and absent from the next generation');
    # a generation without any digest (written by an earlier build) is re-scoped the same way
    $raw=$js->decode(bytes($structural->($r))); delete $raw->{context_digest}; $raw->{files}{"$r/src/a.jsonl"}{meta}{cwd}='/planted/again'; put($structural->($r),$js->encode($raw));
    ($lp)=Loomy::ContentCheckpoint::load($legacy->($r),$only); ok(!defined $lp->{files}{"$r/src/a.jsonl"}{meta}{cwd},'C1 a generation without a digest is re-scoped too');
    # a foreign project id is another context as well
    my $other=Loomy::ContentCheckpoint::context('p'.('c' x 64),["$r/src"],["$r/proj"]);
    my ($fo,$fo_origin)=Loomy::ContentCheckpoint::load($legacy->($r),$other);
    is($fo_origin,'structural','C1 a generation under another project identity is re-scoped and validated, not trusted by its digest');
    ok(exists $fo->{files}{"$r/src/a.jsonl"},'C1 and its in-scope cursors are kept');
}
{
    my $r=fresh(); my $c=ctx($r); Loomy::ContentCheckpoint::save($legacy->($r),state($r),$c);
    my $dir="$r/.loomy/logs/structural-v1"; chmod 0770,$dir; my $before=manifest($dir);
    ok(!eval {Loomy::ContentCheckpoint::load($legacy->($r),$c); 1} && $@ =~ /unsafe structural store/,'C2 a group-writable store directory is refused on the read path');
    isnt(Loomy::ContentCheckpoint::peek($legacy->($r))->{generation}//'', 'structural','C2 a follower does not read generations from it');
    is_deeply(manifest($dir),$before,'C2 and nothing was renamed, quarantined or rewritten'); is(sprintf('%04o',(stat $dir)[2]&07777),'0770','C2 refused as found, not repaired by a reader');
    chmod 0707,$dir; ok(!eval {Loomy::ContentCheckpoint::load($legacy->($r),$c); 1},'C2 a world-writable store directory is refused'); chmod 0700,$dir;
    my ($ok)=Loomy::ContentCheckpoint::load($legacy->($r),$c); ok($ok->{journal},'C2 the same store under 0700 loads');
}
# ---- shard pruning with quarantined manifests (F5) and safe usage/shard reads (F6) ------------------------------------------
{
    my $r=fresh(); my $c=ctx($r); my $dir="$r/.loomy/logs/structural-v1";
    my $big=sub {my ($tag)=@_; my %f; for my $i (1..9000) {$f{"$r/src/s-$i-".('x'x120).".jsonl"}={key=>"1:$i",offset=>$i+$tag,read_sig=>"1:$i:$i:1795706632.5",at_eof=>1,meta=>{id=>"agent-$i",cwd=>"$r/proj",role=>'default'},
        last_model=>'gpt-6-luna',last_effort=>'max',source_mtime=>1795706632,last_observed_ts=>'2026-10-13T00:59:40Z'}} return {version=>2,files=>\%f,seen=>{}}};
    my $shards=sub {my @n=sort grep {/\.files-[0-9a-f]{64}\z/} do {opendir my $d,$dir or die; readdir $d}; return @n};
    Loomy::ContentCheckpoint::save($legacy->($r),$big->(0),$c); my @a=$shards->();
    Loomy::ContentCheckpoint::save($legacy->($r),$big->(100000),$c); my @ab=$shards->();
    ok(@a>0 && @ab>@a,'F5 two generations of different shards are on disk (primary and backup)');
    my $manifest=$json->decode(bytes($structural->($r))); my %named=map {("codex-native.idx.$_"=>1)} @{$manifest->{source_shards}};
    # damage the primary so that it is quarantined (digest of another context + an invalid field), and drop the backup
    $manifest->{context_digest}='0' x 64; $manifest->{rotation}='bad'; put($structural->($r),$json->encode($manifest)); unlink $structural->($r).'.bak';
    my ($st,$origin)=Loomy::ContentCheckpoint::load($legacy->($r),$c); is($origin,'reconstruct','F5 the damaged generation is quarantined and rebuilt');
    ok(scalar(grep {/\.invalid-/} do {opendir(my $d,$dir) or die; readdir($d)})>=1,'F5 an invalid manifest is retained');
    Loomy::ContentCheckpoint::save($legacy->($r),{version=>2,files=>{},seen=>{}},$c);
    my @after=$shards->(); my %after=map {$_=>1} @after;
    ok(!grep({$named{$_} && !$after{$_}} keys %named) && keys(%named)>0,'F5 shards named by the retained invalid manifest are kept');
    ok(!grep({!$named{$_}} @after),'F5 every other unreferenced shard is pruned even though a quarantined manifest exists');
}
{
    my $r=fresh(); my $logs="$r/.loomy/logs"; my $c=ctx($r); my $tr="$r/src/t.jsonl"; put($tr,"{}\n");
    mkdir "$logs/structural-v1",0700; require POSIX; POSIX::mkfifo("$logs/structural-v1/usage.idx",0600) or die; POSIX::mkfifo("$logs/usage.idx",0600) or die;
    local $SIG{ALRM}=sub {die "blocked\n"}; alarm 5; my $off=eval {Loomy::ContentCheckpoint::usage_offset($logs,$tr)}; alarm 0;
    ok(!$@ && defined $off && $off==0,'F6 a FIFO in place of a usage index never blocks the reader (read as empty)');
    unlink "$logs/structural-v1/usage.idx","$logs/usage.idx";
    put("$logs/usage.idx","$tr\t1\n"); link "$logs/usage.idx","$logs/usage.idx.link" or die;
    is(Loomy::ContentCheckpoint::usage_offset($logs,$tr),0,'F6 a multiply linked historical usage index is not read'); unlink "$logs/usage.idx.link";
    unlink "$logs/usage.idx"; put("$logs/usage.idx.real","$tr\t1\n"); symlink "$logs/usage.idx.real","$logs/usage.idx" or die;
    is(Loomy::ContentCheckpoint::usage_offset($logs,$tr),0,'R2 a symlinked historical usage index is not read'); unlink "$logs/usage.idx","$logs/usage.idx.real";
    put("$logs/usage.idx","$tr\t1\n"); truncate "$logs/usage.idx",40*1024*1024 or die;
    is(Loomy::ContentCheckpoint::usage_offset($logs,$tr),0,'R2 an oversize historical usage index is not read'); unlink "$logs/usage.idx";
    # _read_raw is typed like the other readers: a hard-linked checkpoint file is refused, a plain one is read
    put("$logs/raw.tmp","abc"); chmod 0600,"$logs/raw.tmp"; is(Loomy::ContentCheckpoint::_read_raw("$logs/raw.tmp"),"abc",'S3 _read_raw reads a plain one-link file');
    link "$logs/raw.tmp","$logs/raw.link" or die; ok(!defined Loomy::ContentCheckpoint::_read_raw("$logs/raw.tmp"),'S3 _read_raw refuses a multiply linked file'); unlink "$logs/raw.link","$logs/raw.tmp";
    POSIX::mkfifo("$logs/raw.fifo",0600) or die; { local $SIG{ALRM}=sub {die "blocked\n"}; alarm 5; my $r=eval {Loomy::ContentCheckpoint::_read_raw("$logs/raw.fifo")}; alarm 0; ok(!$@ && !defined $r,'S3 _read_raw never blocks on a FIFO') } unlink "$logs/raw.fifo";
    # S1: a full usage index of digest rows never stops usage for good: the oldest digest rows are evicted and reported
    {
        my $rf=fresh(); my $lg="$rf/.loomy/logs"; my $cf=ctx($rf); my $t="$rf/src/full.jsonl"; put($t,"{}\n{}\n");
        mkdir "$lg/structural-v1",0700; chmod 0700,"$lg/structural-v1";
        open my $o,">","$lg/structural-v1/usage.idx" or die; my $i=0;
        # rows up to the bound, the oldest first (file order is commit order): together just above the 16 MiB bound
        my $bytes=0; while ($bytes<$Loomy::ContentCheckpoint::TOTAL_MAX-60) {my $row=sprintf("sha256:%064x\t%d\n",$i,$i+1); print $o $row; $bytes+=length $row; $i++}
        my $newest=$i-1;
        close $o; chmod 0600,"$lg/structural-v1/usage.idx";
        ok((-s "$lg/structural-v1/usage.idx")+60>=$Loomy::ContentCheckpoint::TOTAL_MAX,'S1 the fixture index is at the bound');
        ok(eval {Loomy::ContentCheckpoint::usage_commit($lg,$t,2,$cf)},'S1 a commit on a full index of digest rows succeeds') or diag($@);
        ok($Loomy::ContentCheckpoint::LAST_EVICTED>0,'S1 the eviction is reported');
        ok((-s "$lg/structural-v1/usage.idx")<=$Loomy::ContentCheckpoint::TOTAL_MAX,'S1 the index is back within its bound');
        is(scalar Loomy::ContentCheckpoint::usage_offset($lg,$t),2,'S1 the committed cursor is kept');
        my $rows=Loomy::ContentCheckpoint::_usage_rows("$lg/structural-v1/usage.idx",undef,$Loomy::ContentCheckpoint::TOTAL_MAX,1);
        ok(!exists $rows->{sprintf("sha256:%064x",0)} && exists $rows->{sprintf("sha256:%064x",$newest)},'S1 the oldest rows go first, the newest rows stay');
        put($t,"{}\n{}\n{}\n"); ok(eval {Loomy::ContentCheckpoint::usage_commit($lg,$t,3,$cf)},'S1 recording continues on the next batch');
        is(scalar Loomy::ContentCheckpoint::usage_offset($lg,$t),3,'S1 and its cursor advances');
    }
    mkdir "$logs/structural-v1",0700; chmod 0700,"$logs/structural-v1"; put("$logs/structural-v1/usage.idx","$tr\t4\n"); chmod 0600,"$logs/structural-v1/usage.idx";
    is(Loomy::ContentCheckpoint::usage_offset($logs,$tr),4,'S3 a private store directory is read');
    chmod 0770,"$logs/structural-v1"; is(Loomy::ContentCheckpoint::usage_offset($logs,$tr),4,'R5 the usage reader does not judge the store directory mode (the committer repairs it), so both agree'); chmod 0700,"$logs/structural-v1"; unlink "$logs/structural-v1/usage.idx";
    put("$logs/usage.idx","$tr\t999999999\n");
    my ($o,$ignored)=Loomy::ContentCheckpoint::usage_offset($logs,$tr,5);
    is($o,0,'F6 a historical offset above the transcript line count is ignored'); is($ignored,1,'F6 and reported to the caller');
    is(scalar Loomy::ContentCheckpoint::usage_offset($logs,$tr),999999999,'F6 (without a line count the historical offset is honoured as before)');
    put("$logs/usage.idx","$tr\t3\n"); ($o,$ignored)=Loomy::ContentCheckpoint::usage_offset($logs,$tr,5); is($o,3,'F6 a historical offset within the line count is honoured'); ok(!$ignored,'F6 and not reported');
    # a shard that is not a one-link file of this user is refused
    my $r2=fresh(); my $c2=ctx($r2); my %f; $f{"$r2/src/s-$_-".('x'x120).".jsonl"}={key=>"1:$_",offset=>$_,meta=>{id=>"a$_",cwd=>"$r2/proj"}} for 1..9000;
    Loomy::ContentCheckpoint::save($legacy->($r2),{version=>2,files=>\%f,seen=>{}},$c2);
    my ($shard)=glob("$r2/.loomy/logs/structural-v1/codex-native.idx.files-*"); link $shard,"$shard.link" or die;
    my ($k)=Loomy::LiveState::_checkpoint_read($structural->($r2)); isnt($k,'valid','F6 a source shard with two links is refused'); unlink "$shard.link";
    ($k)=Loomy::LiveState::_checkpoint_read($structural->($r2)); is($k,'valid','F6 the same shard with one link reads');
}
# ---- the activity domain keeps the real Codex terminal states (lead decision 1) ---------------------------------------------
{
    my $r=fresh(); my $c=ctx($r); my $s=state($r);
    my $i=0; for my $act (qw(start running busy idle waiting tool thinking output done failed interrupted unknown)) {
        $s->{files}{"$r/src/act-".++$i.".jsonl"}={key=>"1:$i",offset=>$i,read_sig=>"1:$i:$i:1795706632.5",at_eof=>1,activity=>$act,meta=>{id=>"agent-act$i"},
            emitted_activity=>"cn:agent-act$i:t$i:gpt-6-luna:max:$act:a2"};
    }
    ok(Loomy::ContentCheckpoint::save($legacy->($r),$s,$c),'activity: every domain value, terminal states included, saves');
    my ($l)=Loomy::ContentCheckpoint::load($legacy->($r),$c); my %got=map {($_->{activity}=>1)} grep {defined $_->{activity}} values %{$l->{files}};
    ok($got{done} && $got{failed} && $got{interrupted},'activity: terminal turn states survive the checkpoint as they are, not as unknown');
    my %sig=map {($_->{emitted_activity}=>1)} grep {defined $_->{emitted_activity}} values %{$l->{files}};
    ok((grep {/:done:a2\z/} keys %sig) && (grep {/:interrupted:a2\z/} keys %sig),'activity: and in the emitted-activity signature');
}
{
    # The checkpoint-context memo never accepts an invalid context because a valid one was seen just before.
    my $pid='p'.('a' x 64);
    my $try=sub { eval {Loomy::ContentPolicy::_checkpoint_context($_[0]);1} ? 1 : 0 };
    for my $case (
        [{policy_generation=>undef},'an undef policy generation'],
        [{policy_generation=>'-'},'a "-" policy generation'],
    ) {
        ok($try->({project_id=>$pid,source_roots=>[],workspace_roots=>[]}),'context memo: the valid context is accepted');
        ok(!$try->({project_id=>$pid,source_roots=>[],workspace_roots=>[],%{$case->[0]}}),"context memo: $case->[1] is still refused after a valid context");
    }
    ok($try->({project_id=>$pid,source_roots=>['/a'],workspace_roots=>['/b']}),'context memo: valid roots accepted');
    ok(!$try->({project_id=>$pid,source_roots=>["/a\0/b"],workspace_roots=>[]}),'context memo: a root holding NUL is refused, never matched to /a + /b');
}
done_testing();
