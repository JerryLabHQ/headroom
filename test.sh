#!/bin/zsh
# Runs the tests. Everything they delete is made by the tests, in a temporary folder.
set -euo pipefail
cd "$(dirname "$0")"
swift build --product HeadroomTests
"$(swift build --show-bin-path 2>/dev/null)/HeadroomTests" "$@"
