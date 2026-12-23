--!strict
-- Thin wrapper around Tern's native `tern.i18n` API with safe English fallbacks
-- when running on older Tern builds or standalone Luau test fixtures.

local i18n = {}

local function api(): any?
	if type(tern) ~= "table" then return nil end
	local handle = (tern :: any).i18n
	if type(handle) ~= "table" then return nil end
	return handle
end

local function interpolate(template: string, args: { [string]: any }?): string
	if type(args) ~= "table" then return template end
	return (string.gsub(template, "{([%w_]+)}", function(name: string): string
		local value = args[name]
		if value == nil then return "{" .. name .. "}" end
		return tostring(value)
	end))
end

function i18n.locale(): string
	local handle = api()
	if handle and type(handle.locale) == "function" then
		local ok, value = pcall(handle.locale)
		if ok and type(value) == "string" and value ~= "" then return value end
	end
	return "en"
end

function i18n.t(key: string, default: string, args: { [string]: any }?): string
	local handle = api()
	if handle and type(handle.t) == "function" then
		local has = true
		if type(handle.has) == "function" then
			local ok, found = pcall(handle.has, key)
			has = ok and found == true
		end
		if has then
			local ok, text = pcall(handle.t, key, args)
			if ok and type(text) == "string" then return text end
		end
	end
	return interpolate(default, args)
end

function i18n.plural(key: string, count: number, one: string, many: string?, extra: { [string]: any }?): string
	local args: { [string]: any } = { count = count }
	if type(extra) == "table" then
		for k, v in extra do args[k] = v end
	end
	local handle = api()
	if handle and type(handle.t) == "function" then
		local has = true
		if type(handle.has) == "function" then
			local ok, found = pcall(handle.has, key)
			has = ok and found == true
		end
		if has then
			local ok, text = pcall(handle.t, key, args)
			if ok and type(text) == "string" then return text end
		end
	end
	local template = if count == 1 then one else (many or one)
	return interpolate(template, args)
end

return i18n
