#!/usr/bin/env bash
# Build the universal-automation AOT binary (with native driver assets) and
# link it into ~/.local/bin. Idempotent — safe to re-run: every run builds
# into a NEW directory and repoints the link, so a `serve` process that
# still has the previous bundle mapped is never overwritten underneath.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PKG_DIR="$(cd "$SCRIPT_DIR/../pkgs/universal_automation_toolkit" && pwd)"

if command -v dart >/dev/null 2>&1; then
  DART_BIN="$(command -v dart)"
else
  DART_BIN="${DART_BIN:-}"
fi

if [[ -z "$DART_BIN" || ! -x "$DART_BIN" ]]; then
  echo "Dart SDK not found; install Dart (https://dart.dev/get-dart) or set DART_BIN." >&2
  exit 1
fi

TARGET_DIR="${UNIVERSAL_AUTOMATION_BIN_DIR:-$HOME/.local/bin}"
LINK="$TARGET_DIR/universal-automation"
PREVIOUS="$(readlink "$LINK" 2>/dev/null || true)"

cd "$PKG_DIR"
"$DART_BIN" pub get

# A fresh file each install is not only about mapped binaries. On macOS
# 27.2 a screen-capture refusal was measured as bound to the executable's
# FILE identity: the privacy daemon answered Allowed, a hard link to the
# refused file still failed, and a byte-identical copy at a new inode
# captured. Rebuilding into the same path kept the refused identity.
OUT_DIR="$PKG_DIR/build/cli-$(date -u +%Y%m%dT%H%M%SZ)"
"$DART_BIN" build cli -o "$OUT_DIR"

BIN="$(ls "$OUT_DIR"/bundle/bin/universal_automation "$OUT_DIR"/*/bundle/bin/universal_automation 2>/dev/null | head -1 || true)"
if [ -z "$BIN" ]; then
  echo "build did not produce a binary; fix dart build cli in $PKG_DIR" >&2
  exit 1
fi

mkdir -p "$TARGET_DIR"
ln -sfn "$BIN" "$LINK"
echo "universal-automation -> $LINK"

# Prove the new file can capture. A refusal here is the install's own
# failure to surface — the binary runs, and every screenshot it takes
# returns no image.
PROBE="$(mktemp -t universal-automation-install).png"
CHECK="$("$BIN" screenshot --os --out "$PROBE" --max-px 256 2>&1 | tail -n 1 || true)"
rm -f "$PROBE"
case "$CHECK" in
  *'"ok":true'*) echo "capture self-check: ok" ;;
  *captureRefused*)
    echo "WARNING: capture self-check REFUSED for this new file: $CHECK" >&2
    echo "re-run the install (a new file identity); do not trust screenshots from it" >&2
    ;;
  *)
    echo "capture self-check not proven: ${CHECK:-no output}" >&2
    echo "(a display capture needs the Screen Recording grant for the app that launches this binary)" >&2
    ;;
esac

if [ -n "$PREVIOUS" ] && [ "$(dirname "$PREVIOUS")" != "$(dirname "$BIN")" ]; then
  echo "previous bundle kept for servers still running from it: $PREVIOUS"
  echo "remove its directory once no process uses it (lsof | grep libxs_ax_driver)"
fi
echo "ensure $TARGET_DIR is on PATH for MCP clients that resolve bare commands"
