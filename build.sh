#!/bin/sh
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
destination="${1:-$root/build/FreeKey Verse.app}"
identity="${VERSE_SIGN_IDENTITY:--}"
staging=$(/usr/bin/mktemp -d)
trap '/bin/rm -r "$staging"' EXIT
app="$staging/FreeKey Verse.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
if [ -d "$root/NativeSymbols" ]; then
  /usr/bin/ditto "$root/NativeSymbols" "$app/Contents/Resources/NativeSymbols"
fi
/usr/bin/xcrun clang -fobjc-arc -Wall -Wextra -Werror -c "$root/Support.m" -o "$staging/Support.o"
/usr/bin/xcrun swiftc -O -import-objc-header "$root/Support.h" "$root/main.swift" "$root/Brand.swift" "$root/VerseViews.swift" "$staging/Support.o" \
  -framework AppKit -framework CoreAudio -framework ApplicationServices -framework ScriptingBridge \
  -o "$app/Contents/MacOS/TouchBarLyrics"
iconset="$staging/FreeKeyVerse.iconset"
mkdir -p "$iconset"
"$app/Contents/MacOS/TouchBarLyrics" --render-icon "$staging/icon.png"
for size in 16 32 128 256 512; do
  double=$((size * 2))
  /usr/bin/sips -z "$size" "$size" "$staging/icon.png" --out "$iconset/icon_${size}x${size}.png" >/dev/null
  /usr/bin/sips -z "$double" "$double" "$staging/icon.png" --out "$iconset/icon_${size}x${size}@2x.png" >/dev/null
done
/usr/bin/iconutil -c icns "$iconset" -o "$app/Contents/Resources/FreeKeyVerse.icns"
/usr/bin/python3 - "$app/Contents/Info.plist" <<'PY'
import plistlib
import sys

with open(sys.argv[1], "wb") as output:
    plistlib.dump({
        "CFBundleIdentifier": "local.touchbar-lyrics",
        "CFBundleName": "FreeKey Verse",
        "CFBundleDisplayName": "FreeKey Verse",
        "CFBundleIconFile": "FreeKeyVerse.icns",
        "CFBundleExecutable": "TouchBarLyrics",
        "CFBundlePackageType": "APPL",
        "CFBundleVersion": "27",
        "CFBundleShortVersionString": "0.4.19",
        "LSApplicationCategoryType": "public.app-category.music",
        "NSAppleEventsUsageDescription": "FreeKey Verse 读取音乐 App 的当前歌曲和播放进度，并在你按下触控栏按钮时控制播放。",
        "LSUIElement": True,
    }, output)
PY
if [ "$identity" = "-" ]; then
  /usr/bin/codesign --force --sign - --timestamp=none "$app"
  /usr/bin/codesign --verify --strict "$app"
else
  requirement="identifier \"local.touchbar-lyrics\" and certificate leaf = H\"$identity\""
  /usr/bin/codesign --force --sign "$identity" --timestamp=none -r="designated => $requirement" "$app"
  /usr/bin/codesign --verify --strict -R="$requirement" "$app"
fi
"$app/Contents/MacOS/TouchBarLyrics" --check
mkdir -p "$(dirname "$destination")"
/usr/bin/ditto "$app" "$destination"
