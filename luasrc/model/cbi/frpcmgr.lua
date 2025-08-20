local fs = require "nixio.fs"
local uci = require "luci.model.uci".cursor()

-- 简易 dbg，写入 /tmp/frpcmgr-debug.log（与 controller 保持一致格式）
local function dbg_model(msg)
    local ok, err
    local path = "/tmp/frpcmgr-debug.log"
    pcall(function() if not fs.access(path) then fs.writefile(path, "") end end)
    ok, err = pcall(function()
        local fh = io.open(path, "a")
        if fh then fh:write(os.date("%Y-%m-%d %H:%M:%S") .. " [model] " .. tostring(msg) .. "\n"); fh:close() end
    end)
    if not ok then
        pcall(function() os.execute("logger -t frpcmgr " .. "'" .. tostring("model dbg write failed: " .. tostring(err)):gsub("'","'\\''") .. "'") end)
    end
end

m = Map("frpcmgr", translate("FRP Client Manager"),
    translate("管理 /etc/config/frpcmgr/ 下的配置文件"))

-- 读取 frpcmgr.ini
local configs = {}
local ini_file = "/etc/config/frpcmgr/frpcmgr.ini"

dbg_model("model: start reading ini " .. ini_file)
if fs.access(ini_file) then
    local section, enable, boot
    for line in io.lines(ini_file) do
        local sec = line:match("^%s*%[(.-)%]%s*$")
        if sec then
            section = sec
            configs[section] = { name = section }
            dbg_model("model: found section [" .. tostring(section) .. "]")
        else
            local k,v = line:match("^%s*(%w+)%s*=%s*(.-)%s*$")
            if k == "enable" then
                configs[section].enable = (v == "1")
                dbg_model("model: section " .. tostring(section) .. " enable=" .. tostring(configs[section].enable))
            elseif k == "boot" then
                configs[section].boot = v
                dbg_model("model: section " .. tostring(section) .. " boot=" .. tostring(v))
            end
        end
    end
else
    dbg_model("model: ini file not found: " .. ini_file)
end

-- 加载每个 config-[name].ini 文件内容
for name, c in pairs(configs) do
    local path = "/etc/config/frpcmgr/config-" .. name .. ".ini"
    if fs.access(path) then
        c.content = fs.readfile(path)
        dbg_model("model: read config " .. path .. " (len=" .. tostring(#(c.content or "")) .. ")")
    else
        c.content = ""
        dbg_model("model: config missing " .. path)
    end
end

-- 表单
s = m:section(TypedSection, "_dummy", "")
s.anonymous = true
s.addremove = false

for name, c in pairs(configs) do
    local o

    -- 若 ini 中未提供 boot，则显示自动生成的命令
    local default_boot = c.boot or ("/usr/bin/frpc -c /etc/config/frpcmgr/config-" .. name .. ".ini")

    o = s:option(Value, "boot_"..name, translate("Boot Option for ") .. name)
    o.default = default_boot

    o = s:option(TextValue, "config_"..name, translate("Config for ") .. name)
    o.rows = 10
    o.wrap = "off"
    o.default = c.content or ""

    o = s:option(Flag, "enable_"..name, translate("Enable ") .. name)
    o.default = c.enable and o.enabled or o.disabled
end

return m
