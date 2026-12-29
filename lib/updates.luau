--!strict
-- Host-only update checks. Installation requires version-bound UI approval or opt-in automatic installation.
local i18n = require("./i18n")
local updates = {}

export type State = {
	status: "idle" | "checking" | "current" | "available" | "installing" | "updated" | "error",
	current_version: string,
	latest_version: string?,
	checked_at: number?,
	automatic: boolean,
	auto_install: boolean,
	auto_failed: boolean?,
	install_blocked: boolean,
	message: string?,
	command: string,
}

type Message = {
	key: string,
	args: { [string]: any }?,
}
type StoredMessage = string | Message
type Pending = { version: string, started_at: number, auto: boolean? }
type Cache = {
	schema: number,
	automatic: boolean,
	auto_install: boolean?,
	auto_attempted: string?,
	auto_failed: boolean?,
	attempted_at: number?,
	checked_at: number?,
	latest_version: string?,
	failure: StoredMessage?,
	pending: Pending?,
	completed_version: string?,
}
local UPDATE_DEFAULTS: { [string]: string } = {
	["updates.manifest_oversized"] = "Manifest is oversized or contains invalid bytes.",
	["updates.manifest_duplicate"] = "Manifest has duplicate identity fields.",
	["updates.manifest_unsupported_schema"] = "Unsupported plugin manifest schema.",
	["updates.manifest_simple_strings"] = "Manifest identity must use simple quoted strings.",
	["updates.manifest_wrong_plugin"] = "Manifest is not schema 1 for tern-projects.",
	["updates.manifest_version_format"] = "Manifest version must be stable major.minor.patch.",
	["updates.read_manifest_failed"] = "Cannot read installed plugin manifest: {err}",
	["updates.manual_hint"] = "{message} Run manually: {command}. Linked development plugins are not replaced; update their checkout instead.",
	["updates.read_prefs_failed"] = "Cannot read update preferences: {err}",
	["updates.prefs_malformed"] = "Saved update preferences are malformed.",
	["updates.pending_malformed"] = "Saved pending installation is malformed; no installation will be started.",
	["updates.unconfirmed_disk"] = "Installation could not be confirmed from disk. {detail}",
	["updates.expected_version"] = "Expected at least {target}, found {installed}.",
	["updates.auto_failed_prefix"] = "Automatic installation failed: {detail}",
	["updates.save_recovery_failed"] = "Cannot save installation recovery state: {err}",
	["updates.auto_updated"] = "Automatically updated to {version}.",
	["updates.updated_to"] = "Updated to {version}.",
	["updates.confirming_auto"] = "Confirming the automatic installation from disk…",
	["updates.confirming_manual"] = "Confirming the previously approved installation from disk…",
	["updates.interrupted"] = "The previously approved installation was interrupted or could not be confirmed.",
	["updates.installing_auto"] = "Automatically installing update to {version}…",
	["updates.installing_manual"] = "Installing the approved update to {version}…",
	["updates.install_timed_out"] = "Installation timed out after 120 seconds.",
	["updates.installer_exit"] = "Installer exited with status {status}. {detail}",
	["updates.start_installer_failed"] = "Cannot start the Tern installer: {err}",
	["updates.save_auto_state_failed"] = "Cannot persist automatic installation state; installation was not started: {err}",
	["updates.save_check_state_failed"] = "Cannot save update check state: {err}",
	["updates.save_attempt_failed"] = "Cannot save the update attempt: {err}",
	["updates.check_timed_out"] = "Update check timed out after 10 seconds.",
	["updates.check_failed"] = "Update check failed: {err}",
	["updates.check_http_rate_limited"] = "Update check returned HTTP {status} (rate limited).",
	["updates.check_http"] = "Update check returned HTTP {status}.",
	["updates.metadata_not_text"] = "Update metadata is not text.",
	["updates.start_check_failed"] = "Cannot start update check: {err}",
	["updates.unreadable_prefs"] = "Cannot change unreadable update preferences.",
	["updates.save_auto_pref_failed"] = "Cannot save automatic update preference: {err}",
	["updates.save_auto_install_pref_failed"] = "Cannot save automatic installation preference: {err}",
	["updates.wait_deletion_before_install"] = "Wait for permanent chat deletion to finish before installing an update.",
	["updates.save_approval_failed"] = "Cannot persist installation approval.",
	["updates.plugin_changed"] = "Installed plugin changed. Check for updates again before approving an installation.",
	["updates.save_approval_not_started"] = "Cannot persist installation approval; installation was not started: {err}",
}
local COMMAND = "tern plugin install github.com/thegeneralist01/tern-projects --force"
local ENDPOINT = "https://raw.githubusercontent.com/thegeneralist01/tern-projects/main/plugin.toml"
local KEY = "plugin-updates:v1"
local CHECK_INTERVAL = 15 * 60
local INSTALL_SECONDS = 120
local MAX_METADATA = 65536
local state: State = { status = "idle", current_version = "unknown", automatic = true, auto_install = false, install_blocked = false, command = COMMAND }
local state_message: StoredMessage? = nil
local cache: Cache = { schema = 1, automatic = true, auto_install = false }
local started = false
local storage_ready = false
local active: ("check" | "install")? = nil
local deletions = 0
local timer: TimerHandle? = nil
local timer_generation = 0
local subscribers: { [number]: () -> () } = {}
local next_subscriber = 0

