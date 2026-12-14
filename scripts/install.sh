#!/bin/zsh
# Copies the latest Debug build into /Applications so Pitwall opens from
# Launchpad, Spotlight and the Dock. Quit Pitwall first; sessions survive.
set -e
cd "${0:A:h}/.."
SRC=build/dd/Build/Products/Debug/Pitwall.app
[[ -d $SRC ]] || { echo "Build first: xcodebuild -project Pitwall.xcodeproj -scheme Pitwall -configuration Debug -derivedDataPath build/dd build"; exit 1; }
if pgrep -qf "/Applications/Pitwall.app/Contents/MacOS/Pitwall"; then echo "Quit Pitwall (⌘Q) first."; exit 1; fi
rm -rf /Applications/Pitwall.app.new
ditto $SRC /Applications/Pitwall.app.new
# Debug builds are signed ad hoc, so every build looks like a new app to the
# Keychain and macOS asks for your password to read Pitwall's saved tokens.
# Signing with the Developer ID keeps the identity stable across installs.
ID="Developer ID Application: Motordil LLC (U2ZYJ3C6GP)"
if security find-identity -v -p codesigning | grep -qF "$ID"; then
  codesign --force --deep --sign "$ID" --preserve-metadata=entitlements,identifier /Applications/Pitwall.app.new 2>/dev/null \
    || echo "Couldn't sign with $ID; the Keychain may ask for your password." >&2
fi
rm -rf /Applications/Pitwall.app
mv /Applications/Pitwall.app.new /Applications/Pitwall.app
echo "Installed /Applications/Pitwall.app"
