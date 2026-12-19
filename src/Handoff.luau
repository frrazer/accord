--!strict

local Types = require("./Types")
local Handoff = {}

export type Delivery = { Ticket: string, Key: string, IsReady: boolean }

function Handoff.Start(state: Types.State, id: string, proposal: Types.Transaction): Delivery?
	local backend = state._backend
	local memory = backend.Memory
	if not memory or proposal.Status ~= "Preparing" then
		return nil
	end
	for _, key in ipairs(proposal.Keys) do
		local part = proposal.Plan[key]
		if not part.Server or part.Server == backend.Server then
			continue
		end
		local ticket = backend.Guid()
		local delivery = { Ticket = ticket, Key = key, IsReady = false }
		local packet = { Id = id, Key = key, Ticket = ticket, Change = part, Deadline = proposal.Deadline }
		proposal.Ticket = ticket
		local lifetime = math.clamp(math.ceil(state._timeout), 1, 60)
		memory.Spawn(function()
			local didRun, didWrite = pcall(memory.Put, ticket, packet, lifetime)
			delivery.IsReady = didRun and didWrite
		end)
		return delivery
	end
	return nil
end

function Handoff.Read(state: Types.State, id: string, key: string, ticket: string?): Types.Change?
	local backend = state._backend
	local memory = backend.Memory
	if not memory or type(ticket) ~= "string" or #ticket > 48 or not ticket:match("^[%x%-]+$") then
		return nil
	end
	local didRead, packet = pcall(memory.Get, ticket)
	if
		not didRead
		or type(packet) ~= "table"
		or packet.Ticket ~= ticket
		or packet.Id ~= id
		or packet.Key ~= key
	then
		return nil
	end
	local part = packet.Change
	if
		type(part) ~= "table"
		or part.IsReady ~= nil
		or part.Server ~= backend.Server
		or type(part.Data) ~= "table"
		or type(part.Version) ~= "number"
		or type(packet.Deadline) ~= "number"
		or not (packet.Deadline > backend.Now() and packet.Deadline < math.huge)
	then
		return nil
	end
	return part
end

function Handoff.Matches(left: any, right: any): boolean
	if left == right then
		return true
	end
	if type(left) ~= "table" or type(right) ~= "table" then
		return false
	end
	for key, value in pairs(left) do
		if not Handoff.Matches(value, right[key]) then
			return false
		end
	end
	for key in pairs(right) do
		if left[key] == nil then
			return false
		end
	end
	return true
end

return Handoff
