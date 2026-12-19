--!strict

local Types = require("./Types")
local Requests = {}

function Requests.New(
	source: Types.Backend,
	retries: number,
	reserve: number,
	patience: number
): Types.Backend
	assert(retries >= 0 and retries <= 8 and retries % 1 == 0, "invalid retries")
	assert(reserve >= 0 and reserve <= 100 and reserve % 1 == 0, "invalid reserved budget")
	assert(patience >= 0 and patience <= 60, "invalid budget wait")
	local function call(
		isWrite: boolean,
		isUrgent: boolean?,
		perform: () -> any,
		stop: (() -> string?)?,
		failedTransform: (() -> boolean)?
	): any
		local report = source.Report
		local operation = if isWrite then "Update" else "Read"
		local failure: any = "request budget exhausted"
		local attempt = 0
		local budgetDeadline = source.Now() + patience
		while true do
			if attempt == 0 and stop and stop() then
				return nil
			end
			if not source.Available or source.Available(isWrite, if isUrgent then 0 else reserve) then
				local isSuccessful, result = pcall(perform)
				if isSuccessful then
					if report then
						report(operation, nil)
					end
					return result
				end
				if failedTransform and failedTransform() then
					if report then
						report("Transform", tostring(result))
					end
					error(result, 0)
				end
				if not source.CanRetry or not source.CanRetry(result) or attempt >= retries then
					if report then
						report(operation, tostring(result))
					end
					error(result, 0)
				end
				failure = result
				source.Wait(math.min(2, 0.125 * 2 ^ attempt))
				attempt += 1
			elseif source.Now() >= budgetDeadline then
				if report then
					report(operation, tostring(failure))
				end
				error(failure, 0)
			else
				source.Wait(0.5)
			end
		end
	end
	local backend = table.clone(source)
	backend.Get = function(key: string, isUrgent: boolean?)
		return call(false, isUrgent, function()
			return source.Get(key)
		end)
	end
	backend.Update = function(
		key: string,
		transform: (any) -> any,
		isUrgent: boolean?,
		stop: (() -> string?)?
	)
		local hasFailed = false
		local function guarded(row: any)
			local isSuccessful, result = pcall(transform, row)
			if not isSuccessful then
				hasFailed = true
				error(result, 0)
			end
			return result
		end
		return call(
			true,
			isUrgent,
			function()
				return source.Update(key, guarded)
			end,
			stop,
			function()
				return hasFailed
			end
		)
	end
	return backend
end

return Requests
