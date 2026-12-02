--!strict
-- tern-projects window half: commands, toggle logic, and guarded launch routes.
-- iOS has no tern.process; skip setup on that platform.
if tern.runtime.os == "ios" then
	return
end

local fmt = require("./lib/fmt")
local resume = require("./lib/resume")
local updates = require("./lib/updates")
require("./lib/workspace-agents").start()
local unpct = fmt.unpct
local follow = require("./lib/follow-cwd")
follow.start()

local KIND = "tern-projects.panel"
local WIDTH = 44
-- The side of its neighbor the last panel closed by its shortcut occupied; a new panel opens there.
local SIDE_KEY = "panel-side:v1"

local LAUNCH_CLAIM_LIFETIME = 10 -- seconds; must match the panel's one-shot claim lifetime
-- Per-pane state for toggle tracking.
local last_mode: { [number]: string } = {}
local prev_focus: { [number]: number } = {}

-- Look a pane up through the window's pane list: cx.session:pane(id) can return nil for a live pane.
local function find_pane(cx: SessionContext, id: number?): PaneInfo?
	if id == nil then return nil end
	for _, p in cx.session:panes() do
		if p.pane == id then return p end
	end
	return nil
end

-- Which side of its split sibling `pane` sits on; nil when it is the tab's only tiled pane.
local function panel_side(cx: SessionContext, tab: number, pane: number): string?
	local layout = cx.session:layout(tab)
	local function find(node: any, split: string?, index: number): string?
		if node.pane == pane then
			if split == "right" then return if index == 1 then "left" else "right" end
			if split == "down" then return if index == 1 then "up" else "down" end
			return nil
		end
		for i = 1, 2 do
			if node[i] then
				local side = find(node[i], node.split, i)
				if side then return side end
			end
		end
		return nil
	end
	return if layout then find(layout.root, nil, 0) else nil
end

-- Toggle or open the projects panel in `mode` for the current tab.
local function toggle(cx: SessionContext, mode: string)
	local f = cx.session:focused()
	local fi = find_pane(cx, f)
	local tab = fi ~= nil and fi.tab or nil
	if tab == nil then
		return
	end

	-- Find an existing panel pane on this tab.
	local panel: number? = nil
	for _, p in cx.session:panes() do
		if p.block == KIND and p.tab == tab then
			panel = p.pane
			break
		end
	end

	if panel ~= nil then
		-- After a plugin reload the mode is unknown; the Projects shortcut on a focused panel still closes it,
		-- while Search and Settings still switch it.
		if f == panel and (last_mode[panel] or "projects") == mode then
			-- Same key again while panel is focused: close it, remembering where it was.
			local side = panel_side(cx, tab, panel)
			if side then pcall(tern.kv.set, SIDE_KEY, side) end
			cx.layout:close(panel)
			local pf = prev_focus[panel]
			if pf ~= nil then
				-- Try to refocus the previous pane.
				for _, p in cx.session:panes() do
					if p.pane == pf then
						cx.layout:focus(pf)
						break
					end
				end
			end
			return
		end
		-- Retarget the existing panel to the new mode/cwd.
		local new_cwd = (f ~= panel and fi ~= nil) and (fi.cwd or "") or ""
		cx.session:event(panel, {
			ev = "action",
			id = "main",
			act = "open=" .. mode .. ":" .. new_cwd,
			value = mode .. ":" .. new_cwd,
		})
		cx.layout:focus(panel)
		last_mode[panel] = mode
		if f ~= panel then
			prev_focus[panel] = f :: number
			follow.track(fi)
		end
		return
	end

	-- Create a new panel.
	pcall(tern.fs.remove, tern.plugin.data .. "/panel-cols")
	local new_cwd = fi ~= nil and (fi.cwd or "") or ""
	local ok_side, saved_side = pcall(tern.kv.get, SIDE_KEY)
	local side: string = if ok_side and (saved_side == "right" or saved_side == "up" or saved_side == "down") then saved_side else "left"
	local new_pane = cx.layout:split(f :: number, side :: any, { block = KIND, args = { mode, new_cwd } })
	if new_pane == nil then
		-- Tern 0.9.5 cannot resolve some live pane ids passed back to split; open beside the focused pane instead.
		new_pane = cx:new_block(KIND, { mode, new_cwd }, "split")
	end
	if new_pane == nil then
		cx:toast("error", "Projects block unavailable", "tern plugin list")
		return
	end
	last_mode[new_pane] = mode
	prev_focus[new_pane] = f :: number
	follow.track(fi)

	-- After the block reports its width, resize the split.
	tern.timer(400, function(cx2: SessionContext)
		local ok, data = pcall(tern.fs.read, tern.plugin.data .. "/panel-cols")
		if not ok then
			return
		end
		local c = tonumber(data)
		-- Only a side panel is narrowed, from the edge that faces its neighbor. Read where it actually
		-- landed: the fallback above cannot choose a side.
		local placed = panel_side(cx2, tab :: number, new_pane :: number)
		if c ~= nil and c > WIDTH + 2 and (placed == "left" or placed == "right") then
			cx2.layout:resize(new_pane :: number, if placed == "left" then "right" else "left", -(c - WIDTH))
		end
	end)
