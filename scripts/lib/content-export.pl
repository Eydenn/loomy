# Read-only export boundary. No label hydration, journal canonicalization or stores.
package Loomy::ContentExport;
use strict;
use warnings;
use Cwd qw(abs_path);
use B ();
use Digest::SHA ();
use Encode qw(decode encode FB_DEFAULT);
use Fcntl qw(:DEFAULT :mode O_NOFOLLOW O_NONBLOCK SEEK_SET SEEK_END);
use JSON::PP ();
use POSIX qw(tcflush TCIFLUSH);
use Time::HiRes qw(time sleep stat lstat);

my $LIB=abs_path(__FILE__); $LIB =~ s{/[^/]+$}{};
require "$LIB/content-policy.pl";
# ASCII escapes also keep authorized Unicode/bidi excerpts inert on a terminal.
my $JSON=JSON::PP->new->utf8->ascii->canonical->max_depth(32);
my $LIMIT=65536;
my $WINDOW=4096;          # bounded follow probes (head and tail of the consumed prefix)
my $TITLE_LIMIT=256;      # issue title, after escaping
my $INPUT_LIMIT=1048576;  # display/escape/preview stdin cap

sub message {
    my ($key,$fallback)=@_; return ($ENV{"LOOMY_EXPORT_$key"}//$fallback)."\n";
}
our $IDENTITY_REFUSED=0;   # set when the refusal is the identity one: the command line then exits 1, never a leaked errno
sub unavailable {
    my ($root)=@_; $IDENTITY_REFUSED=1;
    # An unsafe (e.g. group-writable legacy) directory reads as a missing identity: name it with its remedy instead.
    if (defined $root) {
        my $probe=eval {Loomy::ContentPolicy::_context($root,0); 1} ? '' : $@;
        my ($dir)=$probe =~ /\Aunsafe directory: (.+) \(group\/world writable\)\n\z/s;
        if (defined $dir) {
            my $shown=Loomy::ContentPolicy::display_path($dir);
            my $text=eval {Loomy::ContentPolicy::_message('UNSAFE_DIRECTORY',$shown)
                .Loomy::ContentPolicy::_message('UNSAFE_DIRECTORY_HINT',Loomy::ContentPolicy::_shell_quote($shown))};
            die $text if defined $text;
            die Loomy::ContentPolicy::_encode_utf8("unsafe directory: $shown (group/world writable)\n");
        }
    }
    die message('UNAVAILABLE','Read-only policy unavailable: missing or invalid project identity.');
}
sub refused { die message('REFUSED','Export refused: legacy excerpts require an existing grant for this project or direct human confirmation.') }
sub read_failed { die message('READ_FAILED','Export failed: journal could not be read safely.') }
# The active logs directory seen by the policy snapshot must be the one that is read.
sub logs_key {
    my ($root)=@_; my $path=abs_path("$root/.loomy/logs"); return '' unless defined $path;
    my @s=lstat($path); return @s ? "$s[0]:$s[1]" : '';
}
sub snapshot {
    my ($ctx,$mode)=@_; my $before=logs_key($ctx->{root});
    my $p=eval {Loomy::ContentPolicy::export_policy_snapshot($ctx->{root},$mode)};
    return ($p,$before eq logs_key($ctx->{root}) && (!defined($ctx->{logs_key}) || $before eq $ctx->{logs_key}));
}
sub restricted {
    return ($ENV{LOOMY_JOURNAL_TASKS}//'1') eq '0'
        || (exists($ENV{LOOMY_JOURNAL_CONTENT}) && $ENV{LOOMY_JOURNAL_CONTENT} ne 'legacy-excerpts');
}
sub context {
    my ($root,$mode,$human)=@_; $mode//='structural';
    die "invalid content export mode\n" unless $mode =~ /\A(?:structural|legacy-excerpts)\z/;
    my $ctx={root=>$root,mode=>$mode,logs_key=>logs_key($root)};
    my ($p,$stable)=snapshot($ctx,'structural'); unavailable($root) unless $p; read_failed() unless $stable;
    $ctx->{project_id}=$p->{project_id};
    if ($mode eq 'legacy-excerpts' && !restricted()) {
        my ($grant,$same)=snapshot($ctx,$mode); read_failed() unless $same;
        if (!$grant) {
            refused() unless $human && $p->{valid} && Loomy::ContentPolicy::human_tty() && confirm_legacy();
            $ctx->{confirmation_generation}=$p->{policy_generation};
        }
    }
    return $ctx;
}
sub confirm_legacy {
    # The shared origin guard is checked here as well as by the caller. Buffered
    # input cannot approve a one-off export, and no answer/grant leaves RAM.
    # The prompt goes to stderr: it must be a terminal too, never redirected.
    return 0 unless Loomy::ContentPolicy::human_tty() && -t STDERR;
    return 0 unless defined(tcflush(fileno(STDIN),TCIFLUSH));
    print STDERR message('LEGACY_LIMITS','Legacy export: task (200), excerpt (60), why (200), nickname (40), relative cwd (256); no grant is saved.') or return 0;
    print STDERR message('CONFIRM','Allow bounded legacy excerpts for this export only? [y/N]') or return 0;
    local $SIG{ALRM}=sub {die "content confirmation aborted\n"}; alarm 120;
    my $line='';
    while (length($line)<=16) {
        my $n=sysread(STDIN,my $ch,1);
        if (!defined($n) || !$n) {alarm 0; return 0}
        last if $ch eq "\n"; $line.=$ch;
    }
    alarm 0; $line =~ s/\r\z//;
    return $line =~ /\A(?:y|yes|o|oui)\z/i ? 1 : 0;
}
sub policy {
    my ($ctx)=@_;
    my ($p,$stable)=snapshot($ctx,'structural');
    unavailable($ctx->{root}) unless $p && $p->{project_id} eq $ctx->{project_id};
    read_failed() unless $stable;
    if ($ctx->{mode} eq 'legacy-excerpts' && !restricted()) {
        my ($grant,$same)=snapshot($ctx,'legacy-excerpts'); read_failed() unless $same;
        if ($grant) {unavailable($ctx->{root}) unless $grant->{project_id} eq $ctx->{project_id}; $p=$grant}
        elsif (defined($ctx->{confirmation_generation}) && $p->{valid}
            && $ctx->{confirmation_generation}==$p->{policy_generation}
            && !exists($ENV{LOOMY_JOURNAL_CONTENT}) && Loomy::ContentPolicy::human_tty()) {
            $p={%$p,journal_content=>'legacy-excerpts'};
        }
    }
    return $p;
}
# One snapshot per finite read, and one per follow batch/poll (before its output).
sub refresh {my ($ctx)=@_; return $ctx->{current}=policy($ctx)}
# JSON::PP is slow for the common case. Flat rows made only of plain ASCII
# strings and simple numbers use a strict regex reader (checked equivalent by the
# fixture); anything else (escapes, non-ASCII, nesting, booleans, null, duplicate
# keys, exponents, unusual spacing) falls back to the full decoder.
sub decode_row {
    my ($raw)=@_; my $fast=fast_row($raw); return $fast if $fast;
    my $event=eval {$JSON->decode($raw)}; return $event;
}
sub fast_row {
    my ($raw)=@_; return unless $raw =~ /\A\{"/; my %h; pos($raw)=1;
    while (1) {
        $raw =~ /\G"([A-Za-z0-9_]{1,64})":(?:"([\x20\x21\x23-\x5b\x5d-\x7e]*)"|(0|-?[1-9][0-9]{0,14})(\.[0-9]{1,15})?)/gc or return;
        my $key=$1; return if exists $h{$key};
        $h{$key}=defined($2) ? $2 : defined($4) ? 0+($3.$4) : 0+$3;
        next if $raw =~ /\G,/gc;
        return $raw =~ /\G\}\r?\n?\z/gc ? \%h : undef;
    }
}
# Flat bodies of plain ASCII strings and plain numbers are written directly, in
# canonical (sorted) key order; the same bytes as the full encoder (checked by
# the fixture). Anything else uses the full encoder.
sub body_json {
    my ($b)=@_; my @out;
    for my $key (sort keys %$b) {
        return substr($JSON->encode($b),1) unless $key =~ /\A[A-Za-z0-9_]{1,64}\z/;
        my $v=$b->{$key};
        return substr($JSON->encode($b),1) unless defined($v) && !ref($v);
        my $flags=B::svref_2object(\$v)->FLAGS;
        # A string that also carries a cached number (POK with IOK/NOK) is typed
        # by the full encoder's own rules, never guessed here.
        return substr($JSON->encode($b),1) if ($flags & B::SVp_POK) && ($flags & (B::SVp_IOK|B::SVp_NOK));
        if ($flags & B::SVp_POK) {
            return substr($JSON->encode($b),1) unless $v =~ /\A[\x20\x21\x23-\x5b\x5d-\x7e]*\z/;
            push @out,"\"$key\":\"$v\"";
        } elsif ($flags & (B::SVp_IOK|B::SVp_NOK)) {
            return substr($JSON->encode($b),1) unless $v =~ /\A-?(?:0|[1-9][0-9]{0,14})(?:\.[0-9]{1,15})?\z/;
            push @out,"\"$key\":$v";
        } else {return substr($JSON->encode($b),1)}
    }
    return join(',',@out).'}';
}
sub line {
    my ($e)=@_; my %body=%$e; my ($ts,$type)=delete @body{qw(ts type)};
    my $scalar=sub {
        my $v=$_[0];
        return substr($JSON->encode([$v]),1,-1) if !defined($v) || ref($v) || (B::svref_2object(\$v)->FLAGS & (B::SVp_IOK|B::SVp_NOK));
        return $v =~ /\A[A-Za-z0-9_.:+-]{1,128}\z/ ? '"'.$v.'"' : substr($JSON->encode([$v]),1,-1);
    };
    my $prefix='{"ts":'.$scalar->($ts).',"type":'.$scalar->($type);
    $prefix.=',"id":'.$scalar->(delete $body{id}) if exists $body{id};
    return $prefix.(keys(%body) ? ','.body_json(\%body) : '}')."\n";
}
sub project {
    my ($ctx,$raw,$since)=@_; return unless defined($raw) && length($raw)<=$LIMIT;
    my $event=decode_row($raw); return unless ref($event) eq 'HASH';
    my $p=$ctx->{current}//policy($ctx);
    my $out=eval {Loomy::ContentPolicy::project_with_policy($p,$event)};
    return unless $out && defined($out->{ts});
    return if length($since//'') && substr($out->{ts},0,length($since)) lt $since;
    return $out;
}
sub emit {
    my $out=project(@_); return unless $out;
    print STDOUT line($out) or read_failed();
}
sub csv_row {
    my ($ctx,$raw)=@_; my $e=project($ctx,$raw,''); return unless $e;
    my $type=$e->{type}; return unless $type =~ /\A(?:delegation|usage|advisor)\z/;
    my $role=$type eq 'usage' ? (($e->{scope}//'') eq 'lead' ? 'lead' : 'subagent')
        : $type eq 'advisor' ? 'advisor' : $e->{role};
    my @values=($e->{ts},$type,$role,@{$e}{qw(agent family model)},
        $type eq 'usage' ? 'ok' : $e->{status},@{$e}{qw(duration_s messages tokens_in tokens_cached tokens_out cost_usd cost_source)});
    for (@values) {$_='' unless defined; if (/[",\r\n]/) {s/"/""/g; $_='"'.$_.'"'}}
    print STDOUT join(',',@values)."\n" or read_failed();
}
sub reader {
    my ($fh,$seekable,$watch)=@_; my $r={fh=>$fh,buffer=>'',skipping=>0,seekable=>$seekable,head=>''};
    if ($seekable) {
        my $at=sysseek($fh,0,1); read_failed() unless defined $at;
        my $length=$at>$WINDOW ? $WINDOW : $at;
        $r->{probe_at}=$at-$length; $r->{probe}=range($fh,$r->{probe_at},$length);
        $r->{source_stat}=[stat($fh)];
        if ($watch) {
            $r->{digest}=digest_prefix($fh,$at); $r->{consumed}=$at;
            if ($r->{digest}) {$r->{head}=range($fh,0,$at>$WINDOW ? $WINDOW : $at)}
            else {
                defined(sysseek($fh,0,SEEK_SET)) or read_failed();
                $r->{probe}=''; $r->{probe_at}=0; $r->{consumed}=0;
                $r->{digest}=Digest::SHA->new(256); $r->{source_stat}=[stat($fh)];
            }
        }
    }
    return $r;
}
# Bounded probes of the consumed prefix: its first and last 4 KiB.
sub windows_changed {
    my ($r)=@_;
    return 1 if length($r->{head}//'') && range($r->{fh},0,length($r->{head})) ne $r->{head};
    return 1 if length($r->{probe}//'') && range($r->{fh},$r->{probe_at},length($r->{probe})) ne $r->{probe};
    return 0;
}
sub rewritten {
    my ($r,$new)=@_; my $old=$r->{source_stat};
    return 0 unless $r->{digest} && @$old && @$new && ($old->[7]!=$new->[7] || $old->[9]!=$new->[9]);
    # A shrunk file or another inode/device is a new generation. An append (the
    # common change) is verified by bounded window probes only, so its cost does
    # not grow with the journal; a size-preserving change cannot be an append and
    # is proven by rehashing the consumed prefix (the digest lives only in RAM).
    return 1 if $new->[7]<$r->{consumed} || $new->[0]!=$old->[0] || $new->[1]!=$old->[1];
    return 1 if windows_changed($r);
    if ($old->[7]==$new->[7]) {
        my $current=digest_prefix($r->{fh},$r->{consumed});
        return 1 if !$current || $current->hexdigest ne $r->{digest}->clone->hexdigest;
    }
    $r->{source_stat}=$new; return 0;
}
sub digest_prefix {
    my ($fh,$length)=@_; my $at=sysseek($fh,0,1); read_failed() unless defined $at;
    defined(sysseek($fh,0,SEEK_SET)) or read_failed(); my $sha=Digest::SHA->new(256);
    while ($length>0) {
        my $n=sysread($fh,my $bytes,$length>$LIMIT ? $LIMIT : $length); read_failed() unless defined $n;
        unless ($n) {defined(sysseek($fh,$at,SEEK_SET)) or read_failed(); return}
        $sha->add($bytes); $length-=$n;
    }
    defined(sysseek($fh,$at,SEEK_SET)) or read_failed(); return $sha;
}
sub drain {
    my ($r,$code,$final,$before_output)=@_;
    while (1) {
        my $before=$r->{seekable} ? [stat($r->{fh})] : [];
        if ($r->{seekable} && rewritten($r,$before)) {
            defined(sysseek($r->{fh},0,SEEK_SET)) or read_failed();
            $r->{buffer}=''; $r->{skipping}=0; $r->{probe}=''; $r->{probe_at}=0; $r->{head}='';
            $r->{source_stat}=$before;
            if ($r->{digest}) {$r->{digest}=Digest::SHA->new(256); $r->{consumed}=0}
        }
        my $at=$r->{seekable} ? sysseek($r->{fh},0,1) : 0;
        my $n=sysread($r->{fh},my $bytes,$LIMIT); read_failed() unless defined $n;
        last unless $n;
        my $after=$r->{seekable} ? [stat($r->{fh})] : [];
        if ($r->{seekable} && (rewritten($r,$after) || windows_changed($r))) {
            defined(sysseek($r->{fh},0,SEEK_SET)) or read_failed();
            $r->{buffer}=''; $r->{skipping}=0; $r->{probe}=''; $r->{probe_at}=0; $r->{head}='';
            $r->{source_stat}=[stat($r->{fh})];
            if ($r->{digest}) {$r->{digest}=Digest::SHA->new(256); $r->{consumed}=0}
            next;
        }
        if ($r->{seekable} && ($before->[7]!=$after->[7] || $before->[9]!=$after->[9])) {
            # Retry a chunk that overlapped a source change before publishing it.
            defined(sysseek($r->{fh},$at,SEEK_SET)) or read_failed();
            $r->{source_stat}=$after; next;
        }
        # Record bytes actually consumed before publishing any output. A caller
        # can truncate/rewrite immediately after seeing a row; a later reread
        # must never adopt those unconsumed bytes as the old generation's probe.
        if ($r->{seekable}) {
            my $window=($r->{probe}//'').$bytes; $window=substr($window,-$WINDOW) if length($window)>$WINDOW;
            $r->{probe_at}=$at+$n-length($window); $r->{probe}=$window;
            $r->{source_stat}=$before;
            if ($r->{digest}) {
                $r->{head}.=substr($bytes,0,$WINDOW-length($r->{head})) if length($r->{head})<$WINDOW && $at==length($r->{head});
                $r->{digest}->add($bytes); $r->{consumed}=$at+$n;
            }
        }
        $before_output->() if $before_output; # restrictions apply before each emitted batch
        while (length($bytes)) {
            my $end=index($bytes,"\n");
            my $part=$end<0 ? $bytes : substr($bytes,0,$end+1);
            substr($bytes,0,length($part),'');
            if (!$r->{skipping}) {
                $r->{buffer}.=$part;
                if (length($r->{buffer})>$LIMIT) {$r->{buffer}=''; $r->{skipping}=1}
            }
            if ($end>=0) {$code->($r->{skipping} ? undef : $r->{buffer}); $r->{buffer}=''; $r->{skipping}=0}
        }
    }
    if ($final && (length($r->{buffer}) || $r->{skipping})) {
        $code->($r->{skipping} ? undef : $r->{buffer}); $r->{buffer}=''; $r->{skipping}=0;
    }
}
sub open_source {
    my ($path)=@_;
    return in_parent($path->[0],sub {open_source($path->[1])}) if ref($path) eq 'ARRAY';
    my @s=lstat($path); return unless @s;
    read_failed() unless S_ISREG($s[2]) && $s[3]==1 && $s[4]==$<;
    sysopen my $fh,$path,O_RDONLY|O_NOFOLLOW|O_NONBLOCK or read_failed();
    my @opened=stat($fh); my @after=lstat($path);
    read_failed() unless @opened && @after && $s[0]==$opened[0] && $s[1]==$opened[1]
        && $s[0]==$after[0] && $s[1]==$after[1];
    return ($fh,\@opened);
}
sub key { return "$_[0][0]:$_[0][1]" }
sub in_parent {
    my ($parent,$code)=@_;
    sysopen my $cwd,'.',O_RDONLY or read_failed(); chdir $parent or read_failed();
    my @out; my $ok=eval {@out=$code->(); 1}; my $err=$@;
    chdir $cwd or read_failed(); die $err unless $ok; return @out;
}
sub directory {
    my ($path)=@_;
    return in_parent($path->[0],sub {directory($path->[1])}) if ref($path) eq 'ARRAY';
    my @s=lstat($path); return unless @s;
    read_failed() unless S_ISDIR($s[2]) && $s[4]==$< && !($s[2]&022);
    sysopen my $fh,$path,O_RDONLY|O_NOFOLLOW|O_NONBLOCK or read_failed();
    my @opened=stat($fh); my @after=lstat($path);
    read_failed() unless @opened && @after && $s[0]==$opened[0] && $s[1]==$opened[1]
        && $s[0]==$after[0] && $s[1]==$after[1];
    return $fh;
}
sub source_stat {
    my ($path)=@_;
    return in_parent($path->[0],sub {lstat($path->[1])}) if ref($path) eq 'ARRAY';
    return lstat($path);
}
sub archives {
    my ($root,$logs,$key)=@_; $logs//=directory(abs_path("$root/.loomy/logs")) or return ();
    # The directory read must be the one the policy snapshot was taken for.
    if (defined $key) {my @s=stat($logs); read_failed() unless @s && "$s[0]:$s[1]" eq $key}
    my ($dir)=directory([$logs,'archive']); return () unless $dir;
    return in_parent($dir,sub {
        opendir my $dh,'.' or read_failed();
        my @names=sort grep {/\Aevents-[A-Za-z0-9_.:-]+\.jsonl\z/} readdir $dh;
        closedir $dh or read_failed(); return map {[$dir,$_]} @names;
    });
}
sub tail_start {
    my ($fh,$size,$wanted)=@_; return ($size,0) unless $wanted;
    return (0,0) unless $size;
    defined(sysseek($fh,$size-1,SEEK_SET)) or read_failed();
    sysread($fh,my $last,1)==1 or read_failed();
    my $need=$wanted+($last eq "\n" ? 1 : 0); my $count=0; my $pos=$size;
    while ($pos>0) {
        my $amount=$pos>$LIMIT ? $LIMIT : $pos; $pos-=$amount;
        defined(sysseek($fh,$pos,SEEK_SET)) or read_failed();
        sysread($fh,my $block,$amount)==$amount or read_failed();
        my $at=length($block);
        while (($at=rindex($block,"\n",$at-1))>=0) {
            ++$count; return ($pos+$at+1,$wanted) if $count==$need;
            last if $at==0;
        }
    }
    return (0,$count+($last eq "\n" ? 0 : 1));
}
sub range {
    my ($fh,$start,$length)=@_; my $at=sysseek($fh,0,1); read_failed() unless defined $at;
    defined(sysseek($fh,$start,SEEK_SET)) or read_failed();
    my $n=sysread($fh,my $bytes,$length); read_failed() unless defined $n;
    defined(sysseek($fh,$at,SEEK_SET)) or read_failed(); return $bytes;
}
sub raw {
    my ($root,$mode,$n,$since,$follow,$all)=@_;
    die "invalid content export selection\n" unless defined($n) && $n =~ /\A[0-9]+\z/
        && ($since//'') =~ /\A(?:[0-9]{4}-[0-9]{2}(?:-[0-9]{2})?)?\z/ && ($follow//'') =~ /\A[01]\z/;
    my $ctx=context($root,$mode,1);
    my $physical=abs_path("$root/.loomy/logs"); return unless defined $physical;
    my ($logs)=directory($physical); read_failed() unless $logs;
    {my @s=stat($logs); read_failed() unless @s && "$s[0]:$s[1]" eq $ctx->{logs_key}}
    refresh($ctx);
    my $path=[$logs,'events.jsonl'];
    my $history=$all || length($since//'');
    my @archives=archives($root,$logs,$ctx->{logs_key}); my @paths=$history || !$follow ? (@archives,$path) : ($path);
    my %seen;
    for my $old (@archives) {my ($fh,$s)=open_source($old); $seen{key($s)}=1 if $fh}
    my @selected; my $left=0+$n;
    for my $file (reverse @paths) {
        my ($fh,$s)=open_source($file); next unless $fh;
        my ($start,$used)=$history ? (0,0) : tail_start($fh,$s->[7],$left);
        $left-=$used; $seen{key($s)}=1;
        # Keep the active inode across rotation, but do not hold one descriptor
        # per immutable archive: large histories must also work at normal limits.
        unshift @selected,[$file,$file eq $path ? $fh : undef,$s,$start]
            if $history || $used || ($follow && $file eq $path);
        last if !$history && !$left;
    }
    my $emit=sub {emit($ctx,$_[0],$since)}; my ($active,$active_stat);
    my $before=$follow ? sub {refresh($ctx)} : undef;
    for my $entry (@selected) {
        my ($file,$fh,$s,$start)=@$entry;
        unless ($fh) {
            my $current; ($fh,$current)=open_source($file);
            read_failed() unless $fh && key($current) eq key($s) && $current->[7]==$s->[7];
        }
        defined(sysseek($fh,$start,SEEK_SET)) or read_failed(); my $r=reader($fh,1,$follow && $file eq $path);
        drain($r,$emit,!$follow || $file ne $path,$before);
        if ($follow && $file eq $path) {$active=$r; $active_stat=$s}
    }
    return unless $follow;
    # Poll quickly while the journal is active and back off when idle.
    my $busy=time;
    while (1) {
        refresh($ctx); # Revocation/identity replacement is observed even while idle.
        my $worked=0;
        if ($active) {
            my @s=stat($active->{fh}); my $at=sysseek($active->{fh},0,1);
            if ($s[7]<$at || rewritten($active,\@s) || windows_changed($active)) {
                defined(sysseek($active->{fh},0,SEEK_SET)) or read_failed();
                $active=reader($active->{fh},1,1);
            }
            my $seen=$active->{consumed}; drain($active,$emit,0,$before);
            $worked=1 if ($active->{consumed}//0)!=($seen//0);
        }
        my @current=source_stat($path);
        if (@current && (!$active || key(\@current) ne key($active_stat))) {
            # Drain retained inodes before reopening by name. Discover intervening
            # immutable rotation segments as well, without replaying old archives.
            drain($active,$emit,1,$before) if $active;
            for my $file (archives($root,$logs,$ctx->{logs_key})) {
                my ($fh,$s)=open_source($file); next unless $fh;
                next if $seen{key($s)}++; drain(reader($fh,1),$emit,1,$before);
            }
            my ($fh,$s)=open_source($path);
            if ($fh) {$active=reader($fh,1,1); $active_stat=$s; $seen{key($s)}=1; $busy=time; next}
        }
        $busy=time if $worked;
        my $idle=time-$busy;
        sleep($idle<0.2 ? 0.001 : $idle<2 ? 0.01 : 0.05);
    }
}
# stdin for presentation filters is bounded: a larger input is refused visibly.
sub bounded_input {
    my $raw='';
    while (length($raw)<=$INPUT_LIMIT) {
        my $n=sysread(STDIN,my $chunk,65536); read_failed() unless defined $n; last unless $n; $raw.=$chunk;
    }
    return length($raw)>$INPUT_LIMIT ? undef : $raw;
}
sub too_large {message('INPUT_TOO_LARGE','Display refused: input exceeds 1 MiB.')}
sub escape_text {
    my ($t,$single)=@_; $t=decode('UTF-8',$t,FB_DEFAULT);
    $t=~s/[\r\n\t\x{2028}\x{2029}]/ /g if $single;
    # Visible, inert escapes: nothing here can steer a terminal, reorder text or hide in it.
    $t=~s/([\p{Cf}\x{2028}\x{2029}\x{e0000}-\x{e007f}])/sprintf('\\u{%04X}',ord $1)/ge;
    $t=~s/([\x00-\x08\x0b-\x1f\x7f-\x9f])/sprintf('\\x%02X',ord $1)/ge;
    if ($single && length($t)>$TITLE_LIMIT) {
        # Cap after escaping, on token boundaries, with a visible marker.
        my ($out,$n)=('',0);
        for my $tok ($t =~ /(\\u\{[0-9A-F]+\}|\\x[0-9A-F]{2}|.)/gs) {
            last if $n+length($tok)>$TITLE_LIMIT-5; $out.=$tok; $n+=length($tok);
        }
        $t=$out.'[...]';
    }
    return encode('UTF-8',$t);
}
# Short project label for committable reports: derived, never the persistent identity.
sub report_id {
    my ($root)=@_; my $ctx={root=>$root,logs_key=>logs_key($root)};
    my ($p,$stable)=snapshot($ctx,'structural'); unavailable($root) unless $p; read_failed() unless $stable;
    return substr(Digest::SHA::sha256_hex("loomy-report-v1\0".$p->{project_id}),0,12);
}
sub safe_display {
    my ($t,$single)=@_; $single=1 unless defined $single; $t=decode('UTF-8',$t,FB_DEFAULT);
    $t=~s/(?:\x1b\]|\x{9d})[^\x07\x1b\x{9c}]*(?:\x07|\x1b\\|\x{9c}|\z)//g;
    $t=~s/(?:\x1b[PX^_]|[\x{90}\x{98}\x{9e}\x{9f}])[^\x1b\x{9c}]*(?:\x1b\\|\x{9c}|\z)//g;
    $t=~s/(?:\x1b\[|\x{9b})[0-?]*[ -\/]*[@-~]//g;
    $t=~s/\x1b[ -\/]*[0-~]//g;
    $t=~s/[\x{202A}-\x{202E}\x{2066}-\x{2069}\x{200E}\x{200F}\x{061C}]//g;
    $t=~s/[\r\n\t\x{2028}\x{2029}]/ /g if $single;
    $t=~s/([\x00-\x08\x0b-\x1f\x7f-\x9f])/sprintf('\\x%02X',ord $1)/ge;
    return encode('UTF-8',$t);
}
sub field {
    my ($path,$key)=@_;
    die "invalid content export field\n" unless ($key//'') =~ /\A(?:name|id|title|status|phase)\z/;
    my ($fh,$before)=open_source($path); return '' unless $fh;
    my $raw='';
    while (length($raw)<$LIMIT) {my $n=sysread($fh,my $chunk,$LIMIT-length($raw)); read_failed() unless defined $n;
        last unless $n; $raw.=$chunk}
    my @after=stat($fh); my @entry=lstat($path);
    for my $s (\@after,\@entry) {
        read_failed() unless @$s && !grep {$before->[$_]!=$s->[$_]} (0,1,2,3,4,7,9,10);
    }
    if ($before->[7]>$LIMIT) {my $end=rindex($raw,"\n"); $raw=$end>=0 ? substr($raw,0,$end+1) : ''}
    if ($key eq 'name') {($raw)=$raw =~ /^---\r?\n(.*?)^---\r?$/ms; return '' unless defined $raw}
    my ($value)=$raw =~ /^\Q$key\E[:=][ \t]*(.*)$/m; return '' unless defined $value;
    $value =~ s/\r\z//;
    if ($key eq 'name') {$value =~ s/^"//; $value =~ s/"$//}
    return $value;
}
sub main {
    my ($command,@args)=@_; $|=1;
    if ($command eq 'events') {
        my $ctx=context($args[0],$args[1],0); refresh($ctx);
        drain(reader(\*STDIN),sub {emit($ctx,$_[0],'')},1);
    } elsif ($command eq 'csv') {
        my $ctx=context($args[0],'structural',0); refresh($ctx);
        print STDOUT "date_utc,type,role,agent,family,model,status,duration_s,messages,tokens_in,tokens_cached,tokens_out,cost_usd,cost_source\n" or read_failed();
        drain(reader(\*STDIN),sub {csv_row($ctx,$_[0])},1);
    } elsif ($command eq 'check') {context($args[0],$args[1],0)}
    elsif ($command eq 'history') {raw($args[0],'structural',0,'',0,1)}
    elsif ($command eq 'field') {print STDOUT field(@args) or read_failed()}
    elsif ($command eq 'raw') {raw(@args)}
    elsif ($command eq 'report-id') {print STDOUT report_id($args[0]) or read_failed()}
    elsif ($command eq 'display' || $command eq 'preview') {
        my $raw=bounded_input(); print STDOUT defined($raw) ? safe_display($raw,$command eq 'display') : too_large() or read_failed();
    } elsif ($command eq 'escape' || $command eq 'escape-line') {
        # The text that is previewed is exactly the text that is sent: refuse, never truncate.
        my $raw=bounded_input(); unless (defined $raw) {print STDERR too_large(); exit 1}
        print STDOUT escape_text($raw,$command eq 'escape-line') or read_failed();
    }
    else {die "invalid content export command\n"}
    close STDOUT or read_failed(); return 0;
}
unless (caller) {
    # Every invalid-identity state (missing, empty, short, unsafe, linked, unsafe .loomy) exits 1, the status of
    # every other Loomy refusal. Any other failure keeps perl's own status.
    my $rc=eval {main(@ARGV)};
    if (!defined $rc) {
        my $error=$@; $error='' unless defined $error;
        if ($IDENTITY_REFUSED) {print STDERR $error; exit 1}
        die $error;
    }
    exit($rc);
}
1;
