#!/usr/bin/env python3
"""
Two-way bridge & MCP stdio server for Autopilot Mac (127.0.0.1:8765).

CLI usage:
  python3 scripts/autopilot_mcp.py status
  python3 scripts/autopilot_mcp.py selftest
  python3 scripts/autopilot_mcp.py scope status|pick|lock_front|unlock
  python3 scripts/autopilot_mcp.py observe [app_name]
  python3 scripts/autopilot_mcp.py som [--out /path/to/som.jpg] [--no-overlay] [--app AppName]
  python3 scripts/autopilot_mcp.py annotate '{"pick":2,"text":"Click File","seconds":6}'
  python3 scripts/autopilot_mcp.py act '{"action":"hover","x":540,"y":340,"reason":"test"}'
  python3 scripts/autopilot_mcp.py run_task '{"goal":"open View menu","app":"Notes","context":"..."}'
  python3 scripts/autopilot_mcp.py goal "open the View menu"
  python3 scripts/autopilot_mcp.py stop

Every request carries the token Autopilot writes (mode 0600) at each launch to
~/Library/Application Support/autopilot-mac/control.token. Resume is only in the app menu.

MCP server usage:
  python3 scripts/autopilot_mcp.py --mcp
"""

import base64
import json
import os
import socket
import subprocess
import sys
import tempfile
import time
from pathlib import Path
from typing import Any, Dict, Optional

HOST = "127.0.0.1"
PORT = 8765
SUPPORT_DIR = Path.home() / "Library" / "Application Support" / "autopilot-mac"
TOKEN_FILE = SUPPORT_DIR / "control.token"
SOM_DIR = SUPPORT_DIR / "som"
JPEG_SUFFIXES = (".jpg", ".jpeg")
RESUME_REFUSAL = "Resume is only available in the Autopilot menu bar."
MAX_LINE_BYTES = 1 << 20  # ControlServer refuses a longer request line


def _read_token() -> str:
    try:
        return TOKEN_FILE.read_text().strip()
    except OSError:
        return ""


def _resolve_som_out(out: str) -> Path:
    """An MCP caller is not the user: only a JPEG inside the output folder or a temp folder."""
    p = Path(out).expanduser()
    if not p.is_absolute():
        p = SOM_DIR / p
    p = Path(os.path.realpath(p))  # a symlink is judged by where it points
    if p.suffix.lower() not in JPEG_SUFFIXES:
        raise ValueError("'out' must end in .jpg or .jpeg")
    roots = [Path(os.path.realpath(r)) for r in (SOM_DIR, tempfile.gettempdir(), "/tmp")]
    if not any(r in p.parents for r in roots):
        raise ValueError(f"'out' must be inside {SOM_DIR} or a temporary folder")
    return p


def _replace_file(path: Path, data: bytes) -> None:
    """Writes a new file and renames it over the target, never through an existing link."""
    path.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as f:
        f.write(data)
    try:
        os.replace(f.name, path)
    except OSError:
        os.unlink(f.name)
        raise


def _find_autopilot_app() -> Optional[Path]:
    candidates = []
    env_path = os.environ.get("AUTOPILOT_APP_PATH", "").strip()
    if env_path:
        candidates.append(Path(env_path).expanduser())
    candidates.extend([
        Path(__file__).resolve().parent.parent / "dist" / "Autopilot.app",
        Path.home() / "Applications" / "Autopilot.app",
        Path("/Applications/Autopilot.app"),
    ])
    for c in candidates:
        if c.exists():
            return c
    return None


