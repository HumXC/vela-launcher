"""Shared child-process runner for local test fixtures.

Captures child output in quiet mode (--test-exe) and only forwards stdout/stderr
when the child fails, keeping passing `zig build test-all` runs clean.
"""

import subprocess
import sys


def flush_output(stdout, stderr):
    if stdout:
        sys.stdout.buffer.write(stdout)
        sys.stdout.buffer.flush()
    if stderr:
        sys.stderr.buffer.write(stderr)
        sys.stderr.buffer.flush()


def run_test_command(command, *, cwd, env, quiet=False):
    try:
        if quiet:
            completed = subprocess.run(command, cwd=cwd, env=env, capture_output=True)
            status = completed.returncode if completed.returncode >= 0 else 128 - completed.returncode
            if status != 0:
                flush_output(completed.stdout, completed.stderr)
            return status, completed.stdout, completed.stderr
        completed = subprocess.run(command, cwd=cwd, env=env)
        status = completed.returncode if completed.returncode >= 0 else 128 - completed.returncode
        return status, b"", b""
    except KeyboardInterrupt:
        return 130, b"", b""
