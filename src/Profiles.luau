--!strict

local Decisions = require("./Decisions")
local Handoff = require("./Handoff")
local Messages = require("./Messages")
local Records = require("./Records")
local Types = require("./Types")
local Validation = require("./Validation")

local Profiles = {}

local function notify(callback: (string) -> (), reason: string)
	local ok, failure = pcall(function()
		callback(reason)
		return true
	end)
	if not ok then
		warn("Accord session listener failed", failure)
	end
end

local function announce(listeners: { [any]: boolean }, value: boolean?)
	for callback in pairs(listeners) do
		local ok, failure = pcall(callback, value)
		if not ok then
			warn("Accord profile listener failed", failure)
		end
	end
end

function Profiles.Finish(state: Types.State, entry: Types.Managed, reason: string)
	if entry._endReason then
		return
	end
	entry._endReason = reason
	entry._handler = nil
	local profile = entry._profile
	if state._profiles[profile.Key] == entry then
		state._profiles[profile.Key] = nil
	end
	state._tokens[profile.Token] = nil
	if state._held[profile.Key] == profile.Token then
		state._held[profile.Key] = nil
		state._cache[profile.Key] = nil
	end
	for callback in pairs(entry._listeners) do
		local defer = state._backend.Defer
		if defer then
			defer(function()
				notify(callback, reason)
			end)
		else
			notify(callback, reason)
		end
	end
	table.clear(entry._listeners)
	table.clear(entry._saving)
	table.clear(entry._refreshed)
end

local function reconcile(data: Types.Profile, template: Types.Profile)
	for key, value in pairs(template) do
		if type(key) == "string" then
			if data[key] == nil then
				data[key] = Validation.Copy(value)
			elseif type(value) == "table" and type(data[key]) == "table" then
				reconcile(data[key], value)
			end
		end
	end
end

function Profiles.IsDirty(entry: Types.Managed): boolean
	return next(entry._uncertain) ~= nil or not Handoff.Matches(entry._baseline, entry._profile.Data)
end

local function settle(entry: Types.Managed, data: Types.Profile, version: number)
	entry._baseline = data
	entry._version = version
	for marker, attempted in pairs(entry._uncertain) do
		if attempted <= version then
			entry._uncertain[marker] = nil
		end
	end
end

local function recognise(entry: Types.Managed, stored: Types.Record)
	local marker = stored.LastUpdate
	if marker and entry._uncertain[marker] == stored.Version then
		settle(entry, Validation.Copy(stored.Data), stored.Version)
	end
end

local function forget(entry: Types.Managed, row: Types.Record)
	for marker, attempted in pairs(entry._uncertain) do
		if attempted == row.Version and marker ~= row.LastUpdate then
			entry._uncertain[marker] = nil
		end
	end
end

local function prepare(entry: Types.Managed, closing: boolean)
	local hooked = entry._hooked
	entry._hooked = nil
	if not next(entry._saving) then
		return
	end
	local data = entry._profile.Data
	local isCopied, before = pcall(Validation.Copy, data)
	if hooked and Handoff.Matches(hooked.After, data) then
		before = hooked.Before
	end
	announce(entry._saving, closing)
	if isCopied and not Handoff.Matches(before, data) then
		entry._hooked = { Before = before, After = Validation.Copy(data) }
	end
end

local function isOnlyHooked(entry: Types.Managed): boolean
	local hooked = entry._hooked
	return hooked ~= nil
		and next(entry._uncertain) == nil
		and Handoff.Matches(hooked.Before, entry._baseline)
		and Handoff.Matches(hooked.After, entry._profile.Data)
end

