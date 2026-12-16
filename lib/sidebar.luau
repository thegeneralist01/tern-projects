--!strict
-- Window-only: keeps the Projects panel pinned as the left sidebar of the
-- shown tab (omnipresent across tabs), remembers whether it is open and its
-- width, and moves it with focus. ⇧⌘B toggles it.
local M = {}
local KIND = "tern-projects.panel"
local OPEN_KEY = "sidebar:v1"
local SHARE_KEY = "sidebar-share:v1"
local DEFAULT_SHARE = 0.22
local MIN_SHARE, MAX_SHARE = 0.14, 0.55

local closing = false
local last_panel_tab: number? = nil
local prev_focus: number? = nil
local queued: TimerHandle? = nil
local started = false

local function read_open(): boolean
	local ok, value = pcall(tern.kv.get, OPEN_KEY)
	if ok and type(value) == "table" and type(value.open) == "boolean" then return value.open end
	return true
end
local function write_open(open: boolean)
	pcall(tern.kv.set, OPEN_KEY, { open = open })
end
local function read_share(): number
	local ok, value = pcall(tern.kv.get, SHARE_KEY)
	if ok and type(value) == "number" then return math.clamp(value, MIN_SHARE, MAX_SHARE) end
	return DEFAULT_SHARE
end
local function write_share(share: number)
	pcall(tern.kv.set, SHARE_KEY, math.clamp(share, MIN_SHARE, MAX_SHARE))
end

local function local_host(cx: any): boolean
	local ok, host = pcall(function() return cx.hosts:current() end)
	return not ok or host == nil or host.kind == "local"
end

local function first_leaf(tree: any, skip: number?): number?
	if not tree then return nil end
	if tree.pane then return if tree.pane == skip then nil else tree.pane end
	return first_leaf(tree[1], skip) or first_leaf(tree[2], skip)
end

local function has_pane(tree: any, pane: number): boolean
	if not tree then return false end
	if tree.pane then return tree.pane == pane end
	return has_pane(tree[1], pane) or has_pane(tree[2], pane)
end

-- The panel's share of the tab's width while it is the leftmost pane, however
-- deeply the splits nest it; nil when it is not on the left edge.
local function left_share(cx: any, tab: number, pane: number): number?
	local layout = cx.session:layout(tab)
	local node = layout and layout.root
	local share = 1
	while node and not node.pane do
		if node.split == "right" then
			if not has_pane(node[1], pane) then return nil end
			share = share * node.ratio
			node = node[1]
		elseif has_pane(node[1], pane) then
			node = node[1]
		else
			node = node[2]
		end
	end
	if node and node.pane == pane then return share end
	return nil
end

-- Tern resizes in cells, and a hidden tab's cells differ from the shown one's,
-- so steer by the ratio: step, see how far it moved, correct.
local function size_to(cx: any, tab: number, pane: number, want: number)
	local r = left_share(cx, tab, pane)
	local step = if r then math.floor((want - r) * 180 + 0.5) else 0
	for _ = 1, 8 do
		if not r or math.abs(r - want) < 0.005 or step == 0 then return end
		cx.layout:resize(pane, "right", step)
		local after = left_share(cx, tab, pane)
		if not after or after == r then return end
		step = math.floor((want - after) * step / (after - r) + 0.5)
		r = after
	end
end

local function find_panel(cx: any): number?
	for _, p in cx.session:panes() do
		if p.block == KIND then return p.pane end
	end
	return nil
end

-- A plugin reload replaces the block type; panes from the old load show an
-- error until they are reopened. Returns the live panel and whether it broke.
local function panel_state(cx: any): (number?, boolean)
	for _, p in cx.session:panes() do
		if p.block == KIND then
			local broken = type(p.error) == "string" and p.error ~= ""
			return p.pane, broken
		end
	end
	return nil, false
end

