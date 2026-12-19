--!strict

return function(context: any)
	local test = context.Test
	local equal = context.Equal
	local throws = context.Throws
	local keys = { "Alice", "Bob" }

	local function setup()
		local world = context.Fake.New(context.Engine)
		world.UseMemoryStore = true
		local first = world:Server("First")
		local second = world:Server("Second")
		local token = first:OpenAsync("Alice", { Coins = 500 })
		second:OpenAsync("Bob", { Coins = 200 })
		world.Updates = 0
		return world, first, second, token
	end

	local function transfer(profiles: any)
		profiles.Alice.Coins -= 100
		profiles.Bob.Coins += 100
		return true
	end

	test("a cache hit saves one remote read and preserves all five durable updates", function()
		local world, first, second = setup()
		equal(first:TransactionAsync("fast", keys, transfer).Status, "Committed")
		equal(first:ReadAsync("Alice").Coins, 400)
		equal(second:ReadAsync("Bob").Coins, 300)
		equal(world.Reads, 3)
		equal(world.Updates, 5)
		equal(world.MemoryReads, 1)
		equal(world.MemoryWrites, 1)
	end)

	for _, failure in ipairs({
		"MemoryReadError",
		"MemoryWriteError",
		"DelayMemory",
		"Eviction",
		"WrongTicket",
	}) do
		test("durable fallback on " .. failure, function()
			local world, first, second = setup()
			world[failure] = true
			if failure == "Eviction" then
				world.AfterWrite = function(_key: string)
					table.clear(world.Memory)
				end
			elseif failure == "WrongTicket" then
				world.EditPacket = function(packet: any)
					packet.Ticket = "unrelated"
				end
			end
			equal(first:TransactionAsync("fallback", keys, transfer).Status, "Committed")
			equal(first:ReadAsync("Alice").Coins, 400)
			equal(second:ReadAsync("Bob").Coins, 300)
			equal(world.Reads, 4)
			equal(world.Updates, 5)
		end)
	end

	test("a cached amount cannot override the durable proposal", function()
		local world, first, second = setup()
		world.EditPacket = function(packet: any)
			packet.Change.Data.Coins = 9999
		end
		local result = first:TransactionAsync("bad", keys, transfer)
		equal(result.Status, "Aborted")
		equal(result.Reason, "InvalidReservation")
		equal(first:ReadAsync("Alice").Coins, 500)
		equal(second:ReadAsync("Bob").Coins, 200)
	end)

	test("local operations never allocate a memory store entry", function()
		local world, first = setup()
		first:OpenAsync("Local", {})
		equal(
			first:TransactionAsync("local", { "Alice", "Local" }, function()
				return true
			end).Status,
			"Committed"
		)
		equal(world.MemoryWrites, 0)
		equal(world.MemoryReads, 0)
	end)

	test("prepared changes remain blocked until a single durable commit", function()
		local world, first, second, token = setup()
		equal(first:PrepareAsync("trade", keys, transfer, token).Status, "Prepared")
		equal(second:ResumeAsync("trade").Status, "Prepared")
		local _, reason = second:ReadAsync("Bob")
		equal(reason, "Busy")
		local _, rejected = first:UpdateAsync(token, function()
			error("reserved profile changed")
		end)
		equal(rejected, "Busy")
		table.clear(world.Memory)
		local reads, updates = world.Reads, world.Updates
		local replacement = world:Server("New")
		equal(replacement:CommitAsync("trade").Status, "Committed")
		equal(world.Reads, reads)
		equal(world.Updates, updates + 1)
		equal(first:ReadAsync("Alice").Coins, 400)
		equal(second:ReadAsync("Bob").Coins, 300)
		equal(second:AbortAsync("trade").Status, "Committed")
		equal(first:CommitAsync("trade").Status, "Committed")
	end)

	test("a preparation expires without authorisation to commit", function()
		local world, first, second = setup()
		equal(first:PrepareAsync("late", keys, transfer).Status, "Prepared")
		world.Time += 9
		equal(second:CommitAsync("late").Reason, "Timeout")
		equal(first:ReadAsync("Alice").Coins, 500)
		equal(second:ReadAsync("Bob").Coins, 200)
	end)

	test("cancellation wins a race against a delayed commit", function()
		local world, first, second = setup()
		first:PrepareAsync("race", keys, transfer)
		world.BeforeWrite = function(_key: string)
			world.BeforeWrite = nil
			equal(second:AbortAsync("race").Reason, "Cancelled")
		end
		equal(first:CommitAsync("race").Status, "Aborted")
		equal(first:ReadAsync("Alice").Coins, 500)
		equal(second:ReadAsync("Bob").Coins, 200)
	end)

	test("a premature commit cannot bypass outstanding votes", function()
		local world, first, second = setup()
		world.Crash = world.Writes + 1
		throws(function()
			first:PrepareAsync("early", keys, transfer)
		end)
		equal(second:CommitAsync("early").Status, "Preparing")
		equal(first:ResumeAsync("early").Status, "Prepared")
		equal(second:AbortAsync("early").Status, "Aborted")
	end)

	test("a lost confirmation response does not duplicate a prepared transfer", function()
		local world, first, second = setup()
		first:PrepareAsync("once", keys, transfer)
		world.Crash = world.Writes + 1
		throws(function()
			first:CommitAsync("once")
		end)
		equal(second:CommitAsync("once").Status, "Committed")
		equal(first:ReadAsync("Alice").Coins, 400)
		equal(second:ReadAsync("Bob").Coins, 300)
	end)

	test("replaying a handoff after commit leaves balances unchanged", function()
		local world, first, second = setup()
		equal(first:TransactionAsync("once", keys, transfer).Status, "Committed")
		local ticket = next(world.Memory)
		assert(ticket, "missing handoff")
		for _ = 1, 3 do
			second:ReceiveAsync("once", "Bob", ticket)
		end
		equal(first:ReadAsync("Alice").Coins, 400)
		equal(second:ReadAsync("Bob").Coins, 300)
	end)

	test("a rewritten handoff on a new owner cannot reopen a committed trade", function()
		local world = context.Fake.New(context.Engine)
		world.UseMemoryStore = true
		local first = world:Server("First")
		local second = world:Server("Second")
		first:OpenAsync("Alice", { Coins = 500 })
		local bob = second:OpenAsync("Bob", { Coins = 200 })
		equal(first:TransactionAsync("final", keys, transfer).Status, "Committed")
		local ticket = next(world.Memory)
		assert(ticket, "missing handoff")
		assert(second:UpdateAsync(bob, function()
			return true
		end))
		assert(second:CloseAsync(bob), "close failed")
		equal(world.Rows["p:Bob"].Pending, nil)
		local third = world:Server("Third")
		local owner = third:OpenAsync("Bob", {})
		assert(owner, "takeover failed")
		local packet = world.Memory[ticket].Packet
		packet.Change.Server = "Third"
		packet.Change.Version = world.Rows["p:Bob"].Version
		packet.Change.Data.Coins = 9999
		packet.Deadline = world.Time + 30
		world.Memory[ticket].Expires = world.Time + 30
		third:ReceiveAsync("final", "Bob", ticket)
		equal(third:ReadAsync("Bob").Coins, 300)
		equal(
			third:UpdateAsync(owner, function(profile: any)
				profile.Coins += 1
				return true
			end).Coins,
			301
		)
		equal(world.Rows["p:Bob"].Pending, nil)
		equal(world.Rows["p:Bob"].Data.Coins, 301)
		equal(second:StatusAsync("final").Status, "Committed")
	end)

	test("session tokens must be strings or nil", function()
		local _, first = setup()
		for _, token in ipairs({ false :: any, 0, {} }) do
			throws(function()
				first:TransactionAsync("typed", keys, transfer, token)
			end)
		end
		equal(first:ReadAsync("Alice").Coins, 500)
	end)

	test("automatic and manually prepared IDs cannot cross modes", function()
		local _, first, second = setup()
		first:PrepareAsync("held", keys, transfer)
		throws(function()
			second:TransactionAsync("held", keys, transfer)
		end)
		equal(first:AbortAsync("held").Status, "Aborted")
		first:TransactionAsync("automatic", keys, transfer)
		throws(function()
			second:PrepareAsync("automatic", keys, transfer)
		end)
		throws(function()
			first:AbortAsync("automatic")
		end)
		equal(second:CommitAsync("missing"), nil)
	end)
end
