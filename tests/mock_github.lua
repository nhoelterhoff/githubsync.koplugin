local Hash = require("hash")
local Base64 = require("base64")
local Json = require("json")

local MockGitHub = {}
MockGitHub.__index = MockGitHub

local function blob_sha(content)
    return Hash.git_blob_sha(content)
end

function MockGitHub:new(opts)
    opts = opts or {}
    local obj = {
        owner = opts.owner or "reader",
        repo = opts.repo or "library",
        branch = opts.branch or "main",
        commit_sha = opts.commit_sha or "1111111111111111111111111111111111111111",
        latest_release = opts.latest_release,
        files = {},
        fail_commit = false,
        fail_release = false,
        fail_list = false,
        fail_download = false,
        fail_download_paths = {},
        fail_put = false,
        fail_delete = false,
        fail_put_paths = {},
        fail_delete_paths = {},
        deny_put = nil, -- { status, message } returned for every PUT
        requests = {},
        others = {}, -- full name -> another mock repository
        account = nil, -- { login, installations, deny_create = { status, body }, installed = { repos } }
    }
    return setmetatable(obj, self)
end

function MockGitHub:put_local(path, content)
    self.files[path] = {
        content = content,
        sha = blob_sha(content),
    }
end

function MockGitHub:get(path)
    local file = self.files[path]
    return file and file.content or nil
end

local function json_response(code, tbl)
    return code, Json.encode(tbl), { ["content-type"] = "application/json" }
end

