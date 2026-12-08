import os
import sys
import time

import fpengine.cli
import fpengine.commands.scan

original = fpengine.commands.scan.read_faces


def slow(path, *, stat_result=None):
    pid_file = os.environ.get("SLOW_POOL_PID_FILE")
    parent_pid = os.environ.get("SLOW_POOL_PARENT_PID")
    if pid_file and str(os.getpid()) != parent_pid:
        with open(pid_file, "a", encoding="utf-8") as handle:
            handle.write(f"{os.getpid()}\n")
            handle.flush()
    time.sleep(0.5)
    return original(path, stat_result=stat_result)


fpengine.commands.scan.read_faces = slow

if __name__ == "__main__":
    os.environ["SLOW_POOL_PARENT_PID"] = str(os.getpid())
    os.environ["FPENGINE_SCAN_ALLOW_PATCHED_POOL"] = "1"
    raise SystemExit(fpengine.cli.main(sys.argv[1:]))
