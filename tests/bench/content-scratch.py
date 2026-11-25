#!/usr/bin/env python3
"""Hermetic bridge lifecycle/RSS checks, without real provider calls.

--synthetic-identity uses a private Perl launcher with module-local identity
functions. Its bridge coverage is synthetic and never native acceptance.
Each RSS sample runs in a fresh worker and uses a child high-water mark.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import resource
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import threading
import time

REPO = Path(__file__).resolve().parents[2]
FIXTURE = REPO / 'tests/fixtures/content-bridge-stream.pl'
CHUNK = 65536
CAPTURE_LIMIT = 1048576
RSS_GROWTH_LIMIT = 32 * 1048576
DIAGNOSTIC_LIMIT = 2 * CHUNK + 16384
TASK_CANARY = 'R2_PRIVATE_TASK_CANARY_90c8b714'
RESULT_CANARY = 'R2_PRIVATE_RESULT_CANARY_235ee714'
ERROR_CANARY = 'R2_PRIVATE_ERROR_CANARY_072fc9ad'


def rss_bytes(usage):
    return int(usage.ru_maxrss if sys.platform == 'darwin' else usage.ru_maxrss * 1024)


def expected_result(size, newline=False):
    digest = hashlib.sha256()
    while size:
        count = min(size, CHUNK)
        digest.update(b'x' * count)
        size -= count
    if newline:
        digest.update(b'\n')
    return digest.hexdigest()


def isolated_env(work, synthetic=False):
    env = {
        'PATH': f'{REPO}/tests/stubs:/usr/bin:/bin:/usr/sbin:/sbin',
        'HOME': str(work / 'home'), 'XDG_CONFIG_HOME': str(work / 'config'),
        'XDG_STATE_HOME': str(work / 'state'), 'XDG_CACHE_HOME': str(work / 'cache'),
        'XDG_RUNTIME_DIR': str(work / 'runtime'), 'TMPDIR': str(work / 'scratch-base'),
        'CODEX_HOME': str(work / 'codex'), 'CLAUDE_CONFIG_DIR': str(work / 'claude'),
        'LOOMY_HOME': str(REPO), 'LOOMY_CODEX_BIN': str(REPO / 'tests/stubs/codex'),
        'LOOMY_TEST_GUARD': '1', 'LOOMY_TEST_STUBS': str(REPO / 'tests/stubs'),
        'LOOMY_TEST_GUARD_LOG': str(work / 'guard.log'), 'LOOMY_LANG': 'en',
        'LOOMY_UI_LANG': 'en', 'LOOMY_CATALOG_CHECK': '0', 'LOOMY_NO_AUTOUPDATE': '1',
        'LOOMY_NO_REPAIR': '1', 'LOOMY_START_WATCH': '0', 'LOOMY_BRIDGE_OK': '1',
        'STUB_LOG': str(work / 'provider-calls'), 'STUB_START_FILE': str(work / 'provider-starts'),
        'STUB_PID_FILE': str(work / 'provider.pid'), 'NO_COLOR': '1', 'LC_ALL': 'C', 'TZ': 'UTC',
    }
    # All components use current wall time; no historical native/fixture clock
    # leaks into grants, provider resets or bridge journal events.
    for key in ('HOME', 'XDG_CONFIG_HOME', 'XDG_STATE_HOME', 'XDG_CACHE_HOME',
                'XDG_RUNTIME_DIR', 'TMPDIR', 'CODEX_HOME', 'CLAUDE_CONFIG_DIR'):
        Path(env[key]).mkdir(mode=0o700, parents=True)
    (work / 'config/loomy').mkdir(mode=0o700)
    (work / 'config/loomy/config').write_text('plan_claude=pro\nplan_codex=business\n')
    root = work / 'project'
    (root / '.loomy').mkdir(mode=0o700, parents=True)
    (root / '.loomy/brief.md').write_text('---\nai_mode: SOLO\nai_lead: codex\nbudget: equilibre\n---\n')
    env['LOOMY_PROJECT_ROOT'] = str(root)
    if synthetic:
        launcher = work / 'synthetic-bin'
        launcher.mkdir(mode=0o700)
        perl = launcher / 'perl'
        perl.write_text("#!/bin/sh\nexec /usr/bin/perl '" + str(FIXTURE) + "' --identity-cli \"$@\"\n")
        perl.chmod(0o700)
        env['PATH'] = str(launcher) + ':' + env['PATH']
    return env, root


def fixture_grant(root, env):
    program = r'''
require shift; my $root=shift;
no warnings "redefine";
local *Loomy::ContentPolicy::human_tty=sub {1};
local *Loomy::ContentPolicy::_answer=sub {return 1};
local *Loomy::ContentPolicy::_message=sub {return "fixture"};
Loomy::ContentPolicy::first_use($root);
die "fixture grant failed" unless
+  Loomy::ContentPolicy::policy_snapshot($root)->{private_results} eq "on";
'''.replace('\n+', '\n')
    subprocess.run(['/usr/bin/perl', '-e', program, str(REPO / 'scripts/lib/content-policy.pl'), str(root)],
                   env=env, check=True, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, timeout=20)


def alive(pid):
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False


def provider_pids(env):
    path = Path(env['STUB_START_FILE'])
    return [int(line.split()[-1]) for line in path.read_text().splitlines() if line.strip()] if path.exists() else []


def stop_owned(process, env):
    # Only this Popen and PIDs recorded by its trusted provider stubs are used.
    # No shared process/session census or broad cleanup is permitted.
    for pid in provider_pids(env) + [process.pid]:
        for sig in (signal.SIGTERM, signal.SIGKILL):
            try:
                os.killpg(pid, sig)
            except ProcessLookupError:
                try:
                    os.kill(pid, sig)
                except ProcessLookupError:
                    pass


def stream_command(command, env, cwd, action=None, broken_output=False, slow_output=False, timeout=90, stderr_capture=None):
    process = subprocess.Popen(command, cwd=cwd, env=env, stdout=subprocess.PIPE,
                               stderr=subprocess.PIPE, start_new_session=True)
    totals = {'caller_bytes': 0, 'stderr_bytes': 0}
    tail, digest, expired = bytearray(), hashlib.sha256(), []

    def read_output():
        while True:
            chunk = process.stdout.read(CHUNK)
            if not chunk:
                return
            totals['caller_bytes'] += len(chunk)
            digest.update(chunk)
            if slow_output:
                time.sleep(.002)

    def read_error():
        while True:
            chunk = process.stderr.read(CHUNK)
            if not chunk:
                return
            totals['stderr_bytes'] += len(chunk)
            tail.extend(chunk)
            del tail[:-CHUNK]
            if stderr_capture is not None:
                stderr_capture.extend(chunk[:max(0, DIAGNOSTIC_LIMIT - len(stderr_capture))])

    def expire():
        expired.append(True)
        stop_owned(process, env)

    readers = [threading.Thread(target=read_error)]
    if broken_output:
        process.stdout.close()
    else:
        readers.append(threading.Thread(target=read_output))
    for reader in readers:
        reader.start()
    timer = threading.Timer(timeout, expire)
    timer.start()
    action_result = None
    try:
        if action:
            action_result = action(process, env, cwd)
        while True:
            try:
                _, status, usage = os.wait4(process.pid, 0)
                break
            except InterruptedError:
                continue
        process.returncode = os.waitstatus_to_exitcode(status)
    except BaseException:
        stop_owned(process, env)
        process.wait(timeout=10)
        raise
    finally:
        timer.cancel()
        for reader in readers:
            reader.join(timeout=10)
        if any(reader.is_alive() for reader in readers):
            stop_owned(process, env)
            raise AssertionError('owned output pipes remained open after bridge exit')
        if not broken_output:
            process.stdout.close()
        process.stderr.close()
    assert not expired, 'owned bridge timed out'
    return dict(totals, exit=process.returncode, caller_sha256=digest.hexdigest(),
                stderr_tail=tail.decode('utf-8', 'replace'), rss_bytes=rss_bytes(usage), action=action_result)


def events(root):
    path = root / '.loomy/logs/events.jsonl'
    return [json.loads(line) for line in path.read_bytes().splitlines()] if path.exists() else []


def lifecycle_facts(root):
    rows = events(root)
    starts = [row for row in rows if row.get('type') == 'delegation_start']
    ends = [row for row in rows if row.get('type') == 'delegation']
    by_id = {row['id']: row for row in starts}
    assert len(by_id) == len(starts), 'duplicate start identity'
    assert len({row['id'] for row in ends}) == len(ends), 'duplicate terminal identity'
    for row in ends:
        assert row['id'] in by_id, 'terminal without start'
        for key in ('id', 'role', 'family', 'model', 'effort', 'requested', 'requested_model', 'off_routing', 'sandbox'):
            assert row.get(key) == by_id[row['id']].get(key), f'terminal {key} drift'
    assert not [row for row in rows if row.get('type') == 'usage'], 'duplicate bridge accounting row'
    for path in (root / '.loomy').rglob('*'):
        if path.is_file() and 'private-results-v1' not in path.parts:
            for canary in (TASK_CANARY, RESULT_CANARY, ERROR_CANARY):
                assert canary.encode() not in path.read_bytes(), f'content in structural {path.name}'
    return starts, ends


def scratch_removed(env):
    return not any(Path(env['TMPDIR']).iterdir())


def bridge_command(provider):
    return ['/bin/bash', str(REPO / f'scripts/loomy-delegate-{provider}.sh'),
            'reviewer', '--effort', 'low', TASK_CANARY]


def assert_complete(root, env, result, successful=True):
    starts, ends = lifecycle_facts(root)
    assert len(starts) == len(ends) == 1, 'expected one start and one terminal'
    assert len(provider_pids(env)) == 1, 'provider retried or not launched'
    assert (result['exit'] == 0) == successful, result['stderr_tail'][-1600:]
    assert (ends[0]['status'] == 'ok') == successful, 'terminal success disagrees with delivery/cleanup'
    assert scratch_removed(env), 'owned scratch remains'
    guard = Path(env['LOOMY_TEST_GUARD_LOG'])
    assert not guard.exists() or not guard.stat().st_size, 'trusted provider guard rejected call'
    return ends[0]


def sample(provider, size, capture, parser_only=False, synthetic=False):
    with tempfile.TemporaryDirectory(prefix='loomy-r2-bench-', dir='/tmp') as name:
        work = Path(name).resolve()
        env, root = isolated_env(work, synthetic)
        mode = 'parser' if parser_only else 'synthetic-bridge' if synthetic else 'native-bridge-stub'
        if parser_only:
            done = subprocess.run(['/usr/bin/perl', str(FIXTURE), '--parse-bench', provider,
                                   str(size), '1' if capture == 'on' else '0'],
                                  env=env, cwd=work, capture_output=True, timeout=180)
            assert done.returncode == 0, done.stderr[-1600:].decode('utf-8', 'replace')
            facts = json.loads(done.stdout)
            facts.update(provider=provider, size=size, capture=capture,
                         rss_bytes=rss_bytes(resource.getrusage(resource.RUSAGE_CHILDREN)), mode=mode)
            assert facts['status'] == 0 and facts['result_bytes'] == size
            assert facts['result_sha256'] == expected_result(size)
            assert facts['max_read_bytes'] <= CHUNK and facts['error_window_bytes'] <= CHUNK
            assert facts['capture_bytes'] <= CAPTURE_LIMIT + 1
            assert facts['capture_available'] == int(capture == 'on' and size <= CAPTURE_LIMIT)
            facts['passed'] = True
            return facts
        if capture == 'on':
            fixture_grant(root, env)
        env.update(STUB_STREAM_BYTES=str(size), STUB_STREAM_SCENARIO='success')
        expected_claude = None
        if provider == 'claude':
            produced = stream_command(['/usr/bin/perl', str(FIXTURE), '--produce', 'claude', str(size), 'success'], env, work)
            assert produced['exit'] == 0, 'synthetic Claude producer failed'
            expected_claude = produced['caller_bytes'], produced['caller_sha256']
        result = stream_command(bridge_command(provider), env, root, slow_output=True)
        terminal = assert_complete(root, env, result)
        if provider == 'claude':
            assert (result['caller_bytes'], result['caller_sha256']) == expected_claude, 'Claude caller bytes changed'
        else:
            assert result['caller_bytes'] == size + 1 and result['caller_sha256'] == expected_result(size, True), 'Codex caller bytes changed'
        expected_tokens = (200, 80, 40) if provider == 'claude' else (1000, 400, 200)
        assert tuple(terminal.get(key) for key in ('tokens_in', 'tokens_cached', 'tokens_out')) == expected_tokens, 'accounting changed'
        private = root / '.loomy/memory/private-results-v1'
        bodies = list(private.glob('[!.]*.json')) if private.exists() else []
        if capture == 'on' and size >= CAPTURE_LIMIT:
            # The start-of-run record keeps only the task; no body may carry result bytes.
            assert not any(json.loads(body.read_text()).get('result') for body in bodies), 'oversize private result retained'
            assert any(text in result['stderr_tail'] for text in ('result not saved / original task required', 'Private result unavailable')), 'oversize capture not visibly unavailable'
        elif capture == 'on':
            assert len(bodies) == 1 and json.loads(bodies[0].read_text())['result'] == 'x' * size, 'private capture bytes changed'
        else:
            assert not any(json.loads(body.read_text()).get('result') for body in bodies), 'capture-off result retained'
        result.pop('stderr_tail')
        result.pop('action')
        result.update(provider=provider, size=size, capture=capture, mode=mode, passed=True,
                      starts=1, terminals=1, scratch_removed=True,
                      private_capture='unavailable-oversize' if capture == 'on' and size >= CAPTURE_LIMIT else capture)
        return result


def wait_started(process, env, root):
    deadline = time.monotonic() + 20
    while time.monotonic() < deadline:
        if provider_pids(env) and any(row.get('type') == 'delegation_start' for row in events(root)):
            return
        if process.poll() is not None:
            raise AssertionError('bridge exited before fixture started')
        time.sleep(.025)
    raise AssertionError('provider fixture did not start')


def inspect_open_files(pids, scratch):
    if Path('/proc/self/fd').is_dir():
        regular = unlinked = 0
        for pid in pids:
            for fd in Path(f'/proc/{pid}/fd').glob('*'):
                try:
                    info, target = fd.stat(), str(fd.resolve())
                except (FileNotFoundError, PermissionError):
                    continue
                if stat.S_ISREG(info.st_mode):
                    regular += 1
                    if info.st_nlink == 0:
                        unlinked += 1
                        assert str(scratch) in target, 'unlinked file outside scratch'
        return {'status': 'inspected-owned-pids', 'regular': regular, 'unlinked': unlinked}
    lsof = shutil.which('lsof') or ('/usr/sbin/lsof' if Path('/usr/sbin/lsof').exists() else None)
    if lsof:
        try:
            done = subprocess.run([lsof, '-a', '-p', ','.join(map(str, pids)), '-Fpnftk'], capture_output=True, timeout=5)
            if done.returncode == 0 and b'tREG' in done.stdout:
                return {'status': 'inspected-owned-pids', 'regular': done.stdout.count(b'tREG'), 'unlinked': done.stdout.count(b'k0\n')}
        except (OSError, subprocess.TimeoutExpired):
            pass
    return {'status': 'not-run', 'reason': 'owned-PID open-file inspection unavailable'}


def lifecycle_case(provider, scenario, synthetic):
    with tempfile.TemporaryDirectory(prefix='loomy-r2-life-', dir='/tmp') as name:
        work = Path(name).resolve()
        env, root = isolated_env(work, synthetic)
        env.update(STUB_STREAM_BYTES='200000', STUB_STREAM_SCENARIO=scenario)
        if scenario == 'late-exit':
            env.update(STUB_STREAM_SCENARIO='success', STUB_STREAM_EXIT='23')
        if scenario == 'delivery-failure':
            env['STUB_STREAM_SCENARIO'] = 'success'
        if scenario == 'cleanup-failure':
            assert synthetic, 'cleanup fault is module-local only'
            env.update(STUB_STREAM_SCENARIO='success', LOOMY_FIXTURE_FAULT='cleanup')
        result = stream_command(bridge_command(provider), env, root, broken_output=scenario == 'delivery-failure')
        starts, ends = lifecycle_facts(root)
        assert len(starts) == len(ends) == len(provider_pids(env)) == 1, 'failure retried or duplicated lifecycle'
        assert result['exit'] != 0 and ends[0]['status'] != 'ok', 'failure recorded as success'
        if scenario not in ('delivery-failure', 'cleanup-failure'):
            if provider == 'claude':
                # Base behaviour: a failure prints the (bounded) provider envelope on stdout.
                assert result['caller_bytes'] <= CAPTURE_LIMIT + 1, 'failure envelope not bounded'
            else:
                assert result['caller_bytes'] == 0, 'failed body leaked to caller'
        if scenario in ('malformed', 'oversize-meta'):
            assert 'Provider output could not be parsed' in result['stderr_tail'], 'parser failure not distinct'
            assert 'scratch write failed' not in result['stderr_tail'], 'parser failure reported as storage failure'
        assert result['stderr_bytes'] <= DIAGNOSTIC_LIMIT, 'failure diagnostic not bounded'
        assert scratch_removed(env) == (scenario != 'cleanup-failure'), 'cleanup fault/lifecycle mismatch'
        assert not any(alive(pid) for pid in provider_pids(env)), 'provider survived failure'
        return {'provider': provider, 'scenario': scenario, 'mode': 'synthetic-bridge' if synthetic else 'native-bridge-stub',
                'passed': True, 'exit': result['exit'], 'caller_bytes': result['caller_bytes'],
                'stderr_bytes': result['stderr_bytes'], 'starts': 1, 'terminals': 1}


def signal_case(provider, sig, synthetic):
    with tempfile.TemporaryDirectory(prefix='loomy-r2-signal-', dir='/tmp') as name:
        work = Path(name).resolve()
        env, root = isolated_env(work, synthetic)
        env.update(STUB_HOLD='1', STUB_STREAM_BYTES='0')

        def interrupt(process, environment, project):
            wait_started(process, environment, project)
            scratch = list(Path(environment['TMPDIR']).iterdir())
            assert len(scratch) == 1 and stat.S_IMODE(scratch[0].stat().st_mode) == 0o700
            for path in scratch[0].iterdir():
                assert stat.S_IMODE(path.stat().st_mode) == (0o700 if path.is_dir() else 0o600)
            census = inspect_open_files([process.pid] + provider_pids(environment), scratch[0])
            process.send_signal(sig)
            return census

        command = bridge_command(provider)
        if sig != signal.SIGKILL:
            # Some runners ignore QUIT. Reset the tested signal before Bash starts,
            # since a shell cannot trap a signal it inherited as ignored.
            launch = ('import os, signal, sys\n'
                      'signal.signal(int(sys.argv[1]), signal.SIG_DFL)\n'
                      'os.execvpe(sys.argv[2], sys.argv[2:], os.environ)\n')
            command = [sys.executable, '-c', launch, str(sig.value)] + command
        result = stream_command(command, env, root, action=interrupt, timeout=45)
        if sig == signal.SIGKILL:
            assert result['exit'] == -signal.SIGKILL and result['caller_bytes'] == 0
            starts, ends = lifecycle_facts(root)
            assert len(starts) == 1 and not ends, 'SIGKILL invented terminal event'
            deadline = time.monotonic() + 12
            while any(alive(pid) for pid in provider_pids(env)) and time.monotonic() < deadline:
                time.sleep(.05)
            assert not any(alive(pid) for pid in provider_pids(env)), 'SIGKILL orphaned provider'
            # The surviving Loomy helper notices the dead sponsor, stops/reaps the provider group and
            # removes the scratch itself; a stale directory is otherwise reaped by the next bridge.
            deadline = time.monotonic() + 12
            while not scratch_removed(env) and time.monotonic() < deadline:
                time.sleep(.05)
            env.pop('STUB_HOLD')
            for key in ('STUB_START_FILE', 'STUB_PID_FILE'):
                env[key] += '.recovery'
            recovered = stream_command(bridge_command(provider), env, root)
            assert recovered['exit'] == 0 and scratch_removed(env), 'next bridge did not recover stale scratch'
            starts, ends = lifecycle_facts(root)
            assert len(starts) == 2 and len(ends) == 1 and ends[0]['status'] == 'ok'
        else:
            assert result['exit'] == 128 + sig.value, 'signal exit status changed'
            terminal = assert_complete(root, env, result, successful=False)
            assert terminal['status'] == 'interrupted' and terminal['signal'] == sig.value
            assert result['caller_bytes'] == 0
        return {'provider': provider, 'scenario': sig.name, 'mode': 'synthetic-bridge' if synthetic else 'native-bridge-stub',
                'passed': True, 'exit': result['exit'], 'open_file_inspection': result['action']}


def read_env(path):
    return dict(line.split('=', 1) for line in Path(path).read_text().splitlines() if '=' in line)


def env_case(provider, synthetic):
    """The provider sees LOOMY_DELEGATION=1 and the user's TMPDIR, never scratch or bridge-internal variables."""
    with tempfile.TemporaryDirectory(prefix='loomy-r2-env-', dir='/tmp') as name:
        work = Path(name).resolve()
        env, root = isolated_env(work, synthetic)
        env.update(STUB_STREAM_BYTES='0', STUB_ENV_FILE=str(work / 'provider.env'), TMP='/nonexistent-tmp',
                   TEMP='/nonexistent-temp', TASK='exported-task', PROMPT='exported-prompt')
        result = stream_command(bridge_command(provider), env, root)
        assert_complete(root, env, result)
        seen = read_env(work / 'provider.env')
        assert seen.get('LOOMY_DELEGATION') == '1', 'provider is not marked as delegated'
        assert seen.get('TMPDIR') == env['TMPDIR'], 'provider lost the original TMPDIR'
        assert 'execution-' not in seen.get('TMPDIR', ''), 'provider received the scratch'
        for key in ('TMP', 'TEMP', 'TASK', 'PROMPT', 'LOOMY_PROVIDER_TMPDIR'):
            assert key not in seen, f'{key} reached the provider'
        assert not [key for key in seen if key.startswith('LOOMY_BRIDGE_UI_')], 'bridge UI strings reached the provider'
        for value in seen.values():
            assert TASK_CANARY not in value, 'task content reached the provider environment'
        return {'provider': provider, 'scenario': 'provider-env', 'mode': 'synthetic-bridge' if synthetic else 'native-bridge-stub',
                'passed': True}


