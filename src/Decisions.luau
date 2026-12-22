--!strict

local Handoff = require("./Handoff")
local Records = require("./Records")
local Types = require("./Types")
local Decisions = {}

function Decisions.Decide(
	state: Types.State,
	id: string,
	votes: { string }?,
	reason: string?,
	proofs: { [string]: Types.Record }?
): Types.Transaction
	local backend = state._backend
	local result = backend.Update("t:" .. id, function(transaction: any)
		if not transaction or transaction.Status ~= "Preparing" then
			return nil
		end
		if transaction.Attempt and votes then
			return nil
		end
		local failure = reason
		if votes and not transaction.IsPrepared and not failure then
			for _, key in ipairs(votes) do
				local change = transaction.Plan[key]
				local saved = proofs and proofs[key]
				if
					not change
					or not saved
					or (
						not change.IsReady
						and (
							saved.Version ~= change.Version
							or saved.Pending ~= id
							or (saved.Reservation and (not saved.Reservation.Ticket or saved.Reservation.Ticket ~= transaction.Ticket))
							or (change.Token and (not saved.Owner or change.Token ~= saved.Owner.Token))
							or not Handoff.Matches(change.Data, saved.Proposed)
						)
					)
				then
					failure = "InvalidReservation"
					break
				end
			end
		end
		if backend.Now() >= transaction.Deadline or failure then
			transaction.Status = "Aborted"
			transaction.Reason = failure or "Timeout"
			transaction.IsPrepared = nil
			transaction.Handoffs = nil
		elseif transaction.IsPrepared then
			return nil
		elseif votes then
			local hasChanged = false
			for _, key in ipairs(votes) do
				local change = transaction.Plan[key]
				if not change.IsReady then
					local saved = proofs and proofs[key]
					if saved and saved.Reservation then
						transaction.Handoffs = transaction.Handoffs or {}
						transaction.Handoffs[key] = saved.Reservation.Attempt
					end
					change.IsReady = true
					change.Data = nil
					hasChanged = true
				end
			end
			if not hasChanged then
				return nil
			end
			for _, change in pairs(transaction.Plan) do
				if not change.IsReady then
					return transaction
				end
			end
			if transaction.Manual then
				transaction.IsPrepared = true
				transaction.Plan = {}
				transaction.Ticket = nil
				return transaction
			end
			transaction.Status = "Committed"
		else
			return nil
		end
		transaction.Plan = {}
		transaction.Ticket = nil
		transaction.Deadline = 0
		return transaction
	end)
	assert(result, "missing decision")
	Records.Remember(state, id, result)
	return result
end

function Decisions.Finish(state: Types.State, id: string, shouldCommit: boolean): Types.Transaction?
	local cached = state._decisions[id]
	if cached then
		assert(cached.Manual, "transaction is automatic")
		return cached
	end
	local result = state._backend.Update("t:" .. id, function(transaction: any)
		if not transaction then
			return nil
		end
		assert(transaction.Manual, "transaction is automatic")
		if transaction.Status ~= "Preparing" then
			return nil
		end
		if state._backend.Now() >= transaction.Deadline then
			transaction.Status = "Aborted"
			transaction.Reason = "Timeout"
		elseif not shouldCommit then
			transaction.Status = "Aborted"
			transaction.Reason = "Cancelled"
		elseif transaction.IsPrepared then
			transaction.Status = "Committed"
		else
			return nil
		end
		transaction.IsPrepared = nil
		transaction.Ticket = nil
		transaction.Plan = {}
		transaction.Deadline = 0
		return transaction
	end)
	return Records.Remember(state, id, result)
end

function Decisions.Lookup(state: Types.State, id: string): Types.Transaction?
	local transaction = state._decisions[id] or state._backend.Get("t:" .. id)
	if transaction and transaction.Status == "Preparing" and state._backend.Now() >= transaction.Deadline then
		return Decisions.Decide(state, id, nil, "Timeout")
	end
	return Records.Remember(state, id, transaction)
end

function Decisions.Resolve(state: Types.State, row: Types.Record): Types.Transaction?
	local id = assert(row.Pending, "missing reservation")
	local decision = Decisions.Lookup(state, id)
	local reservation = row.Reservation
	if decision or not reservation or state._backend.Now() < reservation.Deadline then
		return decision
	end
	local result = state._backend.Update("t:" .. id, function(current)
		if current then
			return nil
		end
		return {
			Attempt = reservation.Attempt,
			Keys = reservation.Keys,
			Plan = {},
			Deadline = 0,
			ExpiresAt = reservation.ExpiresAt,
			Status = "Aborted",
			Reason = "Timeout",
		}
	end)
	return Records.Remember(state, id, result)
end

function Decisions.Snapshot(
	state: Types.State,
	key: string,
	inspect: ((Types.Record) -> ())?
): (Types.Record?, string?)
	local row = Records.Get(state, key)
	if not row then
		return nil, "Missing"
	end
	if inspect then
		inspect(row)
	end
	if row.Pending then
		local decision = Decisions.Resolve(state, row)
		if not decision or decision.Status == "Preparing" then
			return nil, "Busy"
		end
		if decision.Compacted and row.Reservation and decision.Attempt == row.Reservation.Attempt then
			local fresh = state._backend.Get("p:" .. key)
			if not fresh or fresh.Pending then
				return nil, "Busy"
			end
			row = fresh
		else
			row = Records.Fold(row, decision, key)
		end
	end
	if (row.Schema or 0) ~= #state._migrations then
		return nil, "MigrationRequired"
	end
	return row, nil
end

return Decisions
