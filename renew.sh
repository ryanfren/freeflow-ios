#!/bin/zsh
# Rebuilds FreeFlow with a fresh signing profile and installs it on the connected
# iPhone. On a free Apple developer account this restarts the 7-day expiry.
# Usage: ./renew.sh   (phone plugged in and unlocked)
set -euo pipefail
cd "$(dirname "$0")"

# A physical iPhone that is connected: its line shows "available" or "connected".
DEVICE=$(xcrun devicectl list devices 2>/dev/null | grep -i "iphone" | grep -v "simulated" | grep -Ev "unavailable" | grep -oE "[0-9A-F]{8}-[0-9A-F]{16}" | head -1 || true)
if [[ -z "$DEVICE" ]]; then
  echo "No connected iPhone found. Plug it in, unlock it, and try again." >&2
  exit 1
fi

# Xcode reuses a cached profile until it expires, so remove FreeFlow's to force new ones.
PROFILES="$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles"
for profile in "$PROFILES"/*.mobileprovision(N); do
  if security cms -D -i "$profile" 2>/dev/null | grep -q "freeflow"; then rm -f "$profile"; fi
done

xcodegen generate >/dev/null
xcodebuild -project FreeFlow.xcodeproj -scheme FreeFlow -destination "id=$DEVICE" \
  -derivedDataPath build -allowProvisioningUpdates build | grep -E "error|BUILD (SUCCEEDED|FAILED)" || true
APP=build/Build/Products/Debug-iphoneos/FreeFlow.app
xcrun devicectl device install app --device "$DEVICE" "$APP" >/dev/null
echo "Installed. This build expires:"
security cms -D -i "$APP/embedded.mobileprovision" | grep -A1 "<key>ExpirationDate</key>" | grep date | sed 's/<[^>]*>//g'
