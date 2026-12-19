--!strict

return function(context: any, Mock: any, Monitor: any)
	local test = context.Test
	local equal = context.Equal
	local throws = context.Throws

	local function setup()
		local world = context.Fake.New(context.Engine)
		world.TrackHistory = true
		local first = world:Server("First")
		local second = world:Server("Second")
		local alice = first:StartSessionAsync("Alice", { Coins = 7 })
		return world, first, second, alice
	end

	test("mock reads and history are isolated and scoped", function()
		local function now()
			return 100
		end
		local function run(f: () -> ())
			f()
		end
		local mock = Mock.New(now, run)
		mock:UpdateAsync("p:A", function()
			return { Data = { Coins = 7 } }
		end)
		local snapshot = mock:GetAsync("p:A")
		snapshot.Data.Coins = 8
		equal(mock:GetAsync("p:A").Data.Coins, 7)
		local version = mock.ListVersions("p:A", 1)[1].Version
		mock:UpdateAsync("p:A", function()
			return snapshot
		end)
		equal(mock:GetVersionAsync("p:A", version).Data.Coins, 7)
		equal(Mock.New(now, run):GetAsync("p:A"), nil)
	end)

	test("viewing a profile cannot mutate it and edits require offline ownership", function()
		local _, _, second, alice = setup()
		local view = second:ViewAsync("Alice")
		equal(view.IsLocked, true)
		view.Data.Coins = 0
		local _, reason = second:EditOfflineAsync("Alice", view.Version, function()
			error("unexpected transform")
		end)
		equal(reason, "Locked")
		equal(alice:EndSessionAsync(), true)
		equal(second:ViewAsync("Alice").Data.Coins, 7)
	end)

	test("offline edit is version checked even when a competing writer intervenes", function()
		local _, first, second, alice = setup()
		alice:EndSessionAsync()
		local view = first:ViewAsync("Alice")
		local changed, reason = first:EditOfflineAsync("Alice", view.Version, function(data: any)
			second:EditOfflineAsync("Alice", view.Version, function(other: any)
				other.Coins = 20
				return true
			end)
			data.Coins = 0
			return true
		end)
		equal(changed, nil)
		equal(reason, "Conflict")
		equal(first:ReadAsync("Alice").Coins, 20)
	end)

	test("offline writes refuse an owner who joined during the edit", function()
		local _, first, second, alice = setup()
		alice:EndSessionAsync()
		local _, reason = first:EditOfflineAsync("Alice", 0, function(data: any)
			second:StartSessionAsync("Alice")
			data.Coins = 0
			return true
		end)
		equal(reason, "Locked")
		equal(second:ReadAsync("Alice").Coins, 7)
	end)

	test("restoration copies only the data into a new version", function()
		local world, first, _, alice = setup()
		local backup = first:ListVersionsAsync("Alice", 1)[1]
		alice.Data.Coins = 5
		alice:EndSessionAsync()
		local _, stale = first:RestoreVersionAsync("Alice", backup.Version, 0)
		equal(stale, "Conflict")
		world.Lost = 1
		local result = first:RestoreVersionAsync("Alice", backup.Version, 1)
		equal(result.Data.Coins, 7)
		equal(result.Version, 2)
		equal(world.Rows["p:Alice"].Owner, nil)
		equal(#first:ListVersionsAsync("Alice", 2), 2)
		throws(function()
			first:ListVersionsAsync("Alice", 0)
		end)
	end)

	test("history refuses incomplete transaction snapshots and old schemas", function()
		local world, first = setup()
		first:StartSessionAsync("Bob", { Coins = 5 })
		local result = first:PrepareAsync("offer", { "Alice", "Bob" }, function()
			return true
		end)
		equal(result.Status, "Prepared")
		local _, pending = first:ReadVersionAsync("Alice", first:ListVersionsAsync("Alice")[1].Version)
		equal(pending, "PendingVersion")
		local updated = world:Server("New", { Migrations = { function() end } })
		local _, reason = updated:ReadVersionAsync("Alice", "1")
		equal(reason, "MigrationRequired")
	end)

	test("offline messages survive dropped notifications until durable acknowledgement", function()
		local world, first, second, alice = setup()
		alice:EndSessionAsync()
		equal(second:MessageAsync("Alice", "gift", { Amount = 5 }), true)
		equal(second:MessageAsync("Alice", "gift", { Amount = 5 }), true)
		local _, reason = second:MessageAsync("Alice", "gift", { Amount = 7 })
		equal(reason, "Conflict")
		local profile = first:StartSessionAsync("Alice")
		local calls = 0
		local disconnect = profile:OnMessage(function(id: string, payload: any)
			equal(id, "gift")
			calls += 1
			if calls == 1 then
				return false
			end
			profile.Data.Coins += payload.Amount
			return true
		end)
		first:ProcessMessagesAsync("Alice")
		equal(#world.Rows["m:Alice"], 1)
		first:ProcessMessagesAsync("Alice")
		equal(#world.Rows["m:Alice"], 0)
		equal(world.Rows["p:Alice"].Data.Coins, 12)
		disconnect()
		second:MessageAsync("Alice", "other", {})
		equal(calls, 2)
	end)

	test("online delivery uses the stored message and retries a failed callback", function()
		local world, first, second, alice = setup()
		local calls = 0
		alice:OnMessage(function(id: string, data: any)
			calls += 1
			equal(id, "notify")
			equal(data.Kind, "Update")
			data.Kind = "Changed"
			if calls == 1 then
				error("callback failed")
			end
			return true
		end)
		equal(second:MessageAsync("Alice", "notify", { Kind = "Update" }), true)
		equal(calls, 1)
		first:ProcessMessagesAsync("Alice")
		equal(calls, 2)
		equal(#world.Rows["m:Alice"], 0)
	end)

	test("message delivery never acknowledges after session takeover", function()
		local world, _, second, alice = setup()
		alice:OnMessage(function()
			world.Time += 61
			second:StartSessionAsync("Alice")
			return true
		end)
		second:MessageAsync("Alice", "test", {})
		equal(#world.Rows["m:Alice"], 1)
	end)

	test("message queues enforce bounds and reject invalid data", function()
		local _, _, second = setup()
		for i = 1, 32 do
			equal(second:MessageAsync("Alice", tostring(i), {}), true)
		end
		local _, reason = second:MessageAsync("Alice", "more", {})
		equal(reason, "Full")
		throws(function()
			second:MessageAsync("Alice", "bad", { Value = math.huge })
		end)
		throws(function()
			second:MessageAsync("Alice", "oversize", { Text = string.rep("A", 16384) })
		end)
		throws(function()
			second:MessageAsync("Alice", "meta", setmetatable({}, { __metatable = false }))
		end)
	end)

	test("receipt maintenance finds expired work after restart and keeps permanent IDs", function()
		local world, first, _, alice = setup()
		local id = first:NewId(90)
		local function add(data: any)
			data.Alice.Coins += 1
			return true
		end
		equal(first:TransactionAsync(id, { "Alice" }, add).Status, "Committed")
		equal(first:TransactionAsync("permanent", { "Alice" }, add).Status, "Committed")
		equal(first:CleanupAsync(), 0)
		alice:EndSessionAsync()
		world.Time += 151
		local recovery = world:Server("Recovery")
		equal(recovery:CleanupAsync(), 1)
		equal(world.Rows["t:" .. id], nil)
		equal(recovery:StatusAsync("permanent").Status, "Committed")
		equal(recovery:TransactionAsync(id, { "Alice" }, add).Reason, "Expired")
		equal(recovery:ReadAsync("Alice").Coins, 9)
	end)

	test("receipt maintenance never invalidates a live managed draft", function()
		local world, first, _, alice = setup()
		local id = first:NewId(90)
		first:TransactionAsync(id, { "Alice" }, function()
			return true
		end)
		for _ = 1, 4 do
			world.Time += 40
			equal(first:RenewAsync(alice.Token), true)
		end
		alice.Data.Coins = 11
		equal(first:CleanupAsync(), 0)
		equal(alice:SaveAsync(), true)
		equal(alice:EndSessionAsync(), true)
		equal(first:CleanupAsync(), 1)
	end)

	test("health recovers when the failed operation succeeds again", function()
		local events = {}
		local stop = Monitor.OnHealthChanged(function(name: string, health: string, operation: string)
			table.insert(events, name .. health .. operation)
		end)
		local errors = 0
		local disconnect = Monitor.OnError(function()
			errors += 1
		end)
		local world = context.Fake.New(context.Engine)
		local report, health = Monitor.New("Data", function(run: () -> ())
			run()
		end)
		world.Report = report
		local server = world:Server("A", { BudgetWaitSeconds = 0 })
		world.Budget = function()
			return false
		end
		throws(function()
			server:ReadAsync("Alice")
		end)
		equal(health(), "Degraded")
		world.Budget = nil
		server:ReadAsync("Alice")
		equal(health(), "Healthy")
		stop()
		disconnect()
		equal(events[1], "DataDegradedRead")
		equal(events[2], "DataHealthyRead")
		equal(errors, 1)
	end)
end
