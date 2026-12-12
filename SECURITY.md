# Safety & security

Sticker Import is a personal, experimental utility for a private Apple data
store. **It is not an Apple-supported Personal Stickers API.** Use it only on a
Mac whose data you are authorized to modify.

## Before a live write

- Save Messages drafts. The app terminates Messages before a live write.
- Keep the automatic backup produced by the app.
- Use the macOS version the code was tested on, or test a copied database first.
- Understand that while cross-device iCloud sync to iPhone has been manually
  verified on the tested macOS build, delivery depends on Apple's private
  `stickersd` CloudKit export and is not guaranteed across future OS versions.

## What the app touches

`~/Library/Group Containers/com.apple.stickersd.group/Stickers/stickers.stickerdb`

This is the Personal Stickers Core Data store. It is not the Messages chat
history database. The app reads and writes through Apple's compiled
`Stickers.momd` model with persistent-history tracking enabled. It does not
inject CloudKit records or bypass the `com.apple.private.stickers` XPC check.

Live writes follow this order:

1. Check Full Disk Access.
2. Terminate Messages and `stickersd`.
3. Create a timestamped SQLite-consistent backup.
4. Save through Core Data.
5. Ask `stickersd` to restart for its normal CloudKit export, and relaunch
   Messages if it was running.

Backups are in `~/Library/Application Support/StickerImport/Backups/` and can be
revealed from the folder button after a write. Do not replace a live database
while `stickersd` is using it.

## Test coverage and limitations

`./test.sh` uses a synthetic image and temporary copied database. It checks
HEIC/PNG representations, transparent text stickers, insert/delete history,
library readback, reordering, UUID removal, original counts, SQLite integrity,
and a guard against passing the live store as a test target.

Those tests do **not** prove cross-device iCloud sync, compatibility with future
macOS models, or every Messages UI interaction. Do not represent a copied-store
pass as an end-to-end iCloud verification.

## Data collection

The application has no analytics, account, server, or telemetry component. Its
Core Data writes are local; Apple's `stickersd` owns the subsequent sync path.
The build downloads the pinned [`kbdevs/permissions`](https://github.com/kbdevs/permissions)
package unless `PERMISSIONS_PATH` supplies it locally.

## Report a security issue

[Open a GitHub security advisory](../../security/advisories/new) for sensitive
reports. For reproducible bugs, [open an issue](../../issues/new/choose) with
your macOS version, app commit, and relevant error text.

**Do not attach personal sticker databases or screenshots of private stickers to
public issues.** Do not include credentials or signing private keys. If a secret
was accidentally committed, rotate it and disclose only its filename/location,
not the secret itself.
