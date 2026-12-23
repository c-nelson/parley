#!/bin/bash
# Run every standalone Swift test script under tests/*/main.swift.
# Usage: scripts/run-tests.sh
#
# Each test is a Foundation-only main.swift, compiled with swiftc against
# the pure-logic source it exercises. The source is found by convention:
# tests/<name>/main.swift pairs with Sources/Parley/<PascalCase>.swift
# (tests/spoken-answer -> SpokenAnswer.swift, tests/cancel-phrase ->
# CancelPhrase.swift). A test with no matching source compiles on its own.
# A new tests/<name>/ directory is picked up automatically; no edit here.
#
# Exits non-zero if swiftc is missing, no tests are found, or any test
# fails (a non-zero exit from the test, or a line starting with FAIL).
set -u
cd "$(dirname "$0")/.." || exit 1

if ! command -v swiftc >/dev/null 2>&1; then
    echo "error: swiftc not found (these tests run on the Mac)" >&2
    exit 1
fi

shopt -s nullglob
mains=(tests/*/main.swift)
if [ "${#mains[@]}" -eq 0 ]; then
    echo "error: no tests/*/main.swift found" >&2
    exit 1
fi

pascal_case() {
    local name="$1" part out=""
    local IFS='-_'
    for part in $name; do
        out+="$(printf '%s' "$part" | awk '{print toupper(substr($0,1,1)) tolower(substr($0,2))}')"
    done
    printf '%s' "$out"
}

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

passed=0
failed=0
for main in "${mains[@]}"; do
    dir="${main%/*}"
    name="${dir#tests/}"
    src="Sources/Parley/$(pascal_case "$name").swift"
    bin="$work/$name"
    if [ -f "$src" ]; then
        build_ok=0; swiftc -o "$bin" "$src" "$main" >"$work/$name.build.log" 2>&1 || build_ok=1
    else
        build_ok=0; swiftc -o "$bin" "$main" >"$work/$name.build.log" 2>&1 || build_ok=1
    fi
    if [ "$build_ok" -ne 0 ]; then
        echo "FAIL $name (build)"
        cat "$work/$name.build.log"
        failed=$((failed + 1))
        continue
    fi
    output="$("$bin" 2>&1)"
    status=$?
    if [ $status -ne 0 ] || printf '%s\n' "$output" | grep -q '^FAIL'; then
        echo "FAIL $name (exit $status)"
        printf '%s\n' "$output"
        failed=$((failed + 1))
    else
        echo "PASS $name"
        printf '%s\n' "$output" | sed 's/^/  /'
        passed=$((passed + 1))
    fi
done

echo "$passed passed, $failed failed (of $((passed + failed)))"
[ "$failed" -eq 0 ]