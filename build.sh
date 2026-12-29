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
if [[ -n "${HEADROOM_DRIVER:-}" ]]; then
  # The scripted test copy gets its own name, so permissions given to one don't affect the other.
  app="dist/Headroom Test.app"; rm -rf "$app"; mv dist/Headroom.app "$app"
  plutil -replace CFBundleIdentifier -string local.headroom.test "$app/Contents/Info.plist"
  plutil -replace CFBundleName -string "Headroom Test" "$app/Contents/Info.plist"
  plutil -replace CFBundleDisplayName -string "Headroom Test" "$app/Contents/Info.plist"
fi
# Signed for this Mac only. There's no developer certificate involved.
codesign --force --sign - --options runtime "$app"

echo "Built $PWD/$app"
if pgrep -qf "$PWD/$app/Contents/MacOS/"; then
  echo "The old version is still open. Quit it, then open the app again to use the new one."
elif [[ "${1:-}" == "--open" ]]; then open "$app"; fi
