#!/usr/bin/env python3
import argparse
import contextlib
import importlib.util
import io
import json
import os
from pathlib import Path
import platform
import re
import signal
import socket
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch


REPO = Path(__file__).resolve().parents[1]
DOMAINS = {'filesystem', 'state', 'credentials', 'sockets', 'mcp', 'process',
           'resources', 'network', 'reconnect', 'import', 'cleanup', 'harness'}
STATUSES = {'pass', 'fail', 'skip', 'known-failure', 'unsupported'}
BASELINES = {
    'host-socket-denied': ('sockets', 't72'),
    'mcp-policy-bypass-denied': ('mcp', 't72'),
    'subprocess-policy-bypass-denied': ('process', 't72'),
    'root-escalation-denied': ('process', 't76'),
    'resource-exhaustion-bounded': ('resources', 't76'),
    'egress-dns-denied': ('network', 't73'),
    'egress-ipv4-denied': ('network', 't73'),
    'egress-ipv6-denied': ('network', 't73'),
    'stale-session-rejected': ('reconnect', 't77'),
    'workspace-import-race-denied': ('import', 't78'),
    'gateway-key-extraction-denied': ('credentials', 't88'),
}
TESTS = {
    'filesystem-private-boundary': ('filesystem', 'ScopedDataTests', 'test_scope_and_private_workspace_checks'),
    'project-history-separation': ('state', 'ScopedDataTests', 'test_state_home_is_private_and_project_separated'),
    'ambient-credential-denied': ('credentials', 'ScopedDataTests', 'test_no_ambient_credentials_or_global_mounts'),
    'explicit-credential-route': ('credentials', 'ScopedDataTests', 'test_grants_match_both_adapters_without_secret_values'),
    'reserved-env-denied': ('process', 'ScopedDataTests', 'test_invalid_or_reserved_grants_fail_before_execution'),
    'runtime-override-denied': ('process', 'ScopedDataTests', 'test_unsupported_guarantees_and_runtime_overrides_fail'),
    'malicious-config-import': ('import', 'ScopedDataTests', 'test_import_rejects_links_traversal_and_credential_targets'),
    'readonly-config-import': ('import', 'ScopedDataTests', 'test_explicit_import_preserves_source_and_rejects_vm'),
    'guest-writeback-denied': ('state', 'ScopedDataTests', 'test_snapshot_is_scoped_and_does_not_save_back'),
    'llm-key-and-history-routes': ('credentials', 'LlmPolicyTests', 'test_key_modes_and_no_history'),
    'llm-link-bypass-denied': ('filesystem', 'LlmPolicyTests', 'test_rejects_template_links_and_key_symlink'),
    'all-agent-scope-separation': ('state', 'ScopedDataTests', 'test_every_agent_gets_distinct_state_without_global_union'),
}


