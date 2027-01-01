#!/usr/bin/python3 -I
"""Unit checks for `dev doctor` host checks that need no containers.

  subid  the /etc/subuid and /etc/subgid checks identify the user from the
         passwd entry, not $USER: project-switch.py (like any sanitized
         caller) runs `dev doctor` without USER, which used to report both
         entries missing although they exist

Each case runs devpod.cli.subid_checks from the source tree in a child
process with a controlled environment and fixture files.

Usage: scripts/tests/dev-podman/doctor-unit.py [LIB]
  LIB  library directory to test (default: the repository source tree)
"""

import os
import pwd
import subprocess
import sys
import tempfile

sys.dont_write_bytecode = True  # the source tree is imported; leave no __pycache__ in it
HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.abspath(os.path.join(HERE, "..", "..", ".."))
LIB = os.path.abspath(sys.argv[1]) if len(sys.argv) > 1 else os.path.join(REPO, "dot_local", "lib", "private_dev-podman")

DRIVER = r'''
import sys
sys.dont_write_bytecode = True
sys.path.insert(0, sys.argv[1])
from devpod.cli import subid_checks
class R:
    def add(self, status, what, detail=""):
        print(status, what)
subid_checks(R(), files=sys.argv[2:])
'''

RESULTS = []


def check(name, cond, detail=""):
    RESULTS.append(cond)
    print(f"[{'PASS' if cond else 'FAIL'}] {name}" + (f" -- {detail}" if detail and not cond else ""), flush=True)


def run(env, files):
    p = subprocess.run(["/usr/bin/python3", "-I", "-c", DRIVER, LIB, *files], env=env,
                       stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, timeout=60)
    return [line.split(" ", 1)[0] for line in p.stdout.splitlines()], p.stderr.strip()[-300:]


def main():
    pw = pwd.getpwuid(os.getuid())
    base = {"PATH": "/usr/bin:/bin", "HOME": pw.pw_dir, "LANG": "C.UTF-8"}
    with tempfile.TemporaryDirectory(prefix="devpod-doctor-unit-") as d:
        def fixture(name, text):
            path = os.path.join(d, name)
            with open(path, "w", encoding="utf-8") as f:
                f.write(text)
            return path

        by_name = fixture("by-name", f"someone:200000:65536\n{pw.pw_name}:100000:65536\n")
        by_uid = fixture("by-uid", f"{pw.pw_uid}:100000:65536\n")
        other = fixture("other", "someone:200000:65536\n")
        missing = os.path.join(d, "absent")

        for label, env in (("USER unset", base),
                           ("USER wrong", {**base, "USER": "not-" + pw.pw_name}),
                           ("USER correct", {**base, "USER": pw.pw_name})):
            got, err = run(env, [by_name, by_name])
            check(f"name entries found, {label}", got == ["PASS", "PASS"], f"{got} {err}")
        got, err = run(base, [by_uid])
        check("numeric UID entry found", got == ["PASS"], f"{got} {err}")
        got, err = run({**base, "USER": "someone"}, [other])
        check("another user's entry is not accepted, even if USER names it", got == ["FAIL"], f"{got} {err}")
        got, err = run(base, [missing])
        check("missing file fails", got == ["FAIL"], f"{got} {err}")

    failed = RESULTS.count(False)
    print(f"RESULT {len(RESULTS) - failed}/{len(RESULTS)} passed")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
