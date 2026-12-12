# Sticker Import for macOS

A native SwiftUI app that adds any full image or custom transparent text sticker to Apple's **Personal Stickers**
library. No subject extraction, forced white outline, or separate sticker-pack app.

![Sticker Import](screenshot.png)

## Use

1. Build with `./build.sh`.
2. Open `Sticker Import.app` and grant Full Disk Access when prompted (drag the app icon from the floating prompt into System Settings → Full Disk Access).
3. In **Import**, drop, paste (`⌘V`), or choose an image, then press **Add Sticker** (`↩`). Or switch to **Create** (`⌘2`) to type text, pick text/outline colors and style, and click **Add to Library** (`⌘↩`) to save a transparent sticker.
4. Sticker Import automatically stops Messages and `stickersd`, creates a timestamped backup, writes the sticker, and restarts `stickersd` and Messages to trigger Apple's normal iCloud sync.

The app uses the compiled Apple `Stickers.momd` model and Core Data. A save
creates persistent-history entries for `stickersd`'s existing CloudKit export;
it does not bypass its XPC entitlement or call Apple's CloudKit API directly.
**This is an unsupported private-store modification. Keep the automatic backup.
Local insertion/deletion is tested on a copied store; delivery to another device
through iCloud is not yet verified.**

Backups are timestamped in `~/Library/Application Support/StickerImport/Backups/` and can be revealed from the top-right folder icon. **Library** preloads on launch in Apple's `libraryIndex` order and supports drag-to-reorder (**Save Order**, `⌘S`) and removal with an explicit confirmation, automatic backup, and sync-history recording.

## Requirements

- Apple Silicon Mac with Xcode's Swift compiler.
- Tested on macOS 27.0 (26A425), `Stickers-25A1`. Build target: macOS 15.
- Full Disk Access for Sticker Import (System Settings → Privacy & Security).
- App Sandbox is intentionally disabled to access the user's private sticker
  store. The app makes no network requests itself.

## Files

- `App.swift` — SwiftUI import/create/library interface.
- `TextStickerRenderer.swift` — CoreText/CoreGraphics transparent text-and-outline PNG renderer.
- `StickerStore.swift` — shared image encoding, Core Data engine, and SIP-safe `stickersd`/Messages sync restart.
- `main.swift` — command-line fallback and isolated-test entry point.
- `AppIcon.icns` — macOS app icon.
- `build.sh` — deterministically compile (pulling [`kbdevs/permissions`](https://github.com/kbdevs/permissions) for the floating System Settings drag overlay) and sign `Sticker Import.app` with a stable, non-revoked signing identity so macOS Full Disk Access permissions persist across rebuilds.
- `test.sh` — synthetic image and transparent text sticker insert/library-readback/remove/history/integrity test.

The input's first frame becomes a proportional HEIC still (maximum 900 pixels)
and PNG keyboard thumbnail (maximum 100 pixels). The original aspect ratio is
preserved. Animated input becomes a still image; existing borders are retained.

## Test

```sh
./test.sh
```

The test never writes the live store. It copies it to a temporary directory,
inserts a synthetic sticker, checks its two representations and insert history,
removes it by UUID, checks deletion history and original counts, and verifies
SQLite integrity. Temporary copies are deleted when the test finishes.

For a command-line dry run or import:

```sh
xcrun swiftc -O StickerStore.swift main.swift -o sticker-import
./sticker-import image.png
./sticker-import image.png --apply
./sticker-import --remove UUID
./sticker-import --remove UUID --apply
```

## Implementation notes

- `ManagedSticker`: personal `type = 1`, no effect, UUID external URI,
  version 1, ascending 1024-step library index.
- `ManagedRepresentation`: inline HEIC still plus PNG keyboard thumbnail.
- `creationDate` is a Core Data reference-date numeric value in this model.
- Deletion uses the model's cascade relationship, preserving history.
- `research/` has read-only reverse-engineering helpers and the synthetic-image
  generator. They are not required to run the app.
