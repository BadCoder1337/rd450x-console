#!/bin/sh
# slim_novnc.sh — reduce the noVNC frontend to only what the console serves,
# and minify its JavaScript. noVNC itself ships terser-built bundles, so terser
# is the safe, upstream-sanctioned minifier.
#
# Usage: scripts/slim_novnc.sh <output-docroot>
set -eu

SRC=internal/webui/novnc
DST="${1:?usage: slim_novnc.sh <output-docroot>}"

rm -rf "$DST"
mkdir -p "$DST"

# Copy only the runtime tree (app + core + vendor + entry page + settings).
cp -r "$SRC/app" "$SRC/core" "$SRC/vendor" "$DST/"
cp "$SRC/vnc.html" "$SRC/defaults.json" "$SRC/mandatory.json" "$DST/"

# Remove dev-only and unused assets.
rm -rf "$DST/app/images/icons"   # favicon (310K .ico) + iOS home-screen icons

# Strip the now-missing favicon / iOS-icon references from vnc.html. The bell
# sound (app/sounds) is kept: ui.js calls .play() on the #noVNC_bell element.
sed -i.bak -e '/rel="icon"/d' \
           -e '/apple-touch-icon/d' \
           "$DST/vnc.html"
rm -f "$DST/vnc.html.bak"

# Move the noVNC locale JSONs out of the main package; they are served by
# per-language rd450x-bridge-i18n-<lang> packages (English needs no file).
if [ -d "$DST/app/locale" ]; then
  mkdir -p "$DST-locale"
  mv "$DST/app/locale/"*.json "$DST-locale/"
  rm -rf "$DST/app/locale"
fi

# Minify JavaScript (ES modules) with terser. If terser is unavailable, the
# files are kept verbatim — still smaller after the removals above.
if command -v npx >/dev/null 2>&1; then
  find "$DST/core" "$DST/app" "$DST/vendor" -name '*.js' | while IFS= read -r f; do
    npx --yes terser "$f" --module --compress --mangle -o "$f.min" \
      && mv "$f.min" "$f"
  done
fi

echo "slimmed noVNC: $(du -sh "$DST" | cut -f1)"
