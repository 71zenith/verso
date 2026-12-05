#!/usr/bin/env python3
"""Generate verso test fixtures in build/test_fixtures."""

import json
import shutil
import sqlite3
import struct
import subprocess
import tempfile
import wave
import zipfile
import zlib
from pathlib import Path

OUT_DIR = Path(__file__).resolve().parent.parent.parent / "build" / "test_fixtures"


def encode_png_rgba(width: int, height: int, pixels_rgba: bytes) -> bytes:
    def chunk(tag: bytes, data: bytes) -> bytes:
        crc = zlib.crc32(tag + data) & 0xFFFFFFFF
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", crc)

    ihdr = struct.pack(">IIBBBBB", width, height, 8, 6, 0, 0, 0)
    raw = bytearray()
    stride = width * 4
    for y in range(height):
        raw.append(0)
        raw.extend(pixels_rgba[y * stride : (y + 1) * stride])
    idat = zlib.compress(bytes(raw))
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr) + chunk(b"IDAT", idat) + chunk(b"IEND", b"")


def write_pdf(path: Path, objects: dict[int, bytes], title: str) -> None:
    buf = bytearray(b"%PDF-1.4\n%\xe2\xe3\xcf\xd3\n")
    offsets: dict[int, int] = {}
    for oid in sorted(objects):
        offsets[oid] = len(buf)
        buf.extend(f"{oid} 0 obj\n".encode("ascii"))
        buf.extend(objects[oid])
        buf.extend(b"\nendobj\n")

    xref_pos = len(buf)
    max_id = max(objects)
    buf.extend(f"xref\n0 {max_id + 1}\n".encode("ascii"))
    buf.extend(b"0000000000 65535 f \n")
    for oid in range(1, max_id + 1):
        # Object numbers need not be contiguous: emit a free entry for gaps.
        offset, kind = (offsets[oid], "n") if oid in offsets else (0, "f")
        buf.extend(f"{offset:010d} 00000 {kind} \n".encode("ascii"))

    buf.extend(
        (
            f"trailer\n<< /Size {max_id + 1} /Root 1 0 R "
            f"/Info << /Title ({title}) >> >>\n"
            f"startxref\n{xref_pos}\n%%EOF\n"
        ).encode("ascii")
    )
    path.write_bytes(buf)


def make_pdf(path: Path) -> None:
    def stream_obj(text_cmds: bytes) -> bytes:
        return (
            f"<< /Length {len(text_cmds)} >>\nstream\n".encode("ascii")
            + text_cmds
            + b"\nendstream"
        )

    objects: dict[int, bytes] = {
        1: b"<< /Type /Catalog /Pages 2 0 R /Outlines 4 0 R /PageLabels << /Nums [0 << /S /r >> 1 << /S /D >>] >> >>",
        2: b"<< /Type /Pages /Kids [7 0 R 8 0 R 9 0 R] /Count 3 >>",
        3: b"<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
        4: b"<< /Type /Outlines /First 5 0 R /Last 6 0 R /Count 2 >>",
        5: b"<< /Title (Chapter 1: Abstractions) /Parent 4 0 R /Next 6 0 R /Dest [7 0 R /Fit] >>",
        6: b"<< /Title (Chapter 2: Lambdas) /Parent 4 0 R /Prev 5 0 R /Dest [8 0 R /Fit] >>",
        7: (
            b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] "
            b"/Resources << /Font << /F1 3 0 R >> >> /Contents 10 0 R /Annots [13 0 R 14 0 R 15 0 R] >>"
        ),
        8: (
            b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] "
            b"/Resources << /Font << /F1 3 0 R >> >> /Contents 11 0 R >>"
        ),
        9: (
            b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] "
            b"/Resources << /Font << /F1 3 0 R >> >> /Contents 12 0 R >>"
        ),
        10: stream_obj(
            b"BT /F1 18 Tf 72 720 Td (Structure and Interpretation of Computer Programs) Tj "
            b"0 -30 Td /F1 12 Tf (Chapter 1 Building Abstractions with Procedures) Tj "
            b"0 -24 Td (Go to Chapter 2 or visit https://example.com) Tj "
            b"0 -24 Td (Alice said \"Hello World\" and Bob replied \"Lambda Calculus\" [1].) Tj ET"
        ),
        11: stream_obj(
            b"BT /F1 16 Tf 72 720 Td (Chapter 2 Functional Programming and Lambdas) Tj "
            b"0 -28 Td /F1 12 Tf ([1] Footnote definition explaining lexical closures.) Tj ET"
        ),
        12: stream_obj(
            b"BT /F1 16 Tf 72 720 Td (Chapter 3 Evaluators and Compilers) Tj "
            b"0 -24 Td /F1 12 Tf (Cross-line hyphen-) Tj "
            b"0 -18 Td (ated word check.) Tj ET"
        ),
        13: (
            b"<< /Type /Annot /Subtype /Link /Rect [72 650 180 676] "
            b"/Border [0 0 0] /Dest [8 0 R /Fit] >>"
        ),
        14: (
            b"<< /Type /Annot /Subtype /Link /Rect [200 650 380 676] "
            b"/Border [0 0 0] /A << /S /URI /URI (https://example.com/sicp) >> >>"
        ),
        15: (
            b"<< /Type /Annot /Subtype /Link /Rect [310 626 324 638] "
            b"/Border [0 0 0] /Dest [8 0 R /XYZ 72 720 0] >>"
        ),
    }
    write_pdf(path, objects, "SICP Sample")


