--!strict
-- Window-only: keeps a Projects panel pinned as the left sidebar of every tab
-- (omnipresent across tabs), remembers whether it is open and its width, and
-- toggles it with ⇧⌘B.
--
-- Each tab owns its panel pane at the saved share, so switching tabs never
-- moves or resizes a pane and never reflows the tab's terminals. Panels share
-- their view state through `sidebar-state:v1`; the window syncs the shown
-- tab's panel whenever the shown tab changes.
local i18n = require("./i18n")
local M = {}
local KIND = "tern-projects.panel"
local OPEN_KEY = "sidebar:v1"
local SHARE_KEY = "sidebar-share:v1"
local WIDTH_KEY = "sidebar-width:v1"
local COLS_PREFIX = "sidebar-cols:v1:"
local DEFAULT_SHARE = 0.22
local DEFAULT_COLS = 64
local MIN_COLS, MAX_COLS = 28, 72
local MIN_SHARE, MAX_SHARE = 0.14, 0.48
local WIDTH_TOLERANCE = 0.006

local closing = false
local last_shown_tab: number? = nil
local prev_focus: number? = nil
local queued: TimerHandle? = nil
local started = false
local checked_reload = false
-- Tab id -> its panel pane when the sidebar was last reconciled.
local known: {[number]: number} = {}
local cols_by_panel: {[number]: number} = {}
local pending_cols: {[number]: number} = {}
local cols_tries: {[number]: number} = {}
local applied_by_panel: {[number]: number} = {}
local last_cols: number? = nil
local remote_cols: {[number]: number} = {}
local remote_pending: {[number]: boolean} = {}
local clamped_by_panel: {[number]: number} = {}
local pending_correction: {[number]: number} = {}
local follow_soon: (any) -> ()

-- Window-side state lives in its own file: the panel block (host VM) writes
-- tern.kv on every resize/save, and two VMs writing kv.json at the same
-- instant race with the later rename winning (which resurrected a stale
-- open=false or share and jammed the sidebar closed during rapid toggles).
local DATA_FILE = if tern.plugin and tern.plugin.data then tern.plugin.data .. "/sidebar-window.json" else nil
local state: any = nil

local function load_state(): any
	if state then return state end
	local s: any = {}
	if DATA_FILE and tern.fs and tern.fs.read then
		local ok, text = pcall(tern.fs.read, DATA_FILE, 65536)
		if ok and type(text) == "string" and text ~= "" then
			local decoded_ok, decoded = pcall(tern.json.decode, text)
			if decoded_ok and type(decoded) == "table" then s = decoded end
		end
	end
	-- Migrate the previous KV-backed keys once, when the file has no value.
	if type(s.open) ~= "boolean" then
		local ok, value = pcall(tern.kv.get, OPEN_KEY)
		if ok and type(value) == "table" and type(value.open) == "boolean" then s.open = value.open else s.open = true end
	end
	if type(s.width) ~= "number" then
		local ok, value = pcall(tern.kv.get, WIDTH_KEY)
		if ok and type(value) == "number" then s.width = math.clamp(math.floor(value + 0.5), MIN_COLS, MAX_COLS) end
	end
	if type(s.share) ~= "number" then
		local ok, value = pcall(tern.kv.get, SHARE_KEY)
		if ok and type(value) == "number" then s.share = math.clamp(value, MIN_SHARE, MAX_SHARE) end
	end
	state = s
	return s
end
local function save_state()
	if not state or not DATA_FILE or not tern.fs or not tern.fs.write then return end
	local ok, encoded = pcall(tern.json.encode, state)
	if ok then pcall(tern.fs.write, DATA_FILE, encoded) end
end
local function read_open(): boolean
	local s = load_state()
	if type(s.open) == "boolean" then return s.open end
	return true
end
local function write_open(open: boolean)
	load_state().open = open
	save_state()
end
local function read_saved_share(): number?
	local s = load_state()
	if type(s.share) == "number" then return math.clamp(s.share, MIN_SHARE, MAX_SHARE) end
	return nil
end
local function read_share(): number
	return read_saved_share() or DEFAULT_SHARE
