#!/usr/bin/python3
"""Removes leftovers that nothing uses and nothing would create again. Called by 'vm clean'."""
import glob
import os
import re
import shutil
import stat
import sys
import time

DRY_RUN = "--dry-run" in sys.argv
HOME = os.environ["HOME"]
ROOT = os.environ.get("T3VM_ROOT", "")
LOG = f"{HOME}/.t3vm/clean.log"
DAY = 86400


def read(path):
    try:
        with open(path, "rb") as file:
            return os.fsdecode(file.read())
    except OSError:
        return ""


def link(path):
    try:
        return os.readlink(path)
    except OSError:
        return ""


def paths_in_use():
    """Everything running processes have open, run from, or were started with."""
    found = set()
    for proc in glob.glob("/proc/[0-9]*"):
        args = read(f"{proc}/cmdline").split("\0")
        env = read(f"{proc}/environ").split("\0")
        # PRoot only pretends to change folders, so /proc/<pid>/cwd can be wrong. PWD is not.
        folders = {link(f"{proc}/cwd"), *(value[4:] for value in env if value.startswith("PWD="))}
        found.update(args, env, folders)
        found.update(os.path.normpath(f"{folder}/{arg}") for folder in folders if folder for arg in args if arg)
        found.update(line.split(None, 5)[-1] for line in read(f"{proc}/maps").splitlines())
        found.add(link(f"{proc}/exe"))
        found.update(link(fd) for fd in glob.glob(f"{proc}/fd/*"))
    return "\n".join(path for path in found if re.search("/tmp/|/versions/", path))


def used(path):
    global IN_USE, checked
    if time.monotonic() - checked > 10:
        IN_USE, checked = paths_in_use(), time.monotonic()
    # Processes outside this PRoot show paths with a prefix, so compare the end only.
    short = path.removeprefix(ROOT).removeprefix(HOME)
    return re.search(re.escape(short) + r"(?![\w.-])", IN_USE)


def size_if_abandoned(path, before):
    """The size in bytes, or None to keep it. Raises OSError if any of it cannot be checked."""
    info = os.lstat(path)
    # Unpacked and downloaded files can carry an old modification time. The change time is real.
    if info.st_ctime >= before:
        return None
    if stat.S_ISREG(info.st_mode):
        return None if info.st_atime >= before else info.st_blocks * 512
    if stat.S_ISLNK(info.st_mode):
        return 0
    if not stat.S_ISDIR(info.st_mode):
        return None  # a socket or pipe belongs to a server
    total = info.st_blocks * 512
    for entry in os.scandir(path):
        if entry.name == ".git":
            return None  # may hold work that exists nowhere else
        if entry.is_dir(follow_symlinks=False) and entry.stat(follow_symlinks=False).st_dev != info.st_dev:
            return None
        size = size_if_abandoned(entry.path, before)
        if size is None:
            return None
        total += size
    return total


def leftovers():
    now = time.time()
    override = os.environ.get("T3VM_CLEAN_BEFORE")
    recent = float(override or now - 3 * DAY)
    old = float(override or now - 30 * DAY)

    for folder, before in ((f"{ROOT}/tmp", recent), (f"{ROOT}/var/tmp", old)):
        for path in glob.glob(f"{glob.escape(folder)}/*"):
            if not path.endswith((".pid", ".lock")) and not re.fullmatch(r"claude-\d+", os.path.basename(path)):
                yield path, before
    # Claude Code keeps one folder per session: /tmp/claude-0/<project>/<session>
    for path in glob.glob(f"{glob.escape(ROOT)}/tmp/claude-*/*/*") + glob.glob(f"{glob.escape(ROOT)}/tmp/claude-*/.*/*"):
        yield path, recent
    archives = f"{glob.escape(ROOT)}/var/cache/apt/archives"
    for path in glob.glob(f"{archives}/*.deb") + glob.glob(f"{archives}/partial/*.deb*"):
        yield path, recent
    for path in glob.glob(f"{glob.escape(HOME)}/.npm/_cacache/tmp/*"):
        yield path, recent

    versions = os.path.realpath(f"{HOME}/.local/share/claude/versions")
    current = os.path.realpath(f"{HOME}/.local/bin/claude")
    if os.path.dirname(current) == versions and os.path.isfile(current):
        for path in glob.glob(f"{glob.escape(versions)}/*"):
            if os.path.getmtime(path) < os.path.getmtime(current):
                yield path, recent


def remove(path):
    if os.path.isdir(path) and not os.path.islink(path):
        shutil.rmtree(path)
    else:
        os.remove(path)


IN_USE, checked = paths_in_use(), time.monotonic()
if not read("/proc/self/cmdline"):
    sys.exit("[vm] Cannot see which files are in use, so nothing was removed.")
removed = []
for path, before in list(leftovers()):
    try:
        size = None if used(path) else size_if_abandoned(path, before)
        if size is None or used(path):
            continue
        if not DRY_RUN:
            remove(path)
        removed.append((size, path))
    except OSError:
        continue

lines = [f"{size // 1024:8d} kB  {path}\n" for size, path in sorted(removed, reverse=True)]
total = f"{len(removed)} leftover(s), {sum(size for size, _ in removed) // 1024 // 1024} MB"
if DRY_RUN:
    sys.stdout.reconfigure(errors="replace")
    print("".join(lines) + f"[vm] Would remove {total}.")
elif removed:
    with open(LOG, "w", errors="replace") as file:
        file.writelines(lines)
    print(f"[vm] Removed {total}. List: {LOG}")
elif "auto" not in sys.argv:
    print("[vm] Nothing to clean up.")
