--!strict

return function(context: any)
	local test = context.Test
	local equal = context.Equal
	local throws = context.Throws
	local keys = { "Alice", "Bob" }

	local function setup(parallel: boolean?)
		local world = context.Fake.New(context.Engine)
		local options = { Template = { Coins = 10 }, AutoSaveSeconds = 10, ParallelTransactions = parallel }
		local store = world:Server("Main", options)
		local other = world:Server("Other", options)
		local alice = assert(store:StartSessionAsync("Alice"))
		return world, store, other, alice
	end

	local function trade(data: any)
		data.Alice.Coins -= 4
		data.Bob.Coins += 4
		return true
	end

	local function lose(world: any, run: () -> (), write: number?)
		world.Crash = world.Writes + (write or 1)
		throws(run)
		world.Crash = nil
	end

	local function loseSave(world: any, profile: any, coins: number)
		profile.Data.Coins = coins
		lose(world, function()
			profile:SaveAsync()
		end)
		equal(world.Rows["p:" .. profile.Key].Data.Coins, coins)
	end

	local function watch(profile: any)
		local result = { Reason = "" }
		profile:OnSessionEnd(function(reason: string)
			result.Reason = reason
		end)
		return result
	end

	test("a save that landed without a reply does not stop the next ones", function()
		local world, store, _, alice = setup()
		loseSave(world, alice, 12)
		alice.Data.Coins = 15
		equal(alice:SaveAsync(), true)
		equal(world.Rows["p:Alice"].Data.Coins, 15)
		equal(world.Rows["p:Alice"].Version, 2)
		alice.Data.Coins = 20
		world.Time += 10
		equal(store:AutoSaveAsync("Alice"), true)
		equal(world.Rows["p:Alice"].Data.Coins, 20)
		equal(alice:EndSessionAsync(), true)
		equal(world.Rows["p:Alice"].Version, 3)
	end)

	test("losing every reply for a while only delays the saves", function()
		local world, _, _, alice = setup()
		local isDown = true
		world.Network = function(_name: string, stage: string)
			if isDown and (stage == "Saved" or stage == "Reply") then
				error("ambiguous", 0)
			end
		end
		for coins = 11, 14 do
			alice.Data.Coins = coins
			throws(function()
				alice:SaveAsync()
			end)
			equal(world.Rows["p:Alice"].Data.Coins, coins)
		end
		isDown = false
		equal(alice:IsActive(), true)
		alice.Data.Coins = 15
		equal(alice:SaveAsync(), true)
		equal(world.Rows["p:Alice"].Data.Coins, 15)
	end)

	for _, stages in ipairs({
		{ "Saved", "Saved" },
		{ "Saved", "Commit" },
		{ "Commit", "Saved" },
		{ "Commit", "Commit" },
	}) do
		test("two failures in a row, at " .. table.concat(stages, " then "), function()
			local world, _, other, alice = setup()
			local failing = ""
			world.Network = function(_name: string, stage: string)
				if stage == failing then
					error("lost response", 0)
				end
			end
			for index, stage in ipairs(stages) do
				failing = stage
				alice.Data.Coins = 10 + index
				throws(function()
					alice:SaveAsync()
				end)
			end
			failing = ""
			alice.Data.Coins = 20
			equal(alice:EndSessionAsync(), true)
			equal(other:StartSessionAsync("Alice").Data.Coins, 20)
		end)
	end

	test("a save that lands after its call gave up is still recognised", function()
		local world, _, _, alice = setup()
		local land: any = nil
		local function delay()
			world.Late = function(run: () -> ())
				land = run
			end
			throws(function()
				alice:SaveAsync()
			end)
		end
		alice.Data.Coins = 12
		delay()
		equal(world.Rows["p:Alice"].Data.Coins, 10)
		equal(alice:RefreshAsync(true), true)
		equal(alice.Data.Coins, 10)
		land()
		equal(world.Rows["p:Alice"].Data.Coins, 12)
		equal(alice:SaveAsync(), true)
		equal(world.Rows["p:Alice"].Data.Coins, 10)
		alice.Data.Coins = 13
		delay()
		alice.Data.Coins = 14
		equal(alice:SaveAsync(), true)
		land()
		equal(world.Rows["p:Alice"].Data.Coins, 14)
		alice.Data.Coins = 15
		equal(alice:SaveAsync(), true)
		equal(world.Rows["p:Alice"].Data.Coins, 15)
	end)

	test("a draft back at its old value still replaces the landed save", function()
		local world, store, _, alice = setup()
		loseSave(world, alice, 12)
		alice.Data.Coins = 10
		world.Time += 10
		equal(store:AutoSaveAsync("Alice"), true)
		equal(alice.Data.Coins, 10)
		equal(world.Rows["p:Alice"].Data.Coins, 10)
		loseSave(world, alice, 12)
		alice.Data.Coins = 10
		equal(alice:EndSessionAsync(), true)
		equal(world.Rows["p:Alice"].Data.Coins, 10)
		equal(world.Rows["p:Alice"].Owner, nil)
	end)

	test("a refresh after a lost reply never replaces newer edits", function()
		local world, _, _, alice = setup()
		loseSave(world, alice, 12)
		equal(alice:RefreshAsync(), true)
		equal(alice.Data.Coins, 12)
		local writes = world.Writes
		equal(alice:SaveAsync(), true)
		equal(world.Writes, writes)
		loseSave(world, alice, 14)
		alice.Data.Coins = 12
		local ok, reason = alice:RefreshAsync()
		equal(ok, false)
		equal(reason, "Conflict")
		equal(alice.Data.Coins, 12)
		equal(alice:SaveAsync(), true)
		equal(world.Rows["p:Alice"].Data.Coins, 12)
		loseSave(world, alice, 16)
		alice.Data.Coins = 99
		equal(alice:RefreshAsync(true), true)
		equal(alice.Data.Coins, 16)
		equal(alice:EndSessionAsync(), true)
	end)

	test("the last save on leaving follows an earlier lost reply", function()
		local world, store, other, alice = setup()
		local ended = watch(alice)
		loseSave(world, alice, 12)
		alice.Data.Coins = 30
		store:DrainAsync(alice, true)
		equal(ended.Reason, "Closed")
		equal(other:StartSessionAsync("Alice").Data.Coins, 30)
		equal(world.Time, 100)
	end)

	test("a last save whose own reply is lost closes once", function()
		local world, store, other, alice = setup()
		local ended = watch(alice)
		alice.Data.Coins = 30
		world.Crash = world.Writes + 1
		store:DrainAsync(alice, true)
		equal(ended.Reason, "Closed")
		equal(world.Writes, 2)
		equal(other:StartSessionAsync("Alice").Data.Coins, 30)
	end)

	test("closing again after a lost reply leaves the next owner alone", function()
		local world, store, other, alice = setup()
		local ended = watch(alice)
		alice.Data.Coins = 30
		world.Crash = world.Writes + 1
		world.Sleep = function(seconds: number)
			world.Sleep = nil
			world.Time += seconds
			local replacement = other:StartSessionAsync("Alice")
			replacement.Data.Coins += 1
			equal(replacement:SaveAsync(), true)
		end
		store:DrainAsync(alice, true)
		equal(ended.Reason, "SessionLost")
		equal(world.Rows["p:Alice"].Data.Coins, 31)
		equal(other:GetSession("Alice"):EndSessionAsync(), true)
	end)

	test("edits made after a landed close are not reported as saved", function()
		local world, _, _, alice = setup()
		alice.Data.Coins = 30
		lose(world, function()
			alice:EndSessionAsync()
		end)
		alice.Data.Coins = 31
		local ok, reason = alice:EndSessionAsync()
		equal(ok, false)
		equal(reason, "SessionLost")
		equal(world.Rows["p:Alice"].Data.Coins, 30)
	end)

	test("shutdown saves every profile despite lost replies", function()
		local world, store, _, alice = setup()
		local bob = store:StartSessionAsync("Bob")
		local carol = store:StartSessionAsync("Carol")
		loseSave(world, alice, 12)
		alice.Data.Coins = 40
		bob.Data.Coins = 50
		carol.Data.Coins = 60
		local lost = {}
		world.AfterWrite = function(key: string)
			if key ~= "p:Carol" and not lost[key] then
				lost[key] = true
				error("lost response", 0)
			end
		end
		store:EndSessionsAsync()
		for key, coins in pairs({ Alice = 40, Bob = 50, Carol = 60 }) do
			equal(world.Rows["p:" .. key].Data.Coins, coins)
			equal(world.Rows["p:" .. key].Owner, nil)
			equal(store:GetSession(key), nil)
		end
	end)

	for _, parallel in ipairs({ false, true }) do
		for write = 1, 6 do
			local name = ("lost reply at write %d of a trade, parallel %s"):format(write, tostring(parallel))
			test(name, function()
				local world, store, _, alice = setup(parallel)
				local bob = store:StartSessionAsync("Bob")
				alice.Data.Coins = 12
				bob.Data.Coins = 8
				lose(world, function()
					store:TransactionAsync("trade", keys, trade, alice.Token)
				end, write)
				local result = store:TransactionAsync("trade", keys, trade, alice.Token)
				while result.Status == "Preparing" do
					world.Time += 1
					result = store:TransactionAsync("trade", keys, trade, alice.Token)
				end
				local moved = if result.Status == "Committed" then 4 else 0
				equal(alice:RefreshAsync(), true)
				equal(bob:RefreshAsync(), true)
				equal(alice.Data.Coins, 12 - moved)
				equal(bob.Data.Coins, 8 + moved)
				alice.Data.Coins += 1
				equal(alice:SaveAsync(), true)
				equal(alice:EndSessionAsync(), true)
				equal(bob:EndSessionAsync(), true)
				equal(world.Rows["p:Alice"].Data.Coins, 13 - moved)
				equal(store:ReadAsync("Bob").Coins, 8 + moved)
			end)
		end
	end

	test("a remote trade waits until a lost save is confirmed", function()
		local world, store, other, alice = setup()
		other:StartSessionAsync("Bob")
		loseSave(world, alice, 12)
		alice.Data.Coins = 10
		local early = other:TransactionAsync("early", keys, trade)
		equal(early.Status, "Aborted")
		equal(early.Reason, "Busy")
		equal(alice:SaveAsync(), true)
		equal(other:TransactionAsync("later", keys, trade).Status, "Committed")
		equal(alice:RefreshAsync(), true)
		equal(alice.Data.Coins, 6)
		equal(store:ReadAsync("Bob").Coins, 14)
	end)

	for _, look in ipairs({ "nothing", "refresh", "read", "status" }) do
		for _, isLeaving in ipairs({ false, true }) do
			local name = ("a parallel trade on top of a lost save is kept after %s, leaving %s"):format(
				look,
				tostring(isLeaving)
			)
			test(name, function()
				local world, store, other, alice = setup(true)
				local ended = watch(alice)
				other:StartSessionAsync("Bob")
				loseSave(world, alice, 12)
				equal(other:TransactionAsync("remote", keys, trade).Status, "Committed")
				if look == "refresh" then
					equal(alice:RefreshAsync(), true)
					equal(alice.Data.Coins, 8)
				elseif look == "read" then
					equal(store:ReadAsync("Alice").Coins, 8)
				elseif look == "status" then
					equal(store:StatusAsync("remote").Status, "Committed")
				end
				if isLeaving then
					store:DrainAsync(alice, true)
					equal(ended.Reason, "Closed")
					equal(world.Rows["p:Alice"].Owner, nil)
				else
					equal(alice:SaveAsync(), true)
					equal(alice.Data.Coins, 8)
				end
				equal(other:ReadAsync("Alice").Coins, 8)
			end)
		end
	end

	for _, isFinal in ipairs({ false, true }) do
		test("a trade is never taken for the lost save, finalized " .. tostring(isFinal), function()
			local world, store, other, alice = setup(true)
			other:StartSessionAsync("Bob")
			loseSave(world, alice, 12)
			equal(other:TransactionAsync("remote", keys, trade).Status, "Committed")
			if isFinal then
				equal(other:FinalizeAsync("remote"), true)
				equal(world.Rows["p:Alice"].LastUpdate, nil)
			end
			for _, coins in ipairs({ 10, 50 }) do
				alice.Data.Coins = coins
				equal(alice:RefreshAsync(), false)
				local ok, reason = alice:SaveAsync()
				equal(ok, false)
				equal(reason, "Conflict")
				equal(alice.Data.Coins, coins)
			end
			equal(alice:EndSessionAsync(), false)
			equal(store:ReadAsync("Alice").Coins, 8)
			equal(alice:RefreshAsync(true), true)
			equal(alice.Data.Coins, 8)
			equal(alice:EndSessionAsync(), true)
		end)
	end

	test("another write at the version we tried is not ours", function()
		local world, store, other, alice = setup(true)
		other:StartSessionAsync("Bob")
		world.Network = function(_name: string, stage: string)
			if stage == "Commit" then
				error("lost response", 0)
			end
		end
		alice.Data.Coins = 12
		throws(function()
			alice:SaveAsync()
		end)
		world.Network = nil
		equal(other:TransactionAsync("remote", keys, trade).Status, "Committed")
		equal(other:FinalizeAsync("remote"), true)
		equal(world.Rows["p:Alice"].Version, 1)
		local ok, reason = alice:SaveAsync()
		equal(ok, false)
		equal(reason, "Conflict")
		equal(store:ReadAsync("Alice").Coins, 6)
	end)

	for _, isFinal in ipairs({ false, true }) do
		for _, isDiscarded in ipairs({ false, true }) do
			local name = ("a save that never landed is forgotten once a trade took its version, finalized %s, discarded %s"):format(
				tostring(isFinal),
				tostring(isDiscarded)
			)
			test(name, function()
				local world, _, other, alice = setup(true)
				other:StartSessionAsync("Bob")
				world.Network = function(_name: string, stage: string)
					if stage == "Commit" then
						error("lost response", 0)
					end
				end
				alice.Data.Coins = 12
				throws(function()
					alice:SaveAsync()
				end)
				world.Network = nil
				if isDiscarded then
					equal(alice:RefreshAsync(true), true)
				else
					alice.Data.Coins = 10
				end
				equal(other:TransactionAsync("remote", keys, trade).Status, "Committed")
				if isFinal then
					equal(other:FinalizeAsync("remote"), true)
				end
				equal(alice:RefreshAsync(), true)
				equal(alice.Data.Coins, 6)
				alice.Data.Coins = 7
				equal(alice:SaveAsync(), true)
				equal(other:ReadAsync("Alice").Coins, 7)
			end)
		end
	end

	for _, isFinal in ipairs({ false, true }) do
		for _, isLeaving in ipairs({ false, true }) do
			local name = ("the next save forgets one that never landed, finalized %s, leaving %s"):format(
				tostring(isFinal),
				tostring(isLeaving)
			)
			test(name, function()
				local world, store, other, alice = setup(true)
				local ended = watch(alice)
				other:StartSessionAsync("Bob")
				world.Network = function(_name: string, stage: string)
					if stage == "Commit" then
						error("lost response", 0)
					end
				end
				alice.Data.Coins = 12
				throws(function()
					alice:SaveAsync()
				end)
				world.Network = nil
				alice.Data.Coins = 10
				equal(other:TransactionAsync("remote", keys, trade).Status, "Committed")
				if isFinal then
					equal(other:FinalizeAsync("remote"), true)
				end
				if isLeaving then
					store:DrainAsync(alice, true)
					equal(ended.Reason, "Closed")
					equal(world.Rows["p:Alice"].Owner, nil)
				else
					equal(alice:SaveAsync(), true)
					equal(alice.Data.Coins, 6)
					equal(alice:EndSessionAsync(), true)
				end
				equal(other:ReadAsync("Alice").Coins, 6)
			end)
		end
	end

	test("a save that lost a race to a trade is forgotten", function()
		local world, _, other, alice = setup(true)
		other:StartSessionAsync("Bob")
		world.BeforeWrite = function()
			world.BeforeWrite = nil
			equal(other:TransactionAsync("remote", keys, trade).Status, "Committed")
		end
		alice.Data.Coins = 12
		local ok, reason = alice:SaveAsync()
		equal(ok, false)
		equal(reason, "Conflict")
		alice.Data.Coins = 10
		equal(alice:RefreshAsync(), true)
		equal(alice.Data.Coins, 6)
		alice.Data.Coins = 7
		equal(alice:SaveAsync(), true)
		equal(other:ReadAsync("Alice").Coins, 7)
	end)

	test("our marker at a later version is not ours", function()
		local world, _, _, alice = setup()
		loseSave(world, alice, 12)
		local row = world.Rows["p:Alice"]
		row.Version += 1
		row.Data.Coins = 3
		alice.Data.Coins = 20
		local ok, reason = alice:SaveAsync()
		equal(ok, false)
		equal(reason, "Conflict")
		equal(world.Rows["p:Alice"].Data.Coins, 3)
	end)

	for _, hasSaved in ipairs({ false, true }) do
		test("a lost save cannot follow a replacement session, saved " .. tostring(hasSaved), function()
			local world, _, other, alice = setup()
			local ended = watch(alice)
			loseSave(world, alice, 12)
			world.Time += 121
			local replacement = other:StartSessionAsync("Alice")
			equal(replacement.Data.Coins, 12)
			if hasSaved then
				replacement.Data.Coins = 13
				equal(replacement:SaveAsync(), true)
			end
			alice.Data.Coins = 1000
			equal(alice:SaveAsync(), false)
			equal(ended.Reason, "SessionLost")
			equal(world.Rows["p:Alice"].Data.Coins, if hasSaved then 13 else 12)
			equal(world.Rows["p:Alice"].Owner.Token, replacement.Token)
		end)
	end

	test("a message is only acknowledged once its change is confirmed", function()
		local world, _, other, alice = setup()
		loseSave(world, alice, 12)
		alice:OnMessage(function(_id: string, data: any)
			alice.Data.Coins = data.Coins
			return true
		end)
		equal(other:MessageAsync("Alice", "reset", { Coins = 10 }), true)
		equal(#world.Rows["m:Alice"], 0)
		equal(world.Rows["p:Alice"].Data.Coins, 10)
	end)

	test("random lost, failed and late saves never strand a session or lose an edit", function()
		local counts = { Failed = 0, Late = 0, Committed = 0, Moved = 0 }
		for seed = 1, 200 do
			local randomState = seed
			local function draw(maximum: number): number
				randomState = randomState * 48271 % 2147483647
				return 1 + randomState % maximum
			end
			local world = context.Fake.New(context.Engine)
			local options = { Template = { Coins = 100 }, LeaseSeconds = 100000 }
			local home, away = world:Server("Main", options), world:Server("Other", options)
			local alice = home:StartSessionAsync("Alice")
			local bob = away:StartSessionAsync("Bob")
			local expected, paid = 100, 0
			local late: { () -> () } = {}
			local isFaulty = true
			world.Network = function(_name: string, stage: string)
				if
					isFaulty
					and (stage == "Commit" or stage == "Saved" or stage == "Reply")
					and draw(3) == 1
				then
					error(if draw(2) == 1 then "ambiguous" else "lost response", 0)
				end
			end
			for step = 1, 60 do
				local action = draw(12)
				if action <= 3 then
					expected += draw(9) - 4
					alice.Data.Coins = expected
				elseif action <= 7 then
					if draw(6) == 1 then
						world.Late = function(run: () -> ())
							table.insert(late, run)
						end
					end
					local didRun, isSaved, reason = pcall(alice.SaveAsync, alice)
					world.Late = nil
					if didRun then
						assert(isSaved, tostring(reason))
						isFaulty = false
						equal(away:ReadAsync("Alice").Coins, expected)
						isFaulty = true
					else
						counts.Failed += 1
					end
				elseif action == 8 then
					pcall(alice.RefreshAsync, alice)
				elseif action == 9 then
					local didRun, isRenewed = pcall(home.RenewAsync, home, alice.Token)
					assert(isRenewed or not didRun, "lost lease")
				elseif action == 10 then
					for _, run in ipairs(late) do
						run()
						counts.Late += 1
					end
					table.clear(late)
				elseif action == 11 then
					local id = "trade" .. step
					local didRun = pcall(away.TransactionAsync, away, id, keys, trade)
					isFaulty = false
					local result = away:ResumeAsync(id)
					while didRun and result.Status == "Preparing" do
						world.Time += 1
						result = away:ResumeAsync(id)
					end
					if result and result.Status == "Preparing" then
						world.Time += 9
						result = away:ResumeAsync(id)
					end
					if result and result.Status == "Committed" then
						counts.Committed += 1
						expected -= 4
						paid += 4
						equal(alice:RefreshAsync(), true)
					end
					equal(bob:RefreshAsync(), true)
					isFaulty = true
				else
					home:DrainAsync(alice, true)
					isFaulty = false
					equal(bob:EndSessionAsync(), true)
					home, away = away, home
					alice, bob = home:StartSessionAsync("Alice"), away:StartSessionAsync("Bob")
					isFaulty = true
					counts.Moved += 1
				end
				equal(alice.Data.Coins, expected)
			end
			isFaulty = false
			equal(alice:EndSessionAsync(), true)
			equal(away:ReadAsync("Alice").Coins, expected)
			equal(away:ReadAsync("Bob").Coins, 100 + paid)
		end
		for name, count in pairs(counts) do
			assert(count > 100, "missing coverage " .. name)
		end
	end)
end
