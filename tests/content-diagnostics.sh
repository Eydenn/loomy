#!/usr/bin/env bash
# Structural diagnostic receipts and stdin URL encoding; no provider or network.
set -euo pipefail
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
if [[ "${1:-}" != --isolated ]]; then
  exec env -i PATH=/usr/bin:/bin:/usr/sbin:/sbin LC_ALL=C \
    /bin/bash "$REPO/tests/content-diagnostics.sh" --isolated
fi
# Like content-r2-contracts.sh, own a private root and wait for known children.
# The existing resume-app suite retains its separate guard.sh process-census gate.
umask 077
WORK="$(mktemp -d /tmp/loomy-content-diagnostics.XXXXXX)"
WORK="$(cd "$WORK" && pwd -P)"
trap 'rm -rf "$WORK"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP
export HOME="$WORK/home" XDG_CONFIG_HOME="$WORK/config" XDG_STATE_HOME="$WORK/state"
export XDG_CACHE_HOME="$WORK/cache" TMPDIR="$WORK/tmp" CODEX_HOME="$WORK/codex"
export CLAUDE_CONFIG_DIR="$WORK/claude" LOOMY_HOME="$REPO"
export LOOMY_LANG=en LOOMY_UI_LANG=en NO_COLOR=1 LOOMY_NO_AUTOUPDATE=1 LOOMY_CATALOG_CHECK=0
export LOOMY_TEST_GUARD=1 LOOMY_TEST_STUBS="$WORK/stubs" LOOMY_TEST_GUARD_LOG="$WORK/forbidden"
export AI_SESSION_REPROBED=1 LOOMY_NO_SWITCH=1 LOOMY_START_WATCH=0
export PATH="$WORK/stubs:/usr/bin:/bin:/usr/sbin:/sbin"
mkdir -p "$HOME" "$XDG_CONFIG_HOME" "$XDG_STATE_HOME" "$XDG_CACHE_HOME" "$TMPDIR" "$CODEX_HOME" "$CLAUDE_CONFIG_DIR" "$WORK/stubs"

