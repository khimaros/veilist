#!/usr/bin/env bash
# renders every platform icon from the canonical docs/media/icon.svg master:
#   - web: favicon.svg + favicon.png + pwa Icon-*.png + maskable (#09090b bg)
#   - linux: hicolor icon theme PNGs + scalable SVG
#   - android: legacy square mipmap ic_launcher.png + fallback foreground PNGs
#     (android 8+ adaptive + android 13+ monochrome use the vector drawables in
#     android/app/src/main/res/drawable/ic_launcher_{foreground,monochrome}.xml)
#   - ios: opaque AppIcon.appiconset PNGs on #09090b
# needs inkscape and imagemagick (`magick`).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

ICON="docs/media/icon.svg"
BG="#09090b"

for tool in inkscape magick; do
  command -v "$tool" >/dev/null || { echo "!! $tool not found" >&2; exit 1; }
done

render() { # svg size out
  inkscape "$1" --export-type=png --export-width="$2" --export-height="$2" \
    --export-filename="$3" >/dev/null 2>&1
  echo "  $3 (${2}px)"
}

render_framed() { # svg size inner_pct bg_or_none out
  local svg="$1" size="$2" pct="$3" bg="$4" out="$5"
  local inner=$(( (size * pct + 50) / 100 ))
  local tmp="${out}.tmp.png"
  inkscape "$svg" --export-type=png --export-width="$inner" --export-height="$inner" \
    --export-filename="$tmp" >/dev/null 2>&1
  if [ "$bg" = "none" ]; then
    magick "$tmp" -background none -gravity center -extent "${size}x${size}" "$out"
  else
    magick "$tmp" -background "$bg" -gravity center -extent "${size}x${size}" \
      -alpha remove -alpha off "$out"
  fi
  rm -f "$tmp"
  echo "  $out (${size}px, framed ${pct}% on ${bg})"
}

echo "== android launcher (legacy square) + adaptive foreground fallback =="
for d in mdpi:48:108 hdpi:72:162 xhdpi:96:216 xxhdpi:144:324 xxxhdpi:192:432; do
  IFS=: read -r dpi launcher fg <<<"$d"
  out="android/app/src/main/res/mipmap-$dpi"
  render_framed "$ICON" "$launcher" 76 "$BG" "$out/ic_launcher.png"
  render_framed "$ICON" "$fg" 62 "none" "$out/ic_launcher_foreground.png"
done

echo "== web =="
cp "$ICON" web/favicon.svg
echo "  web/favicon.svg (scalable)"
render "$ICON" 64 web/favicon.png
for s in 192 512; do
  render "$ICON" "$s" "web/icons/Icon-$s.png"
  render_framed "$ICON" "$s" 62 "$BG" "web/icons/Icon-maskable-$s.png"
done

echo "== linux (hicolor icon theme) =="
APP_ID="$(sed -n 's/^set(APPLICATION_ID "\(.*\)").*/\1/p' linux/CMakeLists.txt)"
[ -n "$APP_ID" ] || { echo "!! no APPLICATION_ID in linux/CMakeLists.txt" >&2; exit 1; }
HICOLOR="linux/packaging/icons/hicolor"
for s in 16 24 32 48 64 128 256 512; do
  mkdir -p "$HICOLOR/${s}x${s}/apps"
  render "$ICON" "$s" "$HICOLOR/${s}x${s}/apps/$APP_ID.png"
done
mkdir -p "$HICOLOR/scalable/apps"
cp "$ICON" "$HICOLOR/scalable/apps/$APP_ID.svg"
echo "  $HICOLOR/scalable/apps/$APP_ID.svg (scalable)"

echo "== ios =="
IOS="ios/Runner/Assets.xcassets/AppIcon.appiconset"
for e in 20x20@1x:20 20x20@2x:40 20x20@3x:60 29x29@1x:29 29x29@2x:58 \
         29x29@3x:87 40x40@1x:40 40x40@2x:80 40x40@3x:120 60x60@2x:120 \
         60x60@3x:180 76x76@1x:76 76x76@2x:152 83.5x83.5@2x:167 \
         1024x1024@1x:1024; do
  IFS=: read -r name px <<<"$e"
  render_framed "$ICON" "$px" 76 "$BG" "$IOS/Icon-App-$name.png"
done
