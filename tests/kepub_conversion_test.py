"""Exercise the pinned Lua runtime and verify its output with independent ZIP/XML readers."""
import os
from pathlib import Path
import resource
import signal
import subprocess
import tempfile
from urllib.parse import unquote
import xml.etree.ElementTree as ET
from zipfile import ZIP_DEFLATED, ZipFile

SAMPLE = Path(__file__).parent / "fixtures/books/sample.epub"
OPF = "OEBPS/content.opf"
CHAPTER = "OEBPS/ch1.xhtml"
RUN = """
require("setupkoenv")
G_defaults = require("luadefaults"):open()
G_reader_settings = require("luasettings"):wrap({language="en"})
local converter = require("apps/bokopds/kepub_converter")
local dir = os.getenv("KO_HOME")
local direct = converter.validateFile(dir.."/in.epub")
assert(direct.ok == (os.getenv("EXPECT_VALID") == "1"), direct.error or "accepted invalid EPUB")
local last
local r = converter.convertFile(dir.."/in.epub", dir.."/out.epub", function(p) last = p.percent end)
assert(r.ok == (last == 100), "incorrect final progress")
if r.ok then assert(converter.validateFile(dir.."/out.epub").ok, "invalid output KEPUB") end
print(r.ok and "ok" or r.error)
"""


def convert(entries, expected="ok", limit=None, *, conversion_only=False):
    with ZipFile(source, "w", ZIP_DEFLATED) as book:
        for name, data in entries.items():
            book.writestr(name, data)
    run_conversion(expected, limit, conversion_only)


def run_conversion(expected="ok", limit=None, conversion_only=False):
    def limit_writes():
        signal.signal(signal.SIGXFSZ, signal.SIG_IGN)
        resource.setrlimit(resource.RLIMIT_FSIZE, (limit, limit))

    output.unlink(missing_ok=True)
    valid_input = expected == "ok" or conversion_only
    env = {**os.environ, "KO_HOME": folder, "LC_ALL": "C", "EXPECT_VALID": str(int(valid_input))}
    result = subprocess.run(["./luajit", "-e", RUN], env=env,
                            preexec_fn=limit_writes if limit else None,
                            check=True, stdout=subprocess.PIPE, text=True)
    message = result.stdout.splitlines()[-1]
    assert expected in message, (expected, message)
    assert output.exists() == (expected == "ok")
    if output.exists():
        with ZipFile(source) as original, ZipFile(output) as book:
            assert book.testzip() is None
            assert sorted(book.namelist()) == sorted(original.namelist())
            first = book.infolist()[0]
            assert first.filename == "mimetype" and first.compress_type == 0
            assert book.read("mimetype") == b"application/epub+zip"
        assert output.read_bytes()[28:30] == b"\0\0"


def reading_order(book):
    package = ET.fromstring(book.read(OPF))
    files = {item.attrib["id"]: "OEBPS/" + unquote(item.attrib["href"])
             for item in package.findall("./{*}manifest/{*}item")}
    return [files[item.attrib["idref"]] for item in package.findall("./{*}spine/{*}itemref")]


def check_book(filename):
    print(f"KEPUB conversion: {filename}", flush=True)
    source.write_bytes(SAMPLE.with_name(filename).read_bytes())
    run_conversion()
    with ZipFile(source) as original, ZipFile(output) as book:
        order = reading_order(book)
        assert order and order == reading_order(original) and set(order) <= set(book.namelist())
        spans = 0
        for name in book.namelist():
            if name.endswith((".html", ".htm", ".xhtml")):
                before = ET.fromstring(original.read(name)).find("{*}body")
                after = ET.fromstring(book.read(name)).find("{*}body")
                text = "".join(before.itertext())
                assert "".join(after.itertext()) == text, name
                ids = [el.attrib["id"] for el in after.findall('.//{*}span[@class="koboSpan"]')]
                assert ids or not text.strip(), name
                assert len(ids) == len(set(ids)), name
                spans += len(ids)
            elif name != OPF:
                assert original.read(name) == book.read(name), name
        assert spans > 0
        print(f"{filename}: {len(order)} reading-order entries, {spans} Kobo spans")


with tempfile.TemporaryDirectory() as folder:
    source, output = Path(folder) / "in.epub", Path(folder) / "out.epub"
    with ZipFile(SAMPLE) as sample:
        data = {name: sample.read(name) for name in sample.namelist()}

    # A literal percent escape in a ZIP name is escaped again in the manifest.
    chapter = data.pop(CHAPTER).replace(b"&mdash;", b"&#8212;")
    chapter = chapter.replace(b'alt="Cover"/>', b'alt="Cover"></img>')
    data["OEBPS/ch%201.xhtml"] = chapter
    data[OPF] = data[OPF].replace(b"ch1.xhtml", b"ch%25201.xhtml")
    convert(data)
    with ZipFile(output) as book:
        root = ET.fromstring(book.read("OEBPS/ch%201.xhtml"))
        assert root.find('.//{*}span[@class="koboSpan"]/{*}img') is not None
        assert book.read("OEBPS/cover.png") == data["OEBPS/cover.png"]

    size = output.stat().st_size
    convert(data, "File too large", size - 1, conversion_only=True)
    convert(data, limit=size)
    convert(data, limit=size + 1)
    convert({"index.html": b"<html/>"}, "mimetype")
    convert({k: v for k, v in data.items() if k != OPF}, "missing EPUB file")
    convert({k: v for k, v in data.items() if k != "OEBPS/ch2.xhtml"}, "missing EPUB file")
    convert({**data, OPF: data[OPF].replace(b'idref="ch1"', b'idref="unknown"')}, "unknown spine")
    convert({**data, "OEBPS/ch2.xhtml": b"<html><body></html>"}, "mismatched")
    for markup in (b"<script/>", b'<p onclick="">Test</p>', b"<iframe/>",
                   b'<a href="javascript:">Link</a>'):
        convert({**data, "OEBPS/ch2.xhtml": b"<html><body>" + markup + b"</body></html>"},
                "unsupported active")
    convert({**data, "OEBPS/asset.svg": b"<svg><script/></svg>"}, "unsupported active")
    convert({**data, OPF: data[OPF].replace(b'id="ch1"', b'id="ch1" properties="scripted"')},
            "unsupported scripted")
    convert({**data, "OEBPS/extra.js": b""}, "unsupported scripted")
    convert({**data, "OEBPS/ch2.xhtml": b"<html><body>" + b"x. " * 200000 + b"</body></html>"},
            "converted chapter too large", conversion_only=True)
    for delta in (-1, 0, 1):
        xml = b"<html><body></body></html>".ljust(2 * 1024**2 + delta)
        convert({**data, "OEBPS/ch2.xhtml": xml}, "invalid chapter size" if delta > 0 else "ok",
                conversion_only=True)
        binary = bytes(8 * 1024**2 + delta)
        convert({**data, "cover.jpg": binary}, "oversized ZIP entry" if delta > 0 else "ok")
        entries = {str(i): b"" for i in range(4096 + delta - len(data))}
        convert({**data, **entries}, "ZIP directory too large" if delta > 0 else "ok")

    for filename in ("pg11-images-3.epub", "pg1342-images.epub", "pg2701-images-3.epub"):
        check_book(filename)

print("kepub-conversion-test: ok")
