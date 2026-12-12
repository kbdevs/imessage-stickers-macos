# Architecture & implementation

Sticker Import is a native SwiftUI app for Apple's existing **Personal Stickers**
library on macOS. It does not create a separate sticker-pack app or ask VisionKit
to lift a subject from a photo.

## At a glance

| Component | Responsibility |
| --- | --- |
| `App.swift` | Import, Create, and Library workspaces; keyboard shortcuts; permission flow |
| `StickerStore.swift` | Image encoding, Core Data operations, backups, ordering, daemon lifecycle |
| `TextStickerRenderer.swift` | Core Text/Core Graphics transparent PNG text and outline rendering |
| `main.swift` | Command-line fallback and isolated-test entry point |
| `build.sh` | Compilation, pinned permissions dependency, stable signing selection |
| `test.sh` | Synthetic copied-store verification |

## Data flow

```text
Image file / pasteboard / text renderer
                │
                ▼
      900px HEIC still representation
      100px PNG keyboard representation
                │
                ▼
 Apple's compiled Stickers.momd + Core Data
                │
                ▼
  stickers.stickerdb + persistent history
                │
                ▼
 stickersd owns its existing CloudKit export
```

The app does not call Apple's private CloudKit container directly, forge an
entitlement, or modify the user's Messages conversation database.

## Model discovered on macOS 27.0 (26A425)

Current model: `Stickers-25A1`, with a `Cloud` configuration.

### `ManagedSticker`

- `identifier`: UUID; `externalURI` is `sticker:///user/identifier/<UUID>`.
- `type = 1`: personal library; `type = 0`: recents.
- `effect = 0`: no effect (no forced outline).
- `version = 1`; `name = ""`.
- `libraryIndex`: ordering key, normally advanced in 1024-unit steps.
- `creationDate`: seconds since Core Data's 2001-01-01 reference date. In this
  model the attribute is numeric, not a Core Data Date attribute.
- `byteCount`: total encoded representation bytes.
- `representations`: to-many relationship with cascade deletion.

### `ManagedRepresentation`

- A separate UUID and inline image `data` for each representation.
- Index 0: `com.apple.stickers.role.still`, `public.heic`, preferred.
- Index 1: `com.apple.stickers.role.keyboard`, `public.png`, not preferred.
- Pixel width/height, UTI, version, byte count, and owning sticker relationship.

The image's first frame is proportionally resized, not cropped. Transparency is
retained in the PNG text-rendering path. Existing borders are not removed;
animated input becomes a still.

## Ordering

Library reads sort by descending `libraryIndex`, then descending creation date.
Drag-to-reorder computes a minimal update from the longest in-place subsequence.
When neighboring values lack a usable gap, the store rebalances to ascending
1024-unit indices so the subsequent descending readback preserves the requested
order. The copied-store test verifies that readback.

## Permissions and process lifecycle

The private sticker store requires Full Disk Access. The app checks access and
uses [`kbdevs/permissions`](https://github.com/kbdevs/permissions) `0.1.2` for
its drag-to-System-Settings prompt. App Sandbox is intentionally disabled.

A live write terminates Messages and `stickersd`, takes a `VACUUM INTO` backup,
and saves using Core Data with `NSPersistentHistoryTrackingKey`. The app then
connects to `com.apple.stickers.api` only to wake the daemon, relaunching Messages
if it was previously open. This is not a bypass of the daemon's entitlement gate.

`build.sh` prefers a stable valid signing identity and can pin it locally so
macOS's Full Disk Access grant survives rebuilds. It falls back to ad-hoc signing;
changing an ad-hoc signed binary can reset its permission grant.

## Backups

Default backup directory:

```text
~/Library/Application Support/StickerImport/Backups/
```

Each write gets a unique timestamp-and-UUID filename. The backup is a
SQLite-consistent snapshot, not a loose copy of a changing WAL database. Keep it.
There is currently no one-click restore UI.

## Command line

Compile the fallback:

```sh
xcrun swiftc -O StickerStore.swift main.swift -o sticker-import
```

```sh
./sticker-import image.png                 # dry-run; no write
./sticker-import image.png --apply         # backup, insert, request daemon sync
./sticker-import --remove UUID             # dry-run target validation
./sticker-import --remove UUID --apply     # backup and cascade-delete
```

A saved command-line sticker UUID is printed after import. The GUI offers an
explicit confirmation before removal.

## Verification

`./test.sh` compiles the shared engine and exercises it against a temporary
SQLite-consistent copy of the current sticker database. It covers:

- Two encoded representations and insert history.
- Transparent text sticker alpha through both HEIC and PNG encoding.
- Library image readback and removal by UUID.
- Deletion history and original sticker counts.
- Minimal/rebalanced library ordering.
- SQLite integrity and the live-path test guard.

The test does not exercise every GUI flow, cross-device iCloud delivery, or
future macOS model compatibility. See [SECURITY.md](../SECURITY.md).

## Reverse-engineering notes

`research/dump_framework.py` snapshots a loaded system framework's `__TEXT`
segment for static analysis; it is not a runtime dependency. `research/make_test_image.py`
creates a synthetic test PNG without using personal photographs.

Local findings included `stickersd`, the `com.apple.stickers.api` XPC service,
its private `com.apple.private.stickers` entitlement gate, and the compiled Core
Data model. Treat these as version-specific implementation details, not public
Apple API contracts.
