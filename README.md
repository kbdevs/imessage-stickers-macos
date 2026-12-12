<div align="center">

<img src="docs/assets/icon.png" alt="Sticker Import icon" width="112" height="112">

# Sticker Import

### Your images. Your stickers. Your library.

A native macOS app for putting **full images and custom text** directly into
Apple's Personal Stickers—without cutting out a subject or making a separate
sticker-pack app.

<img src="https://img.shields.io/badge/SwiftUI-native-34C759?style=flat-square&logo=swift&logoColor=white" alt="Native SwiftUI">
<img src="https://img.shields.io/badge/macOS_15+-Apple_Silicon-8E8E93?style=flat-square&logo=apple&logoColor=white" alt="macOS 15+ on Apple Silicon">
<img src="https://img.shields.io/badge/license-MIT-34C759?style=flat-square" alt="MIT license">
<img src="https://img.shields.io/badge/build_from_source-0F0F0E?style=flat-square" alt="Build from source">

**Drop an image. Type a phrase. Make it a sticker.**

</div>

---

<img src="docs/assets/hero.png" alt="Sticker Import: image import, transparent text creation, and sticker library on macOS" width="100%">

## Make it yours

<table>
  <tr>
    <td width="33%"><b>Import the whole image</b><br><sub>Drop, paste, or choose an image. No mandatory subject selection. No forced white border.</sub></td>
    <td width="33%"><b>Create text stickers</b><br><sub>Choose a font style, text color, transparent background, and optional outline.</sub></td>
    <td width="33%"><b>Keep your library organized</b><br><sub>View your stickers, drag to reorder, or remove one with confirmation and a backup.</sub></td>
  </tr>
</table>

**Not another app-drawer sticker pack.** Sticker Import writes to the existing
Personal Stickers library on your Mac, using Apple's Core Data model. You do not
need to select a person, pet, or object first.

## Get started

**1 · Clone and build**

```sh
git clone https://github.com/kbdevs/imessage-stickers-macos.git
cd imessage-stickers-macos
./build.sh
open "Sticker Import.app"
```

**2 · Grant access once**

When prompted, drag Sticker Import into **System Settings → Privacy & Security →
Full Disk Access**. This permission lets the app read and update your private
Personal Stickers store. See [why it is needed](docs/architecture.md#permissions-and-process-lifecycle).

**3 · Make your first sticker**

- **Import** — drop or paste an image, then choose **Add Sticker**.
- **Create** — type text, choose its style, then choose **Add to Library**.
- **Library** — drag stickers into your preferred order, then choose **Save Order**.

> [!IMPORTANT]
> **Back up before experimenting.** This project modifies a private Apple data
> store; it is not an Apple-supported public API. The app automatically creates a
> timestamped backup before every write. Keep that backup.
>
> Tested on **macOS 27.0 (26A425)** with the `Stickers-25A1` model. Copied-store
> tests cover image/text insertion, history, library ordering, deletion, and
> SQLite integrity. Cross-device delivery to iPhone through iCloud (`stickersd`'s
> normal CloudKit export) has been manually verified on the tested setup, though
> Apple's private sync behavior is not guaranteed across OS versions and is not
> exercised by `./test.sh`.
>
> For live writes, the app terminates Messages and `stickersd`, saves, then asks
> `stickersd` to restart and relaunches Messages if it was open. Save your
> Messages drafts first. [Read the full safety details](SECURITY.md).

## A small, focused workflow

| I want to… | Do this |
| --- | --- |
| Use a complete image | **Import** → drop/paste → **Add Sticker** |
| Turn a phrase into a sticker | **Create** → type → customize → **Add to Library** |
| Change sticker order | **Library** → drag → **Save Order** or `⌘S` |
| Remove a sticker | **Library** → remove → confirm the backup |
| Find the latest backup | Choose the folder icon after a write |
| Use the terminal instead | [Command-line usage](docs/architecture.md#command-line) |

<details>
<summary><b>Keyboard shortcuts</b></summary>

| Action | Shortcut |
| --- | --- |
| Open an image | `⌘O` |
| Paste an image | `⌘V` |
| Import / Create / Library | `⌘1` / `⌘2` / `⌘3` |
| Refresh Library | `⌘R` |
| Save sticker order | `⌘S` |
| Add an imported image | `↩` |
| Add a text sticker | `⌘↩` |
| Clear an image selection | `Esc` |

</details>

## Safety, not mystery

- **Automatic backups** live in `~/Library/Application Support/StickerImport/Backups/`.
- **No direct CloudKit writes.** Saves use Apple's Core Data persistent history;
  `stickersd` owns its normal sync machinery.
- **No private iMessage database edits.** The target is the Personal Stickers
  store, not your message history.
- **Tests use a temporary copy** of the sticker store, never the live database.
- **Source-built and inspectable.** There is no prebuilt download or silent
  background installer.

Read [Architecture & implementation](docs/architecture.md) for the storage
schema, encoding pipeline, lifecycle behavior, and CLI.

## Build & contribute

Requires an **Apple Silicon Mac**, macOS 15 or newer, and Xcode's Swift compiler.
The build uses the pinned, MIT-licensed [`kbdevs/permissions`](https://github.com/kbdevs/permissions)
package for the Full Disk Access prompt and selects a stable signing identity
when available so macOS permission survives rebuilds.

```sh
./test.sh     # isolated copied-store test; no live sticker changes
./build.sh    # compile and sign the app
```

New here? Start with [Contributing](CONTRIBUTING.md). Please do not attach
personal sticker databases or screenshots of private stickers to public issues.

## License

[MIT](LICENSE) · Not affiliated with or endorsed by Apple.
Apple, Messages, iCloud, macOS, and Personal Stickers are trademarks of Apple Inc.
