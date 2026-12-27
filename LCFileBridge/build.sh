#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p Payload/LCFileBridge.app
sdk="$(xcrun --sdk iphoneos --show-sdk-path)"
xcrun --sdk iphoneos swiftc -swift-version 5 -parse-as-library -O -target arm64-apple-ios16.0 -sdk "$sdk" Bridge.swift -o Payload/LCFileBridge.app/LCFileBridge
cp Info.plist Payload/LCFileBridge.app/Info.plist
/usr/libexec/PlistBuddy -c "Add :CFBundleSupportedPlatforms array" Payload/LCFileBridge.app/Info.plist
/usr/libexec/PlistBuddy -c "Add :CFBundleSupportedPlatforms:0 string iPhoneOS" Payload/LCFileBridge.app/Info.plist
plutil -lint Payload/LCFileBridge.app/Info.plist
file Payload/LCFileBridge.app/LCFileBridge
zip -qry LCFileBridge-1.0-unsigned.ipa Payload
unzip -t LCFileBridge-1.0-unsigned.ipa
