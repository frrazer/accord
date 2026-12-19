--!strict

local DataStoreService = game:GetService("DataStoreService")
local HttpService = game:GetService("HttpService")
local MemoryStoreService = game:GetService("MemoryStoreService")
local MessagingService = game:GetService("MessagingService")

local input: any = Input :: any
local identity = HttpService:GenerateGUID(false)
local result: any =
	{ Role = input.Role, Identity = identity, JobId = game.JobId, PlaceVersion = game.PlaceVersion }
local topic = "AccordLive" .. input.Run
local seen: { [string]: number } = {}
local started = os.clock()

local didSubscribe, subscription = pcall(function()
	return MessagingService:SubscribeAsync(topic, function(message: any)
		local data = message.Data
		if type(data) == "table" and data.Identity ~= identity and not seen[data.Role] then
			seen[data.Role] = os.clock() - started
		end
	end)
end)
result.Subscribe = if didSubscribe then true else tostring(subscription)

local store = DataStoreService:GetDataStore("AccordLive_" .. input.Run)
local writeStart = os.clock()
local didWrite, count = pcall(function()
	return store:UpdateAsync("Counter", function(old: number?)
		return (old or 0) + 1
	end)
end)
result.DataStore = if didWrite then { Count = count, Seconds = os.clock() - writeStart } else tostring(count)

local map = MemoryStoreService:GetHashMap("AccordLive_" .. input.Run)
local didPut, putError = pcall(function()
	map:SetAsync(input.Role, identity, 120)
end)
result.MemoryPut = if didPut then true else tostring(putError)

local published = 0
while os.clock() - started < 40 do
	local didPublish = pcall(function()
		MessagingService:PublishAsync(topic, { Role = input.Role, Identity = identity })
	end)
	if didPublish then
		published += 1
	end
	if next(seen) and os.clock() - started > 12 then
		break
	end
	task.wait(2)
end
result.Published = published
result.Seen = seen

local didGet, peer = pcall(function()
	return map:GetAsync(input.Peer)
end)
result.MemoryPeer = if didGet then peer or "missing" else tostring(peer)
if didSubscribe then
	subscription:Disconnect()
end
return HttpService:JSONEncode(result)
