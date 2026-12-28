"""Bounded subprocess execution that always reaps the entire process group."""
from __future__ import annotations

import os
import signal
import subprocess
from dataclasses import dataclass
from typing import Any, Mapping, Sequence


@dataclass
class BoundedResult:
    returncode: int
    stdout: str | bytes
    stderr: str | bytes
    timed_out: bool = False


def run_bounded(
    cmd: Sequence[str],
    *,
    cwd: str | os.PathLike[str] | None = None,
    env: Mapping[str, str] | None = None,
    timeout: float | None = None,
    text: bool = True,
    input: str | bytes | None = None,
    encoding: str | None = None,
    errors: str | None = None,
) -> BoundedResult:
    """Run `cmd` in its own process group and SIGKILL the entire group on exit/timeout."""
    popen_kwargs: dict[str, Any] = {
        "cwd": cwd,
        "env": dict(env) if env is not None else None,
        "stdout": subprocess.PIPE,
        "stderr": subprocess.PIPE,
        "start_new_session": True,
    }
    if input is not None:
        popen_kwargs["stdin"] = subprocess.PIPE
    if encoding is not None or errors is not None:
        popen_kwargs["encoding"] = encoding
        popen_kwargs["errors"] = errors
    else:
        popen_kwargs["text"] = text

    proc = subprocess.Popen(list(cmd), **popen_kwargs)
    timed_out = False
    try:
        stdout, stderr = proc.communicate(input=input, timeout=timeout)
    except subprocess.TimeoutExpired:
        timed_out = True
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        stdout, stderr = proc.communicate()
    finally:
        # Unconditionally reap the entire process group so backgrounded grandchildren
        # cannot outlive a direct child that exited cleanly.
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except (ProcessLookupError, PermissionError):
            pass
        if proc.poll() is None:
            proc.wait()
    empty: str | bytes = "" if (text or encoding is not None or errors is not None) else b""
    return BoundedResult(
        returncode=proc.returncode if proc.returncode is not None else -9,
        stdout=stdout if stdout is not None else empty,
        stderr=stderr if stderr is not None else empty,
        timed_out=timed_out,
    )


def run_captured(
    cmd: Sequence[str],
    *,
    timeout: float,
    env: Mapping[str, str] | None = None,
) -> tuple[int, str, str]:
    """Return `(code, stdout, stderr)`; a timeout is code 124 with only a message in stderr."""
    result = run_bounded(cmd, env=env, timeout=timeout)
    if result.timed_out:
        return 124, "", f"TIMEOUT after {timeout}s"
    return result.returncode, str(result.stdout), str(result.stderr)


def run_process_group(
    cmd: Sequence[str],
    *,
    cwd: str | os.PathLike[str] | None = None,
    env: Mapping[str, str] | None = None,
    timeout: float | None = None,
    capture_output: bool = True,
    text: bool = False,
    input: str | bytes | None = None,
    check: bool = False,
    encoding: str | None = None,
    errors: str | None = None,
) -> subprocess.CompletedProcess[Any]:
    """Drop-in replacement for subprocess.run that always reaps the process group."""
    popen_kwargs: dict[str, Any] = {
        "cwd": cwd,
        "env": dict(env) if env is not None else None,
        "start_new_session": True,
    }
    if capture_output:
        popen_kwargs["stdout"] = subprocess.PIPE
        popen_kwargs["stderr"] = subprocess.PIPE
    if input is not None:
        popen_kwargs["stdin"] = subprocess.PIPE
    if encoding is not None or errors is not None:
        popen_kwargs["encoding"] = encoding
        popen_kwargs["errors"] = errors
    else:
        popen_kwargs["text"] = text

    proc = subprocess.Popen(list(cmd), **popen_kwargs)
    try:
        stdout, stderr = proc.communicate(input=input, timeout=timeout)
    except subprocess.TimeoutExpired as exc:
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        out_after, err_after = proc.communicate()
        raise subprocess.TimeoutExpired(
            cmd=cmd,
            timeout=timeout if timeout is not None else 0,
            output=out_after if out_after is not None else exc.output,
            stderr=err_after if err_after is not None else exc.stderr,
        ) from None
    finally:
        # Unconditionally reap the entire process group so backgrounded grandchildren
        # cannot outlive a direct child that exited cleanly.
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except (ProcessLookupError, PermissionError):
            pass
        if proc.poll() is None:
            proc.wait()

    res: subprocess.CompletedProcess[Any] = subprocess.CompletedProcess(
        args=list(cmd),
        returncode=proc.returncode if proc.returncode is not None else -9,
        stdout=stdout,
        stderr=stderr,
    )
    if check and res.returncode != 0:
        raise subprocess.CalledProcessError(res.returncode, list(cmd), output=stdout, stderr=stderr)
    return res
