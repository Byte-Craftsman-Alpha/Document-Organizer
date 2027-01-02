#!/usr/bin/env bash
set -euo pipefail

# Packages Vaulty Desktop AppImage into a standalone single-file `.sh` installer/launcher
# so users on Linux can run either `.AppImage` OR `.sh` without installing anything.
APPIMAGE="${1:-}"
OUT_SH="${2:-}"

if [ -z "$APPIMAGE" ] || [ -z "$OUT_SH" ] || [ ! -f "$APPIMAGE" ]; then
  echo "Usage: $0 <path-to.AppImage> <output-standalone.sh>" >&2
  exit 1
fi

cat << 'HEADER' > "$OUT_SH"
#!/usr/bin/env bash
set -euo pipefail
TARGET_DIR="${XDG_DATA_HOME:-$HOME/.local/share}/vaulty-desktop"
mkdir -p "$TARGET_DIR"
APP="$TARGET_DIR/Vaulty-Desktop-linux-x64.AppImage"
ARCHIVE_LINE=$(awk '/^__VAULTY_APPIMAGE_BELOW__$/ {print NR + 1; exit 0;}' "$0")
tail -n +"$ARCHIVE_LINE" "$0" > "$APP.tmp"
mv "$APP.tmp" "$APP"
chmod +x "$APP"
exec "$APP" "$@"
__VAULTY_APPIMAGE_BELOW__
HEADER

cat "$APPIMAGE" >> "$OUT_SH"
chmod +x "$OUT_SH"
echo "Created standalone Linux launcher: $OUT_SH ($(du -h "$OUT_SH" | cut -f1))"
