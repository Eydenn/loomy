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
# Explicit approved roots only: provider session/project directories and the project scope roots. Roots are kept as
# decoded characters, like every locator compared against them.
sub context {
    my ($project_id,$source_roots,$workspace_roots)=@_;
    my $norm=sub {
        my %seen; my @out;
        for my $p (grep {defined && !ref && m{\A/} && $_ ne '/'} @_) {
            for my $q ($p,abs_path($p)//()) {
                $q =~ s{/+\z}{};
                # Locators are compared as decoded characters: decode the roots the same way (an undecodable root is not a root).
                my $d=Loomy::ContentPolicy::_checkpoint_decode_path($q) or next;
                push @out,$d unless $seen{$d}++;
            }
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
# The directory is checked on the read path too, not only when preparing a write: a real directory of this user that
# neither group nor others can write (a linked, foreign or writable store is not a source of generations).
sub _store_dir_ok {
    my ($path)=@_; my ($dir)=$path =~ m{\A(.*)/[^/]+\z} or return 0;
    my @l=lstat($dir); return 0 unless @l && -d _ && $l[4]==$< && !($l[2] & 022);
    return Loomy::LiveState::safe_path($dir) ? 1 : 0;
}
sub _read_new {
    my ($path)=@_; return 'missing' unless -e $path || -l $path;
    return 'unsafe' unless _store_dir_ok($path) && _private_ok($path);
    $STATS->{core_reads}++;
    return Loomy::LiveState::_checkpoint_read($path,0,$CORE_MAX+65536);
}
sub _read_legacy {
    my ($path)=@_; $STATS->{legacy_reads}++;
    my ($k,$s)=Loomy::LiveState::_checkpoint_read($path,0,$LEGACY_MAX);
    ($k,$s)=Loomy::LiveState::_checkpoint_read($path,0,$LEGACY_MAX) if $k eq 'changed';
    return ($k,$s);
}
# A generation of ours was written only from the closed projection into a private 0700/0600 store, and its
# bytes were decoded and shard-checksummed by the reader: reloading it needs the envelope check, not a
# second full recursive walk (measured: that walk dominated cold start). That holds only for the context it was
# projected under: each generation carries a digest of its projection context (project, approved roots, schema
# revision). On a match the light check is enough and the projection memo is seeded (1); otherwise (another context,
# no digest) the entries are re-scoped to the current roots, strictly validated, and every entry is projected again at
# the next save (2). Strict validation stays on every adoption of historical state and on demand (the tests call it).
sub _context_digest {
    my ($ctx)=@_;
    my $raw=join("\0",'ctx1',Loomy::ContentPolicy::_checkpoint_contract()->{schema_revision}//0,$ctx->{project_id}//'',
        sort(@{$ctx->{source_roots}//[]}),'|',sort(@{$ctx->{workspace_roots}//[]}));
    utf8::encode($raw);   # roots are decoded characters; hash their UTF-8 bytes without loading Encode
    return sha256_hex($raw);
}
sub _source_ok {
    my ($k,$ctx)=@_; my $d=Loomy::ContentPolicy::_checkpoint_decode_path($k) or return 0;
    return scalar grep {$d eq $_ || index($d,"$_/")==0} @{$ctx->{source_roots}};
}
sub _rescope {
    my ($s,$ctx)=@_; return unless ref($s->{files}) eq 'HASH';
    for my $k (keys %{$s->{files}}) {
        if (!_source_ok($k,$ctx)) {delete $s->{files}{$k}; next}
        $s->{files}{$k}=_sanitize_file($s->{files}{$k},$ctx);
    }
}
# 0 invalid, 1 trusted (same projection context), 2 valid after re-scoping (project everything again).
sub _accept_new {
    my ($s,$ctx)=@_;
    return 0 unless ref($s) eq 'HASH' && defined $s->{version} && $s->{version} eq '2' && ($s->{content_policy}//'') eq 'structural-v1'
        && defined $s->{policy_generation} && !ref($s->{policy_generation});
    my $d=delete $s->{context_digest};   # envelope field, never part of the state
    return 1 if defined $d && !ref($d) && $d eq _context_digest($ctx);
    _rescope($s,$ctx);
    return eval {Loomy::ContentPolicy::validate_checkpoint($s,$ctx); 1} ? 2 : 0;
}

# Pure bounded peek for followers. Never creates, chmods, repairs or prunes. Falls back to the
# historical files (read-only) when there is no usable new generation.
sub peek {
    my ($legacy,$last)=@_;
    my $p=store_path($legacy) or return Loomy::LiveState::legacy_peek($legacy,$last);
    my ($pk,$ps)=_read_new($p); ($pk,$ps)=_read_new($p) if $pk eq 'changed';
    my ($bk,$bs)=_read_new("$p.bak"); ($bk,$bs)=_read_new("$p.bak") if $bk eq 'changed';
    delete $ps->{context_digest} if ref($ps) eq 'HASH'; delete $bs->{context_digest} if ref($bs) eq 'HASH';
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
    my $dir=store_dir(_logs_of($legacy));
    die "unsafe structural store\n" if (-e $dir || -l $dir) && !_store_dir_ok($p);   # refused, nothing quarantined or rewritten
    my ($pk,$ps)=_read_new($p); ($pk,$ps)=_read_new($p) if $pk eq 'changed';
    die "unsupported checkpoint format: $pk\n" if $pk =~ /^unsupported-/;
    if ($pk eq 'valid' && (my $v=_accept_new($ps,$ctx))) {_seed_memo($ps,$ctx) if $v==1; return ($ps,'structural')}
    my ($bk,$bs)=_read_new("$p.bak"); ($bk,$bs)=_read_new("$p.bak") if $bk eq 'changed';
    die "unsupported checkpoint format: $bk\n" if $bk =~ /^unsupported-/;
    die "checkpoint changed during read\n" if $pk eq 'changed' || $bk eq 'changed';
    die "checkpoint unavailable\n" if $pk eq 'io-error' || $bk eq 'io-error';
    if ($bk eq 'valid' && (my $v=_accept_new($bs,$ctx))) {warn "Native checkpoint recovered from backup\n"; _seed_memo($bs,$ctx) if $v==1; return ($bs,'backup')}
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
my (%SIG_MEMO,$SIG_N,%MAP_MEMO,$MAP_N,$MAP_CTX);
# In-process entry fingerprint (never persisted): JSON::XS when present, else core XS Storable (canonical). The projection
# normalises every scalar by schema type, so a type-only difference that either encoder might conflate cannot change output.
sub _fp {
    my ($js,$v)=@_; return $js->encode($v) if ref($js) eq 'JSON::XS';
    require Storable;   # loaded only on hosts without JSON::XS (about 2 ms of CPU a process otherwise)
    local $Storable::canonical=1; return Storable::nfreeze($v);
}
my %PROJECT_MAPS=map {$_=>1} qw(files seen sessions owners owner_leads root_snapshots);   # sent is memoised after its digest conversion
# Serialized signature bodies are replaced by their reviewed structural digest (memoised: the same
# bodies recur on every save); locators outside the approved roots are dropped, never stored. The large
# maps are projected entry by entry and an unchanged entry reuses its earlier projection, so a save pays
# for what changed (an entry is identified by its canonical encoding, never by identity).
sub _sanitize_file {
    my ($f,$ctx)=@_; return $f unless ref($f) eq 'HASH' && ref($f->{meta}) eq 'HASH'; my $m=$f->{meta};
    my $ok=sub {my $c=$_[0]; return 0 unless defined $c && !ref($c); my $d=Loomy::ContentPolicy::_checkpoint_decode_path($c); return 0 unless $d;
        return scalar grep {$d eq $_ || index($d,"$_/")==0} @{$ctx->{workspace_roots}}};
    return $f unless (defined $m->{cwd} && !$ok->($m->{cwd})) || ref($m->{workspace_roots}) eq 'ARRAY' && grep {!$ok->($_)} @{$m->{workspace_roots}};
    my %meta=%$m; delete $meta{cwd} if defined $meta{cwd} && !$ok->($meta{cwd});
    $meta{workspace_roots}=[grep {$ok->($_)} @{$meta{workspace_roots}}] if ref($meta{workspace_roots}) eq 'ARRAY';
    return {%$f,meta=>\%meta};
}
# Constructors record an unknown owner pid / revision as ''; the closed domain says null.
sub _sanitize_snapshot {
    my ($v)=@_; return $v unless ref($v) eq 'HASH'; my %c=%$v;
    delete $c{$_} for grep {defined $c{$_} && !ref($c{$_}) && $c{$_} eq ''} qw(owner_pid context_revision); return \%c;
}
# A freshly loaded generation is already projected: its entries seed the memo so the first save of a new
# process pays only for what the poll changed.
sub _seed_memo {
    my ($s,$ctx)=@_; my $key=join("\0",$ctx->{project_id},@{$ctx->{source_roots}},"|",@{$ctx->{workspace_roots}});
    (%MAP_MEMO,$MAP_N)=(); $MAP_CTX=$key; my $js=_json();
    for my $name (keys %PROJECT_MAPS,'sent') {
        next unless ref($s->{$name}) eq 'HASH';
        for my $k (keys %{$s->{$name}}) {
            my $v=$s->{$name}{$k}; my $f=ref($v) ? _fp($js,$v) : defined($v) ? do {my $c=$v; "s$c"} : 'u'; $MAP_MEMO{$name}{$k}=[$f,$v]; $MAP_N++;
            # A loaded sent value is already a projected signature (a digest, the start flag or "<time>:<status>"); the projection is
            # idempotent on them, so a fresh process need not sign every one of them again at its first save.
            if ($name eq 'sent' && defined($v) && !ref($v) && ($SIG_N//0)<32768) {$SIG_MEMO{"$k\0$v"}=$v; $SIG_N++}
        }
    }
}
sub _project_map {
    my ($name,$map,$ctx,$js)=@_; my (%out,%todo,%fp);
    for my $k (keys %$map) {
        my $v=$map->{$k}; my $f=ref($v) ? _fp($js,$v) : defined($v) ? do {my $c=$v; "s$c"} : 'u';   # never stringify the original: it would be encoded as a string
        my $m=$MAP_MEMO{$name}{$k};
        if ($m && $m->[0] eq $f) {$out{$k}=$m->[1]; next}
        $todo{$k}=$name eq 'files' ? _sanitize_file($v,$ctx) : $name eq 'root_snapshots' ? _sanitize_snapshot($v) : $v; $fp{$k}=$f;
    }
    if (%todo) {
        my $p=Loomy::ContentPolicy::project_checkpoint({version=>2,$name=>\%todo},$ctx)->{$name};
        (%MAP_MEMO,$MAP_N)=() if ($MAP_N//0)+keys(%todo)>131072;
        for my $k (keys %todo) {$out{$k}=$p->{$k}; $MAP_MEMO{$name}{$k}=[$fp{$k},$p->{$k}]; $MAP_N++}
    }
    return \%out;
}
sub _project {
    my ($state,$ctx)=@_; $STATS->{projections}++;
    my $key=join("\0",$ctx->{project_id},@{$ctx->{source_roots}},"|",@{$ctx->{workspace_roots}});
    (%MAP_MEMO,$MAP_N)=() if ($MAP_CTX//'') ne $key; $MAP_CTX=$key;
    my %copy=%$state; my $js=_json(); my %big;
    for my $name (keys %PROJECT_MAPS) {
        next unless ref($copy{$name}) eq 'HASH'; $big{$name}=_project_map($name,delete $copy{$name},$ctx,$js);
    }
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
        delete $copy{sent}; $big{sent}=_project_map('sent',\%sent,$ctx,$js);
    }
    my $p=Loomy::ContentPolicy::project_checkpoint(\%copy,$ctx);
    $p->{$_}=$big{$_} for keys %big;
    return $p;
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
    my ($p)=@_; my $f=_open_regular($p,$CORE_MAX+65536) or return;   # typed, non-blocking, size-bounded, one link, this user
    local $/; my $r=<$f>; return $r;
}
# Bytes this process just wrote: path => [raw, summary of their decode]. Only what the save logic reads back (version and shard
# names) is kept, so the next save does not decode the primary and backup again.
my %WROTE;
# Bounded like KIND_MEMO: a long-lived process saving many roots keeps at most 16 paths of raw bytes.
sub _wrote { my ($path,$raw,$sum)=@_; %WROTE=() if !exists $WROTE{$path} && keys(%WROTE) >= 16; $WROTE{$path}=[$raw,$sum] }
sub _summary {my ($d)=@_; return {version=>$d->{version},(ref($d->{source_shards}) eq 'ARRAY' ? (source_shards=>[@{$d->{source_shards}}]) : ())}}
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
    my $proj=_project($state,$ctx); $proj->{context_digest}=_context_digest($ctx);
    my $js=_json();
    # An unsupported (future) generation of ours is preserved, never replaced. Both files are read and decoded once.
    my ($prior,$bak)=(_read_raw($p),_read_raw("$p.bak")); my %dec;
    for my $pair ([$p,$prior],["$p.bak",$bak]) {
        next unless defined $pair->[1];
        # Bytes this process wrote itself and that are still byte-identical on disk decode to the known summary; any other
        # content (replaced, rolled back, written by another process) is decoded as before.
        my $w=$WROTE{$pair->[0]};
        my $d=$w && $w->[0] eq $pair->[1] ? $w->[1] : eval {Loomy::LiveState::checkpoint_decode($pair->[1])}; $dec{$pair->[0]}=$d;
        my $k=ref($d) eq 'HASH' ? Loomy::LiveState::_checkpoint_kind($d) : 'invalid';
        die "unsupported checkpoint format: $k\n" if defined($k) && $k =~ /^unsupported-/;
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
    my $unchanged=0;
    if (defined $prior) {
        my $d=$dec{$p}; my $good=ref($d) eq 'HASH' && !defined(Loomy::LiveState::_checkpoint_kind($d));
        if ($good && ref($d->{source_shards}) eq 'ARRAY') {$good=0 if grep {!(-f "$p.$_" && _private_ok("$p.$_"))} @{$d->{source_shards}}}
        $unchanged=$good && $prior eq $raw;
        if ($good && !$unchanged) {_atomic("$p.bak",$prior); _wrote("$p.bak",$prior,_summary($d))}
        $bak=$prior if $good && !$unchanged; $dec{"$p.bak"}=$d if $good && !$unchanged;
    }
    unless ($unchanged) {_atomic($p,$raw); _wrote($p,$raw,_summary({version=>2,(@shards ? (source_shards=>[@shards]) : ())}))}
    # Keep only shards referenced by the primary or its backup, after both are durable.
    my %keep=map {$_=>1} @shards;
    if (defined $bak) {
        my $old=index($bak,'source_shards')<0 ? undef : $dec{"$p.bak"};
        $keep{_text($_)}=1 for @{ref($old) eq 'HASH' && ref($old->{source_shards}) eq 'ARRAY' ? $old->{source_shards} : []};
    }
    my ($dir,$base)=$p =~ m{\A(.*)/([^/]+)\z};
    opendir my $h,$dir or return; my @names=readdir $h;
    # A quarantined manifest keeps the shards it names (evidence); every other unreferenced shard is pruned. At most the
    # four newest retained manifests are decoded, each read bounded like any generation.
    my @invalid=sort {$b cmp $a} grep {/^\Q$base\E(?:\.bak)?\.invalid-\d+-\d+\z/} @names; splice @invalid,4 if @invalid>4;
    for my $n (@invalid) {
        next unless Loomy::LiveState::safe_path("$dir/$n"); my $raw=_read_raw("$dir/$n"); next unless defined $raw;
        my $d=eval {Loomy::LiveState::checkpoint_decode($raw)}; next unless ref($d) eq 'HASH' && ref($d->{source_shards}) eq 'ARRAY';
        my @refs=@{$d->{source_shards}}; splice @refs,$SHARDS_MAX if @refs>$SHARDS_MAX;
        $keep{$_}=1 for grep {/\Afiles-[0-9a-f]{64}\z/} map {_text($_)} @refs;
    }
    for my $n (@names) {next unless $n =~ /^\Q$base\E\.(files-[0-9a-f]{64})\z/; unlink "$dir/$n" unless $keep{$1} || !Loomy::LiveState::safe_path("$dir/$n")}
    return 1;
}

# ---- usage.idx (TSV: source_locator<TAB>line_offset) ----------------------------------------------
sub _locator_ok {my ($l,$ctx)=@_; return eval {Loomy::ContentPolicy::_checkpoint_primitive('source_locator',$l,$ctx); 1} ? 1 : 0}
sub usage_path {my ($logs)=@_; return store_dir($logs).'/usage.idx'}
# A usage index is read only as a regular file of this user with one link, opened without blocking and re-checked on the
# handle (a FIFO or device swapped in after the lstat must never block a hook that holds the journal lock).
sub _open_regular {
    my ($path,$limit)=@_; my @l=lstat($path) or return;
    return unless -f _ && $l[4]==$< && $l[3]==1 && $l[7]<=$limit && Loomy::LiveState::safe_path($path);
    sysopen my $f,$path,O_RDONLY|O_NOFOLLOW|O_NONBLOCK or return;
    my @s=stat($f); return unless @s && -f $f && $s[4]==$< && $s[3]==1 && $s[7]<=$limit && $s[0]==$l[0] && $s[1]==$l[1];
    return $f;
}
sub _usage_rows {
    my ($path,$ctx,$limit)=@_; my (%rows,%times); my $seq=0;
    # Counters only: the file is typed by _open_regular (owner, one link, regular, bounded). The directory mode is not judged here,
    # so the reader and the committer (whose prepare() repairs the mode) always agree on the offset.
    my $f=_open_regular($path,$limit) or return wantarray ? (\%rows,\%times) : \%rows;
    while (my $line=<$f>) {
        chomp $line; my ($loc,$n,$extra)=split /\t/,$line,3;
        next if defined $extra || !defined $n || $n !~ /\A(?:0|[1-9][0-9]{0,15})\z/;
        # Recency is the position in the file: a commit rewrites its own row last, so the oldest rows come first.
        $rows{$loc}=0+$n if !defined $rows{$loc} || $n>$rows{$loc}; $times{$loc}=++$seq;
    }
    return wantarray ? (\%rows,\%times) : \%rows;
}
# Key of one transcript's row. A transcript under an approved root (lexically and by realpath containment) is kept by
# its locator; any other transcript is still counted, under an opaque digest of its path, so that no unapproved path is
# ever stored. (The same digest is computed by journal.sh's offset pre-read.)
sub usage_key {
    my ($locator,$ctx)=@_;
    my $real=abs_path($locator);   # undef when the transcript has vanished
    return $locator if _locator_ok($locator,$ctx) && (!defined $real || _locator_ok($real,$ctx));
    return usage_digest($locator);
}
sub usage_digest {return 'sha256:'.sha256_hex($_[0])}
# Line offset already consumed for one transcript: the structural row (under its locator or its digest key, whichever
# an earlier call used), or the historical row read read-only. All are consulted and the larger offset wins, so
# neither a rollback to an older Loomy, a first adoption nor a change of approved roots can make a transcript be
# counted twice. journal.sh pre-reads the same three keys.
sub usage_offset {
    my ($logs,$locator,$total)=@_;
    my $new=_usage_rows(usage_path($logs),undef,$TOTAL_MAX); my $old=_usage_rows("$logs/usage.idx",undef,$LEGACY_MAX);
    my $ignored=0; my $best=0;
    # A historical offset above the transcript's current line count (corrupt, or a transcript that was replaced) would
    # silence usage recording for good: it is ignored, and the caller can report it.
    if (defined $total && defined $old->{$locator} && $old->{$locator}>$total) {$ignored=1; delete $old->{$locator}}
    for my $n ($new->{$locator},$new->{usage_digest($locator)},$old->{$locator}) {$best=$n if defined $n && $n>$best}
    return wantarray ? ($best,$ignored) : $best;
}
# Only the row being written is validated and written; the other rows are kept exactly as they are (a call knows only its
# own roots, so it must never judge or drop another transcript's cursor). Historical rows are never copied: usage_offset
# reads them. When the index outgrows its bound, rows of transcripts that no longer exist are dropped first.
our $LAST_EVICTED=0;
sub usage_commit {
    my ($logs,$locator,$total,$ctx)=@_;
    my $key=usage_key($locator,$ctx); $LAST_EVICTED=0;
    prepare("$logs/usage.idx");
    my ($rows,$times)=_usage_rows(usage_path($logs),undef,$TOTAL_MAX);
    my $last=0; $last=$_>$last ? $_ : $last for values %$times;
    $rows->{$key}=$total; $times->{$key}=$last+1;
    my $render=sub {join('',map {"$_\t$rows->{$_}\n"} sort {$times->{$a}<=>$times->{$b} || $a cmp $b} keys %$rows)};
    my $raw=$render->();
    if (length($raw)>$TOTAL_MAX) {
        # Rows of transcripts that no longer exist go first, then the digest rows least recently committed (the file keeps
        # them in commit order); the row being written is never evicted. Usage never stops for good on a full index.
        my @gone=grep {$_ ne $key && $_ !~ /\Asha256:/ && !-e $_} keys %$rows;
        delete @$rows{@gone}; $LAST_EVICTED+=@gone; $raw=$render->();
        if (length($raw)>$TOTAL_MAX) {
            my @old=sort {($times->{$a}//0)<=>($times->{$b}//0) || $a cmp $b} grep {$_ ne $key && /\Asha256:/} keys %$rows;
            my $excess=length($raw)-$TOTAL_MAX; my $n=0;
            for my $k (@old) {$excess-=length($k)+length($rows->{$k})+2; delete $rows->{$k}; $n++; last if $excess<=0}
            $LAST_EVICTED+=$n; $raw=$render->();
        }
    }
    die "usage index exceeds bounds\n" if length($raw)>$TOTAL_MAX;
    Loomy::LiveState::atomic_file(usage_path($logs),$raw); return 1;   # the shared atomic writer: temp, sync, rename
}
1;
