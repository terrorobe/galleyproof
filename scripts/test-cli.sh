#!/bin/bash
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
CLI="$ROOT/scripts/galley"
TEMP=$(mktemp -d "${TMPDIR:-/tmp}/galley-cli.XXXXXX")
trap 'rm -rf "$TEMP"' EXIT INT TERM

fail() {
    echo "CLI test failed: $*" >&2
    exit 1
}

output=$("$CLI" --help)
[[ "$output" == Usage:* ]] || fail "help output"

set +e
output=$(GALLEY_APP="$TEMP/missing.app" "$CLI" --version 2>&1)
status=$?
set -e
[[ $status -eq 1 ]] || fail "missing-app version status was $status"
[[ "$output" == "Galley Proof is not installed at $TEMP/missing.app" ]] || fail "missing-app version output"

mkdir -p "$TEMP/Test.app/Contents/MacOS"
cp "$ROOT/Resources/Info.plist" "$TEMP/Test.app/Contents/Info.plist"
cat >"$TEMP/Test.app/Contents/MacOS/GalleyProof" <<'EOF'
#!/bin/bash
printf '%s\n' "$@"
EOF
chmod +x "$TEMP/Test.app/Contents/MacOS/GalleyProof"
output=$(GALLEY_APP="$TEMP/Test.app" "$CLI" --version)
[[ "$output" == "galley 0.1.0" ]] || fail "installed version output"

set +e
output=$(GALLEY_APP="$TEMP/Test.app" "$CLI" 2>&1)
status=$?
set -e
[[ $status -eq 2 ]] || fail "no-argument status was $status"
[[ "$output" == Usage:* ]] || fail "no-argument usage output"

output=$(GALLEY_APP="$TEMP/Test.app" "$CLI" --list)
[[ "$output" == "--control-list" ]] || fail "list delegation"
output=$(GALLEY_APP="$TEMP/Test.app" "$CLI" --list --json)
[[ "$output" == $'--control-list\n--json' ]] || fail "JSON list delegation"
output=$(GALLEY_APP="$TEMP/Test.app" "$CLI" --close relative.md)
[[ "$output" == $'--control-close\n'"$PWD/relative.md" ]] || fail "close delegation"
output=$(GALLEY_APP="$TEMP/Test.app" "$CLI" --close-all --json)
[[ "$output" == $'--control-close-all\n--json' ]] || fail "JSON close-all delegation"

set +e
GALLEY_APP="$TEMP/Test.app" "$CLI" --list unexpected >/dev/null 2>&1
status=$?
set -e
[[ $status -eq 2 ]] || fail "invalid list arguments status was $status"

echo "CLI tests passed"
