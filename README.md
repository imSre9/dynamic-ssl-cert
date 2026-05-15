# Dynamic SSL Certificate Management

> SSL certificate hot-reloading solution based on Tengine + LuaJIT. Achieve automatic loading and dynamic replacement of multi-domain certificates without reload.

[![Tengine](https://img.shields.io/badge/Tengine-2.1%2B-blue)](http://tengine.taobao.org/)
[![LuaJIT](https://img.shields.io/badge/LuaJIT-2.1-orange)](https://luajit.org/)
[![lua--resty--core](https://img.shields.io/badge/lua--resty--core-required-green)](https://github.com/openresty/lua-resty-core)
[![License](https://img.shields.io/badge/license-MIT-lightgrey)](#)

---

## Table of Contents

- [Features](#features)
- [Project Structure](#project-structure)
- [How It Works](#how-it-works)
- [Quick Start](#quick-start)
- [Configuration](#configuration)
- [Certificate Management](#certificate-management)
- [Testing](#testing)
- [Notes](#notes)
- [FAQ](#faq)

---

## Features

- 🔄 **Hot Reload**: Certificates auto-refresh within ≤10s after replacement, no reload required
- 🗂 **Multi-Domain Support**: Automatic SNI-based domain matching, supports unlimited domains
- 🌐 **Wildcard Suffix Matching**: `*.example.com` subdomains automatically map to the same certificate directory
- ⚡ **High Performance Cache**: Certificates preloaded to `lua_shared_dict`, zero I/O during handshake
- 🔒 **Graceful Fallback**: Automatic fallback to static certificates when cache miss or parsing failure
- 🎛 **Fine-Grained Control**: Per-server enable/disable, independent of each other
- 🛡 **Fault Isolation**: Complete error logging for certificate parsing failures, no impact on other domains

---

## Project Structure

```
acme/
├── LuaJIT/
│   └── acme/
│       ├── acme_init_worker.lua   # Worker init: certificate preloading + timer registration
│       └── acme_ssl_certs.lua     # Core logic: certificate loading, caching, hot-reload, handshake injection
├── conf.d/
│   ├── sre_example_com.conf       # Example: server config with dynamic certificates
│   └── demo_org.conf              # Example: server config with static certificates
├── main-conf/
│   ├── nginx.conf                 # Tengine main configuration
│   └── lua.conf                   # Lua module path + phase hook configuration
└── ssl/
    ├── example_com_ssl.conf       # SSL parameters (protocols, ciphers, etc.)
    └── demo_org_ssl.conf          # SSL parameters for static cert example
```

---

## How It Works

```
Tengine Startup
    │
    ├─ init_worker_by_lua (worker 0 only)
    │       ├── Scan ssl/ directory, preload all domain certificates to shared_dict
    │       └── Register timer (every 10s): detect cert file mtime changes → update cache
    │
    └─ Each TLS Handshake
            ├── ssl_certificate_by_lua triggered
            ├── Read client SNI → ssl.server_name()
            ├── SNI resolution: exact match → suffix match → original domain fallback
            ├── Lookup domain certificate from shared_dict (zero I/O)
            ├── Hit → parse_pem_cert() + parse_pem_priv_key()
            │         → ssl.clear_certs() + ssl.set_cert() + ssl.set_priv_key()
            └── Miss / Parse failed → Fallback to static certificate from ssl_certificate directive
```

**Certificate Hot-Reload Flow:**

```
Replace ssl/<domain>/server.pem + server.key
        │
        └─ Timer (worker 0, every 10s)
                ├── lfs.attributes() compare mtime
                ├── Detect change → io.open() read new certificate
                └── shared_dict:set() update cache (new handshakes use new cert immediately)
```

**SNI Domain Resolution Order (resolve_cert_dir):**

```
ssl.server_name() returns SNI
        │
        ├─ 1. DOMAIN_ALIAS exact match (highest priority, for special overrides)
        ├─ 2. SUFFIX_MAP suffix match (longest match first, with boundary check)
        │       Example: api.example.com → example_com
        │             www.example.com   → example_com
        └─ 3. Original SNI fallback (directory name same as SNI)
```

---

## Quick Start

### Prerequisites

| Dependency | Version | Description |
|------------|---------|-------------|
| Tengine | ≥ 2.1 | Must compile with `ngx_http_lua_module` |
| LuaJIT | ≥ 2.1 | FFI support required |
| lua-resty-core | Latest | Provides `ngx.ssl` module |
| luafilesystem (lfs) | ≥ 1.7 | Required for mtime detection |

### Installation Steps

**1. Deploy Lua Scripts**

```bash
cp -r LuaJIT/acme /opt/soft/nginx/LuaJIT/acme
```

**2. Place Certificate Files**

```bash
# One subdirectory per domain, fixed filenames: server.pem / server.key
mkdir -p /opt/soft/nginx/ssl/<your_domain>
cp your_cert.pem /opt/soft/nginx/ssl/<your_domain>/server.pem
cp your_key.key  /opt/soft/nginx/ssl/<your_domain>/server.key

# Ensure Tengine worker process has read access
chown -R work:work /opt/soft/nginx/ssl/
chmod 640 /opt/soft/nginx/ssl/<your_domain>/server.key
```

**3. Update Main Configuration**

Merge `main-conf/nginx.conf` and `main-conf/lua.conf` into your existing configuration, ensuring these items exist:

```nginx
# nginx.conf → http block
lua_shared_dict ssl_certs         10m;   # Certificate cache, adjust based on domain count
lua_shared_dict ssl_certs_monitor  1m;   # mtime records

include /opt/soft/nginx/main-conf/lua.conf;
```

**4. Configure Target Server**

```nginx
server {
    listen 443 ssl;
    server_name your.domain.com;

    # Static certificate as placeholder & fallback (must keep)
    ssl_certificate     /opt/soft/nginx/ssl/<your_domain>/server.pem;
    ssl_certificate_key /opt/soft/nginx/ssl/<your_domain>/server.key;

    # Enable dynamic certificate injection
    include /opt/soft/nginx/main-conf/ssl_lua_block.conf;

    # ... other configurations
}
```

**5. Verify and Reload**

```bash
/opt/soft/nginx/sbin/nginx -t && /opt/soft/nginx/sbin/nginx -s reload

# Verify dynamic certificate is working
echo | openssl s_client -connect your.domain.com:443 \
  -servername your.domain.com 2>/dev/null | openssl x509 -noout -dates
```

---

## Configuration

### lua.conf Key Configuration

```nginx
# Lua module search path (acme directory must be included)
lua_package_path "/opt/soft/nginx/LuaJIT/?.lua;...;;";

# Worker initialization: certificate preloading + timer (only worker 0)
init_worker_by_lua_block { ... }
```

### acme_ssl_certs.lua Tunable Parameters

| Parameter | Default | Description |
|-----------|---------|-------------|
| `CERT_DIR` | `/opt/soft/nginx/ssl` | Certificate root directory, each subdirectory corresponds to a domain |
| `CHECK_INTERVAL` | `10` (seconds) | Timer check interval, can be increased if needed |
| `CERT_TTL` | `604800` (7 days) | shared_dict cache expiration time |
| `SUFFIX_MAP` | See below | Domain suffix → certificate directory mapping table |
| `DOMAIN_ALIAS` | Empty table | Exact domain override, higher priority than suffix matching |

### Domain to Certificate Directory Mapping

Two mapping tables are maintained at the top of `acme_ssl_certs.lua` to resolve mismatches between SNI domain names and certificate directory names:

```lua
-- Suffix matching: all subdomains under *.example.com automatically map to example_com directory
-- No code changes needed for new subdomains
local SUFFIX_MAP = {
    ["example.com"] = "example_com",
    ["demo.org"] = "demo_org",
}

-- Exact matching: higher priority than suffix matching, for special overrides
local DOMAIN_ALIAS = {
    -- ["special.example.com"] = "other_cert_dir",
}
```

**Resolution Order**: exact match → longest suffix match (with boundary check) → original SNI fallback.

When adding a new `*.example.com` subdomain, **no code changes are needed**, just ensure the certificate directory exists. If a specific subdomain uses a different certificate, add an exact override in `DOMAIN_ALIAS`.

---

## Certificate Management

### Add New Domain Certificate

```bash
# 1. Create domain directory and place certificates
mkdir -p /opt/soft/nginx/ssl/new_domain_com
cp new_domain.pem /opt/soft/nginx/ssl/new_domain_com/server.pem
cp new_domain.key /opt/soft/nginx/ssl/new_domain_com/server.key

# 2. Timer will automatically load during next scan (≤10s), no action needed
```

### Update Existing Certificate (Hot Reload)

```bash
# Directly replace certificate files, no reload required
cp new_cert.pem /opt/soft/nginx/ssl/example_com/server.pem
cp new_key.key  /opt/soft/nginx/ssl/example_com/server.key

# Verify new certificate is active (wait ≤10s)
sleep 12
echo | openssl s_client -connect sre.example.com:443 \
  -servername sre.example.com 2>/dev/null | openssl x509 -noout -dates
```

---

## Testing

### Smoke Test (Required)

```bash
# 1. Module loading check
grep -E "Cert initialized|acme.*error" /opt/soft/nginx/logs/error.log

# 2. SNI handshake verification
echo | openssl s_client -connect sre.example.com:443 \
  -servername sre.example.com 2>/dev/null | openssl x509 -noout -fingerprint

# 3. Hot reload verification
openssl req -x509 -newkey rsa:2048 -days 365 -nodes \
  -keyout /opt/soft/nginx/ssl/example_com/server.key \
  -out    /opt/soft/nginx/ssl/example_com/server.pem \
  -subj "/CN=sre.example.com" 2>/dev/null
sleep 12
# Check if fingerprint changed
echo | openssl s_client -connect sre.example.com:443 \
  -servername sre.example.com 2>/dev/null | openssl x509 -noout -fingerprint
```

### Dynamic Certificate Path Verification (Fault Injection Method)

Verify handshake actually goes through Lua dynamic path, not static certificate:

```bash
# 1. Write dirty data to shared_dict
curl http://127.0.0.1/debug_poison   # Requires pre-configured debug endpoint (test environment only)

# 2. Initiate handshake, if error occurs, dynamic path is working
echo | openssl s_client -connect sre.example.com:443 \
  -servername sre.example.com

# 3. Restore after verification
/opt/soft/nginx/sbin/nginx -s reload
```

### Reload Stability Verification

```bash
# After 10 consecutive reloads, verify timer frequency does not double
for i in $(seq 1 10); do
  /opt/soft/nginx/sbin/nginx -s reload; sleep 2
done
sleep 60
# Should be ~6 entries (once every 10s), not 60
grep "SSL certs monitor" /opt/soft/nginx/logs/error.log | tail -20 | wc -l
```

---

## Notes

> ⚠️ **No Blocking I/O During Handshake**
> `ssl_certificate_by_lua` executes during TLS handshake. Any `io.open` or `lfs` calls will block the entire worker event loop. This project ensures the handshake path only reads from `shared_dict` (nanosecond latency), with file I/O only occurring in background timers.

> ⚠️ **Static Certificate Placeholder Required**
> The `ssl_certificate` directive must retain a valid certificate as Tengine startup validation and fallback for cache misses. Removing it will cause Tengine startup failure.

> ⚠️ **Certificate Parsing Order Ensures Fallback Safety**
> `set_cert_and_key` strictly follows `parse → clear_certs → set` order. When parsing fails, `clear_certs` is not called, so the static certificate remains valid and the handshake can proceed normally without service interruption.

> ⚠️ **shared_dict Capacity Planning**
> Calculate as `domain_count × average_cert_size(~5KB) × 3`, with appropriate margin. When capacity is exceeded, LRU eviction triggers, increasing cache miss frequency (WARN log).

| Domain Count | Recommended ssl_certs Size |
|--------------|----------------------------|
| ≤ 50         | 10m (default)              |
| 50~200       | 32m                        |
| 200+         | 64m+                       |

---

## FAQ

**Q: Certificate not updated after 10s?**

Check if timer is running:
```bash
grep "acme monitor\|Cert hot-updated" /opt/soft/nginx/logs/error.log | tail -5
```
If no logs, check for errors in worker 0's `init_worker`.

---

**Q: `cert cache miss` appears in error.log?**

Normal WARN, possible reasons: TTL expired (7 days), shared_dict LRU eviction, or Tengine just restarted with cache not yet preloaded. Cache will be automatically replenished on next timer scan (≤10s), with fallback to static certificate during this period, no service interruption.

---

**Q: Dynamic certificate not working for new subdomain?**

Check if `SUFFIX_MAP` in `acme_ssl_certs.lua` covers the domain suffix. For example, adding `foo.example.com` will automatically match if `SUFFIX_MAP` contains `["example.com"] = "example_com"`. If still not working, check `cert cache miss (lookup: ...)` log in error.log to verify the resolved directory name.

---

**Q: How to emergency rollback?**

Comment out the `ssl_lua_block.conf` include in the corresponding server block:
```nginx
# include /opt/soft/nginx/main-conf/ssl_lua_block.conf;
```
```bash
/opt/soft/nginx/sbin/nginx -s reload  # Takes effect immediately, no restart needed
```

---

**Q: How to sync certificates across multiple machines?**

This system monitors local filesystem. For multi-machine deployment, use file synchronization mechanisms (rsync, NFS, or CI/CD push). Each machine independently detects local file changes and updates cache automatically.