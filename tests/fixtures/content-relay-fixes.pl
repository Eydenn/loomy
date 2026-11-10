# R2-T5b relay acceptance: local recordings, pinned durability and crash cleanup.
use strict;
use warnings;
use Cwd qw(abs_path);
use Fcntl qw(:DEFAULT :mode :flock);
use File::Path qw(make_path);
use POSIX ();
use Test::More;

my ($repo,$requested)=@ARGV;
$repo=abs_path($repo//'') or die "repository required\n";
die "isolated fixture root required\n" unless defined($requested)
    && $requested =~ m{\A(?:/private)?/tmp/loomy-content-stores\.[^/]+/relay-fixture\z};
umask 0077;
make_path($requested,{mode=>0700});
my $work=abs_path($requested) or die;
die "canonical fixture root escaped test tmp\n" unless $work =~ m{\A(?:/private)?/tmp/loomy-content-stores\.[^/]+/relay-fixture\z};
my $canary='RELAY_PRIVATE_REASON_CANARY';

sub put {
    my ($path,$raw,$mode)=@_;
    die "fixture write escaped tmp root\n" unless index($path,"$work/")==0;
    open my $h,'>',$path or die; binmode $h;
    print {$h} $raw or die; close $h or die; chmod($mode//0600,$path) or die;
}
sub bytes {my $path=shift; return '' unless -f $path; open my $h,'<',$path or die; binmode $h; local $/; return <$h>//''}
sub project {
    my ($name)=@_; my $root="$work/$name";
    make_path("$root/.loomy/logs",{mode=>0700});
    put("$root/.loomy/brief.md","---\nname: Synthetic relay\nai_mode: DUO\nai_lead: claude\n---\n");
    put("$root/.loomy/state","phase=done\n");
    return $root;
}
sub legacy {
    my ($master,$manual,$reason)=@_;
    my $acting=$master eq 'claude'?'codex':'claude';
    return "master=$master\nacting=$acting\nsince=2026-10-01T00:00:00Z\nreason=".($reason//$canary)."\nresume_at=1999999999\nmanual=$manual\n";
}
my $typed="master=claude\nacting=codex\nsince=2026-10-01T00:00:00Z\nreason_code=quota\nquota_window=5h\nused_percent=92\nresume_at=1999999999\nmanual=0\n";
my $bin="$work/bin"; make_path($bin,{mode=>0700});
for my $name (qw(curl wget gh git ps pgrep lsof tmux osascript)) {
    put("$bin/$name",'#!/bin/sh'."\n".'printf "%s\n" "$0" >>"$RELAY_FORBIDDEN_LOG"'."\nexit 97\n",0700);
}
for my $name (qw(claude codex open)) {
    put("$bin/$name",'#!/bin/sh'."\n".'printf "%s\000" "$0" "$@" >>"$RELAY_ARGV_LOG"'."\nexit 0\n",0700);
}
put("$bin/pbcopy",'#!/bin/sh'."\n".'cat >>"$RELAY_CLIP_LOG"'."\n",0700);
put("$bin/uname",<<'SH',0700);
#!/bin/sh
if [ "${1:-}" = -s ]; then printf '%s\n' Darwin; else exec /usr/bin/uname "$@"; fi
SH

# These wrappers observe real relay Perl transactions; resume discovery is inert
# because Claude's discovery otherwise includes an unrelated process census.
put("$bin/perl",<<'PERL',0700);
#!/usr/bin/perl
use strict;
use warnings;
for my $value (values %ENV,@ARGV) {
    if (defined($value) && index($value,'RELAY_PRIVATE_REASON_CANARY')>=0) {
        open my $h,'>>',$ENV{RELAY_FORBIDDEN_LOG} or die;
        print {$h} "legacy relay text escaped to Perl argv/environment\n";
        exit 98;
    }
}
if (@ARGV && $ARGV[0] =~ m{/lib/resume\.pl\z}) {
    print 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa' if ($ENV{RELAY_HAVE_SESSION}//0) && $ARGV[1] eq 'codex';
    exit 0;
}
my $probe=q{
BEGIN {
    require IO::Handle;
    require Fcntl;
    require POSIX;
    my $real_sync=\&IO::Handle::sync;
    no warnings "redefine";
    *IO::Handle::sync=sub {
        my @s=CORE::stat($_[0]); my $dir=Fcntl::S_ISDIR($s[2]);
        if ($ENV{RELAY_IO_LOG}) {
            open my $log,">>",$ENV{RELAY_IO_LOG} or die;
            print {$log} ($dir?"dir-sync:$s[0]:$s[1]\n":"file-sync\n"); close $log or die;
        }
        return 0 if ($ENV{RELAY_SYNC_FAIL}//"") eq ($dir?"dir":"file");
        return $real_sync->(@_);
    };
    *CORE::GLOBAL::rename=sub ($$) {
        my ($from,$to)=@_;
        if ($from =~ /\Afailover\.[0-9a-f]{32}\z/ && $to eq "failover") {
            my $child=fork(); die unless defined $child;
            if (!$child) {
                sysopen my $check,$from,Fcntl::O_RDONLY()|Fcntl::O_NOFOLLOW() or POSIX::_exit(91);
                POSIX::_exit(CORE::flock($check,Fcntl::LOCK_EX()|Fcntl::LOCK_NB())?92:0);
            }
            waitpid($child,0); my $locked=$?==0;
            if ($ENV{RELAY_IO_LOG}) {
                open my $log,">>",$ENV{RELAY_IO_LOG} or die;
                print {$log} "temp-lock-held=".($locked?1:0)."\nrename\n"; close $log or die;
            }
            if ($ENV{RELAY_CRASH_BEFORE_RENAME}) {utime time-3600,time-3600,$from or die; POSIX::_exit(88)}
        }
        return CORE::rename($from,$to);
    };
}
};
if (@ARGV>=2 && $ARGV[0] eq '-e') {$ARGV[1]=$probe.$ARGV[1]}
exec '/usr/bin/perl',@ARGV or die;
PERL

# Keep the actual start script, prompt builder, URL encoder, clipboard path and
# relay decisions. Replace provider/quota/registration boundaries with local stubs.
my $hooks="$work/hooks.sh";
put($hooks,<<'SH');
relay_stubs() {
  ai_detect_env() { AI_MODE=DUO; AI_LEAD="$RELAY_MASTER"; AI_ENV=fixture; AI_PROFILE=equilibre; AI_SESSION_ONLY=""; }
  ai_env_for() { AI_ENV=fixture; AI_LEAD="$2"; }
  ai_resolve() { R_FAMILY="${AI_LEAD:-$RELAY_MASTER}"; R_MODEL=fixture-model; R_EFFORT=high; }
  ai_has_claude() { return 0; }
  ai_has_codex() { return 0; }
  ai_codex_bin() { printf '%s\n' "$RELAY_BIN/codex"; }
  ai_advisor_for() { :; }
  ai_ts_epoch() { printf '%s\n' 1790812800; }
  ai_quota() { [[ "$1" != "${RELAY_SATURATED:-}" ]] || printf '%s\n' '300 97 1999999999'; }
  ai_quota_saturated() { [[ "$1" == "${RELAY_SATURATED:-}" ]]; }
  ai_quota_state() { printf '%s\n' '5 h 97 %'; }
  ai_quota_max() { printf '%s\n' 97; }
  ai_switch_threshold() { printf '%s\n' 95; }
  loomy_on_plan() { return 0; }
  loomy_config_get() { case "$1" in lead_failover) printf '%s\n' auto ;; quota_room) printf '%s\n' 80 ;; start_watch) printf '%s\n' no ;; esac; }
  loomy_project_register() { :; }
  ai_journal_write() { printf '%s\n' "$2" >>"$PROJECT/journal.jsonl"; }
  loomy_cli_check() { return 0; }
  loomy_cli_meta() { printf '%s\n' '2.1.300'; }
  loomy_cli_run() { local tool="$1"; shift 3; [[ "$1" != -- ]] || shift; "$RELAY_BIN/$tool" "$@"; }
  loomy_cli_app() { shift; "$@"; }
  lf_master_ready() { [[ "${RELAY_MASTER_READY:-0}" == 1 ]]; }
  lf_has_room() { [[ "$1" != "${RELAY_SATURATED:-}" ]]; }
  _ui_term_size() { UI_ROWS=30; UI_COLS=100; UI_W=78; }
  ui_is_interactive() { [[ "${RELAY_INTERACTIVE:-0}" == 1 ]]; }
  ui_kv() { printf '%s\000' "${PROMPT:-}" >>"$RELAY_PROMPT_LOG"; printf '%s\n' "$*" >&2; }
}
source() { builtin source "$@"; relay_stubs; }
relay_stubs
SH

my %base=(
    PATH=>"$bin:/usr/bin:/bin:/usr/sbin:/sbin",HOME=>"$work/home",XDG_CONFIG_HOME=>"$work/config",
    XDG_STATE_HOME=>"$work/state",XDG_CACHE_HOME=>"$work/cache",TMPDIR=>"$work/tmp",CODEX_HOME=>"$work/codex",
    CLAUDE_CONFIG_DIR=>"$work/claude",LC_ALL=>'C',LOOMY_HOME=>$repo,LOOMY_LANG=>'en',LOOMY_UI_LANG=>'en',
    LOOMY_NO_AUTOUPDATE=>1,LOOMY_CATALOG_CHECK=>0,LOOMY_TEST_GUARD=>1,LOOMY_TEST_STUBS=>$bin,
    LOOMY_NO_CLEAR=>1,LOOMY_START_WATCH=>0,LOOMY_CHAIN_DELAY=>0,NO_COLOR=>1,TERM=>'dumb',
    RELAY_BIN=>$bin,RELAY_FORBIDDEN_LOG=>"$work/forbidden.log",RELAY_MASTER=>'claude',BASH_ENV=>$hooks,
    # The display-only value must lose inherited export status before it reads legacy prose.
    LF_DISPLAY_REASON=>'seed'
);
make_path(@base{qw(HOME XDG_CONFIG_HOME XDG_STATE_HOME XDG_CACHE_HOME TMPDIR CODEX_HOME CLAUDE_CONFIG_DIR)},{mode=>0700});
my $runs=0;
sub command {
    my ($root,$extra,@argv)=@_; my $n=++$runs;
    my $out="$work/run-$n.out"; my $err="$work/run-$n.err";
    my $pid=fork(); die unless defined $pid;
    if (!$pid) {
        %ENV=(%base,PROJECT=>$root,REPO=>$repo,RELAY_IO_LOG=>"$root/io.log",RELAY_ARGV_LOG=>"$root/argv.log",
            RELAY_CLIP_LOG=>"$root/clip.log",RELAY_PROMPT_LOG=>"$root/prompt.log",%$extra);
        open STDOUT,'>',$out or POSIX::_exit(125); open STDERR,'>',$err or POSIX::_exit(125);
        open STDIN,'<','/dev/null' or POSIX::_exit(125); exec @argv or POSIX::_exit(126);
    }
    waitpid($pid,0); return ($?,bytes($out),bytes($err));
}
my $setup='set -euo pipefail; source "$REPO/scripts/lib/i18n.sh"; source "$REPO/scripts/lib/usage.sh"; source "$REPO/scripts/lib/failover.sh"; ';
sub shell {my ($root,$body,%env)=@_; command($root,\%env,'/bin/bash','-c',$setup.$body)}
my $write='_lf_state_reset; _LF_MASTER=claude; _LF_ACTING=codex; _LF_SINCE=2026-10-01T00:00:00Z; _LF_REASON_CODE=quota; _LF_QUOTA_WINDOW=5h; _LF_USED_PERCENT=92; _LF_RESUME_AT=1999999999; _lf_state_write "$PROJECT"';

for my $lang (qw(en fr)) {
    my $root=project("legacy-$lang"); put("$root/.loomy/failover",legacy('claude',0),0664);
    my @before=stat("$root/.loomy/failover");
    my ($rc,$out,$err)=shell($root,'lf_active "$PROJECT"; lf_get "$PROJECT" reason; lf_get "$PROJECT" reason_typed; lf_context_lines "$PROJECT" codex',LOOMY_LANG=>$lang,LOOMY_UI_LANG=>$lang);
    is($rc,0,"$lang mode 0664 legacy relay stays active") or diag $err;
    like($out,qr/\A\Q$canary\E\n/,"$lang legacy reason remains available for local display");
    my $unknown=$lang eq 'fr'?'inconnu':'unknown';
    like($out,qr/\n\Q$unknown\E\n/,"$lang typed formatter represents unrecognized legacy prose as unknown");
    is(scalar(()=$out=~/\Q$canary\E/g),1,"$lang session-start context does not copy legacy prose");
    is(bytes("$root/.loomy/failover"),legacy('claude',0),"$lang reads leave legacy state bytes unchanged");
    is_deeply([ (stat("$root/.loomy/failover"))[1,2,7,9] ],[@before[1,2,7,9]],"$lang reads preserve inode, mode, size and mtime");
    put("$root/.loomy/failover",legacy('claude',0),0666);
    ($rc,$out,$err)=shell($root,'if lf_active "$PROJECT"; then exit 99; fi; lf_get "$PROJECT" reason');
    is($rc,0,"$lang world-writable legacy relay is refused"); is($out,'',"$lang unsafe state supplies no reason");
    put("$root/.loomy/failover",legacy('claude',0,'5 h 92 %'),0664);
    ($rc,$out,$err)=shell($root,'lf_get "$PROJECT" reason_typed',LOOMY_LANG=>$lang,LOOMY_UI_LANG=>$lang);
    is($rc,0,"$lang recognized legacy quota has a typed reason");
    like($out,qr/5\s*h.*92\s*%/,"$lang typed reason preserves recognized quota clarity");
}

for my $case ([dry=>'--dry','',0],[dry_selected=>'--dry','codex',0],[continue=>'','',0],
    [selected=>'','codex',0],[manual_dry=>'--dry','',1],[manual_continue=>'','',1]) {
    my ($name,$dry,$requested,$manual)=@$case; my $root=project("decision-$name");
    put("$root/.loomy/failover",legacy('claude',$manual),0664);
    my ($rc,$out,$err)=shell($root,'lf_decide "$PROJECT" claude "'.$dry.'" "'.$requested.'"; printf "%s\n%s\n" "$LF_REASON" "$LF_DISPLAY_REASON"');
    is($rc,0,"$name decision succeeds without quota/provider reads") or diag $err;
    like($out,qr/\Acodex continue\nunknown\n\Q$canary\E\n\z/,"$name separates typed provider reason and local legacy display");
    is(bytes("$root/.loomy/failover"),legacy('claude',$manual),"$name preserves historical state") if $dry || !$requested;
    if (!$dry && $requested) {
        unlike(bytes("$root/.loomy/failover"),qr/\Q$canary\E|\breason=/,"$name explicit mutation retains no historical prose");
        like(bytes("$root/.loomy/failover"),qr/^reason_code=unknown$/m,"$name explicit mutation keeps the typed unknown reason");
    }
}

# Record actual PROMPT, provider argv, clipboard input and application URLs in
# both relay directions, automatic/manual continuations and explicit selection.
for my $master (qw(claude codex)) {
    my $acting=$master eq 'claude'?'codex':'claude';
    for my $manual (0,1) {
        for my $mode (qw(print new resume app-only)) {
            my $root=project("start-$master-$manual-$mode"); put("$root/.loomy/failover",legacy($master,$manual),0664);
            if ($mode eq 'resume' && $acting eq 'claude') {
                (my $slug=$root)=~s/[^A-Za-z0-9]/-/g;
                make_path("$base{HOME}/.claude/projects/$slug",{mode=>0700});
                put("$base{HOME}/.claude/projects/$slug/aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa.jsonl","{}\n");
            }
            my @selected=$manual?('--lead',$acting):();
            my ($rc,$out,$err)=command($root,{RELAY_MASTER=>$master,RELAY_INTERACTIVE=>$mode eq 'print'?1:0,
                RELAY_HAVE_SESSION=>$mode eq 'resume'?1:0},'/bin/bash',"$repo/scripts/loomy-start.sh",'--root',$root,"--$mode",'--no-watch',@selected);
            my $label="$master to $acting manual=$manual --$mode";
            is($rc,0,"$label runs against local recording stubs") or diag $out.$err;
            my $prompt=bytes("$root/prompt.log"); ok(length($prompt)>0,"$label observes the actual PROMPT");
            unlike($prompt,qr/\Q$canary\E/,"$label PROMPT contains no legacy reason");
            my $sink=$mode eq 'print'?bytes("$root/clip.log"):bytes("$root/argv.log");
            ok(length($sink)>0,"$label reaches its recording destination");
            unlike($sink,qr/\Q$canary\E/,"$label argv, clipboard or URL contains no legacy reason");
            if ($mode eq 'resume') {like($sink,$acting eq 'claude'?qr/--continue/:qr/resume\0--last/,"$label takes the existing-session resume path")}
            if ($mode eq 'app-only') {like($sink,qr/\Q$acting\E:\/\//,"$label builds the actual application deep link")}
            is(bytes("$root/.loomy/failover"),legacy($master,$manual),"$label dry print preserves legacy state") if $mode eq 'print';
        }
    }
}

for my $kind (qw(handover return)) {
    my $root=project("transition-$kind");
    put("$root/.loomy/failover",legacy('claude',0),0664) if $kind eq 'return';
    my ($rc,$out,$err)=command($root,{RELAY_INTERACTIVE=>1,RELAY_SATURATED=>$kind eq 'handover'?'claude':'',
        RELAY_MASTER_READY=>$kind eq 'return'?1:0},'/bin/bash',"$repo/scripts/loomy-start.sh",'--root',$root,'--print','--no-watch');
    is($rc,0,"dry $kind transition builds its actual launch prompt") or diag $out.$err;
    my $prompt=bytes("$root/prompt.log");
    like($prompt,$kind eq 'handover'?qr/quota 5 h 97 %/:qr/lead agent again/,"$kind prompt retains the finite relay explanation");
    unlike($prompt.bytes("$root/clip.log"),qr/\Q$canary\E/,"$kind prompt and clipboard contain no historical prose");
    if ($kind eq 'return') {is(bytes("$root/.loomy/failover"),legacy('claude',0),'dry return does not rewrite historical state')}
    else {ok(!-e "$root/.loomy/failover",'dry handover does not create state')}
}

my $durable=project('durable');
for my $kind (qw(create replace)) {
    put("$durable/io.log",'');
    my ($rc,$out,$err)=shell($durable,$write); is($rc,0,"state $kind succeeds with pinned parent fsync") or diag $err;
    my @d=stat("$durable/.loomy");
    like(bytes("$durable/io.log"),qr/\Afile-sync\ntemp-lock-held=1\nrename\ndir-sync:$d[0]:$d[1]\n\z/,"$kind syncs the written file, retains its lock through rename and syncs its pinned parent");
    is(bytes("$durable/.loomy/failover"),$typed,"$kind preserves the exact closed typed schema");
}
my ($rc,$out,$err)=shell($durable,$write,RELAY_SYNC_FAIL=>'file');
isnt($rc,0,'file fsync failure is returned by state writer');
is(bytes("$durable/.loomy/failover"),$typed,'file fsync failure preserves existing relay bytes');
is(scalar(glob "$durable/.loomy/failover.*"),undef,'file fsync failure removes only its created sibling');
($rc,$out,$err)=shell($durable,$write,RELAY_SYNC_FAIL=>'dir');
isnt($rc,0,'parent fsync failure is returned rather than acknowledged as durable');
is(bytes("$durable/.loomy/failover"),$typed,'parent fsync failure leaves only typed committed bytes');

my $cleanup=project('cleanup');
($rc,$out,$err)=shell($cleanup,$write,RELAY_CRASH_BEFORE_RENAME=>1);
isnt($rc,0,'controlled crash leaves an actual relay writer sibling');
my @crashed=glob "$cleanup/.loomy/failover.*";
is(scalar(@crashed),1,'crash leaves exactly one owned random sibling');
like($crashed[0]//'',qr{/failover\.[0-9a-f]{32}\z},'writer retains the inventoried random temp basename');
is(bytes($crashed[0]),$typed,'actual crash sibling contains only typed state');
my %preserved;
my $index=0;
for my $kind (qw(foreign legacy fresh public hardlink symlink fifo live malformed-name)) {
    my $path="$cleanup/.loomy/failover.".sprintf('%032x',++$index);
    $path.='.foreign' if $kind eq 'malformed-name';
    if ($kind eq 'symlink') {my $outside="$cleanup/outside"; put($outside,$typed); symlink $outside,$path or die}
    elsif ($kind eq 'fifo') {POSIX::mkfifo($path,0600) or die}
    elsif ($kind eq 'hardlink') {my $outside="$cleanup/hardlink-outside"; put($outside,$typed); link $outside,$path or die}
    else {put($path,$kind eq 'foreign'?'FOREIGN_TEMP_CANARY':$kind eq 'legacy'?legacy('claude',0):$typed,$kind eq 'public'?0644:0600)}
    utime(time-3600,time-3600,$path) or die unless $kind eq 'fresh' || $kind eq 'symlink';
    $preserved{$kind}=$path;
}
sysopen my $live,$preserved{live},O_RDWR|O_NOFOLLOW or die; flock($live,LOCK_EX|LOCK_NB) or die;
($rc,$out,$err)=shell($cleanup,$write);
is($rc,0,'new write reaps verified idle stale siblings and leaves unsafe candidates alone') or diag $err;
ok(!-e $crashed[0],'verified owned stale crash sibling is reaped');
for my $kind (sort keys %preserved) {ok(-e $preserved{$kind} || -l $preserved{$kind},"$kind sibling is preserved")}
is(bytes($preserved{foreign}),'FOREIGN_TEMP_CANARY','foreign temp bytes are untouched');
is(bytes("$cleanup/outside"),$typed,'symlink target remains untouched');
is(bytes("$cleanup/hardlink-outside"),$typed,'hardlink target remains untouched');
close $live or die;
is(bytes("$work/forbidden.log"),'','fixture invokes no real provider, network, process census, Git or quota discovery');
diag('Hermetic relay records only; no real provider, app, clipboard or process census was used.');
done_testing;
