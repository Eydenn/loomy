# R2 P22 parity helper: prints the sha256 of every structural-v1 file after seed, load and four saves of one synthetic workload.
# Run once with JSON::XS available and once with LOOMY_TEST_HIDE_XS=1 (pure-Perl JSON path of hosts without JSON::XS):
# the printed lines must be identical. Synthetic data only.
use strict; use warnings;
use JSON::PP (); use Digest::SHA qw(sha256_hex); use File::Path qw(make_path remove_tree);
BEGIN {unshift @INC,sub {die "JSON::XS hidden by LOOMY_TEST_HIDE_XS\n" if ($ENV{LOOMY_TEST_HIDE_XS}//'') eq '1' && $_[1] eq 'JSON/XS.pm'; return}}
my ($repo,$work,$workload)=@ARGV; umask 0077;
require "$repo/scripts/lib/live-state.pl"; require "$repo/scripts/lib/content-checkpoint.pl";
my $dir="$work/pp"; remove_tree($dir); make_path("$dir/logs","$dir/src","$dir/proj",{mode=>0700}); chmod 0700,$dir,"$dir/logs";
my ($src,$root)=("$dir/src","$dir/proj"); my $legacy="$dir/logs/codex-native.idx";
my $ctx=Loomy::ContentCheckpoint::context('p'.('e'x64),[$src],[$root]);
sub ts {sprintf('2026-10-13T00:%02d:%02dZ',($_[0]/60)%60,$_[0]%60)}
my $files=$workload eq 'small' ? 20 : $workload eq 'shards-64' ? 20000 : $workload eq 'paginated-missing' ? 3000 : 200;
my (%f,%seen,%sent);
for my $i (1..$files) {
    $f{"$src/2026/10/13/rollout-".sprintf('%06d',$i)."-".('x'x80).".jsonl"}={key=>"1:$i",offset=>$i*10,read_sig=>"1:$i:".($i*10).":1795706632.5",at_eof=>1,activity=>'idle',
        last_model=>'gpt-6-luna',last_effort=>'max',source_mtime=>1795706632,last_observed_ts=>ts($i),
        meta=>{id=>"agent-$i",parent=>'lead-1',role=>'default',cwd=>$root,metadata_protocol=>2,v2=>1}};
}
if ($workload eq 'paginated-missing') {delete $f{(sort keys %f)[$_]} for 0..9}
$seen{sha256_hex("k$_")}=1795706632 for 1..($workload eq 'small' ? 50 : 500);
my $calls=$workload eq 'calls-1k' ? 1000 : 5;
for my $i (1..$calls) {$sent{"start:cl:s1:c$i"}='1'; $sent{"end:cl:s1:c$i"}=ts($i).':ok'; $sent{"context:cl:s1:c$i"}=JSON::PP->new->canonical->encode({state=>'running',task=>"t$i"})}
my $s={version=>2,files=>\%f,seen=>\%seen,sent=>\%sent,journal=>{key=>'3:4',offset=>7,at_eof=>1},rotation=>2};
sub digests {my $step=shift; my $d="$dir/logs/structural-v1"; opendir my $h,$d or return; for my $n (sort grep {!/^\.\.?\z/ && !/\.tmp\./} readdir $h) {
    open my $x,'<',"$d/$n" or next; binmode $x; local $/; my $b=<$x>; $b=~s/\Q$dir\E/DIR/g; printf "%s %s %s\n",$step,$n,sha256_hex($b)}}
Loomy::LiveState::checkpoint_save($legacy,$s);
my ($l,$origin)=Loomy::ContentCheckpoint::load($legacy,$ctx); print "load origin=$origin\n";
Loomy::ContentCheckpoint::save($legacy,$l,$ctx); digests('adopt');
for my $i (1..4) {$l->{rotation}++; Loomy::ContentCheckpoint::save($legacy,$l,$ctx); digests("save$i")}
my ($l2,$o2)=Loomy::ContentCheckpoint::load($legacy,$ctx); print "reload origin=$o2 files=".scalar(keys %{$l2->{files}//{}})."\n";
