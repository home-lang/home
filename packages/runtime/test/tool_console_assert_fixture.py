"""Verify actual console assertion stdout/stderr bytes against a Bun oracle."""
from pathlib import Path
import json
import os
import signal
import subprocess
import sys

binary, script = [str(Path(p).resolve()) for p in sys.argv[1:3]]
reference = '--bun' in sys.argv[3:]
oracle = Path(script).parent / 'console_assert_oracle.json'
base = [binary] + ([] if reference else ['run-profile']) + [script]
# Colors depend on the terminal, not on the assertion under test.
environment = {k: v for k, v in os.environ.items() if k != 'FORCE_COLOR'} | {'NO_COLOR': '1'}


def run(*arguments):
    child = subprocess.Popen(base + list(arguments), stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                             env=environment, start_new_session=True)
    try:
        stdout, stderr = child.communicate(timeout=15)
        return child.returncode, stdout, stderr
    finally:
        try:
            os.killpg(child.pid, signal.SIGKILL)
        except (ProcessLookupError, PermissionError):
            pass


code, stdout, stderr = run('--list')
assert code == 0 and stderr == b'', (code, stderr)
listing = json.loads(stdout)
if '--generate' in sys.argv[3:]:
    assert reference, 'generate the oracle from Bun with --bun'
    cases = []
    for name in listing['cases']:
        code, stdout, stderr = run('--case', name)
        assert code == 0, (name, code, stderr)
        cases.append({'name': name, 'stdout_hex': stdout.hex(), 'stderr_hex': stderr.hex()})
    oracle.write_text(json.dumps({'bun': listing['bun'], 'cases': cases}, indent=2) + '\n')
    print('GENERATED BUN CONSOLE ASSERT ORACLE', listing['bun'], len(cases))
else:
    data = json.loads(oracle.read_text())
    assert listing['cases'] == [case['name'] for case in data['cases']], 'oracle and fixture cases differ'
    failures = []
    for case in data['cases']:
        code, stdout, stderr = run('--case', case['name'])
        if code != 0 or stdout.hex() != case['stdout_hex'] or stderr.hex() != case['stderr_hex']:
            failures.append({'name': case['name'], 'exit': code, 'stdout': repr(stdout), 'stderr': repr(stderr),
                             'expected_stdout': repr(bytes.fromhex(case['stdout_hex'])),
                             'expected_stderr': repr(bytes.fromhex(case['stderr_hex']))})
    print('CONSOLE ASSERT PHYSICAL RESULTS ' + json.dumps({'bun': data['bun'], 'cases': len(data['cases']),
                                                           'passed': len(data['cases']) - len(failures), 'failures': failures}))
    assert not failures, failures
    print('NATIVE CONSOLE ASSERT STDERR BYTES, RETURN VALUES AND THROWN ERRORS VERIFIED')
