#!/bin/zsh
set -euo pipefail
cd ${0:A:h}
mkdir -p "Sticker Import.app/Contents/MacOS"
xcrun swiftc -O -sdk "$(xcrun --sdk macosx --show-sdk-path)" \
  -target arm64-apple-macos15.0 -framework SwiftUI -framework CoreData \
  App.swift StickerStore.swift \
  -o "Sticker Import.app/Contents/MacOS/Sticker Import"
cp Info.plist "Sticker Import.app/Contents/Info.plist"
codesign --force --sign - "Sticker Import.app"
print 'Built Sticker Import.app'