def ensure_autopilot_running() -> bool:
    app = _find_autopilot_app()
    if app is None:
        return False
    try:
        subprocess.Popen(
            ["/usr/bin/open", "-g", str(app)],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
    except Exception:
        return False

    deadline = time.time() + 5.0
    while time.time() < deadline:
        try:
            with socket.create_connection((HOST, PORT), timeout=0.4):
                return True
        except OSError:
            time.sleep(0.25)
    return False


def _send_once(payload: Dict[str, Any], timeout: float) -> Dict[str, Any]:
    line = (json.dumps({**payload, "token": _read_token()}, ensure_ascii=False) + "\n").encode("utf-8")
    if len(line) - 1 > MAX_LINE_BYTES:
        return {"ok": False, "error": "Request too large (over 1 MiB). Nothing was sent: split the text."}
    with socket.create_connection((HOST, PORT), timeout=timeout) as sock:
        sock.settimeout(timeout)
        sock.sendall(line)
        buf = b""
        while not buf.endswith(b"\n"):
            chunk = sock.recv(65536)
            if not chunk:
                break
            buf += chunk
    raw = buf.decode("utf-8", errors="replace").strip()
    if not raw:
        return {"ok": False, "error": "Empty reply from Autopilot."}
    return json.loads(raw)


def _send(payload: Dict[str, Any], timeout: float) -> Dict[str, Any]:
    res = _send_once(payload, timeout)
    if res.get("error") == "Unauthorized":
        # Nothing ran. Autopilot may have only just started and not yet written its token.
        time.sleep(0.5)
        res = _send_once(payload, timeout)
    if res.get("error") == "Unauthorized":
        res["error"] = f"Unauthorized: the token in {TOKEN_FILE} was not accepted. Restart Autopilot."
    return res


def send_cmd(payload: Dict[str, Any], timeout: float = 25.0) -> Dict[str, Any]:
    try:
        return _send(payload, timeout)
    except ConnectionRefusedError:
        if payload.get("cmd") != "stop" and ensure_autopilot_running():
            try:
                return _send(payload, timeout)
            except Exception as exc:
                return {"ok": False, "error": f"Bridge error after auto-launch: {exc}"}
        return {
            "ok": False,
            "error": "Autopilot is not running on 127.0.0.1:8765 and could not auto-launch. Run ./scripts/install.sh or open dist/Autopilot.app.",
        }
    except Exception as exc:
        return {"ok": False, "error": f"Bridge error: {exc}"}


MCP_TOOLS = [
    {
        "name": "autopilot_status",
        "description": "Check Autopilot Mac status, active brain slot, permissions (axTrusted/screenAccess), and execution mode (dryRun / stepByStep / skydiveFlow). Auto-launches Autopilot.app if needed.",
        "inputSchema": {"type": "object", "properties": {}, "additionalProperties": False},
    },
    {
        "name": "autopilot_observe",
        "description": "Read clickable Accessibility and Vision OCR UI elements of the target macOS app with numeric IDs and screen coordinates.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "app": {"type": "string", "description": "Optional target app name to focus and inspect (e.g. 'Safari', 'Finder', 'Notes')"},
            },
            "additionalProperties": False,
        },
    },
    {
        "name": "autopilot_som",
        "description": "Capture a Set-of-Marks (SoM) annotated screenshot with numbered cyan boxes and optionally flash them on screen for 4.5s.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "app": {"type": "string", "description": "Optional target app name"},
                "overlay": {"type": "boolean", "description": "Flash live boxes on screen (default true)"},
                "out": {"type": "string", "description": "Optional .jpg path to save the annotated image; only inside ~/Library/Application Support/autopilot-mac/som (relative names go there) or a temp folder"},
            },
            "additionalProperties": False,
        },
    },
    {
        "name": "autopilot_annotate",
        "description": "Draw a glowing curved pointer arrow, target frame, and caption callout on screen to draw the user's attention to an element without moving their mouse.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "text": {"type": "string", "description": "Short caption shown in the callout pill"},
                "app": {"type": "string", "description": "Optional target app name"},
                "pick": {"type": "integer", "description": "1-based element ID from autopilot_observe"},
                "x": {"type": "number", "description": "Global Quartz X coordinate (if pick omitted)"},
                "y": {"type": "number", "description": "Global Quartz Y coordinate (if pick omitted)"},
                "w": {"type": "number", "description": "Target box width (default 44)"},
                "h": {"type": "number", "description": "Target box height (default 28)"},
                "seconds": {"type": "number", "description": "How long to show the arrow (default 6.0)"},
            },
            "required": ["text"],
        },
    },
    {
        "name": "autopilot_act",
        "description": "Perform a mouse or keyboard action via Autopilot's glowing second cursor and safety gate (click, double_click, right_click, hover, drag, scroll, type, key). In background Safari (SafariBridge), 'type' replaces the field value, 'key' supports cmd+a/cmd+v/cmd+down/shift+arrows/delete/return/tab/space/esc in JS, and 'drag' is not supported in the background (it requires native focus). For Rich Text (contenteditable) editors like Reddit, switch to Markdown first (click 'Aa' / formatting options -> 'Switch to Markdown Editor') to edit a plain textarea.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "app": {"type": "string", "description": "Optional target app name to focus before acting"},
                "action": {
                    "type": "string",
                    "enum": ["click", "double_click", "right_click", "hover", "drag", "scroll", "type", "key"],
                    "description": "Action to perform. In background Safari, avoid 'drag' for text selection; use 'type' or 'key' (and switch Rich Text / contenteditable composers like Reddit to Markdown first).",
                },
                "pick": {"type": "integer", "description": "1-based element ID from autopilot_observe"},
                "expect_label": {"type": "string", "description": "Label observe showed for 'pick'; the action is refused if it changed"},
                "x": {"type": "number", "description": "Global Quartz X coordinate (if pick is omitted)"},
                "y": {"type": "number", "description": "Global Quartz Y coordinate (if pick is omitted)"},
                "to_x": {"type": "number", "description": "Drag destination X"},
                "to_y": {"type": "number", "description": "Drag destination Y"},
                "text": {"type": "string", "description": "Text to type (replaces field content in SafariBridge) or key combo (e.g. 'cmd+c', 'cmd+a', 'cmd+v', 'cmd+down', 'shift+down', 'delete', 'return')"},
                "dx": {"type": "number", "description": "Horizontal scroll delta"},
                "dy": {"type": "number", "description": "Vertical scroll delta (negative = down, positive = up)"},
                "reason": {"type": "string", "description": "Short label shown to user"},
            },
            "required": ["action"],
        },
    },
    {
        "name": "autopilot_run_task",
        "description": "Execute a multi-step UI goal inside Autopilot using its configured Brain with isolated per-task context, waiting until completion and returning a clean summary.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "goal": {"type": "string", "description": "Clear goal for the desktop task"},
                "context": {"type": "string", "description": "Self-contained context brief for this single task"},
                "app": {"type": "string", "description": "Optional target macOS app name (launched if not running)"},
                "max_steps": {"type": "integer", "description": "Max UI steps (1..20, default 12)"},
            },
            "required": ["goal"],
        },
    },
    {
        "name": "autopilot_stop",
        "description": "Immediately stop Autopilot Mac, clear overlays, and hide the cursor.",
        "inputSchema": {"type": "object", "properties": {}, "additionalProperties": False},
    },
    {
        "name": "autopilot_scope",
        "description": "Inspect, preflight-approve multiple apps in one Touch ID prompt, lock, or unlock Autopilot's window/app scope boundary (including macOS native SCContentSharingPicker purple window-sharing indicator). preflight, lock_front, lock_app and unlock ask the user for Touch ID.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "action": {"type": "string", "enum": ["status", "pick", "lock_front", "lock_app", "preflight", "unlock"]},
                "app": {"type": "string", "description": "App name when action is 'lock_app'"},
                "apps": {"type": "array", "items": {"type": "string"}, "description": "List of macOS app names to approve upfront in one Touch ID prompt when action is 'preflight'"},
                "grace_minutes": {"type": "integer", "description": "Optional Touch ID grace window in minutes (1..300, default 15) for preflight"},
                "reason": {"type": "string", "description": "Short task summary shown in the preflight popup"},
                "window": {"type": "string", "description": "Optional window title substring when action is 'lock_app'"},
            },
            "required": ["action"],
        },
    },
]


