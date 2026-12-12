"""Create a synthetic PNG; no personal photos or external files are used."""
import struct
import sys
import zlib

width, height = 1400, 900
row = bytes([255, 40, 60, 220]) * width
pixels = b"".join(b"\0" + row for _ in range(height))
def chunk(kind, data):
    return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))
png = b"\x89PNG\r\n\x1a\n"
png += chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 6, 0, 0, 0))
png += chunk(b"IDAT", zlib.compress(pixels))
png += chunk(b"IEND", b"")
with open(sys.argv[1], "wb") as f:
    f.write(png)
