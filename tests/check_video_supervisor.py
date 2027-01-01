"""Test termination and parent loss against a disposable child, without MLX."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time


def wait_for(predicate, timeout=6):
    deadline = time.monotonic() + timeout
    while not predicate():
        if time.monotonic() > deadline:
            raise TimeoutError("Video process did not reach expected state")
        time.sleep(0.05)


def stopped(pid):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return True
    return False


with tempfile.TemporaryDirectory() as directory:
    child = Path(directory, "child")
    code = "import os,time,sys;open(sys.argv[1],'w').write(str(os.getpid()));time.sleep(15)"
    cmd = [sys.executable, "-c", code, str(child)]
    for orphan in (False, True):
        if orphan:
            launcher = "import subprocess,sys,os;print(subprocess.Popen([sys.argv[1],str(os.getpid()),*sys.argv[2:]]).pid,flush=True);sys.stdin.readline()"
            owner = subprocess.Popen([sys.executable, "-c", launcher, sys.argv[1], *cmd],
                                     stdin=subprocess.PIPE, stdout=subprocess.PIPE)
            supervisor = int(owner.stdout.readline())
        else:
            process = subprocess.Popen([sys.argv[1], str(os.getpid()), *cmd])
            supervisor = process.pid
        wait_for(lambda: child.exists() and child.stat().st_size)
        pid = int(child.read_text())
        if orphan:
            owner.stdin.close()
            owner.wait(timeout=3)
            owner.stdout.close()
        else:
            process.terminate()
            assert process.wait(timeout=6) == 130
        wait_for(lambda: stopped(pid) and stopped(supervisor))
        child.unlink()
print("PASS: native supervisor reaps LTX child on cancellation and app exit")
