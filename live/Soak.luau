--!strict

local fs = require("@lune/fs")
local process = require("@lune/process")
local serde = require("@lune/serde")
local task = require("@lune/task")
local Cloud = require("./Cloud")

local usage =
	"usage: lune run live/Soak.luau <key file> [verify] <bench|soak|crash> <standard|memory|parallel> [time]"
Cloud.Init(assert(process.args[1], usage))
local isVerifyOnly = process.args[2] == "verify"
local offset = if isVerifyOnly then 1 else 0
local scenario = assert(process.args[2 + offset], usage)
local mode = assert(process.args[3 + offset], usage)
assert(mode == "standard" or mode == "memory" or mode == "parallel", usage)
local stamp = if isVerifyOnly then assert(tonumber(process.args[5]), usage) else os.time()

local run = scenario .. mode .. stamp
local lease = 30
local plans: { any } = {}
if scenario == "bench" then
	plans = {
		{ Role = "A", Owned = { "A1" }, Initiates = true, Duration = 75 },
		{ Role = "B", Owned = { "B1" }, Initiates = false, Duration = 0 },
	}
elseif scenario == "soak" or scenario == "crash" then
	plans = {
		{ Role = "A", Owned = { "A1", "A2" }, Initiates = true, Duration = 150 },
		{ Role = "B", Owned = { "B1", "B2" }, Initiates = true, Duration = 150 },
		{ Role = "C", Owned = { "C1", "C2" }, Initiates = true, Duration = 150 },
	}
	if scenario == "crash" then
		plans[3].Duration = 10000
		plans[3].Timeout = 100
	end
else
	error(usage)
end

local roles, keys, finishers, loops = {}, {}, {}, {}
local longest = 0
for roleIndex, plan in ipairs(plans) do
	table.insert(roles, plan.Role)
	if not plan.Timeout then
		table.insert(finishers, plan.Role)
		longest = math.max(longest, plan.Duration)
	end
	plan.Seeds = {}
	for loop, key in ipairs(plan.Owned) do
		table.insert(keys, key)
		table.insert(plan.Seeds, (stamp * 7919 + roleIndex * 104729 + loop * 1299709) % 2147483646 + 1)
		table.insert(loops, { plan.Role, loop })
	end
end

local function draws(seed: number): (number) -> number
	local state = seed
	return function(maximum: number): number
		state = state * 48271 % 2147483647
		return 1 + state % maximum
	end
end

local binary = fs.readFile("dist/Accord.rbxm")
local outputsFile = ("dist/live/%s.outputs.json"):format(run)
fs.writeDir("dist/live")
print("run", run, "keys", table.concat(keys, ","))

local function waitAll(paths: { [string]: string }): { [string]: any }
	local finished: { [string]: any } = {}
	local remaining = 0
	for name, path in pairs(paths) do
		remaining += 1
		task.spawn(function()
			local ok, result = pcall(Cloud.Wait, path)
			finished[name] = if ok then result else { state = "LOST", error = tostring(result) }
			remaining -= 1
		end)
	end
	while remaining > 0 do
		task.wait(1)
	end
	return finished
end

local outputs: { [string]: any } = {}
if isVerifyOnly then
	if fs.isFile(outputsFile) then
		outputs = serde.decode("json", fs.readFile(outputsFile))
	end
else
	local input = Cloud.Upload(binary)
	local soakSource = fs.readFile("live/Soak.server.luau")
	local paths = {}
	for _, plan in ipairs(plans) do
		local values = {
			Run = run,
			Role = plan.Role,
			Roles = roles,
			Finishers = finishers,
			Keys = keys,
			Owned = plan.Owned,
			Seeds = plan.Seeds,
			Initiates = plan.Initiates,
			Duration = plan.Duration,
			Until = longest + 70,
			Pause = if scenario == "bench" then nil else 10,
			Mode = mode,
			LeaseSeconds = lease,
		}
		paths[plan.Role] = Cloud.Start(Cloud.Template(soakSource, values), input, plan.Timeout or 300)
		print("started", plan.Role, paths[plan.Role])
	end
	for role, finished in pairs(waitAll(paths)) do
		local text = finished.output and finished.output.results and finished.output.results[1]
		outputs[role] = if text
			then serde.decode("json", text)
			else { Failed = finished.state, Error = finished.error }
		print(
			"finished",
			role,
			finished.state,
			if finished.error then serde.encode("json", finished.error) else ""
		)
	end
	fs.writeFile(outputsFile, serde.encode("json", outputs))
	task.wait(lease + 5)
end

local verifySource = fs.readFile("live/Verify.server.luau")
local verifyInput = Cloud.Upload(binary)
local verifyPaths = {}
local function verify(name: string, values: any)
	values.Run, values.Mode, values.LeaseSeconds = run, mode, lease
	verifyPaths[name] = Cloud.Start(Cloud.Template(verifySource, values), verifyInput, 300)
	print("verifying", name, verifyPaths[name])
