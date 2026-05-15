-- acme_ssl_certs.lua
local io  = require "io"
local lfs = require "lfs"

local certs_dict   = ngx.shared.ssl_certs
local monitor_dict = ngx.shared.ssl_certs_monitor

local CERT_DIR      = "/opt/soft/nginx/ssl"
local CHECK_INTERVAL = 10   -- seconds
local CERT_TTL       = 604800 -- 7 days, prevent shared_dict memory leak

-- ---------------------------------------------------------------
-- Domain suffix -> Certificate directory mapping
-- Supports wildcard scenarios: subdomains like *.example.com share the same cert
-- No code changes needed for new subdomains, just ensure the cert directory exists
-- ---------------------------------------------------------------
local SUFFIX_MAP = {
    ["example.com"] = "example_com",
    ["demo.org"] = "demo_org",
}

-- Exact domain mapping (higher priority than suffix matching, for special overrides)
local DOMAIN_ALIAS = {
    -- Example: ["special.example.com"] = "other_cert_dir",
}

-- ---------------------------------------------------------------
-- Internal: Resolve SNI domain to certificate directory name
-- Lookup order: exact match -> suffix match -> original domain fallback
-- ---------------------------------------------------------------
local function resolve_cert_dir(server_name)
    -- 1. Exact match
    if DOMAIN_ALIAS[server_name] then
        return DOMAIN_ALIAS[server_name]
    end
    -- 2. Suffix match (longest first, avoid .com false match)
    local best_match, best_len = nil, 0
    for suffix, dir in pairs(SUFFIX_MAP) do
        local slen = #suffix
        if slen > best_len and server_name:sub(-slen) == suffix then
            -- Ensure true subdomain boundary (previous char is '.')
            local boundary = #server_name - slen
            if boundary == 0 or server_name:sub(boundary, boundary) == "." then
                best_match = dir
                best_len   = slen
            end
        end
    end
    if best_match then
        return best_match
    end
    -- 3. Fallback: directory name same as SNI
    return server_name
end

-- ---------------------------------------------------------------
-- Internal: Load cert and key from disk
-- ---------------------------------------------------------------
local function load_cert_and_key(domain)
    local cert_path = CERT_DIR .. "/" .. domain .. "/server.pem"
    local key_path  = CERT_DIR .. "/" .. domain .. "/server.key"

    local cert_file, err = io.open(cert_path, "r")
    if not cert_file then
        return nil, nil, "failed to open cert file: " .. tostring(err)
    end
    local cert_data = cert_file:read("*a")
    cert_file:close()

    local key_file, err = io.open(key_path, "r")
    if not key_file then
        return nil, nil, "failed to open key file: " .. tostring(err)
    end
    local key_data = key_file:read("*a")
    key_file:close()

    return cert_data, key_data, nil
end

-- ---------------------------------------------------------------
-- Internal: Parse PEM data and set to current SSL connection
-- Only called in ssl_certificate_by_lua phase
-- ---------------------------------------------------------------
local function set_cert_and_key(cert_data, key_data)
    local ok, ssl = pcall(require, "ngx.ssl")
    if not ok then
        return "ngx.ssl module not available: " .. tostring(ssl)
    end

    -- Step 1: Parse first, return directly on failure, static cert remains unaffected
    -- Fix: Original order was clear -> parse -> set. When parse failed, static cert was already cleared,
    -- causing fallback to fail and handshake to fail directly.
    -- Now changed to parse -> clear -> set. Static cert remains valid when parse fails.
    local cert, err = ssl.parse_pem_cert(cert_data)
    if not cert then
        return "failed to parse cert: " .. tostring(err)
    end

    local key, err = ssl.parse_pem_priv_key(key_data)
    if not key then
        return "failed to parse key: " .. tostring(err)
    end

    -- Step 2: After all parses succeed, clear static certs
    local ok, err = ssl.clear_certs()
    if not ok then
        return "failed to clear certs: " .. tostring(err)
    end

    -- Step 3: Set dynamic cert
    local ok, err = ssl.set_cert(cert)
    if not ok then
        return "failed to set cert: " .. tostring(err)
    end

    local ok, err = ssl.set_priv_key(key)
    if not ok then
        return "failed to set priv key: " .. tostring(err)
    end

    return nil
end

-- ---------------------------------------------------------------
-- Internal: Write cert to shared_dict (only called in timer/init phase, can block IO)
-- ---------------------------------------------------------------
local function load_cert_to_shared_dict(domain)
    local cert_data, key_data, err = load_cert_and_key(domain)
    if err then
        return err
    end

    local ok, err, forcible = certs_dict:set(domain .. "_cert", cert_data, CERT_TTL)
    if not ok then
        return "shared_dict set cert failed: " .. tostring(err)
    end
    if forcible then
        ngx.log(ngx.WARN, "ssl_certs shared_dict is full, LRU eviction happened for: " .. domain)
    end

    local ok, err, forcible = certs_dict:set(domain .. "_key", key_data, CERT_TTL)
    if not ok then
        return "shared_dict set key failed: " .. tostring(err)
    end
    if forcible then
        ngx.log(ngx.WARN, "ssl_certs shared_dict is full, LRU eviction happened for: " .. domain)
    end

    return nil
