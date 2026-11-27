#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p dist
staging=$(mktemp -d "dist/.alder.XXXXXX")
trap 'rm -rf "$staging"' EXIT
app="$staging/Alder.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
sdk=$(xcrun --sdk macosx --show-sdk-path)
for arch in x86_64 arm64; do
    xcrun --sdk macosx swiftc -O -swift-version 5 -parse-as-library \
        -target "$arch-apple-macosx13.0" -sdk "$sdk" -I Sources/CZlib \
        Sources/Alder/*.swift -Xlinker -rpath -Xlinker /Applications/VLC.app/Contents/MacOS/lib -o "$staging/Alder-$arch"
done
lipo -create "$staging/Alder-x86_64" "$staging/Alder-arm64" -output "$app/Contents/MacOS/Alder"
cp Resources/Info.plist "$app/Contents/"
cp -R Resources/. "$app/Contents/Resources/"
rm "$app/Contents/Resources/Info.plist"
cp LICENSE "$app/Contents/Resources/Alder-LICENSE.txt"
iconset="$staging/Alder.iconset"
mkdir -p "$iconset"
for size in 16 32 128 256 512; do
    sips -z "$size" "$size" Resources/alder_play_store_icon_512.png --out "$iconset/icon_${size}x${size}.png" >/dev/null
    retina=$((size * 2))
    sips -z "$retina" "$retina" Resources/alder_play_store_icon_512.png --out "$iconset/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$iconset" -o "$app/Contents/Resources/Alder.icns"
codesign --force --sign - "$app"
codesign --verify --strict "$app"
if [[ -e dist/Alder.app ]]; then
    mv dist/Alder.app "$staging/previous.app"
fi
if ! mv "$app" dist/Alder.app; then
    if [[ -e "$staging/previous.app" ]]; then
        mv "$staging/previous.app" dist/Alder.app
    fi
    exit 1
fi
printf '%s\n' "$PWD/dist/Alder.app"
