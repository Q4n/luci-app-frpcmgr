module("luci.controller.frpcmgr", package.seeall)

-- 修改：将调试辅助函数提前定义，确保在任何函数调用 dbg 之前可用
local function shellescape(s)
    if not s then return "''" end
    return "'" .. tostring(s):gsub("'", "'\\''") .. "'"
end

local function dbg(msg)
    local ok, err
    local fs = require "nixio.fs"
    local path = "/tmp/frpcmgr-debug.log"
    local text = os.date("%Y-%m-%d %H:%M:%S") .. " " .. tostring(msg) .. "\n"
    local flagfile = "/etc/config/frpcmgr/log_enabled"

    -- 只有当 flagfile 内容为 "1" 时，才写入 /tmp 文件（持久化开关）
    local write_tmp = false
    pcall(function()
        if fs.access(flagfile) then
            local v = fs.readfile(flagfile) or ""
            write_tmp = (v:match("^%s*1%s*$") ~= nil)
        end
    end)

    if write_tmp then
        pcall(function()
            if not fs.access(path) then
                fs.writefile(path, "")
            end
        end)
        ok, err = pcall(function()
            local fh = io.open(path, "a")
            if fh then
                fh:write(text)
                fh:close()
            end
        end)
        if not ok then
            pcall(function()
                os.execute("logger -t frpcmgr " .. shellescape("dbg file write failed: " .. tostring(err)))
            end)
        end
    end

    -- 始终写入 syslog，便于不依赖 /tmp 的监控
    pcall(function()
        os.execute("logger -t frpcmgr " .. shellescape(tostring(msg)))
    end)
end

local function log_file_info(path)
    if not path or path == "" then
        dbg("log_file_info called with empty path")
        return
    end
    local fs = require "nixio.fs"
    dbg("checking path: " .. path .. " exists=" .. tostring(fs.access(path)))
    local cmd = "ls -ld '" .. path:gsub("'", "'\\''") .. "' 2>&1"
    local ok, out = pcall(function()
        local p = io.popen(cmd)
        if not p then return nil end
        local s = p:read("*a")
        p:close()
        return s
    end)
    if ok and out then
        dbg("ls output for " .. path .. ": " .. out:gsub("%s+$",""))
    else
        dbg("failed to run ls for " .. path)
    end
end

-- 新增：helper 用于通过 start-stop-daemon 启动/停止 根据 boot 字符串和 name 创建 pidfile /var/run/frpcmgr-<name>.pid
local function find_start_stop_daemon()
    local fs = require "nixio.fs"
    local candidates = { "/sbin/start-stop-daemon", "/usr/sbin/start-stop-daemon", "/bin/start-stop-daemon", "/usr/bin/start-stop-daemon", "start-stop-daemon" }
    for _, p in ipairs(candidates) do
        if p:match("^/") then
            if fs.access(p) then return p end
        else
            -- 如果未找到绝对路径，保留命令名作为最后的兜底（可能在 PATH 中）
            -- 但优先返回绝对路径
        end
    end
    return "start-stop-daemon"
end

local function read_proc_cmdline(pid)
    local ok, txt = pcall(function()
        local f = io.open("/proc/"..tostring(pid).."/cmdline", "r")
        if not f then return nil end
        local s = f:read("*a")
        f:close()
        if s then return (s:gsub("%z", " ")) end
        return nil
    end)
    if ok then return txt else return nil end
end

