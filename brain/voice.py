#!/usr/bin/env python3
"""v0.4 VOICE (push-to-talk, test): speak -> local Whisper -> text -> ONE proposed action -> you approve (y/n).
Only action so far: open an app ("open Finder", "відкрий Safari", "открой Заметки").
Nothing leaves this Mac. Press Enter to start recording, Enter again to stop.
Usage: python3 voice.py            (microphone)
       python3 voice.py file.wav   (test without microphone)
Config via env: WHISPER_CLI, WHISPER_MODEL, WHISPER_LANG (default auto), MIC_INDEX (default 0)."""
import os, re, subprocess, sys, tempfile
import cursor

def _cfg(key, default):
    """Values chosen in the app's Settings window."""
    try:
        import json
        return json.load(open(os.path.expanduser("~/Library/Application Support/autopilot-mac/settings.json"))).get(key) or default
    except Exception:
        return default

WHISPER_CLI = os.environ.get("WHISPER_CLI", os.path.expanduser("~/whisper.cpp/build/bin/whisper-cli"))
WHISPER_MODEL = os.environ.get("WHISPER_MODEL") or _cfg("whisper_model", os.path.expanduser("~/whisper.cpp/models/ggml-small.bin"))
LANG = os.environ.get("WHISPER_LANG") or _cfg("whisper_lang", "auto")
MIC = os.environ.get("MIC_INDEX", "0")

ALIASES = {"файндер": "Finder", "файндир": "Finder", "финдер": "Finder", "файндері": "Finder", "файндере": "Finder",
           "сафарі": "Safari", "сафари": "Safari", "хром": "Google Chrome", "chrome": "Google Chrome",
           "нотатки": "Notes", "заметки": "Notes", "календар": "Calendar", "календарь": "Calendar",
           "термінал": "Terminal", "терминал": "Terminal", "налаштування": "System Settings", "настройки": "System Settings"}
VERBS = r"(?:open|launch|start|відкрий|відкрити|запусти|открой|открыть|запусти)"

def record(path):
    input("Press Enter to START recording… ")
    p = subprocess.Popen(["ffmpeg", "-y", "-loglevel", "error", "-f", "avfoundation", "-i", f":{MIC}",
                          "-ar", "16000", "-ac", "1", path], stdin=subprocess.PIPE)
    input("Recording… press Enter to STOP. ")
    try:
        p.communicate(b"q", timeout=5)
    except subprocess.TimeoutExpired:
        p.kill()

def to_wav16k(src, dst):
    subprocess.run(["ffmpeg", "-y", "-loglevel", "error", "-i", src, "-ar", "16000", "-ac", "1", dst], check=True)

def transcribe(wav):
    for need in (WHISPER_CLI, WHISPER_MODEL):
        if not os.path.exists(need):
            sys.exit(f"Missing: {need}")
    out = subprocess.run([WHISPER_CLI, "-m", WHISPER_MODEL, "-f", wav, "-l", LANG, "-nt", "-np"],
                         capture_output=True, text=True)
    return " ".join(out.stdout.split()).strip()

def parse(text):
    """-> app name or None."""
    t = re.sub(r"[.,!?«»\"']", " ", text.lower())
    m = re.search(VERBS + r"\s+(?:the\s+|app\s+|програму\s+|приложение\s+)?(.+)$", t)
    if not m:
        return None
    name = m.group(1).strip()
    if name in ALIASES:
        return ALIASES[name]
    return name.title()

def app_exists(name):
    return subprocess.run(["open", "-Ra", name], capture_output=True).returncode == 0

def main():
    with tempfile.TemporaryDirectory() as d:
        if len(sys.argv) > 1:
            wav = os.path.join(d, "in.wav"); to_wav16k(sys.argv[1], wav)
        else:
            raw = os.path.join(d, "mic.wav"); record(raw)
            wav = raw
        print("Listening…")
        text = transcribe(wav)
    print(f'Heard: "{text}"')
    app = parse(text)
    if not app:
        return print("I did not understand an action. For now I can only: open <app>.")
    if not app_exists(app):
        return print(f'No app called "{app}" found.')
    try:
        if cursor.send("status") == "stopped":
            return print("STOPPED in the app. Press Resume in the menu first.")
    except OSError:
        pass  # cursor app not running: fine for opening an app
    print(f"WOULD open app: {app}")
    if input("Approve? (y/n) ").strip().lower() == "y":
        subprocess.run(["open", "-a", app]); print("Opened.")
    else:
        print("Rejected.")

if __name__ == "__main__":
    main()
