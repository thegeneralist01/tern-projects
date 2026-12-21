--!strict
-- Window-only bridge: publishes live Tern agent state (working, waiting, just
-- finished) to every Projects panel in this window. Independent of the
-- Workspaces bridge, which only publishes after OVNFS is detected.
local open_chats = require("./open-chats")
local M = {}
local KIND = "tern-projects.panel"
local started = false
local since: {[number]: number} = {}
local last_state: {[number]: string} = {}
-- Finished results the user has not seen yet, by pane id.
local marks: {[number]: {pane: number, state: string, at: number, tab: number?}} = {}

local function panes(cx: any): {[string]: any}
	local out: {[string]: any} = {}
	for _, p in cx.session:panes() do out[tostring(p.pane)] = p end
	return out
end

local function snapshot(cx: any): {any}
	local rows: {any} = {}
	local seen: {[number]: boolean} = {}
	for _, chat in open_chats.list(cx) do
		local pane = chat.pane
		local state = chat.state or "idle"
		if state ~= "working" and state ~= "waiting_input" then
			local mark = marks[pane]
			if mark then state = mark.state end
		end
		local at = since[pane]
		if at == nil then
			at = os.time()
			since[pane] = at
		end
		if last_state[pane] ~= state then
			last_state[pane] = state
			if state == "working" or state == "waiting_input" then since[pane] = os.time(); at = since[pane] end
		end
		seen[pane] = true
		table.insert(rows, {
			pane = pane,
			cwd = chat.cwd or "",
			state = state,
			since = at,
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
		local rank = { working = 0, waiting_input = 1, failed = 2, done = 3, idle = 4, exited = 5 }
		local ra, rb = rank[a.state] or 9, rank[b.state] or 9
		if ra ~= rb then return ra < rb end
		if a.order and b.order and a.order ~= b.order then return a.order < b.order end
		if a.since ~= b.since then return a.since < b.since end
		return a.pane < b.pane
	end)
	return rows
end

local function panels(cx: any): {number}
	local out: {number} = {}
	for _, p in cx.session:panes() do
		if p.block == KIND then table.insert(out, p.pane) end
	end
	return out
end

local sent: {[number]: string} = {}

local function publish(cx: any)
	local targets = panels(cx)
	if #targets == 0 then return end
	local payload = tern.json.encode({agents = snapshot(cx)})
	for _, pane in targets do
		-- Send only changes; the panel ticks its own elapsed times.
		if sent[pane] ~= payload then
			sent[pane] = payload
			pcall(function() cx.session:event(pane, {ev = "action", id = "main", act = "live-agents", value = payload}) end)
		end
	end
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
		if ev.new == "working" or ev.new == "waiting_input" then
			marks[ev.pane] = nil
		end
		-- snapshot() records state transitions and resets since only when an agent
		-- actually enters working/waiting, so repeated progress events keep elapsed.
		publish(cx)
	end)
	tern.on("agent_finished", function(ev: any, cx: any)
		if not cx then return end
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
				local list = cx.session:panes()
				local alive: {[string]: boolean} = {}
				for _, p in list do alive[tostring(p.pane)] = true end
				for pane in since do if not alive[tostring(pane)] then since[pane] = nil; last_state[pane] = nil; marks[pane] = nil end end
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
			cx.session:event(link.pane, {ev = "action", id = "main", act = "live-agents", value = tern.json.encode({agents = snapshot(cx)})})
			return {handled = true}
		end
		local pane = tonumber(string.match(link.url, "^tern%-projects://focus%?pane=(%d+)$") or "")
		if pane then
			if not M.focus(cx, pane) then
				cx:toast("info", "Agent is in another session", "Switch to its session to focus it.")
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