local checked_reload = false
local function drop_broken(cx: any)
	local pane, broken = panel_state(cx)
	-- Once after this window VM loads (e.g. a plugin reload), a pane kept from
	-- the previous load cannot render its block type; its content says so.
	if pane ~= nil and not checked_reload then
		checked_reload = true
		local ok, read = pcall(function() return cx.session:read(pane) end)
		if ok and type(read) == "table" and read.kind == "plugin" and type(read.text) == "string" and string.find(read.text, "no block type", 1, true) then
			broken = true
		end
	elseif pane == nil then
		checked_reload = true
	end
	if pane ~= nil and broken then
		-- Replace a pane whose block died with a plugin reload.
		closing = true
		pcall(function() cx.layout:close(pane) end)
		closing = false
		last_panel_tab = nil
	end
end

local function shown_tab(cx: any): number?
	local focused = cx.session:focused()
	if not focused then return nil end
	return cx.session:tab_of(focused)
end

local function send_cwd(cx: any, panel: number)
	local focused = cx.session:focused()
	if not focused or focused == panel then return end
	for _, p in cx.session:panes() do
		if p.pane == focused and type(p.cwd) == "string" and p.cwd ~= "" then
			pcall(function() cx.session:event(panel, { ev = "action", id = "main", act = "follow-cwd", value = p.cwd }) end)
			return
		end
	end
end

-- Move the panel to the left of `tab`'s first pane and size it to the saved share.
local function pin(cx: any, tab: number, pane: number)
	local layout = cx.session:layout(tab)
	if not layout or layout.zoomed then return end
	local from = cx.session:tab_of(pane)
	local target = first_leaf(layout.root, pane)
	if target == nil then return end -- the panel is alone in this tab
	if from == tab and first_leaf(layout.root) == pane then
		last_panel_tab = tab
		return
	end
	local share = read_share()
	if from then
		local current = left_share(cx, from, pane)
		if current and math.abs(current - share) > 0.01 then
			share = math.clamp(current, MIN_SHARE, MAX_SHARE)
			write_share(share)
		end
	end
	if from ~= tab then
		if from then
			cx.layout:move_to_tab(pane, tab, { focus = false })
		else
			cx.layout:unpark(pane, { focus = false })
		end
	end
	cx.layout:move(pane, target, "left", { focus = false })
	size_to(cx, tab, pane, share)
	last_panel_tab = tab
	send_cwd(cx, pane)
end

local function open_panel(cx: any, tab: number, mode: string, cwd: string): number?
	local layout = cx.session:layout(tab)
	if not layout or layout.zoomed then return nil end
	local target = first_leaf(layout.root)
	if target == nil then return nil end
	local share = read_share()
	local pane = cx:new_block(KIND, { mode, cwd }, "split", { target = target, dir = "left", ratio = share, focus = false })
	if pane == nil then
		pane = cx.layout:split(target, "left", { block = KIND, args = { mode, cwd } }, { focus = false })
	end
	if pane ~= nil then
		size_to(cx, tab, pane, share)
		last_panel_tab = tab
	end
	return pane
end

local function close_panel(cx: any, pane: number)
	closing = true
	local ok = pcall(function() cx.layout:close(pane) end)
	closing = false
	if not ok then closing = false end
	if prev_focus ~= nil then
		for _, p in cx.session:panes() do
			if p.pane == prev_focus then
				cx.layout:focus(prev_focus :: number)
				break
			end
		end
	end
end

-- Keep the panel in the shown tab while open; remove it while hidden.
local function follow(cx: any)
	if not cx or not local_host(cx) then return end
	drop_broken(cx)
	local tab = shown_tab(cx)
	if tab == nil then return end
	local panel = find_panel(cx)
	if not read_open() then
		if panel ~= nil then close_panel(cx, panel) end
		return
	end
	-- A panel that vanished with its tab still open was closed by the user.
	if panel == nil and last_panel_tab ~= nil then
		local tab_open = false
		for _, info in cx.session:tabs() do
			if info.id == last_panel_tab then tab_open = true end
		end
		if tab_open then
			write_open(false)
			last_panel_tab = nil
			return
		end
	end
	if panel == nil then
		local focused = cx.session:focused()
		local cwd = ""
		for _, p in cx.session:panes() do
			if p.pane == focused and type(p.cwd) == "string" then cwd = p.cwd end
		end
		open_panel(cx, tab, "projects", cwd)
		return
	end
	local from = cx.session:tab_of(panel)
	if from == nil then
		-- Parked or floating: bring it back into the tab.
		pin(cx, tab, panel)
		return
	end
	if from == tab then
		local share = left_share(cx, tab, panel)
		if share == nil then
			pin(cx, tab, panel)
		elseif math.abs(share - read_share()) > 0.02 then
			-- The user dragged the divider: remember the new width instead of fighting it.
			write_share(share)
		end
	else
		pin(cx, tab, panel)
	end
