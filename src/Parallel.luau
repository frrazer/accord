--!strict

local Decisions = require("./Decisions")
local Records = require("./Records")
local Types = require("./Types")
local Validation = require("./Validation")

local Parallel = {}

local function dispatch(state: Types.State, count: number, run: (number) -> ())
	local parallel = state._backend.Parallel
	if parallel then
		parallel(count, run)
	else
		for index = 1, count do
			run(index)
		end
	end
end

local function reserve(
	state: Types.State,
	id: string,
	key: string,
	request: Types.Reservation,
	token: string?
): (Types.Record?, string?)
	local backend = state._backend
	local reason = "Conflict"
	local function acquire(row: any)
		if not row then
			reason = "Missing"
			return nil
		end
		if row.Pending then
			reason = "Busy"
			return nil
		end
		if (row.Schema or 0) ~= #state._migrations then
			reason = "MigrationRequired"
			return nil
		end
		if
			backend.Now() >= request.Deadline or (request.ExpiresAt and backend.Now() >= request.ExpiresAt)
		then
			reason = "Timeout"
			return nil
		end
		local isActive = Records.IsActive(row, backend.Now())
		if token and (not isActive or row.Owner.Token ~= token) then
			reason = "SessionLost"
			return nil
		end
		if isActive and not row.Owner.AllowsReservations then
			reason = "IncompatibleLease"
			return nil
		end
		row.Pending = id
		row.Reservation = request
		return row
	end
	local saved = Records.Update(state, key, acquire)
	if saved and saved.Pending and saved.Pending ~= id then
		local previous = Decisions.Resolve(state, saved)
		if previous and previous.Status ~= "Preparing" then
			saved = Records.Update(state, key, acquire)
		end
	end
	if
		saved
		and saved.Pending == id
		and saved.Reservation
		and saved.Reservation.Attempt == request.Attempt
	then
		return saved, nil
	end
	return nil, reason
end

local function matches(row: any, id: string, attempt: string): boolean
	return row ~= nil and row.Pending == id and row.Reservation ~= nil and row.Reservation.Attempt == attempt
end

function Parallel.Finalize(state: Types.State, id: string): boolean
	local transaction = Decisions.Lookup(state, id)
	if not transaction or not transaction.Attempt or transaction.Status == "Preparing" then
		return false
	end
	if transaction.Compacted then
		return true
	end
	local attempt = transaction.Attempt
	local backend = state._backend
	local isComplete = true
	dispatch(state, #transaction.Keys, function(index)
		local key = transaction.Keys[index]
		local saved = backend.Update("p:" .. key, function(current)
			if not matches(current, id, attempt) then
				return nil
			end
			return Records.Fold(current, transaction, key)
		end)
		if
			matches(saved, id, attempt)
			or (
				transaction.Status == "Committed"
				and (not saved or saved.Version <= transaction.Plan[key].Version)
			)
		then
			isComplete = false
		end
	end)
	if not isComplete then
		return false
	end
	if transaction.Status == "Aborted" then
		return true
	end
	local receipt = backend.Update("t:" .. id, function(current)
		if
			not current
			or current.Attempt ~= attempt
			or current.Status ~= "Committed"
			or current.Compacted
		then
			return nil
		end
		current.Plan = {}
		current.Compacted = true
		return current
	end)
	if receipt and receipt.Compacted and state._decisions[id] then
		state._decisions[id] = receipt
	end
	return receipt ~= nil and receipt.Compacted == true
end

local function settle(
	state: Types.State,
	id: string,
	request: Types.Reservation,
	plan: { [string]: Types.Change },
	failure: string?
): Types.Transaction
	local backend = state._backend
	local result = backend.Update("t:" .. id, function(current)
		if not current or current.Attempt ~= request.Attempt or current.Status ~= "Preparing" then
			return nil
		end
		local reason = if backend.Now() >= current.Deadline then "Timeout" else failure
		current.Status = if reason then "Aborted" else "Committed"
		current.Reason = reason
		current.Plan = if reason then {} else plan
		current.Deadline = 0
		return current
	end)
	assert(result, "missing decision")
	Records.Remember(state, id, result)
	if backend.Defer then
		backend.Defer(function()
			local didRun, message = pcall(Parallel.Finalize, state, id)
			if not didRun then
				warn("Accord finalization deferred", message)
			end
		end)
	end
	return result
