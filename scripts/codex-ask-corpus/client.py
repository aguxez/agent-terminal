#!/usr/bin/env python3
"""Attaches a size-controlled herdr client to the corpus session.

The headless server lays panes out on a 120x40 area and hands a pane's pty its
size once, at spawn: moving the layout afterwards moves the rect but not the
pty, so the harness keeps drawing at the width it got. A real client is what
herdr measures, so a client at a given size re-sizes the area and the panes.

  python3 client.py 160 50        # attach at 160x50 until killed
"""
import fcntl
import os
import pty
import signal
import struct
import sys
import termios
import time

SESSION = "at-codex-corpus"


def main():
    cols, rows = int(sys.argv[1]), int(sys.argv[2])
    env = {key: value for key, value in os.environ.items() if not key.startswith("HERDR_")}
    pid, fd = pty.fork()
    if pid == 0:
        os.execvpe("herdr", ["herdr", "session", "attach", SESSION], env)
        os._exit(127)
    fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, 0, 0))
    os.kill(pid, signal.SIGWINCH)
    try:
        while True:
            time.sleep(0.2)
            os.read(fd, 1 << 16)
    except OSError:
        pass
    finally:
        try:
            os.kill(pid, signal.SIGTERM)
        except OSError:
            pass


if __name__ == "__main__":
    main()
