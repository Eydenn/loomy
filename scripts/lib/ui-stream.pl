#!/usr/bin/env perl
# Bounded text transport for terminal UI buffers. No regular-file scratch.
# collect CAP: stdin -> exact stdout only within CAP; 90=oversize, 91=I/O,
# 92=NUL (Bash cannot represent it). Oversize input is drained, never retained.
# run|page CAP TIMEOUT_MS COMMAND...: one owned process group, framed result
# "STATE:EXIT_CODE\nTEXT.". The final dot preserves trailing newlines in Bash.
# page reserves child fd 3 for the page pipe and inherits caller stdout on fd 4.
# This does not replace the custom statusline's unbounded deferred-output path:
# changing that delivery contract requires the separately recorded T3 decision.
use strict;
use warnings;
use Config;
use Errno qw(EINTR EAGAIN EWOULDBLOCK);
use Fcntl qw(F_GETFD F_SETFD FD_CLOEXEC);
use IO::Select;
use POSIX qw(WNOHANG dup2 setpgid);
use Time::HiRes qw(time sleep);

use constant CHUNK_BYTES => 65_536;
use constant MAX_CAPTURE_BYTES => 1_048_576;

$SIG{PIPE} = 'IGNORE';
binmode STDIN;
binmode STDOUT;

sub write_all {
    my ($fh, $text) = @_;
    my $at = 0;
    while ($at < length $text) {
        my $n = syswrite($fh, $text, length($text) - $at, $at);
        next if !defined($n) && $! == EINTR;
        return 0 unless defined($n) && $n > 0;
        $at += $n;
    }
    return 1;
}

sub capture_state {
    return {text => '', state => 'ok', cap => $_[0]};
}

sub observe {
    my ($s, $chunk) = @_;
    return unless $s->{state} eq 'ok';
    # One byte past the cap distinguishes an exact-cap result from overflow.
    my $room = $s->{cap} + 1 - length($s->{text});
    $s->{text} .= substr($chunk, 0, $room);
    if (length($s->{text}) > $s->{cap}) {
        $s->{state} = 'oversize';
        $s->{text} = '';
    } elsif (index($chunk, "\0") >= 0) {
        $s->{state} = 'binary';
        $s->{text} = '';
    }
}

sub collect {
    my ($cap) = @_;
    my $s = capture_state($cap);
    while (1) {
        my $n = sysread(STDIN, my $chunk, CHUNK_BYTES);
        next if !defined($n) && $! == EINTR;
        return 91 unless defined $n;
        last unless $n;
        observe($s, $chunk);
    }
    return 90 if $s->{state} eq 'oversize';
    return 92 if $s->{state} eq 'binary';
    return 91 unless write_all(\*STDOUT, $s->{text});
    return close(STDOUT) ? 0 : 91;
}

sub child_exit_code {
    my ($status) = @_;
    return ($status & 127) ? 128 + ($status & 127) : $status >> 8;
}

sub stop_group {
    my ($pid, $reaped) = @_;
    # The child establishes its own group before exec. Also address the known
    # leader to cover a signal between fork and that group setup; no PID census.
    my $group = kill 'TERM', -$pid;
    kill 'TERM', $pid unless $reaped || $group;
    my $until = time + 0.10;
    while (time < $until) {
        if (!$reaped) {
            my $p = waitpid($pid, WNOHANG);
            $reaped = 1 if $p == $pid || $p == -1;
        }
        sleep 0.01;
    }
    kill 'KILL', -$pid;
    if (!$reaped) {
        kill 'KILL', $pid;
        while (waitpid($pid, 0) < 0 && $! == EINTR) { }
    }
}

sub tty_foreground {
    my ($fd, $group) = @_;
    return 1 unless defined $fd;
    local $SIG{TTOU} = 'IGNORE';
    return eval { POSIX::tcsetpgrp($fd, $group) == 0 } ? 1 : 0;
}

