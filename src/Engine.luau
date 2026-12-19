--!strict

local Acquisition = require("./Acquisition")
local Decisions = require("./Decisions")
local Parallel = require("./Parallel")
local Handoff = require("./Handoff")
local History = require("./History")
local Messages = require("./Messages")
local Retention = require("./Retention")
local Protocol = require("./Protocol")
local Profiles = require("./Profiles")
local Records = require("./Records")
local Requests = require("./Requests")
local Sessions = require("./Sessions")
local Types = require("./Types")
local Validation = require("./Validation")
local Engine = {}
Engine.__index = Engine
type Engine = typeof(setmetatable({ _state = {} :: Types.State }, Engine))

function Engine.ViewAsync(self: Engine, key: string)
	return History.ViewAsync(self._state, key)
end

function Engine.EditOfflineAsync(
	self: Engine,
	key: string,
	expected: number,
	transform: (Types.Profile) -> boolean
)
	return History.EditAsync(self._state, key, expected, transform)
end

function Engine.ListVersionsAsync(self: Engine, key: string, limit: number?)
	return History.ListAsync(self._state, key, limit)
end

function Engine.ReadVersionAsync(self: Engine, key: string, version: string)
	return History.ReadAsync(self._state, key, version)
end

function Engine.RestoreVersionAsync(self: Engine, key: string, version: string, expected: number)
	return History.RestoreAsync(self._state, key, version, expected)
end

function Engine.MessageAsync(self: Engine, key: string, id: string, data: Types.Profile)
	return Messages.SendAsync(self._state, key, id, data)
end

function Engine.ProcessMessagesAsync(self: Engine, key: string)
	Messages.ProcessAsync(self._state, key)
end

function Engine.CleanupAsync(self: Engine)
	return Retention.CleanupAsync(self._state)
end

function Engine.NewId(self: Engine, retentionSeconds: number): string
	return Retention.NewId(self._state, retentionSeconds)
end

function Engine.FinalizeAsync(self: Engine, id: string): boolean
	Validation.CheckId(id)
	return Parallel.Finalize(self._state, id)
end

function Engine.CollectAsync(self: Engine, id: string): (boolean, string?)
	return Retention.CollectAsync(self._state, id)
end

function Engine.OpenAsync(self: Engine, key: string, default: Types.Profile): (string?, string?)
	if self._state._acquiring[key] then
		return nil, "Locked"
	end
	local token, reason = Acquisition.OpenAsync(self._state, key, default)
	return token, reason
end

function Engine.StartSessionAsync(
	self: Engine,
	key: string,
	default: Types.Profile?,
	cancel: (() -> string?)?
): (Types.ProfileSession?, string?)
	return Acquisition.StartAsync(self._state, key, default, cancel)
end

function Engine.RequestReleaseAsync(self: Engine, key: string, token: string)
	local entry = self._state._profiles[key]
	if not entry or entry._profile.Token ~= token or entry._ending or entry._draining then
		return
	end
	if entry._cancel and entry._cancel() == "PlayerLeft" then
		self:DrainAsync(entry._profile, true)
	end
end

function Engine.GetSession(self: Engine, key: string): Types.ProfileSession?
	local entry = self._state._profiles[key]
	return if entry then entry._profile else nil
end

function Engine.AutoSaveAsync(self: Engine, key: string): (boolean, string?)
	local state = self._state
	local entry = state._profiles[key]
	if not entry then
		return false, "SessionLost"
	end
	if state._backend.Now() < entry._nextSave then
		return true, nil
	end
	local success, reason = entry._profile:SaveAsync()
	if success then
		entry._nextSave = state._backend.Now() + state._autoSave
	end
	return success, reason
end

function Engine.DrainAsync(self: Engine, profile: Types.ProfileSession, leaving: boolean)
	local state = self._state
	local current = state._profiles[profile.Key]
	if leaving and current and current._profile == profile then
		if current._draining then
			return
		end
		current._draining = true
	end
	local backend = state._backend
	local deadline = backend.Now() + 25
	while self:GetSession(profile.Key) == profile do
		local ok, closed, reason = pcall(profile.EndSessionAsync, profile)
		if ok and (closed or reason == "SessionLost") then
			return
		end
		if reason == "Conflict" or backend.Now() >= deadline then
			local entry = state._profiles[profile.Key]
			if leaving and entry and entry._profile == profile then
				Profiles.Finish(state, entry, "SaveFailed")
			end
			error(("failed to close %s: %s"):format(profile.Key, tostring(reason or closed)))
		end
		backend.Wait(0.5)
	end
end

