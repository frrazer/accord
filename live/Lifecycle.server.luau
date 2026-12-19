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
local result: any = { Role = input.Role, PlaceVersion = game.PlaceVersion }
local control = MemoryStoreService:GetHashMap("AccordLiveCtl_" .. input.Run)
local store = Accord.New("AccordLive_" .. input.Run, {
	Template = { Coins = 10 },
	AutoSaveSeconds = 2,
	AcquireTimeoutSeconds = 35,
	LeaseSeconds = 24,
	CleanupSeconds = 10,
})
local function waitFor(label: string, ready: () -> boolean)
	local deadline = os.clock() + 50
	repeat
		if ready() then
			return
		end
		task.wait(0.5)
	until os.clock() >= deadline
	error("timeout " .. label)
end

if input.Role == "A" then
	local profile = assert(store:StartSessionAsync("Test"))
	profile.Data.Coins = 15
	profile:OnMessage(function(id: string, data: any)
		assert(id == "note" and data.Kind == "Ready")
		profile.Data.Note = id
		return true
	end)
	waitFor("autosave", function()
		return store:ReadAsync("Test").Coins == 15
	end)
	result.Autosaved = true
	control:SetAsync("ready", true, 180)
	waitFor("message", function()
		return store:ReadAsync("Test").Note == "note"
	end)
	result.Delivered = true
	task.wait(2)
	profile.Data.Coins = 18
	store:Destroy()
	assert(not profile:IsActive())
	result.Closed = true
else
	waitFor("owner", function()
		return control:GetAsync("ready") == true
	end)
	local view = assert(store:ViewAsync("Test"))
	assert(view.IsLocked and view.Data.Coins == 15)
	local _, reason = store:EditOfflineAsync("Test", view.Version, function()
		return true
	end)
	assert(reason == "Locked")
	assert(store:MessageAsync("Test", "note", { Kind = "Ready" }))
	local nextProfile = assert(store:StartSessionAsync("Test"))
	assert(nextProfile.Data.Coins == 18 and nextProfile.Data.Note == "note")
	result.Takeover = true
	assert(nextProfile:EndSessionAsync())
	local versions = store:ListVersionsAsync("Test", 5)
	local version = assert(versions[1]).Version
	local backup = assert(store:ReadVersionAsync("Test", version))
	local saved = assert(store:EditOfflineAsync("Test", store:ViewAsync("Test").Version, function(data: any)
		data.Coins += 1
		return true
	end))
	assert(saved.Data.Coins == 19)
	local restored, reason = store:RestoreVersionAsync("Test", version, saved.Version)
	if not restored then
		assert(reason == "Missing" and store:ViewAsync("Test").Data.Coins == 19)
		result.SameHourReplaced = true
		local current = assert(store:ListVersionsAsync("Test", 5)[1])
		local verified = assert(store:RestoreVersionAsync("Test", current.Version, saved.Version))
		assert(verified.Data.Coins == 19 and verified.Version == saved.Version + 1)
		restored = assert(store:EditOfflineAsync("Test", verified.Version, function(data: any)
			data.Coins = backup.Coins
			return true
		end))
	end
	assert(restored.Data.Coins == backup.Coins and not restored.IsLocked)
	result.Restored = true
	result.Cleanup = store:CleanupAsync()
	store:Destroy()
end
result.Health = store:GetHealth()
result.Passed = result.Health == "Healthy"
return HttpService:JSONEncode(result)
