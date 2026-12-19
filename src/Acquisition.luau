--!strict

local Decisions = require("./Decisions")
local Profiles = require("./Profiles")
local Sessions = require("./Sessions")
local Types = require("./Types")
local Validation = require("./Validation")

local Acquisition = {}

function Acquisition.OpenAsync(
	state: Types.State,
	key: string,
	default: Types.Profile,
	stop: (() -> string?)?
): (string?, string?, Types.Record?)
	local prior = state._profiles[key]
	if prior then
		if prior._busy or prior._draining or prior._profile:IsActive() then
			return nil, "Locked", nil
		end
		Profiles.Finish(state, prior, "SessionLost")
	end
	local token, reason, row = Sessions.OpenAsync(state, key, default, stop)
	if reason == "Busy" and row and row.Pending and not (stop and stop()) then
		local decision = Decisions.Resolve(state, row)
		if decision and decision.Status ~= "Preparing" then
			return Sessions.OpenAsync(state, key, default, stop)
		end
	end
	return token, reason, row
end

local function acquire(
	state: Types.State,
	key: string,
	template: Types.Profile,
	cancel: (() -> string?)?
): (Types.ProfileSession?, string?)
	local backend = state._backend
	local timeout = state._acquireTimeout
	local deadline = backend.Now() + timeout
	local function stop(): string?
		local reason = cancel and cancel()
		if reason then
			return reason
		end
		return if timeout > 0 and backend.Now() >= deadline then "Timeout" else nil
	end
	local delay = 1
	local requested: string? = nil
	local nextRequest = 0
	while true do
		local stopped = stop()
		if stopped then
			return nil, stopped
		end
		local token, reason, row = Acquisition.OpenAsync(state, key, template, stop)
		stopped = stop()
		if stopped then
			if token then
				Sessions.CloseAsync(state, token)
			end
			return nil, stopped
		end
		if token and row then
			local profile = Profiles.Attach(state, key, row, template)
			state._profiles[key]._cancel = cancel
			return profile, nil
		end
		if timeout == 0 or (reason ~= "Locked" and reason ~= "Busy") then
			return nil, reason
		end
		local localOwner = state._profiles[key]
		if localOwner and not localOwner._ending and not localOwner._draining then
			return nil, "Locked"
		end
		local owner = row and row.Owner
		if owner and owner.Expires > backend.Now() then
			if owner.Server == backend.Server then
				return nil, "Locked"
			end
			local request = backend.RequestRelease
			if request and (owner.Token ~= requested or backend.Now() >= nextRequest) then
				requested = owner.Token
				nextRequest = backend.Now() + 15
				pcall(request, owner.Server, key, owner.Token)
			end
		end
		local wake = math.min(deadline, backend.Now() + delay)
		if owner and owner.Expires > backend.Now() then
			wake = math.min(wake, owner.Expires)
		end
		while backend.Now() < wake and not stop() do
			backend.Wait(math.min(0.25, wake - backend.Now()))
		end
		delay = math.min(5, delay * 2)
	end
end

function Acquisition.StartAsync(
	state: Types.State,
	key: string,
	default: Types.Profile?,
	cancel: (() -> string?)?
): (Types.ProfileSession?, string?)
	Validation.CheckId(key)
	if state._acquiring[key] or state._opening[key] then
		return nil, "Locked"
	end
	local template = Validation.Copy(default or state._template)
	state._acquiring[key] = true
	local ok, result, reason = pcall(acquire, state, key, template, cancel)
	state._acquiring[key] = nil
	if not ok then
		error(result, 0)
	end
	return result, reason
end

return Acquisition
