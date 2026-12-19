--!strict

local Decisions = require("./Decisions")
local Records = require("./Records")
local Types = require("./Types")
local Validation = require("./Validation")
local Retention = {}

function Retention.NewId(state: Types.State, retentionSeconds: number): string
	assert(
		retentionSeconds % 1 == 0
			and retentionSeconds >= state._timeout + 60
			and retentionSeconds <= 315360000,
		"invalid receipt lifetime"
	)
	local expires = math.floor(state._backend.Now()) + retentionSeconds
	local guid = string.gsub(state._backend.Guid(), "-", "")
	local id = "E_" .. tostring(expires) .. "_" .. guid
	Validation.CheckId(id)
	return id
end

function Retention.ExpiresAt(id: string): number?
	local stamp = string.match(id, "^E_(%d+)_%x+$")
	return if stamp then tonumber(stamp) else nil
end

function Retention.CollectAsync(state: Types.State, id: string): (boolean, string?)
	Validation.CheckId(id)
	local expires = Retention.ExpiresAt(id)
	if not expires then
		return false, "Permanent"
	end
	local backend = state._backend
	if backend.Now() < expires + 60 then
		return false, "Retained"
	end
	local remove = assert(backend.Remove, "removal unsupported")
	local record: Types.Transaction? = backend.Get("t:" .. id)
	if not record then
		return true, nil
	end
	if record.ExpiresAt ~= expires then
		return false, "Permanent"
	end
	local decision = Decisions.Lookup(state, id)
	if not decision or decision.Status == "Preparing" then
		return false, "Busy"
	end
	for _, key in ipairs(record.Keys) do
		if state._profiles[key] then
			return false, "Busy"
		end
		local hasFenced = false
		Records.Update(state, key, function(row: any)
			hasFenced = false
			if not row or row.Pending or Records.IsActive(row, backend.Now()) then
				return nil
			end
			row.Version += 1
			hasFenced = true
			return row
		end)
		if not hasFenced then
			return false, "Busy"
		end
	end
	remove("t:" .. id)
	state._decisions[id] = nil
	return true, nil
end

function Retention.CleanupAsync(state: Types.State): number
	local list = assert(state._backend.ListReceipts, "receipt listing unavailable")
	local removed = 0
	for _, id in ipairs(list()) do
		local expires = Retention.ExpiresAt(id)
		if expires and state._backend.Now() >= expires + 60 and Retention.CollectAsync(state, id) then
			removed += 1
		end
	end
	return removed
end

return Retention
