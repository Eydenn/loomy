#!/usr/bin/env perl
# Synthetic T3 UI-buffer probes. Run: perl ... WORK REPO. No providers/census.
use strict;
use warnings;
use Config;
use Cwd qw(abs_path);
use Digest::SHA qw(sha256_hex);
use Errno qw(EINTR);
use File::Copy qw(copy);
use File::Path qw(make_path);
use Fcntl qw(:mode);
use IO::Select;
use JSON::PP;
use POSIX qw(setpgid WNOHANG);
use Test::More;
use Time::HiRes qw(time sleep);

my ($work, $repo) = @ARGV;
die "usage: $0 WORK REPO\n" unless defined($work) && defined($repo)
    && -d $work && -f "$repo/scripts/lib/ui.sh";
# A PATH invocation can leave $^X as just "perl" on macOS. Freeze the real
# executable before the formatter probe prefixes PATH with its own wrapper;
# otherwise the wrapper recursively execs itself and Python execv cannot find
# the relative interpreter for the native RSS probe.
my $perl;
my @perl_candidates = $^X =~ m{/} ? ($^X)
    : map { (length($_) ? $_ : '.') . "/$^X" } split /:/, $ENV{PATH} // '';
for my $candidate (@perl_candidates) {
    next unless -f $candidate && -x $candidate;
    $perl = abs_path($candidate);
    last if defined $perl;
}
die "current Perl executable could not be resolved\n" unless defined $perl;
my $dir = "$work/ui-scratch";
make_path($dir, {mode => 0700});
my $helper = "$repo/scripts/lib/ui-stream.pl";
my $cap = 1_048_576;
my %known;
$SIG{PIPE} = 'IGNORE';
END {
    for my $pid (keys %known) {
        kill 'TERM', $pid;
        kill 'KILL', $pid;
        waitpid($pid, 0);
    }
}

