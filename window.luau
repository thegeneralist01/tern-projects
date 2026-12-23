--!strict
-- tern-projects window half: commands, toggle logic, and guarded launch routes.
-- iOS has no tern.process; skip setup on that platform.
if tern.runtime.os == "ios" then
	return
end

local fmt = require("./lib/fmt")
local i18n = require("./lib/i18n")
local resume = require("./lib/resume")
local updates = require("./lib/updates")
require("./lib/workspace-agents").start()
require("./lib/live-agents").start()
local unpct = fmt.unpct
local follow = require("./lib/follow-cwd")
follow.start()
local sidebar = require("./lib/sidebar")
sidebar.start()
local open_chats = require("./lib/open-chats")

local KIND = "tern-projects.panel"

local LAUNCH_CLAIM_LIFETIME = 10 -- seconds; must match the panel's one-shot claim lifetime

-- Look a pane up through the window's pane list: cx.session:pane(id) can return nil for a live pane.
local function find_pane(cx: SessionContext, id: number?): PaneInfo?
	if id == nil then return nil end
	for _, p in cx.session:panes() do
		if p.pane == id then return p end
	end
	return nil
end

-- The focused pane's folder, unless the Projects panel itself is focused.
local function focused_cwd(cx: SessionContext): string
	local f = cx.session:focused()
	if f == nil then return "" end
	local p = find_pane(cx, f)
	if p == nil or p.block == KIND then return "" end
	return if type(p.cwd) == "string" then p.cwd else ""
end

-- Show the sidebar if hidden and send a command event to its panel.
local function panel_event(cx: SessionContext, act: string, value: any?)
	local panel = sidebar.show(cx, "projects", focused_cwd(cx))
	if panel == nil then return end
	cx.session:event(panel, { ev = "action", id = "main", act = act, value = value })
end

-- Toggle the omnipresent sidebar, or switch its mode for the shown tab.
local function toggle(cx: SessionContext, mode: string)
	local f = cx.session:focused()
	local fi = find_pane(cx, f)
	local cwd = if fi ~= nil and fi.block ~= KIND then (fi.cwd or "") else ""
	if fi ~= nil then follow.track(fi) end
	sidebar.toggle(cx, mode, cwd)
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
	-- The sidebar toggle defaults to ⇧⌘B (Ctrl+Shift+B elsewhere). Tern's preset
	-- owns that chord (new browser picture-in-picture), so a plugin default
	-- cannot take it: write the user override once unless the user already
	-- bound the chord to something.
	local read_ok, marker = pcall(tern.kv.get, "sidebar-keybind:v1")
	if not (read_ok and marker) then
		local chord = if tern.runtime.os == "macos" then "shift+cmd+b" else "ctrl+shift+b"
		local ok, binds = pcall(function() return cx.settings:keybinds() end)
		if ok and type(binds) == "table" and binds[chord] == nil then
			pcall(function() cx.settings:bind(chord, "plugin.tern-projects.projects") end)
		end
		pcall(tern.kv.set, "sidebar-keybind:v1", true)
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
	cx:toast("success", i18n.t("window.updated_title", "Updated!"), i18n.t("window.updated_detail", "Projects {version}", { version = version }))
end

tern.on("window_start", function(cx: SessionContext)
	migrate_keybinds(cx)
end)

-- Module load also runs on plugin reload; window_start may already have fired.
-- Poll only while an installation is pending, for at most 130 seconds.
tern.timer(500, function(cx: SessionContext)
	update_toast(cx, 65)
end)

local function register_commands()
	tern.command({
		id = "projects",
		title = i18n.t("window.cmd.projects", "Projects"),
		icon = "folder",
		keys = { if tern.runtime.os == "macos" then "shift+cmd+b" else "ctrl+shift+b" },
		run = function(cx)
			migrate_keybinds(cx)
			toggle(cx, "projects")
		end,
	})

	tern.command({
		id = "search",
		title = i18n.t("window.cmd.search", "Projects: Search"),
		icon = "search",
		keys = { if tern.runtime.os == "macos" then "ctrl+alt+cmd+s" else "ctrl+alt+shift+s" },
		run = function(cx)
			migrate_keybinds(cx)
			toggle(cx, "search")
		end,
	})

	tern.command({
		id = "settings",
		title = i18n.t("window.cmd.settings", "Projects: Settings"),
		icon = "settings",
		run = function(cx) toggle(cx, "settings") end,
	})

	-- Global New chat: opens the place picker even when the sidebar is hidden.
	-- Tern's preset owns Cmd+N (New window) and ⌥⌘N (New note), so the default
	-- chords are ⇧⌘N for New chat and ⌥⌘M for the one-off harness picker on macOS.
	tern.command({
		id = "new-chat",
		title = i18n.t("window.cmd.new_chat", "Projects: New chat"),
		icon = "pen",
		keys = { if tern.runtime.os == "macos" then "shift+cmd+n" else "ctrl+alt+n" },
		run = function(cx)
			migrate_keybinds(cx)
			panel_event(cx, "new-chat-launcher", tern.json.encode({ choose = false, cwd = focused_cwd(cx) }))
		end,
	})
	tern.command({
		id = "new-chat-with",
		title = i18n.t("window.cmd.new_chat_with", "Projects: New chat with…"),
		icon = "sparkle",
		keys = { if tern.runtime.os == "macos" then "alt+cmd+m" else "ctrl+alt+m" },
		run = function(cx)
			migrate_keybinds(cx)
			panel_event(cx, "new-chat-launcher", tern.json.encode({ choose = true, cwd = focused_cwd(cx) }))
		end,
	})

	-- Open chats: quick switcher and cycling across this window's sessions and tabs.
	tern.command({
		id = "open-chats",
		title = i18n.t("window.cmd.open_chats", "Projects: Open chats…"),
		icon = "activity",
		keys = { if tern.runtime.os == "macos" then "alt+cmd+o" else "ctrl+alt+o" },
		run = function(cx)
			panel_event(cx, "open-chats", tern.json.encode({ chats = open_chats.list(cx) }))
		end,
	})
	tern.command({
		id = "next-open-chat",
		title = i18n.t("window.cmd.next_open_chat", "Projects: Next open chat"),
		icon = "activity",
		keys = { if tern.runtime.os == "macos" then "ctrl+alt+cmd+]" else "ctrl+alt+shift+]" },
		run = function(cx) open_chats.cycle(cx, 1) end,
	})
	tern.command({
		id = "prev-open-chat",
		title = i18n.t("window.cmd.prev_open_chat", "Projects: Previous open chat"),
		icon = "activity",
		keys = { if tern.runtime.os == "macos" then "ctrl+alt+cmd+[" else "ctrl+alt+shift+[" },
		run = function(cx) open_chats.cycle(cx, -1) end,
	})