end
local function write_share(share: number)
	load_state().share = math.clamp(share, MIN_SHARE, MAX_SHARE)
	save_state()
end
local function read_width(): number?
	local s = load_state()
	if type(s.width) == "number" then return math.clamp(math.floor(s.width + 0.5), MIN_COLS, MAX_COLS) end
	return nil
end
local function write_width(cols: number)
	load_state().width = math.clamp(math.floor(cols + 0.5), MIN_COLS, MAX_COLS)
	save_state()
end
local function read_total(): number?
	local s = load_state()
	if type(s.total) == "number" and s.total >= 20 then return s.total end
	return nil
end
local function write_total(total: number)
	if total >= 20 then
		load_state().total = total
		save_state()
	end
end
local function current_host(cx: any): any?
	local ok, host = pcall(function() return cx.hosts:current() end)
	if ok and type(host) == "table" then return host end
	return nil
end

-- A remote panel reports its width into that host's plugin data, which the
-- local window VM cannot read. Ask the plugin's host half there for it.
local function request_remote_cols(cx: any, host: any, pane: number)
	if remote_pending[pane] then return end
	local hosts = cx.hosts
	if type(hosts) ~= "table" or type(hosts.send) ~= "function" then return end
	local spec = if host.id ~= nil then host.id else host.name
	if spec == nil then return end
	remote_pending[pane] = true
	local ok = pcall(function()
		hosts:send(spec, { op = "sidebar-cols", pane = pane }, { timeout_ms = 2000 }):next(function(answer: any, err: any, fresh: any)
			remote_pending[pane] = nil
			if err or type(answer) ~= "table" then return end
			local cols = answer.cols
			if type(cols) ~= "number" or cols <= 0 then return end
			cols = math.floor(cols + 0.5)
			if remote_cols[pane] == cols then return end
			remote_cols[pane] = cols
			if fresh then follow_soon(fresh) end
		end)
	end)
	if not ok then remote_pending[pane] = nil end
end

local function panel_cols(cx: any, pane: number, host: any?): number?
	local h = host or current_host(cx)
	if h and h.kind ~= nil and h.kind ~= "local" then
		request_remote_cols(cx, h, pane)
		return remote_cols[pane]
	end
	if tern.plugin and tern.plugin.data and tern.fs and tern.fs.read then
		local ok, text = pcall(tern.fs.read, tern.plugin.data .. "/sidebar-cols-" .. tostring(pane), 32)
		if ok and type(text) == "string" then
			local cols = tonumber(text)
			if cols and cols > 0 then return math.floor(cols + 0.5) end
		end
	end
	local ok, value = pcall(tern.kv.get, COLS_PREFIX .. tostring(pane))
	if ok and type(value) == "number" and value > 0 then return math.floor(value + 0.5) end
	return nil
end
local function target_share(total: number): number
	local cols = read_width()
	if cols == nil then
		-- Migrate a width the user dragged before column widths were stored.
		local legacy = read_saved_share()
		if legacy then
			cols = math.clamp(math.floor(legacy * total + 0.5), MIN_COLS, MAX_COLS)
			write_width(cols)
		else
			cols = DEFAULT_COLS
		end
	end
	return math.clamp((cols :: number) / total, MIN_SHARE, MAX_SHARE)
end

-- The window's tab list spans attached machines; a panel lives on the current
-- host, so tabs of other hosts must never be counted as a panel the user closed.
local function current_host_sessions(cx: any): {[number]: boolean}?
	local host = current_host(cx)
	if host and type(host.sessions) == "table" and #host.sessions > 0 then
		local set: {[number]: boolean} = {}
		for _, id in host.sessions do set[id] = true end
		return set
	end
	return nil
end

local function local_tabs(cx: any): {any}
	local sessions = current_host_sessions(cx)
	local out = {}
	for _, info in cx.session:tabs() do
		if sessions == nil or sessions[info.session] then table.insert(out, info) end
	end
	return out
end

-- PaneInfo carries no columns; the block's resize callback is the only source.
-- A background tab's panel keeps its last reported width until it is shown.
local function pane_cols_of(cx: any, pane: number): number?
	return panel_cols(cx, pane)
