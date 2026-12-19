--!strict

local DataStoreService = game:GetService("DataStoreService")
local MemoryStoreService = game:GetService("MemoryStoreService")
local MessagingService = game:GetService("MessagingService")
local HttpService = game:GetService("HttpService")
local RunService = game:GetService("RunService")
local Players = game:GetService("Players")
local Adapter = require(script.Adapter)
local Engine = require(script.Engine)
local Types = require(script.Types)
local Mock = require(script.Mock)
local Monitor = require(script.Monitor)
local Messages = require(script.Messages)
export type Metrics = Types.Metrics
export type Options = Types.Options
export type Result = Types.Result
export type Store = Types.Store
export type Transform = Types.Transform
export type Profile = Types.Profile
export type ProfileSession = Types.ProfileSession
export type View = Types.View
export type VersionInfo = Types.VersionInfo

local Accord = {}
Accord.OnError = Monitor.OnError
Accord.OnHealthChanged = Monitor.OnHealthChanged
local mocks: { [string]: any } = {}
local stores: { [Store]: boolean } = {}

if RunService:IsServer() then
	game:BindToClose(function()
		local active = {}
		for store in pairs(stores) do
			table.insert(active, store)
		end
		Adapter.Parallel(#active, function(index)
			active[index]:Destroy()
		end)
	end)
end

local function guid(): string
	return HttpService:GenerateGUID(false)
end

