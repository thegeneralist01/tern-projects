--!strict
-- Window-only: open chat panes across this window's sessions/tabs, for cycling
-- and the Open chats switcher. Focus switches session and reveals the pane.
local fmt = require("./fmt")
local i18n = require("./i18n")
local M = {}

local HARNESSES = { "omp", "claude", "codex", "pi", "opencode", "cursor-agent", "agent", "agy" }

local function tab_map(cx: any): {[number]: any}
	local map: {[number]: any} = {}
	for _, t in cx.session:tabs() do map[t.id] = t end
	return map
end

local function pane_info(cx: any, pane: number, map: {[number]: any}): any?
	local p = map[pane]
	if p then return p end
	local ok, found = pcall(function() return cx.session:pane(pane) end)
	if ok then return found end
	return nil
end

local function session_of(cx: any, pane: number, tabs: {[number]: any}): (number?, any?)
	local tab_id = cx.session:tab_of(pane)
	if tab_id == nil then return nil, nil end
	local tab = tabs[tab_id]
	if tab == nil then return nil, nil end
	return tab.session, tab
end

local function terminal_command(p: any): string?
	local line = p.running and p.running.line
	if not line then return nil end
	-- A trailing space gives a command with no arguments the same token boundary.
	line = string.lower(line) .. " "
	-- Allow unquoted C:\Program Files\...\agy.exe, but stop at an earlier
	-- file extension or an argument starting with a flag or path separator.
	local command = string.match(line, '^%s*([a-z]:[/\\][^:"|<>%c]-%.exe)%s')
	if not command or string.find(command, "%.%w+%s") or string.find(command, "%s[./\\%-]") then
		command = string.match(line, '^%s*"([^"]+)"%s')
			or string.match(line, "^%s*'([^']+)'%s")
			or string.match(line, "^%s*([^%s\"']+)%s")
	end
	if not command then return nil end
	local base = string.match(command, "([^/\\]+)$")
	if not base then return nil end
	local name = string.gsub(base, "%.exe$", "")
	-- Custom OMP wrappers/profiles such as omp-astra run as ordinary terminals.
	if table.find(HARNESSES, name) or string.find(name, "^omp%-") then return name end
	return nil
end

-- Open chat panes in this window, in tab/pane order.
function M.list(cx: any): {any}
	local tabs = tab_map(cx)
	local panes: {[number]: any} = {}
	for _, p in cx.session:panes() do panes[p.pane] = p end
	local out: {any} = {}
	local seen: {[number]: boolean} = {}
	local function add(pane: number, state: string?, command: any, model: any, last: any)
		if seen[pane] then return end
		local p = pane_info(cx, pane, panes)
		if not p or p.parked then return end
		local session, tab = session_of(cx, pane, tabs)
		seen[pane] = true
		local title = if type(p.title) == "string" and p.title ~= "" then p.title else ""
		if title == "" then title = fmt.basename(p.cwd or "") end
		table.insert(out, {
			pane = pane,
			session = session,
			tab = if tab then tab.id else nil,
			tab_name = if tab then tab.name else nil,
			title = title,
			cwd = p.cwd or "",
			state = state or (if p.busy then "working" else "idle"),
			command = command,
			model = model,
			last = last,
			focused = p.focused == true,
			order = (if tab and type(tab.position) == "number" then tab.position else 0) * 1000000 + pane,
		})
	end
	for _, a in cx.agents:list() do
		add(a.pane, a.state, a.command, a.model, a.last_message)
	end
	for _, p in cx.session:panes() do
		if seen[p.pane] or p.parked then continue end
		local command = if p.block == nil then terminal_command(p) else nil
		if p.kind == "agent" or command then
			add(p.pane, nil, command, nil, nil)
		end
	end
	table.sort(out, function(a, b) return (a.order or 0) < (b.order or 0) end)
	return out
end

-- Focus a pane, switching session first when the chat lives in another session.
function M.focus(cx: any, pane: number): boolean
	local tabs = tab_map(cx)
	local session = session_of(cx, pane, tabs)
	if session ~= nil then
		local ok_current, current = pcall(function() return cx.sessions:current() end)
		if ok_current and current and current.id ~= session then
			local switched = pcall(function() cx.sessions:switch(session) end)
			if not switched then return false end
		end
	end
	local exists = false
	for _, item in cx.session:panes() do if item.pane == pane then exists = true; break end end
	if not exists then
		local ok, found = pcall(function() return cx.session:pane(pane) end)
		exists = ok and found ~= nil
	end
	if not exists then return false end
	return pcall(function() cx.layout:focus(pane) end)
end

-- Cycle to the next (dir > 0) or previous open chat in this window.
function M.cycle(cx: any, dir: number): boolean
	local list = M.list(cx)
	if #list == 0 then
		cx:toast("info", i18n.t("open_chats.empty_title", "No open chats"), i18n.t("open_chats.empty_body", "Start a chat to switch between open chats."))
		return false
	end
	local focused = cx.session:focused()
	local idx = nil
	for i, entry in list do
		if entry.pane == focused then idx = i end
	end
	local next_idx: number
	if idx == nil then
		next_idx = if dir >= 0 then 1 else #list
	else
		next_idx = (idx - 1 + dir) % #list + 1
	end
	local entry = list[next_idx]
	local ok = M.focus(cx, entry.pane)
	if not ok then cx:toast("error", i18n.t("open_chats.focus_failed", "Could not focus chat"), entry.title or tostring(entry.pane)) end
	return ok
end

return M
