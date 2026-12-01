#!/usr/bin/env python3
"""A tiny binary-protocol daemon for the socutil /xterm demo.

It speaks the socutil binary frame protocol directly, draws an ANSI screen, redraws on
RESIZE, and exits on q or CANCEL. Run it on Linux/WSL because it uses AF_UNIX.

    python3 examples/xterm-demo.py /tmp/socutil-xterm-demo.sock

Then run socutil with examples/xterm-demo.json and open http://127.0.0.1:8765/xterm.
"""

import json
import os
import socket
import struct
import sys

HELLO, STDIN, STDOUT, RESIZE, CANCEL, EXIT = 1, 2, 3, 4, 5, 6


def recv_exact(conn, length):
    chunks = []
    remaining = length
    while remaining:
        chunk = conn.recv(remaining)
        if not chunk:
            return None
        chunks.append(chunk)
        remaining -= len(chunk)
    return b"".join(chunks)


def recv_frame(conn):
    header = recv_exact(conn, 6)
    if header is None:
        return None
    kind, flags, length = struct.unpack("<BBI", header)
    if flags != 0 or length > 16 * 1024 * 1024:
        raise ValueError("invalid binary frame")
    payload = recv_exact(conn, length) if length else b""
    if payload is None:
        return None
    return kind, payload


def send_frame(conn, kind, payload=b""):
    conn.sendall(struct.pack("<BBI", kind, 0, len(payload)) + payload)


def send_json(conn, kind, value):
    send_frame(conn, kind, json.dumps(value, separators=(",", ":")).encode("utf-8"))


def draw(rows, cols, last_key=""):
    width = max(40, min(cols or 80, 100))
    border = "+" + "-" * (width - 2) + "+"
    lines = [
        "\x1b[?25l\x1b[2J\x1b[H",
        "\x1b[1;36m" + border + "\x1b[0m",
        "\x1b[1;36m|\x1b[0m socutil xterm demo" + " " * max(0, width - 23) + "\x1b[1;36m|\x1b[0m",
        "\x1b[1;36m" + border + "\x1b[0m",
        "",
        "This is a real ANSI terminal over the binary frame protocol.",
        "It is served by examples/xterm-demo.py through the socutil HTTP relay.",
        "",
        "Resize the browser window to see RESIZE redraw the screen.",
        "Press q to quit. Ctrl-C sends CANCEL and exits 130.",
        "",
        "Last key: " + (repr(last_key) if last_key else "(none)"),
        "Size:     %d rows x %d cols" % (rows or 0, cols or 0),
    ]
    return "\r\n".join(lines)


# The app owns the screen, not socutil-tui. The alternate screen keeps redraws out of the
# terminal's scrollback; `2J` alone clears only the visible screen.
ENTER_SCREEN = b"\x1b[?1049h\x1b[?25l"
LEAVE_SCREEN = b"\x1b[?1049l\x1b[?25h\x1b[0m"


def serve_connection(conn):
    hello = recv_frame(conn)
    if hello is None or hello[0] != HELLO:
        return
    try:
        request = json.loads(hello[1].decode("utf-8"))
    except (UnicodeDecodeError, json.JSONDecodeError):
        send_json(conn, EXIT, {"status": 1, "errtext": "invalid hello"})
        return

    rows = int(request.get("rows", 24) or 24)
    cols = int(request.get("cols", 80) or 80)
    send_json(conn, HELLO, {
        "v": 1,
        "session": "xterm-demo",
        "rows": rows,
        "cols": cols,
        "width_px": 0,
        "height_px": 0,
    })
    send_frame(conn, STDOUT, ENTER_SCREEN)
    send_frame(conn, STDOUT, draw(rows, cols).encode("utf-8"))

    while True:
        frame = recv_frame(conn)
        if frame is None:
            return
        kind, payload = frame
        if kind == STDIN:
            if b"q" in payload:
                send_frame(conn, STDOUT, LEAVE_SCREEN)
                send_json(conn, EXIT, {"status": 0, "errtext": ""})
                return
            last = payload[-1:].decode("latin-1")
            send_frame(conn, STDOUT, draw(rows, cols, last).encode("utf-8"))
        elif kind == RESIZE:
            try:
                size = json.loads(payload.decode("utf-8"))
                rows = int(size.get("rows", rows) or rows)
                cols = int(size.get("cols", cols) or cols)
            except (UnicodeDecodeError, ValueError, json.JSONDecodeError):
                continue
            send_frame(conn, STDOUT, draw(rows, cols).encode("utf-8"))
        elif kind == CANCEL:
            send_frame(conn, STDOUT, LEAVE_SCREEN)
            send_json(conn, EXIT, {"status": 130, "errtext": "canceled"})
            return
        elif kind == EXIT:
            return
        # CONTROL and unknown client frames are ignored.


def main():
    path = sys.argv[1] if len(sys.argv) > 1 else "/tmp/socutil-xterm-demo.sock"
    try:
        os.unlink(path)
    except FileNotFoundError:
        pass

    server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    server.bind(path)
    server.listen(4)
    os.chmod(path, 0o600)
    print("xterm demo listening on unix:%s" % path, flush=True)

    try:
        while True:
            conn, _ = server.accept()
            with conn:
                try:
                    serve_connection(conn)
                except (BrokenPipeError, ConnectionResetError):
                    pass
    finally:
        server.close()
        try:
            os.unlink(path)
        except FileNotFoundError:
            pass


if __name__ == "__main__":
    main()
