#!/usr/bin/env python3
"""Validate localization catalogs and runtime locale adaptation without a model or network."""
import argparse
import json
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile


REQUIRED_MANIFEST_KEYS = {
    "manifest.name",
    "manifest.description",
    "manifest.blocks.panel.title",
}

DYNAMIC_KEY_PREFIXES = (
    "time.months.",
    "editor.icon.",
    "panel.placement.",
)

STATIC_KEY_RE = re.compile(r'i18n\.(?:t|plural)\(\s*"([^"]+)"')
MENU_META_KEY_RE = re.compile(r'\{key = "([^"]+)", label =')
ICU_BLOCK_RE = re.compile(r"\{([A-Za-z_][A-Za-z0-9_]*),\s*(?:plural|select)\s*,")


def flatten(obj: dict, prefix: str = "") -> dict[str, str]:
    out: dict[str, str] = {}
    for key, value in obj.items():
        full = f"{prefix}.{key}" if prefix else key
        if isinstance(value, dict):
            out.update(flatten(value, full))
        elif isinstance(value, str):
            out[full] = value
        else:
            raise ValueError(f"Catalog value at {full!r} must be string or object, got {type(value).__name__}")
    return out


def placeholders(text: str) -> set[str]:
    names = set(ICU_BLOCK_RE.findall(text))
    stripped = re.sub(r"\{[A-Za-z_][A-Za-z0-9_]*,\s*(?:plural|select)\s*,", "{", text)
    for match in re.finditer(r"\{([A-Za-z_][A-Za-z0-9_]*)\}", stripped):
        names.add(match.group(1))
    return names


def check_catalogs(root: Path) -> dict[str, dict[str, str]]:
    locales_dir = root / "locales"
    files = sorted(locales_dir.glob("*.json"))
    if not files:
        raise AssertionError("No JSON catalogs found under locales/")
    catalogs: dict[str, dict[str, str]] = {}
    for path in files:
        data = json.loads(path.read_text(encoding="utf-8"))
        if not isinstance(data, dict):
            raise AssertionError(f"{path.name}: top-level JSON must be an object")
        catalogs[path.stem] = flatten(data)

    if "en" not in catalogs:
        raise AssertionError("Missing required base catalog locales/en.json")
    en = catalogs["en"]
    en_keys = set(en.keys())
    missing_manifest = REQUIRED_MANIFEST_KEYS - en_keys
    if missing_manifest:
        raise AssertionError(f"en.json missing manifest keys: {sorted(missing_manifest)}")

    for locale, entries in catalogs.items():
        keys = set(entries.keys())
        missing = sorted(en_keys - keys)
        extra = sorted(keys - en_keys)
        if missing or extra:
            raise AssertionError(f"{locale}.json key mismatch: missing={missing[:10]}, extra={extra[:10]}")
        for key, value in entries.items():
            if value == "":
                raise AssertionError(f"{locale}.json has empty translation for {key!r}")
            en_vars = placeholders(en[key])
            loc_vars = placeholders(value)
            if en_vars != loc_vars:
                raise AssertionError(
                    f"{locale}.json placeholder mismatch at {key!r}: en={sorted(en_vars)}, {locale}={sorted(loc_vars)}"
                )

    referenced: set[str] = set(REQUIRED_MANIFEST_KEYS)
    runtime_files = [
        *(root / "lib").glob("*.luau"),
        *(root / "blocks").glob("*.luau"),
        root / "window.luau",
        root / "host.luau",
    ]
    for path in runtime_files:
        text = path.read_text(encoding="utf-8")
        referenced.update(
            key for key in STATIC_KEY_RE.findall(text)
            if not key.endswith(".")
        )
        referenced.update(MENU_META_KEY_RE.findall(text))

    for key in en_keys:
        if any(key.startswith(prefix) for prefix in DYNAMIC_KEY_PREFIXES):
            referenced.add(key)

    missing_refs = sorted(referenced - en_keys)
    if missing_refs:
        raise AssertionError(f"Luau references missing catalog keys: {missing_refs}")

    unused = sorted(en_keys - referenced)
    if unused:
        raise AssertionError(f"Unused catalog keys in en.json: {unused}")

    print(
        f"Localization catalogs: {len(catalogs)} locales, {len(en_keys)} keys verified "
        f"({', '.join(sorted(catalogs.keys()))})"
    )
    return catalogs


