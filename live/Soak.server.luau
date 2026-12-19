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
local function put(key: string, value: any)
	for _ = 1, 5 do
		if pcall(control.SetAsync, control, key, value, 1800) then
			return
		end
		task.wait(1)
	end
end
local function get(key: string): any
	for _ = 1, 5 do
		local ok, value = pcall(control.GetAsync, control, key)
		if ok then
			return value
		end
		task.wait(1)
	end
	return nil
end

local store = Accord.New("AccordLive_" .. input.Run, {
	LeaseSeconds = input.LeaseSeconds,
	TimeoutSeconds = 10,
	PollSeconds = 1,
	UseMemoryStore = input.Mode == "memory",
	ParallelTransactions = input.Mode == "parallel",
})

local started = os.clock()
local result: any = { Role = input.Role, JobId = game.JobId, Trades = {}, Events = {} }
local function event(text: string)
	table.insert(result.Events, ("%.1f %s"):format(os.clock() - started, text))
end

local tokens: { [string]: string } = {}
for _, key in ipairs(input.Owned) do
	local items = {}
	for index = 1, 3 do
		table.insert(items, key .. "-" .. index)
	end
	local token, reason = store:OpenAsync(key, { Coins = 1000, Items = items })
	assert(token, "open failed " .. key .. " " .. tostring(reason))
	tokens[key] = token
end
put("ready:" .. input.Role, true)
local readyDeadline = os.clock() + 90
while os.clock() < readyDeadline do
	local isReady = true
	for _, role in ipairs(input.Roles) do
		if not get("ready:" .. role) then
			isReady = false
			break
		end
	end
	if isReady then
		break
	end
	task.wait(1)
end
event("ready")

local function trader(loop: number, source: string)
	local state = input.Seeds[loop]
	local function draw(maximum: number): number
		state = state * 48271 % 2147483647
		return 1 + state % maximum
	end
	local others = {}
	for _, key in ipairs(input.Keys) do
		if key ~= source then
			table.insert(others, key)
		end
	end
	local index = 0
	local stopAt = started + input.Duration
	while os.clock() < stopAt do
		index += 1
		local destination = others[draw(#others)]
		local amount = draw(50)
		local shouldMove = draw(2) == 1
		local id = ("%sL%d-%d"):format(input.Role, loop, index)
		put(("progress:%s:%d"):format(input.Role, loop), index)
		local begin = os.clock()
		local ok, response = pcall(
			store.TransactionAsync,
			store,
			id,
			{ source, destination },
			function(profiles: any)
				local from, to = profiles[source], profiles[destination]
				if from.Coins < amount then
					return false
				end
				from.Coins -= amount
				to.Coins += amount
				if shouldMove and #from.Items > 0 then
					table.insert(to.Items, table.remove(from.Items, 1))
				end
				return true
			end,
			tokens[source]
		)
		local seconds = os.clock() - begin
		if ok then
			table.insert(result.Trades, { id, response.Status, response.Reason or "", seconds })
		else
			table.insert(result.Trades, { id, "Error", tostring(response):sub(1, 120), seconds })
		end
		if input.Pause then
			task.wait(input.Pause)
		end
	end
end

local running = 0
if input.Initiates then
	for loop, key in ipairs(input.Owned) do
		running += 1
		task.spawn(function()
			local ok, failure = pcall(trader, loop, key)
			if not ok then
				event("trader failed " .. tostring(failure))
			end
			running -= 1
		end)
	end
end
while running > 0 do
	task.wait(1)
end
event("traded")
put("done:" .. input.Role, true)
local drainDeadline = started + input.Until
while os.clock() < drainDeadline do
	local isDone = true
	for _, role in ipairs(input.Finishers) do
		if not get("done:" .. role) then
			isDone = false
			break
		end
	end
	if isDone then
		break
	end
	task.wait(1)
end
task.wait(3)
event("drained")
for key, token in pairs(tokens) do
	local ok, closed = pcall(store.CloseAsync, store, token)
	if not ok or not closed then
		event("close failed " .. key .. " " .. tostring(closed))
	end
end
result.Metrics = store:GetMetrics()
store:Destroy()
event("closed")
return HttpService:JSONEncode(result)
