#!/bin/bash
# Sets OMNIS up on this Mac.
#
#   ./setup.sh           asks which add-ons you want
#   ./setup.sh --core    the core only, no questions
#   ./setup.sh --all     every add-on, no questions
#
# It checks what OMNIS needs, builds the app, asks which optional parts you want, and sets those up.
# It installs nothing without saying so first, and it can be run again at any time to change your choices.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
mode="${1:-ask}"
support="$HOME/Library/Application Support/OMNIS"
app="$here/macos/build/OMNIS.app"

say() { printf '\n\033[1m%s\033[0m\n' "$1"; }
note() { printf '  %s\n' "$1"; }
stop() { printf '\n\033[31m%s\033[0m\n' "$1" >&2; exit 1; }
yes_no() {  # yes_no "question" default(y/n)
    local answer
    read -r -p "  $1 [$( [ "$2" = y ] && echo Y/n || echo y/N )] " answer </dev/tty || answer=""
    answer="${answer:-$2}"
    [[ "$answer" =~ ^[Yy] ]]
}

say "1. Checking this Mac"
[ "$(uname -m)" = "arm64" ] || stop "OMNIS needs a Mac with Apple silicon."
major="$(sw_vers -productVersion | cut -d. -f1)"
[ "$major" -ge 26 ] || stop "OMNIS needs macOS 26 or newer. This Mac has $(sw_vers -productVersion)."
xcodebuild -version >/dev/null 2>&1 || stop "OMNIS needs Xcode 26. Install it from the App Store, open it once, then run this again."
command -v python3 >/dev/null || stop "OMNIS needs Python 3.11 or newer. Install it (for example: brew install python), then run this again."
python3 -c 'import sys; sys.exit(0 if sys.version_info >= (3, 11) else 1)' || stop "Python is older than 3.11. Install a newer one, then run this again."
note "Apple silicon, macOS $(sw_vers -productVersion), Xcode and Python: all there."
if command -v claude >/dev/null || [ -x "$HOME/.local/bin/claude" ]; then
    note "Claude Code: found. Make sure you have signed in to it with your Claude plan."
else
    note "Claude Code: NOT found. OMNIS answers through Claude Code on your own Claude plan."
    note "Install it from https://claude.com/claude-code and sign in. Until then only the model on this Mac can answer."
fi

say "2. A signature, so macOS remembers the permissions you give OMNIS"
if security find-identity -v -p codesigning 2>/dev/null | grep -q "OMNIS Local Signing"; then
    note "Already made."
elif [ "$mode" != ask ] || yes_no "Make a signing identity that only works on this Mac? (recommended)" y; then
    "$here/macos/scripts/make-signing-identity.sh"
else
    note "Skipped. macOS will ask for permissions again after every rebuild."
fi

say "3. Building OMNIS"
"$here/macos/scripts/bundle.sh" | tail -2
binary="$app/Contents/MacOS/OMNIS"
[ -x "$binary" ] || stop "The build did not produce the app."

say "4. Which add-ons do you want?"
note "The core is always there: chat, opening apps and projects, calendar, reminders, the to-do list and memory."
chosen=()
while IFS=$'\t' read -r id name about; do
    [ -n "$id" ] || continue
    case "$mode" in
        --all) chosen+=("$id") ;;
        --core) ;;
        *) printf '\n  \033[1m%s\033[0m: %s\n' "$name" "$about"
           if yes_no "Add $name?" n; then chosen+=("$id"); fi ;;
    esac
done < <("$binary" --list-add-ons)
mkdir -p "$support" && chmod 700 "$support"
python3 - "$support/features.json" "${chosen[@]:-}" <<'PY'
import json, sys
path, ids = sys.argv[1], [i for i in sys.argv[2:] if i]
json.dump({"enabled": sorted(ids)}, open(path, "w"), indent=2)
PY
note "Saved: ${chosen[*]:-the core only}."
has() { printf '%s\n' "${chosen[@]:-}" | grep -qx "$1"; }

if has voice; then
    say "5. Voice"
    if command -v uv >/dev/null; then
        if [ "$mode" != ask ] || yes_no "Download the speech models now (about 0.8 GB)?" y; then "$here/backend/scripts/setup-speech.sh"; fi
    else
        note "Voice needs the uv tool. Install it (brew install uv), then run: backend/scripts/setup-speech.sh"
    fi
fi

if has local; then
    say "6. The model on this Mac"
    if command -v ollama >/dev/null; then
        if ollama list 2>/dev/null | grep -q "gemma4:12b"; then note "The model is already here."
        elif [ "$mode" != ask ] || yes_no "Download the model now (7.7 GB)?" y; then ollama pull gemma4:12b; fi
        # Finds remembered things by meaning. Without it, memory matches words only.
        if ollama list 2>/dev/null | grep -q "qwen3-embedding:0.6b"; then note "The memory search model is already here."
        elif [ "$mode" != ask ] || yes_no "Download the memory search model now (0.6 GB)?" y; then ollama pull qwen3-embedding:0.6b; fi
    else
        note "Install Ollama from https://ollama.com, then run: ollama pull gemma4:12b && ollama pull qwen3-embedding:0.6b"
    fi
fi

say "7. Checkup"
"$binary" --checkup || true

say "Done"
note "Open OMNIS:   open \"$app\""
note "Control-Space opens the chat. macOS will ask for each permission the first time it is needed."
note "Anything marked MISSING above has its fix on the line below it. docs/SETUP.md has the steps for the shortcuts."
note "Run ./setup.sh again at any time to change your add-ons."
