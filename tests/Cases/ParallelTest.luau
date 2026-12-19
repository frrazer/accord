--!strict

local options = { ParallelTransactions = true, LeaseSeconds = 60, TimeoutSeconds = 8 }
local keys = { "A", "B" }

local function transfer(profiles: any)
	profiles.A.Coins -= 10
	profiles.B.Coins += 10
	return true
end

return function(context: any)
	local equal, test, throws = context.Equal, context.Test, context.Throws
	local function setup(parallel: any?, defer: any?)
		local world = context.Fake.New(context.Engine)
		world.Parallel = parallel
		world.Defer = defer
		local first = world:Server("First", options)
		local second = world:Server("Second", options)
		local token = first:OpenAsync("A", { Coins = 100 })
		second:OpenAsync("B", { Coins = 20 })
		return world, first, second, token
	end

	test("parallel trade returns a durable decision before background writes", function()
		local queue = {}
		local world, first, second, token = setup(nil, function(run: () -> ())
			table.insert(queue, run)
		end)
		local before = world.Updates
		local result = first:TransactionAsync("trade", keys, transfer, token)
		equal(result.Status, "Committed")
		equal(result.CommittedProfiles.A.Coins, 90)
		equal(result.CommittedProfiles.B.Coins, 30)
		result.CommittedProfiles.A.Coins = 5000
		equal(first:TransactionAsync("trade", keys, transfer).CommittedProfiles, nil)
		equal(world.Updates - before, 4)
		equal(world.Reads + world.Sends + world.MemoryWrites + world.MemoryReads, 0)
		equal(world.Rows["p:A"].Data.Coins, 100)
		equal(first:ReadAsync("A").Coins, 90)
		equal(second:ReadAsync("B").Coins, 30)
		equal(#queue, 1)
		queue[1]()
		equal(world.Updates - before, 7)
		equal(world.Rows["p:A"].Data.Coins, 90)
		equal(world.Rows["p:B"].Data.Coins, 30)
		equal(next(world.Rows["t:trade"].Plan), nil)
		equal(first:FinalizeAsync("trade"), true)
		equal(world.Updates - before, 7)
	end)

	test("replaying after compaction cannot apply a second transfer", function()
		local world, first, second = setup()
		first:TransactionAsync("trade", keys, transfer)
		first:FinalizeAsync("trade")
		world.Parallel = function(_count: number, run: (number) -> ())
			run(2)
			run(3)
			run(1)
		end
		local another = world:Server("Third", options)
		local result = another:TransactionAsync("trade", keys, function()
			error("replayed transform")
		end)
		equal(result.Status, "Committed")
		equal(first:ReadAsync("A").Coins, 90)
		equal(second:ReadAsync("B").Coins, 30)
		equal(another:TransactionAsync("new", keys, transfer).Status, "Committed")
		equal(first:ReadAsync("A").Coins, 80)
		equal(second:ReadAsync("B").Coins, 40)
	end)

	test("crash after any of seven writes preserves a single outcome", function()
		for index = 1, 7 do
			local world, first = setup()
			world.Crash = world.Writes + index
			throws(function()
				first:TransactionAsync("trade", keys, transfer)
				first:FinalizeAsync("trade")
			end)
			world.Time += 61
			local recovery = world:Server("Recovery", options)
			local committed = index >= 4
			equal(recovery:ResumeAsync("trade").Status, if committed then "Committed" else "Aborted")
			assert(recovery:OpenAsync("A", {}))
			assert(recovery:OpenAsync("B", {}))
			equal(recovery:ReadAsync("A").Coins, if committed then 90 else 100)
			equal(recovery:ReadAsync("B").Coins, if committed then 30 else 20)
			equal(recovery:FinalizeAsync("trade"), true)
		end
	end)

	test("orphan participant times out even if no coordinator record was created", function()
		local world, first, second = setup(function(_count: number, run: (number) -> ())
			run(3)
			error("lost coordinator")
		end)
		throws(function()
			first:TransactionAsync("trade", keys, transfer)
		end)
		equal(second:StatusAsync("trade"), nil)
		local _, reason = second:ReadAsync("B")
		equal(reason, "Busy")
		world.Time += 9
		equal(second:ReadAsync("B").Coins, 20)
		equal(first:ResumeAsync("trade").Status, "Aborted")
	end)

	test("nonparticipating leases block parallel access and preserve cached data", function()
		local world, first = setup()
		local other = world:Server("Other")
		other:OpenAsync("C", { Coins = 5 })
		local result = first:TransactionAsync("trade", { "A", "C" }, transfer)
		equal(result.Reason, "IncompatibleLease")
		equal(first:ReadAsync("A").Coins, 100)
		equal(other:ReadAsync("C").Coins, 5)
		equal(world.Rows["p:C"].Pending, nil)
	end)

	test("parallel reservations require a live initiating token", function()
		local world, first, second, token = setup()
		world.Time += 61
		assert(second:OpenAsync("A", {}))
		equal(first:TransactionAsync("lost", keys, transfer, token).Reason, "SessionLost")
		equal(first:TransactionAsync("invalid", keys, transfer, "missing").Reason, "SessionLost")
		equal(second:ReadAsync("A").Coins, 100)
	end)

	test("failed and rejected callbacks release reservations with no changes", function()
		local _, first, second = setup()
		throws(function()
			first:TransactionAsync("bad", keys, function(drafts: any)
				drafts.A.Coins = math.huge
				return true
			end)
		end)
		equal(first:StatusAsync("bad").Reason, "TransformError")
		local result = first:TransactionAsync("cancel", keys, function(drafts: any)
			transfer(drafts)
			return false
		end)
		equal(result.Reason, "Rejected")
		equal(result.CommittedProfiles, nil)
		equal(second:ReadAsync("A").Coins, 100)
		equal(second:ReadAsync("B").Coins, 20)
	end)

	test("resolving an expired marker fences a delayed coordinator", function()
		local world, first, second = setup()
		local result = first:TransactionAsync("trade", keys, function(drafts: any)
			equal(second:ResumeAsync("trade").Status, "Preparing")
			equal(second:TransactionAsync("conflict", keys, transfer).Reason, "Busy")
			world.Time += 9
			equal(second:ResumeAsync("trade").Status, "Aborted")
			return transfer(drafts)
		end)
		equal(result.Status, "Aborted")
		equal(second:ReadAsync("B").Coins, 20)
	end)

	test("a snapshot racing compaction reloads the current profile", function()
		local world, first, second = setup()
		first:TransactionAsync("trade", keys, transfer)
		world.AfterGet = function(key: string)
			if key == "p:B" then
				world.AfterGet = nil
				assert(first:FinalizeAsync("trade"))
			end
		end
		equal(second:ReadAsync("B").Coins, 30)
	end)

	test("ambiguous reservation and commit responses can be retried safely", function()
		local world, first, second = setup()
		world.Lost = 7
		equal(first:TransactionAsync("trade", keys, transfer).Status, "Committed")
		equal(first:FinalizeAsync("trade"), true)
		equal(world.Lost, 0)
		equal(second:ReadAsync("A").Coins, 90)
		equal(second:ReadAsync("B").Coins, 30)
	end)
	test("later owner changes survive finalization and expired receipt collection", function()
		local world, first, second, token = setup()
		local id = first:NewId(90)
		equal(first:TransactionAsync(id, keys, transfer, token).Status, "Committed")
		local saved = first:UpdateAsync(token, function(draft: any)
			draft.Coins += 5
			return true
		end)
		equal(saved.Coins, 95)
		equal(second:FinalizeAsync(id), true)
		world.Time += 151
		equal(second:CollectAsync(id), true)
		equal(world.Rows["t:" .. id], nil)
		equal(second:TransactionAsync(id, keys, transfer).Reason, "Expired")
		equal(second:ReadAsync("A").Coins, 95)
		equal(second:ReadAsync("B").Coins, 30)
	end)

	test("parallel option preserves manual trades and early confirmation checks", function()
		local _, first, second, token = setup()
		equal(first:PrepareAsync("manual", keys, transfer, token).Status, "Prepared")
		throws(function()
			first:TransactionAsync("manual", keys, transfer, token)
		end)
		equal(second:CommitAsync("manual").Status, "Committed")
		equal(first:ReadAsync("A").Coins, 90)
		equal(second:ReadAsync("B").Coins, 30)
	end)
end
