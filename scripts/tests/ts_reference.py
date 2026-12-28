"""Official TypeScript launcher and declaration-package discovery for CLI tests."""
from pathlib import Path
import subprocess
import sys as _proc_sys
from pathlib import Path as _ProcPath
_proc_lib = str(_ProcPath(__file__).resolve().parents[1] / "lib")
if _proc_lib not in _proc_sys.path:
    _proc_sys.path.insert(0, _proc_lib)
from proc import run_process_group as _run_process_group


def reference_library_package(reference: Path) -> Path:
    """Find libraries for both JS installations and native TypeScript wrappers."""
    package = reference.resolve().parent.parent
    if (package / "lib/lib.es5.d.ts").is_file():
        return package
    # TypeScript 7's official launcher resolves the optional platform package
    # using the architecture of Node itself. Reuse it instead of guessing
    # from the Python host (which can differ under Rosetta).
    launcher = package / "lib/getExePath.js"
    assert launcher.is_file(), "Reference compiler's installed standard libraries are missing"
    result = _run_process_group([
        "node", "--input-type=module", "-e",
        "const {default: getExePath} = await import(process.argv[1]); process.stdout.write(getExePath());",
        launcher.as_uri(),
    ], check=True, capture_output=True, text=True, timeout=10)
    native = Path(result.stdout.strip()).resolve(strict=True)
    package = native.parent.parent
    assert (package / "package.json").is_file() and (package / "lib/lib.es5.d.ts").is_file(), native
    return package
