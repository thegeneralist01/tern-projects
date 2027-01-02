--!strict
-- Durable library metadata comes from the backend, never pane persistence.
local ui = tern.ui
local cli = require("../lib/cli")
local fmt = require("../lib/fmt")
local i18n = require("../lib/i18n")
local tf = require("../lib/textfield")
local input = require("../lib/input")
local editor = require("../lib/project-editor")
local picker = require("../lib/picker")
local c = require("../lib/ui")
local updates = require("../lib/updates")
local chat_launch = require("../lib/chat-launch")
local workspaces = require("../lib/workspaces")
local sv = require("../lib/sidebar-view")

local PAGE = 150 -- rendered list rows; Tern virtualizes (and unwires row actions) past 200
local SEARCH_PAGE = 50
local NAME_FIELD = "layer.editor.form.name"
local SEARCH_FIELD = "main.searchbox.query"
local NULL = (tern.json :: any).null
local LAUNCH_CLAIM_LIFETIME = 10 -- seconds; window.luau rejects claims outside the same bound
local SIDEBAR_COLS_KEY = "sidebar-cols:v1:"
local function report_cols(cx: any, cols: number)
	pcall(tern.kv.set, SIDEBAR_COLS_KEY .. tostring(cx.pane), cols)
	if tern.plugin and tern.plugin.data then
		pcall(tern.fs.write, tern.plugin.data .. "/sidebar-cols-" .. tostring(cx.pane), tostring(cols))
	end
end
local launch_nonce = 0
local cancel_flow: (any) -> ()

local function pane_alive(id: number): boolean
	for _, p in tern.pane.list() do if p.pane == id then return true end end
	return false
end
local function live(s: any): boolean
	if not s.alive then return false end
	if pane_alive(s.cx.pane) then return true end
	s.alive = false
	if s.update_unsubscribe then
		local unsubscribe = s.update_unsubscribe
		s.update_unsubscribe = nil
		unsubscribe()
	end
	cancel_flow(s)
	return false
end
local function toast(s: any, level: any, text: string, sub: string?) s.cx:toast(level, text, sub) end
local function project_key(s: any, p: any): string
	if s.view == "mine" then return "project:" .. tostring(p.id) end
	local host = if type(p.host) == "string" and p.host ~= "" then p.host .. ":" else ""
	return "discovered:" .. host .. tostring(p.root)
end
local function project_name(p: any): string return p.name or p.label or fmt.basename(p.root or "") end
local function navigable(row: any): boolean return row.kind ~= "header" and row.kind ~= "note" and row.kind ~= "card" end
local function scope_label(s: any): string
	local path = fmt.path(s.search_cwd or s.ctx_cwd)
	local scoped = if s.scope == "all" then i18n.t("panel.scope.all_chats", "All chats") else i18n.t("panel.scope.in_path", "In {path}", { path = path })
	return if s.project_id then (s.project_label or i18n.t("panel.scope.project_fallback", "Project")) .. (if s.scope ~= "all" then " · " .. scoped else "") else scoped
end
-- Shorten only at folder boundaries; native truncation handles a single long basename.
local function display_path(path: string, budget: number): string
	local shown = fmt.path(path)
	if #shown <= budget then return shown end
	local rest = string.gsub(shown, "^[/\\]+", "")
	while #rest + 2 > budget do
		local next = string.match(rest, "^[^/\\]+[/\\](.+)$")
		if not next then break end
		rest = next
	end
	return "…" .. fmt.sep() .. rest
end

-- Recents scope: a plugin-level memory of the choice (a reopened panel has no saved state)
-- and the key of the list a snapshot would show, so stale rows never appear under a new scope.
-- v1 and the saved `recent_filter` field held the old automatic All default, so they are not read.
local RECENTS_KEY = "recents-filter:v2"
local function recent_key(s: any): string
	return if s.recent_filter == "folder" then "folder:" .. s.ctx_cwd else "all"
end
local function stored_filter(): string?
	local ok, value = pcall(tern.kv.get, RECENTS_KEY)
	if ok and (value == "all" or value == "folder") then return value end
	return nil
end
local function remember_filter(filter: string) pcall(tern.kv.set, RECENTS_KEY, filter) end
local COLLAPSED_KEY = "collapsed-sections:v1"
local function stored_collapsed(): {[string]: boolean}
	local ok, value = pcall(tern.kv.get, COLLAPSED_KEY)
	local out: {[string]: boolean} = {}
	if ok and type(value) == "table" then
		for k, v in value do if type(k) == "string" and v == true then out[k] = true end end
	end
	return out
end
local function remember_collapsed(collapsed: {[string]: boolean})
	pcall(tern.kv.set, COLLAPSED_KEY, collapsed)
end
local function reveal_recents(s: any)
	local idx = table.find(s.order, "h:recent")
	if idx then s.page = math.floor((idx - 1) / PAGE) end
end

-- Rows -----------------------------------------------------------------------------------

