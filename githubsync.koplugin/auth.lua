--[[--
GitHub App Device Flow authentication and silent token refresh.

Implements RFC 8628 / GitHub Device Flow without requiring a client_secret.
Tokens and selected repository metadata are persisted in githubsync_auth.json
inside the plugin directory (excluded from git, packaging, and self-updates).
]]

local Compat = require("compat")
local Fs = require("fsutil")
local GitHubAPI = require("github_api")

local Auth = {}
Auth.__index = Auth

Auth.DEFAULT_GITHUB_APP_CLIENT_ID = "Iv23lihcW2z8JC3FKa8c"
Auth.DEFAULT_GITHUB_APP_URL = "https://github.com/apps/koreader-github-sync"
Auth.INSTALLATIONS_SETTINGS_URL = "https://github.com/settings/installations"
Auth.FILENAME = "githubsync_auth.json"
Auth.DEVICE_CODE_URL = "https://github.com/login/device/code"
Auth.ACCESS_TOKEN_URL = "https://github.com/login/oauth/access_token"
Auth.REFRESH_LEEWAY_SEC = 300
Auth.DEFAULT_POLL_INTERVAL = 5
Auth.DEFAULT_EXPIRES_IN = 900

local function url_encode(str)
    return (tostring(str):gsub("([^%w%-_%.~])", function(c)
        return string.format("%%%02X", string.byte(c))
    end))
end