end

-- The panel's share of the window in cells. The window does not expose the
-- tab's total columns, so derive it from the panel's own stable width and share.
local function panel_total(cols: number?, share: number?): number?
	if cols and share and share > 0.01 and share < 0.9 and cols > 0 then
		local total = cols / share
		if total >= 20 and total > cols + 1 then return total end
	end
	return nil
end

local function host_is_local(cx: any): boolean
	local host = current_host(cx)
	return host == nil or host.kind == nil or host.kind == "local"
end

local function host_label(cx: any): string
	local host = current_host(cx)
	if host then
		if type(host.name) == "string" and host.name ~= "" then return host.name end
		if type(host.address) == "string" and host.address ~= "" then return host.address end
	end
	return i18n.t("sidebar.this_host", "this host")
end

-- A panel block lives on the current host; remote hosts need tern-projects
-- installed there too (host half).
local function host_panel_supported(cx: any): boolean
	if host_is_local(cx) then return true end
	local ok, types = pcall(function() return cx.session:block_types() end)
	if not ok or type(types) ~= "table" then return true end
	for _, t in types do
		if type(t) == "table" and t.kind == KIND then return true end
	end
	return false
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

-- The panel's share of the tab's width while it is the leftmost pane, the
-- innermost right split holding it, and that split's own ratio. nil when the
-- panel is not on the left edge.
local function left_info(cx: any, tab: number, pane: number): (number?, number?, number?)
	local layout = cx.session:layout(tab)
	local node = layout and layout.root
	if not node then return nil, nil, nil end
	local share, split, own = 1, nil, nil
	while node and not node.pane do
		if node.split == "right" then
			if not has_pane(node[1], pane) then return nil, nil, nil end
			local r = if type(node.ratio) == "number" then node.ratio else 0.5
			share = share * r
			split = node.id
			own = r
			if node[1].pane == pane then return share, split, own end
			node = node[1]
		elseif has_pane(node[1], pane) then
			if node[1].pane == pane then return nil, nil, nil end
			node = node[1]
		else
			node = node[2]
		end
	end
	if node and node.pane == pane then return share, split, own end
	return nil, nil, nil
end

local function left_share(cx: any, tab: number, pane: number): number?
	local share = left_info(cx, tab, pane)
	return share
end

-- Sets the panel's share in one layout call instead of stepping cells.
local function set_share(cx: any, tab: number, pane: number, want: number): number?
	local share, split, own = left_info(cx, tab, pane)
	if share == nil or split == nil or own == nil then return share end
	if math.abs(share - want) < 0.002 then return share end
	local ratio = want * own / share
	if ratio <= 0 or ratio >= 1 then ratio = want end
	cx.layout:set_ratio(tab, split, ratio)
	return left_share(cx, tab, pane) or share
end

local function remember_width(cx: any, pane: number)
	local tab = cx.session:tab_of(pane)
	if tab == nil then return end
	local share = left_share(cx, tab, pane)
	local cols = pane_cols_of(cx, pane)
	local total = panel_total(cols, share)
	local applied = applied_by_panel[pane]
	if total then
		local saved = read_width()
		local dragged = applied ~= nil and math.abs(share - applied) > WIDTH_TOLERANCE
		if dragged or (saved == nil and math.abs(share - read_share()) > 0.02) then
			write_width(cols)
		end
		write_share(share)
	elseif share and share > 0.01 and share < 0.9 then
		write_share(share)
	end
end

-- Every panel pane in this window, by tab, and the window's pane list. Windows
-- attached to one host can each give a new tab a panel before seeing the
-- other's; the lowest id is the tab's panel, so they all keep the same one.
local function collect(cx: any): ({[number]: number}, {number}, {any})
	local by_tab: {[number]: number} = {}
	local all: {number} = {}
	local infos = cx.session:panes()
	local sessions = current_host_sessions(cx)
	local local_tab: {[number]: boolean} = {}
	if sessions ~= nil then
		for _, info in cx.session:tabs() do
			if sessions[info.session] then local_tab[info.id] = true end
		end
	end
	for _, p in infos do
		if p.block == KIND then
			table.insert(all, p.pane)
			if type(p.tab) == "number" and (sessions == nil or local_tab[p.tab]) then
				by_tab[p.tab] = math.min(by_tab[p.tab] or p.pane, p.pane)
			end
		end
	end
	return by_tab, all, infos
