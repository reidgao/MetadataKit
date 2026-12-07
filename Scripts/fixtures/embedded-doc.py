import struct, olefile
def propset(props):
    body = b""; entries = b""; off = 8 + 8 * len(props)
    for pid, vt, payload in props:
        raw = struct.pack("<I", vt) + payload
        raw += b"\0" * (-len(raw) % 4)
        entries += struct.pack("<II", pid, off); body += raw; off += len(raw)
    section = struct.pack("<II", 8 + len(entries) + len(body), len(props)) + entries + body
    fmtid = bytes.fromhex("e0859ff2f94f6810ab9108002b27b3d9")
    return struct.pack("<HHI", 0xFFFE, 0, 0x00020006) + b"\0" * 16 + struct.pack("<I", 1) + fmtid + struct.pack("<I", 48) + section
def lpstr(s):
    b = s.encode("cp1252") + b"\0"
    return struct.pack("<I", len(b)) + b
cp = struct.pack("<hH", 1252, 0)
real = propset([(1, 2, cp), (2, 0x1E, lpstr("Real Title")), (4, 0x1E, lpstr("Real Document Author"))])
emb = propset([(1, 2, cp), (4, 0x1E, lpstr("Embedded Object Author"))])
SEC = 512
mini = bytearray()
def put_mini(data):
    start = len(mini) // 64
    mini.extend(data + b"\0" * (-len(data) % 64))
    return start, (len(data) + 63) // 64
emb_start, emb_n = put_mini(emb)
real_start, real_n = put_mini(real)
minifat = [0xFFFFFFFF] * 128
for start, n in ((emb_start, emb_n), (real_start, real_n)):
    for k in range(n): minifat[start + k] = start + k + 1 if k < n - 1 else 0xFFFFFFFE
mini_sectors = (len(mini) + SEC - 1) // SEC
fat = [0xFFFFFFFF] * 128
fat[0] = 0xFFFFFFFD
fat[1] = 2; fat[2] = 0xFFFFFFFE
fat[3] = 0xFFFFFFFE
for k in range(mini_sectors): fat[4 + k] = 4 + k + 1 if k < mini_sectors - 1 else 0xFFFFFFFE
NONE = 0xFFFFFFFF
def entry(name, typ, left, right, child, start, size, color=1):
    n = (name + "\0").encode("utf-16-le") if name else b""
    e = n.ljust(64, b"\0") + struct.pack("<HBBIII", len(n), typ, color, left, right, child) + b"\0" * 36 + struct.pack("<IQ", start, size)
    assert len(e) == 128
    return e
dirs = [
    entry("Root Entry", 5, NONE, NONE, 1, 4, len(mini)),
    entry("ObjectPool", 1, NONE, 4, 2, 0, 0),
    entry("_1", 1, NONE, NONE, 3, 0, 0),
    entry("\x05SummaryInformation", 2, NONE, NONE, NONE, emb_start, len(emb)),
    entry("\x05SummaryInformation", 2, NONE, NONE, NONE, real_start, len(real)),
]
dirs += [entry("", 0, NONE, NONE, NONE, 0, 0, 0)] * (8 - len(dirs))
header = bytearray(512)
header[0:8] = bytes.fromhex("d0cf11e0a1b11ae1")
struct.pack_into("<HHHHH", header, 24, 0x3E, 3, 0xFFFE, 9, 6)
struct.pack_into("<I", header, 44, 1)
struct.pack_into("<I", header, 48, 1)
struct.pack_into("<I", header, 56, 4096)
struct.pack_into("<II", header, 60, 3, 1)
struct.pack_into("<II", header, 68, 0xFFFFFFFE, 0)
struct.pack_into("<109I", header, 76, *([0] + [0xFFFFFFFF] * 108))
out = bytes(header) + struct.pack("<128I", *fat) + b"".join(dirs) + struct.pack("<128I", *minifat) + bytes(mini) + b"\0" * (-len(mini) % SEC)
import os
path = os.path.join(os.path.dirname(__file__), "../../Tests/MetadataKitTests/Fixtures/Embedded.doc")
open(path, "wb").write(out)
o = olefile.OleFileIO(path)
print(o.listdir(), o.getproperties("\x05SummaryInformation")[4], o.getproperties("ObjectPool/_1/\x05SummaryInformation")[4])