end

register_commands()
if type(tern.on) == "function" then
	tern.on("locale", function()
		register_commands()
	end)
end


local function publish_shortcuts(cx: SessionContext, pane: number)
	local ok, keymap = pcall(function() return cx.actions:keys() end)
	local bindings: {[string]: {string}} = {
		projects = {}, search = {}, settings = {}, ["new-chat"] = {}, ["new-chat-with"] = {},
		["open-chats"] = {}, ["next-open-chat"] = {}, ["prev-open-chat"] = {},
	}
	if ok then
		for chord, actions in keymap do
			for _, id in actions do
				local name = string.match(id, "^plugin%.tern%-projects%.([a-z%-]+)$")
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
			cx:toast("info", i18n.t("window.toast.shortcuts_title", "Customize Projects shortcuts"), i18n.t("window.toast.shortcuts_body", "Choose Keyboard and search for {name}.", { name = i18n.t("manifest.name", "Projects") }))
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
		cx:toast("error", i18n.t("window.toast.chat_not_started", "Chat not started"), i18n.t("window.toast.focus_panel_retry", "Focus the Projects panel and try again."))
		return { handled = true }
	end
	if cx.hosts:current().kind ~= "local" then
		cx:toast("error", i18n.t("window.toast.remote_local_only", "Cannot launch a local chat on a remote host"), i18n.t("window.toast.switch_local_first", "Switch to the local host first."))
		return { handled = true }
	end
	local created = pending.created
	local age = if type(created) == "number" then os.time() - created else LAUNCH_CLAIM_LIFETIME
	local cwd, cmd, placement = pending.cwd, pending.command, pending.placement
	if age < 0 or age >= LAUNCH_CLAIM_LIFETIME or type(pending.resuming) ~= "boolean"
		or (placement ~= "tab" and placement ~= "right" and placement ~= "down" and placement ~= "window") then
		return { handled = true }
	end
	if type(cwd) ~= "string" or type(cmd) ~= "string" or cwd == "" or string.find(cwd, "[%z\r\n]") or string.find(cmd, "[%z\r\n]") then
		cx:toast("error", i18n.t("window.toast.invalid_launch", "Invalid chat launch"), i18n.t("window.toast.invalid_launch_body", "The working directory or command is missing or invalid."))
		return { handled = true }
	end
	-- Consume before creating anything; a failed launch must not allow replay.
	local consumed = pcall(tern.kv.set, key, nil)
	if not consumed then
		cx:toast("error", i18n.t("window.toast.chat_not_started", "Chat not started"), i18n.t("window.toast.cannot_consume_auth", "Cannot consume the chat launch authorization. Try again."))
		return { handled = true }
	end
	if pending.resuming then cmd = resume.command(cmd, cx.settings:get("agents")) end
	if placement == "window" then
		-- Use the desktop window's environment, not the daemon's. Tern may keep
		-- this process alive until the new window closes, so do not set a timeout.
		local argv = {updates.tern_executable()}
		if cmd ~= "" then
			table.insert(argv, "-e")
			table.insert(argv, cmd)
		end
		local ok, err = pcall(function()
			tern.process.run(argv, {cwd = cwd}, function(result, win)
				if win and result.status ~= 0 then
					win:toast("error", i18n.t("window.toast.open_window_failed", "Could not open chat window"), if result.stderr ~= "" then result.stderr else i18n.t("window.toast.tern_exit_status", "Tern exited with status {status}", { status = result.status }))
				end
			end)
		end)
		if not ok then cx:toast("error", i18n.t("window.toast.open_window_failed", "Could not open chat window"), tostring(err)) end
		return { handled = true }
	end
	local ok, pane = pcall(function()
		local opts: any = { cwd = cwd }
		if cmd ~= "" then opts.command = cmd end
		if placement == "right" or placement == "down" then
			local target = origin.pane
			for _, sibling in cx.session:panes() do
				if sibling.tab == origin.tab and sibling.pane ~= origin.pane and sibling.block ~= KIND then
					target = sibling.pane
					break
				end
			end
			return cx.layout:split(target, placement, opts)
		end
		return cx.layout:new_tab(opts)
	end)
	if not ok or pane == nil then
		local destination = if placement == "tab" then i18n.t("window.toast.dest_tab", "tab") else i18n.t("window.toast.dest_split", "split")
		cx:toast("error", i18n.t("window.toast.open_dest_failed", "Could not open chat {destination}", { destination = destination }), if ok then i18n.t("window.toast.tern_no_dest", "Tern did not create a {destination}.", { destination = destination }) else tostring(pane))
	end
	return { handled = true }
end)