local function installer_executable(): string
	local windows = tern.runtime.os == "windows"
	local name = if windows then "tern.exe" else "tern"
	local candidates = {}
	for directory in (tern.getenv("PATH") or ""):gmatch(if windows then "[^;]+" else "[^:]+") do
		if windows then directory = directory:gsub('^"(.*)"$', "%1") end
		-- Resolve only absolute entries; do not search the plugin's working directory.
		if directory:sub(1, 1) == "/" or (windows and (directory:match("^%a:[/\\]") or directory:sub(1, 2) == "\\\\")) then
			table.insert(candidates, directory .. "/" .. name)
		end
	end
	local home = tern.getenv("HOME") or tern.getenv("USERPROFILE")
	if home and not windows then table.insert(candidates, home .. "/.local/bin/tern") end
	if tern.runtime.os == "macos" then
		if home then table.insert(candidates, home .. "/Applications/Tern.app/Contents/MacOS/tern") end
		table.insert(candidates, "/Applications/Tern.app/Contents/MacOS/tern")
	end
	for _, path in candidates do
		if tern.fs.exists(path) then return path end
	end
	-- Preserve the platform's own executable lookup for other installation layouts.
	return name
end

local function version_parts(value: string): { number }?
	local a, b, c = value:match("^(%d+)%.(%d+)%.(%d+)$")
	if not a or not b or not c then return nil end
	local parts = {}
	for _, part in { a, b, c } do
		if #part > 1 and part:sub(1, 1) == "0" then return nil end
		local n = tonumber(part)
		if not n or n > 9007199254740991 then return nil end
		table.insert(parts, n)
	end
	return parts
end

local function newer(a: string, b: string): boolean
	local left, right = version_parts(a), version_parts(b)
	if not left or not right then return false end
	for i = 1, 3 do
		if left[i] ~= right[i] then return left[i] > right[i] end
	end
	return false
end

local function trim(value: string): string
	return (value:gsub("^%s+", ""):gsub("%s+$", ""))
end

-- Read only top-level identity. Tern's installer validates the complete manifest;
-- unrelated metadata must not make a legitimate version check stop working.
local function msg(key: string, args: { [string]: any }?): Message
	if args then return { key = key, args = args } end
	return { key = key }
end

local function valid_message(value: any, depth: number?): boolean
	if type(value) == "string" then return true end
	local level = depth or 0
	if level > 4 or type(value) ~= "table" then return false end
	if type(value.key) ~= "string" or value.key == "" then return false end
	if value.args == nil then return true end
	if type(value.args) ~= "table" then return false end
	for k, v in value.args do
		if type(k) ~= "string" then return false end
		local kind = type(v)
		if kind ~= "string" and kind ~= "number" and kind ~= "boolean" and not valid_message(v, level + 1) then
			return false
		end
	end
	return true
end

local function clone_message(value: any): StoredMessage
	if type(value) == "string" then return value end
	if value.args == nil then return { key = value.key } end
	local args: { [string]: any } = {}
	for k, v in value.args do
		if type(v) == "table" then args[k] = clone_message(v) else args[k] = v end
	end
	return { key = value.key, args = args }
end

local function render_message(m: StoredMessage?): string?
	if m == nil then return nil end
	if type(m) == "string" then return m end
	local resolved: { [string]: any }? = nil
	if m.args ~= nil then
		resolved = {}
		for k, v in m.args do
			if type(v) == "table" then
				resolved[k] = render_message(v)
			else
				resolved[k] = v
			end
		end
	end
	return i18n.t(m.key, UPDATE_DEFAULTS[m.key] or m.key, resolved)
