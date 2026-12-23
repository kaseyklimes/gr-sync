#!/bin/zsh
# Build GR Sync and install it on the iPhone named by DEVICE, in the environment or in Local.xcconfig.
set -euo pipefail
cd "$(dirname "$0")"
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
DEVICE=${DEVICE:-$(sed -n 's/^DEVICE *= *//p' Local.xcconfig 2>/dev/null || true)}
[[ -n "$DEVICE" ]] || { echo "Set DEVICE in Local.xcconfig to your iPhone's identifier. Connected devices:"; xcrun devicectl list devices; exit 1; }
xcodegen generate --quiet
xcodebuild -project GRSync.xcodeproj -scheme GRSync -configuration Release -destination "id=$DEVICE" \
	-derivedDataPath .build/phone CURRENT_PROJECT_VERSION="$(date +%Y%m%d%H%M)" -allowProvisioningUpdates build > .build-phone.log 2>&1 || true
grep -a -E "error:|BUILD (SUCCEEDED|FAILED)" .build-phone.log | sort -u || true
grep -q "BUILD SUCCEEDED" .build-phone.log || { echo "Build failed; nothing was installed"; exit 1; }
xcrun devicectl device install app --device "$DEVICE" .build/phone/Build/Products/Release-iphoneos/GRSync.app
echo "Installed on the iPhone"
