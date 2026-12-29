-- Installed with the runtime. An app update never replaces its own verifier.
local ffi = require("ffi")
local ffiutil = require("ffi/util")
local json = require("json")
local lfs = require("libs/libkoreader-lfs")
local downloadSpace = require("apps/bokopds/download_space")
local root = require("datastorage"):getDataDir() .. "/app-updates"
local pending, trial, current = root .. "/pending", root .. "/trial", root .. "/current"
local MAX_BYTES = 1024 * 1024
local modules = { main = true, shell = true, catalog_service = true,
    book_validation = true, kepub_converter = true, secure_http = true }
local hosts = { ["api.github.com"] = true, ["github.com"] = true,
    ["release-assets.githubusercontent.com"] = true, ["objects.githubusercontent.com"] = true }

local function read(path, limit)
    local file = io.open(path, "rb")
    if not file then return end
    local data = file:read(limit + 1)
    file:close()
    if data and #data <= limit then return data end
end

local function setting(path)
    return (read(path, 128) or ""):gsub("%s+$", "")
end

local base = setting("APP_BASE")
local target = os.getenv("BOKOPDS_COMPATIBILITY_TARGET")
local asset = "BokOPDS-app-" .. base .. ".bin"
local Update = { version = setting("VERSION") }

-- Compare stable releases numerically, without coercing versions to floating point.
local function versionKey(value)
    if type(value) ~= "string" or #value > 20 then return end
    local a, b, c = value:match("^(%d+)%.(%d+)%.(%d+)$")
    if not a or #a > 6 or #b > 6 or #c > 6 or
            value ~= string.format("%d.%d.%d", a, b, c) then return end
    return string.format("%06d%06d%06d", a, b, c)
end

local function newer(version)
    local next_key, installed = versionKey(version), versionKey(Update.version)
    return next_key and installed and next_key > installed
end

ffi.cdef[[
    int ED25519_verify(const uint8_t *message, size_t length,
        const uint8_t signature[64], const uint8_t public_key[32]);
]]

local function verify(data, expected)
    assert(data and #data > 64 and #data <= MAX_BYTES, "Invalid update size")
    local hex = setting("app-update.pub")
    assert(#hex == 64 and hex:match("^%x+$"), "Missing update key")
    local key = hex:gsub("%x%x", function(byte) return string.char(tonumber(byte, 16)) end)
    local body = data:sub(65)
    local crypto = ffi.loadlib("crypto", 57)
    assert(crypto.ED25519_verify(body, #body, data:sub(1, 64), key) == 1, "Invalid signature")
    local bundle = json.decode(body, true)
    assert(bundle.base == base and #base == 64 and target and bundle.targets[target] == true,
        "Incompatible reader or runtime")
    assert(newer(bundle.version) and (not expected or expected == bundle.version), "Wrong version")
    local loaders = {}
    for name, source in pairs(bundle.modules) do
        assert(modules[name] and type(source) == "string" and source ~= "", "Invalid app module")
        local path = "apps/bokopds/" .. name
        loaders[path] = assert(load(source, "@" .. path .. ".lua", "t"))
    end
    for name in pairs(modules) do assert(bundle.modules[name], "Missing app module") end
    return bundle.version, loaders
end

local function loadBundle(path)
    local data = read(path, MAX_BYTES)
    if not data then return end
    local ok, version, loaders = pcall(verify, data)
    if ok then return version, loaders end
end

function Update.boot()
    -- A trial left behind never reached the UI. Keep the last working app.
    if os.remove(trial) then Update.recovered = true end
    local version, loaders = loadBundle(current)
    if version then Update.version = version end
    if os.rename(pending, trial) then
        local candidate, next_loaders = loadBundle(trial)
        if candidate and ffiutil.fsyncDirectory(root) then
            Update.version, loaders, Update.testing = candidate, next_loaders, true
        else
            os.remove(trial)
            Update.recovered = true
        end
    end
    if loaders then
        for path, loader in pairs(loaders) do package.preload[path] = loader end
    end
end

function Update.confirmBoot()
    if not Update.testing then return true end
    if not os.rename(trial, current) then return false end
    Update.testing = nil
    return ffiutil.fsyncDirectory(root)
end

function Update.stage(data, version)
    if Update.testing or not newer(version) then return nil, "Update unavailable" end
    if not pcall(verify, data, version) then return nil, "Update verification failed" end
    if not lfs.attributes(root) and not lfs.mkdir(root) then return nil, "Cannot save update" end
    if downloadSpace(root) < #data then
        return nil, "Not enough free space for update"
    end
    local path = root .. "/download.part"
    local file = io.open(path, "wb")
    if not file then return nil, "Cannot save update" end
    local saved = file:write(data) and file:flush() and ffiutil.fsyncOpenedFile(file, true)
    if not file:close() or not saved or read(path, MAX_BYTES) ~= data or not os.rename(path, pending) then
        os.remove(path)
        return nil, "Could not save the complete update"
    end
    if not ffiutil.fsyncDirectory(root) then
        os.remove(pending)
        return nil, "Could not sync the update"
    end
    return true
end

local function request(url, limit)
    return require("apps/bokopds/secure_http").request({
        url = url, allowed_hosts = hosts, max_bytes = limit,
        headers = { ["User-Agent"] = "BokOPDS", ["Accept-Encoding"] = "identity" },
        block_timeout = 10, total_timeout = 45,
    })
end

function Update.check()
    if not versionKey(Update.version) then return { error = "Unknown installed version." } end
    local response = request("https://api.github.com/repos/realcnbs/BokOPDS/releases/latest", 256 * 1024)
    if not response.ok then return { error = "Could not check GitHub for updates." } end
    local ok, release = pcall(json.decode, response.body, true)
    local tag = ok and type(release) == "table" and release.tag_name
    local version = type(tag) == "string" and tag:match("^v(.+)$")
    if not versionKey(version) or release.draft or release.prerelease or type(release.assets) ~= "table" then
        return { error = "Unexpected release information." }
    end
    if not newer(version) then return { message = "BokOPDS is up to date." } end
    for _, item in ipairs(release.assets) do
        if target and target ~= "" and #base == 64 and type(item) == "table"
                and item.name == asset and item.state == "uploaded"
                and type(item.size) == "number" and item.size > 64 and item.size <= MAX_BYTES then
            return { version = version, message = "BokOPDS " .. version .. " is available." }
        end
    end
    return { manual = true, message = "Version " .. version .. " requires a manual USB update." }
end

function Update.download(version)
    if not newer(version) then return { error = "Update unavailable" } end
    return request("https://github.com/realcnbs/BokOPDS/releases/download/v" ..
        version .. "/" .. asset, MAX_BYTES)
end

return Update
