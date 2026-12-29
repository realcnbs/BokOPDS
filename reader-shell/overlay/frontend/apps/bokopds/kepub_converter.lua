local Archiver = require("ffi/archiver")
local ffi = require("ffi")
local lpeg = require("lpeg")
local util = require("util")
require("ffi/zlib_h")
local zlib = ffi.loadlib("z", 1)
local archive = ffi.loadlib("archive", "13")

local MiB = 1024 * 1024
local MAX_ENTRIES, MAX_ENTRY, MAX_XML = 4096, 8 * MiB, 2 * MiB
local KepubConverter = { MAX_BYTES = 256 * MiB }

local KOBO_STYLE_HACK =
    '<style type="text/css" class="kobostylehacks">' ..
    'div#book-inner { margin-top: 0; margin-bottom: 0;}</style>'

local VOID_TAGS = {
    area = true, base = true, br = true, col = true, embed = true, hr = true,
    img = true, input = true, link = true, meta = true, param = true,
    source = true, track = true, wbr = true,
}

local SKIP_TAGS = {
    head = true, script = true, style = true, svg = true, math = true,
    pre = true, code = true, kbd = true, samp = true, var = true,
    textarea = true, select = true, option = true, title = true,
    audio = true, video = true, canvas = true, iframe = true, object = true,
    embed = true, ruby = true, rt = true, rp = true, noscript = true,
    template = true,
}

local BLOCK_TAGS = {
    p = true, ol = true, ul = true, table = true,
    h1 = true, h2 = true, h3 = true, h4 = true, h5 = true, h6 = true,
    div = true, blockquote = true, li = true, dd = true, dt = true,
    figcaption = true, tr = true, td = true, th = true,
    section = true, article = true, aside = true, header = true,
    footer = true, nav = true, address = true, figure = true,
    caption = true, dl = true, hr = true,
}

local NON_INLINE_PARENTS = {
    table = true, thead = true, tbody = true, tfoot = true, tr = true,
    colgroup = true, ul = true, ol = true, dl = true, html = true,
    head = true, frameset = true,
}

local P, S, Cp = lpeg.P, lpeg.S, lpeg.Cp
local space = S(" \t\n\r\f")
local ending = S(".!?") + P("…") + P("。") + P("！") + P("？")
local closing = S("\"')]") + P("”") + P("’") + P("»")
local boundary = ending * closing^0 * #space
local sentence = (1 - boundary)^0 * boundary^-1 * Cp()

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
        local i, depth = start + 2, 0
        while i <= #xml do
            local ch = xml:sub(i, i)
            if ch == '"' or ch == "'" then
                i = assert(xml:find(ch, i + 1, true), "unterminated XML declaration")
            elseif ch == "[" then depth = depth + 1
            elseif ch == "]" then depth = depth - 1
            elseif ch == ">" and depth == 0 then return i end
            i = i + 1
        end
        error("unterminated XML declaration")
    end
    return assert(tag_end:match(xml, start + 1), "unterminated XML tag") - 1
end

