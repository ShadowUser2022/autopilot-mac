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
