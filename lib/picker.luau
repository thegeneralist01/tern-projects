--!strict
-- A keyboard-driven model for Tern's native `picker` sheet. The panel owns one at a time.
local tf = require("./textfield")
local input = require("./input")
local i18n = require("./i18n")
local ui = tern.ui
local picker = {}

export type Item = {
	id: string,
	label: string,
	detail: string?,
	icon: string?,
	tone: string?,
	mono: boolean?,
	badges: {any}?,
	disabled: (boolean | string)?,
	group: string?, -- group label; consecutive items with the same group share a header
	title: string?,
	data: any?,
	facts: {[string]: any}?,
}
export type Action = {id: string, label: string, keys: {string}?, primary: boolean?, danger: boolean?, disabled: (boolean | string)?, ["end"]: boolean?}
export type Picker = {
	kind: string,
	title: string,
	subtitle: string?,
	icon: string?,
	noun: string,
	placeholder: string?,
	items: {Item},
	query: tf.Field?,
	query_all: boolean,
	filter: boolean, -- false: the query is not a filter (folder path entry)
	selected: string?,
	current: {string},
	state: string,
	message: string?,
	empty: string?,
	actions: {Action},
	total: number?,
	columns: {any}?,
	layout: string?,
	busy_label: string?,
	data: any,
}

function picker.new(spec: any): Picker
	local p: Picker = {
		kind = spec.kind,
		title = spec.title,
		subtitle = spec.subtitle,
		icon = spec.icon,
		noun = spec.noun or i18n.t("common.default_noun", "items"),
		placeholder = spec.placeholder,
		items = spec.items or {},
		query = if spec.search then tf.new(spec.query or "") else nil,
		query_all = false,
		filter = spec.filter ~= false,
		selected = spec.selected,
		current = spec.current or {},
		state = spec.state or "ready",
		message = spec.message,
		empty = spec.empty,
		actions = spec.actions or {},
		total = spec.total,
		data = spec.data,
		columns = spec.columns,
		layout = spec.layout,
		busy_label = spec.busy_label,
	}
	picker.settle(p)
	return p
end

local function lower(s: string): string return string.lower(s) end

