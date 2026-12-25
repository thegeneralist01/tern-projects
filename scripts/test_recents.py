#!/usr/bin/env python3
"""Exercise the Projects Recents This folder/All scope without a model or network."""
import argparse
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
    fixture = r'''
local assertions = 0
local function check(value, message)
    assert(value, message)
    assertions += 1
end
local function node(kind, props, children)
    return {kind = kind, props = props or {}, children = children or {}}
end
local kv = {}
tern = {
    ui = {node = node, el = node, col = function(children) return node("col", nil, children) end, span = function(text) return node("span", {text = text}) end, link = function(text, href) return node("span", {text = text, href = href}) end},
    json = {array = function(value) return value end, null = false, decode = function(value) return value end, encode = function(value) return value end},
    fs = {exists = function() return true end, write = function() end},
    pane = {list = function() return {{pane = 1}} end},
    plugin = {data = "/tmp/recents-test/plugin"},
    runtime = {os = "linux"},
    getenv = function() return nil end,
    now = function() return 1 end,
    timer = function(_, _) return {cancel = function() end} end,
    kv = {get = function(key) return kv[key] end, set = function(key, value) kv[key] = value end},
}
local global_recent = {{uid = "all-1", title = "All one"}, {uid = "all-2", title = "All two"}}
local scoped_recent = {{uid = "repo-1", title = "Repo one"}}
local projects, snapshot_error, mutation_error = {}, nil, nil
local snapshot_settings = {}
local calls, pending = {}, {}
local modules = {picker = {}, resume = {}, updates = {get = function() return {} end, subscribe = function() return function() end end}}
modules.cli = {
    status = function() return nil end,
    run = function(_, _, cb) if cb then cb({}) end end,
    request = function(payload, cb) table.insert(calls, payload); table.insert(pending, {payload = payload, cb = cb}) end,
}
local function require(path)
    local name = string.match(path, "([^/]+)$")
    return assert(modules[name], "unknown fixture dependency: " .. path)
end
__MODULES__
local launched = {}
modules["chat-launch"].open = function(_, cwd, command, placement, resuming)
    table.insert(launched, {cwd = cwd, command = command, placement = placement, resuming = resuming})
end
local panel = modules.panel
local function answer(job)
    local p = job.payload
    if p.op == "snapshot" then
        if snapshot_error then job.cb(nil, snapshot_error); return end
        job.cb({projects = projects, settings = snapshot_settings, pinned = {}, recent = if p.recent_cwd then table.clone(scoped_recent) else table.clone(global_recent)}, nil)
    elseif p.op == "chat-update" then
        if mutation_error then job.cb(nil, mutation_error); return end
        for _, chat in global_recent do
            if chat.uid == p.uid and p.unread ~= nil then chat.unread = p.unread end
        end
        job.cb({ok = true}, nil)
    elseif p.op == "harnesses" then
        job.cb({harnesses = {
            {id = "omp", label = "OMP", installed = true},
            {id = "claude", label = "Claude Code", installed = true},
            {id = "codex", label = "Codex", installed = true},
        }}, nil)
    else
        job.cb({}, nil)
    end
end
local function settle()
    local job = table.remove(pending, 1)
    if job then answer(job) end
end
local function flush()
    local count = 0
    while #pending > 0 do
        count += 1
        assert(count < 200, "unexpected request loop")
        settle()
    end
end
local opened, runs = {}, {}
modules.cli.run = function(args, _, cb) table.insert(runs, args); if cb then cb({}) end end
local renders = 0
local cx = {pane = 1, render = function() renders += 1 end, frame = function() end, toast = function() end, open = function(_, url) table.insert(opened, url) end, copy = function() end}
local function action(s, act, value)
    panel.event(s, {ev = "action", act = act, value = value}, cx)
end
local function last_snapshot()
    for i = #calls, 1, -1 do if calls[i].op == "snapshot" then return calls[i] end end
end
local function uids(list)
    local out = {}
    for _, chat in list do table.insert(out, chat.uid) end
    return table.concat(out, ",")
end
local function shows(s, uid) return s.rows["recent:" .. uid] ~= nil end
local function note(s, key) return s.rows[key] and s.rows[key].ref.label end
local function start(saved)
    return panel.init(cx, {"projects", "/tmp/recents/repo"}, saved)
end
-- A new panel waits for its first snapshot instead of showing the previous scope.
local s = start(nil)
check(s.recent_filter == "folder", "Recents defaults to This folder")
check(#s.recent == 0 and note(s, "recent:wait") == "Loading chats…", "a new panel shows a loading state")
flush()
check(last_snapshot().recent_cwd == "/tmp/recents/repo", "This folder scopes the snapshot to the panel path")
check(uids(s.recent) == "repo-1", "This folder shows only its chats")
check(shows(s, "repo-1") and not shows(s, "all-1"), "This folder rows come from the folder list")
-- Switching scope drops the old rows at once and shows the loading state.
action(s, "recent", "all")
check(#s.recent == 0 and note(s, "recent:wait") == "Loading chats…", "switching scope shows a loading state")
check(not shows(s, "repo-1"), "the previous scope's chats are not shown while loading")
flush()
check(s.recent_filter == "all", "All is selected")
check(last_snapshot().recent_cwd == nil, "All sends the global snapshot without a folder")
check(uids(s.recent) == "all-1,all-2", "All keeps the unchanged newest-first list")
check(shows(s, "all-1") and not shows(s, "repo-1"), "All replaces the folder rows")
check(kv["recents-filter:v2"] == "all", "the choice is remembered outside the panel state")
-- A reopened panel has no saved state and still keeps All.
local reopened = start(nil)
check(reopened.recent_filter == "all", "reopening the panel keeps All")
flush()
check(last_snapshot().recent_cwd == nil, "the reopened panel requests the global list")
check(uids(reopened.recent) == "all-1,all-2", "the reopened panel lists every folder")
-- Saved panel state still wins over the remembered choice.
local saved_folder = start({recents = "folder"})
check(saved_folder.recent_filter == "folder", "saved panel state restores its own scope")
flush()
check(last_snapshot().recent_cwd == "/tmp/recents/repo", "the restored scope decides the request")
-- Values written under the old All default are not read back.
kv["recents-filter:v2"] = nil
kv["recents-filter:v1"] = "all"
local legacy = start({recent_filter = "all"})
check(legacy.recent_filter == "folder", "old automatic All values fall back to This folder")
flush()
-- An empty folder says so instead of showing chats from elsewhere.
local folder = start({recents = "folder"})
check(#folder.recent == 0 and note(folder, "recent:wait") == "Loading chats…", "a restored folder waits for its own list")
flush()
scoped_recent = {}
action(folder, "reload"); flush()
check(note(folder, "recent:none") == "No chats in this folder yet", "an empty folder shows its empty state")
-- A different panel path follows the scope, and the saved state carries it across reload.
scoped_recent = {{uid = "other-1", title = "Other one"}}
action(folder, "open=projects:/tmp/recents/other")
check(#folder.recent == 0 and note(folder, "recent:wait") == "Loading chats…", "a new panel path drops the old folder's rows")
flush()
check(last_snapshot().recent_cwd == "/tmp/recents/other", "changing the panel path scopes This folder to it")
check(uids(folder.recent) == "other-1", "changing the panel path refreshes the folder list")
local carried = panel.save(folder)
check(carried.ctx_cwd == "/tmp/recents/other", "the panel saves the path it was retargeted to")
local retargeted = start(carried)
check(retargeted.ctx_cwd == "/tmp/recents/other", "a reloaded panel restores the retargeted path")
flush()
check(last_snapshot().recent_cwd == "/tmp/recents/other", "the restored path scopes the snapshot")
check(uids(retargeted.recent) == "other-1", "the restored path lists its own chats")
-- A superseded scope's response never replaces the current scope's rows.
action(retargeted, "recent", "all")          -- request 1: all
local stale = table.remove(pending, 1)
scoped_recent = {{uid = "fresh-1", title = "Fresh one"}}
action(retargeted, "recent", "folder")       -- request 2: folder
local fresh = table.remove(pending, 1)
stale.cb({projects = {}, settings = {}, pinned = {}, recent = {{uid = "stale-1"}}}, nil)
check(#retargeted.recent == 0 and not shows(retargeted, "stale-1"), "a superseded scope's response is ignored")
fresh.cb({projects = {}, settings = {}, pinned = {}, recent = {{uid = "fresh-1"}}}, nil)
check(uids(retargeted.recent) == "fresh-1", "the current scope's response applies")
-- Switching away and back before either answer lands stays loading through later rebuilds.
action(retargeted, "recent", "all")
action(retargeted, "recent", "folder")
action(retargeted, "mode", "projects")
check(note(retargeted, "recent:wait") == "Loading chats…", "switching back before either answer lands stays loading after a rebuild")
flush()
check(uids(retargeted.recent) == "fresh-1", "the folder's own answer then replaces the loading state")
-- A failed snapshot shows an error and never the previous list.
snapshot_error = "backend unavailable"
action(retargeted, "reload")
flush()
check(retargeted.error == "backend unavailable", "the failure is reported")
check(#retargeted.recent == 0 and not shows(retargeted, "fresh-1"), "a failed reload drops the old rows")
check(note(retargeted, "recent:wait") == "Couldn't load chats", "the recents area reports the failure instead of chats")
snapshot_error = nil
action(retargeted, "reload"); flush()
check(uids(retargeted.recent) == "fresh-1", "a later successful snapshot recovers")
-- Changing scope keeps the page that holds the Recents header and its toggle.
projects = {}
for i = 1, 160 do projects[i] = {id = tostring(i), name = "P" .. i, icon = "folder", folders = {"/tmp/p" .. i}, count = 0} end
action(retargeted, "reload"); flush()
local index = table.find(retargeted.order, "h:recent")
check(index ~= nil, "the Recents header is in the list")
local recents_page = math.floor((index - 1) / 150)
check(recents_page > 0, "the fixture puts Recents on a later page")
retargeted.page = recents_page
action(retargeted, "recent", if retargeted.recent_filter == "folder" then "all" else "folder")
check(retargeted.page == recents_page, "changing scope keeps the Recents page visible")
flush()
check(retargeted.page == recents_page, "the Recents page stays visible after the snapshot lands")
-- The followed terminal's folder retargets the panel in place.
local function follow(s, path) panel.event(s, {ev = "action", id = "main", act = "follow-cwd", value = path}, cx) end
if retargeted.recent_filter ~= "folder" then action(retargeted, "recent", "folder"); flush() end
scoped_recent = {{uid = "cd-1", title = "After cd"}}
retargeted.page = recents_page
retargeted.menu = {ids = {"refresh"}, selected = "refresh"}
retargeted.editor = modules["project-editor"].new({name = "", folders = {}})
follow(retargeted, "/tmp/recents/cd")
check(retargeted.ctx_cwd == "/tmp/recents/cd", "the followed terminal's folder retargets the panel")
check(retargeted.menu ~= nil and retargeted.mode == "projects", "following a folder keeps the open menu and the mode")
check(retargeted.editor ~= nil, "following a folder leaves an open dialog alone")
retargeted.editor = nil
flush()
check(last_snapshot().recent_cwd == "/tmp/recents/cd", "This folder follows the terminal's folder")
check(uids(retargeted.recent) == "cd-1", "the followed folder's chats replace the old ones")
check(retargeted.page == recents_page, "following a folder keeps the Recents page")
local count = #calls
follow(retargeted, "/tmp/recents/cd")
follow(retargeted, "")
check(#calls == count and retargeted.ctx_cwd == "/tmp/recents/cd", "the same or an unknown folder changes nothing")
-- A selected chat from the old folder and its row menu leave with it; the page stays.
check(retargeted.rows["recent:cd-1"] ~= nil, "the fixture shows the followed folder's chat")
retargeted.sel = "recent:cd-1"
retargeted.menu = {target = "recent:cd-1", ids = {"resume"}, selected = "resume"}
scoped_recent = {{uid = "cd-2", title = "Next folder"}}
follow(retargeted, "/tmp/recents/cd2")
check(retargeted.menu == nil and retargeted.sel == nil, "the old folder's selected chat and its row menu are dropped")
flush()
check(retargeted.page == recents_page and uids(retargeted.recent) == "cd-2", "a selected chat from the old folder does not move the page")
action(retargeted, "recent", "all"); flush()
count = #calls
follow(retargeted, "/tmp/recents/elsewhere")
check(retargeted.ctx_cwd == "/tmp/recents/elsewhere" and #calls == count, "with All the folder only relabels the panel")
check(panel.save(retargeted).ctx_cwd == "/tmp/recents/elsewhere", "a followed folder survives reload")
-- Search's folder scopes follow too, from their first page.
action(retargeted, "open=search:"); flush()
action(retargeted, "scope", "workspace"); flush()
retargeted.offset = 40
follow(retargeted, "/tmp/recents/search"); flush()
check(retargeted.offset == 0 and runs[#runs][5] == "/tmp/recents/search", "Worktree search follows the terminal's folder")
-- Refresh asks the window for the followed folder again.
table.clear(opened)
action(retargeted, "refresh"); flush()
check(table.find(opened, "tern-projects://follow?") ~= nil, "Refresh asks the window for the followed folder")
-- A custom OMP wrapper selected as the default resumes OMP chats through the wrapper.
snapshot_settings = {default_harness = "custom:omp-astra", custom_commands = {{id = "omp-astra", name = "omp-astra", command = "omp-astra --profile work"}}}
global_recent = {{uid = "omp-1", title = "OMP chat", agent = "omp", cwd = "/tmp/recents/repo", resume = {kind = "tab", command = "omp --resume '/tmp/omp.jsonl'"}}}
scoped_recent = global_recent
local omp_panel = start(nil); flush()
omp_panel.sel = "recent:omp-1"
table.clear(launched)
action(omp_panel, "resume"); flush()
check(#launched == 1 and launched[1].command == "omp-astra --profile work --resume '/tmp/omp.jsonl'" and launched[1].resuming, "custom OMP default resumes through its wrapper")
snapshot_settings = {default_harness = "omp", custom_commands = {}}
action(omp_panel, "reload"); flush()
omp_panel.sel = "recent:omp-1"
action(omp_panel, "resume"); flush()
check(launched[#launched].command == "omp --resume '/tmp/omp.jsonl'", "built-in OMP default keeps the plain resume command")
-- Read state is a chat action, not a side effect of selection or refreshing.
table.insert(global_recent, {uid = "omp-2", title = "Second OMP chat", agent = "omp", cwd = "/tmp/recents/repo", resume = {kind = "tab", command = "omp --resume '/tmp/other.jsonl'"}})
action(omp_panel, "reload"); flush()
omp_panel.sel = "recent:omp-1"
action(omp_panel, "mark-unread", "recent:omp-2"); flush()
check(omp_panel.rows["recent:omp-2"].ref.unread == true, "Mark as unread acts on the context-menu chat, not the selection")
check(omp_panel.rows["recent:omp-1"].ref.unread ~= true, "marking a chat does not affect another chat")
action(omp_panel, "reload"); flush()
check(omp_panel.rows["recent:omp-2"].ref.unread == true, "refresh does not acknowledge an unread chat")
table.clear(launched)
action(omp_panel, "resume", "recent:omp-2"); flush()
check(omp_panel.rows["recent:omp-2"].ref.unread == false, "opening an unread chat acknowledges it")
check(#launched == 1 and launched[1].command == "omp --resume '/tmp/other.jsonl'" and launched[1].placement == "tab", "acknowledging keeps Resume intact")
action(omp_panel, "mark-unread", "recent:omp-2"); flush()
action(omp_panel, "mark-read", "recent:omp-2"); flush()
check(omp_panel.rows["recent:omp-2"].ref.unread == false, "Mark as read clears the flag")
mutation_error = "library is read-only"
action(omp_panel, "mark-unread", "recent:omp-2"); flush()
check(omp_panel.error == mutation_error and omp_panel.rows["recent:omp-2"].ref.unread == false, "failed unread writes report the error without showing an unpersisted flag")
mutation_error = nil
-- Open chats reuse the window's existing unseen-result ledger.
panel.event(omp_panel, {ev = "action", act = "live-agents", value = {agents = {{pane = 9, title = "Open chat", state = "idle", cwd = "/tmp/recents/repo"}}}}, cx)
action(omp_panel, "mode", "projects")
table.clear(opened)
action(omp_panel, "mark-unread", "live:9")
check(opened[1] == "tern-projects://unread?pane=9", "Mark as unread on an open chat routes to the window's unread ledger")
-- Two windows attached to this host publish different lists; the panel keeps to one.
local function publish(window, here, ...)
    local agents = {}
    for _, pane in {...} do table.insert(agents, {pane = pane, title = "Chat " .. pane, state = "idle", cwd = "/tmp/a b"}) end
    panel.event(omp_panel, {ev = "action", act = "live-agents", value = {agents = agents, window = window, here = here}}, cx)
    return #omp_panel.live
end
omp_panel.live_owner = nil
check(publish("remote", false, 1, 2, 3) == 3, "a remote window's list shows while no other window publishes")
check(publish("local", true, 4) == 1, "this machine's window takes the list over at once")
check(publish("remote", false, 1, 2, 3) == 1, "a remote window does not replace it")
check(publish("local", true, 4, 5) == 2, "the owning window's updates apply")
table.clear(opened)
action(omp_panel, "focus-live", "4")
check(opened[1] == "tern-projects://focus?pane=4&window=local&cwd=%2Ftmp%2Fa%20b&title=Chat%204", "a click names the listing window, folder and title")
omp_panel.live_owner.at -= 15
check(publish("remote", false, 1, 2, 3) == 3, "a remote window takes over once this machine's window is gone")
omp_panel.live[1].offset = -6
table.clear(opened)
action(omp_panel, "focus-live", "1")
check(string.find(opened[1], "&offset=-6", 1, true) ~= nil, "a click passes the row's offset from the panel")
-- The harness picker is searchable from the keyboard.
action(retargeted, "default-picker"); flush()
check(retargeted.picker and retargeted.picker.kind == "default-harness", "default-picker opens the harness picker")
check(retargeted.picker.query ~= nil, "the harness picker has a search field")
local view = modules.picker.view(retargeted.picker)
check(view.props.query ~= nil and view.props.placeholder == "Search harnesses", "the picker view renders the search field")
panel.key(retargeted, {name = "c", text = "c"}, cx)
panel.key(retargeted, {name = "l", text = "l"}, cx)
local picked = modules.picker.selected_item(retargeted.picker)
check(picked and picked.id == "claude", "typing fuzzy-filters harnesses and selects the best match")
panel.key(retargeted, {name = "escape"}, cx)
-- Shared sidebar state: only the active panel writes it; a new or synced panel adopts it.
local shared_panel = start(nil); flush()
local initial_shared = kv["sidebar-state:v1"]
panel.save(shared_panel)
check(kv["sidebar-state:v1"] == initial_shared, "an inactive panel does not write shared sidebar state")
panel.event(shared_panel, {ev = "action", id = "main", act = "sidebar-sync"}, cx)
action(shared_panel, "open=search:"); flush()
modules.textfield.set(shared_panel.query, "needle")
panel.save(shared_panel)
check(kv["sidebar-state:v1"] and kv["sidebar-state:v1"].mode == "search", "the active panel writes the shared mode")
check(kv["sidebar-state:v1"].query == "needle", "the shared state carries the search query")
local adopted = start(nil)
check(adopted.mode == "search" and adopted.query.text == "needle", "a new tab's panel adopts the shared mode and query")
flush()
local changed = table.clone(kv["sidebar-state:v1"])
changed.mode = "projects"; changed.query = ""; changed.view = "discovered"
kv["sidebar-state:v1"] = changed
panel.event(adopted, {ev = "action", id = "main", act = "sidebar-sync"}, cx); flush()
check(adopted.mode == "projects" and adopted.view == "discovered" and adopted.query.text == "", "a synced panel adopts the shared mode, view and query")
panel.event(adopted, {ev = "action", id = "main", act = "sidebar-inactive"}, cx)
local before = kv["sidebar-state:v1"]
action(adopted, "view", "mine"); panel.save(adopted)
check(kv["sidebar-state:v1"] == before, "an inactive panel stops writing shared sidebar state")
-- Closing a panel (unmount) stops late backend replies from rendering into it.
flush()
local closing_panel = start(nil)
local renders_before = renders
panel.unmount(closing_panel, cx)
check(closing_panel.alive == false, "unmount marks the panel dead")
settle()
check(renders == renders_before, "a late backend reply after unmount does not render")
print("Recents scope: " .. tostring(assertions) .. " assertions passed (no model or network)")
'''
    names = ("i18n", "textfield", "fmt", "input", "ui", "project-editor", "picker", "resume", "chat-launch", "workspaces", "sidebar-view", "panel")
    modules = []
    for name in names:
        path = root / ("blocks/panel.luau" if name == "panel" else f"lib/{name}.luau")
        source = path.read_text(encoding="utf-8")
        modules.append(f'modules["{name}"] = (function()\n{source}\nend)()')
    fixture = fixture.replace("__MODULES__", "\n".join(modules))
    with tempfile.TemporaryDirectory(prefix="recents-") as directory:
        file = Path(directory) / "recents.luau"
        file.write_text(fixture, encoding="utf-8")
        return subprocess.run([runtime, str(file)], check=False).returncode


if __name__ == "__main__":
    raise SystemExit(main())
