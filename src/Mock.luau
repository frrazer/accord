--!strict

local Validation = require("./Validation")
local Types = require("./Types")
local Mock = {}

function Mock.New(now: () -> number, defer: (() -> ()) -> ())
	local rows: { [string]: any } = {}
	local history: { [string]: { any } } = {}
	local subscribers: { [string]: (any) -> () } = {}
	local serial = 0
	local mock = {}
	function mock.GetAsync(_self: any, key: string, _options: any?)
		return if rows[key] then Validation.Copy(rows[key]) else nil
	end
	function mock.UpdateAsync(_self: any, key: string, transform: (any) -> any)
		local prior = rows[key]
		local changed = transform(if prior then Validation.Copy(prior) else nil)
		if changed then
			assert(rows[key] == prior, "mock transform yielded")
			rows[key] = Validation.Copy(changed)
			if key:sub(1, 2) == "p:" then
				serial += 1
				local list = history[key] or {}
				history[key] = list
				table.insert(
					list,
					1,
					{ Version = tostring(serial), CreatedTime = now() * 1000, Row = rows[key] }
				)
				if #list > 100 then
					table.remove(list)
				end
			end
		end
		return changed
	end
	function mock.RemoveAsync(_self: any, key: string)
		rows[key] = nil
	end
	function mock.ListVersions(key: string, limit: number): { Types.VersionInfo }
		local result = {}
		for i, item in ipairs(history[key] or {}) do
			if i > limit then
				break
			end
			table.insert(
				result,
				{ Version = item.Version, CreatedTime = item.CreatedTime, IsDeleted = false }
			)
		end
		return result
	end
	function mock.GetVersionAsync(_self: any, key: string, version: string)
		for _, item in ipairs(history[key] or {}) do
			if item.Version == version then
				return Validation.Copy(item.Row)
			end
		end
		return nil
	end
	function mock.ListReceipts(): { string }
		local ids = {}
		for key in pairs(rows) do
			if key:sub(1, 4) == "t:E_" then
				table.insert(ids, key:sub(3))
			end
		end
		return ids
	end
	function mock.PublishAsync(_self: any, topic: string, data: any)
		local subscriber = subscribers[topic]
		if subscriber then
			local packet = Validation.Copy(data)
			defer(function()
				subscriber({ Data = packet })
			end)
		end
	end
	function mock.SubscribeAsync(_self: any, topic: string, subscriber: (any) -> ())
		subscribers[topic] = subscriber
		return {
			Disconnect = function()
				subscribers[topic] = nil
			end,
		}
	end
	return mock
end

return Mock