def error_envelope_case(synthetic):
    """A Claude error_max_turns envelope (no result string) is a provider failure, not a scratch failure."""
    with tempfile.TemporaryDirectory(prefix='loomy-r2-envelope-', dir='/tmp') as name:
        work = Path(name).resolve()
        env, root = isolated_env(work, synthetic)
        envelope = '{"type":"result","subtype":"error_max_turns","is_error":true,"num_turns":9,"message":"reached max turns"}'
        env['STUB_CLAUDE_RAW'] = envelope
        result = stream_command(bridge_command('claude'), env, root)
        starts, ends = lifecycle_facts(root)
        assert len(starts) == len(ends) == len(provider_pids(env)) == 1 and ends[0]['status'] == 'error'
        assert result['exit'] != 0 and scratch_removed(env)
        assert 'error_max_turns' in result['stderr_tail'] and 'reached max turns' in result['stderr_tail'], 'subtype/message not shown'
        assert 'scratch write failed' not in result['stderr_tail'] and 'could not be parsed' not in result['stderr_tail']
        assert result['caller_bytes'] == len(envelope) + 1, 'failure envelope not on stdout'
        return {'provider': 'claude', 'scenario': 'error-max-turns-envelope', 'mode': 'synthetic-bridge' if synthetic else 'native-bridge-stub',
                'passed': True}


