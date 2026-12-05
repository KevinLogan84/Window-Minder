#!/bin/sh
# Fail if tests or app sources contain a display identity taken from a real Mac.
#
# Commit 7d5f850 stored this Mac's display UUIDs, EDID serials, and the
# LU28R55 / Sony TV names in the tests. c462340 removed them from the matrix
# tests only. Use a made-up name, UUID, serial, and EDID id instead.
set -eu

root=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
if [ "${1:-}" != "" ]; then
  root=$1
fi

# Literals as they appear in 7d5f850. Kept here, under scripts/, which this
# scan does not read.
fail=0
while IFS= read -r token; do
  [ -n "$token" ] || continue
  hits=$(grep -R -n -I -F \
    --exclude-dir=.git \
    --exclude-dir=scripts \
    --exclude-dir=Stubs \
    --exclude-dir=.github \
    -e "$token" \
    "$root" || true)
  if [ -n "$hits" ]; then
    printf '%s\n' "$hits" | while IFS= read -r hit; do
      printf 'check-display-identities: %s\n' "$hit" >&2
    done
    printf 'check-display-identities: "%s" is a display identity taken from a real Mac.\n' "$token" >&2
    printf 'check-display-identities: Use a made-up name, UUID, serial, and EDID id. Commit 7d5f850 committed the real ones; do not put them back.\n' >&2
    fail=1
  fi
done <<'EOF'
37D8832A-2D66-02CA-B9F7-8F30A301B230
14C9908E-8F1F-477D-A24F-7DBBDCF8DF05
23ADC171-ED71-44B9-92E5-2E3DDA02101E
4_251_086_178
809_056_085
16_843_009
LU28R55
SONY TV
vendorID: 19501
productID: 4120
vendorID: 19929
productID: 50179
productID: 41057
EOF

exit "$fail"
