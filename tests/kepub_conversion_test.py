"""Exercise the pinned Lua runtime and verify its output with independent ZIP/XML readers."""
import os
from pathlib import Path
import resource
import signal
import subprocess
import tempfile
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
local last
local r = converter.convertFile(dir.."/in.epub", dir.."/out.epub", function(p) last = p.percent end)
assert(r.ok == (last == 100), "incorrect final progress")
print(r.ok and "ok" or r.error)
"""


def convert(entries, expected="ok", limit=None):
    with ZipFile(source, "w", ZIP_DEFLATED) as book:
        for name, data in entries.items():
            book.writestr(name, data)

    def limit_writes():
        signal.signal(signal.SIGXFSZ, signal.SIG_IGN)
        resource.setrlimit(resource.RLIMIT_FSIZE, (limit, limit))

    output.unlink(missing_ok=True)
    result = subprocess.run(["./luajit", "-e", RUN], env={**os.environ, "KO_HOME": folder, "LC_ALL": "C"},
                            preexec_fn=limit_writes if limit else None,
                            check=True, stdout=subprocess.PIPE, text=True)
    message = result.stdout.splitlines()[-1]
    assert expected in message, (expected, message)
    assert output.exists() == (expected == "ok")
    if output.exists():
        with ZipFile(output) as book:
            assert book.testzip() is None
            assert set(book.namelist()) == set(entries)
        assert output.read_bytes()[28:30] == b"\0\0"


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
    convert(data, "File too large", size - 1)
    convert(data, limit=size)
    convert(data, limit=size + 1)
    convert({"index.html": b"<html/>"}, "mimetype")
    convert({k: v for k, v in data.items() if k != OPF}, "missing EPUB file")
    convert({k: v for k, v in data.items() if k != "OEBPS/ch2.xhtml"}, "missing EPUB file")
    convert({**data, OPF: data[OPF].replace(b'idref="ch1"', b'idref="unknown"')}, "unknown spine")
    convert({**data, "OEBPS/ch2.xhtml": b"<html><body></html>"}, "mismatched")
    convert({**data, "OEBPS/ch2.xhtml": b"<html><body>" + b"x. " * 200000 + b"</body></html>"},
            "converted chapter too large")
    for delta in (-1, 0, 1):
        xml = b"<html><body></body></html>".ljust(2 * 1024**2 + delta)
        convert({**data, "OEBPS/ch2.xhtml": xml}, "invalid chapter size" if delta > 0 else "ok")
        binary = bytes(8 * 1024**2 + delta)
        convert({**data, "cover.jpg": binary}, "oversized ZIP entry" if delta > 0 else "ok")
        entries = {str(i): b"" for i in range(4096 + delta - len(data))}
        convert({**data, **entries}, "ZIP directory too large" if delta > 0 else "ok")

print("kepub-conversion-test: ok")