end
for _, loop in ipairs(loops) do
	verify(loop[1] .. loop[2], { Loops = { loop }, Keys = {} })
end
verify("profiles", { Loops = {}, Keys = keys })
local check: any = { Progress = {}, Statuses = {}, Profiles = {}, Errors = {} }
for name, verified in pairs(waitAll(verifyPaths)) do
	assert(
		verified.output,
		("verifier %s failed: %s"):format(name, serde.encode("json", verified.error or verified))
	)
	local part = serde.decode("json", verified.output.results[1])
	for _, field in ipairs({ "Progress", "Statuses", "Profiles" }) do
		for key, value in pairs(part[field]) do
			check[field][key] = value
		end
	end
	for _, line in ipairs(part.Errors) do
		table.insert(check.Errors, line)
	end
end

local failures = {}
local function fail(text: string)
	table.insert(failures, text)
end
local expected: { [string]: number } = {}
for _, key in ipairs(keys) do
	expected[key] = 1000
end
local counts: { [string]: number } = {}
for _, plan in ipairs(plans) do
	for loop, source in ipairs(plan.Owned) do
		local draw = draws(plan.Seeds[loop])
		local others = {}
		for _, key in ipairs(keys) do
			if key ~= source then
				table.insert(others, key)
			end
		end
		local progress = check.Progress[("progress:%s:%d"):format(plan.Role, loop)] or 0
		for index = 1, progress do
			local destination = others[draw(#others)]
			local amount = draw(50)
			draw(2)
			local status = check.Statuses[("%sL%d-%d"):format(plan.Role, loop, index)]
			counts[status] = (counts[status] or 0) + 1
			if status == "Committed" then
				expected[source] -= amount
				expected[destination] += amount
			elseif status == "Preparing" or status == "Prepared" or status == "Error" then
				fail("unresolved " .. plan.Role .. loop .. "-" .. index .. " " .. status)
			end
		end
	end
end

local seenItems: { [string]: boolean } = {}
local total = 0
for _, key in ipairs(keys) do
	local profile = check.Profiles[key]
	if profile.Error then
		fail(key .. " " .. profile.Error)
		continue
	end
	total += profile.Coins
	if profile.Coins ~= expected[key] then
		fail(("%s coins %d, expected %d"):format(key, profile.Coins, expected[key]))
	end
	for _, item in ipairs(profile.Items) do
		if seenItems[item] then
			fail("duplicate item " .. item)
		end
		seenItems[item] = true
	end
end
for _, key in ipairs(keys) do
	for index = 1, 3 do
		if not seenItems[key .. "-" .. index] then
			fail("lost item " .. key .. "-" .. index)
		end
	end
end
if total ~= 1000 * #keys then
	fail(("total coins %d, expected %d"):format(total, 1000 * #keys))
end

local latencies: { number } = {}
local outcomes: { [string]: number } = {}
for role, output in pairs(outputs) do
	if output.Failed then
		print("server", role, "stopped:", output.Failed)
		continue
	end
	for _, line in ipairs(output.Events) do
		print("  ", role, line)
	end
	for _, trade in ipairs(output.Trades) do
		local id, status, reason, seconds = trade[1], trade[2], trade[3], trade[4]
		local name = status .. (if reason ~= "" then "/" .. reason else "")
		outcomes[name] = (outcomes[name] or 0) + 1
		local final = check.Statuses[id]
		if (status == "Committed" or status == "Aborted") and final ~= status then
			fail(("%s reported %s but resolved %s"):format(id, status, tostring(final)))
		end
		if status == "Committed" then
			table.insert(latencies, seconds)
		end
	end
end
table.sort(latencies)
local function percentile(fraction: number): number
	if #latencies == 0 then
		return 0
	end
	return latencies[math.clamp(math.ceil(#latencies * fraction), 1, #latencies)]
end

local summary = {
	Run = run,
	Scenario = scenario,
	Mode = mode,
	Resolved = counts,
	Reported = outcomes,
	Latency = {
		Count = #latencies,
		P50 = percentile(0.5),
		P95 = percentile(0.95),
		P99 = percentile(0.99),
		Max = latencies[#latencies] or 0,
	},
	VerifierErrors = check.Errors,
	Failures = failures,
	Profiles = check.Profiles,
}
fs.writeDir("dist/live")
fs.writeFile(
	("dist/live/%s.json"):format(run),
	serde.encode("json", { Summary = summary, Outputs = outputs }, true)
)
print(serde.encode("json", summary, true))
print(if #failures == 0 then "PASS" else "FAIL")