def handle_mcp_tool(name: str, args: Dict[str, Any]) -> Dict[str, Any]:
    if name == "autopilot_status":
        return send_cmd({"cmd": "ping"})
    if name == "autopilot_observe":
        payload: Dict[str, Any] = {"cmd": "observe"}
        if args.get("app"):
            payload["app"] = args["app"]
        return send_cmd(payload)
    if name == "autopilot_som":
        payload = {"cmd": "som", "overlay": bool(args.get("overlay", True))}
        if args.get("app"):
            payload["app"] = args["app"]
        try:
            out_path = _resolve_som_out(str(args["out"])) if args.get("out") else None
        except (ValueError, RuntimeError, OSError) as exc:  # RuntimeError: "~no_such_user"
            return {"ok": False, "error": f"Bad 'out': {exc}"}
        res = send_cmd(payload, timeout=20.0)
        b64 = res.pop("jpegBase64", "")
        if b64 and out_path:
            raw = base64.b64decode(b64)
            try:
                _replace_file(out_path, raw)
            except OSError as exc:
                return {"ok": False, "error": f"Could not save 'out': {exc}"}
            res["savedTo"] = str(out_path)
            res["jpegBytes"] = len(raw)
        elif b64:
            res["jpegBytes"] = len(base64.b64decode(b64))
        return res
    if name == "autopilot_annotate":
        payload = dict(args)
        payload["cmd"] = "annotate"
        return send_cmd(payload)
    if name == "autopilot_act":
        payload = dict(args)
        payload["cmd"] = "act"
        return send_cmd(payload, timeout=60.0)
    if name == "autopilot_run_task":
        payload = dict(args)
        payload["cmd"] = "run_task"
        return send_cmd(payload, timeout=240.0)
    if name == "autopilot_stop":
        return send_cmd({"cmd": "stop"})
    if name == "autopilot_scope":
        payload = dict(args)
        payload["cmd"] = "scope"
        return send_cmd(payload, timeout=60.0)
    return {"ok": False, "error": f"Unknown tool: {name}"}


