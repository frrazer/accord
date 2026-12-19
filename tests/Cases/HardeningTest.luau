--!strict

local Simulation = require("../Simulation")

return function(context: any)
	local test = context.Test
	local equal = context.Equal
	local throws = context.Throws
	local function setup()
		local world = context.Fake.New(context.Engine)
		local first = world:Server("First")
		local second = world:Server("Second")
		local token = first:OpenAsync("A", { Coins = 500 })
		return world, first, second, token
	end
	local function transfer(profiles: any)
		profiles.A.Coins -= 1
		profiles.B.Coins += 1
		return true
	end
	local function increment(profile: any)
		profile.Coins += 1
		return true
	end
	local function costs(world: any, reads: number, writes: number, messages: number)
		equal(world.Reads, reads)
		equal(world.Updates, writes)
		equal(world.Sends, messages)
	end

	test("one call updates an owned profile including readback", function()
		local world, first, _, token = setup()
		world.Updates = 0
		equal(first:UpdateAsync(token, increment).Coins, 501)
		equal(first:ReadAsync("A").Coins, 501)
		costs(world, 0, 1, 0)
	end)

	test("five calls per two-profile local trade across consecutive operations", function()
		local world, first = setup()
		first:OpenAsync("B", { Coins = 200 })
		world.Updates = 0
		for index = 1, 10 do
			equal(first:TransactionAsync("local" .. index, { "A", "B" }, transfer).Status, "Committed")
			equal(first:ReadAsync("A").Coins, 500 - index)
			equal(first:ReadAsync("B").Coins, 200 + index)
			costs(world, index, 4 * index, 0)
		end
	end)

	test("nine calls across two owners with readback and no added cleanup requests", function()
		local world, first, second = setup()
		second:OpenAsync("B", { Coins = 200 })
		world.Updates = 0
		for index = 1, 10 do
			equal(first:TransactionAsync("remote" .. index, { "A", "B" }, transfer).Status, "Committed")
			equal(first:ReadAsync("A").Coins, 500 - index)
			equal(second:ReadAsync("B").Coins, 200 + index)
			costs(world, 4 * index, 5 * index, index)
		end
	end)

	test("a lost acknowledgement is retried with one stable change marker", function()
		local world, first, _, token = setup()
		world.Lost = 1
		equal(first:UpdateAsync(token, increment).Coins, 501)
		equal(world.Waits, 1)
		equal(first:ReadAsync("A").Coins, 501)
	end)

	test("orphaned opens recover through a caller retry", function()
		local world, first, second = setup()
		world.Crash = world.Writes + 1
		throws(function()
			first:OpenAsync("B", { Coins = 200 })
		end)
		equal(second:OpenAsync("B", {}), nil)
		local token = first:OpenAsync("B", {})
		equal(first:RenewAsync(token), true)
		equal(first:ReadAsync("B").Coins, 200)
	end)

	test("budget exhaustion waits without attempting a platform request", function()
		local world, first, _, token = setup()
		world.Budget = function(_isWrite: boolean)
			return false
		end
		throws(function()
			first:UpdateAsync(token, increment)
		end)
		equal(world.Waits, 20)
		equal(world.Updates, 1)
		world.Budget = nil
		equal(first:ReadAsync("A").Coins, 500)
	end)

	test("a short budget gap delays a request instead of failing it", function()
		local world, first, _, token = setup()
		local checks = 0
		world.Budget = function(_isWrite: boolean, _reserve: number)
			checks += 1
			return checks > 3
		end
		equal(first:UpdateAsync(token, increment).Coins, 501)
		equal(world.Waits, 3)
	end)

	test("sessions use the reserved budget while ordinary requests wait", function()
		local world, first, _, token = setup()
		world.Budget = function(_isWrite: boolean, reserve: number)
			return reserve == 0
		end
		throws(function()
			first:UpdateAsync(token, increment)
		end)
		world.Time += 40
		equal(first:RenewAsync(token), true)
		world.Time += 40
		equal(first:RenewAsync(token), true)
		local second = first:OpenAsync("B", { Coins = 1 })
		assert(second, "urgent open failed")
		equal(first:CloseAsync(second), true)
		world.Budget = nil
		equal(first:UpdateAsync(token, increment).Coins, 501)
	end)

	test("a takeover during the callback fences the old server", function()
		local world, first, second, token = setup()
		second:OpenAsync("B", { Coins = 200 })
		local result = first:TransactionAsync("stale", { "A", "B" }, function(profiles: any)
			world.Time += 61
			assert(second:OpenAsync("A", {}), "takeover failed")
			equal(first:RenewAsync(token), false)
			return transfer(profiles)
		end, token)
		equal(result.Reason, "SessionLost")
		equal(second:ReadAsync("A").Coins, 500)
		equal(first:TransactionAsync("later", { "A", "B" }, transfer, token).Reason, "SessionLost")
	end)

	test("a concurrent transfer never reaches the callback as a torn snapshot", function()
		local world, first, second = setup()
		second:OpenAsync("B", { Coins = 200 })
		local reader = world:Server("Reader")
		world.AfterGet = function(key: string)
			if key == "p:A" then
				world.AfterGet = nil
				equal(first:TransactionAsync("other", { "A", "B" }, transfer).Status, "Committed")
			end
		end
		local result = reader:TransactionAsync("torn", { "A", "B" }, function()
			error("inconsistent snapshot reached the callback")
		end)
		equal(result.Reason, "Conflict")
	end)

	test("migrations apply once and a failed migration preserves prior data", function()
		local world, first, _, token = setup()
		first:CloseAsync(token)
		local broken = world:Server("Broken", {
			Migrations = {
				function(profile: any)
					profile.Coins = 0
					error("migration failed")
				end,
			},
		})
		throws(function()
			broken:OpenAsync("A", {})
		end)
		local updated = world:Server(
			"Updated",
			{ Migrations = {
				function(profile: any)
					profile.Coins += 5
				end,
			} }
		)
		local current = updated:OpenAsync("A", {})
		equal(updated:ReadAsync("A").Coins, 505)
		updated:CloseAsync(current)
		updated:OpenAsync("A", {})
		equal(updated:ReadAsync("A").Coins, 505)
		local _, reason = first:ReadAsync("A")
		equal(reason, "MigrationRequired")
	end)

	test("terminal receipts discard profile payloads and survive cache eviction", function()
		local world, first = setup()
		first:OpenAsync("B", { Coins = 200 })
		for index = 1, 520 do
			first:TransactionAsync("receipt" .. index, { "A", "B" }, transfer)
		end
		equal(next(world.Rows["t:receipt1"].Plan), nil)
		equal(
			first:TransactionAsync("receipt1", { "A", "B" }, function()
				error("replayed")
			end).Status,
			"Committed"
		)
		equal(first:ReadAsync("B").Coins, 720)
	end)

	test("reverse ownership needs one additional decision read", function()
		local world, first, second = setup()
		second:OpenAsync("B", { Coins = 200 })
		world.Updates = 0
		equal(second:TransactionAsync("reverse", { "A", "B" }, transfer).Status, "Committed")
		equal(first:ReadAsync("A").Coins, 499)
		equal(second:ReadAsync("B").Coins, 201)
		costs(world, 5, 5, 1)
	end)

	test("dropping the first notification adds a read and one resend", function()
		local world, first, second = setup()
		second:OpenAsync("B", { Coins = 200 })
		world.Updates = 0
		world.Drops = 1
		equal(first:TransactionAsync("repeat", { "A", "B" }, transfer).Status, "Committed")
		equal(first:ReadAsync("A").Coins, 499)
		equal(second:ReadAsync("B").Coins, 201)
		costs(world, 5, 5, 2)
	end)

	test("expired receipts cannot be replayed after safe collection", function()
		local world, first, second = setup()
		second:OpenAsync("B", { Coins = 200 })
		local id = first:NewId(120)
		equal(first:TransactionAsync(id, { "A", "B" }, transfer).Status, "Committed")
		equal(first:CollectAsync(id), false)
		world.Time += 181
		local recovery = world:Server("Recovery")
		equal(recovery:CollectAsync(id), true)
		equal(world.Rows["t:" .. id], nil)
		equal(recovery:TransactionAsync(id, { "A", "B" }, transfer).Reason, "Expired")
		equal(recovery:ReadAsync("A").Coins, 499)
		equal(recovery:ReadAsync("B").Coins, 201)
		equal(recovery:CollectAsync("permanent"), false)
	end)

	test("collection never removes a receipt needed by an active remote owner", function()
		local world, first, second = setup()
		second:OpenAsync("B", { Coins = 200 })
		local id = first:NewId(120)
		first:TransactionAsync(id, { "A", "B" }, transfer)
		world.Time += 180
		second:OpenAsync("B", {})
		equal(first:CollectAsync(id), false)
		equal(first:StatusAsync(id).Status, "Committed")
		equal(second:ReadAsync("B").Coins, 201)
	end)

	test("identical simulator seeds reproduce decisions and network faults", function()
		local first = Simulation.Run(context.Engine, context.Fake, 101, 30)
		local second = Simulation.Run(context.Engine, context.Fake, 101, 30)
		for name, count in pairs(first) do
			equal(second[name], count)
		end
		assert(
			first.Crashes > 0 and first.Reordered > 0 and first.Lost > 0 and first.Committed > 0,
			"missing coverage"
		)
	end)
end