def enospc_case(provider, synthetic):
    """Simulated full disk (file-size limit): checked write failure, then a reapable, cleaned scratch."""
    with tempfile.TemporaryDirectory(prefix='loomy-r2-enospc-', dir='/tmp') as name:
        work = Path(name).resolve()
        env, root = isolated_env(work, synthetic)
        env.update(STUB_STREAM_BYTES='200000', STUB_STREAM_SCENARIO='stderr-large')
        command = ['/bin/bash', '-c', 'ulimit -f 100; exec "$@"', '_'] + bridge_command(provider)
        result = stream_command(command, env, root)
        starts, ends = lifecycle_facts(root)
        assert len(starts) == len(ends) == len(provider_pids(env)) == 1 and ends[0]['status'] != 'ok'
        assert result['exit'] != 0 and 'scratch write failed' in result['stderr_tail'], result['stderr_tail'][-800:]
        assert scratch_removed(env), 'scratch left behind after a storage failure'
        assert not any(alive(pid) for pid in provider_pids(env)), 'provider survived a storage failure'
        return {'provider': provider, 'scenario': 'enospc-simulated', 'mode': 'synthetic-bridge' if synthetic else 'native-bridge-stub',
                'passed': True}


def ansi_case(provider, scenario, synthetic):
    """Provider diagnostics never carry terminal control sequences to the user's terminal."""
    with tempfile.TemporaryDirectory(prefix='loomy-r2-ansi-', dir='/tmp') as name:
        work = Path(name).resolve()
        env, root = isolated_env(work, synthetic)
        env.update(STUB_STREAM_BYTES='10', STUB_STREAM_SCENARIO=scenario)
        result = stream_command(bridge_command(provider), env, root)
        raw = result['stderr_tail'].encode('utf-8', 'surrogateescape')
        assert b'\x1b' not in raw and b'\x07' not in raw and b'\x9b' not in raw and '\x9b' not in result['stderr_tail'], 'control bytes reached stderr'
        assert 'red' in result['stderr_tail'], 'diagnostic text was dropped instead of filtered'
        return {'provider': provider, 'scenario': scenario, 'mode': 'synthetic-bridge' if synthetic else 'native-bridge-stub',
                'passed': True}


