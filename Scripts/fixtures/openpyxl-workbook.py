"""Openpyxl.xlsx: a workbook as openpyxl saves it when lxml is installed. The namespaces of docProps/core.xml are then
declared on the elements that use them, not on the root as Office does. The people and the company are made up.

Needs openpyxl and lxml.
"""
import datetime
import os
import zipfile

import openpyxl
from openpyxl.packaging.custom import StringProperty
from openpyxl.writer.excel import ExcelWriter

FX = os.path.join(os.path.dirname(__file__), "../../Tests/MetadataKitTests/Fixtures/")

if not openpyxl.LXML:
    raise SystemExit("Without lxml, openpyxl declares the namespaces on the root. Install lxml first.")

workbook = openpyxl.Workbook()
workbook.active.append(["Paper", 3])
workbook.properties.title = "Sample orders"
workbook.properties.creator = "Avery Example"
workbook.properties.lastModifiedBy = "Blake Sample"
workbook.properties.created = datetime.datetime(2024, 3, 5, 9, 30, 15)
workbook.properties.modified = datetime.datetime(2024, 3, 6, 10, 45, 30)
workbook.custom_doc_props.append(StringProperty(name="Client", value="Example Ltd"))
# Workbook.save does the same, but first sets the modification date to now.
ExcelWriter(workbook, zipfile.ZipFile(FX + "Openpyxl.xlsx", "w", zipfile.ZIP_DEFLATED)).save()
