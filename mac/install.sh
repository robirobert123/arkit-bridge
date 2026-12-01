#!/bin/bash
# Build ARKit Bridge, sign it with your Apple account (free is fine) and install it on the iPhone
# connected to this Mac. Run in Terminal on the Mac, from the repo folder:  ./mac/install.sh
# Before the first run: Xcode -> Settings -> Accounts -> "+" -> Apple ID (sign in once).
# Optional env: TEAM=<10-char team id>  BUNDLE_ID=<unique id>  DEVICE=<name or udid>
set -euo pipefail
cd "$(dirname "$0")/.."
BUNDLE_ID=${BUNDLE_ID:-studio.asymptotic.arkitbridge}
OUT=build/mac

say() { printf '\n\033[1m==> %s\033[0m\n' "$*"; }

xcodebuild -version >/dev/null 2>&1 || { echo "Xcode is missing or not selected: install it from the App Store, open it once, then: sudo xcode-select -s /Applications/Xcode.app"; exit 1; }

if [ -z "${TEAM:-}" ]; then
  # The team of the Apple account signed into Xcode (free accounts get a "Personal Team").
  TEAM=$(defaults read com.apple.dt.Xcode IDEProvisioningTeamByIdentifier 2>/dev/null | sed -n 's/.*teamID = \([A-Z0-9]\{10\}\);.*/\1/p' | head -1 || true)
fi
if [ -z "${TEAM:-}" ]; then
  TEAM=$(security find-certificate -c "Apple Development" -p 2>/dev/null | openssl x509 -noout -subject 2>/dev/null | sed -n 's/.*OU *= *\([A-Z0-9]\{10\}\).*/\1/p' | head -1 || true)
fi
[ -n "${TEAM:-}" ] || { echo "No Apple team found. Sign in: Xcode -> Settings -> Accounts -> + -> Apple ID. Or run with TEAM=XXXXXXXXXX"; exit 1; }
echo "team: $TEAM   bundle id: $BUNDLE_ID"

say "Looking for the iPhone"
mkdir -p build
xcrun devicectl list devices --json-output "$OUT.devices.json" >/dev/null 2>&1 || true
if [ -z "${DEVICE:-}" ]; then
  DEVICE=$(/usr/bin/python3 - "$OUT.devices.json" <<'PY' 2>/dev/null || true
import json, sys
try: devs = json.load(open(sys.argv[1]))["result"]["devices"]
except Exception: devs = []
for d in devs:
    if d.get("hardwareProperties", {}).get("platform") == "iOS":
        print(d["hardwareProperties"].get("udid") or d["identifier"]); break
PY
)
fi
[ -n "${DEVICE:-}" ] || { echo "No iPhone found. Plug it in with the cable, unlock it, tap 'Trust This Computer', then run again."; exit 1; }
echo "device: $DEVICE"

say "Building and signing (the first time Xcode creates the certificate and the profile)"
mkdir -p "$OUT"
# -scheme + -destination + device registration: a free account needs the iPhone registered to get a profile.
xcodebuild -project ArkitBridge.xcodeproj -scheme ArkitBridge -configuration Debug -destination "id=$DEVICE" \
  SYMROOT="$PWD/$OUT" -allowProvisioningUpdates -allowProvisioningDeviceRegistration \
  CODE_SIGN_STYLE=Automatic DEVELOPMENT_TEAM="$TEAM" PRODUCT_BUNDLE_IDENTIFIER="$BUNDLE_ID" \
  build | tail -20
APP="$OUT/Debug-iphoneos/ArkitBridge.app"
[ -d "$APP" ] || { echo "Build failed (see above). If it says the bundle id is taken: BUNDLE_ID=studio.asymptotic.arkitbridge.\$USER ./mac/install.sh"; exit 1; }

say "Installing on the iPhone"
xcrun devicectl device install app --device "$DEVICE" "$APP"

say "Launching"
if ! xcrun devicectl device process launch --device "$DEVICE" "$BUNDLE_ID"; then
  cat <<'TXT'
The app is installed but iOS has not trusted it yet. On the iPhone:
  1. Settings -> Privacy & Security -> Developer Mode -> On (the phone restarts, confirm "Turn On").
  2. Settings -> General -> VPN & Device Management -> your Apple ID -> Trust.
Then open "ARKit Bridge" from the home screen (or run this script again).
TXT
fi
echo
echo "Done. Free accounts: the app stops opening after 7 days; just run ./mac/install.sh again."
