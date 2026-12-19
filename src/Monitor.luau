--!strict

local Types = require("./Types")
local Monitor = {}

type Listener = (string, string, string) -> ()
local errors: { [Listener]: boolean } = {}
local changes: { [Listener]: boolean } = {}

local function listen(group: { [Listener]: boolean }, callback: Listener): Types.Disconnect
	assert(type(callback) == "function", "expected callback")
	group[callback] = true
	return function()
		group[callback] = nil
	end
end

function Monitor.OnError(callback: Listener): Types.Disconnect
	return listen(errors, callback)
end

function Monitor.OnHealthChanged(callback: Listener): Types.Disconnect
	return listen(changes, callback)
end

function Monitor.New(name: string, defer: (() -> ()) -> ())
	local failed: { [string]: boolean } = {}
	local function health(): string
		return if next(failed) then "Degraded" else "Healthy"
	end
	local function emit(group: { [Listener]: boolean }, operation: string, detail: string)
		for callback in pairs(group) do
			defer(function()
				callback(name, operation, detail)
			end)
		end
	end
	local function report(operation: string, failure: string?)
		local previous = health()
		if failure then
			emit(errors, operation, failure)
		end
		if operation == "Delivery" or operation == "Session" or operation == "Transform" then
			return
		end
		if failure then
			failed[operation] = true
		else
			failed[operation] = nil
		end
		local current = health()
		if current ~= previous then
			emit(changes, current, operation)
		end
	end
	return report, health
end

return Monitor
