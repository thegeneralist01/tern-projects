--!strict
-- Formatting helpers: ages, agent labels/icons, percent-encoding, snippet spans.

local i18n = require("./i18n")
local fmt = {}

local MONTHS = {"Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"}

-- Compact age from a millisecond timestamp: now, 5m, 3h, 2d, then a calendar date.
function fmt.age(ms: number): string
	local now = os.time()
	local diff = now * 1000 - ms
	if diff < 60000 then
		return i18n.t("time.now", "now")
	elseif diff < 3600000 then
		return i18n.t("time.min_short", "{n}m", { n = math.floor(diff / 60000) })
	elseif diff < 86400000 then
		return i18n.t("time.hour_short", "{n}h", { n = math.floor(diff / 3600000) })
	elseif diff < 604800000 then
		return i18n.t("time.day_short", "{n}d", { n = math.floor(diff / 86400000) })
	end
	local t = os.date("*t", math.floor(ms / 1000)) :: any
	local this_year = (os.date("*t", now) :: any).year
	local month = i18n.t("time.months." .. tostring(t.month), MONTHS[t.month])
	if t.year == this_year then return i18n.t("time.date_md", "{month} {day}", { month = month, day = t.day }) end
	return i18n.t("time.date_my", "{month} {year}", { month = month, year = t.year })
end

-- Long relative time for sentences: "just now", "5 minutes ago", "on Mar 2".
function fmt.ago(ms: number): string
	local diff = os.time() * 1000 - ms
	if diff < 60000 then return i18n.t("time.just_now", "just now") end
	if diff < 3600000 then return i18n.plural("time.min_ago", math.floor(diff / 60000), "{count} minute ago", "{count} minutes ago") end
	if diff < 86400000 then return i18n.plural("time.hour_ago", math.floor(diff / 3600000), "{count} hour ago", "{count} hours ago") end
	if diff < 604800000 then return i18n.plural("time.day_ago", math.floor(diff / 86400000), "{count} day ago", "{count} days ago") end
	return i18n.t("time.on_date", "on {date}", { date = fmt.age(ms) })
end

function fmt.plural(n: number, one: string, many: string?): string
	return tostring(n) .. " " .. (if n == 1 then one else (many or (one .. "s")))
end

local home_dir: string? = nil
local function is_windows(): boolean
	return type(tern) == "table" and tern.runtime ~= nil and tern.runtime.os == "windows"
end
local function looks_windows_path(p: string): boolean
	return string.match(p, "^%a:[\\/]") ~= nil or string.sub(p, 1, 2) == "\\\\"
end
local function trim_sep(p: string): string
	return (string.gsub(p, "[\\/]+$", ""))
end
local function path_key(p: string): string
	local out = trim_sep(p)
	if is_windows() then return string.lower((string.gsub(out, "/", "\\"))) end
	return out
end