sub run {
    my ($mode, $cap, $timeout, @command) = @_;
    my $interrupted = 0;
    my %signals;
    @signals{split ' ', $Config{sig_name}} = split ' ', $Config{sig_num};
    my @watched = qw(HUP INT QUIT TERM ALRM USR1 USR2);
    local @SIG{@watched};
    $SIG{$_} = sub { $interrupted ||= $signals{$_[0]} || $signals{TERM} }
        for @watched;
    my ($tty, $foreground);
    if ($mode eq 'page' && -t STDIN) {
        $tty = fileno STDIN;
        $foreground = eval { POSIX::tcgetpgrp($tty) };
        # Transfer only the foreground terminal already owned by this caller.
        return 91 unless defined($foreground) && $foreground == POSIX::getpgrp();
    }
    # An immediate child read must wait for the foreground transfer, otherwise
    # the kernel can stop it with SIGTTIN between fork and tcsetpgrp.
    pipe(my $gate_reader, my $gate_writer) or return 91;
    pipe(my $reader, my $writer) or return 91;
    my $pid = fork();
    return 91 unless defined $pid;
    if (!$pid) {
        close $reader;
        close $gate_writer;
        $SIG{$_} = 'DEFAULT' for @watched;
        my $page;
        # No command sandbox, credential change or permission restriction.
        setpgid(0, 0) == 0 or POSIX::_exit(125);
        my $ready = sysread($gate_reader, my $go, 1);
        POSIX::_exit(125) unless defined($ready) && $ready == 1 && $go eq 'G';
        close $gate_reader;
        if ($mode eq 'page') {
            dup2(fileno($writer), 3) >= 0 or POSIX::_exit(125);
            # fd 4 was saved by ui_run, outside command substitution.
            dup2(4, 1) >= 0 or POSIX::_exit(125);
            open($page, '>&=3') or POSIX::_exit(125);
            fcntl($page, F_SETFD, 0) or POSIX::_exit(125);
            $ENV{LOOMY_PAGE_OUT} = '/dev/fd/3';
        } else {
            dup2(fileno($writer), 1) >= 0 or POSIX::_exit(125);
            dup2(fileno($writer), 2) >= 0 or POSIX::_exit(125);
        }
        close $writer;
        POSIX::close(4) if $mode eq 'page';
        exec {$command[0]} @command or POSIX::_exit(127);
    }
    close $gate_reader;
    close $writer;
    # Both sides set the group, closing the ordinary fork/exec race.
    setpgid($pid, $pid);
    if (!tty_foreground($tty, $pid) || !write_all($gate_writer, 'G')) {
        close $gate_writer;
        stop_group($pid, 0);
        tty_foreground($tty, $foreground);
        return 91;
    }
    close $gate_writer;
    my $s = capture_state($cap);
    my $select = IO::Select->new($reader);
    my $start = time;
    my ($reaped, $status, $stopped, $eof) = (0, 0, 0, 0);
    while (!$eof || !$reaped) {
        if ($interrupted) {
            stop_group($pid, $reaped);
            close $reader;
            return 91 unless tty_foreground($tty, $foreground);
            return 128 + $interrupted;
        }
        if ($timeout && (time - $start) * 1000 >= $timeout && !$stopped) {
            $s->{state} = 'timeout';
            $s->{text} = '';
            stop_group($pid, $reaped);
            $reaped = $stopped = 1;
            $status = 124 << 8;
        }
        if (!$reaped) {
            my $p = waitpid($pid, WNOHANG);
            if ($p == $pid) {
                $status = $?;
                $reaped = 1;
            } elsif ($p == -1 && $! != EINTR) {
                $s->{state} = 'error';
                $s->{text} = '';
                $reaped = 1;
                $status = 125 << 8;
            }
        }
        if ($reaped && !$stopped) {
            # A completed internal UI command cannot leave pipe-owning workers
            # behind. Ordinary children/grandchildren stay in this owned group.
            stop_group($pid, 1);
            $stopped = 1;
        }
        if (!$eof && $select->can_read(0.02)) {
            my $n = sysread($reader, my $chunk, CHUNK_BYTES);
            if (!defined $n) {
                next if $! == EINTR || $! == EAGAIN || $! == EWOULDBLOCK;
                $s->{state} = 'error';
                $s->{text} = '';
                $eof = 1;
                stop_group($pid, $reaped) unless $stopped;
                $stopped = 1;
            } elsif (!$n) {
                $eof = 1;
                close $reader;
            } else {
                observe($s, $chunk);
            }
        } elsif ($eof) {
            sleep 0.01;
        }
    }
    return 91 unless tty_foreground($tty, $foreground);
    my $code = child_exit_code($status);
    return 91 unless write_all(\*STDOUT, "$s->{state}:$code\n");
    return 91 unless write_all(\*STDOUT, $s->{text});
    return 91 unless write_all(\*STDOUT, '.');
    return close(STDOUT) ? 0 : 91;
}

my ($mode, $cap, @args) = @ARGV;
exit 2 unless defined($mode) && defined($cap) && $cap =~ /\A[1-9][0-9]*\z/
    && $cap <= MAX_CAPTURE_BYTES;
exit collect($cap) if $mode eq 'collect' && !@args;
exit 2 unless ($mode eq 'run' || $mode eq 'page') && @args >= 2;
my $timeout = shift @args;
exit 2 unless $timeout =~ /\A[0-9]+\z/ && $timeout <= 60_000;
exit run($mode, $cap, $timeout, @args);
