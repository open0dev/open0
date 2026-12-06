#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Writes bench/fixtures/report.pdf: three pages, each with a title. No dependencies."""
import pathlib

titles = ["Annual Lighthouse Review", "Notes on Tides", "Quarterly Harbor Survey"]
objects = ["<< /Type /Catalog /Pages 2 0 R >>",
           "<< /Type /Pages /Kids [%s] /Count %d >>" % (" ".join(f"{3 + i * 2} 0 R" for i in range(3)), 3)]
font = 3 + len(titles) * 2
for i, title in enumerate(titles):
    stream = f"BT /F1 28 Tf 72 700 Td ({title}) Tj ET BT /F1 12 Tf 72 660 Td (Page {i + 1}) Tj ET"
    objects.append(f"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents {4 + i * 2} 0 R "
                   f"/Resources << /Font << /F1 {font} 0 R >> >> >>")
    objects.append(f"<< /Length {len(stream)} >>\nstream\n{stream}\nendstream")
objects.append("<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>")

out = bytearray(b"%PDF-1.4\n")
offsets = []
for n, body in enumerate(objects, start=1):
    offsets.append(len(out))
    out += f"{n} 0 obj\n{body}\nendobj\n".encode()
xref = len(out)
out += f"xref\n0 {len(objects) + 1}\n0000000000 65535 f \n".encode()
out += "".join(f"{o:010d} 00000 n \n" for o in offsets).encode()
out += f"trailer\n<< /Size {len(objects) + 1} /Root 1 0 R >>\nstartxref\n{xref}\n%%EOF\n".encode()
path = pathlib.Path(__file__).parent / "fixtures" / "report.pdf"
path.write_bytes(out)
print(path)
