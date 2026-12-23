#!/usr/bin/env python3
"""Drive the overlay cursor from the terminal (the app must be running).
  python3 brain/cursor.py move 600 400
  python3 brain/cursor.py click 600 400
  python3 brain/cursor.py hide"""
import socket, sys

def send(cmd: str) -> str:
    with socket.create_connection(("127.0.0.1", 8765), timeout=3) as s:
        s.sendall((cmd + "\n").encode())
        return s.recv(64).decode().strip()

if __name__ == "__main__":
    print(send(" ".join(sys.argv[1:])))
