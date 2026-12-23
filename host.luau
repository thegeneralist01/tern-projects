--!strict
-- tern-projects host half: start updates independently, then register the panel.

pcall(tern.fs.mkdir, tern.plugin.data)
require("./lib/updates").start()
tern.block.define("panel", require("./blocks/panel"))

-- The window half runs on the local machine and cannot read a remote panel's
-- width file. Answer its sidebar-cols requests from this host's plugin data.
tern.on("message", function(ev, _cx)
	local data = ev.data
	if type(data) ~= "table" or data.op ~= "sidebar-cols" then return nil end
	local pane = data.pane
	if type(pane) ~= "number" then return { cols = 0 } end
	local cols: number? = nil
	if tern.plugin and tern.plugin.data and tern.fs and tern.fs.read then
		local ok, text = pcall(tern.fs.read, tern.plugin.data .. "/sidebar-cols-" .. tostring(pane), 32)
		if ok and type(text) == "string" then
			local n = tonumber(text)
			if n and n > 0 then cols = math.floor(n + 0.5) end
		end
	end
	if cols == nil then
		local ok, value = pcall(tern.kv.get, "sidebar-cols:v1:" .. tostring(pane))
		if ok and type(value) == "number" and value > 0 then cols = math.floor(value + 0.5) end
	end
	return { cols = cols or 0 }
end)

require("./lib/cli").ensure(function(_path, err)
	if err then tern.log.error(err) end
end)