end

-- A plugin reload replaces the block type; panes from the old load show an
-- error until they are reopened. Close those so they are recreated.
local function drop_broken(cx: any)
	local _, all, infos = collect(cx)
	local broken: {number} = {}
	for _, p in infos do
		if p.block == KIND and type(p.error) == "string" and p.error ~= "" then table.insert(broken, p.pane) end
	end
	if not checked_reload then
		checked_reload = true
		if #all > 0 then
			for _, pane in all do
				local ok, read = pcall(function() return cx.session:read(pane) end)
				if ok and type(read) == "table" and read.kind == "plugin" and type(read.text) == "string" and string.find(read.text, "no block type", 1, true) then
					table.insert(broken, pane)
				end
			end
		end
	end
	if #broken > 0 then
		closing = true
		for _, pane in broken do
			pcall(function() cx.layout:close(pane) end)
			for tab, p in known do if p == pane then known[tab] = nil end end
			cols_by_panel[pane] = nil
			applied_by_panel[pane] = nil
			remote_cols[pane] = nil
			remote_pending[pane] = nil
		end
		closing = false
	end
end

local function shown_tab(cx: any): number?
	local focused = cx.session:focused()
	if not focused then return nil end
	return cx.session:tab_of(focused)
end

local function tab_exists(cx: any, tab: number): boolean
	for _, info in local_tabs(cx) do
		if info.id == tab then return true end
	end
	return false
end

local function tab_cwd(cx: any, tab: number, infos: {any}): string
	local focused = cx.session:focused()
	local fallback = ""
	for _, p in infos do
		if p.tab == tab and p.block ~= KIND and type(p.cwd) == "string" and p.cwd ~= "" then
			if p.pane == focused then return p.cwd end
			if fallback == "" then fallback = p.cwd end
		end
	end
	return fallback
end

local function send_cwd(cx: any, panel: number, infos: {any})
	local tab = cx.session:tab_of(panel)
	if tab == nil then return end
	local cwd = tab_cwd(cx, tab, infos)
	if cwd ~= "" then
		pcall(function() cx.session:event(panel, { ev = "action", id = "main", act = "follow-cwd", value = cwd }) end)
	end
end

local function sync_panel(cx: any, panel: number)
	pcall(function() cx.session:event(panel, { ev = "action", id = "main", act = "sidebar-sync" }) end)
end

-- A panel in `tab` at the saved share; creates one at the left edge when absent.
local function ensure_panel(cx: any, tab: number, mode: string?, cwd: string?, by_tab: {[number]: number}): number?
	local layout = cx.session:layout(tab)
	if not layout or layout.zoomed then return nil end
	local pane = by_tab[tab]
	-- `by_tab` is built from pane metadata and the current host's tabs; the pane
	-- recorded for this tab is still its panel for as long as the window lists
	-- it (not parked, still a panel, and not moved to another tab), so reuse it
	-- instead of splitting in a second one.
	if pane == nil and known[tab] ~= nil then
		for _, p in cx.session:panes() do
			if p.pane == known[tab] and not p.parked and (p.block == KIND or p.block == nil) and (p.tab == nil or p.tab == tab) then
				pane = p.pane; by_tab[tab] = pane; break
			end
		end
	end
	if pane ~= nil then
		if left_share(cx, tab, pane) == nil then
			local target = first_leaf(layout.root, pane)
			if target == nil then return pane end
			cx.layout:move(pane, target, "left", { focus = false })
		end
		return pane
	end
	local target = first_leaf(layout.root)
	if target == nil then return nil end
	local share = read_share()
	-- Hidden tabs' panels stay quiet until they are shown (their sync activates them).
	local args = { mode or "projects", cwd or "", if tab ~= shown_tab(cx) then "passive" else "" }
	local created = cx:new_block(KIND, args, "split", { target = target, dir = "left", ratio = share, focus = false })
	if created == nil then
		created = cx.layout:split(target, "left", { block = KIND, args = args }, { focus = false })
		if created ~= nil then set_share(cx, tab, created, share) end
	end
	if created ~= nil then
		by_tab[tab] = created
		known[tab] = created
	end
	return created