def _write_rpc(message: Dict[str, Any]) -> None:
    sys.stdout.write(json.dumps(message) + "\n")  # ASCII escapes: no input can make this fail to encode
    sys.stdout.flush()


def _rpc_error(req_id: Any, code: int, message: str) -> None:
    _write_rpc({"jsonrpc": "2.0", "id": req_id, "error": {"code": code, "message": message}})


def _handle_request(req: Any) -> None:
    if not isinstance(req, dict):
        return _rpc_error(None, -32600, "Invalid request: expected an object")

    req_id = req.get("id")
    method = req.get("method", "")
    params = req.get("params") or {}

    if req_id is None:
        return
    if not isinstance(params, dict):
        return _rpc_error(req_id, -32602, "Invalid params: expected an object")

    if method == "initialize":
        result = {
            "protocolVersion": "2024-11-05",
            "capabilities": {"tools": {}},
            "serverInfo": {"name": "autopilot-skydive", "version": "0.4.0"},
        }
    elif method == "ping":
        result = {}
    elif method == "tools/list":
        result = {"tools": MCP_TOOLS}
    elif method == "tools/call":
        tool_name = params.get("name", "")
        tool_args = params.get("arguments") or {}
        if not isinstance(tool_args, dict):
            return _rpc_error(req_id, -32602, "Invalid params: 'arguments' must be an object")
        res = handle_mcp_tool(tool_name, tool_args)
        result = {
            "content": [{"type": "text", "text": json.dumps(res, ensure_ascii=False, indent=2)}],
            "isError": not bool(res.get("ok", False)),
        }
    else:
        return _rpc_error(req_id, -32601, f"Method not found: {method}")

    _write_rpc({"jsonrpc": "2.0", "id": req_id, "result": result})