end

local function manifest_version(text: string): (string?, Message?)
	if #text > MAX_METADATA or text:find("%z") then return nil, msg("updates.manifest_oversized") end
	local identity: { [string]: string } = {}
	for raw in (text .. "\n"):gmatch("([^\n]*)\n") do
		local line = trim(raw)
		if line:sub(1, 1) == "[" then break end
		local key, value = line:match("^([%w_-]+)%s*=%s*(.+)$")
		if key ~= "schema" and key ~= "id" and key ~= "version" then continue end
		if identity[key] ~= nil then return nil, msg("updates.manifest_duplicate") end
		if key == "schema" then
			local rest = value:match("^1(.*)$")
			if rest == nil or (trim(rest) ~= "" and trim(rest):sub(1, 1) ~= "#") then
				return nil, msg("updates.manifest_unsupported_schema")
			end
			identity.schema = "1"
		else
			local item, rest = value:match('^"([^"\\]*)"(.*)$')
			if item == nil then item, rest = value:match("^'([^']*)'(.*)$") end
			if item == nil or (trim(rest) ~= "" and trim(rest):sub(1, 1) ~= "#") then
				return nil, msg("updates.manifest_simple_strings")
			end
			identity[key] = item
		end
	end
	if identity.schema ~= "1" or identity.id ~= "tern-projects" then return nil, msg("updates.manifest_wrong_plugin") end
	if not identity.version or not version_parts(identity.version) then return nil, msg("updates.manifest_version_format") end
	return identity.version, nil
end

local function installed_version(): (string?, Message?)
	local ok, text = pcall(tern.fs.read, tern.plugin.dir .. "/plugin.toml", MAX_METADATA)
	if not ok then return nil, msg("updates.read_manifest_failed", { err = tostring(text) }) end
	return manifest_version(text)
end

local function notify()
	local callbacks = {}
	for _, callback in subscribers do table.insert(callbacks, callback) end
	for _, callback in callbacks do
		local ok, err = pcall(callback)
		if not ok then tern.log.error("Plugin update subscriber failed: " .. tostring(err)) end
	end
end

local function cancel_timer()
	timer_generation += 1
	if timer then timer:cancel(); timer = nil end
end

local function manual(message: StoredMessage): Message
	return msg("updates.manual_hint", { message = message, command = COMMAND })
end

local function save(): (boolean, string?)
	local ok, err = pcall(tern.kv.set, KEY, cache)
	return ok, if ok then nil else tostring(err)
end

local function timestamp(value: any): boolean
	return type(value) == "number" and value >= 0 and value < math.huge and value == math.floor(value)
end

local function load(): (boolean, Message?)
	local ok, value = pcall(tern.kv.get, KEY)
	if not ok then return false, msg("updates.read_prefs_failed", { err = tostring(value) }) end
	if value == nil then return true, nil end
	if type(value) ~= "table" or value.schema ~= 1 or type(value.automatic) ~= "boolean"
		or (value.auto_install ~= nil and type(value.auto_install) ~= "boolean")
		or (value.auto_attempted ~= nil and (type(value.auto_attempted) ~= "string" or not version_parts(value.auto_attempted)))
		or (value.auto_failed ~= nil and type(value.auto_failed) ~= "boolean")
		or (value.attempted_at ~= nil and not timestamp(value.attempted_at))
		or (value.checked_at ~= nil and not timestamp(value.checked_at))
		or (value.latest_version ~= nil and (type(value.latest_version) ~= "string" or not version_parts(value.latest_version)))
		or (value.failure ~= nil and not valid_message(value.failure, 0))
		or (value.completed_version ~= nil and (type(value.completed_version) ~= "string" or not version_parts(value.completed_version))) then
		return false, msg("updates.prefs_malformed")
	end
	if value.pending ~= nil and (type(value.pending) ~= "table" or type(value.pending.version) ~= "string"
		or not version_parts(value.pending.version) or not timestamp(value.pending.started_at)
		or (value.pending.auto ~= nil and type(value.pending.auto) ~= "boolean")) then
		return false, msg("updates.pending_malformed")
	end
	cache = {
		schema = 1, automatic = value.automatic, auto_install = value.auto_install == true,
		auto_attempted = value.auto_attempted,
		auto_failed = value.auto_failed == true,
		attempted_at = value.attempted_at,
		checked_at = value.checked_at, latest_version = value.latest_version,
		failure = if value.failure ~= nil then clone_message(value.failure) else nil,
		pending = if value.pending then { version = value.pending.version, started_at = value.pending.started_at, auto = if value.pending.auto == true then true else nil } else nil,
		completed_version = value.completed_version,
	}
	return true, nil