end

-- User overrides take precedence over plugin defaults. Migrate only exact old actions.
local function migrate_keybinds(cx: SessionContext)
	local replacements = {
		["plugin.tern-sessions.sessions"] = "plugin.tern-projects.projects",
		["plugin.tern-sessions.search"] = "plugin.tern-projects.search",
	}
	for chord, value in cx.settings:keybinds() do
		if type(value) == "string" then
			local replacement = replacements[value]
			if replacement ~= nil then cx.settings:bind(chord, replacement) end
		else
			local changed = false
			local actions: { string } = {}
			for _, action in value do
				local replacement = replacements[action]
				table.insert(actions, replacement or action)
				if replacement ~= nil then changed = true end
			end
			if changed then cx.settings:bind(chord, actions) end
		end
	end
end

-- The installer reloads the plugin and can close its panel. Deliver from the
-- window instead, acknowledging separately so updater preferences stay host-owned.
local function update_toast(cx: SessionContext, remaining: number)
	local ok, record = pcall(tern.kv.get, "plugin-updates:v1")
	if not ok or type(record) ~= "table" then return end
	if record.pending then
		if remaining > 0 then
			tern.timer(2000, function(next_cx: SessionContext)
				update_toast(next_cx, remaining - 1)
			end)
		end
		return
	end
	if record.failure then return end
	local version = record.completed_version
	if type(version) ~= "string" then return end
	local read, acknowledged = pcall(tern.kv.get, "plugin-update-toast:v1")
	if not read or acknowledged == version then return end
	-- Record delivery before showing to avoid replay on subsequent reloads.
	local saved, err = pcall(tern.kv.set, "plugin-update-toast:v1", version)
	if not saved then
		tern.log.error("Cannot acknowledge plugin update toast: " .. tostring(err))
		return
	end
	cx:toast("success", "Updated!", "Projects " .. version)
end

tern.on("window_start", function(cx: SessionContext)
	migrate_keybinds(cx)
end)

-- Module load also runs on plugin reload; window_start may already have fired.
-- Poll only while an installation is pending, for at most 130 seconds.
tern.timer(500, function(cx: SessionContext)
	update_toast(cx, 65)
end)

tern.command({
	id = "projects",
	title = "Projects",
	icon = "folder",
	keys = { if tern.runtime.os == "macos" then "cmd+alt+s" else "ctrl+alt+s" },
	run = function(cx)
		migrate_keybinds(cx)
		toggle(cx, "projects")
	end,
})

tern.command({
	id = "search",
	title = "Projects: Search",
	icon = "search",
	keys = { if tern.runtime.os == "macos" then "ctrl+alt+cmd+s" else "ctrl+alt+shift+s" },
	run = function(cx)
		migrate_keybinds(cx)
		toggle(cx, "search")
	end,
})

tern.command({
	id = "settings",
	title = "Projects: Settings",
	icon = "settings",
	run = function(cx) toggle(cx, "settings") end,
})

-- Clean up tracking state when a pane closes.
tern.on("pane_closed", function(ev: any, _cx: any)
	last_mode[ev.pane] = nil
	prev_focus[ev.pane] = nil
end)

local function publish_shortcuts(cx: SessionContext, pane: number)
	local ok, keymap = pcall(function() return cx.actions:keys() end)
	local bindings: {[string]: {string}} = {projects = {}, search = {}, settings = {}}
	if ok then
		for chord, actions in keymap do
			for _, id in actions do
				local name = string.match(id, "^plugin%.tern%-projects%.([a-z]+)$")
				if name and bindings[name] then table.insert(bindings[name], chord) end
			end
		end
		for _, chords in bindings do table.sort(chords) end
	end
	cx.session:event(pane, {
		ev = "action", id = "main", act = "shortcut-state",
		value = tern.json.encode(if ok then {bindings = bindings} else {error = tostring(keymap)}),
	})