local function rebuild(s: any)
	local old_index = table.find(s.order, s.sel)
	local rows, order = {}, {}
	local function add(k: string, kind: string, ref: any, parent: string?)
		rows[k] = {kind = kind, ref = ref, parent = parent}; table.insert(order, k)
	end
	local function card(k: string, ref: any)
		add(k, "card", ref)
		for _, b in ref.buttons or {} do add(b.row, "cardbtn", b, k) end
	end
	if s.mode == "projects" then
		local collapsed = s.collapsed or {}
		local open = s.live or {}
		add("h:live", "header", {label = i18n.t("panel.section.open_chats", "Open chats"), value = tostring(#open), collapsed = collapsed["h:live"] == true})
		if not collapsed["h:live"] then
			if #open == 0 then add("live:none", "note", {label = i18n.t("panel.section.no_open_chats", "No open chats in this window")})
			else for _, row in open do add("live:" .. tostring(row.pane), "live", row) end end
		end
		if #s.pinned > 0 then
			add("h:pinned", "header", {label = i18n.t("panel.section.pinned", "Pinned"), value = tostring(#s.pinned), collapsed = collapsed["h:pinned"] == true})
			if not collapsed["h:pinned"] then
				for _, chat in s.pinned do add("pin:" .. chat.uid, "session", chat) end
			end
		end
		add("h:projects", "header", {label = if s.view == "mine" then i18n.t("panel.section.projects", "Projects") else i18n.t("panel.section.folders", "Folders"), collapsed = collapsed["h:projects"] == true})
		if not collapsed["h:projects"] then
		if s.loaded and #s.projects == 0 then
			if s.view == "mine" then
				card("card:first", {icon = "folder-plus", title = i18n.t("panel.section.no_projects_title", "No projects yet"), body = i18n.t("panel.section.no_projects_body", "Group chats from one or more folders, like an app and its API, into a project."), buttons = {
					{row = "create", label = i18n.t("panel.section.create_project", "Create project"), act = "create", variant = "primary", icon = "plus"},
					{row = "discover", label = i18n.t("panel.section.browse_discovered", "Browse discovered folders"), act = "view=discovered", variant = "ghost"},
				}})
			else
				card("card:nofolders", {icon = "folder", title = i18n.t("panel.section.no_folders_title", "No folders yet"), body = i18n.t("panel.section.no_folders_body", "Chats appear here grouped by the folder they started in.")})
			end
		end
		for _, p in s.projects do
			local key = project_key(s, p)
			add(key, "project", p)
			if s.expanded[key] then
				local chats = p.sessions or {}
				if #chats == 0 then add(key .. ":start", "start", p, key) end
				local shown = math.min(#chats, if s.more[key] then 25 else 5)
				for i = 1, shown do local chat = chats[i]; add(key .. ":" .. chat.uid, "session", chat, key) end
				if #chats > shown then add(key .. ":more", "more", {count = math.min(#chats, 25) - shown}, key) end
				if s.more[key] and shown > 5 then add(key .. ":fewer", "fewer", p, key) end
				if (p.count or 0) > shown and (s.more[key] or #chats <= shown) then add(key .. ":older", "older", p, key) end
				-- Open pull requests for this project's repository (local projects only).
				local folders = p.folders or {}
				local repo = if s.view == "mine" then nil else s.prs[p.root or ""]
				if s.view == "mine" then
					for _, folder in p.folders or {} do
						if s.prs[folder] then repo = s.prs[folder]; break end
					end
				end
				local cur = nil
				if s.view == "mine" then cur = sv.repo_current_pr(s.prs, p.folders) elseif repo then cur = repo.current end
				if cur then
					local first_root = if s.view == "mine" then folders[1] else p.root
					add(key .. ":pr", "pr", {pr = cur, root = first_root}, key)
				end
				local open_prs = if repo and type(repo.open) == "table" then repo.open else {}
				local limit = if s.pr_show[key] then #open_prs else math.min(3, #open_prs)
				for i = 1, limit do
					local pr = open_prs[i]
					if pr and (not cur or pr.number ~= cur.number) then
						add(key .. ":pr:" .. tostring(pr.number), "pr", {pr = pr, root = p.root or folders[1]}, key)
					end
				end
				if #open_prs > limit then add(key .. ":prmore", "prmore", {count = #open_prs - limit}, key) end
			end
		end
		end
		add("h:recent", "header", {label = i18n.t("panel.section.recents", "Recents"), filter = s.recent_filter, collapsed = collapsed["h:recent"] == true})
		if not collapsed["h:recent"] then
			local key = recent_key(s)
			if s.recent_scope ~= key then
				add("recent:wait", "note", {label = if s.recent_error == key then i18n.t("panel.section.recent_error", "Couldn't load chats") else i18n.t("panel.section.loading_chats", "Loading chats…")})
			elseif s.loaded and #s.recent == 0 then
				add("recent:none", "note", {label = if s.recent_filter == "folder" then i18n.t("panel.section.no_chats_in_folder", "No chats in this folder yet") else i18n.t("panel.section.no_chats_yet", "No chats yet")})
			end
			for _, chat in s.recent do add("recent:" .. chat.uid, "session", chat) end
		end
	elseif s.mode == "search" then
		for _, chat in s.results do add("search:" .. chat.uid, "session", chat) end
		if s.loaded and #s.results == 0 then
			local q = s.query.text
			local buttons = {}
			if s.scope ~= "all" then table.insert(buttons, {row = "widen", label = if q ~= "" then i18n.t("panel.section.search_all_chats", "Search all chats") else i18n.t("panel.section.show_all_chats", "Show all chats"), act = "scope=all", variant = "primary", icon = "search"}) end
			if s.project_id then table.insert(buttons, {row = "unfilter", label = i18n.t("panel.section.clear_project_filter", "Clear project filter"), act = "filter-project=all", variant = "ghost"}) end
			local title = if q ~= "" then i18n.t("panel.section.no_matches_title", "No matches for “{query}”", { query = q }) else i18n.t("panel.section.no_chats_title", "No chats")
			local body = if s.scope ~= "all" or s.project_id then (if q ~= "" then i18n.t("panel.section.scoped_no_matches", "{scope} · No matches.", { scope = scope_label(s) }) else i18n.t("panel.section.scoped_no_chats", "{scope} · No chats yet.", { scope = scope_label(s) })) else (if q ~= "" then i18n.t("panel.section.try_different_words", "Try different words.") else i18n.t("panel.section.after_indexing", "Chats appear after indexing."))
			card("card:noresults", {icon = "search", title = title, body = body, buttons = buttons})
		end
	end
	s.rows, s.order = rows, order
	s.page = math.min(s.page, math.max(0, math.ceil(#order / PAGE) - 1))
	if s.sel and not rows[s.sel] then
		s.sel = nil
		local idx = math.max(1, math.min(old_index or 1, #order))
		for i = idx, #order do if navigable(rows[order[i]]) then s.sel = order[i]; break end end
		if not s.sel then for i = idx - 1, 1, -1 do if navigable(rows[order[i]]) then s.sel = order[i]; break end end end
		if s.sel then s.page = math.floor(((table.find(order, s.sel) or 1) - 1) / PAGE) end
	end
end

-- Requests -------------------------------------------------------------------------------

local reload: (any) -> ()
local action: (any, string, string?) -> ()
local end_launch_wait: (any) -> ()
local follow_preview: (any) -> ()
local fetch_prs: (any, boolean?) -> ()

-- Launch waiting: New chat reports a stage and a deadline instead of going quiet ------
local LAUNCH_TIMEOUT = {["launch-plan"] = 15000, harnesses = 65000}

local function clear_launch_claim(s: any)
	local claim = s.launch_claim
	s.launch_claim = nil
	if not claim then return end
	if claim.timer then pcall(function() claim.timer:cancel() end) end
	pcall(tern.kv.set, claim.key, nil)
end

end_launch_wait = function(s: any)
	for _, timer in s.launch_timers or {} do pcall(function() timer:cancel() end) end
	s.launch_timers = nil
	s.launch_wait_seq = (s.launch_wait_seq or 0) + 1
	s.launch_pending = false
	s.launch_slow = false
	s.launch_phase = nil
	-- The picker's subtitle is the only line a loading sheet shows.
	local p = s.launch_picker
	if p and p.subtitle_backup then p.subtitle = p.subtitle_backup; p.subtitle_backup = nil end
	s.launch_picker = nil
end

cancel_flow = function(s: any)
	s.flow = (s.flow or 0) + 1
	s.picker = nil; s.menu = nil; s.confirm = nil; s.pending_plan = nil
	end_launch_wait(s)
	clear_launch_claim(s)
end

-- A picker names its own stage; the panel banner names the launch itself.
local function wait_text(s: any, in_picker: boolean): string
	if s.launch_slow then return i18n.t("panel.launch.still_preparing", "Still preparing. You can cancel and retry.") end
	if not in_picker then return i18n.t("panel.launch.preparing_new_chat", "Preparing new chat…") end
	return if s.launch_phase == "harnesses" then i18n.t("panel.launch.checking_tools", "Checking installed tools…") else i18n.t("panel.launch.preparing", "Preparing launch…")
end

local function launch_timeout_text(): string
	return if cli.status() then i18n.t("panel.launch.backend_building", "The backend is still building. Retry when the build finishes.") else i18n.t("panel.launch.timed_out", "Preparing new chat timed out. Retry or choose another tool.")
end

local function begin_launch_wait(s: any, phase: string)
	end_launch_wait(s)
	local seq = s.launch_wait_seq
	s.launch_pending = true
	s.launch_slow = false
	s.launch_phase = phase
	-- A new attempt supersedes the banner of the last one.
	s.error = nil; s.error_reload = false
	if s.picker then
		s.launch_picker = s.picker
		s.picker.subtitle_backup = s.picker.subtitle
		s.picker.subtitle = wait_text(s, true)
	end
	local function current(): boolean return live(s) and s.launch_pending and s.launch_wait_seq == seq end
	s.launch_timers = {
		tern.timer(5000, function()
			if not current() then return end
			s.launch_slow = true
			if s.picker then s.picker.subtitle = wait_text(s, true) end
			s.cx:render()
		end),
		tern.timer(LAUNCH_TIMEOUT[phase], function()
			if not current() then return end
			local p = s.picker
			local text = launch_timeout_text()
			cancel_flow(s)
			-- Verified tools remain actionable after a plan timeout; survey seeds never do.
			if p then
				p.state = if p.data and p.data.verified then "ready" else "error"
				p.message = text
				for _, a in p.actions do if a.id == "retry-harnesses" then a.disabled = false end end
				s.picker = p; picker.settle(p)
			else s.error = text; s.error_reload = false end
			toast(s, "error", i18n.t("panel.launch.prepare_failed", "Couldn't prepare new chat"), text)
			s.cx:render()
		end),
	}
	s.cx:render()
end

local function request(s: any, payload: any, cb: (any) -> (), channel: string?, on_err: ((string) -> ())?)
	local key = channel or "request"
	s.tokens[key] = (s.tokens[key] or 0) + 1
	local token = s.tokens[key]
	local mode, flow = s.mode, s.flow or 0
	local function current(): boolean
		return live(s) and s.tokens[key] == token and s.mode == mode and (s.flow or 0) == flow
	end
	cli.request(payload, function(data, err)
		if not live(s) or s.tokens[key] ~= token then return end
		if key ~= "mutation" and (s.mode ~= mode or (s.flow or 0) ~= flow) then s.cx:render(); return end
		if err then
			if key == "mutation" then s.busy = false end
			if on_err then on_err(err) else s.error = err; s.error_reload = false end
		else cb(data) end
		s.cx:render()
	end, if key == "launch" or key == "harnesses" then current else nil)
end
local function mutate(s: any, payload: any, done: ((any) -> ())?, on_err: ((string) -> ())?)
	if s.busy then return end
	local conf, p = s.confirm, s.picker
	local verb = if payload.op == "delete" then i18n.t("panel.mutate.deleting", "Deleting…") elseif payload.op == "project-remove" then i18n.t("panel.mutate.removing", "Removing…") elseif payload.op == "project-rematch-chats" then i18n.t("panel.mutate.rematching", "Re-matching…") elseif payload.op == "source-ignore" then i18n.t("panel.mutate.ignoring", "Ignoring…") elseif payload.op == "source-unignore" then i18n.t("panel.mutate.unignoring", "Unignoring…") elseif payload.assignment then i18n.t("panel.mutate.moving", "Moving…") elseif payload.archived == false then i18n.t("panel.mutate.restoring", "Restoring…") else i18n.t("common.saving", "Saving…")
	s.busy = true; s.busy_label = verb
	if conf then conf.error = nil end
	if p then p.message = nil; p.busy_label = verb end
	request(s, payload, function(data)
		s.busy = false; s.busy_label = nil; s.error = nil
		if done then done(data) else toast(s, "success", i18n.t("panel.mutate.changes_saved", "Changes saved")) end
		reload(s)
	end, "mutation", function(err)
		s.busy_label = nil
		if conf and s.confirm == conf then conf.error = fmt.error(err)
		elseif p and s.picker == p then p.message = fmt.error(err)
		else s.error = err; s.error_reload = false end
		toast(s, "error", i18n.t("panel.mutate.change_failed", "Couldn't complete the change"), fmt.error(err))
		if on_err then on_err(err) end
	end)
end
reload = function(s: any)
	if s.mode == "workspaces" then workspaces.library_changed(s); return end
	s.gen += 1
	local gen = s.gen
	local function accept(data: any, err: string?)
		if not live(s) or s.gen ~= gen then return end
		local key = recent_key(s)
		s.loading = false
		if err then
			s.error = err; s.error_reload = true
			if s.mode == "projects" and s.recent_pending == key then
				s.recent, s.recent_scope = {}, nil
				s.recent_error = key; s.recent_pending = nil; rebuild(s)
			end
		else
			s.error = nil; s.loaded = true
			if s.mode == "search" then s.results = data.sessions or {}; s.total = data.total or 0
			else
				s.projects = data.projects or {}; s.pinned = data.pinned or {}; s.settings = data.settings or s.settings; s.ignored_sources = data.ignored_sources or s.ignored_sources
				-- Only this scope's answer may replace its rows; a stale or mismatched reply is dropped.
				if s.mode == "projects" and s.recent_pending == key then
					s.recent = data.recent or {}; s.recent_scope = key; s.recent_error = nil; s.recent_pending = nil
				end
			end
			rebuild(s)
			if s.mode == "projects" then fetch_prs(s, false) end
			if s.search_edge and s.mode == "search" then
				s.sel = s.order[if s.search_edge == "last" then #s.order else 1]
				s.search_edge = nil
			end
			-- A rebuild or page change can move the selection without input; the drawer follows it.
			follow_preview(s)
		end
		s.cx:render()
	end
	s.loading = true
	if s.mode == "search" then
		cli.request({op = "snapshot", view = "mine", per = 0, recent = 0}, function(data, err)
			if not live(s) or s.gen ~= gen or err or not data then return end
			s.settings = data.settings or s.settings
			s.ignored_sources = data.ignored_sources or s.ignored_sources
			s.project_list = data.projects or {}
			if s.project_id then
				local found = false
				for _, p in s.project_list do if tostring(p.id) == s.project_id then found = true; s.project_label = p.name end end
				if not found then s.project_id = nil; s.project_label = nil; s.search_cwd = nil; s.offset = 0; reload(s); return end
			end
			s.cx:render()
		end)
		local args = {"query", "--scope", s.scope, "--cwd", s.search_cwd or s.ctx_cwd, "--sort", s.sort, "--limit", tostring(SEARCH_PAGE), "--offset", tostring(s.offset), "--q", s.query.text}
		if s.project_id then table.insert(args, "--project-id"); table.insert(args, s.project_id) end
		cli.run(args, cli.TIMEOUT_QUERY, accept)
	else
		local key = recent_key(s)
		if s.recent_scope ~= key then
			-- Never show the previous scope's chats under the new scope while its snapshot runs; dropping the
			-- cached scope keeps the rows "loading" until this scope's own answer lands.
			s.recent, s.recent_error, s.recent_scope = {}, nil, nil
			rebuild(s)
		end
		s.recent_pending = if s.mode == "projects" then key else nil
		local payload: any = {op = "snapshot", view = s.view, per = 25, recent = 15}
		-- This folder reuses Search's Worktree scope in the backend.
		if s.recent_filter == "folder" then payload.recent_cwd = s.ctx_cwd end
		cli.request(payload, accept)
		if s.mode == "settings" then
			cli.request({op = "archived", limit = 1, offset = 0}, function(data, err)
				if not live(s) or err or not data then return end
				s.archived_total = data.total or 0
				s.cx:render()
			end)
		end
	end
end
-- Live agents, pull requests and remote hosts -------------------------------------------

local REMOTE_HOSTS_KEY = "remote-hosts:v1"

local function configured_remote_hosts(): {string}
	local ok, value = pcall(tern.kv.get, REMOTE_HOSTS_KEY)
	if not ok or type(value) ~= "table" then return {} end
	local out: {string} = {}
	for _, h in value do
		if type(h) == "string" and h ~= "" and not table.find(out, h) then table.insert(out, h) end
	end
	return out
end
local function save_remote_hosts(hosts: {string})
	pcall(tern.kv.set, REMOTE_HOSTS_KEY, hosts)
end

-- Remote project folders are stored as `ssh://<host><absolute remote path>`.
local function is_remote_folder(f: any): boolean
	return type(f) == "string" and string.sub(f, 1, 6) == "ssh://"
end
local function split_remote_folder(f: string): (string?, string?)
	if not is_remote_folder(f) then return nil, nil end
	local host, path = string.match(string.sub(f, 7), "^([^/]+)(/.*)$")
	return host, path
end
local function remote_folder_label(f: string): string
	local host, path = split_remote_folder(f)
	if not host then return f end
	return host .. " · " .. tostring(path)
end
-- Same rules as the backend: no whitespace, control characters, '/', or leading '-'.
local function valid_remote_host(h: any): boolean
	if type(h) ~= "string" or h == "" or string.sub(h, 1, 1) == "-" or h == "." or h == ".." then return false end
	if string.find(h, "[%s/%c]") then return false end
	return true
end
local function valid_remote_path(path: any): boolean
	if type(path) ~= "string" or string.sub(path, 1, 1) ~= "/" then return false end
	if string.find(path, "[%c]") then return false end
	return true
end
local function trim_text(text: any): string
	local out = string.gsub(tostring(text or ""), "^%s+", "")
	return string.gsub(out, "%s+$", "")
end
local function sync_typed_item(p: any, host: string, detail: string)
	for i = #p.items, 1, -1 do if p.items[i].typed then table.remove(p.items, i) end end
	host = trim_text(host)
	if host == "" or not valid_remote_host(host) then picker.settle(p); return end
	for _, it in p.items do if it.id == host then picker.settle(p); return end end
	table.insert(p.items, {id = host, label = host, detail = detail, icon = "server", typed = true})
	picker.settle(p)
end
local function sync_remote_path_item(p: any, text: string)
	for i = #p.items, 1, -1 do if p.items[i].typed then table.remove(p.items, i) end end
	local path = trim_text(text)
	if not valid_remote_path(path) then picker.settle(p); return end
	for _, it in p.items do if it.data and it.data.path == path then picker.settle(p); return end end
	table.insert(p.items, {id = "typed:" .. path, label = path, detail = i18n.t("panel.remote.folder_on_host", "Remote folder on {host}", { host = tostring(p.data and p.data.host or "") }), icon = "server", typed = true, data = {path = path}})
	picker.settle(p)
end

-- Tailscale peers from `tailscale status --json` as SSH destinations.
local function parse_tailscale_hosts(raw: string): {any}
	local ok, data = pcall(tern.json.decode, raw)
	if not ok or type(data) ~= "table" or type(data.Peer) ~= "table" then return {} end
	local out = {}
	for _, peer in pairs(data.Peer) do
		if type(peer) == "table" then
			local host = peer.DNSName
			if type(host) == "string" then host = string.gsub(host, "%.$", "") end
			if type(host) ~= "string" or host == "" then host = peer.HostName end
			if type(host) == "string" and host ~= "" and valid_remote_host(host) then
				local ip = type(peer.TailscaleIPs) == "table" and peer.TailscaleIPs[1] or nil
				local detail = "Tailscale"
				if peer.Online == true then detail ..= " · " .. i18n.t("panel.remote.tailscale_online", "online") elseif peer.Online == false then detail ..= " · " .. i18n.t("panel.remote.tailscale_offline", "offline") end
				if type(ip) == "string" and ip ~= "" then detail ..= " · " .. ip end
				table.insert(out, {id = host, label = if type(peer.HostName) == "string" and peer.HostName ~= "" then peer.HostName else host, detail = detail, icon = "server", data = {source = "tailscale", online = peer.Online, ip = ip}})
			end
		end
	end
	table.sort(out, function(a, b) return string.lower(a.label) < string.lower(b.label) end)
	return out
end
local function tailscale_hosts(cb: (any) -> ())
	local candidates = {"tailscale", "/Applications/Tailscale.app/Contents/MacOS/Tailscale", "/opt/homebrew/bin/tailscale", "/usr/local/bin/tailscale", "/usr/bin/tailscale"}
	for dir in string.gmatch(tern.getenv("PATH") or "", "[^:]+") do
		local p = string.gsub(dir, "/$", "") .. "/tailscale"
		if not table.find(candidates, p) then table.insert(candidates, p) end
	end
	local function try(i: number)
		if i > #candidates then cb(nil); return end
		local bin = candidates[i]
		if string.find(bin, "/", 1, true) then
			local ok, exists = pcall(tern.fs.exists, bin)
			if not ok or not exists then try(i + 1); return end
		end
		local ran = false
		local started, err = pcall(tern.process.run, {bin, "status", "--json"}, {timeout_ms = 5000, cwd = tern.plugin.data}, function(result)
			ran = true
			if result.status == 0 and type(result.stdout) == "string" and result.stdout ~= "" then cb(result.stdout)
			else try(i + 1) end
		end)
		if not started and not ran then try(i + 1) end
	end
	try(1)
end
local function has_active_live(s: any): boolean
	for _, row in s.live or {} do
		if sv.live_active(row) then return true end
	end
	return false
end
local function pr_roots(s: any): {string}
	local seen: {[string]: boolean}, out: {string} = {}, {}
	local function add(root: any)
		if type(root) == "string" and root ~= "" and not seen[root] then seen[root] = true; table.insert(out, root) end
	end
	local limit = if s.view == "mine" then 24 else 8
	for _, p in s.projects or {} do
		if #out >= limit then break end
		if s.view == "mine" then
			for _, folder in p.folders or {} do if not is_remote_folder(folder) then add(folder) end end
		elseif type(p.host) ~= "string" or p.host == "" then
			add(p.root)
		end
	end
	if #out < limit then add(s.ctx_cwd) end
	return out
end
fetch_prs = function(s: any, force: boolean?)
	local roots = pr_roots(s)
	if #roots == 0 then return end
	if s.prs_loading and not force then return end
	s.prs_token = (s.prs_token or 0) + 1
	local token = s.prs_token
	s.prs_loading = true
	cli.request({op = "prs", roots = roots, refresh = force == true}, function(data, err)
		if s.prs_token == token then s.prs_loading = false end
		if not live(s) or s.prs_token ~= token then return end
		if err or type(data) ~= "table" then
			s.prs_error = err or i18n.t("panel.prs.load_failed", "Could not load pull requests")
			s.cx:render()
			return
		end
		local map = {}
		for _, repo in data.repos or {} do
			if type(repo.root) == "string" then map[repo.root] = repo end
		end
		s.prs = map; s.prs_gh = data.gh; s.prs_message = data.message; s.prs_at = os.time(); s.prs_error = nil
		if s.mode == "projects" then rebuild(s) end
		s.cx:render()
	end)
end
local function fetch_remote_status(s: any)
	cli.request({op = "remote-status"}, function(data, err)
		if not live(s) then return end
		if err or type(data) ~= "table" then
			s.remote_status = {hosts = {}, error = err or i18n.t("panel.remote.status_unavailable", "Remote hosts unavailable")}
		else
			s.remote_status = data
		end
		s.cx:render()
	end)
end
-- Sync the configured hosts (or just `only`), reindex mirrors when anything changed.
local function sync_remotes(s: any, only: string?)
	if s.remote_syncing then return end
	local hosts = if only then {only} else configured_remote_hosts()
	if #hosts == 0 then return end
	s.remote_syncing = true
	local pending, any_ok = #hosts, false
	local errors: {string} = {}
	local function finish()
		s.remote_syncing = false
		if not live(s) then return end
		local function done()
			if not live(s) then return end
			reload(s)
			fetch_remote_status(s)
		end
		if any_ok then
			cli.run({"index"}, cli.TIMEOUT_INDEX, function(_, err)
				if not live(s) then return end
				s.remote_error = if err then fmt.error(err) else nil
				done()
			end)
		else
			s.remote_error = if #errors > 0 then table.concat(errors, "; ") else nil
			done()
		end
	end
	for _, host in hosts do
		cli.request({op = "remote-sync", host = host}, function(_, err)
			if err then
				if #errors < 3 then table.insert(errors, fmt.error(err)) end
			else
				any_ok = true
			end
			pending -= 1
			if pending == 0 then finish() end
		end, function() return live(s) end)
	end
end
-- Glob match for Include patterns: * matches any run, ? one character.
local function glob_match(name: string, pattern: string): boolean
	local esc = string.gsub(pattern, "([%^%$%(%)%%%.%[%]%+%-])", "%%%1")
	esc = string.gsub(esc, "%*", ".*")
	esc = string.gsub(esc, "%?", ".")
	return string.match(name, "^" .. esc .. "$") ~= nil
end
local function ssh_config_hosts(): {string}
	local out: {string} = {}
	local seen: {[string]: boolean} = {}
	local home = tern.getenv("HOME") or ""
	if home == "" then return out end
	local function visit(path: string, depth: number)
		if depth > 4 or seen[path] then return end
		seen[path] = true
		local ok, text = pcall(tern.fs.read, path)
		if not ok or type(text) ~= "string" then return end
		local dir = string.match(path, "^(.*)[/\\][^/\\]*$") or home
		for line in string.gmatch(text, "[^\r\n]+") do
			local inc = string.match(line, "^%s*[Ii]nclude%s+(.+)$")
			if inc then
				for pattern in string.gmatch(inc, "%S+") do
					local p = string.gsub(pattern, "^~", home)
					if p:sub(1, 1) ~= "/" then p = dir .. "/" .. p end
					local d, pat = string.match(p, "^(.*)[/\\]([^/\\]*)$")
					if d and pat and string.find(pat, "[%*%?]") then
						local listed, names = pcall(tern.fs.list, d)
						if listed and type(names) == "table" then
							for _, name in names do
								if glob_match(name, pat) then visit(d .. "/" .. name, depth + 1) end
							end
						end
					else
						visit(p, depth + 1)
					end
				end
			end
			local host = string.match(line, "^%s*[Hh]ost%s+(.+)$")
			if host then
				for token in string.gmatch(host, "%S+") do
					if not string.find(token, "[%*%?!]") and token:sub(1, 1) ~= "#" and not table.find(out, token) then
						table.insert(out, token)
					end
				end
			end
		end
	end
	visit(home .. "/.ssh/config", 0)
	return out
end
local open_remote_picker: (any, (() -> ())?) -> ()
local open_remote_folder_host_picker: (any, boolean?, string?) -> ()
local open_remote_folder_path_picker: (any, string, boolean?, string?) -> ()
local open_new_chat_picker: (any, boolean, string?) -> ()
local function refresh(s: any, automatic: boolean?)
	-- The window answers with the followed shell's folder (see lib/follow-cwd).
	s.refreshed_at = os.time()
	s.cx:open("tern-projects://follow?")
	if not automatic then workspaces.detect(s) end
	reload(s)
	if s.mode == "workspaces" then return end
	if not automatic then
		fetch_prs(s, true)
		sync_remotes(s)
		if s.mode == "settings" then fetch_remote_status(s) end
	end
	if s.indexing or not live(s) then return end
	s.indexing = true
	cli.run({"index"}, cli.TIMEOUT_INDEX, function(_, err)
		if not live(s) then return end
		s.indexing = false
		if err then s.error = err; s.error_reload = false; s.cx:render() else s.indexed_at = os.time(); reload(s) end
	end)
end
-- Open dialogs, menus and the Recents page stay; only lists scoped to the folder reload.
local function follow_cwd(s: any, cwd: any): boolean
	if type(cwd) ~= "string" or cwd == "" or cwd == s.ctx_cwd then return false end
	s.ctx_cwd = cwd
	if s.mode == "projects" and s.recent_filter == "folder" then
		-- The old folder's chats leave the list: drop their selection (which would move the page to a
		-- neighbor) and their row menu (whose actions would find no row).
		if s.sel and string.sub(s.sel, 1, 7) == "recent:" then s.sel = nil end
		if s.menu and s.menu.target and string.sub(s.menu.target, 1, 7) == "recent:" then s.menu = nil end
		reload(s)
	elseif s.mode == "search" and s.scope ~= "all" and not s.search_cwd then s.offset = 0; s.page = 0; reload(s) end
	return true
end
local PLACEMENT_KEYS = {
	["new-chat-placement"] = "new-chat-placement:v1",
	["resume-placement"] = "resume-placement:v1",
}
type ChatPlacement = chat_launch.Placement | "window"
local function placement_label(placement: ChatPlacement): string
	local defaults: {[ChatPlacement]: string} = {
		tab = "New tab", right = "Split right", down = "Split down", window = "New window",
	}
	return i18n.t("panel.placement." .. placement, defaults[placement])
end
local function placement_items(): {any}
	return {
		{id = "tab", label = placement_label("tab")},
		{id = "right", label = placement_label("right")},
		{id = "down", label = placement_label("down")},
		{id = "window", label = placement_label("window"), detail = i18n.t("panel.picker.placement_local_detail", "On the local desktop")},
	}
end
local function chat_placement(kind: string): ChatPlacement
	local ok, value = pcall(tern.kv.get, PLACEMENT_KEYS[kind])
	if ok then
		if value == "right" or value == "down" or value == "window" then return value end
		-- The previous Resume setting stored right splits as "split".
		if kind == "resume-placement" and value == "split" then return "right" end
	end
	return "tab"
end
local function open_chat(s: any, cwd: string, command: string, resuming: boolean)
	if not live(s) then return end
	if cwd == "" or string.find(cwd, "[%z\r\n]") or string.find(command, "[%z\r\n]") then
		toast(s, "error", i18n.t("window.toast.invalid_launch", "Invalid chat launch"), i18n.t("panel.launch.invalid_body", "The working directory or command is missing or invalid."))
		return
	end
	clear_launch_claim(s)
	local placement = chat_placement(if resuming then "resume-placement" else "new-chat-placement")
	local function open_in_window()
		if not live(s) then return end
		-- A CLI attempt may have timed out; authorize the window with a fresh lifetime.
		clear_launch_claim(s)
		launch_nonce += 1
		local created = os.time()
		local nonce = tostring(created) .. "-" .. tostring(tern.now()) .. "-" .. tostring(s.cx.pane) .. "-" .. tostring(launch_nonce)
		local key = "launch:" .. nonce
		local ok, err = pcall(tern.kv.set, key, {
			pane = s.cx.pane, cwd = cwd, command = command, placement = placement, resuming = resuming, created = created,
		})
		if not ok then s.error = i18n.t("panel.launch.auth_failed", "Cannot authorize chat launch: {err}", { err = tostring(err) }); s.cx:render(); return end
		local claim: any = {key = key}
		s.launch_claim = claim
		claim.timer = tern.timer(LAUNCH_CLAIM_LIFETIME * 1000, function()
			if s.launch_claim == claim then clear_launch_claim(s) end
		end)
		local opened, failure = pcall(function() s.cx:open("tern-projects://launch?n=" .. fmt.pct(nonce)) end)
		if not opened then clear_launch_claim(s); s.error = i18n.t("panel.launch.open_link_failed", "Cannot open chat launch: {err}", { err = tostring(failure) }); s.cx:render() end
	end
	if placement == "window" then open_in_window()
	else chat_launch.open(s.cx.pane, cwd, command, placement, resuming, function() return live(s) end, open_in_window) end
end
-- A custom OMP wrapper (for example `omp-astra`) selected as the default also
-- resumes OMP chats, so wrapper overlays and profiles are not silently dropped.
local function resume_command(s: any, chat: any): string?
	local command = chat.resume and chat.resume.command
	if type(command) ~= "string" or command == "" then return command end
	if chat.agent == "omp" and string.sub(command, 1, 4) == "omp " then
		local default = s.settings.default_harness
		local id = if type(default) == "string" then string.match(default, "^custom:(.+)$") else nil
		local list = if type(s.settings.custom_commands) == "table" then s.settings.custom_commands else {}
		local custom_command
		for _, c in list do if id and c.id == id then custom_command = c.command; break end end
		if type(custom_command) == "string" and custom_command ~= "" then
			local token = string.match(custom_command, "^%S+") or ""
			local base = string.match(token, "([^/\\]+)$") or token
			if string.find(base, "^omp") then
				return custom_command .. string.sub(command, 4)
			end
		end
	end
	return command
end
local function acknowledge_chat(s: any, chat: any)
	if chat.unread then
		mutate(s, {op = "chat-update", uid = chat.uid, unread = false}, function() chat.unread = false end)
	end
end
local function resume(s: any, chat: any)
	local r = chat.resume
	if not r then return end
	if r.kind == "remote" then
		-- Resume on the remote machine through the local shell: the ssh wrapper
		-- cds on the remote host and runs its own resume command.
		if type(r.ssh) == "string" and r.ssh ~= "" then
			local home = tern.getenv("HOME") or ""
			open_chat(s, home, r.ssh, false)
			acknowledge_chat(s, chat)
		else
			toast(s, "error", i18n.t("panel.resume.remote_failed", "Couldn't resume remote chat"), i18n.t("panel.resume.remote_missing", "The host or resume command is missing."))
		end
	elseif r.kind == "spawn" then
		(tern :: any).process.run(r.argv or {}, {timeout_ms = 10000}, function(result: any)
			if not live(s) then return end
			if result.status ~= 0 then toast(s, "error", i18n.t("panel.resume.failed", "Couldn't resume chat"), if result.stderr ~= "" then result.stderr else result.stdout)
			else acknowledge_chat(s, chat) end
		end)
	elseif r.command and r.command ~= "" then
		open_chat(s, chat.cwd or "", resume_command(s, chat) or r.command, true)
		acknowledge_chat(s, chat)
	end
end
-- Seconds an Open chats list stays with the window that published it after its last message.
local LIVE_LEASE = 15
-- Every window attached to this host publishes its own Open chats list here, and this pane has one view
-- for all of them: keep to one window's list. A window on this machine wins over remote ones; the
-- others take over once it stops publishing.
local function accept_live(s: any, data: any): boolean
	local now, owner, here = os.time(), s.live_owner, data.here == true
	if owner and owner.window ~= data.window and now - owner.at < LIVE_LEASE and (owner.here or not here) then return false end
	s.live_owner = {window = data.window, here = here, at = now}
	s.live = data.agents or {}
	for _, row in s.live do row.window = data.window end
	return true
end
-- Ask the clicking window to focus or mark a live row. Its pane id belongs to the window that listed it;
-- the offset from this panel, or folder and title on another machine, let any other window find the chat.
local function open_live(s: any, route: string, row: any)
	local url = "tern-projects://" .. route .. "?pane=" .. tostring(row.pane)
	if row.window then
		url ..= "&window=" .. fmt.pct(row.window) .. "&cwd=" .. fmt.pct(row.cwd or "") .. "&title=" .. fmt.pct(row.title or "")
		if row.offset then url ..= "&offset=" .. tostring(row.offset) end
	end
	s.cx:open(url)
end
-- A live agent row already showing this chat (same folder and title).
local function live_row_for(s: any, chat: any): any?
	if type(chat.host) == "string" and chat.host ~= "" then return nil end
	local function norm(t: any): string
		if type(t) ~= "string" then return "" end
		return (string.gsub(string.lower(t), "%s+", " "):gsub("^ ", ""):gsub(" $", ""))
	end
	local title = norm(chat.title)
	if title == "" then return nil end
	for _, row in s.live or {} do
		if row.cwd == chat.cwd and norm(row.title) == title then return row end
	end
	return nil
end
-- Single click / Enter on a chat: focus its live pane, or resume it.
local function open_chat_row(s: any, chat: any)
	if not chat then return end
	local now = os.time()
	local last = s.last_resume
	if last and last.uid == chat.uid and now - last.at < 1 then return end
	s.last_resume = {uid = chat.uid, at = now}
	local row = live_row_for(s, chat)
	if row ~= nil then
		open_live(s, "focus", row)
		acknowledge_chat(s, chat)
		return
	end
	resume(s, chat)
end
local function copy(s: any, text: string, what: string)
	if text == "" then return end
	s.cx:copy(text)
	toast(s, "success", i18n.t("panel.resume.copied", "Copied {what}", { what = what }))
end

-- Chat preview -------------------------------------------------------------------------------
-- A read-only drawer over the lower part of the panel; while open it follows the selection.
local PREVIEW_DELAY = 150 -- ms; arrowing through the list fetches only the chat it settles on
local function previewable(chat: any): boolean
	return chat ~= nil and (chat.agent == "omp" or chat.agent == "claude")
end
local function preview_title(title: any): string
	return if type(title) == "string" and title ~= "" then title else i18n.t("panel.preview.title", "Chat preview")
end
-- One transcript request per panel: while it runs, only the newest wanted chat is remembered and
-- fetched when the answer lands. The drawer keeps the chat it shows until a new transcript arrives.
local function fetch_preview(s: any)
	local p = s.preview
	if s.preview_busy or not p.pending then return end
	local chat = p.pending
	p.pending = nil
	-- The panel owns the slot: an answer for a drawer closed meanwhile still frees it.
	s.preview_busy = true
	p.seq += 1
	local seq = p.seq
	cli.request({op = "transcript", uid = chat.uid}, function(data, err)
		if not live(s) then return end
		s.preview_busy = false
		-- A cleared drawer or a newer wanted chat drops this answer; seq also drops reopened ones.
		if s.preview == p and p.seq == seq and p.want == chat.uid then
			local ok = err == nil and type(data) == "table" and type(data.turns) == "table"
			p.agent = chat.agent
			local resolved_title = if ok and type(data.title) == "string" and data.title ~= "" then data.title else chat.title
			p.has_custom_title = type(resolved_title) == "string" and resolved_title ~= ""
			p.no_selection = false
			p.title = preview_title(resolved_title)
			p.data = if ok then data else nil
			p.error = if ok then nil else (err or i18n.t("panel.preview.no_transcript", "The backend returned no transcript."))
			p.hint = nil
			if ok then acknowledge_chat(s, chat) end
			s.cx:render()
		end
		if s.preview and s.preview.pending then fetch_preview(s) end
	end)
end
local function load_preview(s: any, chat: any, delay: number?)
	local p = s.preview
	p.pending = chat
	p.want = chat.uid
	p.no_selection = false
	p.hint = nil
	if delay then
		tern.timer(delay, function()
			if not live(s) or s.preview ~= p or p.pending ~= chat then return end
			fetch_preview(s)
		end)
	else
		fetch_preview(s)
	end
end
local function close_preview(s: any)
	s.preview = nil
end
-- The drawer no longer shows a chat: drop what it shows and anything still on its way.
local function clear_preview(s: any)
	local p = s.preview
	if not p or (p.want == nil and p.pending == nil and p.data == nil and p.error == nil) then return end
	p.seq += 1
	p.want = nil
	p.pending = nil
	p.data = nil
	p.error = nil
	p.agent = nil
	p.has_custom_title = false
	p.no_selection = true
	p.title = preview_title(nil)
	p.hint = i18n.t("panel.preview.no_chat_selected", "No chat selected.")
end
-- Space, the dock button and the menu open the drawer on `chat`, or close it when it already shows that chat.
local function toggle_preview(s: any, chat: any)
	if s.preview and s.preview.want == chat.uid then close_preview(s); return end
	if not previewable(chat) then toast(s, "info", i18n.t("panel.preview.only_supported", "Preview is available for OMP and Claude Code chats")); return end
	if not s.preview then
		-- Opening shrinks the list; bring the selected row back into view above the drawer.
		s.preview = {seq = 0, title = preview_title(chat.title), has_custom_title = type(chat.title) == "string" and chat.title ~= "", no_selection = false, agent = chat.agent, reveal = true}
		local p = s.preview
		tern.timer(50, function()
			if not live(s) or s.preview ~= p then return end
			p.reveal = nil
			s.cx:render()
		end)
	end
	load_preview(s, chat)
end
follow_preview = function(s: any)
	if not s.preview then return end
	local row = s.rows[s.sel or ""]
	-- A project row or no selection at all leaves nothing to follow: stale text must not stay.
	if not row or row.kind ~= "session" then clear_preview(s); return end
	-- Other harnesses still replace the shown chat, with the backend's "not available" notice.
	if row.ref.uid == s.preview.want then return end
	load_preview(s, row.ref, PREVIEW_DELAY)
end

-- Project editor -------------------------------------------------------------------------

local function focus_editor_field(s: any)
	local d = s.editor
	if not d then return end
	if d.browser then return end
	s.cx:frame({{"focus", if d.focus == "name" then NAME_FIELD else NULL}})
end
local function open_editor(s: any, p: any?)
	cancel_flow(s)
	s.editor = editor.new(p)
	s.editor.origin_mode = s.mode
	local draft = s.editor
	if not p and s.ctx_cwd ~= "" then
		request(s, {op = "folders", path = s.ctx_cwd, cwd = s.ctx_cwd, offset = 0, limit = 1}, function(data)
			if s.editor == draft and #draft.folders == 0 then editor.add_folder(draft, data.path) end
		end, "prefill", function() end)
	end
	s.cx:render(); focus_editor_field(s)
end
-- Lists `path` (typed text when nil). `opts.filter` keeps a partial name filter; otherwise the
-- field is rewritten to the listed folder followed by "/".
local function browse(s: any, path: string?, opts: any?)
	local d = s.editor
	if not d or not d.browser then return end
	local b = d.browser
	local o = opts or {}
	b.gen += 1
	local gen, text = b.gen, path or b.picker.query.text
	if text == "" then text = if s.ctx_cwd ~= "" then s.ctx_cwd else "~" end
	b.busy = true
	editor.sync_browser(d)
	cli.request({op = "folders", path = text, cwd = s.ctx_cwd, offset = 0, limit = 100}, function(data, err)
		if not live(s) or s.editor ~= d or d.browser ~= b or b.gen ~= gen then return end
		b.busy = false
		if err then
			b.error = fmt.error(err)
			b.entries = {}; b.total = 0; b.parent = nil; b.listing = nil
		else
			b.error = nil; b.loaded = true
			b.listing = data.path
			b.parent = if type(data.parent) == "string" then data.parent else nil
			b.entries = data.entries or {}; b.total = data.total or 0
			b.picker.selected = nil
			if o.filter then b.filter = o.filter else
				b.filter = ""
				local shown = fmt.path(data.path)
				tf.set(b.picker.query, if string.sub(shown, -1) == fmt.sep() then shown else shown .. fmt.sep())
			end
		end
		editor.sync_browser(d)
		s.cx:render()
	end)
	s.cx:render()
end
local function browse_more(s: any)
	local d = s.editor
	local b = d and d.browser
	if not b or not b.listing or b.busy then return end
	local gen, offset = b.gen, #b.entries
	b.busy = true
	cli.request({op = "folders", path = b.listing, cwd = s.ctx_cwd, offset = offset, limit = 100}, function(data, err)
		if not live(s) or s.editor ~= d or d.browser ~= b or b.gen ~= gen then return end
		b.busy = false
		if err then b.error = err else
			for _, e in data.entries or {} do table.insert(b.entries, e) end
			b.total = data.total or b.total
		end
		editor.sync_browser(d)
		s.cx:render()
	end)
end
-- The field changed: filter the listed folder, or list the folder the text now names.
local function browser_query(s: any)
	local d = s.editor
	local b = d and d.browser
	if not b then return end
	local dir, base = editor.split(b.picker.query.text)
	b.error = nil
	if dir == nil or editor.is_listing(b, dir) then
		b.filter = base
		b.gen += 1; b.busy = false
		editor.sync_browser(d)
		return
	end
	b.filter = base
	b.gen += 1
	-- The text now names a different folder: no old row may authorize acceptance.
	b.busy = true; b.target = nil
	editor.sync_browser(d)
	local gen = b.gen
	tern.timer(140, function()
		if live(s) and s.editor == d and d.browser == b and b.gen == gen then browse(s, dir, {filter = base}) end
	end)
end
local launch_plan: (any, string, boolean) -> ()
local harness_picker: (any, string, boolean?) -> ()
local custom_commands_picker: (any) -> ()
local custom_command_picker: (any, string?, string?, boolean?) -> ()
local start_launch: (any, boolean) -> ()
local function browser_intent(s: any, intent: string?, value: string?)
	local d = s.editor
	if not d or not d.browser or not intent then return end
	local b = d.browser
	if intent == "close" then
		d.browser = nil
		if d.launch_only then s.editor = nil end
		s.cx:render(); focus_editor_field(s)
	elseif intent == "open" or intent == "complete" then browse(s, value)
	elseif intent == "browse" then browse(s, nil)
	elseif intent == "choose-folder" then
		if tern.runtime.os ~= "windows" or b.picking then return end
		local gen = b.gen
		b.picking = true
		editor.sync_browser(d)
		s.cx:render()
		cli.request({op = "choose-folder", start = b.listing}, function(data, err)
			b.picking = false
			if b.gen == gen then
				if err then
					toast(s, "error", i18n.t("editor.browser_failed", "Could not open the Windows folder picker. Choose a folder from the list instead."))
				elseif data.path then
					b.picker.query_all = false
					browse(s, data.path)
					return
				end
			end
			editor.sync_browser(d)
			s.cx:render()
		end, function() return live(s) and s.editor == d and d.browser == b end)
	elseif intent == "query" then browser_query(s)
	elseif intent == "more" then browse_more(s)
	elseif intent == "add" then
		local target = b.target
		if not target or b.busy then return end
		if d.launch_only then
			s.launch_target = {cwd = target, label = fmt.basename(fmt.path(target))}
			s.editor = nil
			start_launch(s, d.choose_harness == true)
			return
		end
		if editor.has_folder(d, target) then return end
		editor.add_folder(d, target)
		d.browser = nil; d.focus = "add-folder"
		s.cx:render(); focus_editor_field(s)
	end
end
local function editor_intent(s: any, intent: string?, value: string?)
	local d = s.editor
	if not d or not intent then return end
	if intent == "focus" then focus_editor_field(s); return end
	if intent == "cancel" then s.editor = nil; s.tokens.prefill = (s.tokens.prefill or 0) + 1; s.cx:frame({{"focus", NULL}}); return end
	if intent == "browse-remote" then
		open_remote_folder_host_picker(s)
		return
	end
	if intent == "browse" then
		-- Start beside the primary local folder: related folders usually share its parent.
		local start = nil
		for _, folder in d.folders do
			if not is_remote_folder(folder) then
				start = editor.parent(folder) or folder
				break
			end
		end
		editor.open_browser(d, start)
		s.cx:frame({{"focus", NULL}})
		browse(s, start)
		return
	end
	if intent == "save" then
		if s.busy then return end
		d.attempted = true
		if not editor.valid(d) then focus_editor_field(s); return end
		s.busy = true; s.busy_label = i18n.t("common.saving", "Saving…"); d.error = nil
		cli.request({op = "project-save", id = d.id, name = d.name.text, icon = d.icon, folders = (tern.json :: any).array(d.folders), cwd = s.ctx_cwd}, function(data, err)
			if not live(s) then return end
			s.busy = false; s.busy_label = nil
			if s.editor ~= d then
				if err then toast(s, "error", i18n.t("panel.project.save_failed", "Couldn't save project"), fmt.error(err))
				else toast(s, "success", i18n.t("panel.project.saved", "Saved {name}", { name = d.name.text }), if data and data.project and data.project.hidden then i18n.t("panel.project.hidden_hint", "Hidden by ignored source folders. Unignore in Settings → Ignored source folders.") else nil) end
				reload(s); return
			end
			if err then d.error = fmt.error(err) else
				s.editor = nil; s.view = "mine"
				s.mode = if d.origin_mode == "workspaces" and s.workspaces.available then "workspaces" else "projects"
				local p = data and data.project
				if p and not p.hidden then
					local key = "project:" .. tostring(p.id); s.sel = key; s.expanded[key] = true
					if s.mode == "workspaces" then s.workspaces.selected = key end
				else s.sel = nil end
				toast(s, "success", if d.id then i18n.t("panel.project.saved", "Saved {name}", { name = d.name.text }) else i18n.t("panel.project.created", "Created {name}", { name = d.name.text }),
					if p and p.hidden then i18n.t("panel.project.hidden_hint", "Hidden by ignored source folders. Unignore in Settings → Ignored source folders.") else nil)
				s.cx:frame({{"focus", NULL}})
				reload(s)
			end
			s.cx:render()
		end)
		return
	end
	-- Form controls ("icon", "primary", "remove-folder", "add-folder", ...)
	local next = editor.action(d, intent, value)
	if next then editor_intent(s, next, nil) else focus_editor_field(s) end
end

-- Pickers --------------------------------------------------------------------------------

local function open_picker(s: any, spec: any)
	cancel_flow(s)
	s.picker = picker.new(spec)
	s.cx:frame({{"focus", NULL}})
end
open_remote_picker = function(s: any, on_added: (() -> ())?)
	local configured = configured_remote_hosts()
	local known: {[string]: boolean} = {}
	local items = {}
	for _, host in ssh_config_hosts() do
		if not table.find(configured, host) and not known[host] then
			known[host] = true
			table.insert(items, {id = host, label = host, icon = "server", detail = i18n.t("panel.remote.ssh_config_detail", "SSH host from ~/.ssh/config"), data = {source = "ssh_config"}})
		end
	end
	local p = picker.new({
		kind = "remote-add", title = i18n.t("panel.remote.add_title", "Add remote host"), noun = i18n.t("panel.remote.host_noun", "hosts"), search = true,
		placeholder = i18n.t("panel.remote.add_placeholder", "Filter hosts, or type user@host, IP or host:port"),
		subtitle = i18n.t("panel.remote.add_subtitle", "Mirrors this host's chat history locally and resumes chats over SSH. Pick a suggestion or type any SSH destination."),
		state = "ready",
		items = items,
		actions = {{id = "close", label = i18n.t("common.cancel", "Cancel"), keys = {"esc"}}, {id = "choose", label = i18n.t("panel.remote.add_host_btn", "Add host"), keys = {"enter"}, primary = true}},
		data = {on_added = on_added},
	})
	open_picker(s, p)
	local function add_item(item: any)
		if type(item) ~= "table" or type(item.id) ~= "string" then return end
		if table.find(configured, item.id) or known[item.id] or not valid_remote_host(item.id) then return end
		known[item.id] = true
		table.insert(p.items, item)
	end
	local function changed()
		if p.query and p.query.text ~= "" then sync_typed_item(p, p.query.text, i18n.t("panel.remote.typed_detail", "Use this SSH host or IP")) end
		picker.settle(p)
		if live(s) then s.cx:render() end
	end
	-- Tern's own saved remote hosts are good suggestions too.
	local ok, started = pcall(function()
		tern.process.run({updates.tern_executable(), "remote", "hosts"}, {timeout_ms = 5000, cwd = tern.plugin.data}, function(result)
			if not live(s) or s.picker ~= p or result.status ~= 0 then return end
			for line in string.gmatch(result.stdout or "", "[^\r\n]+") do
				local host = string.match(line, "^%s*(%S+)%s*$")
				if host and not string.find(host, "[%*%?]") then add_item({id = host, label = host, icon = "server", detail = i18n.t("panel.remote.tern_host_detail", "Tern remote host"), data = {source = "tern_host"}}) end
			end
			changed()
		end)
	end)
	if not ok or not started then end
	-- Tailscale peers: MagicDNS name + online state + IP.
	tailscale_hosts(function(raw: any)
		if not live(s) or s.picker ~= p then return end
		if type(raw) == "string" then
			for _, item in parse_tailscale_hosts(raw) do add_item(item) end
		end
		changed()
	end)
end
local function remote_status_detail(st: any): string
	if st and type(st.error) == "string" and st.error ~= "" then return fmt.error(st.error) end
	if st and type(st.synced_ms) == "number" then
		local detail = i18n.t("panel.remote.synced_detail", "Synced {ago} · {chats}", { ago = fmt.ago(st.synced_ms), chats = i18n.plural("panel.bar.chat_count", st.sessions or 0, "{count} chat", "{count} chats") })
		if type(st.remote_home) == "string" and st.remote_home ~= "" then detail ..= " · " .. st.remote_home end
		return detail
	end
	return i18n.t("panel.remote.not_synced", "Not synced yet")
end
local function remote_status_map(s: any): {[string]: any}
	local out: {[string]: any} = {}
	if type(s.remote_status) == "table" then
		for _, h in s.remote_status.hosts or {} do if type(h.host) == "string" then out[h.host] = h end end
	end
	return out
end
local function open_local_new_chat(s: any, choose: boolean)
	cancel_flow(s)
	s.editor = editor.new({name = "", folders = {}})
	s.editor.launch_only = true; s.editor.choose_harness = choose
	editor.open_browser(s.editor, nil)
	s.editor.browser.picker.title = i18n.t("editor.browser_title_launch", "New chat")
	s.editor.browser.picker.subtitle = i18n.t("editor.browser_subtitle_launch", "Choose a starting folder")
	browse(s, nil)
end
local builders = {}
function builders.new_chat_items(s: any, suggested: string?): {any}
	local hosts = configured_remote_hosts()
	local status_by_host = remote_status_map(s)
	local items: {any} = {}
	if type(suggested) == "string" and suggested ~= "" then
		table.insert(items, {id = "suggested", label = i18n.t("panel.bar.this_folder", "This folder"), detail = fmt.path(suggested), title = fmt.path(suggested), icon = "folder", group = i18n.t("panel.picker.local_group", "Local"), data = {cwd = suggested}})
	end
	table.insert(items, {
		id = "local", label = if type(suggested) == "string" and suggested ~= "" then i18n.t("panel.picker.choose_another_folder", "Choose another folder…") else i18n.t("panel.picker.choose_folder", "Choose a folder…"),
		detail = i18n.t("panel.picker.browse_local", "Browse folders on this computer"), icon = "folder", group = i18n.t("panel.picker.local_group", "Local"),
	})
	for _, host in hosts do
		table.insert(items, {id = "host:" .. host, label = host, detail = remote_status_detail(status_by_host[host]), icon = "server", group = i18n.t("panel.picker.remote_group", "Remote hosts")})
	end
	table.insert(items, {
		id = "add-host", label = i18n.t("panel.remote.add_remote_host_label", "Add remote host…"),
		detail = if #hosts == 0 then i18n.t("panel.remote.add_remote_host_first", "Connect a server over SSH: Tailscale, ~/.ssh/config, or an IP / user@host") else i18n.t("panel.remote.add_remote_host_more", "Connect another server over SSH"),
		icon = "plus", group = i18n.t("panel.picker.remote_group", "Remote hosts"),
	})
	return items
end
function builders.open_chats_items(chats: {any}): {any}
	local items = {}
	for _, c in chats or {} do
		if type(c) == "table" and type(c.pane) == "number" then
			local state = c.state or "idle"
			local icon = if state == "working" then "activity" elseif state == "waiting_input" then "clock" elseif state == "failed" then "x-circle" elseif state == "done" then "check" elseif state == "exited" then "x" else "terminal"
			local parts = {}
			if type(c.cwd) == "string" and c.cwd ~= "" then table.insert(parts, fmt.path(c.cwd)) end
			local state_text = if state == "working" then i18n.t("state.working", "Working") elseif state == "waiting_input" then i18n.t("state.waiting_input", "Needs you") elseif state == "done" then i18n.t("state.done", "Done") elseif state == "failed" then i18n.t("state.failed", "Failed") elseif state == "exited" then i18n.t("state.exited", "Exited") else nil
			if state_text then table.insert(parts, state_text) end
			local title = if type(c.title) == "string" and c.title ~= "" then c.title else fmt.basename(c.cwd or "")
			table.insert(items, {id = tostring(c.pane), label = if title ~= "" then title else i18n.t("panel.picker.chat_fallback", "Chat {pane}", { pane = c.pane }), detail = table.concat(parts, " · "), icon = icon, data = c})
		end
	end
	return items
end
function builders.remote_folder_host_items(s: any): {any}
	local hosts = configured_remote_hosts()
	local status_by_host = remote_status_map(s)
	local items = {}
	for _, host in hosts do
		table.insert(items, {id = host, label = host, detail = remote_status_detail(status_by_host[host]), icon = "server"})
	end
	table.insert(items, {
		id = "add-host", label = i18n.t("panel.remote.add_remote_host_label", "Add remote host…"),
		detail = if #hosts == 0 then i18n.t("panel.remote.add_remote_host_first", "Connect a server over SSH: Tailscale, ~/.ssh/config, or an IP / user@host") else i18n.t("panel.remote.add_remote_host_more", "Connect another server over SSH"),
		icon = "plus",
	})
	return items
end
open_new_chat_picker = function(s: any, choose: boolean, suggested: string?)
	if s.mode ~= "settings" then fetch_remote_status(s) end
	s.picker = picker.new({
		kind = "new-chat", title = i18n.t("panel.bar.new_chat", "New chat"), subtitle = i18n.t("panel.picker.new_chat_subtitle", "Choose where this chat runs"),
		icon = "pen", noun = i18n.t("panel.picker.place_noun", "places"), search = true, placeholder = i18n.t("panel.picker.filter_places", "Filter places"),
		state = "ready", items = builders.new_chat_items(s, suggested),
		actions = {{id = "close", label = i18n.t("common.cancel", "Cancel"), keys = {"esc"}}, {id = "choose", label = if choose then i18n.t("panel.launch.choose_harness", "Choose harness") else i18n.t("panel.launch.start_chat", "Start chat"), keys = {"enter"}, primary = true}},
		data = {choose = choose, suggested = suggested},
	})
	s.cx:frame({{"focus", NULL}})
end
local function open_open_chats_picker(s: any, chats: {any})
	s.picker = picker.new({
		kind = "open-chats", title = i18n.t("panel.section.open_chats", "Open chats"), subtitle = i18n.t("panel.picker.open_chats_subtitle", "Switch to a chat running in a Tern tab"),
		icon = "activity", noun = i18n.t("panel.picker.open_chats_noun", "open chats"), search = true, placeholder = i18n.t("panel.picker.filter_open_chats", "Filter open chats"),
		state = "ready", items = builders.open_chats_items(chats), empty = i18n.t("panel.picker.open_chats_empty", "No open chats in this window."),
		actions = {{id = "close", label = i18n.t("common.cancel", "Cancel"), keys = {"esc"}}, {id = "choose", label = i18n.t("panel.picker.focus_chat", "Focus chat"), keys = {"enter"}, primary = true}},
		data = {chats = chats},
	})
	s.cx:frame({{"focus", NULL}})
end
open_remote_folder_host_picker = function(s: any, launch_choose: boolean?, suggested: string?)
	if not s.editor and launch_choose == nil then return end
	if s.mode ~= "settings" then fetch_remote_status(s) end
	s.picker = picker.new({
		kind = "remote-folder-host",
		title = if launch_choose ~= nil then i18n.t("panel.remote.folder_host_title_launch", "New chat on a host") else i18n.t("panel.remote.folder_host_title_add", "Add remote folder"),
		subtitle = if launch_choose ~= nil then i18n.t("panel.remote.folder_host_subtitle_launch", "Choose the host this chat runs on.") else i18n.t("panel.remote.folder_host_subtitle_add", "Choose the host this project's remote chats run on."),
		icon = "server", noun = i18n.t("panel.remote.host_noun", "hosts"), search = true, placeholder = i18n.t("panel.remote.filter_hosts", "Filter hosts"),
		state = "ready", items = builders.remote_folder_host_items(s),
		empty = i18n.t("panel.remote.folder_host_empty", "No remote hosts yet. Choose Add remote host… above, or add one in Settings → Remote hosts."),
		actions = {{id = "close", label = i18n.t("common.back", "Back"), keys = {"esc"}}, {id = "choose", label = i18n.t("panel.remote.choose_host", "Choose host"), keys = {"enter"}, primary = true}},
		data = {launch = launch_choose, suggested = suggested},
	})
	s.cx:frame({{"focus", NULL}})
end
open_remote_folder_path_picker = function(s, host, launch_choose: boolean?, suggested: string?)
	local launch = launch_choose ~= nil
	if not s.editor and not launch then return end
	local p = picker.new({
		kind = "remote-folder-path",
		title = if launch then i18n.t("panel.remote.folder_path_title_launch", "New chat on {host}", { host = host }) else i18n.t("panel.remote.folder_path_title_add", "Add remote folder on {host}", { host = host }),
		subtitle = i18n.t("panel.remote.folder_path_subtitle", "Pick a folder seen in this host's chats, or type an absolute path."),
		icon = "server", noun = i18n.t("editor.browser_noun", "folders"), search = true, placeholder = i18n.t("panel.remote.folder_path_placeholder", "Type a remote path, like /home/you/app"),
		state = "loading", items = {}, empty = i18n.t("panel.remote.folder_path_empty", "No folders seen on this host yet. Type an absolute path above."),
		actions = {{id = "close", label = i18n.t("common.back", "Back"), keys = {"esc"}}, {id = "choose", label = if launch then i18n.t("panel.launch.start_chat", "Start chat") else i18n.t("editor.browser_add", "Add folder"), keys = {"enter"}, primary = true}},
		data = {host = host, launch = launch_choose, suggested = suggested},
	})
	s.picker = p
	s.cx:frame({{"focus", NULL}})
	cli.request({op = "remote-folders", host = host}, function(data, err)
		if s.picker ~= p then return end
		p.state = if err then "error" else "ready"
		p.message = if err then fmt.error(err) else nil
		local items = {}
		for _, f in (data and data.folders) or {} do
			if type(f.path) == "string" and valid_remote_path(f.path) then
				table.insert(items, {id = "path:" .. f.path, label = f.path, detail = i18n.plural("panel.bar.chat_count", f.chats or 0, "{count} chat", "{count} chats"), icon = "folder", data = {path = f.path, chats = f.chats or 0}})
			end
		end
		p.items = items
		if p.query and p.query.text ~= "" then sync_remote_path_item(p, p.query.text) end
		picker.settle(p)
		if live(s) then s.cx:render() end
	end)
end
local function project_items(projects: any, current: string?): {any}
	local names: {[string]: number} = {}
	for _, p in projects do names[p.name] = (names[p.name] or 0) + 1 end
	local out = {}
	for _, p in projects do
		local folders = p.folders or {}
		local detail = if names[p.name] > 1 and folders[1] then fmt.path(folders[1]) else i18n.plural("panel.bar.chat_count", p.count or 0, "{count} chat", "{count} chats")
		table.insert(out, {id = tostring(p.id), label = p.name, detail = detail, icon = p.icon or "folder", group = i18n.t("panel.section.projects", "Projects")})
	end
	return out
end
local function load_projects(s: any, p: any, _prefix: {any})
	request(s, {op = "snapshot", view = "mine", per = 0, recent = 0}, function(data)
		if s.picker ~= p then return end
		s.project_list = data.projects or {}
		local fresh_prefix = if p.kind == "move" then builders.move_prefix(s, p.data and p.data.chat) else builders.filter_prefix()
		local items = table.clone(fresh_prefix)
		for _, it in project_items(s.project_list, nil) do table.insert(items, it) end
		p.items = items; p.state = "ready"
		picker.settle(p)
	end, "choices", function(err) if s.picker == p then p.state = "error"; p.message = fmt.error(err) end end)
end
function builders.move_prefix(s: any, chat: any): {any}
	local current = if chat and chat.assignment and chat.assignment.mode == "project" then tostring(chat.assignment.project_id) else (chat and chat.assignment and chat.assignment.mode or "automatic")
	local matches = {}
	if chat and current == "automatic" and s.view == "mine" then
		for _, p in s.projects do
			for _, session in p.sessions or {} do if session.uid == chat.uid then table.insert(matches, project_name(p)); break end end
		end
	end
	return {
		{id = "automatic", label = i18n.t("panel.picker.automatic", "Automatic"), detail = if #matches > 0 then table.concat(matches, " · ") else i18n.t("panel.picker.match_by_folder", "Match by folder"), title = if #matches > 0 then i18n.t("panel.picker.matches_projects", "Matches {names}", { names = table.concat(matches, ", ") }) else i18n.t("panel.picker.use_source_folder", "Use the chat's original source folder"), icon = "folder"},
		{id = "none", label = i18n.t("panel.picker.no_project", "No project"), detail = i18n.t("panel.picker.recents_only", "Recents only"), icon = "slash-circle"},
	}
end
function builders.filter_prefix(): {any}
	return {{id = "all", label = i18n.t("panel.bar.all_projects", "All projects"), detail = i18n.t("panel.picker.no_project_filter", "No project filter"), icon = "layers"}}
end
local function move_picker(s: any, chat: any)
	local current = if chat.assignment and chat.assignment.mode == "project" then tostring(chat.assignment.project_id) else (chat.assignment and chat.assignment.mode or "automatic")
	local prefix = builders.move_prefix(s, chat)
	open_picker(s, {kind = "move", title = i18n.t("panel.picker.move_title", "Move to project"), subtitle = chat.title or chat.uid, icon = "folder-go", noun = i18n.t("panel.picker.move_noun", "projects"), search = true, placeholder = i18n.t("panel.picker.filter_projects", "Filter projects"), state = "loading", items = prefix, current = {current}, selected = current, data = {uid = chat.uid, chat = chat},
		actions = {{id = "close", label = i18n.t("common.cancel", "Cancel"), keys = {"esc"}}, {id = "choose", label = i18n.t("panel.picker.move_btn", "Move"), keys = {"enter"}, primary = true}}})
	load_projects(s, s.picker, prefix)
end
local function filter_picker(s: any)
	local prefix = builders.filter_prefix()
	local current = s.project_id or "all"
	open_picker(s, {kind = "filter", title = i18n.t("panel.picker.filter_title", "Filter by project"), subtitle = i18n.t("panel.picker.filter_subtitle", "Search within a named project"), icon = "funnel", noun = i18n.t("panel.picker.move_noun", "projects"), search = true, placeholder = i18n.t("panel.picker.filter_projects", "Filter projects"), state = "loading", items = prefix, current = {current}, selected = current,
		actions = {{id = "close", label = i18n.t("common.cancel", "Cancel"), keys = {"esc"}}, {id = "choose", label = i18n.t("panel.picker.filter_btn", "Filter"), keys = {"enter"}, primary = true}}})
	load_projects(s, s.picker, prefix)
end
local function launch_label(s: any): string?
	local t = s.launch_target
	return t and t.label
end
local function custom_commands(s: any): {any}
	if type(s.settings.custom_commands) == "table" then return s.settings.custom_commands end
	return {}
end
local function custom_command_by_id(s: any, id: string): any?
	for _, c in custom_commands(s) do if c.id == id then return c end end
end
local function custom_for_harness(s: any, harness: string): any?
	local id = string.match(harness, "^custom:(.+)$")
	if id then return custom_command_by_id(s, id) end
end
local function harness_label(s: any, harness: string): string
	if harness == "terminal" then return i18n.t("agent.terminal", "Terminal") end
	local c = custom_for_harness(s, harness)
	if c then return c.name or c.command or i18n.t("agent.custom", "Custom command") end
	return fmt.agent_label(harness)
end
local function harness_icon(s: any, harness: string): string
	if harness == "terminal" or custom_for_harness(s, harness) then return "terminal" end
	return fmt.agent_icon(harness)
end
local function custom_command_name(text: string): string
	local quoted = string.match(text, '^"([^"]+)"') or string.match(text, "^'([^']+)'")
	local token = quoted or string.match(text, "^%S+") or text
	return fmt.basename(token)
end
local function custom_command_id(commands: {any}, base: string): string
	local slug = string.gsub(string.lower(base), "[^a-z0-9._-]+", "-")
	slug = string.gsub(slug, "^%-+", "")
	slug = string.gsub(slug, "%-+$", "")
	if slug == "" then slug = "command" end
	local used = {}
	for _, c in commands do used[c.id] = true end
	local id, n = slug, 1
	while used[id] do n += 1; id = slug .. "-" .. tostring(n) end
	return id
end
function builders.default_unavailable_text(s: any): string?
	local spec = s.default_unavailable
	if type(spec) == "string" then return spec end
	if type(spec) ~= "table" then return nil end
	if spec.kind == "missing_custom" then
		return i18n.t("panel.harness.custom_missing_banner", "That custom command is missing. Choose another or add it in Settings → Custom commands.")
	elseif spec.kind == "unavailable" then
		return i18n.t("panel.launch.default_unavailable", "{label} isn't available. {message}", { label = harness_label(s, spec.harness), message = spec.message })
	end
	return nil
end
function builders.build_harness_seeds(s: any, is_default: boolean): {any}
	local seeds = {}
	if is_default then table.insert(seeds, {id = "ask", label = i18n.t("panel.harness.ask_every_time", "Ask every time"), icon = "help", disabled = true}) end
	for _, id in {"omp", "claude", "codex", "pi", "opencode", "cursor", "agy"} do table.insert(seeds, {id = id, label = fmt.agent_label(id), icon = fmt.agent_icon(id), disabled = true}) end
	table.insert(seeds, {id = "terminal", label = i18n.t("agent.terminal", "Terminal"), icon = "terminal", disabled = true})
	for _, c in custom_commands(s) do table.insert(seeds, {id = "custom:" .. c.id, label = c.name or c.command, icon = "terminal", disabled = true}) end
	table.insert(seeds, {id = "add-custom", label = i18n.t("panel.harness.add_custom", "Add custom command…"), icon = "plus", disabled = true})
	return seeds
end
function builders.build_harness_items(s: any, is_default: boolean, harnesses: {any}): {any}
	local default = s.settings.default_harness
	local items = {}
	if is_default then table.insert(items, {id = "ask", label = i18n.t("panel.harness.ask_every_time", "Ask every time"), detail = i18n.t("panel.harness.ask_detail", "Choose a harness for each new chat"), icon = "help"}) end
	local folders = s.launch_target and s.launch_target.folders or 1
	local remote = if not is_default and s.launch_target then s.launch_target.host else nil
	for _, h in harnesses or {} do
		local available = if remote then true else h.installed
		local badges = {}
		if h.id == default then table.insert(badges, {text = i18n.t("panel.harness.default_badge", "Default"), tone = "accent"}) end
		local capability = if remote then i18n.t("panel.harness.remote_cap", "On {host} over SSH", { host = tostring(remote) }) elseif h.multi_root then i18n.plural("editor.folder_count", folders, "{count} folder", "{count} folders") else i18n.t("panel.harness.primary_only", "Primary folder only")
		local reason = if type(h.reason) == "string" and h.reason ~= "" then h.reason else i18n.t("panel.harness.not_installed", "Not installed")
		local lower_reason = string.lower(reason)
		local short_reason = if string.find(lower_reason, "not found", 1, true) then i18n.t("panel.harness.not_installed", "Not installed") elseif h.id == "cursor" then i18n.t("panel.harness.not_cursor_agent", "Not Cursor Agent") elseif string.find(lower_reason, "updat", 1, true) then i18n.t("panel.harness.update_required", "Update required") else i18n.t("panel.harness.unavailable", "Unavailable")
		table.insert(items, {
			id = h.id, label = h.label, icon = fmt.agent_icon(h.id), tone = fmt.agent_tone(h.id, s.settings.icon_style),
			detail = if available then (if is_default then nil else capability) else short_reason,
			disabled = if available then nil else reason,
			title = if available then (if remote then i18n.t("panel.harness.remote_title", "{label} on {host}", { label = h.label, host = tostring(remote) }) else h.path) else reason,
			badges = badges,
		})
	end
	local terminal_badges = {}
	if default == "terminal" then table.insert(terminal_badges, {text = i18n.t("panel.harness.default_badge", "Default"), tone = "accent"}) end
	table.insert(items, {
		id = "terminal", label = i18n.t("agent.terminal", "Terminal"), icon = fmt.agent_icon("terminal"), tone = fmt.agent_tone("terminal", s.settings.icon_style),
		detail = if is_default then i18n.t("panel.harness.terminal_detail_default", "Open a shell; pick your own agent or profile") else (if remote then i18n.t("panel.harness.terminal_detail_remote", "Open a shell on {host}", { host = tostring(remote) }) else i18n.t("panel.harness.terminal_detail_local", "Open a shell in this folder")),
		title = i18n.t("panel.harness.terminal_title", "Open a shell and choose your agent or profile yourself"),
		group = i18n.t("panel.harness.custom_group", "Custom"), badges = terminal_badges,
	})
	for _, c in custom_commands(s) do
		local id = "custom:" .. c.id
		local badges = {}
		if default == id then table.insert(badges, {text = i18n.t("panel.harness.default_badge", "Default"), tone = "accent"}) end
		table.insert(items, {
			id = id, label = c.name or c.command, icon = fmt.agent_icon("custom"), tone = fmt.agent_tone("custom", s.settings.icon_style),
			detail = c.command, title = c.command, group = i18n.t("panel.harness.custom_group", "Custom"), badges = badges,
		})
	end
	table.insert(items, {
		id = "add-custom", label = i18n.t("panel.harness.add_custom", "Add custom command…"), detail = i18n.t("panel.harness.add_custom_detail", "Create a named command like omp-astra or an OMP wrapper"),
		icon = "plus", group = i18n.t("panel.harness.custom_group", "Custom"),
	})
	return items
end
function builders.harness_actions(is_default: boolean): {any}
	local actions = {{id = "close", label = i18n.t("common.cancel", "Cancel"), keys = {"esc"}}, {id = "retry-harnesses", label = i18n.t("panel.harness.retry_check", "Retry tool check"), keys = {"ctrl+r"}, disabled = true}, {id = "choose", label = if is_default then i18n.t("panel.harness.use_as_default", "Use as default") else i18n.t("panel.launch.start_chat", "Start chat"), keys = {"enter"}, primary = true}}
	if not is_default then table.insert(actions, {id = "choose-default", label = i18n.t("panel.harness.start_set_default", "Start & set default"), keys = {if tern.runtime.os == "macos" then "cmd+enter" else "ctrl+enter"}, disabled = true, ["end"] = true}) end
	return actions
end
harness_picker = function(s: any, purpose: string, refresh: boolean?)
	local default = s.settings.default_harness
	local is_default = purpose == "default"
	local where = launch_label(s)
	open_picker(s, {
		kind = if is_default then "default-harness" else "harness",
		title = if is_default then i18n.t("panel.harness.default_title", "Default harness") else i18n.t("panel.bar.new_chat", "New chat"),
		subtitle = if is_default then i18n.t("panel.harness.default_subtitle", "Used when you start a new chat") elseif where then i18n.t("panel.launch.start_in", "Start in {name}", { name = where }) else i18n.t("panel.harness.choose_subtitle", "Choose a harness"),
		icon = if is_default then "sliders" else "pen",
		noun = i18n.t("panel.harness.noun", "harnesses"),
		search = true,
		placeholder = i18n.t("panel.harness.search_placeholder", "Search harnesses"),
		state = "loading",
		message = nil,
		items = builders.build_harness_seeds(s, is_default),
		current = if is_default then {if type(default) == "string" then default else "ask"} else {},
		actions = builders.harness_actions(is_default),
		data = {purpose = purpose, verified = false},
	})
	local p = s.picker
	local unavail = builders.default_unavailable_text(s)
	if not is_default and unavail then p.subtitle = unavail end
	if not is_default then begin_launch_wait(s, "harnesses") end
	request(s, {op = "harnesses", refresh = refresh == true}, function(data)
		if s.picker ~= p then return end
		end_launch_wait(s)
		local harnesses = data.harnesses or {}
		local items = builders.build_harness_items(s, is_default, harnesses)
		p.data.harnesses = harnesses
		p.items = items; p.state = "ready"; p.data.verified = true
		for _, a in p.actions do if a.id == "choose-default" then a.disabled = false end end
		if is_default then
			p.selected = if type(default) == "string" then default else "ask"
		else
			-- A missing or unavailable default must not stay selected; settle picks the first usable tool.
			p.selected = nil
			if type(default) == "string" then
				for _, it in items do if it.id == default and not it.disabled then p.selected = default end end
			end
		end
		picker.settle(p)
	end, "harnesses", function(err)
		if s.picker == p then
			end_launch_wait(s)
			p.state = "error"; p.message = fmt.error(err)
			for _, a in p.actions do if a.id == "retry-harnesses" then a.disabled = false end end
		end
	end)
end
function builders.custom_commands_items(s: any): {any}
	local items = {{id = "add", label = i18n.t("panel.harness.add_custom", "Add custom command…"), detail = i18n.t("panel.harness.add_custom_manage_detail", "Run your own command, like omp-astra or omp-work --profile work"), icon = "plus"}}
	for _, c in custom_commands(s) do
		table.insert(items, {id = c.id, label = c.name or c.command, detail = c.command, title = c.command, icon = fmt.agent_icon("custom"), tone = fmt.agent_tone("custom", s.settings.icon_style)})
	end
	return items
end
custom_commands_picker = function(s: any)
	open_picker(s, {
		kind = "custom-commands", title = i18n.t("panel.harness.custom_commands_title", "Custom commands"),
		subtitle = i18n.t("panel.harness.custom_commands_subtitle", "Named commands appear in New chat with… and can be the default harness."),
		icon = "terminal", noun = i18n.t("panel.harness.commands_noun", "commands"), search = true, placeholder = i18n.t("panel.harness.filter_commands", "Filter commands"),
		state = "ready", items = builders.custom_commands_items(s),
		actions = {{id = "close", label = i18n.t("common.close", "Close"), keys = {"esc"}}, {id = "choose", label = i18n.t("common.open", "Open"), keys = {"enter"}, primary = true}},
	})
end
function builders.custom_command_actions(s: any, return_to: string?, edit_id: string?): {any}
	local existing = if edit_id then custom_command_by_id(s, edit_id) else nil
	local actions = {{id = "close", label = if return_to == "default" or return_to == "custom-commands" or return_to == "launch" then i18n.t("common.back", "Back") else i18n.t("common.cancel", "Cancel"), keys = {"esc"}}}
	if existing then
		table.insert(actions, {id = "remove", label = i18n.t("panel.harness.remove_command", "Remove command"), keys = {if tern.runtime.os == "macos" then "cmd+backspace" else "ctrl+backspace"}, danger = true})
	end
	table.insert(actions, {id = "save", label = i18n.t("panel.harness.save_command", "Save command"), keys = {"enter"}, primary = true})
	return actions
end
custom_command_picker = function(s: any, return_to: string?, edit_id: string?, make_default: boolean?)
	local existing = if edit_id then custom_command_by_id(s, edit_id) else nil
	open_picker(s, {
		kind = "custom-command",
		title = if existing then i18n.t("panel.harness.edit_command_title", "Edit custom command") else i18n.t("panel.harness.add_command_title", "Add custom command"),
		subtitle = i18n.t("panel.harness.command_subtitle", "Command run when you start a new chat, e.g. omp-astra or omp-work --profile work."),
		icon = "terminal", noun = i18n.t("panel.harness.commands_noun", "commands"), search = true, filter = false,
		query = if existing and type(existing.command) == "string" then existing.command else "",
		placeholder = i18n.t("panel.harness.command_placeholder", "Command, e.g. omp-astra"), state = "ready", items = {},
		actions = builders.custom_command_actions(s, return_to, edit_id),
		data = {return_to = return_to, edit_id = edit_id, make_default = make_default == true},
	})
end
function builders.archived_items(s: any): {any}
	local items = {}
	for _, chat in s.archived or {} do
		local where = fmt.agent_label(chat.agent) .. " · " .. fmt.basename(chat.cwd or "")
		table.insert(items, {id = chat.uid, label = chat.title or chat.uid, detail = where .. " · " .. fmt.age(chat.updated_ms or 0), title = fmt.agent_label(chat.agent) .. " · " .. fmt.path(chat.cwd or ""), icon = fmt.agent_icon(chat.agent), tone = fmt.agent_tone(chat.agent, s.settings.icon_style)})
	end
	return items
end
function builders.archived_subtitle(total: number, offset: number, count: number): string
	return if total == 0 then i18n.t("panel.archived.subtitle", "Hidden from lists and search") else i18n.t("panel.archived.subtitle_range", "{from}–{to} of {total} · Hidden from lists and search", { from = offset + 1, to = offset + count, total = total })
end
local function load_archived_page(s: any, p: any, offset: number)
	p.state = "loading"
	request(s, {op = "archived", offset = offset, limit = 50}, function(data)
		if s.picker ~= p then return end
		s.archived = data.sessions or {}; s.archived_total = data.total or 0
		p.data.offset = offset
		local items = builders.archived_items(s)
		p.items = items; p.total = s.archived_total; p.state = "ready"
		p.subtitle = builders.archived_subtitle(s.archived_total, offset, #items)
		for _, a in p.actions do
			if a.id == "archived-prev" then a.disabled = offset == 0
			elseif a.id == "archived-next" then a.disabled = offset + 50 >= s.archived_total end
		end
		picker.settle(p)
	end, "archived", function(err) if s.picker == p then p.state = "error"; p.message = fmt.error(err) end end)
end
local function archived_picker(s: any)
	open_picker(s, {kind = "archived", title = i18n.t("panel.archived.title", "Archived chats"), subtitle = i18n.t("panel.archived.subtitle", "Hidden from lists and search"), icon = "inbox", noun = i18n.t("panel.archived.noun", "archived chats"), search = true, placeholder = i18n.t("panel.archived.filter_placeholder", "Filter this page"), state = "loading", items = {}, empty = i18n.t("panel.archived.empty", "No archived chats"), data = {offset = 0},
		layout = "cards",
		actions = {{id = "close", label = i18n.t("common.close", "Close"), keys = {"esc"}}, {id = "archived-prev", label = i18n.t("panel.archived.prev", "Previous"), keys = {"ctrl+p"}, disabled = true}, {id = "archived-next", label = i18n.t("panel.archived.next", "Next"), keys = {"ctrl+n"}, disabled = true}, {id = "archived-delete", label = i18n.t("panel.archived.delete_permanently", "Delete permanently…"), keys = {if tern.runtime.os == "macos" then "cmd+backspace" else "ctrl+backspace"}, danger = true, ["end"] = true}, {id = "archived-restore", label = i18n.t("panel.archived.restore", "Restore"), keys = {"enter"}, primary = true}}})
	load_archived_page(s, s.picker, 0)
end
-- Exact persisted paths are the removal identity; the backend owns path matching.
function builders.ignored_items(list: {any}): {any}
	local items = {}
	for _, rule in list or {} do
		table.insert(items, {id = rule.path, label = fmt.path(rule.path), title = fmt.path(rule.path), mono = true, icon = "folder", detail = i18n.t("panel.ignored.rule_detail", "Includes subfolders and worktrees")})
	end
	return items
end
local function set_ignored_items(s: any, p: any, list: {any})
	s.ignored_sources = list
	p.items = builders.ignored_items(list); p.state = "ready"; p.message = nil
	picker.settle(p)
end
local function load_ignored(s: any, p: any)
	p.state = "loading"; p.message = nil
	for _, a in p.actions do if a.id == "ignored-retry" then a.disabled = true end end
	request(s, {op = "source-ignores"}, function(data)
		if s.picker == p then set_ignored_items(s, p, data.ignored_sources or {}) end
	end, "ignored", function(err)
		if s.picker ~= p then return end
		p.state = "error"; p.message = fmt.error(err)
		for _, a in p.actions do if a.id == "ignored-retry" then a.disabled = false end end
	end)
end
local function ignored_picker(s: any)
	open_picker(s, {kind = "ignored", title = i18n.t("panel.ignored.title", "Ignored source folders"), subtitle = i18n.t("panel.ignored.subtitle", "Each rule hides a folder and its subfolders. Rules are independent: unignoring a folder keeps it hidden while a parent folder stays ignored."),
		icon = "slash-circle", noun = i18n.t("panel.ignored.noun", "ignored folders"), search = true, placeholder = i18n.t("panel.ignored.filter_placeholder", "Filter folders"), state = "loading", items = {}, empty = i18n.t("panel.ignored.empty", "No ignored source folders. Use Ignore source folder… on a Discovered folder."),
		actions = {{id = "close", label = i18n.t("common.close", "Close"), keys = {"esc"}}, {id = "ignored-retry", label = i18n.t("common.retry", "Retry"), keys = {"ctrl+r"}, disabled = true}, {id = "unignore", label = i18n.t("panel.ignored.unignore", "Unignore"), keys = {"enter"}, primary = true}}})
	load_ignored(s, s.picker)
end

-- Launching ------------------------------------------------------------------------------

local function launch_route(s: any, plan: any)
	if not live(s) then return end
	if type(plan.cwd) ~= "string" or type(plan.command) ~= "string" then s.error = i18n.t("panel.launch.plan_incomplete", "The launch plan was incomplete."); return end
	s.picker = nil; s.confirm = nil; s.pending_plan = nil
	open_chat(s, plan.cwd, plan.command, false)
end
function builders.launch_confirm_spec(s: any, plan: any, harness: string, api_harness: string, target: any): (string, {any}, {any})
	local label = harness_label(s, harness)
	-- Backend warnings name each omitted folder; group them instead of repeating sentences.
	local unsupported, missing, notes = {}, {}, {}
	for _, w in plan.warnings do
		local gone, why = string.match(w, "^Additional source folder was not added because it is missing or unreadable: (.-) %((.*)%)$")
		local omitted = string.match(w, "^Additional source folder was not added: (.+)$")
		if gone then table.insert(missing, {path = gone, why = why})
		elseif omitted then table.insert(unsupported, {path = omitted})
		elseif not string.match(w, " will open the primary folder only%.") then table.insert(notes, w) end
	end
	local function folder_row(path: string, icon: string, tag: any?, title: string?): any
		local kids: {any} = {ui.node("icon", {name = icon, tone = if icon == "warn" then "warning" else nil}), ui.node("text", {text = display_path(path, math.max(18, (s.cols or 44) - 20)), truncate = "start", grow = 1, title = title or fmt.path(path), role = "tern-projects.path"})}
		if tag then table.insert(kids, tag) end
		return ui.el("div", {class = "tp-folder" .. (if icon == "folder-open" then " primary" else " omitted")}, kids)
	end
	local body: {any} = {}
	if #unsupported > 0 then
		table.insert(body, c.note(i18n.t("panel.launch.single_folder_note", "{label} opens one folder per chat, so this chat starts in the primary folder.", { label = label })))
	else
		table.insert(body, c.note(i18n.t("panel.launch.missing_folders_note", "Some source folders can't be opened. The chat starts without them.")))
	end
	table.insert(body, ui.el("div", {class = "tp-folders"}, {folder_row(plan.cwd, "folder-open", ui.el("span", {class = "tp-tag", text = i18n.t("editor.primary_tag", "Primary")}))}))
	local left_out = {}
	for _, f in unsupported do table.insert(left_out, folder_row(f.path, "slash-circle")) end
	for _, f in missing do table.insert(left_out, folder_row(f.path, "warn", ui.el("span", {class = "tp-tag warn", text = i18n.t("panel.launch.unavailable_tag", "Unavailable")}), f.why)) end
	if #left_out > 0 then
		table.insert(body, c.label(i18n.t("panel.launch.not_included", "Not included")))
		table.insert(body, ui.el("div", {class = "tp-folders"}, left_out))
	end
	for _, n in notes do table.insert(body, c.note(n)) end
	if #unsupported > 0 and #(plan.manual_commands or {}) == 0 and api_harness ~= "custom" and api_harness ~= "terminal" then
		table.insert(body, c.note(i18n.t("panel.launch.no_add_folder_cmd", "{label} has no command to add folders after the chat starts.", { label = label }), "muted"))
	end
	for i, cmd in plan.manual_commands or {} do
		table.insert(body, ui.el("div", {class = "tp-cmd"}, {ui.node("text", {text = cmd, truncate = "end", grow = 1, role = "tern-projects.command"}), c.button(i18n.t("common.copy", "Copy"), "confirm=copy-manual-" .. tostring(i), {size = "xs"})}))
	end
	local target_name = target.label or i18n.t("panel.launch.this_project", "this project")
	local title = if #unsupported > 0 then i18n.t("panel.launch.confirm_title_single", "Start {label} in {target}'s primary folder only?", { label = label, target = target_name }) else i18n.t("panel.launch.confirm_title_missing", "Start {label} in {target} without unavailable folders?", { label = label, target = target_name })
	local btns = {{id = "cancel", label = i18n.t("common.cancel", "Cancel")}, {id = "launch-accept", label = i18n.t("panel.launch.start_in", "Start in {name}", { name = fmt.basename(plan.cwd) }), variant = "primary"}}
	return title, body, btns
end
launch_plan = function(s: any, harness: string, from_default: boolean)
	local target = s.launch_target
	if not target then return end
	s.launch_harness = harness
	begin_launch_wait(s, "launch-plan")
	if s.picker then s.picker.state = "loading"; s.picker.data.launching = true; s.picker.message = i18n.t("panel.launch.preparing", "Preparing launch…") end
	local custom = custom_for_harness(s, harness)
	local api_harness = if harness == "terminal" then "terminal" elseif custom then "custom" else harness
	local custom_command = if custom then custom.command else nil
	local label = harness_label(s, harness)
	local payload
	if target.host and target.path then
		payload = {op = "remote-launch", harness = api_harness, host = target.host, path = target.path, custom_command = custom_command}
	else
		payload = {op = "launch-plan", harness = api_harness, project_id = target.project_id, cwd = target.cwd, primary = target.primary, custom_command = custom_command}
	end
	request(s, payload, function(plan)
		end_launch_wait(s)
		if #(plan.warnings or {}) == 0 then launch_route(s, plan); return end
		s.pending_plan = plan
		s.picker = nil
		local title, body, btns = builders.launch_confirm_spec(s, plan, harness, api_harness, target)
		s.confirm = {kind = "launch", title = title, body = body, buttons = btns, focus = 2, data = plan, launch_meta = {plan = plan, harness = harness, api_harness = api_harness, target = target}}
	end, "launch", function(err)
		end_launch_wait(s)
		local message = fmt.error(err)
		if target.project_id and string.find(err, "Primary source folder is missing or unreadable", 1, true) then
			s.picker = nil
			s.confirm = {kind = "missing-primary", title = i18n.t("panel.launch.missing_primary_title", "Primary folder is unavailable"), body = {c.note(message), c.note(i18n.t("panel.launch.missing_primary_body", "Edit the project to choose another primary source folder."))},
				buttons = {{id = "cancel", label = i18n.t("common.cancel", "Cancel")}, {id = "edit-launch-project", label = i18n.t("panel.menu.edit_project", "Edit project…"), variant = "primary"}}, focus = 1, data = target, message = message}
		elseif from_default and (string.find(err, " CLI is not installed", 1, true) or string.find(err, " is unavailable:", 1, true)) then
			-- The default tool is gone: say why and hand over to the picker instead of failing quietly.
			s.default_unavailable = {kind = "unavailable", harness = harness, message = message}
			toast(s, "error", i18n.t("panel.launch.prepare_failed", "Couldn't prepare new chat"), message)
			harness_picker(s, "launch")
		elseif s.picker then s.picker.state = "ready"; s.picker.data.launching = false; s.picker.message = message; toast(s, "error", i18n.t("panel.launch.prepare_failed", "Couldn't prepare new chat"), message)
		else s.error = err; s.error_reload = false; toast(s, "error", i18n.t("panel.launch.prepare_failed", "Couldn't prepare new chat"), message) end
	end)
end
-- Hybrid projects: a project can hold local folders and remote folders (ssh://host/path).
local function project_local_folders(p: any): {string}
	local out = {}
	for _, f in p.folders or {} do if not is_remote_folder(f) then table.insert(out, f) end end
	return out
end
local function project_launch_targets(p: any): {any}
	local out = {}
	local locals = project_local_folders(p)
	if #locals > 0 then
		table.insert(out, {id = "local", label = i18n.t("panel.launch.this_machine", "This machine"), detail = locals[1], icon = "terminal", local_folder = locals[1]})
	end
	local seen: {[string]: boolean} = {}
	for _, f in p.folders or {} do
		local host, path = split_remote_folder(f)
		if host and path then
			local key = host .. "|" .. path
			if not seen[key] then
				seen[key] = true
				table.insert(out, {id = "remote:" .. key, label = "@" .. host, detail = path, icon = "server", host = host, path = path})
			end
		end
	end
	return out
end
local function launch_spec(p: any, t: any): any
	if t.host then return {label = i18n.t("panel.launch.label_on_host", "{name} on {host}", { name = project_name(p), host = t.host }), host = t.host, path = t.path, folders = 1} end
	return {project_id = tostring(p.id), label = project_name(p), folders = #project_local_folders(p), primary = t.local_folder}
end
local function open_launch_target_picker(s: any, p: any, choose: boolean)
	local items = {}
	for _, t in project_launch_targets(p) do
		table.insert(items, {id = t.id, label = t.label, detail = t.detail, icon = t.icon, data = t})
	end
	s.picker = picker.new({
		kind = "launch-target", title = i18n.t("panel.launch.target_picker_title", "New chat in {name}", { name = project_name(p) }),
		subtitle = i18n.t("panel.launch.target_picker_subtitle", "Choose where this chat runs."),
		icon = "pen", noun = i18n.t("panel.launch.target_noun", "targets"), search = false, items = items,
		actions = {{id = "close", label = i18n.t("common.cancel", "Cancel"), keys = {"esc"}}, {id = "choose", label = if choose then i18n.t("panel.launch.choose_harness", "Choose harness") else i18n.t("panel.launch.start_chat", "Start chat"), keys = {"enter"}, primary = true}},
		data = {project = p, choose = choose},
	})
	s.cx:frame({{"focus", NULL}})
end
local function launch_target_for(s: any, key: string?): boolean
	local row = s.rows[key or s.sel or ""]
	if row and row.parent then row = s.rows[row.parent] end
	if row and row.kind == "project" then
		local p = row.ref
		if type(p.host) == "string" and p.host ~= "" then return false end
		if s.view == "mine" then
			local targets = project_launch_targets(p)
			if #targets == 0 then return false end
			s.launch_target = launch_spec(p, targets[1])
			return true
		end
		s.launch_target = {cwd = p.root, label = project_name(p), folders = 1}
		return true
	end
	if row and row.kind == "session" and (type(row.ref.host) ~= "string" or row.ref.host == "") and type(row.ref.cwd) == "string" and row.ref.cwd ~= "" then
		s.launch_target = {cwd = row.ref.cwd, label = fmt.basename(row.ref.cwd), folders = 1}; return true
	end
	if s.ctx_cwd ~= "" then s.launch_target = {cwd = s.ctx_cwd, label = fmt.basename(fmt.path(s.ctx_cwd)), folders = 1}; return true end
	return false
end
start_launch = function(s: any, choose: boolean)
	local default = s.settings.default_harness
	s.default_unavailable = nil
	-- An installed default needs one launch plan, not the whole tool survey.
	if choose or type(default) ~= "string" then harness_picker(s, "launch"); return end
	if default == "terminal" then launch_plan(s, default, true); return end
	if string.sub(default, 1, 7) == "custom:" then
		local c = custom_for_harness(s, default)
		if not c or type(c.command) ~= "string" or trim_text(c.command) == "" then
			s.default_unavailable = {kind = "missing_custom"}
			toast(s, "error", i18n.t("panel.harness.custom_not_set_title", "Custom command isn't set"), i18n.t("panel.harness.custom_not_set_body", "Add it in Settings → Custom commands."))
			harness_picker(s, "launch")
			return
		end
	end
	launch_plan(s, default, true)
end
local function new_chat(s: any, key: string?, choose: boolean)
	if s.launch_pending then return end
	local target_row = s.rows[key or s.sel or ""]
	if target_row and target_row.parent then target_row = s.rows[target_row.parent] end
	local remote_target = target_row ~= nil and ((target_row.kind == "project" and type(target_row.ref.host) == "string" and target_row.ref.host ~= "")
		or (target_row.kind == "session" and type(target_row.ref.host) == "string" and target_row.ref.host ~= ""))
	if remote_target then
		if target_row and target_row.kind == "project" and s.view == "discovered" and type(target_row.ref.host) == "string" and target_row.ref.host ~= "" and type(target_row.ref.root) == "string" and target_row.ref.root ~= "" then
			local p = target_row.ref
			cancel_flow(s)
			s.launch_target = {label = i18n.t("panel.launch.label_on_host", "{name} on {host}", { name = project_name(p), host = p.host }), host = p.host, path = p.root, folders = 1}
			start_launch(s, choose)
			return
		end
		if target_row and target_row.kind == "session" and type(target_row.ref.host) == "string" and target_row.ref.host ~= "" and type(target_row.ref.cwd) == "string" and target_row.ref.cwd ~= "" then
			local chat = target_row.ref
			cancel_flow(s)
			s.launch_target = {label = "@" .. chat.host, host = chat.host, path = chat.cwd, folders = 1}
			start_launch(s, choose)
			return
		end
		toast(s, "info", i18n.t("panel.launch.remote_open_on_host", "Remote chats open on their host"), i18n.t("panel.launch.remote_dblclick_hint", "Double-click a remote chat to resume it there."))
		return
	end
	if target_row and target_row.kind == "project" and s.view == "mine" then
		local p = target_row.ref
		local targets = project_launch_targets(p)
		if #targets > 0 then
			cancel_flow(s)
			if #targets == 1 then
				s.launch_target = launch_spec(p, targets[1])
				start_launch(s, choose)
			else
				open_launch_target_picker(s, p, choose)
			end
			return
		end
	end
	local suggested = nil
	if target_row and target_row.kind == "session" and (type(target_row.ref.host) ~= "string" or target_row.ref.host == "") and type(target_row.ref.cwd) == "string" and target_row.ref.cwd ~= "" then
		suggested = target_row.ref.cwd
	end
	cancel_flow(s)
	-- A discovered local folder is a concrete place: start there directly.
	if target_row and target_row.kind == "project" and s.view == "discovered" then
		if launch_target_for(s, key) then start_launch(s, choose); return end
	end
	if suggested == nil and s.ctx_cwd ~= "" then suggested = s.ctx_cwd end
	open_new_chat_picker(s, choose, suggested)
end

-- Menus and confirmations -------------------------------------------------------------------

-- One action list per row kind; "-" marks a separator in both keyboard and native menus.
local function menu_entries(s: any, key: string): {string}
	local row = s.rows[key]
	if not row then return {} end
	if row.kind == "session" then
		local remote = type(row.ref.host) == "string" and row.ref.host ~= ""
		local ids = {"resume", if row.ref.unread then "mark-read" else "mark-unread", "copy-resume-command", "copy-chat-id", "-", if row.ref.pinned then "unpin" else "pin", "move-to-project…", if row.ref.archived then "restore" else "archive", "-", if s.mode == "search" then "search-options" else "panel-options"}
		-- Remote stores and Antigravity history are read-only.
		if not remote and row.ref.agent ~= "agy" then table.insert(ids, "-"); table.insert(ids, "delete-permanently…") end
		if previewable(row.ref) then table.insert(ids, 2, "preview") end
		if sv.pr_for_chat(s.prs, row.ref) then table.insert(ids, 2, "open-pr") end
		return ids
	elseif row.kind == "live" then
		return {"live-focus", "mark-unread", "live-copy-cwd"}
	elseif row.kind == "pr" then
		return {"open-pr", "copy-pr"}
	elseif row.kind == "project" then
		if s.view == "mine" then return {"new-chat", "new-chat-with…", "new-chat-anywhere", "-", "edit-project…", "rematch-chats…", "remove-project…", "-", "panel-options"} end
		if type(row.ref.host) == "string" and row.ref.host ~= "" then return {"new-chat", "new-chat-with…", "new-chat-anywhere", "-", "save-as-project…", "-", "panel-options"} end
		local entries = {"new-chat", "new-chat-with…", "new-chat-anywhere", "-", "save-as-project…"}
		-- Chats without a working directory group under an empty root; there is no folder to ignore.
		if (row.ref.root or "") ~= "" then table.insert(entries, "ignore-source-folder…") end
		table.insert(entries, "-")
		table.insert(entries, "panel-options")
		return entries
	end
	return {}
end
local function menu_ids(s: any, key: string): {string}
	local out = {}
	for _, id in menu_entries(s, key) do if id ~= "-" then table.insert(out, id) end end
	return out
end
local MENU_META: {[string]: any} = {
	["resume"] = {key = "panel.menu.resume", label = "Resume", icon = "play", hint = {"enter"}},
	["mark-unread"] = {key = "panel.menu.mark_unread", label = "Mark as unread", icon = "eye"},
	["mark-read"] = {key = "panel.menu.mark_read", label = "Mark as read", icon = "check"},
	["preview"] = {key = "panel.menu.preview", label = "Preview", icon = "eye"},
	["copy-resume-command"] = {key = "panel.menu.copy_resume_command", label = "Copy resume command", icon = "copy", hint = {"ctrl", "y"}},
	["copy-chat-id"] = {key = "panel.menu.copy_chat_id", label = "Copy chat ID", icon = "hash"},
	["pin"] = {key = "panel.menu.pin", label = "Pin", icon = "pin"},
	["unpin"] = {key = "panel.menu.unpin", label = "Unpin", icon = "pin"},
	["move-to-project…"] = {key = "panel.menu.move_to_project", label = "Move to project…", icon = "folder-go"},
	["archive"] = {key = "panel.menu.archive", label = "Archive", icon = "inbox"},
	["restore"] = {key = "panel.menu.restore", label = "Restore", icon = "undo"},
	["delete-permanently…"] = {key = "panel.menu.delete_permanently", label = "Delete permanently…", icon = "trash", tone = "error"},
	["new-chat"] = {key = "panel.menu.new_chat", label = "New chat", icon = "pen", hint = {if tern.runtime.os == "macos" then "shift" else "ctrl", if tern.runtime.os == "macos" then "cmd" else "alt", "n"}},
	["search-options"] = {key = "panel.menu.search_options", label = "Search options…", icon = "sliders", hint = {"shift", "f10"}},
	["panel-options"] = {key = "panel.menu.panel_options", label = "Panel options…", icon = "sliders"},
	["new-chat-with…"] = {key = "panel.menu.new_chat_with", label = "New chat with…", icon = "sparkle", hint = if tern.runtime.os == "macos" then {"alt", "cmd", "m"} else {"ctrl", "alt", "m"}},
	["new-chat-anywhere"] = {key = "panel.menu.new_chat_anywhere", label = "New chat on a host or folder…", icon = "server"},
	["open-chats"] = {key = "panel.menu.open_chats", label = "Open chats…", icon = "activity", hint = if tern.runtime.os == "macos" then {"alt", "cmd", "o"} else {"ctrl", "alt", "o"}},
	["edit-project…"] = {key = "panel.menu.edit_project", label = "Edit project…", icon = "sliders"},
	["rematch-chats…"] = {key = "panel.menu.rematch_chats", label = "Re-match project chats…", icon = "redo"},
	["remove-project…"] = {key = "panel.menu.remove_project", label = "Remove project…", icon = "trash", tone = "error"},
	["save-as-project…"] = {key = "panel.menu.save_as_project", label = "Save as project…", icon = "folder-plus"},
	["ignore-source-folder…"] = {key = "panel.menu.ignore_source_folder", label = "Ignore source folder…", icon = "slash-circle"},
	["create"] = {key = "panel.menu.create", label = "Create project…", icon = "plus"},
	["refresh"] = {key = "panel.menu.refresh", label = "Refresh", icon = "redo", hint = {"ctrl", "r"}},
	["scope=workspace"] = {key = "panel.menu.scope_workspace", label = "Worktree", icon = "folder"},
	["scope=repository"] = {key = "panel.menu.scope_repository", label = "Repository", icon = "code"},
	["scope=all"] = {key = "panel.menu.scope_all", label = "All chats", icon = "layers"},
	["filter"] = {key = "panel.menu.filter", label = "Filter by project…", icon = "funnel"},
	["filter-project=all"] = {key = "panel.menu.filter_clear", label = "Clear project filter", icon = "x"},
	["sort=updated"] = {key = "panel.menu.sort_updated", label = "Sort: Newest", icon = "clock"},
	["sort=relevance"] = {key = "panel.menu.sort_relevance", label = "Sort: Best match", icon = "sparkle"},
	["recent=folder"] = {key = "panel.menu.recent_folder", label = "Recents: This folder", icon = "folder"},
	["recent=all"] = {key = "panel.menu.recent_all", label = "Recents: All chats", icon = "layers"},
	["open-pr"] = {key = "panel.menu.open_pr", label = "Open PR in browser", icon = "merge"},
	["copy-pr"] = {key = "panel.menu.copy_pr", label = "Copy PR URL", icon = "copy"},
	["live-focus"] = {key = "panel.menu.live_focus", label = "Focus agent", icon = "activity"},
	["live-copy-cwd"] = {key = "panel.menu.live_copy_cwd", label = "Copy folder", icon = "copy"},
	["pr-refresh"] = {key = "panel.menu.pr_refresh", label = "Refresh pull requests", icon = "redo"},
}
local function native_menu(s: any, key: string): {any}
	local out: {any} = {}
	for _, id in menu_entries(s, key) do
		if id == "-" then
			table.insert(out, "-")
		else
			local meta = MENU_META[id] or {label = id}
			local label = if meta.key then i18n.t(meta.key, meta.label) else meta.label
			local entry: {[string]: any} = {id = id, label = label}
			if meta.icon then entry.icon = meta.icon end
			if meta.hint then entry.keys = meta.hint end
			if meta.tone == "error" then entry.danger = true end
			table.insert(out, entry)
		end
	end
	return out
end
local function open_menu(s: any, key: string?)
	key = key or s.sel
	cancel_flow(s)
	local kind = if s.rows[key] then s.rows[key].kind else nil
	if not key or not kind or (kind ~= "session" and kind ~= "project" and kind ~= "live" and kind ~= "pr") then
		local ids = if s.mode == "search" then {"scope=workspace", "scope=repository", "scope=all", "-", "filter", "filter-project=all", "-", "sort=updated", "sort=relevance"} else {"new-chat", "new-chat-with…", "new-chat-anywhere", "open-chats", "create", "-", "recent=folder", "recent=all", "-", "refresh", "pr-refresh"}
		s.menu = {ids = ids, selected = ids[1], mode = s.mode, title = if s.mode == "search" then i18n.t("panel.menu.search_options_title", "Search options") else i18n.t("panel.nav.projects", "Projects")}
		return
	end
	local row = s.rows[key]
	if not row then return end
	local ids = menu_entries(s, key)
	s.sel = key
	s.menu = {target = key, ids = ids, selected = ids[1]}
end
local function confirm_remove(s: any, p: any)
	cancel_flow(s)
	s.remove_id = tostring(p.id)
	s.confirm = {kind = "remove", project = p, title = i18n.t("panel.project.remove_title", "Remove “{name}”?", { name = project_name(p) }), body = {
		c.note(i18n.t("panel.project.remove_body", "The project is removed from your sidebar. Chats and source folders will not be deleted. Chats you moved here go back to matching by folder.")),
	}, buttons = {{id = "cancel", label = i18n.t("common.cancel", "Cancel")}, {id = "remove-confirm", label = i18n.t("panel.project.remove_btn", "Remove project"), variant = "danger"}}, focus = 1}
end
local function confirm_rematch_chats(s: any, p: any)
	cancel_flow(s)
	s.confirm = {kind = "rematch-chats", project = p, buttons = {}, focus = 1}
	builders.refresh_confirm_locale(s, s.confirm)
end
function builders.ignore_confirm_body(path: string): {any}
	local shown = fmt.path(path)
	return {
		ui.el("div", {class = "tp-subject"}, {
			ui.node("icon", {name = "folder"}),
			ui.el("div", {class = "tp-subject-t"}, {ui.node("text", {text = shown, lines = 3, title = shown, role = "tern-projects.path"})}),
		}),
		c.note(i18n.t("panel.ignored.confirm_body_1", "Chats started in this folder or any of its subfolders, including its worktrees, are hidden from Projects, Recents, Pinned, Search and counts, now and in future.")),
		c.note(i18n.t("panel.ignored.confirm_body_2", "Nothing is deleted or moved. Chats, projects, pins and archive state stay as they are.")),
		c.note(i18n.t("panel.ignored.confirm_body_3", "Undo anytime in Settings → Ignored source folders."), "muted"),
	}
end
local function confirm_ignore(s: any, p: any)
	cancel_flow(s)
	local path = p.root or ""
	s.confirm = {kind = "ignore", title = i18n.t("panel.ignored.confirm_title", "Ignore source folder?"), body = builders.ignore_confirm_body(path),
		buttons = {{id = "cancel", label = i18n.t("common.cancel", "Cancel")}, {id = "ignore-confirm", label = i18n.t("panel.ignored.confirm_btn", "Ignore folder"), variant = "primary"}}, focus = 1, data = {path = path}}
end
function builders.delete_confirm_header(s: any, chat: any): any
	return ui.el("div", {class = "tp-subject"}, {
		ui.node("icon", {name = fmt.agent_icon(chat.agent), tone = fmt.agent_tone(chat.agent, s.settings.icon_style)}),
		ui.el("div", {class = "tp-subject-t"}, {
			ui.node("text", {text = chat.title or chat.uid, lines = 2, role = "tern-projects.subject-title"}),
			ui.node("text", {text = fmt.agent_label(chat.agent) .. " · " .. fmt.path(chat.cwd or "") .. " · " .. fmt.age(chat.updated_ms or 0), truncate = "middle", role = "tern-projects.subject-meta"}),
		}),
	})
end
function builders.delete_confirm_content(s: any, chat: any, data: any?, preview_err: string?): ({any}, {any})
	local header = builders.delete_confirm_header(s, chat)
	if preview_err then
		return {header, c.banner("preview-error", "error", "warn", fmt.error(preview_err))},
			{{id = "cancel", label = i18n.t("common.cancel", "Cancel")}, {id = "delete-confirm", label = i18n.t("panel.delete.btn", "Delete permanently"), variant = "danger", disabled = true}}
	end
	if not data then
		return {header, ui.el("div", {class = "tp-loading"}, {ui.node("spinner", {style = "ring"}), ui.el("span", {text = i18n.t("panel.delete.checking", "Checking what will be deleted…")})})},
			{{id = "cancel", label = i18n.t("common.cancel", "Cancel")}, {id = "delete-confirm", label = i18n.t("panel.delete.btn", "Delete permanently"), variant = "danger", disabled = true}}
	end
	local body: {any} = {header}
	local blocked = type(data.blocked_reason) == "string"
	if blocked then
		table.insert(body, c.banner("blocked", "warning", "warn", data.blocked_reason))
	else
		table.insert(body, c.note(i18n.t("panel.delete.warning", "This deletes the original chat from {agent}. It can't be undone. Archive the chat instead if you only want to hide it.", { agent = fmt.agent_label(data.agent or chat.agent) })))
		local deps = #(data.dependent_ids or {})
		if deps > 0 then
			local dep_msg = if chat.agent == "omp" or chat.agent == "claude"
				then i18n.plural("panel.delete.dep_subagent", deps, "Also deletes {count} subagent chat.", "Also deletes {count} subagent chats.")
				elseif chat.agent == "opencode"
				then i18n.plural("panel.delete.dep_forked", deps, "Also deletes {count} forked session.", "Also deletes {count} forked sessions.")
				else i18n.plural("panel.delete.dep_related", deps, "Also deletes {count} related chat.", "Also deletes {count} related chats.")
			table.insert(body, c.note(dep_msg, "warning"))
		end
		local targets = data.targets or {}
		if #targets > 0 then
			table.insert(body, c.label(i18n.t("panel.delete.files_and_records", "Files and records"), tostring(#targets)))
			local lines = {}
			for i, t in targets do
				if i > 4 then table.insert(lines, ui.node("text", {text = i18n.t("panel.delete.more_files", "+ {count} more", { count = #targets - 4 }), role = "tern-projects.more-line"})); break end
				table.insert(lines, ui.node("text", {text = fmt.path(t), truncate = "start", title = fmt.path(t), role = "tern-projects.path"}))
			end
			table.insert(body, ui.el("div", {class = "tp-targets"}, lines))
		end
	end
	local btns = if blocked
		then {{id = "cancel", label = i18n.t("common.cancel", "Cancel")}, {id = "archive-instead", label = i18n.t("panel.delete.archive_instead", "Archive instead"), variant = "primary", disabled = chat.archived}}
		else {{id = "cancel", label = i18n.t("common.cancel", "Cancel")}, {id = "delete-confirm", label = i18n.t("panel.delete.btn", "Delete permanently"), variant = "danger"}}
	return body, btns
end
local function confirm_delete(s: any, chat: any)
	cancel_flow(s)
	s.delete_preview = nil
	local body, btns = builders.delete_confirm_content(s, chat, nil, nil)
	s.confirm = {kind = "delete", title = i18n.t("panel.delete.title", "Delete chat permanently?"), body = body, buttons = btns, focus = 1, chat = chat}
	local conf = s.confirm
	request(s, {op = "delete-preview", uid = chat.uid}, function(data)
		if s.confirm ~= conf then return end
		s.delete_preview = data
		conf.preview = data
		conf.preview_error = nil
		local new_body, new_btns = builders.delete_confirm_content(s, chat, data, nil)
		conf.body = new_body
		conf.buttons = new_btns
		conf.focus = 1
	end, "delete-preview", function(err)
		if s.confirm ~= conf then return end
		conf.preview_error = err
		conf.body = {builders.delete_confirm_header(s, chat), c.banner("preview-error", "error", "warn", fmt.error(err))}
	end)
end

-- Row activation ---------------------------------------------------------------------------

local function find_chat(s: any, key: string): any
	local row = s.rows[key]
	if row and row.kind == "session" then return row.ref end
	for _, chat in s.archived or {} do if chat.uid == key then return chat end end
	return nil
end
local function enter_search(s: any)
	cancel_flow(s)
	if s.mode == "workspaces" then workspaces.leave(s) end
	s.mode = "search"; s.page = 0; s.offset = 0; s.sel = nil; s.loaded = false
	rebuild(s); reload(s)
	s.cx:frame({{"focus", SEARCH_FIELD}})
end
local function activate(s: any, key: string?)
	local row = s.rows[key or ""]
	if not row then return end
	if row.kind == "cardbtn" then
		local a, v = string.match(row.ref.act, "^([^=]+)=(.*)$")
		action(s, a or row.ref.act, v)
		return
	end
	s.sel = key
	if row.kind == "session" then open_chat_row(s, row.ref)
	elseif row.kind == "live" then action(s, "focus-live", tostring(row.ref.pane))
	elseif row.kind == "pr" then action(s, "open-pr", fmt.pct(row.ref.pr.url or ""))
	elseif row.kind == "prmore" then s.pr_show[row.parent or ""] = true; rebuild(s)
	elseif row.kind == "project" then s.expanded[key] = not s.expanded[key]; rebuild(s)
	elseif row.kind == "more" then s.more[row.parent] = true; rebuild(s)
	elseif row.kind == "fewer" then s.more[row.parent] = nil; rebuild(s)
	elseif row.kind == "start" then new_chat(s, row.parent, false)
	elseif row.kind == "older" then
		local p = row.ref
		s.search_cwd = nil; s.project_label = nil
		if s.view == "mine" then s.scope = "all"; s.project_id = tostring(p.id); s.project_label = p.name
		else s.scope = "repository"; s.search_cwd = p.root; s.project_id = nil end
		enter_search(s)
	end
end
-- Keymaps live in the window, not the host. Refresh only while Settings is
-- open; responses are read-only and identical snapshots do not redraw.
local function watch_shortcuts(s: any)
	s.shortcut_watch = (s.shortcut_watch or 0) + 1
	local generation = s.shortcut_watch
	local function tick()
		if not live(s) or s.mode ~= "settings" or s.shortcut_watch ~= generation then return end
		s.cx:open("tern-projects://shortcuts?")
		tern.timer(1000, tick)
	end
	tick()
end

local function change_mode(s: any, mode: string)
	if mode == "workspaces" and not s.workspaces.available then mode = "projects" end
	if mode == "search" then
		if s.search_cwd then s.search_cwd = nil end
		enter_search(s)
		return
	end
	cancel_flow(s)
	if s.mode == "workspaces" then workspaces.leave(s) end
	s.mode = mode; s.page = 0; s.settings_focus = nil
	if mode == "settings" then watch_shortcuts(s); fetch_remote_status(s) end
	if mode == "projects" then fetch_prs(s, false) end
	rebuild(s); reload(s)
	s.cx:frame({{"focus", NULL}})
end
local function search_changed(s: any)
	s.offset = 0; s.page = 0; s.gen += 1
	local gen = s.gen
	tern.timer(150, function() if live(s) and s.gen == gen then reload(s) end end)
end

-- Actions ------------------------------------------------------------------------------------

local SETTINGS = {"default", "custom-commands", "new-chat-placement", "icons", "resume-placement", "archived", "ignored", "refresh", "update-auto", "update-auto-install", "update-check", "update-install", "update-copy", "shortcut-projects", "shortcut-search", "shortcut-settings", "shortcut-new-chat", "shortcut-new-chat-with", "shortcut-open-chats", "shortcut-next-open-chat", "shortcut-prev-open-chat", "keyboard", "keyconfig"}
local function update_busy(snapshot: any): boolean
	return snapshot.status == "checking" or snapshot.status == "installing"
end
function builders.update_confirm_body(current_version: string, latest_version: string): {any}
	return {
		c.note(i18n.t("panel.updates.confirm_body_1", "Replace installed plugin files with the official main branch as it exists when installation runs, then reload the plugin. Open Projects panes may close.")),
		c.note(i18n.t("panel.updates.confirm_body_2", "Linked development checkouts are not overwritten. Use a regular plugin installation to update from here.")),
		c.note(i18n.t("panel.updates.confirm_body_3", "Installed {current}. Last checked version: {latest}; the official version may advance before installation. Updates are never installed automatically.", { current = current_version, latest = latest_version })),
	}
end
function builders.auto_install_confirm_body(available_version: string?): {any}
	local body = {
		c.note(i18n.t("panel.updates.auto_confirm_body_1", "Installs the latest official main branch whenever a check finds a newer version, replacing plugin files and reloading the plugin (open Projects panes may close).")),
		c.note(i18n.t("panel.updates.auto_confirm_body_2", "Linked development checkouts are never overwritten.")),
		c.note(i18n.t("panel.updates.auto_confirm_body_3", "Installation waits for permanent chat deletion.")),
		c.note(i18n.t("panel.updates.auto_confirm_body_4", "A failed automatic installation is not retried for the same version.")),
	}
	if available_version then
		table.insert(body, c.note(i18n.t("panel.updates.auto_confirm_available", "Version {version} is available and will install now.", { version = available_version })))
	end
	return body
end
local function confirm_update(s: any)
	local snapshot = updates.get()
	if snapshot.status ~= "available" or not snapshot.latest_version or snapshot.install_blocked then return end
	cancel_flow(s)
	s.update_confirm_seq = (s.update_confirm_seq or 0) + 1
	local accept = "update-install-" .. tostring(s.update_confirm_seq)
	s.confirm = {kind = "update", title = i18n.t("panel.updates.confirm_title", "Install latest official Projects plugin?"),
		body = builders.update_confirm_body(snapshot.current_version, snapshot.latest_version),
		buttons = {{id = "cancel", label = i18n.t("common.cancel", "Cancel")}, {id = accept, label = i18n.t("panel.updates.install_btn", "Install update"), variant = "primary"}}, focus = 1,
		current_version = snapshot.current_version, version = snapshot.latest_version, accept = accept}
end
local function confirm_auto_install(s: any)
	cancel_flow(s)
	s.update_confirm_seq = (s.update_confirm_seq or 0) + 1
	local accept = "update-auto-install-" .. tostring(s.update_confirm_seq)
	local snapshot = updates.get()
	local available_version = if snapshot.status == "available" and snapshot.latest_version then snapshot.latest_version else nil
	s.confirm = {kind = "auto-install", title = i18n.t("panel.updates.auto_confirm_title", "Install updates automatically?"),
		body = builders.auto_install_confirm_body(available_version),
		buttons = {{id = "cancel", label = i18n.t("common.cancel", "Cancel")}, {id = accept, label = i18n.t("panel.updates.turn_on", "Turn on"), variant = "primary"}}, focus = 1,
		available_version = available_version, accept = accept}
end
local function hide_busy(s: any)
	cancel_flow(s)
	s.editor = nil; s.archived_picker = nil
	toast(s, "info", s.busy_label or i18n.t("panel.busy.in_progress", "Change in progress"), i18n.t("panel.busy.hidden_body", "Hidden, not cancelled. You'll be notified when it finishes."))
end
local function picker_action(s: any, act: string?)
	local p = s.picker
	if not p or not act then return end
	if act == "close" then
		if p.kind == "custom-command" and p.data and not s.busy then
			local back = p.data.return_to
			if back == "default" then harness_picker(s, "default"); return
			elseif back == "launch" then harness_picker(s, "launch"); return
			elseif back == "custom-commands" then custom_commands_picker(s); return end
		end
		if (p.kind == "remote-folder-host" or p.kind == "remote-folder-path") and p.data and p.data.launch ~= nil then
			open_new_chat_picker(s, p.data.launch == true, p.data.suggested)
			return
		end
		if s.busy then hide_busy(s) else cancel_flow(s) end
		return
	end
	if s.busy then return end
	for _, a in p.actions do if a.id == act and a.disabled then return end end
	if act == "query" then
		if p.kind == "remote-add" and p.query then
			sync_typed_item(p, p.query.text, i18n.t("panel.remote.typed_detail", "Use this SSH host or IP"))
			s.cx:render()
		elseif p.kind == "remote-folder-path" and p.query then
			sync_remote_path_item(p, p.query.text)
			s.cx:render()
		end
		return
	end
	if act == "clear" then
		if p.query then tf.set(p.query, ""); p.query_all = false; picker.settle(p) end
		return
	end
	if act == "retry-harnesses" and (p.kind == "harness" or p.kind == "default-harness") then
		harness_picker(s, p.data.purpose, true)
		return
	end
	local it = picker.selected_item(p)
	if p.kind == "harness" then
		if it and it.id == "add-custom" and (act == "choose" or act == "choose-default") then
			custom_command_picker(s, "launch", nil, act == "choose-default")
			return
		end
		if (act == "choose" or act == "choose-default") and it and not it.disabled and p.state == "ready" then
			if act == "choose-default" then
				mutate(s, {op = "settings-update", default_harness = it.id}, function()
					s.settings.default_harness = it.id
					toast(s, "success", i18n.t("panel.harness.default_set", "Default harness set to {label}", { label = it.label }))
					if s.picker == p then launch_plan(s, it.id, false) end
				end)
			else launch_plan(s, it.id, false) end
		end
	elseif PLACEMENT_KEYS[p.kind] then
		if act == "choose" and it then
			local ok, err = pcall(tern.kv.set, PLACEMENT_KEYS[p.kind], it.id)
			if ok then s.picker = nil
			else toast(s, "error", i18n.t("panel.picker.placement_save_failed", "Could not save chat placement"), tostring(err)) end
		end
	elseif p.kind == "default-harness" then
		if act == "choose" and it and not it.disabled and p.state == "ready" then
			if it.id == "add-custom" then custom_command_picker(s, "default", nil, true); return end
			if table.find(p.current, it.id) then cancel_flow(s); return end
			local value = if it.id == "ask" then NULL else it.id
			mutate(s, {op = "settings-update", default_harness = value}, function() s.picker = nil; toast(s, "success", if it.id == "ask" then i18n.t("panel.harness.new_chat_asks", "New chat will ask for a harness") else i18n.t("panel.harness.new_chat_uses", "New chat uses {label}", { label = it.label })) end)
		end
	elseif p.kind == "custom-commands" then
		if act == "choose" and it then
			if it.id == "add" then custom_command_picker(s, "custom-commands", nil, false)
			else custom_command_picker(s, "custom-commands", it.id, false) end
		end
	elseif p.kind == "custom-command" then
		if act == "save" then
			local text = trim_text(p.query and p.query.text or "")
			if text == "" then
				p.state = "error"; p.message = i18n.t("panel.harness.command_required", "Enter a command, for example omp-astra."); s.cx:render(); return
			elseif #text > 4096 then
				p.state = "error"; p.message = i18n.t("panel.harness.command_too_long", "Command is too long."); s.cx:render(); return
			elseif string.find(text, "[%z\r\n]") then
				p.state = "error"; p.message = i18n.t("panel.harness.command_single_line", "Command must be one line without control characters."); s.cx:render(); return
			end
			local commands = {}
			for _, c in custom_commands(s) do table.insert(commands, {id = c.id, name = c.name, command = c.command}) end
			local name = custom_command_name(text)
			local id = p.data and p.data.edit_id
			local index = nil
			if id then for i, c in commands do if c.id == id then index = i end end end
			if index then commands[index] = {id = id, name = name, command = text}
			else
				id = custom_command_id(commands, name)
				table.insert(commands, {id = id, name = name, command = text})
			end
			local make_default = p.data and p.data.make_default == true
			local payload = {op = "settings-update", custom_commands = (tern.json :: any).array(commands)}
			if make_default then payload.default_harness = "custom:" .. id end
			local return_to = p.data and p.data.return_to
			mutate(s, payload, function()
				s.settings.custom_commands = commands
				if make_default then s.settings.default_harness = "custom:" .. id end
				if return_to == "launch" then harness_picker(s, "launch")
				elseif return_to == "custom-commands" then custom_commands_picker(s)
				elseif return_to == "default" and not make_default then harness_picker(s, "default")
				else s.picker = nil end
				toast(s, "success", if index then i18n.t("panel.harness.command_saved", "Saved {name}", { name = name }) else i18n.t("panel.harness.command_added", "Added {name}", { name = name }), text)
			end)
		elseif act == "remove" then
			local id = p.data and p.data.edit_id
			if not id then return end
			local commands = {}
			for _, c in custom_commands(s) do if c.id ~= id then table.insert(commands, {id = c.id, name = c.name, command = c.command}) end end
			local was_default = s.settings.default_harness == "custom:" .. id
			local payload = {op = "settings-update", custom_commands = (tern.json :: any).array(commands)}
			if was_default then payload.default_harness = NULL end
			local return_to = p.data and p.data.return_to
			mutate(s, payload, function()
				s.settings.custom_commands = commands
				if was_default then s.settings.default_harness = nil end
				if return_to == "custom-commands" then custom_commands_picker(s)
				elseif return_to == "default" then harness_picker(s, "default")
				elseif return_to == "launch" then harness_picker(s, "launch")
				else s.picker = nil end
				toast(s, "success", i18n.t("panel.harness.command_removed", "Removed custom command"))
			end)
		end
	elseif p.kind == "move" then
		if act == "choose" and it then
			if table.find(p.current, it.id) then cancel_flow(s); return end
			local assignment = if it.id == "automatic" or it.id == "none" then {mode = it.id} else {mode = "project", project_id = it.id}
			local label = it.label
			mutate(s, {op = "chat-update", uid = p.data.uid, assignment = assignment}, function()
				s.picker = nil
				toast(s, "success", if it.id == "automatic" then i18n.t("panel.picker.moved_automatic", "Project set to Automatic") elseif it.id == "none" then i18n.t("panel.picker.moved_none", "Removed from projects") else i18n.t("panel.picker.moved_to", "Moved to {name}", { name = label }))
			end)
		end
	elseif p.kind == "filter" then
		if act == "choose" and it then action(s, "filter-project", it.id); s.picker = nil end
	elseif p.kind == "remote-add" then
		if act == "choose" then
			local host = if it then it.id else trim_text(p.query and p.query.text or "")
			if not valid_remote_host(host) then
				p.state = "error"
				p.message = i18n.t("panel.remote.invalid_host", "Enter an SSH host, user@host, IP or host:port without spaces.")
				s.cx:render()
				return
			end
			local hosts = configured_remote_hosts()
			if not table.find(hosts, host) then table.insert(hosts, host); save_remote_hosts(hosts) end
			local on_added = p.data and p.data.on_added
			s.picker = nil
			s.remote_error = nil
			toast(s, "info", i18n.t("panel.remote.syncing_title", "Syncing {host}", { host = host }), i18n.t("panel.remote.syncing_body", "Mirroring its chat history."))
			sync_remotes(s, host)
			fetch_remote_status(s)
			if type(on_added) == "function" then on_added() end
		end
	elseif p.kind == "launch-target" then
		if act == "choose" and it and p.data and it.data then
			local project = p.data.project
			local target = it.data
			s.picker = nil
			s.launch_target = launch_spec(project, target)
			start_launch(s, p.data.choose == true)
		end
	elseif p.kind == "open-chats" then
		if act == "choose" and it then
			s.picker = nil
			open_live(s, "focus", it.data)
		end
	elseif p.kind == "new-chat" then
		if act == "choose" and it then
			local choose = p.data and p.data.choose == true
			local suggested = p.data and p.data.suggested
			if it.id == "suggested" and type(suggested) == "string" and suggested ~= "" then
				s.picker = nil
				s.launch_target = {cwd = suggested, label = fmt.basename(fmt.path(suggested)), folders = 1}
				start_launch(s, choose)
			elseif it.id == "local" then
				open_local_new_chat(s, choose)
			elseif it.id == "add-host" then
				open_remote_picker(s, function() open_new_chat_picker(s, choose, suggested) end)
			elseif string.sub(it.id, 1, 5) == "host:" then
				open_remote_folder_path_picker(s, string.sub(it.id, 6), choose, suggested)
			end
		end
	elseif p.kind == "remote-folder-host" then
		if act == "choose" and it then
			local launch = p.data and p.data.launch
			local suggested = p.data and p.data.suggested
			if it.id == "add-host" then
				open_remote_picker(s, function() open_remote_folder_host_picker(s, launch, suggested) end)
			else
				open_remote_folder_path_picker(s, it.id, launch, suggested)
			end
		end
	elseif p.kind == "remote-folder-path" then
		if act == "choose" and it and p.data then
			local host = p.data.host
			local path = it.data and it.data.path
			if type(host) == "string" and valid_remote_path(path) then
				if p.data.launch ~= nil then
					local choose = p.data.launch == true
					s.picker = nil
					s.launch_target = {label = "@" .. host .. " · " .. tostring(path), host = host, path = path, folders = 1}
					start_launch(s, choose)
				else
					local d = s.editor
					if d then
						local folder = "ssh://" .. host .. tostring(path)
						if editor.has_folder(d, folder) then toast(s, "info", i18n.t("panel.remote.already_in_project", "Already in project"), folder)
						else editor.add_folder(d, folder) end
						s.picker = nil
						d.focus = "add-folder"
						s.cx:frame({{"focus", NULL}})
						focus_editor_field(s)
					end
				end
			end
		end
	elseif p.kind == "archived" then
		if act == "archived-prev" or act == "archived-next" then
			if p.state == "loading" then return end
			load_archived_page(s, p, math.max(0, p.data.offset + (if act == "archived-next" then 50 else -50))); return
		end
		if not it then return end
		local chat = find_chat(s, it.id)
		if not chat then return end
		if act == "archived-restore" then
			mutate(s, {op = "chat-update", uid = chat.uid, archived = false}, function()
				toast(s, "success", i18n.t("panel.archived.restored", "Restored"), chat.title)
				if s.picker == p then load_archived_page(s, p, if p.data.offset >= (p.total or 1) - 1 then math.max(0, p.data.offset - 50) else p.data.offset) end
			end)
		elseif act == "archived-delete" then
			s.archived_picker = p
			confirm_delete(s, chat)
		end
	elseif p.kind == "ignored" then
		if act == "ignored-retry" then load_ignored(s, p); return end
		if act ~= "unignore" or not it or p.state ~= "ready" then return end
		local path = it.id
		mutate(s, {op = "source-unignore", path = path}, function(data)
			toast(s, "success", i18n.t("panel.ignored.unignored_toast", "Folder unignored"), i18n.t("panel.ignored.unignored_body", "Remaining overlapping rules still apply."))
			if s.picker == p then
				if data and data.ignored_sources then set_ignored_items(s, p, data.ignored_sources) else load_ignored(s, p) end
			end
		end, function() if s.picker == p then load_ignored(s, p) end end)
	end
end
local function confirm_action(s: any, id: string)
	local conf = s.confirm
	if not conf then return end
	for _, b in conf.buttons do if b.id == id and b.disabled then return end end
	if id == "cancel" then
		if s.busy and conf.kind ~= "update" and conf.kind ~= "auto-install" then hide_busy(s); return end
		cancel_flow(s)
		if s.archived_picker then s.picker = s.archived_picker; s.archived_picker = nil end
		return
	end
	if conf.kind == "remote-forget" then
		if id ~= "forget-remote" then return end
		local host = conf.host
		s.confirm = nil
		s.remote_syncing = true
		cli.request({op = "remote-forget", host = host}, function(_, err)
			s.remote_syncing = false
			if not live(s) then return end
			if err then
				toast(s, "error", i18n.t("panel.remote.forget_failed", "Couldn't forget remote host"), fmt.error(err))
				s.cx:render()
				return
			end
			local hosts = {}
			for _, h in configured_remote_hosts() do if h ~= host then table.insert(hosts, h) end end
			save_remote_hosts(hosts)
			toast(s, "success", i18n.t("panel.remote.forgot", "Forgot {host}", { host = host }), i18n.t("panel.remote.forgot_body", "Its mirrored chats were removed."))
			cli.run({"index"}, cli.TIMEOUT_INDEX, function()
				if not live(s) then return end
				reload(s)
				fetch_remote_status(s)
			end)
		end)
		return
	end
	if s.busy and conf.kind ~= "update" and conf.kind ~= "auto-install" then return end
	if conf.kind == "update" then
		-- Only this dialog's affirmative action can grant consent, never a stale click.
		if id ~= conf.accept then return end
		local snapshot = updates.get()
		if snapshot.status ~= "available" or snapshot.latest_version ~= conf.version or snapshot.install_blocked then
			conf.error_kind = "available_changed"
			conf.error = i18n.t("panel.updates.available_changed", "The available update changed. Cancel and review the latest version before installing.")
			conf.buttons[2].disabled = true
			conf.focus = 1
			return
		end
		s.confirm = nil
		updates.install(conf.version)
		return
	end
	if conf.kind == "auto-install" then
		if id ~= conf.accept then return end
		local snapshot = updates.get()
		if not snapshot.automatic or update_busy(snapshot) then
			conf.error_kind = if not snapshot.automatic then "requires_auto_checks" else "in_progress"
			conf.error = if not snapshot.automatic then i18n.t("panel.updates.requires_auto_checks", "Requires automatic checks.") else i18n.t("panel.updates.in_progress", "Update check or installation is in progress.")
			conf.buttons[2].disabled = true
			conf.focus = 1
			return
		end
		s.confirm = nil
		updates.set_auto_install(true)
		return
	end
	if id == "edit-launch-project" then
		local pid = conf.data.project_id
		for _, p in s.projects do if tostring(p.id) == pid then open_editor(s, p); return end end
		request(s, {op = "snapshot", view = "mine", per = 0, recent = 0}, function(data)
			for _, p in data.projects or {} do if tostring(p.id) == pid then open_editor(s, p); return end end
		end, "edit-launch")
		return
	end
	if id == "launch-accept" then if s.pending_plan then launch_route(s, s.pending_plan) end; return end
	local manual = string.match(id, "^copy%-manual%-(%d+)$")
	if manual then local cmd = (conf.data.manual_commands or {})[tonumber(manual)]; if cmd then copy(s, cmd, i18n.t("panel.resume.what_command", "command")) end; return end
	if id == "remove-confirm" then
		local pid = s.remove_id
		if pid then mutate(s, {op = "project-remove", id = pid}, function()
			s.confirm = nil
			toast(s, "success", i18n.t("panel.project.removed", "Project removed"), i18n.t("panel.project.removed_body", "Chats and folders were not changed."))
			if s.project_id == pid then s.project_id = nil; s.project_label = nil; s.search_cwd = nil; s.offset = 0 end
		end) end
	elseif id == "rematch-confirm" and conf.project then
		mutate(s, {
			op = "project-rematch-chats",
			id = tostring(conf.project.id),
			expected_created_ms = conf.project.created_ms,
		}, function()
			if s.confirm == conf then s.confirm = nil end
			toast(s, "success", i18n.t("panel.project.rematched", "Chats re-matched"))
		end)
	elseif id == "ignore-confirm" then
		local path = conf.data.path
		if path ~= "" then mutate(s, {op = "source-ignore", path = path}, function()
			if s.confirm == conf then s.confirm = nil end
			toast(s, "success", i18n.t("panel.ignored.ignored_toast", "Folder ignored"), i18n.t("panel.ignored.undo_hint", "Undo in Settings → Ignored source folders."))
		end) end
	elseif id == "delete-confirm" then
		local p = s.delete_preview
		if p and type(p.blocked_reason) ~= "string" then mutate(s, {op = "delete", uid = p.uid, expected_source = p.source, expected_version = p.version}, function()
			s.confirm = nil; s.delete_preview = nil
			toast(s, "success", i18n.t("panel.delete.deleted_toast", "Chat deleted permanently"))
			if s.archived_picker then
				local archived = s.archived_picker; s.archived_picker = nil
				s.picker = archived
				load_archived_page(s, archived, if archived.data.offset >= (archived.total or 1) - 1 then math.max(0, archived.data.offset - 50) else archived.data.offset)
			end
		end) end
	elseif id == "archive-instead" then
		local chat = conf.chat
		if chat then mutate(s, {op = "chat-update", uid = chat.uid, archived = true}, function() s.confirm = nil; toast(s, "success", i18n.t("panel.archived.toast_archived", "Archived"), i18n.t("panel.archived.toast_archived_body", "Restore it from Settings → Archived chats.")) end) end
	end
end
local function chat_action(s: any, act: string, chat: any)
	if act == "resume" then resume(s, chat)
	elseif act == "preview" then toggle_preview(s, chat)
	elseif act == "copy-resume-command" then copy(s, chat.resume and chat.resume.command or "", i18n.t("panel.resume.what_resume_command", "resume command"))
	elseif act == "copy-chat-id" then copy(s, chat.id or chat.uid, i18n.t("panel.resume.what_chat_id", "chat ID"))
	elseif act == "mark-unread" or act == "mark-read" then
		mutate(s, {op = "chat-update", uid = chat.uid, unread = act == "mark-unread"})
	elseif act == "pin" or act == "unpin" then
		mutate(s, {op = "chat-update", uid = chat.uid, pinned = act == "pin"}, function() toast(s, "success", if act == "pin" then i18n.t("panel.pin.pinned", "Pinned") else i18n.t("panel.pin.unpinned", "Unpinned")) end)
	elseif act == "archive" or act == "restore" then
		mutate(s, {op = "chat-update", uid = chat.uid, archived = act == "archive"}, function()
			if act == "archive" then toast(s, "success", i18n.t("panel.archived.toast_archived", "Archived"), i18n.t("panel.archived.toast_archived_body", "Restore it from Settings → Archived chats.")) else toast(s, "success", i18n.t("panel.archived.restored", "Restored")) end
		end)
	elseif act == "move-to-project…" then move_picker(s, chat)
	elseif act == "delete-permanently…" then confirm_delete(s, chat) end
end
local function row_action(s: any, act: string, key: string)
	if act == "search-options" or act == "panel-options" then open_menu(s, ""); return end
	local row = s.rows[key]
	if not row then return end
	s.menu = nil
	if row.kind == "session" then
		if act == "open-pr" then
			local pr = sv.pr_for_chat(s.prs, row.ref)
			if pr and pr.url then s.cx:open(pr.url) end
			return
		end
		chat_action(s, act, row.ref); return
	end
	if row.kind == "live" then
		if act == "live-focus" then action(s, "focus-live", tostring(row.ref.pane))
		elseif act == "mark-unread" then open_live(s, "unread", row.ref)
		elseif act == "live-copy-cwd" then copy(s, row.ref.cwd or "", i18n.t("panel.resume.what_folder", "folder")) end
		return
	end
	if row.kind == "pr" then
		if act == "open-pr" then action(s, "open-pr", fmt.pct(row.ref.pr.url or ""))
		elseif act == "copy-pr" then copy(s, row.ref.pr.url or "", i18n.t("panel.resume.what_pr_url", "PR URL")) end
		return
	end
	if row.kind ~= "project" then return end
	local p = row.ref
	if act == "new-chat-anywhere" then action(s, act, nil)
	elseif act == "new-chat" or act == "new-chat-with…" then new_chat(s, key, act == "new-chat-with…")
	elseif act == "edit-project…" then open_editor(s, p)
	elseif act == "save-as-project…" then
		if s.view == "discovered" and type(p.host) == "string" and p.host ~= "" and type(p.root) == "string" and p.root ~= "" then
			open_editor(s, {name = project_name(p), folders = {"ssh://" .. p.host .. p.root}})
		else
			open_editor(s, {name = project_name(p), folders = {p.root}})
		end
	elseif act == "ignore-source-folder…" and s.view == "discovered" and (p.root or "") ~= "" then confirm_ignore(s, p)
	elseif act == "rematch-chats…" and s.view == "mine" then confirm_rematch_chats(s, p)
	elseif act == "remove-project…" then confirm_remove(s, p) end
end
action = function(s: any, act: string, value: string?)
	if act == "dismiss-error" then s.error = nil; return end
	if act == "toggle-section" then
		local key = fmt.unpct(value or "")
		if key ~= "" then
			s.collapsed = s.collapsed or {}
			s.collapsed[key] = not s.collapsed[key]
			remember_collapsed(s.collapsed)
			rebuild(s)
			s.cx:render()
		end
		return
	end
	if act == "preview-close" then close_preview(s); return end
	if act == "focus-live" then
		local pane = tonumber(value or "")
		for _, row in s.live or {} do
			if row.pane == pane then open_live(s, "focus", row); break end
		end
		return
	end
	if act == "open-pr" then
		local url = fmt.unpct(value or "")
		if string.match(url, "^https?://") then s.cx:open(url) end
		return
	end
	if act == "copy-pr" then
		copy(s, fmt.unpct(value or ""), i18n.t("panel.resume.what_pr_url", "PR URL"))
		return
	end
	if act == "pr-refresh" then
		s.settings_focus = "prs"
		fetch_prs(s, true)
		return
	end
	if act == "remote-add" then
		open_remote_picker(s)
		return
	end
	if act == "new-chat-anywhere" then
		cancel_flow(s)
		open_new_chat_picker(s, false, if s.ctx_cwd ~= "" then s.ctx_cwd else nil)
		return
	end
	if act == "new-chat-launcher" or act == "open-chats" then
		local payload = {}
		if type(value) == "string" and value ~= "" then
			local ok, decoded = pcall(tern.json.decode, value)
			if ok and type(decoded) == "table" then payload = decoded end
		end
		cancel_flow(s)
		if act == "new-chat-launcher" then
			local suggested = if type(payload.cwd) == "string" and payload.cwd ~= "" then payload.cwd else s.ctx_cwd
			open_new_chat_picker(s, payload.choose == true, if suggested ~= "" then suggested else nil)
		else
			local chats = payload.chats
			if type(chats) ~= "table" then chats = s.live or {} end
			open_open_chats_picker(s, chats)
		end
		return
	end
	if act == "remote-sync-all" then
		s.settings_focus = "remote-sync"
		sync_remotes(s)
		fetch_remote_status(s)
		return
	end
	if act == "remote-sync" then
		local host = fmt.unpct(value or "")
		if host ~= "" then
			s.settings_focus = "remote:" .. host
			sync_remotes(s, host)
			fetch_remote_status(s)
		end
		return
	end
	if act == "remote-forget" then
		local host = fmt.unpct(value or "")
		if host ~= "" then
			cancel_flow(s)
			s.confirm = {
				kind = "remote-forget", title = i18n.t("panel.remote.forget_title", "Forget remote host “{host}”?", { host = host }), host = host,
				body = {c.note(i18n.t("panel.remote.forget_body", "Removes this machine's mirror of the host's chats from the index. Nothing on the remote machine is deleted."))},
				buttons = {{id = "cancel", label = i18n.t("common.cancel", "Cancel")}, {id = "forget-remote", label = i18n.t("panel.remote.forget_btn", "Forget"), variant = "danger"}}, focus = 1,
			}
		end
		return
	end
	if act == "cancel-launch" then
		if not s.launch_pending then return end
		cancel_flow(s)
		toast(s, "info", i18n.t("panel.launch.cancelled", "New chat cancelled"))
		return
	end
	if act == "keyboard" or act == "keyconfig" then
		s.settings_focus = act
		s.cx:open("tern-projects://" .. act .. "?")
		return
	elseif act == "shortcut-copy" and type(value) == "string" and string.match(value, "^[a-z%-]+$") then
		s.settings_focus = "shortcut-" .. value
		copy(s, "plugin.tern-projects." .. value, i18n.t("panel.resume.what_shortcut_id", "shortcut action ID"))
		return
	end
	-- Plugin updates do not depend on the Rust backend or its mutation state.
	if act == "update-review" then
		change_mode(s, "settings"); s.settings_focus = "update-install"; return
	elseif act == "update-copy" then
		s.settings_focus = "update-copy"
		copy(s, updates.get().command, i18n.t("panel.resume.what_update_command", "update command"))
		return
	elseif act == "update-auto-install" and (value == "off" or (value == nil and updates.get().auto_install)) then
		s.settings_focus = "update-auto-install"
		updates.set_auto_install(false)
		return
	elseif act == "update-check" or act == "update-auto" or act == "update-auto-install" or act == "update-install" then
		local snapshot = updates.get()
		if update_busy(snapshot) then return end
		if act == "update-check" then s.settings_focus = "update-check"; updates.check()
		elseif act == "update-install" then s.settings_focus = "update-install"; confirm_update(s)
		elseif act == "update-auto" then
			s.settings_focus = "update-auto"
			if value == nil or value == "on" or value == "off" then
				updates.set_automatic(if value == nil then not snapshot.automatic else value == "on")
			end
		elseif act == "update-auto-install" then
			s.settings_focus = "update-auto-install"
			if not snapshot.automatic then return end
			if (value == "on" or value == nil) and not snapshot.auto_install then
				confirm_auto_install(s)
			end
		end
		return
	end
	if s.busy then return end
	if act == "editor" then local a, v = string.match(fmt.unpct(value or ""), "^([^=]+)=(.*)$"); editor_intent(s, a or fmt.unpct(value or ""), v); return end
	if act == "mode" then change_mode(s, value or "projects")
	elseif act == "view" then
		if value == s.view then return end
		-- The other view's groups have a different shape; never render them under the new view.
		cancel_flow(s); s.view = value; s.projects = {}; s.page = 0; s.sel = nil; s.loaded = false; rebuild(s); reload(s)
	elseif act == "recent" then
		local filter = if value == "folder" then "folder" else "all"
		if filter == s.recent_filter then return end
		s.recent_filter = filter
		remember_filter(filter)
		reload(s)
		-- The toggle lives in the Recents header: follow it instead of jumping to the list top.
		reveal_recents(s)
	elseif act == "create" then open_editor(s, nil)
	elseif act == "refresh" then refresh(s)
	elseif act == "reload" then reload(s)
	elseif act == "search-options" or act == "panel-options" then open_menu(s, "")
	elseif act == "scope" then s.scope = value; s.search_cwd = nil; s.offset = 0; s.page = 0; reload(s)
	elseif act == "sort" then
		if s.query.text == "" then return end
		s.sort = value or (if s.sort == "updated" then "relevance" else "updated"); s.offset = 0; reload(s)
	elseif act == "filter" then filter_picker(s)
	elseif act == "filter-project" then
		s.project_id = if value ~= "all" then value else nil; s.project_label = nil; s.search_cwd = nil
		if s.project_id then
			s.scope = "all"
			for _, p in s.project_list or {} do if tostring(p.id) == s.project_id then s.project_label = p.name end end
		end
		s.offset = 0; reload(s)
	elseif act == "page" then s.page = math.max(0, s.page + (if value == "next" then 1 else -1))
	elseif act == "search-page" then
		if s.loading or (value == "next" and s.offset + SEARCH_PAGE >= s.total) or (value ~= "next" and s.offset == 0) then return end
		s.offset = math.max(0, s.offset + (if value == "next" then SEARCH_PAGE else -SEARCH_PAGE))
		s.sel = nil; s.search_edge = if value == "next" then "first" else "last"; reload(s)
	elseif act == "clear-query" then tf.set(s.query, ""); s.query_all = false; search_changed(s)
	elseif act == "activate" then activate(s, fmt.unpct(value or ""))
	elseif act == "actions" then open_menu(s, if value then fmt.unpct(value) else nil)
	elseif act == "new-chat" or act == "new-chat-with…" then new_chat(s, if value then fmt.unpct(value) else nil, act == "new-chat-with…")
	elseif act == "default-picker" then s.settings_focus = "default"; harness_picker(s, "default")
	elseif act == "custom-commands" then s.settings_focus = "custom-commands"; custom_commands_picker(s)
	elseif PLACEMENT_KEYS[act] then
		s.settings_focus = act
		local placement = chat_placement(act)
		open_picker(s, {kind = act, title = if act == "resume-placement" then i18n.t("panel.picker.placement_resume_title", "Resume chats in") else i18n.t("panel.picker.placement_new_title", "Open new chats in"), state = "ready", items = placement_items(), current = {placement}, selected = placement,
			actions = {{id = "close", label = i18n.t("common.cancel", "Cancel")}, {id = "choose", label = i18n.t("common.select", "Select"), keys = {"enter"}, primary = true}}})
	elseif act == "icon-style" then
		s.settings_focus = "icons"
		local style = value or (if s.settings.icon_style == "monochrome" then "color" else "monochrome")
		if style ~= s.settings.icon_style then
			local previous = s.settings.icon_style
			s.settings.icon_style = style
			mutate(s, {op = "settings-update", icon_style = style}, nil, function() s.settings.icon_style = previous end)
		end
	elseif act == "archived" then s.settings_focus = "archived"; archived_picker(s)
	elseif act == "ignored" then s.settings_focus = "ignored"; ignored_picker(s)
	elseif act == "resume" or act == "preview" or act == "copy-resume-command" or act == "copy-chat-id" then
		-- Native menus name the clicked row; the dock and shortcuts act on the selection.
		local key = if value then fmt.unpct(value) else (s.sel or "")
		-- A preview follows the selection, so previewing a clicked row selects it.
		if act == "preview" and s.rows[key] then s.sel = key end
		local chat = find_chat(s, key)
		if chat then chat_action(s, act, chat) end
	elseif act == "edit-selected" then
		local row = s.rows[s.sel or ""]
		if row and row.kind == "project" then row_action(s, if s.view == "mine" then "edit-project…" else "save-as-project…", s.sel) end
	elseif value and s.rows[fmt.unpct(value)] then
		row_action(s, act, fmt.unpct(value))
	end
end
local function menu_activate(s: any, id: string)
	local m = s.menu
	if not m then return end
	if id == "search-options" or id == "panel-options" then
		open_menu(s, "")
		return
	end
	if m.target then row_action(s, id, m.target); return end
	s.menu = nil
	local act, value = string.match(id, "^([^=]+)=(.*)$")
	action(s, act or id, value)
end

-- Keyboard -------------------------------------------------------------------------------------

local function nav(s: any, dir: number)
	if s.loading and s.mode == "search" then return end
	local idx = table.find(s.order, s.sel) or (if dir < 0 then #s.order + 1 else 0)
	idx += dir
	while idx >= 1 and idx <= #s.order do
		if navigable(s.rows[s.order[idx]]) then s.sel = s.order[idx]; s.page = math.floor((idx - 1) / PAGE); return end
		idx += dir
	end
	if s.mode == "search" and s.sel then action(s, "search-page", if dir > 0 then "next" else "prev") end
end
local function settings_key(s: any, k: Key): boolean
	local name = k.name
	local idx = table.find(SETTINGS, s.settings_focus) or 0
	if name == "up" or name == "down" then
		idx = if idx == 0 then (if name == "up" then #SETTINGS else 1) else math.clamp(idx + (if name == "up" then -1 else 1), 1, #SETTINGS)
		s.settings_focus = SETTINGS[idx]
		return true
	end
	local f = s.settings_focus
	if f == "icons" and (name == "left" or name == "right") then action(s, "icon-style", if name == "left" then "color" else "monochrome"); return true end
	if f == "update-auto" and (name == "left" or name == "right") then action(s, "update-auto", if name == "left" then "on" else "off"); return true end
	if f == "update-auto-install" and (name == "left" or name == "right") then action(s, "update-auto-install", if name == "left" then "on" else "off"); return true end
	if (name == "enter" or name == "space") and f then
		if f == "default" then action(s, "default-picker", nil)
		elseif f == "custom-commands" then action(s, "custom-commands", nil)
		elseif PLACEMENT_KEYS[f] then action(s, f, nil)
		elseif f == "icons" then action(s, "icon-style", nil)
		elseif f == "archived" then action(s, "archived", nil)
		elseif f == "ignored" then action(s, "ignored", nil)
		elseif f == "refresh" then refresh(s)
		elseif f == "update-auto" or f == "update-auto-install" or f == "update-check" or f == "update-install" or f == "update-copy" or f == "keyboard" or f == "keyconfig" then action(s, f, nil)
		elseif string.sub(f, 1, 9) == "shortcut-" then action(s, "shortcut-copy", string.sub(f, 10)) end
		return true
	end
	return false
end
local function menu_key(s: any, k: Key): boolean
	local m = s.menu
	local items = {}
	for _, id in m.ids do if id ~= "-" then table.insert(items, id) end end
	local idx = table.find(items, m.selected) or 1
	if k.name == "escape" then s.menu = nil
	elseif k.name == "up" or k.name == "down" then m.selected = items[math.clamp(idx + (if k.name == "up" then -1 else 1), 1, #items)]
	elseif k.name == "home" then m.selected = items[1]
	elseif k.name == "end" then m.selected = items[#items]
	elseif k.name == "enter" or k.name == "space" then menu_activate(s, m.selected) end
	return true
end
local function confirm_key(s: any, k: Key): boolean
	local conf = s.confirm
	local n = #conf.buttons
	if k.name == "escape" then confirm_action(s, "cancel")
	elseif k.name == "tab" or k.name == "left" or k.name == "right" then
		local dir = if k.name == "left" or (k.name == "tab" and k.shift) then -1 else 1
		conf.focus = (conf.focus - 1 + dir) % n + 1
	elseif k.name == "enter" or k.name == "space" then
		local b = conf.buttons[conf.focus]
		if b then confirm_action(s, b.id) end
	end
	return true
end

-- Views ------------------------------------------------------------------------------------------

local function harness_icon(s: any, agent: string): any
	return ui.node("icon", {name = fmt.agent_icon(agent), tone = fmt.agent_tone(agent, s.settings.icon_style), title = fmt.agent_label(agent)})
end
local function nav_view(s: any, narrow: boolean): any
	local tabs = {{id = "projects", label = i18n.t("panel.nav.projects", "Projects"), icon = "folder", title = i18n.t("panel.nav.projects_title", "Projects (Tab)")}}
	if s.workspaces.available then table.insert(tabs, {id = "workspaces", label = i18n.t("panel.nav.workspaces", "Workspaces"), icon = "branch", title = i18n.t("panel.nav.workspaces_title", "OVNFS Workspaces (Tab)")}) end
	table.insert(tabs, {id = "search", label = i18n.t("panel.nav.search", "Search"), icon = "search", title = i18n.t("panel.nav.search_title", "Search chats (/)")})
	table.insert(tabs, {id = "settings", label = i18n.t("panel.nav.settings", "Settings"), icon = "gear", title = i18n.t("panel.nav.settings", "Settings")})
	return ui.el("div", {key = "nav", class = "tp-top"}, {
		c.seg(tabs, s.mode, "mode", {class = "tp-nav", icons_only = narrow}),
	})
end
local function launch_hint(s: any): string
	local row = s.rows[s.sel or ""]
	if row and row.parent then row = s.rows[row.parent] end
	if row and row.kind == "project" then return i18n.t("panel.bar.new_chat_in", "New chat in {target}", { target = project_name(row.ref) }) end
	if row and row.kind == "session" and row.ref.cwd and row.ref.cwd ~= "" then return i18n.t("panel.bar.new_chat_in", "New chat in {target}", { target = fmt.basename(row.ref.cwd) }) end
	if s.ctx_cwd ~= "" then return i18n.t("panel.bar.new_chat_in", "New chat in {target}", { target = fmt.path(s.ctx_cwd) }) end
	return i18n.t("panel.bar.new_chat", "New chat")
end
local function projects_bar(s: any, cols: number): any
	local kids: {any} = {
		c.seg({{id = "mine", label = if cols < 48 then i18n.t("panel.bar.mine_short", "Mine") else i18n.t("panel.bar.mine", "My projects"), title = i18n.t("panel.bar.mine_title", "Projects you created")}, {id = "discovered", label = if cols < 48 then i18n.t("panel.bar.discovered_short", "Found") else i18n.t("panel.bar.discovered", "Discovered"), title = i18n.t("panel.bar.discovered_title", "Folders found in your chat history")}}, s.view, "view", {size = "sm", key = "view"}),
		c.grow(),
	}
	if s.indexing then table.insert(kids, ui.el("span", {class = "tp-spin", title = i18n.t("panel.bar.indexing", "Indexing chat history…")}, {ui.node("spinner", {style = "ring"})})) end
	local shortcut = if tern.runtime.os == "macos" then "⇧⌘N" else "Ctrl+Alt+N"
	local chats_shortcut = if tern.runtime.os == "macos" then "⌥⌘O" else "Ctrl+Alt+O"
	if cols >= 48 then
		table.insert(kids, c.button(if cols >= 56 then launch_hint(s) else i18n.t("panel.bar.new_chat", "New chat"), "new-chat", {key = "new-chat", icon = "pen", size = "sm", title = launch_hint(s) .. " (" .. shortcut .. ")", disabled = s.launch_pending}))
	else
		table.insert(kids, c.icon_button("pen", "new-chat", launch_hint(s) .. " (" .. shortcut .. ")", {key = "new-chat", size = "sm", disabled = s.launch_pending}))
	end
	table.insert(kids, c.icon_button("activity", "open-chats", i18n.t("panel.bar.open_chats_title", "Open chats ({shortcut})", { shortcut = chats_shortcut }), {key = "open-chats", size = "sm"}))
	table.insert(kids, c.icon_button("redo", "refresh", if s.indexing then i18n.t("panel.bar.indexing", "Indexing chat history…") else i18n.t("panel.bar.refresh_title", "Refresh chat history (Ctrl+R)"), {key = "refresh", size = "sm", disabled = s.indexing}))
	return ui.el("div", {key = "bar", class = "tp-bar"}, kids)
end
local function search_bar(s: any): {any}
	local narrow = (s.cols or 44) < 48
	local field = ui.node("input", {
		key = "query",
		text = s.query.text,
		cursor = tf.utf16(s.query),
		anchor = if s.query_all then 0 else nil,
		placeholder = i18n.t("panel.bar.search_placeholder", "Search chat titles and messages"),
		aria = i18n.t("panel.bar.search_aria", "Search chats"),
		prompt = {ui.span("\u{f002}", "icon")},
		role = "tern-projects.search-field",
	})
	local scopes = c.seg({
		{id = "workspace", label = if narrow then i18n.t("panel.scope.worktree_short", "Tree") else i18n.t("panel.scope.worktree", "Worktree"), title = i18n.t("panel.scope.worktree_title", "Chats started in {path}", { path = fmt.path(s.search_cwd or s.ctx_cwd) })},
		{id = "repository", label = if narrow then i18n.t("panel.scope.repo_short", "Repo") else i18n.t("panel.scope.repository", "Repository"), title = i18n.t("panel.scope.repo_title", "Chats in any worktree of the repository at {path}", { path = fmt.path(s.search_cwd or s.ctx_cwd) })},
		{id = "all", label = if narrow then i18n.t("panel.scope.all_short", "All") else i18n.t("panel.scope.all_chats", "All chats"), title = i18n.t("panel.scope.all_title", "Every indexed chat")},
	}, s.scope, "scope", {size = "sm", key = "scopes", class = "fill"})
	local filter_label = if s.project_id then (s.project_label or i18n.t("panel.scope.project_fallback", "Project")) else i18n.t("panel.bar.all_projects", "All projects")
	local filter = c.button(filter_label, "filter", {key = "filter", variant = if s.project_id then nil else "ghost", size = "xs", icon = if s.project_id then "funnel" else "layers", trailing = "chev", pressed = s.project_id ~= nil, title = i18n.t("panel.bar.filter_by_project", "Filter by project")})
	local count = if s.loading and not s.loaded then i18n.t("panel.bar.searching", "Searching…") else i18n.plural("panel.bar.chat_count", s.total, "{count} chat", "{count} chats")
	local caption = scope_label(s) .. " · " .. count
	local caption_kids: {any} = {ui.node("text", {text = caption, truncate = "end", grow = 1, title = caption, role = "tern-projects.caption"})}
	if s.loading and s.loaded then table.insert(caption_kids, ui.el("span", {class = "tp-spin"}, {ui.node("spinner", {style = "ring"})})) end
	local controls: {any} = {filter}
	if s.project_id then table.insert(controls, c.icon_button("x", "filter-project=all", i18n.t("panel.section.clear_project_filter", "Clear project filter"), {variant = "ghost", size = "xs"})) end
	table.insert(controls, c.grow())
	table.insert(controls, c.button(if s.sort == "updated" or s.query.text == "" then i18n.t("panel.bar.sort_newest", "Newest") else i18n.t("panel.bar.sort_best", "Best match"), "sort", {key = "sort", size = "xs", variant = "ghost", trailing = "chev", disabled = s.query.text == "", title = i18n.t("panel.bar.sort_title", "Search result order")}))
	table.insert(controls, c.icon_button("more", "search-options", i18n.t("panel.bar.search_options_title", "Search options (⇧F10)"), {variant = "ghost", size = "xs"}))
	return {
		ui.el("div", {key = "searchbox", class = "tp-searchbox"}, {field}),
		ui.el("div", {key = "scopebar", class = "tp-bar"}, {scopes}),
		ui.el("div", {key = "caption", class = "tp-caption"}, caption_kids),
		ui.el("div", {key = "search-controls", class = "tp-bar"}, controls),
	}
end
-- Recents scope: This folder (default; chats started where Search's Worktree scope looks) or All chats.
local function recent_filter_seg(s: any): any
	return c.seg({
		{id = "folder", label = i18n.t("panel.bar.this_folder", "This folder"), title = i18n.t("panel.bar.this_folder_title", "Recent chats started in {path}", { path = fmt.path(s.ctx_cwd) })},
		{id = "all", label = i18n.t("panel.bar.all", "All"), title = i18n.t("panel.bar.all_title", "Recent chats from every folder")},
	}, s.recent_filter, "recent", {size = "sm", key = "recent-filter"})
end
local function list_view(s: any): any
	local items = {}
	local rendered: {[string]: boolean} = {}
	local names: {[string]: number} = {}
	for _, p in s.projects do local name = string.lower(project_name(p)); names[name] = (names[name] or 0) + 1 end
	local first, last = s.page * PAGE + 1, math.min(#s.order, (s.page + 1) * PAGE)
	for i = first, last do
		local key = s.order[i]
		local row = s.rows[key]
		local r = row.ref
		if row.kind == "card" or row.kind == "cardbtn" then
			local card_key = if row.kind == "card" then key else row.parent :: string
			if not rendered[card_key] then
				rendered[card_key] = true
				local cref = s.rows[card_key].ref
				local buttons = {}
				for _, b in cref.buttons or {} do
					table.insert(buttons, c.button(b.label, b.act, {key = b.row, variant = b.variant, size = "sm", icon = b.icon, focused = s.sel == b.row}))
				end
				table.insert(items, c.empty(card_key, cref.icon, cref.title, cref.body, buttons))
			end
		elseif row.kind == "header" then
			local extra = if key == "h:projects" then c.icon_button("plus", "create", i18n.t("panel.section.create_project", "Create project"), {variant = "ghost", size = "xs", key = "create"})
				elseif key == "h:recent" then recent_filter_seg(s) else nil
			table.insert(items, c.header(key, r.label, r.value, extra, {collapsed = r.collapsed == true, act = "toggle-section=" .. fmt.pct(key)}))
		else
			local props: any = {key = key}
			local child = row.parent ~= nil
			if row.kind == "session" then
				props.icon = fmt.agent_icon(r.agent or "")
				props.tone = fmt.agent_tone(r.agent, s.settings.icon_style)
				props.label = r.title or r.uid
				props.value = if r.pinned then {ui.span("\u{f08d} ", "icon"), ui.span(fmt.age(r.updated_ms or 0), "muted")} else fmt.age(r.updated_ms or 0)
				if r.unread then
					local label = ui.span(i18n.t("state.unread", "Unread") .. " · ", "accent strong")
					if type(props.value) == "table" then table.insert(props.value, 1, label)
					else props.value = {label, ui.span(props.value, "muted")} end
				end
				local pr = sv.pr_for_chat(s.prs, r)
				local host = if type(r.host) == "string" then r.host else ""
				props.title = fmt.agent_label(r.agent or "") .. " · " .. fmt.path(r.cwd or "") .. (if host ~= "" then " · @" .. host else "") .. (if pr then " · PR #" .. tostring(pr.number) .. " " .. (pr.title or "") else "") .. (if r.pinned then i18n.t("panel.rows.pinned_suffix", " · Pinned") else "")
				local snippet = s.mode == "search" and s.query.text ~= "" and type(r.snippet) == "string" and r.snippet ~= ""
				if snippet then
					local spans = fmt.snippet_spans(r.snippet, r.title)
					if pr then table.insert(spans, ui.span(" ")); table.insert(spans, sv.pr_span(pr)) end
					props.detail = spans
					props.role = "tern-projects.result"
				else
					-- Folder, then the remote host (after a ·), then the PR chip; the folder truncates first.
					local parts: {any} = {}
					if not child and s.mode ~= "search" then
						local label = if type(r.project_label) == "string" and r.project_label ~= "" then r.project_label else fmt.basename(r.cwd or "")
						if label ~= "" then table.insert(parts, ui.span(label, "muted")) end
					end
					local host_span = sv.host_span(host)
					if host_span then
						if #parts > 0 then table.insert(parts, ui.span(" · ", "dim")) end
						table.insert(parts, host_span)
					end
					if pr then
						if #parts > 0 then table.insert(parts, ui.span(" · ", "dim")) end
						table.insert(parts, sv.pr_span(pr))
					end
					if #parts > 0 then props.detail = parts end
					props.role = if child then "tern-projects.child" else "tern-projects.chat"
				end
				-- Single click selects; double-click sends activate (and Enter activates the selection),
				-- opening or resuming the chat. No click action, so select is not replaced.
				props.actions = {menu = native_menu(s, key)}
			elseif row.kind == "live" then
				local st = sv.live_state(r, os.time())
				local agent, fallback_icon, fallback_tone = sv.row_agent(r)
				props.icon = if agent then fmt.agent_icon(agent) else fallback_icon
				-- Open chat rows stay colorful by harness (or a stable palette) even in monochrome icon mode.
				props.tone = if agent then fmt.agent_tone(agent, "color") or fallback_tone else fallback_tone
				local name = if type(r.title) == "string" and r.title ~= "" then r.title else fmt.basename(r.cwd or i18n.t("agent.fallback", "Agent"))
				props.label = if r.unread then {ui.span(name, "strong")} else name
				local status = ui.span(st.text, st.tone .. " mono")
				if r.state == "working" then status.fx = "shimmer" end
				props.value = {status}
				local parts: {any} = {}
				local where = fmt.basename(r.cwd or "")
				if where ~= "" then table.insert(parts, ui.span(where, "strong")) end
				if type(r.model) == "string" and r.model ~= "" then
					if #parts > 0 then table.insert(parts, ui.span(" · ", "dim")) end
					table.insert(parts, ui.span(r.model, "muted"))
				end
				if r.focused then
					if #parts > 0 then table.insert(parts, ui.span(" · ", "dim")) end
					table.insert(parts, ui.span(i18n.t("state.current", "current"), "accent"))
				end
				if #parts > 0 then props.detail = parts end
				props.title = (r.title or "") .. " · " .. fmt.path(r.cwd or "") .. " · " .. st.text .. (if r.focused then " · " .. i18n.t("state.current_title", "Current") else "")
				props.role = if r.focused then "tern-projects.live-current" else "tern-projects.live"
				props.actions = {click = "focus-live=" .. tostring(r.pane), dblclick = "ignore", menu = native_menu(s, key)}
			elseif row.kind == "pr" then
				local pr = r.pr
				props.icon = "merge"
				props.tone = sv.pr_icon_tone(pr)
				props.label = "#" .. tostring(pr.number) .. " " .. (pr.title or "")
				props.value = if pr.updated_ms then fmt.age(pr.updated_ms) else nil
				local parts: {any} = {}
				if type(pr.branch) == "string" and pr.branch ~= "" then table.insert(parts, ui.span(pr.branch, "muted")) end
				local state = if pr.draft and (pr.state or "OPEN") == "OPEN" then i18n.t("pr.draft_title", "Draft") elseif pr.state == "MERGED" then i18n.t("pr.merged_title", "Merged") elseif pr.state == "CLOSED" then i18n.t("pr.closed_title", "Closed") elseif pr.review == "APPROVED" then i18n.t("pr.approved", "Approved") elseif pr.review == "CHANGES_REQUESTED" then i18n.t("pr.changes_requested", "Changes requested") elseif pr.review == "REVIEW_REQUIRED" then i18n.t("pr.review_required", "Review required") else nil
				if state then
					if #parts > 0 then table.insert(parts, ui.span(" · ", "dim")) end
					table.insert(parts, ui.span(state, if pr.review == "CHANGES_REQUESTED" then "error" else "muted"))
				end
				if #parts > 0 then props.detail = parts end
				props.title = pr.title or ("PR #" .. tostring(pr.number))
				props.role = "tern-projects.pr"
				props.actions = {click = "open-pr=" .. fmt.pct(pr.url or ""), dblclick = "ignore", menu = native_menu(s, key)}
			elseif row.kind == "prmore" then
				props.icon = "merge"; props.label = i18n.t("panel.rows.more_prs", "+{count} more pull requests", { count = r.count }); props.role = "tern-projects.more"
				props.actions = {click = "activate=" .. fmt.pct(key)}
			elseif row.kind == "project" then
				local open = s.expanded[key] == true
				local remote_host = if s.view ~= "mine" and type(r.host) == "string" then r.host else ""
				props.icon = if s.view == "mine" then (r.icon or "folder") elseif remote_host ~= "" then "server" else (if open then "folder-open" else "folder")
				props.label = project_name(r)
				props.value = if (r.count or 0) > 0 then tostring(r.count) else nil
				local collision = (names[string.lower(project_name(r))] or 0) > 1
				local folders = if s.view == "mine" then (r.folders or {}) else {r.root or ""}
				local pr = sv.repo_current_pr(s.prs, folders)
				local folder_detail = nil
				if s.view == "mine" then
					local function slug(name: string): string return string.gsub(string.lower(name), "[%s_%-]+", "") end
					local locals = project_local_folders(r)
					local remote_n = #folders - #locals
					local base = if collision and locals[1] then fmt.path(locals[1]) elseif #folders > 1 then i18n.plural("panel.rows.folder_count", #folders, "{count} folder", "{count} folders") elseif locals[1] and slug(fmt.basename(locals[1])) ~= slug(project_name(r)) then fmt.basename(locals[1]) else nil
					if base == nil and remote_n > 0 then base = i18n.plural("panel.rows.folder_count", #folders, "{count} folder", "{count} folders") end
					if base and remote_n > 0 then base ..= i18n.t("panel.rows.remote_count", " · {count} remote", { count = remote_n }) end
					folder_detail = base
				elseif remote_host ~= "" then
					folder_detail = r.root
				elseif collision then
					folder_detail = fmt.path(string.match(r.root or "", "^(.*)[/\\][^/\\]+[/\\]?$") or r.root or "")
				end
				if remote_host ~= "" or pr then
					local spans: {any} = {}
					if remote_host ~= "" then table.insert(spans, sv.host_span(remote_host)) end
					if pr then
						if #spans > 0 then table.insert(spans, ui.span(" · ", "dim")) end
						table.insert(spans, sv.pr_span(pr))
					end
					if folder_detail then table.insert(spans, ui.span(" · ", "dim")); table.insert(spans, ui.span(folder_detail, "muted")) end
					props.detail = spans
				else
					props.detail = folder_detail
				end
				local title_text = fmt.path(r.root or "")
				if s.view == "mine" then
					local lines = {}
					for _, f in r.folders or {} do table.insert(lines, if is_remote_folder(f) then remote_folder_label(f) else fmt.path(f)) end
					title_text = table.concat(lines, "\n")
				elseif remote_host ~= "" then
					title_text = "@" .. remote_host .. " · " .. tostring(r.root)
				end
				props.title = title_text
				props.role = if open then "tern-projects.project-open" else "tern-projects.project"
				props.actions = {click = "activate=" .. fmt.pct(key), dblclick = "ignore", menu = native_menu(s, key)}
			elseif row.kind == "more" then
				props.icon = "chev"; props.label = i18n.t("panel.rows.show_more", "Show {count} more", { count = r.count }); props.role = "tern-projects.more"
				props.actions = {click = "activate=" .. fmt.pct(key)}
			elseif row.kind == "fewer" then
				props.icon = "chev"; props.label = i18n.t("panel.rows.show_fewer", "Show fewer"); props.role = "tern-projects.more"
				props.actions = {click = "activate=" .. fmt.pct(key)}
			elseif row.kind == "start" then
				props.icon = "pen"; props.label = i18n.t("panel.rows.start_chat_in", "Start a chat in {name}", { name = project_name(r) }); props.role = "tern-projects.more"
				props.actions = {click = "activate=" .. fmt.pct(key)}
			elseif row.kind == "older" then
				props.icon = "search"; props.label = i18n.t("panel.rows.search_all_in", "Search all {count} chats in {name}", { count = r.count or 0, name = project_name(r) }); props.role = "tern-projects.more"
				props.actions = {click = "activate=" .. fmt.pct(key)}
			elseif row.kind == "note" then
				props.label = r.label; props.disabled = true; props.role = if child then "tern-projects.child-note" else "tern-projects.note"
			end
			table.insert(items, ui.node("item", props))
		end
	end
	local sel_row = s.rows[s.sel or ""]
	-- `reveal` drops the selection for one frame: the list scrolls a row into view only when `selected` changes.
	local selected = if sel_row and sel_row.kind ~= "cardbtn" and not (s.preview and s.preview.reveal) then "main.rows." .. s.sel else nil
	local empty = if not s.loaded then {ui.span(if s.mode == "search" then i18n.t("panel.bar.searching", "Searching…") else i18n.t("panel.section.loading_chats", "Loading chats…"), "muted")} else nil
	return ui.node("list", {key = "rows", role = "tern-projects.rows", max = 1, selected = selected, empty = empty}, items)
end
local function pager(s: any): any?
	if s.mode == "search" then
		if s.total <= SEARCH_PAGE then return nil end
		local from, to = s.offset + 1, math.min(s.total, s.offset + #s.results)
		return ui.el("div", {key = "pager", class = "tp-pager"}, {
			c.icon_button("chev-r", "search-page=prev", i18n.t("common.previous_page", "Previous page"), {variant = "ghost", size = "xs", class = "flip", disabled = s.loading or s.offset == 0}),
			ui.el("span", {class = "tp-pager-t", text = i18n.t("panel.rows.pager_range", "{from}–{to} of {total}", { from = from, to = to, total = s.total })}),
			c.icon_button("chev-r", "search-page=next", i18n.t("common.next_page", "Next page"), {variant = "ghost", size = "xs", disabled = s.loading or s.offset + SEARCH_PAGE >= s.total}),
		})
	end
	if #s.order <= PAGE then return nil end
	local pages = math.ceil(#s.order / PAGE)
	return ui.el("div", {key = "pager", class = "tp-pager"}, {
		c.icon_button("chev-r", "page=prev", i18n.t("common.previous_page", "Previous page"), {variant = "ghost", size = "xs", class = "flip", disabled = s.page == 0}),
		ui.el("span", {class = "tp-pager-t", text = i18n.t("panel.rows.pager_page", "Page {page} of {pages}", { page = s.page + 1, pages = pages })}),
		c.icon_button("chev-r", "page=next", i18n.t("common.next_page", "Next page"), {variant = "ghost", size = "xs", disabled = s.page + 1 >= pages}),
	})
end
local function setting_row(key: string, focused: boolean, label: string, desc: string, control: any): any
	return ui.el("div", {key = key, class = "tp-set" .. (if focused then " kfocus" else "")}, {
		ui.el("div", {class = "tp-set-l"}, {ui.el("div", {class = "tp-set-t", text = label}), ui.el("div", {class = "tp-set-d", text = desc})}),
		ui.el("div", {class = "tp-set-c"}, {control}),
	})
end
local function updates_view(s: any): any
	local snapshot = s.update_snapshot
	local f, busy = s.settings_focus, update_busy(snapshot)
	local labels = {
		idle = i18n.t("panel.updates.status_idle", "Not checked yet"), checking = i18n.t("panel.updates.status_checking", "Checking for updates…"), current = i18n.t("panel.updates.status_current", "Up to date"),
		available = i18n.t("panel.updates.status_available", "Update available"), installing = i18n.t("panel.updates.status_installing", "Installing update…"), updated = i18n.t("panel.updates.status_updated", "Update installed"), error = i18n.t("panel.updates.status_error", "Update failed"),
	}
	local descriptions = {
		idle = i18n.t("panel.updates.desc_idle", "Check the official GitHub main branch for a newer version."),
		checking = i18n.t("panel.updates.desc_checking", "Contacting the official GitHub repository."),
		current = i18n.t("panel.updates.desc_current", "The installed version is current."),
		available = i18n.t("panel.updates.desc_available", "Review and confirm before replacing installed plugin files."),
		installing = i18n.t("panel.updates.desc_installing", "Replacing installed files and reloading the plugin. Please wait."),
		updated = i18n.t("panel.updates.desc_updated", "The new plugin version is installed."),
		error = i18n.t("panel.updates.desc_error", "Check again, or copy the update command to run in your terminal."),
	}
	local automatic = if snapshot.automatic then "on" else "off"
	local on_label, off_label = i18n.t("common.on", "On"), i18n.t("common.off", "Off")
	local rows = {
		setting_row("update-version", false, i18n.t("panel.updates.installed_version", "Installed version"), i18n.t("panel.updates.installed_version_desc", "Projects plugin on this machine."), c.note(snapshot.current_version)),
		setting_row("update-latest", false, i18n.t("panel.updates.latest_version", "Latest version"), if snapshot.checked_at then i18n.t("panel.updates.checked_ago", "Checked {ago}", { ago = fmt.ago(snapshot.checked_at * 1000) }) else i18n.t("panel.updates.no_check_yet", "No completed check yet."),
			c.note(snapshot.latest_version or i18n.t("panel.updates.not_checked", "Not checked"))),
		setting_row("update-auto", f == "update-auto", i18n.t("panel.updates.automatic_checks", "Automatic checks"), i18n.t("panel.updates.automatic_checks_desc", "At startup and every 15 minutes."),
			if busy then c.button(if snapshot.automatic then on_label else off_label, nil, {size = "sm", disabled = true, focused = f == "update-auto"})
			else c.seg({{id = "on", label = on_label}, {id = "off", label = off_label}}, automatic, "update-auto", {size = "sm", focused = if f == "update-auto" then automatic else nil})),
		setting_row("update-auto-install", f == "update-auto-install", i18n.t("panel.updates.automatic_install", "Automatic installation"),
			if not snapshot.automatic then i18n.t("panel.updates.requires_auto_checks", "Requires automatic checks.") else i18n.t("panel.updates.automatic_install_desc", "Install new official versions without review. Off by default."),
			if not snapshot.auto_install and (busy or not snapshot.automatic) then c.button(off_label, nil, {size = "sm", disabled = true, focused = f == "update-auto-install"})
			else c.seg({{id = "on", label = on_label}, {id = "off", label = off_label}}, if snapshot.auto_install then "on" else "off", "update-auto-install", {size = "sm", focused = if f == "update-auto-install" then (if snapshot.auto_install then "on" else "off") else nil})),
		setting_row("update-check", f == "update-check", labels[snapshot.status], descriptions[snapshot.status],
			c.button(if snapshot.status == "checking" then i18n.t("panel.updates.checking_btn", "Checking…") else i18n.t("panel.updates.check_now", "Check now"), "update-check", {size = "sm", disabled = busy, focused = f == "update-check"})),
	}
	if snapshot.message then
		-- An available update only carries an error banner after a failed automatic installation.
		local failed = snapshot.status == "error" or (snapshot.status == "available" and (snapshot.auto_failed == true or string.find(snapshot.message, "^Automatic installation failed") ~= nil))
		table.insert(rows, c.banner("update-message", if failed then "error" else "info", if failed then "warn" else nil, snapshot.message))
	end
	table.insert(rows, setting_row("update-install", f == "update-install", i18n.t("panel.updates.install_btn", "Install update"),
		if snapshot.install_blocked then i18n.t("panel.updates.install_wait_deletion", "Wait for permanent chat deletion to finish.")
		elseif snapshot.status == "available" then i18n.t("panel.updates.install_review_desc", "Review the latest official plugin (last checked {version}).", { version = snapshot.latest_version })
		elseif snapshot.status == "installing" then i18n.t("panel.updates.install_in_progress_desc", "Installation is in progress.")
		else i18n.t("panel.updates.install_check_first", "Check for an available update first."),
		c.button(if snapshot.status == "installing" then i18n.t("panel.updates.installing_btn", "Installing…") else i18n.t("common.review_ellipsis", "Review…"), "update-install", {size = "sm", variant = "primary", disabled = snapshot.status ~= "available" or snapshot.install_blocked, focused = f == "update-install"})))
	table.insert(rows, setting_row("update-copy", f == "update-copy", i18n.t("panel.updates.terminal_update", "Terminal update"), i18n.t("panel.updates.terminal_update_desc", "Copy the manual reinstall command. Linked dev checkouts are not overwritten."),
		c.button(i18n.t("panel.updates.copy_command", "Copy command"), "update-copy", {size = "sm", icon = "copy", focused = f == "update-copy", title = snapshot.command})))
	return ui.el("div", {key = "updates", class = "tp-card"}, rows)
end
local function shortcut_keys(chords: {string}?): any
	if not chords then return c.note(i18n.t("common.loading", "Loading…")) end
	if #chords == 0 then return c.note(i18n.t("panel.settings.not_bound", "Not bound")) end
	local keys = {}
	for i, chord in chords do
		if i > 1 then table.insert(keys, ui.el("span", {text = i18n.t("common.or", "or"), class = "tp-note"})) end
		for j, step in string.split(chord, ">") do
			if j > 1 then table.insert(keys, ui.el("span", {text = i18n.t("common.then", "then"), class = "tp-note"})) end
			table.insert(keys, ui.node("kbd", {keys = string.split(step, "+")}))
		end
	end
	return ui.el("div", {class = "tp-shortcut-keys"}, keys)
end

local function remote_view(s: any): any
	local f = s.settings_focus
	local configured = configured_remote_hosts()
	local status_by_host: {[string]: any} = {}
	if type(s.remote_status) == "table" then
		for _, h in s.remote_status.hosts or {} do
			if type(h.host) == "string" then status_by_host[h.host] = h end
		end
	end
	local rows: {any} = {}
	for _, host in configured do
		local st = status_by_host[host]
		local desc
		if st and type(st.error) == "string" and st.error ~= "" then
			desc = fmt.error(st.error)
		elseif st and type(st.synced_ms) == "number" then
			desc = if type(st.sessions) == "number"
				then i18n.t("panel.remote.synced_detail", "Synced {ago} · {chats}", { ago = fmt.ago(st.synced_ms), chats = i18n.plural("panel.bar.chat_count", st.sessions, "{count} chat", "{count} chats") })
				else i18n.t("panel.remote.synced_ago", "Synced {ago}", { ago = fmt.ago(st.synced_ms) })
			if type(st.remote_home) == "string" and st.remote_home ~= "" then desc ..= " · " .. st.remote_home end
		else
			desc = i18n.t("panel.remote.not_synced_dot", "Not synced yet.")
		end
		table.insert(rows, setting_row("remote:" .. host, f == "remote:" .. host, host, desc, ui.el("div", {class = "tp-set-b"}, {
			c.button(if s.remote_syncing then i18n.t("panel.remote.syncing", "Syncing…") else i18n.t("panel.remote.sync", "Sync"), "remote-sync=" .. fmt.pct(host), {size = "sm", icon = "redo", disabled = s.remote_syncing}),
			c.icon_button("trash", "remote-forget=" .. fmt.pct(host), i18n.t("panel.remote.forget_title_btn", "Forget {host}", { host = host }), {size = "sm", variant = "ghost"}),
		})))
	end
	if #configured == 0 then
		table.insert(rows, ui.el("div", {class = "tp-set"}, {
			ui.el("div", {class = "tp-set-l"}, {
				ui.el("div", {class = "tp-set-t", text = i18n.t("panel.remote.empty_title", "No remote hosts")}),
				ui.el("div", {class = "tp-set-d", text = i18n.t("panel.remote.empty_body", "Add an SSH host to mirror its chat history and resume its chats over SSH.")}),
			}),
		}))
	end
	if s.remote_error then table.insert(rows, c.banner("remote-error", "error", "warn", s.remote_error)) end
	table.insert(rows, setting_row("remote-add", f == "remote-add", i18n.t("panel.remote.add_remote_host_label", "Add remote host…"), i18n.t("panel.remote.add_desc", "From ~/.ssh/config, Tailscale, or any user@host, IP or host:port you type."), c.button(i18n.t("common.add_ellipsis", "Add…"), "remote-add", {size = "sm", icon = "plus", focused = f == "remote-add"})))
	return ui.el("div", {class = "tp-card"}, rows)
end
local function prs_description(s: any): string
	if s.prs_loading then return i18n.t("panel.prs.loading_gh", "Loading pull requests from GitHub…") end
	if s.prs_error then return fmt.error(s.prs_error) end
	if s.prs_gh == "ok" then
		return if s.prs_at
			then i18n.t("panel.prs.showing_gh_updated", "Showing PR state from gh · updated {ago}", { ago = fmt.ago(s.prs_at * 1000) })
			else i18n.t("panel.prs.showing_gh", "Showing PR state from gh")
	elseif s.prs_gh == "missing" then
		return i18n.t("panel.prs.install_gh", "Install GitHub CLI (gh) to show pull requests on chats and projects.")
	elseif s.prs_gh == "unauthenticated" then
		return i18n.t("panel.prs.auth_gh", "Run gh auth login to show pull requests.")
	elseif s.prs_gh == "error" then
		return if type(s.prs_message) == "string" and s.prs_message ~= "" then s.prs_message else i18n.t("panel.prs.gh_failed", "gh failed. Check the GitHub CLI.")
	end
	return i18n.t("panel.prs.desc_default", "Checked when projects load; pull requests appear on chats and projects.")
end
local function settings_view(s: any): any
	local f = s.settings_focus
	local default = s.settings.default_harness
	local harness = if type(default) == "string" then harness_label(s, default) else i18n.t("panel.harness.ask_every_time", "Ask every time")
	local custom_list = custom_commands(s)
	local default_desc = i18n.t("panel.settings.default_desc", "Used when you start a new chat.")
	if type(default) == "string" and string.sub(default, 1, 7) == "custom:" then
		local c = custom_for_harness(s, default)
		if c and type(c.command) == "string" then default_desc = i18n.t("panel.settings.default_custom_desc", "Runs {command} for each new chat.", { command = c.command }) end
	elseif default == "terminal" then
		default_desc = i18n.t("panel.settings.default_terminal_desc", "Opens a shell in the folder; pick your own agent or profile.")
	end
	local index_desc = if s.indexing then i18n.t("panel.bar.indexing", "Indexing chat history…") elseif s.indexed_at then i18n.t("panel.settings.index_updated", "Updated {ago} · every 2 min", { ago = fmt.ago(s.indexed_at * 1000) }) else i18n.t("panel.settings.index_auto", "Updated automatically · every 2 min")
	local archived = s.archived_total
	local mod = if tern.runtime.os == "macos" then "cmd" else "ctrl"
	local global_keys = {}
	for _, sc in {
		{"projects", i18n.t("panel.settings.sc_projects", "Open Projects")}, {"search", i18n.t("panel.settings.sc_search", "Search everywhere")}, {"settings", i18n.t("panel.settings.sc_settings", "Projects Settings")},
		{"new-chat", i18n.t("panel.settings.sc_new_chat", "New chat (anywhere)")}, {"new-chat-with", i18n.t("panel.settings.sc_new_chat_with", "New chat with… (anywhere)")},
		{"open-chats", i18n.t("panel.settings.sc_open_chats", "Open chats…")}, {"next-open-chat", i18n.t("panel.settings.sc_next_open_chat", "Next open chat")}, {"prev-open-chat", i18n.t("panel.settings.sc_prev_open_chat", "Previous open chat")},
	} do
		table.insert(global_keys, ui.el("div", {key = sc[1], class = "tp-kbd-row"}, {
			ui.el("span", {text = sc[2]}),
			ui.el("div", {class = "tp-shortcut-controls"}, {
				if s.shortcut_error then c.note(i18n.t("panel.settings.unavailable", "Unavailable"))
					else shortcut_keys(s.shortcut_bindings and s.shortcut_bindings[sc[1]]),
				c.icon_button("copy", "shortcut-copy=" .. sc[1], i18n.t("panel.settings.copy_action_id", "Copy action ID for {name}", { name = sc[2] }), {size = "xs", variant = "ghost", focused = f == "shortcut-" .. sc[1]}),
			}),
		}))
	end
	local shortcuts = {
		{if s.workspaces.available then i18n.t("panel.settings.pk_search_ws", "Search from Projects / Workspaces / Settings") else i18n.t("panel.settings.pk_search", "Search from Projects / Settings"), {"/"}},
		{if s.workspaces.available then i18n.t("panel.settings.pk_cycle_ws", "Cycle Mine / Discovered / Workspaces / Search / Settings") else i18n.t("panel.settings.pk_cycle", "Cycle Mine / Discovered / Search / Settings"), {"tab"}},
		{i18n.t("panel.settings.pk_cycle_back", "Cycle views backwards"), {"shift", "tab"}},
		{i18n.t("panel.settings.pk_move", "Move selection"), {"up", "down"}},
		{i18n.t("panel.settings.pk_page", "Move 10 rows / cross result pages"), {"page_up", "page_down"}},
		{i18n.t("panel.settings.pk_expand", "Expand / collapse project"), {"left", "right"}},
		{i18n.t("panel.settings.pk_enter", "Resume chat / toggle project"), {"enter"}},
		{i18n.t("panel.settings.pk_preview", "Preview chat (Projects)"), {"space"}},
		{i18n.t("panel.settings.pk_actions", "Actions / search or panel options"), {"shift", "f10"}},
		{i18n.t("panel.settings.pk_new_chat", "New chat"), if tern.runtime.os == "macos" then {"shift", "cmd", "n"} else {"ctrl", "alt", "n"}},
		{i18n.t("panel.settings.pk_new_chat_with", "New chat with…"), if tern.runtime.os == "macos" then {"alt", "cmd", "m"} else {"ctrl", "alt", "m"}},
		{i18n.t("panel.settings.pk_open_chats", "Open chats…"), if tern.runtime.os == "macos" then {"alt", "cmd", "o"} else {"ctrl", "alt", "o"}},
		{i18n.t("panel.settings.pk_cycle_open", "Next / previous open chat"), if tern.runtime.os == "macos" then {"ctrl", "alt", "cmd", "] / ["} else {"ctrl", "alt", "shift", "] / ["}},
		{i18n.t("panel.settings.pk_copy_resume", "Copy resume command"), {"ctrl", "y"}},
		{i18n.t("panel.settings.pk_refresh", "Refresh"), {"ctrl", "r"}},
		{i18n.t("panel.settings.pk_esc", "Clear search / selection; close sheet"), {"esc"}},
	}
	local keys = {}
	for _, sc in shortcuts do
		table.insert(keys, ui.el("div", {class = "tp-kbd-row"}, {ui.el("span", {text = sc[1]}), ui.node("kbd", {keys = sc[2]})}))
	end
	return ui.el("div", {key = "settings", class = "tp-settings"}, {
		ui.el("div", {class = "tp-sec-t", text = i18n.t("panel.settings.sec_new_chats", "New chats")}),
		ui.el("div", {class = "tp-card"}, {
			setting_row("default", f == "default", i18n.t("panel.harness.default_title", "Default harness"), default_desc,
				c.button(harness, "default-picker", {size = "sm", trailing = "chev", icon = if type(default) == "string" then harness_icon(s, default) else nil, focused = f == "default"})),
			setting_row("custom-commands", f == "custom-commands", i18n.t("panel.harness.custom_commands_title", "Custom commands"),
				if #custom_list > 0 then i18n.t("panel.settings.custom_commands_desc_some", "{count} available in New chat with… and Default harness.", { count = i18n.plural("panel.harness.command_count", #custom_list, "{count} command", "{count} commands") })
				else i18n.t("panel.settings.custom_commands_desc_none", "Add named commands like omp-astra. They appear in New chat with… and can be the default."),
				c.button(if #custom_list > 0 then i18n.t("common.manage", "Manage") else i18n.t("common.add_ellipsis", "Add…"), "custom-commands", {size = "sm", icon = "plus", focused = f == "custom-commands"})),
			setting_row("new-chat-placement", f == "new-chat-placement", i18n.t("panel.picker.placement_new_title", "Open new chats in"), i18n.t("panel.settings.open_new_chats_in_desc", "Used by New chat and New chat with…"),
				c.button(placement_label(chat_placement("new-chat-placement")), "new-chat-placement", {size = "sm", trailing = "chev", focused = f == "new-chat-placement"})),
		}),
		ui.el("div", {class = "tp-sec-t", text = i18n.t("panel.settings.sec_appearance", "Appearance")}),
		ui.el("div", {class = "tp-card"}, {
			setting_row("icons", f == "icons", i18n.t("panel.settings.harness_icons", "Harness icons"), i18n.t("panel.settings.harness_icons_desc", "Tints each harness glyph."),
				c.seg({{id = "color", label = i18n.t("panel.settings.color", "Color")}, {id = "monochrome", label = if (s.cols or 44) < 48 then i18n.t("panel.settings.neutral", "Neutral") else i18n.t("panel.settings.monochrome", "Monochrome"), title = i18n.t("panel.settings.monochrome", "Monochrome")}}, s.settings.icon_style or "color", "icon-style", {size = "sm", focused = if f == "icons" then s.settings.icon_style or "color" else nil})),
		}),
		ui.el("div", {class = "tp-sec-t", text = i18n.t("panel.settings.sec_chats", "Chats")}),
		ui.el("div", {class = "tp-card"}, {
			setting_row("resume-placement", f == "resume-placement", i18n.t("panel.settings.resume_chats", "Resume chats"), i18n.t("panel.settings.resume_chats_desc", "Where to open an existing chat."),
				c.button(placement_label(chat_placement("resume-placement")), "resume-placement", {size = "sm", trailing = "chev", focused = f == "resume-placement"})),
			setting_row("archived", f == "archived", i18n.t("panel.archived.title", "Archived chats"), if archived and archived > 0 then i18n.t("panel.settings.archived_desc_some", "{count} hidden from lists and search.", { count = i18n.plural("panel.bar.chat_count", archived, "{count} chat", "{count} chats") }) else i18n.t("panel.settings.archived_desc_none", "Archived chats are hidden from lists and search."),
				c.button(i18n.t("common.view", "View"), "archived", {size = "sm", focused = f == "archived"})),
			setting_row("ignored", f == "ignored", i18n.t("panel.ignored.title", "Ignored source folders"),
				if s.ignored_sources and #s.ignored_sources > 0 then i18n.t("panel.settings.ignored_desc_some", "{count} and subfolders hidden from lists and search.", { count = i18n.plural("panel.rows.folder_count", #s.ignored_sources, "{count} folder", "{count} folders") })
				else i18n.t("panel.settings.ignored_desc_none", "Hide a folder with Ignore source folder… in Discovered."),
				c.button(i18n.t("common.manage", "Manage"), "ignored", {size = "sm", focused = f == "ignored"})),
			setting_row("refresh", f == "refresh", i18n.t("panel.settings.chat_index", "Chat index"), index_desc,
				c.button(if s.indexing then i18n.t("common.refreshing", "Refreshing…") else i18n.t("common.refresh", "Refresh"), "refresh", {size = "sm", icon = "redo", disabled = s.indexing, focused = f == "refresh"})),
		}),
		ui.el("div", {class = "tp-sec-t", text = i18n.t("panel.settings.sec_prs", "Pull requests")}),
		ui.el("div", {class = "tp-card"}, {
			setting_row("prs", f == "prs", i18n.t("panel.settings.github_prs", "GitHub pull requests"), prs_description(s),
				c.button(if s.prs_loading then i18n.t("common.refreshing", "Refreshing…") else i18n.t("common.refresh", "Refresh"), "pr-refresh", {size = "sm", icon = "redo", disabled = s.prs_loading, focused = f == "prs"})),
		}),
		ui.el("div", {class = "tp-sec-t", text = i18n.t("panel.settings.sec_remote", "Remote hosts")}),
		remote_view(s),
		ui.el("div", {class = "tp-sec-t", text = i18n.t("panel.settings.sec_updates", "Plugin updates")}),
		updates_view(s),
		ui.el("div", {class = "tp-sec-t", text = i18n.t("panel.settings.sec_global_shortcuts", "Global shortcuts")}),
		ui.el("div", {class = "tp-card tp-keys"}, global_keys),
		ui.el("div", {class = "tp-card"}, {
			setting_row("keyboard", f == "keyboard", i18n.t("panel.settings.customize_shortcuts", "Customize shortcuts"), i18n.t("panel.settings.customize_shortcuts_desc", "In Tern Settings, choose Keyboard and search for {name}.", { name = i18n.t("manifest.name", "Projects") }),
				c.button(i18n.t("panel.settings.edit_in_tern", "Edit in Tern"), "keyboard", {size = "sm", focused = f == "keyboard"})),
			setting_row("keyconfig", f == "keyconfig", i18n.t("panel.settings.unbound_commands", "Unbound commands"), i18n.t("panel.settings.unbound_commands_desc", "Tern may omit these from Keyboard. Copy an action ID above and add it to keybinds in settings.json."),
				c.button(i18n.t("panel.settings.open_settings_json", "Open settings.json"), "keyconfig", {size = "sm", focused = f == "keyconfig"})),
		}),
		c.note(if s.shortcut_error then i18n.t("panel.settings.shortcuts_error", "Could not read Tern’s shortcuts: {err}", { err = s.shortcut_error })
			else i18n.t("panel.settings.shortcuts_effective", "Shows Tern’s effective shortcuts, including presets and your overrides.")),
		ui.el("div", {class = "tp-sec-t", text = i18n.t("panel.settings.sec_panel_controls", "Panel controls")}),
		c.note(i18n.t("panel.settings.panel_controls_note", "These controls apply inside the Projects panel and are not changed in Tern’s shortcut editor.")),
		ui.el("div", {class = "tp-card tp-keys"}, keys),
	})
end
local function dock_view(s: any): any?
	local row = s.rows[s.sel or ""]
	if not row or (row.kind ~= "session" and row.kind ~= "project") then return nil end
	local r = row.ref
	local kids: {any} = {}
	local narrow = (s.cols or 44) < 48
	if row.kind == "session" then
		local meta = fmt.agent_label(r.agent or "") .. " · " .. i18n.plural("panel.dock.message_count", r.messages or 0, "{count} message", "{count} messages") .. " · " .. fmt.age(r.updated_ms or 0)
		local heading = {harness_icon(s, r.agent or ""), ui.node("text", {text = r.title or r.uid, lines = if narrow then 1 else 2, grow = 1, role = "tern-projects.dock-title"})}
		if r.pinned then table.insert(heading, ui.el("span", {class = "tp-pin", title = i18n.t("panel.pin.pinned", "Pinned"), aria = i18n.t("panel.pin.pinned", "Pinned")}, {ui.node("icon", {name = "pin"})})) end
		table.insert(kids, ui.el("div", {class = "tp-dock-h"}, heading))
		table.insert(kids, ui.node("text", {text = meta, truncate = "end", role = "tern-projects.dock-meta"}))
		local where = {ui.node("text", {text = display_path(r.cwd or "", math.max(18, (s.cols or 44) - 12)), truncate = "start", grow = 1, title = fmt.path(r.cwd or ""), role = "tern-projects.dock-path"})}
		if type(r.branch) == "string" and r.branch ~= "" then table.insert(where, ui.node("text", {text = "⎇ " .. r.branch, title = r.branch, truncate = "end", role = "tern-projects.dock-branch"})) end
		table.insert(kids, ui.el("div", {class = "tp-dock-where"}, where))
		if type(r.last_assistant) == "string" and r.last_assistant ~= "" then
			table.insert(kids, ui.node("text", {text = r.last_assistant, lines = 2, role = "tern-projects.dock-preview"}))
		end
		local buttons = {c.button(i18n.t("panel.menu.resume", "Resume"), "resume", {variant = "primary", size = "sm", icon = "play", title = i18n.t("panel.dock.resume_title", "Resume (⏎)")})}
		if previewable(r) then
			local hint = if s.mode == "projects" then i18n.t("panel.dock.preview_title_space", "Preview (Space)") else i18n.t("panel.menu.preview", "Preview")
			table.insert(buttons, if narrow then c.icon_button("eye", "preview", hint, {size = "sm"}) else c.button(i18n.t("panel.menu.preview", "Preview"), "preview", {size = "sm", icon = "eye", title = hint}))
		end
		table.insert(buttons, if narrow then c.icon_button("copy", "copy-resume-command", i18n.t("panel.dock.copy_resume_title", "Copy resume command (Ctrl+Y)"), {size = "sm"}) else c.button(i18n.t("panel.dock.copy_command", "Copy command"), "copy-resume-command", {size = "sm", icon = "copy", title = i18n.t("panel.dock.copy_resume_title", "Copy resume command (Ctrl+Y)")}))
		table.insert(buttons, c.icon_button("more", "actions", i18n.t("panel.dock.more_actions_title", "More actions (⇧F10)"), {size = "sm"}))
		table.insert(kids, ui.el("div", {class = "tp-dock-a"}, buttons))
	else
		local mine = s.view == "mine"
		local folders = if mine then (r.folders or {}) else {r.root}
		table.insert(kids, ui.el("div", {class = "tp-dock-h"}, {ui.node("icon", {name = if mine then (r.icon or "folder") else "folder"}), ui.node("text", {text = project_name(r), lines = 1, role = "tern-projects.dock-title"})}))
		local meta = i18n.plural("panel.bar.chat_count", r.count or 0, "{count} chat", "{count} chats")
		if mine then meta ..= " · " .. i18n.plural("panel.rows.folder_count", #folders, "{count} folder", "{count} folders") end
		if r.updated_ms and (r.count or 0) > 0 then meta ..= " · " .. fmt.age(r.updated_ms) end
		table.insert(kids, ui.node("text", {text = meta, truncate = "end", role = "tern-projects.dock-meta"}))
		if folders[1] then
			local titles = {}
			for _, f in folders do table.insert(titles, if is_remote_folder(f) then remote_folder_label(f) else fmt.path(f)) end
			local paths = {ui.node("text", {text = display_path(folders[1], math.max(18, (s.cols or 44) - 12)), truncate = "start", grow = 1, title = table.concat(titles, "\n"), role = "tern-projects.dock-path"})}
			if #folders > 1 then table.insert(paths, ui.node("text", {text = i18n.t("panel.dock.more_folders", "+{count} more", { count = #folders - 1 }), role = "tern-projects.dock-more"})) end
			table.insert(kids, ui.el("div", {class = "tp-dock-where"}, paths))
		end
		table.insert(kids, ui.el("div", {class = "tp-dock-a"}, {
			c.button(i18n.t("panel.bar.new_chat", "New chat"), "new-chat=" .. fmt.pct(s.sel), {variant = "primary", size = "sm", icon = "pen", title = i18n.t("panel.bar.new_chat_in", "New chat in {target}", { target = project_name(r) }), disabled = s.launch_pending}),
			c.button(if mine then i18n.t("common.edit", "Edit") else i18n.t("panel.menu.save_as_project", "Save as project…"), "edit-selected", {size = "sm", icon = if mine then "sliders" else "folder-plus"}),
			c.icon_button("more", "actions", i18n.t("panel.dock.more_actions_title", "More actions (⇧F10)"), {size = "sm"}),
		}))
	end
	return ui.col({ui.el("div", {key = "inspector", class = "tp-dock"}, kids)})
end
function builders.sync_picker_actions(p: any, fresh: {any})
	local disabled: {[string]: any} = {}
	for _, a in p.actions or {} do disabled[a.id] = a.disabled end
	for _, a in fresh do if disabled[a.id] ~= nil then a.disabled = disabled[a.id] end end
	p.actions = fresh
end
function builders.refresh_picker_locale(s: any, p: any)
	local kind = p.kind
	local data = p.data or {}
	if kind == "new-chat" then
		p.title = i18n.t("panel.bar.new_chat", "New chat")
		p.subtitle = i18n.t("panel.picker.new_chat_subtitle", "Choose where this chat runs")
		p.noun = i18n.t("panel.picker.place_noun", "places")
		p.placeholder = i18n.t("panel.picker.filter_places", "Filter places")
		p.items = builders.new_chat_items(s, data.suggested)
		builders.sync_picker_actions(p, {{id = "close", label = i18n.t("common.cancel", "Cancel"), keys = {"esc"}}, {id = "choose", label = if data.choose then i18n.t("panel.launch.choose_harness", "Choose harness") else i18n.t("panel.launch.start_chat", "Start chat"), keys = {"enter"}, primary = true}})
	elseif kind == "open-chats" then
		p.title = i18n.t("panel.section.open_chats", "Open chats")
		p.subtitle = i18n.t("panel.picker.open_chats_subtitle", "Switch to a chat running in a Tern tab")
		p.noun = i18n.t("panel.picker.open_chats_noun", "open chats")
		p.placeholder = i18n.t("panel.picker.filter_open_chats", "Filter open chats")
		p.empty = i18n.t("panel.picker.open_chats_empty", "No open chats in this window.")
		p.items = builders.open_chats_items(data.chats or {})
		builders.sync_picker_actions(p, {{id = "close", label = i18n.t("common.cancel", "Cancel"), keys = {"esc"}}, {id = "choose", label = i18n.t("panel.picker.focus_chat", "Focus chat"), keys = {"enter"}, primary = true}})
	elseif kind == "remote-add" then
		p.title = i18n.t("panel.remote.add_title", "Add remote host")
		p.noun = i18n.t("panel.remote.host_noun", "hosts")
		p.placeholder = i18n.t("panel.remote.add_placeholder", "Filter hosts, or type user@host, IP or host:port")
		p.subtitle = i18n.t("panel.remote.add_subtitle", "Mirrors this host's chat history locally and resumes chats over SSH. Pick a suggestion or type any SSH destination.")
		for _, it in p.items or {} do
			if it.typed then
				it.detail = i18n.t("panel.remote.typed_detail", "Use this SSH host or IP")
			elseif it.data and it.data.source == "ssh_config" then
				it.detail = i18n.t("panel.remote.ssh_config_detail", "SSH host from ~/.ssh/config")
			elseif it.data and it.data.source == "tern_host" then
				it.detail = i18n.t("panel.remote.tern_host_detail", "Tern remote host")
			elseif it.data and it.data.source == "tailscale" then
				local detail = "Tailscale"
				if it.data.online == true then detail ..= " · " .. i18n.t("panel.remote.tailscale_online", "online") elseif it.data.online == false then detail ..= " · " .. i18n.t("panel.remote.tailscale_offline", "offline") end
				if type(it.data.ip) == "string" and it.data.ip ~= "" then detail ..= " · " .. it.data.ip end
				it.detail = detail
			end
		end
		builders.sync_picker_actions(p, {{id = "close", label = i18n.t("common.cancel", "Cancel"), keys = {"esc"}}, {id = "choose", label = i18n.t("panel.remote.add_host_btn", "Add host"), keys = {"enter"}, primary = true}})
	elseif kind == "remote-folder-host" then
		local launch = data.launch ~= nil
		p.title = if launch then i18n.t("panel.remote.folder_host_title_launch", "New chat on a host") else i18n.t("panel.remote.folder_host_title_add", "Add remote folder")
		p.subtitle = if launch then i18n.t("panel.remote.folder_host_subtitle_launch", "Choose the host this chat runs on.") else i18n.t("panel.remote.folder_host_subtitle_add", "Choose the host this project's remote chats run on.")
		p.noun = i18n.t("panel.remote.host_noun", "hosts")
		p.placeholder = i18n.t("panel.remote.filter_hosts", "Filter hosts")
		p.empty = i18n.t("panel.remote.folder_host_empty", "No remote hosts yet. Choose Add remote host… above, or add one in Settings → Remote hosts.")
		p.items = builders.remote_folder_host_items(s)
		builders.sync_picker_actions(p, {{id = "close", label = i18n.t("common.back", "Back"), keys = {"esc"}}, {id = "choose", label = i18n.t("panel.remote.choose_host", "Choose host"), keys = {"enter"}, primary = true}})
	elseif kind == "remote-folder-path" then
		local launch = data.launch ~= nil
		local host = tostring(data.host or "")
		p.title = if launch then i18n.t("panel.remote.folder_path_title_launch", "New chat on {host}", { host = host }) else i18n.t("panel.remote.folder_path_title_add", "Add remote folder on {host}", { host = host })
		p.subtitle = i18n.t("panel.remote.folder_path_subtitle", "Pick a folder seen in this host's chats, or type an absolute path.")
		p.noun = i18n.t("editor.browser_noun", "folders")
		p.placeholder = i18n.t("panel.remote.folder_path_placeholder", "Type a remote path, like /home/you/app")
		p.empty = i18n.t("panel.remote.folder_path_empty", "No folders seen on this host yet. Type an absolute path above.")
		for _, it in p.items or {} do
			if it.typed then
				it.detail = i18n.t("panel.remote.folder_on_host", "Remote folder on {host}", { host = host })
			elseif it.data and type(it.data.chats) == "number" then
				it.detail = i18n.plural("panel.bar.chat_count", it.data.chats, "{count} chat", "{count} chats")
			end
		end
		builders.sync_picker_actions(p, {{id = "close", label = i18n.t("common.back", "Back"), keys = {"esc"}}, {id = "choose", label = if launch then i18n.t("panel.launch.start_chat", "Start chat") else i18n.t("editor.browser_add", "Add folder"), keys = {"enter"}, primary = true}})
	elseif kind == "move" then
		p.title = i18n.t("panel.picker.move_title", "Move to project")
		p.noun = i18n.t("panel.picker.move_noun", "projects")
		p.placeholder = i18n.t("panel.picker.filter_projects", "Filter projects")
		local prefix = builders.move_prefix(s, data.chat)
		if p.state == "ready" then
			local items = table.clone(prefix)
			for _, it in project_items(s.project_list or {}, nil) do table.insert(items, it) end
			p.items = items
		else
			p.items = prefix
		end
		builders.sync_picker_actions(p, {{id = "close", label = i18n.t("common.cancel", "Cancel"), keys = {"esc"}}, {id = "choose", label = i18n.t("panel.picker.move_btn", "Move"), keys = {"enter"}, primary = true}})
	elseif kind == "filter" then
		p.title = i18n.t("panel.picker.filter_title", "Filter by project")
		p.subtitle = i18n.t("panel.picker.filter_subtitle", "Search within a named project")
		p.noun = i18n.t("panel.picker.move_noun", "projects")
		p.placeholder = i18n.t("panel.picker.filter_projects", "Filter projects")
		local prefix = builders.filter_prefix()
		if p.state == "ready" then
			local items = table.clone(prefix)
			for _, it in project_items(s.project_list or {}, nil) do table.insert(items, it) end
			p.items = items
		else
			p.items = prefix
		end
		builders.sync_picker_actions(p, {{id = "close", label = i18n.t("common.cancel", "Cancel"), keys = {"esc"}}, {id = "choose", label = i18n.t("panel.picker.filter_btn", "Filter"), keys = {"enter"}, primary = true}})
	elseif kind == "harness" or kind == "default-harness" then
		local is_default = kind == "default-harness"
		local where = launch_label(s)
		p.title = if is_default then i18n.t("panel.harness.default_title", "Default harness") else i18n.t("panel.bar.new_chat", "New chat")
		local unavail = builders.default_unavailable_text(s)
		p.subtitle = if is_default then i18n.t("panel.harness.default_subtitle", "Used when you start a new chat")
			elseif unavail then unavail
			elseif where then i18n.t("panel.launch.start_in", "Start in {name}", { name = where })
			else i18n.t("panel.harness.choose_subtitle", "Choose a harness")
		p.noun = i18n.t("panel.harness.noun", "harnesses")
		p.placeholder = i18n.t("panel.harness.search_placeholder", "Search harnesses")
		if data.launching then p.message = i18n.t("panel.launch.preparing", "Preparing launch…") end
		p.items = if data.verified then builders.build_harness_items(s, is_default, data.harnesses or {}) else builders.build_harness_seeds(s, is_default)
		builders.sync_picker_actions(p, builders.harness_actions(is_default))
	elseif kind == "custom-commands" then
		p.title = i18n.t("panel.harness.custom_commands_title", "Custom commands")
		p.subtitle = i18n.t("panel.harness.custom_commands_subtitle", "Named commands appear in New chat with… and can be the default harness.")
		p.noun = i18n.t("panel.harness.commands_noun", "commands")
		p.placeholder = i18n.t("panel.harness.filter_commands", "Filter commands")
		p.items = builders.custom_commands_items(s)
		builders.sync_picker_actions(p, {{id = "close", label = i18n.t("common.close", "Close"), keys = {"esc"}}, {id = "choose", label = i18n.t("common.open", "Open"), keys = {"enter"}, primary = true}})
	elseif kind == "custom-command" then
		local existing = if data.edit_id then custom_command_by_id(s, data.edit_id) else nil
		p.title = if existing then i18n.t("panel.harness.edit_command_title", "Edit custom command") else i18n.t("panel.harness.add_command_title", "Add custom command")
		p.subtitle = i18n.t("panel.harness.command_subtitle", "Command run when you start a new chat, e.g. omp-astra or omp-work --profile work.")
		p.noun = i18n.t("panel.harness.commands_noun", "commands")
		p.placeholder = i18n.t("panel.harness.command_placeholder", "Command, e.g. omp-astra")
		builders.sync_picker_actions(p, builders.custom_command_actions(s, data.return_to, data.edit_id))
	elseif kind == "archived" then
		p.title = i18n.t("panel.archived.title", "Archived chats")
		p.noun = i18n.t("panel.archived.noun", "archived chats")
		p.placeholder = i18n.t("panel.archived.filter_placeholder", "Filter this page")
		p.empty = i18n.t("panel.archived.empty", "No archived chats")
		if p.state == "ready" then
			local items = builders.archived_items(s)
			p.items = items
			p.subtitle = builders.archived_subtitle(s.archived_total or #items, data.offset or 0, #items)
		else
			p.subtitle = i18n.t("panel.archived.subtitle", "Hidden from lists and search")
		end
		builders.sync_picker_actions(p, {{id = "close", label = i18n.t("common.close", "Close"), keys = {"esc"}}, {id = "archived-prev", label = i18n.t("panel.archived.prev", "Previous"), keys = {"ctrl+p"}, disabled = true}, {id = "archived-next", label = i18n.t("panel.archived.next", "Next"), keys = {"ctrl+n"}, disabled = true}, {id = "archived-delete", label = i18n.t("panel.archived.delete_permanently", "Delete permanently…"), keys = {if tern.runtime.os == "macos" then "cmd+backspace" else "ctrl+backspace"}, danger = true, ["end"] = true}, {id = "archived-restore", label = i18n.t("panel.archived.restore", "Restore"), keys = {"enter"}, primary = true}})
	elseif kind == "ignored" then
		p.title = i18n.t("panel.ignored.title", "Ignored source folders")
		p.subtitle = i18n.t("panel.ignored.subtitle", "Each rule hides a folder and its subfolders. Rules are independent: unignoring a folder keeps it hidden while a parent folder stays ignored.")
		p.noun = i18n.t("panel.ignored.noun", "ignored folders")
		p.placeholder = i18n.t("panel.ignored.filter_placeholder", "Filter folders")
		p.empty = i18n.t("panel.ignored.empty", "No ignored source folders. Use Ignore source folder… on a Discovered folder.")
		if p.state == "ready" then p.items = builders.ignored_items(s.ignored_sources or {}) end
		builders.sync_picker_actions(p, {{id = "close", label = i18n.t("common.close", "Close"), keys = {"esc"}}, {id = "ignored-retry", label = i18n.t("common.retry", "Retry"), keys = {"ctrl+r"}, disabled = true}, {id = "unignore", label = i18n.t("panel.ignored.unignore", "Unignore"), keys = {"enter"}, primary = true}})
	elseif kind == "launch-target" and data.project then
		local items = {}
		for _, t in project_launch_targets(data.project) do
			table.insert(items, {id = t.id, label = t.label, detail = t.detail, icon = t.icon, data = t})
		end
		p.title = i18n.t("panel.launch.target_picker_title", "New chat in {name}", { name = project_name(data.project) })
		p.subtitle = i18n.t("panel.launch.target_picker_subtitle", "Choose where this chat runs.")
		p.noun = i18n.t("panel.launch.target_noun", "targets")
		p.items = items
		builders.sync_picker_actions(p, {{id = "close", label = i18n.t("common.cancel", "Cancel"), keys = {"esc"}}, {id = "choose", label = if data.choose then i18n.t("panel.launch.choose_harness", "Choose harness") else i18n.t("panel.launch.start_chat", "Start chat"), keys = {"enter"}, primary = true}})
	elseif kind == "resume-placement" or kind == "new-chat-placement" then
		p.title = if kind == "resume-placement" then i18n.t("panel.picker.placement_resume_title", "Resume chats in") else i18n.t("panel.picker.placement_new_title", "Open new chats in")
		p.items = placement_items()
		builders.sync_picker_actions(p, {{id = "close", label = i18n.t("common.cancel", "Cancel")}, {id = "choose", label = i18n.t("common.select", "Select"), keys = {"enter"}, primary = true}})
	end
	picker.settle(p)
end
function builders.refresh_confirm_locale(s: any, conf: any)
	local disabled: {[string]: any} = {}
	for _, b in conf.buttons or {} do disabled[b.id] = b.disabled end
	local function apply_btns(fresh: {any})
		for _, b in fresh do if disabled[b.id] ~= nil then b.disabled = disabled[b.id] end end
		conf.buttons = fresh
	end
	if conf.kind == "remove" and conf.project then
		conf.title = i18n.t("panel.project.remove_title", "Remove “{name}”?", { name = project_name(conf.project) })
		conf.body = {c.note(i18n.t("panel.project.remove_body", "The project is removed from your sidebar. Chats and source folders will not be deleted. Chats you moved here go back to matching by folder."))}
		apply_btns({{id = "cancel", label = i18n.t("common.cancel", "Cancel")}, {id = "remove-confirm", label = i18n.t("panel.project.remove_btn", "Remove project"), variant = "danger"}})
	elseif conf.kind == "rematch-chats" and conf.project then
		conf.title = i18n.t("panel.project.rematch_title", "Re-match chats for “{name}”?", { name = project_name(conf.project) })
		conf.body = {ui.el("div", {class = "tp-note-row"}, {
			ui.el("div", {class = "tp-note", text = i18n.t("panel.project.rematch_body", "Chats will match this project's current folders instead of keeping matches from earlier folders. Chats moved here manually stay. No chats or files are deleted, and pins, archive and unread state stay unchanged.")}),
			c.info(i18n.t("panel.project.rematch_info", "Projects keep chats from folders you removed or replaced. Re-match project chats… makes chats match only the current folders. Manually moved chats, pins, archive and unread state stay, and nothing is deleted.")),
		})}
		apply_btns({{id = "cancel", label = i18n.t("common.cancel", "Cancel")}, {id = "rematch-confirm", label = i18n.t("panel.project.rematch_btn", "Re-match chats"), variant = "primary"}})
	elseif conf.kind == "ignore" and conf.data then
		conf.title = i18n.t("panel.ignored.confirm_title", "Ignore source folder?")
		conf.body = builders.ignore_confirm_body(conf.data.path or "")
		apply_btns({{id = "cancel", label = i18n.t("common.cancel", "Cancel")}, {id = "ignore-confirm", label = i18n.t("panel.ignored.confirm_btn", "Ignore folder"), variant = "primary"}})
	elseif conf.kind == "delete" and conf.chat then
		conf.title = i18n.t("panel.delete.title", "Delete chat permanently?")
		local body, btns = builders.delete_confirm_content(s, conf.chat, conf.preview, conf.preview_error)
		conf.body = body
		apply_btns(btns)
	elseif conf.kind == "update" then
		conf.title = i18n.t("panel.updates.confirm_title", "Install latest official Projects plugin?")
		conf.body = builders.update_confirm_body(conf.current_version or s.update_snapshot.current_version, conf.version or "")
		apply_btns({{id = "cancel", label = i18n.t("common.cancel", "Cancel")}, {id = conf.accept, label = i18n.t("panel.updates.install_btn", "Install update"), variant = "primary"}})
		if conf.error_kind == "available_changed" then
			conf.error = i18n.t("panel.updates.available_changed", "The available update changed. Cancel and review the latest version before installing.")
		end
	elseif conf.kind == "auto-install" then
		conf.title = i18n.t("panel.updates.auto_confirm_title", "Install updates automatically?")
		conf.body = builders.auto_install_confirm_body(conf.available_version)
		apply_btns({{id = "cancel", label = i18n.t("common.cancel", "Cancel")}, {id = conf.accept, label = i18n.t("panel.updates.turn_on", "Turn on"), variant = "primary"}})
		if conf.error_kind == "requires_auto_checks" then
			conf.error = i18n.t("panel.updates.requires_auto_checks", "Requires automatic checks.")
		elseif conf.error_kind == "in_progress" then
			conf.error = i18n.t("panel.updates.in_progress", "Update check or installation is in progress.")
		end
	elseif conf.kind == "remote-forget" then
		conf.title = i18n.t("panel.remote.forget_title", "Forget remote host “{host}”?", { host = conf.host or "" })
		conf.body = {c.note(i18n.t("panel.remote.forget_body", "Removes this machine's mirror of the host's chats from the index. Nothing on the remote machine is deleted."))}
		apply_btns({{id = "cancel", label = i18n.t("common.cancel", "Cancel")}, {id = "forget-remote", label = i18n.t("panel.remote.forget_btn", "Forget"), variant = "danger"}})
	elseif conf.kind == "launch" and conf.launch_meta then
		local meta = conf.launch_meta
		local title, body, btns = builders.launch_confirm_spec(s, meta.plan, meta.harness, meta.api_harness, meta.target)
		conf.title = title; conf.body = body; apply_btns(btns)
	elseif conf.kind == "missing-primary" then
		conf.title = i18n.t("panel.launch.missing_primary_title", "Primary folder is unavailable")
		conf.body = {c.note(conf.message or ""), c.note(i18n.t("panel.launch.missing_primary_body", "Edit the project to choose another primary source folder."))}
		apply_btns({{id = "cancel", label = i18n.t("common.cancel", "Cancel")}, {id = "edit-launch-project", label = i18n.t("panel.menu.edit_project", "Edit project…"), variant = "primary"}})
	end
end
function builders.refresh_open_overlays(s: any)
	if s.picker then builders.refresh_picker_locale(s, s.picker) end
	if s.archived_picker then builders.refresh_picker_locale(s, s.archived_picker) end
	if s.confirm then builders.refresh_confirm_locale(s, s.confirm) end
	if s.menu and s.menu.target == nil then
		s.menu.title = if s.menu.mode == "search" then i18n.t("panel.menu.search_options_title", "Search options") else i18n.t("panel.nav.projects", "Projects")
	end
	if s.editor and s.editor.browser then editor.sync_browser(s.editor) end
	if s.preview then
		if s.preview.no_selection then s.preview.hint = i18n.t("panel.preview.no_chat_selected", "No chat selected.") end
		if not s.preview.has_custom_title then s.preview.title = preview_title(nil) end
	end
	workspaces.refresh_locale(s)
end
local function confirm_view(s: any): any
	local conf = s.confirm
	local busy = s.busy and conf.kind ~= "update" and conf.kind ~= "auto-install"
	local buttons = {}
	for i, b in conf.buttons do
		if i == 2 then table.insert(buttons, c.grow()) end
		table.insert(buttons, c.button(if busy then (if b.id == "cancel" then i18n.t("common.hide", "Hide") else s.busy_label or i18n.t("common.working", "Working…")) else b.label, "confirm=" .. b.id, {key = b.id, variant = if b.id == "cancel" then "ghost" else b.variant, focused = conf.focus == i, disabled = b.disabled or (busy and b.id ~= "cancel")}))
	end
	local body = table.clone(conf.body)
	if busy then table.insert(body, ui.el("div", {class = "tp-loading"}, {ui.node("spinner", {style = "ring"}), ui.el("span", {text = i18n.t("panel.busy.dialog_note", "{label} You can hide this dialog; the change will continue.", { label = s.busy_label or i18n.t("common.working", "Working…") })})})) end
	if conf.error then table.insert(body, c.banner("op-error", "error", "warn", conf.error)) end
	return ui.node("overlay", {key = "confirm:" .. conf.kind, modal = true, size = "sm", head = conf.title, role = "tern-projects.dialog"}, {
		ui.el("div", {key = "body", class = "tp-form"}, body),
		c.footer(buttons),
	})
end
local function menu_view(s: any): any
	local m = s.menu
	local kids = {}
	local n = 0
	for _, id in m.ids do
		if id == "-" then
			n += 1
			table.insert(kids, ui.node("rule", {key = "sep" .. tostring(n)}))
		else
			local meta = MENU_META[id] or {label = id}
			local label = if meta.key then i18n.t(meta.key, meta.label) else meta.label
			local checked = id == "scope=" .. s.scope or id == "sort=" .. s.sort or id == "recent=" .. s.recent_filter
			local icon = if checked then "check" else meta.icon
			table.insert(kids, ui.node("item", {key = id, label = label, icon = icon, tone = meta.tone, hint = meta.hint, role = if meta.tone == "error" then "tern-projects.menu-danger" else "tern-projects.menu-item", actions = {click = "menu=" .. id}}))
		end
	end
	local anchor: any = "center"
	local idx = table.find(s.order, m.target)
	if idx and math.floor((idx - 1) / PAGE) == s.page then anchor = {node = "main.rows." .. m.target, side = "below"} end
	-- Non-modal like a native context menu: a click elsewhere dismisses it and still lands.
	local modal = anchor == "center"
	return ui.node("overlay", {key = "menu", modal = modal, anchor = anchor, size = "sm", head = m.title, aria = m.title or i18n.t("panel.menu.actions_aria", "Actions"), role = "tern-projects.menu"}, {
		ui.node("list", {key = "list", selected = "layer.menu.list." .. m.selected}, kids),
	})
end
-- Your turns on the right, the agent's on the left.
local function preview_view(s: any): any
	local p = s.preview
	local data = p.data
	local kids: {any} = {}
	if p.error then
		table.insert(kids, ui.el("div", {key = "error", class = "tp-chat-msg agent", text = fmt.error(p.error)}))
	elseif not data then
		table.insert(kids, ui.el("div", {key = "loading", class = "tp-chat-meta", text = p.hint or i18n.t("common.loading", "Loading…")}))
	else
		local label = if type(data.label) == "string" then data.label else i18n.t("agent.fallback", "Agent")
		table.insert(kids, ui.el("div", {key = "meta", class = "tp-chat-meta", text = label .. " · " .. fmt.path(tostring(data.cwd or ""))}))
		local hidden = tonumber(data.hidden) or 0
		if hidden > 0 then
			table.insert(kids, ui.el("div", {key = "hidden", class = "tp-chat-meta", text = i18n.plural("panel.preview.earlier_omitted", hidden, "{count} earlier message omitted", "{count} earlier messages omitted")}))
		end
		for i, turn in data.turns do
			local user = turn.role == "user"
			table.insert(kids, ui.el("div", {key = "t" .. tostring(i), class = "tp-chat-msg " .. (if user then "user" else "agent")}, {
				ui.el("div", {class = "tp-chat-who", text = if user then i18n.t("common.you", "You") else label}),
				ui.md(turn.markdown),
			}))
		end
		if #data.turns == 0 then table.insert(kids, ui.el("div", {key = "empty", class = "tp-chat-meta", text = i18n.t("panel.preview.empty", "No messages to show.")})) end
	end
	-- Non-modal: the list above stays clickable, and keys still reach the panel.
	return ui.node("overlay", {key = "preview", side = "bottom", size = 0.6, head = p.title, icon = fmt.agent_icon(p.agent or ""), ["end"] = "layer.preview.close", aria = i18n.t("panel.preview.title", "Chat preview"), role = "tern-projects.preview"}, {
		c.icon_button("x", "preview-close", i18n.t("panel.preview.close_title", "Close preview (Esc)"), {key = "close", variant = "ghost", size = "xs"}),
		ui.el("div", {key = "chat", class = "tp-chat"}, kids),
	})
end
local function layer_view(s: any): any?
	-- Remote-folder pickers open over an editor draft; the browser owns its own picker.
	if s.picker and not (s.editor and s.editor.browser) then return ui.col({picker.view(s.picker, s.busy)}) end
	if s.editor then
		local d = s.editor
		if d.browser then return ui.col({picker.view(d.browser.picker, s.busy)}) end
		return ui.col({editor.view(d, s.busy)})
	end
	local kids: {any} = {}
	-- Workspaces hides the drawer like Settings: its own dialogs keep the layer.
	if s.preview and s.mode ~= "settings" and s.mode ~= "workspaces" then table.insert(kids, preview_view(s)) end
	if s.confirm then table.insert(kids, confirm_view(s)) elseif s.menu then table.insert(kids, menu_view(s)) end
	-- The layer's root node is never drawn, so a bare overlay would lose its sheet and spill its body over the page.
	if #kids == 0 and s.mode == "workspaces" then
		local dialog = workspaces.layer(s)
		if dialog then table.insert(kids, dialog) end
	end
	if #kids > 0 then return ui.col(kids) end
	return nil
end

-- Shared sidebar view state ------------------------------------------------------------------------

-- Every tab has its own panel pane (lib/sidebar.luau), so they keep the view the user is looking at
-- in one KV record: mode, project view, search query and scope, selection and expanded projects.
-- Only the panel in the shown tab (marked active by the window) writes it; the others read it on
-- creation and when the window syncs them after a tab switch.
local SHARED_STATE_KEY = "sidebar-state:v1"

local function shared_state(): any
	local ok, value = pcall(tern.kv.get, SHARED_STATE_KEY)
	if ok and type(value) == "table" then return value end
	return nil
end

local function shared_view(s: any): any
	return {
		mode = s.mode, view = s.view, query = s.query.text, query_all = s.query_all == true,
		scope = s.scope, sort = s.sort, project_id = s.project_id, project_label = s.project_label,
		search_cwd = s.search_cwd, expanded = s.expanded, sel = s.sel,
	}
end

local function remember_shared(s: any)
	if not s.shared_active then return end
	local state = shared_view(s)
	local encoded = tern.json.encode(state)
	if encoded == s.shared_json then return end
	s.shared_json = encoded
	pcall(tern.kv.set, SHARED_STATE_KEY, state)
end

local function init_shared(s: any, state: any)
	if type(state) ~= "table" then return end
	local mode = state.mode
	if mode == "projects" or mode == "workspaces" or mode == "search" or mode == "settings" then s.mode = mode end
	if state.view == "mine" or state.view == "discovered" then s.view = state.view end
	if state.scope == "workspace" or state.scope == "repository" or state.scope == "all" then s.scope = state.scope end
	if state.sort == "updated" or state.sort == "relevance" then s.sort = state.sort end
	if type(state.query) == "string" then tf.set(s.query, state.query); s.query_all = state.query_all == true end
	if type(state.project_id) == "string" then s.project_id = state.project_id; s.project_label = state.project_label end
	if type(state.search_cwd) == "string" then s.search_cwd = state.search_cwd end
	if type(state.expanded) == "table" then s.expanded = state.expanded end
	if type(state.sel) == "string" then s.sel = state.sel end
end

local function apply_shared(s: any, state: any): boolean
	if type(state) ~= "table" then return false end
	local reload_needed, rebuild_needed = false, false
	local mode = state.mode
	if mode == "projects" or mode == "search" or mode == "workspaces" or mode == "settings" then
		if mode == "workspaces" and not s.workspaces.available then mode = "projects" end
		if mode ~= s.mode then
			cancel_flow(s)
			if s.mode == "workspaces" then workspaces.leave(s) end
			s.mode = mode; s.page = 0; s.settings_focus = nil
			if mode == "settings" then watch_shortcuts(s); fetch_remote_status(s) end
			if mode == "projects" then fetch_prs(s, false) end
			reload_needed, rebuild_needed = true, true
		end
	end
	if (state.view == "mine" or state.view == "discovered") and state.view ~= s.view then
		s.view = state.view; reload_needed, rebuild_needed = true, true
	end
	if (state.scope == "workspace" or state.scope == "repository" or state.scope == "all") and state.scope ~= s.scope then
		s.scope = state.scope; reload_needed, rebuild_needed = true, true
	end
	if (state.sort == "updated" or state.sort == "relevance") and state.sort ~= s.sort then
		s.sort = state.sort; reload_needed = true
	end
	if type(state.query) == "string" and (state.query ~= s.query.text or (state.query_all == true) ~= s.query_all) then
		tf.set(s.query, state.query); s.query_all = state.query_all == true; reload_needed, rebuild_needed = true, true
	end
	local pid = if type(state.project_id) == "string" then state.project_id else nil
	if pid ~= s.project_id then
		s.project_id = pid; s.project_label = if pid then state.project_label else nil; reload_needed, rebuild_needed = true, true
	end
	local scwd = if type(state.search_cwd) == "string" then state.search_cwd else nil
	if scwd ~= s.search_cwd then s.search_cwd = scwd; reload_needed, rebuild_needed = true, true end
	if type(state.expanded) == "table" and tern.json.encode(state.expanded) ~= tern.json.encode(s.expanded) then
		s.expanded = state.expanded; rebuild_needed = true
	end
	if type(state.sel) == "string" and state.sel ~= s.sel then s.sel = state.sel; rebuild_needed = true end
	if reload_needed then s.offset = 0; s.page = 0 end
	if rebuild_needed then rebuild(s) end
	if reload_needed then reload(s) else follow_preview(s) end
	s.shared_json = tern.json.encode(shared_view(s))
	return true
end

-- Block --------------------------------------------------------------------------------------------

local panel: BlockDef<any> = {
	init = function(cx, args, saved)
		-- A reopened pane keeps the folder it was retargeted to, and the last Recents scope.
		local carried_cwd = if type(saved) == "table" and type(saved.ctx_cwd) == "string" then saved.ctx_cwd else nil
		local function initial_filter(): string
			if type(saved) == "table" and (saved.recents == "all" or saved.recents == "folder") then return saved.recents end
			return stored_filter() or "folder"
		end
		local s: any = {cx = cx, locale = i18n.locale(), mode = args and args[1] or "projects", ctx_cwd = carried_cwd or (args and args[2] or ""), view = "mine", recent_filter = initial_filter(), recent_scope = nil, recent_pending = nil, recent_error = nil, projects = {}, pinned = {}, recent = {}, expanded = {}, more = {}, collapsed = stored_collapsed(), settings = {icon_style = "color"}, query = tf.new(""), query_all = false, scope = "all", sort = "updated", results = {}, total = 0, offset = 0, page = 0, rows = {}, order = {}, gen = 0, tokens = {}, alive = true, busy = false, indexing = false, loaded = false, archived = {}, launch_pending = false, launch_slow = false, launch_wait_seq = 0, live = {}, prs = {}, pr_show = {}, prs_gh = nil, prs_loading = false, prs_token = 0, prs_at = 0, prs_error = nil, remote_status = nil, remote_syncing = false, remote_error = nil, last_resume = nil}
		local stored_ok, stored_cols = pcall(tern.kv.get, SIDEBAR_COLS_KEY .. tostring(cx.pane))
		if stored_ok and type(stored_cols) == "number" and stored_cols > 0 then
			s.cols = stored_cols
		elseif type(cx.cols) == "number" and cx.cols > 0 then
			s.cols = cx.cols
			report_cols(cx, cx.cols)
		end
		workspaces.init(s, live, function(state: any, cwd: string, choose: boolean?)
			if state.launch_pending then return end
			cancel_flow(state)
			state.launch_target = {cwd = cwd, label = fmt.basename(cwd), folders = 1}
			start_launch(state, choose == true)
		end, function(state: any, source: string)
			open_editor(state, {name = fmt.basename(source), folders = {source}})
		end, function(state: any)
			change_mode(state, "projects")
		end)
		s.passive = args ~= nil and args[3] == "passive"
		local shared = shared_state()
		if shared then
			init_shared(s, shared)
		elseif saved then
			if saved.mode == "workspaces" then s.mode = "workspaces" end
			if saved.view == "mine" or saved.view == "discovered" then s.view = saved.view end
			if saved.scope == "workspace" or saved.scope == "repository" or saved.scope == "all" then s.scope = saved.scope end
			if saved.sort == "updated" or saved.sort == "relevance" then s.sort = saved.sort end
			if type(saved.query) == "string" then tf.set(s.query, saved.query) end
		end
		if s.mode == "workspaces" and not s.workspaces.available then s.mode = "projects" end
		s.shared_json = tern.json.encode(shared_view(s))
		s.update_snapshot = updates.get()
		s.update_unsubscribe = updates.subscribe(function()
			if not live(s) then return end
			s.update_snapshot = updates.get()
			local conf, snapshot = s.confirm, s.update_snapshot
			if conf and conf.kind == "update" and (snapshot.status ~= "available" or snapshot.latest_version ~= conf.version or snapshot.install_blocked) then
				conf.buttons[2].disabled = true
				conf.focus = 1
				conf.error_kind = "available_changed"
				conf.error = i18n.t("panel.updates.available_changed", "The available update changed. Cancel and review the latest version before installing.")
			end
			if conf and conf.kind == "auto-install" and (not snapshot.automatic or update_busy(snapshot)) then
				conf.buttons[2].disabled = true
				conf.focus = 1
				conf.error_kind = if not snapshot.automatic then "requires_auto_checks" else "in_progress"
				conf.error = if not snapshot.automatic then i18n.t("panel.updates.requires_auto_checks", "Requires automatic checks.") else i18n.t("panel.updates.in_progress", "Update check or installation is in progress.")
			end
			s.cx:render()
		end)
		rebuild(s)
		if s.mode == "settings" then watch_shortcuts(s) end
		-- A panel in a hidden tab only reloads its list; the shown tab's panel (or one synced on
		-- becoming shown) runs the full refresh, index and remote sync.
		if s.passive then reload(s) else refresh(s) end
		local function tick()
			tern.timer(120000, function()
				if not live(s) then s.alive = false; return end
				if s.shared_active then refresh(s, true) end
				tick()
			end)
		end
		tick()
		-- Elapsed times in the Open chats section tick once a second while an agent runs.
		-- Only redraw when the visible elapsed text changes (12s, 3m, 1h), not every tick.
		local last_live_key = ""
		local function live_tick()
			tern.timer(1000, function()
				if not live(s) then return end
				if s.shared_active and has_active_live(s) then
					local now = os.time()
					local key = ""
					for _, row in s.live or {} do
						if sv.live_active(row) then key ..= sv.elapsed(now - (row.since or now)) .. "," end
					end
					if key ~= last_live_key then
						last_live_key = key
						s.cx:render()
					end
				end
				live_tick()
			end)
		end
		live_tick()
		return s
	end,
	unmount = function(s, _cx)
		-- Stop pending backend callbacks from rendering into an unmounted pane
		-- (rapid open/close or a package reload).
		s.alive = false
		if s.update_unsubscribe then
			local unsubscribe = s.update_unsubscribe
			s.update_unsubscribe = nil
			pcall(unsubscribe)
		end
		pcall(cancel_flow, s)
	end,
	save = function(s)
		remember_shared(s)
		return {mode = s.mode, view = s.view, query = s.query.text, scope = s.scope, sort = s.sort, recents = s.recent_filter, ctx_cwd = s.ctx_cwd}
	end,
	-- Width-dependent layout (row previews, icon-only controls) must follow pane resizes.
	-- The window reads the reported width to keep the sidebar at its remembered column width.
	resize = function(s, cols, _rows, cx)
		s.cols = cols
		report_cols(cx, cols)
	end,
	title = function(s) return if s.mode == "projects" then i18n.t("panel.nav.title_projects", "Projects") elseif s.mode == "search" then i18n.t("panel.nav.title_search", "Projects · Search") elseif s.mode == "workspaces" then i18n.t("panel.nav.title_workspaces", "Projects · Workspaces") else i18n.t("panel.nav.title_settings", "Projects · Settings") end,
	view = function(s, cx)
		local current_locale = i18n.locale()
		if s.locale ~= current_locale then
			s.locale = current_locale
			s.update_snapshot = updates.get()
			rebuild(s)
			builders.refresh_open_overlays(s)
		end
		-- `cx.cols` is a placeholder until the pane reports a resize; only trust reported widths.
		local cols = s.cols or 44
		local children: {any} = {nav_view(s, cols < 48)}
		local snapshot = s.update_snapshot
		if s.mode ~= "settings" and snapshot.status == "available" then
			table.insert(children, c.banner("update-available", "info", nil, i18n.t("panel.updates.banner_available", "Projects {version} is available.", { version = snapshot.latest_version }), {c.button(i18n.t("common.review", "Review"), "update-review", {size = "xs"})}))
		end
		local building = cli.status()
		if building then
			table.insert(children, c.banner("building", "info", nil, i18n.t("panel.busy.building_banner", "{status} This runs once after installing or updating and can take a few minutes.", { status = building }), nil, true))
		end
		if s.launch_pending then
			table.insert(children, c.banner("launch-wait", "info", nil, wait_text(s, false), {c.button(i18n.t("common.cancel", "Cancel"), "cancel-launch", {size = "xs"})}, true))
		end
		if s.error then
			local buttons = {}
			if s.error_reload then table.insert(buttons, c.button(i18n.t("common.reload", "Reload"), "reload", {size = "xs"})) end
			table.insert(buttons, c.icon_button("x", "dismiss-error", i18n.t("common.dismiss", "Dismiss"), {variant = "ghost", size = "xs"}))
			table.insert(children, c.banner("error", "error", "warn", fmt.error(s.error), buttons))
		end
		if s.busy and not s.editor and not s.picker and not s.confirm then table.insert(children, c.banner("busy", "info", nil, i18n.t("panel.busy.banner", "{label} The change is continuing.", { label = s.busy_label or i18n.t("common.working", "Working…") }), nil, true)) end
		if s.mode == "settings" then
			table.insert(children, settings_view(s))
		elseif s.mode == "workspaces" then
			for _, node in workspaces.view(s) do table.insert(children, node) end
		else
			if s.mode == "projects" then table.insert(children, projects_bar(s, cols))
			else for _, n in search_bar(s) do table.insert(children, n) end end
			table.insert(children, list_view(s))
			local pg = pager(s)
			if pg then table.insert(children, pg) end
			-- The drawer covers the lower part: the list keeps the selection above it.
			if s.preview then table.insert(children, ui.el("div", {key = "preview-space", class = "tp-preview-space"})) end
		end
		local result: any = {main = ui.col(children)}
		-- The drawer shows the selected chat, so the dock it would cover is left out.
		if s.mode ~= "settings" and s.mode ~= "workspaces" and not s.preview then result.dock = dock_view(s) end
		result.layer = layer_view(s)
		return result
	end,
	key = function(s, k, _cx)
		if k.name == "escape" and s.launch_pending then action(s, "cancel-launch", nil); return true end
		if s.busy and not (s.confirm and (s.confirm.kind == "update" or s.confirm.kind == "auto-install")) then
			if k.name == "escape" then
				-- Once the busy dialog is hidden, Esc closes the drawer that is still on screen.
				if s.preview and not (s.confirm or s.picker or s.editor or s.menu) then close_preview(s) else hide_busy(s) end
			end
			return true
		end
		if s.picker and not (s.editor and s.editor.browser) then
			local _, intent = picker.key(s.picker, k)
			picker_action(s, intent)
			return true
		end
		if s.editor then
			local d = s.editor
			if d.browser then
				local handled, intent, value = editor.browser_key(d, k)
				browser_intent(s, intent, value)
				return handled
			end
			local handled, intent, value = editor.key(d, k)
			editor_intent(s, intent, value)
			return handled
		end
		if s.confirm then return confirm_key(s, k) end
		if s.menu then return menu_key(s, k) end
		if k.name == "escape" and s.preview and s.mode ~= "settings" and s.mode ~= "workspaces" then close_preview(s); return true end
		if s.mode == "workspaces" and workspaces.key(s, k) then return true end
		local name = k.name
		if name == "tab" then
			local stops = {"mine", "discovered", "search", "settings"}
			if s.workspaces.available then table.insert(stops, 3, "workspaces") end
			local current = if s.mode == "projects" then s.view else s.mode
			local i = table.find(stops, current) or 1
			local next = stops[(i - 1 + (if k.shift then -1 else 1)) % #stops + 1]
			if next == "mine" or next == "discovered" then
				if s.mode ~= "projects" then s.view = next; s.projects = {}; s.sel = nil; s.loaded = false; change_mode(s, "projects")
				else action(s, "view", next) end
			else change_mode(s, next) end
			return true
		end
		if name == "r" and k.ctrl then refresh(s); return true end
		if name == "m" and k.alt and (k.meta or k.ctrl) then new_chat(s, nil, true); return true end
		if name == "n" and (k.meta or (k.ctrl and tern.runtime.os ~= "macos")) then new_chat(s, nil, false); return true end
		if name == "/" and s.mode ~= "search" then change_mode(s, "search"); return true end
		if name == "escape" and s.mode ~= "search" then
			s.sel = nil; s.settings_focus = nil; return true
		end
		if s.mode == "settings" then return settings_key(s, k) end
		if name == "f10" and k.shift then open_menu(s, nil); return true end
		if name == "up" or name == "down" then nav(s, if name == "up" then -1 else 1); return true end
		if name == "page_up" or name == "page_down" then for _ = 1, 10 do nav(s, if name == "page_up" then -1 else 1); if s.loading then break end end; return true end
		if name == "enter" then activate(s, s.sel); return true end
		if name == "y" and k.ctrl then action(s, "copy-resume-command", nil); return true end
		if s.mode == "projects" then
			-- Space previews here only: in Search it types into the query.
			if name == "space" then action(s, "preview", nil); return true end
			if name == "left" or name == "right" then
				local row = s.rows[s.sel or ""]
				if row and row.kind == "project" then s.expanded[s.sel] = name == "right"; rebuild(s)
				elseif row and row.parent and name == "left" then s.sel = row.parent end
				return true
			end
		elseif s.mode == "search" then
			local before = s.query.text
			if name == "escape" and s.sel then s.sel = nil; return true end
			if name == "escape" then
				if before == "" then change_mode(s, "projects"); return true end
				tf.set(s.query, ""); s.query_all = false
			else
				local handled, all = input.key(s.query, s.query_all, k, tern.runtime.os)
				s.query_all = all
				if not handled then return false end
			end
			if before ~= s.query.text then search_changed(s) end
			return true
		end
		return false
	end,
	event = function(s, ev, cx)
		local id, name = ev.id or "", ev.ev
		if name == "action" and ev.act == "live-agents" then
			local ok, data = pcall(tern.json.decode, ev.value or "")
			if ok and type(data) == "table" and accept_live(s, data) then
				-- A heartbeat repeats the same payload; renew the lease above but skip the rebuild.
				if ev.value ~= s.live_payload then
					s.live_payload = ev.value
					if s.mode == "projects" then rebuild(s) end
					cx:render()
				end
			end
			return
		end
		if name == "action" and ev.act == "follow-cwd" then
			if follow_cwd(s, ev.value) then cx:render() end
			return
		end
		if name == "action" and ev.act == "sidebar-sync" then
			s.shared_active = true
			local state = shared_state()
			if state then apply_shared(s, state) end
			if s.passive then
				s.passive = false
				refresh(s)
			elseif os.time() - (s.refreshed_at or 0) >= 120 then
				refresh(s, true)
			end
			cx:render()
			return
		end
		if name == "action" and ev.act == "sidebar-inactive" then
			s.shared_active = false
			return
		end
		if workspaces.event(s, ev) then
			if ev.act ~= "workspace-agents" or (s.mode == "workspaces" and s.workspaces.visible) then cx:render() end
			return
		end
		if name == "action" and ev.act == "shortcut-state" then
			if s.mode ~= "settings" or s.shortcut_payload == ev.value then return end
			local ok, data = pcall(tern.json.decode, ev.value or "")
			if ok and type(data) == "table" then
				s.shortcut_payload = ev.value
				s.shortcut_bindings = data.bindings
				s.shortcut_error = data.error
				cx:render()
			end
			return
		end
		if s.menu and string.sub(id, 1, 11) ~= "layer.menu." and id ~= "layer.menu" then s.menu = nil end
		if name == "focus" or name == "edit" then
			if s.busy then return end
			local field
			if s.editor and not s.editor.browser then
				if id ~= NAME_FIELD then return end
				if name == "focus" then s.editor.focus = "name" end
				if s.editor.focus ~= "name" then return end
				field = s.editor.name
			elseif not s.editor and not s.picker and not s.confirm and not s.menu and s.mode == "search" and id == SEARCH_FIELD then field = s.query end
			if not field then return end
			if name == "focus" then cx:frame({{"focus", id}})
			else
				local before = field.text
				if input.edit(field, ev) then
					if field == s.query then
						s.query_all = false
						if before ~= field.text then search_changed(s) end
					else s.editor.selected_all = false; s.editor.name_touched = true end
				end
			end
		elseif name == "select" or name == "activate" then
			local item = ev.item or ""
			if s.editor and s.editor.browser then
				local p = s.editor.browser.picker
				p.selected = item
				editor.sync_browser(s.editor)
				if name == "activate" then local _, intent, value = editor.browser_key(s.editor, {name = "enter"} :: any); browser_intent(s, intent, value) end
			elseif s.picker then
				s.picker.selected = item
				if name == "activate" then local a = picker.primary(s.picker); if a then picker_action(s, a.id) end end
			elseif not s.editor and not s.confirm and not s.menu and id == "main.rows" then
				local key = string.match(item, "^main%.rows%.(.+)$") or item
				local row = s.rows[key]
				if row and navigable(row) then s.sel = key; if name == "activate" then activate(s, key) end end
			end
		elseif name == "action" then
			local act, value = ev.act or "", ev.value
			if act == "cancel-launch" or act == "new-chat-launcher" or act == "open-chats" then action(s, act, value)
			elseif string.sub(act, 1, 5) == "open=" then
				local payload = string.sub(act, 6)
				local mode, cwd = string.match(payload, "^([^:]+):?(.*)")
				if mode then s.shared_active = true; s.editor = nil; cancel_flow(s); if cwd ~= "" then s.ctx_cwd = cwd end; change_mode(s, mode) end
			elseif s.picker and not (s.editor and s.editor.browser) then picker_action(s, act)
			elseif s.editor then
				if s.editor.browser then
					if act == "close" or act == "add" or act == "choose-folder" then browser_intent(s, act, nil)
					elseif act == "go" then local _, intent, v = editor.browser_key(s.editor, {name = "enter"} :: any); browser_intent(s, intent, v)
					elseif act == "clear" then
						tf.set(s.editor.browser.picker.query, "")
						s.editor.browser.picker.query_all = false
						browser_query(s)
					end
				elseif act == "editor" then action(s, act, value) end
			elseif s.confirm then
				if act == "confirm" and value then confirm_action(s, value) end
			elseif s.menu then
				if act == "menu" and value then menu_activate(s, value) end
			else
				if value == nil then
					local target = string.match(id, "^main%.rows%.(.+)$")
					if target and s.rows[target] and table.find(menu_ids(s, target), act) then value = fmt.pct(target) end
				end
				action(s, act, value)
			end
		end
		cx:render()
	end,
}

-- An open preview follows the selection, whichever input moved it.
local handle_key, handle_event = panel.key, panel.event
panel.key = function(s, k, cx)
	local handled = handle_key(s, k, cx)
	follow_preview(s)
	return handled
end
panel.event = function(s, ev, cx)
	handle_event(s, ev, cx)
	follow_preview(s)
end
return panel
