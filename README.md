# MetadataKit

A Swift package that reads and edits file metadata on macOS without touching anything else in the file. It is the engine of [Metadata](https://meta.reidgao.com), a Mac app for viewing, editing and cleaning metadata.

- **Office** (`docx pptx xlsx …` and legacy `doc ppt xls`): every document property (standard, extended and custom, with their types) is read, edited, added and deleted by native Swift code. Read-only internals are reported too: Word editing-session counts, track-changes state, document protection and embedded media in OOXML; binary edit time, revision count, saved-by history and comment authors in MS-DOC.
- **PDF**: the Info dictionary is read and written natively, any key included. XMP is composed by ExifTool and placed natively.
- **Everything else** (images, audio, video, OpenDocument…): every tag [ExifTool](https://exiftool.org) can read, grouped by ExifTool group. A tag is editable only where ExifTool's own validation accepts that group and tag.
- **Every file**: created, modified and accessed dates, and extended attributes.

## Only metadata changes, and no trace of the edit

Saving never re-encodes content and never records that the file was edited.

- **OOXML**: only `docProps/core.xml`, `app.xml` and `custom.xml` (plus `_rels/.rels` and `[Content_Types].xml` when a part is added or removed) are rewritten, as text edits of the touched elements. Every other ZIP entry is copied byte for byte.
- **OLE** (`.doc .ppt .xls`): the property streams are edited in place inside the compound file. Other streams keep their sectors, and existing properties keep their code page and string types. Freed sectors are zeroed.
- **PDF**: the Info dictionary and XMP packet are rewritten in place when the new data fits, otherwise appended as a plain incremental update. Every superseded copy is blanked, including copies kept by earlier revisions and inside object streams, so previous values cannot be recovered. No tool name is written. Signed PDFs are read-only.
- **ExifTool formats**: if ExifTool changed the XMP toolkit string or left an IPTC digest out of date, the write is redone with those values restored. Groups that describe how a picture is encoded (ICC profile, JFIF…) are read-only.
- **Removal is confirmed**: the result is read back before it replaces the file, and a removed field that is still there is reported.
- **File system**: the new contents are written into the existing file, so its inode, Date Added, extended attributes, ACLs and creation date stay as they were, and its modification and access times are put back.

The test suite checks these guarantees on real files.

## Earlier versions and what a file gives away

- `ChangeHistory` reads what a file still records about its earlier versions: each incremental revision of a PDF compared with the one before (properties, page text, form values, comments), the tracked changes and comments of a Word document, and the comments, speaker notes and edit records (who edited the file, and when they last did) of a workbook or presentation.
- `HistoryCleaner` removes them: a PDF is rewritten as a single version holding only the objects it uses, and only after PDFKit reads the same pages, text and form values in the result. In a Word document, tracked changes are accepted and comments removed, with the tasks they assign and the pictures and other embedded files that only comments or deleted text used. Resolve tracked deletions of paragraph marks, table rows or cells and tracked cell merges in Word before cleaning. Otherwise the cleaner stops without writing the file. In a workbook or presentation, comments, their authors, speaker notes and edit records are removed. A shared workbook is no longer shared after that.
- `HiddenItem` lists hidden sheets, rows, columns, names and slides. They are never removed, because formulas and links may need them. Rows and columns are counted for each sheet when they hold something, rows hidden by a filter included. Names that Excel hides for its own use are left out.
- `SanitizationCertificate` compares a file before and after. `verifiedClean` is true only when nothing listed above is left and everything could be checked; otherwise `remaining` says what is left. Embedded files with comments or hidden content, drawings of comment boxes that can't be read, and PDFs with comments in their current version count as not fully checked.
- `Findings` lists what may be sensitive (location, people, devices and serial numbers, software, download source, edit history, embedded previews, unique IDs); `Details` finds exact values such as e-mail addresses, phone numbers, user-account paths and operating-system versions.
- `Explainer` writes grounded readings with Apple Intelligence (macOS 26) or a provider you configure (OpenAI, Anthropic, Gemini, OpenRouter, Kimi, Z.ai, or any OpenAI-compatible server). Every sentence must cite the fields it rests on, and `Grounding` drops sentences whose numbers or names those fields don't contain.

## Requirements

- macOS 15 or later.
- Xcode 27 or later to build, because `Explainer` uses FoundationModels APIs from the macOS 27 SDK. They are used only when available at run time (Apple Intelligence readings need macOS 26); an app that supports macOS 15 should weak-link the framework (`OTHER_LDFLAGS = -weak_framework FoundationModels`).
- ExifTool, which runs through the system `/usr/bin/perl`. This repository includes ExifTool 13.65 in `Vendor/exiftool`. It is not a package resource: an app ships its own copy and passes its path.

## Installation

```swift
dependencies: [
    .package(url: "https://github.com/reidgao/MetadataKit.git", branch: "main"),
],
targets: [
    .target(name: "YourApp", dependencies: ["MetadataKit"]),
]
```

## Usage

```swift
import MetadataKit

// Copy Vendor/exiftool into your app's resources as a folder named "exiftool".
let script = Bundle.main.url(forResource: "exiftool", withExtension: nil, subdirectory: "exiftool")!
let exiftool = ExifTool(script: script)
let file = URL(fileURLWithPath: "/path/to/report.pdf")

let sections = try await MetadataFile.load(file, exiftool: exiftool)
for section in sections {
    for field in section.fields {
        print(section.title, field.id.name, field.value, field.isEditable ? "" : "(read-only)")
    }
}

// Edit one field, delete another, and remove the earlier revisions the PDF still holds.
let stillThere = try await MetadataFile.save(file, Changes(
    edits: [FieldID(group: "PDF", name: "Title"): "Quarterly report"],
    deletions: [FieldID(group: "PDF", name: "Author")],
    removeHistory: true
), exiftool: exiftool)

let findings = Findings.analyze(sections)
let history = ChangeHistory.read(file)
```

Error messages (`MetadataError`) are localized in English, Simplified and Traditional Chinese, Japanese, Korean, German, French and Spanish.

## Tests

```sh
swift test
```

Live Apple Intelligence tests run only where the model is available and skip themselves elsewhere. Most fixtures are generated by the scripts in `Scripts/fixtures` (Python 3; `embedded-doc.py` needs `olefile`, `openpyxl-workbook.py` needs `openpyxl` and `lxml`). `ExifTool.jpg`, `FlashPix.ppt` and `OOXML.docx` come from ExifTool's test images.

## License

Copyright (C) 2026 reidgao. MetadataKit is free software under the GNU General Public License, version 3 only (GPL-3.0-only); see [LICENSE](LICENSE). If you distribute software that includes it, that software must be licensed under the GPL too. For other terms, write to metadata@reidgao.com.

ExifTool in `Vendor/exiftool` and the fixtures taken from it are under ExifTool's own license, the same terms as Perl itself. Contributions are welcome under the terms in [CONTRIBUTING.md](CONTRIBUTING.md).
