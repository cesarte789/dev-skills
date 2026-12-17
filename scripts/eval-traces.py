#!/usr/bin/env python3
"""Copy each eval run's trace into the results, for .github/workflows/evals.yml.

Usage: eval-traces.py <result.json> <destination directory>

`claude plugin eval --json` names each run's transcript in the run's
`tracePath` (cases[].arms.<arm>[]), a file outside the workspace that is lost
with the runner. This copies each one to
<destination>/<case>/<arm>-run<N>.jsonl, with one directory per `/`-separated
part of the case name and every part reduced to A-Z a-z 0-9 . _ -. It skips a
trace whose path holds a symlink below its top-level directory (macOS's /tmp
and /var are symlinks the system made), opens the file without following one or
waiting on it, and copies only a regular file with no other hard link, removing
a copy that failed partway. A name that two cases reduce to the same target
keeps the first trace and warns about the rest. A warning names the run only by
its sanitized target and the error only by its type and reason: it prints no
other value or content it read.

Anything it cannot copy, or a result it cannot read, is a warning, never a
failure: it always exits 0, so the traces never decide whether a run passed.
"""
import fcntl
import json
import os
import re
import shutil
import stat
import sys


def warn(message):
    print(f"::warning::{message}")


def why(error):
    """An error's type and reason, never its repr: a decode error's repr holds
    every byte it was given, an encode error names the character it failed on,
    and a warning lands in the public job log."""
    if isinstance(error, (UnicodeDecodeError, UnicodeEncodeError)):
        return f"{type(error).__name__}: {error.reason} at {error.start}"
    if isinstance(error, OSError) and error.strerror:
        return f"{type(error).__name__}: {error.strerror}"  # not the path it names
    return f"{type(error).__name__}: {error}".replace("\n", " ")


def part(text):
    text = re.sub(r"[^A-Za-z0-9._-]+", "_", text)
    return text if text.strip(".") else "_" + text


def system_path(absolute):
    """The path with its top-level directory resolved, and nothing below it.

    macOS's /tmp and /var are symlinks to /private/tmp and /private/var, so a
    trace under them would otherwise read as reached through a symlink. Only
    the system can link a directory at /, so resolving that one part trusts
    nothing a run wrote."""
    parts = absolute.split(os.sep, 2)  # ["", top, rest]
    if len(parts) < 3 or not parts[1]:
        return absolute
    return os.path.join(os.path.realpath(os.sep + parts[1]), parts[2])


def opened_path(fd):
    """The path the system records for an open file: /proc on Linux, F_GETPATH
    on macOS, or None where neither exists."""
    if os.path.isdir("/proc/self/fd"):
        return os.readlink(f"/proc/self/fd/{fd}")
    if hasattr(fcntl, "F_GETPATH"):
        buffer = fcntl.fcntl(fd, fcntl.F_GETPATH, bytes(1024))  # MAXPATHLEN
        return os.fsdecode(buffer.split(b"\0", 1)[0])
    return None


def copy(source, target):
    absolute = system_path(os.path.abspath(source))
    if os.path.realpath(os.path.dirname(absolute)) != os.path.dirname(absolute):
        raise OSError("its directory is reached through a symlink")
    with os.fdopen(os.open(absolute, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb") as src:
        info = os.fstat(src.fileno())
        if not stat.S_ISREG(info.st_mode):
            raise OSError("not a regular file")
        if info.st_nlink != 1:  # a hard link can name any file on the runner
            raise OSError("has more than one link")
        # A directory swapped for a symlink after the check above would still
        # be followed by the open: where the system says what was opened, compare.
        opened = opened_path(src.fileno())
        if opened is not None and opened != absolute:
            raise OSError("opened through a symlink")
        os.makedirs(os.path.dirname(target), exist_ok=True)
        dst = open(target, "xb")
        try:
            with dst:  # closing flushes the buffer, which can fail too
                shutil.copyfileobj(src, dst)
        except BaseException:
            os.unlink(target)  # never leave a partial trace in the artifact
            raise


def collect(path, dest):
    try:
        with open(path, encoding="utf-8") as f:
            doc = json.load(f)
        if not isinstance(doc, dict):
            raise ValueError("not a JSON object")
    except (OSError, ValueError) as e:
        warn(f"no traces collected: {path} is unreadable ({why(e)})")
        return
    cases = doc.get("cases") if isinstance(doc.get("cases"), list) else []
    copied = 0
    for case in cases:
        if not isinstance(case, dict):
            continue
        name = case.get("name")
        parts = [part(p) for p in name.split("/")] if isinstance(name, str) and name else ["_unnamed"]
        arms = case.get("arms") if isinstance(case.get("arms"), dict) else {}
        for arm, runs in arms.items():
            for i, run in enumerate(runs if isinstance(runs, list) else [], 1):
                # Warnings name the run by its sanitized target, never by a
                # value read from the result.
                where = "/".join([*parts, f"{part(arm)}-run{i}"])
                trace = run.get("tracePath") if isinstance(run, dict) else None
                if not (isinstance(trace, str) and trace):
                    warn(f"{where}: no tracePath")
                    continue
                target = os.path.join(dest, *parts, f"{part(arm)}-run{i}.jsonl")
                try:
                    copy(trace, target)
                except (OSError, ValueError) as e:  # ValueError: a NUL in the path
                    warn(f"{where}: trace not copied ({why(e)})")
                    continue
                copied += 1
    print(f"Copied {copied} run traces to {dest}/.")


def main():
    try:
        collect(sys.argv[1], sys.argv[2])
    except Exception as e:  # noqa: BLE001 - a trace never fails the job
        warn(f"trace collection stopped: {type(e).__name__}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
