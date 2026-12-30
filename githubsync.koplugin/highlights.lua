--[[--
Read KOReader sidecar metadata and render a readable Markdown export.

Supports modern `annotations` tables and legacy `bookmarks` / `highlight`
formats. Metadata is parsed with lua_parser so sidecar files are never
executed as code.
]]

local Parser = require("lua_parser")
local Fs = require("fsutil")
local Hash = require("hash")

local Highlights = {}

local function as_list(value)
    local items = {}
    if type(value) ~= "table" then
        return items
    end
    local numeric = true
    local max_n = 0
    for k, _ in pairs(value) do
        if type(k) ~= "number" then
            numeric = false
            break
        end
        if k > max_n then
            max_n = k
        end
    end
    if numeric and max_n > 0 then
        for i = 1, max_n do
            if type(value[i]) == "table" then
                items[#items + 1] = value[i]
            end
        end
        if #items > 0 then
            return items
        end
    end
    for _, item in pairs(value) do
        if type(item) == "table" then
            -- highlight[page] = { [1] = {...}, [2] = {...} }
            if item[1] and type(item[1]) == "table" and (item[1].text or item[1].pos0 or item[1].datetime) then
                for _, nested in ipairs(item) do
                    if type(nested) == "table" then
                        items[#items + 1] = nested
                    end
                end
            else
                items[#items + 1] = item
            end
        end
    end
    return items
end

local function first_string(...)
    for i = 1, select("#", ...) do
        local v = select(i, ...)
        if type(v) == "string" and v ~= "" then
            return v
        elseif type(v) == "number" then
            return tostring(v)
        end
    end
    return nil
end

function Highlights.sidecar_dir_for(doc_path)
    local stem = doc_path:match("^(.*)%.[^./]+$") or doc_path
    return stem .. ".sdr"
end

function Highlights.sidecar_file_for(doc_path)
    local suffix = doc_path:match(".*%.([^./]+)$") or "epub"
    return Fs.join(Highlights.sidecar_dir_for(doc_path), "metadata." .. suffix .. ".lua")
end

function Highlights.find_sidecar(doc_path)
    local preferred = Highlights.sidecar_file_for(doc_path)
    if Fs.is_file(preferred) then
        return preferred
    end
    local dir = Highlights.sidecar_dir_for(doc_path)
    if not Fs.is_dir(dir) then
        return nil
    end
    local entries = Fs.list(dir)
    for i = 1, #entries do
        local name = entries[i]
        if name:match("^metadata%..+%.lua$") then
            return Fs.join(dir, name)
        end
    end
    return nil
end

function Highlights.is_finished(meta, threshold)
    if type(meta) ~= "table" then
        return false
    end
    local summary = meta.summary
    if type(summary) == "table" and type(summary.status) == "string" then
        if summary.status:lower() == "complete" then
            return true
        end
    end
    local pct = tonumber(meta.percent_finished)
    if not pct then
        return false
    end
    if pct > 1 then
        pct = pct / 100
    end
    threshold = tonumber(threshold) or 0.95
    if threshold > 1 then
        threshold = threshold / 100
    end
    return pct >= threshold
end

function Highlights.slugify(text)
    text = tostring(text or "book")
    text = text:gsub("%.epub$", "")
    -- Keep unicode letters by stripping only filesystem-hostile characters.
    text = text:gsub("[/\\%z\1-\31<>:\"|%?%*]", " ")
    text = text:gsub("%s+", "-")
    text = text:gsub("%-+", "-")
    text = text:gsub("^%-", ""):gsub("%-$", "")
    if text == "" then
        text = "book"
    end
    if #text > 80 then
        text = text:sub(1, 80):gsub("%-$", "")
    end
    return text
end

function Highlights.book_slug(meta, doc_path)
    local props = type(meta) == "table" and meta.doc_props or nil
    local stats = type(meta) == "table" and meta.stats or nil
    local title = first_string(props and props.title, stats and stats.title, Fs.basename(doc_path or "book"))
    local author = first_string(props and props.authors, stats and stats.authors)
    local base = title
    if author then
        base = title .. " - " .. author
    end
    return Highlights.slugify(base)
end

local function annotation_kind(item)
    if item.drawer or item.pos0 or item.highlighted then
        return "highlight"
    end
    return "bookmark"
end

local function normalize_annotation(item, source)
    local quote, note
    if source == "annotations" then
        quote = first_string(item.text)
        note = first_string(item.note)
        -- Page bookmarks store auto text in `text` and have no drawer.
        if not item.drawer and not item.pos0 then
            note = first_string(item.note, item.text)
            quote = nil
        end
    else
        -- Legacy bookmarks: `notes` is the highlighted text, `text` is the user note.
        if item.highlighted or item.pos0 then
            quote = first_string(item.notes, item.text)
            note = first_string(item.note)
            if item.text and item.notes and item.text ~= item.notes then
                -- Auto-generated bookmark text looks like "Page 12 ... @ datetime"
                if not item.text:match("^Page%s") and not item.text:match("%s@%s%d%d%d%d%-") then
                    note = first_string(item.note, item.text)
                end
            end
        else
            note = first_string(item.note, item.notes, item.text)
        end
    end
    return {
        kind = annotation_kind(item),
        chapter = first_string(item.chapter),
        page = item.pageno or item.pageref or item.page,
        location = first_string(item.page, item.pos0),
        quote = quote,
        note = note,
        datetime = first_string(item.datetime_updated, item.datetime),
        color = first_string(item.color),
        drawer = first_string(item.drawer),
    }
end

function Highlights.extract(meta)
    meta = meta or {}
    local items = {}
    local seen = {}

    local function add_all(list, source)
        for i = 1, #list do
            local normalized = normalize_annotation(list[i], source)
            local key = table.concat({
                tostring(normalized.kind),
                tostring(normalized.location or ""),
                tostring(normalized.quote or ""),
                tostring(normalized.note or ""),
                tostring(normalized.datetime or ""),
            }, "\0")
            if not seen[key] then
                seen[key] = true
                items[#items + 1] = normalized
            end
        end
    end

    if meta.annotations then
        add_all(as_list(meta.annotations), "annotations")
    end
    if #items == 0 and meta.bookmarks then
        add_all(as_list(meta.bookmarks), "bookmarks")
    end
    if meta.highlight and #items == 0 then
        add_all(as_list(meta.highlight), "highlight")
    end

    table.sort(items, function(a, b)
        local ap = tonumber(a.page) or 0
        local bp = tonumber(b.page) or 0
        if ap ~= bp then
            return ap < bp
        end
        return tostring(a.datetime or "") < tostring(b.datetime or "")
    end)

    local props = meta.doc_props or {}
    local stats = meta.stats or {}
    return {
        title = first_string(props.title, stats.title) or "Untitled",
        author = first_string(props.authors, stats.authors) or "Unknown",
        language = first_string(props.language, stats.language),
        percent_finished = meta.percent_finished,
        last_xpointer = meta.last_xpointer,
        summary = meta.summary,
        items = items,
    }
end

--- Turn everything that some tool shows as a line break into \n, so that quoted text stays quoted:
-- also \v, \f, U+0085, U+2028 and U+2029 (here as UTF-8 bytes).
function Highlights.normalize_breaks(text)
    return (text:gsub("\r\n", "\n"):gsub("[\r\v\f]", "\n"):gsub("\194\133", "\n"):gsub("\226\128[\168\169]", "\n"))
end

local function md_escape(text)
    return Highlights.normalize_breaks(tostring(text or ""))
end

-- The book sets its title, author and chapter names. A line break in one must not start a line
-- of its own, which could pass as the reader's note.
local function md_line(text)
    return (md_escape(text):gsub("%s+", " "))
end

function Highlights.render_markdown(extracted, extra)
    extra = extra or {}
    local lines = {}
    lines[#lines + 1] = "# " .. md_line(extracted.title)
    lines[#lines + 1] = ""
    lines[#lines + 1] = "- **Author:** " .. md_line(extracted.author)
    if extracted.percent_finished then
        local pct = tonumber(extracted.percent_finished)
        if pct then
            if pct <= 1 then
                pct = pct * 100
            end
            lines[#lines + 1] = string.format("- **Progress:** %.1f%%", pct)
        end
    end
    if extracted.summary and extracted.summary.status then
        lines[#lines + 1] = "- **Status:** " .. md_line(extracted.summary.status)
    end
    if extra.source_file then
        lines[#lines + 1] = "- **File:** " .. md_line(extra.source_file)
    end
    if extra.exported_at then
        lines[#lines + 1] = "- **Exported:** " .. md_line(extra.exported_at)
    end
    lines[#lines + 1] = ""

    local highlights, bookmarks = {}, {}
    for i = 1, #extracted.items do
        local item = extracted.items[i]
        if item.kind == "bookmark" then
            bookmarks[#bookmarks + 1] = item
        else
            highlights[#highlights + 1] = item
        end
    end

    lines[#lines + 1] = "## Highlights"
    lines[#lines + 1] = ""
    if #highlights == 0 then
        lines[#lines + 1] = "_No highlights._"
        lines[#lines + 1] = ""
    else
        local current_chapter = nil
        for i = 1, #highlights do
            local item = highlights[i]
            local chapter = item.chapter or "Unknown chapter"
            if chapter ~= current_chapter then
                current_chapter = chapter
                lines[#lines + 1] = "### " .. md_line(chapter)
                lines[#lines + 1] = ""
            end
            if item.quote then
                for quote_line in (md_escape(item.quote) .. "\n"):gmatch("(.-)\n") do
                    lines[#lines + 1] = "> " .. quote_line
                end
                lines[#lines + 1] = ""
            end
            if item.note then
                lines[#lines + 1] = "**Note:** " .. md_escape(item.note)
                lines[#lines + 1] = ""
            end
            local meta_bits = {}
            if item.page then
                meta_bits[#meta_bits + 1] = "Page " .. tostring(item.page)
            elseif item.location then
                meta_bits[#meta_bits + 1] = tostring(item.location)
            end
            if item.datetime then
                meta_bits[#meta_bits + 1] = item.datetime
            end
            if item.color then
                meta_bits[#meta_bits + 1] = item.color
            end
            if #meta_bits > 0 then
                lines[#lines + 1] = "_" .. table.concat(meta_bits, " · ") .. "_"
                lines[#lines + 1] = ""
            end
        end
    end

    lines[#lines + 1] = "## Bookmarks"
    lines[#lines + 1] = ""
    if #bookmarks == 0 then
        lines[#lines + 1] = "_No bookmarks._"
        lines[#lines + 1] = ""
    else
        for i = 1, #bookmarks do
            local item = bookmarks[i]
            local bits = {}
            if item.chapter then
                bits[#bits + 1] = item.chapter
            end
            if item.page then
                bits[#bits + 1] = "page " .. tostring(item.page)
            end
            if item.datetime then
                bits[#bits + 1] = item.datetime
            end
            local label = #bits > 0 and table.concat(bits, " · ") or "Bookmark"
            lines[#lines + 1] = "- " .. md_line(label)
            if item.note then
                -- KOReader fills this with the chapter name when there is no note.
                lines[#lines + 1] = "  - " .. md_line(item.note)
            end
        end
        lines[#lines + 1] = ""
    end

    return table.concat(lines, "\n")
end

function Highlights.load_book(doc_path)
    local sidecar = Highlights.find_sidecar(doc_path)
    if not sidecar then
        return nil, "no sidecar metadata"
    end
    local raw, err = Fs.read(sidecar)
    if not raw then
        return nil, err
    end
    local meta, perr = Parser.parse(raw)
    if not meta then
        return nil, "failed to parse " .. sidecar .. ": " .. tostring(perr)
    end
    if type(meta) ~= "table" then
        return nil, "metadata is not a table"
    end
    return {
        doc_path = doc_path,
        sidecar = sidecar,
        raw = raw,
        hash = Hash.sha256(raw),
        meta = meta,
        extracted = Highlights.extract(meta),
        slug = Highlights.book_slug(meta, doc_path),
    }
end

function Highlights.scan_download_dir(download_dir)
    local books = {}
    if not Fs.is_dir(download_dir) then
        return books
    end
    Fs.walk_files(download_dir, function(path)
        if path:lower():match("%.epub$") then
            books[#books + 1] = path
        end
    end)
    -- Also pick up leftover .sdr folders whose EPUB is already gone.
    local function walk_sdr(dir)
        local entries = Fs.list(dir)
        for i = 1, #entries do
            local path = Fs.join(dir, entries[i])
            if Fs.is_dir(path) then
                if entries[i]:match("%.sdr$") then
                    local sidecar
                    local files = Fs.list(path)
                    for j = 1, #files do
                        if files[j]:match("^metadata%..+%.lua$") then
                            sidecar = Fs.join(path, files[j])
                            break
                        end
                    end
                    if sidecar then
                        local fake_doc = path:gsub("%.sdr$", ".epub")
                        local already = false
                        for k = 1, #books do
                            if books[k] == fake_doc then
                                already = true
                                break
                            end
                        end
                        if not already then
                            books[#books + 1] = fake_doc
                        end
                    end
                else
                    walk_sdr(path)
                end
            end
        end
    end
    walk_sdr(download_dir)
    table.sort(books)
    return books
end

return Highlights
