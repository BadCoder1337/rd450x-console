#!/bin/sh
# restore_i18n_pkgs.sh — rebuild rd450x-bridge so locale JSONs live in the
# per-language rd450x-bridge-i18n-<lang> packages (luci-i18n style), and the
# main rd450x-bridge package carries no app/locale files. Run ON the router.
set -eu

APK=/tmp/rd450x-router.3ODT3B/apk.static
ARCH=aarch64_cortex-a53
VER=0.1.0-r1

/etc/init.d/rd450x stop 2>/dev/null || true

# 1. Snapshot the locale JSONs out of the live docroot (source of truth for the
#    i18n packages; the main package must not own them).
rm -rf /tmp/i18n
mkdir -p /tmp/i18n
cp /usr/share/rd450x/www/app/locale/*.json /tmp/i18n/
echo "locale files: $(ls /tmp/i18n | wc -l)"

# 2. Rebuild the MAIN package WITHOUT app/locale.
rm -rf /tmp/rstage/usr/share/rd450x/www/app/locale
( cd /tmp/rstage && find . -type f | sed 's@^\./@/@' | sort ) > /tmp/rb.list
mkdir -p /tmp/rstage/lib/apk/packages
cp /tmp/rb.list /tmp/rstage/lib/apk/packages/rd450x-bridge.list
"$APK" mkpkg \
  --info name:rd450x-bridge --info version:$VER --info arch:$ARCH \
  --info license:MIT --info origin:rd450x-bridge \
  --info "description:Lenovo RD450X remote console bridge (Lua)" \
  --files /tmp/rstage --output "/tmp/rd450x-bridge-$VER.apk"

# 3. Build one i18n package per locale. Package name lowercases the code and
#    maps '_' → '-' (pt_BR → pt-br); the installed file keeps its original code
#    (pt_BR.json) exactly as noVNC's localization.js requests it. Use literal
#    ranges (A-Z_ → a-z-) — BusyBox tr does not implement [:upper:]/[:lower:].
rm -f /tmp/rd450x-bridge-i18n-*.apk
for f in /tmp/i18n/*.json; do
  lang=$(basename "$f" .json)
  pkg=$(printf '%s' "$lang" | tr 'A-Z_' 'a-z-')
  rm -rf /tmp/istage
  mkdir -p /tmp/istage/usr/share/rd450x/www/app/locale \
           /tmp/istage/usr/lib/lua/luci/i18n \
           /tmp/istage/lib/apk/packages
  cp "$f" "/tmp/istage/usr/share/rd450x/www/app/locale/$lang.json"
  # The LuCI catalog uses the lowercase-dash alias (pt-br / zh-cn / zh-tw),
  # which matches the package-name suffix.
  cp "/tmp/luci-lmo/rd450x.$pkg.lmo" "/tmp/istage/usr/lib/lua/luci/i18n/"
  {
    printf '/usr/share/rd450x/www/app/locale/%s.json\n' "$lang"
    printf '/usr/lib/lua/luci/i18n/rd450x.%s.lmo\n' "$pkg"
  } > "/tmp/istage/lib/apk/packages/rd450x-bridge-i18n-$pkg.list"
  "$APK" mkpkg \
    --info name:"rd450x-bridge-i18n-$pkg" --info version:$VER --info arch:$ARCH \
    --info license:MIT --info origin:"rd450x-bridge-i18n-$pkg" \
    --info depends:rd450x-bridge \
    --info "description:RD450X console bridge ($lang translation)" \
    --files /tmp/istage --output "/tmp/rd450x-bridge-i18n-$pkg-$VER.apk"
done
echo "built i18n packages: $(ls /tmp/rd450x-bridge-i18n-*.apk | wc -l)"

# 4. Purge EVERY installed rd450x-bridge* package (main + all i18n variants,
#    including any mis-named leftovers), then install the rebuilt set in one
#    transaction so i18n depends:rd450x-bridge resolves against the main pkg.
OLD=$(apk info 2>/dev/null | grep -E '^rd450x-bridge' | tr '\n' ' ')
# shellcheck disable=SC2086
[ -n "$OLD" ] && apk del $OLD 2>/dev/null || true

# shellcheck disable=SC2086
apk add --allow-untrusted /tmp/rd450x-bridge-$VER.apk /tmp/rd450x-bridge-i18n-*-$VER.apk

/etc/init.d/rd450x start 2>&1 || true
sleep 5

echo "=== verify ==="
echo "installed i18n packages: $(apk info 2>/dev/null | grep -cE '^rd450x-bridge-i18n-') (want 18)"
echo "locale files in MAIN pkg (want 0): $(apk info -L rd450x-bridge 2>/dev/null | grep -c app/locale/)"
echo "mis-named leftovers (want none): $(apk info 2>/dev/null | grep -E '^rd450x-bridge-i18n-(hl|rl|wl|wt-|zh-CN|zh-TW)')"
curl -sk -m5 -o /dev/null -w "ru.json -> %{http_code}\n" "https://127.0.0.1:6080/app/locale/ru.json"