function Engine.EndSessionsAsync(self: Engine)
	local state = self._state
	local backend = state._backend
	local sessions = {}
	for _, entry in pairs(state._profiles) do
		table.insert(sessions, entry._profile)
	end
	local function close(index: number)
		self:DrainAsync(sessions[index], false)
	end
	if backend.Parallel then
		backend.Parallel(#sessions, close)
	else
		for index = 1, #sessions do
			close(index)
		end
	end
end

function Engine.RenewAsync(self: Engine, token: string): boolean
	local state = self._state
	local key = state._tokens[token]
	local entry = key and state._profiles[key]
	local renewed = Sessions.RenewAsync(state, token)
	if not renewed and entry and entry._profile.Token == token and not entry._ending then
		Profiles.Finish(state, entry, "SessionLost")
	end
	return renewed
end

function Engine.CloseAsync(self: Engine, token: string): boolean
	local key = self._state._tokens[token]
	local entry = key and self._state._profiles[key]
	if entry and entry._profile.Token == token then
		local closed = entry._profile:EndSessionAsync()
		return closed
	end
	return Sessions.CloseAsync(self._state, token)
end

function Engine.New(backend: Types.Backend, settings: Types.Options?): Engine
	local options: Types.Options = settings or {}
	assert(options.Template == nil or type(options.Template) == "table", "invalid template")
	local self = setmetatable({
		_state = {
			_profiles = {},
			_acquiring = {},
			_acquireTimeout = options.AcquireTimeoutSeconds or (options.LeaseSeconds or 120) + 10,
			_template = Validation.Copy(options.Template or {}),
			_autoSave = options.AutoSaveSeconds or 60,
			_backend = Requests.New(
				backend,
				options.Retries or 4,
				options.ReservedBudget or 4,
				options.BudgetWaitSeconds or 10
			),
			_cache = {},
			_flights = {},
			_opening = {},
			_uncertain = {},
			_held = {},
			_decisions = {},
			_ring = {},
			_next = 1,
			_migrations = options.Migrations or {},
			_cacheLeases = options.CacheLeases ~= false and not options.ParallelTransactions,
			_parallel = options.ParallelTransactions == true,
			_tokens = {},
			_lease = options.LeaseSeconds or 120,
			_timeout = options.TimeoutSeconds or 20,
			_poll = options.PollSeconds or 2,
		} :: Types.State,
	}, Engine)
	local acquireTimeout = self._state._acquireTimeout
	assert(
		type(acquireTimeout) == "number" and acquireTimeout >= 0 and acquireTimeout < math.huge,
		"invalid acquisition timeout"
	)
	for _, duration in ipairs({
		self._state._lease,
		self._state._timeout,
		self._state._poll,
		self._state._autoSave,
	}) do
		assert(type(duration) == "number" and duration > 0 and duration < math.huge, "invalid timing option")
	end
	return self
end

function Engine.ReadAsync(self: Engine, key: string): (Types.Profile?, string?)
	Validation.CheckId(key)
	local row, reason = Decisions.Snapshot(self._state, key)
	if not row then
		return nil, reason
	end
	return Validation.Copy(row.Data), nil
end

function Engine.UpdateAsync(
	self: Engine,
	token: string,
	transform: (Types.Profile) -> boolean
): (Types.Profile?, string?)
	local state = self._state
	local managedKey = state._tokens[token]
	if managedKey and state._profiles[managedKey] then
		return nil, "ManagedSession"
	end
	local result, reason = Sessions.UpdateAsync(state, token, transform)
	local key = state._tokens[token]
	if reason == "Busy" and key then
		local row = Decisions.Snapshot(state, key)
		if row then
			return Sessions.UpdateAsync(state, token, transform)
		end
	end
	return result, reason
end

function Engine.ReceiveAsync(self: Engine, id: string, key: string, ticket: string?)
	Validation.CheckId(id)
	Validation.CheckId(key)
	Protocol.Receive(self._state, id, key, ticket)
end

local function outcome(id: string, transaction: Types.Transaction): Types.Result
	return {
		Id = id,
		Status = if transaction.IsPrepared then "Prepared" else transaction.Status,
		Reason = transaction.Reason,
	}
end

function Engine.StatusAsync(self: Engine, id: string): Types.Result?
	Validation.CheckId(id)
	local transaction = Decisions.Lookup(self._state, id)
	if not transaction then
		return nil
	end
	return outcome(id, transaction)
end

function Engine.ResumeAsync(self: Engine, id: string): Types.Result?
	Validation.CheckId(id)
	local transaction = Decisions.Lookup(self._state, id)
	if not transaction then
		return nil
	end
	local decision = Protocol.Drive(self._state, id, transaction)
	if decision.Status == "Committed" then
		Profiles.Sync(self._state, decision.Keys)
	end
	return outcome(id, decision)
end

local function propose(
	state: Types.State,
	ordered: { string },
	transform: Types.Transform,
	requiredToken: string?
): (Types.Transaction?, string?)
	local plan: { [string]: Types.Change } = {}
	local drafts: { [string]: Types.Profile } = {}
	local held: { [string]: string } = {}
	for _, key in ipairs(ordered) do
		if state._held[key] then
			held[key] = state._held[key]
		end
	end
	if requiredToken then
		local key = state._tokens[requiredToken]
		if not key or not table.find(ordered, key) then
			return nil, "SessionLost"
		end
		held[key] = requiredToken
	end
	local sequence = table.clone(ordered)
	table.sort(sequence, function(left, right)
		if (held[left] ~= nil) == (held[right] ~= nil) then
			return left < right
		end
		return held[left] ~= nil
	end)
	for _, key in ipairs(sequence) do
		local row, reason = Decisions.Snapshot(state, key)
		if not row then
			return nil, reason
		end
		local server = if row.Owner and Records.IsActive(row, state._backend.Now())
			then row.Owner.Server
			else nil
		plan[key] = { Version = row.Version, Server = server, Token = held[key] }
		drafts[key] = Validation.Copy(row.Data)
	end
	for index = 1, #sequence - 1 do
		local key = sequence[index]
		local row, reason = Decisions.Snapshot(state, key)
		if not row or row.Version ~= plan[key].Version then
			return nil, reason or "Conflict"
		end
	end
	for key, token in pairs(held) do
		if state._tokens[token] ~= key then
			return nil, "SessionLost"
		end
	end
	local shouldCommit = transform(drafts)
	assert(type(shouldCommit) == "boolean", "transform must return true or false")
	if shouldCommit then
		for key in pairs(drafts) do
			assert(plan[key], "unexpected profile")
		end
		for key, part in pairs(plan) do
			assert(type(drafts[key]) == "table", "invalid profile")
			part.Data = Validation.Copy(drafts[key])
		end
	end
	return {
		Keys = ordered,
		Plan = if shouldCommit then plan else {},
		Deadline = state._backend.Now() + state._timeout,
		Status = if shouldCommit then "Preparing" else "Aborted",
		Reason = if shouldCommit then nil else "Rejected",
	},
		nil
end

local function submit(
	self: Engine,
	isManual: boolean,
	id: string,
	keys: { string },
	transform: Types.Transform,
	requiredToken: string?
): Types.Result
	Validation.CheckId(id)
	assert(requiredToken == nil or type(requiredToken) == "string", "invalid session token")
	assert(type(transform) == "function", "expected transaction callback")
	local ordered = Validation.Keys(keys)
	local expires = Retention.ExpiresAt(id)
	if expires and self._state._backend.Now() >= expires then
		return { Id = id, Status = "Unavailable", Reason = "Expired" }
	end
	local state = self._state
	local hasSession = not requiredToken or table.find(ordered, state._tokens[requiredToken]) ~= nil
	if hasSession and next(state._profiles) then
		local reason = Profiles.Flush(state, ordered)
		if reason then
			local prior = Decisions.Lookup(state, id)
			if not prior then
				return { Id = id, Status = "Unavailable", Reason = reason }
			end
			assert(table.concat(prior.Keys, ",") == table.concat(ordered, ","), "transaction ID mismatch")
			assert((prior.Manual == true) == isManual, "ID already used for another commit mode")
			return outcome(id, prior)
		end
	end
	if state._parallel and not isManual and #ordered == 2 and hasSession then
		local result, profiles = Parallel.Submit(state, id, ordered, transform, requiredToken, expires)
		if result then
			local response = outcome(id, result)
			response.CommittedProfiles = profiles
			if result.Status == "Committed" then
				Profiles.Sync(state, ordered)
			end
			return response
		end
		return { Id = id, Status = "Unavailable", Reason = "Expired" }
	end
	local delivery: Handoff.Delivery? = nil
	local transaction = Decisions.Lookup(state, id)
	if not transaction then
		local proposal, reason = propose(state, ordered, transform, requiredToken)
		if not proposal then
			return { Id = id, Status = "Unavailable", Reason = reason }
		end
		proposal.ExpiresAt = expires
		proposal.Manual = if isManual then true else nil
		delivery = Handoff.Start(state, id, proposal)
		transaction = state._backend.Update("t:" .. id, function(old)
			if old or (expires and state._backend.Now() >= expires) then
				return nil
			end
			return proposal
		end)
		Records.Remember(state, id, transaction)
	end
	if not transaction then
		return { Id = id, Status = "Unavailable", Reason = "Expired" }
	end
	assert(
		table.concat(transaction.Keys, ",") == table.concat(ordered, ","),
		"ID already used for different profiles"
	)
	assert((transaction.Manual == true) == isManual, "ID already used for another commit mode")
	local decision = Protocol.Drive(state, id, transaction, delivery)
	if decision.Status == "Committed" then
		Profiles.Sync(state, ordered)
	end
	return outcome(id, decision)
end

function Engine.TransactionAsync(
	self: Engine,
	id: string,
	keys: { string },
	transform: Types.Transform,
	requiredToken: string?
): Types.Result
	return submit(self, false, id, keys, transform, requiredToken)
end

function Engine.PrepareAsync(
	self: Engine,
	id: string,
	keys: { string },
	transform: Types.Transform,
	requiredToken: string?
): Types.Result
	return submit(self, true, id, keys, transform, requiredToken)
end

function Engine.CommitAsync(self: Engine, id: string): Types.Result?
	Validation.CheckId(id)
	local transaction = Decisions.Finish(self._state, id, true)
	if transaction and transaction.Status == "Committed" then
		Profiles.Sync(self._state, transaction.Keys)
	end
	return if transaction then outcome(id, transaction) else nil
end

function Engine.AbortAsync(self: Engine, id: string): Types.Result?
	Validation.CheckId(id)
	local transaction = Decisions.Finish(self._state, id, false)
	return if transaction then outcome(id, transaction) else nil
end

return Engine
