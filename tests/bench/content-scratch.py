#!/usr/bin/env python3
"""Bounded synthetic R2-T2 measurements; never invokes a real provider.

The default mode checks the public bridges in a native venue able to verify
process birth and boot identity. --parser-only measures the production parser
through its module fixture without weakening the production lease checks.
"""

import argparse
import hashlib
import json
import os
from pathlib import Path
import resource
import signal
import subprocess
import sys
import tempfile
import threading


REPO = Path(__file__).resolve().parents[2]
CHUNK = 65536
CAPTURE_LIMIT = 1048576
RSS_GROWTH_LIMIT = 32 * 1048576


def rss_bytes():
    value = resource.getrusage(resource.RUSAGE_CHILDREN).ru_maxrss
    return int(value if sys.platform == "darwin" else value * 1024)


def expected_result(size, newline=False):
    digest = hashlib.sha256()
    block = b"x" * CHUNK
    remaining = size
    while remaining:
        count = min(remaining, CHUNK)
        digest.update(block[:count])
        remaining -= count
    if newline:
        digest.update(b"\n")
    return digest.hexdigest()


def isolated_env(work):
    env = {
        "PATH": f"{REPO}/tests/stubs:/usr/bin:/bin:/usr/sbin:/sbin",
        "HOME": str(work / "home"),
        "XDG_CONFIG_HOME": str(work / "config"),
        "XDG_STATE_HOME": str(work / "state"),
        "XDG_CACHE_HOME": str(work / "cache"),
        "XDG_RUNTIME_DIR": str(work / "runtime"),
        "TMPDIR": str(work / "scratch-base"),
        "CODEX_HOME": str(work / "codex"),
        "CLAUDE_CONFIG_DIR": str(work / "claude"),
        "LOOMY_HOME": str(REPO),
        "LOOMY_CODEX_BIN": str(REPO / "tests/stubs/codex"),
        "LOOMY_TEST_GUARD": "1",
        "LOOMY_TEST_STUBS": str(REPO / "tests/stubs"),
        "LOOMY_LANG": "en",
        "LOOMY_UI_LANG": "en",
        "LOOMY_CATALOG_CHECK": "0",
        "LOOMY_NO_AUTOUPDATE": "1",
        "LOOMY_NO_REPAIR": "1",
        "LOOMY_START_WATCH": "0",
        "NO_COLOR": "1",
        "LC_ALL": "C",
        "TZ": "UTC",
    }
    for key in ("HOME", "XDG_CONFIG_HOME", "XDG_STATE_HOME", "XDG_CACHE_HOME",
                "XDG_RUNTIME_DIR", "TMPDIR", "CODEX_HOME", "CLAUDE_CONFIG_DIR"):
        Path(env[key]).mkdir(mode=0o700, parents=True)
    (work / "config/loomy").mkdir(mode=0o700)
    (work / "config/loomy/config").write_text("plan_claude=pro\nplan_codex=business\n")
    return env


def fixture_grant(root, env):
    # The existing test grant uses the real transaction with localized human
    # input doubles; production origin/TTY requirements remain unchanged.
    program = r'''
require shift;
my $root=shift;
no warnings "redefine";
local *Loomy::ContentPolicy::human_tty=sub {1};
local *Loomy::ContentPolicy::_answer=sub {return 1};
Loomy::ContentPolicy::first_use($root);
die "fixture grant failed" unless
  Loomy::ContentPolicy::policy_snapshot($root)->{private_results} eq "on";
'''
    subprocess.run(["/usr/bin/perl", "-e", program,
                    str(REPO / "scripts/lib/content-policy.pl"), str(root)],
                   env=env, check=True, stdout=subprocess.DEVNULL,
                   stderr=subprocess.PIPE)


def stream_command(command, env, cwd):
    process = subprocess.Popen(command, cwd=cwd, env=env, stdout=subprocess.PIPE,
                               stderr=subprocess.PIPE, start_new_session=True)
    tail = bytearray()
    timed_out = []

    def stop_owned_group():
        timed_out.append(True)
        try:
            os.killpg(process.pid, signal.SIGTERM)
        except ProcessLookupError:
            return

    timeout = threading.Timer(120, stop_owned_group)
    timeout.start()

    def stderr_reader():
        while True:
            chunk = process.stderr.read(CHUNK)
            if not chunk:
                break
            tail.extend(chunk)
            del tail[:-CHUNK]

    reader = threading.Thread(target=stderr_reader)
    reader.start()
    digest = hashlib.sha256()
    total = 0
    while True:
        chunk = process.stdout.read(CHUNK)
        if not chunk:
            break
        total += len(chunk)
        digest.update(chunk)
    status = process.wait()
    timeout.cancel()
    reader.join()
    process.stdout.close()
    process.stderr.close()
    if timed_out:
        status = 124
    return status, total, digest.hexdigest(), tail.decode("utf-8", "replace")


