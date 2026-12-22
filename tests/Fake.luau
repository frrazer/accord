--!strict

local Fake = {}

local function clone(value: any): any
	if type(value) ~= "table" then
		return value
	end
	local result: { [any]: any } = {}
	for key, entry in pairs(value) do
		result[key] = clone(entry)
	end
	return result
end

function Fake.New(Engine: any)
	local world: any = {
		Time = 100,
		Rows = {},
		History = {},
		Servers = {},
		Writes = 0,
		Serial = 0,
		Drops = 0,
		Reads = 0,
		Updates = 0,
		Sends = 0,
		ReleaseRequests = 0,
		Waits = 0,
		Throttles = 0,
		Lost = 0,
		Memory = {},
		MemoryWrites = 0,
		MemoryReads = 0,
	}
	function world.Server(self: any, name: string, options: any?)
		local memory = {
			Spawn = function(run: () -> ())
				if not self.DelayMemory then
					run()
				end
			end,
			Put = function(ticket: string, packet: any, lifetime: number)
				self.MemoryWrites += 1
				if self.MemoryWriteError then
					error("memory unavailable")
				end
				self.Memory[ticket] = { Packet = clone(packet), Expires = self.Time + lifetime }
				return true
			end,
			Get = function(ticket: string)
				self.MemoryReads += 1
				if self.MemoryReadError then
					error("memory unavailable")
				end
				local entry = self.Memory[ticket]
				if not entry or entry.Expires <= self.Time then
					return nil
				end
				local packet = clone(entry.Packet)
				if self.EditPacket then
					self.EditPacket(packet)
				end
				return packet
			end,
		}
		local backend = {
			Report = self.Report,
			Notify = function(target: string, key: string)
				local peer = self.Servers[target]
				if peer and not self.DropNotify then
					peer:ProcessMessagesAsync(key)
				end
			end,
			ListReceipts = function()
				local ids = {}
				for key in pairs(self.Rows) do
					if key:sub(1, 4) == "t:E_" then
						table.insert(ids, key:sub(3))
					end
				end
				return ids
			end,
			ListVersions = function(key: string, limit: number)
				local list = {}
				local entries = self.History[key] or {}
				for i = #entries, math.max(1, #entries - limit + 1), -1 do
					table.insert(
						list,
						{ Version = tostring(i), CreatedTime = entries[i].CreatedTime, IsDeleted = false }
					)
				end
				return list
			end,
			GetVersion = function(key: string, version: string)
				local item = (self.History[key] or {})[tonumber(version)]
				return item and clone(item.Row)
			end,
			Memory = if self.UseMemoryStore and (not options or options.UseMemoryStore ~= false)
				then memory
				else nil,
			Server = name,
			Parallel = self.Parallel,
			Defer = self.Defer,
			Now = function()
				return self.Time
			end,
			Wait = function(seconds: number)
				self.Waits += 1
				if self.Sleep then
					self.Sleep(seconds)
				else
					self.Time += seconds
				end
			end,
			Guid = function()
				self.Serial += 1
				return tostring(self.Serial)
			end,
			Remove = function(key: string)
				self.Rows[key] = nil
			end,
			Available = function(isWrite: boolean, reserve: number)
				return not self.Budget or self.Budget(isWrite, reserve)
			end,
			CanRetry = function(failure: any)
				return failure == "throttled" or failure == "ambiguous"
			end,
			Get = function(key: string)
				self.Reads += 1
				if self.Network then
					self.Network(name, "Get", key)
				end
				local snapshot = clone(self.Rows[key])
				if self.AfterGet then
					self.AfterGet(key)
				end
				if self.Network then
					self.Network(name, "Reply", key)
				end
				return snapshot
			end,
			Update = function(key: string, change: (any) -> any)
				self.Updates += 1
				if self.Network then
					self.Network(name, "Update", key)
				end
				local before = self.Rows[key]
				local row = change(clone(before))
				if row and (self.BeforeWrite or self.Network) then
					if self.BeforeWrite then
						self.BeforeWrite(key)
					end
					if self.Network then
						self.Network(name, "Commit", key)
					end
					if before ~= self.Rows[key] then
						row = change(clone(self.Rows[key]))
					end
				end
				if row and self.Late then
					local late, base = self.Late, self.Rows[key]
					self.Late = nil
					late(function()
						if self.Rows[key] == base then
							self.Rows[key] = clone(row)
						end
					end)
					error("lost response", 0)
				end
				if row then
					self.Rows[key] = clone(row)
					if self.TrackHistory and key:sub(1, 2) == "p:" then
						self.History[key] = self.History[key] or {}
						table.insert(self.History[key], { Row = clone(row), CreatedTime = self.Time * 1000 })
					end
					self.Writes += 1
					if self.AfterWrite then
						self.AfterWrite(key)
					end
					if self.Lost > 0 then
						self.Lost -= 1
						error("ambiguous", 0)
					end
					if self.Crash == self.Writes then
						error("lost response")
					end
				end
				local saved = clone(self.Rows[key])
				if self.Network then
					self.Network(name, if row then "Saved" else "Reply", key)
				end
				return saved
			end,
			RequestRelease = function(target: string, key: string, token: string)
				self.ReleaseRequests += 1
				if self.RequestRelease then
					self.RequestRelease(target, key, token)
					return
				end
				local peer = self.Servers[target]
				if peer then
					peer:RequestReleaseAsync(key, token)
				end
			end,
			Send = function(target: string, id: string, key: string, _timeout: number, ticket: string?)
				self.Sends += 1
				if self.Deliver then
					self.Deliver(target, id, key, ticket)
					return
				end
				if self.Drops > 0 then
					self.Drops -= 1
					return
				end
				local peer = self.Servers[target]
				if peer then
					peer:ReceiveAsync(id, key, ticket)
				end
			end,
		}
		local peer =
			Engine.New(backend, options or { LeaseSeconds = 60, TimeoutSeconds = 8, PollSeconds = 1 })
		self.Servers[name] = peer
		return peer
	end
	return world
end

return Fake