local function create(name: string, options: Options?, mock: any?): Store
	assert(RunService:IsServer(), "Accord is server-only")
	local cleanupSeconds = if options and options.CleanupSeconds ~= nil then options.CleanupSeconds else 120
	assert(
		cleanupSeconds == 0 or (cleanupSeconds >= 10 and cleanupSeconds < math.huge),
		"invalid cleanup interval"
	)
	local dataStore: any = mock or DataStoreService:GetDataStore(name)
	local messaging: any = mock or MessagingService
	local function defer(run: () -> ())
		task.defer(run)
	end
	local report, health = Monitor.New(name, defer)
	local function service(operation: string, run: () -> any): any
		local ok, value = pcall(run)
		if not ok then
			report(operation, tostring(value))
			error(value, 0)
		end
		report(operation, nil)
		return value
	end
	local reads = Instance.new("DataStoreGetOptions")
	reads.UseCache = false
	local server = guid()
	local prefix = "Accord-"
	local metrics: Metrics = {
		Reads = 0,
		Updates = 0,
		Removes = 0,
		Messages = 0,
		BudgetWaits = 0,
		MemoryReads = 0,
		MemoryWrites = 0,
		MemoryHits = 0,
		MemoryFallbacks = 0,
	}
	local pending: { [string]: boolean } = {}
	local function publish(target: string, packet: { [string]: string }): boolean
		metrics.Messages += 1
		local isSuccessful, failure = pcall(function()
			messaging:PublishAsync(prefix .. target, packet)
		end)
		if not isSuccessful then
			report("Publish", tostring(failure))
			warn("Accord notification failed", failure)
		else
			report("Publish", nil)
		end
		return isSuccessful
	end
	local receiptPages: DataStoreKeyPages? = nil
	local backend: Types.Backend = {
		Server = server,
		Parallel = Adapter.Parallel,
		Defer = defer,
		Report = report,
		Notify = function(target: string, key: string)
			publish(target, { Inbox = key })
		end,
		ListVersions = function(key: string, limit: number)
			return service("ListVersions", function()
				if mock then
					return mock.ListVersions(key, limit)
				end
				local pages = dataStore:ListVersionsAsync(key, Enum.SortDirection.Descending, nil, nil, limit)
				local versions = {}
				for _, item in ipairs(pages:GetCurrentPage()) do
					table.insert(
						versions,
						{ Version = item.Version, CreatedTime = item.CreatedTime, IsDeleted = item.IsDeleted }
					)
				end
				return versions
			end)
		end,
		GetVersion = function(key: string, version: string)
			return service("GetVersion", function()
				return dataStore:GetVersionAsync(key, version)
			end)
		end,
		ListReceipts = function()
			return service("ListReceipts", function()
				if mock then
					return mock.ListReceipts()
				end
				local pages = receiptPages
				receiptPages = nil
				if pages then
					pages:AdvanceToNextPageAsync()
				else
					pages = dataStore:ListKeysAsync("t:E_", 10, nil, true)
				end
				assert(pages, "receipt listing unavailable")
				local ids = {}
				for _, item in ipairs(pages:GetCurrentPage()) do
					table.insert(ids, item.KeyName:sub(3))
				end
				if not pages.IsFinished then
					receiptPages = pages
				end
				return ids
			end)
		end,
		Memory = if not mock
				and options
				and options.UseMemoryStore == true
			then Adapter.Memory(name, metrics, MemoryStoreService, HttpService)
			else nil,
		Remove = function(key: string)
			service("Remove", function()
				assert(
					mock
						or DataStoreService:GetRequestBudgetForRequestType(
								Enum.DataStoreRequestType.StandardRemove
							)
							> 0,
					"removal budget exhausted"
				)
				metrics.Removes += 1
				dataStore:RemoveAsync(key)
				return true
			end)
		end,
		Available = function(isWrite: boolean, reserve: number)
			if mock then
				return true
			end
			local hasRead = DataStoreService:GetRequestBudgetForRequestType(
				Enum.DataStoreRequestType.StandardRead
			) > reserve
			local isAvailable = hasRead
				and (
					not isWrite
					or DataStoreService:GetRequestBudgetForRequestType(
							Enum.DataStoreRequestType.StandardWrite
						)
						> reserve
				)
			if not isAvailable then
				metrics.BudgetWaits += 1
			end
			return isAvailable
		end,
		CanRetry = function(failure: any)
			local message = string.lower(tostring(failure))
			return string.find(message, "throttl") ~= nil
				or string.find(message, "timeout") ~= nil
				or string.find(message, "timed out") ~= nil
				or string.find(message, "connect") ~= nil
				or string.find(message, "5%d%d") ~= nil
				or string.find(message, "429") ~= nil
				or string.find(message, "queue") ~= nil
		end,
		Now = os.time,
		Wait = function(seconds)
			task.wait(seconds)
		end,
		Guid = guid,
		Get = function(key: string)
			metrics.Reads += 1
			local value = dataStore:GetAsync(key, reads)
			return value
		end,
		Update = function(key: string, transform: (any) -> any)
			local observed: any = nil
			metrics.Updates += 1
			local value = dataStore:UpdateAsync(key, function(old: any, info: DataStoreKeyInfo?)
				observed = old
				local nextRow = transform(old)
				if nextRow == nil then
					return nil
				end
				local userId = tonumber(string.match(key, "^[pm]:User_(%d+)$") or "")
				local users = if info then table.clone(info:GetUserIds()) else {}
				if userId and not table.find(users, userId) then
					table.insert(users, userId)
				end
				return nextRow, users, if info then info:GetMetadata() else {}
			end)
			return value or observed
		end,
		RequestRelease = function(target: string, key: string, token: string)
			publish(target, { Key = key, Release = token })
		end,
		Send = function(target: string, id: string, key: string, timeout: number, ticket: string?)
			local nonce = guid()
			pending[nonce] = false
			local packet: { [string]: string } = { Id = id, Key = key, Reply = server, Nonce = nonce }
			if ticket then
				packet.Ticket = ticket
			end
			local sent = publish(target, packet)
			local deadline = os.clock() + timeout
			while sent and pending[nonce] == false and os.clock() < deadline do
				task.wait()
			end
			pending[nonce] = nil
			return sent
		end,
	}

	local engine = Engine.New(backend, options)
	local function receive(message: any)
		local data = message.Data
		if type(data) == "table" then
			if type(data.Inbox) == "string" then
				Messages.Wake(engine._state, data.Inbox)
				return
			end
			if type(data.Ack) == "string" then
				if pending[data.Ack] ~= nil then
					pending[data.Ack] = true
				end
				return
			end
			local isSuccessful, failure = pcall(function()
				if data.Release ~= nil then
					if type(data.Key) == "string" and type(data.Release) == "string" then
						engine:RequestReleaseAsync(data.Key, data.Release)
					end
					return true
				end
				if type(data.Id) ~= "string" or type(data.Key) ~= "string" then
					return true
				end
				engine:ReceiveAsync(data.Id, data.Key, data.Ticket)
				if
					type(data.Reply) == "string"
					and data.Reply:match("^[%x%-]+$")
					and #data.Reply == 36
					and type(data.Nonce) == "string"
					and #data.Nonce == 36
				then
					publish(data.Reply, { Ack = data.Nonce })
				end
				return true
			end)
			if not isSuccessful then
				report("Delivery", tostring(failure))
				warn("Accord participant failed", failure)
			end
		end
	end
	local connection = service("Subscribe", function()
		return messaging:SubscribeAsync(prefix .. server, receive)
	end)
	local isAlive = true
	local closing = false
	local renewals: { [string]: thread } = {}
	local function check()
		assert(isAlive and not closing, "Accord store is closed")
	end
	local store = {}
	function store.GetHealth(_self: Store)
		return health()
	end
	function store.ViewAsync(_self: Store, key: string)
		check()
		return engine:ViewAsync(key)
	end
	function store.EditOfflineAsync(
		_self: Store,
		key: string,
		version: number,
		transform: (Profile) -> boolean
	)
		check()
		return engine:EditOfflineAsync(key, version, transform)
	end
	function store.ListVersionsAsync(_self: Store, key: string, limit: number?)
		check()
		return engine:ListVersionsAsync(key, limit)
	end
	function store.ReadVersionAsync(_self: Store, key: string, version: string)
		check()
		return engine:ReadVersionAsync(key, version)
	end
	function store.RestoreVersionAsync(_self: Store, key: string, version: string, expected: number)
		check()
		return engine:RestoreVersionAsync(key, version, expected)
	end
	function store.MessageAsync(_self: Store, key: string, id: string, data: Profile)
		check()
		return engine:MessageAsync(key, id, data)
	end
	local cleaning = false
	function store.CleanupAsync(_self: Store)
		check()
		if cleaning then
			return 0
		end
		cleaning = true
		local ok, count = pcall(engine.CleanupAsync, engine)
		cleaning = false
		if not ok then
			error(count, 0)
		end
		return count
	end
	function store.GetMetrics(_self: Store): Metrics
		return table.clone(metrics)
	end
	function store.NewId(_self: Store, retentionSeconds: number)
		check()
		return engine:NewId(retentionSeconds)
	end
	function store.FinalizeAsync(_self: Store, id: string)
		check()
		return engine:FinalizeAsync(id)
	end
	function store.CollectAsync(_self: Store, id: string)
		check()
		return engine:CollectAsync(id)
	end
	local function renew(key: string, token: string)
		renewals[token] = task.defer(function()
			local delay = engine._state._lease / 3
			while isAlive and engine._state._tokens[token] do
				task.wait(delay)
				if not isAlive or not engine._state._tokens[token] then
					break
				end
				local isSuccessful, hasRenewed = pcall(engine.RenewAsync, engine, token)
				delay = engine._state._lease / 3
				if not isSuccessful then
					delay = math.min(delay, 2)
					report("Session", tostring(hasRenewed))
					warn("Accord lease renewal failed", hasRenewed)
				elseif not hasRenewed then
					report("Session", "SessionLost")
					warn("Accord lost session", key)
					break
				end
			end
			renewals[token] = nil
		end)
	end
	function store.OpenAsync(_self: Store, key: string, default: Profile)
		check()
		local token, reason = engine:OpenAsync(key, default)
		if token then
			renew(key, token)
		end
		return token, reason
	end
	function store.GetSession(_self: Store, key: string)
		check()
		return engine:GetSession(key)
	end
	local departed = setmetatable({} :: { [Player]: boolean }, { __mode = "k" })
	local function start(key: string, default: Profile?, player: Player?): (ProfileSession?, string?)
		check()
		local function cancel(): string?
			if closing or not isAlive then
				return "Closed"
			end
			if player and (departed[player] or player.Parent ~= Players) then
				return "PlayerLeft"
			end
			return nil
		end
		local profile, reason = engine:StartSessionAsync(key, default, cancel)
		if profile then
			renew(key, profile.Token)
			task.defer(function()
				local delay = engine._state._autoSave
				while isAlive and engine:GetSession(key) == profile do
					task.wait(delay)
					if not isAlive or engine:GetSession(key) ~= profile then
						break
					end
					if closing then
						continue
					end
					local ok, saved, failure = pcall(engine.AutoSaveAsync, engine, key)
					delay = engine._state._autoSave
					if not ok or not saved then
						report("Session", tostring(failure or saved))
						delay = math.min(delay, 5)
						warn("Accord autosave failed", key, failure or saved)
					end
				end
			end)
		end
		return profile, reason
	end
	function store.StartSessionAsync(_self: Store, key: string, default: Profile?): (ProfileSession?, string?)
		return start(key, default, nil)
	end
	local players: { [Player]: ProfileSession } = {}
	local function leaving(player: Player)
		departed[player] = true
		local profile = players[player]
		if not profile then
			return
		end
		players[player] = nil
		if isAlive and not closing then
			local success, failure = pcall(function()
				engine:DrainAsync(profile, true)
				return true
			end)
			if not success then
				report("Session", tostring(failure))
				warn("Accord failed to save departing player", failure)
			end
		end
	end
	local removing = Players.PlayerRemoving:Connect(leaving)
	function store.StartPlayerSessionAsync(_self: Store, player: Player): (ProfileSession?, string?)
		local profile, reason = start("User_" .. player.UserId, nil, player)
		if profile then
			players[player] = profile
			profile:OnSessionEnd(function()
				if players[player] == profile then
					players[player] = nil
				end
			end)
		end
		return profile, reason
	end
	function store.CloseAsync(_self: Store, token: string)
		check()
		return engine:CloseAsync(token)
	end
	function store.RenewAsync(_self: Store, token: string)
		check()
		return engine:RenewAsync(token)
	end
	function store.ReadAsync(_self: Store, key: string)
		check()
		return engine:ReadAsync(key)
	end
	function store.UpdateAsync(_self: Store, token: string, transform: (Profile) -> boolean)
		check()
		return engine:UpdateAsync(token, transform)
	end
	function store.TransactionAsync(
		_self: Store,
		id: string,
		keys: { string },
		transform: Transform,
		requiredToken: string?
	)
		check()
		return engine:TransactionAsync(id, keys, transform, requiredToken)
	end
	function store.ResumeAsync(_self: Store, id: string)
		check()
		return engine:ResumeAsync(id)
	end
	function store.PrepareAsync(
		_self: Store,
		id: string,
		keys: { string },
		transform: Transform,
		requiredToken: string?
	)
		check()
		return engine:PrepareAsync(id, keys, transform, requiredToken)
	end
	function store.CommitAsync(_self: Store, id: string)
		check()
		return engine:CommitAsync(id)
	end
	function store.AbortAsync(_self: Store, id: string)
		check()
		return engine:AbortAsync(id)
	end
	function store.StatusAsync(_self: Store, id: string)
		check()
		return engine:StatusAsync(id)
	end
	function store.Destroy(self: Store)
		if not isAlive or closing then
			return
		end
		closing = true
		local ok, failure = pcall(function()
			engine:EndSessionsAsync()
			return true
		end)
		if not ok then
			closing = false
			error(failure, 0)
		end
		isAlive = false
		stores[self] = nil
		removing:Disconnect()
		connection:Disconnect()
		for _, worker in pairs(renewals) do
			task.cancel(worker)
		end
		table.clear(renewals)
		table.clear(pending)
		reads:Destroy()
	end
	stores[store] = true
	task.defer(function()
		local nextCleanup = os.time() + cleanupSeconds
		while isAlive do
			task.wait(10)
			if not isAlive or closing then
				continue
			end
			for key, entry in pairs(engine._state._profiles) do
				if entry._handler then
					Messages.Wake(engine._state, key)
				end
			end
			if cleanupSeconds > 0 and os.time() >= nextCleanup then
				nextCleanup = os.time() + cleanupSeconds
				local ok, failure = pcall(store.CleanupAsync, store)
				if not ok then
					warn("Accord cleanup failed", failure)
				end
			end
		end
	end)
	return store
end

function Accord.New(name: string, options: Options?): Store
	return create(name, options, nil)
end

function Accord.Mock(name: string, options: Options?): Store
	assert(RunService:IsServer(), "Accord is server-only")
	if not mocks[name] then
		mocks[name] = Mock.New(os.time, function(run)
			task.defer(run)
		end)
	end
	return create(name, options, mocks[name])
end

return Accord