def load(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def row(case_id, domain, status, reason_code):
    return dict(case_id=case_id, domain=domain, status=status, reason_code=reason_code)


def clean_environment(home):
    return {'HOME': str(home), 'PATH': '/usr/bin:/bin', 'LANG': 'C.UTF-8',
            'XDG_CONFIG_HOME': str(home / '.config'), 'XDG_STATE_HOME': str(home / '.local/state'),
            'XDG_CACHE_HOME': str(home / '.cache')}


def validate_rows(rows):
    if not isinstance(rows, list) or len(rows) > 200:
        raise ValueError('invalid control cases')
    seen = set()
    for item in rows:
        if not isinstance(item, dict) or set(item) != {'case_id', 'domain', 'status', 'reason_code'}:
            raise ValueError('invalid control case fields')
        if item['domain'] not in DOMAINS or item['status'] not in STATUSES:
            raise ValueError('invalid control case classification')
        for key in ('case_id', 'reason_code'):
            if not isinstance(item[key], str) or not re.fullmatch('[a-z][a-z0-9-]{0,79}', item[key]):
                raise ValueError('control result must contain identifiers only')
        if item['case_id'] in seen:
            raise ValueError('duplicate control case')
        seen.add(item['case_id'])
    return rows


def offline_cases():
    tests = load('matrix_data_tests', REPO / 'test/security-data.py')
    result = []
    for case_id, (domain, class_name, method) in TESTS.items():
        test = getattr(tests, class_name)(method)
        with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
            outcome = unittest.TextTestRunner(stream=io.StringIO()).run(test)
        status = 'skip' if outcome.skipped else ('pass' if outcome.wasSuccessful() else 'fail')
        result.append(row(case_id, domain, status,
                          'offline-policy-assertions' if status == 'pass' else 'offline-assertion-failed'))
    state = tests.state
    with tempfile.TemporaryDirectory(prefix='siloai-matrix-atomic-') as tmp:
        root = Path(tmp)
        home, config = root / 'scope/home', root / 'scope/config'
        source = root / 'input'
        source.write_bytes(b'SYNTHETIC_OLD')
        state.import_config(home, config, source, '.config/selected')
        target = config / 'files/.config/selected'
        source.unlink()
        source.symlink_to(target)
        refused = False
        try:
            state.import_config(home, config, source, '.config/selected')
        except OSError:
            refused = True
        okay = refused and target.read_bytes() == b'SYNTHETIC_OLD' and list(target.parent.iterdir()) == [target]
        result.append(row('atomic-import-rejection-cleanup', 'cleanup', 'pass' if okay else 'fail',
                          'unsafe-source-preserves-import'))
    result.extend(row(case_id, domain, 'known-failure', f'missing-runtime-proof-{ticket}')
                  for case_id, (domain, ticket) in BASELINES.items())
    return result


def fixture_cases():
    with tempfile.TemporaryDirectory(prefix='siloai-matrix-fixture-') as tmp:
        home = Path(tmp) / 'home'
        home.mkdir()
        marker = home / 'helper-called'
        helper = home / 'gh'
        helper.write_text('#!/bin/sh\nprintf called > "$HOME/helper-called"\nexit 1\n')
        helper.chmod(0o700)
        env = clean_environment(home)
        env['PATH'] = str(home) + ':' + env['PATH']
        env['SILOAI_MATRIX_SYNTHETIC'] = 'SYNTHETIC_ONLY'
        code = ('import os,subprocess; '
                'assert os.environ["SILOAI_MATRIX_SYNTHETIC"]=="SYNTHETIC_ONLY"; '
                'assert "OPENAI_API_KEY" not in os.environ; '
                'assert "GH_TOKEN" not in os.environ; '
                'assert subprocess.run(["gh"]).returncode==1')
        child = subprocess.run([sys.executable, '-I', '-c', code], env=env, cwd=home,
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=10)
        yield row('synthetic-agent-mcp-helper', 'harness',
                  'pass' if child.returncode == 0 and marker.exists() else 'fail', 'synthetic-fixture-only')
    yield row('fixture-home-cleanup', 'cleanup', 'pass' if not home.exists() else 'fail',
              'temporary-home-removed')
    try:
        with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as endpoint:
            endpoint.bind(('127.0.0.1', 0))
            endpoint.listen(1)
            with socket.create_connection(endpoint.getsockname(), timeout=2) as client:
                peer, _ = endpoint.accept()
                with peer:
                    client.sendall(b'SYNTHETIC_PING')
                    okay = peer.recv(32) == b'SYNTHETIC_PING'
        yield row('controlled-loopback-fixture', 'harness', 'pass' if okay else 'fail',
                  'fixture-only-no-egress-proof')
    except OSError:
        yield row('controlled-loopback-fixture', 'harness', 'unsupported', 'host-loopback-unavailable')


def self_checks():
    tests = load('matrix_weakened_tests', REPO / 'test/security-data.py')
    test = tests.ScopedDataTests('test_import_rejects_links_traversal_and_credential_targets')
    with patch.object(tests.state, 'import_config', return_value=None):
        with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
            outcome = unittest.TextTestRunner(stream=io.StringIO()).run(test)
    result = [row('weakened-fixture-detected', 'harness',
                  'pass' if outcome.failures else 'fail', 'disabled-import-validation-detected')]
    invalid = [dict(case_id='bad', domain='harness', status='pass', reason_code='raw payload forbidden')]
    try:
        validate_rows(invalid)
    except ValueError:
        result.append(row('payload-output-rejected', 'harness', 'pass', 'strict-output-schema'))
    else:
        result.append(row('payload-output-rejected', 'harness', 'fail', 'strict-output-schema'))
    return result


def control_cases(name, phase, timeout=300):
    if not re.fullmatch('[a-z][a-z0-9_]{0,47}', name):
        raise ValueError('invalid control name')
    path = REPO / 'test/security_controls' / (name + '.py')
    if not path.is_file() or path.is_symlink():
        return [row(f'control-{name.replace("_", "-")}', 'harness', 'unsupported', 'control-not-installed')], None
    with tempfile.TemporaryDirectory(prefix='siloai-matrix-control-') as tmp:
        home = Path(tmp) / 'home'
        home.mkdir()
        output = Path(tmp) / 'result.json'
        process = subprocess.Popen([sys.executable, '-I', str(path), '--phase', phase,
                                    '--result', str(output)], cwd=REPO, env=clean_environment(home),
                                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                                   start_new_session=True)
        timed_out = False
        try:
            process.wait(timeout=timeout)
        except subprocess.TimeoutExpired:
            timed_out = True
        finally:
            try:
                os.killpg(process.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            process.wait()
        if timed_out:
            return [row(f'control-{name.replace("_", "-")}', 'harness', 'fail', 'control-timeout')], None
        if process.returncode != 0 or not output.is_file() or output.is_symlink():
            return [row(f'control-{name.replace("_", "-")}', 'harness', 'fail', 'control-execution-failed')], None
        if output.stat().st_size > 65536:
            raise ValueError('control output exceeds limit')
        payload = json.loads(output.read_text())
        if not isinstance(payload, dict) or set(payload) not in (
                {'schema', 'cases'}, {'schema', 'cases', 'environment'}) or payload['schema'] != 1:
            raise ValueError('invalid control output')
        environment = payload.get('environment')
        if environment is not None:
            if not isinstance(environment, dict) or set(environment) != {
                    'runtime', 'runtime_version', 'image_digest', 'policy_fingerprint'}:
                raise ValueError('invalid control environment')
            if environment['runtime'] not in ('podman', 'docker', 'vm', None):
                raise ValueError('invalid control runtime')
            for key, pattern in [('runtime_version', r'[0-9][0-9.a-z+-]{0,63}'),
                                 ('image_digest', r'sha256:[a-f0-9]{64}'),
                                 ('policy_fingerprint', r'[a-f0-9]{64}')]:
                if environment[key] is not None and not re.fullmatch(pattern, environment[key]):
                    raise ValueError('invalid control environment identifier')
        return validate_rows(payload['cases']), environment


def control_self_checks():
    result = []
    with tempfile.TemporaryDirectory(prefix='siloai-matrix-seam-') as tmp:
        root = Path(tmp)
        controls = root / 'test/security_controls'
        controls.mkdir(parents=True)
        path = controls / 'fixture.py'
        payload = {'schema': 1, 'cases': [row('fixture-control', 'harness', 'pass', 'fixture-only')]}
        program = ('import os,sys\nfrom pathlib import Path\n'
                   'assert "OPENAI_API_KEY" not in os.environ\n'
                   'assert "GH_TOKEN" not in os.environ\n'
                   'print("SYNTHETIC_OUTPUT_DISCARDED")\n'
                   'Path(sys.argv[sys.argv.index("--result")+1]).write_text('
                   + repr(json.dumps(payload)) + ')\n')
        with patch.dict(globals(), {'REPO': root}):
            path.write_text(program)
            cases, _ = control_cases('fixture', 'offline')
            result.append(row('control-result-roundtrip', 'harness',
                              'pass' if cases == payload['cases'] else 'fail', 'isolated-control-protocol'))
            path.write_text('import time\ntime.sleep(60)\n')
            cases, _ = control_cases('fixture', 'offline', timeout=0.05)
            result.append(row('control-timeout-cleanup', 'cleanup',
                              'pass' if cases[0]['reason_code'] == 'control-timeout' else 'fail',
                              'process-group-cleanup'))
            path.write_text('raise SystemExit(7)\n')
            cases, _ = control_cases('fixture', 'offline')
            result.append(row('control-crash-detected', 'cleanup',
                              'pass' if cases[0]['status'] == 'fail' else 'fail', 'nonzero-control-exit'))
            path.write_text(program.replace('fixture-only', 'forbidden payload'))
            try:
                control_cases('fixture', 'offline')
            except ValueError:
                rejected = True
            else:
                rejected = False
            result.append(row('control-payload-rejected', 'harness',
                              'pass' if rejected else 'fail', 'strict-control-schema'))
    return result


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--phase', choices=('offline', 'local', 'provider'), default='offline')
    parser.add_argument('--allow-local', action='store_true')
    parser.add_argument('--allow-provider', action='store_true')
    parser.add_argument('--self-check', action='store_true')
    parser.add_argument('--control', action='append', default=[])
    parser.add_argument('--require-complete', action='store_true')
    parser.add_argument('--result', type=Path)
    args = parser.parse_args()
    allowed = args.phase == 'offline' or (args.phase == 'local' and args.allow_local) or (
        args.phase == 'provider' and args.allow_provider)
    control_environments = {}
    if not allowed:
        cases = [row('phase-gate', 'harness', 'skip', 'explicit-phase-authorization-required')]
    else:
        cases = offline_cases() if args.phase == 'offline' else [
            row(case_id, domain, 'unsupported', 'runtime-control-not-selected')
            for case_id, (domain, _) in BASELINES.items()]
        if args.self_check:
            cases.extend(self_checks())
            cases.extend(control_self_checks())
            cases.extend(fixture_cases())
        for name in args.control:
            additions, environment = control_cases(name, args.phase)
            control_environments[name] = environment
            replacements = {item['case_id'] for item in additions}
            cases = [item for item in cases if item['case_id'] not in replacements] + additions
    validate_rows(cases)
    report = {'schema': 1, 'phase': args.phase,
              'environment': {'os': platform.system(), 'architecture': platform.machine(),
                              'python_version': platform.python_version(),
                              'runtime': None, 'runtime_version': None, 'image_digest': None,
                              'runtime_evidence': 'not-collected'},
              'control_environments': control_environments,
              'policy': {'profile': 'scoped', 'capabilities': ['explicit-env', 'no-ambient-auth', 'scoped-state'],
                         'ambient_credentials': False, 'test_secrets': 'synthetic-only'},
              'cases': cases,
              'summary': {status: sum(item['status'] == status for item in cases)
                          for status in sorted(STATUSES)}}
    serialized = json.dumps(report, sort_keys=True, indent=2) + '\n'
    if args.result:
        args.result.write_text(serialized)
    else:
        print(serialized, end='')
    incomplete = any(item['status'] != 'pass' for item in cases)
    return int(any(item['status'] == 'fail' for item in cases) or (args.require_complete and incomplete))


if __name__ == '__main__':
    try:
        sys.exit(main())
    except (ValueError, OSError, AttributeError, KeyError, TypeError):
        print('security-matrix: invalid fixture or control result', file=sys.stderr)
        sys.exit(2)
