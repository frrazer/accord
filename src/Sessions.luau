--!strict

local Records = require("./Records")
local Types = require("./Types")
local Validation = require("./Validation")
local Sessions = {}

function Sessions.OpenAsync(
	state: Types.State,
	key: string,
	default: Types.Profile,
	stop: (() -> string?)?
): (string?, string?, Types.Record?)
	Validation.CheckId(key)
	assert(type(default) == "table", "expected default profile")
	if state._opening[key] then
		return nil, "Locked", nil
	end
	local initial = Validation.Copy(default)
	local backend = state._backend
	local token = state._uncertain[key] or backend.Guid()
	state._opening[key] = token
	local isSuccessful, row = pcall(Records.Update, state, key, function(old: any)
		if stop and stop() then
			return nil
		end
		if old and Records.IsActive(old, backend.Now()) then
			return nil
		end
		if old and old.Pending then
			return nil
		end
		local current = old or { Data = initial, Version = 0, Schema = #state._migrations }
		local schema = current.Schema or 0
		assert(schema <= #state._migrations, "newer profile schema")
		if schema < #state._migrations then
			local draft = Validation.Copy(current.Data)
			for index = schema + 1, #state._migrations do
				state._migrations[index](draft)
			end
			current.Data = Validation.Copy(draft)
			current.Schema = #state._migrations
			current.Version += 1
			current.LastUpdate = nil
		end
		current.Owner = {
			Server = backend.Server,
			Token = token,
			Expires = backend.Now() + state._lease,
			AllowsReservations = if state._parallel then true else nil,
		}
		return current
	end, true, stop)
	state._opening[key] = nil
	if not isSuccessful then
		state._uncertain[key] = token
		error(row, 0)
	end
	state._uncertain[key] = nil
	if not row then
		return nil, "Locked", nil
	end
	if not row.Owner or row.Owner.Token ~= token or not Records.IsActive(row, backend.Now()) then
		return nil, if row.Pending and not Records.IsActive(row, backend.Now()) then "Busy" else "Locked", row
	end
	local prior = state._held[key]
	if prior then
		state._tokens[prior] = nil
	end
	state._tokens[token] = key
	state._held[key] = token
	return token, nil, row
end

local function forget(state: Types.State, key: string, token: string)
	state._tokens[token] = nil
	if state._held[key] == token then
		state._held[key] = nil
		state._cache[key] = nil
	end
end

function Sessions.RenewAsync(state: Types.State, token: string): boolean
	local key = state._tokens[token]
	if not key then
		return false
	end
	local backend = state._backend
	local row = Records.Update(state, key, function(old: any)
		if not old or not Records.IsActive(old, backend.Now()) or old.Owner.Token ~= token then
			return nil
		end
		old.Owner.Expires = backend.Now() + state._lease
		return old
	end, true)
	if row and Records.IsActive(row, backend.Now()) and row.Owner.Token == token then
		local entry = state._profiles[key]
		if entry and entry._profile.Token == token then
			entry._expires = math.max(entry._expires, row.Owner.Expires)
		end
		return true
	end
	forget(state, key, token)
	return false
end

function Sessions.CloseAsync(state: Types.State, token: string): boolean
	local key = state._tokens[token]
	if not key then
		return false
	end
	local row = Records.Update(state, key, function(old: any)
		if not old or not old.Owner or old.Owner.Token ~= token then
			return nil
		end
		old.Owner = nil
		return old
	end, true)
	forget(state, key, token)
	return row ~= nil and row.Owner == nil
end

function Sessions.UpdateAsync(
	state: Types.State,
	token: string,
	transform: (Types.Profile) -> boolean
): (Types.Profile?, string?)
	local key = state._tokens[token]
	if not key then
		return nil, "SessionLost"
	end
	local marker = state._backend.Guid()
	local expected: number? = nil
	local reason = "Conflict"
	local row = Records.Update(state, key, function(current: any)
		if current and current.LastUpdate == marker then
			return nil
		end
		if expected and (not current or current.Version ~= expected) then
			error("uncertain single-key outcome")
		end
		if
			not current
			or not Records.IsActive(current, state._backend.Now())
			or current.Owner.Token ~= token
		then
			reason = "SessionLost"
			return nil
		end
		if current.Pending then
			reason = "Busy"
			return nil
		end
		local draft = Validation.Copy(current.Data)
		local shouldCommit = transform(draft)
		assert(type(shouldCommit) == "boolean", "expected boolean")
		if not shouldCommit then
			reason = "Rejected"
			return nil
		end
		expected = current.Version
		current.Data = Validation.Copy(draft)
		current.Version += 1
		current.LastUpdate = marker
		return current
	end)
	if row and row.LastUpdate == marker then
		return Validation.Copy(row.Data), nil
	end
	return nil, reason
end

return Sessions
