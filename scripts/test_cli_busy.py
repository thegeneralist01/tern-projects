#!/usr/bin/env python3
"""A request refused by the shared index lock waits its turn instead of failing."""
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
    rust = (root / "indexer/src/main.rs").read_text(encoding="utf-8")
    assert '.context("index operation busy; ' in rust, "the backend's wording is what the panel matches"
    source = (root / "lib/cli.luau").read_text(encoding="utf-8")
    script = "local source = " + json.dumps(source, ensure_ascii=False) + r'''
local checks = 0
local function check(value, message) assert(value, message); checks += 1 end
local BUSY = {status = 1, stdout = '{"busy":true}', stderr = "error: index operation busy; wait for indexing or deletion to finish: Resource temporarily unavailable (os error 35)"}
local replies, runs, waits, released = {}, {}, {}, 0
local fake = {
    plugin = {data = "/data"},
    log = {error = function() end},
    json = {encode = function() return "{}" end, decode = function(text) return text end},
    timer = function(_, run) table.insert(waits, run) end,
    process = {run = function(argv, opts, done)
        table.insert(runs, opts.stdin or argv[#argv])
        done(table.remove(replies, 1) or BUSY)
    end},
}
local chunk = assert(loadstring(source, "cli"))
setfenv(chunk, setmetatable({tern = fake, require = function(name)
    if name == "./backend" then return {status = function() end, ensure = function(cb) cb("/bin/tp") end} end
    if name == "./updates" then return {begin_deletion = function() return function() released += 1 end end} end
    return {t = function(_, text, vars) return (text:gsub("{(%w+)}", vars or {})) end}
end}, {__index = getfenv()}))
local cli = chunk()
local data, err, calls
local function done(d, e) data, err, calls = d, e, calls + 1 end
local function reset(list) replies, runs, waits, released, data, err, calls = list, {}, {}, 0, nil, nil, 0 end
local function tick() local run = table.remove(waits, 1); if run then run() end; return run ~= nil end

reset({BUSY, BUSY, {status = 0, stdout = "ok", stderr = ""}})
cli.run({"index"}, 1000, done)
check(calls == 0 and #waits == 1, "a busy index is not reported")
tick(); check(calls == 0, "still waiting"); tick()
check(calls == 1 and data == "ok" and err == nil and #runs == 3, "it runs once the lock is free")

reset({{status = 1, stdout = "", stderr = "error: disk full"}})
cli.run({"index"}, 1000, done)
check(calls == 1 and err == "error: disk full" and #waits == 0, "other failures show at once")

reset({})
cli.run({"index"}, 1000, done)
while tick() do end
check(calls == 1 and string.find(err, "index operation busy", 1, true) ~= nil and #runs > 10, "a lock that never frees is reported, once")

reset({BUSY, {status = 0, stdout = "gone", stderr = ""}})
cli.request({op = "delete"}, done)
check(released == 0 and calls == 0, "a waiting deletion still holds back updates")
tick()
check(released == 1 and data == "gone" and #runs == 2 and runs[2] == "{}", "the same deletion is sent again")

reset({BUSY})
local wanted = true
cli.request({op = "remote-forget"}, done, function() return wanted end)
wanted = false; tick()
check(calls == 0 and #runs == 1, "a cancelled caller is not retried")
print(checks .. " busy-index checks passed")
'''
    with tempfile.TemporaryDirectory() as folder:
        path = Path(folder) / "test.luau"
        path.write_text(script, encoding="utf-8")
        return subprocess.run([runtime, str(path)], check=False).returncode


if __name__ == "__main__":
    raise SystemExit(main())