end

local function follow_soon(cx: any)
	if queued ~= nil then return end
	queued = tern.timer(0, function(fresh: any)
		queued = nil
		follow(fresh or cx)
	end)
end

-- Show the panel in the shown tab, optionally switching its mode, and focus it.
local function show(cx: any, mode: string?, cwd: string?): number?
	if not local_host(cx) then
		cx:toast("error", "Local host required", "Switch to the local host.")
		return nil
	end
	drop_broken(cx)
	write_open(true)
	local tab = shown_tab(cx)
	if tab == nil then return nil end
	local focused = cx.session:focused()
	local panel = find_panel(cx)
	if panel == nil then
		panel = open_panel(cx, tab, mode or "projects", cwd or "")
		if panel == nil then
			cx:toast("error", "Projects sidebar unavailable", "This tab cannot show a sidebar.")
			return nil
		end
	else
		pin(cx, tab, panel)
	end
	if panel == nil then return nil end
	if mode ~= nil then
		cx.session:event(panel, { ev = "action", id = "main", act = "open=" .. mode .. ":" .. (cwd or ""), value = mode .. ":" .. (cwd or "") })
	end
	if focused ~= nil and focused ~= panel then prev_focus = focused end
	cx.layout:focus(panel)
	if cwd ~= nil and cwd ~= "" then
		cx.session:event(panel, { ev = "action", id = "main", act = "follow-cwd", value = cwd })
	end
	return panel
end

-- Show the sidebar (creating it in the shown tab when absent), optionally switching
-- its mode, and focus it. Used by window commands such as New chat and Open chats.
function M.show(cx: any, mode: string?, cwd: string?): number?
	return show(cx, mode, cwd)
end

-- Hide the sidebar and give focus back to the pane it covered.
function M.hide(cx: any)
	write_open(false)
	drop_broken(cx)
	local panel = find_panel(cx)
	if panel ~= nil then close_panel(cx, panel) end
end

function M.toggle(cx: any, mode: string, cwd: string?)
	drop_broken(cx)
	local panel = find_panel(cx)
	if panel ~= nil then
		local focused = cx.session:focused()
		local tab = shown_tab(cx)
		local here = tab ~= nil and cx.session:tab_of(panel) == tab
		if here and (focused ~= panel or mode == "projects") then
			-- Visible: hide it (same key again, or ⇧⌘B while it is not focused).
			M.hide(cx)
			return
		end
	end
	if not read_open() or panel == nil then
		show(cx, mode, cwd)
		return
	end
	show(cx, mode, cwd)
end

function M.focus(cx: any): boolean
	local panel = find_panel(cx)
	if panel == nil then return false end
	cx.layout:focus(panel)
	return true
end

function M.start()
	if started then return end
	started = true
	for _, name in { "focus", "tab_created", "tab_closed", "pane_created", "pane_closed", "session_ended" } do
		tern.on(name, function(ev: any, cx: any)
			if not cx then return end
			if name == "pane_closed" and not closing and ev and ev.pane == find_panel(cx) then
				-- handled by follow: if the tab remains, follow records the user's close
			end
			follow_soon(cx)
		end)
	end
	tern.on("budget", function(ev: any, cx: any)
		if ev and ev.state == "resumed" and cx then follow_soon(cx) end
	end)
	-- A light safety tick keeps the sidebar in the shown tab even after a
	-- missed event or a plugin reload.
	local function tick()
		tern.timer(1200, function(cx: any)
			if cx and (read_open() or find_panel(cx) ~= nil) then follow(cx) end
			tick()
		end)
	end
	tick()
end

return M
