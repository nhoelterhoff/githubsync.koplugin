--[[--
Filesystem helpers with KOReader lfs when available and a POSIX fallback
for the desktop test suite.
]]

local Compat = require("compat")

local Fs = {}

local lfs = Compat.lfs()

local function popen_lines(cmd)
    local pipe = io.popen(cmd, "r")
    if not pipe then
        return {}
    end
    local lines = {}
    for line in pipe:lines() do
        lines[#lines + 1] = line
    end
    pipe:close()
    return lines
end

function Fs.exists(path)
    if not path or path == "" then
        return false
    end
    if lfs then
        return lfs.attributes(path, "mode") ~= nil
    end
    local f = io.open(path, "rb")
    if f then
        f:close()
        return true
    end
    -- Directory check
    local ok = os.rename(path, path)
    return ok and true or false
end

function Fs.is_file(path)
    if lfs then
        return lfs.attributes(path, "mode") == "file"
    end
    local f = io.open(path, "rb")
    if not f then
        return false
    end
    f:close()
    -- Directories can sometimes be opened on some systems; reject those.
    return not Fs.is_dir(path)
end

function Fs.is_dir(path)
    if lfs then
        return lfs.attributes(path, "mode") == "directory"
    end
    local lines = popen_lines(string.format('test -d %q && echo yes', path))
    return lines[1] == "yes"
end

function Fs.size(path)
    if lfs then
        return lfs.attributes(path, "size")
    end
    local f = io.open(path, "rb")
    if not f then
        return nil
    end
    local size = f:seek("end")
    f:close()
    return size
end

function Fs.mtime(path)
    if lfs then
        return lfs.attributes(path, "modification")
    end
    local lines = popen_lines(string.format("stat -c %%Y %q 2>/dev/null", path))
    return tonumber(lines[1])
end

function Fs.mkdir(path)
    if not path or path == "" then
        return nil, "empty path"
    end
    if Fs.is_dir(path) then
        return true
    end
    if lfs then
        local ok, err = lfs.mkdir(path)
        if ok or Fs.is_dir(path) then
            return true
        end
        return nil, err
    end
    local rc = os.execute(string.format("mkdir -p %q", path))
    if rc == 0 or rc == true or Fs.is_dir(path) then
        return true
    end
    return nil, "mkdir failed: " .. path
end

function Fs.mkdir_p(path)
    if not path or path == "" or path == "/" then
        return true
    end
    path = path:gsub("/+$", "")
    if Fs.is_dir(path) then
        return true
    end
    local parent = path:match("^(.*)/[^/]+$")
    if parent and parent ~= "" and parent ~= path then
        local ok, err = Fs.mkdir_p(parent)
        if not ok then
            return nil, err
        end
    end
    return Fs.mkdir(path)
end

function Fs.list(path)
    local entries = {}
    if lfs then
        if not Fs.is_dir(path) then
            return entries
        end
        for name in lfs.dir(path) do
            if name ~= "." and name ~= ".." then
                entries[#entries + 1] = name
            end
        end
        table.sort(entries)
        return entries
    end
    if not Fs.is_dir(path) then
        return entries
    end
    local lines = popen_lines(string.format("ls -1A %q 2>/dev/null", path))
    for i = 1, #lines do
        entries[#entries + 1] = lines[i]
    end
    table.sort(entries)
    return entries
end

function Fs.read(path)
    local f, err = io.open(path, "rb")
    if not f then
        return nil, err
    end
    local data = f:read("*a")
    f:close()
    return data
end

function Fs.write(path, data)
    local parent = path:match("^(.*)/[^/]+$")
    if parent and parent ~= "" then
        local ok, err = Fs.mkdir_p(parent)
        if not ok then
            return nil, err
        end
    end
    local f, err = io.open(path, "wb")
    if not f then
        return nil, err
    end
    local ok, werr = f:write(data or "")
    f:close()
    if not ok then
        return nil, werr
    end
    return true
end

function Fs.remove(path)
    if not Fs.exists(path) then
        return true
    end
    local ok, err = os.remove(path)
    if ok then
        return true
    end
    return nil, err
end

function Fs.join(...)
    local parts = { ... }
    local out = {}
    for i = 1, #parts do
        local p = parts[i]
        if p and p ~= "" then
            p = tostring(p)
            if #out == 0 then
                out[1] = p:gsub("/+$", "")
                if out[1] == "" then
                    out[1] = "/"
                end
            else
                out[#out + 1] = p:gsub("^/+", ""):gsub("/+$", "")
            end
        end
    end
    return table.concat(out, "/")
end

function Fs.basename(path)
    return (path:gsub("/+$", ""):match("([^/]+)$")) or path
end

function Fs.dirname(path)
    local dir = path:gsub("/+$", ""):match("^(.*)/[^/]+$")
    if not dir or dir == "" then
        return "."
    end
    return dir
end

function Fs.normalize(path)
    if not path then
        return nil
    end
    path = path:gsub("\\", "/")
    local abs = path:sub(1, 1) == "/"
    local parts = {}
    for part in path:gmatch("[^/]+") do
        if part == ".." then
            if #parts > 0 and parts[#parts] ~= ".." then
                parts[#parts] = nil
            elseif not abs then
                parts[#parts + 1] = part
            end
        elseif part ~= "." and part ~= "" then
            parts[#parts + 1] = part
        end
    end
    local joined = table.concat(parts, "/")
    if abs then
        return "/" .. joined
    end
    return joined == "" and "." or joined
end

--- Resolve symlinks (Android's /sdcard, for example). A missing file is
-- resolved through its folder. Returns the path unchanged outside KOReader.
function Fs.realpath(path)
    local ffiutil = Compat.try_require("ffi/util")
    if type(ffiutil) ~= "table" or type(ffiutil.realpath) ~= "function" then
        return path
    end
    local resolved = ffiutil.realpath(path)
    if resolved then
        return resolved
    end
    local dir = ffiutil.realpath(Fs.dirname(path))
    return dir and Fs.join(dir, Fs.basename(path)) or path
end

function Fs.is_within(path, root)
    if not path or not root then
        return false
    end
    local np = Fs.normalize(path)
    local nr = Fs.normalize(root)
    if np == nr then
        return true
    end
    local prefix = nr
    if prefix:sub(-1) ~= "/" then
        prefix = prefix .. "/"
    end
    return np:sub(1, #prefix) == prefix
end

function Fs.atomic_write(dest, data)
    local tmp = dest .. ".githubsync.tmp"
    local ok, err = Fs.write(tmp, data)
    if not ok then
        Fs.remove(tmp)
        return nil, err
    end
    -- vfat (Kindle) cannot rename over an existing file.
    if Fs.exists(dest) then
        local rok, rerr = Fs.remove(dest)
        if not rok then
            Fs.remove(tmp)
            return nil, rerr
        end
    end
    local renamed, rerr = os.rename(tmp, dest)
    if not renamed then
        -- Fallback copy if rename across filesystems fails.
        local copied, cerr = Fs.write(dest, data)
        Fs.remove(tmp)
        if not copied then
            return nil, rerr or cerr
        end
    end
    return true
end

function Fs.atomic_write_file_from(tmp, dest)
    if Fs.exists(dest) then
        local rok, rerr = Fs.remove(dest)
        if not rok then
            Fs.remove(tmp)
            return nil, rerr
        end
    end
    local renamed, rerr = os.rename(tmp, dest)
    if not renamed then
        local data, err = Fs.read(tmp)
        if not data then
            Fs.remove(tmp)
            return nil, err
        end
        local copied, cerr = Fs.write(dest, data)
        Fs.remove(tmp)
        if not copied then
            return nil, rerr or cerr
        end
    end
    return true
end

function Fs.remove_tree(path, root)
    if root and not Fs.is_within(path, root) then
        return nil, "refusing to delete path outside allowed root"
    end
    if not Fs.exists(path) then
        return true
    end
    if Fs.is_dir(path) then
        local entries = Fs.list(path)
        for i = 1, #entries do
            local child = Fs.join(path, entries[i])
            local ok, err = Fs.remove_tree(child, root or path)
            if not ok then
                return nil, err
            end
        end
        if lfs then
            local ok, err = lfs.rmdir(path)
            if not ok then
                -- Some platforms need os.remove for directories.
                ok, err = os.remove(path)
            end
            if not ok and Fs.exists(path) then
                return nil, err
            end
        else
            local rc = os.execute(string.format("rmdir %q", path))
            if not (rc == 0 or rc == true) and Fs.exists(path) then
                return nil, "rmdir failed: " .. path
            end
        end
        return true
    end
    return Fs.remove(path)
end

function Fs.walk_files(root, callback)
    if not Fs.is_dir(root) then
        return
    end
    local function walk(dir)
        local entries = Fs.list(dir)
        for i = 1, #entries do
            local path = Fs.join(dir, entries[i])
            if Fs.is_dir(path) then
                walk(path)
            elseif Fs.is_file(path) then
                callback(path)
            end
        end
    end
    walk(root)
end

return Fs
