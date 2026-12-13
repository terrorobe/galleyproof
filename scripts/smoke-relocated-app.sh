#!/bin/bash
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
APP=${1:-"$HOME/Applications/Galley Proof.app"}
if [[ ! -x "$APP/Contents/MacOS/GalleyProof" ]]; then
    echo "Packaged application does not exist: $APP" >&2
    exit 1
fi

BIN_DIR=$(cd "$ROOT" && swift build -c release --show-bin-path)
BUILD_BUNDLE=$(find "$BIN_DIR" -maxdepth 1 -type d -name 'GalleyProof_*.bundle' -print -quit)
if [[ -z "$BUILD_BUNDLE" ]]; then
    echo "Could not locate checkout resource bundle" >&2
    exit 1
fi

TEMP=$(mktemp -d "${TMPDIR:-/tmp}/galley-relocation.XXXXXX")
HIDDEN_BUNDLE="$BUILD_BUNDLE.relocation-test"
cleanup() {
    if [[ -d "$HIDDEN_BUNDLE" ]]; then
        mv "$HIDDEN_BUNDLE" "$BUILD_BUNDLE"
    fi
    rm -rf "$TEMP"
}
trap cleanup EXIT INT TERM

relocated="$TEMP/Relocated Galley Proof.app"
verifier="$relocated/Contents/MacOS/GalleyProof"
cp -RH "$APP" "$relocated"
mv "$BUILD_BUNDLE" "$HIDDEN_BUNDLE"
output=$("$verifier" --verify-resources)
if [[ "$output" != "Galley Proof resources OK" ]]; then
    echo "Unexpected resource verification output: $output" >&2
    exit 1
fi
# A complete Markdown shell must not mask a missing review resource in the copy.
review_asset=$(find -P "$relocated" -type f -path '*/Resources/Web/review.js' -print -quit)
if [[ -z "$review_asset" ]]; then
    echo "No local review.js to remove from the relocation fixture" >&2
    exit 1
fi
rm "$review_asset"
if error=$("$verifier" --verify-resources 2>&1); then
    echo "Resource verification accepted a missing review.js" >&2
    exit 1
fi
if [[ "$error" != "Missing bundled web asset: review.js" ]]; then
    echo "Unexpected resource verification error: $error" >&2
    exit 1
fi
printf '%s\n' "$output"
