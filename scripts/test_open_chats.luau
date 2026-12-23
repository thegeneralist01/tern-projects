--!strict
-- Exercise ordinary terminals without a native window or tracked agents.
local open_chats = require("../lib/open-chats")

local assertions = 0
local function check(value: boolean, message: string)
	assert(value, message)
	assertions += 1
end

type Options = {block: string?, parked: boolean?, busy: boolean?, cwd: string?, agents: {any}?}

local function list_for_line(line: string?, opts: Options?)
	local options: Options = opts or {}
	local pane = {
		pane = 1,
		kind = "terminal",
		block = options.block,
		parked = options.parked == true,
		busy = options.busy == true,
		cwd = options.cwd or "C:\\repo",
		running = if line then {line = line} else nil,
	}
	return open_chats.list({
		agents = {list = function() return options.agents or {} end},
		session = {
			tabs = function() return {{id = 1, session = 10}} end,
			panes = function() return {pane} end,
			tab_of = function(_, id: number) return if id == pane.pane then 1 else nil end,
		},
	})
end

for _, line in {
	"agy",
	"agy --conversation test",
	"agy.exe",
	"AGY.EXE",
	"agy.exe --conversation test",
	"C:\\Users\\dev\\bin\\agy.exe",
	"C:\\Users\\dev\\bin\\agy.exe --conversation test",
	"C:/Users/dev/bin/agy.exe --conversation test",
	"C:\\Program Files\\Antigravity\\agy.exe --conversation test",
	'"C:\\Program Files\\Antigravity\\agy.exe"',
	'"C:\\Program Files\\Antigravity\\agy.exe" --conversation test',
	"'C:\\Program Files\\Antigravity\\agy.exe' --conversation test",
	"  agy.exe --conversation test  ",
	"AGY.EXE\t--add-dir C:\\repo\\other",
	"claude.exe --resume abc",
	"/usr/local/bin/cursor-agent --help",
	"omp-astra --profile dev",
	"/usr/local/bin/omp-astra --cwd /tmp/project",
} do
	local rows = list_for_line(line)
	check(#rows == 1 and rows[1].pane == 1, "expected fallback to list ordinary terminal running: " .. line)
end

-- Unrelated commands, wildcard-dot false positives, parked panes, and plugin blocks stay excluded.
for _, line in {
	"",
	"pwsh.exe",
	"cmd.exe /c dir",
	"agyxexe",
	"agyxexe --conversation test",
	"myagy.exe",
	"myagy.exe --conversation test",
	"C:\\Users\\dev\\bin\\myagy.exe",
	"agy.exefoo --conversation test",
	"echo agy.exe",
	"echo C:\\bin\\agy.exe",
	"where.exe C:\\bin\\agy.exe",
	"type C:\\bin\\agy.exe --foo",
	"C:\\bin\\other.exe C:\\bin\\agy.exe",
	"C:\\bin\\other.cmd tools\\agy.exe",
	"C:\\bin\\other .\\agy.exe",
	'"C:\\bin\\other.exe" "C:\\bin\\agy.exe"',
	"echo /opt/agent.exe",
	"echo /opt/agy",
	"echo /opt/omp-astra",
	"cursoragent --help",
	'"C:\\bin\\agy.exe --conversation test',
	'"C:\\Program Files\\Antigravity\\agy.exe"foo',
} do
	local rows = list_for_line(line)
	check(#rows == 0, "expected fallback to ignore ordinary terminal running: " .. line)
end

check(#list_for_line(nil) == 0, "terminal with no running command is ignored")
check(#list_for_line("agy.exe", {parked = true}) == 0, "parked agy.exe terminal is ignored")
check(#list_for_line("agy.exe", {block = "tern-projects.panel"}) == 0, "plugin block pane is ignored by terminal fallback")

-- Verify metadata populated for a Windows fallback row.
local rows = list_for_line("C:\\Users\\dev\\bin\\agy.exe --conversation abc", {busy = true, cwd = "C:\\Users\\dev\\proj"})
check(#rows == 1, "single Windows agy.exe pane listed")
check(rows[1].command == "agy", "sidebar receives the harness name without path or arguments")
check(rows[1].state == "working", "busy terminal maps to working state")
check(rows[1].title == "proj", "empty pane title falls back to Windows cwd basename")
check(rows[1].session == 10 and rows[1].tab == 1, "session and tab are resolved")

local tracked = list_for_line("agy.exe", {agents = {{pane = 1, command = "native", state = "waiting_input"}}})
check(#tracked == 1 and tracked[1].command == "native" and tracked[1].state == "waiting_input",
	"native agent metadata wins without duplicating the terminal")

print("Open chats: " .. tostring(assertions) .. " assertions passed (no terminal or window)")
