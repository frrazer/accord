--!strict

return function(context: any)
	local test = context.Test
	local equal = context.Equal
	local throws = context.Throws

	local function setup(timeout: number?)
		local world = context.Fake.New(context.Engine)
		local first = world:Server("First", { LeaseSeconds = 20 })
		local second = world:Server("Second", { LeaseSeconds = 20, AcquireTimeoutSeconds = timeout })
		return world, first, second
	end

	test("a server hop drains the old draft before claiming the lock", function()
		local world, first, second = setup()
		local left = false
		local profile = first:StartSessionAsync("User_42", { Coins = 10 }, function()
			return if left then "PlayerLeft" else nil
		end)
		profile.Data.Coins = 25
		left = true
		local nextProfile = second:StartSessionAsync("User_42")
		equal(nextProfile.Data.Coins, 25)
		equal(world.ReleaseRequests, 1)
		equal(profile:IsActive(), false)
		equal(world.Rows["p:User_42"].Owner.Token, nextProfile.Token)
		equal(first:RenewAsync(profile.Token), false)
	end)

	test("the owner ignores release requests for a connected player", function()
		local world, first, second = setup(4)
		local profile = first:StartSessionAsync("User_42", {}, function()
			return nil
		end)
		local nextProfile, reason = second:StartSessionAsync("User_42")
		equal(nextProfile, nil)
		equal(reason, "Timeout")
		equal(world.Time, 104)
		equal(world.ReleaseRequests, 1)
		equal(world.Writes, 1)
		equal(profile:IsActive(), true)
		equal(profile:EndSessionAsync(), true)
		equal(second:StartSessionAsync("User_42"):IsActive(), true)
	end)

	test("delayed release messages cannot close a later session or a shared profile", function()
		local _, first = setup()
		local old = first:StartSessionAsync("User_42")
		first:RequestReleaseAsync(old.Key, old.Token)
		equal(old:IsActive(), true)
		old:EndSessionAsync()
		local left = false
		local current = first:StartSessionAsync("User_42", {}, function()
			return if left then "PlayerLeft" else nil
		end)
		left = true
		first:RequestReleaseAsync(old.Key, old.Token)
		equal(current:IsActive(), true)
		first:RequestReleaseAsync(current.Key, current.Token)
		first:RequestReleaseAsync(current.Key, current.Token)
		equal(current:IsActive(), false)
	end)

	test("crashed owner recovery waits for lease expiry despite messaging failures", function()
		local world, first, second = setup()
		local old = first:StartSessionAsync("User_42", { Coins = 10 })
		world.Servers.First = nil
		world.RequestRelease = function()
			error("messaging unavailable")
		end
		local new = second:StartSessionAsync("User_42")
		equal(world.Time, 120)
		equal(world.ReleaseRequests, 2)
		equal(new.Data.Coins, 10)
		equal(old:SaveAsync(), false)
		equal(world.Rows["p:User_42"].Owner.Token, new.Token)
	end)

	test("player departure cancels a waiting claim before another update", function()
		local world, first, second = setup()
		local profile = first:StartSessionAsync("User_42")
		local nextProfile, reason = second:StartSessionAsync("User_42", nil, function()
			return if world.Time > 100 then "PlayerLeft" else nil
		end)
		equal(nextProfile, nil)
		equal(reason, "PlayerLeft")
		equal(world.Updates, 2)
		equal(world.Time, 100.25)
		equal(profile:IsActive(), true)
	end)

	test("departure while an open is returning releases the late claim", function()
		local world, first, second = setup()
		local left = false
		world.AfterWrite = function()
			left = true
		end
		local profile, reason = first:StartSessionAsync("User_42", nil, function()
			return if left then "PlayerLeft" else nil
		end)
		equal(reason, "PlayerLeft")
		equal(profile, nil)
		equal(first:GetSession("User_42"), nil)
		equal(world.Rows["p:User_42"].Owner, nil)
		equal(second:StartSessionAsync("User_42"):IsActive(), true)
	end)

	test("lock acquisition stops waiting for budget at its deadline", function()
		local world, _, second = setup(1)
		world.Budget = function()
			return false
		end
		local profile, reason = second:StartSessionAsync("Alice")
		equal(reason, "Timeout")
		equal(profile, nil)
		equal(world.Time, 101)
		equal(world.Updates, 0)
		world.Budget = nil
		equal(second:StartSessionAsync("Alice"):IsActive(), true)
	end)

	test("a closing store cancels an in-flight acquisition before writing", function()
		local world, first = setup()
		local closed = false
		world.Network = function()
			closed = true
		end
		local profile, reason = first:StartSessionAsync("Test", nil, function()
			return if closed then "Closed" else nil
		end)
		equal(reason, "Closed")
		equal(profile, nil)
		equal(world.Writes, 0)
	end)

	test("disabled waiting and raw opens still return immediately", function()
		local world, first, second = setup(0)
		first:OpenAsync("Alice", {})
		local _, reason = second:StartSessionAsync("Alice")
		equal(reason, "Locked")
		local _, rawReason = second:OpenAsync("Alice", {})
		equal(rawReason, "Locked")
		equal(world.Waits, 0)
		equal(world.ReleaseRequests, 0)
		throws(function()
			world:Server("Invalid", { AcquireTimeoutSeconds = -1 })
		end)
	end)

	test("only one local claim can wait for a given key", function()
		local world, first, second = setup()
		local profile = first:StartSessionAsync("Alice")
		world.RequestRelease = function()
			local _, reason = second:StartSessionAsync("Alice")
			equal(reason, "Locked")
			profile:EndSessionAsync()
		end
		equal(second:StartSessionAsync("Alice"):IsActive(), true)
		equal(world.Time, 101)
		equal(world.Writes, 3)
	end)

	test("a pending transaction must resolve before automatic takeover", function()
		local world, first, second = setup()
		local alice = first:StartSessionAsync("Alice", { Coins = 1 })
		local bob = first:StartSessionAsync("Bob", { Coins = 1 })
		local result = first:PrepareAsync("trade", { "Alice", "Bob" }, function(data: any)
			data.Alice.Coins = 0
			data.Bob.Coins = 2
			return true
		end)
		equal(result.Status, "Prepared")
		equal(alice:EndSessionAsync(), true)
		equal(bob:EndSessionAsync(), true)
		world.Sleep = function(seconds: number)
			world.Time += seconds
			if world.Time == 101 then
				equal(first:CommitAsync("trade").Status, "Committed")
			end
		end
		equal(second:StartSessionAsync("Bob").Data.Coins, 2)
		equal(world.Time, 101)
	end)
end