def run_mcp_server() -> None:
    for raw_line in sys.stdin:
        raw_line = raw_line.strip()
        if not raw_line:
            continue
        try:
            req = json.loads(raw_line)
        except (ValueError, RecursionError):
            continue
        try:
            _handle_request(req)
        except Exception as exc:  # one bad request must not end the server
            req_id = req.get("id") if isinstance(req, dict) else None
            _rpc_error(req_id, -32603, f"Internal error: {type(exc).__name__}: {exc}")


def main() -> int:
    args = sys.argv[1:]
    if not args:
        print(__doc__.strip())
        return 1
    if args[0] == "--mcp":
        run_mcp_server()
        return 0

    cmd = args[0]
    if cmd == "som":
        out_path = None
        overlay = True
        app_name = None
        i = 1
        while i < len(args):
            if args[i] == "--out" and i + 1 < len(args):
                out_path = args[i + 1]
                i += 2
            elif args[i] == "--app" and i + 1 < len(args):
                app_name = args[i + 1]
                i += 2
            elif args[i] == "--no-overlay":
                overlay = False
                i += 1
            else:
                i += 1
        if out_path and not out_path.lower().endswith(JPEG_SUFFIXES):
            print(json.dumps({"ok": False, "error": "--out must end in .jpg or .jpeg"}))
            return 1
        payload: Dict[str, Any] = {"cmd": "som", "overlay": overlay}
        if app_name:
            payload["app"] = app_name
        res = send_cmd(payload, timeout=20.0)
        b64 = res.pop("jpegBase64", "")
        if b64 and out_path:
            raw = base64.b64decode(b64)
            with open(out_path, "wb") as f:
                f.write(raw)
            res["savedTo"] = out_path
            res["jpegBytes"] = len(raw)
        elif b64:
            res["jpegBytes"] = len(base64.b64decode(b64))
    elif cmd == "observe":
        payload = {"cmd": "observe"}
        if len(args) > 1:
            payload["app"] = " ".join(args[1:]).strip()
        res = send_cmd(payload)
    elif cmd == "resume":
        print(json.dumps({"ok": False, "error": RESUME_REFUSAL}))
        return 1
    elif cmd in ("status", "ping", "stop", "selftest"):
        res = send_cmd({"cmd": "ping" if cmd == "status" else cmd})
    elif cmd == "scope":
        if len(args) < 2:
            res = send_cmd({"cmd": "scope", "action": "status"})
        elif args[1].startswith("{"):
            payload = json.loads(args[1])
            payload["cmd"] = "scope"
            res = send_cmd(payload, timeout=60.0)
        elif args[1] == "preflight" and len(args) > 2:
            payload = {"cmd": "scope", "action": "preflight", "apps": [a.strip() for a in " ".join(args[2:]).split(",") if a.strip()]}
            res = send_cmd(payload, timeout=60.0)
        else:
            payload = {"cmd": "scope", "action": args[1]}
            if len(args) > 2:
                payload["app"] = " ".join(args[2:]).strip()
            res = send_cmd(payload, timeout=60.0)
    elif cmd in ("goal", "steer"):
        text = " ".join(args[1:]).strip()
        if not text:
            print(json.dumps({"ok": False, "error": "Missing text"}))
            return 1
        res = send_cmd({"cmd": cmd, "text": text}, timeout=60.0)
    elif cmd in ("act", "annotate", "run_task"):
        if len(args) < 2:
            print(json.dumps({"ok": False, "error": f"Pass JSON object after '{cmd}'"}))
            return 1
        payload = json.loads(args[1])
        payload["cmd"] = cmd
        t = 240.0 if cmd == "run_task" else 60.0
        res = send_cmd(payload, timeout=t)
    else:
        print(json.dumps({"ok": False, "error": f"Unknown command: {cmd}"}))
        return 1

    print(json.dumps(res, ensure_ascii=False, indent=2))
    return 0 if res.get("ok", False) else 1


if __name__ == "__main__":
    raise SystemExit(main())
