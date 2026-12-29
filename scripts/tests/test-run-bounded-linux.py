#!/usr/bin/env python3
"""Check the supervisor's Linux memory readings and its lock directory."""
from concurrent.futures import ThreadPoolExecutor
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile

root = Path(__file__).resolve().parents[2]
guard = root / 'scripts/run-bounded.pl'
source = guard.read_text()


def sub(name):
    match = re.search(rf'^sub {name} \{{.*?^\}}', source, re.M | re.S)
    assert match, f'supervisor helper {name} not found'
    return match[0] + '\n'


# The parsers are plain text functions, so these run on every platform.
checks = r'''
my @status = qw(RssAnon RssShmem VmSwap);
my $status = "Name:\tzig\nVmRSS:\t  9000 kB\nRssAnon:\t  2048 kB\nRssFile:\t  5928 kB\nRssShmem:\t  1024 kB\nVmSwap:\t  1024 kB\n";
die "wrong process total" unless linux_memory_mb($status, @status) == 4;
die "accepted an exited process" if defined linux_memory_mb("Name:\tzig\nState:\tZ (zombie)\n", @status);
die "accepted a missing report" if defined linux_memory_mb(undef, @status);
die "wrong free share" unless linux_available_percent("MemTotal:       1000 kB\nMemFree: 1 kB\nMemAvailable:    590 kB\n") == 59;
die "accepted a missing free share" if defined linux_available_percent("MemTotal: 1000 kB\n");
'''
subprocess.run(['perl', '-e', 'use strict; use warnings;\n' + sub('linux_memory_mb')
                + sub('linux_available_percent') + checks], check=True)
print('linux readings: swap counted, file cache and exited processes left out')


def supervise(home, ceiling, program):
    env = {key: value for key, value in os.environ.items() if not key.startswith(('HOME_RUN_', 'HOME_TEST_'))}
    env.update(HOME=str(home), HOME_RUN_MAX_MB=str(ceiling), HOME_RUN_MIN_LEVEL='0',
               HOME_RUN_CRIT_LEVEL='0', HOME_RUN_MIN_FREE_MB='1', HOME_RUN_CRIT_FREE_MB='1')
    result = subprocess.run(['perl', str(guard), '20', sys.executable, '-c', program],
                            cwd=root, env=env, capture_output=True, text=True, timeout=60)
    return result.returncode, result.stdout + result.stderr


with tempfile.TemporaryDirectory(prefix='bounded-linux-') as temporary:
    home = Path(temporary) / 'fresh home'
    home.mkdir()
    code, text = supervise(home, 3840, "print('fresh-home-control')")
    assert code == 0 and 'fresh-home-control' in text, (code, text)
    assert (home / '.cache/home-run.lock').is_file()
    print('lock: missing parent directory created')

    # Hold memory for longer than the eight failed samples that end an
    # unmeasurable run. Separate homes give the two runs separate locks.
    hold = "import time; block = bytearray(b'x') * (200 << 20); time.sleep(11)"
    with ThreadPoolExecutor() as pool:
        allowed = pool.submit(supervise, home, 3840, hold)
        stopped = pool.submit(supervise, Path(temporary) / 'second home', 100, hold)
    code, text = allowed.result()
    peak = re.search(r'peak tree footprint (\d+) MB', text)
    assert code == 0 and peak and 200 <= int(peak[1]) < 400, (code, text)
    code, text = stopped.result()
    assert code == 125 and 'exceeded the 100 MB runaway ceiling' in text, (code, text)
    print('memory: run measured, and stopped above its ceiling')
