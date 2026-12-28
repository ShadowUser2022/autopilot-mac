#!/bin/bash
# Safe installer for Autopilot Mac + Antigravity SkyDive plugin (zero hardcoded user paths, never uses rm).
set -euo pipefail

REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
TRASH_DIR="$HOME/.Trash"
TS="$(date +%s)"

echo "==> 1. Building & signing Autopilot.app..."
"$REPO_DIR/scripts/build_app.sh"

APP_PATH="$REPO_DIR/dist/Autopilot.app"
MCP_SCRIPT="$REPO_DIR/scripts/autopilot_mcp.py"

echo "==> 2. Installing ~/.local/bin/autopilot-mcp..."
mkdir -p "$HOME/.local/bin"
cat > "$HOME/.local/bin/autopilot-mcp" <<EOF
#!/bin/sh
export AUTOPILOT_APP_PATH="$APP_PATH"
exec python3 "$MCP_SCRIPT" "\$@"
EOF
chmod +x "$HOME/.local/bin/autopilot-mcp"

echo "==> 3. Installing Antigravity plugin (autopilot-skydive)..."
PLUGIN_DEST="$HOME/.gemini/config/plugins/autopilot-skydive"
mkdir -p "$HOME/.gemini/config/plugins"
if [ -e "$PLUGIN_DEST" ]; then
  mv "$PLUGIN_DEST" "$TRASH_DIR/autopilot-skydive-prev-$TS"
fi
cp -R "$REPO_DIR/plugins/autopilot-skydive" "$PLUGIN_DEST"

# Not fatal: the app runs without these, but voice or the default local brain will not work until they are there.
warn() { echo "  WARNING: $1"; }
echo "==> 4. Checking voice and local brain prerequisites (see README)..."
command -v python3 >/dev/null 2>&1 || warn "python3 not found (needed by the autopilot-mcp bridge)."
if [ ! -x "$HOME/whisper.cpp/build/bin/whisper-server" ] && [ ! -x "$HOME/whisper.cpp/build/bin/whisper-cli" ]; then
  warn "whisper.cpp is not built in ~/whisper.cpp: voice commands will not work (typing still does)."
fi
if [ ! -f "$HOME/whisper.cpp/models/ggml-small.bin" ]; then
  warn "speech model ~/whisper.cpp/models/ggml-small.bin not found."
fi
if [ ! -x /opt/homebrew/bin/ollama ] && [ ! -x /usr/local/bin/ollama ]; then
  warn "Ollama not found: the default local brain will not answer (install it, or pick Claude / Antigravity / Custom in Settings > Models)."
elif [ -z "${OLLAMA_MODELS:-}" ] && [ -L "$HOME/.ollama/models" ] && [ ! -e "$HOME/.ollama/models" ]; then
  warn "~/.ollama/models points to a folder that is not there (external drive not connected?): the local brain has no models."
else
  MODELS="${OLLAMA_MODELS:-$HOME/.ollama/models}/manifests/registry.ollama.ai/library"
  [ -f "$MODELS/llama3.1/8b-instruct-q8_0" ] || warn "default command model missing: ollama pull llama3.1:8b-instruct-q8_0"
  [ -f "$MODELS/qwen2.5vl/3b" ] || [ -f "$MODELS/qwen2.5vl/7b" ] || warn "screen model missing: ollama pull qwen2.5vl:3b"
fi

echo ""
echo "Installed!"
echo "  App:    $APP_PATH"
echo "  Bridge: $HOME/.local/bin/autopilot-mcp"
echo "  Plugin: $PLUGIN_DEST"
echo ""
echo "Next:"
echo "  1. Open $APP_PATH and grant Accessibility + Screen Recording in System Settings."
echo "  2. In the menu bar icon -> Mode, choose Dry-run (default), Step-by-step, or SkyDive Flow."
echo "  3. In Antigravity, ask to point an arrow or perform a desktop task."