end

local function cached_state()
	state.automatic = cache.automatic
	state.auto_install = cache.auto_install == true
	state.auto_failed = cache.auto_failed == true
	state.checked_at = cache.checked_at
	state.latest_version = cache.latest_version
	state_message = cache.failure
	if cache.latest_version and newer(cache.latest_version, state.current_version) and (not cache.failure or cache.auto_attempted == cache.latest_version) then
		state.status = "available"
	elseif cache.failure then
		state.status = "error"
	elseif cache.latest_version then
		state.status = if newer(cache.latest_version, state.current_version) then "available" else "current"
	else
		state.status = "idle"
	end
end

local schedule: () -> ()
local check: () -> ()
local maybe_auto_install: () -> ()

schedule = function()
	cancel_timer()
	if not started or not storage_ready or not state.automatic or active then return end
	local now = os.time()
	local age = if cache.attempted_at then now - cache.attempted_at else CHECK_INTERVAL
	-- A rollback/future timestamp is due now, never a multi-year suppression.
	local delay = if age < 0 then 0 else math.max(0, CHECK_INTERVAL - age)
	local generation = timer_generation
	timer = tern.timer(delay * 1000, function()
		if generation ~= timer_generation then return end
		timer = nil
		if state.automatic and not active then check() end
	end)
end

local function finish_install(target: string, failure: Message?, is_auto: boolean?)
	local installed, read_error = installed_version()
	cache.pending = nil
	if installed then state.current_version = installed end
	if not failure and (not installed or newer(target, installed)) then
		failure = msg("updates.unconfirmed_disk", { detail = read_error or msg("updates.expected_version", { target = target, installed = tostring(installed) }) })
	end
	if failure and is_auto then
		failure = msg("updates.auto_failed_prefix", { detail = failure })
	end
	cache.auto_failed = failure ~= nil and is_auto == true
	cache.failure = if failure then manual(failure) else nil
	if not failure then
		cache.latest_version = installed
		-- Saved with pending removal so the window can notify once after reload.
		cache.completed_version = installed
	end
	local saved, save_error = save()
	active = nil
	state.auto_failed = cache.auto_failed == true
	state.latest_version = cache.latest_version
	state.status = if not saved then "error"
		elseif failure and is_auto and installed and newer(target, installed) then "available"
		elseif failure then "error"
		else "updated"
	state_message = if not saved then manual(msg("updates.save_recovery_failed", { err = tostring(save_error) }))
		elseif failure then cache.failure
		elseif is_auto then msg("updates.auto_updated", { version = tostring(installed) })
		else msg("updates.updated_to", { version = tostring(installed) })
	schedule()
	notify()
end

local function recover_install(pending: Pending)
	active = "install"
	cancel_timer()
	state.status = "installing"
	state.latest_version = pending.version
	local is_auto = pending.auto == true
	state_message = if is_auto then msg("updates.confirming_auto") else msg("updates.confirming_manual")
	local installed = installed_version()
	if installed and not newer(pending.version, installed) then finish_install(pending.version, nil, is_auto); return end
	local age = os.time() - pending.started_at
	if age < 0 or age >= INSTALL_SECONDS then
		finish_install(pending.version, msg("updates.interrupted"), is_auto)
		return
	end
	local generation = timer_generation
	timer = tern.timer((INSTALL_SECONDS - age) * 1000, function()
		if generation ~= timer_generation or active ~= "install" then return end
		timer = nil
		local current = installed_version()
		finish_install(pending.version, if current and not newer(pending.version, current) then nil else msg("updates.interrupted"), is_auto)
	end)
end

