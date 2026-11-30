#!/usr/bin/env python3
"""R2-T1 P22 paired benchmark: legacy checkpoint_load/save (baseline) against the structural generation (candidate).

Usage: content-checkpoints.py BASELINE_TREE CANDIDATE_TREE OUT_DIR [--samples N] [--workloads a,b,...]
BASELINE_TREE is a checkout (git archive) of the base commit, CANDIDATE_TREE the T1 worktree. Results go to
OUT_DIR (normally .claude/r2-t1/), never into a tracked file. Synthetic data only; no provider is involved.

Frozen before measurement (R2-PLAN P22): cold p95 <= 80 ms; warm regression <= max(5 ms, 10%) p50.
Each paired sample runs baseline and candidate back to back, alternating the order, in fresh processes.
"""
import json, os, platform, resource, shutil, statistics, subprocess, sys, tempfile, time

WORKLOADS = ["small", "calls-1k", "dedup-8k", "paginated-missing", "shards-64", "restart-rotation"]
COLD_P95_MS = 80.0
COLD_REL = 1.10  # workloads whose baseline already misses COLD_P95_MS: candidate cold p95 <= baseline cold p95 x COLD_REL
WARM_ABS_MS, WARM_REL = 5.0, 0.10

WORKER = r'''
use strict; use warnings; use Time::HiRes qw(time);
use JSON::PP (); use Digest::SHA qw(sha256_hex); use File::Path qw(make_path);
my ($tree,$mode,$workload,$dir,$phase)=@ARGV;
require "$tree/scripts/lib/live-state.pl";
my $pid='p'.('e'x64); my $src="$dir/src"; my $root="$dir/proj";
my $legacy="$dir/logs/codex-native.idx";
my $ctx; if ($mode eq 'candidate') {require "$tree/scripts/lib/content-checkpoint.pl"; $ctx=Loomy::ContentCheckpoint::context($pid,[$src],[$root])}
sub ts {sprintf('2026-10-13T00:%02d:%02dZ',($_[0]/60)%60,$_[0]%60)}
sub build {
    my ($w)=@_; my %f; my %seen; my %sent; my %sessions;
    my $files=$w eq 'small' ? 20 : $w eq 'shards-64' ? 20000 : $w eq 'paginated-missing' ? 3000 : $w eq 'restart-rotation' ? 400 : 200;
    for my $i (1..$files) {
        my $p="$src/2026/10/13/rollout-".sprintf('%06d',$i)."-".('x'x80).".jsonl";
        $f{$p}={key=>"1:$i",offset=>$i*10,read_sig=>"1:$i:".($i*10).":1795706632.5",at_eof=>1,activity=>'idle',last_model=>'gpt-6-luna',last_effort=>'max',
            source_mtime=>1795706632,last_observed_ts=>ts($i),meta=>{id=>"agent-$i",parent=>'lead-1',role=>'default',cwd=>$root,metadata_protocol=>2,v2=>1},
            task=>'x' x 40};
        delete $f{$p}{task};
    }
    my $seen=$w eq 'dedup-8k' ? 8000 : $w eq 'small' ? 50 : 500;
    $seen{sha256_hex("k$_")}=1795706632 for 1..$seen;
    my $calls=$w eq 'calls-1k' ? 1000 : 5;
    # Claude-style session with calls is exercised through sent signatures (the structural map the writers keep).
    for my $i (1..$calls) {$sent{"start:cl:s1:c$i"}='1'; $sent{"end:cl:s1:c$i"}=ts($i).':ok'; $sent{"context:cl:s1:c$i"}=JSON::PP->new->canonical->encode({state=>'running',task=>"t$i"})}
    return {version=>2,files=>\%f,seen=>\%seen,sent=>\%sent,journal=>{key=>'3:4',offset=>7,at_eof=>1},rotation=>2};
}
my $json=JSON::PP->new->utf8->canonical;
if ($phase eq 'seed') {   # writes the historical (legacy) generation used by both arms as the starting point
    make_path("$dir/logs","$src","$root",{mode=>0700});
    my $s=build($workload);
    if ($workload eq 'paginated-missing') {delete $s->{files}{(sort keys %{$s->{files}})[$_]} for (0..9)}
    Loomy::LiveState::checkpoint_save($legacy,$s);
    if ($mode eq 'candidate') {   # first run: adopt the historical generation into the structural one (measured separately)
        my $a=time; my ($l)=Loomy::ContentCheckpoint::load($legacy,$ctx); Loomy::ContentCheckpoint::save($legacy,$l,$ctx); printf "%.3f\n",(time-$a)*1000;
    }
    exit 0;
}
my $t0=time;
my ($s,$origin);
if ($mode eq 'baseline') {$s=Loomy::LiveState::checkpoint_load($legacy)}
else {($s,$origin)=Loomy::ContentCheckpoint::load($legacy,$ctx)}
my $t_load=time;
$s->{rotation}=($s->{rotation}//0)+1;
if ($mode eq 'baseline') {Loomy::LiveState::checkpoint_save($legacy,$s)} else {Loomy::ContentCheckpoint::save($legacy,$s,$ctx)}
my $t_save=time;
my @warm;
for my $i (1..($phase eq 'warm' ? 15 : 0)) {
    $s->{rotation}++; my $a=time;
    if ($mode eq 'baseline') {Loomy::LiveState::checkpoint_save($legacy,$s)} else {Loomy::ContentCheckpoint::save($legacy,$s,$ctx)}
    push @warm,(time-$a)*1000;
}
@warm=sort {$a<=>$b} @warm;
printf "%.3f %.3f %.3f\n",($t_load-$t0)*1000,($t_save-$t_load)*1000,@warm ? $warm[$#warm/2] : 0;
'''

