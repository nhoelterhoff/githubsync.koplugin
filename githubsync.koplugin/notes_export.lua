--[[--
Render a book's highlights and notes as one deterministic Markdown file.

The output depends only on the annotations, title, and author, so an unchanged
book always produces the same bytes and the same Git blob SHA. Volatile values
such as reading progress or the export time must stay out of it.
]]

local Compat = require("compat")
local Parser = require("lua_parser")
local Fs = require("fsutil")
local Hash = require("hash")
local Highlights = require("highlights")

local NotesExport = {}

local function text_or_nil(value)
    if type(value) == "number" then
        value = tostring(value)
    end
    if type(value) ~= "string" then
        return nil
    end
    value = value:gsub("\r\n", "\n"):gsub("\r", "\n"):gsub("[ \t]+\n", "\n")
    value = value:match("^%s*(.-)%s*$")
    return value ~= "" and value or nil
end

local function single_line(value)
    value = text_or_nil(value)
    return value and (value:gsub("%s+", " "))
end

local function sorted_numeric_keys(tbl)
    local keys = {}
    for k in pairs(tbl) do
        if type(k) == "number" then
            keys[#keys + 1] = k
        end
    end
    table.sort(keys)
    return keys
end

local function add_entry(entries, entry)
    if not entry.quote and not entry.note then
        return
    end
    entry.index = #entries + 1
    entries[entry.index] = entry
end

local function read_annotations(annotations)
    local entries = {}
    local keys = sorted_numeric_keys(annotations)
    for i = 1, #keys do
        local item = annotations[keys[i]]
        if type(item) == "table" then
            -- Page bookmarks have no drawer and hold generated text ("in Chapter 1").
            local is_highlight = item.drawer or item.pos0
            add_entry(entries, {
                quote = is_highlight and text_or_nil(item.text) or nil,
                note = text_or_nil(item.note),
                chapter = single_line(item.chapter),
                page = tonumber(item.pageno) or tonumber(item.page),
                datetime = single_line(item.datetime),
            })
        end
    end
    return entries
end

-- Old bookmarks carry generated text such as "Page 12 <passage> @ <datetime>",
-- translated to the UI language, unless the reader typed a note.
local function legacy_note(bookmark)
    local note = text_or_nil(bookmark.text)
    if not note or note == text_or_nil(bookmark.notes) or note:match("^Page %d") then
        return nil
    end
    local datetime = text_or_nil(bookmark.datetime)
    if datetime and note:find("@ " .. datetime, 1, true) then
        return nil
    end
    return note
end

--- Before `annotations`, highlights lived in highlight[page][n] and their notes
-- in bookmarks[n], linked by creation time and start position.
local function read_legacy(meta)
    local entries = {}
    local by_position = {}
    local function position_key(item)
        local pos = item.pos0
        if type(pos) == "table" then
            pos = tostring(pos.x) .. "," .. tostring(pos.y)
        end
        return tostring(item.datetime) .. "\0" .. tostring(pos)
    end

    local highlight = type(meta.highlight) == "table" and meta.highlight or {}
    local pages = sorted_numeric_keys(highlight)
    for i = 1, #pages do
        local on_page = highlight[pages[i]]
        local keys = type(on_page) == "table" and sorted_numeric_keys(on_page) or {}
        for j = 1, #keys do
            local item = on_page[keys[j]]
            if type(item) == "table" then
                local entry = {
                    quote = text_or_nil(item.text),
                    chapter = single_line(item.chapter),
                    page = pages[i],
                    datetime = single_line(item.datetime),
                }
                add_entry(entries, entry)
                by_position[position_key(item)] = entry
            end
        end
    end

    local bookmarks = type(meta.bookmarks) == "table" and meta.bookmarks or {}
    local keys = sorted_numeric_keys(bookmarks)
    -- Bookmarks were stored last position first.
    for i = #keys, 1, -1 do
        local item = bookmarks[keys[i]]
        if type(item) == "table" then
            local entry = by_position[position_key(item)]
            if entry then
                entry.note = legacy_note(item)
                entry.chapter = entry.chapter or single_line(item.chapter)
            else
                add_entry(entries, {
                    quote = (item.highlighted or item.pos0) and text_or_nil(item.notes) or nil,
                    note = legacy_note(item),
                    chapter = single_line(item.chapter),
                    page = tonumber(item.page),
                    datetime = single_line(item.datetime),
                })
            end
        end
    end
    return entries
end

--- List the highlights and notes in page order. Plain page bookmarks are left out.
function NotesExport.entries(meta)
    local entries
    if type(meta.annotations) == "table" then
        -- KOReader keeps the old tables after migrating, so they would bring
        -- deleted highlights back.
        entries = read_annotations(meta.annotations)
    else
        entries = read_legacy(meta)
    end
    -- KOReader stores annotations in reading order, which settles ties.
    table.sort(entries, function(a, b)
        local ap, bp = a.page or math.huge, b.page or math.huge
        if ap ~= bp then
            return ap < bp
        end
        return a.index < b.index
    end)
    return entries
end

function NotesExport.render(meta, doc_path)
    local entries = NotesExport.entries(meta)
    if #entries == 0 then
        return nil
    end
    local props = type(meta.doc_props) == "table" and meta.doc_props or {}
    local stats = type(meta.stats) == "table" and meta.stats or {}
    local filename = Fs.basename(doc_path)
    local title = single_line(props.title) or single_line(stats.title) or filename:gsub("%.[^.]+$", "")
    local author = text_or_nil(props.authors) or text_or_nil(stats.authors)

    local lines = { "# " .. title, "" }
    if author then
        lines[#lines + 1] = "- **Author:** " .. author:gsub("%s*\n%s*", ", ")
    end
    lines[#lines + 1] = "- **File:** " .. filename

    for i = 1, #entries do
        local entry = entries[i]
        local heading = {}
        heading[#heading + 1] = entry.chapter
        heading[#heading + 1] = entry.page and string.format("Page %d", entry.page) or nil
        heading[#heading + 1] = entry.datetime
        lines[#lines + 1] = ""
        lines[#lines + 1] = "## " .. (#heading > 0 and table.concat(heading, " · ") or "Highlight")
        if entry.quote then
            lines[#lines + 1] = ""
            for line in (entry.quote .. "\n"):gmatch("(.-)\n") do
                lines[#lines + 1] = line == "" and ">" or "> " .. line
            end
        end
        if entry.note then
            lines[#lines + 1] = ""
            lines[#lines + 1] = "**Note:** " .. entry.note
        end
    end
    return table.concat(lines, "\n") .. "\n"
end

local function sanitize_component(name)
    -- Characters Windows refuses would break a checkout of the repository.
    name = name:gsub("[\1-\31\127<>:\"\\|%?%*]", " "):gsub("%s+", " ")
    name = name:gsub("^[%s%.]+", ""):gsub("[%s%.]+$", "")
    return name ~= "" and name or "book"
end

--- Remote path for a book's notes. Subfolders of download_dir are kept, so two
-- books with the same filename never share a file.
function NotesExport.remote_path(doc_path, download_dir, notes_path)
    local real_doc, real_root = Fs.realpath(doc_path), Fs.realpath(download_dir)
    local parts = { notes_path }
    local filename = sanitize_component((Fs.basename(doc_path):gsub("%.[^.]+$", "")))
    if Fs.is_within(real_doc, real_root) then
        local rel = Fs.normalize(real_doc):sub(#Fs.normalize(real_root) + 2)
        for folder in Fs.dirname(rel):gmatch("[^/]+") do
            if folder ~= "." then
                parts[#parts + 1] = sanitize_component(folder)
            end
        end
    elseif Fs.is_file(Fs.join(download_dir, (Fs.basename(doc_path):gsub("%.[^.]+$", ".epub")))) then
        -- Opened from elsewhere, but a synced book already owns this name.
        filename = filename .. "-" .. Hash.sha256(real_doc):sub(1, 8)
    end
    parts[#parts + 1] = filename .. ".md"
    return table.concat(parts, "/")
end

local function find_sidecar(doc_path)
    local sidecar = Highlights.find_sidecar(doc_path)
    if sidecar then
        return sidecar
    end
    -- KOReader can keep sidecars in its own folder instead of next to the book.
    local DocSettings = Compat.try_require("docsettings")
    if type(DocSettings) == "table" and DocSettings.findSidecarFile then
        local ok, path = pcall(DocSettings.findSidecarFile, DocSettings, doc_path)
        return ok and path or nil
    end
    return nil
end

--- Build { doc_path, path, content, sha } for a book, or nil if it has no notes.
-- live_meta replaces the sidecar for an open book, whose sidecar is out of date.
function NotesExport.build(doc_path, cfg, live_meta)
    local meta = live_meta
    if not meta then
        local sidecar = find_sidecar(doc_path)
        if not sidecar then
            return nil
        end
        local err
        meta, err = Parser.parse_file(sidecar)
        if type(meta) ~= "table" then
            return nil, "failed to parse " .. sidecar .. ": " .. tostring(err or "not a table")
        end
    end
    local content = NotesExport.render(meta, doc_path)
    if not content then
        return nil
    end
    return {
        doc_path = doc_path,
        path = NotesExport.remote_path(doc_path, cfg.download_dir, cfg.notes_path),
        content = content,
        sha = Hash.git_blob_sha(content),
    }
end

return NotesExport
