--!strict

return function(context: any)
	local test = context.Test
	local equal = context.Equal
	local throws = context.Throws

	local function setup(parallel: boolean?)
		local world = context.Fake.New(context.Engine)
		local options = {
			Template = { Coins = 10, Settings = { Sound = true }, Items = {} },
			AutoSaveSeconds = 10,
			ParallelTransactions = parallel,
		}
		local store = world:Server("Main", options)
		local profile = assert(store:StartSessionAsync("Alice"))
		return world, store, profile, options
	end

	local function trade(data: any)
		data.Alice.Coins -= 4
		data.Bob.Coins += 4
		return true
	end

	test("profiles isolate defaults and reconcile missing nested keys", function()
		local world, store, alice, options = setup()
		alice.Data.Settings.Sound = false
		table.insert(alice.Data.Items, "Sword")
		alice.Data.Coins = nil
		options.Template.Coins = 200
		alice:Reconcile()
		equal(alice.Data.Coins, 10)
		equal(alice.Data.Settings.Sound, false)
		equal(#store:StartSessionAsync("Bob").Data.Items, 0)
		equal(world.Rows["p:Alice"].Data.Settings.Sound, true)
		equal(alice:EndSessionAsync(), true)
		local reopened = store:StartSessionAsync("Alice", { Settings = { Sound = true, Music = true } })
		reopened:Reconcile()
		equal(reopened.Data.Settings.Sound, false)
		equal(reopened.Data.Settings.Music, true)
		equal(reopened.Data.Items[1], "Sword")
	end)

	test("autosave waits for its interval and skips unchanged writes", function()
		local world, store, profile = setup()
		profile.Data.Coins += 5
		world.Time += 9
		store:AutoSaveAsync("Alice")
		equal(world.Rows["p:Alice"].Data.Coins, 10)
		world.Time += 1
		equal(store:AutoSaveAsync("Alice"), true)
		equal(world.Rows["p:Alice"].Data.Coins, 15)
		world.Time += 10
		store:AutoSaveAsync("Alice")
		equal(world.Writes, 2)
		throws(function()
			world:Server("Invalid", { AutoSaveSeconds = 0 })
		end)
	end)

	test("edits during a yielding save remain dirty for the next save", function()
		local world, _, profile = setup()
		profile.Data.Coins = 20
		world.BeforeWrite = function()
			world.BeforeWrite = nil
			profile.Data.Coins = 21
			local ok, reason = profile:EndSessionAsync()
			equal(ok, false)
			equal(reason, "Busy")
		end
		equal(profile:SaveAsync(), true)
		equal(world.Rows["p:Alice"].Data.Coins, 20)
		equal(profile.Data.Coins, 21)
		equal(profile:SaveAsync(), true)
		equal(world.Rows["p:Alice"].Data.Coins, 21)
	end)

	test("failed autosave can retry and a lost reply cannot double apply", function()
		local world, store, profile = setup()
		profile.Data.Coins += 8
		world.Time += 10
		world.Budget = function()
			return false
		end
		throws(function()
			store:AutoSaveAsync("Alice")
		end)
		equal(profile:IsActive(), true)
		world.Budget = nil
		world.Lost = 1
		equal(store:AutoSaveAsync("Alice"), true)
		equal(world.Rows["p:Alice"].Version, 1)
		equal(store:ReadAsync("Alice").Coins, 18)
	end)

	test("ending a session saves and releases in one urgent write", function()
		local world, store, profile = setup()
		local events = {}
		profile:OnSessionEnd(function(reason: string)
			table.insert(events, reason)
		end)
		local disconnect = profile:OnSessionEnd(function()
			table.insert(events, "unexpected")
		end)
		disconnect()
		profile.Data.Coins = 19
		world.Budget = function(_write: boolean, reserve: number)
			return reserve == 0
		end
		equal(store:CloseAsync(profile.Token), true)
		equal(world.Writes, 2)
		equal(world.Rows["p:Alice"].Owner, nil)
		equal(world.Rows["p:Alice"].Data.Coins, 19)
		equal(store:GetSession("Alice"), nil)
		equal(profile:IsActive(), false)
		equal(profile:SaveAsync(), false)
		equal(events[1], "Closed")
		equal(#events, 1)
	end)

	test("lost ownership ends once and cannot overwrite the new session", function()
		local world, store, profile = setup()
		local events = {}
		profile:OnSessionEnd(function(reason: string)
			table.insert(events, reason)
		end)
		profile.Data.Coins = 1000
		world.Time += 121
		equal(profile:IsActive(), false)
		local replacement = world:Server("Other"):StartSessionAsync("Alice")
		equal(store:RenewAsync(profile.Token), false)
		equal(profile:EndSessionAsync(), false)
		equal(profile:SaveAsync(), false)
		equal(events[1], "SessionLost")
		equal(#events, 1)
		equal(replacement.Data.Coins, 10)
	end)

	test("shutdown drains managed profiles and leaves raw tokens alone", function()
		local world, store, alice = setup()
		local bob = store:StartSessionAsync("Bob")
		local token = store:OpenAsync("Other", {})
		alice.Data.Coins = 12
		bob.Data.Coins = 50
		store:EndSessionsAsync()
		equal(world.Rows["p:Alice"].Data.Coins, 12)
		equal(world.Rows["p:Bob"].Data.Coins, 50)
		equal(bob:IsActive(), false)
		equal(alice:IsActive(), false)
		equal(store:CloseAsync(token), true)
	end)

	test("save listeners run before every save and persist final edits", function()
		local world, _, profile = setup()
		local calls = {}
		local disconnect = profile:OnSave(function(closing)
			table.insert(calls, closing)
			profile.Data.Coins += 1
		end)
		profile:OnSave(function()
			error("ignored")
		end)
		equal(profile:SaveAsync(), true)
		equal(world.Rows["p:Alice"].Data.Coins, 11)
		equal(profile:EndSessionAsync(), true)
		equal(world.Rows["p:Alice"].Data.Coins, 12)
		equal(#calls, 2)
		equal(calls[1], false)
		equal(calls[2], true)
		disconnect()
	end)

	for _, parallel in ipairs({ false, true }) do
		for _, action in ipairs({ "save", "refresh", "leave", "edit" }) do
			local name = ("hook edits during a trade do not block %s, parallel %s"):format(
				action,
				tostring(parallel)
			)
			test(name, function()
				local world = context.Fake.New(context.Engine)
				local options = { Template = { Coins = 10 }, ParallelTransactions = parallel }
				local store, other = world:Server("Main", options), world:Server("Other", options)
				local profile = store:StartSessionAsync("Alice")
				other:StartSessionAsync("Bob")
				local count, ended = 0, ""
				profile:OnSave(function()
					count += 1
					profile.Data.Saves = count
				end)
				profile:OnSessionEnd(function(reason: string)
					ended = reason
				end)
				local hasOverlapped = false
				world.AfterWrite = function(key: string)
					if key == "p:Alice" and world.Rows[key].Pending and not hasOverlapped then
						hasOverlapped = true
						local ok, reason = profile:SaveAsync()
						equal(ok, false)
						equal(reason, "Busy")
					end
				end
				equal(other:TransactionAsync("trade", { "Alice", "Bob" }, trade).Status, "Committed")
				equal(hasOverlapped, true)
				if action == "edit" then
					profile.Data.Coins = 50
					local ok, reason = profile:SaveAsync()
					equal(ok, false)
					equal(reason, "Conflict")
					equal(profile.Data.Coins, 50)
					return
				elseif action == "save" then
					equal(profile:SaveAsync(), true)
					equal(profile.Data.Saves, count)
				elseif action == "refresh" then
					equal(profile:RefreshAsync(), true)
				end
				store:DrainAsync(profile, true)
				equal(ended, "Closed")
				equal(world.Rows["p:Alice"].Owner, nil)
				local saved = other:ReadAsync("Alice")
				equal(saved.Saves, count)
				equal(saved.Coins + other:ReadAsync("Bob").Coins, 20)
				assert(saved.Coins ~= 10, "trade was overwritten")
			end)
		end
	end

	test("refresh listeners run only when committed data replaces the draft", function()
		local world, store, alice = setup()
		local second = world:Server("Other")
		second:StartSessionAsync("Bob", { Coins = 10 })
		local seen = {}
		local disconnect = alice:OnRefresh(function()
			table.insert(seen, alice.Data.Coins)
		end)
		equal(alice:RefreshAsync(), true)
		equal(#seen, 0)
		equal(second:TransactionAsync("ok", { "Alice", "Bob" }, trade).Status, "Committed")
		equal(alice:RefreshAsync(), true)
		equal(#seen, 1)
		equal(seen[1], 6)
		disconnect()
		equal(store:TransactionAsync("again", { "Alice", "Bob" }, trade).Status, "Committed")
		equal(alice.Data.Coins, 2)
		equal(#seen, 1)
	end)

	for _, parallel in ipairs({ false, true }) do
		test("local trades flush edits and refresh managed data, parallel " .. tostring(parallel), function()
			local world, store, alice = setup(parallel)
			local bob = store:StartSessionAsync("Bob")
			local data = alice.Data
			alice.Data.Coins += 5
			local result = store:TransactionAsync("trade", { "Alice", "Bob" }, trade, alice.Token)
			equal(result.Status, "Committed")
			equal(data.Coins, 11)
			equal(bob.Data.Coins, 14)
			equal(store:TransactionAsync("trade", { "Alice", "Bob" }, trade).Status, "Committed")
			equal(alice.Data.Coins, 11)
			alice.Data.Coins += 1
			equal(alice:EndSessionAsync(), true)
			equal(world.Rows["p:Alice"].Data.Coins, 12)
		end)
	end

	test("prepared trades refresh on commit and block unsaved overwrites", function()
		local _, store, alice = setup()
		local bob = store:StartSessionAsync("Bob")
		equal(store:PrepareAsync("offer", { "Alice", "Bob" }, trade).Status, "Prepared")
		equal(alice.Data.Coins, 10)
		equal(store:CommitAsync("offer").Status, "Committed")
		equal(alice.Data.Coins, 6)
		equal(bob.Data.Coins, 14)
	end)

	test("standard remote trades respect a dirty owner and refresh a clean one", function()
		local world, store, alice = setup()
		local second = world:Server("Other")
		second:StartSessionAsync("Bob", { Coins = 10 })
		alice.Data.Coins = 12
		equal(second:TransactionAsync("busy", { "Alice", "Bob" }, trade).Status, "Aborted")
		equal(alice:SaveAsync(), true)
		equal(second:TransactionAsync("ok", { "Alice", "Bob" }, trade).Status, "Committed")
		equal(store:ReadAsync("Alice").Coins, 8)
		equal(alice:RefreshAsync(), true)
		equal(alice.Data.Coins, 8)
	end)

	test("a stale parallel autosave never undoes a remote commit", function()
		local world, store, alice, options = setup(true)
		local second = world:Server("Other", options)
		second:StartSessionAsync("Bob")
		alice.Data.Coins = 20
		equal(second:TransactionAsync("remote", { "Alice", "Bob" }, trade).Status, "Committed")
		local ok, reason = alice:SaveAsync()
		equal(ok, false)
		equal(reason, "Conflict")
		equal(alice:EndSessionAsync(), false)
		equal(alice:IsActive(), true)
		equal(store:ReadAsync("Alice").Coins, 6)
		equal(alice:RefreshAsync(), false)
		equal(alice.Data.Coins, 20)
		equal(alice:RefreshAsync(true), true)
		equal(alice.Data.Coins, 6)
		equal(alice:EndSessionAsync(), true)
	end)

	test("early remote voters follow the final decision in the background", function()
		local world = context.Fake.New(context.Engine)
		local queue = {}
		world.Defer = function(run: () -> ())
			table.insert(queue, run)
		end
		local first = world:Server("First")
		local alice = first:StartSessionAsync("Alice", { Coins = 10 })
		local second = world:Server("Second")
		second:StartSessionAsync("Bob", { Coins = 10 })
		equal(second:TransactionAsync("remote", { "Alice", "Bob" }, trade).Status, "Committed")
		equal(#queue, 1)
		queue[1]()
		equal(alice.Data.Coins, 6)
	end)

	test("departing players drop a conflicted lease without reverting a trade", function()
		local world, store, alice, options = setup(true)
		local other = world:Server("Other", options)
		other:StartSessionAsync("Bob")
		local ended = ""
		alice:OnSessionEnd(function(reason: string)
			ended = reason
		end)
		equal(other:TransactionAsync("remote", { "Alice", "Bob" }, trade).Status, "Committed")
		alice.Data.Coins += 1
		throws(function()
			store:DrainAsync(alice, true)
		end)
		equal(ended, "SaveFailed")
		equal(alice:IsActive(), false)
		equal(store:RenewAsync(alice.Token), false)
		world.Time += 121
		equal(other:StartSessionAsync("Alice").Data.Coins, 6)
	end)

	test("managed sessions reject mixed writes and validate saves", function()
		local world, store, alice = setup()
		local data, reason = store:UpdateAsync(alice.Token, function()
			return true
		end)
		equal(data, nil)
		equal(reason, "ManagedSession")
		equal(store:OpenAsync("Alice", {}), nil)
		alice.Data.Bad = math.huge
		throws(function()
			alice:SaveAsync()
		end)
		equal(world.Writes, 1)
		alice.Data.Bad = nil
		alice.Data.Coins = 7
		equal(alice:SaveAsync(), true)
		equal(world.Rows["p:Alice"].Data.Coins, 7)
	end)

	test("lease renewal keeps a managed session active beyond the initial expiry", function()
		local world, store, alice = setup()
		world.Time += 70
		equal(store:RenewAsync(alice.Token), true)
		world.Time += 65
		equal(alice:IsActive(), true)
		alice.Data.Coins += 2
		equal(alice:SaveAsync(), true)
	end)
end
