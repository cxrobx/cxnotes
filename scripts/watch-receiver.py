#!/usr/bin/env python3
"""Hold an OS advisory lock across exec, including crashes and machine reboots."""
import fcntl
import os
from pathlib import Path
import shutil
import sys


def acquire_lock(root):
    root.mkdir(parents=True, exist_ok=True, mode=0o700)
    fd = os.open(root / '.receiver.lock', os.O_CREAT | os.O_RDWR, 0o600)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        os.close(fd)
        raise RuntimeError('Another watch receiver owns this recording directory.')
    os.ftruncate(fd, 0)
    os.write(fd, str(os.getpid()).encode())
    os.set_inheritable(fd, True)
    # Never unlink a flock file: concurrent callers must lock the same inode.
    return fd


def main():
    node = sys.argv[1] if len(sys.argv) > 1 else shutil.which('node')
    if not node or not Path(node).is_file():
        raise RuntimeError('Node is unavailable. Add it to PATH or pass its absolute path.')
    root = Path(os.environ.get('CXNOTES_WATCH_ROOT', str(
        Path.home() / 'Library/Application Support/CXNotes/watch-captures')))
    fd = acquire_lock(root)
    os.environ['CXNOTES_WATCH_LOCK_FD'] = str(fd)
    script = Path(__file__).resolve().with_suffix('.js')
    os.execv(node, [node, str(script)])


if __name__ == '__main__':
    try:
        main()
    except (OSError, RuntimeError) as error:
        print(str(error), file=sys.stderr)
        sys.exit(75)
