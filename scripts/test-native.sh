#!/bin/bash
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
# Keep the default identity expected by wire fixtures, but never use real viewer state.
# Foundation needs CFFIXED_USER_HOME as well as HOME; a named profile is not equivalent.
TEST_HOME=$(mktemp -d /tmp/galley-tests.XXXXXX)
trap 'rm -rf "$TEST_HOME"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

cd "$ROOT"
HOME="$TEST_HOME" CFFIXED_USER_HOME="$TEST_HOME" GALLEY_PROFILE="" swift test "$@"
