#!/usr/bin/env bash
# Bounded structural receipts only. Never pass commands, output, labels or errors.
# Existing diagnostic files outside diagnostics-v1 are never opened or changed.
# loomy_diagnostic_record <logs dir> <component> <stage> <tool> <version>
#                         <exit code> <error code> <duration seconds> <retry count>
# Bash 3.2 compatible; no UI or provider initialization.
loomy_diagnostic_record() {
  [[ $# == 9 ]] || return 2
  # Leak barrier: a project's logs directory tracked by Git (or unverifiable) never receives a receipt.
  if [[ "$1" == */.loomy/logs ]] && declare -F ai_journal_gate >/dev/null 2>&1; then
    ai_journal_gate "${1%/.loomy/logs}" || return 3
  fi
  perl -MJSON::PP -MFcntl=:DEFAULT,:flock,:mode,O_NOFOLLOW,O_NONBLOCK -MPOSIX=strftime -MFile::Spec -MCwd=abs_path -e '
    use strict; use warnings;
    my ($policy_module,$base,$component,$stage,$tool,$version,$exit,$error,$duration,$retry)=@ARGV;
    my $cap=65536;
    my $json=JSON::PP->new->canonical;
    my %stages=("desktop-resume"=>{resume=>1},"skill-install"=>{install=>1},
      repair=>{map {$_=>1} qw(update reinstall remove-shadow clean-reinstall install)});
    my %tools=("desktop-resume"=>{claude=>1,codex=>1},"skill-install"=>{npx=>1},repair=>{claude=>1,codex=>1});
    my %errors=map {$_=>1} qw(none launch_failed install_failed command_failed tool_unavailable);
    my @keys=sort qw(ts component stage tool version exit_code error_code duration_s retry_count);
    sub valid {
      my ($r)=@_;
      return 0 unless ref($r) eq "HASH" && join(",",sort keys %$r) eq join(",",@keys);
      return 0 if grep {ref($r->{$_}) || !defined($r->{$_})} @keys;
      return 0 unless $r->{ts}=~/\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z\z/;
      my ($c,$s,$t)=@$r{qw(component stage tool)};
      return 0 unless $stages{$c} && $stages{$c}{$s} && $tools{$c}{$t};
      return 0 unless $r->{version}=~/\A(?:unknown|[0-9]{1,6}\.[0-9]{1,6}\.[0-9]{1,6})\z/ && $errors{$r->{error_code}};
      for my $k (qw(exit_code duration_s retry_count)) {
        return 0 unless $r->{$k}=~/\A(?:0|[1-9][0-9]{0,9})\z/ && $r->{$k}<=2147483647;
      }
      return $r->{exit_code}<=255;
    }
    my $r={ts=>strftime("%Y-%m-%dT%H:%M:%SZ",gmtime),component=>$component,stage=>$stage,tool=>$tool,
      version=>$version,exit_code=>$exit,error_code=>$error,duration_s=>$duration,retry_count=>$retry};
    exit 2 unless valid($r);
    # Encode numeric fields as numbers after validating their bounded domains.
    $r->{$_}=0+$r->{$_} for qw(exit_code duration_s retry_count);
    my $row=$json->encode($r)."\n";
    exit 2 if length($row)>$cap;
    my $ok=eval {
      umask 0077;
      $policy_module=File::Spec->rel2abs($policy_module);
      $base=File::Spec->rel2abs($base);
      die unless $base=~m{\A/} && $base!~/[\x00-\x1f\x7f]/;
      if ($base=~m{\A(.+)/\.loomy/logs\z}) {
        my $project=abs_path($1)//die;
        if (-l "$project/.loomy" || -l "$project/.loomy/logs") {
          # Reuse the read-only registered-worktree check, without creating identity.
          require $policy_module;
          my $policy=Loomy::ContentPolicy::policy_snapshot($project);
          die if $policy->{identity_state} eq "invalid" || $policy->{policy_state} eq "invalid";
          $base=abs_path("$project/.loomy/logs")//die;
        } else {$base="$project/.loomy/logs"}
      } elsif ($base=~m{\A(.+)/loomy/logs\z}) {
        # The caller selects its config root; links below that root remain refused.
        my $anchor=$1; my @missing;
        while (!lstat($anchor)) {
          die unless $!{ENOENT} && $anchor=~s{/([^/]+)\z}{};
          unshift @missing,$1;
        }
        $anchor=abs_path($anchor)//die;
        $base=join("/",$anchor,@missing,"loomy","logs");
      } else {die}
      my @parts=grep {length && $_ ne "."} split m{/},$base;
      die if grep {$_ eq ".."} @parts;
      push @parts,"diagnostics-v1";
      sysopen my $root,"/",O_RDONLY|O_NOFOLLOW|O_NONBLOCK or die;
      chdir $root or die;
      my @dirs;
      my $parent=$root;
      for my $name (@parts) {
        my @before=lstat($name);
        if (!@before) {
          die unless $!{ENOENT};
          unless (mkdir($name,0700)) {die unless $!{EEXIST}}
          @before=lstat($name);
        }
        die unless @before && S_ISDIR($before[2]) && ($before[4]==$< || $before[4]==0);
        # A root-owned sticky system temp parent is allowed, never a receipt directory.
        my $mask=$name eq ".loomy" && $before[4]==$< ? 0002 : 0022;
        die if ($before[2]&$mask) && !($before[4]==0 && ($before[2]&01000));
        sysopen my $dir,$name,O_RDONLY|O_NOFOLLOW|O_NONBLOCK or die;
        my @opened=stat($dir);
        die unless @opened && $before[0]==$opened[0] && $before[1]==$opened[1] && $before[2]==$opened[2] && $before[4]==$opened[4];
        push @dirs,[$parent,$name,$dir,\@opened];
        chdir $dir or die;
        $parent=$dir;
      }
      my @private=stat($parent);
      die unless $private[4]==$< && ($private[2]&07777)==0700;
      my $name=$component eq "repair" ? "repair-$tool.jsonl" : "$component.jsonl";
      my $file;
      unless (sysopen $file,$name,O_RDWR|O_CREAT|O_EXCL|O_NOFOLLOW|O_NONBLOCK,0600) {
        die unless $!{EEXIST};
        sysopen $file,$name,O_RDWR|O_NOFOLLOW|O_NONBLOCK or die;
      }
      sub safe_file {
        my ($h,$name)=@_; my @f=stat($h); my @n=lstat($name);
        die unless @f && @n && S_ISREG($f[2]) && $f[4]==$< && $f[3]==1 && ($f[2]&07777)==0600
          && $f[0]==$n[0] && $f[1]==$n[1] && $f[2]==$n[2] && $f[3]==$n[3] && $f[4]==$n[4];
        return @f;
      }
      safe_file($file,$name);
      flock($file,LOCK_EX) or die;
      my @s=safe_file($file,$name);
      die if $s[7]>$cap;
      my $raw="";
      while (length($raw)<=$cap) {
        my $n=sysread($file,my $chunk,$cap+1-length($raw));
        die unless defined($n); last unless $n; $raw.=$chunk;
      }
      die if length($raw)>$cap || (length($raw) && $raw!~/\n\z/);
      my @rows=length($raw) ? split(/\n/,$raw) : ();
      for my $line (@rows) {
        my $old=eval {$json->decode($line)};
        die unless valid($old) && $old->{component} eq $component && $old->{tool} eq $tool;
      }
      push @rows,substr($row,0,-1);
      my $bytes=length($raw)+length($row);
      $bytes-=length(shift(@rows))+1 while $bytes>$cap;
      my $out=join("\n",@rows)."\n";
      # Pinned ancestors and the file must still name the opened objects.
      for my $d (@dirs) {
        chdir $d->[0] or die; my @now=lstat($d->[1]); my $old=$d->[3];
        die unless @now && $now[0]==$old->[0] && $now[1]==$old->[1] && $now[2]==$old->[2] && $now[4]==$old->[4];
      }
      chdir $parent or die;
      safe_file($file,$name);
      seek($file,0,0) or die;
      my $at=0;
      while ($at<length($out)) {my $n=syswrite($file,$out,length($out)-$at,$at); die unless defined($n) && $n>0; $at+=$n}
      truncate($file,length($out)) or die;
      close $file or die;
      1;
    };
    # Raw OS error strings and paths never enter a receipt or the caller output.
    exit($ok ? 0 : 1);
  ' "${BASH_SOURCE[0]%/*}/content-policy.pl" "$@" 2>/dev/null
}