def success_stderr_case(invalid_utf8, synthetic):
    """A successful Claude call relays only its first 64 KiB of filtered diagnostics."""
    with tempfile.TemporaryDirectory(prefix='loomy-r2-stderr-', dir='/tmp') as name:
        work = Path(name).resolve()
        env, root = isolated_env(work, synthetic)
        env['STUB_STREAM_BYTES'] = '13'
        header = ERROR_CANARY.encode() + b' BEGIN\n'
        if invalid_utf8:
            pattern = b'\xff\xfe\x80\x00\x07\x1b[31m\x9b\xc2\x9b?\t\r\nA\xe6\x97\xa5'
            cleaned = b'???[31m??\t\nA\xe6\x97\xa5'
        else:
            pattern = cleaned = b'x' * 64 + b'\n'
        repeats, padding = divmod(CHUNK - len(header), len(pattern))
        expected = header + b'P' * padding + cleaned * repeats
        suffix = b'R2_DIAGNOSTIC_AFTER_LIMIT_NOT_RELAYED\n'
        size = 2 * CAPTURE_LIMIT
        launcher = work / 'diagnostic-bin'
        launcher.mkdir(mode=0o700)
        provider = launcher / 'claude'
        provider.write_text(f'''#!{sys.executable}
import os
import sys

def emit(block):
    view = memoryview(block)
    while view:
        view = view[os.write(2, view):]

if len(sys.argv) > 1 and sys.argv[1] != '--version':
    prefix = {header!r} + b'P' * {padding} + {pattern!r} * {repeats}
    emit(prefix)
    emit({suffix!r})
    remaining = {size} - len(prefix) - {len(suffix)}
    block = {pattern!r} * ({CHUNK} // {len(pattern)})
    while remaining:
        piece = block[:remaining]
        emit(piece)
        remaining -= len(piece)
os.execv('/bin/bash', ['/bin/bash', {str(REPO / 'tests/stubs/claude')!r}, *sys.argv[1:]])
''')
        provider.chmod(0o700)
        env['PATH'] = str(launcher) + ':' + env['PATH']
        env['LOOMY_TEST_STUBS'] += ':' + str(launcher)
        produced = subprocess.run(['/usr/bin/perl', str(FIXTURE), '--produce', 'claude', '13', 'success'],
                                  env=env, cwd=work, capture_output=True, check=True, timeout=20)
        captured = bytearray()
        started = time.monotonic()
        result = stream_command(bridge_command('claude'), env, root, timeout=45, stderr_capture=captured)
        terminal = assert_complete(root, env, result)
        assert result['caller_bytes'] == len(produced.stdout) and result['caller_sha256'] == hashlib.sha256(produced.stdout).hexdigest(), 'successful result changed with large stderr'
        assert tuple(terminal.get(key) for key in ('tokens_in', 'tokens_cached', 'tokens_out')) == (200, 80, 40), 'large stderr changed accounting'
        assert result['stderr_bytes'] <= len(expected) + 16384, 'successful diagnostic relay not bounded'
        assert expected in captured and captured.count(header) == 1, 'bounded diagnostic prefix changed or repeated'
        end = captured.index(header) + len(expected)
        assert captured[end:].startswith(b'loomy-delegate-claude: '), 'diagnostic relay exceeded its exact prefix limit'
        assert suffix not in captured, 'diagnostics beyond the 64 KiB input limit were relayed'
        text = captured.decode('utf-8')
        assert not any(ord(char) < 32 and char not in '\t\n' or 127 <= ord(char) <= 159 for char in text), 'terminal controls reached stderr'
        assert not any(alive(pid) for pid in provider_pids(env)), 'provider survived successful diagnostic relay'
        return {'provider': 'claude', 'scenario': 'success-stderr-invalid-utf8-large' if invalid_utf8 else 'success-stderr-large',
                'mode': 'synthetic-bridge' if synthetic else 'native-bridge-stub', 'passed': True,
                'diagnostic_input_bytes': size, 'diagnostic_relay_bytes': len(expected),
                'stderr_bytes': result['stderr_bytes'], 'caller_bytes': result['caller_bytes'],
                'elapsed_s': round(time.monotonic() - started, 3), 'starts': 1, 'terminals': 1,
                'scratch_removed': True}