def read_ppm_rgb(ppm_bytes: bytes):
    # Skip P6 magic, comments, width height, maxval
    pos = 0
    tokens = []
    while len(tokens) < 4:
        while pos < len(ppm_bytes) and chr(ppm_bytes[pos]).isspace():
            pos += 1
        if pos < len(ppm_bytes) and ppm_bytes[pos] == ord("#"):
            while pos < len(ppm_bytes) and ppm_bytes[pos] != ord("\n"):
                pos += 1
            continue
        start = pos
        while pos < len(ppm_bytes) and not chr(ppm_bytes[pos]).isspace():
            pos += 1
        tokens.append(ppm_bytes[start:pos].decode("ascii"))
    # The header and binary data may be separated by any run of whitespace.
    while pos < len(ppm_bytes) and chr(ppm_bytes[pos]).isspace():
        pos += 1
    w, h = int(tokens[1]), int(tokens[2])
    return w, h, ppm_bytes[pos : pos + w * h * 3]


def make_ocr_fixtures(png_path: Path, pdf_path: Path) -> None:
    with tempfile.TemporaryDirectory() as td:
        tmp_dir = Path(td)
        vec_pdf = tmp_dir / "vec.pdf"
        content_src = b"BT /F1 36 Tf 36 80 Td (VERSO OCR TEST) Tj ET"
        vec_objs: dict[int, bytes] = {
            1: b"<< /Type /Catalog /Pages 2 0 R >>",
            2: b"<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
            3: b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 420 160] /Resources << /Font << /F1 4 0 R >> >> /Contents 5 0 R >>",
            4: b"<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
            5: f"<< /Length {len(content_src)} >>\nstream\n".encode("ascii") + content_src + b"\nendstream",
        }
        write_pdf(vec_pdf, vec_objs, "Vector OCR Source")

        out_png = tmp_dir / "out.png"
        out_ppm = tmp_dir / "out.ppm"
        subprocess.run(["mutool", "draw", "-q", "-r", "200", "-o", str(out_png), str(vec_pdf)], check=True)
        subprocess.run(["mutool", "draw", "-q", "-r", "200", "-F", "ppm", "-o", str(out_ppm), str(vec_pdf)], check=True)
        shutil.copyfile(out_png, png_path)
        w, h, rgb = read_ppm_rgb(out_ppm.read_bytes())

    # Image-only PDF page containing zero text operators (forces true Tesseract OCR)
    compressed = zlib.compress(rgb)
    img_obj = (
        f"<< /Type /XObject /Subtype /Image /Width {w} /Height {h} "
        f"/ColorSpace /DeviceRGB /BitsPerComponent 8 /Filter /FlateDecode "
        f"/Length {len(compressed)} >>\nstream\n".encode("ascii")
        + compressed
        + b"\nendstream"
    )
    draw_w = 520
    draw_h = int(draw_w * h / max(1, w))
    content = f"q {draw_w} 0 0 {draw_h} 40 520 cm /Im1 Do Q\n".encode("ascii")
    content_obj = (
        f"<< /Length {len(content)} >>\nstream\n".encode("ascii") + content + b"\nendstream"
    )
    objects: dict[int, bytes] = {
        1: b"<< /Type /Catalog /Pages 2 0 R >>",
        2: b"<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        3: b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << /XObject << /Im1 4 0 R >> >> /Contents 5 0 R >>",
        4: img_obj,
        5: content_obj,
    }
    write_pdf(pdf_path, objects, "Scanned OCR Sample")


