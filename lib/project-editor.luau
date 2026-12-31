--!strict
-- Create/Edit project draft: the form overlay and its Add folder picker.
-- The panel owns requests and commits; this module owns the draft, focus and rendering.
local tf = require("./textfield")
local input = require("./input")
local fmt = require("./fmt")
local i18n = require("./i18n")
local c = require("./ui")
local picker = require("./picker")
local ui = tern.ui
local editor = {}

-- Remote source folders are stored as `ssh://<host><absolute remote path>`.
local function remote_parts(folder: string): (string?, string?)
	if type(folder) ~= "string" or string.sub(folder, 1, 6) ~= "ssh://" then return nil, nil end
	local host, path = string.match(string.sub(folder, 7), "^([^/]+)(/.*)$")
	return host, path
end
editor.remote_parts = remote_parts
local function folder_text(folder: string): string
	local host, path = remote_parts(folder)
	if host then return host .. " · " .. tostring(path) end
	return fmt.path(folder)
end
editor.folder_text = folder_text

local ICONS = {
	{id = "folder", label = "Folder"},
	{id = "code", label = "Code"},
	{id = "terminal", label = "Terminal"},
	{id = "puzzle", label = "Puzzle"},
	{id = "wrench", label = "Wrench"},
	{id = "rocket", label = "Rocket"},
}
editor.ICONS = ICONS

function editor.new(project: any?): any
	local p = project or {}
	-- Decoded JSON arrays have a protected metatable; drafts must own plain tables.
	local folders: {string} = {}
	local missing = {}
	for _, path in p.folders or {} do
		table.insert(folders, path)
		if not remote_parts(path) then
			local ok, exists = pcall(tern.fs.exists, path)
			if ok and not exists then missing[path] = true end
		end
	end
	return {
		id = p.id,
		name = tf.new(p.name or ""),
		name_touched = p.name ~= nil and p.name ~= "",
		icon = p.icon or "folder",
		folders = folders,
		missing = missing,
		focus = "name",
		selected_all = p.name ~= nil and p.name ~= "",
		attempted = false,
		error = nil,
		browser = nil,
	}
end

function editor.valid(d: any): boolean
	return string.match(d.name.text, "%S") ~= nil and #d.folders > 0
end

function editor.has_folder(d: any, path: string): boolean
	for _, folder in d.folders do
		if fmt.same_path(folder, path) then return true end
	end
	return false
end

-- Adds a folder, naming an unnamed draft after its first folder.
function editor.add_folder(d: any, path: string)
	if not editor.has_folder(d, path) then table.insert(d.folders, path) end
	if not d.name_touched and not string.match(d.name.text, "%S") then
		local _, remote_path = remote_parts(path)
		tf.set(d.name, fmt.basename(remote_path or fmt.path(path)))
		d.selected_all = true
	end
end

-- Focusable controls in visual order.
function editor.controls(d: any): {string}
	local out = {"name"}
	table.insert(out, "icon=" .. d.icon)
	for i in d.folders do
		if i > 1 then table.insert(out, "primary=" .. tostring(i)) end
		table.insert(out, "remove-folder=" .. tostring(i))
	end
	table.insert(out, "add-folder"); table.insert(out, "add-remote-folder"); table.insert(out, "cancel"); table.insert(out, "save")
	return out
end

local function focus_valid(d: any)
	if not table.find(editor.controls(d), d.focus) then d.focus = "add-folder" end
end

-- Applies a form action; returns an intent for the panel: "save", "cancel", "browse" or nil.
function editor.action(d: any, act: string, value: string?): string?
	local control = if value then act .. "=" .. value else act
	if table.find(editor.controls(d), control) then d.focus = control; d.selected_all = false end
	if act == "icon" then
		d.selected_all = false
		for _, icon in ICONS do
			if icon.id == value then d.icon = value; d.focus = "icon=" .. value end
		end
	elseif act == "primary" then
		local p = table.remove(d.folders, tonumber(value) or 0)
		if p then table.insert(d.folders, 1, p) end
		d.focus = "remove-folder=1"
	elseif act == "remove-folder" then
		table.remove(d.folders, tonumber(value) or 0)
		focus_valid(d)
	elseif act == "add-folder" then return "browse"
	elseif act == "add-remote-folder" then return "browse-remote"
	elseif act == "save" then
		d.attempted = true
		if editor.valid(d) then return "save" end
		d.focus = if string.match(d.name.text, "%S") then "add-folder" else "name"
	elseif act == "cancel" then return "cancel" end
	return nil
end

