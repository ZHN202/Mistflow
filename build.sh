#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

work_dir=$(mktemp -d "${TMPDIR:-/tmp}/mistflow-build.XXXXXXXX")
trap 'rm -rf "$work_dir"' EXIT
version=$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' Info.plist)
minimum_macos=$(/usr/libexec/PlistBuddy -c 'Print LSMinimumSystemVersion' Info.plist)
app_name=$(/usr/libexec/PlistBuddy -c 'Print CFBundleName' Info.plist).app
bundle="$work_dir/$app_name"
archive="Mistflow-$version-macOS-universal.zip"
mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources"
cp -X Info.plist "$bundle/Contents/Info.plist"
cp -X Assets/AppIcon.icns "$bundle/Contents/Resources/AppIcon.icns"

for arch in arm64 x86_64; do
    xcrun swiftc -parse-as-library -O -whole-module-optimization \
        -module-name Mistflow -target "${arch}-apple-macos${minimum_macos}" \
        -module-cache-path "$work_dir/modules" -o "$work_dir/Mistflow-$arch" Sources/*.swift
done

binary="$bundle/Contents/MacOS/Mistflow"
xcrun lipo -create "$work_dir/Mistflow-arm64" "$work_dir/Mistflow-x86_64" -output "$binary"
xcrun lipo "$binary" -verify_arch arm64
xcrun lipo "$binary" -verify_arch x86_64
/usr/bin/codesign --force --sign - "$bundle"
/usr/bin/codesign --verify --strict --deep "$bundle"
/usr/bin/ditto -c -k --norsrc --noextattr --keepParent "$bundle" "$work_dir/$archive"

mkdir -p dist
if [[ -e "dist/$app_name" ]]; then
    mv "dist/$app_name" "$work_dir/previous.app"
fi
mv "$bundle" "dist/$app_name"
mv -f "$work_dir/$archive" "dist/$archive"
printf 'dist/%s\n' "$archive"
