#!/usr/bin/env python3
"""Check how the TypeScript CLI suite runner selects, splits and reports suites."""
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

root = Path(__file__).resolve().parents[2]

ARGUMENTS = "import argparse, sys\np = argparse.ArgumentParser()\np.add_argument('--home', required=True)\n"
SUITES = {
    # Needs a mode, so it must run once for each.
    "test-ts-a-modes.py": ARGUMENTS + "p.add_argument('--mode', choices=['matrix', 'watch'], required=True)\n"
                          "p.add_argument('--output', required=True)\nprint('mode', p.parse_args().mode)\n",
    # Has a default mode, so the runner must leave it alone.
    "test-ts-b-default.py": ARGUMENTS + "p.add_argument('--mode', choices=['build', 'all'], default='all')\n"
                            "assert p.parse_args().mode == 'all'\n"
                            # TypeScript watches no folder as shallow as `/tmp/project`.
                            "import tempfile\nfrom pathlib import Path\n"
                            "assert len(Path(tempfile.mkdtemp()).resolve().parts) > 4\n",
    "test-ts-c-fails.py": ARGUMENTS + "p.parse_args()\nprint('the reason\\n]')\nsys.exit(1)\n",
    "test-ts-d-classic.py": ARGUMENTS + "p.add_argument('--classic', required=True)\n"
                            "assert open(p.parse_args().classic).read() == 'classic'\n",
    # Its recorded results need a tsconfig.json above the output directory.
    "test-ts-syntax-maps.py": ARGUMENTS + "from pathlib import Path\np.add_argument('--output', required=True)\n"
                              "assert (Path(p.parse_args().output).parent / 'tsconfig.json').is_file()\n",
}
EVERY_RUN = ["test-ts-a-modes.py --mode matrix", "test-ts-a-modes.py --mode watch",
             "test-ts-b-default.py", "test-ts-c-fails.py", "test-ts-d-classic.py",
             "test-ts-syntax-maps.py"]

with tempfile.TemporaryDirectory(prefix="ts-cli-runner-") as temporary:
    directory = Path(temporary).resolve()
    (directory / "scripts/tests").mkdir(parents=True)
    shutil.copy(root / "scripts/run-ts-cli-compat.py", directory / "scripts")
    shutil.copytree(root / "scripts/lib", directory / "scripts/lib", ignore=shutil.ignore_patterns("__pycache__"))
    for name, source in SUITES.items():
        (directory / "scripts/tests" / name).write_text(source)
    for name in ("home-tsc", "native", "classic"):
        (directory / name).write_text(name)

    def run(*arguments: str) -> tuple[int, str]:
        result = subprocess.run([sys.executable, str(directory / "scripts/run-ts-cli-compat.py"), *arguments],
                                capture_output=True, text=True, timeout=60)
        return result.returncode, result.stdout + result.stderr

    code, text = run("--list")
    assert code == 0 and text.splitlines() == EVERY_RUN, text
    parts = [run("--list", "--shard", f"{part}/3")[1].splitlines() for part in (1, 2, 3)]
    assert sorted(sum(parts, [])) == EVERY_RUN and all(parts), parts
    assert run("--list", "--shard", "4/3")[0] == 2

    output = directory / "observations"
    code, text = run("--home", str(directory / "home-tsc"), "--native", str(directory / "native"),
                     "--classic", str(directory / "classic"), "--output", str(output))
    assert code == 1 and "5/6 passed, 1 failed" in text, text
    # A failure must show more than its last line, and leave a full log.
    assert "the reason" in text and "the reason" in (output / "logs/test-ts-c-fails.log").read_text(), text
    assert not (output / "tsconfig.json").exists()
    assert "mode watch" in (output / "logs/test-ts-a-modes-watch.log").read_text()
print("suite runner: modes, shards, reference compilers and failure reports checked")