def make_epub(path: Path) -> None:
    container_xml = (
        '<?xml version="1.0"?>\n'
        '<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">\n'
        '  <rootfiles>\n'
        '    <rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/>\n'
        '  </rootfiles>\n'
        '</container>\n'
    )
    content_opf = (
        '<?xml version="1.0" encoding="utf-8"?>\n'
        '<package xmlns="http://www.idpf.org/2007/opf" unique-identifier="uid" version="2.0">\n'
        '  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">\n'
        '    <dc:title>Sample Reflowable EPUB</dc:title>\n'
        '    <dc:language>en</dc:language>\n'
        '    <dc:identifier id="uid">urn:uuid:12345678-1234-1234-1234-123456789012</dc:identifier>\n'
        '  </metadata>\n'
        '  <manifest>\n'
        '    <item id="ch1" href="chapter1.xhtml" media-type="application/xhtml+xml"/>\n'
        '  </manifest>\n'
        '  <spine>\n'
        '    <itemref idref="ch1"/>\n'
        '  </spine>\n'
        '</package>\n'
    )
    chapter1 = (
        '<?xml version="1.0" encoding="utf-8"?>\n'
        '<html xmlns="http://www.w3.org/1999/xhtml">\n'
        '<head><title>Chapter 1</title></head>\n'
        '<body>\n'
        '  <h1>Reflowable Book Title</h1>\n'
        '  <p>She remarked "EPUB reflow works smoothly" in chapter one.</p>\n'
        + "".join(
            f'  <p>Paragraph {i}: verso tests EPUB layout and CSS reflow with MuPDF.</p>\n'
            for i in range(1, 80)
        )
        + '</body>\n</html>\n'
    )
    with zipfile.ZipFile(path, "w") as zf:
        zf.writestr("mimetype", "application/epub+zip", compress_type=zipfile.ZIP_STORED)
        zf.writestr("META-INF/container.xml", container_xml, compress_type=zipfile.ZIP_DEFLATED)
        zf.writestr("OEBPS/content.opf", content_opf, compress_type=zipfile.ZIP_DEFLATED)
        zf.writestr("OEBPS/chapter1.xhtml", chapter1, compress_type=zipfile.ZIP_DEFLATED)


def make_zip(path: Path) -> None:
    with zipfile.ZipFile(path, "w", compression=zipfile.ZIP_DEFLATED) as zf:
        zf.writestr("hello.txt", "hello from zip")
        zf.writestr("meta/info.json", '{"ok":true}')


def make_yomitan_zip(path: Path) -> None:
    index_json = {"title": "Verso Test Dict", "format": 3, "revision": "1.0"}
    term_bank = [
        ["猫", "ねこ", "n", "", 100, ["cat", "feline"]],
        ["食べる", "たべる", "v1", "v1", 90, ["to eat"]],
        ["computer", "", "n", "", 100, ["electronic machine for processing data"]],
        ["run", "", "v", "", 95, ["move swiftly on foot", "execute a program"]],
        ["city", "", "n", "", 90, ["large urban settlement"]],
    ]
    meta_bank = [
        ["猫", "pitch", {"reading": "ねこ", "pitches": [{"position": 1}]}],
    ]
    with zipfile.ZipFile(path, "w", compression=zipfile.ZIP_DEFLATED) as zf:
        zf.writestr("index.json", json.dumps(index_json, ensure_ascii=False))
        zf.writestr("term_bank_1.json", json.dumps(term_bank, ensure_ascii=False))
        zf.writestr("term_meta_bank_1.json", json.dumps(meta_bank, ensure_ascii=False))


def make_png_bytes(width: int = 16, height: int = 16, accent: int = 234) -> bytes:
    raw = bytearray()
    for y in range(height):
        for x in range(width):
            v = accent if (x + y) % 2 == 0 else 46
            raw.extend((v, v, v, 255))
    return encode_png_rgba(width, height, bytes(raw))


def make_png(path: Path, width: int = 16, height: int = 16) -> None:
    path.write_bytes(make_png_bytes(width, height))


def make_cbz(path: Path) -> None:
    # Distinct widths + out-of-order names to prove natural numeric sorting (1 < 2 < 10)
    with zipfile.ZipFile(path, "w", compression=zipfile.ZIP_DEFLATED) as zf:
        zf.writestr("comic/page10.png", make_png_bytes(240, 320, 180))
        zf.writestr("comic/page2.png", make_png_bytes(220, 310, 210))
        zf.writestr("comic/page1.png", make_png_bytes(200, 300, 240))
        zf.writestr("__MACOSX/comic/._page1.png", b"mac-junk")
        zf.writestr("comic/notes.txt", b"ignored non-image entry")


