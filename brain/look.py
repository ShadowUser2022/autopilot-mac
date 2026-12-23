#!/usr/bin/env python3
"""v0.1 LOOK: take a screenshot, ask a model what it sees. Reads only, controls nothing.
Standard library only. Backend: Claude if ANTHROPIC_API_KEY is set, otherwise free local Ollama."""
import base64, json, os, subprocess, sys, tempfile, urllib.request

MODEL = os.environ.get("AUTOPILOT_MODEL", "claude-sonnet-5-5")
PROMPT = sys.argv[1] if len(sys.argv) > 1 else (
    "Describe what is on this screen: the frontmost app, the main UI elements, "
    "and what a user could do next. Be brief.")

def screenshot() -> bytes:
    with tempfile.TemporaryDirectory() as d:
        path = os.path.join(d, "s.png")
        subprocess.run(["screencapture", "-x", "-t", "png", path], check=True)
        # shrink so it uploads fast and costs less
        subprocess.run(["sips", "-Z", "1600", path], check=True, capture_output=True)
        with open(path, "rb") as f:
            return f.read()

def _model_from_settings(default):
    """Model chosen in the app's Settings (~/Library/Application Support/autopilot-mac/settings.json)."""
    try:
        p = os.path.expanduser("~/Library/Application Support/autopilot-mac/settings.json")
        return json.load(open(p)).get("ollama_model") or default
    except Exception:
        return default
OLLAMA_MODEL = os.environ.get("OLLAMA_MODEL") or _model_from_settings("qwen2.5vl:3b")

def ask_ollama(png: bytes) -> str:
    """Free, local: nothing leaves this Mac. Needs `ollama serve` and a vision model pulled."""
    body = {"model": OLLAMA_MODEL, "stream": False, "messages": [
        {"role": "user", "content": PROMPT, "images": [base64.b64encode(png).decode()]}]}
    req = urllib.request.Request("http://127.0.0.1:11434/api/chat",
        data=json.dumps(body).encode(), method="POST", headers={"content-type": "application/json"})
    with urllib.request.urlopen(req, timeout=300) as r:
        return json.load(r)["message"]["content"]

def ask(png: bytes) -> str:
    if os.environ.get("AUTOPILOT_BACKEND", "").lower() == "ollama" or not os.environ.get("ANTHROPIC_API_KEY"):
        return ask_ollama(png)
    key = os.environ["ANTHROPIC_API_KEY"]
    body = {"model": MODEL, "max_tokens": 600, "messages": [{"role": "user", "content": [
        {"type": "image", "source": {"type": "base64", "media_type": "image/png",
                                     "data": base64.b64encode(png).decode()}},
        {"type": "text", "text": PROMPT}]}]}
    req = urllib.request.Request("https://api.anthropic.com/v1/messages",
        data=json.dumps(body).encode(), method="POST",
        headers={"x-api-key": key, "anthropic-version": "2023-06-01",
                 "content-type": "application/json"})
    with urllib.request.urlopen(req, timeout=60) as r:
        return "".join(b.get("text", "") for b in json.load(r)["content"])

if __name__ == "__main__":
    print(ask(screenshot()))
