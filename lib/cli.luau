--!strict
-- Helpers for spawning tern-projects and decoding its JSON output.

local backend = require("./backend")
local i18n = require("./i18n")
local updates = require("./updates")
local cli = { status = backend.status, ensure = backend.ensure }

-- Path to the index SQLite DB.
function cli.db(): string
	return tern.plugin.data .. "/index.sqlite"
end

-- Every tab's panel shares one index, so two can ask to scan or delete at once. The backend takes
-- its lock before doing anything, which makes a refused request safe to send again: wait in line.
local BUSY = "index operation busy"
local BUSY_DELAY = 500
local BUSY_RETRIES = 60

-- Spawn the binary with `args` prepended by `{bin, "--db", db}`.
-- Decodes stdout as JSON and calls cb(data, nil) on success,
-- or cb(nil, errmsg) on non-zero exit, decode failure, timeout, or a spawn that
-- never started. Active requests report exactly once; cancelled callers neither
-- start queued processes nor receive late results.
local function spawn(args: { string }, timeout_ms: number, stdin: string?, cb: (data: any?, err: string?) -> (), should_start: (() -> boolean)?, deleting: boolean?)
	backend.ensure(function(b, buildErr)
		if should_start and not should_start() then return end
		if not b then cb(nil, buildErr); return end
		local release_deletion: (() -> ())? = nil
		if deleting then
			local release, err = updates.begin_deletion()
			if not release then cb(nil, err); return end
			release_deletion = release
		end
		local argv: { string } = { b, "--db", cli.db() }
		for _, a in args do
			table.insert(argv, a)
		end
		local finished = false
		local function finish(data: any?, err: string?)
			if finished then return end
			finished = true
			if release_deletion then release_deletion(); release_deletion = nil end
			if should_start and not should_start() then return end
			cb(data, err)
		end
		local function attempt(left: number)
			local started, startErr = pcall((tern :: any).process.run, argv, { timeout_ms = timeout_ms, stdin = stdin, cwd = tern.plugin.data }, function(result: any, _cx: any?)
				if finished then return end
				if should_start and not should_start() then finish(nil, nil); return end
				if result.timed_out then
					finish(nil, "timed out")
					return
				end
				if result.status ~= 0 then
					local msg = result.stderr ~= "" and result.stderr or result.stdout
					if left > 0 and string.find(msg, BUSY, 1, true) then
						tern.timer(BUSY_DELAY, function()
							if should_start and not should_start() then finish(nil, nil) else attempt(left - 1) end
						end)
						return
					end
					finish(nil, msg ~= "" and msg or ("exit " .. tostring(result.status)))
					return
				end
				local ok, decoded = pcall(tern.json.decode, result.stdout)
				if not ok then
					finish(nil, i18n.t("cli.json_decode_error", "JSON decode error: {err}", { err = tostring(decoded) }))
					return
				end
				finish(decoded, nil)
			end)
			if not started then
				-- A synchronous callback that raised already reported; log that instead of reporting twice.
				if finished then tern.log.error("Project request callback failed: " .. tostring(startErr))
				else finish(nil, i18n.t("cli.start_failed", "Cannot start project backend: {err}", { err = tostring(startErr) })) end
			end
		end
		attempt(BUSY_RETRIES)
	end)
end

function cli.run(args: { string }, timeout_ms: number, cb: (data: any?, err: string?) -> ())
	spawn(args, timeout_ms, nil, cb)
end

function cli.request(payload: any, cb: (data: any?, err: string?) -> (), should_start: (() -> boolean)?)
	local ok, encoded = pcall(tern.json.encode, payload)
	if not ok then cb(nil, tostring(encoded)); return end
	local timeouts = {
		["choose-folder"] = 0, -- The user decides when to close the native dialog.
		harnesses = 60000,
		["launch-plan"] = 60000,
		["delete-preview"] = 120000,
		delete = 180000,
		workspaces = 180000,
		prs = 90000,
		["remote-sync"] = 600000,
		["remote-status"] = 30000,
		["remote-forget"] = 60000,
	}
	spawn({ "library" }, timeouts[payload.op] or 15000, encoded, function(data, err)
		if payload.op == "delete" and err == "timed out" then
			err = i18n.t("cli.delete_timed_out", "Deletion timed out. The original chat may already have been removed; refresh before obtaining a new deletion preview.")
		elseif err == "timed out" then
			err = i18n.t("cli.timed_out", "Request timed out")
		end
		cb(data, err)
	end, should_start, payload.op == "delete")
end

-- Convenience timeout constants (ms).
cli.TIMEOUT_INDEX = 180000
cli.TIMEOUT_QUERY = 15000

return cli
