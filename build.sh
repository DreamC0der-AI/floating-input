#!/bin/bash
# Builds "Floating Input.app" into ./build and copies it to ~/Applications.
set -euo pipefail
cd "$(dirname "$0")"
swift build -c release
APP="build/Floating Input.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp .build/release/FloatingInput "$APP/Contents/MacOS/"
cp Info.plist "$APP/Contents/"
# Sign with your Apple Development certificate. Its standard designated requirement
# (Apple anchor + your team + the bundle id) lets macOS keep the Accessibility permission
# across rebuilds, and no other app can claim it. Override with SIGN_IDENTITY=<sha1 or name>.
IDENTITY="${SIGN_IDENTITY:-$(security find-identity -v -p codesigning | awk '/Apple Development/ {print $2; exit}')}"
if [ -n "$IDENTITY" ]; then
  codesign --force --options runtime --sign "$IDENTITY" "$APP" >/dev/null
else
  # No certificate: plain ad-hoc signature. macOS will ask for Accessibility again after each rebuild.
  echo "warning: no Apple Development certificate found; signing ad hoc" >&2
  codesign --force --sign - "$APP" >/dev/null
fi
mkdir -p "$HOME/Applications"
rm -rf "$HOME/Applications/Floating Input.app"
cp -R "$APP" "$HOME/Applications/"
echo "Built: $HOME/Applications/Floating Input.app"
