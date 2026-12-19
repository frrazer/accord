--!strict

local Decisions = require("./Decisions")
local Records = require("./Records")
local Types = require("./Types")
local Validation = require("./Validation")

local History = {}

local function view(state: Types.State, row: Types.Record): Types.View
	return {
		Data = Validation.Copy(row.Data),
		Version = row.Version,
		IsLocked = Records.IsActive(row, state._backend.Now()),
	}
end

function History.ViewAsync(state: Types.State, key: string): (Types.View?, string?)
	Validation.CheckId(key)
	local row, reason = Decisions.Snapshot(state, key)
	if not row then
		return nil, reason
	end
	return view(state, row), nil
end

function History.ListAsync(state: Types.State, key: string, limit: number?): { Types.VersionInfo }
	Validation.CheckId(key)
	local count = limit or 30
	assert(count % 1 == 0 and count > 0 and count <= 100, "invalid history limit")
	local list = assert(state._backend.ListVersions, "history unavailable")
	return list("p:" .. key, count)
end

function History.ReadAsync(state: Types.State, key: string, version: string): (Types.Profile?, string?)
	Validation.CheckId(key)
	assert(type(version) == "string" and #version > 0 and #version <= 256, "invalid version")
	local read = assert(state._backend.GetVersion, "history unavailable")
	local row = read("p:" .. key, version)
	if not row or not row.Data then
		return nil, "Missing"
	end
	if row.Pending then
		return nil, "PendingVersion"
	end
	if (row.Schema or 0) ~= #state._migrations then
		return nil, "MigrationRequired"
	end
	return Validation.Copy(row.Data), nil
end

function History.EditAsync(
	state: Types.State,
	key: string,
	expected: number,
	transform: (Types.Profile) -> boolean
): (Types.View?, string?)
	assert(type(expected) == "number" and expected >= 0 and expected % 1 == 0, "invalid expected version")
	local current, reason = History.ViewAsync(state, key)
	if not current then
		return nil, reason
	end
	if current.IsLocked then
		return nil, "Locked"
	end
	if current.Version ~= expected then
		return nil, "Conflict"
	end
	local accepted = transform(current.Data)
	assert(type(accepted) == "boolean", "expected boolean")
	if not accepted then
		return nil, "Rejected"
	end
	local draft = Validation.Copy(current.Data)
	local marker = state._backend.Guid()
	local failure = "Conflict"
	local row = Records.Update(state, key, function(old: any)
		failure = "Conflict"
		if not old or old.Version ~= expected or (old.Schema or 0) ~= #state._migrations then
			return nil
		end
		if Records.IsActive(old, state._backend.Now()) then
			failure = "Locked"
			return nil
		end
		if old.Pending then
			failure = "Busy"
			return nil
		end
		old.Data = draft
		old.Version += 1
		old.Owner = nil
		old.LastUpdate = marker
		return old
	end)
	if row and row.LastUpdate == marker then
		return view(state, row), nil
	end
	return nil, failure
end

function History.RestoreAsync(
	state: Types.State,
	key: string,
	version: string,
	expected: number
): (Types.View?, string?)
	local data, reason = History.ReadAsync(state, key, version)
	if not data then
		return nil, reason
	end
	return History.EditAsync(state, key, expected, function(draft)
		table.clear(draft)
		for field, value in pairs(data) do
			draft[field] = value
		end
		return true
	end)
end

return History
