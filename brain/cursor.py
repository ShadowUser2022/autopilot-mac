#!/usr/bin/env python3
"""Drive the overlay cursor from the terminal (the app must be running).
  python3 brain/cursor.py move 600 400
  python3 brain/cursor.py click 600 400
  python3 brain/cursor.py hide
Each command carries the token the app writes (mode 0600) at launch."""
import os, socket, sys

TOKEN_FILE = os.path.expanduser("~/Library/Application Support/autopilot-mac/control.token")

def send(cmd: str) -> str:
    """Raises OSError when the app is not running or does not accept the token."""
    with socket.create_connection(("127.0.0.1", 8765), timeout=3) as s:
        with open(TOKEN_FILE) as f:
            token = f.read().strip()
        s.sendall(f"{token} {cmd}\n".encode())
        reply = s.recv(64).decode().strip()
    if not reply:
        raise PermissionError("Autopilot refused the command (stale control token?)")
    return reply

if __name__ == "__main__":
    print(send(" ".join(sys.argv[1:])))