def run_luau_checks(root: Path, runtime: str, catalogs: dict[str, dict[str, str]]) -> int:
    catalog_lua_parts = []
    for locale, entries in catalogs.items():
        items = ",\n".join(
            f"        [{json.dumps(k, ensure_ascii=False)}] = {json.dumps(v, ensure_ascii=False)}"
            for k, v in sorted(entries.items())
        )
        catalog_lua_parts.append(f"    [{json.dumps(locale)}] = {{\n{items}\n    }}")
    catalog_lua = "{\n" + ",\n".join(catalog_lua_parts) + "\n}"

    fixture = r'''
local assertions = 0
local function check(value, message)
    assert(value, message)
    assertions += 1
end

local catalogs = __CATALOGS__
local active_locale = "en"
local handlers = {}
local registered_commands = {}
local kv = {}
local function node(kind, props, children)
    return {kind = kind, props = props or {}, children = children or {}}
end

local function mock_format(template, args)
    if type(args) ~= "table" then return template end
    local out = string.gsub(template, "{(%w+),%s*plural,%s*one%s*{([^}]*)}%s*other%s*{([^}]*)}}", function(var, one, other)
        local n = args[var]
        local picked = if n == 1 then one else other
        return (string.gsub(picked, "#", tostring(n)))
    end)
    return (string.gsub(out, "{([%w_]+)}", function(name)
        local v = args[name]
        if v == nil then return "{" .. name .. "}" end
        return tostring(v)
    end))
end

local fake_i18n = {
    locale = function() return active_locale end,
    has = function(key)
        local cat = catalogs[active_locale] or catalogs.en
        return cat ~= nil and cat[key] ~= nil
    end,
    t = function(key, args)
        local cat = catalogs[active_locale] or catalogs.en
        local tpl = cat[key] or (catalogs.en and catalogs.en[key])
        if tpl == nil then return key end
        return mock_format(tpl, args)
    end,
}

tern = {
    ui = {
        node = node,
        el = node,
        col = function(children) return node("col", nil, children) end,
        span = function(text) return node("span", {text = text}) end,
        link = function(text, href) return node("span", {text = text, href = href}) end,
        md = function(text) return node("md", {text = text}) end,
    },
    json = {
        array = function(v) return v end,
        null = false,
        decode = function(v) return {} end,
        encode = function(v) return "" end,
    },
    fs = {exists = function() return true end, write = function() end, read = function() return "" end, list = function() return {} end},
    pane = {list = function() return {{pane = 1}} end},
    plugin = {data = "/tmp/i18n-test"},
    runtime = {os = "windows"},
    getenv = function() return nil end,
    now = function() return 1000 end,
    timer = function() return {cancel = function() end} end,
    kv = {get = function(k) return kv[k] end, set = function(k, v) kv[k] = v end},
    on = function(name, fn) handlers[name] = fn end,
    command = function(spec) registered_commands[spec.id] = spec end,
    route = {link = function() end},
    log = {error = function() end},
}

local modules = {
    resume = {},
    updates = {
        get = function() return {status = "idle", current_version = "0.2.25", automatic = true, auto_install = false, install_blocked = false, command = "cmd"} end,
        subscribe = function() return function() end end,
        tern_executable = function() return "tern" end,
    },
    ["follow-cwd"] = {start = function() end, track = function() end},
    ["live-agents"] = {start = function() end},
    sidebar = {start = function() end, toggle = function() end, show = function() end, hide = function() end},
    ["workspace-agents"] = {start = function() end},
    ["open-chats"] = {list = function() return {} end, cycle = function() end, focus = function() end},
    cli = {
        status = function() return nil end,
        run = function(_, _, cb) if cb then cb({}) end end,
        request = function(_, cb) if cb then cb({}) end end,
    },
}

local function require(path)
    local name = string.match(path, "([^/]+)$")
    return assert(modules[name], "unknown fixture dependency: " .. path)
end

__MODULES__

-- 1. Fallback without tern.i18n
tern.i18n = nil
check(modules.i18n.locale() == "en", "fallback locale is en")
check(modules.i18n.t("panel.nav.projects", "Projects") == "Projects", "fallback returns English default")
check(modules.i18n.plural("panel.bar.chat_count", 1, "{count} chat", "{count} chats") == "1 chat", "fallback singular pluralizes")
check(modules.i18n.plural("panel.bar.chat_count", 3, "{count} chat", "{count} chats") == "3 chats", "fallback pluralizes")
check(modules.fmt.age(os.time() * 1000 - 5000) == "now", "fmt.age fallback now")
check(modules.fmt.ago(os.time() * 1000 - 120000) == "2 minutes ago", "fmt.ago fallback minutes")
check(modules["sidebar-view"].live_state({state = "working", since = os.time() - 5}, os.time()).text == "Working 5s", "sidebar-view fallback working")

-- 2. Active tern.i18n with zh-Hans
tern.i18n = fake_i18n
active_locale = "zh-Hans"
check(modules.i18n.locale() == "zh-Hans", "active locale is zh-Hans")
check(modules.fmt.age(os.time() * 1000 - 5000) == "刚刚", "fmt.age zh-Hans now")
check(modules.fmt.ago(os.time() * 1000 - 120000) == "2 分钟前", "fmt.ago zh-Hans minutes")
check(modules["sidebar-view"].live_state({state = "working", since = os.time() - 5}, os.time()).text == "运行中 5秒", "sidebar-view zh-Hans working")
check(modules["sidebar-view"].pr_label({number = 42, state = "MERGED"}) == "#42 已合并", "sidebar-view zh-Hans PR merged")

-- 3. window.luau re-registers localized command titles on locale event
active_locale = "en"
__WINDOW__
check(registered_commands.projects.title == "Projects", "window registers English command title initially")
check(registered_commands.search.title == "Projects: Search", "window registers English search command title")
check(type(handlers.locale) == "function", "window subscribes to locale event")
active_locale = "zh-Hans"
handlers.locale({locale = "zh-Hans", prev = "en", dir = "ltr"})
check(registered_commands.projects.title == "项目", "window updates command title to zh-Hans on locale change")
check(registered_commands.search.title == "项目：搜索", "window updates search command title to zh-Hans")

-- 4. panel.luau rebuilds cached headers automatically when locale changes before view()
local cx = {pane = 1, render = function() end, frame = function() end, toast = function() end, open = function() end, copy = function() end}
active_locale = "en"
local s = modules.panel.init(cx, {"projects", "/tmp"}, nil)
check(s.rows["h:live"].ref.label == "Open chats", "panel starts in English")
check(s.rows["h:projects"].ref.label == "Projects", "panel projects header in English")
check(s.rows["h:recent"].ref.label == "Recents", "panel recents header in English")
check(modules.panel.title(s) == "Projects", "panel title in English")

active_locale = "zh-Hans"
modules.panel.view(s, cx)
check(s.rows["h:live"].ref.label == "已打开对话", "panel rebuilds live header to zh-Hans")
check(s.rows["h:projects"].ref.label == "项目", "panel rebuilds projects header to zh-Hans")
check(s.rows["h:recent"].ref.label == "最近对话", "panel rebuilds recents header to zh-Hans")
check(modules.panel.title(s) == "项目", "panel title switches to zh-Hans")

active_locale = "en"
modules.panel.view(s, cx)
check(s.rows["h:live"].ref.label == "Open chats", "panel switches live header back to English")
check(modules.panel.title(s) == "Projects", "panel title switches back to English")

print("i18n runtime: " .. tostring(assertions) .. " assertions passed (no model or network)")
'''
    names = ("i18n", "textfield", "fmt", "input", "ui", "picker", "project-editor", "chat-launch", "workspaces", "sidebar-view", "panel")
    module_chunks = []
    for name in names:
        path = root / ("blocks/panel.luau" if name == "panel" else f"lib/{name}.luau")
        source = path.read_text(encoding="utf-8")
        module_chunks.append(f'modules["{name}"] = (function()\n{source}\nend)()')
    window_source = (root / "window.luau").read_text(encoding="utf-8")
    fixture = fixture.replace("__CATALOGS__", catalog_lua)
    fixture = fixture.replace("__MODULES__", "\n".join(module_chunks))
    fixture = fixture.replace("__WINDOW__", f"(function()\n{window_source}\nend)()")

    with tempfile.TemporaryDirectory(prefix="tern-i18n-") as directory:
        file = Path(directory) / "i18n_test.luau"
        file.write_text(fixture, encoding="utf-8")
        return subprocess.run([runtime, str(file)], check=False).returncode


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--runtime", default="luau")
    args = parser.parse_args()
    runtime = shutil.which(args.runtime)
    if runtime is None:
        parser.error(f"Luau runtime not found: {args.runtime}")
    root = Path(__file__).resolve().parent.parent
    catalogs = check_catalogs(root)
    return run_luau_checks(root, runtime, catalogs)


if __name__ == "__main__":
    sys.exit(main())
