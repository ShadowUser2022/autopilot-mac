#!/usr/bin/env python3
"""v0.2 PROPOSE: screenshot + your goal -> model proposes ONE action -> second cursor shows it -> you approve.
It NEVER clicks or types (that is v0.3). Standard library only.
Usage: python3 propose.py "click the Show all link"
Backend: Claude if ANTHROPIC_API_KEY is set, else free local Ollama (qwen2.5vl:3b)."""
import base64, json, os, re, subprocess, sys, tempfile, urllib.request
import cursor  # sends commands to the overlay app (127.0.0.1:8765)

IMG_W = 1280
def _model_from_settings(default):
    """Model chosen in the app's Settings (~/Library/Application Support/autopilot-mac/settings.json)."""
    try:
        p = os.path.expanduser("~/Library/Application Support/autopilot-mac/settings.json")
        return json.load(open(p)).get("ollama_model") or default
    except Exception:
        return default
OLLAMA_MODEL = os.environ.get("OLLAMA_MODEL") or _model_from_settings("qwen2.5vl:3b")
CLAUDE_MODEL = os.environ.get("AUTOPILOT_MODEL", "claude-sonnet-5-5")

def screen_points():
    """Screen size in points (what the cursor app uses), top-left origin."""
    out = subprocess.run(["osascript", "-e", 'tell application "Finder" to get bounds of window of desktop'],
                         capture_output=True, text=True).stdout
    x0, y0, x1, y1 = [int(v) for v in out.replace(" ", "").split(",")]
    return x1 - x0, y1 - y0

def screenshot():
    with tempfile.TemporaryDirectory() as d:
        p = os.path.join(d, "s.png")
        subprocess.run(["screencapture", "-x", "-t", "png", p], check=True)
        subprocess.run(["sips", "-Z", str(IMG_W), p], check=True, capture_output=True)
        info = subprocess.run(["sips", "-g", "pixelWidth", "-g", "pixelHeight", p], capture_output=True, text=True).stdout
        w = int(re.search(r"pixelWidth: (\d+)", info).group(1)); h = int(re.search(r"pixelHeight: (\d+)", info).group(1))
        return open(p, "rb").read(), w, h

def prompt(goal, w, h):
    return (f"You control a Mac. The screenshot is {w}x{h} pixels. User goal: {goal}\n"
            "Propose exactly ONE next action. Reply with JSON only:\n"
            '{"action":"click"|"type"|"none","x":<pixel x in this image>,"y":<pixel y>,"text":"<for type>","reason":"<one short sentence>"}\n'
            'Use "none" if the goal is already done or cannot be done from this screen.')

def ask_ollama(png, text):
    body = {"model": OLLAMA_MODEL, "stream": False, "format": "json",
            "messages": [{"role": "user", "content": text, "images": [base64.b64encode(png).decode()]}]}
    req = urllib.request.Request("http://127.0.0.1:11434/api/chat", data=json.dumps(body).encode(),
                                 method="POST", headers={"content-type": "application/json"})
    with urllib.request.urlopen(req, timeout=300) as r:
        return json.load(r)["message"]["content"]

def ask_claude(png, text):
    body = {"model": CLAUDE_MODEL, "max_tokens": 300, "messages": [{"role": "user", "content": [
        {"type": "image", "source": {"type": "base64", "media_type": "image/png", "data": base64.b64encode(png).decode()}},
        {"type": "text", "text": text}]}]}
    req = urllib.request.Request("https://api.anthropic.com/v1/messages", data=json.dumps(body).encode(), method="POST",
        headers={"x-api-key": os.environ["ANTHROPIC_API_KEY"], "anthropic-version": "2023-06-01", "content-type": "application/json"})
    with urllib.request.urlopen(req, timeout=60) as r:
        return "".join(b.get("text", "") for b in json.load(r)["content"])

def parse(raw):
    m = re.search(r"\{.*\}", raw, re.S)
    return json.loads(m.group(0)) if m else {"action": "none", "reason": f"unreadable reply: {raw[:80]}"}

def main():
    if len(sys.argv) < 2:
        sys.exit('Usage: propose.py "what you want done"')
    goal = " ".join(sys.argv[1:])
    png, w, h = screenshot()
    pw, ph = screen_points()
    ask = ask_claude if os.environ.get("ANTHROPIC_API_KEY") and os.environ.get("AUTOPILOT_BACKEND") != "ollama" else ask_ollama
    act = parse(ask(png, prompt(goal, w, h)))
    print("Proposal:", json.dumps(act, ensure_ascii=False))
    kind = act.get("action", "none")
    if kind == "none":
        return print("Nothing to do:", act.get("reason", ""))
    if kind == "click" and not all(isinstance(act.get(k), (int, float)) for k in ("x", "y")):
        return print("The model did not give coordinates. Proposal rejected (nothing moved).")
    if kind == "click":
        x, y = float(act["x"]) * pw / w, float(act["y"]) * ph / h
        x, y = max(0, min(pw - 1, x)), max(0, min(ph - 1, y))
        try:
            if cursor.send(f"move {x:.0f} {y:.0f}") == "stopped":
                return print("STOPPED in the app. Press Resume in the menu first.")
            print(f"Second cursor moved to ({x:.0f}, {y:.0f}).")
        except OSError as e:
            print(f"(cursor not moved: {e}; start the app with: cd app && swift run)")
    print(f"WOULD {kind}: {act.get('reason','')}")
    ok = input("Approve? (y/n) ").strip().lower() == "y"
    print("Approved. v0.3 would do it now; v0.2 does NOT click or type." if ok else "Rejected.")

if __name__ == "__main__":
    main()
