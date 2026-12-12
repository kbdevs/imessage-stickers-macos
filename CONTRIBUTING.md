# Contributing

Thanks for improving Sticker Import. Keep changes focused, inspectable, and
safe to run against a real user's sticker library.

## Development setup

```sh
git clone https://github.com/kbdevs/imessage-stickers-macos.git
cd imessage-stickers-macos
git switch -c your-change
./test.sh
./build.sh
```

Requires Apple Silicon, macOS 15+, and Xcode's Swift compiler. `build.sh` pins
[`kbdevs/permissions`](https://github.com/kbdevs/permissions) to `0.1.2` for the
Full Disk Access prompt. Set `PERMISSIONS_PATH` to a local checkout instead of
downloading it. `SIGN_IDENTITY` can explicitly choose a signing identity.

## Ground rules

1. **Never use a real library as a test fixture.** Use `./test.sh`; it makes a
   temporary copy and removes it afterward.
2. **Back up before writes.** Keep the SQLite-consistent backup behavior and
   never silently overwrite an existing backup.
3. **Use the Core Data model.** Do not add raw SQLite row construction or direct
   CloudKit record injection to bypass the normal sync path.
4. **Do not change the compiled Apple model.** Refuse unsupported schemas rather
   than migrating a live store silently.
5. **Keep private data private.** No personal sticker screenshots, database
   dumps, API keys, signing keys, or credentials in commits or public issues.
6. **Document unverified behavior.** A copied-store test is not proof of
   cross-device iCloud sync or every Messages UI flow.

## Pull requests

Include:

- What changed and why.
- The `./test.sh` result for engine changes.
- A screenshot for visible UI changes, using synthetic/sample content.
- Compatibility and data-safety implications.
- A note if tests could not run, with the exact reason.

Keep the existing dark visual system (`#0F0F0E` base, green `#34C759` accent)
consistent. Prefer a small change over new abstractions. Update `README.md` when
the user-facing workflow changes and `docs/architecture.md` for implementation
changes.

## Useful places

- `App.swift` — SwiftUI workspaces, navigation, permissions, and interaction.
- `StickerStore.swift` — encoding, Core Data, backups, ordering, and daemon flow.
- `TextStickerRenderer.swift` — transparent text and outline rendering.
- `main.swift` — command-line fallback and isolated-test entry point.
- `test.sh` — synthetic copied-store verification.
- `research/` — read-only reverse-engineering helpers; not needed at runtime.

## Reporting an issue

Use the appropriate [issue template](.github/ISSUE_TEMPLATE/). Include macOS
version/build, hardware, app commit, expected and actual behavior, and a minimal
reproduction. Never include a complete personal sticker database.

By contributing, you agree that your contribution is licensed under the
[MIT License](LICENSE).