local function attribute(tag, wanted)
    for name, _, value, pos in tag:gmatch([[%s([%w_.:-]+)%s*=%s*(["'])(.-)()%2]]) do
        if name == wanted then return util.htmlEntitiesToUtf8(value), pos end
    end
end

local function hasToken(value, token)
    for word in (value or ""):gmatch("%S+") do
        if word == token then return true end
    end
    return false
end

-- The same scanner checks nesting for the container, package and chapter documents.
local function scanXml(xml, root, visit, text, html)
    assert(#xml <= MAX_XML and not xml:find("\0", 1, true), "unsupported XML size or encoding")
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
            if text then text(tag) end
        else
            local slash, raw = tag:match("^<(/?)([%a_][%w_.:-]*)")
            assert(raw and #raw <= 256, "invalid XML tag")
            local name = raw:match("[^:]+$"):lower()
            local closing_tag = slash == "/"
            local empty = tag:sub(-2) == "/>"
            if html and VOID_TAGS[name] and not closing_tag then
                empty = not xml:find("^%s*</" .. name .. "%s*>", pos)
            end
            if closing_tag then
                assert(#stack > 0 and table.remove(stack).raw == raw, "mismatched closing tag " .. raw)
            elseif #stack == 0 then
                assert(not seen and name == root, "invalid XML root, expected " .. root)
                seen = true
            end
            local parent = stack[#stack]
            visit(name, tag, closing_tag, empty, parent and parent.name, start, raw)
            if not closing_tag and not empty then
                assert(#stack < 256, "XML nesting too deep")
                stack[#stack + 1] = { raw = raw, name = name }
            end
        end
    end
    assert(seen and #stack == 0, "incomplete " .. root .. " document")
end

function KepubConverter.transformXhtml(content, html)
    local out, size, paragraph, segment = {}, 0, 0, 0
    local in_body, seen_body, skip = false, false, 0
    local styled = content:find("kobostylehacks", 1, true)
    local converted = content:find([[class="koboSpan"]], 1, true) or
        content:find("class='koboSpan'", 1, true) or content:find([[id="book-columns"]], 1, true) or
        content:find("id='book-columns'", 1, true)

    local function emit(value)
        size = size + #value
        assert(size <= MAX_ENTRY and #out < 250000, "converted chapter too large")
        out[#out + 1] = value
    end

    local function span()
        paragraph = math.max(1, paragraph)
        segment = segment + 1
        return string.format('<span class="koboSpan" id="kobo.%d.%d">', paragraph, segment)
    end

    local function emitText(value, parent)
        if converted then return end
        if not parent or not in_body or skip > 0 or NON_INLINE_PARENTS[parent] then
            return emit(value)
        end
        local i = 1
        while i <= #value do
            local first = value:find("%S", i) or #value + 1
            if first > i then emit(value:sub(i, first - 1)) end
            if first > #value then break end
            i = sentence:match(value, first)
            local last = i - 1
            while last >= first and value:sub(last, last):match("%s") do last = last - 1 end
            emit(span() .. value:sub(first, last) .. "</span>")
            if last < i - 1 then emit(value:sub(last + 1, i - 1)) end
        end
    end

    scanXml(content, "html", function(name, tag, closing_tag, empty, parent, _, raw)
        if name == "body" and parent == "html" then
            seen_body = true
            in_body = not closing_tag and not empty
            if converted then return end
            if closing_tag then emit("</div></div>") end
            emit(tag)
            if in_body then emit('<div id="book-columns"><div id="book-inner">') end
            return
        end
        if converted then return end
        if closing_tag and name == "head" and not styled then
            emit(KOBO_STYLE_HACK)
        end
        if SKIP_TAGS[name] and not empty then skip = skip + (closing_tag and -1 or 1) end
        if in_body and skip == 0 then
            if name == "img" and not NON_INLINE_PARENTS[parent] then
                if not closing_tag then
                    paragraph, segment = paragraph + 1, 0
                    emit(span())
                end
                emit(tag)
                if closing_tag or empty then emit("</span>") end
                return
            end
            if not closing_tag and BLOCK_TAGS[name] then paragraph, segment = paragraph + 1, 0 end
            if empty and not VOID_TAGS[name] then tag = tag:sub(1, -3) .. "></" .. raw .. ">" end
        end
        emit(tag)
    end, emitText, html)
    assert(seen_body, "missing XHTML body")
    return converted and content or table.concat(out)
end

local function packagePath(container)
    local path
    scanXml(container, "container", function(name, tag, closing_tag, _, parent)
        if not closing_tag and name == "rootfile" and parent == "rootfiles" and not path then
            path = attribute(tag, "full-path")
        end
    end)
    return assert(path, "missing EPUB rootfile")
end

function KepubConverter.transformOpf(content)
    local manifest, spine, count = {}, {}, 0
    local cover, fallback, has_cover
    scanXml(content, "package", function(name, tag, closing_tag, _, parent, start)
        if closing_tag then return end
        if name == "meta" and parent == "metadata" and attribute(tag, "name") == "cover" then
            cover = attribute(tag, "content")
        elseif name == "item" and parent == "manifest" then
            count = count + 1
            assert(count <= MAX_ENTRIES, "too many EPUB items")
            local id = attribute(tag, "id")
            assert(id and id ~= "" and not manifest[id], "missing or duplicate manifest id")
            local media = (attribute(tag, "media-type") or ""):lower()
            local props, pos = attribute(tag, "properties")
            if hasToken(props, "cover-image") then has_cover = true end
            if id:lower() == "cover" and media:match("^image/") then fallback = id end
            local href = attribute(tag, "href")
            assert(href and href ~= "" and media ~= "", "missing manifest href or media type")
            manifest[id] = { href = href, media = media,
                insert_at = start - 1 + (pos or tag:find("/?>$")), props = props }
        elseif name == "itemref" and parent == "spine" then
            assert(#spine < MAX_ENTRIES, "too many EPUB spine entries")
            spine[#spine + 1] = assert(attribute(tag, "idref"), "missing spine idref")
        end
    end)
    local item = manifest[cover or fallback]
    if item and not has_cover and item.media:match("^image/") then
        local addition = ' properties="cover-image"'
        if item.props then addition = item.props == "" and "cover-image" or " cover-image" end
        content = content:sub(1, item.insert_at - 1) .. addition .. content:sub(item.insert_at)
    end
    return content, manifest, spine
end

local function safePath(path)
    return path ~= "" and not path:find("\0", 1, true) and not path:find("\\", 1, true)
        and path:sub(1, 1) ~= "/" and not path:find("//", 1, true)
        and not ("/" .. path .. "/"):find("/%.%.?/")
end

-- Only manifest hrefs are URLs. Container paths and ZIP entry names are literal.
local function resolveHref(base, href)
    assert(href and href ~= "" and not href:match("^%a[%w+.-]*:"), "invalid local EPUB link")
    assert(#href <= 4096, "EPUB link too long")
    local path = util.urlDecode(href:match("^[^?#]*"))
    assert(path ~= "" and path:sub(1, 1) ~= "/", "invalid EPUB path")
    local parts = {}
    for part in (base .. path):gmatch("[^/]+") do
        if part == ".." then
            assert(#parts > 0, "unsafe path in EPUB link")
            table.remove(parts)
        elseif part ~= "." then
            parts[#parts + 1] = part
        end
    end
    return table.concat(parts, "/")
end

local function chapterPaths(opf_path, manifest, spine, files)
    local base = opf_path:match("^.*/") or ""
    local chapters, count = {}, 0
    for _, item in pairs(manifest) do
        local chapter = item.media == "application/xhtml+xml" or item.media == "text/html"
        if chapter or not item.href:match("^%a[%w+.-]*:") then
            item.path = resolveHref(base, item.href)
            assert(files[item.path], "missing EPUB file: " .. item.path)
        end
        if chapter then
            local path, size = item.path, files[item.path]
            assert(size > 0 and size <= MAX_XML, "invalid chapter size: " .. path)
            if not chapters[path] then count = count + 1 end
            chapters[path] = item.media
        end
    end
    assert(#spine > 0, "missing EPUB reading order")
    local readable = false
    for _, id in ipairs(spine) do
        local item = assert(manifest[id], "unknown spine item: " .. id)
        assert((files[item.path] or 0) > 0, "missing spine file: " .. id)
        if chapters[item.path] then readable = true end
    end
    assert(readable, "no XHTML chapters in EPUB reading order")
    return chapters, count
end

local MIMETYPE = "application/epub+zip"
local CONTAINER = "META-INF/container.xml"

-- Check the directory before libarchive builds an in-memory index. Its streaming
-- fallback can otherwise accept a truncated ZIP without a directory.
local function zipCount(path)
    local file = assert(io.open(path, "rb"))
    local size = file:seek("end")
    local offset = size and math.max(0, size - 65535 - 22)
    local tail = offset and file:seek("set", offset) and file:read("*a")
    file:close()
    assert(tail and size <= KepubConverter.MAX_BYTES, "cannot read ZIP or file too large")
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
    assert(count <= MAX_ENTRIES and bytes <= 4 * MiB, "ZIP directory too large")
    assert(u32(pos + 16) + bytes == offset + pos - 1, "invalid ZIP directory")
    return count
end

local function indexBook(reader, path)
    local count = zipCount(path)
    assert(reader:open(path), "could not open EPUB")
    local files, total, entries = {}, 0, 0
    for entry in reader:iterate() do
        local name, size = entry.path, tonumber(entry.size)
        assert(entry.index <= count and #name <= 1024, "invalid ZIP index or filename")
        assert(safePath(name), "EPUB contains unsafe path: " .. name)
        assert(entry.mode == "file" or entry.mode == "directory", "unsupported ZIP entry")
        if entry.mode == "file" then
            assert(not files[name], "duplicate ZIP entry: " .. name)
            assert(size >= 0 and size <= MAX_ENTRY, "invalid or oversized ZIP entry: " .. name)
            total = total + size
            assert(total <= KepubConverter.MAX_BYTES, "expanded EPUB too large")
            files[name] = size
            entries = entries + 1
        end
    end
    assert(not reader.err and reader.size == count, reader.err or "incomplete ZIP directory")
    assert(files.mimetype == #MIMETYPE, "invalid EPUB mimetype")
    return files, entries - 1
end

local function readEntry(reader, path, limit)
    local entry = assert(reader:seek(path), "missing EPUB file: " .. path)
    local size = tonumber(entry.size)
    assert(entry.mode == "file" and size >= 0 and size <= limit, "invalid file size: " .. path)
    -- Request one extra byte to force end-of-entry and CRC checks.
    local buffer = ffi.new("uint8_t[?]", size + 1)
    assert(archive.archive_read_data(reader.archive, buffer, size + 1) == size,
        "could not read EPUB file: " .. path)
    return ffi.string(buffer, size)
end

local function le16(n)
    return string.char(n % 256, math.floor(n / 256) % 256)
end

local function le32(n)
    return le16(n) .. le16(math.floor(n / 65536))
end

-- The bundled archive writer adds timestamp fields to mimetype and drops
-- close errors. Write standard ZIP32 headers and let zlib handle compression.
local function writeEntry(file, directory, name, data)
    local crc = tonumber(zlib.crc32(0, data, #data))
    local method, payload = 0, data
    if name ~= "mimetype" and #data > 0 then
        local capacity = zlib.compressBound(#data)
        local length = ffi.new("unsigned long[1]", capacity)
        local buffer = ffi.new("uint8_t[?]", capacity)
        assert(zlib.compress2(buffer, length, data, #data, 3) == 0, "ZIP compression failed")
        -- ZIP stores raw deflate without the two-byte zlib header or four-byte checksum.
        local compressed = tonumber(length[0]) - 6
        if compressed < #data then
            method, payload = 8, ffi.string(buffer + 2, compressed)
        end
    end
    local offset = assert(file:seek())
    -- Version 2.0, UTF-8 names, 1980-01-01, no extra fields.
    local header = le16(20) .. le16(2048) .. le16(method) .. le16(0) .. le16(33)
        .. le32(crc) .. le32(#payload) .. le32(#data) .. le16(#name) .. le16(0)
    assert(offset + 4 + #header + #name + #payload <= directory.max_bytes,
        "not enough free space for KEPUB")
    assert(file:write("PK\3\4", header, name, payload))
    directory[#directory + 1] = "PK\1\2" .. le16(20) .. header .. string.rep("\0", 10)
        .. le32(offset) .. name
end

local function finishZip(file, directory)
    local offset = assert(file:seek())
    local records = table.concat(directory)
    local count = le16(#directory)
    assert(offset + #records + 22 <= directory.max_bytes, "not enough free space for KEPUB")
    assert(file:write(records, "PK\5\6", le32(0), count, count, le32(#records), le32(offset), le16(0)))
    assert(file:flush())
    assert(file:close())
end

function KepubConverter.convertFile(input_path, output_path, progress_callback, max_output_bytes)
    local function report(phase, percent, detail)
        if progress_callback then
            pcall(progress_callback, { phase = phase, percent = percent, detail = detail })
        end
    end

    local reader = Archiver.Reader:new()
    local output
    local ok, result = pcall(function()
        report("reading", 0, "Reading EPUB structure")
        local files, entries = indexBook(reader, input_path)
        assert(readEntry(reader, "mimetype", #MIMETYPE) == MIMETYPE, "invalid EPUB mimetype")
        local opf_path = packagePath(readEntry(reader, CONTAINER, MAX_XML))
        local opf, manifest, spine = KepubConverter.transformOpf(readEntry(reader, opf_path, MAX_XML))
        local chapters, total = chapterPaths(opf_path, manifest, spine, files)

        assert(input_path ~= output_path, "input and output must differ")
        output = assert(io.open(output_path, "wb"))
        local directory = { max_bytes = max_output_bytes or math.huge }
        writeEntry(output, directory, "mimetype", MIMETYPE)
        local collected_at = 0
        local done, converted, expanded = 0, 0, #MIMETYPE
        for entry in reader:iterate() do
            local name = entry.path
            if entry.mode == "file" and name ~= "mimetype" then
                local data = name == opf_path and opf or readEntry(reader, name, MAX_ENTRY)
                if chapters[name] then
                    data = KepubConverter.transformXhtml(data, chapters[name] == "text/html")
                    converted = converted + 1
                end
                expanded = expanded + #data
                assert(expanded <= KepubConverter.MAX_BYTES, "converted EPUB too large")
                writeEntry(output, directory, name, data)
                -- Release compression buffers before the next large resource on low-memory readers.
                if expanded - collected_at >= 4 * MiB then
                    data = nil
                    collectgarbage()
                    collected_at = expanded
                end
                done = done + 1
                local percent = math.floor(done * 98 / entries)
                local detail = chapters[name] and string.format("Chapter %d of %d", converted, total)
                    or string.format("File %d of %d", done, entries)
                report("converting", percent, detail .. " (" .. percent .. "%)")
            end
        end
        assert(not reader.err and done == entries and converted == total,
            reader.err or "incomplete EPUB conversion")
        finishZip(output, directory)
        report("finalizing", 100, "Finalizing KEPUB (100%)")
        return { ok = true, chapters = converted, entries = done }
    end)
    reader:close()
    if not ok then
        if output then
            if io.type(output) == "file" then output:close() end
            os.remove(output_path)
        end
        return { ok = false, error = tostring(result):gsub("^[^:]+:%d+: ", "") }
    end
    return result
end

return KepubConverter