def make_encrypted_pdf(src_pdf: Path, out_pdf: Path) -> None:
    subprocess.run(
        [
            "mutool",
            "clean",
            "-E",
            "aes-256",
            "-U",
            "verso123",
            "-O",
            "verso123",
            str(src_pdf),
            str(out_pdf),
        ],
        check=True,
    )


def make_calibre_mock(cal_dir: Path, sample_pdf: Path) -> None:
    cal_dir.mkdir(parents=True, exist_ok=True)
    rel_dir = "Gerald Abelson/Mock Calibre SICP (1)"
    book_dir = cal_dir / rel_dir
    book_dir.mkdir(parents=True, exist_ok=True)
    book_file = book_dir / "Mock Calibre SICP.pdf"
    book_file.write_bytes(sample_pdf.read_bytes())
    make_png(book_dir / "cover.jpg", 32, 48)

    db_path = cal_dir / "metadata.db"
    if db_path.exists():
        db_path.unlink()
    conn = sqlite3.connect(db_path)
    cur = conn.cursor()
    cur.executescript(
        """
        CREATE TABLE books (
            id INTEGER PRIMARY KEY,
            title TEXT NOT NULL,
            path TEXT NOT NULL,
            has_cover INTEGER DEFAULT 0,
            last_modified TEXT DEFAULT ''
        );
        CREATE TABLE authors (id INTEGER PRIMARY KEY, name TEXT NOT NULL);
        CREATE TABLE books_authors_link (id INTEGER PRIMARY KEY, book INTEGER NOT NULL, author INTEGER NOT NULL);
        CREATE TABLE series (id INTEGER PRIMARY KEY, name TEXT NOT NULL);
        CREATE TABLE books_series_link (id INTEGER PRIMARY KEY, book INTEGER NOT NULL, series INTEGER NOT NULL);
        CREATE TABLE tags (id INTEGER PRIMARY KEY, name TEXT NOT NULL);
        CREATE TABLE books_tags_link (id INTEGER PRIMARY KEY, book INTEGER NOT NULL, tag INTEGER NOT NULL);
        CREATE TABLE data (id INTEGER PRIMARY KEY, book INTEGER NOT NULL, format TEXT NOT NULL, name TEXT NOT NULL);
        """
    )
    cur.execute(
        "INSERT INTO books(id, title, path, has_cover, last_modified) VALUES(1, 'Mock Calibre SICP', ?, 1, '2026-01-01');",
        (rel_dir,),
    )
    cur.execute("INSERT INTO authors(id, name) VALUES(1, 'Gerald Abelson');")
    cur.execute("INSERT INTO books_authors_link(id, book, author) VALUES(1, 1, 1);")
    cur.execute("INSERT INTO series(id, name) VALUES(1, 'MIT Classics');")
    cur.execute("INSERT INTO books_series_link(id, book, series) VALUES(1, 1, 1);")
    cur.execute("INSERT INTO tags(id, name) VALUES(1, 'lisp'), (2, 'cs');")
    cur.execute("INSERT INTO books_tags_link(id, book, tag) VALUES(1, 1, 1), (2, 1, 2);")
    cur.execute("INSERT INTO data(id, book, format, name) VALUES(1, 1, 'PDF', 'Mock Calibre SICP');")
    conn.commit()
    conn.close()


def make_silent_wav(path: Path, duration_ms: int = 1000, sample_rate: int = 16000) -> None:
    n_frames = int(sample_rate * duration_ms / 1000)
    with wave.open(str(path), "wb") as wf:
        wf.setnchannels(1)
        wf.setsampwidth(2)
        wf.setframerate(sample_rate)
        wf.writeframes(b"\x00\x00" * n_frames)


def main() -> None:
    OUT_DIR.mkdir(parents=True, exist_ok=True)
    sample_pdf = OUT_DIR / "sample.pdf"
    make_pdf(sample_pdf)
    make_encrypted_pdf(sample_pdf, OUT_DIR / "encrypted.pdf")
    make_epub(OUT_DIR / "sample.epub")
    make_cbz(OUT_DIR / "sample.cbz")
    make_zip(OUT_DIR / "sample.zip")
    make_png(OUT_DIR / "sample.png")
    make_silent_wav(OUT_DIR / "silent_1s.wav")
    make_ocr_fixtures(OUT_DIR / "ocr_sample.png", OUT_DIR / "ocr_sample.pdf")
    make_yomitan_zip(OUT_DIR / "yomitan_sample.zip")
    make_calibre_mock(OUT_DIR / "calibre_mock", sample_pdf)
    print(f"Generated verso test fixtures in {OUT_DIR}")


if __name__ == "__main__":
    main()
