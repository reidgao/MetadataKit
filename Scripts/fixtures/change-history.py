"""Fixtures for change history: a PDF edited in an incremental update, and a Word file with tracked changes.

Edited.pdf, revision 1: page text "Invoice 42" / "Total: 1,000 USD", form field Amount = 1000, Title "Draft invoice".
Revision 2 replaces the page text total with 10,000, sets Amount to 10000, retitles it "Final invoice", saves it with
another producer, and adds a sticky note by Alice Wong.

Tracked.docx: "Payment total: 1,000 USD" with 1,000 replaced by 10,000 as a tracked change by Alice Wong, an inserted
sentence by Bob Li, a comment by Bob Li, and properties that reveal an e-mail address, a Windows account and a server.
"""
import os
import zipfile

FX = os.path.join(os.path.dirname(__file__), "../../Tests/MetadataKitTests/Fixtures/")


def stream(content: bytes) -> bytes:
    return b"<</Length %d>>stream\n" % len(content) + content + b"\nendstream"


def page_text(total: str) -> bytes:
    return stream(b"BT /F1 12 Tf 20 160 Td (Invoice 42) Tj 0 -20 Td (Total: " + total.encode() + b" USD) Tj ET")


def edited_pdf() -> bytes:
    objects = {
        1: b"<</Type/Catalog/Pages 2 0 R/AcroForm<</Fields[7 0 R]/NeedAppearances true>>>>",
        2: b"<</Type/Pages/Kids[3 0 R]/Count 1>>",
        3: b"<</Type/Page/Parent 2 0 R/MediaBox[0 0 200 200]/Contents 5 0 R"
           b"/Resources<</Font<</F1 6 0 R>>>>/Annots[7 0 R]>>",
        4: b"<</Title(Draft invoice)/Author(Jane Roe)/Producer(Writer 1.0)/CreationDate(D:20240301090000Z)>>",
        5: page_text("1,000"),
        6: b"<</Type/Font/Subtype/Type1/BaseFont/Helvetica>>",
        7: b"<</Type/Annot/Subtype/Widget/FT/Tx/T(Amount)/V(1000)/Rect[20 40 120 60]/P 3 0 R/DA(/F1 10 Tf 0 g)>>",
    }
    out = bytearray(b"%PDF-1.6\n")
    offsets = {}
    for n in sorted(objects):
        offsets[n] = len(out)
        out += b"%d 0 obj\n" % n + objects[n] + b"\nendobj\n"
    size = max(objects) + 1
    xref = len(out)
    out += b"xref\n0 %d\n0000000000 65535 f \n" % size
    for n in range(1, size):
        out += b"%010d 00000 n \n" % offsets[n]
    out += b"trailer\n<</Size %d/Root 1 0 R/Info 4 0 R>>\n" % size
    out += b"startxref\n%d\n%%%%EOF\n" % xref

    update = {
        3: b"<</Type/Page/Parent 2 0 R/MediaBox[0 0 200 200]/Contents 8 0 R"
           b"/Resources<</Font<</F1 6 0 R>>>>/Annots[7 0 R 10 0 R]>>",
        7: b"<</Type/Annot/Subtype/Widget/FT/Tx/T(Amount)/V(10000)/Rect[20 40 120 60]/P 3 0 R/DA(/F1 10 Tf 0 g)>>",
        8: page_text("10,000"),
        9: b"<</Title(Final invoice)/Author(Jane Roe)/Producer(Acrobat 24.1)/CreationDate(D:20240301090000Z)"
           b"/ModDate(D:20240305143000Z)>>",
        10: b"<</Type/Annot/Subtype/Text/Rect[150 150 170 170]/P 3 0 R/T(Alice Wong)/Contents(Changed per phone call)"
            b"/M(D:20240305142900Z)>>",
    }
    offsets = {}
    for n in sorted(update):
        offsets[n] = len(out)
        out += b"%d 0 obj\n" % n + update[n] + b"\nendobj\n"
    prev = xref
    xref = len(out)
    out += b"xref\n"
    for n in sorted(offsets):
        out += b"%d 1\n%010d 00000 n \n" % (n, offsets[n])
    out += b"trailer\n<</Size 11/Root 1 0 R/Info 9 0 R/Prev %d>>\nstartxref\n%d\n%%%%EOF\n" % (prev, xref)
    return bytes(out)


W = 'xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main"'