local function start_install(target: string, is_auto: boolean)
	active = "install"
	cancel_timer()
	state.status = "installing"
	state_message = if is_auto then msg("updates.installing_auto", { version = target }) else msg("updates.installing_manual", { version = target })
	notify()
	local finished = false
	local function finish(failure: Message?)
		if finished then return end
		finished = true
		finish_install(target, failure, is_auto)
	end
	local ok, spawn_error = pcall(function()
		tern.process.run(
			{ installer_executable(), "plugin", "install", "github.com/thegeneralist01/tern-projects", "--force" },
			{ timeout_ms = INSTALL_SECONDS * 1000, cwd = tern.plugin.data }, function(result: any)
			if finished then return end
			if result.timed_out then finish(msg("updates.install_timed_out")); return end
			if result.status ~= 0 then
				local detail = if result.stderr ~= "" then result.stderr else result.stdout
				finish(msg("updates.installer_exit", { status = tostring(result.status), detail = tostring(detail):sub(1, 2000) }))
				return
			end
			finish(nil)
		end)
	end)
	if not ok and not finished then finish(msg("updates.start_installer_failed", { err = tostring(spawn_error) })) end
end

maybe_auto_install = function()
	if not started or not storage_ready then return end
	if not (cache.automatic and cache.auto_install) then return end
	if active ~= nil then return end
	if state.status ~= "available" then return end
	local target = state.latest_version
	if not target then return end
	if deletions ~= 0 then return end
	if cache.auto_attempted == target then return end
	local installed = installed_version()
	if not installed or not newer(target, installed) then return end

	local previous_attempted = cache.auto_attempted
	cache.auto_attempted = target
	cache.pending = { version = target, started_at = os.time(), auto = true }
	cache.failure = nil
	local saved, err = save()
	if not saved then
		cache.pending = nil
		cache.auto_attempted = previous_attempted
		state.status = "error"
		state_message = manual(msg("updates.save_auto_state_failed", { err = tostring(err) }))
		notify()
		return
	end
	start_install(target, true)
end

function updates.start()
	if started then return end
	started = true
	local loaded, load_error = load()
	storage_ready = loaded
	cached_state()
	local installed, read_error = installed_version()
	if installed then state.current_version = installed end
	if not loaded then state.status = "error"; state_message = manual(load_error :: Message); notify(); return end
	if cache.pending then recover_install(cache.pending); notify(); return end
	if not installed then
		state.status = "error"
		state_message = manual(read_error :: Message)
	else
		-- A failed in-app install leaves latest_version set; a newer installation
		-- from the terminal supersedes it, so the saved failure is stale.
		if cache.failure and cache.latest_version and not newer(cache.latest_version, installed) then
			cache.failure = nil
			cache.auto_failed = false
			local saved, save_error = save()
			if not saved then tern.log.error("Cannot clear superseded update failure: " .. tostring(save_error)) end
		end
		cached_state()
		maybe_auto_install()
	end
	schedule()
	notify()
end

function updates.get(): State
	return {
		status = state.status, current_version = state.current_version, latest_version = state.latest_version,
		checked_at = state.checked_at, automatic = state.automatic, auto_install = state.auto_install,
		auto_failed = state.auto_failed == true,
		message = render_message(state_message), command = COMMAND, install_blocked = deletions > 0,
	}
end
function updates.subscribe(on_change: () -> ()): () -> ()
	next_subscriber += 1
	local id = next_subscriber
	subscribers[id] = on_change
	return function() subscribers[id] = nil end
end

