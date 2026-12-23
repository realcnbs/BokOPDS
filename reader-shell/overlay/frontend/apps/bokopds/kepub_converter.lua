local Archiver = require("ffi/archiver")
local util = require("util")

local KepubConverter = {}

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

-- Sentence-ending punctuation in ASCII and common UTF-8 forms.
local SENTENCE_END_ASCII = {
    ["."] = true, ["!"] = true, ["?"] = true,
}
local SENTENCE_END_UTF8 = {
    "\226\128\166", -- …
    "\227\128\130", -- 。
    "\239\188\129", -- ！
    "\239\188\159", -- ？
}
local CLOSING_CHARS_ASCII = {
    ['"'] = true, ["'"] = true, [")"] = true, ["]"] = true,
}
local CLOSING_CHARS_UTF8 = {
    "\226\128\157", -- ”
    "\226\128\153", -- ’
    "\194\187",     -- »
}

local function matchPrefixList(text, pos, list)
    for _, item in ipairs(list) do
        if text:sub(pos, pos + #item - 1) == item then
            return #item
        end
    end
    return nil
end

local function isAsciiWhitespace(byte)
    return byte == 32 or byte == 9 or byte == 10 or byte == 13 or byte == 12
end

local function splitSentences(text)
    local segments = {}
    local len = #text
    local i = 1

    while i <= len do
        -- Leading whitespace emitted verbatim outside spans.
        local ws_start = i
        while i <= len and isAsciiWhitespace(text:byte(i)) do
            i = i + 1
        end
        if i > ws_start then
            table.insert(segments, { ws = true, text = text:sub(ws_start, i - 1) })
        end
        if i > len then break end

        local seg_start = i
        local seg_end = nil
        local next_pos = nil

        while i <= len do
            local ch = text:sub(i, i)
            if ch == "&" then
                local entity_end = text:find(";", i + 1, true)
                if entity_end and not text:sub(i + 1, entity_end - 1):find("[%s&<]") then
                    i = entity_end + 1
                else
                    i = i + 1
                end
            else
                local end_len = SENTENCE_END_ASCII[ch] and 1 or
                    matchPrefixList(text, i, SENTENCE_END_UTF8)
                if end_len then
                    local j = i + end_len
                    while j <= len do
                        local cch = text:sub(j, j)
                        local clen = CLOSING_CHARS_ASCII[cch] and 1 or
                            matchPrefixList(text, j, CLOSING_CHARS_UTF8)
                        if clen then
                            j = j + clen
                        else
                            break
                        end
                    end
                    if j <= len and isAsciiWhitespace(text:byte(j)) then
                        seg_end = j - 1
                        next_pos = j
                        break
                    else
                        i = j
                    end
                else
                    i = i + 1
                end
            end
        end

        if seg_end then
            table.insert(segments, { ws = false, text = text:sub(seg_start, seg_end) })
            i = next_pos
        else
            -- Last run: separate any trailing whitespace so it stays verbatim.
            local tail = len
            while tail >= seg_start and isAsciiWhitespace(text:byte(tail)) do
                tail = tail - 1
            end
            if tail >= seg_start then
                table.insert(segments, { ws = false, text = text:sub(seg_start, tail) })
            end
            if tail < len then
                table.insert(segments, { ws = true, text = text:sub(tail + 1, len) })
            end
            break
        end
    end

    return segments
end

local function localTagName(raw_name)
    local lower = raw_name:lower()
    local colon = lower:find(":", 1, true)
    return colon and lower:sub(colon + 1) or lower
end

local function findTagEnd(content, start_pos)
    local len = #content
    local i = start_pos + 1
    local quote = nil
    while i <= len do
        local ch = content:sub(i, i)
        if quote then
            if ch == quote then quote = nil end
        elseif ch == '"' or ch == "'" then
            quote = ch
        elseif ch == ">" then
            return i
        end
        i = i + 1
    end
    return nil
end

local function findDoctypeEnd(content, start_pos)
    local len = #content
    local i = start_pos + 2
    local quote = nil
    local bracket_depth = 0
    while i <= len do
        local ch = content:sub(i, i)
        if quote then
            if ch == quote then quote = nil end
        elseif ch == '"' or ch == "'" then
            quote = ch
        elseif ch == "[" then
            bracket_depth = bracket_depth + 1
        elseif ch == "]" and bracket_depth > 0 then
            bracket_depth = bracket_depth - 1
        elseif ch == ">" and bracket_depth == 0 then
            return i
        end
        i = i + 1
    end
    return nil
end

local function getAttrValue(tag, attr_name)
    local target = attr_name:lower()
    local i = 2
    local len = #tag
    -- Skip tag name.
    while i <= len and not isAsciiWhitespace(tag:byte(i)) and
            tag:sub(i, i) ~= ">" and tag:sub(i, i) ~= "/" do
        i = i + 1
    end
    while i <= len do
        while i <= len and (isAsciiWhitespace(tag:byte(i)) or
                tag:sub(i, i) == "/" or tag:sub(i, i) == ">") do
            i = i + 1
        end
        if i > len then break end
        local name_start = i
        while i <= len and not isAsciiWhitespace(tag:byte(i)) and
                tag:sub(i, i) ~= "=" and tag:sub(i, i) ~= ">" and
                tag:sub(i, i) ~= "/" do
            i = i + 1
        end
        local name = tag:sub(name_start, i - 1):lower()
        while i <= len and isAsciiWhitespace(tag:byte(i)) do i = i + 1 end
        local value = nil
        if i <= len and tag:sub(i, i) == "=" then
            i = i + 1
            while i <= len and isAsciiWhitespace(tag:byte(i)) do i = i + 1 end
            local q = tag:sub(i, i)
            if q == '"' or q == "'" then
                local close_q = tag:find(q, i + 1, true)
                if not close_q then break end
                value = tag:sub(i + 1, close_q - 1)
                i = close_q + 1
            else
                local v_start = i
                while i <= len and not isAsciiWhitespace(tag:byte(i)) and
                        tag:sub(i, i) ~= ">" do
                    i = i + 1
                end
                value = tag:sub(v_start, i - 1)
            end
        end
        if name == target then return value end
    end
    return nil
end

local function hasToken(value, token)
    if not value then return false end
    for word in value:gmatch("%S+") do
        if word == token then return true end
    end
    return false
end

local function isSelfClosingTag(tag)
    return tag:match("/%s*>$") ~= nil
end

local function expandSelfClosingTag(tag, raw_name)
    local open = tag:gsub("/%s*>$", ">")
    return open .. "</" .. raw_name .. ">"
end

function KepubConverter.transformXhtml(content)
    if type(content) ~= "string" or content == "" then return content end
    if content:find('class="koboSpan"', 1, true) or
            content:find("class='koboSpan'", 1, true) or
            content:find('id="book-columns"', 1, true) or
            content:find("id='book-columns'", 1, true) then
        return content
    end

    local has_style_hack = content:find("kobostylehacks", 1, true) ~= nil
    local out = {}
    local len = #content
    local pos = 1
    local in_body = false
    local body_wrapped = false
    local tag_stack = {}
    local skip_depth = 0
    local svg_math_depth = 0
    local paragraph = 0
    local segment = 0

    local function currentParent()
        local frame = tag_stack[#tag_stack]
        return frame and frame.name or nil
    end

    local function emitText(text)
        if text == "" then return end
        if not in_body or skip_depth > 0 then
            table.insert(out, text)
            return
        end
        local parent = currentParent()
        if parent and NON_INLINE_PARENTS[parent] then
            table.insert(out, text)
            return
        end
        if text:match("^%s*$") then
            table.insert(out, text)
            return
        end
        if paragraph == 0 then paragraph = 1 end
        local parts = splitSentences(text)
        for _, part in ipairs(parts) do
            if part.ws then
                table.insert(out, part.text)
            else
                segment = segment + 1
                table.insert(out, string.format(
                    '<span class="koboSpan" id="kobo.%d.%d">%s</span>',
                    paragraph, segment, part.text))
            end
        end
    end

    while pos <= len do
        local lt = content:find("<", pos, true)
        if not lt then
            emitText(content:sub(pos))
            break
        end
        if lt > pos then
            emitText(content:sub(pos, lt - 1))
        end

        if content:sub(lt, lt + 3) == "<!--" then
            local close = content:find("-->", lt + 4, true)
            if not close then
                table.insert(out, content:sub(lt))
                break
            end
            table.insert(out, content:sub(lt, close + 2))
            pos = close + 3
        elseif content:sub(lt, lt + 8) == "<![CDATA[" then
            local close = content:find("]]>", lt + 9, true)
            if not close then
                table.insert(out, content:sub(lt))
                break
            end
            table.insert(out, content:sub(lt, close + 2))
            pos = close + 3
        elseif content:sub(lt, lt + 1) == "<?" then
            local close = content:find("?>", lt + 2, true)
            if not close then
                table.insert(out, content:sub(lt))
                break
            end
            table.insert(out, content:sub(lt, close + 1))
            pos = close + 2
        elseif content:sub(lt, lt + 1) == "<!" then
            local close = findDoctypeEnd(content, lt)
            if not close then
                table.insert(out, content:sub(lt))
                break
            end
            table.insert(out, content:sub(lt, close))
            pos = close + 1
        else
            local close = findTagEnd(content, lt)
            if not close then
                table.insert(out, content:sub(lt))
                break
            end
            local tag = content:sub(lt, close)
            pos = close + 1

            local closing_name = tag:match("^<%s*/%s*([%a_][%w_%-.:]*)")
            if closing_name then
                local name = localTagName(closing_name)
                if name == "head" and not has_style_hack then
                    table.insert(out, KOBO_STYLE_HACK)
                    has_style_hack = true
                end
                if name == "body" and in_body then
                    if body_wrapped then
                        table.insert(out, "</div></div>")
                        body_wrapped = false
                    end
                    in_body = false
                end
                table.insert(out, tag)
                -- Unwind tag stack if this tag matches an open frame.
                local match_index
                for idx = #tag_stack, 1, -1 do
                    if tag_stack[idx].name == name then
                        match_index = idx
                        break
                    end
                end
                if match_index then
                    for idx = #tag_stack, match_index, -1 do
                        local frame = table.remove(tag_stack, idx)
                        if frame.skip then skip_depth = skip_depth - 1 end
                        if frame.svg_math then svg_math_depth = svg_math_depth - 1 end
                    end
                end
            else
                local raw_name = tag:match("^<%s*([%a_][%w_%-.:]*)")
                if not raw_name then
                    table.insert(out, tag)
                else
                    local name = localTagName(raw_name)
                    local self_closing = isSelfClosingTag(tag)
                    local is_void = VOID_TAGS[name] == true

                    if name == "body" then
                        table.insert(out, tag)
                        if not self_closing then
                            in_body = true
                            body_wrapped = true
                            table.insert(out, '<div id="book-columns"><div id="book-inner">')
                        end
                    elseif name == "img" and in_body and skip_depth == 0 then
                        local parent = currentParent()
                        if parent and NON_INLINE_PARENTS[parent] then
                            table.insert(out, tag)
                        else
                            paragraph = paragraph + 1
                            segment = 1
                            table.insert(out, string.format(
                                '<span class="koboSpan" id="kobo.%d.1">%s</span>',
                                paragraph, tag))
                        end
                    else
                        if in_body and skip_depth == 0 and BLOCK_TAGS[name] then
                            paragraph = paragraph + 1
                            segment = 0
                        end
                        if in_body and self_closing and not is_void and
                                svg_math_depth == 0 then
                            table.insert(out, expandSelfClosingTag(tag, raw_name))
                        else
                            table.insert(out, tag)
                        end
                        if not self_closing and not is_void then
                            local is_svg_math = (name == "svg" or name == "math")
                            local is_skip = SKIP_TAGS[name] == true or
                                hasToken(getAttrValue(tag, "class"), "koboSpan")
                            table.insert(tag_stack, {
                                name = name,
                                skip = is_skip,
                                svg_math = is_svg_math,
                            })
                            if is_skip then skip_depth = skip_depth + 1 end
                            if is_svg_math then svg_math_depth = svg_math_depth + 1 end
                        end
                    end
                end
            end
        end
    end

    if body_wrapped then
        table.insert(out, "</div></div>")
    end
    return table.concat(out)
end

local function escapeLuaPattern(text)
    return (text:gsub("([%^%$%(%)%%%.%[%]%*%+%-%?])", "%%%1"))
end

function KepubConverter.transformOpf(content)
    if type(content) ~= "string" or content == "" then return content end

    -- Check if any manifest <item> already declares properties="... cover-image ...".
    local pos = 1
    while true do
        local start_i = content:find("<", pos, true)
        if not start_i then break end
        if content:sub(start_i, start_i + 3) == "<!--" then
            local close = content:find("-->", start_i + 4, true)
            if not close then break end
            pos = close + 3
        else
            local end_i = findTagEnd(content, start_i)
            if not end_i then break end
            local tag = content:sub(start_i, end_i)
            local raw_name = tag:match("^<%s*([%a_][%w_%-.:]*)")
            if raw_name and localTagName(raw_name) == "item" then
                if hasToken(getAttrValue(tag, "properties"), "cover-image") then
                    return content
                end
            end
            pos = end_i + 1
        end
    end

    -- Locate cover item id from <meta name="cover" content="ID"/>.
    local cover_id = nil
    local fallback_cover_id = nil
    pos = 1
    while true do
        local start_i = content:find("<", pos, true)
        if not start_i then break end
        if content:sub(start_i, start_i + 3) == "<!--" then
            local close = content:find("-->", start_i + 4, true)
            if not close then break end
            pos = close + 3
        else
            local end_i = findTagEnd(content, start_i)
            if not end_i then break end
            local tag = content:sub(start_i, end_i)
            local raw_name = tag:match("^<%s*([%a_][%w_%-.:]*)")
            if raw_name then
                local name = localTagName(raw_name)
                if name == "meta" and not cover_id then
                    local meta_name = getAttrValue(tag, "name")
                    if meta_name and meta_name:lower() == "cover" then
                        local meta_content = getAttrValue(tag, "content")
                        if meta_content and meta_content ~= "" then
                            cover_id = meta_content
                        end
                    end
                elseif name == "item" and not fallback_cover_id then
                    local item_id = getAttrValue(tag, "id")
                    local media_type = (getAttrValue(tag, "media-type") or ""):lower()
                    if item_id and item_id:lower() == "cover" and
                            media_type:match("^image/") then
                        fallback_cover_id = item_id
                    end
                end
            end
            pos = end_i + 1
        end
    end

    local target_id = cover_id or fallback_cover_id
    if not target_id then return content end

    -- Add cover-image property to the matching <item> tag.
    pos = 1
    while true do
        local start_i = content:find("<", pos, true)
        if not start_i then break end
        if content:sub(start_i, start_i + 3) == "<!--" then
            local close = content:find("-->", start_i + 4, true)
            if not close then break end
            pos = close + 3
        else
            local end_i = findTagEnd(content, start_i)
            if not end_i then break end
            local tag = content:sub(start_i, end_i)
            local raw_name = tag:match("^<%s*([%a_][%w_%-.:]*)")
            if raw_name and localTagName(raw_name) == "item" and
                    getAttrValue(tag, "id") == target_id then
                local updated_tag
                local props = getAttrValue(tag, "properties")
                if props ~= nil then
                    local new_props = props == "" and "cover-image" or
                        (props .. " cover-image")
                    local pattern_dq = '(properties%s*=%s*")' ..
                        escapeLuaPattern(props) .. '"'
                    local pattern_sq = "(properties%s*=%s*')" ..
                        escapeLuaPattern(props) .. "'"
                    local replaced, count = tag:gsub(pattern_dq, function(prefix)
                        return prefix .. new_props .. '"'
                    end, 1)
                    if count == 0 then
                        replaced = tag:gsub(pattern_sq, function(prefix)
                            return prefix .. new_props .. "'"
                        end, 1)
                    end
                    updated_tag = replaced
                else
                    if tag:match("/%s*>$") then
                        updated_tag = tag:gsub("%s*/%s*>$",
                            ' properties="cover-image" />', 1)
                    else
                        updated_tag = tag:gsub("%s*>$",
                            ' properties="cover-image">', 1)
                    end
                end
                return content:sub(1, start_i - 1) .. updated_tag ..
                    content:sub(end_i + 1)
            end
            pos = end_i + 1
        end
    end

    return content
end

local function isSafeArchivePath(path)
    if type(path) ~= "string" or path == "" then return false end
    if path:find("\0", 1, true) then return false end
    if path:sub(1, 1) == "/" then return false end
    if path:find("\\", 1, true) then return false end
    for segment in path:gmatch("[^/]+") do
        if segment == ".." then return false end
    end
    return true
end

local function normalizeRelativePath(base_dir, href)
    if not href or href == "" then return nil end
    local clean = href:gsub("#.*$", ""):gsub("%?.*$", "")
    if clean == "" then return nil end
    clean = util.urlDecode(clean)
    local combined
    if base_dir and base_dir ~= "" and clean:sub(1, 1) ~= "/" then
        combined = base_dir .. "/" .. clean
    else
        combined = clean
    end
    local parts = {}
    for segment in combined:gmatch("[^/]+") do
        if segment == "." or segment == "" then
            -- skip
        elseif segment == ".." then
            if #parts == 0 then return nil end
            table.remove(parts)
        else
            table.insert(parts, segment)
        end
    end
    if #parts == 0 then return nil end
    return table.concat(parts, "/")
end

local function dirOf(path)
    return (path:match("^(.*)/[^/]+$") or "")
end

local function parseContainerOpfPath(container_xml)
    if type(container_xml) ~= "string" then return nil end
    local pos = 1
    while true do
        local start_i = container_xml:find("<", pos, true)
        if not start_i then break end
        if container_xml:sub(start_i, start_i + 3) == "<!--" then
            local close = container_xml:find("-->", start_i + 4, true)
            if not close then break end
            pos = close + 3
        else
            local end_i = findTagEnd(container_xml, start_i)
            if not end_i then break end
            local tag = container_xml:sub(start_i, end_i)
            local raw_name = tag:match("^<%s*([%a_][%w_%-.:]*)")
            if raw_name and localTagName(raw_name) == "rootfile" then
                local full_path = getAttrValue(tag, "full-path")
                if full_path and full_path ~= "" then
                    return normalizeRelativePath("", full_path)
                end
            end
            pos = end_i + 1
        end
    end
    return nil
end

local function parseOpfXhtmlPaths(opf_content, opf_path)
    local xhtml_paths = {}
    local base_dir = dirOf(opf_path or "")
    local pos = 1
    while true do
        local start_i = opf_content:find("<", pos, true)
        if not start_i then break end
        if opf_content:sub(start_i, start_i + 3) == "<!--" then
            local close = opf_content:find("-->", start_i + 4, true)
            if not close then break end
            pos = close + 3
        else
            local end_i = findTagEnd(opf_content, start_i)
            if not end_i then break end
            local tag = opf_content:sub(start_i, end_i)
            local raw_name = tag:match("^<%s*([%a_][%w_%-.:]*)")
            if raw_name and localTagName(raw_name) == "item" then
                local media_type = (getAttrValue(tag, "media-type") or ""):lower()
                if media_type == "application/xhtml+xml" or media_type == "text/html" then
                    local href = getAttrValue(tag, "href")
                    local resolved = normalizeRelativePath(base_dir, href)
                    if resolved then xhtml_paths[resolved] = true end
                end
            end
            pos = end_i + 1
        end
    end
    return xhtml_paths
end

local function isXhtmlExtension(path)
    local lower = path:lower()
    return lower:match("%.xhtml$") ~= nil or
        lower:match("%.html$") ~= nil or
        lower:match("%.htm$") ~= nil
end

local function readEntryData(reader, entry)
    local size = tonumber(entry.size) or 0
    if size == 0 then return "" end
    local data = reader:extractToMemory(entry.path)
    if data == nil then
        error("could not read archive entry: " .. tostring(entry.path))
    end
    return data
end

function KepubConverter.convertFile(input_path, output_path, progress_callback)
    local function report(phase, percent, detail)
        if progress_callback then
            pcall(progress_callback, {
                phase = phase,
                percent = percent,
                detail = detail,
            })
        end
    end

    local reader = nil
    local writer = nil

    local ok, result = pcall(function()
        report("reading", 0, "Reading EPUB structure")

        reader = Archiver.Reader:new()
        if not reader:open(input_path) then
            error("could not open EPUB archive")
        end

        local total_entries = 0
        local container_xml = nil
        local opf_contents = {}
        local first_opf_path = nil
        local xhtml_fallback = {}
        local seen_pass1 = {}

        for entry in reader:iterate() do
            if not isSafeArchivePath(entry.path) then
                error("EPUB contains unsafe path: " .. tostring(entry.path))
            end
            if entry.mode == "file" and not seen_pass1[entry.path] then
                seen_pass1[entry.path] = true
                local norm_path = normalizeRelativePath("", entry.path) or entry.path
                local lower = norm_path:lower()
                if lower ~= "mimetype" then
                    total_entries = total_entries + 1
                    if lower == "meta-inf/container.xml" then
                        container_xml = readEntryData(reader, entry)
                    elseif lower:match("%.opf$") then
                        opf_contents[norm_path] = readEntryData(reader, entry)
                        if not first_opf_path then first_opf_path = norm_path end
                    elseif isXhtmlExtension(lower) then
                        xhtml_fallback[norm_path] = true
                    end
                end
            end
        end
        reader:close()
        reader = nil

        local opf_path = container_xml and parseContainerOpfPath(container_xml) or nil
        if opf_path and not opf_contents[opf_path] then
            -- Fall back to case-insensitive match if container.xml casing differs.
            local opf_lower = opf_path:lower()
            for candidate in pairs(opf_contents) do
                if candidate:lower() == opf_lower then
                    opf_path = candidate
                    break
                end
            end
        end
        if not opf_path or not opf_contents[opf_path] then
            opf_path = first_opf_path
        end

        if not container_xml and not opf_path and next(xhtml_fallback) == nil then
            error("input file is not a valid EPUB")
        end

        local xhtml_set = {}
        if opf_path and opf_contents[opf_path] then
            xhtml_set = parseOpfXhtmlPaths(opf_contents[opf_path], opf_path)
        end
        if next(xhtml_set) == nil then
            xhtml_set = xhtml_fallback
        end

        local total_chapters = 0
        for candidate in pairs(xhtml_set) do
            if seen_pass1[candidate] then
                total_chapters = total_chapters + 1
            else
                -- Check normalized path match.
                for raw_path in pairs(seen_pass1) do
                    if normalizeRelativePath("", raw_path) == candidate then
                        total_chapters = total_chapters + 1
                        break
                    end
                end
            end
        end
        -- Release OPF bodies from pass 1 before pass 2 starts.
        opf_contents = nil

        os.remove(output_path)
        writer = Archiver.Writer:new()
        if not writer:open(output_path, "zip") then
            error("could not create KEPUB output archive")
        end
        if not writer:setZipCompression("store") or
                not writer:addFileFromMemory("mimetype", "application/epub+zip") then
            error("could not write EPUB mimetype entry")
        end
        if not writer:setZipCompression("deflate") then
            error("could not enable ZIP compression")
        end

        reader = Archiver.Reader:new()
        if not reader:open(input_path) then
            error("could not re-open EPUB archive")
        end

        local processed_entries = 0
        local chapters_done = 0
        local seen_pass2 = {}

        for entry in reader:iterate() do
            if not isSafeArchivePath(entry.path) then
                error("EPUB contains unsafe path: " .. tostring(entry.path))
            end
            if entry.mode == "file" and not seen_pass2[entry.path] then
                seen_pass2[entry.path] = true
                local norm_path = normalizeRelativePath("", entry.path) or entry.path
                if norm_path:lower() ~= "mimetype" then
                    local data = readEntryData(reader, entry)
                    local is_chapter = false
                    if opf_path and norm_path == opf_path then
                        data = KepubConverter.transformOpf(data)
                    elseif xhtml_set[norm_path] then
                        is_chapter = true
                        chapters_done = chapters_done + 1
                        data = KepubConverter.transformXhtml(data)
                    end
                    if not writer:addFileFromMemory(norm_path, data) then
                        error("could not write archive entry: " .. norm_path)
                    end
                    processed_entries = processed_entries + 1
                    local percent = math.floor(processed_entries * 98 / math.max(1, total_entries))
                    local detail
                    if is_chapter and total_chapters > 0 then
                        detail = string.format("Chapter %d of %d (%d%%)",
                            chapters_done, total_chapters, percent)
                    else
                        detail = string.format("File %d of %d (%d%%)",
                            processed_entries, total_entries, percent)
                    end
                    report("converting", percent, detail)
                end
            end
        end

        reader:close()
        reader = nil
        writer:close()
        writer = nil

        report("finalizing", 100, "Finalizing KEPUB (100%)")
        return {
            ok = true,
            chapters = chapters_done,
            entries = processed_entries,
        }
    end)

    if reader then pcall(reader.close, reader) end
    if writer then pcall(writer.close, writer) end
    if not ok then
        os.remove(output_path)
        local message = tostring(result):gsub("^[^:]+:%d+: ", "")
        return { ok = false, error = message }
    end
    return result
end

return KepubConverter
