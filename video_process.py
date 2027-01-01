#!/usr/bin/env python3
"""Own an inference process group and reap it if the private backend disappears."""
import contextlib
import os
import signal
import subprocess
import sys
import time


def main():
    parent = int(sys.argv[1])
    cancelled = False
    child = None

    def stop(_signal, _frame):
        nonlocal cancelled
        cancelled = True

    signal.signal(signal.SIGTERM, stop)
    signal.signal(signal.SIGINT, stop)
    try:
        if os.getppid() != parent:
            return 130
        child = subprocess.Popen(sys.argv[2:], stdin=subprocess.DEVNULL)
        while child.poll() is None:
            if cancelled or os.getppid() != parent:
                # The backend creates this supervisor in its own session. Include
                # codec descendants, but suppress further signals to ourselves.
                signal.signal(signal.SIGTERM, signal.SIG_IGN)
                with contextlib.suppress(ProcessLookupError):
                    os.killpg(os.getpgrp(), signal.SIGTERM)
                try:
                    child.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    os.killpg(os.getpgrp(), signal.SIGKILL)
                return 130
            time.sleep(0.2)
        return child.returncode
    finally:
        if child and child.poll() is None:
            child.kill()
            child.wait()


if __name__ == '__main__':
    raise SystemExit(main())
