#!/bin/zsh
# Tests a synthetic image against a copied store; never writes the live library.
set -euo pipefail
root=${0:A:h}
work=$(mktemp -d /tmp/sticker-import-test.XXXXXX)
trap 'rm -rf "$work"' EXIT

xcrun swiftc -O "$root/StickerStore.swift" "$root/main.swift" -o "$work/sticker-import"
python3 -I "$root/research/make_test_image.py" "$work/input.png"
sqlite3 "$HOME/Library/Group Containers/com.apple.stickersd.group/Stickers/stickers.stickerdb" \
  "VACUUM INTO '$work/copy.stickerdb'"

original=$(sqlite3 "$work/copy.stickerdb" 'SELECT count(*) FROM ZMANAGEDSTICKER WHERE ZTYPE=1')
result=$("$work/sticker-import" --test "$work/input.png" "$work/copy.stickerdb" "$work/before-add.stickerdb")
print "$result"
uuid=${${(M)result:#*Sticker UUID: *}##*Sticker UUID: }
[[ $uuid =~ '^[0-9A-F]{8}(-[0-9A-F]{4}){3}-[0-9A-F]{12}$' ]]
[[ $(sqlite3 "$work/copy.stickerdb" "SELECT count(*) FROM ZMANAGEDREPRESENTATION r JOIN ZMANAGEDSTICKER s ON r.ZSTICKER=s.Z_PK WHERE s.ZIDENTIFIER=x'${uuid//-/}';") == 2 ]]
[[ $(sqlite3 "$work/copy.stickerdb" 'SELECT group_concat(ZCHANGETYPE) FROM (SELECT ZCHANGETYPE FROM ACHANGE ORDER BY Z_PK DESC LIMIT 3);') == '0,0,0' ]]

"$work/sticker-import" --test-remove "$uuid" "$work/copy.stickerdb" "$work/before-remove.stickerdb"
[[ $(sqlite3 "$work/copy.stickerdb" 'SELECT group_concat(ZCHANGETYPE) FROM (SELECT ZCHANGETYPE FROM ACHANGE ORDER BY Z_PK DESC LIMIT 3);') == '2,2,2' ]]
[[ $(sqlite3 "$work/copy.stickerdb" 'PRAGMA integrity_check;') == ok ]]
if "$work/sticker-import" --test "$work/input.png" "$HOME/Library/Group Containers/com.apple.stickersd.group/Stickers/stickers.stickerdb" "$work/unused.stickerdb" 2>/dev/null; then
  print 'Test-path guard failed' >&2
  exit 1
fi
# Also verify transparent text sticker rendering preserves alpha through HEIC/PNG encoding.
cat > "$work/test_text_sticker.swift" <<'SWIFT'
import AppKit
import CoreGraphics
import Foundation
import ImageIO

@main
struct TextStickerCheck {
    static func main() throws {
        let outPath = CommandLine.arguments[1]
        let spec = TextStickerSpec(
            text: "Bearish",
            fontStyle: .sans,
            textColor: RGBAColor(hex: 0xEF4444),
            outlineColor: RGBAColor(hex: 0x0A0A0A),
            outlineScale: 0.08
        )
        guard let rendered = TextStickerRenderer.render(spec) else {
            throw StickerError("TextStickerRenderer returned nil.")
        }
        guard rendered.pixelSize.width <= 900, rendered.pixelSize.height <= 900 else {
            throw StickerError("Rendered text sticker exceeds 900px: \(rendered.pixelSize)")
        }
        try rendered.pngData.write(to: URL(fileURLWithPath: outPath))

        let reps = try StickerStore.live().prepare(imageData: rendered.pngData)
        guard reps.count == 2 else { throw StickerError("Expected 2 representations.") }
        for rep in reps {
            guard let src = CGImageSourceCreateWithData(rep.data as CFData, nil),
                  let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
                throw StickerError("Could not decode encoded \(rep.uti).")
            }
            let cs = CGColorSpaceCreateDeviceRGB()
            guard let ctx = CGContext(data: nil, width: img.width, height: img.height,
                                      bitsPerComponent: 8, bytesPerRow: img.width * 4,
                                      space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
                  let data = ctx.data else {
                throw StickerError("Could not create verification context.")
            }
            ctx.draw(img, in: CGRect(x: 0, y: 0, width: img.width, height: img.height))
            let px = data.bindMemory(to: UInt8.self, capacity: img.width * img.height * 4)
            let cornerAlpha = px[3]
            guard cornerAlpha == 0 else {
                throw StickerError("Expected transparent corner in \(rep.uti), got alpha=\(cornerAlpha)")
            }
            var hasOpaque = false
            for i in stride(from: 3, to: img.width * img.height * 4, by: 4) {
                if px[i] > 200 { hasOpaque = true; break }
            }
            guard hasOpaque else {
                throw StickerError("Expected opaque text pixels in \(rep.uti).")
            }
        }
    }
}
SWIFT
xcrun swiftc -O "$root/TextStickerRenderer.swift" "$root/StickerStore.swift" "$work/test_text_sticker.swift" -o "$work/test-text-sticker"
"$work/test-text-sticker" "$work/bearish.png"
text_result=$("$work/sticker-import" --test "$work/bearish.png" "$work/copy.stickerdb" "$work/before-text-add.stickerdb")
text_uuid=${${(M)text_result:#*Sticker UUID: *}##*Sticker UUID: }
[[ $text_uuid =~ '^[0-9A-F]{8}(-[0-9A-F]{4}){3}-[0-9A-F]{12}$' ]]
"$work/sticker-import" --test-remove "$text_uuid" "$work/copy.stickerdb" "$work/before-text-remove.stickerdb" >/dev/null
# Verify drag-to-reorder (libraryIndex update + LIS minimal-diff + rebalance fallback) on the copied store.
cat > "$work/test_reorder.swift" <<'SWIFT'
import Foundation

@main
struct ReorderCheck {
    static func main() throws {
        // Pure unit checks for LIS minimal updates and tight-gap rebalancing.
        let singleMove = StickerStore.computeReorderedIndices(current: [6144, 7168, 8192, 9216, 10240])
        precondition(singleMove == [6144, 7168, 8192, 9216, 10240], "Sorted sequence should remain unchanged")

        let movedLastToFirst = StickerStore.computeReorderedIndices(current: [10240, 6144, 7168, 8192, 9216])
        precondition(movedLastToFirst == [5120, 6144, 7168, 8192, 9216], "Expected single moved item before 6144 -> 5120, got \(movedLastToFirst)")

        let movedLastToMid = StickerStore.computeReorderedIndices(current: [6144, 7168, 10240, 8192, 9216])
        precondition(movedLastToMid == [6144, 7168, 7680, 8192, 9216], "Expected midpoint 7680, got \(movedLastToMid)")

        let tight = StickerStore.computeReorderedIndices(current: [100, 100, 101])
        precondition(tight == [1024, 2048, 3072], "Expected 1024-step rebalance on duplicate/tight indices, got \(tight)")

        // Core Data integration check on copied store.
        let dbURL = URL(fileURLWithPath: CommandLine.arguments[1])
        let store = StickerStore(database: dbURL, backupDirectory: dbURL.deletingLastPathComponent())
        let before = try store.library()
        if before.count >= 2 {
            var target = before.map(\.id)
            let last = target.removeLast()
            target.insert(last, at: 0)
            _ = try store.reorder(orderedIDs: target)
            let after = try store.library()
            precondition(after.map(\.id) == target, "Library readback order did not match reordered target")
            for i in 1..<after.count {
                precondition(after[i].libraryIndex < after[i - 1].libraryIndex, "libraryIndex not strictly decreasing (newest first)")
            }
        }
    }
}
SWIFT
xcrun swiftc -O "$root/StickerStore.swift" "$work/test_reorder.swift" -o "$work/test-reorder"
"$work/test-reorder" "$work/copy.stickerdb"
[[ $(sqlite3 "$work/copy.stickerdb" 'PRAGMA integrity_check;') == ok ]]
print 'PASS: insert, representations, transparent text stickers, reorder, insert/delete history, removal, integrity, and live-path guard.'
