# Lifetime election and fencing for the native lifecycle/checkpoint collector.
package Loomy::CollectorOwner;
use strict;
use warnings;
use Cwd qw(abs_path);
use Errno qw(EAGAIN EWOULDBLOCK ENOENT);
use Fcntl qw(:DEFAULT :flock :mode O_NOFOLLOW O_NONBLOCK F_GETFD F_SETFD FD_CLOEXEC);
use IO::Handle;
use Scalar::Util qw(blessed refaddr weaken);
use Time::HiRes qw(stat lstat);

my $LIB = abs_path(__FILE__); $LIB =~ s{/[^/]+$}{};
require "$LIB/runtime-paths.pl";
require "$LIB/journal-gate.pl";
# JSON::PP is loaded only for records the exact fast parser cannot read; the
# writer's own flat, canonical format is encoded and decoded by hand.
my $JSON;
sub _json { $JSON //= do { require JSON::PP; JSON::PP->new->utf8->canonical } }
sub _encode_record {
    my ($r) = @_;
    return '{'.join(',',map {
        my ($k,$v) = ($_,$r->{$_});
        qq("$k":).(!defined($v) ? 'null' : $k =~ /\A(?:schema|protocol|pid)\z/ && $v =~ /\A[0-9]+\z/ ? 0+$v
            : '"'.($v =~ s/(["\\])/\\$1/gr).'"')
    } sort keys %$r).'}';
}
# Exact writer format only; undef means "use the general decoder".
sub _decode_record_fast {
    my ($raw) = @_;
    return undef unless $raw =~ /\A\{(.*)\}\n?\z/s;
    my $body = $1; my %r; my $n = 0;
    pos($body) = 0;
    while (pos($body) < length($body)) {
        return undef unless $body =~ /\G(,?)"([a-z_]{1,32})":(null|[0-9]{1,16}|"[A-Za-z0-9_.: +\/-]{0,256}")/gc;
        my ($comma,$k,$v) = ($1,$2,$3);
        return undef if exists $r{$k} || ($comma ne '') != ($n++ > 0);
        $r{$k} = $v eq 'null' ? undef : $v =~ /\A"(.*)"\z/s ? $1 : 0+$v;
    }
    return \%r;
}
my $LOCK = 'collector.lock';
my $RECORD = 'collector-owner-v1.json';
my $MAX_RECORD = 4096;
my @RECORD_KEYS = qw(schema protocol build implementation host boot pid birth epoch scope_revision state);
my %RECORD_KEY = map { $_ => 1 } @RECORD_KEYS;

# This table authenticates actual live objects. It is not a project, PID, or
# reader registry. Object contents and a copied acquisition nonce grant nothing.
my %AUTH;
my $TEMP_SEQUENCE = 0;

sub _abort { die "collector-owner:$_[0]\n" }
sub _reason {
    return $1 if defined($_[0]) && $_[0] =~ /\Acollector-owner:([a-z-]+)\n\z/;
    return $_[1] // 'io-error';
}
sub _facts {
    my ($status,$reason,%other) = @_;
    return {status=>$status, reason=>$reason, %other};
}
# Reasons that name the runtime file the user must inspect or remove. Relative to
# the project's .loomy; the primitive never deletes or repairs either file.
my %REASON_FILE=('unsafe-record'=>'logs/collector-owner-v1.json','invalid-record'=>'logs/collector-owner-v1.json',
    'unsupported-schema'=>'logs/collector-owner-v1.json','unsupported-protocol'=>'logs/collector-owner-v1.json',
    'unsafe-lock'=>'logs/collector.lock','missing-lock'=>'logs/collector-owner-v1.json');
sub _refusal {
    my ($reason)=@_;
    my $status=$reason =~ /\Aunsupported-/ ? 'incompatible' : $reason eq 'io-error' ? 'unavailable' : 'unsafe';
    return _facts($status,$reason,exists($REASON_FILE{$reason}) ? (file=>$REASON_FILE{$reason}) : ());
}
sub _scalar { defined($_[0]) && !ref($_[0]) }
sub _build { _scalar($_[0]) && $_[0] =~ /\A[A-Za-z0-9][A-Za-z0-9_.:+-]{0,127}\z/ }
sub _hostname { return $INC{'POSIX.pm'} ? (POSIX::uname())[1] : do { require Sys::Hostname; Sys::Hostname::hostname() } }
sub _diagnostic {
    return undef unless _scalar($_[0]) && length($_[0]) && length($_[0]) <= 256
        && $_[0] =~ /\A[A-Za-z0-9][A-Za-z0-9_.: +\/-]*\z/;
    return "$_[0]";
}
sub _cloexec {
    my ($h) = @_;
    my $flags = fcntl($h,F_GETFD,0);
    _abort('io-error') unless defined($flags) && fcntl($h,F_SETFD,$flags|FD_CLOEXEC);
    return $h;
}
sub _same_inode {
    my ($a,$b) = @_;
    return ref($a) eq 'ARRAY' && ref($b) eq 'ARRAY' && @$a && @$b
        && $a->[0] == $b->[0] && $a->[1] == $b->[1];
}
sub _same_file {
    my ($a,$b) = @_;
    return _same_inode($a,$b) && !grep { $a->[$_] != $b->[$_] } (2,3,4,5,7,9,10);
}
# Metadata-only touches (xattr, no-op chmod) change ctime only: never compared here.
sub _same_quick {
    my ($a,$b) = @_;
    return _same_inode($a,$b) && !grep { $a->[$_] != $b->[$_] } (2,3,4,7,9);
}
sub _private_file {
    my ($s) = @_;
    return @$s && S_ISREG($s->[2]) && $s->[4] == $< && $s->[3] == 1
        && ($s->[2]&07777) == 0600;
}
sub _close_context {
    my ($ctx) = @_;
    return unless ref($ctx) eq 'HASH';
    for my $key (qw(logs _alias_parent loomy)) {
        my $h = delete $ctx->{$key};
        close($h) if defined($h) && defined(fileno($h));
    }
}
sub _in_dir {
    my ($dir,$work) = @_;
    sysopen my $cwd,'.',O_RDONLY|O_NOFOLLOW|O_NONBLOCK or _abort('io-error');
    _cloexec($cwd);
    unless (chdir($dir)) { close($cwd); _abort('unsafe-runtime') }
    my ($value,$ok,$error);
    { local $@; $ok = eval { $value = $work->(); 1 }; $error = $@ }
    my $restored = chdir($cwd);
    my $closed = close($cwd);
    _abort('io-error') unless $restored && $closed;
    die $error unless $ok;
    return $value;
}
sub _current {
    my ($ctx) = @_;
    my $ok = eval { Loomy::RuntimePaths::assert_current($ctx); 1 };
    _abort('unsafe-runtime') unless $ok;
    return 1;
}
sub _context {
    my ($ctx) = @_;
    _abort('invalid-context') unless ref($ctx) eq 'HASH' && _scalar($ctx->{root})
        && _scalar($ctx->{requested_root});
    _current($ctx);
    my $fresh;
    my $ok = eval { $fresh = Loomy::RuntimePaths::resolve($ctx->{requested_root}); 1 };
    _abort('unsafe-runtime') unless $ok && ref($fresh) eq 'HASH';
    _abort('unsafe-runtime') unless $fresh->{root} eq $ctx->{root};
    for my $key (qw(loomy logs)) { _cloexec($fresh->{$key}) if defined($fresh->{$key}) }
    return $fresh;
}
sub _acquisition_gate_context {
    my ($original) = @_;
    _abort('invalid-context') unless ref($original) eq 'HASH' && _scalar($original->{root})
        && _scalar($original->{requested_root});
    return _context($original) unless defined($original->{loomy});
    # A peer may create logs after the caller resolved its context. Pin and
    # elect on the original parent first; do not interpret that creation as an
    # unsafe replacement, or race another absent-logs resolve before election.
    my ($loomy,$ls);
    my $ok = eval { ($loomy,$ls) = Loomy::RuntimePaths::dir("$original->{root}/.loomy"); 1 };
    _abort('unsafe-runtime') unless $ok && _same_inode($original->{ls},$ls);
    _cloexec($loomy);
    return {root=>$original->{root},requested_root=>$original->{requested_root},loomy=>$loomy,ls=>$ls};
}
sub _refresh_acquisition_context {
    my ($original,$gate_context) = @_;
    my $fresh;
    my $ok = eval { $fresh = Loomy::RuntimePaths::resolve($original->{requested_root}); 1 };
    _abort('unsafe-runtime') unless $ok && ref($fresh) eq 'HASH'
        && $fresh->{root} eq $original->{root} && defined($fresh->{loomy})
        && _same_inode($gate_context->{ls},$fresh->{ls});
    my %view = %$original;
    if (!defined($original->{logs}) && defined($fresh->{logs})) {
        # This is the sole permitted transition. Keep all original parent,
        # source and alias pins, and validate the newly existing logs normally.
        @view{qw(logs ds)} = @{$fresh}{qw(logs ds)};
    }
    _current(\%view);
    close($fresh->{loomy}) or _abort('io-error');
    $fresh->{loomy} = delete $gate_context->{loomy};
    _close_context($gate_context);
    _current($fresh);
    return $fresh;
}
sub _scope_copy {
    my ($scope) = @_;
    _abort('unsafe-runtime') unless ref($scope) eq 'HASH' && ref($scope->{roots}) eq 'ARRAY'
        && @{$scope->{roots}} && @{$scope->{roots}} <= 1024
        && _scalar($scope->{revision}) && $scope->{revision} =~ /\A[0-9a-f]{64}\z/;
    my $skipped=$scope->{skipped}//0;
    _abort('unsafe-runtime') unless _scalar($skipped) && $skipped =~ /\A[0-9]{1,6}\z/;
    my ($previous,@roots);
    for my $root (@{$scope->{roots}}) {
        _abort('unsafe-runtime') unless _scalar($root) && $root =~ m{\A/}
            && length($root) <= 4096 && $root !~ /[\x00-\x1f\x7f]/
            && (!defined($previous) || $previous lt $root);
        push @roots,"$root"; $previous = $root;
    }
    return {roots=>\@roots,revision=>"$scope->{revision}",skipped=>0+$skipped};
}
sub _read_probe_file {
    my ($path,$limit) = @_;
    sysopen my $h,$path,O_RDONLY|O_NOFOLLOW|O_NONBLOCK or return undef;
    _cloexec($h);
    my $bytes = ''; my $ok = 1;
    while (length($bytes) <= $limit) {
        my $n = sysread($h,my $part,$limit+1-length($bytes));
        if (!defined($n)) { $ok=0; last }
        last unless $n;
        $bytes .= $part;
    }
    $ok = 0 unless close($h);
    return $ok && length($bytes) <= $limit ? $bytes : undef;
}
sub _command_probe {
    my (@command) = @_;
    my $pid = open my $h,'-|';
    return undef unless defined($pid);
    if (!$pid) {
        after_fork_child();
        require POSIX;
        open STDERR,'>','/dev/null' or POSIX::_exit(1);
        # Month and day names must not depend on the user's locale: a localized lstart would change the birth string.
        $ENV{LC_ALL}='C'; $ENV{LANG}='C'; delete @ENV{qw(LANGUAGE LC_TIME LC_CTYPE)};
        exec {$command[0]} @command or POSIX::_exit(1);
    }
    _cloexec($h);
    my $bytes = ''; my $ok = 1;
    while (length($bytes) <= 512) {
        my $n = sysread($h,my $part,513-length($bytes));
        if (!defined($n)) { $ok=0; last }
        last unless $n;
        $bytes .= $part;
    }
    $ok = 0 unless close($h);
    return $ok && length($bytes) <= 512 ? $bytes : undef;
}

# Localize this subroutine in a hermetic test to supply missing, reused, or
# inaccessible birth/boot evidence. None of these diagnostics can steal a lock.
sub _probe_identity {
    my ($pid,$fast) = @_;
    my $identity = {host=>_diagnostic(eval { _hostname() })};
    if ($^O eq 'linux') {
        my $boot = _read_probe_file('/proc/sys/kernel/random/boot_id',128);
        if (defined($boot)) { $boot =~ s/\s+\z//; $identity->{boot} = _diagnostic($boot) }
        my $process = _read_probe_file("/proc/$pid/stat",4096);
        if (defined($process) && $process =~ /\A[0-9]+ \(.*\) [A-Za-z] (.*)\z/s) {
            my @fields = split /\s+/,$1;
            $identity->{birth} = "linux-start-ticks:$fields[18]"
                if defined($fields[18]) && $fields[18] =~ /\A[0-9]+\z/;
        }
    } elsif ($^O eq 'darwin' && !$fast) {
        # sysctl and ps are forks (about 15 ms): election skips them ($fast) and
        # enrich_identity supplies them later. Diagnostic only; flock is the authority.
        my $boot = _command_probe('/usr/sbin/sysctl','-n','kern.boottime');
        $identity->{boot} = "darwin-boottime:$1:$2"
            if defined($boot) && $boot =~ /\bsec\s*=\s*([0-9]+),\s*usec\s*=\s*([0-9]+)/;
        my $birth = _command_probe('/bin/ps','-p',"$pid",'-o','lstart=');
        if (defined($birth)) {
            $birth =~ s/\A\s+|\s+\z//g;
            # ps lstart has second resolution and is diagnostic evidence only.
            $identity->{birth} = _diagnostic("darwin-lstart:$birth") if length($birth);
        }
    }
    return $identity;
}
sub _identity {
    my ($fast) = @_;
    my $probe = eval { _probe_identity($$,$fast) };
    $probe = {} unless ref($probe) eq 'HASH';
    return {map { $_=>_diagnostic($probe->{$_}) } qw(host boot birth)};
}
sub _epoch {
    sysopen my $h,'/dev/urandom',O_RDONLY|O_NOFOLLOW|O_NONBLOCK or _abort('io-error');
    _cloexec($h);
    my $bytes = '';
    while (length($bytes) < 32) {
        my $n = sysread($h,my $part,32-length($bytes));
        unless (defined($n) && $n) { close($h); _abort('io-error') }
        $bytes .= $part;
    }
    close($h) or _abort('io-error');
    return unpack('H*',$bytes);
}
sub _validate_record {
    my ($record,$raw) = @_;
    _abort('invalid-record') unless ref($record) eq 'HASH' && exists($record->{schema});
    _abort('unsupported-schema') unless _scalar($record->{schema}) && $record->{schema} eq '1';
    _abort('invalid-record') unless exists($record->{protocol});
    _abort('unsupported-protocol') unless _scalar($record->{protocol}) && $record->{protocol} eq '1';
    _abort('invalid-record') unless keys(%$record) == @RECORD_KEYS
        && !grep { !$RECORD_KEY{$_} } keys %$record;
    # Values in this schema are scalar, so each object-key token must be unique.
    my %seen;
    while ($raw =~ /("(?:[^"\\]|\\.)*")\s*:/g) {
        my $quoted = $1; my $key = $quoted =~ /\A"([^"\\]*)"\z/ ? $1 : eval { _json()->decode($quoted) };
        _abort('invalid-record') if $@ || !defined($key) || $seen{$key}++;
    }
    _abort('invalid-record') unless _build($record->{build})
        && _build($record->{implementation})
        && _scalar($record->{pid}) && $record->{pid} =~ /\A[1-9][0-9]{0,15}\z/
        && _scalar($record->{epoch}) && $record->{epoch} =~ /\A[0-9a-f]{64}\z/
        && _scalar($record->{scope_revision}) && $record->{scope_revision} =~ /\A[0-9a-f]{64}\z/
        && _scalar($record->{state}) && $record->{state} =~ /\A(?:collecting|draining|released)\z/;
    for my $key (qw(host boot birth)) {
        _abort('invalid-record') if defined($record->{$key}) && !defined(_diagnostic($record->{$key}));
    }
    return $record;
}
sub _read_record_here {
    my @before = lstat($RECORD);
    unless (@before) { _abort('io-error') unless $! == ENOENT; return undef }
    _abort('unsafe-record') unless _private_file(\@before) && $before[7] <= $MAX_RECORD;
    sysopen my $h,$RECORD,O_RDONLY|O_NOFOLLOW|O_NONBLOCK or _abort('unsafe-record');
    _cloexec($h);
    my @opened = stat($h);
    unless (_private_file(\@opened) && _same_file(\@before,\@opened)) {
        close($h); _abort('unsafe-record');
    }
    my $raw = '';
    while (length($raw) <= $MAX_RECORD) {
        my $n = sysread($h,my $part,$MAX_RECORD+1-length($raw));
        unless (defined($n)) { close($h); _abort('io-error') }
        last unless $n;
        $raw .= $part;
    }
    my @after = stat($h);
    close($h) or _abort('io-error');
    my @named = lstat($RECORD);
    _abort('unsafe-record') unless length($raw) <= $MAX_RECORD
        && _same_file(\@before,\@after) && _same_file(\@after,\@named);
    my $record = _decode_record_fast($raw);
    $record = eval { _json()->decode($raw) } unless $record;
    _abort('invalid-record') if $@;
    return _validate_record($record,$raw);
}
sub _open_lock_here {
    my ($create) = @_;
    my @before = lstat($LOCK);
    my $h;
    if (!@before) {
        _abort('io-error') unless $! == ENOENT;
        _abort('missing-lock') if lstat($RECORD);
        return undef unless $create;
        my $mask = umask 0077;
        my $made = sysopen($h,$LOCK,O_RDWR|O_CREAT|O_EXCL|O_NOFOLLOW|O_NONBLOCK,0600);
        umask $mask;
        _abort('unsafe-lock') unless $made;
        @before = lstat($LOCK);
    } else {
        _abort('unsafe-lock') unless _private_file(\@before);
        sysopen($h,$LOCK,($create ? O_RDWR : O_RDONLY)|O_NOFOLLOW|O_NONBLOCK)
            or _abort('unsafe-lock');
    }
    _cloexec($h);
    my @opened = stat($h); my @named = lstat($LOCK);
    unless (_private_file(\@before) && _private_file(\@opened)
        && _same_file(\@before,\@opened) && _same_file(\@opened,\@named)) {
        close($h); _abort('unsafe-lock');
    }
    return {fh=>$h,stat=>\@opened};
}
sub _verify_lock_here {
    my ($state) = @_;
    my @opened = stat($state->{fh}); my @named = lstat($LOCK);
    _abort('unsafe-lock') unless _private_file(\@opened) && _private_file(\@named)
        && _same_inode($state->{lock_stat},\@opened) && _same_inode(\@opened,\@named);
    return 1;
}
sub _record_equal {
    my ($a,$b) = @_;
    return !defined($a) && !defined($b) if !defined($a) || !defined($b);
    return _encode_record($a) eq _encode_record($b);
}
sub _storage_here {
    my ($state) = @_;
    _verify_lock_here($state);
    my $current = _read_record_here();
    _abort('invalid-record') unless _record_equal($current,$state->{record});
    return 1;
}
# Crash leftovers between create and rename. Only the lock winner calls this,
# under the .loomy gate and inside logs: aged (> 10 min), owner-only, regular,
# no-follow entries of the exact temp-name shape. No PID probe, no signal.
sub _clean_stale_tmp {
    opendir(my $dir,'.') or return 0;
    my ($seen,$removed,$now)=(0,0,time);
    while (defined(my $name=readdir $dir)) {
        last if ++$seen > 4096 || $removed >= 64;
        next unless $name =~ /\A\.collector-owner-v1\.[0-9]{1,10}\.[0-9a-f]{64}\.[0-9]{1,10}\.tmp\z/;
        my @s=lstat($name);
        next unless @s && S_ISREG($s[2]) && $s[4]==$< && !($s[2]&077) && $now-$s[9] > 600;
        my @again=lstat($name);
        $removed++ if _same_inode(\@s,\@again) && unlink($name);
    }
    closedir($dir);
    return $removed;
}
# The leak barrier (journal-gate.pl) for this project's logs: a logs directory that gained tracked entries (or whose
# state cannot be verified) is never written again, by an owner already elected as much as by a new election.
sub _gate {
    my ($ctx,$nostore) = @_;
    my $ok = eval { Loomy::JournalGate::check("$ctx->{root}/.loomy/logs",$nostore) ? 1 : 0 };
    _abort('unsafe-runtime') unless $ok;
    return 1;
}
sub _write_record {
    my ($state,$next,$nosync) = @_;
    my $raw = _encode_record($next)."\n";
    _abort('invalid-record') if length($raw) > $MAX_RECORD;
    _gate($state->{ctx});
    _current($state->{ctx});
    _in_dir($state->{ctx}{logs},sub {
        _storage_here($state);
        my $tmp = '.collector-owner-v1.'.$$.'.'.$state->{epoch}.'.'.(++$TEMP_SEQUENCE).'.tmp';
        my ($h,$created,$renamed,@temporary);
        my ($ok,$error);
        {
            local $@;
            $ok = eval {
                my $mask = umask 0077;
                $created = sysopen($h,$tmp,O_WRONLY|O_CREAT|O_EXCL|O_NOFOLLOW|O_NONBLOCK,0600);
                umask $mask;
                _abort('io-error') unless $created;
                _cloexec($h); @temporary = stat($h);
                _abort('unsafe-record') unless _private_file(\@temporary);
                print {$h} $raw or _abort('io-error');
                $h->flush or _abort('io-error');
                $h->sync or _abort('io-error') unless $nosync;
                close($h) or _abort('io-error'); undef $h;
                _current($state->{ctx});
                _storage_here($state);
                my @named = lstat($tmp);
                _abort('unsafe-record') unless _private_file(\@named) && _same_inode(\@temporary,\@named);
                rename($tmp,$RECORD) or _abort('io-error'); $renamed=1;
                $state->{record} = {%$next};
                $state->{ctx}{logs}->sync or _abort('io-error') unless $nosync;
                _current($state->{ctx});
                _storage_here($state);
                my @written = lstat($RECORD);
                _abort('unsafe-record') unless _private_file(\@written);
                $state->{record_stat} = \@written;
                1;
            };
            $error = $@;
        }
        close($h) if defined($h) && defined(fileno($h));
        if ($created && !$renamed) {
            my @named = lstat($tmp);
            unlink($tmp) if _same_inode(\@temporary,\@named);
        }
        die $error unless $ok;
        return 1;
    });
    return 1;
}
sub _close_state {
    my ($state,$terminal) = @_;
    # Closing, rather than LOCK_UN, is essential after fork: the parent's open
    # file description must retain its kernel lock when a child drops its copy.
    _close_context($state->{ctx});
    my $h = delete $state->{fh};
    close($h) if defined($h) && defined(fileno($h));
    $state->{terminal} = $terminal if defined($terminal);
    return 1;
}
sub _auth {
    my ($guard) = @_;
    die "collector owner INVALID_GUARD\n" unless blessed($guard)
        && $guard->isa('Loomy::CollectorOwner::Guard');
    my $state = $AUTH{refaddr($guard)};
    die "collector owner INVALID_GUARD\n" unless $state && defined($state->{guard})
        && refaddr($state->{guard}) == refaddr($guard);
    if ($state->{pid} != $$) {
        _close_state($state,'FORKED'); die "collector owner FORKED\n";
    }
    die "collector owner $state->{terminal}\n" if defined($state->{terminal});
    return $state;
}

sub try_acquire {
    my ($context,$build,$protocol) = @_;
    return _facts('unavailable','disabled') if defined($ENV{LOOMY_JOURNAL}) && $ENV{LOOMY_JOURNAL} eq '0';
    $protocol //= 1;
    return _facts('unsafe','invalid-build') unless _build($build);
    return _facts('incompatible','unsupported-protocol') unless _scalar($protocol) && $protocol eq '1';
    my ($ctx,$lock,$state,$guard,$facts,$gate);
    my ($ok,$error);
    {
        local $@;
        $ok = eval {
          ACQUIRE: {
            $ctx = _acquisition_gate_context($context);
            _gate($ctx,1);   # (nothing stored: this may be a follower) before the bootstrap lock, the logs directory and the collector lock exist
            if (!defined($ctx->{loomy})) { $facts=_facts('unavailable','missing-runtime'); last ACQUIRE }
            unless (flock($ctx->{loomy},LOCK_EX|LOCK_NB)) {
                _abort('io-error') unless $! == EAGAIN || $! == EWOULDBLOCK;
                $facts=_facts('busy','bootstrap-busy'); last ACQUIRE;
            }
            $gate=1;
            $ctx = _refresh_acquisition_context($context,$ctx);
            unless (defined($ctx->{logs})) {
                _in_dir($ctx->{loomy},sub {
                    _abort('unsafe-runtime') if lstat('logs');
                    _abort('io-error') unless $! == ENOENT;
                    my $mask=umask 0077; my $made=mkdir('logs',0700); umask $mask;
                    _abort('io-error') unless $made;
                    return 1;
                });
                $ctx = _refresh_acquisition_context($context,$ctx);
                _abort('unsafe-runtime') unless defined($ctx->{logs});
            }
            $lock = _in_dir($ctx->{logs},sub { _open_lock_here(1) });
            unless (flock($lock->{fh},LOCK_EX|LOCK_NB)) {
                _abort('io-error') unless $! == EAGAIN || $! == EWOULDBLOCK;
                my $record = _in_dir($ctx->{logs},sub { _read_record_here() });
                $facts = _facts('busy','locked',defined($record) ? (record=>{%$record}) : ());
                last ACQUIRE;
            }
            _current($ctx);
            _in_dir($ctx->{logs},sub { _clean_stale_tmp() });
            my $record = _in_dir($ctx->{logs},sub { _read_record_here() });
            # Computed under the gate, after the lock is won: followers' busy
            # retries stay cheap. Process identity (sysctl/ps) is probed here too.
            my $scope = _scope_copy(Loomy::RuntimePaths::scope_set($ctx));
            my $identity = _identity(1);
            my $epoch = _epoch();
            my $opaque;
            $guard = bless \$opaque,'Loomy::CollectorOwner::Guard';
            $state = {guard=>$guard,ctx=>$ctx,fh=>$lock->{fh},lock_stat=>$lock->{stat},
                pid=>$$,epoch=>$epoch,scope=>$scope,record=>$record,phase=>'collecting',published=>0,
                identity_pending=>(defined($identity->{boot}) && defined($identity->{birth}) ? 0 : 1),
                lock_path=>"$ctx->{root}/.loomy/logs/$LOCK",record_path=>"$ctx->{root}/.loomy/logs/$RECORD"};
            weaken($state->{guard}); $AUTH{refaddr($guard)}=$state;
            my $next = {schema=>1,protocol=>1,build=>"$build",implementation=>'perl',
                %$identity,pid=>0+$$,epoch=>$epoch,scope_revision=>$scope->{revision},state=>'collecting'};
            _write_record($state,$next); $state->{published}=1;
            flock($ctx->{loomy},LOCK_UN) or _abort('io-error'); $gate=0;
            $facts = _facts('owned','owned',guard=>$guard,record=>{%$next},scope_set=>_scope_copy($scope));
          }
            1;
        };
        $error = $@;
    }
    unless ($ok && $facts && $facts->{status} eq 'owned') {
        if ($state) { _close_state($state,'FENCED') }
        else {
            close($lock->{fh}) if $lock && defined(fileno($lock->{fh}));
            _close_context($ctx);
        }
    }
    return $facts if $ok;
    my $reason = _reason($error,'unsafe-runtime');
    return _refusal($reason);
}

sub inspect {
    my ($context) = @_;
    return _facts('unavailable','disabled') if defined($ENV{LOOMY_JOURNAL}) && $ENV{LOOMY_JOURNAL} eq '0';
    my ($ctx,$lock,$facts,$ok,$error);
    {
        local $@;
        $ok = eval {
          INSPECT: {
            $ctx = _context($context);
            if (!defined($ctx->{loomy})) {
                $facts=_facts('unavailable','missing-runtime'); last INSPECT;
            }
            # Inspection must not take the lifetime lock between a bootstrap
            # winner's first creation and flock, making that creator a loser.
            unless (flock($ctx->{loomy},LOCK_EX|LOCK_NB)) {
                _abort('io-error') unless $! == EAGAIN || $! == EWOULDBLOCK;
                $facts=_facts('busy','bootstrap-busy'); last INSPECT;
            }
            _current($ctx);
            if (!defined($ctx->{logs})) {
                $facts=_facts('unavailable','missing-runtime'); last INSPECT;
            }
            $lock = _in_dir($ctx->{logs},sub { _open_lock_here(0) });
            unless ($lock) { $facts=_facts('unavailable','missing-runtime'); last INSPECT }
            my $free = flock($lock->{fh},LOCK_EX|LOCK_NB);
            _abort('io-error') unless $free || $! == EAGAIN || $! == EWOULDBLOCK;
            my $record=_in_dir($ctx->{logs},sub { _read_record_here() });
            if (!$free) {
                $facts=_facts('busy','locked',defined($record) ? (record=>{%$record}) : ());
            } else {
                _current($ctx);
                _in_dir($ctx->{logs},sub { _verify_lock_here({fh=>$lock->{fh},lock_stat=>$lock->{stat}}) });
                $facts=_facts('unavailable','free',defined($record) ? (record=>{%$record}) : ());
            }
          }
            1;
        };
        $error=$@;
    }
    close($lock->{fh}) if $lock && defined(fileno($lock->{fh}));
    _close_context($ctx);
    return $facts if $ok;
    my $reason = _reason($error,'unsafe-runtime');
    return _refusal($reason);
}

sub assert_owner {
    my ($guard,$phase,$target_context) = @_;
    $phase //= 'write';
    my $state = _auth($guard);
    die "collector owner INVALID_PHASE\n" unless $phase eq 'write' || $phase eq 'batch';
    die "collector owner DRAINING\n" if $phase eq 'batch' && $state->{phase} eq 'draining';
    my $ok = eval {
        _abort('invalid-record') unless $state->{published};
        _current($state->{ctx});
        _in_dir($state->{ctx}{logs},sub { _storage_here($state) });
        1;
    };
    unless ($ok) { _close_state($state,'FENCED'); die "collector owner FENCED\n" }
    if (defined($target_context)) {
        # Validate the guard first: a wrong target cannot conceal lost authority.
        # Target mismatch alone leaves an otherwise valid guard usable.
        my $matches = eval {
            Loomy::RuntimePaths::assert_current($target_context);
            ref($target_context) eq 'HASH' && defined($target_context->{loomy})
                && defined($target_context->{logs})
                && _same_inode($state->{ctx}{ls},$target_context->{ls})
                && _same_inode($state->{ctx}{ds},$target_context->{ds});
        };
        die "collector owner WRONG_RUNTIME\n" unless $matches;
    }
    return 1;
}
# Cheap revalidation for use between full assert_owner checks: fstat of the held
# lock plus lstat of the named lock and the record this owner last wrote. It does
# not re-pin directories or read the record, so call assert_owner at every batch
# or storage boundary and this between events inside a batch.
sub assert_owner_quick {
    my ($guard,$phase) = @_;
    $phase //= 'write';
    my $state = _auth($guard);
    die "collector owner INVALID_PHASE\n" unless $phase eq 'write' || $phase eq 'batch';
    die "collector owner DRAINING\n" if $phase eq 'batch' && $state->{phase} eq 'draining';
    my $ok = eval {
        _abort('invalid-record') unless $state->{published} && $state->{record_stat};
        my @held = stat($state->{fh}); my @named = lstat($state->{lock_path});
        _abort('unsafe-lock') unless _private_file(\@held) && _private_file(\@named)
            && _same_inode($state->{lock_stat},\@held) && _same_inode(\@held,\@named);
        my @record = lstat($state->{record_path});
        _abort('unsafe-record') unless @record && _same_quick($state->{record_stat},\@record);
        1;
    };
    unless ($ok) { _close_state($state,'FENCED'); die "collector owner FENCED\n" }
    return 1;
}
# Fills the diagnostic boot/birth fields that election leaves null on macOS to
# avoid two forks on the latency path. Call once from an idle moment (not from a
# one-shot command). Never affects authority; same epoch; returns 1 or dies like
# assert_owner. A no-op when nothing is pending.
sub enrich_identity {
    my ($guard) = @_;
    assert_owner($guard,'write');
    my $state = _auth($guard);
    return 1 unless delete $state->{identity_pending};
    my $identity = _identity();
    my $next = {%{$state->{record}},map { $_=>$identity->{$_} } qw(host boot birth)};
    return 1 if _record_equal($next,$state->{record});
    my $ok = eval { _write_record($state,$next); 1 };
    unless ($ok) { _close_state($state,'FENCED'); die "collector owner IO_ERROR\n" }
    return 1;
}
sub begin_drain {
    my ($guard) = @_;
    assert_owner($guard);
    my $state = _auth($guard);
    return 1 if $state->{phase} eq 'draining';
    my $next = {%{$state->{record}},state=>'draining'};
    my $ok=eval { _write_record($state,$next); 1 };
    unless ($ok) { _close_state($state,'FENCED'); die "collector owner IO_ERROR\n" }
    $state->{phase}='draining';
    return 1;
}
sub refresh_scope {
    my ($guard) = @_;
    assert_owner($guard,'batch');
    my $state = _auth($guard);
    my ($scope,$ok);
    $ok=eval {
        $scope=_scope_copy(Loomy::RuntimePaths::scope_set($state->{ctx}));
        my $next={%{$state->{record}},scope_revision=>$scope->{revision}};
        _write_record($state,$next) if $scope->{revision} ne $state->{scope}{revision};
        1;
    };
    unless ($ok) { _close_state($state,'FENCED'); die "collector owner FENCED\n" }
    $state->{scope}=$scope;
    return _scope_copy($scope);
}
sub scope_set {
    my ($guard) = @_;
    assert_owner($guard);
    return _scope_copy(_auth($guard)->{scope});
}
sub release {
    my ($guard) = @_;
    assert_owner($guard);
    my $state = _auth($guard);
    my $next = {%{$state->{record}},state=>'released'};
    # Advisory record: the lock release is the authority, so no fsync here. A logs directory the barrier now refuses
    # keeps its record as it is: the lock is dropped without rewriting it.
    my $barred = eval { Loomy::JournalGate::check("$state->{ctx}{root}/.loomy/logs") ? 0 : 1 } // 1;
    my $ok=$barred || eval { _write_record($state,$next,1); 1 };
    unless ($ok) { _close_state($state,'FENCED'); die "collector owner IO_ERROR\n" }
    # Runtime handles close first; the lifetime lock descriptor closes last.
    _close_state($state,'RELEASED');
    return 1;
}
sub after_fork_child {
    for my $state (values %AUTH) {
        _close_state($state,'FORKED') if $state->{pid} != $$;
    }
    return 1;
}
sub _destroy {
    my ($guard) = @_;
    my $id=refaddr($guard); my $state=$AUTH{$id};
    return unless $state && defined($state->{guard}) && refaddr($state->{guard}) == $id;
    if ($state->{pid} != $$) { _close_state($state,'FORKED') }
    elsif (!defined($state->{terminal}) && $state->{published}) { eval { release($guard) }; _close_state($state,'RELEASED') }
    else { _close_state($state,$state->{terminal}//'FENCED') }
    delete $AUTH{$id};
}

package Loomy::CollectorOwner::Guard;
use strict;
use warnings;
sub DESTROY { Loomy::CollectorOwner::_destroy($_[0]) }

1;
