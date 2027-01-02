--!strict
-- Window-only bridge: publishes live Tern agent state (working, waiting, just
-- finished) to every Projects panel in this window. Independent of the
-- Workspaces bridge, which only publishes after OVNFS is detected.
local open_chats = require("./open-chats")
local fmt = require("./fmt")
local i18n = require("./i18n")
local M = {}
local KIND = "tern-projects.panel"
local SINCE_KEY = "live-since:v1"
-- Names this window in what it publishes: pane ids only mean something in the window that listed them.
-- Kept per window key in KV so a window-half reload or a reopened window (the panel block keeps running
-- in the host half) keeps the same name and takes its list back at once instead of waiting for the lease.
local WINDOW_KEY = "live-window:v1:"
local window_name: string? = nil
local function window_id(cx: any): string
	if window_name then return window_name end
	local key = ""
	local ok, value = pcall(function() return cx:window_key() end)
	if ok and type(value) == "string" then key = value end
	local stored_key = WINDOW_KEY .. key
	local read_ok, stored = pcall(tern.kv.get, stored_key)
	if read_ok and type(stored) == "string" and stored ~= "" then
		window_name = stored
		return stored
	end
	local created = string.format("%d-%d", os.time(), math.random(1, 1000000000))
	pcall(tern.kv.set, stored_key, created)
	window_name = created
	return created
end
-- Unchanged lists are sent again this often, so a panel knows its window is still there. Keep it well
-- under the panel's LIVE_LEASE.
local HEARTBEAT = 5
local started = false
local since: {[string]: {at: number, cwd: string}} = {}
local since_loaded = false
-- Finished results the user has not seen yet, by pane id.
local marks: {[number]: {pane: number, state: string, at: number, tab: number?}} = {}

local function panes(cx: any): {[string]: any}
	local out: {[string]: any} = {}
	for _, p in cx.session:panes() do out[tostring(p.pane)] = p end
	return out
end

local function pane_key(cx: any, pane: number): string
	local ok, window = pcall(function() return cx:window_key() end)
	return (if ok and type(window) == "string" then window else "") .. ":" .. tostring(pane)
end

local function load_since()
	if since_loaded then return end
	since_loaded = true
	local ok, value = pcall(tern.kv.get, SINCE_KEY)
	if not ok or type(value) ~= "table" then return end
	for key, record in value do
		if type(key) == "string" and type(record) == "table" and type(record.at) == "number" then
			since[key] = {at = record.at, cwd = if type(record.cwd) == "string" then record.cwd else ""}
		end
	end
end

local function save_since()
	local out: {[string]: any} = {}
	for key, record in since do out[key] = {at = record.at, cwd = record.cwd} end
	pcall(tern.kv.set, SINCE_KEY, out)
end

local function snapshot(cx: any): {any}
	load_since()
	local changed = false
	local rows: {any} = {}
	local seen: {[number]: boolean} = {}
	for _, chat in open_chats.list(cx) do
		local pane = chat.pane
		local state = chat.state or "idle"
		local mark = marks[pane]
		if state ~= "working" and state ~= "waiting_input" then
			if mark then state = mark.state end
		end
		local key = pane_key(cx, pane)
		local cwd = if type(chat.cwd) == "string" then chat.cwd else ""
		local record = since[key]
		if state == "working" or state == "waiting_input" then
			if record == nil or record.cwd ~= cwd then
				record = {at = os.time(), cwd = cwd}
				since[key] = record
				changed = true
			end
		elseif record ~= nil then
			since[key] = nil
			changed = true
		end
		-- Keep idle rows stable in the payload: a fresh os.time() here would change
		-- the published snapshot every second and re-render every panel.
		local at = if record ~= nil then record.at else 0
		seen[pane] = true
		table.insert(rows, {
			pane = pane,
			cwd = chat.cwd or "",
			state = state,
			since = at,
			unread = mark ~= nil,
			title = chat.title or "",
			tab = chat.tab,
			session = chat.session,
			tab_name = chat.tab_name,
			command = chat.command,
			model = chat.model,
			last = chat.last,
			focused = chat.focused == true,
			order = chat.order,
		})
	end
	-- Marks for panes Tern no longer lists as agents but that are still visible.
	local visible = panes(cx)
	for pane, mark in marks do
		if not seen[pane] and visible[tostring(pane)] then
			table.insert(rows, {
				pane = pane,
				cwd = "",
				state = mark.state,
				since = mark.at,
				title = visible[tostring(pane)].title or "",
				tab = visible[tostring(pane)].tab,
			})
		end
	end
	table.sort(rows, function(a, b)
		local rank = { working = 0, waiting_input = 1, failed = 2, done = 3, unread = 3, idle = 4, exited = 5 }
		local ra, rb = rank[a.state] or 9, rank[b.state] or 9
		if ra ~= rb then return ra < rb end
		if a.order and b.order and a.order ~= b.order then return a.order < b.order end
		if a.since ~= b.since then return a.since < b.since end
		return a.pane < b.pane
	end)
	if changed then save_since() end
	return rows