-- A path as people type it: the home directory as ~, macOS /private/{tmp,var} aliases unwrapped,
-- and local Windows paths with backslashes.
function fmt.path(p: string): string
	local win = is_windows()
	if home_dir == nil then
		home_dir = if win then (tern.getenv("USERPROFILE") or tern.getenv("HOME") or "") else (tern.getenv("HOME") or "")
	end
	local h = home_dir :: string
	local out = p
	if win and looks_windows_path(out) then
		out = (string.gsub(out, "/", "\\"))
		local hw = trim_sep((string.gsub(h, "/", "\\")))
		if #hw > 1 and string.match(hw, "^%a:$") == nil then
			local lower_out, lower_home = string.lower(out), string.lower(hw)
			if lower_out == lower_home then return "~" end
			if string.sub(lower_out, 1, #lower_home + 1) == lower_home .. "\\" then
				return "~" .. string.sub(out, #hw + 1)
			end
		end
		return out
	end
	if not win then
		for _, alias in {"/tmp", "/var"} do
			local real = "/private" .. alias
			if out == real or string.sub(out, 1, #real + 1) == real .. "/" then out = string.sub(out, 9); break end
		end
	end
	if h ~= "" and h ~= "/" then
		local hp = trim_sep(h)
		if hp ~= "" and string.match(hp, "^%a:$") == nil then
			if out == hp then return "~" end
			if string.sub(out, 1, #hp + 1) == hp .. "/" then return "~" .. string.sub(out, #hp + 1) end
		end
	end
	return out
end

-- Whether two paths name the same local folder for project-editor decisions.
function fmt.same_path(a: string, b: string): boolean
	return path_key(a) == path_key(b)
end

function fmt.sep(): string
	return if is_windows() then "\\" else "/"
end

function fmt.basename(p: string): string
	local trimmed = string.gsub(p, "[/\\]+$", "")
	return string.match(trimmed, "([^/\\]+)$") or p
end

-- Agent display label.
function fmt.agent_label(agent: string): string
	if agent == "codex" then return "Codex"
	elseif agent == "claude" then return "Claude Code"
	elseif agent == "omp" then return "OMP"
	elseif agent == "pi" then return "Pi"
	elseif agent == "opencode" then return "OpenCode"
	elseif agent == "cursor" then return "Cursor"
	elseif agent == "agy" then return "Antigravity CLI"
	elseif agent == "custom" then return i18n.t("agent.custom", "Custom command")
	elseif agent == "terminal" then return i18n.t("agent.terminal", "Terminal")
	else return agent end
end

-- Agent icon name for ui.node icon prop.
function fmt.agent_icon(agent: string): string
	if agent == "codex" then return "app-codex"
	elseif agent == "claude" then return "app-claude"
	elseif agent == "omp" then return "app-omp"
	elseif agent == "pi" then return "pi-mark"
	elseif agent == "opencode" then return "terminal"
	elseif agent == "agy" then return "sparkle"
	elseif agent == "cursor" then return "cursor"
	elseif agent == "custom" then return "terminal"
	elseif agent == "terminal" then return "terminal"
	else return "history" end
end

function fmt.agent_tone(agent: string, style: string?): string?
	if style == "monochrome" then return nil end
	local tones = { omp = "accent", claude = "warning", codex = "success", pi = "info", opencode = "user", cursor = "accent", agy = "info", custom = "accent", terminal = "muted" }
	return (tones :: {[string]: string})[agent]
end

-- Percent-encode every byte outside [A-Za-z0-9-_.~].
function fmt.pct(s: string): string
	return (string.gsub(s, "[^A-Za-z0-9%-_.~]", function(c)
		return string.format("%%%02X", string.byte(c))
	end))
end

-- Percent-decode a string.
function fmt.unpct(s: string): string
	return (string.gsub(s, "%%(%x%x)", function(h)
		return string.char(tonumber(h, 16) :: number)
	end))
end

-- Backend stderr as a sentence: no "error:" prefix, trimmed, capitalized.
function fmt.error(err: string): string
	local msg = string.gsub((string.gsub(err, "^%s*[Ee]rror:%s*", "")), "%s+$", "")
	return string.upper(string.sub(msg, 1, 1)) .. string.sub(msg, 2)
end

-- Removes `prefix` (compared without highlight markers) from the start of a marked snippet.
local function strip_prefix(s: string, prefix: string): string
	local plain = string.gsub(s, "[\1\2]", "")
	local p = string.gsub(prefix, "%s+", " ")
	if p == "" or #plain <= #p or string.sub(plain, 1, #p) ~= p then return s end
	local out, seen, i = {}, 0, 1
	while i <= #s and seen < #p do
		local ch = string.sub(s, i, i)
		if ch == "\1" or ch == "\2" then table.insert(out, ch) else seen += 1 end
		i += 1
	end
	local rest = string.gsub(string.sub(s, i), "^[%s%p]*%s", "")
	-- Keep marker balance: an opened mark that was cut stays open into the rest.
	local text = table.concat(out) .. rest
	text = string.gsub(text, "\1\2", "")
	return if string.match(string.gsub(text, "[\1\2]", ""), "%S") then text else s
end

-- Parse snippet text (chars \1 … \2 mark highlighted spans) into a list of ui.span nodes.
-- `title` is dropped from the start of the snippet when the indexed body repeats it.
function fmt.snippet_spans(s: string, title: string?): { any }
	local ui = tern.ui
	s = string.gsub(s, "%s+", " ")
	if title then s = strip_prefix(s, title) end
	local parts: { any } = {}
	local i = 1
	local n = #s
	while i <= n do
		local a = string.find(s, "\1", i, true)
		if not a then
			-- No more marks; append the rest as plain muted text.
			local tail = string.sub(s, i)
			if tail ~= "" then
				table.insert(parts, ui.span(tail, "muted"))
			end
			break
		end
		-- Plain text before the mark.
		if a > i then
			table.insert(parts, ui.span(string.sub(s, i, a - 1), "muted"))
		end
		local b = string.find(s, "\2", a + 1, true)
		if not b then
			-- Unclosed mark; treat rest as highlighted.
			table.insert(parts, ui.span(string.sub(s, a + 1), "mark"))
			break
		end
		table.insert(parts, ui.span(string.sub(s, a + 1, b - 1), "mark"))
		i = b + 1
	end
	return parts
end

return fmt
