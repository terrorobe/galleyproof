#!/bin/bash
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
PI_PACKAGE="$(npm root -g)/@earendil-works/pi-coding-agent"
TSC="$ROOT/Web/node_modules/.bin/tsc"

if [[ ! -f "$PI_PACKAGE/dist/index.d.ts" ]]; then
    echo "Could not locate the installed Pi type declarations at $PI_PACKAGE" >&2
    exit 1
fi
if [[ ! -x "$TSC" ]]; then
    echo "TypeScript is unavailable; run make web first" >&2
    exit 1
fi

CONFIG=$(mktemp "${TMPDIR:-/tmp}/galley-extension-tsconfig.XXXXXX")
trap 'rm -f "$CONFIG"' EXIT INT TERM

python3 - "$CONFIG" "$ROOT" "$PI_PACKAGE" <<'PY'
import json
import sys
from pathlib import Path

config, root, package = sys.argv[1:]
Path(config).write_text(json.dumps({
    "compilerOptions": {
        "strict": True,
        "noEmit": True,
        "skipLibCheck": True,
        "allowImportingTsExtensions": True,
        "target": "ES2022",
        "module": "NodeNext",
        "moduleResolution": "NodeNext",
        "typeRoots": [f"{root}/Web/node_modules/@types"],
        "paths": {
            "@earendil-works/pi-coding-agent": [f"{package}/dist/index.d.ts"],
            "typebox": [f"{package}/node_modules/typebox/build/index.d.mts"],
        },
    },
    "include": [f"{root}/PiExtension/**/*.ts"],
}) + "\n")
PY

"$TSC" -p "$CONFIG"
