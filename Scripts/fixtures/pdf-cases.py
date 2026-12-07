import zlib
import os
FX = os.path.join(os.path.dirname(__file__), "../../Tests/MetadataKitTests/Fixtures/")
page = [b"<</Type/Catalog/Pages 2 0 R%s>>", b"<</Type/Pages/Kids[3 0 R]/Count 1>>", b"<</Type/Page/Parent 2 0 R/MediaBox[0 0 100 100]>>"]

def build(objects, trailer_extra, catalog_extra=b"", updates=()):
    out = bytearray(b"%PDF-1.4\n")
    offs = {}
    objs = {1: page[0] % catalog_extra, 2: page[1], 3: page[2]}
    objs.update(objects)
    for n in sorted(objs):
        offs[n] = len(out)
        out += b"%d 0 obj\n" % n + objs[n] + b"\nendobj\n"
    size = max(objs) + 1
    xref = len(out)
    out += b"xref\n0 %d\n0000000000 65535 f \n" % size
    for n in range(1, size):
        out += (b"%010d 00000 n \n" % offs[n]) if n in offs else b"0000000000 65535 f \n"
    out += b"trailer\n<</Size %d/Root 1 0 R%s>>\nstartxref\n%d\n%%%%EOF\n" % (size, trailer_extra, xref)
    prev = xref
    for upd_objs, upd_trailer in updates:
        noffs = {}
        for n in sorted(upd_objs):
            noffs[n] = len(out)
            out += b"%d 0 obj\n" % n + upd_objs[n] + b"\nendobj\n"
        size = max(size, max(upd_objs) + 1)
        xref = len(out)
        out += b"xref\n"
        for n in sorted(noffs):
            out += b"%d 1\n%010d 00000 n \n" % (n, noffs[n])
        out += b"trailer\n<</Size %d/Root 1 0 R%s/Prev %d>>\nstartxref\n%d\n%%%%EOF\n" % (size, upd_trailer, prev, xref)
        prev = xref
    return bytes(out)

open(FX + "Signed.pdf", "wb").write(build(
    {4: b"<</Title(Signed)>>", 5: b"<</Type/Sig/Filter/Adobe.PPKLite/ByteRange[0 100 200 300]/Contents<00>>>",
     6: b"<</FT/Sig/T(Sig1)/V 5 0 R>>"},
    b"/Info 4 0 R", b"/AcroForm<</Fields[6 0 R]/SigFlags 3>>"))
open(FX + "SharedRef.pdf", "wb").write(build(
    {4: b"<</Title 5 0 R/Subject 5 0 R/Author 6 0 R>>", 5: b"(Shared Value)", 6: b"(Private Author)"}, b"/Info 4 0 R"))
open(FX + "Revisions.pdf", "wb").write(build(
    {4: b"<</Author(Orphan Author)/Producer(First)>>"}, b"/Info 4 0 R",
    updates=[({5: b"<</Author(Middle Author)/Producer(Second)>>"}, b"/Info 5 0 R"),
             ({5: b"<</Author(Latest Author)/Producer(Third)>>"}, b"/Info 5 0 R")]))
open(FX + "DirectInfo.pdf", "wb").write(build({}, b"/Info<</Title(Direct Title)/Author(Direct Author)>>"))
bad = b"4 0 "
open(FX + "Malformed.pdf", "wb").write(build(
    {4: b"null", 5: b"<</Type/ObjStm/N -3/First 4/Length 6>>stream\n" + bad + b"()\nendstream"}, b"/Info 4 0 R"))
