#!/bin/bash
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
APP="$HOME/Applications/Galley Proof.app"
CLI="$HOME/.local/bin/galley"
EXTENSIONS="${PI_CODING_AGENT_DIR:-$HOME/.pi/agent}/extensions"
EXTENSION="$EXTENSIONS/galley"

if [[ ! -x "$APP/Contents/MacOS/GalleyProof" ]]; then
    echo "Galley Proof.app has not been built; run make app first" >&2
    exit 1
fi

# A differently named copy would register the same review tool and file guards twice.
if [[ -f "$EXTENSIONS/galley.ts" ]]; then
    echo "Move the single-file viewer extension out of $EXTENSIONS before installing." >&2
    exit 1
fi
if [[ -L "$CLI" || ( -e "$CLI" && ! -f "$CLI" ) ]] ||
    { [[ -f "$CLI" ]] && ! grep -Fq 'Contents/MacOS/GalleyProof' "$CLI"; }; then
    echo "Refusing to replace an unrelated command at $CLI" >&2
    exit 1
fi
if [[ -L "$EXTENSION" || ( -e "$EXTENSION" && ! -f "$EXTENSION/package.json" ) ]] ||
    { [[ -f "$EXTENSION/package.json" ]] && ! grep -Fq '"galley-pi-extension"' "$EXTENSION/package.json"; }; then
    echo "Refusing to replace an unrelated extension at $EXTENSION" >&2
    exit 1
fi
mkdir -p "$HOME/.local/bin" "$EXTENSION"
install -m 0755 "$ROOT/scripts/galley" "$CLI"
for source in "$ROOT"/PiExtension/*.ts; do
    [[ "$source" == *.test.ts ]] && continue
    install -m 0644 "$source" "$EXTENSION/$(basename "$source")"
done
install -m 0644 "$ROOT/PiExtension/package.json" "$EXTENSION/package.json"

# Register the rebuilt bundle now instead of waiting for the next login scan.
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister \
    -f "$APP" >/dev/null

echo "Installed $APP"
echo "Installed $CLI"
echo "Installed $EXTENSION"
