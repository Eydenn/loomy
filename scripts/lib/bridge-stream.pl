# Private execution scratch, provider ownership and bounded content transport.
package Loomy::BridgeStream;
use strict;
use warnings;
use Cwd qw(abs_path);
use Digest::SHA qw(sha256_hex);
use Encode qw(encode decode FB_CROAK FB_QUIET);
use Fcntl qw(:DEFAULT :flock :mode O_NOFOLLOW O_NONBLOCK F_GETFL F_SETFL);
use IO::Handle;
use IO::Select;
use JSON::PP ();
use POSIX qw(uname WNOHANG setpgid SIG_BLOCK SIG_SETMASK);
use Time::HiRes qw(sleep clock_gettime CLOCK_MONOTONIC);
# Timeouts and deadlines never follow the (possibly pinned) wall clock.
sub _mono { return clock_gettime(CLOCK_MONOTONIC) }

our $CHUNK = 65536;
our $ERROR_LIMIT = 65536;
our $CAPTURE_LIMIT = 1048576;
our $KEY_LIMIT = 256;
our $META_LIMIT = 1048576;
our $NODE_LIMIT = 8192;
our $DEPTH_LIMIT = 64;
my $JSON = JSON::PP->new->utf8->canonical;
my @FILES = qw(events last stderr result facts error capture request output before after before-files after-files quiescent run-status operation provider);
my $DIAG = "Execution scratch could not be created safely; delegation not started.\n";
my $HINT = "Hint: TMPDIR, when set, must be a private (0700), local, ACL-free directory outside the project.";
my $LEASE_PREFIX = 'execution-';
# Fixed-size records rewritten in place: a full disk can never leave the marker unwritable
# once the member exists (no truncate, no growth).
my $QUIESCENT = "workers-stopped-and-reaped\n";
my $RUNNING   = "workers-running-----------\n";
my @BLOCKED = qw(INT TERM HUP QUIT ALRM USR1 USR2);
# Cleanup must not be interrupted half way; the signal is delivered afterwards.
sub _block_signals {
    my $set=POSIX::SigSet->new(map { eval {&{"POSIX::SIG$_"}()} } @BLOCKED); my $old=POSIX::SigSet->new;
    POSIX::sigprocmask(SIG_BLOCK,$set,$old); return $old;
}
sub _restore_signals { POSIX::sigprocmask(SIG_SETMASK,$_[0]) if $_[0] }
sub _diagnostic { my ($key,$english)=@_; return ($ENV{"LOOMY_BRIDGE_UI_$key"}//$english)."\n" }

sub _fail { die "unsafe execution scratch\n" }
sub _same_inode { my ($a,$b)=@_; return @$a && @$b && $a->[0]==$b->[0] && $a->[1]==$b->[1] }
sub _idstat { my ($s)=@_; return [@$s[0,1,2,3,4]] }
sub _matches {
    my ($s,$id,$type)=@_;
    return @$s && ref($id) eq 'ARRAY' && @$id==5 && $s->[0]==$id->[0] && $s->[1]==$id->[1]
        && $s->[2]==$id->[2] && ($type eq 'dir' || $s->[3]==$id->[3]) && $s->[4]==$id->[4]
        && $s->[4]==$< && ($s->[2]&07777)==($type eq 'dir' ? 0700 : 0600)
        && ($type eq 'dir' ? S_ISDIR($s->[2]) : S_ISREG($s->[2]) && $s->[3]==1);
}
sub _write {
    my ($h,$bytes)=@_;
    while (length $bytes) {
        my $part=substr($bytes,0,$CHUNK,'');
        my $n=syswrite($h,$part);
        die "execution stream write failed\n" unless defined($n) && $n==length($part);
    }
}
sub _read_chunk {
    my ($h)=@_; my $b=''; my $n=sysread($h,$b,$CHUNK);
    die "execution stream read failed\n" unless defined $n;
    return $n ? $b : undef;
}
sub _close { close($_[0]) or die "execution stream close failed\n" }
sub _bounded_file {
    my ($path,$limit)=@_;
    sysopen my $h,$path,O_RDONLY|O_NOFOLLOW|O_NONBLOCK or _fail();
    my $b=''; while (defined(my $s=_read_chunk($h))) { $b.=$s; _fail() if length($b)>$limit }
    _close($h); return $b;
}
sub _command {
    my ($limit,@args)=@_; my $pid=open my $h,'-|'; _fail() unless defined $pid;
    # TZ is pinned: ps lstart is rendered in local time and must not change with the zone.
    if (!$pid) { $ENV{LC_ALL}='C'; $ENV{TZ}='UTC0'; POSIX::close(9); open STDERR,'>','/dev/null' or POSIX::_exit(1); exec(@args) or POSIX::_exit(1) }
    my $out=''; while (defined(my $b=_read_chunk($h))) { $out.=$b; _fail() if length($out)>$limit }
    my $ok=close($h); return ($ok ? 0 : $? >> 8,$out);
}
sub _machine_id_file {
    my ($path)=@_;
    sysopen my $h,$path,O_RDONLY|O_NOFOLLOW|O_NONBLOCK or do {
        return undef if $!{ENOENT} || $!{ENOTDIR} || $!{EACCES} || $!{EPERM} || $!{ELOOP};
        _fail();
    };
    my $b=''; while (defined(my $s=_read_chunk($h))) { $b.=$s; _fail() if length($b)>256 }
    _close($h);
    # machine-id(5): an empty file or the literal "uninitialized" means no identity yet
    # (container images ship an empty one). That is unavailable, not malformed.
    return undef if $b eq '' || $b =~ /\Auninitialized\n?\z/;
    return $b;
}
# Missing or uninitialized machine-id files give the constant "linux:no-machine-id": boot_id and the pid-namespace
# inode still identify the kernel, and the nodename must not (a hostname change mid-delegation would break the
# owner's own cleanup). A present malformed ID is not identity and refuses.
sub _linux_host {
    my ($nodename,$etc,$dbus)=@_; my $id=defined($etc) ? $etc : $dbus;
    if (defined($id)) { $id =~ s/\n\z//; _fail() unless $id =~ /\A[0-9A-Fa-f]{32}\z/; return 'linux:'.lc($id) }
    return 'linux:no-machine-id';
}
sub _pid_namespace {
    my $namespace=readlink('/proc/self/ns/pid') // _fail();
    _fail() unless $namespace =~ /\Apid:\[[0-9]+\]\z/; return $namespace;
}
sub _machine {
    my (undef,$host)=uname();
    my ($boot,$namespace);
    if ($^O eq 'linux') {
        my $id=_machine_id_file('/etc/machine-id');
        my $fallback=defined($id) ? undef : _machine_id_file('/var/lib/dbus/machine-id');
        $host=_linux_host($host,$id,$fallback);
        $boot=_bounded_file('/proc/sys/kernel/random/boot_id',256); chomp $boot;
        _fail() unless $boot =~ /\A[0-9a-f-]{36}\z/;
        $namespace=_pid_namespace();
    } elsif ($^O eq 'darwin') {
        # The nodename follows the network and a wall-clock derived boot time shifts with a clock step; neither is identity.
        # The boot-session UUID and the kernel host UUID are stable for the whole boot.
        my ($rc,$s)=_command(256,'/usr/sbin/sysctl','-n','kern.bootsessionuuid');
        $s =~ s/\n\z//; _fail() if $rc || $s !~ /\A[0-9A-Fa-f-]{36}\z/; $boot=lc $s;
        ($rc,$s)=_command(256,'/usr/sbin/sysctl','-n','kern.uuid');
        $s =~ s/\n\z//; _fail() if $rc || $s !~ /\A[0-9A-Fa-f-]{36}\z/; $host='darwin:'.lc $s;
        $namespace='darwin-host';
    } else { _fail() }
    return {host=>$host,boot=>$boot,namespace=>$namespace};
}
sub _birth {
    my ($pid)=@_; _fail() unless defined($pid) && $pid =~ /\A[1-9][0-9]{0,9}\z/;
    if ($^O eq 'linux') {
        my $p="/proc/$pid/stat";
        if (!lstat($p)) { return undef if $!{ENOENT}; _fail() }
        my $s=_bounded_file($p,4096);
        _fail() unless $s =~ /\A[0-9]+ \(.*\) (.*)\z/s;
        my @v=split /\s+/,$1;
        _fail() unless @v>19 && $v[19] =~ /\A[0-9]+\z/;
        return "linux:$v[19]";
    }
    my ($rc,$s)=_command(4096,'/bin/ps','-p',$pid,'-o','lstart=');
    $s =~ s/^\s+|\s+$//g;
    if ($rc || !length $s) { return undef if !kill(0,$pid) && $!{ESRCH} && !length($s); _fail() }
    _fail() unless $s =~ /\A[A-Z][a-z]{2} [A-Z][a-z]{2}\s+[0-9]{1,2} [0-9]{2}:[0-9]{2}:[0-9]{2} [0-9]{4}\z/;
    return "darwin:$s";
}
sub _valid_birth { return defined($_[0]) && !ref($_[0]) && $_[0] =~ /\A(?:linux:[0-9]+|darwin:[A-Za-z0-9 :]{24,32})\z/ }
sub _under { return $_[0] eq $_[1] || index($_[0],"$_[1]/")==0 }
sub _chain {
    my ($path,$canonical)=@_; my $p='';
    for my $c (split m{/+},$path) {
        next unless length $c; _fail() if $c eq '.' || $c eq '..'; $p.="/$c";
        my @s=lstat($p); _fail() unless @s;
        if (S_ISLNK($s[2])) {
            _fail() unless !$canonical && $s[4]==0 && ($p eq '/tmp' || $p eq '/var');
            next;
        }
        _fail() unless S_ISDIR($s[2]) && ($s[4]==0 || $s[4]==$<);
        my $sticky=$s[4]==0 && ($s[2]&01000) && (abs_path($p)//'') eq (abs_path('/tmp')//'');
        _fail() if ($s[2]&0022) && !$sticky;
    }
}
# Pure helpers for the base-directory policy (unit-tested with synthetic mount tables).
# A scratch base on a network or sync filesystem would leave raw provider output off this host.
sub _mount_is_local {
    my ($real,$table)=@_; my ($best,$flags)=(-1,'');
    for my $line (split /\n/,$table) {
        next unless $line =~ /\A.* on (\/.*) \(([^)]*)\)\z/;
        my ($point,$f)=($1,$2);
        next unless $point eq '/' || _under($real,$point);
        if (length($point)>$best) { $best=length($point); $flags=$f }
    }
    return 0 if $best<0;
    return scalar grep { $_ eq 'local' } map { s/\A\s+|\s+\z//gr } split /,/,$flags;
}
sub _fstype_is_local { return $_[0] =~ /\A(?:ext[234]|ext2\/ext3|xfs|btrfs|tmpfs|ramfs|zfs|f2fs|overlay|overlayfs|bcachefs)\z/ ? 1 : 0 }
sub _acl_listing { return $_[0] =~ /^[ \t]+[0-9]+: /m ? 1 : 0 }
sub _local_filesystem {
    my ($real)=@_;
    if ($^O eq 'darwin') { my ($rc,$t)=_command(262144,'/sbin/mount'); _fail() if $rc; return _mount_is_local($real,$t) }
    if ($^O eq 'linux') { my ($rc,$t)=_command(256,'/usr/bin/stat','-f','-c','%T',$real); _fail() if $rc; $t =~ s/\n\z//; return _fstype_is_local($t) }
    _fail();
}
sub _has_acl {
    my ($real)=@_;
    if ($^O eq 'darwin') { my ($rc,$t)=_command(65536,'/bin/ls','-lde',$real); _fail() if $rc; return _acl_listing($t) }
    my ($rc,$t)=_command(4096,'/bin/ls','-ld',$real); _fail() if $rc; return $t =~ /\A\S{10}\+/ ? 1 : 0;
}
sub _account_home {
    my @pw=getpwuid($<); _fail() unless @pw && defined($pw[7]) && $pw[7] =~ m{\A/};
    return $pw[7];
}
sub _home_sync_names {
    my ($home)=@_; opendir my $d,$home or _fail(); my @names;
    while (defined(my $n=readdir($d))) {
        push @names,$n if $n =~ /\A(?:OneDrive[^\/\x00-\x1f\x7f]*|Google Drive[^\/\x00-\x1f\x7f]*)\z/;
    }
    closedir($d) or _fail(); return @names;
}
sub _icloud_xattr_listing {
    my ($listing)=@_;
    return $listing =~ /^com\.apple\.(?:icloud(?:\.|$)|CloudDocs(?:\.|$)|fileprovider(?:\.|$))/im ? 1 : 0;
}
sub _icloud_directory {
    my ($path)=@_; my $target=readlink($path);
    return 1 if defined($target) && $target =~ m{(?:\A|/)Library/Mobile Documents(?:/|\z)};
    return 0 unless $^O eq 'darwin';
    my ($rc,$listing)=_command(65536,'/usr/bin/xattr',$path); _fail() if $rc;
    return _icloud_xattr_listing($listing);
}
# The callbacks keep the home-directory policy testable without reading a user's cloud roots.
sub _sync_path_blocked {
    my ($real,$home,$resolve,$list_home,$icloud)=@_;
    my @roots=('Library/Mobile Documents','Library/CloudStorage','Nextcloud','Sync','Box','pCloudDrive','Dropbox','OneDrive','Google Drive');
    push @roots,grep { /\A(?:OneDrive[^\/\x00-\x1f\x7f]*|Google Drive[^\/\x00-\x1f\x7f]*)\z/ } $list_home->($home);
    for my $p (@roots) { my $r=$resolve->("$home/$p"); return 1 if defined($r) && _under($real,$r) }
    for my $p ('Desktop','Documents') {
        my $path="$home/$p"; my $r=$resolve->($path);
        return 1 if defined($r) && _under($real,$r) && $icloud->($path);
    }
    return 0;
}
# An inherited TMPDIR naming the shared system temp root itself (root-owned, sticky; /tmp or a
# link to it) is no private base, but it is not a request for another location either: it
# selects the platform default below, whose Linux form is already a verified child of /tmp.
sub _system_temp {
    my ($value,$tmp)=@_; my @v=stat($value); my @t=stat($tmp);
    return @v && @t && S_ISDIR($t[2]) && $t[4]==0 && ($t[2]&01000) && _same_inode(\@v,\@t) ? 1 : 0;
}
# Platform default when TMPDIR is unset. $tmp and $os are test seams (the system root and $^O).
sub _default_base {
    my ($os,$tmp)=@_; my $base;
    if ($os eq 'darwin') {
        my ($rc,$s)=_command(4096,'/usr/bin/getconf','DARWIN_USER_TEMP_DIR'); _fail() if $rc;
        $s =~ s/\n\z//; $base=$s;
    } elsif ($os eq 'linux') {
        my $x=$ENV{XDG_RUNTIME_DIR}//''; my @x=length($x) && $x =~ m{\A/} ? lstat($x) : ();
        if (@x && S_ISDIR($x[2]) && $x[4]==$< && ($x[2]&07777)==0700) { $base=$x }
        else {
            # Never reused blindly: _base re-checks it with lstat (directory, ours, 0700, no link).
            $base="$tmp/loomy-$<";
            unless (lstat($base)) { my $u=umask 0077; my $ok=mkdir($base,0700); umask $u; _fail() unless $ok }
        }
    } else { _fail() }
    return $base;
}
sub _base {
    my ($root,$tmp,$os)=@_; $root=abs_path($root)//_fail(); $tmp//='/tmp'; $os//=$^O;
    _fail() if $root =~ /[\x00-\x1f\x7f]/;
    my $base;
    if (exists $ENV{TMPDIR} && !_system_temp($ENV{TMPDIR},$tmp)) { $base=$ENV{TMPDIR}; _fail() unless length $base }
    else { $base=_default_base($os,$tmp) }
    _fail() unless defined($base) && $base =~ m{\A/} && $base !~ /[\x00-\x1f\x7f]/;
    $base =~ s{/+\z}{}; _fail() unless length $base;
    _chain($base,0);
    my @s=lstat($base); _fail() unless @s && S_ISDIR($s[2]) && $s[4]==$< && ($s[2]&07777)==0700;
    my $real=abs_path($base)//_fail(); _chain($real,1);
    _fail() if _under($real,$root);
    _fail() unless _local_filesystem($real);
    _fail() if _has_acl($real);
    # Read-only policy is the sole identity/policy reader. It cannot create or repair state.
    my $lib=abs_path(__FILE__); $lib =~ s{/[^/]+$}{};
    require "$lib/content-policy.pl";
    my $snapshot=Loomy::ContentPolicy::policy_snapshot($root);
    _fail() unless ref($snapshot) eq 'HASH';
    for my $p ("$root/.loomy", "$root/.loomy/logs") {
        my $r=abs_path($p); _fail() if defined($r) && _under($real,$r);
    }
    # Account identity, never an inherited HOME value, selects the excluded sync roots.
    _fail() if _sync_path_blocked($real,_account_home(),sub {abs_path($_[0])},\&_home_sync_names,\&_icloud_directory);
    sysopen my $h,$real,O_RDONLY|O_NOFOLLOW|O_NONBLOCK or _fail();
    my @f=stat($h); _fail() unless _same_inode(\@s,\@f) && _matches(\@f,_idstat(\@s),'dir');
    return ($real,$h,_idstat(\@f),$root);
}
sub _check_dir {
    my ($path,$id)=@_; my @s=lstat($path); _fail() unless _matches(\@s,$id,'dir');
    _chain($path,1); return 1;
}
sub _open_member {
    my ($ctx,$name,$write,$keep)=@_;
    _fail() unless exists $ctx->{meta}{files}{$name};
    _check_dir($ctx->{dir},$ctx->{meta}{directory});
    my $p="$ctx->{dir}/$name"; my @s=lstat($p); my $id=$ctx->{meta}{files}{$name};
    _fail() unless _matches(\@s,$id,'file');
    sysopen my $h,$p,($write ? O_RDWR : O_RDONLY)|O_NOFOLLOW|O_NONBLOCK or _fail();
    my @f=stat($h); _fail() unless _matches(\@f,$id,'file');
    if ($write && !$keep) { truncate($h,0) && seek($h,0,0) or _fail() }
    return $h;
}
sub _finish_member {
    my ($ctx,$name,$h)=@_; my @s=stat($h); _fail() unless _matches(\@s,$ctx->{meta}{files}{$name},'file');
    _close($h); _check_dir($ctx->{dir},$ctx->{meta}{directory});
    @s=lstat("$ctx->{dir}/$name"); _fail() unless _matches(\@s,$ctx->{meta}{files}{$name},'file');
}
sub _metadata {
    my ($dir,$live)=@_; _fail() unless defined($dir) && $dir =~ m{\A/} && $dir !~ /[\x00-\x1f\x7f]/;
    my $real=abs_path($dir)//_fail(); _fail() unless $real eq $dir; _chain($real,1);
    my @d=lstat($real); _fail() unless @d && S_ISDIR($d[2]) && $d[4]==$< && ($d[2]&07777)==0700;
    sysopen my $lock,"$real/lock",O_RDONLY|O_NOFOLLOW|O_NONBLOCK or _fail();
    my @ls=lstat("$real/lock"); my @lf=stat($lock);
    _fail() unless _same_inode(\@ls,\@lf) && S_ISREG($lf[2]) && $lf[4]==$< && $lf[3]==1 && ($lf[2]&07777)==0600;
    my $header=''; while (defined(my $b=_read_chunk($lock))) { $header.=$b; _fail() if length($header)>4096 }
    my $att=eval {$JSON->decode($header)}; _fail() unless ref($att) eq 'HASH' && ref($att->{metadata}) eq 'ARRAY' && ($att->{sha256}//'') =~ /\A[0-9a-f]{64}\z/;
    my @ms=lstat("$real/metadata"); _fail() unless _matches(\@ms,$att->{metadata},'file');
    sysopen my $mh,"$real/metadata",O_RDONLY|O_NOFOLLOW|O_NONBLOCK or _fail();
    my @mf=stat($mh); _fail() unless _matches(\@mf,$att->{metadata},'file');
    my $raw=''; while (defined(my $b=_read_chunk($mh))) { $raw.=$b; _fail() if length($raw)>16384 } _close($mh);
    _fail() unless sha256_hex($raw) eq $att->{sha256};
    my $m=eval {$JSON->decode($raw)}; _fail() unless ref($m) eq 'HASH' && ($m->{version}//0)==2 && ($m->{uid}//-1)==$<
        && _valid_birth($m->{birth}) && _valid_birth($m->{sponsor_birth}) && ref($m->{files}) eq 'HASH'
        && keys(%{$m->{files}})==@FILES && !grep {!exists($m->{files}{$_})} @FILES;
    _fail() unless _matches(\@d,$m->{directory},'dir') && _matches(\@lf,$m->{lock},'file');
    _check_dir($m->{base},$m->{base_identity});
    my $machine=_machine();
    for (qw(host boot namespace)) { _fail() unless defined($m->{$_}) && $m->{$_} eq $machine->{$_} }
    for (qw(pid sponsor)) { _fail() unless defined($m->{$_}) && $m->{$_} =~ /\A[1-9][0-9]{0,9}\z/ }
    _fail() unless $m->{pid}==$m->{sponsor} && $m->{birth} eq $m->{sponsor_birth};
    if ($live) {
        _fail() unless (_birth($m->{pid})//'') eq $m->{birth} && (_birth($m->{sponsor})//'') eq $m->{sponsor_birth};
        if (flock($lock,LOCK_EX|LOCK_NB)) { flock($lock,LOCK_UN); _fail() }
        _fail() unless $!{EWOULDBLOCK} || $!{EAGAIN};
    }
    return {dir=>$real,meta=>$m,lock=>$lock,metadata_identity=>$att->{metadata}};
}
sub _inherited_lock {
    my ($ctx)=@_;
    # Duplication retains the shell's open file description. Never unlock it:
    # closing this duplicate leaves the lifetime lock on the shell's FD 9.
    open my $owner,'+<&9' or _fail();
    my @s=stat($owner); _fail() unless _matches(\@s,$ctx->{meta}{lock},'file');
    flock($owner,LOCK_EX|LOCK_NB) or _fail();
    my @after=lstat("$ctx->{dir}/lock"); _fail() unless _matches(\@after,$ctx->{meta}{lock},'file');
    return $owner;
}
sub _owned_context {
    my ($dir)=@_; my $ctx=_metadata($dir,1);
    $ctx->{owner_lock}=_inherited_lock($ctx); return $ctx;
}
sub _operation_lock {
    my ($ctx)=@_; my $h=_open_member($ctx,'operation',0);
    flock($h,LOCK_EX|LOCK_NB) or _fail(); return $h;
}
sub _quiescent {
    my ($ctx)=@_; my $h=_open_member($ctx,'quiescent',0);
    my $b=_read_chunk($h)//''; _fail() if defined(_read_chunk($h));
    _finish_member($ctx,'quiescent',$h); _fail() unless $b eq $QUIESCENT || $b eq $RUNNING;
    return $b eq $QUIESCENT;
}
sub _set_quiescent {
    # Same-length rewrite in place: never truncates, never allocates, so it works on a full disk.
    my ($ctx,$value)=@_; my $h=_open_member($ctx,'quiescent',1,1);
    sysseek($h,0,0) or _fail(); _write($h,$value ? $QUIESCENT : $RUNNING); _finish_member($ctx,'quiescent',$h);
}
sub _tree_cleanup {
    my ($path,$top,$verify)=@_; my @s=lstat($path); _fail() unless @s && $s[4]==$<;
    if (S_ISDIR($s[2])) {
        _fail() unless ($s[2]&07777)==0700;
        sysopen my $dh,$path,O_RDONLY|O_NOFOLLOW|O_NONBLOCK or _fail(); my @f=stat($dh); _fail() unless _same_inode(\@s,\@f);
        sysopen my $cwd,'.',O_RDONLY or _fail(); chdir($dh) or _fail();
        if ($top && !$verify) {
            # Keep recovery evidence until all provider-created and raw members have been removed.
            for my $n ('config',@FILES,'metadata','lock') { _tree_cleanup($n,0,0) if lstat($n) }
        } else {
            opendir my $d,'.' or _fail();
            while (defined(my $n=readdir($d))) { next if $n eq '.' || $n eq '..'; _tree_cleanup($n,0,$verify) }
            closedir($d) or _fail();
        }
        chdir($cwd) or _fail(); _close($cwd);
        my @after=lstat($path); _fail() unless _same_inode(\@s,\@after);
        _close($dh); rmdir($path) or _fail() unless $verify;
    } else {
        _fail() unless S_ISREG($s[2]) && $s[3]==1 && ($s[2]&07777)==0600;
        sysopen my $h,$path,O_RDONLY|O_NOFOLLOW|O_NONBLOCK or _fail(); my @f=stat($h); _fail() unless _same_inode(\@s,\@f);
        my @after=lstat($path); _fail() unless _same_inode(\@s,\@after); unlink($path) or _fail() unless $verify; _close($h);
    }
}
sub _cleanup {
    my ($ctx,$stale)=@_; my $old=_block_signals(); my $ok=eval {_cleanup_locked($ctx,$stale); 1}; my $error=$@;
    _restore_signals($old); die $error unless $ok; return 1;
}
sub _cleanup_locked {
    my ($ctx,$stale)=@_; _check_dir($ctx->{dir},$ctx->{meta}{directory});
    _check_dir($ctx->{meta}{base},$ctx->{meta}{base_identity});
    for my $n (@FILES) { my @s=lstat("$ctx->{dir}/$n"); next if $stale && !@s; _fail() unless _matches(\@s,$ctx->{meta}{files}{$n},'file') }
    my @s=lstat("$ctx->{dir}/metadata"); _fail() unless _matches(\@s,$ctx->{metadata_identity},'file');
    @s=lstat("$ctx->{dir}/lock"); _fail() unless _matches(\@s,$ctx->{meta}{lock},'file');
    # Provider-created config is restricted to the separately pinned private directory.
    @s=lstat("$ctx->{dir}/config"); _fail() unless ($stale && !@s) || _matches(\@s,$ctx->{meta}{config},'dir');
    my %allowed=map {$_=>1} (@FILES,qw(metadata lock config));
    opendir my $members,$ctx->{dir} or _fail();
    while (defined(my $n=readdir($members))) { next if $n eq '.' || $n eq '..'; _fail() unless $allowed{$n} }
    closedir($members) or _fail();
    sysopen my $base,$ctx->{meta}{base},O_RDONLY|O_NOFOLLOW|O_NONBLOCK or _fail();
    my @bs=stat($base); _fail() unless _matches(\@bs,$ctx->{meta}{base_identity},'dir');
    sysopen my $cwd,'.',O_RDONLY or _fail(); chdir($base) or _fail();
    my ($leaf)=$ctx->{dir}=~m{/([^/]+)\z};
    _tree_cleanup($leaf,1,1); _tree_cleanup($leaf,1,0);
    chdir($cwd) or _fail(); _close($cwd); _close($base);
}
# The starting record precedes RUNNING and fork; it is never evidence that workers are gone.
# The helper records the provider leader (also its process-group ID) before releasing exec. A cleaner
# trusts "no workers" only when the group is proven gone: ESRCH on the group, or a leader whose
# start time differs (a group ID cannot be reused while any member exists).
sub _provider_starting {
    my ($ctx)=@_; my $h=_open_member($ctx,'provider',1);
    _write($h,$JSON->encode({version=>1,state=>'starting'})); _finish_member($ctx,'provider',$h);
}
sub _provider_record_started {
    my ($ctx,$pid,$watchdog)=@_; my $birth=eval {_birth($pid)};
    my $h=_open_member($ctx,'provider',1);
    _write($h,$JSON->encode({version=>1,state=>'running',pid=>0+$pid,pgid=>0+$pid,watchdog=>0+$watchdog,birth=>$birth}));
    _finish_member($ctx,'provider',$h);
}
sub _provider_record {
    my ($ctx)=@_; my $h=_open_member($ctx,'provider',0); my $b='';
    while (defined(my $c=_read_chunk($h))) { $b.=$c; _fail() if length($b)>4096 }
    _finish_member($ctx,'provider',$h); return undef unless length $b;
    my $r=eval {$JSON->decode($b)};
    return $r if ref($r) eq 'HASH' && ($r->{version}//0)==1 && ($r->{state}//'') eq 'starting' && keys(%$r)==2;
    _fail() unless ref($r) eq 'HASH' && defined($r->{pid}) && $r->{pid} =~ /\A[1-9][0-9]{0,9}\z/
        && defined($r->{pgid}) && $r->{pgid} =~ /\A[1-9][0-9]{0,9}\z/ && (!defined($r->{birth}) || _valid_birth($r->{birth}));
    return $r;
}
sub _provider_gone {
    my ($r)=@_; return 0 unless ref($r) eq 'HASH' && ($r->{state}//'running') eq 'running'
        && defined($r->{pid}) && defined($r->{pgid});
    if (!kill(0,-$r->{pgid})) { return 1 if $!{ESRCH}; die "provider process group could not be verified\n" }
    my $now=_birth($r->{pid});
    return 1 if defined($now) && defined($r->{birth}) && $now ne $r->{birth};
    return 0;
}
sub _prove_quiescent {
    my ($ctx,$wait)=@_; return 1 if _quiescent($ctx);
    my $record=_provider_record($ctx); my $until=_mono()+$wait;
    while (1) {
        if (_provider_gone($record)) { _set_quiescent($ctx,1); return 1 }
        return 0 if _mono()>=$until; sleep 0.1;
    }
}
sub _stale_quiescent {
    my ($ctx)=@_; return 1 unless lstat("$ctx->{dir}/quiescent");   # deletion starts only after the proof
    return _prove_quiescent($ctx,0);
}
# A directory left half-created or half-deleted by a dead process: no verifiable metadata, only known
# member names, and a lifetime lock nobody holds (a live creator holds it from its first moment).
sub _residue {
    my ($base,$leaf)=@_; my $path="$base/$leaf"; my @s=lstat($path);
    return 0 unless @s && S_ISDIR($s[2]) && $s[4]==$< && ($s[2]&07777)==0700;
    opendir my $d,$path or return 0; my @names=grep { $_ ne '.' && $_ ne '..' } readdir($d); closedir($d);
    my %allowed=map {$_=>1} (@FILES,qw(metadata lock config));
    return 0 if grep { !$allowed{$_} || $_ eq 'metadata' } @names;
    if (@names) {
        return 0 unless grep { $_ eq 'lock' } @names;
        sysopen my $l,"$path/lock",O_RDONLY|O_NOFOLLOW|O_NONBLOCK or return 0;
        my @ls=lstat("$path/lock"); my @lf=stat($l);
        return 0 unless _same_inode(\@ls,\@lf) && S_ISREG($lf[2]) && $lf[4]==$< && $lf[3]==1 && ($lf[2]&07777)==0600;
        return 0 unless flock($l,LOCK_EX|LOCK_NB);
    } else { return 0 if time-$s[9]<60 }
    my $old=_block_signals(); my $ok=eval {
        sysopen my $b,$base,O_RDONLY|O_NOFOLLOW|O_NONBLOCK or _fail(); sysopen my $cwd,'.',O_RDONLY or _fail();
        chdir($b) or _fail(); my $done=eval {_tree_cleanup($leaf,1,0); 1}; chdir($cwd) or _fail(); die $@ unless $done; 1;
    };
    _restore_signals($old); return $ok ? 1 : 0;
}
sub _reap {
    my ($base)=@_; opendir my $d,$base or _fail(); my $reported=0;
    while (defined(my $n=readdir($d))) {
        next unless $n =~ /\A\Q$LEASE_PREFIX\E[0-9a-f]{32}\z/;
        my $ctx=eval {_metadata("$base/$n",0)};
        if (!$ctx) { $reported=1 unless _residue($base,$n); next }
        unless (flock($ctx->{lock},LOCK_EX|LOCK_NB)) { next }
        # A live sponsor is never reaped during the unlocked create/claim handoff.
        # Any existing PID is skipped, including reuse; a birth mismatch is not death.
        my ($owner,$verified); $verified=eval {$owner=_birth($ctx->{meta}{pid}); 1};
        if (!$verified) { $reported=1; next }
        if (defined($owner)) { $reported=1 if $owner ne $ctx->{meta}{birth}; next }
        # A dead owner alone says nothing about reparented provider workers.
        my $q=eval {_stale_quiescent($ctx)};
        unless ($q) { $reported=1; next }
        eval {_cleanup($ctx,1);1} or $reported=1;
    }
    closedir($d) or _fail();
    print STDERR _diagnostic('LEFT','Unverifiable execution scratch was left untouched.') if $reported;
}
sub create {
    my ($root,$sponsor)=@_; local $SIG{PIPE}='IGNORE'; local $SIG{XFSZ}='IGNORE';
    my $machine=_machine(); my $sb=_birth($sponsor)//_fail();
    my ($base,$bh,$bid,$realroot)=_base($root); _reap($base);
    sysopen my $random,'/dev/urandom',O_RDONLY|O_NOFOLLOW or _fail(); my $r='';
    my $n=sysread($random,$r,16); _close($random); _fail() unless defined($n) && $n==16;
    my $dir="$base/$LEASE_PREFIX".unpack('H*',$r);
    _check_dir($base,$bid); my $u=umask 0077; my $made=mkdir($dir,0700); umask $u; _fail() unless $made;
    my (@ds,$lock,%ids,$config); my $ctx; my $creation_mask=umask 0077; my $ok=eval {
        @ds=lstat($dir); _fail() unless S_ISDIR($ds[2]) && $ds[4]==$< && ($ds[2]&07777)==0700;
        sysopen $lock,"$dir/lock",O_RDWR|O_CREAT|O_EXCL|O_NOFOLLOW,0600 or _fail(); flock($lock,LOCK_EX|LOCK_NB) or _fail();
        for my $name (@FILES) { sysopen my $h,"$dir/$name",O_RDWR|O_CREAT|O_EXCL|O_NOFOLLOW,0600 or _fail(); my @s=stat($h); $ids{$name}=_idstat(\@s); _close($h) }
        mkdir("$dir/config",0700) or _fail(); my @cs=lstat("$dir/config");
        my @ls=stat($lock); my $meta={version=>2,uid=>$<,pid=>0+$sponsor,birth=>$sb,sponsor=>0+$sponsor,sponsor_birth=>$sb,
            %$machine,root=>$realroot,base=>$base,base_identity=>$bid,directory=>_idstat(\@ds),lock=>_idstat(\@ls),config=>_idstat(\@cs),files=>\%ids};
        # Publish metadata only after the never-started proof is complete. A valid lease
        # cannot contain the empty initial quiescence marker left by an interrupted create.
        $ctx={dir=>$dir,meta=>$meta,lock=>$lock};
        _set_quiescent($ctx,1);
        my $initial=_open_member($ctx,'run-status',1);
        _write($initial,$JSON->encode({version=>1,state=>'new',transport_ok=>JSON::PP::true,
            quiescent=>JSON::PP::true,provider_status=>undef,reason=>'not-started'}));
        _finish_member($ctx,'run-status',$initial);
        sysopen my $mh,"$dir/metadata",O_RDWR|O_CREAT|O_EXCL|O_NOFOLLOW,0600 or _fail(); my @ms=stat($mh);
        my $raw=$JSON->encode($meta); _write($mh,$raw); _close($mh);
        _write($lock,$JSON->encode({metadata=>_idstat(\@ms),sha256=>sha256_hex($raw)}));
        $ctx->{metadata_identity}=_idstat(\@ms);
        _check_dir($base,$bid); _check_dir($dir,$meta->{directory});
        1;
    };
    umask $creation_mask;
    if (!$ok) { die $DIAG }
    # This short transaction stores no provider content. The sponsor is already
    # pinned in metadata, so the next creator skips it before claim takes FD 9.
    _write(\*STDOUT,"$dir\n");
    _close(\*STDOUT); _close($lock); _close($bh); return 0;
}

# NUL argv is an existing public provider protocol. A finite argv bound prevents
# malformed input from turning this small control parser into an unbounded spool.
sub _arguments {
    my @args; my $pending=''; my $bytes=0;
    while (defined(my $b=_read_chunk(\*STDIN))) {
        $bytes+=length($b); _fail() if $bytes>16777216;
        $pending.=$b;
        while ((my $end=index($pending,"\0"))>=0) {
            push @args,substr($pending,0,$end,''); substr($pending,0,1,'');
            _fail() if @args>8192;
        }
    }
    _fail() if length($pending) || !@args || !length($args[0]);
    return \@args;
}
sub _group_alive {
    my ($pid)=@_; return 1 if kill(0,-$pid); return 0 if $!{ESRCH};
    die "provider process group could not be verified\n";
}
sub _signal_group {
    my ($signal,$pid)=@_;
    # The direct PID also covers the brief pre-setpgid fork interval.
    kill($signal,-$pid); kill($signal,$pid);
}
sub _wait_child {
    my ($pid,$block)=@_;
    while (1) {
        my $got=waitpid($pid,$block ? 0 : WNOHANG);
        return undef if $got==0;
        return $? if $got==$pid;
        next if $got<0 && $!{EINTR};
        die "provider process could not be reaped\n";
    }
}
sub _provider_environment {
    my ($scratch)=@_;
    delete @ENV{qw(LOOMY_CLI_MANAGED LOOMY_CLI_BRIDGE_CHECKED LOOMY_CLI_ID
        LOOMY_CLI_SESSION_ID LOOMY_EVENT_PARENT_ID LOOMY_CLI_DETACHED
        LOOMY_CLI_OUTPUT_DIR LOOMY_BRIDGE_LINK_FILE LOOMY_RESUME_DESCRIPTOR
        LOOMY_FAILOVER_FROM LOOMY_TASK_REF TMP TEMP TASK PROMPT)};
    # Bridge-internal UI strings and shell scratch variables are not provider input.
    delete $ENV{$_} for grep { /\ALOOMY_BRIDGE_UI_/ } keys %ENV;
    # A delegated session is never a lead: context hooks and the shell hook stay silent.
    $ENV{LOOMY_DELEGATION}='1';
    # The provider gets the user's original TMPDIR (when it had one), never the private scratch.
    my $t=delete $ENV{LOOMY_PROVIDER_TMPDIR};
    $ENV{TMPDIR}=$t if defined($t) && $t =~ m{\A/} && $t !~ /[\x00-\x1f\x7f]/;
    delete $ENV{TMPDIR} if defined($scratch) && defined($ENV{TMPDIR}) && _under($ENV{TMPDIR},$scratch);
}
# Lives in the provider's process group. It holds the read end of a pipe whose only writer is the
# helper: EOF without a disarm byte means the helper died (SIGKILL, crash), so the group is stopped.
sub _watchdog {
    my ($life,$pid)=@_; my $keep=fileno($life);
    $SIG{$_}='IGNORE' for qw(HUP INT QUIT PIPE TERM ALRM USR1 USR2 XFSZ CHLD);
    setpgid(0,$pid) or setpgid(0,0);
    for my $fd (3..255) { POSIX::close($fd) unless $fd==$keep }
    open STDIN,'<','/dev/null'; open STDOUT,'>','/dev/null'; open STDERR,'>','/dev/null';
    while (1) {
        my $b=''; my $n=sysread($life,$b,1);
        if (!defined($n)) { next if $!{EINTR}; last }
        last unless $n;
        POSIX::_exit(0) if $b eq 'D';
    }
    kill('TERM',-$pid); my $until=_mono()+2;
    while (_mono()<$until && kill(0,$pid)) { select(undef,undef,undef,0.05) }
    kill('KILL',-$pid); POSIX::_exit(0);
}
sub _link_observer {
    my ($family)=@_; return sub {} unless $family eq 'codex' && length($ENV{LOOMY_BRIDGE_LINK_FILE}//'');
    my ($file,$parent,$attempt)=@ENV{qw(LOOMY_BRIDGE_LINK_FILE LOOMY_PARENT_ID LOOMY_ATTEMPT)};
    my $lib=abs_path(__FILE__); $lib =~ s{/[^/]+$}{/live-state.pl}; require $lib;
    my ($frame,$oversize,$sid)=('',0,''); my %seen;
    my $emit=sub {
        my ($id,$ancestor)=@_; return unless defined($id) && !ref($id) && $id =~ /\A[A-Za-z0-9_.:-]{1,100}\z/;
        $ancestor='' unless defined($ancestor) && !ref($ancestor) && $ancestor =~ /\A[A-Za-z0-9_.:-]{0,100}\z/;
        return if $seen{$id} || keys(%seen)>=8192; $seen{$id}=1;
        eval {Loomy::LiveState::journal_append($file,{type=>'bridge_link',schema=>2,tool=>'codex',session=>$id,
            session_key=>"codex:$id",parent_delegation=>$parent//'',attempt_id=>$attempt//'',
            parent_session=>$ancestor,evidence=>'exec-json'})};
        warn "journal link skipped; relay continues\n" if $@;
    };
    my $observe=sub {
        my ($line)=@_; my $e=eval {$JSON->decode($line)}; return unless ref($e) eq 'HASH';
        if (($e->{type}//'') eq 'thread.started' && defined($e->{thread_id}) && !ref($e->{thread_id})
            && $e->{thread_id} =~ /\A[A-Za-z0-9_.:-]{1,100}\z/) { $sid=$e->{thread_id}; $emit->($sid,'') }
        my $item=$e->{item}; return unless ref($item) eq 'HASH' && ($item->{type}//'') eq 'collab_tool_call'
            && ($item->{tool}//'') eq 'spawn_agent' && ref($item->{receiver_thread_ids}) eq 'ARRAY';
        $emit->($_,$item->{sender_thread_id}//$sid) for @{$item->{receiver_thread_ids}};
    };
    return sub {
        my ($chunk,$final)=@_; my $offset=0; my $n=length($chunk);
        while ($offset<$n) {
            my $end=index($chunk,"\n",$offset); my $length=$end<0 ? $n-$offset : $end-$offset+1;
            if (!$oversize) {
                if (length($frame)+$length>$META_LIMIT) { $frame=''; $oversize=1 }
                else { $frame.=substr($chunk,$offset,$length) }
            }
            $offset+=$length;
            if ($end>=0) { $observe->($frame) unless $oversize; $frame=''; $oversize=0 }
        }
        $observe->($frame) if $final && !$oversize && length($frame);
    };
}

# Exactly one helper owns fork/exec, both pipes, checked consumers and waitpid.
# Signal handlers only set state; all termination and reaping happens here.
sub _transport {
    my ($args,$stdout,$stderr,$alive,$timeout,$scratch,$on_start,$may_have_workers)=@_;
    my ($pending,$interrupt)=(0,0); my %numbers=(HUP=>1,INT=>2,QUIT=>3,USR1=>10,USR2=>12,ALRM=>14,TERM=>15);
    if ($^O eq 'darwin') { @numbers{qw(USR1 USR2)}=(30,31) }
    local $SIG{PIPE}='IGNORE'; local $SIG{XFSZ}='IGNORE';
    local @SIG{keys %numbers};
    for my $name (keys %numbers) { $SIG{$name}=sub { $pending=$numbers{$name} unless $pending; $interrupt=$pending } }
    die "provider sponsor could not be verified\n" if $alive && !$alive->();
    pipe(my $out_r,my $out_w) or die "provider pipe could not be created\n";
    pipe(my $err_r,my $err_w) or die "provider pipe could not be created\n";
    pipe(my $life_r,my $life_w) or die "provider pipe could not be created\n";
    pipe(my $start_r,my $start_w) or die "provider pipe could not be created\n";
    my %transport_fd=map {fileno($_)=>1} ($out_r,$out_w,$err_r,$err_w,$life_r,$life_w,$start_r,$start_w);
    $$may_have_workers=1 if $may_have_workers;
    my $pid=fork();
    if (!defined($pid)) { $$may_have_workers=0 if $may_have_workers; die "provider process could not be started\n" }
    if (!$pid) {
        $SIG{$_}='DEFAULT' for keys %numbers;
        # Probe mode has no owner on FD 9, so a new pipe may legitimately occupy it.
        POSIX::close(9) unless $transport_fd{9}; _provider_environment($scratch); umask 0077;
        close($out_r); close($err_r); close($life_r); close($life_w); close($start_w);
        open STDIN,'<','/dev/null' or POSIX::_exit(127);
        open STDOUT,'>&',$out_w or POSIX::_exit(127);
        open STDERR,'>&',$err_w or POSIX::_exit(127);
        close($out_w); close($err_w);
        setpgid(0,0)==0 or POSIX::_exit(127);
        # Before this byte, a helper crash closes the gate and exec cannot occur.
        # After it, the persisted leader and its watchdog cover the provider group.
        my ($go,$n)=('',undef);
        while (1) { $n=sysread($start_r,$go,1); last if defined($n) || !$!{EINTR} }
        close($start_r); POSIX::_exit(127) unless defined($n) && $n==1 && $go eq 'S';
        exec {$args->[0]} @$args or POSIX::_exit(127);
    }
    close($out_w); close($err_w); close($start_r);
    # The child also calls setpgid before exec, covering either side of the race.
    setpgid($pid,$pid);
    my $wd=fork();
    if (!defined($wd)) {
        close($start_w); _signal_group('KILL',$pid); waitpid($pid,0);
        $$may_have_workers=0 if $may_have_workers && eval {!_group_alive($pid)};
        die "provider watchdog could not be started\n";
    }
    if (!$wd) { close($out_r); close($err_r); close($life_w); close($start_w); _watchdog($life_r,$pid) }
    close($life_r);
    my $disarmed=0;
    my $disarm=sub {
        return if $disarmed; $disarmed=1;
        syswrite($life_w,'D'); close($life_w);
        my ($got,$until)=(0,_mono()+5);
        while (1) { $got=waitpid($wd,WNOHANG); last if $got==$wd || ($got<0 && !$!{EINTR}); last if _mono()>$until; sleep 0.01 }
        if ($got==0) { kill('KILL',$wd); waitpid($wd,0) }
    };
    my $select=IO::Select->new($out_r,$err_r); my %consume=(fileno($out_r)=>$stdout,fileno($err_r)=>$stderr);
    my ($raw,$failed,$reason,$stopping,$deadline,$kill_sent)=(undef,0,'',0,0,0);
    my $started=_mono(); my $next_owner=$started;
    my $stop=sub {
        my ($why,$signal)=@_; return if $stopping;
        $failed=1; $reason=$why; $stopping=1; $deadline=_mono()+2;
        _signal_group($signal||'TERM',$pid);
    };
    my $ok=eval {
        $on_start->($pid,$wd) if $on_start;
        my $released=syswrite($start_w,'S');
        die "provider start gate could not be released\n" unless defined($released) && $released==1;
        _close($start_w); undef $start_w;
        while (1) {
            my $now=_mono();
            $stop->('signal',$pending) if $pending;
            $stop->('timeout','TERM') if $timeout && $now-$started>=$timeout;
            if ($alive && $now>=$next_owner) {
                my $valid=eval {$alive->()}; $stop->('sponsor-unavailable','TERM') unless $valid;
                $next_owner=$now+0.2;
            }
            $raw=_wait_child($pid,0) unless defined($raw);
            # The watchdog is a member of the group: it stands down first so the group can be proven empty.
            $disarm->() if defined($raw);
            if (defined($raw) && !$stopping && _group_alive($pid)) { $stop->('provider-workers-remained','TERM') }
            if ($stopping && !$kill_sent && $now>=$deadline) { _signal_group('KILL',$pid); $kill_sent=1; $deadline=$now+3 }
            last if defined($raw) && !$select->count && !_group_alive($pid);
            die "provider group did not become quiescent\n" if $kill_sent && $now>=$deadline;
            my @ready=$select->can_read(0.1);
            for my $h (@ready) {
                my $b=''; my $n=sysread($h,$b,$CHUNK);
                if (!defined($n)) { next if $!{EINTR}; die "execution stream read failed\n" }
                if (!$n) { $select->remove($h); delete $consume{fileno($h)}; _close($h); next }
                $consume{fileno($h)}->($b) unless $failed;
            }
        }
        1;
    };
    unless ($ok) {
        close($start_w) if $start_w;
        $failed=1; $reason||=($@ =~ /execution stream (?:write|close) failed/ ? 'storage' : 'transport');
        _signal_group('TERM',$pid); my $until=_mono()+2;
        while (_mono()<$until) {
            $raw=eval {_wait_child($pid,0)} unless defined($raw);
            last if defined($raw) && !eval {_group_alive($pid)}; sleep 0.05;
        }
        _signal_group('KILL',$pid);
        $raw=eval {_wait_child($pid,1)} unless defined($raw);
        $disarm->() if defined($raw);
    }
    my $quiescent=defined($raw) && eval {!_group_alive($pid)} ? 1 : 0;
    for my $h ($select->handles) { $select->remove($h); eval {_close($h)} or $failed=1 }
    my $signal=defined($raw) ? $raw&127 : 0;
    return {version=>1,transport_ok=>$failed || !$quiescent ? JSON::PP::false : JSON::PP::true,
        provider_status=>defined($raw) ? ($signal ? 128+$signal : $raw>>8) : undef,
        provider_exit=>defined($raw) && !$signal ? $raw>>8 : undef,provider_signal=>$signal,
        interrupted_signal=>$interrupt,quiescent=>$quiescent ? JSON::PP::true : JSON::PP::false,
        reason=>$reason||($quiescent ? 'complete' : 'workers-unverified')};
}
sub _run_status {
    my ($ctx,$allow_new)=@_; my $h=_open_member($ctx,'run-status',0); my $b=_read_chunk($h)//'';
    _fail() if length($b)>4096 || defined(_read_chunk($h)); _finish_member($ctx,'run-status',$h);
    my $s=eval {$JSON->decode($b)};
    _fail() unless ref($s) eq 'HASH' && ($s->{version}//0)==1 && $s->{transport_ok} && $s->{quiescent};
    return $s if $allow_new && ($s->{state}//'') eq 'new' && !defined($s->{provider_status});
    _fail() unless defined($s->{provider_status}) && $s->{provider_status} =~ /\A[0-9]{1,3}\z/ && $s->{provider_status}<=255;
    return $s;
}
sub run {
    my ($family,$ctx)=@_; _fail() unless $family =~ /\A(?:claude|codex|local|text)\z/;
    my $operation=_operation_lock($ctx); _fail() unless _quiescent($ctx);
    my $args=_arguments(); my $observe=_link_observer($family);
    my $out=_open_member($ctx,'events',1); my $err=_open_member($ctx,'stderr',1);
    _provider_starting($ctx);
    _set_quiescent($ctx,0);
    my $status=_open_member($ctx,'run-status',1); _finish_member($ctx,'run-status',$status);
    my $record=sub {_provider_record_started($ctx,@_)};
    my $may_have_workers=0;
    my $s=eval {_transport($args,sub {_write($out,$_[0]); $observe->($_[0],0)},sub {_write($err,$_[0])},
        do {
            # Cheap liveness every tick; the (process-spawning on macOS) birth check only every 2 s.
            my $checked=_mono();
            sub {
                return 0 unless kill(0,$ctx->{meta}{pid}) || $!{EPERM};
                return 1 if _mono()-$checked<2; $checked=_mono();
                return (_birth($ctx->{meta}{pid})//'') eq $ctx->{meta}{birth};
            }
        },0,$ctx->{dir},$record,\$may_have_workers)};
    # An exception after fork cannot manufacture a stopped-workers proof.
    $s||={version=>1,transport_ok=>JSON::PP::false,
        quiescent=>$may_have_workers ? JSON::PP::false : JSON::PP::true,reason=>'start-failed',provider_status=>undef};
    eval {$observe->('',1)};
    for my $pair (['events',$out],['stderr',$err]) {
        eval {_finish_member($ctx,@$pair);1} or do {$s->{transport_ok}=JSON::PP::false; $s->{reason}='storage'};
    }
    if (($s->{reason}//'') eq 'storage') {
        # Free the space first: with the raw members truncated the status and the in-place
        # quiescence marker can still be written, so the scratch stays reapable.
        for my $name (qw(events stderr)) { eval { my $h=_open_member($ctx,$name,1); _finish_member($ctx,$name,$h) } }
    }
    my $recorded=eval {
        my $st=_open_member($ctx,'run-status',1); _write($st,$JSON->encode($s)); _finish_member($ctx,'run-status',$st); 1;
    };
    my $marked=!$s->{quiescent} || eval {_set_quiescent($ctx,1); 1};
    $s->{transport_ok}=JSON::PP::false unless $recorded && $marked;
    _finish_member($ctx,'operation',$operation);
    # A killed shell cannot perform EXIT cleanup. Only this helper's verified
    # stopped/reaped group authorizes its watchdog to remove the owned directory.
    if ($s->{reason} eq 'sponsor-unavailable' && $s->{quiescent}) { _cleanup($ctx); $ctx->{removed}=1 }
    return $s->{transport_ok} ? 0 : 1;
}
sub probe {
    my ($family,$seconds)=@_; _fail() unless defined($family) && $family =~ /\A(?:claude|codex|local|text)\z/
        && defined($seconds) && $seconds =~ /\A[1-9][0-9]{0,2}\z/ && $seconds<=300;
    my $args=_arguments(); my $buffer=''; my $total=0;
    my $consume=sub {
        $total+=length($_[0]);
        $buffer.=substr($_[0],0,$ERROR_LIMIT-length($buffer)) if length($buffer)<$ERROR_LIMIT;
    };
    my $s=_transport($args,$consume,$consume,undef,$seconds);
    _write(\*STDOUT,$buffer); _close(\*STDOUT);
    return 124 if $s->{reason} eq 'timeout';
    return 125 unless $s->{transport_ok} && $total<=$ERROR_LIMIT; return $s->{provider_status};
}

# JSON strings are decoded incrementally; only selected scalar metadata is retained.
sub _fill {
    my ($p)=@_; return 1 if length $p->{buf}; return 0 if $p->{eof};
    my $b=_read_chunk($p->{in}); if (!defined $b) { $p->{eof}=1; return 0 }
    $p->{max_read}=length($b) if length($b)>$p->{max_read}; $p->{buf}=$b;
    $p->{raw_window}.=$b; substr($p->{raw_window},0,length($p->{raw_window})-$ERROR_LIMIT,'') if length($p->{raw_window})>$ERROR_LIMIT;
    return 1;
}
sub _peek { my ($p)=@_; return _fill($p) ? substr($p->{buf},0,1) : '' }
sub _take { my ($p)=@_; die "invalid provider JSON\n" unless _fill($p); return substr($p->{buf},0,1,'') }
sub _space { my ($p)=@_; while (_fill($p)) { $p->{buf}=~s/\A[ \t\r\n]+//; last if length($p->{buf}) } }
sub _meta_add { my ($p,$n)=@_; $p->{metadata}+=$n; die "provider metadata exceeds limit\n" if $p->{metadata}>$META_LIMIT }
sub _string {
    my ($p,$sink,$limit)=@_; die "invalid provider JSON\n" unless _take($p) eq '"';
    my ($out,$pending,$utf) = ('','',''); my $size=0;
    my $emit=sub {
        my ($b,$final)=@_; $size+=length($b); die "provider metadata exceeds limit\n" if defined($limit) && $size>$limit;
        my $v=$utf.$b; my $copy=$v; eval {decode('UTF-8',$copy,FB_QUIET)};
        die "invalid provider Unicode\n" if $@ || length($copy)>3;
        my $valid=substr($v,0,length($v)-length($copy)); $utf=$copy;
        if ($final) { die "invalid provider Unicode\n" if length $utf }
        if ($sink) { $sink->($valid) if length $valid } else { $out.=$valid if defined $limit }
    };
    while (1) {
        die "invalid provider JSON\n" unless _fill($p);
        if ($p->{buf}=~s/\A([^"\\\x00-\x1f]+)//s) { $emit->($1,0); next }
        my $c=_take($p);
        if ($c eq '"') { $emit->('',1); return ($out,$size) }
        die "invalid provider JSON\n" unless $c eq '\\';
        my $e=_take($p); my %esc=('"'=>'"','\\'=>'\\','/'=>'/',b=>"\b",f=>"\f",n=>"\n",r=>"\r",t=>"\t");
        if (exists $esc{$e}) { $emit->($esc{$e},0); next }
        die "invalid provider escape\n" unless $e eq 'u';
        my $hex=join('',map {_take($p)} 1..4); die "invalid provider escape\n" unless $hex =~ /\A[0-9a-fA-F]{4}\z/;
        my $u=hex($hex);
        if ($u>=0xd800 && $u<=0xdbff) {
            die "invalid provider surrogate\n" unless _take($p) eq '\\' && _take($p) eq 'u';
            my $low=join('',map {_take($p)} 1..4); die "invalid provider surrogate\n" unless $low =~ /\A[0-9a-fA-F]{4}\z/ && hex($low)>=0xdc00 && hex($low)<=0xdfff;
            $u=0x10000+(($u-0xd800)<<10)+(hex($low)-0xdc00);
        } elsif ($u>=0xdc00 && $u<=0xdfff) { die "invalid provider surrogate\n" }
        $emit->(encode('UTF-8',chr($u)),0);
    }
}
sub _selected {
    my ($path)=@_; my $key=join('.',@$path);
    return $key =~ /\A(?:type|subtype|is_error|total_cost_usd|costBasis|(?:usage\.)?(?:input_tokens|cached_input_tokens|cache_read_input_tokens|cache_creation_input_tokens|output_tokens|ephemeral_5m_input_tokens)|error\.message|message)\z/
        || $key =~ /(?:\A|\.)costBasis\z/;
}
sub _record {
    my ($p,$key,$value,$type)=@_;
    if ($key =~ /(?:\A|\.)costBasis\z/) { $p->{cost_unknown}=1 if $type eq 'string' && $value eq 'unknown'; return }
    _meta_add($p,length($key)); $p->{values}{$key}=$value; $p->{types}{$key}=$type;
}
sub _value {
    my ($p,$path,$depth)=@_; die "provider metadata exceeds limit\n" if $depth>$DEPTH_LIMIT || ++$p->{nodes}>$NODE_LIMIT;
    _space($p); my $c=_peek($p); my $key=join('.',@$path);
    die "invalid provider numeric field\n" if ($c eq '{' || $c eq '[') && _selected($path)
        && $key =~ /(?:\A|\.)(?:input_tokens|cached_input_tokens|cache_read_input_tokens|cache_creation_input_tokens|output_tokens|ephemeral_5m_input_tokens|total_cost_usd)\z/;
    if ($c eq '{') {
        _take($p); _space($p); return _take($p) if _peek($p) eq '}';
        my %seen;
        while (1) {
            die "invalid provider object\n" unless _peek($p) eq '"'; my ($name,$bytes)=_string($p,undef,$KEY_LIMIT);
            die "duplicate provider key\n" if $seen{$name}++;
            _meta_add($p,$bytes+1); _space($p); die "invalid provider object\n" unless _take($p) eq ':';
            _value($p,[@$path,$name],$depth+1); _space($p); my $s=_take($p); last if $s eq '}'; die "invalid provider object\n" unless $s eq ','; _space($p);
        }
    } elsif ($c eq '[') {
        _take($p); _space($p); return _take($p) if _peek($p) eq ']'; my $i=0;
        while (1) { _value($p,[@$path,$i++],$depth+1); _space($p); my $s=_take($p); last if $s eq ']'; die "invalid provider array\n" unless $s eq ','; _space($p) }
    } elsif ($c eq '"') {
        if ($p->{family} eq 'claude' && $key eq 'result') {
            die "duplicate provider result\n" if $p->{result_seen}++;
            _string($p,sub {_write($p->{result},$_[0]); $p->{result_bytes}+=length($_[0]); _window($p,$_[0])},undef);
        } else {
            my $selected=_selected($path); my ($v,$bytes)=_string($p,undef,$selected ? $ERROR_LIMIT : undef);
            if ($selected) { _meta_add($p,$bytes); _record($p,$key,$v,'string') }
        }
    } else {
        my $v=''; while ((_peek($p)//'') =~ /[A-Za-z0-9+\.\-]/ && length(_peek($p))) { $v.=_take($p); die "provider scalar exceeds limit\n" if length($v)>128 }
        die "invalid provider scalar\n" unless $v =~ /\A(?:null|true|false|-?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?(?:[eE][+-]?[0-9]+)?)\z/;
        _meta_add($p,length($v)); _record($p,$key,$v,$v =~ /\A(?:true|false)\z/ ? 'boolean' : $v eq 'null' ? 'null' : 'number') if _selected($path);
    }
}
sub _window { my ($p,$b)=@_; $p->{window}.=$b; substr($p->{window},0,length($p->{window})-$ERROR_LIMIT,'') if length($p->{window})>$ERROR_LIMIT }
sub _num {
    my ($v,$type)=@_; return 0 unless defined $v;
    die "invalid provider token counter\n" unless ($type//'') eq 'number' && $v =~ /\A(?:0|[1-9][0-9]{0,15})\z/ && $v<=9007199254740991;
    return 0+$v;
}
sub _cost {
    my ($v,$type)=@_; return 0 unless defined $v;
    die "invalid provider cost\n" unless ($type//'') eq 'number' && $v =~ /\A(?:0|[1-9][0-9]*)(?:\.[0-9]+)?(?:[eE][+-]?[0-9]+)?\z/ && $v<=9007199254740991;
    return 0+$v;
}
sub parse_handles {
    my ($family,$events,$last,$stderr,$result,$error,$status)=@_;
    die "unsupported provider\n" unless $family eq 'claude' || $family eq 'codex';
    my $p={family=>$family,in=>$events,result=>$result,buf=>'',eof=>0,max_read=>0,metadata=>0,max_metadata=>0,nodes=>0,values=>{},types=>{},cost_unknown=>0,window=>'',raw_window=>'',result_bytes=>0,result_seen=>0,saw_json=>0};
    my $facts={parse_ok=>1,failed=>$status ? 1 : 0,is_error=>0,tokens_in=>0,tokens_cached=>0,tokens_cwrite=>0,tokens_out=>0,cost_usd=>0,cost_unknown=>0,tokens_w5=>0,result_bytes=>0,capture_state=>'off'};
    my $terminal=''; my $frames=0; my $saved_error=''; my ($subtype,$message)=('','');
    my $ok=eval {
        while (1) {
            _space($p); last unless length _peek($p);
            die "invalid provider JSON root\n" unless _peek($p) eq '{';
            $p->{saw_json}=1;
            $p->{metadata}=0; $p->{nodes}=0; $p->{values}={}; $p->{types}={}; $p->{cost_unknown}=0; _value($p,[],0); ++$frames;
            $p->{max_metadata}=$p->{metadata} if $p->{metadata}>$p->{max_metadata};
            my $v=$p->{values}; my $t=$p->{types}; my $type=$v->{type}//'';
            if ($family eq 'claude') {
                die "multiple provider result objects\n" if $frames>1;
                # A refusal envelope (is_error, or subtype error_*) may carry no `result` at all.
                my $kind=($t->{subtype}//'') eq 'string' && ($v->{subtype}//'') =~ /\Aerror/;
                die "invalid provider result envelope\n" unless $type eq 'result' && ($t->{type}//'') eq 'string'
                    && ((defined($v->{is_error}) && ($t->{is_error}//'') eq 'boolean') || $kind);
                $facts->{is_error}=($v->{is_error}//'') eq 'true' || $kind ? 1 : 0;
                $subtype=$v->{subtype}//''; $message=$v->{'error.message'}//$v->{message}//'';
                $facts->{tokens_in}=_num($v->{'usage.input_tokens'}//$v->{input_tokens},$t->{'usage.input_tokens'}//$t->{input_tokens});
                $facts->{tokens_cached}=_num($v->{'usage.cache_read_input_tokens'}//$v->{cache_read_input_tokens},$t->{'usage.cache_read_input_tokens'}//$t->{cache_read_input_tokens});
                $facts->{tokens_cwrite}=_num($v->{'usage.cache_creation_input_tokens'}//$v->{cache_creation_input_tokens},$t->{'usage.cache_creation_input_tokens'}//$t->{cache_creation_input_tokens});
                $facts->{tokens_out}=_num($v->{'usage.output_tokens'}//$v->{output_tokens},$t->{'usage.output_tokens'}//$t->{output_tokens});
                $facts->{tokens_w5}=_num($v->{'usage.ephemeral_5m_input_tokens'}//$v->{ephemeral_5m_input_tokens},$t->{'usage.ephemeral_5m_input_tokens'}//$t->{ephemeral_5m_input_tokens});
                $facts->{cost_usd}=_cost($v->{total_cost_usd},$t->{total_cost_usd});
                $facts->{cost_unknown}=$p->{cost_unknown};
            } else {
                if ($type eq 'turn.started') { $terminal=''; $saved_error='' }
                if ($type eq 'error' || $type eq 'turn.failed') { $saved_error=$v->{'error.message'}//$v->{message}//$saved_error; substr($saved_error,0,length($saved_error)-$ERROR_LIMIT,'') if length($saved_error)>$ERROR_LIMIT }
                if ($type eq 'turn.failed' || $type eq 'turn.completed') { $terminal=$type }
                if ($type eq 'turn.completed') {
                    $facts->{tokens_in}+=_num($v->{'usage.input_tokens'},$t->{'usage.input_tokens'}); $facts->{tokens_cached}+=_num($v->{'usage.cached_input_tokens'},$t->{'usage.cached_input_tokens'}); $facts->{tokens_out}+=_num($v->{'usage.output_tokens'},$t->{'usage.output_tokens'});
                    for (qw(tokens_in tokens_cached tokens_out)) { die "provider token counter exceeds limit\n" if $facts->{$_}>9007199254740991 }
                }
            }
        }
        die "missing provider result\n" if $family eq 'claude' && !$p->{result_seen} && !$facts->{is_error};
        die "missing provider terminal event\n" if $family eq 'codex' && !$status && $terminal ne 'turn.completed' && $terminal ne 'turn.failed';
        1;
    };
    if (!$ok) {
        die $@ if $@ =~ /execution stream (?:write|read|close) failed/;
        if ($status && !$frames && !$p->{saw_json}) {
            # A CLI may refuse before producing JSON; this is provider failure, not parser retry authority.
            while (defined(my $b=_read_chunk($events))) { $p->{raw_window}.=$b; substr($p->{raw_window},0,length($p->{raw_window})-$ERROR_LIMIT,'') if length($p->{raw_window})>$ERROR_LIMIT }
            $p->{window}=$p->{raw_window};
        } else { $facts->{parse_ok}=0 }
        $facts->{failed}=1;
    }
    $facts->{failed}=1 if $facts->{is_error} || $terminal eq 'turn.failed';
    if ($family eq 'claude' && $facts->{is_error} && !$p->{result_seen}) {
        # No `result` string: keep the envelope's own subtype and message for classification and display.
        $p->{window}=join(': ',grep { length } ($subtype,$message));
        $p->{window}=substr($p->{window},0,$ERROR_LIMIT) if length($p->{window})>$ERROR_LIMIT;
    }
    if ($family eq 'codex') {
        die "missing provider result file\n" unless $last;
        while (defined(my $b=_read_chunk($last))) { _write($result,$b); $p->{result_bytes}+=length($b) }
        $p->{window}=$saved_error if length $saved_error;
    }
    if ($stderr) { while (defined(my $b=_read_chunk($stderr))) { _window($p,$b) } }
    _write($error,$p->{window}) if $facts->{failed};
    $facts->{result_bytes}=$p->{result_bytes}; $facts->{max_read_bytes}=$p->{max_read};
    $facts->{error_window_bytes}=length($p->{window}); $facts->{metadata_max_bytes}=$p->{max_metadata};
    return $facts;
}
# Provider text shown to the user: C0/C1 controls (except \n and \t) are removed so an escape
# sequence in provider output cannot drive the terminal. Invalid UTF-8 bytes become '?'.
sub _clean_diag {
    my ($state,$bytes,$final)=@_; my $buf=($state->{carry}//'').$bytes; $state->{carry}='';
    if (!$final) {
        # Only a valid incomplete code point can cross a read boundary (at most three bytes).
        my $tail=substr($buf,length($buf)>3 ? -3 : 0);
        if ($tail =~ /(
            [\xc2-\xdf] | \xe0[\xa0-\xbf]? | [\xe1-\xec\xee-\xef][\x80-\xbf]? | \xed[\x80-\x9f]?
            | \xf0(?:[\x90-\xbf][\x80-\xbf]?)? | [\xf1-\xf3][\x80-\xbf]{0,2} | \xf4(?:[\x80-\x8f][\x80-\xbf]?)?
        )\z/x) { $state->{carry}=$1; substr($buf,-length($1),length($1),'') }
    }
    # One scan replaces each invalid byte. Re-decoding and copying a shrinking suffix
    # per invalid byte would make a diagnostic filled with invalid UTF-8 quadratic.
    $buf =~ s{
        ([\x09\x0a\x20-\x7e]+ | \xc2[\xa0-\xbf] | [\xc3-\xdf][\x80-\xbf]
            | \xe0[\xa0-\xbf][\x80-\xbf] | [\xe1-\xec\xee-\xef][\x80-\xbf]{2} | \xed[\x80-\x9f][\x80-\xbf]
            | \xf0[\x90-\xbf][\x80-\xbf]{2} | [\xf1-\xf3][\x80-\xbf]{3} | \xf4[\x80-\x8f][\x80-\xbf]{2})
        | ([\x00-\x08\x0b-\x1f\x7f]+ | \xc2[\x80-\x9f]) | (.)
    }{defined($1) ? $1 : defined($2) ? '' : '?'}gsex;
    return $buf;
}
sub _sanitize_stream {
    my ($in,$out,$limit)=@_; $limit//=$ERROR_LIMIT;
    _fail() unless $limit =~ /\A[0-9]+\z/ && $limit<=$ERROR_LIMIT;
    my $state={carry=>''}; my $left=$limit;
    # The budget counts raw input bytes; neither reading nor sanitizing scans the tail.
    while ($left) {
        my $b=''; my $n=sysread($in,$b,$left>$CHUNK ? $CHUNK : $left);
        die "execution stream read failed\n" unless defined($n); last unless $n; $left-=$n;
        my $c=_clean_diag($state,$b,0); _write($out,$c) if length $c;
    }
    my $c=_clean_diag($state,'',1); _write($out,$c) if length $c;
}
sub _read_stream {
    my ($h,$trim,$out,$limit)=@_; $out//=\*STDOUT; my $pending=0; my $sent=0;
    while (defined(my $b=_read_chunk($h))) {
        if (defined $limit) {
            # Failure envelope: bounded, never the unbounded provider stream.
            last if $sent>=$limit; $b=substr($b,0,$limit-$sent) if length($b)>$limit-$sent; $sent+=length $b;
        }
        if (!$trim) { _write($out,$b); next }
        if ($b =~ /[^\n]/) {
            while ($pending) { my $n=$pending>$CHUNK ? $CHUNK : $pending; _write($out,"\n"x$n); $pending-=$n }
            my $n=$b =~ s/(\n+)\z// ? length($1) : 0; _write($out,$b); $pending=$n;
        } else { $pending+=length $b }
    }
}
sub _trimmed_size {
    my ($h)=@_; my @s=stat($h); my $end=$s[7];
    while ($end) {
        my $n=$end>$CHUNK ? $CHUNK : $end; seek($h,$end-$n,0) or _fail();
        my $b=''; my $got=sysread($h,$b,$n); die "execution stream read failed\n" unless defined($got) && $got==$n;
        my $lf=$b =~ /(\n+)\z/ ? length($1) : 0; $end-=$lf; last if $lf<$n;
    }
    seek($h,0,0) or _fail(); return $end;
}
sub finish {
    my ($ctx,$member,$format,$trailer)=@_; $format//='raw';
    _fail() unless defined($member) && ($member eq 'none' || exists($ctx->{meta}{files}{$member}))
        && $format =~ /\A(?:raw|envelope|trim-final-lfs?)\z/
        && (!defined($trailer) || !length($trailer) || exists($ctx->{meta}{files}{$trailer}));
    my $envelope=$format eq 'envelope';
    my $operation=_operation_lock($ctx); _fail() unless _prove_quiescent($ctx,6);
    my $status=_run_status($ctx,$member eq 'none' || $envelope);
    _fail() if $member ne 'none' && !$envelope && $status->{provider_status}!=0;
    my $lib=abs_path(__FILE__); $lib =~ s{/[^/]+$}{/content-policy.pl}; require $lib;
    my $p=Loomy::ContentPolicy::policy_snapshot($ctx->{meta}{root}); my $capture='';
    my $capture_kept=0;
    if (($p->{identity_state}//'') eq 'present' && $p->{valid} && ($p->{private_results}//'off') eq 'on') {
        $capture_kept=1;
        my $limit=$p->{results_max_record_bytes};
        _fail() unless defined($limit) && $limit =~ /\A[1-9][0-9]*\z/ && $limit<=$CAPTURE_LIMIT;
        my $h=_open_member($ctx,'result',0); my $left=$limit+1;
        while ($left) {
            my $b=''; my $n=sysread($h,$b,$left>$CHUNK ? $CHUNK : $left);
            die "execution stream read failed\n" unless defined($n); last unless $n;
            $capture.=$b; $left-=$n;
        }
        _finish_member($ctx,'result',$h);
        # The existing memory protocol uses NUL field separators. An oversized
        # sentinel refuses retention instead of changing the record's framing.
        $capture='x'x($limit+1) if index($capture,"\0")>=0;
    }
    if ($member ne 'none') {
        open my $caller,'>&=4' or die "execution stream delivery unavailable\n";
        my $h=_open_member($ctx,$member,0);
        _read_stream($h,($envelope || $format =~ /\Atrim-final-lfs?\z/ ? 1 : 0),$caller,$envelope ? $CAPTURE_LIMIT : undef); _write($caller,"\n");
        _finish_member($ctx,$member,$h); _close($caller);
    }
    if (defined($trailer) && length($trailer)) {
        # Diagnostics that follow the answer on stderr (e.g. the changed-file list), after checked delivery.
        my $h=_open_member($ctx,$trailer,0); _read_stream($h,0,\*STDERR); _finish_member($ctx,$trailer,$h);
    }
    # The private result was wanted (grant on) but cannot be kept because the runtime folder is not ignored by Git, so no
    # project identity can be pinned: say so once, with the remedy. Retention itself is unchanged; no content is shown.
    if (!$capture_kept && length($ENV{LOOMY_RETAIN_NOTICE}//'')) {
        my $notice=eval {
            my $root=$ctx->{meta}{root}; my $e=Loomy::ContentPolicy::effective_policy($root);
            ($e->{private_results}//'off') eq 'on' && Loomy::ContentPolicy::retention_blocked($root) ? $ENV{LOOMY_RETAIN_NOTICE} : '';
        } // '';
        print STDERR "$notice\n" if length $notice;
    }
    # Delivery is done: from here a signal waits until the scratch is gone and the frame is written.
    my $old=_block_signals();
    _cleanup($ctx); $ctx->{removed}=1; _close($operation);
    # Exact length plus EOF lets the consumer reject a failed/partial pipe
    # delivery. No success frame is visible before caller delivery and cleanup.
    _write(\*STDOUT,"ok\0".length($capture)."\0"); _write(\*STDOUT,$capture); _close(\*STDOUT);
    _restore_signals($old);
    return 0;
}
sub _cli {
    my ($cmd,@args)=@ARGV;
    if (($cmd//'') eq 'create') {
        my $rc=eval {create(@args)};
        if ($@) { print STDERR _diagnostic('CREATE',substr($DIAG,0,-1)),_diagnostic('CREATE_HINT',$HINT); return 1 }
        return $rc;
    }
    if (($cmd//'') eq 'probe') { return probe(@args) }
    if (($cmd//'') eq 'sanitize') { _sanitize_stream(\*STDIN,\*STDOUT); _close(\*STDOUT); return 0 }
    my ($dir,$name,$option,$trailer)=@args; my $ctx;
    if (($cmd//'') eq 'parse' || ($cmd//'') eq 'run') { ($option,$dir,$name)=@args }
    if (($cmd//'') eq 'claim') {
        $ctx=_metadata($dir,0); _fail() unless (_birth($ctx->{meta}{pid})//'') eq $ctx->{meta}{birth};
        my $owner=_inherited_lock($ctx); _close($owner); _close($ctx->{lock}); return 0;
    }
    $ctx=_owned_context($dir);
    if ($cmd eq 'run') {
        my $rc=run($option,$ctx); _close($ctx->{owner_lock}); _close($ctx->{lock}); return $rc;
    } elsif ($cmd eq 'status') {
        my $s=_run_status($ctx); _write(\*STDOUT,"$s->{provider_status}\n"); _close(\*STDOUT);
    } elsif ($cmd eq 'cleanup') {
        # After a killed helper the provider group may still be winding down (watchdog): wait, then prove it gone.
        my $operation=_operation_lock($ctx); _fail() unless _prove_quiescent($ctx,6);
        _cleanup($ctx); _close($operation);
    } elsif ($cmd eq 'finish') {
        finish($ctx,$name,$option,$trailer);
    } elsif ($cmd eq 'write') {
        my $h=_open_member($ctx,$name,1); while (defined(my $b=_read_chunk(\*STDIN))) { _write($h,$b) } _finish_member($ctx,$name,$h);
    } elsif ($cmd eq 'read' || $cmd eq 'facts' || $cmd eq 'error') {
        $name=$cmd if $cmd ne 'read'; my $h=_open_member($ctx,$name,0);
        if (($option//'') eq 'sanitize') { _sanitize_stream($h,\*STDOUT) } else { _read_stream($h,($option//'') =~ /\Atrim-final-lfs?\z/) }
        _finish_member($ctx,$name,$h); _close(\*STDOUT);
    } elsif ($cmd eq 'path' || $cmd eq 'size') {
        my $h=_open_member($ctx,$name,0); my @s=stat($h); my $size=($option//'') =~ /\Atrim-final-lfs?\z/ ? _trimmed_size($h) : $s[7]; _finish_member($ctx,$name,$h); _write(\*STDOUT,$cmd eq 'path' ? "$dir/$name\n" : "$size\n"); _close(\*STDOUT);
    } elsif ($cmd eq 'mkdir') {
        _fail() unless $name eq 'config'; my @s=lstat("$dir/config"); _fail() unless _matches(\@s,$ctx->{meta}{config},'dir');
    } elsif ($cmd eq 'capture') {
        my $limit=$name; _fail() unless defined($limit) && $limit =~ /\A[1-9][0-9]*\z/ && $limit<=$CAPTURE_LIMIT;
        my $h=_open_member($ctx,'result',0); my $left=$limit+1;
        while ($left) { my $b=''; my $n=sysread($h,$b,$left>$CHUNK ? $CHUNK : $left); die "execution stream read failed\n" unless defined $n; last unless $n; _write(\*STDOUT,$b); $left-=$n }
        _finish_member($ctx,'result',$h); _close(\*STDOUT);
    } elsif ($cmd eq 'parse') {
        my ($family,$status)=($option,$name); _fail() unless defined($status) && $status =~ /\A[0-9]{1,3}\z/ && $status<=255;
        my %h; for my $n (qw(events stderr)) { $h{$n}=_open_member($ctx,$n,0) }
        $h{last}=_open_member($ctx,'last',0) if $family eq 'codex';
        for my $n (qw(result error facts)) { $h{$n}=_open_member($ctx,$n,1) }
        my $facts=parse_handles($family,@h{qw(events last stderr result error)},$status);
        _write($h{facts},$JSON->encode($facts)); for my $n (grep {defined $h{$_}} keys %h) { _finish_member($ctx,$n,$h{$n}) }
        return $facts->{parse_ok} ? 0 : 1;
    } else { _fail() }
    _close($ctx->{owner_lock}); _close($ctx->{lock}); return 0;
}
unless (caller) {
    local $SIG{PIPE}='IGNORE'; local $SIG{XFSZ}='IGNORE';
    my $rc=eval {_cli()}; if ($@) { print STDERR _diagnostic('STREAM','Execution stream failed safely.'); exit 1 } exit($rc//1);
}
1;