DOCUMENT = f"""<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<w:document {W}><w:body>
<w:p><w:r><w:t xml:space="preserve">Payment total: </w:t></w:r>
<w:del w:id="1" w:author="Alice Wong" w:date="2024-03-05T14:30:00Z"><w:r><w:delText>1,000</w:delText></w:r></w:del>
<w:ins w:id="2" w:author="Alice Wong" w:date="2024-03-05T14:30:00Z"><w:r><w:t>10,000</w:t></w:r></w:ins>
<w:r><w:t xml:space="preserve"> USD</w:t></w:r></w:p>
<w:p><w:commentRangeStart w:id="0"/><w:r><w:t>Due within 30 days.</w:t></w:r><w:commentRangeEnd w:id="0"/>
<w:r><w:commentReference w:id="0"/></w:r>
<w:ins w:id="3" w:author="Bob Li" w:date="2024-03-06T09:15:00Z"><w:r><w:t xml:space="preserve"> Late fees apply.</w:t></w:r></w:ins></w:p>
</w:body></w:document>"""

COMMENTS = f"""<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<w:comments {W}><w:comment w:id="0" w:author="Bob Li" w:initials="BL" w:date="2024-03-06T09:10:00Z">
<w:p><w:r><w:t>Legal wants 15 days, not 30.</w:t></w:r></w:p></w:comment></w:comments>"""

CORE = """<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<cp:coreProperties xmlns:cp="http://schemas.openxmlformats.org/package/2006/metadata/core-properties"
 xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:dcterms="http://purl.org/dc/terms/"
 xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">
<dc:title>Invoice 42</dc:title><dc:creator>Jane Roe</dc:creator><cp:lastModifiedBy>Bob Li</cp:lastModifiedBy>
<cp:revision>7</cp:revision>
<dcterms:created xsi:type="dcterms:W3CDTF">2024-03-01T09:00:00Z</dcterms:created>
<dcterms:modified xsi:type="dcterms:W3CDTF">2024-03-06T09:20:00Z</dcterms:modified>
</cp:coreProperties>"""

APP = """<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Properties xmlns="http://schemas.openxmlformats.org/officeDocument/2006/extended-properties">
<Template>C:\\Users\\jroe\\AppData\\Roaming\\Microsoft\\Templates\\Invoice.dotm</Template>
<Application>Microsoft Office Word</Application><Company>Example Corp</Company>
<HyperlinkBase>\\\\finance-srv\\invoices\\2024\\</HyperlinkBase></Properties>"""

CUSTOM = """<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Properties xmlns="http://schemas.openxmlformats.org/officeDocument/2006/custom-properties"
 xmlns:vt="http://schemas.openxmlformats.org/officeDocument/2006/docPropsVTypes">
<property fmtid="{D5CDD505-2E9C-101B-9397-08002B2CF9AE}" pid="2" name="Contact"><vt:lpwstr>jane.roe@example.com, +1 415 555 0172</vt:lpwstr></property>
</Properties>"""

CONTENT_TYPES = """<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">
<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>
<Default Extension="xml" ContentType="application/xml"/>
<Override PartName="/word/document.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"/>
<Override PartName="/word/comments.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.comments+xml"/>
<Override PartName="/docProps/core.xml" ContentType="application/vnd.openxmlformats-package.core-properties+xml"/>
<Override PartName="/docProps/app.xml" ContentType="application/vnd.openxmlformats-officedocument.extended-properties+xml"/>
<Override PartName="/docProps/custom.xml" ContentType="application/vnd.openxmlformats-officedocument.custom-properties+xml"/>
</Types>"""

RELS = """<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="word/document.xml"/>
<Relationship Id="rId2" Type="http://schemas.openxmlformats.org/package/2006/relationships/metadata/core-properties" Target="docProps/core.xml"/>
<Relationship Id="rId3" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/extended-properties" Target="docProps/app.xml"/>
<Relationship Id="rId4" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/custom-properties" Target="docProps/custom.xml"/>
</Relationships>"""

DOC_RELS = """<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/comments" Target="comments.xml"/>
</Relationships>"""


def tracked_docx(path: str) -> None:
    with zipfile.ZipFile(path, "w", zipfile.ZIP_DEFLATED) as z:
        for name, text in [("[Content_Types].xml", CONTENT_TYPES), ("_rels/.rels", RELS),
                           ("word/document.xml", DOCUMENT), ("word/_rels/document.xml.rels", DOC_RELS),
                           ("word/comments.xml", COMMENTS), ("docProps/core.xml", CORE),
                           ("docProps/app.xml", APP), ("docProps/custom.xml", CUSTOM)]:
            z.writestr(zipfile.ZipInfo(name, date_time=(2024, 3, 6, 9, 20, 0)), text)


open(FX + "Edited.pdf", "wb").write(edited_pdf())
tracked_docx(FX + "Tracked.docx")
