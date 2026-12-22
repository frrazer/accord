--!strict

local Types = require("./Types")
local Records = {}

function Records.IsActive(row: Types.Record, now: number): boolean
	return row.Owner ~= nil and row.Owner.Expires > now
end

function Records.Owns(state: Types.State, row: Types.Record): boolean
	local owner = row.Owner
	return owner ~= nil and owner.Server == state._backend.Server and state._tokens[owner.Token] ~= nil
end

function Records.Remember(state: Types.State, id: string, transaction: Types.Transaction?): Types.Transaction?
	if transaction and transaction.Status ~= "Preparing" and not state._decisions[id] then
		local index = state._next
		local previous = state._ring[index]
		if previous then
			state._decisions[previous] = nil
		end
		state._ring[index] = id
		state._next = index % 512 + 1
		state._decisions[id] = transaction
	end
	return transaction
end

function Records.Fold(row: Types.Record, decision: Types.Transaction, key: string): Types.Record
	assert(decision.Status ~= "Preparing", "unresolved reservation")
	local current = table.clone(row)
	local attempt = if row.Reservation then row.Reservation.Attempt else nil
	local expected = decision.Attempt or (decision.Handoffs and decision.Handoffs[key])
	if decision.Status == "Committed" and attempt == expected then
		if decision.Attempt then
			local change = assert(decision.Plan[key], "missing reservation result")
			assert(row.Version == change.Version, "unexpected reserved version")
			current.Data = assert(change.Data, "missing committed value")
		else
			current.Data = assert(row.Proposed, "missing proposal")
		end
		current.Version += 1
		current.LastUpdate = nil
	else
		assert(attempt ~= expected or decision.Status == "Aborted", "invalid decision")
	end
	current.Pending = nil
	current.Reservation = nil
	current.Proposed = nil
	return current
end

function Records.Get(state: Types.State, key: string): Types.Record?
	local cached = state._cache[key]
	if
		cached
		and Records.Owns(state, cached)
		and Records.IsActive(cached, state._backend.Now() + state._lease / 4)
	then
		return cached
	end
	state._cache[key] = nil
	return state._backend.Get("p:" .. key)
end

function Records.Update(
	state: Types.State,
	key: string,
	transform: (any, any) -> any,
	isUrgent: boolean?,
	stop: (() -> string?)?
): any
	local flight: { Count: number, HasOverlap: boolean } = state._flights[key]
		or { Count = 0, HasOverlap = false }
	state._flights[key] = flight
	flight.Count += 1
	if flight.Count > 1 then
		flight.HasOverlap = true
	end
	state._cache[key] = nil
	local isSuccessful, result = pcall(state._backend.Update, "p:" .. key, function(stored: any)
		local decision = stored and stored.Pending and state._decisions[stored.Pending]
		local row = if decision then Records.Fold(stored, decision, key) else stored
		return transform(row, stored)
	end, isUrgent, stop)
	flight.Count -= 1
	if flight.Count == 0 then
		state._flights[key] = nil
	end
	if not isSuccessful then
		error(result, 0)
	end
	if
		result
		and state._cacheLeases
		and not flight.HasOverlap
		and (Records.Owns(state, result) or (result.Owner and result.Owner.Token == state._opening[key]))
	then
		state._cache[key] = result
	end
	return result
end

return Records