perl - "$REPO" "$WORK" <<'PERL'
use strict;
use warnings;
use Test::More;
use JSON::PP qw(decode_json);
use File::Path qw(make_path);
use File::Find qw(find);
use Fcntl qw(:mode);
use Digest::SHA qw(sha256_hex);
use POSIX ();
my ($repo,$work)=@ARGV;
my @children;
$SIG{TERM}=sub {exit 143}; $SIG{INT}=sub {exit 130}; $SIG{HUP}=sub {exit 129};
END {for my $pid (@children) {kill 'TERM',-$pid; kill 'TERM',$pid; waitpid($pid,0)}}
sub put {
  my ($path,$bytes,$mode)=@_;
  open my $f,'>',$path or die $!; print {$f} $bytes or die $!; close $f or die $!;
  chmod($mode//0600,$path) or die $!;
}
sub read_file {open my $f,'<',$_[0] or die $!; local $/; return <$f>//''}
sub shell {
  my ($script,@args)=@_;
  system('/bin/bash','-c',$script,'_', $repo,$work,@args);
  return ($?&127) ? 128+($?&127) : $?>>8;
}
sub record {
  my ($base,@args)=@_;
  @args=('repair','update','claude','2.1.300',0,'none',0,0) unless @args;
  return shell('source "$1/scripts/lib/diagnostics.sh"; shift 2; loomy_diagnostic_record "$@"',$base,@args);
}
my @keys=sort qw(ts component stage tool version exit_code error_code duration_s retry_count);
my %errors=map {$_=>1} qw(none launch_failed install_failed command_failed tool_unavailable);
sub rows {
  my ($path)=@_;
  my $raw=read_file($path);
  die 'receipt cap exceeded' if length($raw)>65536;
  die 'incomplete receipt' if length($raw) && $raw!~/\n\z/;
  my @r;
  for my $line (split /\n/,$raw) {
    my $r=decode_json($line);
    die 'open receipt schema' unless join(',',sort keys %$r) eq join(',',@keys);
    die 'unbounded receipt error' unless $errors{$r->{error_code}};
    die 'raw receipt value' if grep {ref($r->{$_}) || $r->{$_}=~/CANARY|--desktop|--resume|\//} @keys;
    push @r,$r;
  }
  return @r;
}
my $fresh="$work/fresh"; mkdir $fresh,0700 or die $!;
is(record("$fresh/.loomy/logs"),0,'creates a structural receipt under a synthetic project');
my $receipt="$fresh/.loomy/logs/diagnostics-v1/repair-claude.jsonl";
is(scalar(rows($receipt)),1,'one complete closed-schema row');
for my $path ("$fresh/.loomy","$fresh/.loomy/logs","$fresh/.loomy/logs/diagnostics-v1") {
  is((stat($path))[2]&07777,0700,'new diagnostic directory is 0700');
}
is((stat($receipt))[2]&07777,0600,'receipt is 0600');
my $permissive="$work/permissive"; mkdir $permissive,0700 or die $!;
is(shell('umask 022; source "$1/scripts/lib/diagnostics.sh"; loomy_diagnostic_record "$2/permissive/.loomy/logs" repair install codex unknown 0 none 0 0'),0,'receipt creation overrides a caller umask of 022');
for my $path ("$permissive/.loomy","$permissive/.loomy/logs","$permissive/.loomy/logs/diagnostics-v1") {
  is((stat($path))[2]&07777,0700,'caller umask 022 creates only private diagnostic directories');
}
is((stat("$permissive/.loomy/logs/diagnostics-v1/repair-codex.jsonl"))[2]&07777,0600,'caller umask 022 creates a private receipt');
my $alias="$work/root-alias"; symlink $fresh,$alias or die $!;
is(record("$alias/.loomy/logs"),0,'canonical project-root alias remains supported');
# Preserve the native /tmp system alias too (on macOS this resolves /private/tmp).
my $tmp_alias=$fresh; $tmp_alias=~s{\A/private/tmp/}{/tmp/};
is(record("$tmp_alias/.loomy/logs"),0,'native /tmp alias remains supported');

my $historical="$fresh/.loomy/logs/repair-claude.log";
put($historical,"HISTORICAL_COMMAND_AND_ERROR_CANARY\n",0644);
my @historical=stat($historical);
my $history=read_file($historical);
is(record("$fresh/.loomy/logs"),0,'new receipts coexist with historical logs');
is(read_file($historical),$history,'historical diagnostic bytes remain unchanged');
is_deeply([((stat($historical))[0,1,2,7,9,10])],[@historical[0,1,2,7,9,10]],'historical diagnostic inode, mode and timestamps remain unchanged');
my $before=read_file($receipt);
chmod 0775,"$fresh/.loomy" or die $!;
is(record("$fresh/.loomy/logs"),0,'existing group-writable .loomy mode remains supported');
is((stat("$fresh/.loomy"))[2]&07777,0775,'existing .loomy permissions remain unchanged');
$before=read_file($receipt);
for my $bad (
 ['repair','CANARY_STAGE','claude','2.1.300',0,'none',0,0],
 ['repair','update','CANARY_TOOL','2.1.300',0,'none',0,0],
 ['repair','update','claude','CANARY_VERSION',0,'none',0,0],
 ['repair','update','claude','2.1.300',0,'RAW_ERROR_CANARY',0,0],
 ['repair','update','claude','2.1.300',256,'none',0,0],
 ['repair','update','claude','2.1.300',0,'none',-1,0],
 ['repair','update','claude','2.1.300',0,'none',0,'x'x70000],
) {is(record("$fresh/.loomy/logs",@$bad),2,'invalid/unbounded metadata is refused')}
is(read_file($receipt),$before,'invalid metadata never modifies an existing receipt');

my $unsafe="$work/unsafe";
make_path("$unsafe/.loomy/logs",{mode=>0700});
my $ns="$unsafe/.loomy/logs/diagnostics-v1";
my $outside="$work/outside"; mkdir $outside,0700 or die $!;
symlink $outside,$ns or die $!;
is(record("$unsafe/.loomy/logs"),1,'linked receipt namespace is refused');
ok(!-e "$outside/repair-claude.jsonl",'linked namespace receives no write');
unlink $ns or die $!; mkdir $ns,0700 or die $!;
my $unsafe_file="$ns/repair-claude.jsonl";
put("$outside/target","EXTERNAL_FILE_CANARY\n");
symlink "$outside/target",$unsafe_file or die $!;
is(record("$unsafe/.loomy/logs"),1,'linked receipt file is refused');
is(read_file("$outside/target"),"EXTERNAL_FILE_CANARY\n",'linked receipt target remains unchanged');
unlink $unsafe_file or die $!;
link "$outside/target",$unsafe_file or die $!;
is(record("$unsafe/.loomy/logs"),1,'hardlinked receipt is refused');
unlink $unsafe_file or die $!;
POSIX::mkfifo($unsafe_file,0600) or die $!;
is(record("$unsafe/.loomy/logs"),1,'FIFO receipt is refused without waiting for a writer');
unlink $unsafe_file or die $!;
put($unsafe_file,"MALFORMED_RECEIPT_CANARY\n");
my $malformed=read_file($unsafe_file);
is(record("$unsafe/.loomy/logs"),1,'malformed existing receipt is refused');
is(read_file($unsafe_file),$malformed,'malformed receipt bytes are never rewritten');
put($unsafe_file,$before,0644);
is(record("$unsafe/.loomy/logs"),1,'nonprivate existing receipt is refused');
is((stat($unsafe_file))[2]&07777,0644,'existing receipt permissions are never repaired');
put($unsafe_file,'x'x65537);
is(record("$unsafe/.loomy/logs"),1,'oversize preexisting file is refused');
is(-s $unsafe_file,65537,'oversize preexisting bytes remain unchanged');

# The shared-worktree reader checks registration via trusted local git responses.
# No repository index or commit is created by this fixture.
my $owner="$work/shared-owner"; my $wt="$work/shared-worktree";
make_path("$owner/.loomy/logs",$wt,"$work/shared-common",{mode=>0700});
symlink "$owner/.loomy","$wt/.loomy" or die $!;
put("$work/stubs/git",<<'STUB',0755);
#!/bin/bash
# The hardened Loomy git spawn puts -c options and flags before -C.
while [[ "${1:-}" == -c || "${1:-}" == --no-optional-locks || "${1:-}" == --no-pager ]]; do
  if [[ "$1" == -c ]]; then shift 2; else shift; fi
done
if [[ -n "${DIAG_SHARED_OWNER:-}" && "$1" == -C ]]; then
  if [[ "$2" == "$DIAG_SHARED_OWNER" || "$2" == "$DIAG_SHARED_WORKTREE" ]]; then
    printf '%s\n%s\n' "$DIAG_SHARED_COMMON" "$2"; exit 0
  fi
  exit 1
fi
exec /usr/bin/git "$@"
STUB
{
  local $ENV{DIAG_SHARED_OWNER}=$owner;
  local $ENV{DIAG_SHARED_WORKTREE}=$wt;
  local $ENV{DIAG_SHARED_COMMON}="$work/shared-common";
  is(record("$wt/.loomy/logs"),0,'validated registered .loomy sharing remains supported');
  ok(-f "$owner/.loomy/logs/diagnostics-v1/repair-claude.jsonl",'registered receipt reaches the validated shared owner');
  ok(!-e "$owner/.loomy/project-id",'receipt validation does not initialize project identity');
  unlink "$wt/.loomy" or die $!; mkdir "$wt/.loomy",0700 or die $!;
  symlink "$owner/.loomy/logs","$wt/.loomy/logs" or die $!;
  is(record("$wt/.loomy/logs"),0,'validated registered logs-only sharing remains supported');
  my $foreign="$work/foreign"; mkdir $foreign,0700 or die $!;
  symlink "$owner/.loomy","$foreign/.loomy" or die $!;
  my $shared_before=read_file("$owner/.loomy/logs/diagnostics-v1/repair-claude.jsonl");
  is(record("$foreign/.loomy/logs"),1,'unregistered .loomy link is refused');
  is(read_file("$owner/.loomy/logs/diagnostics-v1/repair-claude.jsonl"),$shared_before,'unregistered link cannot write the shared owner');
}

is(shell('source "$1/scripts/lib/diagnostics.sh"; for ((i=0;i<500;i++)); do loomy_diagnostic_record "$2/fresh/.loomy/logs" repair update claude 2.1.300 1 command_failed 0 "$i" || exit; done'),0,'long failure runs stay within the receipt cap');
mkdir "$work/concurrent",0700 or die $!;
for my $worker (1..4) {
  my $pid=fork(); die $! unless defined $pid;
  if (!$pid) {
    @children=();
    POSIX::setpgid(0,0)==0 or die $!;
    my $rc=shell('source "$1/scripts/lib/diagnostics.sh"; base=$3; for ((i=0;i<90;i++)); do loomy_diagnostic_record "$2/fresh/.loomy/logs" repair update claude 2.1.300 1 command_failed 0 "$((base+i))" || exit; if ((i<10)); then loomy_diagnostic_record "$2/concurrent/.loomy/logs" repair update claude 2.1.300 1 command_failed 0 "$((base+i))" || exit; fi; bytes=$(wc -c <"$2/fresh/.loomy/logs/diagnostics-v1/repair-claude.jsonl"); ((bytes<=65536)) || exit 1; done',$worker*10000);
    POSIX::_exit($rc);
  }
  push @children,$pid;
}
for my $pid (@children) {waitpid($pid,0)==$pid or die $!; is($?,0,'concurrent writer preserves the cap after every update')}
@children=();
my @uncapped=rows("$work/concurrent/.loomy/logs/diagnostics-v1/repair-claude.jsonl");
is(scalar(@uncapped),40,'concurrent first creation and append lose no receipt below the cap');
is_deeply([sort {$a<=>$b} map {$_->{retry_count}} @uncapped],[map {my $base=$_*10000; map {$base+$_} 0..9} 1..4],'concurrent receipts preserve every distinct retry below the cap');
is(record("$fresh/.loomy/logs",'repair','update','claude','2.1.300',0,'none',0,999999),0,'final receipt after concurrent failures succeeds');
my @capped=rows($receipt);
cmp_ok(-s $receipt,'<=',65536,'long and concurrent receipt file is at most 65,536 bytes');
cmp_ok(scalar(@capped),'>',100,'bounded receipt keeps useful recent history');
cmp_ok(scalar(@capped),'<',864,'oldest complete rows are retired at the cap');
is($capped[-1]{retry_count},999999,'newest complete receipt survives cap trimming');
is((stat($receipt))[2]&07777,0600,'cap rewrites preserve private mode');

# Repair runs the original shell command and checks the installed tool afterward.
local $ENV{DIAG_EFFECT}="$work/authorized-effect";
my $repair_code=<<'SH';
source "$1/scripts/lib/repair.sh"
ui_info() { :; }; ui_warn() { printf 'unexpected receipt warning\n' >&2; }; t() { printf "$@"; }
ai_tool_state() { printf '%s\n' "$DIAG_STATE"; }
DIAG_STATE='old 2.1.100 /REPAIR_PATH_CANARY'
_rp_run claude update REPAIR_LABEL_CANARY 'printf executed >"$DIAG_EFFECT"; /usr/bin/perl -e '\''print "REPAIR_COMMAND_CANARY" x 10000; print STDERR "REPAIR_STDERR_CANARY" x 10000'\''; exit 27'
[[ $? == 1 && -f "$DIAG_EFFECT" ]] || exit 1
DIAG_STATE='ok 2.1.400 /REPAIR_PATH_CANARY'
_rp_run claude reinstall REPAIR_LABEL_CANARY 'printf REPAIR_COMMAND_CANARY; exit 0' || exit 1
DIAG_STATE='ok RAW_VERSION_CANARY /REPAIR_PATH_CANARY'
_rp_run claude install REPAIR_LABEL_CANARY 'exit 0' || exit 1
SH
is(shell($repair_code),0,'repair preserves command authority and readiness-based results');
my @repair=rows("$work/config/loomy/logs/diagnostics-v1/repair-claude.jsonl");
is($repair[0]{exit_code},27,'repair keeps the exact failed-command exit code');
is($repair[0]{error_code},'command_failed','repair failure uses a finite error code');
is($repair[1]{version},'2.1.400','repair records the validated resulting version');
is_deeply([map {$_->{retry_count}} @repair],[0,1,2],'repair retries remain countable without labels or commands');
is($repair[2]{version},'unknown','repair never stores arbitrary version output');
ok(!-e "$work/config/loomy/logs/repair-claude.log",'repair creates no legacy raw log');
my $repair_namespace="$work/config/loomy/logs/diagnostics-v1";
my $repair_before=read_file("$repair_namespace/repair-claude.jsonl");
chmod 0755,$repair_namespace or die $!;
{
  local $ENV{DIAG_WARNINGS}="$work/repair-warnings";
  is(shell(<<'SH'),0,'repair preserves failed and successful readiness results when its receipt is refused');
source "$1/scripts/lib/repair.sh"
ui_info() { :; }; ui_warn() { printf '%s\n' "$*" >>"$DIAG_WARNINGS"; }; t() { printf "$@"; }
ai_tool_state() { printf '%s\n' "$DIAG_STATE"; }
DIAG_STATE='old 2.1.100 /REPAIR_PATH_CANARY'
_rp_run claude update REPAIR_LABEL_CANARY 'exit 27'
[[ $? == 1 ]] || exit 1
DIAG_STATE='ok 2.1.400 /REPAIR_PATH_CANARY'
_rp_run claude reinstall REPAIR_LABEL_CANARY 'exit 0'
SH
  is(read_file($ENV{DIAG_WARNINGS}),"Diagnostic receipt could not be saved.\n"x2,'each refused repair receipt produces a visible finite warning');
}
is(read_file("$repair_namespace/repair-claude.jsonl"),$repair_before,'failed repair receipt leaves previous receipt bytes unchanged');
is((stat($repair_namespace))[2]&07777,0755,'repair never chmods an unsafe receipt namespace');

# Trusted local desktop and installer doubles; forbidden entrypoints fail closed.
for my $name (qw(pgrep tmux curl wget gh osascript)) {
  put("$work/stubs/$name",'#!/bin/bash'."\n".'printf "%s\\n" "${0##*/}" >>"$LOOMY_TEST_GUARD_LOG"; exit 98'."\n",0755);
}
put("$work/stubs/uname","#!/bin/bash\nprintf '%s\\n' Darwin\n",0755);
put("$work/stubs/ps","#!/bin/bash\nexit 0\n",0755);
put("$work/stubs/lsof","#!/bin/bash\nexit 0\n",0755);
put("$work/stubs/claude",<<'STUB',0755);
#!/bin/bash
case "$1" in
  --version) printf '2.1.300 (Claude Code)\n'; exit 0 ;;
  --desktop)
    { printf 'claude'; printf '\t%s' "$@"; printf '\n'; } >>"$DIAG_CALLS"
    /usr/bin/perl -e 'print "DESKTOP_STDOUT_CANARY" x 10000; print STDERR "DESKTOP_STDERR_CANARY" x 10000'
    exit "${STUB_DESKTOP_FAIL:-0}" ;;
esac
printf 'unexpected claude call\n' >>"$LOOMY_TEST_GUARD_LOG"; exit 98
STUB
put("$work/stubs/codex",<<'STUB',0755);
#!/bin/bash
[[ "$1" != --version ]] || { printf '0.160.0\n'; exit 0; }
printf 'unexpected codex call\n' >>"$LOOMY_TEST_GUARD_LOG"; exit 98
STUB
put("$work/stubs/open",<<'STUB',0755);
#!/bin/bash
{ printf 'open'; printf '\t%s' "$@"; printf '\n'; } >>"$DIAG_CALLS"
STUB
put("$work/stubs/npx",<<'STUB',0755);
#!/bin/bash
{ printf 'npx'; printf '\t%s' "$@"; printf '\n'; } >>"$DIAG_CALLS"
/usr/bin/perl -e 'print "INSTALL_STDOUT_CANARY" x 10000; print STDERR "INSTALL_STDERR_CANARY" x 10000'
if [[ "${STUB_INSTALL_EXIT:-0}" == 0 ]]; then
  mkdir -p .agents/skills/security-audit
  printf '# Public synthetic skill\n' >.agents/skills/security-audit/SKILL.md
fi
exit "${STUB_INSTALL_EXIT:-0}"
STUB
local $ENV{DIAG_CALLS}="$work/calls";
my $desktop="$work/desktop";
is(system('/usr/bin/perl',"$repo/tests/fixtures/resume-app.pl",$desktop,$ENV{HOME}),0,'desktop fixture uses only synthetic histories');
my $desktop_setup=<<'SH';
source "$1/scripts/lib/models.sh"
source "$1/scripts/lib/ui.sh"
source "$1/scripts/loomy-start.sh" --open-library
SCRIPT_DIR="$1/scripts"; ROOT="$2/desktop"; TOOL=claude; MODEL=claude-opus-5-5; EFFORT=high; WATCH=0; PROMPT=DESKTOP_PROMPT_CANARY; tool_label='Claude Code'
SH
my $desktop_code=$desktop_setup."\nopen_in_app\n";
is(shell($desktop_code),0,'desktop resume succeeds with a trusted stub and long output');
like(read_file($ENV{DIAG_CALLS}),qr/claude\t--desktop\t--resume\t88888888-8888-8888-8888-888888888888/,'desktop keeps the exact resume launch protocol');
my $desktop_file="$desktop/.loomy/logs/diagnostics-v1/desktop-resume.jsonl";
my @desktop=rows($desktop_file);
is($desktop[-1]{exit_code},0,'desktop success receipt preserves the launch result');
is((stat("$desktop/.loomy/logs/desktop-resume.historical"))[2]&07777,0644,'desktop resume success never chmods a historical diagnostic');
{
  local $ENV{STUB_DESKTOP_FAIL}=23;
  is(shell($desktop_code),0,'desktop launch failure keeps the existing URL fallback');
}
@desktop=rows($desktop_file);
is($desktop[-1]{exit_code},23,'desktop failure receipt keeps the exact launch status');
is($desktop[-1]{error_code},'launch_failed','desktop failure has a finite code');
like(read_file($ENV{DIAG_CALLS}),qr/open\tclaude:\/\/code\/new\?folder=/,'desktop failure still opens the app link');
is(read_file("$desktop/.loomy/logs/desktop-resume.historical"),"HISTORICAL_DIAGNOSTIC_CANARY\n",'desktop historical diagnostic is untouched');
# The fallback records app_open through the journal writer, whose preparation makes every existing log private (0.17 privacy rule);
# preserving historical modes there belongs to the shared-journal ticket (R2-T1), not to the receipt writer under test.
is((stat("$desktop/.loomy/logs/desktop-resume.historical"))[2]&07777,0600,'desktop URL fallback: journal preparation (not the receipt writer) makes a historical file private');
put("$desktop/.loomy/brief.md","---\nname: Synthetic desktop\nai_mode: SOLO\nai_lead: claude\nbudget: equilibre\n---\n");
put("$desktop/.loomy/state","phase=done\n");
is(shell('bash "$1/scripts/loomy-start.sh" --root "$2/desktop" --app --no-watch >"$2/desktop-cli-output" 2>&1'),0,'full desktop CLI entrypoint succeeds using only trusted stubs');
@desktop=rows($desktop_file);
is($desktop[-1]{exit_code},0,'full desktop CLI entrypoint records structural success');
my $desktop_before=read_file($desktop_file);
chmod 0755,"$desktop/.loomy/logs/diagnostics-v1" or die $!;
for my $status (0,23) {
  local $ENV{STUB_DESKTOP_FAIL}=$status;
  is(shell($desktop_setup.<<'SH'),0,"desktop launch result $status preserves existing success or URL fallback when its receipt is refused");
open_in_app >"$2/desktop-receipt-warning" 2>&1
SH
  like(read_file("$work/desktop-receipt-warning"),qr/Diagnostic receipt could not be saved\./,'refused desktop receipt produces a visible finite warning');
  is(read_file($desktop_file),$desktop_before,'failed desktop receipt leaves previous receipt bytes unchanged');
}

for my $status (0,31) {
  my $audit="$work/audit-$status"; mkdir $audit,0700 or die $!;
  if ($status) {
    make_path("$audit/.loomy/logs",{mode=>0755});
    chmod 0755,"$audit/.loomy","$audit/.loomy/logs" or die $!;
    put("$audit/.loomy/logs/skill-install.log","HISTORICAL_INSTALLER_CANARY\n",0644);
  }
  is(system('/usr/bin/git','init','-q',$audit),0,'audit uses a disposable Git repository without commits or index writes');
  local $ENV{STUB_INSTALL_EXIT}=$status;
  is(shell('umask 022; bash "$1/scripts/loomy-audit.sh" --root "$3" --yes --print --tool codex >"$2/audit-output" 2>&1',$audit),0,'audit installer result preserves report/plan preparation');
  my @install=rows("$audit/.loomy/logs/diagnostics-v1/skill-install.jsonl");
  is($install[-1]{exit_code},$status,'installer receipt keeps the exact exit code');
  is($install[-1]{error_code},$status ? 'install_failed' : 'none','installer success/failure uses a finite code');
  if ($status) {
    is(read_file("$audit/.loomy/logs/skill-install.log"),"HISTORICAL_INSTALLER_CANARY\n",'audit preserves historical installer output');
    is((stat("$audit/.loomy/logs/skill-install.log"))[2]&07777,0600,'audit: journal preparation (not the receipt writer) makes a historical installer log private');
    is((stat("$audit/.loomy/logs"))[2]&07777,0700,'audit: journal preparation (not the receipt writer) makes an existing logs directory private');
  } else {
    ok(!-e "$audit/.loomy/logs/skill-install.log",'audit creates no raw installer log');
    is((stat("$audit/.loomy"))[2]&07777,0755,'audit creates .loomy as 0755 under umask 022 (R1 rule), its logs 0700');
    is((stat("$audit/.loomy/logs"))[2]&07777,0700,'audit creates its logs directory as 0700 under umask 022');
  }
}
like(read_file($ENV{DIAG_CALLS}),qr/npx\t-y\tskills\tadd\thttps:\/\/github\.com\/cloudflare\/security-audit-skill\t--skill\tsecurity-audit\t-y/,'audit retains the authorized installer command');
for my $status (0,31) {
  my $audit="$work/audit-receipt-failure-$status";
  my $namespace="$audit/.loomy/logs/diagnostics-v1";
  make_path($namespace,{mode=>0700});
  chmod 0755,$namespace or die $!;
  my $previous=read_file("$work/audit-0/.loomy/logs/diagnostics-v1/skill-install.jsonl");
  put("$namespace/skill-install.jsonl",$previous);
  is(system('/usr/bin/git','init','-q',$audit),0,'receipt-failure audit uses a disposable Git repository');
  local $ENV{STUB_INSTALL_EXIT}=$status;
  is(shell('bash "$1/scripts/loomy-audit.sh" --root "$3" --yes --print --tool codex >"$2/audit-receipt-warning" 2>&1',$audit),0,"installer result $status preserves report/plan preparation when its receipt is refused");
  like(read_file("$work/audit-receipt-warning"),qr/Diagnostic receipt could not be saved\./,'refused installer receipt produces a visible finite warning');
  is(read_file("$namespace/skill-install.jsonl"),$previous,'failed installer receipt leaves previous receipt bytes unchanged');
}

my $encoded="$work/encoded";
is(shell('source "$1/scripts/loomy-start.sh" --open-library; printf "A B\\n?&/日本語" | url_encode >"$2/encoded"'),0,'URL encoder accepts stdin bytes');
is(read_file($encoded),'A%20B%0A%3F%26%2F%E6%97%A5%E6%9C%AC%E8%AA%9E','URL encoding preserves spaces, LF, reserved bytes and UTF-8');
for my $size (65535,65536,65537,110592) {
  is(shell(q{source "$1/scripts/loomy-start.sh" --open-library; /usr/bin/perl -e 'print "A" x ($ARGV[0]-2), " \n"' "$3" | url_encode >"$2/encoded"},$size),0,"URL encoder accepts $size bytes through a pipe");
  is(read_file($encoded),('A'x($size-2)).'%20%0A',"URL encoder preserves complete output across the 64 KiB chunk at $size bytes");
}
my $start=read_file("$repo/scripts/loomy-start.sh");
like($start,qr/printf '%s' "\$PROMPT" \| url_encode/,'desktop prompt reaches the encoder through a pipe');
unlike($start,qr/url_encode "\$PROMPT"/,'desktop prompt is absent from encoder argv');
for my $failed_input (qw(prompt root)) {
  local $ENV{DIAG_ENCODER_FAIL}=$failed_input;
  my $calls_before=read_file($ENV{DIAG_CALLS});
  is(shell($desktop_setup.<<'SH'),1,"desktop refuses partial $failed_input encoding when the encoder fails");
url_encode() {
  local input
  input="$(cat)"
  if [[ "$DIAG_ENCODER_FAIL" == prompt && "$input" == "$PROMPT" ]] ||
     [[ "$DIAG_ENCODER_FAIL" == root && "$input" == "$ROOT" ]]; then
    printf PARTIAL_URL_CANARY
    return 74
  fi
  printf COMPLETE_URL_CANARY
}
open_in_app
SH
  is(read_file($ENV{DIAG_CALLS}),$calls_before,"failed $failed_input encoding launches no app or desktop session");
}
ok(!-s $ENV{LOOMY_TEST_GUARD_LOG},'no network, provider probe, pgrep or tmux entrypoint was used');
done_testing();
PERL
