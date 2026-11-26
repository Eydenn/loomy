# Structural checkpoint generations (CONTENT release 2, T1).
# New native checkpoints live in .loomy/logs/structural-v1/ and are written only from the closed
# Loomy::ContentPolicy::project_checkpoint projection. Historical files (.loomy/logs/*.idx, .bak,
# shards, .invalid-*) are only ever READ here, by a bounded nonmutating reader: never renamed,
# chmodded, pruned, copied as raw bytes or used as a backup. The v2 container, cursors and
# identities are those of the legacy format; the writer lock stays the legacy "<idx>.lock".
package Loomy::ContentCheckpoint;
use strict;
use warnings;
use JSON::PP ();
use Fcntl qw(O_RDONLY O_WRONLY O_CREAT O_EXCL O_NOFOLLOW O_NONBLOCK O_DIRECTORY);
use Digest::SHA qw(sha256_hex);
use Cwd qw(abs_path);
use IO::Handle;
use POSIX ();
use Time::HiRes ();

our ($CORE_MAX,$SHARD_MAX,$SHARDS_MAX,$TOTAL_MAX,$LEGACY_MAX)=(2097152,262144,64,16777216,33554432);
# Test seam (set from Perl by tests only): {write=>'short'|'enospc'|'eio', flush=>1, sync=>1, rename=>1,
# dirsync=>1, after=>N}. Each fault fires once per armed value and is consumed.
our $FAULT={};
our $STATS={core_reads=>0,legacy_reads=>0,shard_reads=>0,projections=>0};
my $json=JSON::PP->new->utf8->canonical;
sub _json { return Loomy::LiveState::checkpoint_json() }
sub _fault { my $k=shift; return 0 unless $FAULT->{$k}; return delete($FAULT->{$k}) ? 1 : 0 }
sub _text { defined $_[0] && !ref($_[0]) ? "$_[0]" : '' }

# ---- locations ----------------------------------------------------------------------------
sub store_dir {my ($logs)=@_; return "$logs/structural-v1"}
# Legacy index path (.../logs/codex-native.idx) -> its structural twin.
sub store_path {
    my ($legacy)=@_; return unless defined $legacy && $legacy =~ m{\A(.*)/([^/]+)\z};
    return "$1/structural-v1/$2";
}
sub legacy_path {my ($p)=@_; $p =~ s{/structural-v1/([^/]+)\z}{/$1}; return $p}
sub _logs_of {my ($legacy)=@_; (my $d=$legacy) =~ s{/[^/]+\z}{}; return $d}

