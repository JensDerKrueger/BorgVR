#!/bin/sh
set -eu
cd "$(dirname "$0")/../.."
exec node Tests/Runner/run-test-suite.cjs --apple
