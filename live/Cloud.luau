--!strict

local fs = require("@lune/fs")
local net = require("@lune/net")
local process = require("@lune/process")
local serde = require("@lune/serde")
local task = require("@lune/task")

local Cloud = {}
Cloud.Universe = process.env.ACCORD_UNIVERSE_ID or ""
Cloud.Place = process.env.ACCORD_PLACE_ID or ""

local base = "https://apis.roblox.com"
local key = ""

function Cloud.Init(keyPath: string)
	assert(Cloud.Universe:match("^%d+$"), "set ACCORD_UNIVERSE_ID to the test universe ID")
	assert(Cloud.Place:match("^%d+$"), "set ACCORD_PLACE_ID to the test place ID")
	key = (fs.readFile(keyPath):gsub("%s+$", ""))
	assert(#key > 0, "empty API key")
end

local function call(method: net.HttpMethod, url: string, body: any?): any
	for attempt = 1, 6 do
		local response = net.request({
			url = url,
			method = method,
			headers = { ["x-api-key"] = key, ["content-type"] = "application/json" },
			body = if body ~= nil then serde.encode("json", body) else nil,
		})
		if response.statusCode == 429 or response.statusCode >= 500 then
			task.wait(2 ^ attempt)
			continue
		end
		assert(response.ok, ("%s %s -> %d %s"):format(method, url, response.statusCode, response.body))
		return if #response.body > 0 then serde.decode("json", response.body) else nil
	end
	error("request kept failing: " .. url)
end

function Cloud.Upload(contents: string): string
	local input = call(
		"POST",
		("%s/cloud/v2/universes/%s/luau-execution-session-task-binary-inputs"):format(base, Cloud.Universe),
		{ size = #contents }
	)
	local response = net.request({ url = input.uploadUri, method = "PUT", body = contents })
	assert(response.ok, "binary upload failed: " .. response.statusCode)
	return input.path
end

function Cloud.Start(script: string, binaryInput: string?, timeoutSeconds: number?): string
	local created = call(
		"POST",
		("%s/cloud/v2/universes/%s/places/%s/luau-execution-session-tasks"):format(
			base,
			Cloud.Universe,
			Cloud.Place
		),
		{ script = script, binaryInput = binaryInput, timeout = ("%ds"):format(timeoutSeconds or 300) }
	)
	return created.path
end

function Cloud.Get(path: string): any
	return call("GET", ("%s/cloud/v2/%s"):format(base, path))
end

function Cloud.Logs(path: string): { string }
	local lines = {}
	local page = call("GET", ("%s/cloud/v2/%s/logs?view=STRUCTURED"):format(base, path))
	for _, entry in ipairs(page.luauExecutionSessionTaskLogs or {}) do
		for _, message in ipairs(entry.structuredMessages or {}) do
			table.insert(lines, message.message)
		end
		for _, message in ipairs(entry.messages or {}) do
			table.insert(lines, message)
		end
	end
	return lines
end

function Cloud.Wait(path: string): any
	while true do
		local current = Cloud.Get(path)
		if current.state ~= "QUEUED" and current.state ~= "PROCESSING" then
			return current
		end
		task.wait(2)
	end
end

function Cloud.Template(script: string, values: { [string]: any }): string
	return ("local Input = game:GetService(\"HttpService\"):JSONDecode(%q)\n"):format(
		serde.encode("json", values)
	) .. script
end

return Cloud