local function encode_form(params)
    local keys = {}
    for k in pairs(params) do
        keys[#keys + 1] = k
    end
    table.sort(keys)
    local parts = {}
    for i = 1, #keys do
        local k = keys[i]
        local v = params[k]
        if v ~= nil then
            parts[#parts + 1] = url_encode(k) .. "=" .. url_encode(v)
        end
    end
    return table.concat(parts, "&")
end

local function non_empty(value)
    if type(value) == "string" and value ~= "" then
        return value
    end
    return nil
end

function Auth.default_path(plugin_dir)
    if not non_empty(plugin_dir) then
        return nil
    end
    return Fs.join(plugin_dir, Auth.FILENAME)
end

function Auth.app_install_url(client_id)
    local cid = non_empty(client_id)
    if not cid or cid == Auth.DEFAULT_GITHUB_APP_CLIENT_ID then
        return Auth.DEFAULT_GITHUB_APP_URL
    end
    return Auth.INSTALLATIONS_SETTINGS_URL
end

function Auth.install_url_for_display(client_id)
    return (Auth.app_install_url(client_id):gsub("^https?://", ""))
end

function Auth:new(opts)
    opts = opts or {}
    local auth_path = non_empty(opts.auth_path) or Auth.default_path(opts.plugin_dir)
    local obj = {
        auth_path = auth_path,
        client_id = non_empty(opts.client_id) or Auth.DEFAULT_GITHUB_APP_CLIENT_ID,
        http_request = opts.http_request or GitHubAPI.default_http_request,
        tls_verify = opts.tls_verify,
        now_fn = opts.now or os.time,
        json = Compat.json(),
    }
    return setmetatable(obj, self)
end

function Auth:now()
    return self.now_fn()
end

function Auth:resolve_client_id(override)
    return non_empty(override) or non_empty(self.client_id) or Auth.DEFAULT_GITHUB_APP_CLIENT_ID
end

function Auth:load()
    if not non_empty(self.auth_path) or not Fs.is_file(self.auth_path) then
        return nil
    end
    local raw = Fs.read(self.auth_path)
    if not raw or raw == "" then
        return nil
    end
    local data = self.json.decode(raw)
    if type(data) ~= "table" then
        return nil
    end
    return data
end

function Auth:save(state)
    if not non_empty(self.auth_path) then
        return nil, "auth_path is not set"
    end
    if type(state) ~= "table" then
        return nil, "auth state must be a table"
    end
    local encoded, err = self.json.encode(state)
    if not encoded then
        return nil, err
    end
    return Fs.atomic_write(self.auth_path, encoded)
end

function Auth:clear()
    if not non_empty(self.auth_path) then
        return true
    end
    if Fs.is_file(self.auth_path) then
        return Fs.remove(self.auth_path)
    end
    return true
end

function Auth:is_signed_in()
    local state = self:load()
    if not state then
        return false
    end
    return non_empty(state.access_token) ~= nil or non_empty(state.refresh_token) ~= nil
end

function Auth:save_repo(owner, repo, branch)
    local state = self:load() or {}
    state.owner = owner or ""
    state.repo = repo or ""
    state.branch = non_empty(branch) or "main"
    local ok, err = self:save(state)
    if not ok then
        return nil, err
    end
    return state
end

function Auth:set_login(login)
    local state = self:load()
    if not state then
        return nil, "not signed in"
    end
    state.login = login
    local ok, err = self:save(state)
    if not ok then
        return nil, err
    end
    return state
end

function Auth:post_form(url, params)
    local body = encode_form(params)
    local code, resp, headers, status = self.http_request({
        url = url,
        method = "POST",
        headers = {
            ["Accept"] = "application/json",
            ["Content-Type"] = "application/x-www-form-urlencoded",
            ["User-Agent"] = GitHubAPI.USER_AGENT,
        },
        body = body,
        timeout = 30,
        maxtime = 60,
        tls_verify = self.tls_verify,
    })
    if not code then
        return nil, resp or status or "network request failed"
    end
    local data = resp and resp ~= "" and self.json.decode(resp) or nil
    return code, data, resp, headers
end

function Auth:start_device_flow(client_id)
    local cid = self:resolve_client_id(client_id)
    if not non_empty(cid) then
        return nil, "GitHub App client_id is not configured"
    end

    local code, data, raw = self:post_form(Auth.DEVICE_CODE_URL, {
        client_id = cid,
    })
    if not code then
        return nil, data
    end
    if type(data) ~= "table" then
        return nil, string.format("GitHub HTTP %s: %s", tostring(code), tostring(raw or "invalid response"))
    end
    if data.error then
        return nil, data.error_description or data.error, data.error
    end
    if code ~= 200 then
        return nil, string.format("GitHub HTTP %s", tostring(code))
    end
    if not non_empty(data.device_code) or not non_empty(data.user_code) then
        return nil, "missing device_code or user_code in GitHub response"
    end

    local expires_in = tonumber(data.expires_in) or Auth.DEFAULT_EXPIRES_IN
    local interval = tonumber(data.interval) or Auth.DEFAULT_POLL_INTERVAL
    return {
        device_code = data.device_code,
        user_code = data.user_code,
        verification_uri = non_empty(data.verification_uri) or "https://github.com/login/device",
        verification_uri_complete = non_empty(data.verification_uri_complete),
        expires_in = expires_in,
        expires_at = self:now() + expires_in,
        interval = interval,
        client_id = cid,
    }
end

function Auth:poll_device_token(session_or_code, client_id)
    local session = type(session_or_code) == "table" and session_or_code or nil
    local device_code = session and session.device_code or session_or_code
    local current_interval = (session and tonumber(session.interval)) or Auth.DEFAULT_POLL_INTERVAL
    local cid = self:resolve_client_id(client_id or (session and session.client_id))

    if not non_empty(cid) then
        return nil, "GitHub App client_id is not configured"
    end
    if not non_empty(device_code) then
        return nil, "device_code is required"
    end

    local code, data, raw = self:post_form(Auth.ACCESS_TOKEN_URL, {
        client_id = cid,
        device_code = device_code,
        grant_type = "urn:ietf:params:oauth:grant-type:device_code",
    })
    if not code then
        return nil, data
    end
    if type(data) ~= "table" then
        return nil, string.format("GitHub HTTP %s: %s", tostring(code), tostring(raw or "invalid response"))
    end

    if data.error then
        local err_code = tostring(data.error)
        if err_code == "authorization_pending" then
            return {
                status = "pending",
                interval = current_interval,
            }
        elseif err_code == "slow_down" then
            local next_interval = tonumber(data.interval)
            if not next_interval or next_interval < current_interval + 5 then
                next_interval = current_interval + 5
            end
            if session then
                session.interval = next_interval
            end
            return {
                status = "slow_down",
                interval = next_interval,
            }
        elseif err_code == "expired_token" then
            return {
                status = "expired",
                error = err_code,
                message = data.error_description or "The device code expired. Please sign in again.",
            }
        elseif err_code == "access_denied" then
            return {
                status = "denied",
                error = err_code,
                message = data.error_description or "Sign-in was cancelled on GitHub.",
            }
        elseif err_code == "device_flow_disabled" then
            return {
                status = "error",
                error = err_code,
                message = data.error_description or "Device Flow is disabled for this GitHub App.",
            }
        else
            return {
                status = "error",
                error = err_code,
                message = data.error_description or err_code,
            }
        end
    end

    if code ~= 200 then
        return nil, string.format("GitHub HTTP %s", tostring(code))
    end
    if not non_empty(data.access_token) then
        return nil, "GitHub did not return an access_token"
    end

    local now = self:now()
    local state = self:load() or {}
    state.access_token = data.access_token
    state.token_type = non_empty(data.token_type) or "bearer"
    state.refresh_token = non_empty(data.refresh_token)
    state.expires_at = tonumber(data.expires_in) and (now + tonumber(data.expires_in)) or nil
    state.refresh_token_expires_at = tonumber(data.refresh_token_expires_in)
        and (now + tonumber(data.refresh_token_expires_in))
        or nil
    state.client_id = cid

    local saved, serr = self:save(state)
    if not saved then
        return nil, serr
    end
    return {
        status = "authorized",
        auth = state,
    }
end

function Auth:needs_refresh(state, leeway)
    state = state or self:load()
    if not state then
        return false
    end
    if not non_empty(state.refresh_token) then
        return false
    end
    if not non_empty(state.access_token) then
        return true
    end
    if type(state.expires_at) ~= "number" then
        return false
    end
    local margin = leeway or Auth.REFRESH_LEEWAY_SEC
    return self:now() >= (state.expires_at - margin)
end

function Auth:refresh(state)
    state = state or self:load()
    if not state or not non_empty(state.refresh_token) then
        return nil, "no refresh token available"
    end

    local cid = self:resolve_client_id(state.client_id)
    if not non_empty(cid) then
        return nil, "GitHub App client_id is not configured"
    end

    local code, data, raw = self:post_form(Auth.ACCESS_TOKEN_URL, {
        client_id = cid,
        grant_type = "refresh_token",
        refresh_token = state.refresh_token,
    })
    if not code then
        return nil, data
    end
    if type(data) ~= "table" then
        return nil, string.format("GitHub HTTP %s: %s", tostring(code), tostring(raw or "invalid response"))
    end
    if data.error then
        return nil, data.error_description or data.error, data.error
    end
    if code ~= 200 then
        return nil, string.format("GitHub HTTP %s", tostring(code))
    end
    if not non_empty(data.access_token) then
        return nil, "refresh response missing access_token"
    end

    local now = self:now()
    state.access_token = data.access_token
    if non_empty(data.refresh_token) then
        state.refresh_token = data.refresh_token
    end
    state.token_type = non_empty(data.token_type) or state.token_type or "bearer"
    state.expires_at = tonumber(data.expires_in) and (now + tonumber(data.expires_in)) or nil
    if tonumber(data.refresh_token_expires_in) then
        state.refresh_token_expires_at = now + tonumber(data.refresh_token_expires_in)
    end
    state.client_id = cid

    local saved, serr = self:save(state)
    if not saved then
        return nil, serr
    end
    return state
end

function Auth:get_valid_token(opts)
    opts = opts or {}
    local state = self:load()
    if not state then
        return nil, "not signed in"
    end

    local should_refresh = opts.force_refresh or self:needs_refresh(state, opts.leeway)
    if should_refresh and non_empty(state.refresh_token) then
        local refreshed, err, err_code = self:refresh(state)
        if refreshed then
            return refreshed.access_token, refreshed
        end
        if opts.force_refresh or not non_empty(state.access_token) then
            return nil, err, err_code
        end
        if type(state.expires_at) == "number" and self:now() >= state.expires_at then
            return nil, err, err_code
        end
    end

    if not non_empty(state.access_token) then
        return nil, "access token is missing"
    end
    return state.access_token, state
end

return Auth