end

function Parallel.Submit(
	state: Types.State,
	id: string,
	keys: { string },
	transform: Types.Transform,
	requiredToken: string?,
	expires: number?
): (Types.Transaction?, { [string]: Types.Profile }?)
	local cached = state._decisions[id]
	if cached then
		assert(
			not cached.Manual and table.concat(cached.Keys, ",") == table.concat(keys, ","),
			"transaction ID mismatch"
		)
		return cached, nil
	end
	local backend = state._backend
	local request: Types.Reservation = {
		Attempt = backend.Guid(),
		Keys = keys,
		ExpiresAt = expires,
		Deadline = backend.Now() + state._timeout,
	}
	local held: { [string]: string } = {}
	for _, key in ipairs(keys) do
		held[key] = state._held[key]
	end
	if requiredToken then
		local key = state._tokens[requiredToken]
		assert(key and table.find(keys, key), "invalid required session")
		held[key] = requiredToken
	end
	local rows: { [string]: Types.Record } = {}
	local reasons: { [string]: string } = {}
	local marker: any = nil
	dispatch(state, #keys + 1, function(index)
		if index == 1 then
			marker = backend.Update("t:" .. id, function(old)
				if old or (expires and backend.Now() >= expires) then
					return nil
				end
				return {
					Keys = keys,
					Attempt = request.Attempt,
					Deadline = request.Deadline,
					ExpiresAt = expires,
					Plan = {},
					Status = "Preparing",
				}
			end)
		elseif not marker or marker.Attempt == request.Attempt then
			local key = keys[index - 1]
			local row, reason = reserve(state, id, key, request, held[key])
			if row then
				rows[key] = row
			else
				reasons[key] = reason or "Conflict"
			end
		end
	end)
	if not marker then
		return nil, nil
	end
	assert(
		not marker.Manual and table.concat(marker.Keys, ",") == table.concat(keys, ","),
		"transaction ID mismatch"
	)
	if marker.Attempt ~= request.Attempt or marker.Status ~= "Preparing" then
		if marker.Status == "Preparing" and backend.Now() >= marker.Deadline then
			return Decisions.Lookup(state, id), nil
		end
		Records.Remember(state, id, marker)
		return marker, nil
	end
	for _, key in ipairs(keys) do
		if reasons[key] then
			return settle(state, id, request, {}, reasons[key]), nil
		end
	end
	local plan: { [string]: Types.Change } = {}
	local didRun, shouldCommit = pcall(function()
		local drafts: { [string]: Types.Profile } = {}
		for _, key in ipairs(keys) do
			drafts[key] = Validation.Copy(rows[key].Data)
		end
		local accepted = transform(drafts)
		assert(type(accepted) == "boolean", "transform must return true or false")
		if not accepted then
			return false
		end
		for key in pairs(drafts) do
			assert(rows[key], "unexpected profile")
		end
		for _, key in ipairs(keys) do
			assert(type(drafts[key]) == "table", "invalid profile")
			plan[key] = { Version = rows[key].Version, Data = Validation.Copy(drafts[key]) }
		end
		return true
	end)
	if not didRun then
		settle(state, id, request, {}, "TransformError")
		error(shouldCommit, 0)
	end
	local result = settle(state, id, request, plan, if shouldCommit then nil else "Rejected")
	if result.Status ~= "Committed" or result.Attempt ~= request.Attempt or result.Compacted then
		return result, nil
	end
	local profiles: { [string]: Types.Profile } = {}
	for _, key in ipairs(keys) do
		profiles[key] = Validation.Copy(result.Plan[key].Data)
	end
	return result, profiles
end

return Parallel
