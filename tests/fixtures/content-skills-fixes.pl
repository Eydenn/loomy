# R2-T5b skills regressions. Every write and command is isolated under one tmp root.
use strict;
use warnings;
use utf8;
use Cwd qw(abs_path);
use Encode qw(encode decode);
use File::Path qw(make_path);
use POSIX ();
use Test::More;
use Time::HiRes ();

my ($repo,$requested)=@ARGV;
$repo=abs_path($repo//'') or die "repository required\n";
die "isolated skills fixture root required\n" unless defined($requested)
    && $requested =~ m{\A(?:/private)?/tmp/loomy-content-stores\.[^/]+/skills-fixes\z};
umask 0077;
make_path($requested,{mode=>0700});
my $work=abs_path($requested) or die;
die "canonical skills fixture root escaped test tmp\n" unless $work =~ m{\A(?:/private)?/tmp/loomy-content-stores\.[^/]+/skills-fixes\z};

sub put {
    my ($path,$raw,$mode)=@_;
    die "fixture write escaped tmp root\n" unless index($path,"$work/")==0;
    $raw=encode('UTF-8',$raw) if utf8::is_utf8($raw);
    open my $f,'>',$path or die; binmode $f;
    print {$f} $raw or die; close $f or die;
    chmod($mode//0600,$path) or die;
}
sub bytes {
    my ($path)=@_; return '' unless -f $path;
    open my $f,'<',$path or die; binmode $f; local $/; return <$f>//'';
}
my $sequence=0;
sub command {
    my ($env,@argv)=@_; my $id=++$sequence;
    my ($out,$err)=("$work/command-$id.out","$work/command-$id.err");
    my $begin=Time::HiRes::time;
    my $pid=fork(); die unless defined $pid;
    if (!$pid) {
        @ENV{keys %$env}=values %$env;
        open STDIN,'<','/dev/null' or POSIX::_exit(125);
        open STDOUT,'>',$out or POSIX::_exit(125);
        open STDERR,'>',$err or POSIX::_exit(125);
        alarm 4;
        exec @argv or POSIX::_exit(126);
    }
    waitpid($pid,0);
    return ($?,bytes($out),bytes($err),Time::HiRes::time-$begin);
}
sub shell {
    my ($root,$body,%env)=@_;
    return command({REPO=>$repo,PROJECT=>$root,%env},'/bin/bash','-c',<<'SH'
set -euo pipefail
ai_journal_write() { :; }
source "$REPO/scripts/lib/i18n.sh"
source "$REPO/scripts/lib/skills.sh"
_sk_fetch() {
  printf '%s\n' fetch >>"$PROJECT/fetches.log"
  mkdir -p "$4"
  printf '%s\n' '# Offline synthetic skill' >"$4/SKILL.md"
}
SH
        .$body);
}
sub cli {
    my ($root,$lang)=@_;
    return command({LOOMY_LANG=>$lang// 'en',LOOMY_UI_LANG=>$lang// 'en'},
        '/bin/bash',"$repo/scripts/loomy-skills.sh",'--root',$root,'list');
}

# No real provider, network, Git, quota probe or process census can be reached.
my $bin="$work/bin"; make_path($bin,{mode=>0700});
for my $name (qw(curl wget gh git pgrep ps tmux claude codex)) {
    put("$bin/$name",'#!/bin/sh'."\n".'printf "%s\n" "$0" >>"$SKILLS_FORBIDDEN_LOG"'."\nexit 97\n",0700);
}
put("$bin/perl",<<'PERL',0700);
#!/usr/bin/perl
use strict;
use warnings;
my $probe=q{
BEGIN {
    require IO::Handle;
    require Fcntl;
    no warnings 'redefine';
    my $sync=\&IO::Handle::sync;
    *IO::Handle::sync=sub {
        my @s=CORE::stat($_[0]);
        if (defined($ENV{SKILLS_SYNC_LOG}) && @s) {
            my $dir=Fcntl::S_ISDIR($s[2]);
            open my $f,'>>',$ENV{SKILLS_SYNC_LOG} or die;
            print {$f} ($dir ? "directory $s[0]:$s[1]\n" : "file\n") or die;
            close $f or die;
            return undef if $dir && $ENV{SKILLS_SYNC_FAIL_DIRECTORY};
        }
        return $sync->(@_);
    };
    *CORE::GLOBAL::rename=sub ($$) {
        my $ok=CORE::rename($_[0],$_[1]);
        if ($ok && defined($ENV{SKILLS_SYNC_LOG})) {
            open my $f,'>>',$ENV{SKILLS_SYNC_LOG} or die;
            print {$f} "rename\n" or die; close $f or die;
        }
        return $ok;
    };
}
};
if (@ARGV>=2 && $ARGV[0] eq '-e') {$ARGV[1]=$probe.$ARGV[1]}
exec '/usr/bin/perl',@ARGV or die;
PERL
$ENV{PATH}="$bin:/usr/bin:/bin:/usr/sbin:/sbin";
$ENV{SKILLS_FORBIDDEN_LOG}="$work/forbidden.log";
@ENV{qw(HOME XDG_CONFIG_HOME XDG_STATE_HOME XDG_CACHE_HOME TMPDIR)}=
    map {"$work/$_"} qw(home config state cache tmp);
make_path(@ENV{qw(HOME XDG_CONFIG_HOME XDG_STATE_HOME XDG_CACHE_HOME TMPDIR)},{mode=>0700});
@ENV{qw(LOOMY_HOME LOOMY_LANG LOOMY_UI_LANG NO_COLOR LOOMY_NO_AUTOUPDATE LOOMY_CATALOG_CHECK LOOMY_CLI_MANAGED)}=
    ($repo,'en','en',1,1,0,1);
delete @ENV{qw(LOOMY_NATIVE_NOW LOOMY_FIXTURE_NOW SKILLS_SYNC_LOG SKILLS_SYNC_FAIL_DIRECTORY)};

my ($catalog)=grep {/\Aopenai-docs\|/} split /\n/,bytes("$repo/catalog/skills.conf");
die "catalog fixture absent\n" unless $catalog;
my @identity=(split /\|/,$catalog,-1)[0..4];
my $typed=join('|',@identity,'2026-10-01','task:42','scanned',3,qw(yes no yes no))."\n";
my $legacy=join('|',@identity,'2026-10-01','Local legacy reason','Local legacy analysis')."\n";
sub project {
    my ($name,$raw,$mode)=@_; my $root="$work/$name";
    make_path("$root/.loomy",{mode=>0700});
    put("$root/.loomy/brief.md","---\nai_mode: SOLO\nai_lead: codex\ntype: local\n---\n");
    put("$root/.loomy/skills.lock",$raw,$mode) if defined $raw;
    return $root;
}
sub no_temp {
    my ($root,$label)=@_;
    is_deeply([grep {-e $_ || -l $_} (glob("$root/.loomy/.skills.lock.*"),"$root/.loomy/skills.lock.d")],[],"$label leaves no temp or writer lock");
}
sub control_free {
    my ($raw,$label)=@_; my $text=decode('UTF-8',$raw);
    unlike($text,qr/[\x00-\x08\x0b\x0c\x0e-\x1f\x7f-\x9f]/,$label);
}

for my $mode (0664,0666) {
    my $label=sprintf('%04o',$mode); my $root=project("mode-$label",$typed,$mode);
    my ($rc,$out,$err)=shell($root,'skills_lock_line "$PROJECT" openai-docs');
    is($rc==0?1:0,$mode==0664?1:0,"$label lock read follows the world-write rule") or diag $err;
    is($out,$mode==0664?$typed:'',"$label read exposes only an accepted lock");
    ($rc,$out,$err)=shell($root,'skills_lock_rewrite "$PROJECT"');
    is($rc==0?1:0,$mode==0664?1:0,"$label lock rewrite follows the world-write rule") or diag $err;
    is(bytes("$root/.loomy/skills.lock"),$typed,"$label rewrite preserves typed identities and facts");
    is((stat("$root/.loomy/skills.lock"))[2]&0777,$mode==0664?0600:0666,"$label rewrite mode is correct");
    no_temp($root,$label);
}

{
    my $root=project('invalid-row',$typed."PRIVATE_INVALID_IDENTITY|not-a-row\n");
    my $before=bytes("$root/.loomy/skills.lock");
    my ($rc,$out,$err)=shell($root,'skills_lock_rewrite "$PROJECT"');
    isnt($rc,0,'invalid retained identity refuses a rewrite');
    like($err,qr/Invalid skills lock row.*Correct or remove.*\.loomy\/skills\.lock.*retry/s,'invalid-row error includes a concrete recovery hint');
    unlike($err,qr/PRIVATE_INVALID_IDENTITY/,'invalid-row error does not quote untrusted contents');
    is(bytes("$root/.loomy/skills.lock"),$before,'invalid-row failure preserves historical bytes');
    no_temp($root,'invalid row');
}

for my $format (qw(legacy typed)) {
  for my $encoding (qw(bytes utf8)) {
    my @fields=split /\|/,$format eq 'legacy'?$legacy:$typed,-1; $fields[-1] =~ s/\n\z//;
    # Both terminal ESC and Unicode C1 characters occur across all identity/display fields.
    for my $i (0..$#fields) {substr($fields[$i],int(length($fields[$i])/2),0)=($i%2 ? "\x{85}\x{9b}" : "\e\x01\t")}
    if ($format eq 'typed') {$fields[6]="UNRECOGNIZED_REASON\e\x{85}"}
    my $raw=join('|',@fields)."\n"; utf8::upgrade($raw) if $encoding eq 'utf8';
    my $root=project("controls-$format-$encoding",$raw);
    my $before=bytes("$root/.loomy/skills.lock");
    for my $lang (qw(en fr)) {
        my ($rc,$out,$err)=cli($root,$lang);
        my $display=$out.$err;
        is($rc,0,"$lang $format $encoding list remains locally readable");
        control_free($display,"$lang $format $encoding list strips all C0/C1 controls");
        like($display,qr/openai-docs.*openai.*Apache-2\.0.*2026-10-01/s,"$lang $format $encoding display retains sanitized identity fields");
        if ($format eq 'legacy') {
            like($display,qr/Local legacy reason.*Local legacy analysis/s,"$lang sanitized legacy prose remains locally readable");
        } else {
            unlike($display,qr/UNRECOGNIZED_REASON/ ,"$lang unknown reason never prints its raw code");
            like(decode('UTF-8',$display),$lang eq 'en'?qr/unknown installation reason/:qr/raison d.installation inconnue/i,"$lang unknown reason uses the local translation");
        }
        is(bytes("$root/.loomy/skills.lock"),$before,"$lang $format display does not rewrite history");
    }
  }
}
{
    my $raw=join('|',@identity,'2026-10-01',"日本語 café\x{85} raison","français\e 解析")."\n";
    my $root=project('unicode-preserved',$raw);
    my ($rc,$out,$err)=cli($root,'en');
    is($rc,0,'valid Unicode display remains readable');
    like(decode('UTF-8',$out.$err),qr/日本語 café raison.*français 解析/s,'control removal preserves Japanese and accented UTF-8 bytes');
    control_free($out.$err,'Unicode-preserving output is still terminal safe');
    is(bytes("$root/.loomy/skills.lock"),encode('UTF-8',$raw),'Unicode display leaves historical bytes untouched');
}
{
    my @row=split /\|/,$typed,-1;
    @row[1,4,5,6]=('INVALID_SOURCE','INVALID/LICENCE','INVALID_DATE','INVALID_REASON');
    my $root=project('invalid-display-fields',join('|',@row));
    my ($rc,$out,$err)=cli($root,'en');
    is($rc,0,'list degrades invalid source/licence/date values locally');
    unlike($out.$err,qr/INVALID_(?:SOURCE|REASON|DATE)|INVALID\/LICENCE/,'list prints no invalid source/licence/date/reason value');
    cmp_ok(scalar(()=($out.$err)=~/unknown/g),'>=',4,'invalid display values become finite unknown text');
    ($rc,$out,$err)=shell($root,'skills_reason_display $\'PRIVATE_UNKNOWN_REASON\\e\\302\\205\'');
    is($rc,0,'unknown reason display remains callable directly');
    is($out,'unknown installation reason','direct unknown reason uses finite translated text');
}

my @operations=(
    ['lookup','skills_lock_line "$PROJECT" openai-docs'],
    ['updates','skills_updates "$PROJECT"'],
    ['sync','skills_sync "$PROJECT"'],
    ['from-lock install','skills_install "$PROJECT" openai-docs user force lock'],
    ['rewrite','skills_lock_rewrite "$PROJECT"'],
    ['list',undef],
);
for my $case (
    ['oversize',$typed.('x'x(262145-length($typed))),qr/exceeds 256 KiB/],
    ['overline',$typed.('x'x4097)."\n",qr/longer than 4096 bytes/],
    ['overlines',"\n"x1025,qr/exceeds 1024 lines/],
) {
    my ($name,$raw,$message)=@$case; my $root=project("limit-$name",$raw);
    for my $operation (@operations) {
        my ($label,$body)=@$operation;
        my ($rc,$out,$err,$elapsed)=defined($body)?shell($root,$body):cli($root,'en');
        isnt($rc,0,"$name $label refuses the lock");
        like($err,$message,"$name $label explains its bound");
        cmp_ok($elapsed,'<',2,"$name $label finishes without an unbounded read");
        is(bytes("$root/.loomy/skills.lock"),$raw,"$name $label preserves old bytes");
        no_temp($root,"$name $label");
    }
    is(bytes("$root/fetches.log"),'',"$name refuses before any fetch");
    ok(!-d "$root/.agents/skills","$name refuses before installing folders");
}
{
    my $row=join('|',@identity,'2026-10-01','','Local analysis');
    my $at_line=$row.('x'x(4096-length($row)))."\n";
    my $root=project('exact-line',$at_line);
    my ($rc,$out,$err)=shell($root,'skills_lock_line "$PROJECT" openai-docs');
    is($rc,0,'a line of exactly 4096 bytes remains readable') or diag $err;
    is($out,$at_line,'the line boundary preserves raw local history');
    $row.=('x'x(4095-length($row)))."\n";
    my $raw=$row x 64; is(length($raw),262144,'byte boundary fixture is exactly 256 KiB');
    $root=project('exact-byte',$raw);
    ($rc,$out,$err)=shell($root,'_sk_lock_read "$PROJECT"');
    is($rc,0,'exactly 256 KiB remains readable') or diag $err;
    is($out,$raw,'the byte boundary preserves every complete raw row');
    ($rc,$out,$err)=shell($root,'skills_lock_rewrite "$PROJECT"');
    is($rc,0,'a bounded legacy store can rewrite to smaller typed rows') or diag $err;
    cmp_ok(length(bytes("$root/.loomy/skills.lock")),'<',262144,'the accepted rewrite keeps its output bound');
}
{
    my $root=project('exact-lines',$typed x 1024);
    my ($rc,$out,$err)=shell($root,'skills_lock_line "$PROJECT" openai-docs');
    is($rc,0,'exactly 1024 lines remain readable') or diag $err;
    ($rc,$out,$err)=shell($root,'_sk_lock_write "$PROJECT" another-skill "another-skill|openai|skills/another|abcdef0|MIT|2026-10-01|user|scanned|0|no|no|no|no"');
    isnt($rc,0,'an extra replacement row cannot cross the writer line-count bound');
    like($err,qr/exceeds 1024 lines/,'writer output line-count failure explains its bound');
    is(bytes("$root/.loomy/skills.lock"),$typed x 1024,'writer output bound preserves the input lock');
    no_temp($root,'writer line-count bound');
    my @six=@identity; $six[2]='p'x130;
    my $raw=(join('|',@six,'2026-10-01')."\n") x 1024;
    cmp_ok(length($raw),'<',262144,'output-growth fixture starts within its byte bound');
    $root=project('output-growth',$raw);
    ($rc,$out,$err)=shell($root,'skills_lock_rewrite "$PROJECT"');
    isnt($rc,0,'projection growth cannot cross the writer byte bound');
    like($err,qr/exceeds 256 KiB/,'writer output byte failure explains its bound');
    is(bytes("$root/.loomy/skills.lock"),$raw,'writer output byte failure preserves historical bytes');
    no_temp($root,'writer byte bound');
}
{
    my @bad=split /\|/,$typed,-1;
    $bad[1]='x[$(touch "$PROJECT/source-executed")]';
    my $root=project('invalid-source',$typed.join('|',@bad));
    for my $operation ('skills_sync "$PROJECT"','skills_install "$PROJECT" openai-docs user force lock') {
        my ($rc,$out,$err)=shell($root,$operation);
        isnt($rc,0,'every from-lock identity is validated before installation');
        unlike($out.$err,qr/source-executed/,'invalid source diagnostics never quote the source');
    }
    is(bytes("$root/fetches.log"),'','invalid later source prevents earlier valid-row fetches');
    ok(!-e "$root/source-executed",'invalid source is never evaluated');
}
for my $operation (qw(create rewrite)) {
    my $root=project("directory-sync-$operation",$operation eq 'rewrite'?$legacy:undef);
    my $log="$root/sync.log"; my @parent=stat("$root/.loomy");
    my ($rc,$out,$err)=shell($root,'_sk_lock_write "$PROJECT" openai-docs "$REPLACEMENT"',
        REPLACEMENT=>$typed,SKILLS_SYNC_LOG=>$log);
    is($rc,0,"$operation synchronizes its replacement") or diag $err;
    is(bytes($log),"file\nrename\ndirectory $parent[0]:$parent[1]\n","$operation fsyncs the pinned parent after rename");
    no_temp($root,"directory sync $operation");
}
{
    my $root=project('directory-sync-error',$legacy);
    my ($rc,$out,$err)=shell($root,'_sk_lock_write "$PROJECT" openai-docs "$REPLACEMENT"',
        REPLACEMENT=>$typed,SKILLS_SYNC_LOG=>"$root/sync.log",SKILLS_SYNC_FAIL_DIRECTORY=>1);
    isnt($rc,0,'directory-sync failure is reported');
    like($err,qr/was replaced.*directory could not be synchronized/,'directory-sync error accurately identifies the completed rename');
    is(bytes("$root/.loomy/skills.lock"),$typed,'directory-sync failure retains the complete renamed typed lock');
    no_temp($root,'directory-sync error');
}
is(bytes("$work/forbidden.log"),'','all regression checks stay offline without provider, quota or process probes');
done_testing();