local function refresh(state: Types.State, entry: Types.Managed, discard: boolean): (boolean, string?)
	local profile = entry._profile
	local before = if discard then Validation.Copy(profile.Data) else nil
	local row, reason = Decisions.Snapshot(state, profile.Key, function(stored)
		recognise(entry, stored)
	end)
	if not row then
		return false, reason
	end
	if
		not row.Owner
		or row.Owner.Token ~= profile.Token
		or not Records.IsActive(row, state._backend.Now())
	then
		return false, "SessionLost"
	end
	forget(entry, row)
	local isEdited = if before then not Handoff.Matches(before, profile.Data) else Profiles.IsDirty(entry)
	if isEdited and (row.Version == entry._version or not isOnlyHooked(entry)) then
		return false, "Conflict"
	end
	if discard or row.Version ~= entry._version then
		local copy = Validation.Copy(row.Data)
		table.clear(profile.Data)
		for key, value in pairs(copy) do
			profile.Data[key] = value
		end
		settle(entry, Validation.Copy(row.Data), row.Version)
		entry._hooked = nil
		announce(entry._refreshed)
	end
	return true, nil
end

local function save(state: Types.State, entry: Types.Managed, closing: boolean): (boolean, string?)
	local profile = entry._profile
	prepare(entry, closing)
	local dirty = Profiles.IsDirty(entry)
	if not dirty and not closing then
		return refresh(state, entry, false)
	end
	local snapshot = if dirty then Validation.Copy(profile.Data) else nil
	local marker = state._backend.Guid()
	local reason = "SessionLost"
	local function write(row: any, stored: any)
		reason = "SessionLost"
		if stored then
			recognise(entry, stored)
			forget(entry, row)
		end
		if
			not row
			or not row.Owner
			or row.Owner.Token ~= profile.Token
			or not Records.IsActive(row, state._backend.Now())
		then
			return nil
		end
		if dirty then
			if row.LastUpdate == marker then
				return nil
			end
			if row.Pending or row.Version ~= entry._version then
				reason = if row.Pending then "Busy" else "Conflict"
				return nil
			end
			row.Data = snapshot
			row.Version += 1
			row.LastUpdate = marker
			entry._uncertain[marker] = row.Version
		end
		if closing then
			row.Owner = nil
		end
		return row
	end
	local row = Records.Update(state, profile.Key, write, closing)
	if reason == "Busy" and row and row.Pending and row.LastUpdate ~= marker then
		local decision = Decisions.Resolve(state, row)
		if decision and decision.Status ~= "Preparing" then
			row = Records.Update(state, profile.Key, write, closing)
		end
	end
	if row and snapshot and row.LastUpdate == marker then
		settle(entry, snapshot, row.Version)
		entry._hooked = nil
		return true, nil
	end
	local isSaved = not dirty or not Profiles.IsDirty(entry)
	if closing and isSaved and row and not row.Owner then
		return true, nil
	end
	if dirty and isSaved and reason == "Conflict" then
		return save(state, entry, closing)
	end
	if reason == "Conflict" and isOnlyHooked(entry) then
		local isRefreshed, failure = refresh(state, entry, false)
		if not isRefreshed then
			return false, failure
		end
		return save(state, entry, closing)
	end
	return false, reason
end

local function run(
	state: Types.State,
	entry: Types.Managed,
	operation: string,
	discard: boolean?
): (boolean, string?)
	if entry._endReason then
		return false, entry._endReason
	end
	if entry._busy then
		return false, "Busy"
	end
	local closing = operation == "Close"
	entry._busy = true
	entry._ending = closing
	local ok, success, reason = pcall(function(): (boolean, string?)
		if operation == "Refresh" then
			return refresh(state, entry, discard == true)
		end
		return save(state, entry, closing)
	end)
	entry._busy = false
	entry._ending = false
	if not ok then
		error(success, 0)
	end
	if success and closing then
		Profiles.Finish(state, entry, "Closed")
	elseif reason == "SessionLost" then
		Profiles.Finish(state, entry, reason)
	end
	return success, reason
end

