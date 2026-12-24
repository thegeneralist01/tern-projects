--!strict
-- Pure view helpers for the sidebar home: live agent status, PR chips,
-- host badges and remote host labels. No state, no I/O.
local ui = tern.ui
local fmt = require("./fmt")
local i18n = require("./i18n")
local v = {}

-- ── Hosts ────────────────────────────────────────────────────────────────────

-- Short display form: drop user@, port, and the domain (mjr.tail.ts.net → mjr).
function v.short_host(host: string): string
	-- Keep the full destination visible: a truncated "@mjr-tail…" hides which host
	-- a remote chat lives on. The folder text yields first when a row is tight.
	return host
end

function v.host_span(host: string?): any?
	if type(host) ~= "string" or host == "" then return nil end
	local sp = ui.span("@" .. v.short_host(host), "muted")
	sp.title = host
	return sp
end

-- ── Live agents ──────────────────────────────────────────────────────────────

-- Harness identity and a colorful icon/tone for an open chat row. Falls back to a
-- stable palette color keyed by the pane when the command is not a known harness.
local HARNESS_MAP: {[string]: string} = {
	omp = "omp", claude = "claude", codex = "codex", pi = "pi", opencode = "opencode",
	["cursor-agent"] = "cursor", cursor = "cursor", agent = "cursor", agy = "agy", ["agy.exe"] = "agy",
}
local HARNESS_TONES = { "accent", "warning", "success", "info", "user" }
function v.row_agent(row: any): (string?, string, string)
	local cmd = string.lower(tostring(row.command or ""))
	local base = string.match(cmd, "([^/\\]+)$") or cmd
	local id = HARNESS_MAP[base]
	if not id and (string.find(cmd, "^agy ") or string.find(cmd, "[/\\]agy ") or string.find(cmd, "^agy%.exe ") or string.find(cmd, "[/\\]agy%.exe ")) then id = "agy" end
	if id == nil then
		for _, key in { "claude", "codex", "omp", "opencode", "cursor" } do
			if string.find(cmd, key, 1, true) then id = key; break end
		end
	end
	-- Vary the color per open chat (stable across refreshes) so the section stays lively
	-- even when several panes run the same harness.
	local seed = tostring(row.pane or "") .. tostring(row.title or "") .. tostring(row.cwd or "")
	local hash = 0
	for i = 1, #seed do hash = (hash * 31 + string.byte(seed, i)) % 1000003 end
	local tone = HARNESS_TONES[(hash % #HARNESS_TONES) + 1]
	if id then return id, fmt.agent_icon(id), tone end
	return nil, "terminal", tone
end

local LIVE_ICON: {[string]: string} = { working = "activity", waiting_input = "clock", done = "check", failed = "x-circle", idle = "pause", unread = "eye" }
local LIVE_TONE: {[string]: string} = { working = "accent", waiting_input = "warning", done = "success", failed = "error", idle = "muted", unread = "accent" }

function v.live_active(row: any): boolean
	return row.state == "working" or row.state == "waiting_input"
end

-- Elapsed time as 12s, 3m, 1h.
function v.elapsed(seconds: number): string
	if seconds < 60 then return i18n.t("time.elapsed_sec", "{n}s", { n = math.max(0, math.floor(seconds)) }) end
	if seconds < 3600 then return i18n.t("time.elapsed_min", "{n}m", { n = math.floor(seconds / 60) }) end
	return i18n.t("time.elapsed_hour", "{n}h", { n = math.floor(seconds / 3600) })
end

-- {icon, tone, text, active} for a live agent row.
function v.live_state(row: any, now: number?): any
	local at = now or os.time()
	local state = row.state or "idle"
	local icon = LIVE_ICON[state] or "activity"
	local tone = LIVE_TONE[state] or "muted"
	local text
	if state == "working" then
		text = i18n.t("state.working", "Working") .. " " .. v.elapsed(at - (row.since or at))
	elseif state == "waiting_input" then
		text = i18n.t("state.waiting_input", "Needs you") .. " " .. v.elapsed(at - (row.since or at))
	elseif state == "done" then
		text = i18n.t("state.done", "Done")
	elseif state == "failed" then
		text = i18n.t("state.failed", "Failed")
	elseif state == "unread" then
		text = i18n.t("state.unread", "Unread")
	else
		text = i18n.t("state.idle", "Idle")
	end
	return {icon = icon, tone = tone, text = text, active = state == "working" or state == "waiting_input"}
end

-- Rows worth showing in the Working section: active agents and unseen results.
function v.live_rows(list: {any}?): {any}
	local out: {any} = {}
	for _, row in list or {} do
		if row.state ~= "idle" and row.state ~= "exited" then table.insert(out, row) end
	end
	return out
end

-- ── Pull requests ────────────────────────────────────────────────────────────

function v.pr_tone(pr: any): string
	local state = pr.state or "OPEN"
	if state == "MERGED" then return "accent" end
	if state == "CLOSED" then return "dim" end
	if pr.draft then return "muted" end
	if pr.checks == "failing" then return "error" end
	if pr.checks == "pending" then return "warning" end
	return "success"
end

function v.pr_icon_tone(pr: any): string
	local state = pr.state or "OPEN"
	if state == "MERGED" then return "accent" end
	if state == "CLOSED" then return "muted" end
	if pr.draft then return "muted" end
	if pr.checks == "failing" then return "error" end
	return "success"
end

-- "#123 ✓" / "#123 ✗" / "#123 ◔" / "#123 draft" / "#123 merged" / "#123 closed".
function v.pr_label(pr: any): string
	local state = pr.state or "OPEN"
	if state == "MERGED" then return "#" .. tostring(pr.number) .. " " .. i18n.t("pr.merged", "merged") end
	if state == "CLOSED" then return "#" .. tostring(pr.number) .. " " .. i18n.t("pr.closed", "closed") end
	if pr.draft then return "#" .. tostring(pr.number) .. " " .. i18n.t("pr.draft", "draft") end
	local mark = if pr.checks == "failing" then " ✗" elseif pr.checks == "pending" then " ◔" elseif pr.checks == "passing" then " ✓" else ""
	return "#" .. tostring(pr.number) .. mark
end

-- A linked PR chip span for a row's second line.
function v.pr_span(pr: any): any
	local tone = v.pr_tone(pr)
	local sp = ui.link(v.pr_label(pr), pr.url or "", "mono " .. tone)
	sp.title = (pr.title or i18n.t("agent.pull_request", "Pull request")) .. (if pr.branch then " · " .. pr.branch else "")
	return sp
end

-- The PR for a chat: its branch matched in its repo's by_branch map.
function v.pr_for_chat(prs: any, chat: any): any?
	if type(chat.host) == "string" and chat.host ~= "" then return nil end
	local branch = chat.branch
	if type(branch) ~= "string" or branch == "" then return nil end
	for _, key in { chat.worktree_root, chat.project_root, chat.cwd } do
		if type(key) == "string" and key ~= "" then
			local repo = prs[key]
			if repo and type(repo.by_branch) == "table" then
				local pr = repo.by_branch[branch]
				if pr then return pr end
			end
		end
	end
	return nil
end

-- The current-branch PR of a repo root (or first folder that resolves).
function v.repo_current_pr(prs: any, roots: {string}?): any?
	for _, root in roots or {} do
		if type(root) ~= "string" or string.sub(root, 1, 6) == "ssh://" then continue end
		local repo = prs[root]
		if repo and repo.current then return repo.current end
	end
	return nil
end

return v
