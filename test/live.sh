#!/bin/sh
# Runs the live cases against the server and CLI named by
# SKEG_SERVER_MANIFEST and SKEG_CLI_MANIFEST. Fails unless every case ran
# and passed and the server stopped cleanly.
set -eu
cd "$(dirname "$0")/.."
exec mix test --only live test/live_test.exs "$@"
