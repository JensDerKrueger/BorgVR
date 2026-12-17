#!/bin/sh
set -eu
exec node "$(dirname "$0")/Runner/run-test-suite.cjs" "$@"