# ---- context --------------------------------------------------------------------------------
# Explicit approved roots only: provider session/project directories and the project scope roots.
sub context {
    my ($project_id,$source_roots,$workspace_roots)=@_;
    my $norm=sub {
        my %seen; my @out;
        for my $p (grep {defined && !ref && m{\A/} && $_ ne '/'} @_) {
            for my $q ($p,abs_path($p)//()) {$q =~ s{/+\z}{}; push @out,$q unless $seen{$q}++}
        }
        splice @out,64 if @out>64; return \@out;
    };
    return {project_id=>$project_id,source_roots=>$norm->(@{$source_roots//[]}),workspace_roots=>$norm->(@{$workspace_roots//[]})};
}

# ---- bounded, nonmutating reads -------------------------------------------------------------
# New-store files must be private regular files of this user; anything else is not a generation.
sub _private_ok {
    my ($path)=@_; my @l=lstat($path) or return 0;
    return 0 unless -f _ && $l[4]==$< && ($l[2] & 07777)==0600 && $l[3]==1;
    return Loomy::LiveState::safe_path($path) ? 1 : 0;
}
# Returns (kind,state). kind: valid missing invalid unsafe unsupported-* io-error changed.
sub _read_new {
    my ($path)=@_; return 'missing' unless -e $path || -l $path;
    return 'unsafe' unless _private_ok($path);
    $STATS->{core_reads}++;
    return Loomy::LiveState::_checkpoint_read($path,0,$CORE_MAX+65536);
}
sub _read_legacy {
    my ($path)=@_; $STATS->{legacy_reads}++;
    my ($k,$s)=Loomy::LiveState::_checkpoint_read($path,0,$LEGACY_MAX);
    ($k,$s)=Loomy::LiveState::_checkpoint_read($path,0,$LEGACY_MAX) if $k eq 'changed';
    return ($k,$s);
}
# Strict validation of a persisted new generation.
sub _valid_new {
    my ($s,$ctx)=@_;
    return eval {Loomy::ContentPolicy::validate_checkpoint($s,$ctx); 1} ? 1 : 0;
}

# Pure bounded peek for followers. Never creates, chmods, repairs or prunes. Falls back to the
# historical files (read-only) when there is no usable new generation.
sub peek {
    my ($legacy,$last)=@_;
    my $p=store_path($legacy) or return Loomy::LiveState::legacy_peek($legacy,$last);
    my ($pk,$ps)=_read_new($p); ($pk,$ps)=_read_new($p) if $pk eq 'changed';
    my ($bk,$bs)=_read_new("$p.bak"); ($bk,$bs)=_read_new("$p.bak") if $bk eq 'changed';
    return {status=>'valid',checkpoint=>$ps,reason=>'primary',backup_kind=>$bk,generation=>'structural'} if $pk eq 'valid';
    return {status=>'unsupported',checkpoint=>$bk eq 'valid' ? $bs : $last,reason=>$pk,backup_kind=>$bk,generation=>'structural'} if $pk =~ /^unsupported-/;
    return {status=>'stale',checkpoint=>$bs,reason=>'backup',backup_kind=>$bk,generation=>'structural'} if $bk eq 'valid';
    return {status=>'unsupported',checkpoint=>$last,reason=>$bk,backup_kind=>$bk,generation=>'structural'} if $bk =~ /^unsupported-/;
    my $r=Loomy::LiveState::legacy_peek($legacy,$last); $r->{generation}='legacy'; return $r;
}
# Stat signature of the new generation (primary + backup): what warm caches key on.
sub signature {
    my ($legacy)=@_; my $p=store_path($legacy) or return '-';
    return join(';',map {my @s=Time::HiRes::stat($_); @s ? join(':',@s[0,1,7,9]) : '-'} $p,"$p.bak");
}

# ---- load ------------------------------------------------------------------------------------
# Adoption: the legacy state projected into the closed structural shape, in memory only.
sub _adopt {
    my ($legacy,$ctx)=@_;
    my ($pk,$p)=_read_legacy($legacy); my ($bk,$b)=_read_legacy("$legacy.bak");
    die "unsupported checkpoint format: $pk\n" if $pk =~ /^unsupported-/;
    my $legacy_state=$pk eq 'valid' ? $p : $bk eq 'valid' ? $b : undef;
    unless ($legacy_state) {
        die "unsupported checkpoint format: $bk\n" if $bk =~ /^unsupported-/;
        die "checkpoint changed during read\n" if $pk eq 'changed' || $bk eq 'changed';
        die "checkpoint unavailable\n" if $pk eq 'io-error' || $bk eq 'io-error';
        return (undef,($pk ne 'missing' || $bk ne 'missing') ? 'invalid' : 'none');
    }
    my $adopted=eval {_project($legacy_state,$ctx)};
    return (undef,'invalid') unless $adopted;
    return ($adopted,$pk eq 'valid' ? 'adopted' : 'adopted-backup');
}
# Quarantine only OUR invalid structural generations; keep the two newest.
sub _quarantine_new {
    my ($path,$opts)=@_; my $moved=0;
    for my $c ($path,"$path.bak") {
        next unless -e $c; next unless -f $c && Loomy::LiveState::safe_path($c);
        my @st=stat($c); my $to="$c.invalid-$st[0]-$st[1]";
        next if -e $to || !Loomy::LiveState::safe_path($to);
        rename $c,$to or die "checkpoint preservation failed\n"; chmod 0600,$to; $moved++;
    }
    my ($dir,$base)=$path =~ m{\A(.*)/([^/]+)\z};
    if (opendir my $h,$dir) {
        my @old=sort {(stat($b))[9]<=>(stat($a))[9] || $b cmp $a}
            grep {Loomy::LiveState::safe_path($_) && -f $_} map {"$dir/$_"} grep {/^\Q$base\E(?:\.bak)?\.invalid-\d+-\d+\z/} readdir $h;
        splice @old,0,2; unlink $_ for @old;
    }
    return $moved;
}
# Returns ($state,$origin). origin: structural backup adopted adopted-backup fresh reconstruct.
sub load {
    my ($legacy,$ctx,$opts)=@_;
    my $p=store_path($legacy) or die "checkpoint unavailable\n";
    my ($pk,$ps)=_read_new($p); ($pk,$ps)=_read_new($p) if $pk eq 'changed';
    die "unsupported checkpoint format: $pk\n" if $pk =~ /^unsupported-/;
    return ($ps,'structural') if $pk eq 'valid' && _valid_new($ps,$ctx);
    my ($bk,$bs)=_read_new("$p.bak"); ($bk,$bs)=_read_new("$p.bak") if $bk eq 'changed';
    die "unsupported checkpoint format: $bk\n" if $bk =~ /^unsupported-/;
    die "checkpoint changed during read\n" if $pk eq 'changed' || $bk eq 'changed';
    die "checkpoint unavailable\n" if $pk eq 'io-error' || $bk eq 'io-error';
    if ($bk eq 'valid' && _valid_new($bs,$ctx)) {warn "Native checkpoint recovered from backup\n"; return ($bs,'backup')}
    # A damaged structural generation of ours: preserve it, rebuild from the journal in bounded polls.
    if ($pk ne 'missing' || $bk ne 'missing') {
        Loomy::LiveState::_fence($opts,"$legacy",0);
        _quarantine_new($p,$opts);
        warn "Native checkpoint invalid; reconstructing from journal in bounded polls\n";
        return (_reconstruct($legacy),'reconstruct');
    }
    my ($adopted,$how)=_adopt($legacy,$ctx);
    return ($adopted,$how) if $adopted;
    if ($how eq 'invalid') {
        # Historical evidence is damaged: it stays untouched; a separate generation is rebuilt.
        warn "Native checkpoint invalid; reconstructing from journal in bounded polls\n";
        return (_reconstruct($legacy),'reconstruct');
    }
    return ({},'fresh');
}
sub _reconstruct {
    my ($legacy)=@_; my $dir=_logs_of($legacy); my @segments; my $cursor={};
    if (Loomy::LiveState::safe_path("$dir/archive") && -d "$dir/archive" && opendir(my $a,"$dir/archive")) {
        @segments=sort {(stat($a))[9]<=>(stat($b))[9] || $a cmp $b}
            grep {Loomy::LiveState::safe_path($_) && -f $_} map {"$dir/archive/$_"} grep {/^events-\d{4}-\d{2}-\d+-\d+\.jsonl\z/} readdir $a;
    }
    if (@segments) {my @st=stat($segments[0]); $cursor={key=>"$st[0]:$st[1]",offset=>0}}
    return {version=>2,reconstructing=>1,journal=>$cursor};
}

# ---- projection ---------------------------------------------------------------------------------
my (%SIG_MEMO,$SIG_N);
# Serialized signature bodies are replaced by their reviewed structural digest (memoised: the same
# bodies recur on every save); locators outside the approved roots are dropped, never stored.
sub _project {
    my ($state,$ctx)=@_; $STATS->{projections}++;
    my %copy=%$state;
    if (ref($copy{sent}) eq 'HASH') {
        my %sent;
        for my $k (keys %{$copy{sent}}) {
            my $v=$copy{sent}{$k};
            if (defined($v) && !ref($v) && $v =~ /\Asha256:[0-9a-f]{64}\z/ || !defined $v) {$sent{$k}=$v; next}
            my $m="$k\0".(ref $v ? '' : $v); my $d=$SIG_MEMO{$m};
            unless (defined $d) {
                $d=Loomy::ContentPolicy::checkpoint_signature($k,$v,$ctx);
                (%SIG_MEMO,$SIG_N)=() if ($SIG_N//0)>=32768; $SIG_N++; $SIG_MEMO{$m}=$d;
            }
            $sent{$k}=$d;
        }
        $copy{sent}=\%sent;
    }
    if (ref($copy{root_snapshots}) eq 'HASH') {   # constructors record an unknown owner pid / revision as ''; the closed domain says null
        my %snap;
        for my $k (keys %{$copy{root_snapshots}}) {
            my $v=$copy{root_snapshots}{$k}; $snap{$k}=$v; next unless ref($v) eq 'HASH';
            my %c=%$v; delete $c{$_} for grep {defined $c{$_} && !ref($c{$_}) && $c{$_} eq ''} qw(owner_pid context_revision); $snap{$k}=\%c;
        }
        $copy{root_snapshots}=\%snap;
    }
    if (ref($copy{files}) eq 'HASH') {
        my %files;
        for my $k (keys %{$copy{files}}) {
            my $f=$copy{files}{$k}; $files{$k}=$f;
            next unless ref($f) eq 'HASH' && ref($f->{meta}) eq 'HASH';
            my $m=$f->{meta}; my $ok=sub {my $c=$_[0]; return 0 unless defined $c && !ref($c); my $d=Loomy::ContentPolicy::_checkpoint_decode_path($c); return 0 unless $d;
                return scalar grep {$d eq $_ || index($d,"$_/")==0} @{$ctx->{workspace_roots}}};
            next unless (defined $m->{cwd} && !$ok->($m->{cwd})) || ref($m->{workspace_roots}) eq 'ARRAY' && grep {!$ok->($_)} @{$m->{workspace_roots}};
            my %meta=%$m; delete $meta{cwd} if defined $meta{cwd} && !$ok->($meta{cwd});
            $meta{workspace_roots}=[grep {$ok->($_)} @{$meta{workspace_roots}}] if ref($meta{workspace_roots}) eq 'ARRAY';
            $files{$k}={%$f,meta=>\%meta};
        }
        $copy{files}=\%files;
    }
    return Loomy::ContentPolicy::project_checkpoint(\%copy,$ctx);
}

# ---- protected writes ------------------------------------------------------------------------
# The new store: 0700 directory created/pinned without following links; same-user checks.
sub prepare {
    my ($legacy)=@_; my $logs=_logs_of($legacy); my $dir=store_dir($logs);
    die "unsafe structural store\n" unless Loomy::LiveState::safe_path($logs) && -d $logs;
    my $old=umask 0077;
    my $ok=eval {
        unless (-e $dir || -l $dir) {mkdir $dir,0700 or (-d $dir && !-l $dir) or die}
        my @l=lstat($dir); die unless @l && -d _ && $l[4]==$<;
        sysopen my $h,$dir,O_RDONLY|O_NOFOLLOW|O_DIRECTORY or die;
        my @f=stat($h); die unless @f && $f[0]==$l[0] && $f[1]==$l[1] && $f[4]==$<;
        chmod 0700,$h or die;    # our own new namespace; historical logs are never touched here
        my $marker="$dir/policy";
        unless (-e $marker) {_atomic($marker,"content_policy=structural-v1\nschema=1\n")}
        1;
    };
    umask $old; die "unsafe structural store\n" unless $ok; return $dir;
}
sub _atomic {
    my ($path,$raw)=@_;
    die "unsafe atomic destination\n" unless Loomy::LiveState::safe_path($path);
    my $tmp="$path.tmp.$$"; die "unsafe atomic temporary\n" unless Loomy::LiveState::safe_path($tmp);
    unlink $tmp if -f $tmp && !-l $tmp;
    sysopen my $f,$tmp,O_WRONLY|O_CREAT|O_EXCL|O_NOFOLLOW,0600 or die "atomic temporary open failed\n";
    my $ok=eval {
        chmod 0600,$f or die;
        my $n=length($raw); my $w=0;
        while ($w<$n) {
            if (_fault('write')) {die "short write\n"}
            my $c=syswrite($f,$raw,$n-$w,$w); die "write failed\n" unless $c; $w+=$c;
        }
        die "flush failed\n" if _fault('flush'); die "sync failed\n" if _fault('sync') || !$f->sync;
        close $f or die "close failed\n";
        die "rename failed\n" if _fault('rename');
        rename $tmp,$path or die "rename failed\n"; 1;
    };
    unless ($ok) {unlink $tmp; die "atomic write failed\n"}
}
sub _read_raw {
    my ($p)=@_; return unless -f $p && !-l $p && -s $p<=$CORE_MAX+65536;
    sysopen my $f,$p,O_RDONLY|O_NOFOLLOW or return; local $/; my $r=<$f>; return $r;
}
# Save only after the matching journal batch is durable (the flush list syncs it first); any failure
# dies before the caller acknowledges a cursor and the caller drops its warm cache.
sub save {
    my ($legacy,$state,$ctx,$opts)=@_;
    my $p=store_path($legacy) or die "checkpoint unavailable\n";
    Loomy::LiveState::_fence_save($opts,$legacy);
    die "collector owner INVALID_GUARD\n" if defined($opts) && ref($opts->{flush}) ne 'ARRAY';
    Loomy::LiveState::_flush_handles($opts);
    prepare($legacy);
    $state->{version}=2;
    my $proj=eval {_project($state,$ctx)};
    unless ($proj) {
        my $err=$@;
        if ($ENV{R2_DEBUG_DIFF}) {   # TEMP
            for my $k (sort keys %$state) {my %c=(version=>2,$k=>$state->{$k}); next if eval {_project(\%c,$ctx);1}; warn "BADKEY $k\n";
                if (ref $state->{$k} eq 'HASH') {for my $kk (sort keys %{$state->{$k}}) {my %c=(version=>2,$k=>{$kk=>$state->{$k}{$kk}}); warn "BADSUB $k/$kk ".JSON::PP->new->canonical->encode($state->{$k}{$kk})."\n" unless eval {_project(\%c,$ctx);1}}}}
        }
        die $err;
    }
    my $js=_json();
    if ($ENV{R2_DEBUG_DIFF}) {require $ENV{R2_DEBUG_DIFF}; %main::DROP=(); main::walk($state,$proj,''); warn 'DROPPED '.join(',',sort keys %main::DROP)."\n" if %main::DROP}
    {   # an unsupported (future) generation of ours is preserved, never replaced
        for my $c ($p,"$p.bak") {
            next unless -e $c; my ($k)=Loomy::LiveState::_checkpoint_read($c,1,$CORE_MAX+65536);
            die "unsupported checkpoint format: $k\n" if $k =~ /^unsupported-/;
        }
    }
    my $raw=$js->encode($proj); my @shards;
    if (length($raw)>$CORE_MAX && keys %{$proj->{files}//{}}) {
        my (%part,$size,$total); $size=2; $total=0; my %snap=%$proj;
        my $flush=sub {
            return unless keys %part; my $chunk=$js->encode(\%part); $total+=length($chunk);
            die "source inventory exceeds 16 MiB\n" if $total>$TOTAL_MAX || @shards>=$SHARDS_MAX;
            my $name='files-'.sha256_hex($chunk); my $sp="$p.$name";
            _atomic($sp,$chunk) unless -f $sp && Loomy::LiveState::safe_path($sp) && _private_ok($sp);
            push @shards,$name; %part=(); $size=2;
        };
        for my $key (sort keys %{$proj->{files}}) {
            my $bytes=length($js->encode({$key=>$proj->{files}{$key}}));
            die "active source exceeds 256 KiB; checkpoint paused\n" if $bytes>$SHARD_MAX;
            $flush->() if $size+$bytes>$SHARD_MAX; $part{$key}=$proj->{files}{$key}; $size+=$bytes;
        }
        $flush->(); delete $snap{files}; $snap{source_shards}=\@shards; $raw=$js->encode(\%snap);
    }
    die "Native checkpoint exceeds 2 MiB; active state preserved in memory\n" if length($raw)>$CORE_MAX;
    my $prior=_read_raw($p); my $unchanged=0;
    if (defined $prior) {
        my ($k)=Loomy::LiveState::_checkpoint_read($p,1,$CORE_MAX+65536);
        my $good=$k eq 'valid';
        $unchanged=$good && $prior eq $raw;
        _atomic("$p.bak",$prior) if $good && !$unchanged;
    }
    _atomic($p,$raw) unless $unchanged;
    # Keep only shards referenced by the primary or its backup, after both are durable.
    my %keep=map {$_=>1} @shards;
    if (defined(my $b=_read_raw("$p.bak"))) {
        my $old=index($b,'source_shards')<0 ? undef : eval {Loomy::LiveState::checkpoint_decode($b)};
        $keep{_text($_)}=1 for @{ref($old) eq 'HASH' && ref($old->{source_shards}) eq 'ARRAY' ? $old->{source_shards} : []};
    }
    my ($dir,$base)=$p =~ m{\A(.*)/([^/]+)\z};
    opendir my $h,$dir or return; my @names=readdir $h;
    return if grep {/^\Q$base\E(?:\.bak)?\.invalid-/} @names;
    for my $n (@names) {next unless $n =~ /^\Q$base\E\.(files-[0-9a-f]{64})\z/; unlink "$dir/$n" unless $keep{$1} || !Loomy::LiveState::safe_path("$dir/$n")}
    return 1;
}

# ---- usage.idx (TSV: source_locator<TAB>line_offset) ----------------------------------------------
sub _locator_ok {my ($l,$ctx)=@_; return eval {Loomy::ContentPolicy::_checkpoint_primitive('source_locator',$l,$ctx); 1} ? 1 : 0}
sub usage_path {my ($logs)=@_; return store_dir($logs).'/usage.idx'}
sub _usage_rows {
    my ($path,$ctx,$limit)=@_; my %rows;
    return \%rows unless -f $path && !-l $path && -s $path<=$limit && Loomy::LiveState::safe_path($path);
    sysopen my $f,$path,O_RDONLY|O_NOFOLLOW or return \%rows;
    while (my $line=<$f>) {
        chomp $line; my ($loc,$n,$extra)=split /\t/,$line,3;
        next if defined $extra || !defined $n || $n !~ /\A(?:0|[1-9][0-9]{0,15})\z/;
        $rows{$loc}=0+$n if !defined $rows{$loc} || $n>$rows{$loc};
    }
    return \%rows;
}
# Line offset already consumed for one transcript: the structural row, or the historical row read
# read-only. Both sources are consulted and the larger offset wins, so neither a rollback to an
# older Loomy nor a first adoption can make a transcript be counted twice.
sub usage_offset {
    my ($logs,$locator)=@_;
    my $a=_usage_rows(usage_path($logs),undef,$TOTAL_MAX); my $b=_usage_rows("$logs/usage.idx",undef,$LEGACY_MAX);
    my $x=$a->{$locator}//0; my $y=$b->{$locator}//0; return $x>$y ? $x : $y;
}
sub usage_commit {
    my ($logs,$locator,$total,$ctx)=@_;
    die "unapproved usage locator\n" unless _locator_ok($locator,$ctx);
    prepare("$logs/usage.idx");
    my $rows=_usage_rows(usage_path($logs),undef,$TOTAL_MAX);
    my $legacy=_usage_rows("$logs/usage.idx",undef,$LEGACY_MAX);   # adopt consumption offsets, read-only
    for my $k (keys %$legacy) {$rows->{$k}=$legacy->{$k} if !defined $rows->{$k} || $legacy->{$k}>$rows->{$k}}
    $rows->{$locator}=$total;
    my @keep=grep {_locator_ok($_,$ctx)} sort keys %$rows;
    my $raw=join('',map {"$_\t$rows->{$_}\n"} @keep);
    die "usage index exceeds bounds\n" if length($raw)>$TOTAL_MAX;
    Loomy::LiveState::atomic_file(usage_path($logs),$raw); return 1;   # the shared atomic writer: temp, sync, rename
}
1;