def ps_ppid(pid):
    done = subprocess.run(['/bin/ps', '-o', 'ppid=', '-p', str(pid)], capture_output=True, text=True, timeout=10)
    return int(done.stdout.strip()) if done.returncode == 0 and done.stdout.strip() else None


def wait_gone(pids, seconds=15):
    deadline = time.monotonic() + seconds
    while any(alive(pid) for pid in pids) and time.monotonic() < deadline:
        time.sleep(.05)
    return not any(alive(pid) for pid in pids)


def kill_case(provider, target, synthetic):
    """helper: SIGKILL of the Loomy helper only; group: SIGKILL of the whole bridge group. No provider survives."""
    with tempfile.TemporaryDirectory(prefix='loomy-r2-kill-', dir='/tmp') as name:
        work = Path(name).resolve()
        env, root = isolated_env(work, synthetic)
        env.update(STUB_HOLD='1', STUB_STREAM_BYTES='0')
        if synthetic:
            env['LOOMY_FIXTURE_HELPER_PID'] = str(work / 'helper.pid')

        def strike(process, environment, project):
            wait_started(process, environment, project)
            (provider_pid,) = provider_pids(environment)[:1]
            # The private launcher supplies its known helper PID without a native process census.
            helper = (int(Path(environment['LOOMY_FIXTURE_HELPER_PID']).read_text().strip())
                      if synthetic else ps_ppid(provider_pid))
            assert helper and helper != process.pid, 'helper process not identified'
            if target == 'helper':
                os.kill(helper, signal.SIGKILL)
            else:
                os.killpg(process.pid, signal.SIGKILL)
            return provider_pid

        result = stream_command(bridge_command(provider), env, root, action=strike, timeout=60)
        provider_pid = result['action']
        assert wait_gone([provider_pid]), 'provider orphaned after the helper/bridge died'
        starts, ends = lifecycle_facts(root)
        assert len(starts) == 1
        if target == 'helper':
            # The bridge shell survives: it records one failed terminal event and removes the scratch.
            assert result['exit'] != 0 and len(ends) == 1 and ends[0]['status'] != 'ok'
            assert scratch_removed(env), 'scratch left after helper death'
        else:
            assert result['exit'] == -signal.SIGKILL and not ends
            # Nothing was left to clean in the killed group; the next bridge start reaps it (provider proven gone).
            env.pop('STUB_HOLD')
            env.pop('LOOMY_FIXTURE_HELPER_PID', None)
            for key in ('STUB_START_FILE', 'STUB_PID_FILE'):
                env[key] += '.recovery'
            deadline = time.monotonic() + 15
            recovered = None
            while time.monotonic() < deadline:
                recovered = stream_command(bridge_command(provider), env, root)
                if scratch_removed(env):
                    break
                time.sleep(.5)
            assert recovered and recovered['exit'] == 0 and scratch_removed(env), 'stale scratch not reaped by the next bridge'
        return {'provider': provider, 'scenario': f'{target}-sigkill', 'mode': 'synthetic-bridge' if synthetic else 'native-bridge-stub',
                'passed': True}