end

-- ---------------------------------------------------------------
-- Internal: Check if cert files changed for a domain (compare mtime)
-- ---------------------------------------------------------------
local function check_cert_update(domain)
    local cert_path = CERT_DIR .. "/" .. domain .. "/server.pem"
    local key_path  = CERT_DIR .. "/" .. domain .. "/server.key"

    local cert_mtime = lfs.attributes(cert_path, "modification")
    local key_mtime  = lfs.attributes(key_path,  "modification")

    if not cert_mtime or not key_mtime then
        return false, "cert or key file not found for: " .. domain
    end

    local latest_mtime = math.max(cert_mtime, key_mtime)
    local last_mtime   = monitor_dict:get(domain .. "_mtime")

    if not last_mtime or latest_mtime > last_mtime then
        -- Update mtime record first, then notify caller to reload
        monitor_dict:set(domain .. "_mtime", latest_mtime)
        return true, nil
    end

    return false, nil
end

-- ---------------------------------------------------------------
-- Internal: Scan all subdirectories under CERT_DIR, return domain list
-- ---------------------------------------------------------------
local function list_domains()
    local domains = {}
    local ok, iter, state = pcall(lfs.dir, CERT_DIR)
    if not ok then
        ngx.log(ngx.ERR, "failed to list cert dir: " .. tostring(iter))
        return domains
    end
    for entry in iter, state do
        if entry ~= "." and entry ~= ".." then
            local path = CERT_DIR .. "/" .. entry
            if lfs.attributes(path, "mode") == "directory" then
                table.insert(domains, entry)
            end
        end
    end
    return domains
end

-- ---------------------------------------------------------------
-- Public API: Initialize at startup, preload all domain certs to shared_dict
-- Only called by worker 0 in init_worker phase (can block IO)
-- ---------------------------------------------------------------
local function init_certs()
    local domains = list_domains()
    for _, domain in ipairs(domains) do
        local err = load_cert_to_shared_dict(domain)
        if err then
            ngx.log(ngx.ERR, "Error initializing cert for " .. domain .. ": " .. err)
        else
            ngx.log(ngx.DEBUG, "Cert initialized for " .. domain)
        end
    end
end

-- ---------------------------------------------------------------
-- Public API: Timer callback, detect cert file changes and update shared_dict
-- Only called in worker 0's timer (can block IO)
-- ---------------------------------------------------------------
local function monitor_certs()
    local domains = list_domains()
    for _, domain in ipairs(domains) do
        local updated, err = check_cert_update(domain)
        if err then
            ngx.log(ngx.ERR, "Error checking cert update for " .. domain .. ": " .. err)
            -- Continue processing other domains
        elseif updated then
            local err = load_cert_to_shared_dict(domain)
            if err then
                ngx.log(ngx.ERR, "Error reloading cert for " .. domain .. ": " .. err)
            else
                ngx.log(ngx.INFO, "Cert hot-updated for " .. domain)
            end
        end
    end
end

-- ---------------------------------------------------------------
-- Public API: Entry point for ssl_certificate_by_lua phase
-- [IMPORTANT] Called on every TLS handshake, NO blocking IO allowed
--   - Only read from shared_dict cache
--   - Fallback to static cert configured in ssl_certificate directive on cache miss
--   - No file IO during handshake
-- ---------------------------------------------------------------
local function ssl_certificate_by_lua()
    local ok, ssl = pcall(require, "ngx.ssl")
    if not ok then
        -- ngx.ssl module not available, use static cert
        ngx.log(ngx.WARN, "ngx.ssl module not available, using static cert")
        return
    end

    -- Get client requested domain via SNI (must use ssl.server_name(), not ngx.var.server_name)
    local server_name, err = ssl.server_name()
    if not server_name then
        ngx.log(ngx.WARN, "ssl.server_name() returned nil, using static cert. err: " .. tostring(err))
        return
    end

    -- Resolve SNI to cert directory name (supports suffix matching)
    local lookup_name = resolve_cert_dir(server_name)

    -- Only read from shared_dict cache, NO io.open here
    local cert_data = certs_dict:get(lookup_name .. "_cert")
    local key_data  = certs_dict:get(lookup_name .. "_key")

    if not cert_data or not key_data then
        -- Cache miss: may be TTL expired, LRU evicted, or new domain
        -- Fallback directly to static cert configured in ssl_certificate directive
        -- No IO during handshake, cache will be populated on next timer scan
        ngx.log(ngx.WARN, "cert cache miss for: " .. server_name
            .. " (lookup: " .. lookup_name .. "), fallback to static cert")
        return
    end

    -- Set dynamic cert
    local err = set_cert_and_key(cert_data, key_data)
    if err then
        ngx.log(ngx.ERR, "Error setting cert for " .. server_name .. ": " .. err
            .. ", fallback to static cert")
        -- When parse fails, clear_certs is not called, static cert remains valid, handshake continues normally
    end
end

return {
    init_certs              = init_certs,
    monitor_certs           = monitor_certs,
    ssl_certificate_by_lua  = ssl_certificate_by_lua,
    check_interval          = CHECK_INTERVAL,
}