-- Fuzzy score: substring matches rank first, then ordered subsequence matches with
-- bonuses for consecutive characters and word starts. nil when q is not a subsequence.
local function fuzzy_score(text: string, q: string): number?
	if q == "" then return 0 end
	local t = lower(text)
	local pos = string.find(t, q, 1, true)
	if pos then
		return 1000 - pos * 2 - math.min(#t - #q, 60)
	end
	local qi, score, streak, prev = 1, 0, 0, -2
	for i = 1, #t do
		if qi > #q then break end
		if string.sub(t, i, i) == string.sub(q, qi, qi) then
			local bonus = if i == prev + 1 then 6 + streak * 2 else 0
			if i == 1 or string.match(string.sub(t, i - 1, i - 1), "[%s%p]") then bonus += 4 end
			score += 10 + bonus - math.min(i - qi, 24)
			streak = if i == prev + 1 then streak + 1 else 0
			prev = i
			qi += 1
		end
	end
	if qi <= #q then return nil end
	return score
end

-- Items matching the query, best match first: every whitespace token must match the
-- label or detail by substring or fuzzy subsequence. Ties keep catalog order.
function picker.visible(p: Picker): {Item}
	local q = if p.query and p.filter then lower((string.gsub(p.query.text, "^%s+", ""))) else ""
	q = string.gsub(q, "%s+$", "")
	if q == "" then return p.items end
	local tokens = {}
	for tok in string.gmatch(q, "%S+") do table.insert(tokens, tok) end
	local scored = {}
	for index, it in p.items do
		local label, detail = lower(it.label), lower(it.detail or "")
		local total, ok = 0, true
		local phrase_label = fuzzy_score(label, q)
		local phrase_detail = fuzzy_score(detail, q)
		if phrase_label then total += phrase_label + 200
		elseif phrase_detail then total += phrase_detail * 0.7 + 140 end
		for _, tok in tokens do
			local a = fuzzy_score(label, tok)
			local b = fuzzy_score(detail, tok)
			local best = nil
			if a and b then best = math.max(a, b * 0.7)
			elseif a then best = a
			elseif b then best = b * 0.7 end
			if not best then ok = false; break end
			total += best
		end
		if ok then table.insert(scored, {item = it, score = total, index = index}) end
	end
	table.sort(scored, function(a, b)
		if a.score ~= b.score then return a.score > b.score end
		return a.index < b.index
	end)
	local out = {}
	for _, entry in scored do table.insert(out, entry.item) end
	return out
end

local function enabled(it: Item): boolean return not it.disabled end

-- Keep the selection on a visible item, preferring the first enabled one.
function picker.settle(p: Picker)
	local vis = picker.visible(p)
	for _, it in vis do if it.id == p.selected then return end end
	p.selected = nil
	for _, it in vis do if enabled(it) then p.selected = it.id; return end end
	if vis[1] then p.selected = vis[1].id end
end

function picker.selected_item(p: Picker): Item?
	for _, it in picker.visible(p) do if it.id == p.selected then return it end end
	return nil
end

function picker.move(p: Picker, dir: number, count: number?)
	local vis = picker.visible(p)
	if #vis == 0 then return end
	local idx = 0
	for i, it in vis do if it.id == p.selected then idx = i end end
	for _ = 1, count or 1 do
		local next = idx + dir
		if next < 1 or next > #vis then break end
		idx = next
	end
	p.selected = vis[math.max(1, idx)].id
end

function picker.primary(p: Picker): Action?
	for _, a in p.actions do if a.primary then return a end end
	return nil
end

-- Match keyboard availability to the native action bar.
local function actionable(p: Picker, a: Action): boolean
	if a.disabled or p.state == "loading" then return false end
	if a.primary and p.filter then
		local selected = picker.selected_item(p)
		if not selected or selected.disabled then return false end
	end
	return true
end

-- Returns handled, then an intent: an action id, "query" when the query text changed, or nil.
function picker.key(p: Picker, k: Key): (boolean, string?)
	local name = k.name
	if name == "escape" then return true, "close" end
	if name == "up" or name == "down" then picker.move(p, if name == "up" then -1 else 1); return true, nil end
	if name == "page_up" or name == "page_down" then picker.move(p, if name == "page_up" then -1 else 1, 8); return true, nil end
	if name == "home" and not p.query then local v = picker.visible(p); if v[1] then p.selected = v[1].id end; return true, nil end
	if name == "end" and not p.query then local v = picker.visible(p); if #v > 0 then p.selected = v[#v].id end; return true, nil end
	if name == "enter" then
		if k.meta or k.ctrl then
			for _, a in p.actions do
				for _, key in a.keys or {} do
					if ((key == "cmd+enter" and k.meta) or (key == "ctrl+enter" and k.ctrl and not k.meta)) then
						return true, if actionable(p, a) then a.id else nil
					end
				end
			end
		end
		local a = picker.primary(p)
		return true, if a and actionable(p, a) then a.id else nil
	end
	-- Action shortcuts named with a single modifier chord, e.g. "cmd+backspace".
	for _, a in p.actions do
		for _, key in a.keys or {} do
			local mod, base = string.match(key, "^(%a+)%+(.+)$")
			if base == name and ((mod == "cmd" and k.meta) or (mod == "ctrl" and k.ctrl and not k.meta)) and not (mod == "cmd" and base == "enter") then return true, if actionable(p, a) then a.id else nil end
		end
	end
	if p.query then
		local before = p.query.text
		local handled, all = input.key(p.query, p.query_all, k, tern.runtime.os)
		p.query_all = all
		if p.query.text ~= before then
			if p.filter then picker.settle(p) end
			return true, "query"
		end
		return handled or true, nil
	end
	return true, nil
end

-- The native sheet. `tone_of` maps an item to its icon tone (harness colors), when given.
function picker.view(p: Picker, busy: boolean?): any
	local vis = picker.visible(p)
	local items, order = {}, {}
	local group: string? = nil
	for _, it in vis do
		if it.group and it.group ~= group then
			table.insert(order, {group = "g:" .. it.group, label = it.group})
		end
		group = it.group
		table.insert(items, {
			id = it.id,
			label = it.label,
			detail = it.detail,
			icon = it.icon,
			tone = it.tone,
			mono = it.mono,
			badges = it.badges,
			disabled = it.disabled,
			title = it.title,
			facts = it.facts,
		})
		table.insert(order, it.id)
	end
	local actions = {}
	for _, a in p.actions do
		local disabled = a.disabled
		if busy and not disabled and a.id ~= "close" then disabled = true end
		if a.primary and not disabled then
			local sel = picker.selected_item(p)
			if p.filter and (not sel or sel.disabled) then disabled = true end
		end
		local label = if busy and a.id == "close" then i18n.t("common.hide", "Hide") elseif busy and a.primary and p.busy_label then p.busy_label else a.label
		table.insert(actions, {id = a.id, label = label, keys = a.keys, primary = a.primary, danger = a.danger, ["end"] = a["end"], disabled = disabled})
	end
	local props: any = {
		key = "picker:" .. p.kind,
		size = "md",
		preview = "none",
		title = p.title,
		subtitle = p.subtitle,
		icon = p.icon,
		noun = p.noun,
		placeholder = p.placeholder,
		items = items,
		order = order,
		selected = p.selected,
		current = p.current,
		state = p.state,
		message = p.message,
		empty = p.empty,
		total = if p.total and p.total ~= #vis then p.total else nil,
		actions = actions,
		columns = p.columns,
		layout = p.layout,
		role = "tern-projects.picker",
	}
	if p.query then
		props.query = p.query.text
		props.cursor = tf.utf16(p.query)
	end
	return ui.node("picker", props)
end

return picker