def refusal_case(provider, handover, synthetic):
    with tempfile.TemporaryDirectory(prefix='loomy-r2-quota-', dir='/tmp') as name:
        work = Path(name).resolve()
        env, root = isolated_env(work, synthetic)
        # A handover starts from a depleted-credits refusal (the other provider takes over); the paused/75 case needs a
        # timed usage-limit refusal, since an untimed out-of-credits refusal with no provider left exits 69, never 75.
        if provider == 'codex':
            if handover: env['STUB_CODEX_CREDITS_DEPLETED'] = '1'
            else: env['STUB_CODEX_ERROR'] = 'You have hit your usage limit retry_after: 600'
        else:
            if handover: env.update(STUB_CLAUDE_RESULT_ERROR='workspace_member_credits_depleted', STUB_CLAUDE_ERROR_EXIT='75')
            else: env.update(STUB_CLAUDE_RESULT_ERROR='rate_limit_error: usage limit reached retry_after: 600', STUB_CLAUDE_ERROR_EXIT='75')
        if not handover:
            env['LOOMY_FAILOVER_FROM'] = 'claude' if provider == 'codex' else 'codex'
        result = stream_command(bridge_command(provider), env, root)
        starts, ends = lifecycle_facts(root)
        count = 2 if handover else 1
        assert len(starts) == len(ends) == len(provider_pids(env)) == count, 'handover/75 count changed'
        assert scratch_removed(env), 'handover/75 scratch remains'
        assert result['exit'] == (0 if handover else 75), 'handover/75 exit changed'
        assert [row['status'] for row in ends] == (['handed_over', 'ok'] if handover else ['paused'])
        assert ('handed to' in result['stderr_tail']) == handover
        if not handover:
            assert result['caller_bytes'] == 0 and 'PAUSED:' in result['stderr_tail']
        return {'provider': provider, 'scenario': 'handover-once' if handover else 'exit75-once',
                'mode': 'synthetic-bridge' if synthetic else 'native-bridge-stub', 'passed': True,
                'exit': result['exit'], 'starts': count, 'terminals': count}


