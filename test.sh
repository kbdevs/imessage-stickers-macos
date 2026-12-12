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
print 'PASS: insert, representations, insert/delete history, removal, integrity, and live-path guard.'
