#!/usr/bin/env python3
"""Exercise Open chats' unread action and existing acknowledgement boundaries."""
import argparse
import json
from pathlib import Path
import shutil
import subprocess
import tempfile


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--runtime", default="luau")
    args = parser.parse_args()
    runtime = shutil.which(args.runtime)
    if runtime is None:
        parser.error(f"Luau runtime not found: {args.runtime}")
    root = Path(__file__).resolve().parent.parent
    sources = {name: (root / "lib" / f"{name}.luau").read_text(encoding="utf-8") for name in ("live-agents", "sidebar-view", "fmt")}
    script = "local sources = {\n" + "".join(f"[{json.dumps(name)}] = {json.dumps(source, ensure_ascii=False)},\n" for name, source in sources.items()) + "}\n" + r'''
local checks = 0
local function check(value, message) assert(value, message); checks += 1 end
local hooks, kv, events = {}, {}, {}
local route
local now = 100
local chats = {
    {pane = 9, tab = 1, state = "idle", cwd = "/work", title = "Finished chat"},
    {pane = 10, tab = 2, state = "working", cwd = "/work", title = "Running chat"},
}
local visible = {{pane = 42, block = "tern-projects.panel", tab = 1}, {pane = 9, tab = 1}, {pane = 10, tab = 2}, {pane = 11, tab = 1}}
local own = {42, 9, 10, 11}
local focused
local cx = {
    session = {
        panes = function() return visible end,
        event = function(_, _, payload) table.insert(events, payload) end,
    },
    hosts = {list = function() return {{kind = "local", panes = own}, {kind = "remote", panes = {77}}} end},
    toast = function() end,
}
local fmt
-- Equal values encode to the same object, as equal JSON strings compare equal.
local encoded = {}
local function key_of(value)
    if type(value) ~= "table" then return tostring(value) end
    local parts = {}
    for name, item in value do table.insert(parts, tostring(name) .. "=" .. key_of(item)) end
    table.sort(parts)
    return "{" .. table.concat(parts, ",") .. "}"
end
local fake = {
    ui = {},
    kv = {get = function(key) return kv[key] end, set = function(key, value) kv[key] = value end},
    json = {encode = function(value)
        local key = key_of(value)
        encoded[key] = encoded[key] or value
        return encoded[key]
    end},
    timer = function() end,
    on = function(name, handler) hooks[name] = handler end,
    route = {link = function(handler) route = handler end},
}
local function load(name)
    local chunk = assert(loadstring(sources[name], name))
    setfenv(chunk, setmetatable({tern = fake, os = {time = function() return now end}, require = function(name)
        if name == "./open-chats" then return {list = function() return chats end, focus = function(_, pane) focused = pane; return true end} end
        if name == "./i18n" then return {t = function(_, text) return text end} end
        if name == "./fmt" then return fmt end
        error("Unexpected dependency " .. name)
    end}, {__index = getfenv()}))
    return chunk()
end
fmt = load("fmt")
load("live-agents").start()
local view = load("sidebar-view")
local function list()
    route({pane = 42, url = "tern-projects://live?"}, cx)
    return events[#events].value.agents
end
local function chat(pane)
    for _, row in list() do if row.pane == pane then return row end end
    return nil
end
local function mark(pane, origin)
    return route({pane = origin or 42, url = "tern-projects://unread?pane=" .. tostring(pane)}, cx)
end
check(chat(9).state == "idle" and not chat(9).unread, "An idle chat starts acknowledged")
check(mark(9, 11) == nil and not chat(9).unread, "Non-panel origins cannot mark chats unread")
mark(11)
check(chat(11) == nil, "Non-chat panes cannot acquire an unread mark")
mark(9)
check(chat(9).state == "unread" and chat(9).unread, "Mark as unread exposes an unseen chat")
check(view.live_state(chat(9)).text == "Unread", "The existing status indicator shows Unread")
check(#view.live_rows({chat(9)}) == 1, "Unread chats stay visible in the attention list")
hooks.focus({tab = 2}, cx)
check(chat(9).unread, "Focusing a different tab does not acknowledge the chat")
hooks.focus({tab = 1}, cx)
check(chat(9).state == "idle" and not chat(9).unread, "Focusing its tab acknowledges the mark")
local since = chat(10).since
now = 110
mark(10)
check(chat(10).state == "working" and chat(10).unread, "Unread marking preserves running status")
check(chat(10).since == since, "Unread marking does not restart the work clock")
hooks.agent_state({pane = 10, old = "idle", new = "working"}, cx)
check(not chat(10).unread, "An agent restart clears the old unread result")
-- Another window's rows: its pane ids mean nothing here, so the chat is found by folder and title.
list()
local published = events[#events].value
check(type(published.window) == "string" and published.here == true, "A list names its window and that the panel is on this machine")
table.insert(visible, {pane = 77, block = "tern-projects.panel", tab = 3})
route({pane = 77, url = "tern-projects://live?"}, cx)
check(events[#events].value.here == false, "A panel on an attached host is not on this machine")
check(events[#events].value.agents[1].offset == nil, "A chat on another machine than the panel has no offset")
local function focus(panel, window, pane, title, offset)
    focused = nil
    route({pane = panel, url = "tern-projects://focus?pane=" .. pane .. "&window=" .. window .. "&cwd=" .. fmt.pct("/work") .. "&title=" .. fmt.pct(title) .. (if offset then "&offset=" .. offset else "")}, cx)
    return focused
end
check(focus(42, published.window, 10, "Renamed since") == 10, "This window's own row focuses its pane id")
check(focus(42, "elsewhere", 9, "Renamed since", 10 - 42) == 10, "Another window's row on the panel's machine focuses by offset, whatever its title is now")
check(focus(77, "elsewhere", 9, "Running chat") == 10, "Another window's row on another machine focuses the titled chat, not the pane its id collides with")
check(focus(77, "elsewhere", 9, "Renamed since") == nil, "Several chats in the folder and no matching title focus nothing")
check(focus(42, "elsewhere", 9, "Running chat") == nil, "A chat in the same folder on the panel's machine is not mistaken for one elsewhere")
local other = table.remove(chats, 1)
check(focus(77, "elsewhere", 9, "Renamed since") == nil, "A single chat in the folder with another title is not focused by folder alone")
table.insert(chats, 1, other)
-- Another window's unread link resolves the pane by offset, not by the foreign id.
events = {}
route({pane = 42, url = "tern-projects://unread?pane=9&window=elsewhere&offset=" .. tostring(10 - 42)}, cx)
check(#events >= 1 and events[#events].value.agents[1].pane == 10 and events[#events].value.agents[1].unread == true, "Another window's unread link marks the offset pane")
table.remove(visible)
-- Idle chats keep a stable since in the published list, so an unchanged list is not resent every second.
events = {}
now += 1
hooks.tab_created({}, cx)
check(#events == 0, "An idle chat does not make the list change every second")
-- An unchanged list is repeated, but only as a heartbeat that tells the panel this window is still there.
now += 3
hooks.tab_created({}, cx)
check(#events == 0, "An unchanged list is not sent again right away")
now += 1
hooks.tab_created({}, cx)
check(#events == 1, "An unchanged list is sent again as a heartbeat")
local finished = table.remove(chats, 1)
table.insert(chats, 1, finished)
chats[1].state = "failed"
mark(9)
check(chat(9).state == "failed" and chat(9).unread, "Unread marking preserves a failed result")
mark(10)
table.remove(chats, 2)
table.remove(visible, 3)
hooks.pane_closed({pane = 10}, cx)
check(chat(10) == nil, "Closed panes leave no unread row")
check(mark(10).handled == true and chat(10) == nil, "A stale menu cannot recreate a closed chat")
-- A window-half reload keeps its published id, so its panel takes the list back without waiting for the lease.
table.insert(visible, {pane = 77, block = "tern-projects.panel", tab = 3})
cx.window_key = function() return "" end
local before_reload = published.window
load("live-agents").start()
route({pane = 77, url = "tern-projects://live?"}, cx)
check(events[#events].value.window == before_reload, "A window reload keeps its published id")
print("Open chats unread: " .. tostring(checks) .. " assertions passed (no model or network)")
'''
    with tempfile.TemporaryDirectory(prefix="live-agents-") as directory:
        path = Path(directory) / "regression.luau"
        path.write_text(script, encoding="utf-8")
        return subprocess.run([runtime, str(path)], check=False).returncode


if __name__ == "__main__":
    raise SystemExit(main())
