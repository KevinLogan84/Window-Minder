#!/bin/sh
# kAX attribute constants are String in newer SDKs. An Unmanaged<CFString> /
# CFString overload pair does not match them. Cast with `as CFString` at the
# call site (commit 5eb6a90).
set -eu

root=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
if [ "${1:-}" != "" ]; then
  root=$1
fi

fail=0
files=$(find "$root/WindowMinder" -name '*.swift' | sort)
[ -n "$files" ] || exit 0
while IFS= read -r file; do
  line_no=0
  while IFS= read -r line || [ -n "$line" ]; do
    line_no=$((line_no + 1))
    trimmed=$(printf '%s' "$line" | sed 's/^[[:space:]]*//')
    case "$trimmed" in
      '//'*) continue ;;
      '/*'*) continue ;;
    esac
    if printf '%s\n' "$line" | grep -E -q 'kAX[A-Za-z]*Attribute'; then
      if ! printf '%s\n' "$line" | grep -F -q 'as CFString'; then
        printf 'check-ax-cfstring: %s:%s: kAX attribute constant is not cast with `as CFString`.\n' "$file" "$line_no" >&2
        printf 'check-ax-cfstring: Cast it at the call site (`kAXWindowsAttribute as CFString`). An Unmanaged/CFString overload does not match when the constant is a String (5eb6a90).\n' >&2
        fail=1
      fi
    fi
  done < "$file"
done <<LIST
$files
LIST

exit "$fail"
