#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
version=$(plutil -extract CFBundleShortVersionString raw Info.plist)
id=$(plutil -extract CFBundleIdentifier raw Info.plist)
arch=$(uname -m)
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
swift build -c release -Xswiftc -file-prefix-map -Xswiftc "$PWD=." -Xswiftc -debug-prefix-map -Xswiftc "$HOME=~"
mkdir -p dist
stage=$(mktemp -d "$PWD/.build/release-app.XXXXXX")
app="$stage/Let That Sync In.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp -X assets/AppIcon.icns "$app/Contents/Resources/"
cp -X Info.plist "$app/Contents/"
cp -X .build/release/Sync "$app/Contents/MacOS/"
strip -S "$app/Contents/MacOS/Sync"
LC_ALL=C strings "$app/Contents/MacOS/Sync" > "$stage/strings"
if LC_ALL=C grep -E '/Users/[^/]+/|/private/var/folders/' "$stage/strings" > /dev/null; then
  echo "Private build path found. Refusing to package." >&2
  exit 1
fi
codesign --force --sign - --identifier "$id" "$app"
codesign --verify --strict "$app"
zip="Let-That-Sync-In-$version-macOS-$arch.zip"
ditto -c -k --norsrc --noextattr --keepParent "$app" "$stage/$zip"
mv "$stage/$zip" "dist/$zip"
(cd dist && shasum -a 256 "$zip" > "$zip.sha256" && shasum -a 256 -c "$zip.sha256")
