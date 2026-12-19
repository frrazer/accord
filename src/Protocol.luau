--!strict

local Decisions = require("./Decisions")
local Handoff = require("./Handoff")
local Records = require("./Records")
local Profiles = require("./Profiles")
local Retention = require("./Retention")
local Types = require("./Types")
local Protocol = {}

local function reserve(
	state: Types.State,
	id: string,
	key: string,
	part: Types.Change,
	ticket: string?
): (string?, string?, Types.Record?)
	local backend = state._backend
	local reservation: Types.Reservation? = if ticket
		then {
			Ticket = ticket,
			Attempt = backend.Guid(),
			Keys = { key },
			Deadline = backend.Now() + state._timeout,
			ExpiresAt = Retention.ExpiresAt(id),
		}
		else nil
	local function prepare(current: any)
		if not current or current.Pending or current.Version ~= part.Version then
			return nil
		end
		if (current.Schema or 0) ~= #state._migrations then
			return nil
		end
		local isActive = Records.IsActive(current, backend.Now())
		if part.Token and (not isActive or current.Owner.Token ~= part.Token) then
			return nil
		end
		if isActive and not Records.Owns(state, current) then
			return nil
		end
		local entry = state._profiles[key]
		if entry and (entry._busy or Profiles.IsDirty(entry)) then
			return nil
		end
		if reservation and (not isActive or backend.Now() >= reservation.Deadline) then
			return nil
		end
		current.Reservation = reservation
		current.Pending = id
		current.Proposed = assert(part.Data, "missing proposal")
		return current
	end
	local saved = Records.Update(state, key, prepare)
	if saved and Records.IsActive(saved, backend.Now()) and not Records.Owns(state, saved) then
		if part.Token and saved.Owner.Token ~= part.Token then
			return "SessionLost", nil, nil
		end
		return nil, saved.Owner.Server, nil
	end
	if saved and saved.Pending and saved.Pending ~= id then
		local previous = Decisions.Resolve(state, saved)
		if previous and previous.Status ~= "Preparing" then
			saved = Records.Update(state, key, prepare)
		end
	end
	if saved and saved.Pending == id and saved.Version == part.Version then
		return nil, nil, saved
	end
	local entry = state._profiles[key]
	if entry and (entry._busy or Profiles.IsDirty(entry)) then
		return "Busy", nil, nil
	end
	if not saved or saved.Pending or saved.Version ~= part.Version then
		return "Conflict", nil, nil
	end
	if (saved.Schema or 0) ~= #state._migrations then
		return "MigrationRequired", nil, nil
	end
	if part.Token and (not Records.IsActive(saved, backend.Now()) or saved.Owner.Token ~= part.Token) then
		return "SessionLost", nil, nil
	end
	if saved.Owner then
		return nil, saved.Owner.Server, nil
	end
	return "Conflict", nil, nil
end

function Protocol.Receive(state: Types.State, id: string, key: string, ticket: string?)
	if state._decisions[id] then
		return
	end
	local part = Handoff.Read(state, id, key, ticket)
	local claim = if part then ticket else nil
	if not part then
		local transaction = Decisions.Lookup(state, id)
		if not transaction or transaction.Status ~= "Preparing" or transaction.IsPrepared then
			return
		end
		part = transaction.Plan[key]
	end
	if not part or part.IsReady then
		return
	end
	local reason, target, saved = reserve(state, id, key, part, claim)
	if not target then
		local decision =
			Decisions.Decide(state, id, { key }, reason, if saved then { [key] = saved } else nil)
		if saved then
			Profiles.Observe(state, key, id, decision)
		end
	end
end

function Protocol.Drive(
	state: Types.State,
	id: string,
	initial: Types.Transaction,
	delivery: Handoff.Delivery?
): Types.Transaction
	local transaction = initial
	if transaction.Attempt then
		return transaction
	end
	local backend = state._backend
	local round = 0
	while transaction.Status == "Preparing" and not transaction.IsPrepared do
		local proofs: { [string]: Types.Record } = {}
		local votes: { string } = {}
		local remoteKey, remoteServer = nil, nil
		for _, key in ipairs(transaction.Keys) do
			local part = transaction.Plan[key]
			if part.IsReady then
				continue
			end
			local target = part.Server
			if round > 0 and target and target ~= backend.Server and round % 3 == 0 then
				local current = Records.Get(state, key)
				target = if current
						and current.Owner
						and Records.IsActive(current, backend.Now())
					then current.Owner.Server
					else nil
			end
			if not target or target == backend.Server then
				local reason, owner, saved = reserve(state, id, key, part)
				if reason then
					return Decisions.Decide(state, id, nil, reason)
				end
				if saved then
					proofs[key] = saved
				end
				target = owner
			end
			if target then
				remoteKey, remoteServer = key, target
				break
			end
			table.insert(votes, key)
		end
		if #votes > 0 then
			transaction = Decisions.Decide(state, id, votes, nil, proofs)
		end
		if transaction.Status ~= "Preparing" or transaction.IsPrepared then
			break
		end
		if remoteKey and remoteServer and not transaction.Plan[remoteKey].IsReady then
			local ticket = if delivery
					and delivery.IsReady
					and delivery.Key == remoteKey
					and delivery.Ticket == transaction.Ticket
					and round == 0
				then delivery.Ticket
				else nil
			local hasWaited = backend.Send(remoteServer, id, remoteKey, math.min(1.5, state._poll), ticket)
			if not hasWaited and not state._decisions[id] then
				backend.Wait(math.min(state._poll, 0.25 * 2 ^ math.min(round, 4)))
			end
			transaction = assert(Decisions.Lookup(state, id), "missing decision")
			if
				transaction.Status == "Preparing"
				and not transaction.IsPrepared
				and not transaction.Plan[remoteKey].IsReady
			then
				round += 1
			else
				round = 0
			end
		elseif #votes == 0 then
			error("transaction has no eligible participant")
		end
	end
	return transaction
end

return Protocol