end

local function panels(cx: any): {number}
	local out: {number} = {}
	for _, p in cx.session:panes() do
		if p.block == KIND then table.insert(out, p.pane) end
	end
	return out
end

-- The attached machine each pane is on.
local function pane_hosts(cx: any): {[number]: any}
	local out: {[number]: any} = {}
	local ok, hosts = pcall(function() return cx.hosts:list() end)
	if not ok then return out end
	for _, host in hosts do
		for _, pane in host.panes do out[pane] = host end
	end
	return out
end

-- The list as one panel gets it. Each window packs its own host tag into a remote pane's id, so ids of
-- one pane differ between windows, but the offset between two panes of one machine does not.
local function encode(cx: any, agents: {any}, panel: number, hosts: {[number]: any}): string
	local host = hosts[panel]
	for _, row in agents do
		row.offset = if host ~= nil and hosts[row.pane] == host then row.pane - panel else nil
	end
	return tern.json.encode({agents = agents, window = window_id(cx), here = host ~= nil and host.kind == "local"})
end

local sent: {[number]: {payload: string, at: number}} = {}

local function publish(cx: any)
	local targets = panels(cx)
	if #targets == 0 then return end
	local agents, hosts, now = snapshot(cx), pane_hosts(cx), os.time()
	for _, pane in targets do
		local payload = encode(cx, agents, pane, hosts)
		-- Send only changes and the heartbeat; the panel ticks its own elapsed times.
		local last = sent[pane]
		if last == nil or last.payload ~= payload or now - last.at >= HEARTBEAT then
			sent[pane] = {payload = payload, at = now}
			pcall(function() cx.session:event(pane, {ev = "action", id = "main", act = "live-agents", value = payload}) end)
		end
	end
end

-- The pane a panel link names, as this window knows it. Another window attached to the panel's host may
-- have listed the row, so its pane id is meaningless here. On the panel's machine the offset from the
-- panel finds the pane; elsewhere, look for the chat's folder on the other machines, then its title.
local function linked_pane(cx: any, link: any, route: string): number?
	local query = string.match(link.url, "^tern%-projects://" .. route .. "%?(.*)$")
	if query == nil then return nil end
	local fields: {[string]: string} = {}
	for name, value in string.gmatch(query, "([a-z]+)=([^&]*)") do fields[name] = fmt.unpct(value) end
	if fields.window == nil or fields.window == window_id(cx) then return tonumber(fields.pane) end
	local offset = tonumber(fields.offset)
	if offset then return link.pane + offset end
	local hosts = pane_hosts(cx)
	local titled: {number} = {}
	for _, chat in open_chats.list(cx) do
		if chat.cwd == fields.cwd and chat.title == fields.title and hosts[chat.pane] ~= hosts[link.pane] then
			table.insert(titled, chat.pane)
		end
	end
	-- Match on the title too: one chat in the folder on another machine may be a different chat (closed
	-- since, or on a machine this window does not have attached), and focusing the wrong one is worse
	-- than missing the click.
	return if #titled == 1 then titled[1] else nil
end

-- Seeing a pane's tab acknowledges its finished mark.
local function acknowledge(cx: any, tab: number?)
	if tab == nil then return end
	for pane, mark in marks do
		if mark.tab == tab then marks[pane] = nil end
	end
end

