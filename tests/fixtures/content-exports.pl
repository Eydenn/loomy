# Synthetic export acceptance. No real identities, user config or providers.
use strict;
use warnings;
use utf8;
use Cwd qw(abs_path);
use Digest::SHA qw(sha256_hex);
use Encode qw(encode decode);
use Fcntl qw(:mode);
use File::Find qw(find);
use File::Path qw(make_path);
use IO::Select;
use JSON::PP ();
use POSIX qw(WNOHANG mkfifo strftime);
use Test::More;
use Time::HiRes qw(time sleep lstat);

my ($repo,$work)=@ARGV;
$repo=abs_path($repo//'') or die "repository required\n";
$work=abs_path($work//'') or die "isolated work required\n";
die "unguarded fixture\n" unless ($ENV{LOOMY_TEST_GUARD}//'') eq '1'
  && ($ENV{WORK}//'') eq $work && $work =~ m{\A/(?:private/)?tmp/loomy-content-exports\.[A-Za-z0-9]+\z};
require "$repo/scripts/lib/content-policy.pl";
my $json=JSON::PP->new->utf8->canonical;
my $project_id='p'.('b'x64);
my $other_id='p'.('c'x64);
my $stamp='2026-10-27T12:00:00Z';
my $helper="$repo/scripts/lib/content-export.pl";
my $calls="$work/stub-calls";
my %children;
END {
  for my $pid (keys %children) {kill 'TERM',$pid}
  for my $pid (keys %children) {waitpid($pid,0)}
}

sub put {
  my ($path,$raw,$mode)=@_;
  open my $f,'>',$path or die "fixture write failed: $path\n";
  binmode $f; print {$f} $raw or die; close $f or die;
  chmod($mode//0600,$path) or die;
}
sub bytes {
  open my $f,'<',$_[0] or die "fixture read failed: $_[0]\n";
  binmode $f; local $/; return <$f>//'';
}
sub lines {join('',map {$json->encode($_)."\n"} @_)}
sub append {
  my ($path,$raw)=@_; open my $f,'>>',$path or die;
  binmode $f; print {$f} $raw or die; close $f or die;
}
sub manifest {
  my ($root)=@_; my %out;
  find({no_chdir=>1,wanted=>sub {
    my $path=$File::Find::name; my @s=lstat($path); die unless @s;
    my $body=S_ISREG($s[2]) ? sha256_hex(bytes($path)) : S_ISLNK($s[2]) ? readlink($path) : '';
    $out{substr($path,length($root))}=[@s[0,1,2,3,4,5,7,9,10],$body];
  }},$root);
  return \%out;
}
sub readonly {
  my ($name,$root,$code)=@_; my $before=manifest($root); my @out=$code->();
  my $after=manifest($root);
  is_deeply($after,$before,"$name preserves path history bytes, modes and mtimes") or
    diag('changed paths: '.join(', ',grep {!exists($before->{$_}) || !exists($after->{$_})
      || $json->encode($before->{$_}) ne $json->encode($after->{$_})} sort keys %{{%$before,%$after}}));
  return wantarray ? @out : $out[0];
}
sub start {
  my ($input,$env,@cmd)=@_;
  pipe(my $in,my $feed) or die; pipe(my $out,my $stdout) or die; pipe(my $err,my $stderr) or die;
  my $pid=fork(); die unless defined $pid;
  if (!$pid) {
    close $feed; close $out; close $err;
    open STDIN,'<&',$in or POSIX::_exit(98);
    open STDOUT,'>&',$stdout or POSIX::_exit(98);
    open STDERR,'>&',$stderr or POSIX::_exit(98);
    close $in; close $stdout; close $stderr;
    @ENV{keys %$env}=values %$env;
    # Explicitly test production output permissions under the permissive umask.
    umask 0002;
    exec @cmd or POSIX::_exit(98);
  }
  $children{$pid}=1; close $in; close $stdout; close $stderr;
  local $SIG{PIPE}='IGNORE';
  my $at=0; while ($at<length($input)) {
    my $n=syswrite($feed,$input,length($input)-$at,$at); last unless defined($n) && $n>0; $at+=$n;
  }
  close $feed;
  return {pid=>$pid,out=>$out,err=>$err,fileno_out=>fileno($out),fileno_err=>fileno($err),
    select=>IO::Select->new($out,$err),stdout=>'',stderr=>'',done=>0};
}
sub pump {
  my ($p,$wait)=@_; return if $p->{done};
  for my $fh ($p->{select}->can_read($wait//0.05)) {
    my $n=sysread($fh,my $buf,65536);
    if (!defined($n) || !$n) {$p->{select}->remove($fh); close $fh; next}
    $p->{fileno_out}//=fileno($p->{out});
    $p->{fileno_err}//=fileno($p->{err});
    $p->{fileno_out}==fileno($fh) ? ($p->{stdout}.=$buf) : ($p->{stderr}.=$buf);
  }
  my $waited=waitpid($p->{pid},WNOHANG);
  if ($waited==$p->{pid}) {
    $p->{status}=$?; delete $children{$p->{pid}}; $p->{done}=1;
    # Drain bytes written immediately before the known child exited.
    while ($p->{select}->count) {
      my @ready=$p->{select}->can_read(0.1); last unless @ready;
      for my $fh (@ready) {
        my $n=sysread($fh,my $buf,65536);
        if (!defined($n) || !$n) {$p->{select}->remove($fh); close $fh; next}
        $p->{fileno_out}==fileno($fh) ? ($p->{stdout}.=$buf) : ($p->{stderr}.=$buf);
      }
    }
  }
}
sub finish {
  my ($p,$timeout)=@_; my $end=time+($timeout//20);
  pump($p,0.05) while !$p->{done} && time<$end;
  unless ($p->{done}) {
    kill 'TERM',$p->{pid}; my $until=time+2;
    pump($p,0.05) while !$p->{done} && time<$until;
    unless ($p->{done}) {kill 'KILL',$p->{pid}; waitpid($p->{pid},0); delete $children{$p->{pid}}; $p->{done}=1}
    die "fixture command timed out\n";
  }
  return ($p->{status},$p->{stdout},$p->{stderr});
}
sub command {finish(start(@_))}
sub cli {
  my ($which,$root,@args)=@_;
  return command('',{},'/bin/bash',"$repo/scripts/loomy-$which.sh",'--root',$root,@args);
}
sub events {
  my ($raw,$name)=@_; my @out;
  for my $line (grep {length} split /\n/,$raw) {
    my $e=eval {$json->decode($line)};
    ok(ref($e) eq 'HASH',"$name emits complete JSON objects");
    push @out,$e if ref($e) eq 'HASH';
  }
  return \@out;
}
sub no_canary {
  my ($raw,$name)=@_;
  unlike($raw,qr/(?:CANARY|PRIVATE_(?:TASK|PROMPT|RESULT|LABEL|PATH)|\Q$work\E)/,"$name contains no task, label, path, prompt, result or unknown-object text");
}
sub project {
  my ($name,$identity)=@_; my $root="$work/$name";
  make_path("$root/.loomy/logs/archive","$root/.loomy/tasks",{mode=>0700});
  put("$root/.loomy/project-id","$project_id\n") if $identity;
  put("$root/.loomy/brief.md","---\nname: PRIVATE_NAME_CANARY\ntype: cli\nstage: mvp\nai_mode: SOLO\nai_lead: codex\nbudget: equilibre\nai_files: local\n---\nPRIVATE_PROMPT_CANARY\n");
  put("$root/.loomy/state","phase=done\n");
  put("$root/.loomy/VERSION","0.17.0\n");
  return $root;
}
sub grant {
  my ($root)=@_;
  die "grant outside fixture\n" unless index($root,"$work/")==0 && !-l "$root/.loomy";
  # First use and widening are the real transactions. Only the human input
  # doubles are local to this guarded fixture process, never production flags.
  my $code=q{
    my ($repo,$root)=@ARGV;
    die "unguarded grant" unless ($ENV{LOOMY_TEST_GUARD}//"") eq "1"
      && index($root,($ENV{WORK}//"missing")."/")==0 && !-l "$root/.loomy";
    require "$repo/scripts/lib/content-policy.pl";
    no warnings "redefine";
    local *Loomy::ContentPolicy::human_tty=sub {1};
    local *Loomy::ContentPolicy::_answer=sub {
      die "unexpected human question" unless $_[0]==1 && $_[1]=~/\AKEEP_(?:LABELS|RESULTS)\z/
        || $_[0]==0 && $_[1] eq "CONFIRM";
      return 1;
    };
    Loomy::ContentPolicy::first_use($root);
    Loomy::ContentPolicy::change_policy($root,{journal_content=>"legacy-excerpts"});
  };
  my ($status,$out,$err)=command('',{},'/bin/bash','-c',
    'source "$1/scripts/lib/content-policy.sh"; _loomy_content_ui; perl -e "$3" "$1" "$2"',
    'fixture-human-grant',$repo,$root,$code);
  is($status,0,'synthetic human first-use transaction installs the prior legacy grant') or diag $err;
}
sub policy {
  my ($root,%change)=@_; my $p={%{Loomy::ContentPolicy::defaults()},%change};
  put("$root/.loomy/logs/content-policy.conf",join('',map {"$_=$p->{$_}\n"} sort keys %$p)); Loomy::PolicyRecord::record_file($root);   # the consent record vouches for this fixture policy (ADR-0012)
}

# Even an accidental provider/network/census path reaches fixture-owned stubs.
# Version probes are the only provider/GitHub calls allowed by feedback preview.
for my $name (qw(codex claude gh git curl wget pgrep tmux ps open xdg-open pbcopy)) {
  my $stub='#!/bin/sh'."\n".'name=${0##*/}'."\n".
    'if [ "${1:-}" = --version ]; then printf "%s version 2.3.4\\n" "$name"; exit 0; fi'."\n".
    'printf "%s\\t%s\\n" "$name" "$*" >>"$EXPORT_STUB_CALLS"'."\n".'exit 97'."\n";
  put("$work/bin/$name",$stub,0700);
}
put("$work/bin/ps",'#!/bin/sh'."\n".
  'if [ "$#" = 6 ] && [ "$1" = -p ] && [ "$3" = -o ] && [ "$4" = ppid= ] && [ "$5" = -o ] && [ "$6" = comm= ]; then printf "0 bash\\n"; exit 0; fi'."\n".
  'printf "ps\\t%s\\n" "$*" >>"$EXPORT_STUB_CALLS"'."\nexit 97\n",0700);
$ENV{EXPORT_STUB_CALLS}=$calls;
$ENV{LOOMY_JOURNAL}=1; $ENV{LOOMY_JOURNAL_TASKS}=1;
$ENV{LOOMY_CLI_MANAGED}=1;
make_path("$ENV{XDG_CONFIG_HOME}/loomy",{mode=>0700});
put("$ENV{XDG_CONFIG_HOME}/loomy/config","plan_claude=api\nplan_codex=api\n");

my $root=project('legacy',1); grant($root);
my $task_ref={version=>1,project_id=>$project_id,target_kind=>'delegation',target_id=>'bridge-1',attempt_id=>'attempt-1'};
my $label_ref={%$task_ref,label_id=>'label-1'};
put("$root/.loomy/logs/display-context-v1.jsonl",lines({%$label_ref,text=>'PRIVATE_LABEL_CANARY',source=>'explicit-lead',created_at=>$stamp,supersedes=>''}));
put("$root/.loomy/logs/old.idx","PRIVATE_PATH_CANARY\t9\n",0644);
put("$root/.loomy/logs/old.idx.bak","PRIVATE_RESULT_CANARY\n");
my $legacy={ts=>$stamp,type=>'delegation',id=>'bridge-1',session=>'session-1',bridge=>'codex',
  role=>'developer',family=>'codex',model=>'gpt-6-sol',effort=>'high',status=>'ok',outcome=>'partial',
  format=>'structured',review=>'incomplete',background=>JSON::PP::false,requested=>JSON::PP::true,
  parent_id=>'parent-1',task_ref=>$task_ref,label_ref=>$label_ref,duration_s=>60,
  tokens_in=>101,tokens_cached=>19,tokens_out=>11,cost_usd=>0.25,cost_source=>'reported',
  task=>'PRIVATE_TASK_CANARY',why=>'WHY_CANARY',prompt=>'PRIVATE_PROMPT_CANARY',result=>'PRIVATE_RESULT_CANARY',
  excerpt=>'EXCERPT_CANARY',nickname=>'NICKNAME_CANARY',cwd_relative=>'PRIVATE_PATH_CANARY/src',
  changed_files=>['PRIVATE_PATH_CANARY'],unknown=>{nested=>{task=>'NESTED_CANARY'}},
  checkpoint_value=>{task=>'SERIALIZED_CANARY',status=>'ok'},content_policy=>'FORGED_CANARY',policy_generation=>999};
my $native={%$legacy,ts=>'2026-10-27T12:01:00Z',id=>'native-1',session=>'native-session',turn_id=>'turn-1',bridge=>'claude-native',family=>'claude'};
my @archive=({ts=>'2026-09-01T00:00:00Z',type=>'request',id=>'archive-1',session=>'session-1',task=>'ARCHIVE_CANARY'},
  {ts=>'2026-10-01T00:00:00Z',type=>'session',event=>'start',session=>'session-1',tool=>'codex',pid=>123});
put("$root/.loomy/logs/archive/events-2026-09.jsonl",lines($archive[0]),0644);
put("$root/.loomy/logs/archive/events-2026-10.jsonl",lines($archive[1]));
my @active=({%$legacy,type=>'delegation_start'},$legacy,$legacy,$native,$native,
  {ts=>'2026-10-27T12:02:00Z',type=>'agent_alias',id=>'alias-1',alias_id=>'old-1',agent_id=>'agent-1',bridge=>'codex-native',
   label_refs=>{nickname=>{%$label_ref,target_kind=>'agent',target_id=>'agent-1'}},task=>'ALIAS_CANARY'},
  {ts=>'2026-10-27T12:03:00Z',type=>'agent_closed',id=>'agent-1',state=>'done',parent_agent_id=>'parent-1',label_refs=>{role=>$label_ref}},
  {ts=>'2026-10-27T12:04:00Z',type=>'delegation_activity',id=>'bridge-1',state=>'idle',task_ref=>undef,label_ref=>undef},
  {ts=>'2026-10-27T12:05:00Z',type=>'usage',scope=>'lead',family=>'claude',agent=>'CUSTOM NAME CANARY',model=>'claude-sonnet-5-5',messages=>2,
   tokens_in=>20,tokens_cached=>3,tokens_out=>5,cost_usd=>0,cost_source=>'unknown',unknown=>{canary=>'NESTED_CANARY'}});
put("$root/.loomy/logs/events.jsonl",lines(@active));

my ($status,$raw,$err)=readonly('default raw legacy history',$root,sub {cli('log',$root,'--raw','-n','100')});
is($status,0,'default raw export succeeds with an existing identity') or diag $err;
my $rows=events($raw,'default raw');
is_deeply([map {$_->{type}.':'.($_->{id}//$_->{session}//'')} @$rows],
  [map {$_->{type}.':'.($_->{id}//$_->{session}//'')} (@archive,@active)],
  'raw retains archives, lifecycle records and repeated native/hook terminal events in source order');
no_canary($raw,'default raw with valid legacy grant');
for my $line (grep {length} split /\n/,$raw) {
  like($line,qr/\A\{"ts":"[^"\n]+","type":"[a-z_]+"(?:,|\})/,'compact raw starts with timestamp then type');
}
my ($bridge)=grep {($_->{id}//'') eq 'bridge-1' && $_->{type} eq 'delegation'} @$rows;
is_deeply([@$bridge{qw(id session parent_id state outcome review duration_s tokens_in tokens_cached tokens_out cost_usd)}],
  ['bridge-1','session-1','parent-1',undef,'partial','incomplete',60,101,19,11,0.25],
  'raw preserves approved identity, parent, outcome, review and accounting');
is_deeply($bridge->{task_ref},$task_ref,'raw preserves exact structural task reference');
is_deeply($bridge->{label_ref},$label_ref,'raw preserves exact structural label reference without hydration');
ok(JSON::PP::is_bool($bridge->{requested}) && $bridge->{requested},'raw requested flag stays a JSON boolean');
my ($start_event)=grep {$_->{type} eq 'delegation_start'} @$rows;
ok(JSON::PP::is_bool($start_event->{background}) && !$start_event->{background},'raw false background flag stays boolean on its approved start event');
like($raw,qr/"type":"delegation","id":"bridge-1"/,'bridge delegation ID remains immediately after type');
is($bridge->{content_policy},'structural-v1','legacy journal grant never selects default raw compatibility');
isnt($bridge->{policy_generation},999,'raw records the validated policy generation rather than a forged event marker');
like($rows->[-1]{agent}//'',qr/\Asha256:[a-f0-9]{64}\z/,'free-form agent name becomes a project-scoped digest');
my ($alias)=grep {$_->{type} eq 'agent_alias'} @$rows;
is_deeply($alias->{label_refs}{nickname},{%$label_ref,target_kind=>'agent',target_id=>'agent-1'},'closed Codex component references remain structural');

for my $n (0,1,4,100) {
  my ($s,$out,$e)=readonly("raw -n $n",$root,sub {cli('log',$root,'--raw','-n',"$n")});
  is($s,0,"raw -n $n succeeds") or diag $e;
  my @source=(@archive,@active); my @expected=$n ? @source[($n>@source ? 0 : @source-$n)..$#source] : ();
  is_deeply([map {$_->{type}.':'.($_->{id}//$_->{session}//'')} @{events($out,"raw -n $n")}],
    [map {$_->{type}.':'.($_->{id}//$_->{session}//'')} @expected],"raw -n $n selects source rows without deduplication");
}
for my $since ('2026-10','2026-10-27','2027-01-01') {
  my ($s,$out,$e)=readonly("raw since $since",$root,sub {cli('log',$root,'--raw','--since',$since,'-n','1')});
  is($s,0,"raw since $since succeeds") or diag $e;
  is_deeply([map {$_->{ts}} @{events($out,"raw since $since")}],
    [map {$_->{ts}} grep {substr($_->{ts},0,length($since)) ge $since} (@archive,@active)],
    "raw --since $since uses archives and ignores -n");
}
for my $mode (['--csv','--legacy-excerpts'],['--legacy-excerpts'],['--raw','-n','bad'],['--raw','--since','CANARY']) {
  my ($s,$out,$e)=readonly('invalid export argument combination',$root,sub {cli('log',$root,@$mode)});
  isnt($s,0,'invalid export argument combination is refused');
  unlike($out,qr/PRIVATE_TASK_CANARY/,'argument refusal emits no legacy data');
}

# Independent malformed rows prove nested values cannot masquerade as numbers,
# dimensions, references, or JSON embedded inside an allowed signature slot.
my @bad=({%$legacy,id=>'malformed-1',role=>'ROLE CANARY',model=>'MODEL|CANARY',tokens_in=>'42 CANARY',cost_usd=>{text=>'COST_CANARY'},
  duration_s=>-1,requested=>'true',task_ref=>{%$task_ref,project_id=>$other_id},
  label_ref=>{%$label_ref,text=>'REFERENCE_CANARY'},checkpoint_value=>'ENCODED_CANARY'},
  {ts=>$stamp,type=>'UNREVIEWED_CANARY',task=>'UNKNOWN_CANARY'},
  {ts=>$stamp,type=>'delegation',id=>'NESTED CANARY',status=>{text=>'STATUS_CANARY'},model=>['ARRAY_CANARY'],tokens_out=>['ARRAY_CANARY']});
my ($es,$eraw,$eerr)=readonly('stream projector malformed corpus',$root,sub {
  command(lines(@bad)."not-json CANARY\n[]\n",{},'perl',$helper,'events',$root,'structural')
});
is($es,0,'malformed historical stream is projected without poisoning later valid output') or diag $eerr;
my $badrows=events($eraw,'malformed stream');
is(scalar(@$badrows),2,'unknown types, malformed JSON and non-object rows are omitted');
no_canary($eraw.$eerr,'malformed structural stream and diagnostics');
is($badrows->[0]{role},'unknown','unrecognized role becomes closed unknown dimension');
ok(!defined($badrows->[0]{model}) && !defined($badrows->[0]{tokens_in}) && !defined($badrows->[0]{cost_usd}),
  'malformed model and accounting values convey no scalar text or invented numbers');
ok(!defined($badrows->[0]{task_ref}) && !defined($badrows->[0]{label_ref}),'foreign and open references convey no authority');
like($badrows->[0]{checkpoint_value}//'',qr/\Asha256:[0-9a-f]{64}\z/,'signature body is hashed, never emitted as source JSON');

# Compatibility remains explicit, restricted to the original five bounded slots.
my $compat={%$legacy,task=>'T'x220,why=>'W'x220,nickname=>'N'x50,
  prompt=>'PROMPT_CANARY',result=>'RESULT_CANARY',unknown=>{text=>'OBJECT_CANARY'}};
my $compat_request={ts=>$stamp,type=>'request',id=>'request-1',excerpt=>'E'x70};
my $compat_session={ts=>$stamp,type=>'session_observed',session=>'session-1',cwd_relative=>'src/'.('c'x270)};
my ($cs,$craw,$ce)=readonly('existing grant explicit compatibility',$root,sub {
  command(lines($compat,$compat_request,$compat_session),{},'perl',$helper,'events',$root,'legacy-excerpts')
});
is($cs,0,'explicit compatibility can consume the valid prior same-project grant through a pipe') or diag $ce;
my $compatrows=events($craw,'explicit compatibility');
my $co=$compatrows->[0]//{};
is_deeply([length($co->{task}//''),length($compatrows->[1]{excerpt}//''),length($co->{why}//''),
  length($co->{nickname}//''),length($compatrows->[2]{cwd_relative}//'')],[200,60,200,40,256],
  'explicit compatibility caps exactly the five historical fields');
is($co->{content_policy},'legacy-excerpts-v1','explicit output reports the compatibility policy');
unlike($craw,qr/(?:PROMPT_CANARY|RESULT_CANARY|OBJECT_CANARY)/,'compatibility omits all other free text');
my $unicode="A\"\\\n\t\r\0\x1b\x{202e}\x{2028}".('あ😀é'x70);
my ($us,$uraw,$ue)=readonly('Unicode explicit compatibility',$root,sub {
  command(lines({%$compat,task=>$unicode},{%$compat_request,excerpt=>$unicode}),{},'perl',$helper,'events',$root,'legacy-excerpts')
});
is($us,0,'Unicode/control compatibility remains valid JSON') or diag $ue;
my $ur=events($uraw,'Unicode compatibility');
is($ur->[0]{task},substr($unicode,0,200),'compatibility task cap counts Unicode characters and preserves decoded content');
is($ur->[1]{excerpt},substr($unicode,0,60),'compatibility excerpt preserves Unicode and escaping within its character cap');
unlike($uraw,qr/[^\x20-\x7e\n]/,'compatibility output escapes literal controls, bidi marks and Unicode separators');
like($uraw,qr/\\u202e/,'raw terminal output represents bidi controls as inert JSON escapes');
for my $cwd ('/absolute/CANARY','../CANARY','src/../CANARY','src\\CANARY',"src/\nCANARY") {
  my ($s,$out)=command(lines({%$compat_session,cwd_relative=>$cwd}),{},'perl',$helper,'events',$root,'legacy-excerpts');
  is($s,0,'unsafe compatibility cwd does not poison event');
  my $e=events($out,'unsafe cwd')->[0]//{};
  ok(!exists($e->{cwd_relative}),'absolute, traversal, backslash and control-bearing cwd is not exported');
}
my ($ls,$lraw,$le)=readonly('CLI compatibility legacy grant',$root,sub {cli('log',$root,'--raw','--legacy-excerpts','-n','100')});
is($ls,0,'CLI exposes explicit compatibility flag with existing grant') or diag $le;
like($lraw,qr/PRIVATE_TASK_CANARY/,'explicit raw compatibility retains the bounded allowed task');
unlike($lraw,qr/(?:PRIVATE_PROMPT_CANARY|PRIVATE_RESULT_CANARY|PRIVATE_LABEL_CANARY|NESTED_CANARY)/,
  'explicit raw compatibility still excludes prompts, results, hydrated labels and nested text');

my $ungranted=project('ungranted',1);
put("$ungranted/.loomy/logs/events.jsonl",lines($legacy));
for my $origin (
  ['pipe',{}],['managed',{LOOMY_CLI_MANAGED=>1}],['hook',{LOOMY_HOOK_CONTEXT=>1}],['cron',{TERM=>'',CI=>1}],
  ['forged environment',{LOOMY_JOURNAL_CONTENT=>'legacy-excerpts',LOOMY_CONTENT_PROJECT=>$ungranted,LOOMY_CONTENT_CONFIRMED=>1,LOOMY_HUMAN_CONFIRMED=>1}],
  ['restored brief',{LOOMY_JOURNAL_TASKS=>1}]) {
  my ($name,$env)=@$origin;
  my ($s,$out,$e)=readonly("$name no-grant flag",$ungranted,sub {
    command('',{LOOMY_CLI_MANAGED=>'',%$env},'/bin/bash',"$repo/scripts/loomy-log.sh",'--root',$ungranted,'--raw','--legacy-excerpts')
  });
  isnt($s,0,"$name cannot create an export compatibility grant");
  no_canary($out.$e,"$name refusal");
  unlike($out,qr/"content_policy":"legacy-excerpts-v1"/,"$name emits no legacy rows");
}
for my $restriction (
  ['TASKS=0',{LOOMY_JOURNAL_TASKS=>0},0],
  ['environment structural',{LOOMY_JOURNAL_CONTENT=>'structural',LOOMY_CONTENT_PROJECT=>$root},0]) {
  my ($name,$env,$deny)=@$restriction;
  my ($s,$out,$e)=readonly("$name existing-grant restriction",$root,sub {
    command('', $env,'/bin/bash',"$repo/scripts/loomy-log.sh",'--root',$root,'--raw','--legacy-excerpts')
  });
  $deny ? isnt($s,0,"$name cannot be widened by explicit flag") : is($s,0,"$name returns a structural view");
  no_canary($out.$e,"$name compatibility restriction");
}

# No exporter may create a salt, policy, lock, registration or Markdown on reads.
for my $identity (qw(missing invalid unsafe)) {
  my $r=project("identity-$identity",0);
  put("$r/.loomy/logs/events.jsonl",lines($legacy));
  put("$r/.loomy/project-id",$identity eq 'invalid' ? "INVALID_ID_CANARY\n" : "$project_id\n",$identity eq 'unsafe' ? 0644 : 0600) unless $identity eq 'missing';
  for my $mode ('--raw','--csv') {
    my ($s,$out,$e)=readonly("$identity identity $mode",$r,sub {cli('log',$r,$mode)});
    isnt($s,0,"$identity identity refuses $mode unsalted export");
    no_canary($out.$e,"$identity identity $mode refusal");
  }
  my ($s,$out,$e)=readonly("$identity identity human report",$work,sub {cli('report',$r)});
  ok(!-e "$r/docs" && !-e "$r/.loomy/logs/content-policy.conf","$identity plain report creates neither Markdown nor policy");
}

# C3: every invalid-identity state ends with the same explicit exit status (1, as every other Loomy refusal), never a
# leaked errno (25, 60 or 255); the messages are unchanged, in English and in French.
{
  my $fr_message="Politique en lecture seule indisponible : identité du projet absente ou invalide.";
  my %make=(
    missing=>sub {},
    empty=>sub {put("$_[0]/.loomy/project-id","")},
    short=>sub {put("$_[0]/.loomy/project-id","pabc\n")},
    'no newline'=>sub {put("$_[0]/.loomy/project-id",$project_id)},
    'mode 0644'=>sub {put("$_[0]/.loomy/project-id","$project_id\n",0644)},
    symlink=>sub {put("$_[0]-real-id","$project_id\n"); symlink("$_[0]-real-id","$_[0]/.loomy/project-id") or die},
    hardlink=>sub {put("$_[0]/.loomy/project-id","$project_id\n"); link("$_[0]/.loomy/project-id","$_[0]-second-link") or die},
    directory=>sub {mkdir("$_[0]/.loomy/project-id") or die},
    'unsafe .loomy'=>sub {put("$_[0]/.loomy/project-id","$project_id\n"); chmod(0777,"$_[0]/.loomy") or die},
  );
  for my $state (sort keys %make) {
    (my $slug=$state)=~s/\W+/-/g; my $r=project("exit-identity-$slug",0);
    put("$r/.loomy/logs/events.jsonl",lines($legacy)); $make{$state}->($r);
    for my $view (['log','--raw'],['log','--csv'],['stats'],['report'],['report','--md',"$work/exit-md-$slug"]) {
      my ($s,$out,$e)=cli($view->[0],$r,@{$view}[1..$#$view]);
      is($s>>8,1,"$state identity: loomy @{[join ' ',@$view]} exits 1 (explicit status, no leaked errno)");
      like($e,$state eq 'unsafe .loomy' ? qr/\Aunsafe directory: .+ \(group\/world writable\)\n/
        : qr/\ARead-only policy unavailable: missing or invalid project identity\.\n\z/,"$state identity: message kept");
      is($out,'',"$state identity: nothing on stdout");
    }
    next if $state eq 'unsafe .loomy';
    my ($s,undef,$e)=command('',{LOOMY_LANG=>'fr',LOOMY_UI_LANG=>'fr'},'/bin/bash',"$repo/scripts/loomy-log.sh",'--root',$r,'--raw');
    is($s>>8,1,"$state identity: French refusal exits 1");
    is($e,encode("UTF-8","$fr_message\n"),"$state identity: French message kept");
  }
}

# C1: the terminal views of a fresh project (no identity and/or no journal yet) print the empty report and exit 0, as before
# the export identity existed, and write nothing. The identity is still required by every export form and whenever a
# journal exists; --md keeps refusing fail-closed.
{
  for my $state (['no identity, no logs',0,0],['identity, no logs',1,0],['no identity, empty logs',0,1],['identity, empty logs',1,1]) {
    my ($name,$identity,$empty_logs)=@$state; (my $slug=$name)=~s/\W+/-/g; my $r=project("fresh-$slug",$identity);
    File::Path::remove_tree("$r/.loomy/logs"); make_path("$r/.loomy/logs",{mode=>0700}) if $empty_logs;
    for my $view (['report','Report','Rapport'],['stats','Statistics','Statistiques']) {
      my ($cmd,$en,$fr)=@$view;
      my ($s,$out,$e)=readonly("$name: loomy $cmd",$r,sub {cli($cmd,$r)}); $out.=$e;
      is($s,0,"$name: loomy $cmd exits 0") or diag $e;
      like($out,qr/\Q$en\E  PRIVATE_NAME_CANARY \xc2\xb7 /,"$name: loomy $cmd prints its banner");
      unlike($out,qr/Read-only policy unavailable|Export failed/,"$name: loomy $cmd shows no identity or journal refusal");
      ($s,$out,$e)=readonly("$name: French loomy $cmd",$r,sub {command('',{LOOMY_LANG=>'fr',LOOMY_UI_LANG=>'fr'},'/bin/bash',"$repo/scripts/loomy-$cmd.sh",'--root',$r)}); $out.=$e;
      is($s,0,"$name: French loomy $cmd exits 0") or diag $e;
      like($out,qr/\Q$fr\E  PRIVATE_NAME_CANARY \xc2\xb7 /,"$name: French loomy $cmd prints its banner");
    }
    is(-e "$r/.loomy/project-id" ? 1 : 0,$identity ? 1 : 0,"$name: no identity is created or removed");
    ok(!-e "$r/.loomy/logs/content-policy.conf" && !-e "$r/docs","$name: no policy and no Markdown are created");
    # The Markdown export needs the identity and a readable journal: unchanged refusals (an identity with an empty
    # logs folder was always exported, so it is not part of this check).
    next if $identity && $empty_logs;
    my ($ms,$mo,$me)=readonly("$name: Markdown",$r,sub {cli('report',$r,'--md',"$r/docs/reports")});
    is($ms>>8,1,"$name: Markdown export still refuses");
    like($me,$identity ? qr/\AExport failed: journal could not be read safely\.\n\z/
      : qr/\ARead-only policy unavailable: missing or invalid project identity\.\n\z/,"$name: Markdown export keeps its own refusal");
    ok(!-e "$r/docs","$name: Markdown export writes nothing");
  }
  # An unlistable logs folder holding a journal is never taken for an empty one (fail closed).
  for my $mode (0300,0000) {
    my $identity=$mode==0000; my $r=project(sprintf("fresh-unlistable-%04o",$mode),$identity);
    put("$r/.loomy/logs/events.jsonl",lines($legacy)); chmod($mode,"$r/.loomy/logs") or die;
    for my $cmd (qw(report stats)) {
      my ($s,$out,$e)=cli($cmd,$r);
      is($s>>8,1,sprintf("logs mode %04o: loomy %s refuses with exit 1",$mode,$cmd));
      # The policy snapshot cannot list the folder, so even a valid identity ends in the identity refusal.
      like($e,qr/\ARead-only policy unavailable: missing or invalid project identity\.\n\z/,sprintf("logs mode %04o: loomy %s keeps its refusal",$mode,$cmd));
      is($out,'',sprintf("logs mode %04o: loomy %s prints no report",$mode,$cmd));
    }
    chmod(0700,"$r/.loomy/logs") or die;
  }
  # An unsafe or unreachable .loomy is never taken for a fresh project; fresh cases (absent, empty 0700/0500 logs) stay exit 0.
  for my $case (['unsafe .loomy 0777 without logs',0777,1],['unsearchable .loomy 0600',0600,0]) {
    my ($name,$mode,$unsafe)=@$case; (my $slug=$name)=~s/\W+/-/g; my $r=project("fresh-$slug",1);
    File::Path::remove_tree("$r/.loomy/logs") if $unsafe; chmod($mode,"$r/.loomy") or die;
    for my $cmd (qw(report stats)) {
      my ($s,$out,$e)=cli($cmd,$r);
      is($s>>8,1,"$name: loomy $cmd refuses with exit 1");
      like($e,$unsafe ? qr/\Aunsafe directory: .+ \(group\/world writable\)\nFix: chmod g-w,o-w /
        : $cmd eq 'stats' ? qr/\ANo Loomy project here: run loomy init\.\n\z/
        : qr/\ARead-only policy unavailable: missing or invalid project identity\.\n\z/,"$name: loomy $cmd keeps its refusal");
      is($out,'',"$name: loomy $cmd prints no report");
    }
    chmod(0700,"$r/.loomy") or die;
  }
  for my $mode (0700,0500) {
    my $r=project(sprintf("fresh-empty-logs-%04o",$mode),1); File::Path::remove_tree("$r/.loomy/logs"); make_path("$r/.loomy/logs",{mode=>0700});
    chmod($mode,"$r/.loomy/logs") or die;
    for my $cmd (qw(report stats)) {
      my ($s,undef,$e)=cli($cmd,$r); is($s,0,sprintf("empty logs mode %04o: loomy %s exits 0",$mode,$cmd)) or diag $e;
    }
    chmod(0700,"$r/.loomy/logs") or die;
  }
  # A journal that exists is never read without a valid identity.
  my $journal=project('fresh-journal-no-identity',0); put("$journal/.loomy/logs/events.jsonl",lines($legacy));
  for my $cmd (qw(report stats)) {
    my ($s,$out,$e)=cli($cmd,$journal);
    is($s>>8,1,"journal without identity: loomy $cmd still refuses");
    like($e,qr/Read-only policy unavailable/,"journal without identity: loomy $cmd keeps its message");
  }
}

# C2: a project without a brief name shows its folder name with a single space on each side, not the trailing LF of
# basename turned into a second space.
for my $nameless ('no brief','brief without name') {
  (my $slug=$nameless)=~s/\W+/-/g; my $r=project("c2-$slug",1); my $dir="c2-$slug";
  put("$r/.loomy/logs/events.jsonl",lines($legacy));
  if ($nameless eq 'no brief') {unlink("$r/.loomy/brief.md") or die}
  else {put("$r/.loomy/brief.md","---\ntype: cli\n---\n")}
  for my $view (['stats','Statistics'],['report','Report']) {
    my ($cmd,$title)=@$view; my ($s,$out,$e)=cli($cmd,$r); $out.=$e;   # the human view writes to stderr
    is($s,0,"$nameless: loomy $cmd runs") or diag $e;
    like($out,qr/\Q$title\E  \Q$dir\E \xc2\xb7 /,"$nameless: loomy $cmd shows the folder name with a single space before the separator");
    unlike($out,qr/\Q$dir\E  /,"$nameless: loomy $cmd has no doubled space after the folder name");
  }
}

# One-off consent is in memory and pinned to this identity and generation.
# The production guard/confirmation are replaced only in this fixture scope.
require $helper;
{
  no warnings qw(redefine once);
  local *Loomy::ContentPolicy::human_tty=sub {1};
  my $answers=0;
  local *Loomy::ContentExport::confirm_legacy=sub {$answers++; return 1};
  my $before=manifest($ungranted); my $oneoff='';
  {
    local *STDOUT; open STDOUT,'>',\$oneoff or die;
    Loomy::ContentExport::raw($ungranted,'legacy-excerpts',20,'',0);
  }
  is($answers,1,'direct synthetic human confirmation is requested once');
  like($oneoff,qr/PRIVATE_TASK_CANARY/,'one-off human choice permits bounded legacy fields for that export');
  is_deeply(manifest($ungranted),$before,'one-off export saves no policy, identity, lock or intermediate');
  is(Loomy::ContentPolicy::policy_snapshot($ungranted)->{journal_content},'structural','one-off confirmation is not a durable journal grant');
  my $ctx=Loomy::ContentExport::context($ungranted,'legacy-excerpts',1);
  is(Loomy::ContentExport::policy($ctx)->{journal_content},'legacy-excerpts','pinned one-off choice can be consumed in the same process');
  {
    local $ENV{LOOMY_JOURNAL_TASKS}=0;
    is(Loomy::ContentExport::policy($ctx)->{journal_content},'structural','TASKS=0 restricts even a previously confirmed in-memory export');
  }
  policy($ungranted,policy_generation=>1);
  my $after_change=manifest($ungranted);
  is(Loomy::ContentExport::policy($ctx)->{journal_content},'structural','policy generation change closes the one-off choice');
  is_deeply(manifest($ungranted),$after_change,'generation recheck makes no further mutation');
  put("$ungranted/.loomy/project-id","$other_id\n");
  my $after_identity=manifest($ungranted);
  ok(!eval {Loomy::ContentExport::policy($ctx); 1},'identity switch invalidates the pinned export context');
  is_deeply(manifest($ungranted),$after_identity,'identity mismatch fails without repairing source objects');
}

# Tail selection is over original lines, including invalid/unterminated rows.
my $selection=project('selection',1);
my @selected=map {{ts=>sprintf('2026-10-%02dT00:00:00Z',$_+1),type=>'request',id=>"select-$_",session=>'selection'}} 0..3;
put("$selection/.loomy/logs/archive/events-2026-09.jsonl",lines(@selected[0,1]));
put("$selection/.loomy/logs/events.jsonl",lines($selected[2]).$json->encode($selected[3]));
for my $n (0..5) {
  my ($s,$out,$e)=readonly("unterminated tail -n $n",$selection,sub {cli('log',$selection,'--raw','-n',"$n")});
  is($s,0,"unterminated tail -n $n succeeds") or diag $e;
  my @want=$n ? @selected[($n>@selected ? 0 : @selected-$n)..$#selected] : ();
  is_deeply([map {$_->{id}} @{events($out,"unterminated -n $n")}],[map {$_->{id}} @want],
    "tail -n $n spans the archive boundary and retains the final non-newline row");
}
append("$selection/.loomy/logs/events.jsonl","\nmalformed CANARY");
for my $case ([1=>[]],[2=>['select-3']]) {
  my ($n,$want)=@$case; my ($s,$out,$e)=cli('log',$selection,'--raw','-n',"$n");
  is($s,0,"malformed last-line selection -n $n succeeds") or diag $e;
  is_deeply([map {$_->{id}} @{events($out,'malformed selected tail')}],$want,
    "-n $n selects before projection rather than filling omitted rows from older history");
}
my $oversized=$json->encode({%$legacy,id=>'oversized',unknown=>'OVERSIZE_CANARY'.('x'x70000)})."\n";
my ($large_s,$large_out,$large_err)=command($oversized.lines($selected[0]),{},'perl',$helper,'events',$selection,'structural');
is($large_s,0,'oversized historical row does not stop a later valid row') or diag $large_err;
is_deeply([map {$_->{id}} @{events($large_out,'oversized recovery')}],['select-0'],'64 KiB line boundary recovers at the next newline');
no_canary($large_out.$large_err,'oversized recovery');
put("$selection/.loomy/logs/events.jsonl",$oversized.lines($selected[0]));
my ($large_raw_s,$large_raw,$large_raw_e)=readonly('raw oversized selected row recovery',$selection,sub {cli('log',$selection,'--raw','-n','2')});
is($large_raw_s,0,'raw history can skip an oversized selected row and recover') or diag $large_raw_e;
is_deeply([map {$_->{id}} @{events($large_raw,'raw oversized recovery')}],['select-0'],'raw oversized lines never displace later valid selected rows');

# Unsafe historical objects are refused through both direct raw selection and
# the aggregate history path; source validation never follows or repairs them.
for my $attack (qw(symlink hardlink fifo)) {
  my $r=project("source-$attack",1); my $target="$r/.loomy/logs/foreign.jsonl";
  put($target,lines({%$legacy,task=>'FOREIGN_SOURCE_CANARY'}));
  my $path="$r/.loomy/logs/events.jsonl";
  if ($attack eq 'symlink') {symlink $target,$path or die}
  elsif ($attack eq 'hardlink') {link $target,$path or die}
  else {mkfifo($path,0600) or die}
  for my $view ('--raw','--csv') {
    my ($s,$out,$e)=readonly("$attack source $view",$r,sub {cli('log',$r,$view)});
    isnt($s,0,"$view refuses $attack source without following, reading or blocking on it");
    no_canary($out,"$attack source $view refusal output");
    unlike($e,qr/CANARY/,'source refusal may name the requested input path but never source-data text');
  }
}

# A safe leaf is insufficient when an ancestor changes between enumeration
# and open. Inject only the fixture's archive directory replacement, then prove
# the exporter neither reads the foreign source nor repairs any object.
my $race=project('source-parent-race',1); grant($race);
put("$race/.loomy/logs/archive/events-2026-09.jsonl",lines({%$legacy,id=>'owned-archive'}));
put("$race/.loomy/logs/events.jsonl",lines({%$legacy,id=>'owned-active'}));
my $foreign="$work/source-race-foreign"; mkdir $foreign,0700 or die;
put("$foreign/events-2026-09.jsonl",lines({%$legacy,id=>'foreign-record',task=>'FOREIGN_SOURCE_CANARY'}));
my $real_archives=Loomy::ContentExport->can('archives');
my ($race_expected,$injected,$race_output,$race_ok,$race_error)=(undef,0,'',undef,'');
{
  no warnings qw(redefine once);
  local *Loomy::ContentExport::archives=sub {
    my @paths=$real_archives->(@_);
    if ($_[0] eq $race && !$injected) {
      $injected=1;
      rename "$race/.loomy/logs/archive","$race/.loomy/logs/preserved-archive" or die;
      symlink $foreign,"$race/.loomy/logs/archive" or die;
      $race_expected=manifest($work);
    }
    return @paths;
  };
  local *STDOUT; open STDOUT,'>',\$race_output or die;
  $race_ok=eval {Loomy::ContentExport::raw($race,'legacy-excerpts',100,'',0); 1}; $race_error=$@;
}
is($injected,1,'archive-parent replacement is injected once after real enumeration');
unlike($race_output.$race_error,qr/FOREIGN_SOURCE_CANARY|foreign-record/,'archive-parent swap never exports foreign records under the original grant');
ok(!$race_ok || $race_output=~/owned-(?:archive|active)/,'archive-parent swap fails closed or reads only pinned owned sources');
is_deeply(manifest($work),$race_expected,'archive-parent race changes no bytes, paths, modes or mtimes beyond the explicit fixture injection');

# Whole-history reads must not retain one descriptor per historical segment.
my $fd_root=project('archive-fd-limit',1);
my @fd_ids=map {sprintf('fd-%03d',$_)} 0..71;
for my $id (@fd_ids) {
  put("$fd_root/.loomy/logs/archive/events-2026-10-$id.jsonl",lines({ts=>$stamp,type=>'request',id=>$id}));
}
put("$fd_root/.loomy/logs/events.jsonl",lines({ts=>$stamp,type=>'request',id=>'fd-active'}));
my ($fd_status,$fd_output,$fd_error)=readonly('history under 32-descriptor limit',$fd_root,sub {
  command('',{},'/bin/bash','-c','ulimit -n 32 || exit 98; exec perl "$1" history "$2"',
    'archive-fd-limit',$helper,$fd_root)
});
is($fd_status,0,'history streams 72 archives plus the active file under ulimit -n 32') or diag $fd_error;
my @fd_rows=map {eval {$json->decode($_)}} grep {length} split /\n/,$fd_output;
is_deeply([map {ref($_) eq 'HASH' ? $_->{id} : 'invalid-row'} @fd_rows],[ @fd_ids,'fd-active' ],
  'low-descriptor history preserves every approved ID, exact count and archive/active order');

# Fixed baseline: 3 delegations, 690 uncached in+out tokens, 60 cache tokens,
# 90 worker seconds and $2.00. Cache is not counted twice as input.
my $numeric=project('numeric',1);
put("$numeric/.loomy/tasks/001-first.md","---\nid: 1\ntitle: PRIVATE_TASK_CANARY one | [x](file:///PRIVATE_PATH_CANARY)\nstatus: done\n---\nPRIVATE_RESULT_CANARY\n");
put("$numeric/.loomy/tasks/002-second.md","---\nid: 2\ntitle: PRIVATE_TASK_CANARY two\nstatus: build\n---\n");
my @numbers=(
  {ts=>'2026-09-01T00:00:00Z',type=>'delegation',id=>'d1',bridge=>'codex',role=>'developer',family=>'codex',
    model=>'gpt-6-sol',status=>'ok',duration_s=>30,tokens_in=>100,tokens_cached=>10,tokens_out=>20,cost_usd=>0.25,cost_source=>'reported'},
  {ts=>'2026-10-27T12:00:00Z',type=>'delegation',id=>'d2',bridge=>'claude',role=>'reviewer',family=>'claude',
    model=>'claude-sonnet-5-5',status=>'error',duration_s=>60,tokens_in=>200,tokens_cached=>20,tokens_out=>30,cost_usd=>0.5,cost_source=>'estimated'},
  {ts=>'2026-10-27T12:01:00Z',type=>'delegation',id=>'d3',bridge=>'codex',role=>'executor',family=>'codex',
    model=>'gpt-6-luna',status=>'paused',duration_s=>0,tokens_in=>0,tokens_cached=>0,tokens_out=>0,cost_usd=>0,cost_source=>'unknown'},
  {ts=>'2026-10-27T12:02:00Z',type=>'usage',scope=>'lead',agent=>'Explore',family=>'claude',tool=>'claude',
    model=>'claude-sonnet-5-5',messages=>3,tokens_in=>300,tokens_cached=>30,tokens_out=>40,cost_usd=>1.25,cost_source=>'usage'});
put("$numeric/.loomy/logs/archive/events-2026-09.jsonl",lines($numbers[0]));
put("$numeric/.loomy/logs/events.jsonl",lines(@numbers[1..3]));
my $header='date_utc,type,role,agent,family,model,status,duration_s,messages,tokens_in,tokens_cached,tokens_out,cost_usd,cost_source';
sub csv {
  my ($out,$name)=@_; my @lines=split /\n/,$out; is(shift(@lines)//'',$header,"$name keeps the exact existing CSV14 header");
  my @rows;
  for my $line (@lines) {
    my @f=split /,/,$line,-1; is(scalar(@f),14,"$name row has exactly 14 columns");
    push @rows,\@f;
  }
  return \@rows;
}
my ($ns,$ncsv,$ne)=readonly('CSV numeric baseline',$work,sub {cli('log',$numeric,'--csv')});
is($ns,0,'CSV baseline succeeds without registering or creating files') or diag $ne;
my $nr=csv($ncsv,'numeric CSV');
is_deeply($nr,[
  [$numbers[0]{ts},'delegation','developer','','codex','gpt-6-sol','ok',30,'',100,10,20,0.25,'reported'],
  [$numbers[1]{ts},'delegation','reviewer','','claude','claude-sonnet-5-5','error',60,'',200,20,30,0.5,'estimated'],
  [$numbers[2]{ts},'delegation','executor','','codex','gpt-6-luna','paused',0,'',0,0,0,0,'unknown'],
  [$numbers[3]{ts},'usage','lead','Explore','claude','claude-sonnet-5-5','ok','',3,300,30,40,1.25,'usage']],
  'CSV preserves validated dimensions, known zeros, exact tokens, sources and row order');
my ($csv_tok,$csv_cost)=(0,0);
for my $row (@$nr) {$csv_tok+=($row->[9]||0)+($row->[11]||0); $csv_cost+=$row->[12]||0}
is($csv_tok,690,'CSV total tokens match independent baseline');
is($csv_cost,2,'CSV total cost matches independent baseline');
my ($since_cs,$since_csv,$since_ce)=readonly('CSV dated archive selection',$numeric,sub {cli('log',$numeric,'--csv','--since','2026-10-27','-n','1')});
is($since_cs,0,'CSV --since succeeds') or diag $since_ce;
is_deeply([map {$_->[0]} @{csv($since_csv,'dated CSV')}],[map {$_->{ts}} @numbers[1..3]],'CSV --since excludes older archive without applying raw tail size');
my ($ss,$stats,$se)=readonly('stats numeric baseline',$work,sub {cli('stats',$numeric)});
is($ss,0,'stats baseline succeeds read-only') or diag $se;
$stats.=$se; # Human terminal UI writes stderr by its existing contract.
like($stats,qr/Delegations[^\n]*\b3\b/,'stats keeps three baseline delegations');
like($stats,qr/Tokens[^\n]*600\s+in[^\n]*60\s+from cache[^\n]*90\s+out/,'stats keeps exact separate token dimensions');
like($stats,qr/\$2\.00\b/,'stats cost matches CSV total');
like($stats,qr/Availability[^\n]*1 paused[^\n]*0 handed over/,'stats preserves pause accounting separately from errors');
my ($since_ss,$since_stats,$since_se)=readonly('stats dated archive selection',$numeric,sub {cli('stats',$numeric,'--since','2026-10-27')});
is($since_ss,0,'stats --since succeeds') or diag $since_se;
like($since_stats.$since_se,qr/\$1\.75\b/,'stats --since preserves dated cost selection across archives');
my ($rs,$report,$re)=readonly('plain report numeric baseline',$work,sub {cli('report',$numeric)});
is($rs,0,'plain report succeeds without persistent mutation') or diag $re;
$report.=$re;
like($report,qr/PRIVATE_NAME_CANARY/,'local human report retains the permitted project name');
like($report,qr/PRIVATE_TASK_CANARY one/,'local human report retains useful task titles');
like($report,qr/Total[^\n]*\b3\b[^\n]*1 failed[^\n]*1 paused/,'report preserves delegation/error/paused totals');
like($report,qr/Tokens[^\n]*\b690\b/,'report token total matches CSV and stats dimensions');
like($report,qr/Cost[^\n]*\$2\.00\b/,'report cost matches CSV and stats');
ok(!-e "$numeric/docs" && !-e "$numeric/.loomy/logs/content-policy.conf",'plain report creates neither default Markdown nor policy');

# Existing native/subagent/advisor accounting is deliberately different between
# local report and stats. Preserve it while independently validating CSV coverage.
my $coverage=project('accounting-coverage',1);
my @coverage=(
  {ts=>$stamp,type=>'delegation',id=>'hook',session=>'hook-session',bridge=>'subagent',role=>'developer',family=>'claude',model=>'claude-sonnet-5-5',
    status=>'ok',duration_s=>5,tokens_in=>600,tokens_cached=>0,tokens_out=>100,cost_usd=>4,cost_source=>'usage'},
  {ts=>$stamp,type=>'delegation',id=>'native',bridge=>'codex-native',role=>'executor',family=>'codex',model=>'gpt-6-sol',
    status=>'ok',duration_s=>20,tokens_in=>0,tokens_cached=>0,tokens_out=>0,cost_usd=>0,cost_source=>'unknown'},
  {ts=>$stamp,type=>'usage',scope=>'subagent',agent=>'Explore',family=>'claude',model=>'claude-sonnet-5-5',
    tokens_in=>600,tokens_cached=>0,tokens_out=>100,cost_usd=>4,cost_source=>'usage'},
  {ts=>$stamp,type=>'advisor',family=>'claude',model=>'claude-sonnet-5-5',calls=>2,tokens_in=>50,tokens_cached=>0,tokens_out=>5,cost_usd=>0.75,cost_source=>'estimated'});
put("$coverage/.loomy/logs/events.jsonl",lines(@coverage));
my ($cov_s,$cov_csv,$cov_e)=readonly('CSV native and advisor coverage',$coverage,sub {cli('log',$coverage,'--csv')});
is($cov_s,0,'CSV native/advisor fixture succeeds') or diag $cov_e;
my $cov_r=csv($cov_csv,'native/advisor CSV');
is(scalar(@$cov_r),4,'CSV keeps delegation, native zero, usage and advisor rows');
is_deeply([@{$cov_r->[1]}[9..13]],[0,0,0,0,'unknown'],'CSV preserves native unknown cost source and known zero values');
is($cov_r->[3][2],'advisor','CSV retains advisor role mapping');
my ($cov_ss,$cov_stats,$cov_se)=readonly('stats native accounting',$coverage,sub {cli('stats',$coverage)});
is($cov_ss,0,'stats native fixture succeeds') or diag $cov_se;
$cov_stats.=$cov_se;
like($cov_stats,qr/native usage unknown[^\n]*1 finished/,'stats retains separate unknown native usage coverage');
like($cov_stats,qr/Tokens[^\n]*600\s+in[^\n]*100\s+out/,'stats avoids counting subagent delegation tokens twice');
like($cov_stats,qr/\$4\.00\b/,'stats avoids counting subagent money twice');
my ($cov_rs,$cov_report,$cov_re)=readonly('report native accounting',$coverage,sub {cli('report',$coverage)});
is($cov_rs,0,'report native fixture succeeds') or diag $cov_re;
$cov_report.=$cov_re;
like($cov_report,qr/Cost[^\n]*\$8\.75\b/,'report preserves its existing delegation plus usage plus advisor cost domain');
like($cov_report,qr/Advisor[^\n]*2 consultation/,'report retains the advisor call count');

# Invalid dimensions cannot inject cells or numeric suffixes; exponent-valued
# JSON numbers retain their magnitude instead of being sliced by an awk regex.
my $dimensions=project('dimensions',1);
put("$dimensions/.loomy/logs/events.jsonl",lines(
  {%$legacy,id=>'invalid-dims',role=>'ROLE CANARY',family=>'FAMILY CANARY',agent=>'AGENT NAME CANARY',model=>'MODEL|CANARY',status=>'STATUS CANARY',
    tokens_in=>'12 CANARY',tokens_cached=>{},tokens_out=>-1,cost_usd=>'3 CANARY',duration_s=>['DURATION_CANARY']},
  {ts=>$stamp,type=>'usage',scope=>'subagent',family=>'claude',agent=>'AGENT NAME CANARY',model=>'claude-sonnet-5-5',tokens_in=>0,tokens_out=>0,cost_usd=>0},
  {%$legacy,id=>'tiny-number',tokens_in=>1e3,tokens_out=>2e1,cost_usd=>1e-9,duration_s=>2.5}));
my ($ds,$dcsv,$de)=readonly('CSV hostile dimension and exponent input',$dimensions,sub {cli('log',$dimensions,'--csv')});
is($ds,0,'CSV malformed dimensions and numbers do not poison later rows') or diag $de;
my $dr=csv($dcsv,'dimension CSV');
no_canary($dcsv.$de,'CSV malformed dimensions');
is_deeply([@{$dr->[0]}[2,4,5,6]],['unknown','unknown','','unknown'],'CSV has only validated role/family/model/status dimensions');
is($dr->[0][3],'','CSV omits the agent slot where delegation has no approved agent field');
like($dr->[1][3],qr/\Asha256:[0-9a-f]{64}\z/,'CSV arbitrary usage agent name is scoped and opaque');
is_deeply([@{$dr->[0]}[7,9,10,11,12]],['','','','',''],'malformed numeric values are blank rather than invented or partially parsed');
is_deeply([map {0+$dr->[2][$_]} (7,9,11,12)],[2.5,1000,20,1e-9],'CSV preserves decimal/exponent number magnitude');
my ($tiny_ss,$tiny_stats,$tiny_se)=readonly('stats tiny cost and hostile dimensions',$dimensions,sub {cli('stats',$dimensions)});
is($tiny_ss,0,'stats accepts projected malformed/exponent rows') or diag $tiny_se;
like($tiny_stats.$tiny_se,qr/\$0\.00\b/,'stats keeps tiny exponent cost near zero rather than parsing its leading digit');
unlike($tiny_stats.$tiny_se,qr/ROLE CANARY|MODEL\|CANARY|FAMILY CANARY|STATUS CANARY/,'stats prints only validated dimensions');
my ($tiny_rs,$tiny_report,$tiny_re)=readonly('report tiny cost and hostile dimensions',$dimensions,sub {cli('report',$dimensions)});
is($tiny_rs,0,'report accepts projected malformed/exponent rows') or diag $tiny_re;
like($tiny_report.$tiny_re,qr/Cost[^\n]*\$0\.00\b/,'report keeps tiny exponent cost near zero and matches stats');

# Markdown is the explicit durable export: only structural IDs/dimensions and
# figures, with private creation under umask 002 and no destination overwrite.
my $md_dir="$numeric/exported"; my $source_before=manifest("$numeric/.loomy");
my $config_before=manifest($ENV{XDG_CONFIG_HOME});
my ($mds,$mdout,$mde)=cli('report',$numeric,'--md',$md_dir);
is($mds,0,'explicit Markdown report succeeds') or diag $mde;
is_deeply(manifest("$numeric/.loomy"),$source_before,'Markdown export changes no source history object');
is_deeply(manifest($ENV{XDG_CONFIG_HOME}),$config_before,'Markdown export adds no registration, policy or global state');
my @md=glob("$md_dir/*.md");
is(scalar(@md),1,'explicit Markdown writes exactly the requested report file');
my $markdown=@md ? bytes($md[0]) : '';
is((stat($md_dir))[2]&0777,0700,'new Markdown directory is private even under umask 002');
is(@md ? (stat($md[0]))[2]&0777 : 0,0600,'Markdown file is private from creation');
no_canary($markdown,'Markdown report');
my $report_id=substr(sha256_hex("loomy-report-v1\0".$project_id),0,12);
my $other_report_id=substr(sha256_hex("loomy-report-v1\0".$other_id),0,12);
like($markdown,qr/\Q$report_id\E/,'Markdown identifies the project by a derived short ID');
unlike($markdown,qr/\Q$project_id\E/,'Markdown never contains the persistent project identity');
like($markdown,qr/\|\s*1\s*\|/,'Markdown retains first task ID');
like($markdown,qr/\|\s*2\s*\|/,'Markdown retains second task ID');
like($markdown,qr/\b690\b/,'Markdown token total matches numerical baseline');
like($markdown,qr/\$2\.00\b/,'Markdown cost matches numerical baseline');
unlike($markdown,qr/file:|\[x\]|PRIVATE_|\/src\b/,'Markdown contains no authored links, task titles or source paths');

my $today=strftime('%Y-%m-%d',localtime);
for my $attack (qw(symlink-directory writable-directory symlink-file hardlink-file fifo-file)) {
  my $area="$work/md-$attack"; make_path($area,{mode=>0700});
  my $dest="$area/reports"; my $foreign="$area/foreign"; mkdir $foreign,0700 or die;
  put("$foreign/victim","DESTINATION_CANARY\n");
  if ($attack eq 'symlink-directory') {symlink $foreign,$dest or die}
  else {
    mkdir $dest,($attack eq 'writable-directory' ? 0777 : 0700) or die;
    chmod 0777,$dest or die if $attack eq 'writable-directory';
    my $file="$dest/report-$today.md";
    if ($attack eq 'symlink-file') {symlink "$foreign/victim",$file or die}
    elsif ($attack eq 'hardlink-file') {link "$foreign/victim",$file or die}
    elsif ($attack eq 'fifo-file') {mkfifo($file,0600) or die}
  }
  my ($s,$out,$e)=readonly("Markdown $attack destination",$work,sub {cli('report',$numeric,'--md',$dest)});
  isnt($s,0,"Markdown refuses $attack without following, blocking, truncating or repairing it");
  unlike($out.$e,qr/DESTINATION_CANARY|EXISTING_REPORT_CANARY/,'destination refusal diagnostics contain no target bytes');
  like($e,$attack =~ /directory/ ? qr/destination directory is unsafe/ : qr/existing report is not a regular file owned by you/,
    "$attack refusal names its own cause");
}
# A same-day report that Loomy owns is replaced atomically (private temporary file and rename).
{
  my $area="$work/md-replace"; make_path($area,{mode=>0700});
  my $dest="$area/reports"; mkdir $dest,0700 or die; my $file="$dest/report-$today.md";
  put($file,"EXISTING_REPORT_CANARY\n"); my $inode=(stat($file))[1];
  my ($s,$out,$e)=cli('report',$numeric,'--md',$dest);
  is($s,0,'same-day report owned by the user is replaced') or diag $e;
  my $new=bytes($file);
  unlike($new,qr/EXISTING_REPORT_CANARY/,'replacement discards the previous same-day contents');
  like($new,qr/\b690\b/,'replacement is the complete structural report');
  isnt((stat($file))[1],$inode,'replacement goes through a sibling temporary file and rename');
  is((stat($file))[2]&0777,0600,'replacement is private');
  is_deeply([sort grep {!/\A\.\.?\z/} do {opendir my $d,$dest or die; readdir $d}],["report-$today.md"],'no temporary file survives');
  my ($again,undef,$again_e)=cli('report',$numeric,'--md',$dest);
  is($again,0,'a third run the same day also succeeds') or diag $again_e;
  # An owned report that others can write has its own cause and remedy; 0644 is tightened, and said so.
  chmod 0664,$file or die; my $writable_before=bytes($file);
  my ($ws,$wout,$we)=cli('report',$numeric,'--md',$dest);
  isnt($ws,0,'an owned group-writable same-day report is refused');
  like($wout.$we,qr/existing report has unsafe permissions; fix: chmod g-w,o-w '\S*report-\Q$today\E\.md'/,'the refusal names unsafe permissions and the chmod remedy');
  unlike($wout.$we,qr/not a regular file owned by you/,'unsafe permissions do not use the ownership message');
  is(bytes($file),$writable_before,'the unsafe-permission refusal leaves the report untouched');
  chmod 0644,$file or die;
  my ($ts,$tout,$te)=cli('report',$numeric,'--md',$dest);
  is($ts,0,'an owned 0644 same-day report is replaced') or diag $te;
  is((stat($file))[2]&0777,0600,'the replacement tightens it to 0600');
  like($tout.$te,qr/permissions tightened to 0600/,'the tightening is reported');
}
# A pre-existing project ancestor (775 under umask 002) is never judged; only what the tool creates is private.
{
  my $area="$work/md-ancestor"; make_path($area,{mode=>0700});
  my $project_dir="$area/shared"; mkdir $project_dir,0775 or die; chmod 0775,$project_dir or die;
  my ($s,$out,$e)=cli('report',$numeric,'--md',"$project_dir/docs/reports");
  is($s,0,'a 775 pre-existing ancestor does not refuse the destination') or diag $e;
  is((stat("$project_dir/docs"))[2]&0777,0700,'directories created by the tool stay private');
  is((stat("$project_dir/docs/reports"))[2]&0777,0700,'the created report directory stays private');
}
put("$coverage/.loomy/project-id","$other_id\n");
put("$ENV{XDG_CONFIG_HOME}/loomy/projects","$numeric\n$coverage\n");
my ($all_s,$all_out,$all_e)=readonly('plain all-project report',$work,sub {cli('report',$numeric,'--all')});
is($all_s,0,'all-project human report reads the existing registry without refreshing it') or diag $all_e;
my $all_dir="$work/all-reports";
my $all_sources=[manifest("$numeric/.loomy"),manifest("$coverage/.loomy"),manifest($ENV{XDG_CONFIG_HOME})];
my ($all_md_s,$all_md_out,$all_md_e)=cli('report',$numeric,'--all','--md',$all_dir);
is($all_md_s,0,'explicit all-project Markdown export succeeds') or diag $all_md_e;
is_deeply([manifest("$numeric/.loomy"),manifest("$coverage/.loomy"),manifest($ENV{XDG_CONFIG_HOME})],$all_sources,'all-project Markdown changes no source or registry object');
my @all_md=glob("$all_dir/*-all.md");
is(scalar(@all_md),1,'all-project Markdown writes exactly its requested report');
my $all_markdown=@all_md ? bytes($all_md[0]) : '';
no_canary($all_markdown,'all-project Markdown');
like($all_markdown,qr/\Q$report_id\E/,'all-project Markdown retains the first derived project ID');
like($all_markdown,qr/\Q$other_report_id\E/,'all-project Markdown retains the second derived project ID');
unlike($all_markdown,qr/\Q$project_id\E|\Q$other_id\E/,'all-project Markdown never contains a persistent project identity');

# Follow probes own one known child and drain pipes directly: no tmux/census.
sub until_output {
  my ($p,$pattern,$seconds)=@_; my $end=time+($seconds//8);
  pump($p,0.05) while !$p->{done} && $p->{stdout}!~$pattern && time<$end;
  return $p->{stdout}=~$pattern ? 1 : 0;
}
sub stop {
  my ($p)=@_; kill 'TERM',$p->{pid} unless $p->{done}; return finish($p,5);
}
my $follow=project('follow',1); grant($follow);
my $follow_file="$follow/.loomy/logs/events.jsonl";
put($follow_file,lines({%$legacy,id=>'follow-initial'}));
my $fp=start('',{},'/bin/bash',"$repo/scripts/loomy-log.sh",'--root',$follow,'--raw','--legacy-excerpts','-n','1','-f');
ok(until_output($fp,qr/"id":"follow-initial"/),'follow emits its initial selected event');
like($fp->{stdout},qr/PRIVATE_TASK_CANARY/,'follow begins with the explicitly granted bounded excerpt');
my $partial=$json->encode({%$legacy,id=>'follow-partial'});
append($follow_file,substr($partial,0,int(length($partial)/2)));
my $pause=time+0.2; pump($fp,0.03) while time<$pause;
unlike($fp->{stdout},qr/follow-partial/,'follow buffers incomplete JSON without premature output');
append($follow_file,substr($partial,int(length($partial)/2))."\n");
ok(until_output($fp,qr/"id":"follow-partial"/),'follow emits a split record once its newline arrives');
my $legacy_end=length($fp->{stdout});
policy($follow,journal_content=>'structural',policy_generation=>9);
append($follow_file,lines({%$legacy,id=>'follow-revoked',task=>'FOLLOW_PRIVATE_CANARY'}));
ok(until_output($fp,qr/"id":"follow-revoked"/),'follow continues after policy restriction');
no_canary(substr($fp->{stdout},$legacy_end),'next follow batch after policy revocation');
rename $follow_file,"$follow/.loomy/logs/archive/events-2026-11.jsonl" or die;
append("$follow/.loomy/logs/archive/events-2026-11.jsonl",lines({%$legacy,id=>'follow-old-tail'}));
put($follow_file,lines({%$legacy,id=>'follow-reopened'}));
ok(until_output($fp,qr/"id":"follow-reopened"/),'follow reopens the active name after rotation');
ok(until_output($fp,qr/"id":"follow-old-tail"/),'follow drains the retained old inode on rotation');
rename $follow_file,"$follow/.loomy/logs/archive/events-2026-12.jsonl" or die;
put($follow_file,lines({%$legacy,id=>'follow-intermediate'}));
rename $follow_file,"$follow/.loomy/logs/archive/events-2027-01.jsonl" or die;
put($follow_file,lines({%$legacy,id=>'follow-newest'}));
ok(until_output($fp,qr/"id":"follow-newest"/),'follow reopens after rapid rotations');
ok(until_output($fp,qr/"id":"follow-intermediate"/),'follow recovers an intervening archive missed between polls');
put($follow_file,lines({%$legacy,id=>'follow-copytruncate'}));
ok(until_output($fp,qr/"id":"follow-copytruncate"/),'follow recovers same-inode copytruncate rewrites');
my $same_before='{"ts":"'.$stamp.'","type":"request","id":"same-size-before","session":"follow","unknown":"'.('S'x512).'"}'."\n";
my $same_after=$same_before; $same_after =~ s/same-size-before/same-size-afterx/;
is(length($same_after),length($same_before),'copytruncate regression fixture has identical source size and stable long suffix');
put($follow_file,$same_before);
ok(until_output($fp,qr/"id":"same-size-before"/),'follow observes the same-size rewrite baseline');
put($follow_file,$same_after);
ok(until_output($fp,qr/"id":"same-size-afterx"/),'follow notices an equal-size early-ID rewrite despite unchanged final 128 bytes');
my $before_touch=$fp->{stdout}; my @before_metadata=Time::HiRes::stat($follow_file);
Time::HiRes::utime($before_metadata[8],$before_metadata[9]+1,$follow_file) or die;
chmod 0640,$follow_file or die;
my $touch_pause=time+0.2; pump($fp,0.03) while time<$touch_pause;
is($fp->{stdout},$before_touch,'metadata-only mtime/mode changes do not replay an unchanged consumed record');
my $growing=$same_after; $growing =~ s/same-size-afterx/grow-prefix-next/;
my $growing_tail=lines({ts=>$stamp,type=>'request',id=>'grow-tail-only',session=>'follow'});
is(substr($growing,-128),substr($same_after,-128),'growing rewrite retains the prior generation final 128 source bytes');
cmp_ok(length($growing.$growing_tail),'>',length($same_after),'copytruncate rewrite grows beyond the prior consumed file length');
put($follow_file,$growing.$growing_tail);
ok(until_output($fp,qr/"id":"grow-prefix-next"/),'growing copytruncate emits the rewritten early-ID prefix');
ok(until_output($fp,qr/"id":"grow-tail-only"/),'growing copytruncate also emits its newly appended tail');
my $follow_sources=manifest("$follow/.loomy");
my ($fs,$fraw,$fe)=stop($fp);
is_deeply(manifest("$follow/.loomy"),$follow_sources,'follow shutdown changes no historical bytes, modes or mtimes');
my $fr=events($fraw,'follow');
is_deeply([map {$_->{id}} @$fr],[qw(follow-initial follow-partial follow-revoked follow-old-tail follow-reopened follow-intermediate follow-newest follow-copytruncate same-size-before same-size-afterx grow-prefix-next grow-tail-only)],
  'follow selection, split writes, rotations and truncation emit every event exactly once in order');
no_canary(substr($fraw,$legacy_end).$fe,'all follow batches after policy restriction and reopen');

grant($follow);
my $veto=start('',{LOOMY_JOURNAL_TASKS=>0},'/bin/bash',"$repo/scripts/loomy-log.sh",'--root',$follow,'--raw','--legacy-excerpts','-n','1','-f');
ok(until_output($veto,qr/"id":"grow-tail-only"/),'TASKS=0 follow retains its initial structural event');
append($follow_file,lines({%$legacy,id=>'veto-next'}));
ok(until_output($veto,qr/"id":"veto-next"/),'TASKS=0 follow emits a later structural batch');
rename $follow_file,"$follow/.loomy/logs/archive/events-2027-02.jsonl" or die;
put($follow_file,lines({%$legacy,id=>'veto-reopen'}));
ok(until_output($veto,qr/"id":"veto-reopen"/),'TASKS=0 follow restriction survives file reopen');
put("$follow/.loomy/project-id","$other_id\n");
my ($vs,$vraw,$ve)=finish($veto,8);
isnt($vs,0,'identity switch aborts an ongoing export before further output');
no_canary($vraw.$ve,'every TASKS=0 follow batch and identity-change diagnostic');
my $vr=events($vraw,'veto follow');
is_deeply([map {$_->{content_policy}} @$vr],[('structural-v1')x3],'TASKS=0 wins over stored compatibility in every batch');

# Truncate after a noninitial prefix rehash begins, before that rehash reads the
# old consumed length. Only the source fixture changes; no fault marker/spool.
my $fault_root=project('follow-prefix-eof',1);
my $fault_file="$fault_root/.loomy/logs/events.jsonl";
my $fault_initial=lines({ts=>$stamp,type=>'request',id=>'fault-initial',unknown=>'x'x20000});
put($fault_file,$fault_initial);
utime(1_600_000_000,1_600_000_000,$fault_file)==1 or die "could not backdate the rehash fixture\n";
my @fault_stat=Time::HiRes::stat($fault_file);
my $fault_before=manifest($fault_root);
my $fault_code=q{
  use strict; use warnings;
  my ($helper,$root,$dev,$ino,$size,$mtime)=@ARGV; require $helper;
  my $original=Loomy::ContentExport->can('digest_prefix'); my $injected=0;
  no warnings 'redefine';
  local *Loomy::ContentExport::digest_prefix=sub {
    if (!$injected && $_[1]>0) {
      my @current=Time::HiRes::stat($_[0]);
      die "rehash fixture must preserve inode and size while changing mtime\n"
        unless @current && $current[0]==$dev && $current[1]==$ino && $current[7]==$size && $_[1]==$size && $current[9]!=$mtime;
      $injected=1;
      open my $f,'>',"$root/.loomy/logs/events.jsonl" or die;
      print {$f} JSON::PP->new->encode({ts=>'2026-10-27T12:00:00Z',type=>'request',id=>'fault-recovered'})."\n" or die;
      close $f or die;
      die "shortened fixture unexpectedly had a complete prefix\n" if defined $original->(@_);
      return;
    }
    return $original->(@_);
  };
  $|=1; Loomy::ContentExport::raw($root,'structural',1,'',1);
};
my $fault=start('',{},'perl','-e',$fault_code,$helper,$fault_root,@fault_stat[0,1,7,9]);
ok(until_output($fault,qr/"id":"fault-initial"/),'rehash fault follow publishes its initial row');
# Change only the middle byte so the probes match and the rehash starts without a transient truncation.
open my $middle,'+<',$fault_file or die;
defined(sysseek($middle,int(length($fault_initial)/2),0)) or die;
(syswrite($middle,'y',1)//0)==1 or die;
close $middle or die;
ok(until_output($fault,qr/"id":"fault-recovered"/),'short prefix during rehash rewinds and emits the replacement generation') or diag $fault->{stderr};
ok(!$fault->{done},'rehash EOF recovery keeps the follow process alive');
my ($fault_s,$fault_out,$fault_err)=stop($fault);
my $fault_rows=events($fault_out,'rehash EOF follow');
is_deeply([map {$_->{id}} @$fault_rows],['fault-initial','fault-recovered'],'rehash EOF returns the replacement once without partial or stale generation rows');
my $fault_after=manifest($fault_root);
delete $fault_before->{'/.loomy/logs/events.jsonl'};
delete $fault_after->{'/.loomy/logs/events.jsonl'};
is_deeply($fault_after,$fault_before,'rehash EOF fault creates no raw spool or persistent object outside the existing source');
open my $past,'<',$fault_file or die;
defined(sysseek($past,4096,0)) or die;
my @past_rows;
my $past_ok=eval {
  my $reader=Loomy::ContentExport::reader($past,1,1);
  Loomy::ContentExport::drain($reader,sub {push @past_rows,$_[0]},1); 1;
};
ok($past_ok,'watch reader initialized beyond a shortened EOF recovers without dying') or diag $@;
is_deeply([map {$_->{id}} @{events(join('',@past_rows),'initial EOF recovery')}],['fault-recovered'],
  'watch initialization with a disappeared prefix emits the complete current source');
close $past or die;

# Finite reads take one policy snapshot set, independent of the row count.
{
  my $count_root=project('policy-count',1); my $calls=0;
  my $real_snapshot=Loomy::ContentPolicy->can('export_policy_snapshot');
  my $measure=sub {
    my ($n,$all)=@_;
    put("$count_root/.loomy/logs/events.jsonl",lines(map {{ts=>$stamp,type=>'request',id=>"count-$_",session=>'count'}} 1..$n));
    $calls=0; my $out='';
    no warnings qw(redefine once);
    local *Loomy::ContentPolicy::export_policy_snapshot=sub {++$calls; return $real_snapshot->(@_)};
    {local *STDOUT; open STDOUT,'>',\$out or die; Loomy::ContentExport::raw($count_root,'structural',$n,'',0,$all)}
    return ($calls,scalar(() = $out =~ /\n/g));
  };
  my ($few_calls,$few_rows)=$measure->(10,0); my ($many_calls,$many_rows)=$measure->(600,0);
  is([$few_rows,$many_rows]->[1],600,'policy-count fixture emits every selected row');
  is($many_calls,$few_calls,'raw takes the same number of policy snapshots for 10 and 600 rows');
  cmp_ok($many_calls,'<=',3,'a finite raw read takes a constant, small number of policy snapshots');
  my ($hist_calls)=$measure->(600,1);
  is($hist_calls,$few_calls,'history takes the same constant number of snapshots');
}

# The logs directory read must be the one the policy snapshot was taken for.
{
  my $swap=project('logs-swap',1); grant($swap);
  put("$swap/.loomy/logs/events.jsonl",lines({%$legacy,id=>'owned-active'}));
  my $other_logs="$work/logs-swap-foreign"; make_path($other_logs,{mode=>0700});
  put("$other_logs/events.jsonl",lines({%$legacy,id=>'foreign-logs',task=>'FOREIGN_LOGS_CANARY'}));
  my $real_context=Loomy::ContentExport->can('context'); my $swapped=0; my ($out,$ok,$err)=('',undef,'');
  {
    no warnings qw(redefine once);
    local *Loomy::ContentExport::context=sub {
      my $ctx=$real_context->(@_);
      unless ($swapped) {
        $swapped=1;
        rename "$swap/.loomy/logs","$swap/.loomy/preserved-logs" or die;
        symlink $other_logs,"$swap/.loomy/logs" or die;
      }
      return $ctx;
    };
    local *STDOUT; open STDOUT,'>',\$out or die;
    $ok=eval {Loomy::ContentExport::raw($swap,'legacy-excerpts',100,'',0); 1}; $err=$@;
  }
  is($swapped,1,'logs directory replacement is injected once after the policy snapshot');
  ok(!$ok,'logs swapped after the snapshot refuses instead of exporting the other directory');
  unlike($out.$err,qr/FOREIGN_LOGS_CANARY|foreign-logs/,'foreign logs are never exported under the original grant');
  unlink "$swap/.loomy/logs" or die; rename "$swap/.loomy/preserved-logs","$swap/.loomy/logs" or die;
  my $ctx=Loomy::ContentExport::context($swap,'structural',0);
  rename "$swap/.loomy/logs","$swap/.loomy/preserved-logs" or die; symlink $other_logs,"$swap/.loomy/logs" or die;
  ok(!eval {Loomy::ContentExport::policy($ctx); 1},'a policy refresh refuses a logs directory replaced since the snapshot');
  unlink "$swap/.loomy/logs" or die; rename "$swap/.loomy/preserved-logs","$swap/.loomy/logs" or die;
  ok(!eval {Loomy::ContentExport::archives($swap,undef,'1:1'); 1},'archive enumeration refuses a logs directory that is not the pinned one');
}

# The one-off confirmation prompt goes to stderr, which must be a terminal as well.
{
  no warnings qw(redefine once);
  local *Loomy::ContentPolicy::human_tty=sub {1};
  my $prompt=''; my $answer;
  {local *STDERR; open STDERR,'>',\$prompt or die; $answer=Loomy::ContentExport::confirm_legacy()}
  is($answer,0,'confirmation is refused when stderr is not a terminal');
  is($prompt,'','no confirmation prompt is written when stderr is not a terminal');
}

# Presentation filters cap their stdin and refuse visibly instead of truncating.
for my $command (qw(display preview)) {
  my ($ok_s,$ok_out)=command('x' x 1048576,{},'perl',$helper,$command);
  is([$ok_s,length($ok_out)]->[1],1048576,"$command accepts exactly 1 MiB");
  my ($big_s,$big_out)=command('x' x 1048577,{},'perl',$helper,$command);
  like($big_out,qr/Display refused: input exceeds 1 MiB\./,"$command refuses a larger input visibly");
  unlike($big_out,qr/xxx/,"$command refusal never echoes the oversized input");
}
{
  my ($zs,$zo)=command("a\xe2\x80\x8bb\xc2\xadc\xef\xbb\xbfd\xe2\x81\xa0",{},'perl',$helper,'escape');
  is($zo,'a\\u{200B}b\\u{00AD}c\\u{FEFF}d\\u{2060}','zero-width and other format characters are visibly escaped');
  my ($ts,$to)=command("\xe2\x80\xae" x 100,{},'perl',$helper,'escape-line');
  cmp_ok(length($to),'<=',256,'an escaped title is capped at 256 characters');
  like($to,qr/\[\.\.\.\]\z/,'a capped title ends with a visible marker');
  unlike($to,qr/\\u\{[0-9A-F]{0,3}\z/,'the cap never cuts an escape in half');
}
{
  my ($es,$eo,$ee)=command('x' x 1048577,{},'perl',$helper,'escape');
  isnt($es,0,'escape refuses an oversized body instead of truncating it'); is($eo,'','a refused escape writes no body');
  like($ee,qr/Display refused/,'the escape refusal is visible');
}

# An existing human grant applies to every origin; a restriction always wins.
for my $origin (['pipe',{}],['managed',{LOOMY_CLI_MANAGED=>1}],['hook',{LOOMY_HOOK_CONTEXT=>1}],['cron',{TERM=>'',CI=>1}]) {
  my ($name,$env)=@$origin;
  my ($s,$out,$e)=readonly("$name existing-grant compatibility",$root,sub {
    command('',{LOOMY_CLI_MANAGED=>'',%$env},'/bin/bash',"$repo/scripts/loomy-log.sh",'--root',$root,'--raw','--legacy-excerpts','-n','100')
  });
  is($s,0,"$name origin may consume an existing human grant") or diag $e;
  like($out,qr/PRIVATE_TASK_CANARY/,"existing human grant applies to the $name origin");
  for my $veto (['TASKS=0',{LOOMY_JOURNAL_TASKS=>0}],['environment structural',{LOOMY_JOURNAL_CONTENT=>'structural',LOOMY_CONTENT_PROJECT=>$root}]) {
    my ($vname,$venv)=@$veto;
    my ($vs,$vout,$ve)=readonly("$name $vname veto",$root,sub {
      command('',{LOOMY_CLI_MANAGED=>'',%$env,%$venv},'/bin/bash',"$repo/scripts/loomy-log.sh",'--root',$root,'--raw','--legacy-excerpts','-n','100')
    });
    no_canary($vout.$ve,"$name origin with $vname");
    unlike($vout,qr/"content_policy":"legacy-excerpts-v1"/,"$vname veto beats the existing grant for the $name origin");
  }
}

# A legacy logs directory that is group-writable is named, with its remedy.
{
  my $unsafe=project('unsafe-logs',1);
  put("$unsafe/.loomy/logs/events.jsonl",lines($legacy)); chmod 0775,"$unsafe/.loomy/logs" or die;
  for my $which ([log=>'--raw'],[log=>'--csv'],[stats=>()],[report=>()]) {
    my ($cmd,@args)=@$which;
    my ($s,$out,$e)=cli($cmd,$unsafe,@args);
    isnt($s,0,"$cmd refuses an unsafe logs directory");
    like($e,qr/unsafe directory: \S*\.loomy\/logs \(group\/world writable\)/,"$cmd names the unsafe directory");
    like($e,qr/Fix: chmod g-w,o-w '\S*\.loomy\/logs'/,"$cmd gives the chmod remedy");
    unlike($e,qr/missing or invalid project identity/,"$cmd does not blame the project identity");
  }
}

# Follow never rehashes the consumed prefix for an append.
{
  my $hash_root=project('follow-hash',1); my $hash_file="$hash_root/.loomy/logs/events.jsonl";
  my $hash_log="$work/follow-hash-calls";
  put($hash_file,lines({ts=>$stamp,type=>'request',id=>'hash-0',unknown=>'x'x20000}));
  my $hash_code=q{
    use strict; use warnings;
    my ($helper,$root,$log)=@ARGV; require $helper; my $real=Loomy::ContentExport->can('digest_prefix');
    no warnings 'redefine';
    local *Loomy::ContentExport::digest_prefix=sub {open my $f,'>>',$log or die; print {$f} "$_[1]\n"; close $f or die; return $real->(@_)};
    $|=1; Loomy::ContentExport::raw($root,'structural',1,'',1);
  };
  my $hp=start('',{},'perl','-e',$hash_code,$helper,$hash_root,$hash_log);
  ok(until_output($hp,qr/"id":"hash-0"/),'append probe follow publishes its initial row');
  for my $n (1..20) {
    append($hash_file,lines({ts=>$stamp,type=>'request',id=>"hash-$n",unknown=>'y'x200}));
    ok(until_output($hp,qr/"id":"hash-$n"/),"append $n is emitted") or last;
  }
  my @hashed=-e $hash_log ? grep {$_>0} split /\n/,bytes($hash_log) : ();
  is(scalar(@hashed),0,'twenty appends never rehash a non-empty consumed prefix');
  stop($hp);
}

# The strict fast readers and writer are byte-equivalent to the full JSON encoder.
{
  my $full=JSON::PP->new->utf8->ascii->canonical->max_depth(32);
  my @keys=qw(ts type id role model status tokens_in cost_usd duration_s note a_b A1);
  my @values=('"plain"','"with space"','""','"a\\"b"','"back\\\\slash"','"\\u00e9"','"caf'."\xc3\xa9".'"','"\\n"','"tab'."\t".'"','"\x7f"',
    '0','12','-5','0.125','-0.5','1e3','1E-3','1.5e+2','-0','00','01','1.','.5','123456789012345','1234567890123456','true','false','null',
    '[]','{}','[1]','{"x":"y"}','"x" ','+1','NaN');
  srand(20260211); my ($rows,$fast,$mismatch,$enc_mismatch)=(0,0,0,0);
  my @raw=('{}','{} ','{"a":1}'."\n",'{ "a":1}','{"a":1 }','{"a":1,"a":2}','{"a":1,}','{"a":1}x','[1]','"x"','{"a":"b"}'."\r\n",'{"a":-0.0}','{"a":"\\ud83d\\ude00"}');
  for (1..4000) {
    my @pairs; for (1..1+int(rand(7))) {push @pairs,'"'.$keys[rand @keys].'":'.$values[rand @values]}
    push @raw,'{'.join(',',@pairs).'}'.(rand()<0.5 ? "\n" : '');
  }
  for my $raw (@raw) {
    ++$rows; my $got=Loomy::ContentExport::fast_row($raw); my $want=eval {$full->decode($raw)};
    next unless defined $got; ++$fast;
    # Policy regexes cache the string form of numbers (POK with IOK/NOK): the writer must still match the encoder.
    for my $k (keys %$got) {$got->{$k} =~ /\A[0-9]/ if rand()<0.5}
    $mismatch++ unless ref($want) eq 'HASH' && $full->encode($got) eq $full->encode($want);
    $enc_mismatch++ unless Loomy::ContentExport::body_json($got) eq substr($full->encode($got),1);
  }
  cmp_ok($fast,'>',100,'the fast reader accepts a substantial share of plain rows');
  is($mismatch,0,'every row the fast reader accepts decodes identically to the full decoder');
  is($enc_mismatch,0,'the flat writer emits the same bytes as the full encoder');
  my $mixed={a=>1,b=>'x',c=>0.5,d=>'12',e=>3};
  is(Loomy::ContentExport::body_json($mixed),substr($full->encode($mixed),1),'string and numeric kinds stay distinct in the flat writer');
  for my $odd ({a=>"caf\x{e9}"},{a=>"q\"uote"},{a=>[1]},{a=>undef},{a=>1e20},{a=>JSON::PP::true()},{'a-b'=>1}) {
    is(Loomy::ContentExport::body_json($odd),substr($full->encode($odd),1),'unusual bodies fall back to the full encoder');
  }
}

# The whole projection pipeline (project_with_policy -> line) is byte-identical to the full encoder,
# including numeric values of validated string fields (cached string forms), with and without JSON::PP's B mode.
{
  my $pipe_root=project('pipeline',1);
  my $code=q{
    use strict; use warnings; my ($helper,$root)=@ARGV; require $helper;
    my $full=JSON::PP->new->utf8->ascii->canonical->max_depth(32);
    my $ref=sub {
      my ($e)=@_; my %body=%$e; my ($ts,$type)=delete @body{qw(ts type)};
      my $sc=sub {substr($full->encode([$_[0]]),1,-1)};
      my $prefix='{"ts":'.$sc->($ts).',"type":'.$sc->($type);
      $prefix.=',"id":'.$sc->(delete $body{id}) if exists $body{id};
      return $prefix.(keys(%body) ? ','.substr($full->encode(\%body),1) : '}')."\n";
    };
    my $ctx=Loomy::ContentExport::context($root,'structural',0); Loomy::ContentExport::refresh($ctx);
    my @numbers=(7,123,'0',-5,0.5,1234567890123456,12345678901234567890,1e20);
    my ($rows,$bad)=(0,0);
    for my $n (@numbers) {
      for my $row (
        qq({"ts":"2026-10-27T12:00:00Z","type":"request","id":$n,"session":$n}),
        qq({"ts":"2026-10-27T12:00:00Z","type":"delegation","id":$n,"role":"developer","model":$n,"family":"codex","status":"ok","agent":$n,"name":$n}),
        qq({"ts":"2026-10-27T12:00:00Z","type":"usage","scope":"lead","model":$n,"agent":$n,"tokens_in":$n,"messages":$n}),
        qq({"ts":"2026-10-27T12:00:00Z","type":"advisor","id":$n,"model":$n,"calls":$n}),
        qq({"ts":"2026-10-27T12:00:00Z","type":"phase","phase":"build","checkpoint_value":$n,"id":$n}),
        qq({"ts":"2026-10-27T12:00:00Z","type":"session_observed","session":$n,"name":$n,"checkpoint_value":$n})) {
        my $out=Loomy::ContentExport::project($ctx,$row,''); next unless $out; ++$rows;
        ++$bad unless Loomy::ContentExport::line($out) eq $ref->($out);
      }
    }
    print "rows=$rows bad=$bad\n";
  };
  for my $b (undef,0,1) {
    my %env=defined($b) ? (PERL_JSON_PP_USE_B=>$b) : ();
    my ($s,$out,$e)=command('',\%env,'perl','-e',$code,$helper,$pipe_root);
    is($s,0,'pipeline comparison runs'.(defined($b) ? " with PERL_JSON_PP_USE_B=$b" : '')) or diag $e;
    like($out,qr/\Arows=([1-9][0-9]+) bad=0\n\z/,'project_with_policy -> line is byte-identical to the full encoder'.(defined($b) ? " (B mode $b)" : ''));
  }
}

# Feedback keeps its independent structural bundle, explicit user body and
# useful versions/type/phase, with no raw-mode dependency or durable body copy.
my $feedback_body='The watcher misses a completed task; expected an updated counter. Literal $HOME and $(touch never) stay text.';
my ($fbs,$fbout,$fbe)=readonly('feedback offline preview',$work,sub {
  command('',{TERM_PROGRAM=>'TERMINAL CANARY'},'/bin/bash',"$repo/scripts/loomy-feedback.sh",'--root',$root,'--print',$feedback_body)
});
is($fbs,0,'feedback --print succeeds without provider execution or network') or diag $fbe;
like($fbout,qr/\Q$feedback_body\E/,'feedback preview retains the explicit user issue body literally');
like($fbout,qr/Context \(attached by loomy feedback, anonymized\)/,'feedback preview retains its useful context section');
like($fbout,qr/\| Claude Code \| 2\.3\.4 \|/,'feedback keeps bounded provider version metadata from the local version stub');
like($fbout,qr/cli.*mvp.*SOLO.*codex/s,'feedback keeps validated type, stage, mode and lead metadata');
like($fbout,qr/Latest log events \(structure only\)/,'feedback retains independently projected journal context');
no_canary($fbout.$fbe,'feedback context with existing legacy grant');
unlike($fbout,qr/\Q$project_id\E|\Q$label_ref->{label_id}\E/,'feedback attachment does not disclose persistent project/label identity');
my $no_identity=project('feedback-no-identity',0);
put("$no_identity/.loomy/logs/events.jsonl",lines($legacy));
my ($fns,$fnout,$fne)=readonly('feedback missing-identity preview',$work,sub {cli('feedback',$no_identity,'--print',$feedback_body)});
is($fns,0,'feedback missing-identity preview remains useful') or diag $fne;
like($fnout,qr/\Q$feedback_body\E/,'missing-identity feedback still retains the explicit issue body');
unlike($fnout,qr/```json/,'missing identity supplies no unsalted journal attachment');
ok(!-e "$no_identity/.loomy/project-id",'feedback never creates a missing project identity');
my $feedback_source=bytes("$repo/scripts/loomy-feedback.sh");
unlike($feedback_source,qr/\b(?:mktemp|BODY_FILE|FEEDBACK_TMP)\b/,'feedback has no issue/body disk staging branch');
unlike($feedback_source,qr/<<</,'feedback transports content through pipes instead of here-strings');
for my $sub (qw(list triage mark close)) {
  my ($s,$out,$e)=readonly("feedback --print $sub remains offline",$work,sub {
    command('',{},'/bin/bash',"$repo/scripts/loomy-feedback.sh",$sub,'--print','--root',$root)
  });
  isnt($s,0,"feedback --print refuses accidental $sub instead of contacting GitHub");
}

# Control and bidi characters are visibly escaped: the previewed text is the text that is sent.
{
  my $message="Hidden \x{202e}reverse\x{2066} \e[31mred\e[0m \x{7}bell";
  my ($s,$out,$e)=command('',{},'/bin/bash',"$repo/scripts/loomy-feedback.sh",'--root',$root,'--print',encode('UTF-8',$message));
  is($s,0,'feedback --print accepts a message with control and bidi characters') or diag $e;
  unlike($out,qr/[\x00-\x08\x0b-\x1f\x7f]|\xe2\x80\xae|\xe2\x81\xa6/,'no raw control or bidi byte reaches the printed body');
  like($out,qr/\\u\{202E\}reverse\\u\{2066\} \\x1B\[31mred\\x1B\[0m \\x07bell/,'control and bidi characters are shown as visible escapes');
}

# One stale or identity-less project does not block the machine report.
{
  my $noid=project('all-no-identity',0); put("$noid/.loomy/logs/events.jsonl",lines($legacy));
  put("$ENV{XDG_CONFIG_HOME}/loomy/projects","$numeric\n$noid\n$coverage\n");
  my $registry=bytes("$ENV{XDG_CONFIG_HOME}/loomy/projects");
  my ($s,$out,$e)=readonly('all-project report with a stale project',$work,sub {cli('report',$numeric,'--all')});
  is($s,0,'a project without identity is skipped, not fatal') or diag $e;
  like($out.$e,qr/Skipped \S*all-no-identity: /,'the skipped project is named');
  like($out.$e,qr/2 project\(s\)/,'the other projects are kept');
  my $md_all="$work/all-skip-reports"; my ($ms,undef,$me)=cli('report',$numeric,'--all','--md',$md_all);
  is($ms,0,'explicit all-project Markdown also skips it') or diag $me;
  my ($skipped_md)=glob("$md_all/*-all.md"); my $skipped_text=$skipped_md ? bytes($skipped_md) : '';
  unlike($skipped_text,qr/all-no-identity/,'the skipped project does not appear in the Markdown');
  is(bytes("$ENV{XDG_CONFIG_HOME}/loomy/projects"),$registry,'the registry is not rewritten');
}

is(-e $calls ? bytes($calls) : '', '', 'all probes made zero provider, network, posting or process-census calls');
done_testing();