end

-- Host-generated commands must execute only on the originating local window.
tern.route.link(function(link: any, cx: SessionContext)
	local route, q = string.match(link.url, "^tern%-projects://([a-z]+)%?(.*)$")
	if route ~= "launch" and route ~= "shortcuts" and route ~= "keyboard" and route ~= "keyconfig" then return nil end
	if link.pane == nil then return { handled = true } end
	local origin = find_pane(cx, link.pane)
	if route == "shortcuts" or route == "keyboard" or route == "keyconfig" then
		if origin == nil or origin.block ~= KIND or cx.session:focused() ~= link.pane then
			return { handled = true }
		end
		if route == "shortcuts" then
			publish_shortcuts(cx, link.pane)
		elseif route == "keyconfig" then
			cx:command("open_config")
		else
			cx:command("preferences")
			cx:toast("info", "Customize Projects shortcuts", "Choose Keyboard and search for Projects.")
		end
		return { handled = true }
	end
	local nonce = unpct(string.match(q, "^n=([^&]+)$") or "")
	if nonce == "" then return { handled = true } end
	local key = "launch:" .. nonce
	local found, pending = pcall(tern.kv.get, key)
	if not found or type(pending) ~= "table" then return { handled = true } end
	-- A claim never substitutes for the exact live Projects panel in this window.
	if origin == nil or origin.block ~= KIND or pending.pane ~= link.pane or cx.session:focused() ~= link.pane then
		cx:toast("error", "Chat not started", "Focus the Projects panel and try again.")
		return { handled = true }
	end
	if cx.hosts:current().kind ~= "local" then
		cx:toast("error", "Cannot launch a local chat on a remote host", "Switch to the local host first.")
		return { handled = true }
	end
	local created = pending.created
	local age = if type(created) == "number" then os.time() - created else LAUNCH_CLAIM_LIFETIME
	local cwd, cmd, placement = pending.cwd, pending.command, pending.placement
	if age < 0 or age >= LAUNCH_CLAIM_LIFETIME or type(pending.resuming) ~= "boolean"
		or (placement ~= "tab" and placement ~= "right" and placement ~= "down" and placement ~= "window") then
		return { handled = true }
	end
	if type(cwd) ~= "string" or type(cmd) ~= "string" or cwd == "" or cmd == "" or string.find(cwd, "[%z\r\n]") or string.find(cmd, "[%z\r\n]") then
		cx:toast("error", "Invalid chat launch", "The working directory or command is missing or invalid.")
		return { handled = true }
	end
	-- Consume before creating anything; a failed launch must not allow replay.
	local consumed = pcall(tern.kv.set, key, nil)
	if not consumed then
		cx:toast("error", "Chat not started", "Cannot consume the chat launch authorization. Try again.")
		return { handled = true }
	end
	if pending.resuming then cmd = resume.command(cmd, cx.settings:get("agents")) end
	if placement == "window" then
		-- Use the desktop window's environment, not the daemon's. Tern may keep
		-- this process alive until the new window closes, so do not set a timeout.
		local ok, err = pcall(function()
			tern.process.run({updates.tern_executable(), "-e", cmd}, {cwd = cwd}, function(result, win)
				if win and result.status ~= 0 then
					win:toast("error", "Could not open chat window", if result.stderr ~= "" then result.stderr else "Tern exited with status " .. tostring(result.status))
				end
			end)
		end)
		if not ok then cx:toast("error", "Could not open chat window", tostring(err)) end
		return { handled = true }
	end
	local ok, pane = pcall(function()
		if placement == "right" or placement == "down" then
			local target = origin.pane
			for _, sibling in cx.session:panes() do
				if sibling.tab == origin.tab and sibling.pane ~= origin.pane and sibling.block ~= KIND then
					target = sibling.pane
					break
				end
			end
			return cx.layout:split(target, placement, { cwd = cwd, command = cmd })
		end
		return cx.layout:new_tab({ cwd = cwd, command = cmd })
	end)
	if not ok or pane == nil then
		local destination = if placement == "tab" then "tab" else "split"
		cx:toast("error", "Could not open chat " .. destination, if ok then "Tern did not create a " .. destination .. "." else tostring(pane))
	end
	return { handled = true }
end)