local function start_process(name, boot)
    if not name or name == "" or not boot or boot == "" then
        dbg("start_process: missing name/boot")
        return
    end
    local fs = require "nixio.fs"
    local ssd = find_start_stop_daemon()
    dbg("start_process: using start-stop-daemon = " .. tostring(ssd))

    local exec_path, rest = boot:match("^%s*(%S+)%s*(.*)$")
    if not exec_path then
        dbg("start_process: cannot parse boot: " .. tostring(boot))
        return
    end

    local pidfile = "/tmp/frpcmgr-" .. name .. ".pid"
    local logfile = "/tmp/frpcmgr-" .. name .. ".log"

    -- 如果已有 pidfile，验证 pid 对应的 cmdline 是否与 boot 匹配；不匹配或 pid 死亡则删除 pidfile
    pcall(function()
        if fs.access(pidfile) then
            local fh = io.open(pidfile, "r")
            if fh then
                local pid = fh:read("*l")
                fh:close()
                if pid and pid:match("^%d+$") then
                    local cmdline = read_proc_cmdline(pid)
                    if cmdline and cmdline:match("%S") and cmdline:find((boot or ""):gsub("'",""), 1, true) then
                        dbg("start_process: existing pidfile " .. pidfile .. " points to matching pid " .. pid .. ", skipping removal")
                    else
                        dbg("start_process: removing stale/non-matching pidfile " .. pidfile .. " (pid=" .. tostring(pid) .. ", cmdline=" .. tostring(cmdline) .. ")")
                        pcall(function() fs.remove(pidfile) end)
                    end
                else
                    dbg("start_process: removing unreadable pidfile " .. pidfile)
                    pcall(function() fs.remove(pidfile) end)
                end
            end
        end
    end)

    -- 构建要执行的子命令：exec <exec_path> <args...> >> <logfile> 2>&1
    local args_raw = ""
    if rest and rest ~= "" then
        -- 保留原始参数串（不加额外的 -- 前缀），用于构造被 sh -c 执行的命令
        args_raw = rest
    end

    local inner_cmd = "exec " .. shellescape(exec_path)
    if args_raw ~= "" then
        -- 这里 args_raw 可能包含空格/引号等，逐个安全地 shellescape 再拼接
        local parts = {}
        for a in args_raw:gmatch("%S+") do parts[#parts+1] = shellescape(a) end
        inner_cmd = inner_cmd .. " " .. table.concat(parts, " ")
    end
    inner_cmd = inner_cmd .. " >> " .. shellescape(logfile) .. " 2>&1"

    -- 使用 /bin/sh -c 'exec ... >> logfile 2>&1' 作为 start-stop-daemon 要执行的可执行文件/参数
    local outfile = "/tmp/frpcmgr-start-" .. name .. ".log"
    local cmd = ssd .. " -S -b -x " .. shellescape("/bin/sh")
        .. " -m -p " .. shellescape(pidfile)
        .. " -- -c " .. shellescape(inner_cmd)
        .. " 2>" .. shellescape(outfile)

    dbg("start_process: executing: " .. cmd)
    local ok, res = pcall(function() return os.execute(cmd) end)
    if not ok then
        dbg("start_process: os.execute pcall failed: " .. tostring(res))
    else
        dbg("start_process: os.execute returned: " .. tostring(res))
    end

    -- 若 pidfile 未创建，记录 stderr 内容并尝试回退（保留原有 nohup 回退，但也重定向到 logfile）
    pcall(function()
        if not fs.access(pidfile) then
            local errtxt = ""
            if fs.access(outfile) then
                errtxt = fs.readfile(outfile) or ""
            end
            dbg("start_process: pidfile not created: " .. pidfile .. " (start-stop-daemon stderr: " .. tostring(errtxt) .. ")")

            -- 备用启动：用 nohup/sh 启动并把 PID 写入 pidfile，同时把 stdout/stderr 追加到 logfile
            local inner_nohup = "nohup " .. shellescape(exec_path)
            if args_raw ~= "" then
                local parts = {}
                for a in args_raw:gmatch("%S+") do parts[#parts+1] = shellescape(a) end
                inner_nohup = inner_nohup .. " " .. table.concat(parts, " ")
            end
            inner_nohup = inner_nohup .. " >> " .. shellescape(logfile) .. " 2>&1 & echo $! > " .. shellescape(pidfile)
            local shcmd = "/bin/sh -c " .. shellescape(inner_nohup)
            dbg("start_process: fallback executing: " .. shcmd)
            local ok2, res2 = pcall(function() return os.execute(shcmd) end)
            if not ok2 then
                dbg("start_process: fallback os.execute pcall failed: " .. tostring(res2))
            else
                dbg("start_process: fallback os.execute returned: " .. tostring(res2))
            end

            if fs.access(pidfile) then
                dbg("start_process: fallback created pidfile: " .. pidfile)
            else
                dbg("start_process: fallback did not create pidfile: " .. pidfile .. " (check " .. outfile .. " and " .. logfile .. ")")
            end
        else
            dbg("start_process: pidfile created: " .. pidfile)
        end
    end)
end

local function stop_process(name, boot)
    if not name or name == "" then
        dbg("stop_process: missing name")
        return
    end
    local fs = require "nixio.fs"
    local ssd = find_start_stop_daemon()
    dbg("stop_process: using start-stop-daemon = " .. tostring(ssd))

    local pidfile = "/tmp/frpcmgr-" .. name .. ".pid"
    local exec_path = nil
    if boot and boot ~= "" then
        exec_path = boot:match("^%s*(%S+)")
    end

    -- 先尝试使用 BusyBox 风格停止：-K stop, -x exec, -p pidfile
    local tried_ssd = false
    if exec_path then
        local cmd_ssd = ssd .. " -K -x " .. shellescape(exec_path) .. " -p " .. shellescape(pidfile) .. " >/dev/null 2>&1"
        dbg("stop_process: trying start-stop-daemon stop: " .. cmd_ssd)
        pcall(function() os.execute(cmd_ssd) end)
        tried_ssd = true
    elseif fs.access(pidfile) then
        local cmd_ssd = ssd .. " -K -p " .. shellescape(pidfile) .. " >/dev/null 2>&1"
        dbg("stop_process: trying start-stop-daemon stop by pidfile: " .. cmd_ssd)
        pcall(function() os.execute(cmd_ssd) end)
        tried_ssd = true
    end

    -- 若有 boot 字符串，直接用 pkill -f 匹配完整 boot 进行杀进程（用户要求以 boot 作为匹配条件）
    if boot and boot ~= "" then
        local safe_boot = boot:gsub("'", "'\\''")
        local pkill_cmd = "pgrep -f -- '" .. safe_boot .. "' >/dev/null 2>&1 && pkill -f -- '" .. safe_boot .. "' || true"
        dbg("stop_process: pkill fallback (match boot): " .. pkill_cmd)
        pcall(function() os.execute(pkill_cmd) end)
    end

    -- 清理残留 pidfile（若进程已不存在或 cmdline 不匹配）
    pcall(function()
        if fs.access(pidfile) then
            local pid = nil
            local fh = io.open(pidfile, "r")
            if fh then
                pid = fh:read("*l")
                fh:close()
            end
            if pid and pid:match("^%d+$") then
                local alive = os.execute("kill -0 " .. pid .. " >/dev/null 2>&1")
                local cmdline = read_proc_cmdline(pid)
                -- 若进程不存在或 cmdline 与期望 boot 不匹配则移除 pidfile
                if (not alive) or (boot and boot ~= "" and (not cmdline or cmdline:find(boot, 1, true) == nil)) then
                    pcall(function() fs.remove(pidfile) end)
                    dbg("stop_process: removed stale or non-matching pidfile " .. pidfile .. " (pid=" .. tostring(pid) .. ", cmdline=" .. tostring(cmdline) .. ")")
                else
                    dbg("stop_process: pid " .. tostring(pid) .. " still alive and matches boot")
                end
            else
                -- 非数字或无法读取，尝试删除
                pcall(function() fs.remove(pidfile) end)
                dbg("stop_process: removed non-numeric or unreadable pidfile " .. pidfile)
            end
        end
    end)
end

function index()
    local fs = require "nixio.fs"
    if not fs.access("/etc/config/frpcmgr") then
        fs.mkdir("/etc/config/frpcmgr")
    end

    -- 改为使用 action_index 渲染模板，并新增 add/log/clear/delete 路由
    entry({"admin", "services", "frpcmgr"}, call("action_index"), _("FRPC Manager"), 20).dependent = true
    entry({"admin", "services", "frpcmgr", "save"}, call("action_save")).leaf = true
    entry({"admin", "services", "frpcmgr", "add"}, call("action_add")).leaf = true
    entry({"admin", "services", "frpcmgr", "delete"}, call("action_delete")).leaf = true
    entry({"admin", "services", "frpcmgr", "log"}, call("action_logview")).leaf = true
    entry({"admin", "services", "frpcmgr", "clear"}, call("action_clear")).leaf = true
    -- 新增：手动刷新 status 的路由
    entry({"admin", "services", "frpcmgr", "refresh"}, call("action_refresh")).leaf = true
end

-- 页面渲染：读取 frpcmgr.ini 和各 config-*.ini，把 configs 数组传入模板
function action_index()
    local tpl = require "luci.template"
    local fs  = require "nixio.fs"

    dbg("action_index start")

    local ini_file = "/etc/config/frpcmgr/frpcmgr.ini"
    local configs = {}

    if fs.access(ini_file) then
        local section
        for line in io.lines(ini_file) do
            -- 允许行首/行尾空白
            local sec = line:match("^%s*%[(.-)%]%s*$")
            if sec then
                section = sec
                configs[section] = { name = section }
            else
                local k,v = line:match("^%s*(%w+)%s*=%s*(.-)%s*$")
                if k == "enable" then
                    configs[section].enable = (v == "1")
                elseif k == "boot" then
                    configs[section].boot = v
                end
            end
        end
        dbg("action_index: read ini_file " .. ini_file)
    else
        dbg("action_index: ini_file not found: " .. ini_file)
    end

    -- 加载每个 config 文件内容 & 计算 status
    for name, c in pairs(configs) do
        local path = "/etc/config/frpcmgr/config-" .. name .. ".ini"
        if fs.access(path) then
            c.content = fs.readfile(path)
            dbg("action_index: read config file: " .. path .. " (size=" .. tostring(#(c.content or "")) .. ")")
        else
            c.content = ""
            dbg("action_index: config file missing: " .. path)
        end

        -- determine boot command to check (use ini boot or default)
        local check_cmd = c.boot or ("/usr/bin/frpc -c " .. path)
        local pidfile = "/tmp/frpcmgr-" .. name .. ".pid"
        local running = false
        pcall(function()
            if fs.access(pidfile) then
                local fh = io.open(pidfile, "r")
                if fh then
                    local pid = fh:read("*l")
                    fh:close()
                    if pid and pid:match("^%d+$") then
                        local alive = os.execute("kill -0 " .. pid .. " >/dev/null 2>&1")
                        local cmdline = read_proc_cmdline(pid)
                        -- 优先以 cmdline 是否包含 check_cmd 来判定是否是我们关心的进程
                        if alive and cmdline and cmdline:find(check_cmd, 1, true) then
                            running = true
                            dbg("action_index: pidfile " .. pidfile .. " -> pid " .. pid .. " is alive and matches check_cmd")
                        else
                            dbg("action_index: pidfile " .. pidfile .. " -> pid " .. tostring(pid) .. " not matching (alive=" .. tostring(alive) .. ", cmdline=" .. tostring(cmdline) .. "), removing pidfile")
                            pcall(function() fs.remove(pidfile) end)
                        end
                    else
                        dbg("action_index: pidfile " .. pidfile .. " contains invalid pid: " .. tostring(pid) .. ", removing")
                        pcall(function() fs.remove(pidfile) end)
                    end
                end
            else
                dbg("action_index: no pidfile at " .. pidfile)
            end
        end)

        -- 若 pidfile 未命中，尝试 pgrep -f 精确匹配完整 boot 字符串
        if not running then
            pcall(function()
                local p = io.popen("pgrep -f -- " .. shellescape(check_cmd) .. " 2>/dev/null")
                if p then
                    local s = p:read("*a")
                    p:close()
                    if s and s:match("%S") then
                        running = true
                        dbg("action_index: pgrep -f matched for check_cmd: " .. tostring(check_cmd))
                    else
                        dbg("action_index: pgrep -f no match for check_cmd")
                    end
                end
            end)
        end

        -- 最后回退到原有的 ps + grep-F（兼容旧行为）
        if not running then
            local ok, out = pcall(function()
                local p = io.popen("ps w 2>/dev/null | grep -F " .. shellescape(check_cmd) .. " | grep -v grep 2>/dev/null")
                if not p then return "" end
                local s = p:read("*a")
                p:close()
                return s or ""
            end)
            if ok and out and out:match("%S") then
                running = true
                dbg("action_index: ps+grep matched for check_cmd")
            else
                dbg("action_index: ps+grep no match for check_cmd")
            end
        end

        c.status = running and "running" or "stopped"
        dbg("action_index: status for " .. name .. " -> " .. c.status .. " (check_cmd='" .. tostring(check_cmd) .. "' pidfile='" .. pidfile .. "')")
    end

    -- 转为数组并排序，便于模板使用 ipairs
    local arr = {}
    for _, c in pairs(configs) do arr[#arr+1] = c end
    table.sort(arr, function(a,b) return a.name < b.name end)

    dbg("action_index: prepared " .. tostring(#arr) .. " configs, rendering template")
    tpl.render("frpcmgr/index", { configs = arr })
    dbg("action_index finished")
end

-- 保存逻辑（增强：支持重命名 name.<oldname> -> newname，并同步 frpcmgr.ini & 文件名）
function action_save()
    -- ...existing code before local ini_file...
    local http = require "luci.http"
    local fs   = require "nixio.fs"
    local dsp  = require "luci.dispatcher"

    dbg("action_save start")
    local post = http.formvalue()

    -- 新增：在此函数内定义 ini_file（之前缺失会导致写入失败）
    local ini_file = "/etc/config/frpcmgr/frpcmgr.ini"

    local function trim(s) return tostring(s):match("^%s*(.-)%s*$") end
    local function valid_name(n) return n and tostring(n):match("^[%w%-%_]+$") end

    -- 读取旧 ini，收集旧的 enable 与 boot（用于对比和停止）
    local old_states = {}
    if fs.access(ini_file) then
        local cur_section
        for line in io.lines(ini_file) do
            local sec = line:match("^%s*%[(.-)%]%s*$")
            if sec then
                cur_section = sec
                old_states[cur_section] = old_states[cur_section] or {}
            else
                local k,v = line:match("^%s*(%w+)%s*=%s*(.-)%s*$")
                if cur_section and k == "enable" then
                    old_states[cur_section].enable = (v == "1")
                elseif cur_section and k == "boot" then
                    old_states[cur_section].boot = v
                end
            end
        end
        dbg("action_save: loaded old_states count=" .. tostring(#(old_states or {})))
    end

    -- 先汇总所有字段，key 格式是 "<field>.<oldname>"
    local lines = {}
    for k, v in pairs(post) do
        local field, oldname = k:match("^(%w+)%.(.+)$")
        if field and oldname then
            lines[oldname] = lines[oldname] or { name = oldname }
            if field == "boot" then
                lines[oldname].boot = v
            elseif field == "config" then
                lines[oldname].content = v
            elseif field == "enable" then
                lines[oldname].enable = true
            elseif field == "name" then
                lines[oldname].newname = trim(v)
            end
        end
    end

    dbg("action_save: parsed items count=" .. tostring(#(lines or {})))

    -- 处理每项：执行重命名（若需要）、写入配置文件、构造 ini 段
    local enable_lines = {}
    local dir = "/etc/config/frpcmgr"
    if not fs.access(dir) then fs.mkdir(dir) end

    for oldname, item in pairs(lines) do
        local newname = item.newname and item.newname ~= "" and item.newname or oldname
        if not valid_name(newname) then
            dbg("action_save: invalid newname '" .. tostring(newname) .. "' for oldname '" .. tostring(oldname) .. "', fallback")
            newname = oldname
        end

        local old_path = dir .. "/config-" .. oldname .. ".ini"
        local new_path = dir .. "/config-" .. newname .. ".ini"

        -- 尝试重命名（当需要且旧文件存在且目标不存在）
        if newname ~= oldname and fs.access(old_path) then
            if not fs.access(new_path) then
                local ok, err = pcall(function() os.rename(old_path, new_path) end)
                if ok then
                    dbg("action_save: renamed " .. old_path .. " -> " .. new_path)
                else
                    dbg("action_save: rename failed " .. tostring(err) .. ", will write to old path")
                    new_path = old_path
                    newname = oldname
                end
            else
                dbg("action_save: target exists, skip rename: " .. new_path)
                new_path = old_path
                newname = oldname
            end
        end

        -- 写入配置内容（以 new_path 为准）
        if item.content ~= nil then
            local ok, err = pcall(function() fs.writefile(new_path, item.content) end)
            if ok then
                dbg("action_save: wrote config file: " .. new_path .. " (len=" .. tostring(#(item.content or "")) .. ")")
            else
                dbg("action_save: failed to write config file: " .. new_path .. " err=" .. tostring(err))
            end
        end

        -- 更新 boot：若包含旧路径则替换为 new_path；否则保持表单中的值或空
        local boot = item.boot or ""
        if newname ~= oldname and boot and boot:find(old_path, 1, true) then
            boot = boot:gsub(old_path, new_path)
            dbg("action_save: updated boot for rename: " .. tostring(oldname) .. " -> " .. tostring(newname) .. " boot=" .. tostring(boot))
        end

        enable_lines[#enable_lines+1] = string.format("[%s]\nenable=%s\nboot=%s\n",
            newname, (item.enable and "1" or "0"), boot or "")

        -- 对比旧状态，若发生变化则启动或停止
        local old = old_states[oldname] or old_states[newname] or {}
        local old_enable = old.enable and true or false
        local new_enable = item.enable and true or false
        if old_enable ~= new_enable then
            if new_enable then
                dbg("action_save: enable changed 0->1 for " .. newname .. ", starting")
                start_process(newname, boot)
            else
                dbg("action_save: enable changed 1->0 for " .. newname .. ", stopping")
                stop_process(newname, boot or ("/usr/bin/frpc -c " .. dir .. "/config-"..newname..".ini"))
            end
        end
    end

    -- 写回 frpcmgr.ini（以新的名称为准）
    local ok, err = pcall(function() fs.writefile(ini_file, table.concat(enable_lines, "\n")) end)
    if ok then
        dbg("action_save: wrote ini_file: " .. ini_file)
    else
        dbg("action_save: failed to write ini_file: " .. tostring(err))
    end

    dbg("action_save finished")
    http.redirect(dsp.build_url("admin/services/frpcmgr"))
end

-- 新增配置项：去掉行首空格写入 boot
function action_add()
    local http = require "luci.http"
    local fs   = require "nixio.fs"
    local dsp  = require "luci.dispatcher"

    local name = tostring(http.formvalue("new_name") or ""):match("^%s*(.-)%s*$") -- trim
    dbg("action_add start, new_name='" .. tostring(name) .. "'")
    if name == "" then
        dbg("action_add: empty name, abort")
        http.redirect(dsp.build_url("admin/services/frpcmgr"))
        return
    end

    -- 简单校验：只允许字母数字、下划线和短横
    if not name:match("^[%w%-_]+$") then
        dbg("action_add: invalid name: " .. tostring(name))
        http.redirect(dsp.build_url("admin/services/frpcmgr"))
        return
    end

    local dir = "/etc/config/frpcmgr"
    if not fs.access(dir) then fs.mkdir(dir) dbg("action_add: created dir " .. dir) end

    local cfg_path = dir .. "/config-" .. name .. ".ini"
    if fs.access(cfg_path) then
        dbg("action_add: config already exists: " .. cfg_path)
        http.redirect(dsp.build_url("admin/services/frpcmgr"))
        return
    end

    -- 创建基础 config 文件（空白或注释）
    local ok, err = pcall(function() fs.writefile(cfg_path, "# config " .. name .. "\n") end)
    if ok then
        dbg("action_add: created config file: " .. cfg_path)
    else
        dbg("action_add: failed to create config file: " .. tostring(err))
    end

    -- 生成 boot 命令（绝对路径）
    local boot_cmd = "/usr/bin/frpc -c " .. cfg_path

    -- 在 frpcmgr.ini 追加 section（带 boot），去掉行首空格
    local ini_file = dir .. "/frpcmgr.ini"
    local content = ""
    if fs.access(ini_file) then
        content = fs.readfile(ini_file) or ""
    end
    content = content .. string.format("\n[%s]\nenable=0\nboot=%s\n", name, boot_cmd)
    local ok2, err2 = pcall(function() fs.writefile(ini_file, content) end)
    if ok2 then
        dbg("action_add: updated ini_file: " .. ini_file)
    else
        dbg("action_add: failed to update ini_file: " .. tostring(err2))
    end

    dbg("action_add finished for " .. tostring(name))
    http.redirect(dsp.build_url("admin/services/frpcmgr"))
end

-- 删除配置项：改进 ini 重写逻辑，若为空则删除文件
function action_delete()
    local http = require "luci.http"
    local fs   = require "nixio.fs"
    local dsp  = require "luci.dispatcher"
    local nixio = require "nixio"

    local name = tostring(http.formvalue("del_name") or ""):match("^%s*(.-)%s*$")
    dbg("action_delete start for '" .. tostring(name) .. "'")

    -- 记录当前进程 uid/gid，帮助确认运行权限
    pcall(function()
        dbg("process uid=" .. tostring(nixio.getuid()) .. " gid=" .. tostring(nixio.getgid()))
    end)

    -- 记录相关路径权限信息
    local dir = "/etc/config/frpcmgr"
    local cfg_path = dir .. "/config-" .. name .. ".ini"
    local ini_file = dir .. "/frpcmgr.ini"
    log_file_info(dir)
    log_file_info(cfg_path)
    log_file_info(ini_file)
    log_file_info("/usr/bin/frpc")

    if name == "" or not name:match("^[%w%-_]+$") then
        dbg("invalid name or empty, abort")
        http.redirect(dsp.build_url("admin/services/frpcmgr"))
        return
    end

    local dir = "/etc/config/frpcmgr"
    local cfg_path = dir .. "/config-" .. name .. ".ini"

    -- 先尝试停止对应进程（若有）
    -- 读取可能存在的 boot 字段以传给 stop_process
    local boot_val = nil
    if fs.access(ini_file) then
        local cur = nil
        for line in io.lines(ini_file) do
            local sec = line:match("^%s*%[(.-)%]%s*$")
            if sec then
                cur = sec
            else
                if cur == name then
                    local k,v = line:match("^%s*(%w+)%s*=%s*(.-)%s*$")
                    if k == "boot" then boot_val = v end
                end
            end
        end
    end
    dbg("action_delete: attempting stop before removal, boot=" .. tostring(boot_val))
    stop_process(name, boot_val)

    if fs.access(cfg_path) then
        dbg("config exists: " .. cfg_path .. ", attempting remove")
        local ok, err = pcall(function() fs.remove(cfg_path) end)
        if ok then
            dbg("fs.remove called for " .. cfg_path)
        else
            dbg("fs.remove error for " .. cfg_path .. ": " .. tostring(err))
        end
    else
        dbg("config file not found: " .. cfg_path)
    end

    -- 从 frpcmgr.ini 中移除对应 section
    local ini_file = dir .. "/frpcmgr.ini"
    if fs.access(ini_file) then
        dbg("ini file exists: " .. ini_file .. ", processing")
        local out = {}
        local in_target = false
        local found = false
        for line in io.lines(ini_file) do
            local sec = line:match("^%s*%[(.-)%]%s*$")
            if sec then
                if sec == name then
                    in_target = true
                    found = true
                    dbg("found target section: [" .. sec .. "], skipping")
                else
                    in_target = false
                    out[#out+1] = line
                end
            else
                if not in_target then
                    out[#out+1] = line
                else
                    dbg("skipping line in target section: " .. tostring(line))
                end
            end
        end

        if not found then
            dbg("section [" .. name .. "] not found in ini")
        end

        local new_content = table.concat(out, "\n")
        -- 若内容为空则删除 ini 文件，避免写入空文件
        if new_content:match("^%s*$") then
            local ok, err = pcall(function() fs.remove(ini_file) end)
            if ok then
                dbg("removed empty ini file: " .. ini_file)
            else
                dbg("failed to remove ini file: " .. tostring(err))
            end
        else
            local ok, err = pcall(function() fs.writefile(ini_file, new_content) end)
            if ok then
                dbg("wrote ini file: " .. ini_file .. " (length " .. tostring(#new_content) .. ")")
            else
                dbg("failed to write ini file: " .. tostring(err))
            end
        end
    else
        dbg("ini file not found: " .. ini_file)
    end

    dbg("action_delete finished for '" .. name .. "'")
    http.redirect(dsp.build_url("admin/services/frpcmgr"))
end

-- 新：显示 /tmp/frpcmgr-debug.log 或 单个配置的 /tmp/frpcmgr-<name>.log 内容
function action_logview()
    local http = require "luci.http"
    local tpl  = require "luci.template"
    local fs   = require "nixio.fs"
    local dsp  = require "luci.dispatcher"

    dbg("action_logview called")

    local flagfile = "/etc/config/frpcmgr/log_enabled"

    -- 如果是设置请求
    if http.formvalue("set_log") then
        local enable = http.formvalue("enable_log") == "1"
        dbg("action_logview: set_log request, enable=" .. tostring(enable))
        if enable then
            pcall(function() fs.writefile(flagfile, "1") end)
            dbg("action_logview: wrote flagfile " .. flagfile)
        else
            pcall(function() if fs.access(flagfile) then fs.remove(flagfile) end end)
            dbg("action_logview: removed flagfile " .. flagfile)
        end
        http.redirect(dsp.build_url("admin/services/frpcmgr/log"))
        return
    end

    -- 可选 name 参数：查看单个 config 的 /tmp/frpcmgr-<name>.log
    local name = tostring(http.formvalue("name") or ""):match("^%s*(.-)%s*$")
    local path = "/tmp/frpcmgr-debug.log"
    if name and name ~= "" then
        path = "/tmp/frpcmgr-" .. name .. ".log"
    end

    local content = ""
    if fs.access(path) then
        content = fs.readfile(path) or ""
    else
        content = ""
    end

    local enabled = false
    pcall(function()
        if fs.access(flagfile) then
            enabled = (fs.readfile(flagfile) or ""):match("^%s*1%s*$") ~= nil
        end
    end)

    dbg("action_logview: rendering logview, enabled=" .. tostring(enabled) .. " file=" .. tostring(path))
    tpl.render("frpcmgr/logview", { log = content, enabled = enabled, name = name, logfile = path })
end

-- 新：清空 /tmp/frpcmgr-debug.log（POST）
function action_clear()
    local http = require "luci.http"
    local fs   = require "nixio.fs"
    local dsp  = require "luci.dispatcher"

    dbg("action_clear called")

    -- 支持清空指定配置的日志：通过 POST 字段 clear_name 指定（否则清空全局 debug 日志）
    local clear_name = tostring(http.formvalue("clear_name") or ""):match("^%s*(.-)%s*$")
    local path
    if clear_name ~= "" then
        path = "/tmp/frpcmgr-" .. clear_name .. ".log"
    else
        path = "/tmp/frpcmgr-debug.log"
    end

    -- 覆盖写入空内容，确保清空（不存在时也会创建空文件）
    pcall(function() fs.writefile(path, "") end)
    dbg("action_clear: cleared " .. tostring(path))

    -- 重定向回相应的日志页（若为单个配置，带上 name 参数）
    if clear_name ~= "" then
        http.redirect(dsp.build_url("admin/services/frpcmgr/log") .. "?name=" .. clear_name)
    else
        http.redirect(dsp.build_url("admin/services/frpcmgr/log"))
    end
end

-- 新：手动刷新状态（等待短暂时间以便后台进程稳定），然后重定向回主页面
function action_refresh()
    local http = require "luci.http"
    local dsp  = require "luci.dispatcher"
    dbg("action_refresh called: sleeping 1s to allow processes to settle")
    pcall(function() os.execute("sleep 1") end) -- 简单等待，便于进程启动完成
    http.redirect(dsp.build_url("admin/services/frpcmgr"))
end