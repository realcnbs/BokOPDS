local Archiver = require("ffi/archiver")
local ffi = require("ffi")
local lpeg = require("lpeg")
local util = require("util")
local archive = ffi.loadlib("archive", "13")
local MiB = 1024 * 1024
local Book = { MAX_ENTRIES = 4096, MAX_ENTRY = 8 * MiB, MAX_XML = 2 * MiB, MAX_BYTES = 256 * MiB }
local P, S, Cp = lpeg.P, lpeg.S, lpeg.Cp

Book.VOID_TAGS = {
    area = true, base = true, br = true, col = true, embed = true, hr = true,
    img = true, input = true, link = true, meta = true, param = true,
    source = true, track = true, wbr = true,
}

-- Keep markup verbatim, including quoted '>', comments and CDATA.
local quoted = P('"') * (1 - P('"'))^0 * '"' + P("'") * (1 - P("'"))^0 * "'"
local tag_end = (quoted + (1 - S([["'>]])))^0 * ">" * Cp()
local delimiters = { ["<!--"] = "-->", ["<![CDATA["] = "]]>", ["<?"] = "?>" }

local function markupEnd(xml, start)
    for prefix, suffix in pairs(delimiters) do
        if xml:sub(start, start + #prefix - 1) == prefix then
            local _, last = xml:find(suffix, start + #prefix, true)
            return assert(last, "unterminated XML markup")
        end
    end
    if xml:sub(start, start + 1) == "<!" then
        local i = start + 2
        while i <= #xml do
            local ch = xml:sub(i, i)
            if ch == '"' or ch == "'" then
                i = assert(xml:find(ch, i + 1, true), "unterminated XML declaration")
            elseif ch == "[" then error("unsupported XML declaration")
            elseif ch == ">" then return i end
            i = i + 1
        end
        error("unterminated XML declaration")
    end
    return assert(tag_end:match(xml, start + 1), "unterminated XML tag") - 1
end

local active = { script = true, iframe = true, frame = true, object = true, embed = true }
local space = S(" \r\n\t\f")
local attr = space^1 * lpeg.C((1 - space - S([[=/>"'<]]))^1) * space^0 *
    "=" * space^0 * lpeg.C(quoted) * Cp()

-- Reject active markup instead of silently rewriting the user's book.
local function checkTag(name, raw, tag)
    assert(not active[name], "unsupported active content")
    local pos = #raw + 2
    while true do
        local key, value, following = attr:match(tag, pos)
        if not key then break end
        pos = following
        key = key:lower()
        assert(not key:match("^on%a") and key ~= "srcdoc", "unsupported active content")
        key = key:match("[^:]+$")
        if key == "href" or key == "src" or key == "action" or key == "formaction" then
            local url = util.htmlEntitiesToUtf8(value:sub(2, -2)):lower():gsub("[%s%c]", "")
            assert(not url:match("^javascript:") and not url:match("^vbscript:")
                and not url:match("^data:text/html"), "unsupported active URL")
        end
    end
    assert(tag:find("^%s*/?>$", pos), "invalid or unquoted attribute")
end

function Book.scanXml(xml, root, visit, text, html, limit)
    assert(#xml <= (limit or Book.MAX_XML) and not xml:find("\0", 1, true), "unsupported XML size or encoding")
    local stack, pos, seen = {}, 1, false
    while pos <= #xml do
        local start = xml:find("<", pos, true) or #xml + 1
        if start > pos then
            local data = xml:sub(pos, start - 1)
            if #stack == 0 then
                assert(data:gsub("^\239\187\191", ""):match("^%s*$"), "text outside XML root")
            elseif text then text(data, stack[#stack].name) end
        end
        if start > #xml then break end
        local last = markupEnd(xml, start)
        local tag = xml:sub(start, last)
        pos = last + 1
        if tag:match("^<[!?]") then
            assert(not tag:lower():match("^<!entity"), "unsupported XML entity")
            if text then text(tag) end
        else
            local slash, raw = tag:match("^<(/?)([%a_][%w_.:-]*)")
            assert(raw and #raw <= 256, "invalid XML tag")
            local name = raw:match("[^:]+$"):lower()
            local closing_tag = slash == "/"
            if not closing_tag then checkTag(name, raw, tag) end
            local empty = tag:sub(-2) == "/>"
            if html and Book.VOID_TAGS[name] and not closing_tag then
                empty = not xml:find("^%s*</" .. name .. "%s*>", pos)
            end
            if closing_tag then
                assert(#stack > 0 and table.remove(stack).raw == raw, "mismatched closing tag " .. raw)
            elseif #stack == 0 then
                assert(not seen and name == root, "invalid XML root, expected " .. root)
                seen = true
            end
            local parent = stack[#stack]
            if visit then visit(name, tag, closing_tag, empty, parent and parent.name, start, raw) end
            if not closing_tag and not empty then
                assert(#stack < 256, "XML nesting too deep")
                stack[#stack + 1] = { raw = raw, name = name }
            end
        end
    end
    assert(seen and #stack == 0, "incomplete " .. root .. " document")
end

local function safePath(path)
    return path ~= "" and not path:find("\0", 1, true) and not path:find("\\", 1, true)
        and path:sub(1, 1) ~= "/" and not path:find("//", 1, true)
        and not ("/" .. path .. "/"):find("/%.%.?/")
end

-- Check the directory before libarchive builds an in-memory index. Its streaming
-- fallback can otherwise accept a truncated ZIP without a directory.
local function zipCount(path)
    local file = assert(io.open(path, "rb"))
    local signature = file:read(4)
    local size = file:seek("end")
    local offset = size and math.max(0, size - 65535 - 22)
    local tail = offset and file:seek("set", offset) and file:read("*a")
    file:close()
    assert(signature == "PK\3\4", "invalid ZIP header")
    assert(tail and size <= Book.MAX_BYTES, "cannot read ZIP or file too large")
    local function u16(pos)
        local lo, hi = tail:byte(pos, pos + 1)
        return lo + hi * 256
    end
    local function u32(pos) return u16(pos) + u16(pos + 2) * 65536 end
    local pos = 1
    while true do
        pos = assert(tail:find("PK\5\6", pos, true), "missing ZIP directory")
        assert(pos + 21 <= #tail, "truncated ZIP directory")
        if pos + 21 + u16(pos + 20) == #tail then break end
        pos = pos + 1
    end
    local count, bytes = u16(pos + 10), u32(pos + 12)
    assert(count <= Book.MAX_ENTRIES and bytes <= 4 * MiB, "ZIP directory too large")
    assert(u32(pos + 16) + bytes == offset + pos - 1, "invalid ZIP directory")
    return count
end

function Book.indexZip(reader, path)
    local count = zipCount(path)
    assert(reader:open(path), "could not open ZIP")
    local files, total, entries = {}, 0, 0
    for entry in reader:iterate() do
        local name, size = entry.path, tonumber(entry.size)
        assert(entry.index <= count and #name <= 1024, "invalid ZIP index or filename")
        assert(safePath(name), "ZIP contains unsafe path: " .. name)
        assert(entry.mode == "file" or entry.mode == "directory", "unsupported ZIP entry")
        if entry.mode == "file" then
            assert(not files[name], "duplicate ZIP entry: " .. name)
            assert(size >= 0 and size <= Book.MAX_ENTRY, "invalid or oversized ZIP entry: " .. name)
            total = total + size
            assert(total <= Book.MAX_BYTES, "expanded ZIP too large")
            files[name] = size
            entries = entries + 1
        end
    end
    assert(not reader.err and reader.size == count, reader.err or "incomplete ZIP directory")
    return files, entries
end

function Book.readEntry(reader, path, limit)
    local entry = assert(reader:seek(path), "missing EPUB file: " .. path)
    local size = tonumber(entry.size)
    assert(entry.mode == "file" and size >= 0 and size <= limit, "invalid file size: " .. path)
    -- Request one extra byte to force end-of-entry and CRC checks.
    local buffer = ffi.new("uint8_t[?]", size + 1)
    assert(archive.archive_read_data(reader.archive, buffer, size + 1) == size,
        "could not read EPUB file: " .. path)
    return ffi.string(buffer, size)
end

local function checkText(data)
    assert(not data:find("[%z\1-\8\14-\31]"), "binary data in text file")
end

function Book.checkDocument(data, extension, html)
    assert(#data > 0, "empty book")
    if extension == ".txt" then return checkText(data) end
    assert(extension == ".fb2" or extension == ".html", "unsupported document")
    local root = extension == ".fb2" and "fictionbook" or "html"
    local body = false
    Book.scanXml(data, root, function(name, _, closing, _, parent)
        if name == "body" and not closing and parent == root then body = true end
    end, nil, html, Book.MAX_ENTRY)
    assert(body, "missing document body")
end

local function checkPdf(file, size)
    assert((file:read(9) or ""):match("^%%PDF%-%d%.%d%s"), "invalid PDF header")
    assert(file:seek("set", math.max(0, size - 4096)))
    local offset = tonumber(file:read("*a"):match("startxref%s+(%d+)%s+%%%%EOF%s*$"))
    assert(offset and offset > 0 and offset < size and file:seek("set", offset), "invalid PDF trailer")
    local xref = file:read(64) or ""
    assert(xref:match("^xref%s") or xref:match("^%d+%s+%d+%s+obj%f[%W]"), "invalid PDF cross-reference")
end

local function checkMobi(file, size)
    local header = file:read(86) or ""
    assert(#header == 86 and header:sub(61, 68) == "BOOKMOBI", "invalid MOBI header")
    local a, b, c, d = header:byte(79, 82)
    local offset = ((a * 256 + b) * 256 + c) * 256 + d
    assert(offset >= 86 and offset + 24 <= size and file:seek("set", offset + 16)
        and file:read(4) == "MOBI", "invalid MOBI record")
end

-- Regular downloads are checked in place. Archives are never unpacked to disk.
function Book.validateFile(path, extension, size)
    local reader, file
    local ok, err = pcall(function()
        if extension:sub(-4) == ".zip" then
            reader = Archiver.Reader:new()
            local files, count = Book.indexZip(reader, path)
            local name = next(files)
            local inner = extension:sub(1, -5)
            assert(count == 1 and name:lower():sub(-#inner) == inner, "unexpected ZIP contents")
            return Book.checkDocument(Book.readEntry(reader, name, Book.MAX_ENTRY), inner, inner == ".html")
        end
        file = assert(io.open(path, "rb"))
        if extension == ".pdf" then return checkPdf(file, size) end
        if extension == ".mobi" then return checkMobi(file, size) end
        if extension == ".txt" then
            local remaining = size
            while remaining > 0 do
                local chunk = assert(file:read(65536), "truncated text file")
                checkText(chunk)
                remaining = remaining - #chunk
            end
            return
        end
        assert(size <= Book.MAX_ENTRY, "document too large")
        Book.checkDocument(assert(file:read(size)), extension, extension == ".html")
    end)
    if file then file:close() end
    if reader then reader:close() end
    if not ok then return { ok = false, error = tostring(err):gsub("^[^:]+:%d+: ", "") } end
    return { ok = true }
end

return Book
