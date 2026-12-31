--[[--
GitHub REST client for listing, downloading, and uploading repository files.

Uses KOReader's ssl.https + ltn12 when available. Tests inject a mock
transport with the same request() signature.
]]

local Compat = require("compat")
local Base64 = require("base64")
local Fs = require("fsutil")

local GitHubAPI = {}
GitHubAPI.__index = GitHubAPI

GitHubAPI.USER_AGENT = "githubsync.koplugin"
GitHubAPI.API_ROOT = "https://api.github.com"
GitHubAPI.MAX_UPLOAD_BYTES = 100 * 1024 * 1024

local function url_encode(str)
    return (tostring(str):gsub("([^%w%-_%.~])", function(c)
        return string.format("%%%02X", string.byte(c))
    end))
end

local function encode_path(path)
    local parts = {}
    for part in tostring(path):gmatch("[^/]+") do
        parts[#parts + 1] = url_encode(part)
    end
    return table.concat(parts, "/")
end

function GitHubAPI.encode_path(path)
    return encode_path(path)
end

local MAX_REDIRECTS = 5

local function copy_headers(headers)
    local out = {}
    if headers then
        for k, v in pairs(headers) do
            out[k] = v
        end
    end
    return out
end

local function get_header_ci(headers, target)
    if type(headers) ~= "table" then
        return nil
    end
    local needle = target:lower()
    for k, v in pairs(headers) do
        if type(k) == "string" and k:lower() == needle then
            return v
        end
    end
    return nil
end

local function delete_header_ci(headers, target)
    if type(headers) ~= "table" then
        return
    end
    local needle = target:lower()
    for k in pairs(headers) do
        if type(k) == "string" and k:lower() == needle then
            headers[k] = nil
        end
    end
end

local function parse_url_origin(url)
    if type(url) ~= "string" then
        return nil, nil, nil
    end
    local scheme, authority, path = url:match("^([%a][%w%+%-%.]*)://([^/%?#]+)([^%?#]*)")
    if not scheme or not authority then
        return nil, nil, nil
    end
    return scheme:lower(), authority:lower(), path or ""
end

local function resolve_redirect_url(base_url, location)
    if type(location) ~= "string" then
        return nil
    end
    local loc = location:match("^%s*(.-)%s*$")
    if loc == "" then
        return nil
    end
    if loc:match("^[%a][%w%+%-%.]*://") then
        return loc
    end
    local scheme, authority, base_path = parse_url_origin(base_url)
    if not scheme or not authority then
        return nil
    end
    if loc:sub(1, 2) == "//" then
        return scheme .. ":" .. loc
    end
    if loc:sub(1, 1) == "/" then
        return scheme .. "://" .. authority .. loc
    end
    local dir = base_path:match("^(.*)/[^/]*$") or ""
    if dir == "" then
        return scheme .. "://" .. authority .. "/" .. loc
    end
    return scheme .. "://" .. authority .. dir .. "/" .. loc
end

local function is_redirect_status(code)
    return code == 301 or code == 302 or code == 303 or code == 307 or code == 308
end

-- KOReader ships this bundle and runs from its install directory. The second
-- path covers Linux distributions that leave the bundle to the system.
local CA_BUNDLES = { "data/ca-bundle.crt", "/etc/ssl/certs/ca-certificates.crt" }

local function certificate_name_matches(pattern, host)
    pattern = pattern:lower()
    if pattern == host then
        return true
    end
    -- A wildcard stands for exactly one leftmost label: *.example.com.
    local suffix = pattern:match("^%*(%.[^%.%*]+%.[^%*]+)$")
    if not suffix or host:sub(-#suffix) ~= suffix then
        return false
    end
    local label = host:sub(1, #host - #suffix)
    return label ~= "" and not label:find(".", 1, true)
end

--- LuaSec checks the certificate chain but not who it was issued to.
function GitHubAPI.certificate_matches_host(cert, host)
    local extensions = cert and cert:extensions()
    local alt_names = extensions and extensions["2.5.29.17"]
    local names = alt_names and alt_names.dNSName or {}
    host = tostring(host):lower()
    for i = 1, #names do
        if certificate_name_matches(names[i], host) then
            return true
        end
    end
    return false
end

--- A LuaSocket `create` function that opens a verified TLS connection.
-- LuaSec's defaults verify nothing, and https.request accepts no custom one.
local function verified_tls_create(socket, ssl, https, cafile)
    return function()
        local conn = { sock = socket.try(socket.tcp()) }
        local set_timeout = getmetatable(conn.sock).__index.settimeout
        function conn:settimeout()
            return set_timeout(self.sock, https.TIMEOUT)
        end
        function conn:close()
            return self.sock:close()
        end
        function conn:connect(host, port)
            socket.try(self.sock:connect(host, port))
            self.sock = socket.try(ssl.wrap(self.sock, {
                mode = "client",
                protocol = "any",
                options = { "all", "no_sslv2", "no_sslv3", "no_tlsv1" },
                verify = { "peer", "fail_if_no_peer_cert" },
                cafile = cafile,
            }))
            self.sock:sni(host)
            self.sock:settimeout(https.TIMEOUT)
            socket.try(self.sock:dohandshake())
            if not GitHubAPI.certificate_matches_host(self.sock:getpeercertificate(), host) then
                socket.try(nil, "certificate is not valid for " .. tostring(host))
            end
            local methods = getmetatable(self.sock).__index
            for name, method in pairs(methods) do
                if type(method) == "function" then
                    conn[name] = function(wrapper, ...)
                        return method(wrapper.sock, ...)
                    end
                end
            end
            return 1
        end
        return conn
    end
end

local function find_ca_bundle()
    for i = 1, #CA_BUNDLES do
        if Fs.is_file(CA_BUNDLES[i]) then
            return CA_BUNDLES[i]
        end
    end
    return nil
end

local function default_http_request(opts)
    local https = Compat.try_require("ssl.https")
    local http = Compat.try_require("socket.http")
    local ltn12 = Compat.try_require("ltn12")
    local socketutil = Compat.try_require("socketutil")
    if (not https and not http) or not ltn12 then
        return nil, "HTTPS libraries are not available"
    end

    if socketutil and socketutil.set_timeout then
        local timeout = opts.timeout or 30
        local maxtime = opts.maxtime or 120
        pcall(function()
            socketutil:set_timeout(timeout, maxtime)
        end)
    else
        if https then
            https.TIMEOUT = opts.timeout or 30
        end
        if http then
            http.TIMEOUT = opts.timeout or 30
        end
    end

    local function reset_timeout()
        if socketutil and socketutil.reset_timeout then
            pcall(function()
                socketutil:reset_timeout()
            end)
        end
    end

    local current_url = opts.url
    local current_method = opts.method or "GET"
    local current_body = opts.body
    local current_headers = copy_headers(opts.headers)

    for hop = 0, MAX_REDIRECTS do
        local sink_table = {}
        local file_handle
        local sink
        if opts.dest_path then
            file_handle = io.open(opts.dest_path, "wb")
            if not file_handle then
                reset_timeout()
                return nil, "cannot open " .. opts.dest_path
            end
            sink = ltn12.sink.file(file_handle)
        else
            sink = ltn12.sink.table(sink_table)
        end

        local req_headers = copy_headers(current_headers)
        local request = {
            url = current_url,
            method = current_method,
            headers = req_headers,
            sink = sink,
            -- LuaSec rejects a truthy `redirect`, but when it is omitted LuaSocket
            -- follows GET redirects itself and forwards Authorization to any host.
            maxredirects = 0,
        }
        if current_body then
            request.source = ltn12.source.string(current_body)
            req_headers["Content-Length"] = tostring(#current_body)
        end

        local scheme = parse_url_origin(current_url)
        local transport = scheme == "http" and http or https
        local tls_error
        if scheme == "https" and https and opts.tls_verify ~= false then
            local socket = Compat.try_require("socket")
            local ssl = Compat.try_require("ssl")
            local cafile = find_ca_bundle()
            if not (socket and ssl and http) then
                tls_error = "TLS libraries are not available"
            elseif not cafile then
                tls_error = "cannot verify TLS certificates: no CA bundle found"
            elseif http.PROXY then
                tls_error = "proxy not supported"
            else
                transport = http
                -- Not every LuaSocket version picks 443 for an https URL.
                local _, authority = parse_url_origin(current_url)
                request.port = tonumber(authority and authority:match(":(%d+)$")) or 443
                request.create = verified_tls_create(socket, ssl, https, cafile)
                request.redirect = false
            end
        end
        if tls_error then
            if file_handle then
                pcall(function()
                    file_handle:close()
                end)
            end
            if opts.dest_path then
                Fs.remove(opts.dest_path)
            end
            reset_timeout()
            return nil, tls_error
        end
        if not transport then
            if file_handle then
                pcall(function()
                    file_handle:close()
                end)
            end
            if opts.dest_path then
                Fs.remove(opts.dest_path)
            end
            reset_timeout()
            return nil, (scheme == "http" and "HTTP" or "HTTPS") .. " libraries are not available"
        end

        local ok, code, headers, status = transport.request(request)
        if not ok then
            if file_handle then
                pcall(function()
                    file_handle:close()
                end)
            end
            if opts.dest_path then
                Fs.remove(opts.dest_path)
            end
            reset_timeout()
            local err = tostring(code or "network request failed")
            if err:find("certificate verify failed", 1, true) then
                err = err .. " (check the device's date and time)"
            end
            return nil, err
        end

        local num_code = tonumber(code) or code
        local location = is_redirect_status(num_code) and get_header_ci(headers, "location") or nil
        if location and location ~= "" then
            if hop >= MAX_REDIRECTS then
                if opts.dest_path then
                    Fs.remove(opts.dest_path)
                end
                reset_timeout()
                return nil, "too many redirects"
            end

            local next_url = resolve_redirect_url(current_url, location)
            if not next_url then
                if opts.dest_path then
                    Fs.remove(opts.dest_path)
                end
                reset_timeout()
                return nil, "invalid redirect location"
            end

            local prev_scheme, prev_authority = parse_url_origin(current_url)
            local next_scheme, next_authority = parse_url_origin(next_url)
            if prev_scheme == "https" and next_scheme ~= "https" then
                if opts.dest_path then
                    Fs.remove(opts.dest_path)
                end
                reset_timeout()
                return nil, "refusing redirect from HTTPS to " .. tostring(next_scheme)
            end
            if prev_authority ~= next_authority then
                delete_header_ci(current_headers, "authorization")
            end

            if num_code == 301 or num_code == 302 or num_code == 303 then
                if current_method ~= "GET" and current_method ~= "HEAD" then
                    current_method = "GET"
                end
                current_body = nil
                delete_header_ci(current_headers, "content-length")
                delete_header_ci(current_headers, "content-type")
            end

            current_url = next_url
        else
            reset_timeout()
            local body = opts.dest_path and "" or table.concat(sink_table)
            return num_code, body, headers, status
        end
    end

    if opts.dest_path then
        Fs.remove(opts.dest_path)
    end
    reset_timeout()
    return nil, "too many redirects"
end

GitHubAPI.default_http_request = default_http_request

function GitHubAPI:new(config, http_request, auth)
    local obj = {
        config = config,
        http_request = http_request or default_http_request,
        auth = auth,
        json = Compat.json(),
    }
    return setmetatable(obj, self)
end

function GitHubAPI:headers(extra)
    local headers = {
        ["Accept"] = "application/vnd.github+json",
        ["User-Agent"] = GitHubAPI.USER_AGENT,
        ["X-GitHub-Api-Version"] = "2022-11-28",
    }
    if self.config and self.config.token and self.config.token ~= "" then
        headers["Authorization"] = "Bearer " .. self.config.token
    end
    if extra then
        for k, v in pairs(extra) do
            headers[k] = v
        end
    end
    return headers
end

function GitHubAPI:api_root()
    local base = self.config and self.config.api_base
    if type(base) == "string" and base ~= "" then
        return (base:gsub("/+$", ""))
    end
    return GitHubAPI.API_ROOT
end

function GitHubAPI:repo_url(suffix)
    return string.format(
        "%s/repos/%s/%s%s",
        self:api_root(),
        url_encode(self.config.owner),
        url_encode(self.config.repo),
        suffix or ""
    )
end

local function copy_request_opts(opts, token)
    local copy = {}
    for k, v in pairs(opts) do
        copy[k] = v
    end
    local headers = {}
    if opts.headers then
        for k, v in pairs(opts.headers) do
            headers[k] = v
        end
    end
    if token and token ~= "" then
        headers["Authorization"] = "Bearer " .. token
    end
    copy.headers = headers
    return copy
end

function GitHubAPI:request(opts)
    opts.timeout = opts.timeout or self.timeout
    opts.maxtime = opts.maxtime or self.maxtime
    if self.config then
        opts.tls_verify = self.config.tls_verify
    end
    local req_opts = opts
    if self.auth and not opts._skip_auth_refresh then
        if self.auth:needs_refresh() then
            local token = self.auth:get_valid_token()
            if token and token ~= "" then
                if self.config then
                    self.config.token = token
                end
                req_opts = copy_request_opts(opts, token)
            end
        elseif self.config and (not self.config.token or self.config.token == "") then
            local token = self.auth:get_valid_token()
            if token and token ~= "" then
                self.config.token = token
                req_opts = copy_request_opts(opts, token)
            end
        end
    end

    local code, body, headers, status = self.http_request(req_opts)
    if not code then
        return nil, body or status or "request failed"
    end

    if code == 401 and self.auth and not opts._retried_401 and not opts._skip_auth_refresh then
        local state = self.auth:load()
        if state and type(state.refresh_token) == "string" and state.refresh_token ~= "" then
            local refreshed = self.auth:get_valid_token({ force_refresh = true })
            if refreshed and refreshed ~= "" then
                if self.config then
                    self.config.token = refreshed
                end
                if req_opts.dest_path then
                    Fs.remove(req_opts.dest_path)
                end
                local retry_opts = copy_request_opts(req_opts, refreshed)
                retry_opts._retried_401 = true
                local rcode, rbody, rheaders, rstatus = self.http_request(retry_opts)
                if not rcode then
                    return nil, rbody or rstatus or "request failed"
                end
                return rcode, rbody, rheaders, rstatus
            end
        end
    end

    return code, body, headers, status
end

function GitHubAPI:decode_json(body)
    if not body or body == "" then
        return nil, "empty response"
    end
    local data, err = self.json.decode(body)
    if not data then
        return nil, err or "invalid JSON"
    end
    return data
end

function GitHubAPI:error_message(code, body)
    local data = body and self.json.decode(body)
    if type(data) == "table" and data.message then
        local message = tostring(data.message)
        -- "Repository creation failed." alone does not say why.
        for _, detail in ipairs(type(data.errors) == "table" and data.errors or {}) do
            if type(detail) == "table" and type(detail.message) == "string" then
                message = message .. " " .. detail.message
            end
        end
        return string.format("GitHub HTTP %s: %s", tostring(code), message)
    end
    return string.format("GitHub HTTP %s", tostring(code))
end

function GitHubAPI:test_connection()
    local code, body = self:request({
        url = self:repo_url(""),
        method = "GET",
        headers = self:headers(),
    })
    if not code then
        return nil, body
    end
    if code ~= 200 then
        return nil, self:error_message(code, body)
    end
    local data, err = self:decode_json(body)
    if not data then
        return nil, err
    end
    return {
        full_name = data.full_name,
        private = data.private,
        default_branch = data.default_branch,
        permissions = data.permissions,
    }
end

function GitHubAPI:get_latest_release()
    local url = self:repo_url("/releases/latest")
    local code, body = self:request({
        url = url,
        method = "GET",
        headers = self:headers(),
    })
    if not code then
        return nil, body
    end
    if code == 404 then
        return nil, "no published release found", 404
    end
    if code ~= 200 then
        return nil, self:error_message(code, body), code
    end
    local data, err = self:decode_json(body)
    if not data then
        return nil, err
    end
    if type(data.tag_name) ~= "string" or data.tag_name == "" then
        return nil, "missing tag_name in release response"
    end
    return {
        tag_name = data.tag_name,
        name = data.name,
        target_commitish = data.target_commitish,
    }
end

function GitHubAPI:get_branch_sha(branch)
    local ref = branch or self.config.branch
    local url = self:repo_url("/commits/" .. url_encode(ref))
    local code, body = self:request({
        url = url,
        method = "GET",
        headers = self:headers(),
    })
    if not code then
        return nil, body
    end
    if code ~= 200 then
        return nil, self:error_message(code, body)
    end
    local data, err = self:decode_json(body)
    if not data then
        return nil, err
    end
    if type(data.sha) ~= "string" or data.sha == "" then
        return nil, "missing commit sha in response"
    end
    return data.sha, data
end

function GitHubAPI:get_tree(ref)
    local tree_ref = ref or self.config.branch
    local url = self:repo_url("/git/trees/" .. url_encode(tree_ref) .. "?recursive=1")
    local code, body = self:request({
        url = url,
        method = "GET",
        headers = self:headers(),
    })
    if not code then
        return nil, body
    end
    if code ~= 200 then
        return nil, self:error_message(code, body)
    end
    local data, err = self:decode_json(body)
    if not data then
        return nil, err
    end
    return data
end

function GitHubAPI:list_contents(path)
    local encoded = path and path ~= "" and ("/" .. encode_path(path)) or ""
    local url = self:repo_url("/contents" .. encoded .. "?ref=" .. url_encode(self.config.branch))
    local code, body = self:request({
        url = url,
        method = "GET",
        headers = self:headers(),
    })
    if not code then
        return nil, body
    end
    if code == 404 then
        return {}
    end
    if code ~= 200 then
        return nil, self:error_message(code, body)
    end
    local data, err = self:decode_json(body)
    if not data then
        return nil, err
    end
    if data.type == "file" then
        return { data }
    end
    return data
end

--- One page of up to 100 commits that changed a path, newest first. `since` and `till` are optional UTC times.
function GitHubAPI:list_commits(path, since, page, till)
    local url = self:repo_url("/commits?path=" .. url_encode(path) .. "&sha=" .. url_encode(self.config.branch)
        .. "&per_page=100&page=" .. (page or 1) .. (since and "&since=" .. url_encode(since) or "")
        .. (till and "&until=" .. url_encode(till) or ""))
    local code, body = self:request({
        url = url,
        method = "GET",
        headers = self:headers(),
    })
    if not code then
        return nil, body
    end
    if code ~= 200 then
        return nil, self:error_message(code, body)
    end
    return self:decode_json(body)
end

local function is_epub(path)
    return path:lower():match("%.epub$") ~= nil
end

--- Returns the EPUB list, plus a path -> blob SHA map of the whole repository
-- when GitHub returned a complete tree (nil if it had to be walked instead).
function GitHubAPI:list_epubs()
    local prefix = self.config.epubs_path or "epubs"
    local tree, err = self:get_tree()
    local files = {}
    local blobs = {}

    if tree and type(tree.tree) == "table" then
        for i = 1, #tree.tree do
            local entry = tree.tree[i]
            if entry.type == "blob" and type(entry.path) == "string" then
                local path = entry.path
                blobs[path] = entry.sha
                local rel
                if path == prefix then
                    rel = nil
                elseif path:sub(1, #prefix + 1) == prefix .. "/" then
                    rel = path:sub(#prefix + 2)
                end
                if rel and is_epub(rel) then
                    files[#files + 1] = {
                        path = path,
                        rel = rel,
                        sha = entry.sha,
                        size = entry.size,
                    }
                end
            end
        end
        if not tree.truncated then
            table.sort(files, function(a, b)
                return a.rel < b.rel
            end)
            return files, blobs
        end
        -- Fall through to a contents walk if the recursive tree was cut off.
    elseif err then
        -- A truncated tree can fall back to a contents walk. Any other tree
        -- error is fatal so a failed listing can never trigger deletes.
        if not tostring(err):find("404") and not (tree and tree.truncated) then
            return nil, err
        end
    end

    local walked, walk_err = self:walk_epubs(prefix, "")
    if not walked then
        return nil, walk_err or err or "unable to list EPUB files"
    end
    return walked
end

function GitHubAPI:walk_epubs(remote_dir, rel_dir)
    local listing, err = self:list_contents(remote_dir)
    if not listing then
        return nil, err
    end
    local files = {}
    for i = 1, #listing do
        local entry = listing[i]
        local name = entry.name
        local rel = rel_dir ~= "" and (rel_dir .. "/" .. name) or name
        if entry.type == "dir" then
            local nested, nerr = self:walk_epubs(entry.path, rel)
            if not nested then
                return nil, nerr
            end
            for j = 1, #nested do
                files[#files + 1] = nested[j]
            end
        elseif entry.type == "file" and is_epub(name) then
            files[#files + 1] = {
                path = entry.path,
                rel = rel,
                sha = entry.sha,
                size = entry.size,
            }
        end
    end
    table.sort(files, function(a, b)
        return a.rel < b.rel
    end)
    return files
end

function GitHubAPI:download_file(remote_path, dest_path, ref)
    local parent = Fs.dirname(dest_path)
    local ok, err = Fs.mkdir_p(parent)
    if not ok then
        return nil, err
    end
    local tmp = dest_path .. ".githubsync.tmp"
    Fs.remove(tmp)
    local file_ref = ref or self.config.branch
    local url = self:repo_url("/contents/" .. encode_path(remote_path) .. "?ref=" .. url_encode(file_ref))
    local code, body = self:request({
        url = url,
        method = "GET",
        headers = self:headers({
            ["Accept"] = "application/vnd.github.raw",
        }),
        dest_path = tmp,
        timeout = 30,
        maxtime = 300,
    })
    if not code then
        Fs.remove(tmp)
        return nil, body
    end
    if code ~= 200 then
        local err_body = body
        if (not err_body or err_body == "") and Fs.is_file(tmp) then
            err_body = Fs.read(tmp)
        end
        Fs.remove(tmp)
        return nil, self:error_message(code, err_body)
    end
    if not Fs.is_file(tmp) then
        -- Mock transports may return the bytes in `body` instead of writing dest_path.
        if type(body) == "string" and body ~= "" then
            local wok, werr = Fs.write(tmp, body)
            if not wok then
                return nil, werr
            end
        else
            return nil, "download produced no file"
        end
    end
    local moved, merr = Fs.atomic_write_file_from(tmp, dest_path)
    if not moved then
        Fs.remove(tmp)
        return nil, merr
    end
    return true
end

function GitHubAPI:get_file_meta(remote_path)
    local url = self:repo_url("/contents/" .. encode_path(remote_path) .. "?ref=" .. url_encode(self.config.branch))
    local code, body = self:request({
        url = url,
        method = "GET",
        headers = self:headers({
            ["Accept"] = "application/vnd.github.object+json",
        }),
    })
    if not code then
        return nil, body
    end
    if code == 404 then
        return nil
    end
    if code ~= 200 then
        return nil, self:error_message(code, body), code
    end
    local data, err = self:decode_json(body)
    if not data then
        return nil, err
    end
    return data
end

--- Create or update a file. `sha` is the blob being replaced: nil looks it up,
-- any other falsy value means the file is known not to exist yet.
-- Failures return nil, message, and the HTTP status when there was a response.
function GitHubAPI:put_file(remote_path, content, message, sha)
    if type(content) ~= "string" then
        return nil, "content must be a string"
    end
    if #content > GitHubAPI.MAX_UPLOAD_BYTES then
        return nil, "file exceeds GitHub's 100 MB upload limit"
    end
    if sha == nil then
        local meta = self:get_file_meta(remote_path)
        if type(meta) == "table" and meta.sha then
            sha = meta.sha
        end
    end
    local payload = {
        message = message or ("Update " .. remote_path),
        content = Base64.encode(content),
        branch = self.config.branch,
    }
    if sha then
        payload.sha = sha
    end
    local body, enc_err = self.json.encode(payload)
    if not body then
        return nil, enc_err
    end
    local url = self:repo_url("/contents/" .. encode_path(remote_path))
    local function send(current_sha)
        if current_sha then
            payload.sha = current_sha
            body = self.json.encode(payload)
        end
        return self:request({
            url = url,
            method = "PUT",
            headers = self:headers({
                ["Content-Type"] = "application/json",
            }),
            body = body,
        })
    end
    local code, resp = send(sha)
    if not code then
        return nil, resp
    end
    -- 409: the blob changed since `sha` was read. 422 without a SHA: it exists after all.
    if code == 409 or (code == 422 and not payload.sha) then
        local meta = self:get_file_meta(remote_path)
        local retry_sha = type(meta) == "table" and meta.sha or nil
        code, resp = send(retry_sha)
        if not code then
            return nil, resp
        end
    end
    if code ~= 200 and code ~= 201 then
        return nil, self:error_message(code, resp), code
    end
    local data = self.json.decode(resp)
    return data or true
end

function GitHubAPI:put_text(remote_path, text, message)
    return self:put_file(remote_path, text, message)
end

function GitHubAPI:delete_file(remote_path, message, sha)
    if not sha then
        local meta, err = self:get_file_meta(remote_path)
        if err then
            return nil, err
        end
        if not meta then
            -- Already gone: treat as success so a retry can finish cleanup.
            return true
        end
        sha = meta.sha
    end
    local payload = {
        message = message or ("Delete " .. remote_path),
        sha = sha,
        branch = self.config.branch,
    }
    local body, enc_err = self.json.encode(payload)
    if not body then
        return nil, enc_err
    end
    local url = self:repo_url("/contents/" .. encode_path(remote_path))
    local code, resp = self:request({
        url = url,
        method = "DELETE",
        headers = self:headers({
            ["Content-Type"] = "application/json",
        }),
        body = body,
    })
    if not code then
        return nil, resp
    end
    if code == 409 then
        local meta = self:get_file_meta(remote_path)
        if not meta then
            return true
        end
        payload.sha = meta.sha
        body = self.json.encode(payload)
        code, resp = self:request({
            url = url,
            method = "DELETE",
            headers = self:headers({
                ["Content-Type"] = "application/json",
            }),
            body = body,
        })
        if not code then
            return nil, resp
        end
    end
    if code == 404 then
        return true
    end
    if code ~= 200 then
        return nil, self:error_message(code, resp)
    end
    return true
end

function GitHubAPI:get_authenticated_user()
    local code, body = self:request({
        url = self:api_root() .. "/user",
        method = "GET",
        headers = self:headers(),
    })
    if not code then
        return nil, body
    end
    if code ~= 200 then
        return nil, self:error_message(code, body)
    end
    local data, err = self:decode_json(body)
    if not data then
        return nil, err
    end
    return {
        login = data.login,
        name = data.name,
        id = data.id,
    }
end

local function normalize_repo(item)
    if type(item) ~= "table" or type(item.name) ~= "string" then
        return nil
    end
    local owner = type(item.owner) == "table" and item.owner.login or nil
    if type(owner) ~= "string" or owner == "" then
        if type(item.full_name) == "string" then
            owner = item.full_name:match("^([^/]+)/")
        end
    end
    if not owner or owner == "" then
        return nil
    end
    local full_name = item.full_name or (owner .. "/" .. item.name)
    return {
        full_name = full_name,
        owner = owner,
        name = item.name,
        default_branch = (type(item.default_branch) == "string" and item.default_branch ~= "")
            and item.default_branch
            or "main",
        private = item.private and true or false,
    }
end

--- Create a private repository in the signed-in user's account. There is no public option.
-- Failures return nil, message, and the HTTP status when there was a response.
function GitHubAPI:create_repository(name, description)
    local body = self.json.encode({ name = name, description = description, private = true })
    local code, resp = self:request({
        url = self:api_root() .. "/user/repos",
        method = "POST",
        headers = self:headers({ ["Content-Type"] = "application/json" }),
        body = body,
    })
    if not code then
        return nil, resp
    end
    if code ~= 201 then
        return nil, self:error_message(code, resp), code
    end
    local data, err = self:decode_json(resp)
    local repo = normalize_repo(data)
    if not repo then
        return nil, err or "unexpected answer from GitHub"
    end
    return repo
end

--- Is this a repository without a single commit? Returns nil, message, status when GitHub does not say.
function GitHubAPI:is_empty()
    local code, body = self:request({
        url = self:repo_url("/commits?per_page=1"),
        method = "GET",
        headers = self:headers(),
    })
    if not code then
        return nil, body
    end
    if code == 409 then
        return true
    end
    if code ~= 200 then
        return nil, self:error_message(code, body), code
    end
    return false -- pragma: allowlist secret
end

--- First commit of an empty repository. It has no branch yet, so none is named and GitHub creates the default one.
function GitHubAPI:add_books_folder()
    local body = self.json.encode({
        message = "Add a folder for books",
        content = Base64.encode("Put your EPUB files in this folder. "
            .. "Pagefold and the KOReader plugin GitHub Sync pick them up from here.\n"),
    })
    local code, resp = self:request({
        url = self:repo_url("/contents/" .. encode_path((self.config.epubs_path or "epubs") .. "/README.md")),
        method = "PUT",
        headers = self:headers({ ["Content-Type"] = "application/json" }),
        body = body,
    })
    if not code then
        return nil, resp
    end
    if code ~= 200 and code ~= 201 then
        return nil, self:error_message(code, resp), code
    end
    return true
end

--- The GitHub App's installation in the user's own account: false if there is none, nil if GitHub does not say.
function GitHubAPI:own_installation()
    local user, uerr = self:get_authenticated_user()
    if not user or not user.login then
        return nil, uerr
    end
    local code, body = self:request({
        url = self:api_root() .. "/user/installations?per_page=100",
        method = "GET",
        headers = self:headers(),
    })
    local data = code == 200 and self:decode_json(body)
    if not data or type(data.installations) ~= "table" then
        return nil, "unable to list installations"
    end
    for _, inst in ipairs(data.installations) do
        if type(inst.account) == "table" and inst.account.login == user.login then
            return inst
        end
    end
    return false -- pragma: allowlist secret
end

function GitHubAPI:list_installation_repos()
    local code, body = self:request({
        url = self:api_root() .. "/user/installations?per_page=100",
        method = "GET",
        headers = self:headers(),
    })
    if not code then
        return nil, body
    end
    if code ~= 200 then
        return nil, self:error_message(code, body)
    end
    local data, err = self:decode_json(body)
    if not data then
        return nil, err
    end
    local installations = type(data.installations) == "table" and data.installations or {}
    local repos = {}
    local seen = {}
    for i = 1, #installations do
        local inst = installations[i]
        if type(inst) == "table" and inst.id then
            local rurl = string.format(
                "%s/user/installations/%s/repositories?per_page=100",
                self:api_root(),
                url_encode(tostring(inst.id))
            )
            local rcode, rbody = self:request({
                url = rurl,
                method = "GET",
                headers = self:headers(),
            })
            if not rcode then
                return nil, rbody
            end
            if rcode ~= 200 then
                return nil, self:error_message(rcode, rbody)
            end
            local rdata, rerr = self:decode_json(rbody)
            if not rdata then
                return nil, rerr
            end
            local items = type(rdata.repositories) == "table" and rdata.repositories or {}
            for j = 1, #items do
                local normalized = normalize_repo(items[j])
                if normalized and not seen[normalized.full_name] then
                    seen[normalized.full_name] = true
                    repos[#repos + 1] = normalized
                end
            end
        end
    end
    table.sort(repos, function(a, b)
        return a.full_name:lower() < b.full_name:lower()
    end)
    return repos
end

function GitHubAPI:list_user_repos()
    local code, body = self:request({
        url = self:api_root() .. "/user/repos?per_page=100&sort=updated",
        method = "GET",
        headers = self:headers(),
    })
    if not code then
        return nil, body
    end
    if code ~= 200 then
        return nil, self:error_message(code, body)
    end
    local data, err = self:decode_json(body)
    if not data then
        return nil, err
    end
    if type(data) ~= "table" then
        return {}
    end
    local repos = {}
    local seen = {}
    for i = 1, #data do
        local normalized = normalize_repo(data[i])
        if normalized and not seen[normalized.full_name] then
            seen[normalized.full_name] = true
            repos[#repos + 1] = normalized
        end
    end
    table.sort(repos, function(a, b)
        return a.full_name:lower() < b.full_name:lower()
    end)
    return repos
end

function GitHubAPI:list_accessible_repos()
    local inst_repos, inst_err = self:list_installation_repos()
    if inst_repos and #inst_repos > 0 then
        return inst_repos
    end
    local user_repos, user_err = self:list_user_repos()
    if user_repos then
        return user_repos
    end
    if inst_repos then
        return inst_repos
    end
    return nil, user_err or inst_err
end

return GitHubAPI
