--!strict

local Handoff = require("./Handoff")
local Records = require("./Records")
local Types = require("./Types")
local Validation = require("./Validation")

local Messages = {}

local function deliver(state: Types.State, key: string, entry: Types.Managed, handler: Types.MessageHandler)
	local backend = state._backend
	local inbox = "m:" .. key
	local queue = backend.Get(inbox) or {}
	for index, message in ipairs(queue) do
		if index > 8 or not entry._profile:IsActive() or entry._handler ~= handler then
			break
		end
		if handler(message.Id, Validation.Copy(message.Data)) ~= true then
			break
		end
		if not entry._profile:IsActive() or entry._handler ~= handler then
			break
		end
		local isDirty = next(entry._uncertain) ~= nil
			or not Handoff.Matches(entry._baseline, entry._profile.Data)
		if isDirty and not entry._profile:SaveAsync() then
			break
		end
		if not entry._profile:IsActive() then
			break
		end
		backend.Update(inbox, function(current: any)
			if not current or not current[1] or current[1].Nonce ~= message.Nonce then
				return nil
			end
			table.remove(current, 1)
			return current
		end)
	end
end

function Messages.ProcessAsync(state: Types.State, key: string)
	local entry = state._profiles[key]
	if not entry or not entry._handler or entry._delivering or not entry._profile:IsActive() then
		return
	end
	entry._delivering = true
	local ok, failure = pcall(function()
		deliver(state, key, entry, assert(entry._handler))
		return true
	end)
	entry._delivering = nil
	if not ok then
		error(failure, 0)
	end
end

function Messages.Wake(state: Types.State, key: string)
	local defer = state._backend.Defer
	if defer and state._profiles[key] then
		defer(function()
			local ok, failure = pcall(function()
				Messages.ProcessAsync(state, key)
				return true
			end)
			if not ok then
				warn("Accord message delivery failed", failure)
				if state._backend.Report then
					state._backend.Report("Delivery", tostring(failure))
				end
			end
		end)
	end
end

function Messages.Listen(
	state: Types.State,
	entry: Types.Managed,
	handler: Types.MessageHandler
): Types.Disconnect
	assert(entry._profile:IsActive(), "inactive session")
	assert(type(handler) == "function" and not entry._handler, "expected one message handler")
	entry._handler = handler
	Messages.Wake(state, entry._profile.Key)
	return function()
		if entry._handler == handler then
			entry._handler = nil
		end
	end
end

function Messages.SendAsync(
	state: Types.State,
	key: string,
	id: string,
	data: Types.Profile
): (boolean, string?)
	Validation.CheckId(key)
	Validation.CheckId(id)
	assert(type(data) == "table", "expected message data")
	local backend = state._backend
	local payload = Validation.Copy(data, 0, { Remaining = 16384 })
	local nonce = backend.Guid()
	local row = Records.Get(state, key)
	if not row then
		return false, "Missing"
	end
	local queue = backend.Update("m:" .. key, function(old: any)
		local current = old or {}
		for _, message in ipairs(current) do
			if message.Id == id then
				return nil
			end
		end
		if #current >= 32 then
			return nil
		end
		table.insert(current, { Id = id, Nonce = nonce, Data = payload })
		return current
	end)
	for _, message in ipairs(queue) do
		if message.Id == id then
			if not Handoff.Matches(message.Data, payload) then
				return false, "Conflict"
			end
			if state._profiles[key] then
				Messages.Wake(state, key)
			elseif backend.Notify and row.Owner and Records.IsActive(row, backend.Now()) then
				pcall(backend.Notify, row.Owner.Server, key)
			end
			return true, nil
		end
	end
	return false, "Full"
end

return Messages
