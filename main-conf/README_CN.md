# 动态 SSL 证书管理

> 基于 Tengine + LuaJIT 的 SSL 证书热重载解决方案。实现多域名证书自动加载与动态替换，无需重启或 reload。

[![Tengine](https://img.shields.io/badge/Tengine-2.1%2B-blue)](http://tengine.taobao.org/)
[![LuaJIT](https://img.shields.io/badge/LuaJIT-2.1-orange)](https://luajit.org/)
[![lua--resty--core](https://img.shields.io/badge/lua--resty--core-required-green)](https://github.com/openresty/lua-resty-core)
[![License](https://img.shields.io/badge/license-MIT-lightgrey)](#)

---

## 目录

- [功能特性](#功能特性)
- [项目结构](#项目结构)
- [工作原理](#工作原理)
- [快速开始](#快速开始)
- [配置说明](#配置说明)
- [证书管理](#证书管理)
- [测试验证](#测试验证)
- [注意事项](#注意事项)
- [常见问题](#常见问题)

---

## 功能特性

- 🔄 **热重载**: 证书替换后 ≤10s 自动刷新，无需 reload
- 🗂 **多域名支持**: 基于 SNI 自动匹配域名，支持无限域名
- 🌐 **通配符后缀匹配**: `*.example.com` 子域名自动映射到同一证书目录
- ⚡ **高性能缓存**: 证书预加载到 `lua_shared_dict`，握手时零 I/O
- 🔒 **优雅降级**: 缓存失效或解析失败时自动回退到静态证书
- 🎛 **细粒度控制**: 可按 server 级别启用/禁用，相互独立
- 🛡 **故障隔离**: 证书解析失败有完整错误日志，不影响其他域名

---

## 项目结构

```
acme/
├── LuaJIT/
│   └── acme/
│       ├── acme_init_worker.lua   # Worker 初始化：证书预加载 + 定时器注册
│       └── acme_ssl_certs.lua     # 核心逻辑：证书加载、缓存、热重载、握手注入
├── conf.d/
│   ├── sre_example_com.conf       # 示例：使用动态证书的 server 配置
│   └── demo_org.conf              # 示例：使用静态证书的 server 配置
├── main-conf/
│   ├── nginx.conf                 # Tengine 主配置文件
│   └── lua.conf                   # Lua 模块路径 + 阶段钩子配置
└── ssl/
    ├── example_com_ssl.conf       # SSL 参数（协议、加密套件等）
    └── demo_org_ssl.conf          # 静态证书示例的 SSL 参数
```

---

## 工作原理

```
Tengine 启动
    │
    ├─ init_worker_by_lua (仅 worker 0)
    │       ├── 扫描 ssl/ 目录，预加载所有域名证书到 shared_dict
    │       └── 注册定时器（每 10s）：检测证书文件 mtime 变化 → 更新缓存
    │
    └─ 每次 TLS 握手
            ├── ssl_certificate_by_lua 触发
            ├── 读取客户端 SNI → ssl.server_name()
            ├── SNI 解析：精确匹配 → 后缀匹配 → 原始域名回退
            ├── 从 shared_dict 查找域名证书（零 I/O）
            ├── 命中 → parse_pem_cert() + parse_pem_priv_key()
            │         → ssl.clear_certs() + ssl.set_cert() + ssl.set_priv_key()
            └── 未命中 / 解析失败 → 回退到 ssl_certificate 指令指定的静态证书
```

**证书热重载流程:**

```
替换 ssl/<domain>/server.pem + server.key
        │
        └─ 定时器（worker 0，每 10s）
                ├── lfs.attributes() 比较 mtime
                ├── 检测到变化 → io.open() 读取新证书
                └── shared_dict:set() 更新缓存（新握手立即使用新证书）
```

**SNI 域名解析顺序 (resolve_cert_dir):**

```
ssl.server_name() 返回 SNI
        │
        ├─ 1. DOMAIN_ALIAS 精确匹配（最高优先级，用于特殊覆盖）
        ├─ 2. SUFFIX_MAP 后缀匹配（最长匹配优先，带边界检查）
        │       示例: api.example.com → example_com
        │             www.example.com   → example_com
        └─ 3. 原始 SNI 回退（目录名与 SNI 相同）
```

---

## 快速开始

### 前置依赖

| 依赖 | 版本 | 说明 |
|------|------|------|
| Tengine | ≥ 2.1 | 必须编译 `ngx_http_lua_module` |
| LuaJIT | ≥ 2.1 | 需要 FFI 支持 |
| lua-resty-core | 最新版 | 提供 `ngx.ssl` 模块 |
| luafilesystem (lfs) | ≥ 1.7 | 用于 mtime 检测 |

### 安装步骤

**1. 部署 Lua 脚本**

```bash
cp -r LuaJIT/acme /opt/soft/nginx/LuaJIT/acme
```

**2. 放置证书文件**

```bash
# 每个域名一个子目录，固定文件名：server.pem / server.key
mkdir -p /opt/soft/nginx/ssl/<your_domain>
cp your_cert.pem /opt/soft/nginx/ssl/<your_domain>/server.pem
cp your_key.key  /opt/soft/nginx/ssl/<your_domain>/server.key

# 确保 Tengine worker 进程有读取权限
chown -R work:work /opt/soft/nginx/ssl/
chmod 640 /opt/soft/nginx/ssl/<your_domain>/server.key
```

**3. 更新主配置**

将 `main-conf/nginx.conf` 和 `main-conf/lua.conf` 合并到现有配置中，确保包含以下内容：

```nginx
# nginx.conf → http 块
lua_shared_dict ssl_certs         10m;   # 证书缓存，根据域名数量调整
lua_shared_dict ssl_certs_monitor  1m;   # mtime 记录

include /opt/soft/nginx/main-conf/lua.conf;
```

**4. 配置目标 Server**

```nginx
server {
    listen 443 ssl;
    server_name your.domain.com;

    # 静态证书作为占位符和降级回退（必须保留）
    ssl_certificate     /opt/soft/nginx/ssl/<your_domain>/server.pem;
    ssl_certificate_key /opt/soft/nginx/ssl/<your_domain>/server.key;

    # 启用动态证书注入
    include /opt/soft/nginx/main-conf/ssl_lua_block.conf;

    # ... 其他配置
}
```

**5. 验证并启动**

```bash
/opt/soft/nginx/sbin/nginx -t && /opt/soft/nginx/sbin/nginx -s reload

# 验证动态证书是否工作
echo | openssl s_client -connect your.domain.com:443 \
  -servername your.domain.com 2>/dev/null | openssl x509 -noout -dates
```

---

## 配置说明

### lua.conf 关键配置

```nginx
# Lua 模块搜索路径（必须包含 acme 目录）
lua_package_path "/opt/soft/nginx/LuaJIT/?.lua;...;;";

# Worker 初始化：证书预加载 + 定时器（仅 worker 0）
init_worker_by_lua_block { ... }
```

### acme_ssl_certs.lua 可调参数

| 参数 | 默认值 | 说明 |
|------|--------|------|
| `CERT_DIR` | `/opt/soft/nginx/ssl` | 证书根目录，每个子目录对应一个域名 |
| `CHECK_INTERVAL` | `10`（秒） | 定时器检查间隔，可根据需要增大 |
| `CERT_TTL` | `604800`（7天） | shared_dict 缓存过期时间 |
| `SUFFIX_MAP` | 见下表 | 域名后缀 → 证书目录映射表 |
| `DOMAIN_ALIAS` | 空表 | 精确域名覆盖，优先级高于后缀匹配 |

### 域名到证书目录映射

`acme_ssl_certs.lua` 顶部维护两个映射表，用于解决 SNI 域名与证书目录名不匹配的问题：

```lua
-- 后缀匹配：*.example.com 下的所有子域名自动映射到 example_com 目录
-- 新增子域名无需修改代码
local SUFFIX_MAP = {
    ["example.com"] = "example_com",
    ["demo.org"] = "demo_org",
}

-- 精确匹配：优先级高于后缀匹配，用于特殊覆盖
local DOMAIN_ALIAS = {
    -- ["special.example.com"] = "other_cert_dir",
}
```

**解析顺序**：精确匹配 → 最长后缀匹配（带边界检查）→ 原始 SNI 回退。

添加新的 `*.example.com` 子域名时，**无需修改代码**，只需确保证书目录存在即可。如果某个特定子域名使用不同证书，在 `DOMAIN_ALIAS` 中添加精确覆盖。

---

## 证书管理

### 添加新域名证书

```bash
# 1. 创建域名目录并放置证书
mkdir -p /opt/soft/nginx/ssl/new_domain_com
cp new_domain.pem /opt/soft/nginx/ssl/new_domain_com/server.pem
cp new_domain.key /opt/soft/nginx/ssl/new_domain_com/server.key

# 2. 定时器会在下一次扫描时自动加载（≤10s），无需额外操作
```

### 更新现有证书（热重载）

```bash
# 直接替换证书文件，无需 reload
cp new_cert.pem /opt/soft/nginx/ssl/example_com/server.pem
cp new_key.key  /opt/soft/nginx/ssl/example_com/server.key

# 验证新证书已生效（等待 ≤10s）
sleep 12
echo | openssl s_client -connect sre.example.com:443 \
  -servername sre.example.com 2>/dev/null | openssl x509 -noout -dates
```

---

## 测试验证

### 冒烟测试（必需）

```bash
# 1. 模块加载检查
grep -E "Cert initialized|acme.*error" /opt/soft/nginx/logs/error.log

# 2. SNI 握手验证
echo | openssl s_client -connect sre.example.com:443 \
  -servername sre.example.com 2>/dev/null | openssl x509 -noout -fingerprint

# 3. 热重载验证
openssl req -x509 -newkey rsa:2048 -days 365 -nodes \
  -keyout /opt/soft/nginx/ssl/example_com/server.key \
  -out    /opt/soft/nginx/ssl/example_com/server.pem \
  -subj "/CN=sre.example.com" 2>/dev/null
sleep 12
# 检查指纹是否变化
echo | openssl s_client -connect sre.example.com:443 \
  -servername sre.example.com 2>/dev/null | openssl x509 -noout -fingerprint
```

### 动态证书路径验证（故障注入法）

验证握手确实走 Lua 动态路径，而非静态证书：

```bash
# 1. 向 shared_dict 写入脏数据
curl http://127.0.0.1/debug_poison   # 需要预先配置调试端点（仅测试环境）

# 2. 发起握手，如果出现错误，说明动态路径正常工作
echo | openssl s_client -connect sre.example.com:443 \
  -servername sre.example.com

# 3. 验证后恢复
/opt/soft/nginx/sbin/nginx -s reload
```

### Reload 稳定性验证

```bash
# 连续 10 次 reload 后，验证定时器频率不翻倍
for i in $(seq 1 10); do
  /opt/soft/nginx/sbin/nginx -s reload; sleep 2
done
sleep 60
# 应该约为 6 条（每 10s 一次），而不是 60 条
grep "SSL certs monitor" /opt/soft/nginx/logs/error.log | tail -20 | wc -l
```

---

## 注意事项

> ⚠️ **握手期间禁止阻塞 I/O**
> `ssl_certificate_by_lua` 在 TLS 握手期间执行。任何 `io.open` 或 `lfs` 调用都会阻塞整个 worker 事件循环。本项目确保握手路径仅从 `shared_dict` 读取（纳秒级延迟），文件 I/O 仅在后台定时器中发生。

> ⚠️ **必须保留静态证书占位符**
> `ssl_certificate` 指令必须保留有效证书，作为 Tengine 启动验证和缓存失效时的降级回退。移除它会导致 Tengine 启动失败。

> ⚠️ **证书解析顺序确保回退安全**
> `set_cert_and_key` 严格遵循 `parse → clear_certs → set` 顺序。当解析失败时，不会调用 `clear_certs`，因此静态证书保持有效，握手可以正常进行，不会中断服务。

> ⚠️ **shared_dict 容量规划**
> 计算公式：`域名数量 × 平均证书大小(~5KB) × 3`，留适当余量。当容量不足时，LRU 淘汰会触发，增加缓存失效频率（WARN 日志）。

| 域名数量 | 推荐 ssl_certs 大小 |
|----------|---------------------|
| ≤ 50     | 10m（默认）         |
| 50~200   | 32m                 |
| 200+     | 64m+                |

---

## 常见问题

**Q: 证书在 10s 后仍未更新？**

检查定时器是否运行：
```bash
grep "acme monitor\|Cert hot-updated" /opt/soft/nginx/logs/error.log | tail -5
```
如果没有日志，检查 worker 0 的 `init_worker` 是否有错误。

---

**Q: error.log 中出现 `cert cache miss`？**

正常 WARN 日志，可能原因：TTL 过期（7天）、shared_dict LRU 淘汰、或 Tengine 刚重启缓存尚未预加载。缓存在下次定时器扫描时会自动补充（≤10s），期间回退到静态证书，不影响服务。

---

**Q: 新子域名的动态证书不工作？**

检查 `acme_ssl_certs.lua` 中的 `SUFFIX_MAP` 是否覆盖该域名后缀。例如，添加 `foo.example.com` 会自动匹配，如果 `SUFFIX_MAP` 包含 `["example.com"] = "example_com"`。如果仍不工作，检查 error.log 中的 `cert cache miss (lookup: ...)` 日志，确认解析的目录名是否正确。

---

**Q: 如何紧急回滚？**

注释掉对应 server 块中的 `ssl_lua_block.conf` 引用：
```nginx
# include /opt/soft/nginx/main-conf/ssl_lua_block.conf;
```
```bash
/opt/soft/nginx/sbin/nginx -s reload  # 立即生效，无需重启
```

---

**Q: 如何在多台机器间同步证书？**

本系统监控本地文件系统。多机部署时，使用文件同步机制（rsync、NFS 或 CI/CD 推送）。每台机器独立检测本地文件变化并自动更新缓存。