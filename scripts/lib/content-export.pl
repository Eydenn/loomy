# Read-only export boundary. No label hydration, journal canonicalization or stores.
package Loomy::ContentExport;
use strict;
use warnings;
use Cwd qw(abs_path);
use Digest::SHA ();
use Encode qw(decode encode FB_DEFAULT);
use Fcntl qw(:DEFAULT :mode O_NOFOLLOW O_NONBLOCK SEEK_SET SEEK_END);
use JSON::PP ();
use POSIX qw(tcflush TCIFLUSH);
use Time::HiRes qw(sleep stat lstat);

my $LIB=abs_path(__FILE__); $LIB =~ s{/[^/]+$}{};
require "$LIB/content-policy.pl";
# ASCII escapes also keep authorized Unicode/bidi excerpts inert on a terminal.
my $JSON=JSON::PP->new->utf8->ascii->canonical->max_depth(32);
my $LIMIT=65536;

sub message {
    my ($key,$fallback)=@_; return ($ENV{"LOOMY_EXPORT_$key"}//$fallback)."\n";
}
sub unavailable { die message('UNAVAILABLE','Read-only policy unavailable: missing or invalid project identity.') }
sub refused { die message('REFUSED','Export refused: legacy excerpts require an existing grant for this project or direct human confirmation.') }
sub read_failed { die message('READ_FAILED','Export failed: journal could not be read safely.') }
sub restricted {
    return ($ENV{LOOMY_JOURNAL_TASKS}//'1') eq '0'
        || (exists($ENV{LOOMY_JOURNAL_CONTENT}) && $ENV{LOOMY_JOURNAL_CONTENT} ne 'legacy-excerpts');
}
sub context {
    my ($root,$mode,$human)=@_; $mode//='structural';
    die "invalid content export mode\n" unless $mode =~ /\A(?:structural|legacy-excerpts)\z/;
    my $p=eval {Loomy::ContentPolicy::export_policy_snapshot($root,'structural')}; unavailable() unless $p;
    my $ctx={root=>$root,mode=>$mode,project_id=>$p->{project_id}};
    if ($mode eq 'legacy-excerpts' && !restricted()) {
        my $grant=eval {Loomy::ContentPolicy::export_policy_snapshot($root,$mode)};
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
    return 0 unless Loomy::ContentPolicy::human_tty();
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
    my $p=eval {Loomy::ContentPolicy::export_policy_snapshot($ctx->{root},'structural')};
    unavailable() unless $p && $p->{project_id} eq $ctx->{project_id};
    if ($ctx->{mode} eq 'legacy-excerpts' && !restricted()) {
        my $grant=eval {Loomy::ContentPolicy::export_policy_snapshot($ctx->{root},'legacy-excerpts')};
        if ($grant) {unavailable() unless $grant->{project_id} eq $ctx->{project_id}; $p=$grant}
        elsif (defined($ctx->{confirmation_generation}) && $p->{valid}
            && $ctx->{confirmation_generation}==$p->{policy_generation}
            && !exists($ENV{LOOMY_JOURNAL_CONTENT}) && Loomy::ContentPolicy::human_tty()) {
            $p={%$p,journal_content=>'legacy-excerpts'};
        }
    }
    return $p;
}
sub line {
    my ($e)=@_; my %body=%$e; my ($ts,$type)=delete @body{qw(ts type)};
    my $scalar=sub {substr($JSON->encode([$_[0]]),1,-1)};
    my $prefix='{"ts":'.$scalar->($ts).',"type":'.$scalar->($type);
    $prefix.=',"id":'.$scalar->(delete $body{id}) if exists $body{id};
    return $prefix.(keys(%body) ? ','.substr($JSON->encode(\%body),1) : '}')."\n";
}
sub project {
    my ($ctx,$raw,$since)=@_; return unless defined($raw) && length($raw)<=$LIMIT;
    my $event=eval {$JSON->decode($raw)}; return unless ref($event) eq 'HASH';
    my $p=policy($ctx);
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
    my ($fh,$seekable,$watch)=@_; my $r={fh=>$fh,buffer=>'',skipping=>0,seekable=>$seekable};
    if ($seekable) {
        my $at=sysseek($fh,0,1); read_failed() unless defined $at;
        my $length=$at>128 ? 128 : $at;
        $r->{probe_at}=$at-$length; $r->{probe}=range($fh,$r->{probe_at},$length);
        $r->{source_stat}=[stat($fh)];
        if ($watch) {
            $r->{digest}=digest_prefix($fh,$at); $r->{consumed}=$at;
            unless ($r->{digest}) {
                defined(sysseek($fh,0,SEEK_SET)) or read_failed();
                $r->{probe}=''; $r->{probe_at}=0; $r->{consumed}=0;
                $r->{digest}=Digest::SHA->new(256); $r->{source_stat}=[stat($fh)];
            }
        }
    }
    return $r;
}
sub rewritten {
    my ($r,$new)=@_; my $old=$r->{source_stat};
    return 0 unless $r->{digest} && @$old && @$new && ($old->[7]!=$new->[7] || $old->[9]!=$new->[9]);
    return 1 if $new->[7]<$r->{consumed};
    # A timestamp change alone is not a new generation (touch and rename must
    # not replay). Recheck the consumed prefix on source changes, including a
    # rewrite followed by growth; size/window probes cannot prove an append.
    # The digest lives only in RAM, never in an event or scratch file.
    my $current=digest_prefix($r->{fh},$r->{consumed});
    my $changed=!$current || $current->hexdigest ne $r->{digest}->clone->hexdigest;
    $r->{source_stat}=$new unless $changed; return $changed;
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
    my ($r,$code,$final)=@_;
    while (1) {
        my $before=$r->{seekable} ? [stat($r->{fh})] : [];
        if ($r->{seekable} && rewritten($r,$before)) {
            defined(sysseek($r->{fh},0,SEEK_SET)) or read_failed();
            $r->{buffer}=''; $r->{skipping}=0; $r->{probe}=''; $r->{probe_at}=0;
            $r->{source_stat}=$before;
            if ($r->{digest}) {$r->{digest}=Digest::SHA->new(256); $r->{consumed}=0}
        }
        my $at=$r->{seekable} ? sysseek($r->{fh},0,1) : 0;
        my $n=sysread($r->{fh},my $bytes,$LIMIT); read_failed() unless defined $n;
        last unless $n;
        my $after=$r->{seekable} ? [stat($r->{fh})] : [];
        if ($r->{seekable} && (rewritten($r,$after) || (length($r->{probe})
            && range($r->{fh},$r->{probe_at},length($r->{probe})) ne $r->{probe}))) {
            defined(sysseek($r->{fh},0,SEEK_SET)) or read_failed();
            $r->{buffer}=''; $r->{skipping}=0; $r->{probe}=''; $r->{probe_at}=0;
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
            my $window=($r->{probe}//'').$bytes; $window=substr($window,-128) if length($window)>128;
            $r->{probe_at}=$at+$n-length($window); $r->{probe}=$window;
            $r->{source_stat}=$before;
            if ($r->{digest}) {$r->{digest}->add($bytes); $r->{consumed}=$at+$n}
        }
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
    my ($root,$logs)=@_; $logs//=directory(abs_path("$root/.loomy/logs")) or return ();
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
    policy($ctx);
    my $path=[$logs,'events.jsonl'];
    my $history=$all || length($since//'');
    my @archives=archives($root,$logs); my @paths=$history || !$follow ? (@archives,$path) : ($path);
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
    for my $entry (@selected) {
        my ($file,$fh,$s,$start)=@$entry;
        unless ($fh) {
            my $current; ($fh,$current)=open_source($file);
            read_failed() unless $fh && key($current) eq key($s) && $current->[7]==$s->[7];
        }
        defined(sysseek($fh,$start,SEEK_SET)) or read_failed(); my $r=reader($fh,1,$follow && $file eq $path);
        drain($r,$emit,!$follow || $file ne $path);
        if ($follow && $file eq $path) {$active=$r; $active_stat=$s}
    }
    return unless $follow;
    while (1) {
        policy($ctx); # Revocation/identity replacement is observed even while idle.
        if ($active) {
            my @s=stat($active->{fh}); my $at=sysseek($active->{fh},0,1);
            if ($s[7]<$at || rewritten($active,\@s) || (length($active->{probe})
                && range($active->{fh},$active->{probe_at},length($active->{probe})) ne $active->{probe})) {
                defined(sysseek($active->{fh},0,SEEK_SET)) or read_failed();
                $active=reader($active->{fh},1,1);
            }
            drain($active,$emit,0);
        }
        my @current=source_stat($path);
        if (@current && (!$active || key(\@current) ne key($active_stat))) {
            # Drain retained inodes before reopening by name. Discover intervening
            # immutable rotation segments as well, without replaying old archives.
            drain($active,$emit,1) if $active;
            for my $file (archives($root,$logs)) {
                my ($fh,$s)=open_source($file); next unless $fh;
                next if $seen{key($s)}++; drain(reader($fh,1),$emit,1);
            }
            my ($fh,$s)=open_source($path);
            if ($fh) {$active=reader($fh,1,1); $active_stat=$s; $seen{key($s)}=1; next}
        }
        sleep 0.05;
    }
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
        my $ctx=context($args[0],$args[1],0);
        drain(reader(\*STDIN),sub {emit($ctx,$_[0],'')},1);
    } elsif ($command eq 'csv') {
        my $ctx=context($args[0],'structural',0);
        print STDOUT "date_utc,type,role,agent,family,model,status,duration_s,messages,tokens_in,tokens_cached,tokens_out,cost_usd,cost_source\n" or read_failed();
        drain(reader(\*STDIN),sub {csv_row($ctx,$_[0])},1);
    } elsif ($command eq 'check') {context($args[0],$args[1],0)}
    elsif ($command eq 'history') {raw($args[0],'structural',0,'',0,1)}
    elsif ($command eq 'field') {print STDOUT field(@args) or read_failed()}
    elsif ($command eq 'raw') {raw(@args)}
    elsif ($command eq 'display' || $command eq 'preview') {local $/; print STDOUT safe_display(<STDIN>//'', $command eq 'display') or read_failed()}
    else {die "invalid content export command\n"}
    close STDOUT or read_failed(); return 0;
}
unless (caller) {exit(main(@ARGV))}
1;