end

local function close_panels(cx: any, list: {number})
	closing = true
	for _, pane in list do
		pcall(function() cx.layout:close(pane) end)
		cols_by_panel[pane] = nil
		applied_by_panel[pane] = nil
		remote_cols[pane] = nil
		remote_pending[pane] = nil
	end
	closing = false
end

local function close_all(cx: any, all: {number}, restore_focus: boolean?)
	close_panels(cx, all)
	known = {}
	if restore_focus and prev_focus ~= nil then
		for _, p in cx.session:panes() do
			if p.pane == prev_focus then
				cx.layout:focus(prev_focus :: number)
				break
			end
		end
	end
end

local follow: (any) -> ()

-- Keep a panel in every tab while open; remove them all while hidden.
follow = function(cx: any)
	if not cx or not host_panel_supported(cx) then return end
	drop_broken(cx)
	local tab = shown_tab(cx)
	if tab == nil then return end
	local by_tab, all, infos = collect(cx)
	if not read_open() then
		if #all > 0 then
			if by_tab[tab] then remember_width(cx, by_tab[tab]) end
			close_all(cx, all, false)
		end
		last_shown_tab = nil
		return
	end
	-- A panel that vanished from a tab that is still open was closed by the user.
	-- Judge that by the pane id recorded for the tab, not by `by_tab`: that map
	-- is derived from pane metadata (block kind, tab, the current host's
	-- sessions), so a listed pane whose metadata is not settled yet or whose tab
	-- is filtered out for this host is absent from it without having been
	-- closed. Only a pane id missing from the window's own pane list is gone.
	if not closing then
		local present: {[number]: boolean} = {}
		local has_panel: {[number]: boolean} = {}
		for _, p in infos do
			if not p.parked then present[p.pane] = true end
			if p.block == KIND and type(p.tab) == "number" and not p.parked then has_panel[p.tab] = true end
		end
		for known_tab, known_pane in known do
			-- A recorded panel that left the pane list is a user close only when its tab
			-- still exists and lists no other panel: another client may have replaced it
			-- (a duplicate cleanup, or a new panel made by another window).
			if not present[known_pane] and not has_panel[known_tab] and tab_exists(cx, known_tab) then
				if last_cols then write_width(last_cols) end
				write_open(false)
				close_all(cx, all, false)
				last_shown_tab = nil
				return
			end
		end
	end
	local extra: {number} = {}
	for _, p in infos do
		if p.block == KIND and type(p.tab) == "number" and by_tab[p.tab] ~= nil and by_tab[p.tab] ~= p.pane then
			table.insert(extra, p.pane)
			-- Keep `known` on the surviving panel for hidden tabs: a duplicate this window
			-- closes is not a panel the user closed. The shown tab is updated below, after
			-- `replaced` compares it.
			if p.tab ~= tab and known[p.tab] == p.pane then known[p.tab] = by_tab[p.tab] end
		end
	end
	close_panels(cx, extra)
	for _, info in local_tabs(cx) do
		ensure_panel(cx, info.id, "projects", tab_cwd(cx, info.id, infos), by_tab)
	end
	-- Keep `known` on each hidden tab's current panel too, so a panel another client
	-- replaced is not read as a user close on a later tick.
	for _, info in local_tabs(cx) do
		if info.id ~= tab and by_tab[info.id] ~= nil then known[info.id] = by_tab[info.id] end
	end
	for known_tab in known do
		if not tab_exists(cx, known_tab) then known[known_tab] = nil end
	end
	local panel = by_tab[tab]
	if panel == nil then return end
	local replaced = known[tab] ~= nil and known[tab] ~= panel
	known[tab] = panel
	-- Keep the shown panel at the saved column width with one ratio write.
	local share = left_share(cx, tab, panel)
	if share ~= nil then
		local cols = pane_cols_of(cx, panel)
		local prev_cols = cols_by_panel[panel]
		if cols then cols_by_panel[panel] = cols; last_cols = cols end
		local ready = false
		local total: number? = nil
		if cols == nil then
			-- The panel may mount after the first event; retry briefly so it
			-- learns its real width instead of using the narrow fallback.
			local tries = cols_tries[panel] or 0
			if tries < 4 then
				cols_tries[panel] = tries + 1
				tern.timer(250, function(fresh: any)
					if fresh then follow(fresh) end
				end)
			end
		elseif prev_cols ~= cols and not (prev_cols == nil and read_total() ~= nil) then
			-- A freshly split or shown panel can report a stale or whole-tab
			-- width for a frame; wait for it to settle before deriving the total.
			cols_tries[panel] = nil
			pending_cols[panel] = cols
			tern.timer(150, function(fresh: any)
				if fresh then follow(fresh) end
			end)
		else
			cols_tries[panel] = nil
			ready = true
			if pending_cols[panel] == cols then
				pending_cols[panel] = nil
				total = panel_total(cols, share)
				if total then write_total(total) end
			else
				-- A background tab's panel keeps its last reported width until
				-- shown; use the window total learned from the shown panel so
				-- the first visit after a drag never corrects a stale width.
				total = read_total() or panel_total(cols, share)
			end
		end
		if ready then
			local applied = applied_by_panel[panel]
			local pending = pending_correction[panel]
			if pending ~= nil then
				pending_correction[panel] = nil
				if math.abs(share - pending) > WIDTH_TOLERANCE then
					-- The layout kept a clamped share: another window sharing this
					-- session (Tern Mobile) can enforce a larger minimum width. Adopt
					-- the clamped share instead of retrying the correction every tick.
					clamped_by_panel[panel] = share
					applied = share
					applied_by_panel[panel] = share
					write_share(share)
				else
					clamped_by_panel[panel] = nil
				end
			end
			if clamped_by_panel[panel] ~= nil and math.abs(share - (clamped_by_panel[panel] :: number)) > WIDTH_TOLERANCE then
				clamped_by_panel[panel] = nil
			end
			local dragged = applied ~= nil and math.abs(share - applied) > WIDTH_TOLERANCE and clamped_by_panel[panel] == nil
			if share > 0.01 and share < 0.9 and math.abs(share - read_share()) > 0.02 then
				write_share(share)
			end
			if dragged then
				local new_cols = cols
				if total then new_cols = math.floor(share * total + 0.5) end
				write_width(new_cols)
				applied_by_panel[panel] = share
				-- A width the user dragged applies to every tab's panel.
				for other_tab, other in by_tab do
					if other ~= panel then set_share(cx, other_tab, other, share) end
				end
			end
			if total then
				local target = target_share(total)
				local clamped = clamped_by_panel[panel]
				if clamped ~= nil and math.abs(share - target) <= WIDTH_TOLERANCE then
					clamped_by_panel[panel] = nil
					clamped = nil
				end
				if not dragged and math.abs(share - target) > WIDTH_TOLERANCE and clamped == nil then
					local result = set_share(cx, tab, panel, target) or target
					applied_by_panel[panel] = result
					pending_correction[panel] = target
					write_share(result)
					for other_tab, other in by_tab do
						if other ~= panel then set_share(cx, other_tab, other, target) end
					end
					tern.timer(150, function(fresh: any)
						if fresh then follow(fresh) end
					end)
				elseif not dragged and clamped == nil and (applied == nil or math.abs(share - applied) > WIDTH_TOLERANCE) then
					applied_by_panel[panel] = share
				end
			end
		end
	end
	-- The tab's panel catches up with the view state and folder the user left in the last tab.
	if last_shown_tab ~= tab or replaced then
		local previous = if last_shown_tab ~= nil then by_tab[last_shown_tab] else nil
		if previous ~= nil and previous ~= panel then
			pcall(function() cx.session:event(previous, { ev = "action", id = "main", act = "sidebar-inactive" }) end)
		end
		sync_panel(cx, panel)
		send_cwd(cx, panel, infos)
	end
	last_shown_tab = tab
