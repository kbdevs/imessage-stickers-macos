"""Snapshot an already-loaded system framework for static analysis (read-only)."""
import ctypes
import struct
import sys

path, output = sys.argv[1:]
lib = ctypes.CDLL(None)
lib.dlopen.argtypes = [ctypes.c_char_p, ctypes.c_int]
lib.dlopen.restype = ctypes.c_void_p
lib._dyld_image_count.restype = ctypes.c_uint32
lib._dyld_get_image_name.argtypes = [ctypes.c_uint32]
lib._dyld_get_image_name.restype = ctypes.c_char_p
lib._dyld_get_image_header.argtypes = [ctypes.c_uint32]
lib._dyld_get_image_header.restype = ctypes.c_void_p
lib._dyld_get_image_vmaddr_slide.argtypes = [ctypes.c_uint32]
lib._dyld_get_image_vmaddr_slide.restype = ctypes.c_int64
image = path.encode()
if not lib.dlopen(image, 1):
    raise SystemExit("dlopen failed")
for i in range(lib._dyld_image_count()):
    if lib._dyld_get_image_name(i) == image:
        header = lib._dyld_get_image_header(i)
        slide = lib._dyld_get_image_vmaddr_slide(i)
        break
else:
    raise SystemExit("image not loaded")

ncmds, sizeofcmds = struct.unpack("<II", ctypes.string_at(header + 16, 8))
image_base = header - slide
commands = bytearray(ctypes.string_at(header + 32, sizeofcmds))
offset = 0
for _ in range(ncmds):
    cmd, size = struct.unpack_from("<II", commands, offset)
    if cmd == 0x19:
        name, address, length = struct.unpack_from("<16sQQ", commands, offset + 8)
        if name.rstrip(b"\0") == b"__TEXT":
            text = ctypes.string_at(header, length)
            segment = bytearray(commands[offset:offset + size])
            for section in range(72, len(segment), 80):
                struct.pack_into("<I", segment, section + 48, 0)
            header_bytes = bytearray(ctypes.string_at(header, 32))
            struct.pack_into("<IIII", header_bytes, 16, 0, 0, 0x85, 0)
            segment = bytearray(72)
            struct.pack_into("<II", segment, 0, 0x19, 32 + 80)
            struct.pack_into("<16sQQQQIIII", segment, 8,
                             b"__TEXT", 0, len(text), 112, len(text), 7, 7, 1, 0)
            section = struct.pack("<16s16sQQIIIIIIII", b"__text", b"__TEXT", 0, len(text),
                                  112, 2, 0, 0, 0x80000400, 0, 0, 0)
            with open(output, "wb") as f:
                f.write(header_bytes)
                f.write(segment)
                f.write(section)
                f.write(text)
            print(output, len(text), "bytes of __TEXT")
            break
    offset += size
else:
    raise SystemExit("__TEXT not found")