sub put {
    my ($file, $text, $mode) = @_;
    open(my $f, '>', $file) or die "$file: $!";
    binmode $f;
    print {$f} $text or die "fixture write: $!";
    close($f) or die "fixture close: $!";
    chmod($mode // 0600, $file) or die "fixture mode: $!";
}
sub slurp {
    open(my $f, '<', $_[0]) or die "$_[0]: $!";
    local $/;
    return <$f> // '';
}
sub write_all {
    my ($f, $text) = @_;
    my $at = 0;
    while ($at < length $text) {
        my $n = syswrite($f, $text, length($text) - $at, $at);
        next if !defined($n) && $! == EINTR;
        return 0 unless defined($n) && $n > 0;
        $at += $n;
    }
    return 1;
}

# Only known children are signalled/waited. A separate writer avoids blocking
# the fixture on a full input pipe while the command produces output.
sub capture {
    my ($options, @command) = @_;
    pipe(my $inr, my $inw) or die $!;
    pipe(my $outr, my $outw) or die $!;
    pipe(my $errr, my $errw) or die $!;
    my $start = time;
    my $pid = fork(); die $! unless defined $pid;
    if (!$pid) {
        close $inw; close $outr; close $errr;
        open(STDIN, '<&', $inr) or POSIX::_exit(125);
        open(STDOUT, '>&', $outw) or POSIX::_exit(125);
        open(STDERR, '>&', $errw) or POSIX::_exit(125);
        close $inr; close $outw; close $errw;
        @ENV{keys %{$options->{env} // {}}} = values %{$options->{env} // {}};
        exec {$command[0]} @command or POSIX::_exit(127);
    }
    $known{$pid} = 1;
    close $inr; close $outw; close $errw;
    my $outfd = fileno $outr;
    close $outr if $options->{close_stdout};
    my $writer = fork(); die $! unless defined $writer;
    if (!$writer) {
        close $outr unless $options->{close_stdout};
        close $errr;
        close STDOUT; close STDERR;
        my $size = $options->{bytes} // length($options->{input} // '');
        my $chunk = $options->{chunk} // ($options->{input} // '');
        my $at = 0;
        while ($at < $size) {
            my $part = substr($chunk, 0, $size - $at > 65_536 ? 65_536 : $size - $at);
            last unless length($part) && write_all($inw, $part);
            $at += length $part;
            $chunk = substr($options->{input}, $at) if exists $options->{input};
        }
        close $inw;
        POSIX::_exit(0);
    }
    $known{$writer} = 1;
    close $inw;
    my $select = IO::Select->new($errr);
    $select->add($outr) unless $options->{close_stdout};
    my ($out, $err, $sent) = ('', '', 0);
    my ($reaped, $writer_reaped, $status) = (0, 0, 0);
    # EOF is not child completion. Keep the deadline and scheduled signals
    # active even when a child closes both output descriptors before exiting.
    while ($select->count || !$reaped || !$writer_reaped) {
        if (!$reaped && !$sent && $options->{signal_after}
            && time - $start >= $options->{signal_after}) {
            kill($options->{signal} // 'TERM', $pid);
            $sent = 1;
        }
        if (time - $start > ($options->{deadline} // 8)) {
            kill 'TERM', keys %known;
            sleep 0.15;
            kill 'KILL', keys %known;
            die "synthetic command exceeded deadline\n";
        }
        if (!$reaped) {
            my $done = waitpid($pid, WNOHANG);
            if ($done == $pid) { $status = $?; $reaped = 1; delete $known{$pid} }
            elsif ($done == -1 && $! != EINTR) { die "fixture wait: $!" }
        }
        if (!$writer_reaped) {
            my $done = waitpid($writer, WNOHANG);
            if ($done == $writer) { $writer_reaped = 1; delete $known{$writer} }
            elsif ($done == -1 && $! != EINTR) { die "fixture writer wait: $!" }
        }
        for my $f ($select->can_read(0.02)) {
            my $n = sysread($f, my $text, 65_536);
            next if !defined($n) && $! == EINTR;
            die "fixture read: $!" unless defined $n;
            if (!$n) { $select->remove($f); close $f; next }
            if (fileno($f) == $outfd) { $out .= $text } else { $err .= $text }
        }
        sleep 0.01 unless $select->count;
    }
    my $rc = ($status & 127) ? 128 + ($status & 127) : $status >> 8;
    return ($rc, $out, $err, time - $start);
}
sub bash {
    my ($options, $code, @args) = @_;
    return capture($options, '/bin/bash', '-c', $code, '_', $repo, @args);
}

for my $n ($cap - 1, $cap, $cap + 1) {
    my ($rc, $out, $err) = capture({bytes => $n, chunk => 'X' x 65_536},
                                  $perl, $helper, 'collect', $cap);
    is($rc, $n > $cap ? 90 : 0, "collect $n bytes: explicit boundary status");
    is(length($out), $n > $cap ? 0 : $n, "collect $n bytes: exact or no partial output");
    is($err, '', "collect $n bytes: no raw diagnostic output");
    ($rc, $out, $err) = capture({}, $perl, $helper, 'run', $cap, 0,
        $perl, '-e', 'my $left=shift; while ($left) { my $n=$left>65536 ? 65536 : $left; print "X" x $n; $left-=$n }', $n);
    my $expected = $n > $cap ? "oversize:0\n." : "ok:0\n" . ('X' x $n) . '.';
    is_deeply([$rc, length($out), sha256_hex($out), $err], [0, length($expected), sha256_hex($expected), ''],
        "owned run $n bytes preserves exact text or returns an empty explicit refusal");
}
my ($rc, $out, $err) = capture({input => "before\0after"}, $perl, $helper, 'collect', $cap);
is_deeply([$rc, $out, $err], [92, '', ''], 'NUL is explicitly unsupported by Bash text capture');
($rc, $out) = capture({input => "line\n\n"}, $perl, $helper, 'collect', $cap);
is($out, "line\n\n", 'collect preserves final blank lines');
($rc, $out) = capture({}, $perl, $helper, 'run', $cap, 0, '/bin/bash', '-c', 'printf "body\n\n"; exit 23');
is_deeply([$rc, $out], [0, "ok:23\nbody\n\n."], 'run separates original child exit and exact buffered text');
($rc, $out, $err) = capture({}, $perl, $helper, 'run', $cap, 0,
    $perl, '-e', '$|=1; print "out\n"; print STDERR "err\n"; kill "TERM",$$');
is_deeply([$rc, $out, $err], [0, "ok:143\nout\nerr\n.", ''],
    'owned run retains merged stdout/stderr order and the native child signal exit');
($rc, $out, $err) = capture({}, $perl, $helper, 'run', $cap, 0,
    $perl, '-e', 'close STDOUT; close STDERR; select undef,undef,undef,.2; exit 23');
is_deeply([$rc, $out, $err], [0, "ok:23\n.", ''],
    'owned run waits for the real exit after output EOF');
($rc, $out, $err) = capture({signal_after => 0.15}, $perl, '-e',
    'close STDOUT; close STDERR; select undef,undef,undef,30');
is_deeply([$rc, $out, $err], [143, '', ''],
    'fixture signal deadline remains active after both child output descriptors close');
for my $mode (qw(collect run)) {
    my @args = $mode eq 'collect' ? () : (0, $perl, '-e', 'print "delivery canary"');
    ($rc, $out, $err) = capture({input => 'delivery canary', close_stdout => 1},
        $perl, $helper, $mode, $cap, @args);
    is_deeply([$rc, $out, $err], [91, '', ''], "$mode rejects failed pipe delivery without a success exit");
}

my $page_script = q{source "$1/scripts/lib/ui.sh"; UI_SCREEN=1; _ui_page_draw() { :; };
    ui_run /bin/bash -c '[[ -p /dev/fd/3 ]] || exit 81; printf "caller stdout\n"; printf "page\n\n" >&3; exit 9';
    rc=$?; printf "result:%s:%s:%s:%s\n" "$rc" "${#UI_PAGE_L[@]}" "${UI_PAGE_L[0]}" "${UI_PAGE_L[1]}"};
($rc, $out, $err) = bash({}, $page_script);
is_deeply([$rc, $out, $err], [0, "caller stdout\nresult:9:2:page:\n", ''],
          'page pipe keeps ordinary stdout, child exit and final blank line');
for my $n ($cap - 1, $cap, $cap + 1) {
    ($rc, $out, $err) = bash({}, q{source "$1/scripts/lib/ui.sh"; UI_SCREEN=1; _ui_page_draw() { :; };
        ui_run "$2" -e 'open(my $f,">&=3") or die $!; print {$f} "P" x (shift()-1),"\n"; close $f or die $!;' "$3";
        rc=$?; refused=0; [[ "${UI_PAGE_L[0]}" == 'Screen output exceeds'* ]] && refused=1;
        printf '%s:%s:%s:%s:%s' "$rc" "$UI_CAPTURE_STATE" "${#UI_PAGE_L[@]}" "${#UI_PAGE_L[0]}" "$refused"}, $perl, $n);
    if ($n <= $cap) { is($out, '0:ok:1:' . ($n - 1) . ':0', "page handoff $n bytes preserves the supported complete line") }
    else { like($out, qr/^1:oversize:1:[1-9][0-9]*:1$/, 'oversized page handoff reports capture failure and displays its refusal') }
    is($err, '', "page handoff $n bytes emits no raw capture diagnostic");
}
($rc, $out) = bash({bytes => $cap - 1, chunk => 'P' x 65_536},
    'source "$1/scripts/lib/ui.sh"; text=$(cat); UI_SCREEN=1; _ui_page_draw() { :; }; ui_print "$text"; '
    . 'printf "%s:%s:%s" "$UI_PAGE_OVERFLOW" "$UI_PAGE_BYTES" "${#UI_PAGE_L[@]}"');
is($out, "0:$cap:1", 'page payload at byte cap is retained exactly');
($rc, $out) = bash({bytes => $cap, chunk => 'P' x 65_536},
    'source "$1/scripts/lib/ui.sh"; text=$(cat); UI_SCREEN=1; _ui_page_draw() { :; }; ui_print "$text"; '
    . 'printf "%s:%s" "$UI_PAGE_OVERFLOW" "${UI_PAGE_L[0]}"');
like($out, qr/^1:Screen output exceeds/, 'page cap+1 including newline replaces the whole page visibly');
($rc, $out, $err, my $line_duration) = bash({},
    'source "$1/scripts/lib/ui.sh"; UI_SCREEN=1; _ui_page_draw() { :; }; '
    . 'for ((i=0;i<16384;i++)); do ui_print ""; done; printf "%s:%s;" "$UI_PAGE_OVERFLOW" "${#UI_PAGE_L[@]}"; '
    . 'ui_print ""; printf "%s:%s" "$UI_PAGE_OVERFLOW" "${#UI_PAGE_L[@]}"');
is($out, '0:16384;1:1', 'line cap and cap+1 are explicit without unbounded Bash arrays');
cmp_ok($line_duration, '<', 6, 'append accounting remains bounded near the line cap');

# Intercept the external formatter only. The 160 KiB synthetic text must be on
# a pipe, and absent from its argv; no process-environment or PID census.
my $bin = "$dir/bin";
make_path($bin, {mode => 0700});
put("$bin/perl", "#!/bin/bash\nprintf '%s\\n' \"\$@\" >\"\$UI_ARGV_LOG\"\n"
    . "if [[ -p /dev/fd/0 ]]; then printf pipe; else printf regular; fi >\"\$UI_FD_LOG\"\n"
    . "exec '$perl' \"\$@\"\n", 0700);
my $canary = 'UI_TEXT_CANARY_7f09';
($rc, $out, $err) = bash({input => $canary . ('é' x 80_000), env => {
        PATH => "$bin:$ENV{PATH}", UI_ARGV_LOG => "$dir/formatter-argv", UI_FD_LOG => "$dir/formatter-fd"}},
    'source "$1/scripts/lib/ui.sh"; text=$(cat); _ui_fit "$text" 12; printf "%s" "$UI_FIT"');
is($rc, 0, 'large UTF-8 formatter input completes');
is(slurp("$dir/formatter-fd"), 'pipe', 'formatter stdin is a pipe even above Bash here-string spill size');
unlike(slurp("$dir/formatter-argv"), qr/\Q$canary\E/, 'formatter argv contains no input text');
is($out, 'UI_TEXT_CAN…', 'formatter preserves established character truncation');
($rc, $out) = bash({input => 'Z' x 140_000},
    'source "$1/scripts/lib/ui.sh"; text=$(cat); read() { [[ -p /dev/fd/0 ]] || exit 82; builtin read "$@"; }; '
    . '_ui_wrap "$text" 150000; ui_form_begin title "one|two"; printf "%s:%s" "${#UI_LINES[0]}" "${#UI_GROUPS[@]}"');
is_deeply([$rc, $out], [0, '140000:2'], 'wrap and form reads use pipes for large text');

my $view_code = q!source "$1/scripts/lib/ui.sh"; eval "$(sed -n '/^view()/,/^}/p' "$1/scripts/loomy-home.sh")";
    ui_pager() { cat; UI_KEY=back; }; view title "$2" -e "$3" "$4"!;
for my $n ($cap - 1, $cap, $cap + 1) {
    ($rc, $out, $err) = bash({}, $view_code, $perl, 'print "V" x shift', $n);
    is($rc, 0, "home view $n bytes returns normally");
    if ($n <= $cap) { is(sha256_hex($out), sha256_hex('V' x $n), "home view $n preserves exact supported text") }
    else { like($out, qr/^Screen output exceeds.*run the command directly\.$/,
                'home view above cap shows refusal instead of a partial page') }
}

# Exercise the display script with trusted memory producers of known size.
# This is buffer evidence; real R1 label/receipt parity is a separate gate.
my $mr = "$dir/memory-repo";
make_path("$mr/scripts/lib/i18n", "$dir/project/.loomy/memory", {mode => 0700});
for my $file (qw(scripts/lib/ui.sh scripts/lib/ui-stream.pl scripts/lib/i18n.sh scripts/lib/xdg.sh scripts/lib/i18n/fr.sh scripts/loomy-memory.sh VERSION)) {
    copy("$repo/$file", "$mr/$file") or die "copy $file: $!";
}
put("$mr/scripts/lib/models.sh", "# trusted synthetic models stub\n");
put("$dir/project/.loomy/brief.md", "# Synthetic project\n");
put("$mr/scripts/lib/memory.sh", <<'STUB');
loomy_memory_dir() { printf '%s/.loomy/memory' "$1"; }
loomy_memory_state() {
  case "${UI_MEMORY_CASE:-normal}" in
    binary) printf 'MEMORY_CANARY\0after'; return 0 ;;
    failure) printf MEMORY_CANARY; return 23 ;;
    digest-failure) return 0 ;;
  esac
  "$UI_TEST_PERL" -e 'print "MEMORY_CANARY ", "M" x (shift()-15), "\n"' "$UI_MEMORY_SIZE"
}
loomy_memory_count() { printf '%s' "${UI_MEMORY_COUNT:-0}"; }
loomy_memory_digest() { if [[ "${UI_MEMORY_CASE:-normal}" == digest-failure ]]; then printf MEMORY_CANARY; return 23; fi; }
loomy_memory_legacy() { [[ -n "${2:-}" ]] || return 0; "$UI_TEST_PERL" -e 'print "L" x shift' "$UI_MEMORY_SIZE"; }
loomy_memory_show() { "$UI_TEST_PERL" -e 'print "E" x shift' "$UI_MEMORY_SIZE"; }
loomy_memory_capture_enabled() { return 1; }
loomy_memory_unavailable_count() { printf 0; }
loomy_content_status_hint() { printf '%s\n' 'result not retained; consult authorized task artifact'; }
STUB
for my $n ($cap - 1, $cap, $cap + 1) {
    ($rc, $out, $err) = capture({env => {UI_TEST_PERL => $perl, UI_MEMORY_SIZE => $n}},
        '/bin/bash', "$mr/scripts/loomy-memory.sh", '--root', "$dir/project");
    is($rc, 0, "memory overview $n bytes remains usable");
    if ($n <= $cap) { like($err, qr/MEMORY_CANARY /, "memory overview $n retains authorized text") }
    else {
        like($err, qr/Screen output exceeds/, 'memory oversize is visible');
        unlike($err, qr/MEMORY_CANARY/, 'memory oversize never displays a partial retained body');
    }
}
for my $case (qw(binary failure digest-failure)) {
    ($rc, $out, $err) = capture({env => {UI_TEST_PERL => $perl, UI_MEMORY_SIZE => 64, UI_MEMORY_CASE => $case}},
        '/bin/bash', "$mr/scripts/loomy-memory.sh", '--root', "$dir/project");
    is($rc, $case eq 'digest-failure' ? 1 : 0, "memory $case preserves the overview's documented exit behavior");
    like($err, $case eq 'binary' ? qr/unsupported binary data/ : qr/could not be captured safely/,
        "memory $case is visibly unavailable");
    unlike($err, qr/MEMORY_CANARY/, "memory $case discards the failed or unsupported body");
}
for my $legacy (0, 1) {
    my @args = $legacy ? ('show', 'legacy', 1) : ('show', 1);
    ($rc, $out, $err) = capture({env => {UI_TEST_PERL => $perl, UI_MEMORY_SIZE => $cap + 1, UI_MEMORY_COUNT => 1}},
        '/bin/bash', "$mr/scripts/loomy-memory.sh", '--root', "$dir/project", @args);
    my $expected = ($legacy ? "older sensitive results\n" : '') . (($legacy ? 'L' : 'E') x ($cap + 1));
    is_deeply([$rc, length($out), sha256_hex($out), $err], [0, length($expected), sha256_hex($expected), ''],
        'explicit memory show ' . ($legacy ? 'legacy ' : '') . 'streams the full authorized artifact above the overview cap');
}

# A nested, cooperative synthetic tree records its own end and reaps its own
# children. Group signals cover every ordinary owned descendant, including a
# grandchild, without discovering or signalling unrelated processes.
my $worker = "$dir/tree-worker.pl";
put($worker, <<'WORKER');
use strict; use warnings; use POSIX (); use Time::HiRes qw(sleep);
my ($path,$depth)=@ARGV; my @children; $|=1;
open(my $log,'>>',$path) or die $!; $log->autoflush(1); print {$log} "start $$\n";
$SIG{TERM}=sub { kill 'TERM',@children if @children; for (@children) { waitpid($_,0) } print {$log} "end $$\n"; exit 0 };
if ($depth) { my $p=fork(); die $! unless defined $p; if (!$p) { exec $^X,$0,$path,$depth-1; POSIX::_exit(127) } push @children,$p }
print "withheld prefix\n";
sleep 30;
WORKER
my $log = "$dir/tree-timeout";
($rc, $out, $err, my $duration) = capture({}, $perl, $helper, 'run', $cap, 2000, $perl, $worker, $log, 2);
is_deeply([$rc, $out, $err], [0, "timeout:124\n.", ''], 'two-second helper timeout discards all buffered text');
cmp_ok($duration, '>=', 2, 'timeout does not end early');
cmp_ok($duration, '<', 3, 'timeout cleanup stays bounded');
my @started = slurp($log) =~ /^start (\d+)$/mg;
my @ended = slurp($log) =~ /^end (\d+)$/mg;
is(scalar(@started), 3, 'timeout fixture started a complete three-level tree');
is_deeply([sort @ended], [sort @started], 'timeout ends and reaps the known nested tree');
$log = "$dir/tree-signal";
($rc, $out, $err) = capture({signal_after => 0.35}, $perl, $helper, 'run', $cap, 0, $perl, $worker, $log, 2);
is_deeply([$rc, $out, $err], [143, '', ''], 'TERM cleans up before returning the signal exit');
@started = slurp($log) =~ /^start (\d+)$/mg;
@ended = slurp($log) =~ /^end (\d+)$/mg;
sub stopped {
    my (@pids) = @_;
    my $end = time + 1;
    while (time < $end) {
        return 1 unless grep { kill 0, $_ } @pids;
        sleep 0.02;
    }
    return 0;
}
ok(stopped(@started), 'signal cleanup ends every known nested worker');
my %signal_numbers;
@signal_numbers{split ' ', $Config{sig_name}} = split ' ', $Config{sig_num};
for my $signal (qw(USR1 USR2)) {
    $log = "$dir/tree-$signal";
    ($rc, $out, $err) = capture({signal_after => 0.35, signal => $signal},
        $perl, $helper, 'run', $cap, 0, $perl, $worker, $log, 2);
    is_deeply([$rc, $out, $err], [128 + $signal_numbers{$signal}, '', ''],
        "$signal uses the native signal exit code after cleanup");
    @started = slurp($log) =~ /^start (\d+)$/mg;
    @ended = slurp($log) =~ /^end (\d+)$/mg;
    ok(stopped(@started), "$signal ends all known nested workers");
}

# The current custom statusline remains held. It still accepts cap+1 output,
# withholds it until completion, uses a regular spool and returns zero even
# when the user's command exits nonzero. These are evidence, not closure.
my $cfg = "$dir/statusline-config";
make_path("$cfg/loomy", {mode => 0700});
put("$cfg/loomy/statusline-user", "'$perl' -e 'print \"S\" x " . ($cap + 1) . "; exit 23'\n");
($rc, $out, $err) = capture({input => '{}', env => {XDG_CONFIG_HOME => $cfg, LOOMY_PROJECT_ROOT => '', CLAUDE_PROJECT_DIR => ''}},
    '/bin/bash', "$repo/scripts/loomy-statusline.sh");
is_deeply([$rc, length($out), $err], [0, $cap + 2, ''], 'held statusline supports cap+1 complete custom output and original zero exit');
put("$cfg/loomy/statusline-user", "'$perl' -e 'my \@s=stat(STDOUT); print((\$s[2]&0170000)==0100000 ? \"regular\" : \"pipe\")'\n");
($rc, $out) = capture({input => '{}', env => {XDG_CONFIG_HOME => $cfg, LOOMY_PROJECT_ROOT => '', CLAUDE_PROJECT_DIR => ''}},
    '/bin/bash', "$repo/scripts/loomy-statusline.sh");
is($out, "regular\n", 'held statusline regular spool remains an explicitly observed residual');
put("$dir/statusline-gate.txt", "HOLD: custom statusline accepts arbitrary successful output, withholds until completion, and discards timeout output.\n"
    . "The same prefix may end in success or timeout. A finite RAM capture with no raw disk cannot preserve both deliveries.\n"
    . "No new output cap, progressive timeout delivery or scratch exception was authorized.\n");

# Native RSS of only the bounded reader, not this fixture's assertion strings.
# Python wait4 observes only its known Perl child, without process census or
# /usr/bin/time's sandbox-denied kern.clockrate query on macOS.
my $os = $^O;
my @rss;
my $rss_blocked = '';
my $rss_tmp = "$dir/rss-toolchain";
make_path($rss_tmp, {mode => 0700});
my $rss_probe = <<'PYTHON';
import os, sys
if not hasattr(os, "wait4"):
    raise SystemExit(125)
pid = os.fork()
if pid == 0:
    os.execv(sys.argv[1], sys.argv[1:])
_, status, usage = os.wait4(pid, 0)
rss = int(usage.ru_maxrss) * (1 if sys.platform == "darwin" else 1024)
print("UI_RSS_BYTES=" + str(rss), file=sys.stderr)
raise SystemExit(os.WEXITSTATUS(status) if os.WIFEXITED(status) else 128 + os.WTERMSIG(status))
PYTHON
for my $n ($cap + 1, 64 * 1024 * 1024) {
    ($rc, $out, $err) = capture({bytes => $n, chunk => 'R' x 65_536, deadline => 15, env => {TMPDIR => $rss_tmp}},
        '/usr/bin/python3', '-c', $rss_probe, $perl, $helper, 'collect', $cap);
    my ($resident) = $err =~ /^UI_RSS_BYTES=(\d+)$/m;
    if (!defined($resident)) {
        $rss_blocked = 'native RSS blocked: known-child Python wait4 is unavailable';
        ($rc, $out) = capture({bytes => $n, chunk => 'R' x 65_536, deadline => 15},
            $perl, $helper, 'collect', $cap);
    }
    SKIP: {
        skip($rss_blocked, 1) if $rss_blocked;
        ok(defined $resident, "native RSS is measured for $n input bytes");
    }
    push @rss, $resident // 0;
    is_deeply([$rc, length($out)], [90, 0], "large $n input remains an explicit empty refusal");
}
SKIP: {
    skip($rss_blocked, 1) if $rss_blocked;
    cmp_ok($rss[1], '<=', $rss[0] + 16 * 1024 * 1024, '64 MiB stream does not cause proportional reader RSS growth');
}
put("$dir/rss.json", JSON::PP->new->canonical->encode({os => $os, chunk_bytes => 65_536,
    capture_bytes => $cap, small_input_bytes => $cap + 1, large_input_bytes => 64 * 1024 * 1024,
    small_rss_bytes => $rss_blocked ? undef : $rss[0], large_rss_bytes => $rss_blocked ? undef : $rss[1],
    status => $rss_blocked ? 'blocked' : 'measured', reason => $rss_blocked,
    toolchain_tmp => 'ui-scratch/rss-toolchain (Apple Python launcher metadata only)'}) . "\n");

my $pty_probe = <<'PYTHON';
import errno, os, pty, select, signal, sys, time
pid, master = pty.fork()
if pid == 0:
    os.execv("/bin/bash", ["/bin/bash", "-c", sys.argv[1], "_", sys.argv[2]])
os.write(master, b"immediate-read\n")
data = b""
deadline = time.monotonic() + 5
while True:
    if time.monotonic() > deadline:
        os.killpg(pid, signal.SIGTERM)
        time.sleep(.2)
        try: os.killpg(pid, signal.SIGKILL)
        except ProcessLookupError: pass
        os.waitpid(pid, 0)
        raise SystemExit(124)
    if not select.select([master], [], [], .05)[0]:
        continue
    try: part = os.read(master, 65536)
    except OSError as error:
        if error.errno != errno.EIO: raise
        break
    if not part: break
    data += part
_, status = os.waitpid(pid, 0)
os.close(master)
os.write(1, data)
raise SystemExit(os.WEXITSTATUS(status) if os.WIFEXITED(status) else 128 + os.WTERMSIG(status))
PYTHON
my $pty_command = q{source "$1/scripts/lib/ui.sh"; UI_SCREEN=1; _ui_page_draw() { :; };
    before=$(perl -MPOSIX -e 'print POSIX::tcgetpgrp(0)');
    ui_run /bin/bash -c 'IFS= read -r answer </dev/tty; printf "%s\n" "$answer" >&3'; rc=$?;
    after=$(perl -MPOSIX -e 'print POSIX::tcgetpgrp(0)'); same=0; [[ "$before" == "$after" ]] && same=1;
    printf 'PTY_RESULT:%s:%s:%s\n' "$rc" "$same" "${UI_PAGE_L[0]}"};
($rc, $out, $err) = capture({env => {TMPDIR => $rss_tmp}}, '/usr/bin/python3', '-c', $pty_probe, $pty_command, $repo);
is($rc, 0, 'native PTY immediate read completes without a stopped child');
like($out, qr/PTY_RESULT:0:1:immediate-read/, 'page capture restores the original foreground terminal group');

for my $file (qw(scripts/lib/ui.sh scripts/loomy-home.sh scripts/loomy-memory.sh)) {
    unlike(slurp("$repo/$file"), qr/<<</, "$file has no content here-strings");
}
for my $file (qw(scripts/lib/ui.sh scripts/loomy-home.sh)) {
    unlike(slurp("$repo/$file"), qr/\bmktemp\b/, "$file creates no regular-file UI spool");
}
opendir(my $tmp, $ENV{TMPDIR}) or die "private TMPDIR required: $!";
my @left = grep { $_ ne '.' && $_ ne '..' } readdir $tmp;
closedir $tmp;
is_deeply(\@left, [], 'private temporary directory has no UI capture leftovers');
note('Custom statusline is HOLD; this suite deliberately does not claim its scratch/timeout repair.');
done_testing();
