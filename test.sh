#!/bin/zsh
# Runs the tests. Everything they delete is made by the tests, in a temporary folder.
# Give part of a test's name to run only matching tests.
set -euo pipefail
cd "$(dirname "$0")"
swift build --product HeadroomTests
tests="$(swift build --show-bin-path 2>/dev/null)/HeadroomTests"
if (( $# )); then exec "$tests" "$@"; fi

# The groups don't depend on each other, so they run at the same time.
out="$(mktemp -d)"; trap 'rm -rf "$out"' EXIT
groups=("${(@f)$("$tests" --groups)}")
pids=()
for group in $groups; do
  "$tests" --group "$group" > "$out/$group" 2>&1 &
  pids+=("$!")
done
result=0
for i in {1..$#groups}; do wait "$pids[$i]" || { result=1; echo "Group $groups[$i] failed" >> "$out/failed"; }; done
for group in $groups; do cat "$out/$group"; done
awk '/ passed, .* checks$/ { p += $1; f += $3; c += $5 } END { printf "\nAll groups: %d passed, %d failed, %d checks\n", p, f, c }' "$out"/*
[[ -f "$out/failed" ]] && cat "$out/failed"
exit $result
