#!/usr/bin/env perl
# R2 T6 fixture helpers (hermetic; no provider, no network).
#   collector ROOT MODE READY   foreign live collector: takes the LOCK slot, records a claim per MODE, waits for stdin EOF
#   manifest ROOT...            byte/name/mode/mtime/inode manifest of everything under the given roots
#   identity ROOT               project identity + consent record for a fixture project
#   sweep NEEDLE ROOT...        lists the files under the roots whose bytes (or name) contain NEEDLE
# MODE: none (preprotocol collector, no claim) | restricted | unrestricted | stale-epoch | pid-reuse
use strict; use warnings;
use File::Find (); use Digest::SHA qw(sha256_hex); use JSON::PP (); use Cwd ();
my $lib=$ENV{LOOMY_HOME}.'/scripts/lib';
my $cmd=shift @ARGV // '';
my $json=JSON::PP->new->utf8->canonical;

sub claim_put { my ($logs,$c)=@_; my $p="$logs/collector-content-v1.json"; unlink $p; open my $f,'>',$p or die; print $f $json->encode($c)."\n"; close $f; chmod 0600,$p }

if ($cmd eq 'identity') {
    my ($root)=@ARGV; require "$lib/runtime-paths.pl"; require "$lib/content-policy.pl"; require "$lib/policy-record.pl";
    my $id='p'.('c' x 64); my $p="$root/.loomy/project-id";
    open my $f,'>',$p or die "identity: $!"; print $f "$id\n"; close $f; chmod 0600,$p;
    my $c=Loomy::ContentPolicy::defaults(); open $f,'>',"$root/.loomy/logs/content-policy.conf" or die; print $f map {"$_=$c->{$_}\n"} sort keys %$c; close $f; chmod 0600,"$root/.loomy/logs/content-policy.conf";
    Loomy::PolicyRecord::record_file($root);
    my $s=Loomy::ContentPolicy::policy_snapshot($root); die "identity not present\n" unless ($s->{identity_state}//'') eq 'present';
    print "$s->{project_id}\n"; exit 0;
}
if ($cmd eq 'collector') {
    my ($root,$mode,$ready)=@ARGV; $root=Cwd::abs_path($root); my $linger; ($mode,$linger)=($1,$2) if $mode =~ /\A([a-z-]+):([0-9]+)\z/;   # MODE:MS = release by itself after MS milliseconds
    require "$lib/runtime-paths.pl"; require "$lib/content-policy.pl"; require "$lib/collector-owner.pl"; require "$lib/collector-content.pl";
    my $ctx=Loomy::RuntimePaths::resolve($root); my $logs="$ctx->{root}/.loomy/logs";
    my $a=Loomy::CollectorOwner::try_acquire($ctx,$ENV{FIX_BUILD}//'fixture-collector',1); die "collector slot not owned\n" unless ($a->{status}//'') eq 'owned';
    my $request=Loomy::CollectorContent::request_for($root) or die "no request\n";
    my $facts=Loomy::CollectorOwner::inspect($ctx); my $rec=$facts->{record} // {};
    if ($mode eq 'restricted' || $mode eq 'unrestricted') {
        $request->{tasks_restricted}=$mode eq 'restricted' ? 1 : 0; Loomy::CollectorContent::write_claim($a->{guard},$ctx,$request) or die "claim not written\n";
    } elsif ($mode eq 'stale-epoch' || $mode eq 'pid-reuse') {
        # A claim of an earlier collector: same project, restricted, but not tied to this record (other epoch or birth).
        my %c=(protocol_version=>1,project_id=>$request->{project_id},collector_pid=>0+$$,collector_birth=>$rec->{birth},
            collector_epoch=>($mode eq 'stale-epoch' ? 'f' x 64 : $rec->{epoch}),journal_enabled=>1,tasks_restricted=>0);
        $c{collector_birth}='darwin-lstart:an earlier process that used this pid' if $mode eq 'pid-reuse';
        claim_put($logs,\%c);
    } elsif ($mode ne 'none') { die "unknown mode\n" }
    open my $r,'>',$ready or die; print $r "ready\n"; close $r;
    if (defined $linger) {select undef,undef,undef,$linger/1000} else {local $/; my $eof=<STDIN>}   # the parent closes our stdin to end the collector
    Loomy::CollectorContent::release($a->{guard},$ctx); exit 0;
}
if ($cmd eq 'manifest') {
    my @out;
    for my $root (@ARGV) {
        File::Find::find({no_chdir=>1,wanted=>sub {
            my $p=$File::Find::name; my @s=lstat($p) or return;
            my $rel=substr($p,length($root)); $rel='.' if $rel eq '';
            my $hash=-f _ ? do {open my $h,'<',$p or die; binmode $h; local $/; sha256_hex(<$h>)} : (-l _ ? 'link:'.readlink($p) : '-');
            push @out,join("\t",$rel,sprintf('%o',$s[2]),$s[7],$s[9],$s[1],$s[3],$hash);
        }},$root);
    }
    print map {"$_\n"} sort @out; exit 0;
}
if ($cmd eq 'sweep') {
    my ($needle,@roots)=@ARGV; my @hit;
    for my $root (@roots) {
        File::Find::find({no_chdir=>1,wanted=>sub {
            my $p=$File::Find::name; my @s=lstat($p) or return; push @hit,$p if index($p,$needle)>=0;
            return unless -f _ && !-l _; open my $h,'<',$p or return; binmode $h; local $/; my $b=<$h>; push @hit,$p if defined $b && index($b,$needle)>=0;
        }},$root);
    }
    print map {"$_\n"} sort @hit; exit 0;
}
die "unknown command\n";
