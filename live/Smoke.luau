--!strict

local fs = require("@lune/fs")
local process = require("@lune/process")
local task = require("@lune/task")
local Cloud = require("./Cloud")

Cloud.Init(assert(process.args[1], "usage: lune run live/Smoke.luau <key file>"))
local source = fs.readFile("live/Smoke.server.luau")
local run = tostring(os.time())
local paths = {}
for _, pair in ipairs({ { "A", "B" }, { "B", "A" } }) do
	paths[pair[1]] =
		Cloud.Start(Cloud.Template(source, { Run = run, Role = pair[1], Peer = pair[2] }), nil, 120)
	print("started", pair[1], paths[pair[1]])
end
local results = {}
local remaining = 2
for role, path in pairs(paths) do
	task.spawn(function()
		local finished = Cloud.Wait(path)
		results[role] = finished
		remaining -= 1
	end)
end
while remaining > 0 do
	task.wait(1)
end
for role, finished in pairs(results) do
	print("==", role, finished.state)
	print(finished.output and finished.output.results and finished.output.results[1] or finished.error)
	for _, line in ipairs(Cloud.Logs(finished.path)) do
		print("  log:", line)
	end
end
