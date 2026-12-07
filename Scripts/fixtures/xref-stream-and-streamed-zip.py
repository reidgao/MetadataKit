# Regenerates XRefStream.pdf (compressed cross-reference stream with a PNG predictor, Info inside
# an object stream) and Streamed.docx (every entry written with a data descriptor).
import io, os, zipfile, zlib

FX = os.path.join(os.path.dirname(__file__), "../../Tests/MetadataKitTests/Fixtures/")

out = bytearray(b"%PDF-1.5\n%\xe2\xe3\xcf\xd3\n")
offsets = {}
def obj(num, body):
    offsets[num] = len(out)
    out.extend(f"{num} 0 obj\n".encode() + body + b"\nendobj\n")
obj(1, b"<</Type/Catalog/Pages 2 0 R>>")
obj(2, b"<</Type/Pages/Kids[3 0 R]/Count 1>>")
obj(3, b"<</Type/Page/Parent 2 0 R/MediaBox[0 0 200 200]/Contents 4 0 R>>")
content = b"BT /F1 12 Tf ET"
obj(4, b"<</Length %d>>stream\n" % len(content) + content + b"\nendstream")
info = b"<</Title(Stream Title)/Author(Jane Roe)/Producer(Test Producer)/CreationDate(D:20200102030405+08'00')/Custom#20Key(custom value)>>"
header = b"6 0 "
comp = zlib.compress(header + info)
obj(5, b"<</Type/ObjStm/N 1/First %d/Filter/FlateDecode/Length %d>>stream\n" % (len(header), len(comp)) + comp + b"\nendstream")
xoff = len(out)
rows = []
def row(t, a, b): rows.append(bytes([t]) + a.to_bytes(4, "big") + b.to_bytes(2, "big"))
row(0, 0, 65535)
for n in range(1, 6): row(1, offsets[n], 0)
row(2, 5, 0)
row(1, xoff, 0)
prev = bytes(7); pred = bytearray()
for r in rows:
    pred.append(2); pred.extend(bytes((r[i] - prev[i]) & 0xFF for i in range(7))); prev = r
xdata = zlib.compress(bytes(pred))
out.extend(b"7 0 obj\n<</Type/XRef/Size 8/W[1 4 2]/Root 1 0 R/Info 6 0 R/ID[<0123456789ABCDEF0123456789ABCDEF><0123456789ABCDEF0123456789ABCDEF>]/Filter/FlateDecode/DecodeParms<</Predictor 12/Columns 7>>/Length %d>>stream\n" % len(xdata) + xdata + b"\nendstream\nendobj\n")
out.extend(b"startxref\n%d\n%%%%EOF\n" % xoff)
open(FX + "XRefStream.pdf", "wb").write(out)

src = zipfile.ZipFile(FX + "OOXML.docx")
class Unseekable(io.RawIOBase):
    def __init__(self): self.buf = bytearray()
    def writable(self): return True
    def write(self, b): self.buf.extend(b); return len(b)
    def seekable(self): return False
u = Unseekable()
with zipfile.ZipFile(u, "w", zipfile.ZIP_DEFLATED) as z:
    for i in src.infolist():
        entry = zipfile.ZipInfo(i.filename, date_time=i.date_time)
        entry.compress_type = zipfile.ZIP_DEFLATED
        z.writestr(entry, src.read(i.filename))
open(FX + "Streamed.docx", "wb").write(u.buf)
