--!strict

local ServerStorage = game:GetService("ServerStorage")
local Harness = require(script.Parent.Harness)
local Engine = require(ServerStorage.Accord.Engine)
local Fake = require(script.Parent.Fake)
local runParallel = require(script.Parent.Cases.ParallelTest)
local runCases = require(script.Parent.Cases.EngineTest)
local runHardening = require(script.Parent.Cases.HardeningTest)
local runHandoff = require(script.Parent.Cases.HandoffTest)
local runProfiles = require(script.Parent.Cases.ProfileTest)
local runLostReplies = require(script.Parent.Cases.LostReplyTest)
local runAcquisition = require(script.Parent.Cases.AcquisitionTest)
local runStore = require(script.Parent.Cases.StoreTest)

return function(filter: string?, timeout: number?)
	local context = Harness.New(Engine, Fake)
	if not filter or string.find("EngineTest", filter, 1, true) then
		local started = os.clock()
		runCases(context)
		assert(os.clock() - started < (timeout or 5), "test suite timeout")
	end
	if not filter or string.find("HardeningTest", filter, 1, true) then
		runHardening(context)
	end
	if not filter or string.find("HandoffTest", filter, 1, true) then
		runHandoff(context)
	end
	if not filter or string.find("ParallelTest", filter, 1, true) then
		runParallel(context)
	end
	if not filter or string.find("ProfileTest", filter, 1, true) then
		runProfiles(context)
	end
	if not filter or string.find("LostReplyTest", filter, 1, true) then
		runLostReplies(context)
	end
	if not filter or string.find("AcquisitionTest", filter, 1, true) then
		runAcquisition(context)
	end
	if not filter or string.find("StoreTest", filter, 1, true) then
		runStore(context, require(ServerStorage.Accord.Mock), require(ServerStorage.Accord.Monitor))
	end
	return context.Summary()
end
