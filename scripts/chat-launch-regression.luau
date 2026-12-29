--!strict
-- `sources` is supplied by test_chat_launch.py; load production modules unchanged.
local function fixture()
	local f: any = {now = 100, pending = {}, claims = {}, links = {}, tabs = 0, splits = {}, files = {}, agents = {}, focused = 42}
	local updates = {tern_executable = function() return "tern" end}
	local fake: any = {
		ui = {}, runtime = {os = "macos"},
		plugin = {data = "/tmp/chat-launch-data"},
		json = {null = {}, decode = function(value) return value end},
		pane = {list = function() return {{pane = 42}} end},
		kv = {get = function(key) return f.claims[key] end, set = function(key, value) f.claims[key] = value end},
		now = function() return f.now * 1000 end,
		timer = function() return {cancel = function() end} end,
		on = function() end, command = function() end,
		fs = {exists = function(path) return f.files[path] ~= nil end, read = function(path) return f.files[path] end},
		log = {error = function(message) error(message) end},
		process = {run = function(argv, opts, cb) table.insert(f.pending, {argv = argv, opts = opts, cb = cb}) end},
		route = {link = function(handler) f.route = handler end},
	}
	local cache = {}
	local function load(name)
		if cache[name] then return cache[name] end
		local source = sources[name]
		local chunk = assert(loadstring(source, name))
		local environment = setmetatable({tern = fake, os = {time = function() return f.now end}, require = function(path)
			if path == "./lib/i18n" or path == "../lib/i18n" or path == "./i18n" then return load("lib/i18n") end
			if path == "./lib/resume" or path == "./resume" then return load("lib/resume") end
			if path == "../lib/chat-launch" then return load("lib/chat-launch") end
			if path == "../lib/workspaces" then return load("lib/workspaces") end
			if path == "./lib/workspace-agents" then return load("lib/workspace-agents") end
			if path == "../lib/updates" or path == "./lib/updates" or path == "./updates" then return updates end
			if path == "./lib/fmt" or path == "../lib/fmt" then return {pct = function(v) return v end, unpct = function(v) return v end} end
			-- The followed terminal folder and window sidebar stay inert here.
			if path == "./lib/follow-cwd" then return {start = function() end, track = function() end} end
			if path == "./lib/live-agents" then return {start = function() end} end
			if path == "./lib/sidebar" then return {start = function() end, toggle = function() end, show = function() end, hide = function() end} end
			return {}
		end}, {__index = getfenv()})
		setfenv(chunk, environment)
		cache[name] = chunk()
		return cache[name]
	end
	local cx: any = {
		pane = 42, render = function() end, toast = function() end,
		open = function(_, url) table.insert(f.links, url) end,
		session = {
			panes = function() return f.panes or {{pane = 42, block = "tern-projects.panel", tab = 1}} end,
			focused = function() return f.focused end,
		},
		hosts = {current = function() return {kind = "local"} end},
		settings = {get = function() return f.agents end, keybinds = function() return {} end, bind = function() end},
		layout = {
			new_tab = function(_, opts) f.tabs += 1; f.tab_opts = opts; return 70 end,
			split = function(_, target, dir, opts)
				table.insert(f.splits, {target = target, dir = dir, opts = opts})
				return 80
			end,
		},
	}
	local panel = load("blocks/panel")
	load("window")
	f.state = {cx = cx, alive = true, workspaces = {available = false}}
	f.start = function()
		f.state.confirm = {kind = "launch", buttons = {}}
		f.state.pending_plan = {cwd = "/project", command = "codex"}
		panel.event(f.state, {ev = "action", act = "confirm", value = "launch-accept"}, cx)
	end
	f.start_terminal = function()
		f.state.confirm = {kind = "launch", buttons = {}}
		f.state.pending_plan = {cwd = "/project", command = ""}
		panel.event(f.state, {ev = "action", act = "confirm", value = "launch-accept"}, cx)
	end
	f.choose = function(placement) fake.kv.set("resume-placement:v1", placement) end
	f.choose_new = function(placement) fake.kv.set("new-chat-placement:v1", placement) end
	f.resume = function()
		f.state.rows = {chat = {kind = "session", ref = {
			cwd = "/work", resume = {kind = "tab", command = 'codex resume "my session"'},
		}}}
		panel.event(f.state, {ev = "activate", id = "main.rows", item = "chat"}, cx)
	end
	f.argv = function() return assert(f.pending[1], "Expected pending CLI request").argv end
	f.reply = function(status, value)
		local request = table.remove(f.pending, 1)
		assert(request, "Expected a pending CLI request")
		request.cb({status = status, stdout = value, stderr = "", timed_out = status == -1})
	end
	f.receive = function()
		assert(#f.links == 1, "Expected one fallback link")
		f.route({url = f.links[1], pane = 42}, cx)
	end
	return f
end

local delayed = fixture()
delayed.start()
assert(delayed.pending[1].opts.cwd == "/tmp/chat-launch-data", "Plugin CLI children run outside the replaceable plugin directory")
assert(next(delayed.claims) == nil, "Do not start fallback authorization while the CLI is still running")
delayed.now = 110
delayed.reply(-1, "")
local _, claim = next(delayed.claims)
assert(claim and claim.created == 110, "Fallback authorization must start after the full CLI timeout")
delayed.now = 119
delayed.receive()
assert(delayed.tabs == 1, "The fallback must still create a tab nine seconds after CLI failure")
delayed.receive()
assert(delayed.tabs == 1, "Consumed fallback authorization must reject replay")

local expired = fixture()
expired.start()
expired.now = 110
expired.reply(-1, "")
expired.now = 120
expired.receive()
assert(expired.tabs == 0, "Fallback authorization must expire ten seconds after CLI failure")

local successful = fixture()
successful.choose("split")
successful.start()
successful.reply(0, {sessions = {{id = 7, tabs = {{blocks = {{id = 42}}}}}}})
assert(successful.argv()[2] == "new" and successful.argv()[3] == "tab", "New chat ignores the Resume preference")
successful.reply(0, {block = 70})
assert(#successful.links == 0, "Successful CLI launches must not send a fallback link")

local terminal = fixture()
terminal.start_terminal()
terminal.reply(0, {sessions = {{id = 7, tabs = {{blocks = {{id = 42}}}}}}})
local terminal_argv = terminal.argv()
assert(terminal_argv[2] == "new" and terminal_argv[3] == "tab" and not table.find(terminal_argv, "--"), "Terminal launch opens a tab without an explicit command")
terminal.reply(1, "")
terminal.receive()
assert(terminal.tabs == 1 and terminal.tab_opts.cwd == "/project" and terminal.tab_opts.command == nil, "Terminal fallback opens a default shell tab in the requested directory")

for _, direction in {"right", "down"} do
	local fresh = fixture()
	fresh.choose_new(direction)
	fresh.start()
	fresh.reply(0, {sessions = {{id = 7, tabs = {
		{blocks = {{id = 99, program = "shell"}}},
		{blocks = {{id = 42, program = "tern-projects.panel"}, {id = 9, program = "shell"}}},
	}}}})
	local argv = fresh.argv()
	assert(argv[2] == "split" and argv[3] == "7/9" and argv[4] == direction and argv[8] == "/project" and argv[11] == "codex", "New chat splits the work pane in the chosen direction without resume processing")
	fresh.choose_new("tab")
	fresh.panes = {{pane = 99, tab = 2}, {pane = 42, block = "tern-projects.panel", tab = 1}, {pane = 9, tab = 1}}
	fresh.reply(1, "")
	fresh.receive()
	assert(fresh.tabs == 0 and #fresh.splits == 1 and fresh.splits[1].target == 9 and fresh.splits[1].dir == direction, "Local fallback preserves the requested direction and origin tab")
end

local new_window = fixture()
new_window.choose_new("window")
new_window.start()
assert(#new_window.pending == 0, "New window must not launch from the session daemon")
new_window.focused = 99
new_window.receive()
assert(#new_window.pending == 0, "An unfocused Projects panel cannot open a new window")
new_window.focused = 42
new_window.receive()
local request = new_window.pending[1]
assert(#new_window.pending == 1 and request.argv[2] == "-e" and request.argv[3] == "codex" and request.opts.cwd == "/project", "The desktop window launches one Tern window running the chat in its project directory")
new_window.receive()
assert(#new_window.pending == 1 and new_window.tabs == 0 and #new_window.splits == 0, "New window must not open another pane or accept replay")

local function resolve_resume(f)
	f.resume()
	f.reply(0, {sessions = {{id = 7, tabs = {
		{blocks = {{id = 99, program = "shell"}}},
		{blocks = {{id = 42, program = "tern-projects.panel"}, {id = 9, program = "shell"}}},
	}}}})
	f.files["/config/settings.json"] = {agents = {auto_acp = true}}
	f.reply(0, "/config/plugins\n")
	return f.argv()
end

local default = fixture()
local tab = resolve_resume(default)
assert(tab[2] == "new" and tab[3] == "tab" and tab[4] == "7", "Resume defaults to a new tab in the origin session")
assert(tab[11] == 'tern acp codex --resume "my session"', "Tabbed Resume still resolves ACP")
default.reply(1, "")
default.receive()
assert(default.tabs == 1 and #default.splits == 0 and default.tab_opts.cwd == "/work", "Default Resume fallback still opens a tab in the requested directory")

local resumed = fixture()
resumed.choose("split")
resumed.choose_new("window")
local split = resolve_resume(resumed)
assert(split[2] == "split" and split[3] == "7/9" and split[4] == "right", "The previous 'split' Resume preference still opens a right split in the origin tab")
assert(split[8] == "/work" and split[11] == 'tern acp codex --resume "my session"', "Split Resume keeps cwd and quoted ACP command")
resumed.reply(0, {block = 80})
assert(#resumed.links == 0 and resumed.argv()[2] == "focus" and resumed.argv()[3] == "7/80", "Successful Resume focuses only the new split")

local down = fixture()
down.choose("down")
down.choose_new("tab")
local below = resolve_resume(down)
assert(below[2] == "split" and below[3] == "7/9" and below[4] == "down", "Resume can split down independently of New chat")
down.reply(1, "")
down.receive()
assert(#down.splits == 1 and down.splits[1].dir == "down", "The Resume fallback keeps Split down")

local resume_window = fixture()
resume_window.choose("window")
resume_window.agents = {auto_acp = true}
resume_window.resume()
assert(#resume_window.pending == 0, "Resume to a new window does not use the daemon")
resume_window.receive()
local desktop = resume_window.pending[1]
assert(#resume_window.pending == 1 and desktop.argv[2] == "-e" and desktop.argv[3] == 'tern acp codex --resume "my session"' and desktop.opts.cwd == "/work", "Resume to a new window preserves cwd and the current ACP preference")
resume_window.receive()
assert(#resume_window.pending == 1 and resume_window.tabs == 0 and #resume_window.splits == 0, "Resume to a window creates no extra panes and does not allow replay")

for _, sibling in {false, true} do
	local fallback = fixture()
	fallback.choose("split")
	fallback.agents = {auto_acp = true}
	if sibling then
		fallback.panes = {{pane = 99, tab = 2}, {pane = 42, block = "tern-projects.panel", tab = 1}, {pane = 9, tab = 1}}
	end
	fallback.resume()
	fallback.choose("tab")
	fallback.reply(1, "")
	fallback.receive()
	local placed = fallback.splits[1]
	assert(fallback.tabs == 0 and #fallback.splits == 1, "Resume fallback keeps the placement chosen when the action ran")
	assert(placed.dir == "right" and placed.target == (if sibling then 9 else 42), "Resume fallback never splits another tab")
	assert(placed.opts.cwd == "/work" and placed.opts.command == 'tern acp codex --resume "my session"', "Resume fallback keeps cwd and resolves the window ACP preference")
end

print("Chat launch regressions passed: fallback authorization, four Resume placements and four New chat placements")