function M.start()
	if started then return end
	started = true
	tern.on("agent_state", function(ev: any, cx: any)
		if not cx then return end
		load_since()
		local key = pane_key(cx, ev.pane)
		if ev.new == "working" or ev.new == "waiting_input" then
			marks[ev.pane] = nil
			local record = since[key]
			if record == nil or (ev.old ~= nil and ev.old ~= ev.new) then
				local cwd = ""
				for _, chat in open_chats.list(cx) do
					if chat.pane == ev.pane then cwd = if type(chat.cwd) == "string" then chat.cwd else ""; break end
				end
				since[key] = {at = os.time(), cwd = cwd}
				save_since()
			end
		elseif since[key] ~= nil then
			since[key] = nil
			save_since()
		end
		-- Elapsed starts only on an actual transition into working/waiting;
		-- repeated progress events and plugin reloads keep the running clock.
		publish(cx)
	end)
	tern.on("agent_finished", function(ev: any, cx: any)
		if not cx then return end
		load_since()
		local key = pane_key(cx, ev.pane)
		if since[key] ~= nil then since[key] = nil; save_since() end
		local state = if ev.result == "failed" then "failed" elseif ev.result == "done" or ev.result == "exited" then "done" else "idle"
		if state == "done" or state == "failed" then
			local p = panes(cx)[tostring(ev.pane)]
			marks[ev.pane] = {pane = ev.pane, state = state, at = os.time(), tab = if p then p.tab else nil}
		end
		publish(cx)
	end)
	tern.on("focus", function(ev: any, cx: any)
		if not cx then return end
		acknowledge(cx, ev.tab)
		publish(cx)
	end)
	for _, name in { "pane_created", "pane_closed", "tab_created", "tab_closed", "session_ended" } do
		tern.on(name, function(ev: any, cx: any)
			if not cx then return end
			if name == "pane_created" then
				-- A newly opened panel finishes init just after this event; publish again once it has.
				tern.timer(350, function(fresh: any)
					if fresh then publish(fresh) end
				end)
			end
			if name == "pane_closed" then
				-- Pane ids are not reused within a window session; drop stale state anyway.
				load_since()
				local list = cx.session:panes()
				local alive: {[string]: boolean} = {}
				for _, p in list do alive[pane_key(cx, p.pane)] = true end
				local changed = false
				for key in since do
					if not alive[key] then since[key] = nil; changed = true end
				end
				if changed then save_since() end
				for pane in marks do
					local live_pane = false
					for _, p in list do if p.pane == pane then live_pane = true; break end end
					if not live_pane then marks[pane] = nil end
				end
			end
			publish(cx)
		end)
	end
	-- Safety sync: keeps panels current after a reload or a missed event.
	local function sync_loop(cx: any)
		if cx then
			local alive: {[string]: boolean} = {}
			for _, p in cx.session:panes() do alive[tostring(p.pane)] = true end
			for pane in sent do if not alive[tostring(pane)] then sent[pane] = nil end end
			if next(sent) ~= nil or next(panels(cx)) ~= nil then publish(cx) end
		end
		tern.timer(1500, sync_loop)
	end
	tern.timer(1500, sync_loop)
	-- A panel that just opened asks for the current state; a click on a live
	-- agent asks to focus its pane.
	tern.route.link(function(link: any, cx: any)
		if not link.pane then return nil end
		local origin = panes(cx)[tostring(link.pane)]
		if not origin or origin.block ~= KIND then return nil end
		if string.match(link.url, "^tern%-projects://live%?") then
			cx.session:event(link.pane, {ev = "action", id = "main", act = "live-agents", value = encode(cx, snapshot(cx), link.pane, pane_hosts(cx))})
			return {handled = true}
		end
		if string.match(link.url, "^tern%-projects://unread%?") then
			local unread = linked_pane(cx, link, "unread")
			for _, chat in open_chats.list(cx) do
				if chat.pane == unread then
					marks[unread] = {pane = unread, state = if chat.state == "failed" then "failed" else "unread", at = os.time(), tab = chat.tab}
					publish(cx)
					break
				end
			end
			return {handled = true}
		end
		if string.match(link.url, "^tern%-projects://focus%?") then
			local pane = linked_pane(cx, link, "focus")
			if pane == nil or not M.focus(cx, pane) then
				cx:toast("info", i18n.t("live_agents.other_session_title", "Agent is in another session"), i18n.t("live_agents.other_session_body", "Switch to its session to focus it."))
			end
			return {handled = true}
		end
		return nil
	end)
end

-- Focus a pane that lives in this window's shown session.
function M.focus(cx: any, pane: number): boolean
	return open_chats.focus(cx, pane)
end

return M
