#!/bin/zsh
set -eu
cd "${0:A:h}"
if [[ -z "${DEVELOPER_DIR:-}" && -d /Applications/Xcode-26.6.app/Contents/Developer ]]; then
    export DEVELOPER_DIR=/Applications/Xcode-26.6.app/Contents/Developer
fi
# Sign in a temporary directory outside cloud-managed folders, whose Finder
# metadata can be recreated during signing. Copy the signed bundle back last.
staging=$(mktemp -d /private/tmp/videotag-build.XXXXXX)
trap 'rmdir "$staging" 2>/dev/null || true' EXIT
bundle="$staging/Videotag.app"
mkdir -p build "$bundle/Contents/MacOS" "$bundle/Contents/Resources"
zsh Tools/build-icon.sh
cp build/AppIcon.icns "$bundle/Contents/Resources/AppIcon.icns"
xcrun swiftc -target arm64-apple-macos15.0 -swift-version 5 -parse-as-library Sources/*.swift -o "$bundle/Contents/MacOS/Videotag"
cat > "$bundle/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>Videotag</string>
<key>CFBundleIdentifier</key><string>local.videotag.app</string>
<key>CFBundleName</key><string>Videotag</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>0.1.1</string>
<key>CFBundleVersion</key><string>2</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundleDevelopmentRegion</key><string>zh_CN</string>
<key>CFBundleLocalizations</key><array><string>zh_CN</string></array>
<key>LSMinimumSystemVersion</key><string>15.0</string>
<key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
xattr -cr "$bundle"
codesign --force --sign - "$bundle"
codesign --verify --strict "$bundle"
ditto --norsrc "$bundle" Videotag.app
# Finder can attach this to an existing app folder in a cloud-managed checkout.
xattr -d com.apple.FinderInfo Videotag.app 2>/dev/null || true
codesign --verify --strict Videotag.app
# Leave only the product bundle in the project; cleanup this generated staging area.
/usr/bin/python3 -c 'import shutil,sys; shutil.rmtree(sys.argv[1])' "$bundle"