function MockGitHub:request(opts)
    self.requests[#self.requests + 1] = {
        method = opts.method or "GET",
        url = opts.url,
        headers = opts.headers,
    }
    local method = opts.method or "GET"
    local url = opts.url or ""

    local other = self.others[url:match("/repos/([^/]+/[^/?]+)") or ""]
    if other then
        return other:request(opts)
    end

    if self.account then
        local account = self.account
        if url:match("/user$") then
            return json_response(200, { login = account.login })
        elseif url:find("/user/installations?", 1, true) then
            return json_response(200, { installations = account.installations or {} })
        elseif url:find("/user/installations/%d+/repositories") then
            return json_response(200, { repositories = account.installed or {} })
        elseif url:match("/user/repos$") and method == "POST" then
            self.requests[#self.requests].create = Json.decode(opts.body)
            if account.deny_create then
                return account.deny_create[1], Json.encode(account.deny_create[2])
            end
            local body = Json.decode(opts.body)
            self.owner, self.repo, self.files = account.login, body.name, {}
            return json_response(201, {
                name = body.name,
                full_name = account.login .. "/" .. body.name,
                owner = { login = account.login },
                private = body.private,
                default_branch = self.branch,
            })
        elseif url:find("/commits?", 1, true) and next(self.files) then
            return json_response(200, { { sha = self.commit_sha } })
        elseif not next(self.files) and (url:find("/commits?", 1, true) or url:find("/git/trees/", 1, true)) then
            return 409, Json.encode({ message = "Git Repository is empty." })
        end
    end

    if url:match("/repos/[^/]+/[^/]+$") and method == "GET" then
        return json_response(200, {
            full_name = self.owner .. "/" .. self.repo,
            private = true,
            default_branch = self.branch,
            permissions = { pull = true, push = true },
        })
    end

    if url:match("/releases/latest$") and method == "GET" then
        if self.fail_release then
            return 500, Json.encode({ message = "release lookup failed" })
        end
        if not self.latest_release then
            return 404, Json.encode({ message = "Not Found" })
        end
        return json_response(200, self.latest_release)
    end

    if url:find("/commits/", 1, true) and method == "GET" then
        if self.fail_commit then
            return 500, Json.encode({ message = "commit lookup failed" })
        end
        return json_response(200, {
            sha = self.commit_sha,
            commit = { tree = { sha = "tree" } },
        })
    end

    if self.fail_list and method == "GET" and (url:find("/git/trees/", 1, true) or url:find("/contents", 1, true)) then
        return 500, Json.encode({ message = "list failed" })
    end

    if url:find("/git/trees/", 1, true) and method == "GET" then
        local tree = {}
        for path, file in pairs(self.files) do
            tree[#tree + 1] = {
                path = path,
                type = "blob",
                sha = file.sha,
                size = #file.content,
            }
        end
        table.sort(tree, function(a, b) return a.path < b.path end)
        return json_response(200, { sha = "tree", tree = tree, truncated = false })
    end

    local contents_path = url:match("/contents/([^?]+)")
    if contents_path then
        contents_path = contents_path:gsub("%%(%x%x)", function(hex)
            return string.char(tonumber(hex, 16))
        end)
    end

    if contents_path and method == "GET" then
        if self.fail_download or self.fail_download_paths[contents_path] then
            return 500, Json.encode({ message = "download failed" })
        end
        local file = self.files[contents_path]
        local accept = opts.headers and (opts.headers["Accept"] or opts.headers["accept"]) or ""
        if not file then
            -- Directory listing
            local prefix = contents_path .. "/"
            local listing = {}
            local seen = {}
            for path, entry in pairs(self.files) do
                if path:sub(1, #prefix) == prefix then
                    local rest = path:sub(#prefix + 1)
                    local name = rest:match("^([^/]+)")
                    if name and not seen[name] then
                        seen[name] = true
                        if rest == name then
                            listing[#listing + 1] = {
                                name = name,
                                path = path,
                                type = "file",
                                sha = entry.sha,
                                size = #entry.content,
                            }
                        else
                            listing[#listing + 1] = {
                                name = name,
                                path = contents_path .. "/" .. name,
                                type = "dir",
                            }
                        end
                    end
                end
            end
            if #listing == 0 then
                return 404, Json.encode({ message = "Not Found" })
            end
            return json_response(200, listing)
        end
        if accept:find("raw", 1, true) then
            if opts.dest_path then
                local f = io.open(opts.dest_path, "wb")
                f:write(file.content)
                f:close()
                return 200, ""
            end
            return 200, file.content
        end
        return json_response(200, {
            type = "file",
            path = contents_path,
            sha = file.sha,
            size = #file.content,
            encoding = "base64",
            content = Base64.encode(file.content),
        })
    end

    if contents_path and method == "PUT" then
        if self.deny_put then
            return self.deny_put[1], Json.encode({ message = self.deny_put[2] })
        end
        if self.fail_put or self.fail_put_paths[contents_path] then
            return 500, Json.encode({ message = "put failed" })
        end
        local payload = Json.decode(opts.body or "")
        if not payload or not payload.content then
            return 422, Json.encode({ message = "invalid payload" })
        end
        local content = Base64.decode(payload.content)
        local existing = self.files[contents_path]
        if existing and not payload.sha then
            return 422, Json.encode({ message = "Invalid request.\n\n\"sha\" wasn't supplied." })
        end
        if existing and payload.sha ~= existing.sha then
            return 409, Json.encode({ message = "conflict" })
        end
        self.requests[#self.requests].put = {
            path = contents_path, sha = payload.sha, message = payload.message, branch = payload.branch,
        }
        self.files[contents_path] = {
            content = content,
            sha = blob_sha(content),
        }
        local code = existing and 200 or 201
        return json_response(code, {
            content = { path = contents_path, sha = self.files[contents_path].sha },
        })
    end

    if contents_path and method == "DELETE" then
        if self.fail_delete or self.fail_delete_paths[contents_path] then
            return 500, Json.encode({ message = "delete failed" })
        end
        local payload = Json.decode(opts.body or "{}") or {}
        local existing = self.files[contents_path]
        if not existing then
            return 404, Json.encode({ message = "Not Found" })
        end
        if payload.sha and payload.sha ~= existing.sha then
            return 409, Json.encode({ message = "conflict" })
        end
        self.files[contents_path] = nil
        return json_response(200, { commit = { message = payload.message or "delete" } })
    end

    return 404, Json.encode({ message = "unhandled mock route: " .. url })
end

return MockGitHub
