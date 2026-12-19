--!strict

local HttpService = game:GetService("HttpService")
local MemoryStoreService = game:GetService("MemoryStoreService")
local SerializationService = game:GetService("SerializationService")
local ServerStorage = game:GetService("ServerStorage")

local input: any = Input :: any
local taskInput: any = ({ ... })[1]
local root = SerializationService:DeserializeInstancesAsync(taskInput.BinaryInput)[1]
root.Parent = ServerStorage
local Accord: any = require(root :: any)

local control = MemoryStoreService:GetHashMap("AccordLiveCtl_" .. input.Run)
local store = Accord.New("AccordLive_" .. input.Run, {
	LeaseSeconds = input.LeaseSeconds,
	TimeoutSeconds = 10,
	PollSeconds = 1,
	ParallelTransactions = input.Mode == "parallel",
})

local result: any = { Progress = {}, Statuses = {}, Profiles = {}, Errors = {} }
for _, loop in ipairs(input.Loops) do
	local name = ("progress:%s:%d"):format(loop[1], loop[2])
	local ok, progress
	for attempt = 1, 6 do
		ok, progress = pcall(control.GetAsync, control, name)
		if ok then
			break
		end
		task.wait(attempt)
	end
	assert(ok, "progress unavailable " .. name .. " " .. tostring(progress))
	local count = if type(progress) == "number" then progress else 0
	result.Progress[name] = count
	for index = 1, count do
		local id = ("%sL%d-%d"):format(loop[1], loop[2], index)
		local didResume, outcome
		for attempt = 1, 8 do
			didResume, outcome = pcall(store.ResumeAsync, store, id)
			local message = tostring(outcome):lower()
			if didResume or not (message:find("throttl") or message:find("rate exceeds")) then
				break
			end
			task.wait(2 * attempt)
		end
		if not didResume then
			result.Statuses[id] = "Error"
			table.insert(result.Errors, id .. " " .. tostring(outcome))
		else
			result.Statuses[id] = if outcome then outcome.Status else "None"
		end
	end
end

for _, key in ipairs(input.Keys) do
	local token, reason
	local deadline = os.clock() + 90
	repeat
		local ok, opened, why = pcall(store.OpenAsync, store, key, {})
		token, reason = if ok then opened else nil, if ok then why else tostring(opened)
		if not token then
			task.wait(2)
		end
	until token or os.clock() > deadline
	if not token then
		result.Profiles[key] = { Error = "open " .. tostring(reason) }
		continue
	end
	local profile, readReason = store:ReadAsync(key)
	result.Profiles[key] = profile or { Error = "read " .. tostring(readReason) }
	store:CloseAsync(token)
end
result.Metrics = store:GetMetrics()
store:Destroy()
return HttpService:JSONEncode(result)