def sample(provider, size, capture, parser_only):
    with tempfile.TemporaryDirectory(prefix="loomy-r2-bench-", dir="/tmp") as name:
        work = Path(name).resolve()
        env = isolated_env(work)
        if parser_only:
            command = ["/usr/bin/perl", str(REPO / "tests/fixtures/content-bridge-stream.pl"),
                       "--parse-bench", provider, str(size), "1" if capture == "on" else "0"]
            completed = subprocess.run(command, env=env, cwd=work, capture_output=True,
                                       timeout=300)
            if completed.returncode:
                return {"status": "failed", "exit": completed.returncode,
                        "reason": completed.stderr[-CHUNK:].decode("utf-8", "replace")}
            facts = json.loads(completed.stdout)
            facts.update(provider=provider, size=size, capture=capture,
                         rss_bytes=rss_bytes(), mode="parser")
            facts["passed"] = (
                facts.get("status") == 0
                and facts.get("result_bytes") == size
                and facts.get("result_sha256") == expected_result(size)
                and facts.get("max_read_bytes", CHUNK + 1) <= CHUNK
                and facts.get("error_window_bytes", CHUNK + 1) <= CHUNK
                and facts.get("capture_bytes", CAPTURE_LIMIT + 2) <= CAPTURE_LIMIT + 1
            )
            return facts
        root = work / "project"
        (root / ".loomy").mkdir(mode=0o700, parents=True)
        if capture == "on":
            fixture_grant(root, env)
        env.update(STUB_STREAM_BYTES=str(size), STUB_STREAM_SCENARIO="success")
        expected_claude = None
        if provider == "claude":
            producer = ["/usr/bin/perl", str(REPO / "tests/fixtures/content-bridge-stream.pl"),
                        "--produce", "claude", str(size), "success"]
            code, count, digest, _ = stream_command(producer, env, work)
            if code:
                raise RuntimeError("synthetic Claude producer failed")
            expected_claude = count, digest
        command = ["/bin/bash", str(REPO / f"scripts/loomy-delegate-{provider}.sh"),
                   "reviewer", "synthetic bounded stream benchmark"]
        status, total, digest, error = stream_command(command, env, root)
        result = {"provider": provider, "size": size, "capture": capture,
                  "mode": "bridge", "exit": status, "caller_bytes": total,
                  "caller_sha256": digest, "rss_bytes": rss_bytes()}
        if status:
            result.update(passed=False, reason=error)
            return result
        # Compare Claude's raw envelope without decoding its large result.
        result["passed"] = ((total, digest) == expected_claude if provider == "claude"
                            else total == size + 1
                            and digest == expected_result(size, newline=True))
        result["scratch_removed"] = not any(Path(env["TMPDIR"]).iterdir())
        result["passed"] &= result["scratch_removed"]
        journal = root / ".loomy/logs/events.jsonl"
        events = [json.loads(line) for line in journal.read_bytes().splitlines()]
        result["starts"] = sum(event.get("type") == "delegation_start" for event in events)
        result["terminals"] = sum(event.get("type") == "delegation" for event in events)
        result["passed"] &= result["starts"] == result["terminals"] == 1
        if capture == "on" and size >= CAPTURE_LIMIT:
            private = root / ".loomy/memory/private-results-v1"
            result["oversize_not_retained"] = not private.exists() or not any(private.iterdir())
            result["oversize_visible"] = "Private result unavailable" in error
            result["passed"] &= result["oversize_not_retained"] and result["oversize_visible"]
        return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--parser-only", action="store_true")
    parser.add_argument("--sizes", default="0,1048576,67108864")
    parser.add_argument("--providers", default="claude,codex")
    parser.add_argument("--capture", choices=("off", "on", "both"), default="both")
    parser.add_argument("--worker", action="store_true", help=argparse.SUPPRESS)
    args = parser.parse_args()
    if args.worker:
        print(json.dumps(sample(args.providers, int(args.sizes), args.capture,
                                args.parser_only), sort_keys=True))
        return
    sizes = [int(value) for value in args.sizes.split(",")]
    if any(size < 0 for size in sizes):
        parser.error("sizes must be nonnegative")
    captures = ("off", "on") if args.capture == "both" else (args.capture,)
    records = []
    passed = True
    for provider in args.providers.split(","):
        if provider not in ("claude", "codex"):
            parser.error("providers must be claude,codex")
        for capture in captures:
            for size in sizes:
                command = [sys.executable, str(Path(__file__).resolve()), "--worker",
                           "--providers", provider, "--sizes", str(size),
                           "--capture", capture]
                if args.parser_only:
                    command.append("--parser-only")
                done = subprocess.run(command, capture_output=True, text=True, timeout=360)
                if done.returncode:
                    record = {"provider": provider, "size": size, "capture": capture,
                              "passed": False, "reason": done.stderr[-CHUNK:]}
                else:
                    record = json.loads(done.stdout)
                records.append(record)
                print(json.dumps(record, sort_keys=True), flush=True)
                passed &= bool(record.get("passed"))
            measured = {r["size"]: r for r in records
                        if r.get("provider") == provider and r.get("capture") == capture
                        and r.get("passed")}
            if 1048576 in measured and 67108864 in measured:
                growth = measured[67108864]["rss_bytes"] - measured[1048576]["rss_bytes"]
                within_limit = growth <= RSS_GROWTH_LIMIT
                print(json.dumps({"provider": provider, "capture": capture,
                                  "rss_growth_bytes": growth,
                                  "rss_limit_bytes": RSS_GROWTH_LIMIT,
                                  "passed": within_limit}, sort_keys=True), flush=True)
                passed &= within_limit
    sys.exit(0 if passed else 1)


if __name__ == "__main__":
    main()
