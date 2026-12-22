#!/bin/bash
# Checks the source and builds a package for a test on a real server, without GitHub and without
# touching dist/. Prints the commands for the server.
#   test-build.sh           check and build
#   test-build.sh --serve   the same, then offer the package on the LAN until Ctrl-C
set -euo pipefail

cd "$(dirname "$0")/.."

SERVE=0
case "${1:-}" in
  "") ;;
  --serve) SERVE=1 ;;
  *) echo "usage: test-build.sh [--serve]" >&2; exit 1 ;;
esac

TEST_DIR="${TEST_DIR:-$HOME/scratch/megacmd-test}"
PORT="${PORT:-8000}"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

echo "== Shell scripts"
for f in scripts/*.sh source/etc/rc.d/rc.megacmd source/usr/local/emhttp/plugins/megacmd/megacmd-wrapper.sh \
         source/usr/local/emhttp/plugins/megacmd/event/*; do
  bash -n "$f"
done
echo "ok"

echo "== megacmd.plg"
# Also reads the version, which must stay the installed one: the package is then replaced in place.
VERSION="$(python3 -c 'import sys, xml.etree.ElementTree as e; print(e.parse(sys.argv[1]).getroot().get("version"))' megacmd.plg)"
echo "ok, version $VERSION"

echo "== PHP"
# A .page file has a header that is not PHP, up to the first line with only "---".
# So for a .page, add the header lines to the line number in an error.
while IFS= read -r f; do
  out="$TMP/$(basename "$f").php"
  case "$f" in
    *.page) grep -qx -- '---' "$f" || { echo "$f has no --- line" >&2; exit 1; }
            sed '1,/^---$/d' "$f" > "$out" ;;
    *)      cp "$f" "$out" ;;
  esac
done < <(find source -name '*.php' -o -name '*.page')
chmod -R a+rX "$TMP"
# shellcheck disable=SC2016  # the inner shell expands $f
LINT='for f in "$1"/*.php; do out="$(php -l "$f" 2>&1)" || { echo "$out"; exit 1; }; done'
if command -v php >/dev/null; then
  sh -c "$LINT" lint "$TMP"
else
  docker run --rm -v "$TMP:/lint:ro" php:8.4-cli-alpine sh -c "$LINT" lint /lint
fi
echo "ok"

echo "== Build"
mkdir -p "$TEST_DIR"
rm -f "$TEST_DIR"/megacmd-plugin-*.txz
OUT_DIR="$TEST_DIR" scripts/build.sh "$VERSION"
PKG="megacmd-plugin-${VERSION}-x86_64-1.txz"
MD5="$(md5sum "$TEST_DIR/$PKG" | cut -d' ' -f1)"
if tar -tvJf "$TEST_DIR/$PKG" | awk '{print $1}' | grep -qE '^.{5}w|^.{8}w'; then
  echo "The package has files that a group or everyone can write" >&2; exit 1
fi

ADDR="$(ip -4 route get 1.1.1.1 | grep -oP 'src \K\S+')"
cat <<TEXT

== On the server
This uses the real MEGA login and syncs: test sync and delete changes on a throwaway folder only.
Version $VERSION must be the installed one.

  cd /tmp && curl -fO http://$ADDR:$PORT/$PKG &&
  echo "$MD5  $PKG" | md5sum -c - &&
  upgradepkg --reinstall /tmp/$PKG &&
  /etc/rc.d/rc.megacmd restart

To undo (a reboot also does this):

  upgradepkg --reinstall /boot/config/plugins/megacmd/$PKG && /etc/rc.d/rc.megacmd restart

TEXT
if ! git diff --quiet origin/main -- megacmd.plg; then
  echo "NOTE: megacmd.plg differs from origin/main. This test does not run it."
fi

if [ "$SERVE" = 1 ]; then
  echo "Serving $TEST_DIR on http://$ADDR:$PORT (Ctrl-C stops it)"
  python3 -m http.server "$PORT" --bind "$ADDR" --directory "$TEST_DIR"
else
  echo "To offer it on the LAN: scripts/test-build.sh --serve"
fi
