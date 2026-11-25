# R2-T5 store acceptance. All fixtures and intercepted writes stay in one tmp root.
use strict;
use warnings;
use utf8;
use Cwd qw(abs_path);
use Digest::SHA qw(sha256_hex);
use Encode qw(encode decode);
use Fcntl qw(:mode SEEK_SET);
use File::Find qw(find);
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use JSON::PP ();
use POSIX ();
use Test::More;
use Time::HiRes ();

my ($repo,$requested,$mode,$argument)=@ARGV;
$repo=abs_path($repo//'') or die "repository required\n";
die "isolated fixture root required\n" unless defined($requested)
    && $requested =~ m{\A(?:/private)?/tmp/loomy-content-stores\.[^/]+/fixture\z};
umask 0077;
make_path($requested,{mode=>0700});
my $work=abs_path($requested) or die;
die "canonical fixture root escaped test tmp\n" unless $work =~ m{\A(?:/private)?/tmp/loomy-content-stores\.[^/]+/fixture\z};
my $json=JSON::PP->new->utf8->canonical;
my $project_id='p'.('a'x64);
my $store_name='display-context-v1.jsonl';
require "$repo/scripts/lib/live-state.pl";

sub put {
    my ($path,$raw,$mode)=@_;
    die "fixture write escaped tmp root\n" unless index($path,"$work/")==0;
    $raw=encode('UTF-8',$raw) if utf8::is_utf8($raw);
    open my $f,'>',$path or die "fixture write: $!\n";
    binmode $f; print {$f} $raw or die; close $f or die;
    chmod($mode//0600,$path) or die;
}
sub bytes {my $path=shift; return '' unless -f $path; open my $f,'<',$path or die; binmode $f; local $/; return <$f>//''}
sub file {"$_[0]/.loomy/logs/$store_name"}
sub conf {
    my ($root,%v)=@_; my $p={%{Loomy::ContentPolicy::defaults()},%v};
    put("$root/.loomy/logs/content-policy.conf",join('',map {"$_=$p->{$_}\n"} sort keys %$p)); Loomy::PolicyRecord::record_file($root);   # the consent record vouches for this fixture policy (ADR-0012)
}
sub project {
    my ($name,%v)=@_; my $root="$work/$name";
    make_path("$root/.loomy/logs",{mode=>0700});
    put("$root/.loomy/project-id","$project_id\n");
    conf($root,label_sources=>'explicit-lead,claude-description,codex-path-slug,codex-nickname,codex-role',%v);
    return $root;
}
sub input {
    my ($text,%v)=@_;
    return {project_id=>$project_id,target_kind=>'agent',target_id=>'agent1',attempt_id=>'attempt1',
        source=>'claude-description',text=>$text,%v};
}
sub save {my ($root,$text,%v)=@_; return Loomy::ContentPolicy::save_label($root,input($text,%v))}
sub resolved {Loomy::ContentPolicy::resolve_label(@_)}
sub rows {
    my ($root)=@_; my @rows;
    for (split /\n/,bytes(file($root))) {
        my $r=eval {$json->decode($_)};
        push @rows,$r if Loomy::ContentPolicy::_valid_label($r,$project_id);
    }
    return @rows;
}
sub denied {
    my ($name,$code)=@_; my $value; my $ok=eval {$value=$code->(); 1};
    ok(!$ok,$name); return $@;
}
sub manifest {
    my ($root)=@_; my %result;
    find({no_chdir=>1,wanted=>sub {
        my $p=$File::Find::name; my @s=Time::HiRes::lstat($p); die unless @s;
        $result{substr($p,length($root))}=[@s[0,1,2,3,4,5,7,9],
            S_ISREG($s[2]) ? sha256_hex(bytes($p)) : S_ISLNK($s[2]) ? readlink($p) : ''];
    }},$root);
    return \%result;
}
sub persistent_objects {
    my ($root)=@_; my $result=manifest($root);
    # Failed writes may create/remove their own lock/temp. Retained object
    # names, inodes, modes and file mtimes/bytes must survive; directory mtime
    # legitimately records that attempted transaction.
    for my $entry (values %$result) {$entry->[7]=0 if S_ISDIR($entry->[2])}
    return $result;
}
my $run_number=0;
sub command {
    my ($env,@argv)=@_; my $n=++$run_number; my $out="$work/run-$n.out"; my $err="$work/run-$n.err";
    my $pid=fork(); die unless defined $pid;
    if (!$pid) {
        @ENV{keys %$env}=values %$env;
        open STDOUT,'>',$out or POSIX::_exit(125);
        open STDERR,'>',$err or POSIX::_exit(125);
        open STDIN,'<','/dev/null' or POSIX::_exit(125);
        exec @argv or POSIX::_exit(126);
    }
    waitpid($pid,0); return ($?,bytes($out),bytes($err));
}
sub shell {my ($root,$script,%env)=@_; return command({REPO=>$repo,PROJECT=>$root,%env},'/bin/bash','-c',$script)}
sub restart_resolve {
    my ($root,$refs)=@_; my $path="$work/restart-refs.json"; put($path,$json->encode($refs));
    my ($rc,$out,$err)=command({},$^X,__FILE__,$repo,$work,'resolve',"$root\n$path");
    is($rc,0,'fresh interpreter resolves retained references') or diag $err;
    return eval {$json->decode($out)};
}
sub directory_syncs {
    my ($code)=@_; my @synced; my $sync=\&IO::Handle::sync;
    no warnings 'redefine';
    local *IO::Handle::sync=sub {
        my ($h)=@_; my @s=stat($h);
        push @synced,[@s[0,1]] if @s && S_ISDIR($s[2]);
        return $sync->(@_);
    };
    $code->(); return \@synced;
}
sub sync_count {
    my ($synced,$path)=@_; my @s=stat($path);
    return scalar grep {$_->[0]==$s[0] && $_->[1]==$s[1]} @$synced;
}

# Internal child modes never produce a second TAP plan.
if (($mode//'') eq 'resolve') {
    my ($root,$path)=split /\n/,$argument,2;
    my $refs=$json->decode(bytes($path));
    print $json->encode([map {resolved($root,$_)} @$refs]);
    exit 0;
}
if (($mode//'') eq 'file-limit') {
    $SIG{XFSZ}='IGNORE';
    my ($root,$text)=split /\n/,$argument,2;
    my $ok=eval {save($root,$text,target_id=>'new-child'); 1};
    exit($ok ? 91 : 0);
}
if (($mode//'') eq 'full-retry') {
    no warnings 'redefine';
    my $read=\&Loomy::ContentPolicy::_read;
    local *Loomy::ContentPolicy::_read=sub {die "full store read again\n" if $_[0] eq $store_name; $read->(@_)};
    local *Loomy::ContentPolicy::_compact_label_bytes=sub {die "full store compacted again\n"};
    local *Loomy::ContentPolicy::_atomic=sub {die "full store rewritten again\n"};
    my $ok=eval {save($argument,'Cold overflow',target_id=>'cold-overflow'); 1};
    exit(!$ok && $@ eq "display context full; label not saved\n" ? 0 : 92);
}

# Prohibited commands are inert, recorded test failures if a code path reaches one.
my $deny_bin="$work/deny-bin"; make_path($deny_bin,{mode=>0700});
for my $name (qw(curl wget gh pgrep tmux claude codex)) {
    put("$deny_bin/$name",'#!/bin/sh'."\n".'printf "%s\n" "$0" >>"$STORE_FORBIDDEN_LOG"'."\nexit 97\n",0700);
}
put("$deny_bin/git",<<'SH',0700);
#!/bin/bash
# The runtime-path helper puts its hardening -c options before -C.
while [[ "${1:-}" == -c ]]; do shift 2; done
if [[ $# == 6 && "$1" == -C && "$3" == rev-parse && "$4" == --path-format=absolute && "$5" == --git-common-dir && "$6" == --show-toplevel ]] &&
   [[ "$2" == "${STORE_GIT_OWNER:-}" || "$2" == "${STORE_GIT_WORKTREE:-}" ]]; then
  exec /usr/bin/git "$@"
fi
# The leak barrier reads the index (read-only) of the registered owner.
if [[ $# == 5 && "$1" == -C && "$3" == ls-files && "$4" == -s && "$5" == -z && "$2" == "${STORE_GIT_OWNER:-}" ]]; then
  exec /usr/bin/git "$@"
fi
printf '%s\n' "$0" >>"$STORE_FORBIDDEN_LOG"
exit 97
SH
$ENV{STORE_FORBIDDEN_LOG}="$work/forbidden.log";
$ENV{PATH}="$deny_bin:/usr/bin:/bin:/usr/sbin:/sbin";
$ENV{LOOMY_CLI_MANAGED}=1;
delete @ENV{qw(LOOMY_NATIVE_NOW LOOMY_FIXTURE_NOW LOOMY_JOURNAL_TASKS LOOMY_JOURNAL_CONTENT LOOMY_CONTENT_PROJECT)};

my $stable=project('stable');
my $ref=save($stable,'Stable title'); my $first_bytes=bytes(file($stable));
my $same=1; my $begin=Time::HiRes::time;
for (1..10000) {my $next=save($stable,'Stable title'); $same=0 if $json->encode($next) ne $json->encode($ref)}
ok($same,'10,000 identical direct saves return the first scoped reference');
is(bytes(file($stable)),$first_bytes,'10,000 identical direct saves add zero bytes');
is(scalar(rows($stable)),1,'idempotence creates exactly one record');
is_deeply([sort keys %$ref],[sort qw(version project_id target_kind target_id attempt_id label_id)],'references keep exactly the six scoped fields');
diag(sprintf('10,000 public save transactions: %.2f s',Time::HiRes::time-$begin));
is_deeply(save($stable," \e[31mStable title\e[0m\n\x{202e}"),$ref,'idempotence compares the sanitized label');
my @different;
for my $case ([text=>'Changed title'],[target_kind=>'delegation'],[target_id=>'agent2'],[attempt_id=>'attempt2'],[source=>'explicit-lead']) {
    my %change=@$case; my $text=delete($change{text})//'Stable title';
    my $next=save($stable,$text,%change); push @different,$next;
    isnt($next->{label_id},$ref->{label_id},"$case->[0] distinguishes a new label");
    ok(resolved($stable,$ref),'earlier reference remains resolvable after distinct save');
}
my $last=save($stable,'Changed again');
is(resolved($stable,$last)->{supersedes},$different[0]{label_id},'supersedes follows the latest record of the same scope/source/attempt');
my $back=save($stable,'Stable title');
isnt($back->{label_id},$ref->{label_id},'returning to older text creates a new immutable history entry');
is(resolved($stable,$back)->{supersedes},$last->{label_id},'returning text supersedes the current label without retargeting old references');
my $other=project('other-project'); my $other_id='p'.('b'x64);
put("$other/.loomy/project-id","$other_id\n");
my $other_ref=save($other,'Stable title',project_id=>$other_id);
ok(!resolved($other,$ref) && !resolved($stable,$other_ref),'same values in another project cannot resolve a cross-project reference');
{
    my $root=project('no-grant',label_sources=>'none');
    my $before=manifest($root);
    local $ENV{LOOMY_JOURNAL_CONTENT}='legacy-excerpts'; local $ENV{LOOMY_CONTENT_PROJECT}=$root;
    denied('a capture request and bound environment cannot create a label grant',sub {save($root,'UNGRANTED_PRIVATE_LABEL')});
    is_deeply(manifest($root),$before,'denied label capture changes no policy, store, identity, lock or historical bytes');
}

for my $n (95,96,97) {
    my $u=save($stable,'界'x$n,target_id=>"graphemes$n");
    is(resolved($stable,$u)->{text},'界'x($n>96?96:$n),"Unicode grapheme boundary $n is exact");
}
for my $n (383,384) {
    my $text='a'.("\x{301}"x191).($n==384?'b':'');
    my $u=save($stable,$text,target_id=>"bytes$n");
    is(length(encode('UTF-8',resolved($stable,$u)->{text})),$n,"Unicode label accepts $n bytes without splitting a grapheme");
}
denied('385-byte initial grapheme is unavailable',sub {save($stable,'a'.("\x{301}"x192),target_id=>'bytes385')});
for my $bad (' leading','trailing ','has/slash','日本語','x'x41) {
    denied('invalid Codex component is rejected rather than repaired',sub {save($stable,$bad,source=>'codex-nickname',target_id=>'codex-invalid')});
}
my $codex=save($stable,'A'x40,source=>'codex-nickname',target_id=>'codex-valid');
is(resolved($stable,$codex)->{text},'A'x40,'40-character Codex component remains exact');

# A measured multibyte record has the same encoded width across roots/restarts.
for my $delta (-1,0,1) {
    my $root=project("cap-$delta"); save($root,'界'); my $width=length(bytes(file($root)));
    unlink file($root) or die;
    conf($root,label_sources=>'claude-description',label_store_max_bytes=>$width+$delta);
    my $ok=eval {save($root,'界'); 1};
    is($ok?1:0,$delta>=0?1:0,"cap $delta bytes around a complete record");
    cmp_ok(length(bytes(file($root))),'<=',$width+$delta,'the byte cap is never crossed');
    if ($ok) {my $saved=(rows($root))[0]; is_deeply(save($root,'界'),Loomy::ContentPolicy::label_ref($saved),'equal save succeeds even when no second record fits')}
    else {is(Loomy::ContentPolicy::label_health($root),'full','capacity failure persists beyond the failed call')}
}

sub pressure_fixture {
    my ($name)=@_; my $root=project($name);
    my $a=save($root,'Old title'); my $b=save($root,'New title');
    my $c=save($root,'Old title',target_id=>'agent2');
    my @records=rows($root); my $distinct={%{$records[0]},label_id=>'l'.('d'x32)};
    my $conflict={%{$records[1]},text=>'Same ID, later immutable row'};
    my @distinct=(@records,$distinct,$conflict);
    my $spaced=JSON::PP->new->utf8->canonical->space_after;
    my $opaque="not JSON\n[]\n".('x'x4097)."\n{\"unknown\":\"OLD_OPAQUE_CANARY\"}\n";
    my $raw=join('',map {$spaced->encode($_)."\n"} @distinct).$opaque;
    $raw.=join('',map {$spaced->encode($records[0])."\n"} 1..80);
    put(file($root),$raw);
    my @refs=map {Loomy::ContentPolicy::label_ref($_)} @distinct;
    my @before=map {resolved($root,$_)} @refs;
    conf($root,label_sources=>'claude-description',label_store_max_bytes=>14000);
    return ($root,\@distinct,\@refs,\@before,$opaque,$raw);
}
my ($compact,$distinct,$refs,$resolved_before,$opaque,$raw)=pressure_fixture('compact');
my %carriers;
make_path("$compact/.loomy/logs/archive",{mode=>0700});
for my $name ('events.jsonl','archive/events-retained.jsonl','receipts-v1.jsonl','private-results-v1.jsonl') {
    my $p="$compact/.loomy/logs/$name"; my $payload=$json->encode({label_refs=>$refs})."\n";
    put($p,$payload); $carriers{$p}=$payload;
}
my $new_ref=save($compact,'Fresh title',target_id=>'new-child');
ok($new_ref,'pressure compaction permits a distinct save when lossless canonical bytes fit');
cmp_ok(length(bytes(file($compact))),'<',length($raw),'pressure removes duplicate and canonical encoding overhead');
cmp_ok(length(bytes(file($compact))),'<=',14000,'compaction and new record remain within the original cap');
like(bytes(file($compact)),qr/\Q$opaque\E/,'malformed and opaque historical bytes are retained verbatim');
is_deeply([map {resolved($compact,$_)} @$refs],$resolved_before,'every distinct preexisting reference preserves its exact resolution');
my %full_records=map {$json->encode($_)=>1} rows($compact);
ok(!grep({!$full_records{$json->encode($_)}} @$distinct),'every semantically distinct full record survives, including repeated IDs');
is(scalar(rows($compact)),@$distinct+1,'only identical full duplicate records are removed');
is_deeply(save($compact,'Old title'),$refs->[0],'keeping the last duplicate preserves the latest-label meaning');
is_deeply(restart_resolve($compact,$refs),$resolved_before,'cold restart preserves all old label resolutions and supersedes');
is_deeply({map {$_=>bytes($_)} keys %carriers},\%carriers,'journal/archive/receipt/result reference carriers are unchanged');
my @new_names=grep {/\.(?:bak|compact|tmp)|backup/} keys %{manifest("$compact/.loomy/logs")};
is_deeply(\@new_names,[],'successful compaction leaves no backup, staging generation or temporary file');

# Distinct native-agent scopes still exhaust the true 1 MiB store. No GC is allowed.
my $hard=project('unique-agent-pressure'); my $hard_ref=save($hard,'a',target_id=>'agent0000');
my $base=(rows($hard))[0]; my $one=length($json->encode($base)."\n");
my $count=int(1048576/$one); my $padding=1048576-$count*$one; my $hard_raw=''; my @hard_refs;
for my $i (0..$count-1) {
    my $extra=$padding>95?95:$padding; $padding-=$extra;
    my $row={%$base,target_id=>sprintf('agent%04d',$i),label_id=>'l'.sprintf('%032x',$i+1),text=>'a'x(1+$extra)};
    push @hard_refs,Loomy::ContentPolicy::label_ref($row);
    $hard_raw.=$json->encode($row)."\n";
}
is($padding,0,'true-cap padding fits valid bounded labels');
put(file($hard),$hard_raw);
is(length($hard_raw),1048576,'unique-agent corpus fills exactly the unchanged 1 MiB cap');
my $previous=$hard_refs[-1];
denied('distinct-agent exhaustion visibly refuses a direct save',sub {save($hard,'Unique new agent',target_id=>'overflow')});
is(bytes(file($hard)),$hard_raw,'lossless compaction cannot discard unique labels to make room');
is(Loomy::ContentPolicy::label_health($hard),'full','distinct-agent exhaustion persists a truthful health fact');
{
    my $before=manifest($hard); my ($compactions,$body_reads,$rewrites)=(0,0,0);
    my $compact=\&Loomy::ContentPolicy::_compact_label_bytes;
    my $read=\&Loomy::ContentPolicy::_read; my $atomic=\&Loomy::ContentPolicy::_atomic;
    my $start=Time::HiRes::time;
    {
        no warnings 'redefine';
        local *Loomy::ContentPolicy::_compact_label_bytes=sub {$compactions++; $compact->(@_)};
        local *Loomy::ContentPolicy::_read=sub {$body_reads++ if $_[0] eq $store_name; $read->(@_)};
        local *Loomy::ContentPolicy::_atomic=sub {$rewrites++; $atomic->(@_)};
        for my $n (1..8) {
            denied("memoized exhaustion refuses distinct attempt $n",sub {save($hard,"Overflow $n",target_id=>"overflow$n")});
        }
    }
    my $average=(Time::HiRes::time-$start)/8;
    is_deeply([$compactions,$body_reads,$rewrites],[0,0,0],'unchanged full store skips compaction, full-body reads and every rewrite');
    is_deeply(manifest($hard),$before,'repeated distinct failed saves change zero retained bytes, inodes or mtimes');
    cmp_ok($average,'<',0.1,'memoized failed saves average less than the native 100 ms lock retry window');
    diag(sprintf('unchanged 1 MiB full store: eight distinct failures average %.3f ms',1000*$average));
    my ($rc,undef,$err)=command({},$^X,__FILE__,$repo,$work,'full-retry',$hard);
    is($rc,0,'a cold interpreter reuses the full-store fact without compaction or rewriting') or diag $err;
    is_deeply(manifest($hard),$before,'cold full-store retry leaves all retained objects unchanged');
}
for my $change (qw(inode mtime size)) {
    my $path=file($hard);
    if ($change eq 'inode') {put("$path.replacement",bytes($path)); rename "$path.replacement",$path or die}
    elsif ($change eq 'mtime') {
        my @s=Time::HiRes::stat($path);
        Time::HiRes::utime($s[8],$s[9]+2,$path)==1 or die;
    } else {truncate $path,length(bytes($path))-1 or die}
    my $compactions=0; my $compact=\&Loomy::ContentPolicy::_compact_label_bytes;
    {
        no warnings 'redefine';
        local *Loomy::ContentPolicy::_compact_label_bytes=sub {$compactions++; $compact->(@_)};
        denied("$change change retries a genuinely changed full store",sub {save($hard,'Changed store overflow',target_id=>"$change-overflow")});
    }
    is($compactions,1,"$change invalidates the persisted compaction signature");
}
my $writer=Loomy::LiveState::content_writer($hard);
my $retained=Loomy::LiveState::content_label($writer,'agent',$previous->{target_id},'attempt1','claude-description','Replacement');
is_deeply($retained,$previous,'native relabel failure preserves the previous scoped reference');
is_deeply([map {resolved($hard,$_)} @hard_refs[0,int($count/2),$count-1]],
    [map {my $r=$_; (grep {$_->{label_id} eq $r->{label_id}} rows($hard))[0]} @hard_refs[0,int($count/2),$count-1]],'active, paused and old distinct-agent references remain available at exhaustion');

for my $recovery (qw(smaller-record larger-cap)) {
    my $root=project("full-recovery-$recovery"); my $old_ref=save($root,'a');
    my $raw=bytes(file($root)); my $base=(rows($root))[0];
    my $next_width=length($json->encode({%$base,target_id=>'compact'})."\n");
    my $cap=$recovery eq 'smaller-record' ? length($raw)+$next_width : length($raw);
    put(file($root),$raw x 8);
    conf($root,label_sources=>'claude-description',label_store_max_bytes=>$cap);
    denied("$recovery fixture records unsuccessful compaction",sub {save($root,'x'x96,target_id=>'compact')});
    my $after_failure=bytes(file($root));
    conf($root,label_sources=>'claude-description',label_store_max_bytes=>length($raw)+$next_width) if $recovery eq 'larger-cap';
    my $next=save($root,'b',target_id=>'compact');
    ok($next,"$recovery can retry compaction successfully despite the cached failure");
    cmp_ok(length(bytes(file($root))),'<',length($after_failure),"$recovery commits the lossless compacted store");
    ok(resolved($root,$old_ref),"$recovery preserves the earlier scoped reference");
    ok(!-e "$root/.loomy/logs/display-context-full","$recovery removes the stale full fact after success");
    is(Loomy::ContentPolicy::label_health($root),'ok',"$recovery restores truthful health");
}
{
    my $root=project('full-fact-clear'); my $old_ref=save($root,'Retained title');
    my $before=bytes(file($root));
    put("$root/.loomy/logs/display-context-full","display context full; label not saved\n");
    is_deeply(save($root,'Retained title'),$old_ref,'idempotent success also clears a legacy full fact');
    is(bytes(file($root)),$before,'clearing a legacy fact adds no duplicate label');
    ok(!-e "$root/.loomy/logs/display-context-full",'idempotent success removes the full fact');
    put("$root/.loomy/logs/display-context-full","display context full; label not saved\n");
    ok(save($root,'Append succeeds',target_id=>'agent2'),'ordinary append succeeds after a stale full fact');
    is(Loomy::ContentPolicy::label_health($root),'ok','ordinary append clears the full fact');
}

# Group-writable runtime objects are refused (R1 private-group directory rule, 0600 files); the refusal never chmods them.
for my $file_mode (0660,0664) {
    my $root=project(sprintf('shared-mode-%o',$file_mode)); my $old_ref=save($root,'Shared title');
    chmod 0775,"$root/.loomy","$root/.loomy/logs" or die;
    my @shared=(file($root),"$root/.loomy/project-id",map {"$root/.loomy/logs/$_"} qw(content-policy.conf content-policy.lock display-context.lock));
    chmod $file_mode,@shared or die;
    denied(sprintf('group-writable %04o files and 0775 directories refuse saving',$file_mode),sub {save($root,'Shared append',target_id=>'agent2')});
    is(Loomy::ContentPolicy::policy_snapshot($root)->{valid},0,'read-only policy snapshot fails closed on the same modes');
    is_deeply([map {(stat($_))[2]&0777} @shared],[($file_mode)x@shared],'refusing shared files never chmods historical objects');
}
for my $part ('.loomy','.loomy/logs') {
    my $root=project($part eq '.loomy' ? 'world-parent' : 'world-logs');
    chmod 0777,"$root/$part" or die;
    denied("world-writable $part refuses label saving",sub {save($root,'Unsafe title')});
    ok(!-e file($root),"world-writable $part creates no label store");
}
{
    my $root=project('world-file'); my $old_ref=save($root,'Old title'); my $before=bytes(file($root));
    chmod 0666,file($root) or die;
    denied('world-writable regular label store is rejected',sub {save($root,'Unsafe append')});
    is(bytes(file($root)),$before,'world-writable rejection leaves existing store bytes unchanged');
}

# Directory durability uses the pinned parent handles for every final entry.
{
    my $root="$work/directory-creates"; make_path("$root/.loomy",{mode=>0700});
    my $synced=directory_syncs(sub {Loomy::ContentPolicy::with_policy($root,sub {1})});
    is(sync_count($synced,"$root/.loomy"),2,'project identity and logs directory creation each sync the pinned .loomy parent');
    is(sync_count($synced,"$root/.loomy/logs"),1,'new policy lock syncs its pinned logs parent');
}
{
    my $root=project('directory-label-create');
    my $synced=directory_syncs(sub {save($root,'First durable title')});
    is(sync_count($synced,"$root/.loomy/logs"),3,'both new locks and the first label append sync the pinned logs parent');
    my $width=length(bytes(file($root)));
    conf($root,label_sources=>'claude-description',label_store_max_bytes=>$width);
    $synced=directory_syncs(sub {denied('capacity failure creates a durable full fact',sub {save($root,'Overflow',target_id=>'agent2')})});
    is(sync_count($synced,"$root/.loomy/logs"),1,'atomic full-fact rename syncs the pinned parent');
}
{
    my ($root)=pressure_fixture('directory-compact');
    put("$root/.loomy/logs/display-context-full","display context full; label not saved\n");
    my $synced=directory_syncs(sub {save($root,'Fresh title',target_id=>'new-child')});
    is(sync_count($synced,"$root/.loomy/logs"),2,'store replacement and full-fact removal each sync the pinned parent');
}

# Real concurrent appends/relabels are acknowledged only after each save succeeds.
my ($concurrent)=pressure_fixture('concurrent'); conf($concurrent,label_sources=>'claude-description',label_store_max_bytes=>24000);
my @children;
for my $i (1..4) {
    my $pid=fork(); die unless defined $pid;
    if (!$pid) {
        my @ack; my $ok=eval {
            for my $n (1..4) {push @ack,save($concurrent,"Worker $i update $n",target_id=>($n%2?'shared':"worker$i"))}
            put("$work/ack-$i.json",$json->encode(\@ack)); 1;
        };
        POSIX::_exit($ok?0:1);
    }
    push @children,$pid;
}
my $status=0; for (@children) {waitpid($_,0); $status|=$?}
is($status,0,'concurrent pressure compaction, append and relabel transactions all finish');
my @ack=map {@{$json->decode(bytes("$work/ack-$_.json")||'[]')}} 1..4;
is(scalar(@ack),16,'all sixteen successful concurrent saves are acknowledged');
ok(!grep({!resolved($concurrent,$_)} @ack),'every acknowledged concurrent reference resolves');
my %concurrent_ids=map {$_->{label_id}=>1} rows($concurrent);
ok(!grep({length($_->{supersedes}) && !$concurrent_ids{$_->{supersedes}}} rows($concurrent)),
    'every supersedes edge still points to a retained record after concurrent relabels');

# Fault injection uses existing filesystem/IO seams, never production hooks.
for my $fault (qw(flush sync)) {
    my ($root,undef,$old_refs,$old_resolution,undef,$old)=pressure_fixture("fault-$fault");
    my $hit=0; my $method=$fault eq 'flush' ? \&IO::Handle::flush : \&IO::Handle::sync;
    my $replacement=sub {
        my ($h)=@_; my @s=stat($h);
        my @stage=lstat(".$store_name.compact");
        if (!$hit && @s && @stage && $s[0]==$stage[0] && $s[1]==$stage[1]) {$hit++; return 0}
        return $method->(@_);
    };
    {no warnings 'redefine'; no strict 'refs'; local *{"IO::Handle::$fault"}=$replacement;
        denied("$fault failure refuses the compacted transaction",sub {save($root,'Fresh title',target_id=>'new-child')});
    }
    is($hit,1,"$fault fault reaches the actual compacted file IO");
    is(bytes(file($root)),$old,"$fault failure preserves the original store bytes");
    is_deeply([map {resolved($root,$_)} @$old_refs],$old_resolution,"$fault failure loses no acknowledged reference");
    ok(save($root,'Fresh title',target_id=>'new-child'),"save recovers after $fault failure");
}
{
    my ($root,undef,$old_refs,$old_resolution,undef,$old)=pressure_fixture('short-write');
    my ($rc,undef,$err)=command({},'/bin/bash','-c','ulimit -f 1; exec "$@"','store-file-limit',
        $^X,__FILE__,$repo,$work,'file-limit',"$root\nFresh title");
    is($rc,0,'real file-size ceiling rejects a partial compacted write') or diag $err;
    is(bytes(file($root)),$old,'partial/full-storage write cannot replace acknowledged history');
    is_deeply([map {resolved($root,$_)} @$old_refs],$old_resolution,'file-size failure preserves every old reference');
    ok(save($root,'Fresh title',target_id=>'new-child'),'save recovers after file-size ceiling is removed');
}
{
    my ($root,undef,$old_refs,$old_resolution,undef,$old)=pressure_fixture('crash');
    pipe(my $ready,my $send) or die;
    my $pid=fork(); die unless defined $pid;
    if (!$pid) {
        close $ready;
        no warnings 'redefine'; my $sync=\&IO::Handle::sync;
        local *IO::Handle::sync=sub {
            my ($h)=@_; my @s=stat($h);
            if (@s && $s[7]>1000) {syswrite $send,"R"; close $send; kill 'STOP',$$}
            return $sync->(@_);
        };
        eval {save($root,'Fresh title',target_id=>'new-child')}; POSIX::_exit(93);
    }
    close $send;
    local $SIG{ALRM}=sub {kill 'KILL',$pid; die "crash barrier timed out\n"}; alarm 10;
    my $n=sysread($ready,my $signal,1); alarm 0;
    is($n,1,'crash barrier observes a fully written sibling before commit');
    kill 'KILL',$pid; waitpid($pid,0);
    is(bytes(file($root)),$old,'crash before rename preserves original bytes');
    is_deeply([map {resolved($root,$_)} @$old_refs],$old_resolution,'crash loses no acknowledged reference');
    my @stages=glob "$root/.loomy/logs/.$store_name*";
    is(scalar(@stages),1,'crash retains at most the one bounded private staging file');
    is((stat($stages[0]))[2]&0777,0600,'crash staging file is private');
    cmp_ok(-s $stages[0],'<=',1048576,'crash stage respects the unchanged hard cap');
    ok(save($root,'Fresh title',target_id=>'new-child'),'next pressure operation recovers from an owned crash stage');
    is_deeply([glob "$root/.loomy/logs/.$store_name*"],[],'recovery leaves no accumulating staging generations');
}
for my $tool (qw(claude codex)) {
    my $root=project("native-$tool"); my $sources="$work/native-$tool-sources";
    my %clock=(LOOMY_NATIVE_NOW=>1791853207,LOOMY_FIXTURE_NOW=>1791853200);
    my @args=$tool eq 'claude' ? ('app',1) : ($$);
    my ($rc,$out,$err)=command(\%clock,$^X,"$repo/tests/fixtures/$tool-native.pl",'seed',$root,$sources,@args);
    is($rc,0,"$tool native fixture seeds only synthetic local sources") or diag $err;
    ($rc,$out,$err)=command(\%clock,$^X,"$repo/scripts/lib/$tool-native.pl",$root,$sources);
    is($rc,0,"$tool native collector captures granted label components") or diag $err;
    my $before=bytes(file($root));
    ok(length($before)>0,"$tool native source has authorized label records");
    my $all_ok=1;
    for (1..4) {
        ($rc,$out,$err)=command(\%clock,$^X,"$repo/scripts/lib/$tool-native.pl",$root,$sources);
        $all_ok=0 if $rc;
    }
    ok($all_ok,"$tool unchanged native polls and cold restarts succeed");
    is(bytes(file($root)),$before,"$tool unchanged native polls add zero label bytes");
}
for my $object (qw(symlink hardlink fifo directory public-mode)) {
    my ($root,undef,$old_refs,undef,undef,$old)=pressure_fixture("unsafe-$object");
    my $path="$root/.loomy/logs/.$store_name.compact"; my $outside="$work/outside-$object";
    put($outside,'OUTSIDE_UNCHANGED');
    if ($object eq 'symlink') {symlink $outside,$path or die}
    elsif ($object eq 'hardlink') {link $outside,$path or die}
    elsif ($object eq 'fifo') {POSIX::mkfifo($path,0600) or die}
    elsif ($object eq 'directory') {mkdir $path,0700 or die}
    else {put($path,'UNSAFE_STAGE',0666)}
    denied("$object compact stage is refused without following it",sub {save($root,'Fresh title',target_id=>'new-child')});
    is(bytes(file($root)),$old,"$object failure preserves original history");
    is(bytes($outside),'OUTSIDE_UNCHANGED',"$object failure cannot alter an outside object");
    ok(!grep({!resolved($root,$_)} @$old_refs),"$object failure retains all reference meanings");
}
{
    my ($root,undef,$old_refs,undef,undef,$old)=pressure_fixture('replace-race');
    my $stat=\&Loomy::ContentPolicy::_private_stat; my $hit=0;
    {
        no warnings 'redefine';
        local *Loomy::ContentPolicy::_private_stat=sub {
            if (!$hit && $_[0] eq ".$store_name.compact" && -e $_[0]) {
                $hit=1; put("$root/.loomy/logs/replaced-stage",'RACE_CANARY');
                rename "$root/.loomy/logs/replaced-stage","$root/.loomy/logs/.$store_name.compact" or die;
            }
            return $stat->(@_);
        };
        denied('compact stage substitution before the final lstat refuses the save',sub {save($root,'Fresh title',target_id=>'new-child')});
    }
    is($hit,1,'race injection replaces the real transaction stage');
    is(bytes(file($root)),$old,'stage inode race cannot replace acknowledged history');
    is(bytes("$root/.loomy/logs/.$store_name.compact"),'RACE_CANARY','failed cleanup leaves an attacker-substituted stage untouched');
    ok(!grep({!resolved($root,$_)} @$old_refs),'stage inode race preserves all old references');
}

# Observe actual rewrite siblings at rename, through test-only shell/Perl wrappers.
my $capture_bin="$work/capture-bin"; make_path($capture_bin,{mode=>0700});
put("$capture_bin/mv",<<'SH',0700);
#!/bin/bash
set -eu
for arg in "$@"; do
  case "$arg" in
    */.skills.lock.*|*/failover.*)
      if [[ -f "$arg" && ! -L "$arg" ]]; then
        cp "$arg" "$STORE_CAPTURE_DIR/$(basename "$arg").capture"
      fi ;;
  esac
done
exec /bin/mv "$@"
SH
put("$capture_bin/perl",<<'PERL',0700);
#!/usr/bin/perl
use strict;
use warnings;
for my $value (values %ENV,@ARGV) {
    if (defined($value) && $value =~ /PRIVATE_(?:NEW_REASON|INJECTED|SUGGEST)_CANARY/) {
        open my $log,'>>',$ENV{STORE_FORBIDDEN_LOG} or die;
        print {$log} "raw skill content escaped to Perl argv/environment\n";
        exit 98;
    }
}
my $probe=q{
BEGIN {
    *CORE::GLOBAL::rename=sub ($$) {
        my ($from,$to)=@_;
        if (defined($ENV{STORE_CAPTURE_DIR}) && $from =~ m{(?:\A|/)(\.skills\.lock\.[^/]+|failover\.[^/]+)\z} && -f $from && !-l $from) {
            my $name=$1;
            open my $in,'<',$from or die "test capture read failed\n";
            open my $out,'>',"$ENV{STORE_CAPTURE_DIR}/$name.capture" or die "test capture write failed\n";
            binmode $in; binmode $out;
            while (1) {my $n=read($in,my $chunk,8192); die unless defined $n; last unless $n; print {$out} $chunk or die}
            close $in or die; close $out or die;
        }
        return CORE::rename($from,$to);
    };
}
};
if (@ARGV>=2 && $ARGV[0] eq '-e') {$ARGV[1]=$probe.$ARGV[1]}
exec '/usr/bin/perl',@ARGV or die "test Perl launch failed\n";
PERL
$ENV{PATH}="$capture_bin:$ENV{PATH}";
my $catalog=bytes("$repo/catalog/skills.conf");
sub catalog_identity {
    my ($name)=@_; my ($row)=grep {/\A\Q$name\E\|/} split /\n/,$catalog;
    die "catalog fixture absent: $name" unless $row;
    return [split /\|/,$row,-1];
}
sub legacy_skill {
    my ($name,$reason,$analysis)=@_; my $id=catalog_identity($name);
    return join('|',@$id[0..4],'2026-10-01',$reason,$analysis);
}
sub skill_root {
    my ($name)=@_; my $root=project($name,label_sources=>'none');
    put("$root/.loomy/brief.md","---\nai_mode: SOLO\nai_lead: codex\ntype: local\n---\n");
    put("$root/.loomy/skills.lock",join("\n",
        legacy_skill('openai-docs','task #42: PRIVATE_REASON_CANARY','3 script(s) · network yes · deletes files no · runs commands yes · credentials'),
        legacy_skill('playwright','PRIVATE_UNRELATED_REASON_CANARY','PRIVATE_ANALYSIS_CANARY'),
        legacy_skill('pdf','added by the user','0 script(s) · network no · deletes files no · runs commands no'))."\n");
    make_path("$root/captures",{mode=>0700}); return $root;
}
my $skill_setup=<<'SH';
set -euo pipefail
source "$REPO/scripts/lib/i18n.sh"
ai_journal_write() { printf '%s\n' "$2" >>"$PROJECT/journal-inputs.jsonl"; }
source "$REPO/scripts/lib/skills.sh"
_sk_fetch() {
  printf '%s|%s|%s\n' "$1" "$2" "$3" >>"$PROJECT/fetches.log"
  mkdir -p "$4"
  printf '%s\n' '# Synthetic offline skill' >"$4/SKILL.md"
  printf '%s\n' 'fetch("https://invalid.example")' >"$4/a.js"
}
SH
sub typed_skills {
    my ($raw,$label)=@_; my @rows=grep {length} split /\n/,$raw; my $closed=@rows>0;
    for my $row (@rows) {
        my @v=split /\|/,$row,-1;
        $closed=0 if @v!=13;
        next if @v!=13;
        $closed=0 unless $v[6] =~ /\A(?:user|project|task:[1-9][0-9]*|legacy|unknown)\z/
            && $v[7] =~ /\A(?:scanned|legacy|unknown)\z/ && $v[8] =~ /\A(?:0|[1-9][0-9]*|unknown)\z/
            && !grep {!/\A(?:yes|no|unknown)\z/} @v[9..12];
    }
    ok($closed,"$label contains only closed typed rows");
    unlike($raw,qr/PRIVATE_[A-Z_]+_CANARY/,"$label contains no old reason/analysis canary");
    return [map {[split /\|/,$_,-1]} @rows];
}
sub check_skill_operation {
    my ($name,$body,$expected)=@_; my $root=skill_root("skill-$name");
    my $policy=bytes("$root/.loomy/logs/content-policy.conf");
    my ($rc,$out,$err)=shell($root,$skill_setup.$body,STORE_CAPTURE_DIR=>"$root/captures");
    is($rc,0,"offline $name operation succeeds") or diag $out.$err;
    my $typed=typed_skills(bytes("$root/.loomy/skills.lock"),"$name final lock");
    my %typed=map {$_->[0]=>$_} @$typed;
    is_deeply([sort keys %typed],[sort @$expected],"$name retains exactly the expected catalog skills");
    for my $n (@$expected) {
        is_deeply([@{$typed{$n}}[0..4]],[@{catalog_identity($n)}[0..4]],"$name preserves $n catalog identity");
    }
    if ($typed{'openai-docs'} && $name eq 'remove') {
        is_deeply([@{$typed{'openai-docs'}}[6..12]],['task:42','legacy',3,qw(yes no yes yes)],"$name preserves task identity and useful legacy analysis facts");
    }
    my @captures=(glob("$root/captures/*"),glob("$root/captures/.*.capture"));
    ok(@captures>0,"$name exposes an actual replacement temp for inspection");
    typed_skills(bytes($_),"$name temp") for @captures;
    is(bytes("$root/.loomy/logs/content-policy.conf"),$policy,"$name creates no content grant or policy mutation");
    unlike(bytes("$root/journal-inputs.jsonl"),qr/PRIVATE_/,"$name journals no legacy prose");
    return ($root,$typed);
}
my $readonly=skill_root('skill-readonly'); my $readonly_manifest=manifest($readonly);
my ($read_rc,$read_out,$read_err)=shell($readonly,$skill_setup.'skills_lock_line "$PROJECT" openai-docs; skills_updates "$PROJECT"');
is($read_rc,0,'legacy skill lock remains locally readable');
like($read_out,qr/PRIVATE_REASON_CANARY/,'legacy reason stays readable before an explicit operation');
is_deeply(manifest($readonly),$readonly_manifest,'source/read/update-check performs no automatic historical conversion');
for my $lang (qw(en fr)) {
    my ($rc,$out,$err)=command({LOOMY_LANG=>$lang,LOOMY_UI_LANG=>$lang},'/bin/bash',"$repo/scripts/loomy-skills.sh",'--root',$readonly,'list');
    is($rc,0,"$lang direct CLI can read a historical prose lock");
    like($out.$err,qr/PRIVATE_REASON_CANARY/,"$lang local historical display remains readable before explicit adoption");
    is_deeply(manifest($readonly),$readonly_manifest,"$lang legacy display performs no automatic conversion");
}
check_skill_operation('manual','export reason=seed line=seed txt=seed; skills_install "$PROJECT" openai-docs $\'task #42: PRIVATE_NEW_REASON_CANARY\\nPRIVATE_INJECTED_CANARY\' force', [qw(openai-docs playwright pdf)]);
my ($typed_display)=check_skill_operation('remove','skills_remove "$PROJECT" pdf', [qw(openai-docs playwright)]);
check_skill_operation('update','skills_install "$PROJECT" openai-docs "$(skills_lock_line "$PROJECT" openai-docs | cut -d\'|\' -f7)" force',[qw(openai-docs playwright pdf)]);
my ($sync)=check_skill_operation('sync','skills_sync "$PROJECT"',[qw(openai-docs playwright pdf)]);
my @fetches=split /\n/,bytes("$sync/fetches.log");
for my $name (qw(openai-docs playwright pdf)) {
    my $id=catalog_identity($name);
    ok(grep({$_ eq join('|',@$id[1..3])} @fetches),"sync restores $name from the exact locked source/path/commit");
}
for my $lang (qw(en fr)) {
    my ($rc,$out,$err)=command({LOOMY_LANG=>$lang,LOOMY_UI_LANG=>$lang},'/bin/bash',"$repo/scripts/loomy-skills.sh",'--root',$typed_display,'list');
    is($rc,0,"$lang direct CLI displays typed skill rows");
    my $display=decode('UTF-8',$out.$err);
    like($display,qr/openai-docs.*(?:42|task)/s,"$lang skill display retains task identity");
    like($display,qr/3.*(?:script|fichier)/s,"$lang skill display retains script count");
    like($display,qr/openai.*Apache-2\.0/s,"$lang skill display retains catalog source and licence");
    unlike($display,qr/PRIVATE_|\|scanned\|/,"$lang typed skill display neither leaks old prose nor raw lock columns");
}
for my $operation (qw(update sync)) {
    my $root=skill_root("skill-cli-$operation");
    for my $name (qw(openai-docs playwright pdf)) {
        my $dir=$name eq 'pdf' ? '.claude/skills' : '.agents/skills';
        make_path("$root/$dir/$name",{mode=>0700});
        put("$root/$dir/$name/SKILL.md","# Already present synthetic skill\n");
    }
    if ($operation eq 'sync') {
        my $before=manifest($root);
        my ($rc,$out,$err)=shell($root,$skill_setup.'skills_sync "$PROJECT"');
        is($rc,0,'startup library sync succeeds when every skill folder is already present');
        is_deeply(manifest($root),$before,'startup library sync performs no historical metadata conversion');
    }
    my $policy=bytes("$root/.loomy/logs/content-policy.conf");
    my ($rc,$out,$err)=command({STORE_CAPTURE_DIR=>"$root/captures"},'/bin/bash',"$repo/scripts/loomy-skills.sh",'--root',$root,$operation);
    is($rc,0,"direct CLI $operation succeeds with no install work or network") or diag $out.$err;
    my $typed=typed_skills(bytes("$root/.loomy/skills.lock"),"CLI $operation no-op adoption");
    is(scalar(@$typed),3,"CLI $operation explicitly projects every retained legacy row even with no changed skill");
    my ($facts)=grep {$_->[0] eq 'openai-docs'} @$typed;
    is_deeply([@$facts[6..12]],['task:42','legacy',3,qw(yes no yes yes)],"CLI $operation retains legacy task and analysis meaning");
    is(bytes("$root/.loomy/logs/content-policy.conf"),$policy,"CLI $operation creates no grant");
    typed_skills(bytes($_),"CLI $operation actual temp") for (glob("$root/captures/*"),glob("$root/captures/.*.capture"));
}
for my $object (qw(symlink hardlink fifo malformed)) {
    my $root=skill_root("skill-unsafe-$object"); my $path="$root/.loomy/skills.lock";
    my $old=bytes($path); my $outside="$work/skill-outside-$object"; put($outside,$old);
    unlink $path or die;
    if ($object eq 'symlink') {symlink $outside,$path or die}
    elsif ($object eq 'hardlink') {link $outside,$path or die}
    elsif ($object eq 'fifo') {POSIX::mkfifo($path,0600) or die}
    else {put($path,$old."not-a-valid-catalog-identity|PRIVATE_MALFORMED_CANARY\n")}
    my $before=persistent_objects($root);
    my ($rc,$out,$err)=shell($root,$skill_setup.'skills_lock_rewrite "$PROJECT"');
    isnt($rc,0,"$object skill-lock rewrite fails closed");
    is_deeply(persistent_objects($root),$before,"$object skill-lock failure preserves old objects and leaves no new temp");
    is(bytes($outside),$old,"$object skill-lock failure cannot alter outside bytes");
}
{
    my $root=project('skill-suggestion',label_sources=>'none');
    my ($rc,$out,$err)=shell($root,$skill_setup.'export txt=seed; skills_suggest "$PROJECT" "playwright PRIVATE_SUGGEST_CANARY" 2');
    is($rc,0,'task-derived skill suggestion remains safe with an inherited exported local name');
    like($out,qr/(?:\A|\n)playwright(?:\n|\z)/,'stdin matcher preserves the task recommendation without passing the prose in argv');
}

my $failover_setup=<<'SH';
set -euo pipefail
source "$REPO/scripts/lib/i18n.sh"
source "$REPO/scripts/lib/usage.sh"
ai_quota() { :; }
ai_journal_write() { printf '{%s}\n' "$2" >>"$PROJECT/journal-inputs.jsonl"; }
source "$REPO/scripts/lib/failover.sh"
SH
sub state {
    my ($root,$label)=@_; my $raw=bytes("$root/.loomy/failover");
    my %state=map {split /=/,$_,2} grep {length} split /\n/,$raw;
    is_deeply([sort keys %state],[sort qw(master acting since reason_code quota_window used_percent resume_at manual)],"$label has exactly the eight typed state keys");
    unlike($raw,qr/PRIVATE_|\breason=/,"$label stores no old free-text reason");
    return \%state;
}
my $relay=project('relay',label_sources=>'none'); make_path("$relay/captures",{mode=>0700});
my $relay_policy=bytes("$relay/.loomy/logs/content-policy.conf");
my ($relay_rc,undef,$relay_err)=shell($relay,$failover_setup.<<'SH',STORE_CAPTURE_DIR=>"$relay/captures");
LF_QUOTA_WINDOW=5h; LF_USED_PERCENT=92
lf_start "$PROJECT" claude codex $'PRIVATE_REASON_CANARY\nPRIVATE_KEY=leak' 1999999999
SH
is($relay_rc,0,'new relay start succeeds offline') or diag $relay_err;
my $relay_state=state($relay,'new relay');
is_deeply([@$relay_state{qw(master acting reason_code quota_window used_percent resume_at manual)}],[qw(claude codex quota 5h),92,1999999999,0],'new relay preserves identity, quota and resume facts');
my @relay_captures=glob "$relay/captures/*"; ok(@relay_captures>0,'relay atomic replacement temp is inspected');
for my $temp (@relay_captures) {unlike(bytes($temp),qr/PRIVATE_|\breason=/,'relay temp contains only typed facts'); is((stat($temp))[2]&0777,0600,'relay temp is private')}
for my $lang (qw(en fr)) {
    my ($rc,$out,$err)=shell($relay,$failover_setup.'lf_get "$PROJECT" reason',LOOMY_LANG=>$lang,LOOMY_UI_LANG=>$lang);
    is($rc,0,"$lang relay reason display works");
    like($out,qr/5\s*h.*92\s*%/,"$lang relay display reconstructs quota window and used percent");
}
unlike(bytes("$relay/journal-inputs.jsonl"),qr/PRIVATE_|\breason"/,'relay journal input never includes raw reason');
is(bytes("$relay/.loomy/logs/content-policy.conf"),$relay_policy,'relay start creates no content grant');
for my $kind (qw(quota unknown)) {
    my $root=project("legacy-relay-$kind",label_sources=>'none'); make_path("$root/captures",{mode=>0700});
    my $reason=$kind eq 'quota' ? '5 h 92 %' : 'PRIVATE_LEGACY_REASON_CANARY';
    put("$root/.loomy/failover","master=claude\nacting=codex\nsince=2026-10-01T00:00:00Z\nreason=$reason\nresume_at=1999999999\nPRIVATE_EXTENSION=canary\n");
    my $before=manifest($root);
    my ($rc,$out,$err)=shell($root,$failover_setup.'lf_get "$PROJECT" reason');
    is($rc,0,"legacy $kind relay is locally readable");
    like($out,qr/\Q$reason\E/,"legacy $kind reason is available before mutation");
    is_deeply(manifest($root),$before,"legacy $kind read performs no startup conversion");
    ($rc,$out,$err)=shell($root,$failover_setup.'lf_mark_manual "$PROJECT"',STORE_CAPTURE_DIR=>"$root/captures");
    is($rc,0,"mark-manual rewrites legacy $kind relay");
    my $s=state($root,"manual $kind relay");
    is($s->{manual},1,'mark-manual persists the pin');
    is_deeply([@$s{qw(reason_code quota_window used_percent)}],$kind eq 'quota'?[qw(quota 5h),92]:[qw(unknown unknown null)],'mark-manual preserves only recognized quota facts');
    for my $temp (glob "$root/captures/*") {unlike(bytes($temp),qr/PRIVATE_|\breason=/,'manual temp never copies old prose or extension keys')}
}
for my $object (qw(symlink hardlink fifo oversized)) {
    my $root=project("relay-unsafe-$object",label_sources=>'none'); my $path="$root/.loomy/failover";
    my $old="master=claude\nacting=codex\nsince=2026-10-01T00:00:00Z\nreason=PRIVATE_UNSAFE_REASON_CANARY\nresume_at=1999999999\n";
    my $outside="$work/relay-outside-$object"; put($outside,$old);
    if ($object eq 'symlink') {symlink $outside,$path or die}
    elsif ($object eq 'hardlink') {link $outside,$path or die}
    elsif ($object eq 'fifo') {POSIX::mkfifo($path,0600) or die}
    else {put($path,$old.('x'x65537))}
    my $before=manifest($root);
    my ($rc,$out,$err)=shell($root,$failover_setup.'lf_get "$PROJECT" reason; lf_mark_manual "$PROJECT"');
    is($out,'',"$object relay cannot supply a reason or hang its caller");
    is_deeply(manifest($root),$before,"$object relay read/pin preserves old objects and leaves no new temp");
    is(bytes($outside),$old,"$object relay cannot change outside history");
}
{
    # Minimal registered Git metadata, written as fixture bytes. No init, index,
    # commit, checkout, worktree command, user Git configuration or network.
    my $owner=project('registered-owner',label_sources=>'none');
    my $member="$work/registered-member"; make_path($member,{mode=>0700});
    make_path("$owner/.git/objects","$owner/.git/refs/heads","$owner/.git/worktrees/member",{mode=>0700});
    put("$owner/.git/config","[core]\nrepositoryformatversion = 0\nbare = false\n");
    put("$owner/.git/HEAD","ref: refs/heads/fixture-owner\n");
    put("$member/.git","gitdir: $owner/.git/worktrees/member\n");
    put("$owner/.git/worktrees/member/commondir","../..\n");
    put("$owner/.git/worktrees/member/gitdir","$member/.git\n");
    put("$owner/.git/worktrees/member/HEAD","ref: refs/heads/fixture-member\n");
    symlink "$owner/.loomy","$member/.loomy" or die;
    unlink "$owner/.loomy/project-id" or die;
    unlink "$owner/.loomy/logs/content-policy.conf" or die;
    my $git_before=manifest("$owner/.git");
    my ($rc,$out,$err)=shell($member,$failover_setup.<<'SH',STORE_GIT_OWNER=>$owner,STORE_GIT_WORKTREE=>$member);
LF_QUOTA_WINDOW=5h; LF_USED_PERCENT=92
lf_start "$PROJECT" claude codex PRIVATE_REGISTERED_REASON_CANARY 1999999999
lf_mark_manual "$PROJECT"
lf_get "$PROJECT" reason
SH
    is($rc,0,'registered shared worktree can start and pin a typed relay without an identity or grant') or diag $err;
    like($out,qr/5\s*h.*92\s*%/,'shared worktree retains locally synthesized quota display');
    my $s=state($owner,'registered shared relay');
    is_deeply([@$s{qw(master acting manual quota_window used_percent)}],[qw(claude codex),1,'5h',92],'shared relay writes typed facts to its canonical owner');
    ok(!-e "$owner/.loomy/project-id" && !-e "$owner/.loomy/logs/content-policy.conf",'shared relay creates neither identity nor policy/grant');
    is_deeply(manifest("$owner/.git"),$git_before,'shared-owner registration reads mutate no Git metadata');
}

is(bytes("$work/forbidden.log"),'','suite invokes no provider, network, mutating Git, pgrep or tmux command');
diag('Synthetic local store evidence only; no provider or external service was invoked.');
done_testing;
