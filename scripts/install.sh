#!/bin/bash
# Builds NoteSticks and installs it, replacing the installed copy.
# The notes are not in the app: they stay in ~/Library/Application Support/NoteSticks.
#
#   scripts/install.sh [folder]     default folder: /Applications
set -euo pipefail
cd "$(dirname "$0")/.."

./scripts/build-app.sh
destination="${1:-/Applications}/NoteSticks.app"
installed="$destination/Contents/MacOS/NoteSticks"

# Ask the running copy to save and quit, and wait for it.
if [ -x "$installed" ]; then
    "$installed" quit || true
    for _ in $(seq 1 50); do
        pgrep -f "$installed" >/dev/null || break
        sleep 0.1
    done
fi

rm -rf "$destination"
ditto build/NoteSticks.app "$destination"

# The `notesticks` command, for the terminal and for AI agents. Only where a
# folder for your own commands already exists, and never over someone else's file.
command="$HOME/.local/bin/notesticks"
if [ -d "$HOME/.local/bin" ] && { [ ! -e "$command" ] || grep -q "NoteSticks command" "$command" 2>/dev/null; }; then
    printf '#!/bin/sh\n# NoteSticks command (written by scripts/install.sh)\nexec "%s" "$@"\n' "$installed" > "$command"
    chmod +x "$command"
    echo "Command: $command"
fi

open "$destination"
echo "Installed: $destination"
