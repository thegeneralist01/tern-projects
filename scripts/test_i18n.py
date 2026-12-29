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
MSG_KEY_RE = re.compile(r'\bmsg\(\s*"([^"]+)"')
MENU_META_KEY_RE = re.compile(r'\{key = "([^"]+)", label =')
ICU_BLOCK_RE = re.compile(r"\{([A-Za-z_][A-Za-z0-9_]*),\s*(?:plural|select)\s*,")
I18N_USE_RE = re.compile(r"\bi18n\.")
I18N_IMPORT_RE = re.compile(r"local\s+i18n\s*=\s*require\(")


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
    missing_imports = []
    for path in runtime_files:
        text = path.read_text(encoding="utf-8")
        if path.name != "i18n.luau" and I18N_USE_RE.search(text) and not I18N_IMPORT_RE.search(text):
            missing_imports.append(path.relative_to(root).as_posix())
        referenced.update(
            key for key in STATIC_KEY_RE.findall(text)
            if not key.endswith(".")
        )
        referenced.update(MSG_KEY_RE.findall(text))
        referenced.update(MENU_META_KEY_RE.findall(text))

    if missing_imports:
        raise AssertionError(f"Luau files use i18n without importing ./i18n: {missing_imports}")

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
check(modules.fmt.path("C:/Users/me/app") == "C:\\Users\\me\\app", "fmt.path renders Windows paths with backslashes")
check(modules.fmt.sep() == "\\", "fmt.sep is backslash on Windows")
check(modules.fmt.same_path("C:/Users/me/app", "c:\\users\\me\\app"), "fmt.same_path ignores Windows case and separators")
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
local opened_urls = {}
local cx = {pane = 1, render = function() end, frame = function() end, toast = function() end, open = function(_, url) table.insert(opened_urls, url) end, copy = function() end}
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

-- 5. Native right-click menus (actions.menu) use localized labels and preserve action IDs
local function find_item(node, target_key)
    if type(node) ~= "table" then return nil end
    if node.kind == "item" and node.props and node.props.key == target_key then return node end
    if type(node.children) == "table" then
        for _, child in node.children do
            local found = find_item(child, target_key)
            if found then return found end
        end
    else
        for _, child in node do
            if type(child) == "table" then
                local found = find_item(child, target_key)
                if found then return found end
            end
        end
    end
    return nil
end

local function find_menu_entry(menu, id)
    for _, entry in menu do
        if type(entry) == "table" and entry.id == id then return entry end
    end
    return nil
end

local function has_separator(menu)
    for _, entry in menu do
        if entry == "-" then return true end
    end
    return false
end

