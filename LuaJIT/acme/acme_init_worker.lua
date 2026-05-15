-- acme_init_worker.lua
-- 注意：init_worker 阶段没有请求上下文，不能读取 ngx.var

local ssl_certs = require "acme.acme_ssl_certs"

-- 只在 worker 0 执行初始化，避免多 worker 重复读文件写 shared_dict
if ngx.worker.id() == 0 then
    local ok, err = pcall(ssl_certs.init_certs)
    if not ok then
        ngx.log(ngx.ERR, "SSL certs init error: " .. tostring(err))
    end
end

-- 只在 worker 0 启动定时器，避免 reload 后定时器翻倍
if ngx.worker.id() == 0 then
    local function monitor_timer(premature)
        -- premature=true 表示 worker 正在退出，停止递归，防止资源泄漏
        if premature then
            ngx.log(ngx.INFO, "acme monitor timer: worker is exiting, stop.")
            return
        end

        local ok, err = pcall(ssl_certs.monitor_certs)
        if not ok then
            ngx.log(ngx.ERR, "SSL certs monitor error: " .. tostring(err))
        end

        -- 递归注册下一次定时器
        local ok, err = ngx.timer.at(ssl_certs.check_interval, monitor_timer)
        if not ok then
            ngx.log(ngx.ERR, "Failed to create monitor timer: " .. tostring(err))
        end
    end

    local ok, err = ngx.timer.at(ssl_certs.check_interval, monitor_timer)
    if not ok then
        ngx.log(ngx.ERR, "Failed to create initial monitor timer: " .. tostring(err))
    end
end