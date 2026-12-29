#!/bin/zsh
# Builds dist/Headroom.app. Needs only Apple's Command Line Tools (xcode-select --install).
set -euo pipefail
cd "$(dirname "$0")"

swift build -c release --product Headroom
binary="$(swift build -c release --show-bin-path 2>/dev/null)/Headroom"

app="dist/Headroom.app"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$binary" "$app/Contents/MacOS/Headroom"
cp Resources/Info.plist "$app/Contents/Info.plist"
cp Resources/AppIcon.icns "$app/Contents/Resources/AppIcon.icns"
# Signed for this Mac only. There's no developer certificate involved.
codesign --force --sign - --options runtime --identifier local.headroom.app "$app"

echo "Built $PWD/$app"
if [[ "${1:-}" == "--open" ]]; then open "$app"; fi