end

follow_soon = function(cx: any)
	if queued ~= nil then return end
	queued = tern.timer(0, function(fresh: any)
		queued = nil
		follow(fresh or cx)
	end)
end

-- Show the sidebar (creating panels in every tab when absent), optionally
-- switching the shown panel's mode, and focus it. Used by window commands.
local function show(cx: any, mode: string?, cwd: string?): number?
	if not host_panel_supported(cx) then
		if host_is_local(cx) then
			cx:toast("error", i18n.t("sidebar.unavailable_title", "Projects sidebar unavailable"), i18n.t("sidebar.unavailable_body", "This tab cannot show a sidebar."))
		else
			local name = host_label(cx)
			cx:toast(
				"error",
				i18n.t("sidebar.remote_unavailable_title", "Projects isn't available on {host}", { host = name }),
				i18n.t("sidebar.remote_unavailable_body", "Run `tern plugin install github.com/thegeneralist01/tern-projects` in a pane on {host}, then try again.", { host = name })
			)
		end
		return nil
	end
	drop_broken(cx)
	write_open(true)
	local tab = shown_tab(cx)
	if tab == nil then return nil end
	local by_tab, all, infos = collect(cx)
	for _, info in local_tabs(cx) do
		ensure_panel(cx, info.id, mode or "projects", tab_cwd(cx, info.id, infos), by_tab)
	end
	local panel = by_tab[tab]
	if panel == nil then
		cx:toast("error", i18n.t("sidebar.unavailable_title", "Projects sidebar unavailable"), i18n.t("sidebar.unavailable_body", "This tab cannot show a sidebar."))
		return nil
	end
	local focused = cx.session:focused()
	if last_shown_tab ~= tab then
		local previous = if last_shown_tab ~= nil then by_tab[last_shown_tab] else nil
		if previous ~= nil and previous ~= panel then
			pcall(function() cx.session:event(previous, { ev = "action", id = "main", act = "sidebar-inactive" }) end)
		end
	end
	sync_panel(cx, panel)
	last_shown_tab = tab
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

