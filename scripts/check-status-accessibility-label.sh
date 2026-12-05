#!/bin/sh
# The status item's label is set with setAccessibilityLabel(_:).
# Assigning accessibilityLabel does not update it (commit 5eb6a90).
# SwiftUI's accessibilityLabel(_:) modifier is a call, not an assignment, and is allowed.
set -eu

root=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
if [ "${1:-}" != "" ]; then
  root=$1
fi

fail=0
hits=$(grep -R -n -E 'accessibilityLabel[[:space:]]*=([^=]|$)' \
  --include='*.swift' \
  "$root/WindowMinder" || true)

if [ -z "$hits" ]; then
  exit 0
fi

printf '%s\n' "$hits" | while IFS= read -r hit; do
  content=${hit#*:*:}
  trimmed=$(printf '%s' "$content" | sed 's/^[[:space:]]*//')
  case "$trimmed" in
    '//'*) continue ;;
  esac
  printf 'check-status-accessibility-label: %s\n' "$hit" >&2
  printf 'check-status-accessibility-label: Call setAccessibilityLabel(_:) on the status item. Assigning accessibilityLabel does not set the label (5eb6a90).\n' >&2
  echo fail >> /tmp/check-status-accessibility-label.$$
done

if [ -f "/tmp/check-status-accessibility-label.$$" ]; then
  rm -f "/tmp/check-status-accessibility-label.$$"
  exit 1
fi
exit 0