check = function()
	if not started then updates.start() end
	if active then return end
	if not storage_ready then
		local loaded, err = load()
		storage_ready = loaded
		if not loaded then state.status = "error"; state_message = manual(err :: Message); notify(); return end
		state.automatic = cache.automatic
		state.auto_install = cache.auto_install == true
		if cache.pending then recover_install(cache.pending); notify(); return end
	end
	cancel_timer()
	active = "check"
	cache.attempted_at = os.time()
	local saved, save_error = save()
	local installed, read_error = installed_version()
	local finished = false
	local function finish(latest: string?, failure: Message?)
		if finished then return end
		finished = true
		cache.latest_version = latest
		cache.auto_failed = false
		cache.failure = if failure then manual(failure) else nil
		if latest then cache.checked_at = os.time() end
		local persisted, persist_error = save()
		active = nil
		state.auto_failed = false
		state.checked_at = cache.checked_at
		state.latest_version = latest
		state.status = if failure or not persisted then "error" elseif latest and newer(latest, state.current_version) then "available" else "current"
		state_message = if not persisted then manual(msg("updates.save_check_state_failed", { err = tostring(persist_error) })) else cache.failure
		schedule()
		-- Starting an installation cancels the timer; finish_install reschedules.
		maybe_auto_install()
		notify()
	end
	if not saved then finish(nil, msg("updates.save_attempt_failed", { err = tostring(save_error) })); return end
	if not installed then finish(nil, read_error :: Message); return end
	state.current_version = installed
	state.status = "checking"
	state.latest_version = nil
	state.auto_failed = false
	state_message = nil
	notify()
	local ok, err = pcall((tern :: any).fetch, ENDPOINT, { timeout_ms = 10000 }, function(result: any)
		if finished then return end
		if result.timed_out then finish(nil, msg("updates.check_timed_out")); return end
		if result.error then finish(nil, msg("updates.check_failed", { err = tostring(result.error) })); return end
		if result.status ~= 200 then finish(nil, if result.status == 429 then msg("updates.check_http_rate_limited", { status = tostring(result.status) }) else msg("updates.check_http", { status = tostring(result.status) })); return end
		if type(result.body) ~= "string" then finish(nil, msg("updates.metadata_not_text")); return end
		local latest, metadata_error = manifest_version(result.body)
		finish(latest, metadata_error)
	end)
	if not ok and not finished then finish(nil, msg("updates.start_check_failed", { err = tostring(err) })) end
end

function updates.check()
	check()
end

function updates.set_automatic(enabled: boolean)
	if not started then updates.start() end
	if not storage_ready then state.status = "error"; state_message = manual(msg("updates.unreadable_prefs")); notify(); return end
	if cache.automatic == enabled then return end
	local previous = cache.automatic
	cache.automatic = enabled
	local saved, err = save()
	if not saved then
		cache.automatic = previous
		state.status = "error"
		state_message = manual(msg("updates.save_auto_pref_failed", { err = tostring(err) }))
		notify()
		return
	end
	state.automatic = enabled
	-- Do not cancel an already approved installation's recovery deadline.
	if active ~= "install" then schedule() end
	if enabled then maybe_auto_install() end
	notify()
end
function updates.set_auto_install(enabled: boolean)
	if not started then updates.start() end
	if not storage_ready then state.status = "error"; state_message = manual(msg("updates.unreadable_prefs")); notify(); return end
	if cache.auto_install == enabled then
		if state.auto_install ~= enabled then
			state.auto_install = enabled
			if enabled then maybe_auto_install() end
			notify()
		end
		return
	end
	local previous = cache.auto_install
	cache.auto_install = enabled
	local saved, err = save()
	if not saved then
		cache.auto_install = previous
		state.status = "error"
		state_message = manual(msg("updates.save_auto_install_pref_failed", { err = tostring(err) }))
		notify()
		return
	end
	state.auto_install = enabled
	if enabled then
		maybe_auto_install()
	end
	notify()
end


-- Reloading the plugin must not interrupt permanent source cleanup. This shared
-- host guard also rejects a deletion queued until after installation began.
function updates.begin_deletion(): ((() -> ())?, string?)
	if not started then updates.start() end
	if active == "install" then return nil, i18n.t("updates.update_in_progress_delete", "A plugin update is in progress. Wait before deleting a chat.") end
	deletions += 1
	notify()
	local released = false
	return function()
		if released then return end
		released = true
		deletions -= 1
		if deletions == 0 then
			tern.timer(0, function() maybe_auto_install() end)
		end
		notify()
	end, nil
end

function updates.install(expected_version: string)
	if not started then updates.start() end
	if active or state.status ~= "available" or state.latest_version ~= expected_version then return end
	if deletions > 0 then
		state_message = msg("updates.wait_deletion_before_install")
		notify()
		return
	end
	if not storage_ready then state.status = "error"; state_message = manual(msg("updates.save_approval_failed")); notify(); return end
	local installed, read_error = installed_version()
	if not installed or installed ~= state.current_version or not newer(expected_version, installed) then
		state.status = "error"
		state_message = manual(read_error or msg("updates.plugin_changed"))
		notify()
		return
	end
	cache.pending = { version = expected_version, started_at = os.time(), auto = false }
	cache.auto_failed = false
	cache.failure = nil
	local saved, err = save()
	if not saved then
		cache.pending = nil
		state.status = "error"
		state_message = manual(msg("updates.save_approval_not_started", { err = tostring(err) }))
		notify()
		return
	end
	start_install(expected_version, false)
end

updates.tern_executable = installer_executable

return updates