function M.show(cx: any, mode: string?, cwd: string?): number?
	return show(cx, mode, cwd)
end

-- Hide the sidebar in every tab and give focus back to the pane it covered.
function M.hide(cx: any)
	write_open(false)
	drop_broken(cx)
	local by_tab, all = collect(cx)
	local tab = shown_tab(cx)
	if tab ~= nil and by_tab[tab] then remember_width(cx, by_tab[tab]) end
	close_all(cx, all, true)
	last_shown_tab = nil
end

function M.toggle(cx: any, mode: string, cwd: string?)
	drop_broken(cx)
	local by_tab = collect(cx)
	local tab = shown_tab(cx)
	local panel = if tab ~= nil then by_tab[tab] else nil
	if panel ~= nil then
		local focused = cx.session:focused()
		if (focused ~= panel or mode == "projects") then
			-- Visible: hide it (same key again, or ⇧⌘B while it is not focused).
			M.hide(cx)
			return
		end
	end
	show(cx, mode, cwd)
end

function M.focus(cx: any): boolean
	local by_tab = collect(cx)
	local tab = shown_tab(cx)
	local panel = if tab ~= nil then by_tab[tab] else nil
	if panel == nil then return false end
	cx.layout:focus(panel)
	return true
end

function M.start()
	if started then return end
	started = true
	for _, name in { "focus", "tab_created", "tab_closed", "pane_created", "pane_closed", "session_ended", "split_resized", "zoom_changed" } do
		tern.on(name, function(ev: any, cx: any)
			if not cx then return end
			if name == "split_resized" then
				for pane in pending_correction do pending_correction[pane] = nil end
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
			-- Always reconcile: a reload with open=false must still close panels
			-- left over from the previous plugin load.
			if cx then follow(cx) end
			tick()
		end)
	end
	tick()
end

return M
