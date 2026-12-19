--!strict

local Process = require("@lune/process")
local Engine = require("./src/Engine")
local Fake = require("./tests/Fake")
local Simulation = require("./tests/Simulation")

local seed = tonumber(Process.args[1]) or 1
local waves = tonumber(Process.args[2]) or 50000
local parallel = Process.args[4] == "parallel"
local stats = Simulation.Run(Engine, Fake, seed, waves, parallel)
print("seed", seed, "intents", waves * 4)
print(stats)

local cleanCount = tonumber(Process.args[3]) or 0
if cleanCount > 0 then
	local reads, updates, messages = 0, 0, 0
	local completed = 0
	local memoryReads, memoryWrites = 0, 0
	while completed < cleanCount do
		local world = Fake.New(Engine)
		world.UseMemoryStore = true
		local options = { ParallelTransactions = parallel }
		local first = world:Server("First", options)
		local second = world:Server("Second", options)
		local alice = first:OpenAsync("A", { Coins = 500, Item = "Gem" })
		local bob = second:OpenAsync("B", { Coins = 200, Item = "Ring" })
		local length = math.min(1000, cleanCount - completed)
		for index = 1, length do
			if index % 100 == 0 then
				assert(first:RenewAsync(alice) and second:RenewAsync(bob), "renewal failed")
			end
			local isForward = index % 2 == 1
			local coordinator = if isForward then first else second
			local amount = if isForward then 1 else -1
			local result = coordinator:TransactionAsync(
				"trade" .. index,
				{ "A", "B" },
				function(profiles: any)
					profiles.A.Coins -= amount
					profiles.B.Coins += amount
					profiles.A.Item, profiles.B.Item = profiles.B.Item, profiles.A.Item
					return true
				end
			)
			assert(result.Status == "Committed", "unexpected abort")
			if parallel then
				assert(coordinator:FinalizeAsync(result.Id), "finalization failed")
			end
			local left, right = first:ReadAsync("A"), second:ReadAsync("B")
			assert(
				left.Coins + right.Coins == 700 and left.Coins == (if isForward then 499 else 500),
				"invalid balances"
			)
			assert(
				left.Item == (if isForward then "Ring" else "Gem")
					and right.Item == (if isForward then "Gem" else "Ring"),
				"invalid items"
			)
		end
		completed += length
		memoryReads += world.MemoryReads
		memoryWrites += world.MemoryWrites
		reads += world.Reads
		updates += world.Updates - 2 - 2 * math.floor(length / 100)
		messages += world.Sends
	end
	print("memory reads", memoryReads, "memory writes", memoryWrites)
	print("clean commits", completed, "reads", reads, "updates", updates, "messages", messages)
end
