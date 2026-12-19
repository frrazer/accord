--!strict

local fs = require("@lune/fs")
local process = require("@lune/process")
local serde = require("@lune/serde")
local Cloud = require("./Cloud")

Cloud.Init(assert(process.args[1], "usage: lune run live/Lifecycle.luau <key file>"))
local run = "profiles" .. os.time()
local input = Cloud.Upload(fs.readFile("dist/Accord.rbxm"))
local source = fs.readFile("live/Lifecycle.server.luau")
local paths = {}
local results: any = {}
print("run", run)
for _, role in ipairs({ "A", "B" }) do
	paths[role] = Cloud.Start(Cloud.Template(source, { Run = run, Role = role }), input, 120)
	print("started", role, paths[role])
end
local passed = true
for role, path in pairs(paths) do
	local finished = Cloud.Wait(path)
	local value = finished.output and finished.output.results and finished.output.results[1]
	results[role] = if value
		then serde.decode("json", value)
		else { Error = finished.error or finished.state }
	if not results[role].Passed then
		passed = false
		for _, line in ipairs(Cloud.Logs(path)) do
			print(role, line)
		end
	end
	print(role, serde.encode("json", results[role]))
end
fs.writeDir("dist/live")
fs.writeFile("dist/live/" .. run .. ".json", serde.encode("json", results, true))
assert(passed, "lifecycle test failed")
print("PASS")
