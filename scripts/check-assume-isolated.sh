#!/bin/sh
# Fail when MainActor.assumeIsolated uses self without its own capture list.
# The Swift CI image has no Python, so this is awk. See check-assume-isolated.awk.
set -eu

root=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
if [ "${1:-}" != "" ]; then
  root=$1
fi

awk_script=$(CDPATH= cd -- "$(dirname "$0")" && pwd)/check-assume-isolated.awk
fail=0
dirs="$root/WindowMinder $root/Sources"
for dir in $dirs; do
  [ -d "$dir" ] || continue
  files=$(find "$dir" -name '*.swift' | sort)
  for file in $files; do
    if ! awk -f "$awk_script" -v path="$file" "$file"; then
      fail=1
    fi
  done
done
exit "$fail"