function Profiles.Attach(
	state: Types.State,
	key: string,
	row: Types.Record,
	template: Types.Profile
): Types.ProfileSession
	local owner = assert(row.Owner)
	local token = owner.Token
	local profile = { Key = key, Token = token, Data = Validation.Copy(row.Data) } :: Types.ProfileSession
	local entry: Types.Managed = {
		_profile = profile,
		_expires = owner.Expires,
		_nextSave = state._backend.Now() + state._autoSave,
		_version = row.Version,
		_baseline = Validation.Copy(row.Data),
		_uncertain = {},
		_busy = false,
		_ending = false,
		_listeners = {},
		_saving = {},
		_refreshed = {},
	}
	function profile.IsActive(_self: Types.ProfileSession)
		return not entry._ending
			and not entry._draining
			and not entry._endReason
			and state._tokens[token] == key
			and state._backend.Now() < entry._expires
	end
	function profile.Reconcile(_self: Types.ProfileSession)
		assert(profile:IsActive(), "inactive session")
		reconcile(profile.Data, template)
	end
	function profile.SaveAsync(_self: Types.ProfileSession)
		return run(state, entry, "Save")
	end
	function profile.RefreshAsync(_self: Types.ProfileSession, discard: boolean?)
		return run(state, entry, "Refresh", discard)
	end
	function profile.EndSessionAsync(_self: Types.ProfileSession)
		return run(state, entry, "Close")
	end
	function profile.OnMessage(_self: Types.ProfileSession, handler: Types.MessageHandler)
		return Messages.Listen(state, entry, handler)
	end
	function profile.OnSessionEnd(_self: Types.ProfileSession, callback: (string) -> ())
		assert(type(callback) == "function", "expected a callback")
		if entry._endReason then
			notify(callback, entry._endReason)
		else
			entry._listeners[callback] = true
		end
		return function()
			entry._listeners[callback] = nil
		end
	end
	function profile.OnSave(_self: Types.ProfileSession, callback: (boolean) -> ())
		assert(type(callback) == "function", "expected a callback")
		if not entry._endReason then
			entry._saving[callback] = true
		end
		return function()
			entry._saving[callback] = nil
		end
	end
	function profile.OnRefresh(_self: Types.ProfileSession, callback: () -> ())
		assert(type(callback) == "function", "expected a callback")
		if not entry._endReason then
			entry._refreshed[callback] = true
		end
		return function()
			entry._refreshed[callback] = nil
		end
	end
	state._profiles[key] = entry
	return table.freeze(profile)
end

function Profiles.Flush(state: Types.State, keys: { string }): string?
	for _, key in ipairs(keys) do
		local entry = state._profiles[key]
		if entry then
			if entry._busy then
				return "Busy"
			end
			if not entry._profile:IsActive() then
				return "SessionLost"
			end
			if Profiles.IsDirty(entry) then
				local success, reason = entry._profile:SaveAsync()
				if not success then
					return reason or "Conflict"
				end
			end
		end
	end
	return nil
end

function Profiles.Sync(state: Types.State, keys: { string })
	for _, key in ipairs(keys) do
		local entry = state._profiles[key]
		if entry and not entry._busy then
			local ok, success, reason = pcall(entry._profile.RefreshAsync, entry._profile)
			if not ok or (not success and reason ~= "Busy") then
				warn("Accord profile refresh failed", key, reason or success)
			end
		end
	end
end

function Profiles.Observe(state: Types.State, key: string, id: string, decision: Types.Transaction)
	local entry = state._profiles[key]
	if not entry or entry._watching == id then
		return
	end
	if decision.Status == "Committed" then
		Profiles.Sync(state, { key })
		return
	end
	local backend = state._backend
	local defer = backend.Defer
	if not defer or decision.Status ~= "Preparing" then
		return
	end
	entry._watching = id
	defer(function()
		while entry._watching == id and not entry._endReason do
			backend.Wait(state._poll)
			if entry._endReason or entry._watching ~= id then
				return
			end
			local ok, latest = pcall(Decisions.Lookup, state, id)
			if not ok or not latest or latest.Status ~= "Preparing" then
				entry._watching = nil
				if ok and latest and latest.Status == "Committed" then
					Profiles.Sync(state, { key })
				end
				return
			end
		end
	end)
end

return Profiles