-- Keyboard for the form (not the folder picker). Returns handled, intent, value.
function editor.key(d: any, k: Key): (boolean, string?, string?)
	local name = k.name
	if name == "escape" then return true, "cancel", nil end
	if name == "enter" and (k.meta or k.ctrl) then return true, "save", nil end
	if name == "tab" then
		local controls = editor.controls(d)
		local idx = table.find(controls, d.focus) or 1
		d.focus = controls[(idx - 1 + (if k.shift then -1 else 1)) % #controls + 1]
		d.selected_all = false
		return true, "focus", d.focus
	end
	local act, value = string.match(d.focus, "^([^=]+)=(.*)$")
	act = act or d.focus
	if act == "icon" and (name == "left" or name == "right") then
		local idx = 1
		for i, icon in ICONS do if icon.id == value then idx = i end end
		idx = math.clamp(idx + (if name == "left" then -1 else 1), 1, #ICONS)
		d.icon = ICONS[idx].id
		d.focus = "icon=" .. d.icon
		return true, nil, nil
	end
	if d.focus == "name" then
		if name == "enter" then return true, "save", nil end
		local before = d.name.text
		local handled, all = input.key(d.name, d.selected_all, k, tern.runtime.os)
		d.selected_all = all
		if d.name.text ~= before then d.name_touched = true end
		return handled or true, nil, nil
	end
	if name == "enter" or name == "space" or k.text == " " then return true, act, value end
	if name == "up" or name == "down" then
		local controls = editor.controls(d)
		local idx = table.find(controls, d.focus) or 1
		d.focus = controls[math.clamp(idx + (if name == "up" then -1 else 1), 1, #controls)]
		return true, "focus", d.focus
	end
	return true, nil, nil
end

local function act(a: string): string return "editor=" .. fmt.pct(a) end

function editor.view(d: any, busy: boolean): any
	local f = d.focus
	local name_blank = not string.match(d.name.text, "%S")
	local body: {any} = {}
	table.insert(body, c.label(i18n.t("editor.name_label", "Name")))
	table.insert(body, ui.node("input", {
		key = "name",
		text = d.name.text,
		cursor = tf.utf16(d.name),
		anchor = if d.selected_all then 0 else nil,
		placeholder = i18n.t("editor.name_placeholder", "e.g. Archivr"),
		aria = i18n.t("editor.name_aria", "Project name"),
		role = if (d.attempted or d.name_touched) and name_blank then "tern-projects.field-invalid" else "tern-projects.field",
	}))
	if (d.attempted or d.name_touched) and name_blank then table.insert(body, c.note(i18n.t("editor.name_required", "Enter a project name."), "error")) end

	local icon_label = i18n.t("editor.icon.folder", "Folder")
	for _, icon in ICONS do if icon.id == d.icon then icon_label = i18n.t("editor.icon." .. icon.id, icon.label) end end
	table.insert(body, c.label(i18n.t("editor.icon_label", "Icon"), icon_label))
	local tiles = {}
	for _, icon in ICONS do
		local label = i18n.t("editor.icon." .. icon.id, icon.label)
		local cls = "tp-ico"
		if d.icon == icon.id then cls ..= " on" end
		if f == "icon=" .. icon.id then cls ..= " kfocus" end
		table.insert(tiles, ui.el("button", {key = icon.id, class = cls, title = label, aria = label, attrs = {role = "radio", tabindex = if d.icon == icon.id then "0" else "-1", ["aria-checked"] = if d.icon == icon.id then "true" else "false"}, actions = {click = act("icon=" .. icon.id)}}, {ui.node("icon", {name = icon.id})}))
	end
	table.insert(body, ui.el("div", {class = "tp-icons", attrs = {role = "radiogroup", ["aria-label"] = i18n.t("editor.icon_group_aria", "Project icon")}}, tiles))

	table.insert(body, c.label(i18n.t("editor.source_folders", "Source folders"), if #d.folders > 1 then i18n.plural("editor.folder_count", #d.folders, "{count} folder", "{count} folders") else nil))
	local rows = {}
	local remote_count = 0
	for i, path in d.folders do
		local host, remote_path = remote_parts(path)
		if host then remote_count += 1 end
		local missing = d.missing and d.missing[path]
		local icon = if host then "server" elseif missing then "warn" elseif i == 1 then "folder-open" else "folder"
		local shown_path = fmt.path(path)
		local title = if host then i18n.t("editor.remote_folder_title", "Remote folder on {host}: {path}", { host = host, path = tostring(remote_path) }) elseif missing then i18n.t("editor.missing_folder_title", "{path} — Folder not found", { path = shown_path }) else shown_path
		local kids: {any} = {
			ui.node("icon", {name = icon, tone = if missing then "warning" else nil, title = if missing then i18n.t("editor.folder_not_found", "Folder not found") elseif host then i18n.t("editor.remote_folder_short", "Remote folder") else nil}),
			ui.node("text", {text = folder_text(path), truncate = "middle", title = title, role = "tern-projects.path", grow = 1}),
		}
		local primary = if i == 1
			then ui.el("span", {class = "tp-tag", text = i18n.t("editor.primary_tag", "Primary"), title = if host then i18n.t("editor.primary_hint_remote", "New chats start here on {host}", { host = host }) else i18n.t("editor.primary_hint_local", "New chats start here")})
			else c.icon_button("arrow-up", act("primary=" .. tostring(i)), i18n.t("editor.make_primary", "Make primary"), {variant = "ghost", size = "xs", focused = f == "primary=" .. tostring(i), disabled = busy})
		table.insert(kids, ui.el("div", {class = "tp-folder-slot"}, {primary}))
		table.insert(kids, c.icon_button("x", act("remove-folder=" .. tostring(i)), i18n.t("editor.remove_folder", "Remove {folder}", { folder = folder_text(path) }), {variant = "ghost", size = "xs", focused = f == "remove-folder=" .. tostring(i), disabled = busy}))
		table.insert(rows, ui.el("div", {key = path, class = "tp-folder" .. (if i == 1 then " primary" else "")}, kids))
	end
	if #d.folders == 0 then
		table.insert(rows, ui.el("div", {class = "tp-folder empty" .. (if d.attempted then " invalid" else "")}, {
			ui.node("icon", {name = "folder-plus"}),
			ui.el("span", {class = "tp-folder-empty", text = i18n.t("editor.empty_folders", "Add the folder where this project's chats run.")}),
		}))
	end
	table.insert(body, ui.el("div", {class = "tp-folders"}, rows))
	if #d.folders > 0 then
		local note = if #d.folders == 1 then i18n.t("editor.folders_note_one", "New chats start in the primary folder. Chats from this folder, including subfolders, appear here.") else i18n.t("editor.folders_note_many", "New chats start in the primary folder. Chats from these folders, including subfolders, appear here.")
		if remote_count > 0 then note ..= i18n.t("editor.folders_note_remote", " Remote folders open chats on their host over SSH.") end
		if d.id then
			note ..= i18n.t("editor.retained_chats_note", " Previously matched chats stay until you choose Re-match project chats… from the project menu.")
			table.insert(body, ui.el("div", {class = "tp-note-row"}, {
				ui.el("div", {class = "tp-note", text = note}),
				c.info(i18n.t("panel.project.rematch_info", "Projects keep chats from folders you removed or replaced. Re-match project chats… makes chats match only the current folders. Manually moved chats, pins, archive and unread state stay, and nothing is deleted.")),
			}))
		else
			table.insert(body, c.note(note))
		end
	end
	table.insert(body, ui.el("div", {class = "tp-row"}, {
		c.button(i18n.t("editor.add_folder_btn", "Add folder…"), act("add-folder"), {icon = "plus", size = "sm", focused = f == "add-folder", disabled = busy}),
		c.button(i18n.t("editor.add_remote_folder_btn", "Add remote folder…"), act("add-remote-folder"), {icon = "server", size = "sm", focused = f == "add-remote-folder", disabled = busy}),
	}))
	if d.error then table.insert(body, c.banner("editor-error", "error", "warn", d.error)) end
	local save_label = if d.id then i18n.t("editor.save_changes", "Save changes") else i18n.t("editor.create_project", "Create project")
	local footer = c.footer({
		c.button(i18n.t("common.cancel", "Cancel"), act("cancel"), {variant = "ghost", focused = f == "cancel", disabled = busy}),
		c.grow(),
		c.button(if busy then i18n.t("common.saving", "Saving…") else save_label, act("save"), {variant = "primary", focused = f == "save", disabled = busy or not editor.valid(d), title = if editor.valid(d) then (if tern.runtime.os == "macos" then "⌘⏎" else "Ctrl+Enter") else i18n.t("editor.save_disabled_title", "Add a name and at least one folder")}),
	})
	return ui.node("overlay", {key = "editor", modal = true, size = "md", head = if d.id then i18n.t("editor.edit_project", "Edit project") else i18n.t("editor.create_project", "Create project"), role = "tern-projects.dialog"}, {
		ui.el("div", {key = "form", class = "tp-form"}, body),
		footer,
	})
end

-- Folder picker -------------------------------------------------------------------------
-- The field names a folder. Typing after the last "/" filters that folder's subfolders, so
-- paths complete as they are typed; the panel lists a new parent folder when the text leaves
-- the current one.

function editor.open_browser(d: any, start: string?)
	local b = {
		listing = nil, -- canonical path of the folder whose subfolders are listed
		parent = nil,
		entries = {},
		total = 0,
		filter = "",
		gen = 0,
		busy = false,
		error = nil,
		loaded = false,
		target = nil,
	}
	b.picker = picker.new({
		kind = "folder",
		title = if d.launch_only then i18n.t("editor.browser_title_launch", "New chat") else i18n.t("editor.browser_title_add", "Add folder"),
		subtitle = if d.launch_only then i18n.t("editor.browser_subtitle_launch", "Choose a starting folder") elseif string.match(d.name.text, "%S") then i18n.t("editor.browser_subtitle_named", "To {name}", { name = d.name.text }) else i18n.t("editor.browser_subtitle_default", "Choose a source folder"),
		icon = "folder-plus",
		noun = i18n.t("editor.browser_noun", "folders"),
		search = true,
		query = if start then fmt.path(start) else "",
		filter = false,
		placeholder = i18n.t("editor.browser_placeholder", "Type a path, like ~/work/app"),
		state = "loading",
		items = {},
		actions = {},
	})
	d.browser = b
	editor.sync_browser(d)
end

-- Splits field text into the folder it names and the partial name typed after it.
function editor.split(text: string): (string?, string)
	local windows = tern.runtime.os == "windows"
	local dir, base = string.match(text, if windows then "^(.*)[/\\]([^/\\]*)$" else "^(.*)/([^/]*)$")
	if dir == nil then return nil, text end
	-- D: is drive-relative on Windows; D:\ is the root, even before a partial name.
	if dir == "" or (windows and string.match(dir, "^%a:$")) then
		dir = string.sub(text, 1, #dir + 1)
	end
	return dir, base :: string
end

function editor.parent(path: string): string?
	local windows = tern.runtime.os == "windows"
	local trimmed = string.gsub(path, if windows then "[/\\]+$" else "/+$", "")
	-- A network share root has no browsable parent.
	if windows and string.match(trimmed, "^[/\\][/\\][^/\\]+[/\\][^/\\]+$") then return nil end
	local dir = editor.split(trimmed)
	return dir
end

-- Whether `dir` (as typed) names the listed folder.
function editor.is_listing(b: any, dir: string?): boolean
	if not dir or not b.listing then return false end
	local shown = fmt.path(b.listing)
	if tern.runtime.os == "windows" then
		return fmt.same_path(dir, b.listing) or fmt.same_path(dir, shown)
	end
	return dir == b.listing or dir == shown
end

-- Rebuilds picker rows and actions from the browser state.
function editor.sync_browser(d: any)
	local b = d.browser
	if not b then return end
	local p = b.picker
	p.title = if d.launch_only then i18n.t("editor.browser_title_launch", "New chat") else i18n.t("editor.browser_title_add", "Add folder")
	p.subtitle = if d.launch_only then i18n.t("editor.browser_subtitle_launch", "Choose a starting folder") elseif string.match(d.name.text, "%S") then i18n.t("editor.browser_subtitle_named", "To {name}", { name = d.name.text }) else i18n.t("editor.browser_subtitle_default", "Choose a source folder")
	p.noun = i18n.t("editor.browser_noun", "folders")
	p.placeholder = i18n.t("editor.browser_placeholder", "Type a path, like ~/work/app")
	local q = string.lower(b.filter or "")
	local items = {}
	if q == "" and b.listing then
		table.insert(items, {id = "use:" .. b.listing, label = i18n.t("editor.browser_use", "Use “{name}”", { name = fmt.basename(fmt.path(b.listing)) }), detail = fmt.path(b.listing), icon = "check", data = {path = b.listing, use = true}})
	end
	if q == "" and b.parent then table.insert(items, {id = "parent:" .. b.parent, label = i18n.t("editor.browser_parent", "Parent folder"), detail = fmt.path(b.parent), icon = "arrow-up", data = {path = b.parent, parent = true}}) end
	local matches = {}
	for _, entry in b.entries do
		local name = string.lower(entry.name)
		local prefix = q == "" or string.sub(name, 1, #q) == q
		if prefix or string.find(name, q, 1, true) then
			table.insert(matches, {id = "dir:" .. entry.path, label = entry.name, icon = "folder", tone = if string.sub(entry.name, 1, 1) == "." then "muted" else nil, detail = if editor.has_folder(d, entry.path) then i18n.t("editor.browser_in_project", "In project") else nil, data = entry, prefix = prefix})
		end
	end
	table.sort(matches, function(a, b)
		local ah, bh = string.sub(a.label, 1, 1) == ".", string.sub(b.label, 1, 1) == "."
		if ah ~= bh then return not ah end
		if a.prefix ~= b.prefix then return a.prefix end
		local an, bn = string.lower(a.label), string.lower(b.label)
		if an == bn then return a.id < b.id end
		return an < bn
	end)
	for _, it in matches do table.insert(items, it) end
	if q == "" and #b.entries < b.total then
		table.insert(items, {id = "more", label = i18n.t("editor.browser_show_more", "Show more folders"), detail = i18n.t("editor.browser_more_detail", "{count} more", { count = b.total - #b.entries }), icon = "more"})
	end
	p.items = items
	p.state = if b.error then "error" elseif not b.loaded then "loading" else "ready"
	p.message = if b.error and string.find(string.lower(b.error), "not an existing directory", 1, true)
		then i18n.t("editor.browser_not_found", "No folder at {path}. Check the path or choose a parent folder.", { path = p.query.text })
		else b.error
	p.empty = if q ~= "" then i18n.t("editor.browser_empty_filter", "No folders match “{filter}”", { filter = b.filter }) else i18n.t("editor.browser_empty", "No subfolders")
	picker.settle(p)
	-- Both the primary action and keyboard acceptance use the highlighted row only.
	local sel = picker.selected_item(p)
	local target = if sel and sel.data then sel.data.path else nil
	b.target = if b.busy or b.error then nil else target
	local exists = b.target ~= nil and editor.has_folder(d, b.target)
	local name = if b.target then fmt.basename(fmt.path(b.target)) else nil
	p.actions = {
		{id = "close", label = if d.launch_only then i18n.t("common.cancel", "Cancel") else i18n.t("common.back", "Back"), keys = {"esc"}},
	}
	local windows = tern.runtime.os == "windows"
	if windows then
		table.insert(p.actions, {id = "choose-folder", label = i18n.t("editor.browser_choose", "Browse…"), keys = {"ctrl+o"}, disabled = b.picking == true})
	end
	-- On narrow Windows sidebars keep one confirmation button, not two.
	if not windows or (sel and not (sel.data and sel.data.use)) then
		table.insert(p.actions, {id = "go", label = if sel and sel.data and sel.data.use then i18n.t("editor.browser_go_use", "Use this folder") elseif sel and sel.id == "more" then i18n.t("editor.browser_go_more", "Show more") else i18n.t("editor.browser_go_open", "Open folder"), keys = {"enter"}, disabled = b.busy or b.error ~= nil or not sel})
	end
	table.insert(p.actions, {id = "add", label = if exists then i18n.t("editor.browser_add_exists", "Already in project") elseif name and not windows then (if d.launch_only then i18n.t("editor.browser_add_launch_named", "Start in “{name}”", { name = name }) else i18n.t("editor.browser_add_named", "Add “{name}”", { name = name })) else (if d.launch_only then i18n.t("editor.browser_add_launch", "Start here") else i18n.t("editor.browser_add", "Add folder")), keys = {if tern.runtime.os == "macos" then "cmd+enter" else "ctrl+enter"}, primary = true, disabled = (b.target == nil or exists)})
end

-- Folder picker keys. Returns handled, a browser intent, and a path for open/complete.
function editor.browser_key(d: any, k: Key): (boolean, string?, string?)
	local b = d.browser
	local p = b.picker
	if b.busy and (k.name == "enter" or k.name == "tab") then return true, nil, nil end
	if k.name == "enter" and (k.meta or k.ctrl) then
		editor.sync_browser(d)
		return true, if b.target and not editor.has_folder(d, b.target) then "add" else nil, nil
	end
	if k.name == "enter" or k.name == "tab" then
		local it = picker.selected_item(p)
		if it and it.data and it.data.use then
			if k.name == "enter" and not editor.has_folder(d, it.data.path) then return true, "add", nil end
			return true, nil, nil
		end
		if it and it.data and it.data.parent then return true, "open", it.data.path end
		if it and it.id == "more" then return true, "more", nil end
		if it and it.data then return true, if k.name == "tab" then "complete" else "open", it.data.path end
		-- Nothing to pick: resolve the typed text as a folder (reports why it can't be opened).
		if k.name == "enter" and p.query.text ~= "" then return true, "browse", nil end
		return true, nil, nil
	end
	local handled, intent = picker.key(p, k)
	if intent == "query" then return true, "query", nil end
	if intent == "close" then return true, "close", nil end
	if intent == "add" or intent == "choose-folder" then return true, intent, nil end
	if intent == nil then editor.sync_browser(d) end
	return handled, nil, nil
end

return editor
