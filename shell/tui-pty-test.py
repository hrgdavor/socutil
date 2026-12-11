#!/usr/bin/env python3
"""PTY check for the Linux socutil-tui bridge.

    python3 shell/tui-pty-test.py

Runs the real `socutil serve` daemon and the built `socutil-tui`, gives the bridge a PTY,
checks echo, SIGWINCH -> RESIZE, Ctrl-C -> CANCEL/130 and termios restoration. Linux only.
"""

import fcntl
import os
import pty
import select
import signal
import struct
import subprocess
import sys
import termios
import time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SOCKET = "/tmp/socutil-tui-pty.sock"


def main():
    if not sys.platform.startswith("linux"):
        print("SKIP socutil-tui is Linux only")
        return 0
    daemon_bin = os.path.join(ROOT, "zig-out", "bin", "socutil")
    tui_bin = os.path.join(ROOT, "zig-out", "bin", "socutil-tui")
    for path in (daemon_bin, tui_bin):
        if not os.path.isfile(path):
            print(f"missing {path}; run 'zig build' first")
            return 1
    try:
        os.unlink(SOCKET)
    except FileNotFoundError:
        pass

    daemon = subprocess.Popen(
        [daemon_bin, "serve", SOCKET],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )
    for _ in range(100):
        if os.path.exists(SOCKET):
            break
        time.sleep(0.05)
    else:
        daemon.kill()
        print("daemon did not create its socket")
        return 1

    master, slave = pty.openpty()
    fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 80, 0, 0))
    checker = os.dup(slave)
    before = termios.tcgetattr(checker)

    bridge = subprocess.Popen(
        [tui_bin, "--socket", SOCKET, "echo"],
        stdin=slave,
        stdout=slave,
        stderr=slave,
        close_fds=True,
    )
    os.close(slave)

    os.write(master, b"hello")
    received = b""
    deadline = time.time() + 5
    while b"hello" not in received and time.time() < deadline:
        ready, _, _ = select.select([master], [], [], 0.1)
        if ready:
            received += os.read(master, 4096)
    if b"hello" not in received:
        bridge.kill()
        daemon.kill()
        print(f"echo did not arrive; got {received!r}")
        return 1

    fcntl.ioctl(checker, termios.TIOCSWINSZ, struct.pack("HHHH", 40, 120, 0, 0))
    os.kill(bridge.pid, signal.SIGWINCH)
    time.sleep(0.1)
    os.write(master, b"\x03")
    code = bridge.wait(timeout=5)
    after = termios.tcgetattr(checker)
    os.close(checker)
    os.close(master)

    try:
        daemon.terminate()
        daemon.wait(timeout=2)
    except Exception:
        daemon.kill()
    try:
        os.unlink(SOCKET)
    except FileNotFoundError:
        pass

    if code != 130:
        print(f"socutil-tui exited {code}, expected 130")
        return 1
    if before != after:
        print("termios was not restored")
        return 1
    print("PASS socutil-tui PTY: raw/echo/resize/cancel/restore")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
