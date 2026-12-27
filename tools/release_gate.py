#!/usr/bin/env python3
"""Release gate: block a push or a release when the files, the git history or a packed file contains a secret or a
string from a private word list. It runs uppercut-publish-scan and gitleaks. This file is the same in every kit.

Usage, from the root of the repository:
  python tools/release_gate.py                             # the files and the history
  python tools/release_gate.py --artifact dist/pack.tgz    # and a file to be released; repeat it for more

It needs uv, git and gitleaks, and these environment variables:
  RELEASE_GATE_DENYLIST         the word list, one regular expression on each line, kept outside the repository
  RELEASE_GATE_ALLOWED_EMAILS   the addresses commits may use, separated by commas
  GITLEAKS                      the gitleaks program, when it is not on PATH

Exit code 0 means clean, and nothing else does. 1 means something was found or uv could not install
publish-scan, 2 means the gate could not run.
"""

from __future__ import annotations

import argparse
import os
import shutil
import subprocess
import sys
from typing import IO

# Pinned to a commit, so that a release is checked by code that was reviewed.
PUBLISH_SCAN = (
    "uppercut-publish-scan @ git+https://github.com/uppercut-labs/py-kit@f860832bb5ec9b5b679fa7fb8a9c2028ff225de0"
    "#subdirectory=packages/uppercut-publish-scan"
)
PACKED = (".whl", ".zip", ".nupkg", ".tgz", ".tar.gz")


class CannotRun(Exception):
    """Something the gate needs is missing."""


def rules(words: str | None, gitleaks: str | None) -> list[str]:
    """The options that say what to look for."""
    if not words:
        raise CannotRun("set RELEASE_GATE_DENYLIST to the private word list")
    emails = [email.strip() for email in os.environ.get("RELEASE_GATE_ALLOWED_EMAILS", "").split(",") if email.strip()]
    if not emails:
        raise CannotRun("set RELEASE_GATE_ALLOWED_EMAILS to the addresses commits may use")
    return [f"--words={words}", f"--gitleaks={gitleaks or 'gitleaks'}", *(f"--commit-email={email}" for email in emails)]


def artifact_options(artifacts: list[str]) -> list[str]:
    """A packed file must open as an archive. Any other file, such as a script, is read as it is."""
    return [f"--{'archive' if name.lower().endswith(PACKED) else 'file'}={name}" for name in artifacts]


def publish_scan(options: list[str], stdout: IO[str] | int | None = None) -> subprocess.CompletedProcess[str]:
    """Run publish-scan in the current folder."""
    uvx = shutil.which("uvx")
    if uvx is None:
        raise CannotRun("uvx was not found; install uv")
    # Its own variables could add a word list or allow an address without anyone seeing it here.
    environment = {name: value for name, value in os.environ.items() if not name.startswith("PUBLISH_SCAN_")}
    # py-kit has paths longer than git on Windows writes by default. Added after any settings that are already there.
    count = int(environment.get("GIT_CONFIG_COUNT") or 0)
    environment |= {"GIT_CONFIG_COUNT": str(count + 1), f"GIT_CONFIG_KEY_{count}": "core.longpaths", f"GIT_CONFIG_VALUE_{count}": "true"}
    command = [uvx, "--from", PUBLISH_SCAN, "publish-scan", *options]
    return subprocess.run(command, env=environment, stdout=stdout, encoding="utf-8", check=False)


def gitleaks_on_disk(gitleaks: str | None, stdout: IO[str] | int | None = None) -> subprocess.CompletedProcess[str]:
    """Run gitleaks over everything in the current folder except what .gitleaks.toml leaves out.

    publish-scan gives gitleaks only the files git would publish. This also reads the ones git ignores, such as a build.
    """
    program = shutil.which(gitleaks or "gitleaks")
    if program is None:
        raise CannotRun("gitleaks was not found; put it on PATH or set GITLEAKS")
    command = [program, "dir", ".", "--no-banner", "--no-color", "--redact", "--verbose"]
    return subprocess.run(command, stdout=stdout, encoding="utf-8", errors="replace", check=False)


def main() -> int:
    """Run the gate and return its exit code."""
    parser = argparse.ArgumentParser(description="Block a release that holds a secret or a private word.")
    parser.add_argument("--denylist", default=os.environ.get("RELEASE_GATE_DENYLIST"), help="the private word list")
    parser.add_argument("--gitleaks", default=os.environ.get("GITLEAKS"), help="the gitleaks program")
    parser.add_argument("--artifact", action="append", default=[], help="a file to be released")
    given = parser.parse_args()
    try:
        looked_for = rules(given.denylist, given.gitleaks)
        on_disk = gitleaks_on_disk(given.gitleaks).returncode
        code = publish_scan(["--tree=.", "--history", *artifact_options(given.artifact), *looked_for]).returncode
    except CannotRun as error:
        print(f"release gate: {error}", file=sys.stderr)
        return 2
    if code or on_disk:
        print(f"release gate: failed (exit codes: publish-scan {code}, gitleaks {on_disk})")
        return code or 1
    print("release gate: clean")
    return 0


if __name__ == "__main__":
    sys.exit(main())
