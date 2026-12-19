--!strict

local Simulation = {}
local keys = { "A", "B", "C", "D" }

local function checkBalances(world: any, expected: any)
	local total = 0
	local items = {}
	for _, key in ipairs(keys) do
		local row = world.Rows["p:" .. key]
		local decision = row.Pending and world.Rows["t:" .. row.Pending]
		local data = row.Data
		local attempt = row.Reservation and row.Reservation.Attempt
		local claimed = decision and (decision.Attempt or (decision.Handoffs and decision.Handoffs[key]))
		if decision and decision.Status == "Committed" and claimed == attempt then
			data = if decision.Attempt then decision.Plan[key].Data else row.Proposed
		end
		assert(data.Coins == expected[key].Coins and data.Coins >= 0, "unaccounted balance " .. key)
		assert(data.Item == expected[key].Item and not items[data.Item], "lost or duplicate item")
		items[data.Item] = true
		total += data.Coins
	end
	assert(total == 400, "currency drift")
end

local function wave(Engine: any, Fake: any, seed: number, stats: any, parallel: boolean?)
	local randomState = seed
	local function draw(maximum: number): number
		randomState = randomState * 48271 % 2147483647
		return 1 + randomState % maximum
	end
	local world = Fake.New(Engine)
	local options =
		{ ParallelTransactions = parallel, LeaseSeconds = 60, TimeoutSeconds = 8, PollSeconds = 1 }
	world.UseMemoryStore = true
	world.MemoryWriteError = seed % 11 == 0
	world.MemoryReadError = seed % 17 == 0
	world.DelayMemory = seed % 23 == 0
	local expected: any = {}
	local jobs: any = {}
	local decisions: any = {}
	local queue: { any } = {}
	local killed: any = {}
	local function schedule(name: string, delay: number, run: () -> ())
		table.insert(queue, { Name = name, At = world.Time + delay, Thread = coroutine.create(run) })
	end
	for _, key in ipairs(keys) do
		if parallel then
			world.Parallel = function(count: number, run: (number) -> ())
				local remaining = count
				local failure: any = nil
				for index = 1, count do
					schedule(key, 0, function()
						local results = table.pack(pcall(run, index))
						if not results[1] then
							failure = results[2]
						end
						remaining -= 1
					end)
				end
				while remaining > 0 do
					coroutine.yield(0.01)
				end
				if failure then
					error(failure, 0)
				end
			end
		end
		local server = world:Server(key, options)
		expected[key] = { Coins = 100, Item = key }
		server:OpenAsync(key, expected[key])
	end
	world.AfterWrite = function(key: string)
		local row = world.Rows[key]
		if key:sub(1, 2) == "t:" then
			assert(not decisions[key], "final decision changed")
			if row.Status ~= "Preparing" then
				decisions[key] = row.Status
				if row.Status == "Committed" then
					local job = jobs[key]
					local source, destination = expected[job.Source], expected[job.Destination]
					source.Coins -= job.Amount
					destination.Coins += job.Amount
					source.Item, destination.Item = destination.Item, source.Item
				end
			end
		end
		checkBalances(world, expected)
	end
	world.Sleep = function(seconds: number)
		coroutine.yield(seconds)
	end
	world.Network = function(_name: string, stage: string, _key: string)
		coroutine.yield(draw(25) / 1000)
		if stage == "Saved" and draw(24) == 1 then
			stats.Lost += 1
			error("ambiguous", 0)
		end
		if (stage == "Get" or stage == "Update") and draw(28) == 1 then
			stats.Throttles += 1
			error("throttled", 0)
		end
	end
	local serial = 0
	local delivered = 0
	world.Deliver = function(target: string, id: string, key: string, ticket: string?)
		if draw(10) == 1 then
			stats.Dropped += 1
			return
		end
		local count = if draw(6) == 1 then 2 else 1
		stats.Duplicates += count - 1
		for _ = 1, count do
			serial += 1
			local order = serial
			schedule(target, draw(220) / 1000, function()
				if order < delivered then
					stats.Reordered += 1
				end
				delivered = math.max(delivered, order)
				if seed % 7 == 0 then
					table.clear(world.Memory)
				end
				world.Servers[target]:ReceiveAsync(id, key, ticket)
			end)
		end
	end
	for index, key in ipairs(keys) do
		local id = "transfer" .. index
		local recipient = keys[(index - 1 + draw(3)) % 4 + 1]
		local amount = draw(10)
		local job: any = { Source = key, Destination = recipient, Amount = amount }
		jobs["t:" .. id] = job
		local function submit()
			local result = world.Servers[key]:TransactionAsync(id, { key, recipient }, function(profiles: any)
				local source, destination = profiles[key], profiles[recipient]
				source.Coins -= amount
				destination.Coins += amount
				source.Item, destination.Item = destination.Item, source.Item
				return true
			end)
			if result.Status == "Committed" or result.Status == "Aborted" then
				job.Acknowledged = result.Status
			end
		end
		schedule(key, draw(90) / 1000, submit)
		if draw(12) == 1 then
			schedule(key, draw(100) / 1000, submit)
		end
	end
	local steps = 0
	while #queue > 0 do
		steps += 1
		assert(steps < 5000, "no progress")
		local nextIndex = 1
		for index = 2, #queue do
			if queue[index].At < queue[nextIndex].At then
				nextIndex = index
			end
		end
		local event: any = table.remove(queue, nextIndex)
		if killed[event.Name] then
			continue
		end
		world.Time = event.At
		if draw(110) == 1 then
			killed[event.Name] = true
			stats.Crashes += 1
			continue
		end
		local didRun, delay = coroutine.resume(event.Thread)
		if not didRun then
			local message = string.match(tostring(delay), "^[^\n]+")
			if
				message == "ambiguous"
				or message == "throttled"
				or message == "runtime error: ambiguous"
				or message == "runtime error: throttled"
			then
				stats.Exhausted += 1
				continue
			end
			error(tostring(delay))
		end
		if coroutine.status(event.Thread) ~= "dead" then
			event.At = world.Time + delay
			table.insert(queue, event)
		end
	end
	world.Network, world.Deliver, world.Sleep = nil, nil, nil
	stats.Reads += world.Reads
	stats.Updates += world.Updates - #keys
	stats.Messages += world.Sends
	stats.MemoryWrites += world.MemoryWrites
	stats.MemoryReads += world.MemoryReads
	world.Time += 61
	world.Parallel = nil
	local recovery = world:Server("Recovery")
	for index = 1, #keys do
		local id = "transfer" .. index
		local outcome = recovery:ResumeAsync(id)
		local job = jobs["t:" .. id]
		if job.Acknowledged then
			assert(outcome and outcome.Status == job.Acknowledged, "decision reversal")
		end
		if outcome then
			assert(decisions["t:" .. id] == outcome.Status, "missing final decision")
			if outcome.Status == "Committed" then
				stats.Committed += 1
			else
				stats.Aborted += 1
			end
			local replay = recovery:TransactionAsync(id, { job.Source, job.Destination }, function()
				error("replayed transform")
			end)
			assert(replay.Status == outcome.Status, "replay changed decision")
		else
			stats.Unstarted += 1
		end
	end
	for _, key in ipairs(keys) do
		assert(recovery:OpenAsync(key, {}), "failed session takeover")
		local actual = recovery:ReadAsync(key)
		assert(actual.Coins == expected[key].Coins and actual.Item == expected[key].Item, "failed recovery")
	end
	checkBalances(world, expected)
end

function Simulation.Run(Engine: any, Fake: any, seed: number, waves: number, parallel: boolean?)
	assert(seed >= 1 and waves > 0 and seed + waves < 2147483647, "invalid simulation range")
	local stats = {
		Committed = 0,
		Aborted = 0,
		Unstarted = 0,
		Crashes = 0,
		Lost = 0,
		Throttles = 0,
		Exhausted = 0,
		Dropped = 0,
		Duplicates = 0,
		Reordered = 0,
		Reads = 0,
		Updates = 0,
		Messages = 0,
		MemoryWrites = 0,
		MemoryReads = 0,
	}
	for index = seed, seed + waves - 1 do
		local isSuccessful, failure = pcall(function()
			wave(Engine, Fake, index, stats, parallel)
			return true
		end)
		assert(isSuccessful, "replay seed " .. index .. " | " .. tostring(failure))
	end
	assert(stats.Committed + stats.Aborted + stats.Unstarted == waves * 4, "incomplete run")
	return stats
end

return Simulation
