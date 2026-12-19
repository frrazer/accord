--!strict

return function(context: any)
	local test = context.Test
	local equal = context.Equal
	local throws = context.Throws
	local keys = { "Alice", "Bob" }

	local function setup()
		local world = context.Fake.New(context.Engine)
		local first = world:Server("First")
		local second = world:Server("Second")
		local alice = first:OpenAsync("Alice", { Coins = 500 })
		local bob = second:OpenAsync("Bob", { Coins = 200 })
		return world, first, second, alice, bob
	end

	local function transfer(profiles: any)
		profiles.Alice.Coins -= 100
		profiles.Bob.Coins += 100
		return true
	end

	local function balances(server: any, alice: number, bob: number)
		equal(server:ReadAsync("Alice").Coins, alice)
		equal(server:ReadAsync("Bob").Coins, bob)
	end

	test("two live owners retain their sessions", function()
		local _, first, second, alice, bob = setup()
		equal(first:TransactionAsync("trade", keys, transfer).Status, "Committed")
		balances(first, 400, 300)
		equal(first:RenewAsync(alice), true)
		equal(second:RenewAsync(bob), true)
		equal(first:OpenAsync("Bob", {}), nil)
	end)

	test("offline and same-server participants", function()
		local _, first, second, _, bob = setup()
		second:CloseAsync(bob)
		equal(first:TransactionAsync("offline", keys, transfer).Status, "Committed")
		first:OpenAsync("Bob", {})
		equal(first:TransactionAsync("local", keys, transfer).Status, "Committed")
		balances(first, 300, 400)
	end)

	test("repeated ID and notifications apply once", function()
		local _, first, second = setup()
		first:TransactionAsync("once", keys, transfer)
		second:ReceiveAsync("once", "Bob")
		second:ReceiveAsync("once", "Bob")
		local result = second:TransactionAsync("once", { "Bob", "Alice" }, function()
			error("called twice")
		end)
		equal(result.Status, "Committed")
		balances(second, 400, 300)
		throws(function()
			first:TransactionAsync("once", { "Alice" }, transfer)
		end)
	end)

	test("a dropped message is retried", function()
		local world, first = setup()
		world.Drops = 1
		equal(first:TransactionAsync("retry", keys, transfer).Status, "Committed")
		balances(first, 400, 300)
	end)

	test("a partition aborts durably and late messages cannot commit", function()
		local world, first, second = setup()
		world.Drops = 100
		equal(first:TransactionAsync("timeout", keys, transfer).Reason, "Timeout")
		second:ReceiveAsync("timeout", "Bob")
		equal(second:ResumeAsync("timeout").Status, "Aborted")
		balances(second, 500, 200)
	end)

	test("stale renew and close cannot steal a new session", function()
		local world, first, second, alice, bob = setup()
		world.Time += 61
		local third = world:Server("Third")
		local replacement = third:OpenAsync("Alice", {})
		third:OpenAsync("Bob", {})
		equal(first:RenewAsync(alice), false)
		equal(second:CloseAsync(bob), false)
		equal(third:RenewAsync(replacement), true)
		equal(first:OpenAsync("Bob", {}), nil)
	end)

	test("stale optimistic drafts conflict", function()
		local _, first, second = setup()
		local result = first:TransactionAsync("older", keys, function(profiles: any)
			second:TransactionAsync("newer", keys, transfer)
			return transfer(profiles)
		end)
		equal(result.Reason, "Conflict")
		balances(first, 400, 300)
	end)

	test("reads block during prepare and resume can replace coordinator", function()
		local world, first, second = setup()
		world.Crash = world.Writes + 2
		throws(function()
			first:TransactionAsync("resume", keys, transfer)
		end)
		local data, reason = second:ReadAsync("Alice")
		equal(data, nil)
		equal(reason, "Busy")
		equal(second:ResumeAsync("resume").Status, "Committed")
		balances(second, 400, 300)
	end)

	test("rejected and throwing callbacks discard drafts", function()
		local _, first = setup()
		equal(
			first:TransactionAsync("reject", keys, function(profiles: any)
				transfer(profiles)
				return false
			end).Reason,
			"Rejected"
		)
		throws(function()
			first:TransactionAsync("error", keys, function(profiles: any)
				transfer(profiles)
				error("stop")
			end)
		end)
		equal(first:StatusAsync("error"), nil)
		balances(first, 500, 200)
	end)

	test("unknown profiles never create a proposal", function()
		local _, first = setup()
		equal(first:TransactionAsync("missing", { "Other" }, transfer).Reason, "Missing")
		equal(first:StatusAsync("missing"), nil)
	end)

	test("invalid IDs, duplicate keys and invalid payloads are rejected", function()
		local _, first = setup()
		throws(function()
			first:TransactionAsync("", keys, transfer)
		end)
		throws(function()
			first:TransactionAsync("dup", { "Bob", "Bob" }, transfer)
		end)
		throws(function()
			first:OpenAsync("New", { Coins = math.huge })
		end)
		throws(function()
			first:OpenAsync("New", { Items = { [2] = "gap" } })
		end)
	end)

	test("read snapshots cannot mutate durable data", function()
		local _, first = setup()
		first:ReadAsync("Alice").Coins = 0
		balances(first, 500, 200)
	end)

	test("retrying an update after a competing trade preserves only the winner", function()
		local world, first, second = setup()
		world.BeforeWrite = function(key: string)
			if key == "p:Alice" then
				world.BeforeWrite = nil
				equal(second:TransactionAsync("winner", keys, transfer).Status, "Committed")
			end
		end
		equal(first:TransactionAsync("loser", keys, transfer).Status, "Aborted")
		balances(first, 400, 300)
	end)

	test("timeout wins a race with the last vote", function()
		local world, first, second = setup()
		world.BeforeWrite = function(key: string)
			if key == "t:race" and world.Writes == 6 then
				world.BeforeWrite = nil
				world.Time += 9
				equal(second:StatusAsync("race").Reason, "Timeout")
			end
		end
		equal(first:TransactionAsync("race", keys, transfer).Status, "Aborted")
		balances(first, 500, 200)
	end)

	test("a commit remains final across session replacement before cleanup", function()
		local world, first = setup()
		first:TransactionAsync("handoff", keys, transfer)
		world.Time += 61
		local replacement = world:Server("Replacement")
		replacement:OpenAsync("Alice", {})
		balances(replacement, 400, 300)
		equal(replacement:TransactionAsync("next", keys, transfer).Status, "Committed")
		balances(first, 300, 400)
	end)

	test("1000 transfers with alternating owners and duplicate deliveries conserve coins", function()
		local world, first, second, alice, bob = setup()
		for index = 1, 1000 do
			local isForward = index % 2 == 1
			local coordinator = if isForward then first else second
			local amount = if isForward then 1 else -1
			local id = "sequence_" .. index
			if index % 10 == 0 then
				world.Drops = 1
			end
			if index % 20 == 0 then
				first:RenewAsync(alice)
				second:RenewAsync(bob)
			end
			local result = coordinator:TransactionAsync(id, keys, function(profiles: any)
				profiles.Alice.Coins -= amount
				profiles.Bob.Coins += amount
				return true
			end)
			equal(result.Status, "Committed")
			second:ReceiveAsync(id, "Bob")
			balances(first, if isForward then 499 else 500, if isForward then 201 else 200)
		end
	end)

	for write = 1, 7 do
		test("lost response at durable write " .. write, function()
			local world, first, second, alice, bob = setup()
			world.Crash = world.Writes + write
			throws(function()
				first:TransactionAsync("fault", keys, transfer)
				first:RenewAsync(alice)
				second:RenewAsync(bob)
			end)
			world.Time += 61
			local replacement = world:Server("Replacement")
			replacement:OpenAsync("Alice", {})
			replacement:OpenAsync("Bob", {})
			local expected = if write < 5 then "Aborted" else "Committed"
			equal(replacement:ResumeAsync("fault").Status, expected)
			equal(replacement:TransactionAsync("fault", keys, transfer).Status, expected)
			if expected == "Committed" then
				balances(replacement, 400, 300)
			else
				balances(replacement, 500, 200)
			end
		end)
	end
end
