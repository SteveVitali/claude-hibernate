#!/bin/bash
# Installer for claude-hibernate. Works two ways:
#   - from a clone:   ./install.sh
#   - via curl:       curl -fsSL https://raw.githubusercontent.com/SteveVitali/claude-hibernate/main/install.sh | bash
# Installs a single self-contained bash script; no other artifacts.
set -eu

REPO_RAW="${CLAUDE_HIBERNATE_RAW_URL:-https://raw.githubusercontent.com/SteveVitali/claude-hibernate/main}"
PREFIX="${CLAUDE_HIBERNATE_PREFIX:-$HOME/.local/bin}"
TARGET="$PREFIX/claude-hibernate"

if ! command -v python3 >/dev/null 2>&1; then
  echo "ERROR: python3 is required but was not found on PATH." >&2
  exit 1
fi

mkdir -p "$PREFIX"

script_dir=$(cd "$(dirname "$0")" 2>/dev/null && pwd) || script_dir=""
if [ -n "$script_dir" ] && [ -f "$script_dir/scripts/claude-hibernate.sh" ]; then
  cp "$script_dir/scripts/claude-hibernate.sh" "$TARGET"
else
  echo "Downloading claude-hibernate..."
  curl -fsSL "$REPO_RAW/scripts/claude-hibernate.sh" -o "$TARGET"
fi
chmod +x "$TARGET"

echo "Installed: $TARGET"

case ":$PATH:" in
  *":$PREFIX:"*) ;;
  *)
    echo ""
    echo "NOTE: $PREFIX is not on your PATH. Add this to your shell profile:"
    echo "  export PATH=\"$PREFIX:\$PATH\""
    ;;
esac

echo ""
echo "Next steps:"
echo "  claude-hibernate doctor          # verify your environment"
echo "  claude-hibernate hooks install   # optional: exact session tracking"
echo "  claude-hibernate hibernate --all # before your next shutdown"
