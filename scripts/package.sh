#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DIST_DIR="${REPO_ROOT}/dist"
APP_DIR="${DIST_DIR}/Vigil.app"
CONTENTS_DIR="${APP_DIR}/Contents"
MACOS_DIR="${CONTENTS_DIR}/MacOS"
# The agent CLI. Not in MacOS/: the filesystem is case-insensitive and MacOS/Vigil exists.
HELPERS_DIR="${CONTENTS_DIR}/Helpers"
RESOURCES_DIR="${CONTENTS_DIR}/Resources"
TMP_BUILD="${REPO_ROOT}/.build/package_tmp"

echo "=== Building Vigil (Release) ==="
cd "${REPO_ROOT}"
for arch in arm64 x86_64; do
    swift build -c release --triple "${arch}-apple-macosx14.0" \
        -Xswiftc -file-prefix-map -Xswiftc "${REPO_ROOT}=." \
        -Xswiftc -debug-prefix-map -Xswiftc "${REPO_ROOT}=."
done

echo "=== Assembling Vigil.app Bundle ==="
rm -rf "${APP_DIR}" "${TMP_BUILD}"
mkdir -p "${MACOS_DIR}" "${HELPERS_DIR}" "${RESOURCES_DIR}" "${TMP_BUILD}"

lipo -create "${REPO_ROOT}/.build/arm64-apple-macosx/release/Vigil" \
    "${REPO_ROOT}/.build/x86_64-apple-macosx/release/Vigil" -output "${MACOS_DIR}/Vigil"
chmod +x "${MACOS_DIR}/Vigil"
lipo -create "${REPO_ROOT}/.build/arm64-apple-macosx/release/vigil-cli" \
    "${REPO_ROOT}/.build/x86_64-apple-macosx/release/vigil-cli" -output "${HELPERS_DIR}/vigil"
chmod +x "${HELPERS_DIR}/vigil"

cp "${REPO_ROOT}/LICENSE" "${RESOURCES_DIR}/LICENSE"
cp "${REPO_ROOT}/Artwork/Providers/README.md" "${RESOURCES_DIR}/Artwork-attribution.md"
cp "${REPO_ROOT}/Artwork/Providers/LICENSE-dashboard-icons" "${RESOURCES_DIR}/LICENSE-dashboard-icons"

echo "=== Generating AppIcon.icns ==="
MASTER="${TMP_BUILD}/icon_1024.png"
swift "${REPO_ROOT}/scripts/generate-icon.swift" light "${MASTER}"

ICONSET_DIR="${TMP_BUILD}/AppIcon.iconset"
mkdir -p "${ICONSET_DIR}"

# name:pixels for the ten iconset slots (1x and 2x of 16, 32, 128, 256, 512 pt).
for slot in 16x16:16 16x16@2x:32 32x32:32 32x32@2x:64 128x128:128 128x128@2x:256 \
            256x256:256 256x256@2x:512 512x512:512 512x512@2x:1024; do
    name="${slot%%:*}"
    px="${slot##*:}"
    out="${ICONSET_DIR}/icon_${name}.png"
    if [ "${px}" -eq 1024 ]; then
        cp "${MASTER}" "${out}"
    else
        sips -z "${px}" "${px}" "${MASTER}" --out "${out}" >/dev/null
    fi
    w="$(sips -g pixelWidth "${out}" | awk '/pixelWidth/ {print $2}')"
    h="$(sips -g pixelHeight "${out}" | awk '/pixelHeight/ {print $2}')"
    if [ "${w}" != "${px}" ] || [ "${h}" != "${px}" ]; then
        echo "Error: ${out} is ${w}x${h}, expected ${px}x${px}" >&2
        exit 1
    fi
done

iconutil -c icns "${ICONSET_DIR}" -o "${RESOURCES_DIR}/AppIcon.icns"
rm -rf "${TMP_BUILD}"

echo "=== Writing Info.plist ==="
cat << 'EOF' > "${CONTENTS_DIR}/Info.plist"
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key>
    <string>Vigil</string>
    <key>CFBundleIdentifier</key>
    <string>com.leon.vigil</string>
    <key>CFBundleName</key>
    <string>Vigil</string>
    <key>CFBundleDisplayName</key>
    <string>Vigil</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.3.1</string>
    <key>CFBundleVersion</key>
    <string>1.3.1</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
</dict>
</plist>
EOF

# Remove linker debug-map paths before signing the public binaries.
/usr/bin/strip -S "${MACOS_DIR}/Vigil" "${HELPERS_DIR}/vigil"

# The helper is signed first; sealing the whole bundle then covers it, Info.plist and every resource.
echo "=== Signing Vigil.app (ad-hoc, hardened runtime) ==="
/usr/bin/codesign --force --sign - --options runtime --identifier com.leon.vigil.cli "${HELPERS_DIR}/vigil"
/usr/bin/codesign --force --sign - --options runtime --identifier com.leon.vigil "${APP_DIR}"
/usr/bin/codesign --verify --strict --deep "${APP_DIR}"
for signed in "${APP_DIR}" "${HELPERS_DIR}/vigil"; do
    if [ -n "$(/usr/bin/codesign -d --entitlements - "${signed}" 2>/dev/null)" ]; then
        echo "Error: ${signed} carries entitlements" >&2
        exit 1
    fi
    details="$(/usr/bin/codesign -dvvv "${signed}" 2>&1)"
    if ! printf '%s\n' "${details}" | grep 'flags=.*runtime' > /dev/null; then
        echo "Error: ${signed} lacks the hardened runtime" >&2
        exit 1
    fi
done

echo "=== Package complete: ${APP_DIR} ==="
ls -la "${CONTENTS_DIR}"
ls -la "${MACOS_DIR}"
ls -la "${HELPERS_DIR}"
ls -la "${RESOURCES_DIR}"

# A drag-to-Applications disk image; this never installs or opens the app.
DMG_ROOT="${TMP_BUILD}/dmg"
mkdir -p "${DMG_ROOT}"
ditto "${APP_DIR}" "${DMG_ROOT}/Vigil.app"
ln -s /Applications "${DMG_ROOT}/Applications"
hdiutil create -volname Vigil -srcfolder "${DMG_ROOT}" -ov -format UDZO "${DIST_DIR}/Vigil-1.3.1.dmg"
rm -rf "${TMP_BUILD}"
