#!/usr/bin/env python3
"""Exercise the window sidebar: one panel per tab, no moves or resizes on tab switches."""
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
    i18n_source = (root / "lib/i18n.luau").read_text(encoding="utf-8")
    source = (root / "lib/sidebar.luau").read_text(encoding="utf-8")
    assert 'local i18n = require("./i18n")' in source, "lib/sidebar.luau must import ./i18n"
    source = source.replace('local i18n = require("./i18n")', f"local i18n = (function()\n{i18n_source}\nend)()", 1)
    fixture = r'''
local assertions = 0
local function check(value, message)
    assert(value, message)
    assertions += 1
end

local kv, timers, hooks, files = {}, {}, {}, {}
local function encode_state(v)
    return string.format("%s\t%s\t%s\t%s", tostring(v.open), tostring(v.width or ""), tostring(v.share or ""), tostring(v.total or ""))
end
local function decode_state(text)
    local o, w, sh, tot = string.match(text, "^(.-)\t(.-)\t(.-)\t(.*)$")
    local t = {open = o == "true"}
    if w and w ~= "" then t.width = tonumber(w) end
    if sh and sh ~= "" then t.share = tonumber(sh) end
    if tot and tot ~= "" then t.total = tonumber(tot) end
    return t
end
tern = {
    kv = {get = function(key) return kv[key] end, set = function(key, value) kv[key] = value end},
    json = {encode = encode_state, decode = decode_state},
    plugin = {data = "/test"},
    fs = {
        read = function(path) if files[path] == nil then error("missing") end return files[path] end,
        write = function(path, text) files[path] = text end,
    },
    timer = function(ms, fn)
        local handle = {ms = ms, fn = fn, cancelled = false}
        function handle:cancel() self.cancelled = true end
        table.insert(timers, handle)
        return handle
    end,
    on = function(name, fn) hooks[name] = fn end,
}

local PANEL = "tern-projects.panel"
local panes, tabs = {}, {{id = 1, session = 1}, {id = 2, session = 1}, {id = 3, session = 99}}
local next_pane, next_split = 100, 1
local focused = 1
local events, moves, ratios, created = {}, {}, {}, {}
local clamp_ratio, late_clamps = nil, {}
local current_host = {id = 0, name = "local", kind = "local", sessions = {1}}
local block_types = {{kind = PANEL}}
local sent_messages, toasts, remote_cols_store, remote_panes = {}, {}, {}, {}

local function find_pane(id) for _, p in panes do if p.pane == id then return p end end end
local function find_tab(id) for _, t in tabs do if t.id == id then return t end end end
local TOTAL = 200
local window_total = TOTAL
local function sync_cols(tab, total)
    total = total or window_total
    local function walk(node, width)
        if not node then return end
        if node.pane then
            local p = find_pane(node.pane)
            if p then
                p.cols = width
                if p.block == PANEL then
                    if remote_panes[node.pane] then remote_cols_store[node.pane] = width
                    else files["/test/sidebar-cols-" .. node.pane] = tostring(width) end
                end
            end
            return
        end
        if node.split == "right" then
            local left = math.floor(width * (node.ratio or 0.5) + 0.5)
            walk(node[1], left); walk(node[2], width - left)
        else
            walk(node[1], width); walk(node[2], width)
        end
    end
    walk(tab.root, total)
end
local function contains(node, pane)
    if not node then return false end
    if node.pane then return node.pane == pane end
    return contains(node[1], pane) or contains(node[2], pane)
end
local function insert_beside(node, target, pane, dir, ratio)
    if node.pane then
        if node.pane ~= target then return node, false end
        local split = {id = next_split, split = "right", ratio = ratio or 0.5}
        next_split += 1
        if dir == "left" then split[1] = {pane = pane}; split[2] = {pane = target}
        else split[1] = {pane = target}; split[2] = {pane = pane} end
        return split, true
    end
    local a, ok = insert_beside(node[1], target, pane, dir, ratio)
    if ok then node[1] = a; return node, true end
    local b, ok2 = insert_beside(node[2], target, pane, dir, ratio)
    if ok2 then node[2] = b; return node, true end
    return node, false
end
local function remove_pane(node, pane)
    if node.pane then
        if node.pane == pane then return nil, true end
        return node, false
    end
    local a, ok = remove_pane(node[1], pane)
    if ok then
        if a == nil then return node[2], true end
        node[1] = a; return node, true
    end
    local b, ok2 = remove_pane(node[2], pane)
    if ok2 then
        if b == nil then return node[1], true end
        node[2] = b; return node, true
    end
    return node, false
end
local function set_ratio_in(node, split, ratio)
    if not node or node.pane then return false end
    if node.id == split then node.ratio = ratio; return true end
    return set_ratio_in(node[1], split, ratio) or set_ratio_in(node[2], split, ratio)
end

local cx
cx = {
    hosts = {
        current = function() return current_host end,
        send = function(_, host, data, _opts)
            table.insert(sent_messages, {host = host, op = data and data.op, pane = data and data.pane})
            local answer = {cols = remote_cols_store[data and data.pane] or 0}
            return { next = function(_, cb) cb(answer, nil, cx) end }
        end,
    },
    toast = function(_, level, text, sub) table.insert(toasts, {level = level, text = text, sub = sub}) end,
    new_block = function(_, kind, args, _how, opts)
        local tp = find_pane(opts.target)
        if not tp then return nil end
        local tab = find_tab(tp.tab)
        local id = next_pane; next_pane += 1
        table.insert(panes, {pane = id, block = kind, kind = "plugin", tab = tp.tab, cwd = args[2] or "", title = "Projects"})
        if current_host.kind ~= "local" then remote_panes[id] = true end
        local root, ok = insert_beside(tab.root, opts.target, id, opts.dir or "left", opts.ratio or 0.5)
        assert(ok, "insert beside target")
        tab.root = root
        sync_cols(tab)
        table.insert(created, {pane = id, tab = tp.tab, args = args, ratio = opts.ratio})
        return id
    end,
    layout = {
        set_ratio = function(_, tab, split, ratio)
            local t = find_tab(tab)
            if not t or not set_ratio_in(t.root, split, ratio) then return false end
            table.insert(ratios, {tab = tab, split = split, ratio = ratio})
            sync_cols(t)
            if clamp_ratio and ratio < clamp_ratio then late_clamps[tab] = {split = split, ratio = clamp_ratio} end
            return true
        end,
        move = function(_, pane, target, dir)
            local p, tp = find_pane(pane), find_pane(target)
            if not p or not tp then return false end
            local from, to = find_tab(p.tab), find_tab(tp.tab)
            from.root = remove_pane(from.root, pane)
            local root, ok = insert_beside(to.root, target, pane, dir, 0.5)
            if not ok then return false end
            to.root = root; p.tab = tp.tab
            sync_cols(from); sync_cols(to)
            table.insert(moves, {pane = pane, target = target, dir = dir, tab = tp.tab})
            return true
        end,
        close = function(_, pane)
            local p = find_pane(pane)
            if not p then return end
            local tab = p.tab
            local t = find_tab(tab)
            if t then t.root = remove_pane(t.root, pane) end
            for i, x in panes do if x.pane == pane then table.remove(panes, i); break end end
            if focused == pane then
                local nextp = nil
                for _, x in panes do if x.tab == tab then nextp = x.pane; break end end
                focused = nextp or (panes[1] and panes[1].pane)
            end
            if t then sync_cols(t) end
        end,
        split = function(_, target, dir, launch)
            local tp = find_pane(target)
            if not tp then return nil end
            local id = next_pane; next_pane += 1
            table.insert(panes, {pane = id, block = launch.block, kind = "plugin", tab = tp.tab, cwd = launch.args[2] or "", title = "Projects"})
            local t = find_tab(tp.tab)
            t.root = insert_beside(t.root, target, id, dir, 0.5)
            sync_cols(t)
            table.insert(created, {pane = id, tab = tp.tab, args = launch.args})
            return id
        end,
        focus = function(_, pane) focused = pane end,
    },
    session = {
        panes = function() return panes end,
        tabs = function() return tabs end,
        focused = function() return focused end,
        tab_of = function(_, pane) local p = find_pane(pane); return p and p.tab end,
        layout = function(_, tab)
            local t = find_tab(tab)
            if not t then return nil end
            return {tab = tab, root = t.root, floats = {}, zoomed = false, focus = focused or 0}
        end,
        event = function(_, pane, ev) table.insert(events, {pane = pane, act = ev.act, value = ev.value}) end,
        block_types = function() return block_types end,
    },
}

local function run_timer(ms)
    for i = 1, #timers do
        local t = timers[i]
        if not t.cancelled and t.ms == ms then
            table.remove(timers, i)
            t.fn(cx)
            return true
        end
    end
    return false
end
local function run_soon()
    local count = 0
    while run_timer(0) do count += 1; assert(count < 20, "timer loop") end
end
local function run_settle()
    local rounds = 0
    while run_timer(150) do
        rounds += 1
        assert(rounds < 100, "settle timer loop")
    end
end
local function take()
    local out = events
    events = {}
    return out
end
local function has(list, pane, act)
    for _, ev in list do if ev.pane == pane and ev.act == act then return true end end
    return false
end
local function near(a, b) return type(a) == "number" and math.abs(a - b) < 0.002 end
local function saved_state() return decode_state(files["/test/sidebar-window.json"] or "true\t\t\t") end

panes = {
    {pane = 1, block = "terminal", kind = "terminal", tab = 1, cwd = "/one"},
    {pane = 2, block = "terminal", kind = "terminal", tab = 2, cwd = "/two"},
    {pane = 3, block = "terminal", kind = "terminal", tab = 3, cwd = "/remote"},
}
tabs[1].root = {pane = 1}
tabs[2].root = {pane = 2}
tabs[3].root = {pane = 3}
for _, t in tabs do sync_cols(t) end

local sidebar = (function()
__SOURCE__
end)()
sidebar.start()
check(run_timer(1200), "the startup tick runs")
run_settle()
-- Every tab gets its own panel at the left edge; the shown tab's panel is active, hidden tabs' passive.
check(#created == 2, "one panel per local tab; remote host tabs are skipped")
check(tabs[3].root.pane == 3 and #tabs[3].root == 0, "the remote tab is left untouched")
check(created[1].tab == 1 and created[2].tab == 2, "each panel lands in its own tab")
check(created[1].args[3] == "" and created[2].args[3] == "passive", "only the shown tab's panel starts active")
local p1, p2 = created[1].pane, created[2].pane
check(tabs[1].root.split == "right" and tabs[1].root[1].pane == p1, "tab 1's panel is the leftmost pane")
check(tabs[2].root.split == "right" and tabs[2].root[1].pane == p2, "tab 2's panel is the leftmost pane")
check(near(tabs[1].root.ratio, 64 / TOTAL), "a new panel settles at the saved 64-column width")
local initial = take()
check(has(initial, p1, "sidebar-sync"), "the shown tab's panel is synced and activated")
check(#moves == 0, "no pane moves")

-- Panels report their live columns; the window writes the share once, not by stepping cells.
focused = 1
ratios = {}
hooks.focus({pane = 1, tab = 1}, cx); run_soon(); run_settle()
check(#ratios == 0 and #moves == 0, "panels settled at the saved width need no ratio write")
-- Window widens: panels report 80 columns at the same share; the window restores the saved 64 in one ratio write per tab.
window_total = 250
for _, t in ipairs(tabs) do sync_cols(t) end
hooks.focus({pane = 1, tab = 1}, cx); run_soon(); run_settle()
check(#ratios == 2, "one ratio write per tab panel")
for _, r in ratios do check(near(r.ratio, 64 / 250), "the ratio targets the saved 64 columns") end
check(#moves == 0, "resizing never moves a pane")
window_total = TOTAL
for _, t in ipairs(tabs) do sync_cols(t) end
ratios = {}
hooks.focus({pane = 1, tab = 1}, cx); run_soon(); run_settle()
check(#ratios == 2, "restoring the saved width writes each panel once")
ratios = {}
hooks.focus({pane = 1, tab = 1}, cx); run_soon(); run_settle()
check(#ratios == 0, "a settled width is left alone")

-- Switching tabs neither moves nor resizes a pane; only the active panel changes.
take()
focused = 2
hooks.focus({pane = 2, tab = 2}, cx); run_soon()
local switched = take()
check(#moves == 0 and #ratios == 0 and #created == 2, "switching tabs leaves every layout untouched")
check(has(switched, p1, "sidebar-inactive"), "the previous tab's panel is deactivated")
check(has(switched, p2, "sidebar-sync"), "the new tab's panel is synced and activated")
take()
focused = 1
hooks.focus({pane = 1, tab = 1}, cx); run_soon()
switched = take()
check(#moves == 0 and #ratios == 0, "switching back leaves every layout untouched")
check(has(switched, p2, "sidebar-inactive") and has(switched, p1, "sidebar-sync"), "the active panel follows the shown tab")

-- Hiding removes the panels in every tab; showing recreates them in every tab.
sidebar.hide(cx)
check(#panes == 3, "hiding closes every tab's panel")
check(saved_state().open == false, "hiding is remembered")
sidebar.show(cx, "search", "/one")
local shown = created[#created - 1]
check(shown and shown.args[1] == "search", "showing creates the panel in the requested mode")
check(#panes == 5, "showing recreates a panel in every tab")
local new_p1 = created[#created - 1].pane
local new_p2 = created[#created].pane
check(created[#created].args[3] == "passive", "a panel in a hidden tab starts passive")
local show_events = take()
check(has(show_events, new_p1, "sidebar-sync") and has(show_events, new_p1, "open=search:/one"), "the shown panel is synced and switched to the mode")

-- Another window attached to this host can give a tab its own panel at the same moment.
local function rival(id, tab)
    table.insert(panes, {pane = id, block = PANEL, kind = "plugin", tab = tab, cwd = "", title = "Projects"})
    tabs[tab].root = insert_beside(tabs[tab].root, tab, id, "left", 0.3)
end
rival(9000, 1)
run_timer(1200)
check(find_pane(9000) == nil and find_pane(new_p1) ~= nil, "a duplicate panel with a higher id is closed")
rival(50, 1)
rival(51, 2)
take()
run_timer(1200)
check(find_pane(50) ~= nil and find_pane(new_p1) == nil, "the lowest id stays, even when another window made it")
check(find_pane(51) ~= nil and find_pane(new_p2) == nil and #panes == 5, "a hidden tab is left with one panel too")
check(has(take(), 50, "sidebar-sync"), "the panel that stays in the shown tab is synced")
check(saved_state().open == true, "closing duplicates does not hide the sidebar")
new_p1, new_p2 = 50, 51
-- The tick after closing duplicates keeps the sidebar open: the closed panes must not read as a user close.
run_timer(1200)
check(saved_state().open == true and find_pane(50) ~= nil and find_pane(51) ~= nil and #panes == 5, "the tick after closing duplicates keeps the sidebar open")

-- Closing a panel while its tab stays open hides the sidebar everywhere.
cx.layout:close(new_p2)
hooks.pane_closed({pane = new_p2}, cx); run_soon()
check(saved_state().open == false, "closing a panel hides the sidebar")
check(#panes == 3, "the other tabs' panels close too")

-- A width changed in one tab propagates to the other tabs' panels.
sidebar.show(cx, "projects", "/one")
local a, b = created[#created - 1].pane, created[#created].pane
focused = 1
hooks.focus({pane = 1, tab = 1}, cx); run_soon(); run_settle()
focused = 2
hooks.focus({pane = 2, tab = 2}, cx); run_soon(); run_settle()
ratios = {}
local split2 = tabs[2].root.id
-- Tern only sends split_resized on release. Pause beyond the safety tick
-- while still holding the divider, including a width above 72 columns.
local before_drag = files["/test/sidebar-window.json"]
for _, share in {0.25, 0.42, 0.30} do
    tabs[2].root.ratio = share
    sync_cols(tabs[2])
    check(run_timer(1200), "a safety tick runs mid-drag")
    run_settle()
    hooks.focus({pane = 2, tab = 2}, cx); run_soon(); run_settle()
    check(run_timer(1200), "the divider can stay held for another tick")
    check(#ratios == 0 and tabs[2].root.ratio == share, "no tab is resized while the divider is held")
    check(files["/test/sidebar-window.json"] == before_drag, "intermediate sizes do not change the saved width or total")
end
tabs[2].root.ratio = 0.35
sync_cols(tabs[2])
hooks.split_resized({tab = 2, split = split2, ratio = 0.35}, cx); run_soon(); run_settle()
check(saved_state().width == 70, "a dragged width is remembered in columns")
check(#ratios == 1 and ratios[1].tab == 1 and near(ratios[1].ratio, 0.35), "the new share applies to the other tab's panel")
check(#moves == 0, "no move was ever needed")

-- A background tab's panel keeps its old reported width until shown. Visiting it
-- after a drag must use the known window total instead of correcting the stale width.
files["/test/sidebar-cols-" .. a] = "64"
ratios = {}
focused = 1
hooks.focus({pane = 1, tab = 1}, cx); run_soon(); run_settle()
check(#ratios == 0, "visiting a tab with a stale panel width does not resize it")
check(#moves == 0, "no move on the stale-width tab switch")

-- A drag back to the starting point has no release event. The background
-- panel's propagated share is now its baseline, not another pending drag.
tabs[1].root.ratio = 0.24
sync_cols(tabs[1])
run_timer(1200); run_settle()
tabs[1].root.ratio = 0.35
sync_cols(tabs[1])
run_timer(1200); run_settle()
check(#ratios == 0 and saved_state().width == 70, "a cancelled drag leaves the committed width intact")
window_total = 250
sync_cols(tabs[1])
run_timer(1200); run_settle()
check(near(tabs[1].root.ratio, 70 / window_total) and near(tabs[2].root.ratio, 70 / window_total),
    "ordinary window resizing resumes after a cancelled drag")
window_total = TOTAL
sync_cols(tabs[1])
run_timer(1200); run_settle()
-- A one-column release is smaller than the automatic correction tolerance.
tabs[1].root.ratio = 69 / TOTAL
hooks.split_resized({tab = 1, split = tabs[1].root.id, ratio = 69 / TOTAL}, cx); run_soon()
sync_cols(tabs[1])
run_timer(1200); run_settle()
check(saved_state().width == 69 and near(tabs[2].root.ratio, 69 / TOTAL), "a small release survives a late column report")
sidebar.hide(cx)
focused = 1
sidebar.show(cx, "projects", "/one")
run_timer(1200); run_settle()
check(near(tabs[1].root.ratio, 69 / TOTAL) and near(tabs[2].root.ratio, 69 / TOTAL),
    "both panels reopen at the released width")

-- At 630 columns a 14% minimum would force 88 columns even for a
-- 71-column preference. Test both sides of the old 72-column ceiling.
window_total = 630
sync_cols(tabs[1])
run_timer(1200); run_settle()
check(near(tabs[1].root.ratio, 69 / window_total), "a wide window preserves the saved column count")
for _, width in {71, 102, 55, 69} do
    -- Pane padding and gaps make the measured width differ from the
    -- previous total times the new ratio, especially after a large drag.
    local share = (if width == 102 then 100 else width) / window_total
    ratios = {}
    tabs[1].root.ratio = share
    sync_cols(tabs[1])
    files["/test/sidebar-cols-" .. tabs[1].root[1].pane] = tostring(width)
    run_timer(1200); run_settle()
    run_timer(1200); run_settle()
    check(#ratios == 0 and tabs[1].root.ratio == share, "a stationary hold never restores the old width on a wide display")
    hooks.split_resized({tab = 1, split = tabs[1].root.id, ratio = share}, cx); run_soon(); run_settle()
    run_timer(1200); run_settle()
    check(saved_state().width == width and near(saved_state().share, share), "the released width and share are saved")
    check(near(tabs[1].root.ratio, share) and near(tabs[2].root.ratio, share), "neither tab snaps back after release")
end
window_total = TOTAL
sync_cols(tabs[1])
run_timer(1200); run_settle()

-- A terminal divider beside the panel is unrelated. An outer divider
-- containing the panel changes its share even if the inner ratio stays put.
local extra = cx.layout:split(1, "right", {block = "terminal", args = {}})
local root = tabs[1].root
ratios = {}
root[2].ratio = 0.6
hooks.split_resized({tab = 1, split = root[2].id, ratio = 0.6}, cx); run_soon(); run_settle()
check(#ratios == 0 and saved_state().width == 69, "a sibling divider leaves Projects alone")
local outer = root[2]
root[2] = outer[1]
outer[1] = root
tabs[1].root = outer
outer.ratio = 0.8
sync_cols(tabs[1])
run_timer(1200); run_settle()
check(#ratios == 0, "dragging an outer divider also leaves Projects alone until release")
hooks.split_resized({tab = 1, split = outer.id, ratio = 0.8}, cx); run_soon(); run_settle()
check(saved_state().width == 55 and near(tabs[2].root.ratio, 0.8 * 69 / TOTAL),
    "an outer divider release saves the panel's full share, not the parent ratio")
cx.layout:close(extra)
sidebar.hide(cx)
focused = 1
sidebar.show(cx, "projects", "/one")
run_timer(1200); run_settle()

-- Remote host: the panel lives on the remote host, and its width comes from that host's host half.
current_host = {id = 1, name = "devbox", kind = "remote", sessions = {99}}
block_types = {{kind = PANEL}}
created, events, ratios, moves, sent_messages, toasts = {}, {}, {}, {}, {}, {}
focused = 3
sidebar.show(cx, "projects", "/remote")
check(#created == 1 and created[1].tab == 3, "showing on a remote host creates a panel in its tab")
local rp = created[1].pane
check(tabs[1].root.split ~= nil and tabs[2].root.split ~= nil, "remote host panels do not touch local tabs")
hooks.focus({pane = rp, tab = 3}, cx); run_soon(); run_settle()
check(#sent_messages >= 1 and sent_messages[1].host == 1, "remote panel width is requested from the host half")
check(not files["/test/sidebar-cols-" .. rp], "remote panel width is not read from a local file")
check(tabs[3].root.split == "right" and tabs[3].root[1].pane == rp, "remote tab's panel is leftmost")

-- A remote host without the plugin host half gets an actionable message.
block_types = {}
created, toasts = {}, {}
check(sidebar.show(cx, "projects", "/remote") == nil, "missing remote host half refuses to show")
check(#created == 0, "no panel is created without the remote host half")
check(#toasts == 1 and string.find(toasts[1].text, "isn't available on devbox", 1, true) ~= nil, "remote host toast explains how to install")
-- Back on the local host with a settled panel in every tab.
local function reset_local()
	sidebar.hide(cx)
	current_host = {id = 0, name = "local", kind = "local", sessions = {1}}
	block_types = {{kind = PANEL}}
	focused = 1
	sidebar.show(cx, "projects", "/one")
	hooks.focus({pane = 1, tab = 1}, cx); run_soon(); run_settle()
	local by = {}
	for _, p in panes do if p.block == PANEL then by[p.tab] = p.pane end end
	check(by[1] and by[2] and saved_state().open == true, "a settled panel in each local tab")
	return by[1], by[2]
end

-- The tab map is built from pane metadata and the current host's tabs. A panel
-- that is still listed but missing from that map for one tick has not been
-- closed: the reconcile must neither hide the sidebar nor split in a second
-- panel. Here the host's session list reads differently while panes are
-- collected and while a tab is looked up, as when it changes mid-reconcile on
-- a window with a remote host attached.
local a1, b1 = reset_local()
local in_collect = false
local real_panes, real_tabs, real_current = cx.session.panes, cx.session.tabs, cx.hosts.current
cx.session.panes = function() in_collect = true; return real_panes() end
cx.session.tabs = function() in_collect = false; return real_tabs() end
local remote_reads = 0
cx.hosts.current = function()
	if in_collect then
		remote_reads += 1
		return {id = 1, name = "devbox", kind = "remote", sessions = {99}}
	end
	return {id = 0, name = "local", kind = "local", sessions = {1}}
end
check(run_timer(1200), "the safety tick runs")
cx.hosts.current, cx.session.panes, cx.session.tabs = real_current, real_panes, real_tabs
check(remote_reads > 0, "the tick saw the host filter change while collecting")
check(saved_state().open == true, "a listed panel missing from the tab map does not hide the sidebar")
check(find_pane(a1) and find_pane(b1), "both panels stay")
check(#created == 2, "no second panel is split in while the map is incomplete")

-- A listed panel whose tab is not reported for a tick (PaneInfo.tab is
-- optional) is in the same position.
local a2, b2 = reset_local()
find_pane(a2).tab = nil
check(run_timer(1200), "the safety tick runs")
check(saved_state().open == true and find_pane(a2) ~= nil, "a panel with an unreported tab is left open")
check(#created == 4, "no second panel is split in for it")
find_pane(a2).tab = 1

-- A panel the user really closed still hides the sidebar everywhere.
local a3, b3 = reset_local()
cx.layout:close(b3)
hooks.pane_closed({pane = b3}, cx); run_soon()
check(saved_state().open == false and find_pane(a3) == nil, "closing a panel still hides the sidebar and the other tabs' panels")

-- A panel replaced by another client (a duplicate cleanup, or a new panel made by
-- another window) is not a user close: the tab still lists a panel.
local a4, b4 = reset_local()
local moves_before = #moves
table.insert(panes, {pane = 60, block = PANEL, kind = "plugin", tab = 2, cwd = "", title = "Projects"})
tabs[2].root = insert_beside(tabs[2].root, b4, 60, "left", 0.3)
cx.layout:close(b4)
check(run_timer(1200), "the safety tick runs")
check(saved_state().open == true and find_pane(a4) ~= nil and find_pane(60) ~= nil, "a panel replaced by another client does not hide the sidebar")
check(#moves == moves_before, "the replacement panel is reused without a move")

-- A parked panel (no tab, parked, out of the layout) is a close: hide the sidebar
-- instead of moving it back into its tab.
local a5, b5 = reset_local()
moves_before = #moves
tabs[2].root = remove_pane(tabs[2].root, b5)
local parked = find_pane(b5)
parked.parked = true
parked.tab = nil
check(run_timer(1200), "the safety tick runs")
check(saved_state().open == false and find_pane(a5) == nil, "a parked panel hides the sidebar")
check(#moves == moves_before, "a parked panel is not moved back into its tab")
-- The layout initially accepts a programmatic resize, then another window
-- clamps it before the follow-up. Neither the shown nor hidden tab should
-- retry the same correction or overwrite the user's requested width.
local function apply_late_clamps()
    for tab, change in late_clamps do
        local t = find_tab(tab)
        assert(set_ratio_in(t.root, change.split, change.ratio))
        sync_cols(t)
    end
    late_clamps = {}
    run_settle()
end
local a_clamp, b_clamp = reset_local()
local saved_clamp_width = saved_state().width
window_total = 250
clamp_ratio = 0.35
ratios = {}
for _, t in ipairs(tabs) do sync_cols(t) end
run_timer(1200)
check(run_timer(150) and near(tabs[1].root.ratio, saved_clamp_width / window_total),
    "the first correction reaches the requested position before the clamp arrives")
apply_late_clamps()
local clamp_attempts = #ratios
for _, tab in {2, 1, 2} do
    focused = tab
    hooks.focus({pane = tab, tab = tab}, cx); run_soon(); run_settle()
    run_timer(1200); run_settle()
end
check(clamp_attempts == 2 and #ratios == clamp_attempts, "the clamped shown and hidden panels are corrected only once")
check(saved_state().width == saved_clamp_width and near(tabs[2].root.ratio, clamp_ratio),
    "a clamp keeps the preferred column width without making the divider jump")

window_total = 300
for _, t in ipairs(tabs) do sync_cols(t) end
run_timer(1200)
check(run_timer(150) and near(tabs[2].root.ratio, saved_clamp_width / window_total),
    "a new window width is not blocked by the old clamped target")
apply_late_clamps()

local released = 0.41
tabs[2].root.ratio = released
sync_cols(tabs[2])
hooks.split_resized({tab = 2, split = tabs[2].root.id, ratio = released}, cx)
run_soon(); run_settle()
check(near(tabs[1].root.ratio, released) and saved_state().width == math.floor(released * window_total + 0.5),
    "a deliberate release after a clamp updates the preference across tabs")
check(find_pane(a_clamp) and find_pane(b_clamp), "clamp recovery keeps both panels mounted")
print("Sidebar: " .. tostring(assertions) .. " assertions passed (no terminal or window)")
'''.replace("__SOURCE__", source)
    with tempfile.TemporaryDirectory(prefix="sidebar-") as directory:
        file = Path(directory) / "sidebar.luau"
        file.write_text(fixture)
        return subprocess.run([runtime, str(file)], check=False).returncode


if __name__ == "__main__":
    raise SystemExit(main())