local function check_structured_menu(menu, label)
    check(type(menu) == "table" and #menu > 0, label .. " menu is non-empty")
    for _, entry in menu do
        check(
            entry == "-" or (type(entry) == "table" and type(entry.id) == "string" and type(entry.label) == "string" and entry.label ~= ""),
            label .. " uses structured menu entries or separators"
        )
    end
end

local function check_english_menus(v, prefix, proj_key)
    local live_node = find_item(v.main, "live:7")
    check(live_node ~= nil, prefix .. " live row rendered")
    local live_menu = live_node.props.actions.menu
    check_structured_menu(live_menu, prefix .. " live")
    check(find_menu_entry(live_menu, "live-focus").label == "Focus agent", prefix .. " live-focus label")
    check(find_menu_entry(live_menu, "live-copy-cwd").label == "Copy folder", prefix .. " live-copy-cwd label")

    local pin_node = find_item(v.main, "pin:s1")
    check(pin_node ~= nil, prefix .. " session row rendered")
    local pin_menu = pin_node.props.actions.menu
    check_structured_menu(pin_menu, prefix .. " session")
    check(find_menu_entry(pin_menu, "resume").label == "Resume", prefix .. " session resume label")
    check(has_separator(pin_menu), prefix .. " session has separator")
    local del = find_menu_entry(pin_menu, "delete-permanently…")
    check(del ~= nil and del.label == "Delete permanently…" and del.danger == true, prefix .. " session delete label and danger flag")

    local pr_node = find_item(v.main, proj_key .. ":pr")
    check(pr_node ~= nil, prefix .. " pr row rendered")
    local pr_menu = pr_node.props.actions.menu
    check_structured_menu(pr_menu, prefix .. " pr")
    check(find_menu_entry(pr_menu, "open-pr").label == "Open PR in browser", prefix .. " pr open label")
    check(find_menu_entry(pr_menu, "copy-pr").label == "Copy PR URL", prefix .. " pr copy label")

    local proj_node = find_item(v.main, proj_key)
    check(proj_node ~= nil, prefix .. " project row rendered")
    local proj_menu = proj_node.props.actions.menu
    check_structured_menu(proj_menu, prefix .. " project")
    check(find_menu_entry(proj_menu, "new-chat").label == "New chat", prefix .. " project new-chat label")
    local rm = find_menu_entry(proj_menu, "remove-project…")
    check(rm ~= nil and rm.label == "Remove project…" and rm.danger == true, prefix .. " project remove label and danger flag")
end

s.view = "mine"
s.live = {{pane = 7, title = "Live agent", cwd = "/tmp/app", state = "idle", focused = true}}
s.pinned = {{uid = "s1", agent = "codex", title = "Pinned chat", cwd = "/tmp/app", updated_ms = 1000, pinned = true}}
s.projects = {{id = "p1", name = "Demo", folders = {"/tmp/app"}, count = 1, sessions = {}}}
s.prs = {["/tmp/app"] = {current = {number = 42, title = "Fix PR", url = "https://github.com/o/r/pull/42", state = "OPEN"}, open = {}}}

-- Trigger rebuild via locale transition to discover actual project row key, then expand it.
active_locale = "zh-Hans"
modules.panel.view(s, cx)
local proj_key = nil
for _, k in s.order do
    if s.rows[k] and s.rows[k].kind == "project" then proj_key = k; break end
end
check(proj_key ~= nil, "project row key discovered")
s.expanded[proj_key] = true

active_locale = "en"
local view_en = modules.panel.view(s, cx)
check_english_menus(view_en, "en", proj_key)

active_locale = "zh-Hans"
local view_zh = modules.panel.view(s, cx)
local live_zh = find_item(view_zh.main, "live:7").props.actions.menu
check_structured_menu(live_zh, "zh-Hans live")
check(find_menu_entry(live_zh, "live-focus").label == "聚焦智能体", "zh-Hans live-focus label")
check(find_menu_entry(live_zh, "live-copy-cwd").label == "复制文件夹路径", "zh-Hans live-copy-cwd label")

local pin_zh = find_item(view_zh.main, "pin:s1").props.actions.menu
check_structured_menu(pin_zh, "zh-Hans session")
check(find_menu_entry(pin_zh, "resume").label == "恢复对话", "zh-Hans session resume label")
check(has_separator(pin_zh), "zh-Hans session has separator")
local del_zh = find_menu_entry(pin_zh, "delete-permanently…")
check(del_zh ~= nil and del_zh.label == "永久删除…" and del_zh.danger == true, "zh-Hans session delete label and danger flag")

local pr_zh = find_item(view_zh.main, proj_key .. ":pr").props.actions.menu
check_structured_menu(pr_zh, "zh-Hans pr")
check(find_menu_entry(pr_zh, "open-pr").label == "在浏览器打开 PR", "zh-Hans pr open label")
check(find_menu_entry(pr_zh, "copy-pr").label == "复制 PR 链接", "zh-Hans pr copy label")

local proj_zh = find_item(view_zh.main, proj_key).props.actions.menu
check_structured_menu(proj_zh, "zh-Hans project")
check(find_menu_entry(proj_zh, "new-chat").label == "新建对话", "zh-Hans project new-chat label")
local rm_zh = find_menu_entry(proj_zh, "remove-project…")
check(rm_zh ~= nil and rm_zh.label == "移除项目…" and rm_zh.danger == true, "zh-Hans project remove label and danger flag")

-- Fallback without tern.i18n (transition from zh-Hans so view() rebuilds)
tern.i18n = nil
local view_fb = modules.panel.view(s, cx)
check_english_menus(view_fb, "fallback", proj_key)
tern.i18n = fake_i18n

-- Right-click action dispatch still maps live-focus to the clicked row's pane
modules.panel.event(s, {ev = "action", id = "main.rows.live:7", act = "live-focus"}, cx)
check(opened_urls[#opened_urls] == "tern-projects://focus?pane=7", "live-focus right-click action opens focused pane")

-- 6. Real lib/sidebar.luau imports ./i18n and localizes remote-host and unavailable toasts
local real_sidebar = (function()
__SIDEBAR__
end)()
local sb_toasts = {}
local sb_host = {id = 1, name = "devbox", kind = "remote", sessions = {99}}
local sb_block_types = {}
local sb_cx = {
    hosts = {current = function() return sb_host end},
    session = {
        block_types = function() return sb_block_types end,
        tabs = function() return {{id = 1, session = 1, shown = true}} end,
        panes = function() return {{pane = 10, tab = 1, block = "terminal", cwd = "/tmp"}} end,
        pane = function() return {pane = 10, tab = 1, block = "terminal", cwd = "/tmp"} end,
        tab = function() return {tab = 1, root = {pane = 10}, floats = {}, zoomed = false, focus = 10} end,
        layout = function() return {tab = 1, root = {pane = 10}, floats = {}, zoomed = false, focus = 10} end,
        read = function() return nil end,
        tab_of = function() return 1 end,
        focused = function() return 10 end,
        event = function() end,
    },
    layout = {focus = function() end, close = function() end, move = function() end, ratio = function() end, set_ratio = function() end, split = function() return nil end},
    new_block = function() return nil end,
    toast = function(_, level, title, body) table.insert(sb_toasts, {level = level, title = title, body = body}) end,
}

active_locale = "en"
sb_toasts = {}
check(real_sidebar.show(sb_cx, "projects", "/remote") == nil, "remote sidebar returns nil when host lacks plugin")
check(#sb_toasts == 1 and sb_toasts[1].title == "Projects isn't available on devbox", "sidebar remote unavailable toast in en")

active_locale = "zh-Hans"
sb_toasts = {}
check(real_sidebar.show(sb_cx, "projects", "/remote") == nil, "remote sidebar returns nil in zh-Hans")
check(#sb_toasts == 1 and sb_toasts[1].title == "项目插件在 devbox 上不可用", "sidebar remote unavailable toast in zh-Hans")

sb_host = {id = 2, kind = "remote", sessions = {99}}
sb_toasts = {}
check(real_sidebar.show(sb_cx, "projects", "/remote") == nil, "unnamed remote sidebar returns nil in zh-Hans")
check(#sb_toasts == 1 and sb_toasts[1].title == "项目插件在 此主机 上不可用", "sidebar unnamed remote fallback host label in zh-Hans")

sb_host = {id = 0, name = "local", kind = "local", sessions = {1}}
sb_block_types = {{kind = "tern-projects.panel"}}
sb_toasts = {}
check(real_sidebar.show(sb_cx, "projects", "/tmp") == nil, "local unavailable sidebar returns nil when panel creation fails")
check(#sb_toasts == 1 and sb_toasts[1].title == "项目侧边栏不可用", "sidebar local unavailable toast in zh-Hans")

-- 7. Open pickers, confirms, options menu, editor browser, and workspace dialog refresh in place on locale change
local function find_picker_item(p, id)
    for _, it in p.items or {} do if it.id == id then return it end end
    return nil
end
local function find_picker_action(p, id)
    for _, a in p.actions or {} do if a.id == id then return a end end
    return nil
end
local function find_button_by_id(btns, id)
    for _, b in btns or {} do if b.id == id then return b end end
    return nil
end

-- 7a. new-chat picker
active_locale = "en"
s.ctx_cwd = "/tmp/demo"
modules.panel.view(s, cx)
modules.panel.event(s, {ev = "action", id = "main", act = "new-chat-launcher", value = '{"cwd":"/tmp/demo","choose":false}'}, cx)
local nc_ref = s.picker
check(nc_ref ~= nil and nc_ref.kind == "new-chat", "new-chat picker opened")
nc_ref.selected = "local"
active_locale = "zh-Hans"
modules.panel.view(s, cx)
check(s.picker == nc_ref, "new-chat picker object identity preserved")
check(nc_ref.selected == "local", "new-chat picker selection preserved on en -> zh-Hans")
check(nc_ref.title == "新建对话", "new-chat picker title switched to zh-Hans")
check(nc_ref.subtitle == "选择对话运行位置", "new-chat picker subtitle switched to zh-Hans")
check(find_picker_item(nc_ref, "suggested").label == "当前目录" and find_picker_item(nc_ref, "suggested").group == "本地", "new-chat suggested item localized")
check(find_picker_item(nc_ref, "local").label == "选择其他文件夹…", "new-chat local item localized")
check(find_picker_item(nc_ref, "add-host").label == "添加远程主机…" and find_picker_item(nc_ref, "add-host").group == "远程主机", "new-chat add-host item localized")
check(find_picker_action(nc_ref, "close").label == "取消" and find_picker_action(nc_ref, "choose").label == "开始对话", "new-chat actions localized to zh-Hans")

nc_ref.query.text = "demo"
nc_ref.query.cursor = 2
nc_ref.selected = "suggested"
active_locale = "en"
modules.panel.view(s, cx)
check(nc_ref.query.text == "demo" and nc_ref.query.cursor == 2, "new-chat query text and cursor preserved")
check(nc_ref.selected == "suggested", "new-chat selection preserved on zh-Hans -> en")
check(nc_ref.title == "New chat", "new-chat picker title switched back to en")
check(find_picker_action(nc_ref, "close").label == "Cancel" and find_picker_action(nc_ref, "choose").label == "Start chat", "new-chat actions switched back to en")

-- 7b. custom-command picker preserves typed command
s.picker = nil
modules.panel.event(s, {ev = "action", id = "main", act = "custom-commands"}, cx)
modules.panel.event(s, {ev = "action", id = "layer.picker:custom-commands", act = "choose"}, cx)
local cc_ref = s.picker
check(cc_ref ~= nil and cc_ref.kind == "custom-command", "custom-command picker opened")
cc_ref.query.text = "omp-astra --fast"
active_locale = "zh-Hans"
modules.panel.view(s, cx)
check(cc_ref.query.text == "omp-astra --fast", "custom-command query preserved")
check(cc_ref.title == "添加自定义命令", "custom-command title localized")
check(find_picker_action(cc_ref, "save").label == "保存命令", "custom-command save button localized")

-- 7c. resume-placement picker preserves selected placement
active_locale = "en"
modules.panel.view(s, cx)
s.picker = nil
modules.panel.event(s, {ev = "action", id = "main", act = "resume-placement"}, cx)
local pl_ref = s.picker
check(pl_ref ~= nil and pl_ref.kind == "resume-placement", "resume-placement picker opened")
pl_ref.selected = "right"
active_locale = "zh-Hans"
modules.panel.view(s, cx)
check(pl_ref.selected == "right", "resume-placement selection preserved")
check(pl_ref.title == "恢复对话位置", "resume-placement title localized")
check(find_picker_item(pl_ref, "right").label == "向右分屏", "resume-placement item localized")

-- 7d. Confirmation dialogs (remote-forget and remove)
active_locale = "en"
modules.panel.view(s, cx)
s.picker = nil
modules.panel.event(s, {ev = "action", id = "main", act = "remote-forget", value = "devbox"}, cx)
local rf_ref = s.confirm
check(rf_ref ~= nil and rf_ref.kind == "remote-forget", "remote-forget confirm opened")
rf_ref.focus = 2
active_locale = "zh-Hans"
modules.panel.view(s, cx)
check(s.confirm == rf_ref and rf_ref.focus == 2, "remote-forget confirm identity and focus preserved")
check(rf_ref.title == "遗忘远程主机 “devbox”？", "remote-forget confirm title localized")
check(find_button_by_id(rf_ref.buttons, "cancel").label == "取消" and find_button_by_id(rf_ref.buttons, "forget-remote").label == "遗忘", "remote-forget buttons localized")

active_locale = "en"
modules.panel.view(s, cx)
s.confirm = nil
modules.panel.event(s, {ev = "action", id = "main.rows." .. proj_key, act = "remove-project…"}, cx)
local rm_ref = s.confirm
check(rm_ref ~= nil and rm_ref.kind == "remove", "remove confirm opened")
rm_ref.focus = 2
active_locale = "zh-Hans"
modules.panel.view(s, cx)
check(s.confirm == rm_ref and rm_ref.focus == 2, "remove confirm identity and focus preserved")
check(rm_ref.title == "移除 “Demo”？", "remove confirm title localized")
check(find_button_by_id(rm_ref.buttons, "cancel").label == "取消" and find_button_by_id(rm_ref.buttons, "remove-confirm").label == "移除项目", "remove confirm buttons localized")

-- Re-matching project chats keeps the same consent target when the locale changes.
active_locale = "en"
s.confirm = nil
modules.panel.view(s, cx)
modules.panel.event(s, {ev = "action", id = "main.rows." .. proj_key, act = "rematch-chats…"}, cx)
local rematch_ref = s.confirm
check(rematch_ref ~= nil, "re-match project chats confirmation opened")
rematch_ref.focus = 2
active_locale = "zh-Hans"
modules.panel.view(s, cx)
check(s.confirm == rematch_ref and rematch_ref.focus == 2, "re-match confirmation and focus preserved")
check(rematch_ref.title == "重新匹配“Demo”的对话？", "re-match confirmation title localized")
check(find_button_by_id(rematch_ref.buttons, "cancel").label == "取消" and find_button_by_id(rematch_ref.buttons, "rematch-confirm").label == "重新匹配对话", "re-match confirmation buttons localized")

-- 7e. Options menu title refreshes on locale switch
active_locale = "en"
s.confirm = nil
modules.panel.view(s, cx)
modules.panel.event(s, {ev = "action", id = "main", act = "panel-options"}, cx)
check(s.menu ~= nil and s.menu.title == "Projects", "options menu starts in English")
active_locale = "zh-Hans"
local menu_view_zh = modules.panel.view(s, cx)
check(s.menu.title == "项目" and menu_view_zh.layer.children[1].props.head == "项目", "options menu title and overlay head localized")

-- 7f. Editor folder browser refreshes while keeping typed query
active_locale = "en"
s.menu = nil
modules.panel.view(s, cx)
s.editor = modules["project-editor"].new({name = "", folders = {}})
s.editor.launch_only = true
modules["project-editor"].open_browser(s.editor, nil)
s.editor.browser.picker.query.text = "/tmp/foo"
active_locale = "zh-Hans"
modules.panel.view(s, cx)
check(s.editor.browser.picker.query.text == "/tmp/foo", "editor browser query preserved")
check(s.editor.browser.picker.title == "新建对话", "editor browser title localized")
check(s.editor.browser.picker.placeholder == "输入路径，如 ~/work/app", "editor browser placeholder localized")

-- 7g. Workspace form dialog refreshes while keeping field text
active_locale = "en"
s.editor = nil
modules.panel.view(s, cx)
s.workspaces.dialog = {
    kind = "new",
    title = "New workspace",
    body = {},
    buttons = {{id = "cancel", label = "Cancel"}, {id = "submit", label = "Create", variant = "primary"}},
    field = modules.textfield.new("my-ws"),
    all = false,
    focus = 0,
    source = "/tmp/app",
}
active_locale = "zh-Hans"
modules.panel.view(s, cx)
check(s.workspaces.dialog.field.text == "my-ws", "workspace dialog field text preserved")
check(s.workspaces.dialog.title == "新建工作区", "workspace dialog title localized")
check(find_button_by_id(s.workspaces.dialog.buttons, "cancel").label == "取消" and find_button_by_id(s.workspaces.dialog.buttons, "submit").label == "创建", "workspace dialog buttons localized")
s.workspaces.dialog = nil

-- 8. Real lib/updates.luau stores structured message keys across locale switches & reload (simulated HTTP 503)
local updates_kv = {}
local saved_kv_api = tern.kv
local saved_fs = tern.fs
local saved_fetch = tern.fetch
local saved_plugin = tern.plugin
tern.kv = {get = function(k) return updates_kv[k] end, set = function(k, v) updates_kv[k] = v end}
tern.plugin = {data = "/tmp/i18n-test", dir = "/tmp/i18n-plugin"}
tern.fs = {
    exists = function() return true end,
    write = function() end,
    list = function() return {} end,
    read = function(path)
        if path == "/tmp/i18n-plugin/plugin.toml" then
            return 'schema = 1\nid = "tern-projects"\nversion = "0.2.26"\n'
        end
        return ""
    end,
}
tern.fetch = function(_, _, cb) cb({status = 503, body = ""}) end

local function load_updates()
__UPDATES__
end

active_locale = "zh-Hans"
local u1 = load_updates()
u1.start()
u1.check()
local s1_zh = u1.get()
check(s1_zh.status == "error", "updates check 503 sets error status")
check(string.find(s1_zh.message or "", "更新检查返回 HTTP 503。", 1, true) ~= nil, "updates 503 message in zh-Hans")
check(string.find(s1_zh.message or "", "可手动执行", 1, true) ~= nil, "updates manual hint in zh-Hans")
check(type(updates_kv["plugin-updates:v1"]) == "table" and type(updates_kv["plugin-updates:v1"].failure) == "table", "persisted failure is structured table")
check(updates_kv["plugin-updates:v1"].failure.key == "updates.manual_hint", "persisted failure uses updates.manual_hint key")

active_locale = "en"
local s1_en = u1.get()
check(string.find(s1_en.message or "", "Update check returned HTTP 503.", 1, true) ~= nil, "updates 503 re-renders in en without reload")
check(string.find(s1_en.message or "", "Run manually:", 1, true) ~= nil, "updates manual hint re-renders in en without reload")

local u2 = load_updates()
u2.start()
local s2_en = u2.get()
check(s2_en.status == "error", "reloaded updates restores error status")
check(string.find(s2_en.message or "", "Update check returned HTTP 503.", 1, true) ~= nil, "reloaded updates renders persisted 503 in en")
check(string.find(s2_en.message or "", "Run manually:", 1, true) ~= nil, "reloaded updates renders manual hint in en")

active_locale = "zh-Hans"
local s2_zh = u2.get()
check(string.find(s2_zh.message or "", "更新检查返回 HTTP 503。", 1, true) ~= nil, "reloaded updates switches back to zh-Hans")
check(string.find(s2_zh.message or "", "可手动执行", 1, true) ~= nil, "reloaded updates manual hint switches back to zh-Hans")

-- Legacy string failure remains readable
updates_kv["plugin-updates:v1"].failure = "Legacy error text"
local u3 = load_updates()
u3.start()
check(u3.get().status == "error" and u3.get().message == "Legacy error text", "legacy string failure remains compatible")

tern.kv = saved_kv_api
tern.fs = saved_fs
tern.fetch = saved_fetch
tern.plugin = saved_plugin

-- panel.view() refreshes s.update_snapshot on locale switch
local saved_get = modules.updates.get
modules.updates.get = function()
    return {status = "error", current_version = "0.2.26", automatic = true, auto_install = false, install_blocked = false, command = "cmd", message = fake_i18n.t("updates.check_http", {status = "503"})}
end
active_locale = "zh-Hans"
modules.panel.view(s, cx)
active_locale = "en"
modules.panel.view(s, cx)
check(s.update_snapshot.message == "Update check returned HTTP 503.", "panel.view refreshes update_snapshot in en")
active_locale = "zh-Hans"
modules.panel.view(s, cx)
check(s.update_snapshot.message == "更新检查返回 HTTP 503。", "panel.view refreshes update_snapshot in zh-Hans")
modules.updates.get = saved_get

print("i18n runtime: " .. tostring(assertions) .. " assertions passed (no model or network)")
'''
    names = ("i18n", "textfield", "fmt", "input", "ui", "picker", "project-editor", "chat-launch", "workspaces", "sidebar-view", "panel")
    module_chunks = []
    for name in names:
        path = root / ("blocks/panel.luau" if name == "panel" else f"lib/{name}.luau")
        source = path.read_text(encoding="utf-8")
        module_chunks.append(f'modules["{name}"] = (function()\n{source}\nend)()')
    window_source = (root / "window.luau").read_text(encoding="utf-8")
    sidebar_source = (root / "lib/sidebar.luau").read_text(encoding="utf-8")
    updates_source = (root / "lib/updates.luau").read_text(encoding="utf-8")
    fixture = fixture.replace("__CATALOGS__", catalog_lua)
    fixture = fixture.replace("__MODULES__", "\n".join(module_chunks))
    fixture = fixture.replace("__WINDOW__", f"(function()\n{window_source}\nend)()")
    fixture = fixture.replace("__SIDEBAR__", sidebar_source)
    fixture = fixture.replace("__UPDATES__", updates_source)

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