def native_preflight():
    with tempfile.TemporaryDirectory(prefix='loomy-r2-native-', dir='/tmp') as name:
        work = Path(name).resolve()
        env, root = isolated_env(work)
        env['STUB_STREAM_BYTES'] = '0'
        result = stream_command(bridge_command('codex'), env, root)
        if result['exit'] == 0:
            assert_complete(root, env, result)
            return {'status': 'ready', 'passed': True, 'mode': 'native-bridge-stub'}, 0
        assert 'Execution scratch could not be created safely; delegation not started.' in result['stderr_tail'], 'unexpected native preflight failure'
        assert not provider_pids(env) and result['caller_bytes'] == 0, 'native refusal launched provider'
        return {'status': 'blocked', 'passed': True, 'mode': 'native-fail-closed', 'native_integration': 'NOT RUN',
                'reason': 'native identity probes unavailable'}, 3


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for flag in ('parser-only', 'synthetic-identity', 'lifecycle-only', 'native-preflight-only'):
        parser.add_argument('--' + flag, action='store_true')
    parser.add_argument('--sizes', default='0,1048576,67108864')
    parser.add_argument('--providers', default='claude,codex')
    parser.add_argument('--capture', choices=('off', 'on', 'both'), default='both')
    parser.add_argument('--worker', action='store_true', help=argparse.SUPPRESS)
    args = parser.parse_args()
    if args.native_preflight_only:
        record, code = native_preflight()
        print(json.dumps(record, sort_keys=True), flush=True)
        return code
    if args.worker:
        print(json.dumps(sample(args.providers, int(args.sizes), args.capture, args.parser_only, args.synthetic_identity), sort_keys=True), flush=True)
        return 0
    providers = args.providers.split(',')
    if any(provider not in ('claude', 'codex') for provider in providers):
        parser.error('providers must be claude,codex')
    if args.lifecycle_only:
        passed = True
        for provider in providers:
            scenarios = ['malformed', 'oversize-meta', 'late-fail', 'late-exit', 'stderr-large', 'delivery-failure']
            if args.synthetic_identity:
                scenarios += ['cleanup-failure']
            cases = [(scenario, lambda p=provider, s=scenario: lifecycle_case(p, s, args.synthetic_identity)) for scenario in scenarios]
            for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP, signal.SIGQUIT, signal.SIGALRM, signal.SIGUSR1, signal.SIGUSR2, signal.SIGKILL):
                cases.append((sig.name, lambda p=provider, s=sig: signal_case(p, s, args.synthetic_identity)))
            cases.append(('provider-env', lambda p=provider: env_case(p, args.synthetic_identity)))
            cases.append(('enospc-simulated', lambda p=provider: enospc_case(p, args.synthetic_identity)))
            cases.append(('ansi', lambda p=provider: ansi_case(p, 'ansi', args.synthetic_identity)))
            if provider == 'claude':
                cases.append(('error-max-turns-envelope', lambda: error_envelope_case(args.synthetic_identity)))
                cases.append(('ansi-ok', lambda p=provider: ansi_case(p, 'ansi-ok', args.synthetic_identity)))
                for invalid_utf8 in (False, True):
                    cases.append(('success-stderr-invalid-utf8-large' if invalid_utf8 else 'success-stderr-large',
                                  lambda invalid=invalid_utf8: success_stderr_case(invalid, args.synthetic_identity)))
            for target in ('helper', 'group'):
                cases.append((target + '-sigkill', lambda p=provider, t=target: kill_case(p, t, args.synthetic_identity)))
            for handover in (False, True):
                cases.append(('handover-once' if handover else 'exit75-once', lambda p=provider, h=handover: refusal_case(p, h, args.synthetic_identity)))
            for scenario, run in cases:
                try:
                    record = run()
                except Exception as error:
                    record = {'provider': provider, 'scenario': scenario, 'passed': False,
                              'mode': 'synthetic-bridge' if args.synthetic_identity else 'native-bridge-stub', 'reason': str(error)[-CHUNK:]}
                print(json.dumps(record, sort_keys=True), flush=True)
                passed &= record['passed']
        return 0 if passed else 1
    sizes = [int(value) for value in args.sizes.split(',')]
    if any(size < 0 or size > 134217728 for size in sizes):
        parser.error('sizes must be between 0 and 128 MiB')
    captures = ('off', 'on') if args.capture == 'both' else (args.capture,)
    records, passed = [], True
    for provider in providers:
        for capture in captures:
            for size in sizes:
                command = [sys.executable, str(Path(__file__).resolve()), '--worker', '--providers', provider, '--sizes', str(size), '--capture', capture]
                if args.parser_only:
                    command.append('--parser-only')
                if args.synthetic_identity:
                    command.append('--synthetic-identity')
                done = subprocess.run(command, capture_output=True, text=True, timeout=240)
                record = (json.loads(done.stdout) if done.returncode == 0 else
                          {'provider': provider, 'size': size, 'capture': capture, 'passed': False, 'reason': done.stderr[-CHUNK:]})
                records.append(record)
                print(json.dumps(record, sort_keys=True), flush=True)
                passed &= bool(record.get('passed'))
            measured = {record['size']: record for record in records if record.get('provider') == provider and record.get('capture') == capture and record.get('passed')}
            if 1048576 in measured and 67108864 in measured:
                growth = measured[67108864]['rss_bytes'] - measured[1048576]['rss_bytes']
                within_limit = growth <= RSS_GROWTH_LIMIT
                print(json.dumps({'provider': provider, 'capture': capture, 'mode': measured[1048576]['mode'],
                                  'rss_growth_bytes': growth, 'rss_limit_bytes': RSS_GROWTH_LIMIT, 'passed': within_limit}, sort_keys=True), flush=True)
                passed &= within_limit
    return 0 if passed else 1


if __name__ == '__main__':
    try:
        sys.exit(main())
    except Exception as error:
        print(json.dumps({'passed': False, 'reason': str(error)[-CHUNK:]}, sort_keys=True), file=sys.stderr)
        sys.exit(1)
