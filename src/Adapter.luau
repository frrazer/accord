--!strict

local Types = require("./Types")
local Adapter = {}

function Adapter.Memory(
	name: string,
	metrics: Types.Metrics,
	memory: MemoryStoreService,
	http: HttpService
): Types.Memory?
	local isAvailable, map = pcall(function()
		return memory:GetHashMap("AccordHandoff1_" .. name)
	end)
	if not isAvailable then
		metrics.MemoryFallbacks += 1
		return nil
	end
	local retryAt = 0
	return {
		Spawn = function(run)
			task.spawn(run)
		end,
		Put = function(key: string, value: any, lifetime: number)
			if os.clock() < retryAt then
				return false
			end
			local didEncode, encoded = pcall(http.JSONEncode, http, value)
			if not didEncode or #encoded > 30000 then
				metrics.MemoryFallbacks += 1
				return false
			end
			metrics.MemoryWrites += 1
			local didWrite = pcall(function()
				map:SetAsync(key, encoded, lifetime)
			end)
			if not didWrite then
				metrics.MemoryFallbacks += 1
				retryAt = os.clock() + 10
			end
			return didWrite
		end,
		Get = function(key: string)
			if os.clock() < retryAt then
				return nil
			end
			metrics.MemoryReads += 1
			local didRead, encoded = pcall(function()
				return map:GetAsync(key)
			end)
			if not didRead then
				retryAt = os.clock() + 10
			end
			if didRead and type(encoded) == "string" then
				local didDecode, packet = pcall(http.JSONDecode, http, encoded)
				if didDecode and type(packet) == "table" then
					metrics.MemoryHits += 1
					return packet
				end
			end
			metrics.MemoryFallbacks += 1
			return nil
		end,
	}
end

function Adapter.Parallel(count: number, run: (number) -> ())
	local waiting = coroutine.running()
	local remaining = count
	local failed = false
	local failure: any = nil
	local suspended = false
	for index = 1, count do
		task.spawn(function()
			local didRun, message = pcall(function()
				run(index)
				return true
			end)
			if not didRun then
				failed = true
				failure = message
			end
			remaining -= 1
			if suspended and remaining == 0 then
				task.spawn(waiting)
			end
		end)
	end
	if remaining > 0 then
		suspended = true
		coroutine.yield()
	end
	if failed then
		error(failure, 0)
	end
end

return Adapter