def pct(v, p):
    v = sorted(v); k = max(0, min(len(v) - 1, int(round(p * (len(v) - 1)))))
    return v[k]

def run_arm(tree, mode, workload, base, phase):
    d = os.path.realpath(tempfile.mkdtemp(prefix="p22-", dir=base)); os.chmod(d, 0o700)
    env = dict(os.environ, HOME=d, LOOMY_HOME=tree, LOOMY_TEST_GUARD="1")
    w = os.path.join(d, "worker.pl"); open(w, "w").write(WORKER)
    for ph in ("seed",):
        r = subprocess.run(["perl", w, tree, mode, workload, d, ph], env=env, capture_output=True, text=True)
        if r.returncode: raise SystemExit("seed failed: " + r.stderr[-400:])
        adopt = float(r.stdout.split()[0]) if r.stdout.split() else 0.0
    before = resource.getrusage(resource.RUSAGE_CHILDREN)
    t = time.time()
    out = subprocess.run(["perl", w, tree, mode, workload, d, phase], check=True, env=env, capture_output=True, text=True).stdout.split()
    wall = (time.time() - t) * 1000
    after = resource.getrusage(resource.RUSAGE_CHILDREN)
    rss = after.ru_maxrss / (1024.0 if platform.system() == "Darwin" else 1.0) / 1024.0  # MiB (macOS reports bytes)
    shutil.rmtree(d, ignore_errors=True)
    load, save, warm = (float(x) for x in out)
    return {"adopt": adopt, "load": load, "save": save, "cold": load + save, "warm": warm, "wall": wall, "rss_mib": rss}

def main():
    a = sys.argv[1:]
    if len(a) < 3: print(__doc__); return 2
    base_tree, cand_tree, out = os.path.abspath(a[0]), os.path.abspath(a[1]), os.path.abspath(a[2])
    samples = int(a[a.index("--samples") + 1]) if "--samples" in a else 30
    workloads = a[a.index("--workloads") + 1].split(",") if "--workloads" in a else WORKLOADS
    os.makedirs(out, exist_ok=True)
    scratch = os.path.realpath(tempfile.mkdtemp(prefix="p22-run-"))
    report = {"platform": platform.platform(), "machine": platform.machine(), "samples": samples,
              "thresholds": {"cold_p95_ms": COLD_P95_MS, "cold_rel": COLD_REL, "warm_abs_ms": WARM_ABS_MS, "warm_rel": WARM_REL}, "workloads": {}}
    failed = []
    for w in workloads:
        rows = {"baseline": [], "candidate": []}
        for i in range(samples):
            order = ("baseline", "candidate") if i % 2 == 0 else ("candidate", "baseline")
            for arm in order:
                tree = base_tree if arm == "baseline" else cand_tree
                rows[arm].append(run_arm(tree, arm, w, scratch, "warm"))
        res = {}
        for arm, r in rows.items():
            cold = [x["cold"] for x in r]; warm = [x["warm"] for x in r]
            res[arm] = {"cold_p50": statistics.median(cold), "cold_p95": pct(cold, .95), "warm_p50": statistics.median(warm), "warm_p95": pct(warm, .95),
                        "load_p50": statistics.median([x["load"] for x in r]), "save_p50": statistics.median([x["save"] for x in r]),
                        "rss_mib_p95": pct([x["rss_mib"] for x in r], .95), "adopt_p95": pct([x["adopt"] for x in r], .95)}
        b, c = res["baseline"], res["candidate"]
        res["warm_limit"] = max(b["warm_p50"] + WARM_ABS_MS, b["warm_p50"] * (1 + WARM_REL))
        res["cold_abs_ok"] = c["cold_p95"] <= COLD_P95_MS
        res["cold_rel_ok"] = c["cold_p95"] <= b["cold_p95"] * COLD_REL
        res["warm_ok"] = c["warm_p50"] <= res["warm_limit"]
        res["baseline_already_over_cold"] = b["cold_p95"] > COLD_P95_MS
        # A workload the baseline already misses is gated against the baseline (lead decision, R2-T1-REPORT.md); others keep 80 ms.
        res["cold_gate"] = "relative" if res["baseline_already_over_cold"] else "absolute"
        res["cold_ok"] = res["cold_rel_ok"] if res["baseline_already_over_cold"] else res["cold_abs_ok"]
        report["workloads"][w] = res
        if not (res["cold_ok"] and res["warm_ok"]): failed.append(w)
        print("%-18s base cold p50/p95 %.1f/%.1f warm %.2f | cand cold %.1f/%.1f warm %.2f (limit %.2f) rss %.0f MiB  %s" % (
            w, b["cold_p50"], b["cold_p95"], b["warm_p50"], c["cold_p50"], c["cold_p95"], c["warm_p50"], res["warm_limit"], c["rss_mib_p95"],
            "OK" if w not in failed else "GATE FAILED"), "(adopt p95 %.0f ms; cold gate %s)" % (c["adopt_p95"], res["cold_gate"]))
    report["failed"] = failed
    json.dump(report, open(os.path.join(out, "p22-%s-%s.json" % (platform.system().lower(), platform.machine())), "w"), indent=1, sort_keys=True)
    shutil.rmtree(scratch, ignore_errors=True)
    return 1 if failed else 0

if __name__ == "__main__":
    sys.exit(main())
