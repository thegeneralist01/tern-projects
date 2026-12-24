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
    sources = {name: (root / "lib" / f"{name}.luau").read_text(encoding="utf-8") for name in ("live-agents", "sidebar-view")}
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
local cx = {session = {
    panes = function() return visible end,
    event = function(_, _, payload) table.insert(events, payload) end,
}}
local fake = {
    ui = {},
    kv = {get = function(key) return kv[key] end, set = function(key, value) kv[key] = value end},
    json = {encode = function(value) return value end},
    timer = function() end,
    on = function(name, handler) hooks[name] = handler end,
    route = {link = function(handler) route = handler end},
}
local function load(name)
    local chunk = assert(loadstring(sources[name], name))
    setfenv(chunk, setmetatable({tern = fake, os = {time = function() return now end}, require = function(name)
        if name == "./open-chats" then return {list = function() return chats end} end
        if name == "./i18n" then return {t = function(_, text) return text end} end
        if name == "./fmt" then return {} end
        error("Unexpected dependency " .. name)
    end}, {__index = getfenv()}))
    return chunk()
end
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
chats[1].state = "failed"
mark(9)
check(chat(9).state == "failed" and chat(9).unread, "Unread marking preserves a failed result")
mark(10)
table.remove(chats, 2)
table.remove(visible, 3)
hooks.pane_closed({pane = 10}, cx)
check(chat(10) == nil, "Closed panes leave no unread row")
check(mark(10).handled == true and chat(10) == nil, "A stale menu cannot recreate a closed chat")
print("Open chats unread: " .. tostring(checks) .. " assertions passed (no model or network)")
'''
    with tempfile.TemporaryDirectory(prefix="live-agents-") as directory:
        path = Path(directory) / "regression.luau"
        path.write_text(script, encoding="utf-8")
        return subprocess.run([runtime, str(path)], check=False).returncode


if __name__ == "__main__":
    raise SystemExit(main())
