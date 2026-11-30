#!/bin/zsh
# Builds build/Cirrus.app. Pass --install to copy it to /Applications (quitting any running copy).
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT=$PWD
APP="$ROOT/build/Cirrus.app"

swift build -c release
BIN="$(swift build -c release --show-bin-path)/Cirrus"

if [ ! -f build/AppIcon.icns ]; then
  mkdir -p build/AppIcon.iconset
  swift scripts/make-icon.swift build/icon-1024.png
  for s in 16 32 128 256 512; do
    sips -z $s $s build/icon-1024.png --out build/AppIcon.iconset/icon_${s}x${s}.png >/dev/null
    sips -z $((s * 2)) $((s * 2)) build/icon-1024.png --out build/AppIcon.iconset/icon_${s}x${s}@2x.png >/dev/null
  done
  iconutil -c icns build/AppIcon.iconset -o build/AppIcon.icns
fi

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Cirrus"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp build/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
codesign --force --sign - "$APP"
echo "built $APP"

if [ "${1:-}" = "--install" ]; then
  pkill -x Cirrus 2>/dev/null && sleep 1 || true
  rm -rf /Applications/Cirrus.app
  cp -R "$APP" /Applications/Cirrus.app
  echo "installed /Applications/Cirrus.app"
fi
