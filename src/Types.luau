--!strict

export type Profile = { [string]: any }
export type Migration = (Profile) -> ()
export type VersionInfo = { Version: string, CreatedTime: number, IsDeleted: boolean }
export type View = { Data: Profile, Version: number, IsLocked: boolean }
export type MessageHandler = (string, Profile) -> boolean
export type Disconnect = () -> ()
export type Options = {
	CleanupSeconds: number?,
	Template: Profile?,
	AutoSaveSeconds: number?,
	AcquireTimeoutSeconds: number?,
	LeaseSeconds: number?,
	TimeoutSeconds: number?,
	PollSeconds: number?,
	Retries: number?,
	Migrations: { Migration }?,
	CacheLeases: boolean?,
	UseMemoryStore: boolean?,
	ParallelTransactions: boolean?,
	ReservedBudget: number?,
	BudgetWaitSeconds: number?,
}
export type ProfileSession = {
	Key: string,
	Token: string,
	Data: Profile,
	IsActive: (self: ProfileSession) -> boolean,
	Reconcile: (self: ProfileSession) -> (),
	SaveAsync: (self: ProfileSession) -> (boolean, string?),
	RefreshAsync: (self: ProfileSession, discardChanges: boolean?) -> (boolean, string?),
	EndSessionAsync: (self: ProfileSession) -> (boolean, string?),
	OnSessionEnd: (self: ProfileSession, callback: (string) -> ()) -> () -> (),
	OnSave: (self: ProfileSession, callback: (closing: boolean) -> ()) -> () -> (),
	OnRefresh: (self: ProfileSession, callback: () -> ()) -> () -> (),
	OnMessage: (self: ProfileSession, handler: MessageHandler) -> Disconnect,
}
export type Managed = {
	_profile: ProfileSession,
	_baseline: Profile,
	_version: number,
	_uncertain: { [string]: number },
	_hooked: { Before: Profile, After: Profile }?,
	_expires: number,
	_nextSave: number,
	_watching: string?,
	_busy: boolean,
	_ending: boolean,
	_cancel: (() -> string?)?,
	_draining: boolean?,
	_handler: MessageHandler?,
	_delivering: boolean?,
	_endReason: string?,
	_listeners: { [(string) -> ()]: boolean },
	_saving: { [(boolean) -> ()]: boolean },
	_refreshed: { [() -> ()]: boolean },
}
export type Result = {
	CommittedProfiles: { [string]: Profile }?,
	Id: string,
	Status: "Prepared" | "Committed" | "Aborted" | "Preparing" | "Unavailable",
	Reason: string?,
}
export type Transform = ({ [string]: Profile }) -> boolean
export type Metrics = {
	Reads: number,
	Updates: number,
	Removes: number,
	Messages: number,
	BudgetWaits: number,
	MemoryReads: number,
	MemoryWrites: number,
	MemoryHits: number,
	MemoryFallbacks: number,
}
export type Store = {
	ViewAsync: (self: Store, key: string) -> (View?, string?),
	EditOfflineAsync: (
		self: Store,
		key: string,
		expectedVersion: number,
		transform: (Profile) -> boolean
	) -> (View?, string?),
	ListVersionsAsync: (self: Store, key: string, limit: number?) -> { VersionInfo },
	ReadVersionAsync: (self: Store, key: string, version: string) -> (Profile?, string?),
	RestoreVersionAsync: (
		self: Store,
		key: string,
		version: string,
		expectedVersion: number
	) -> (View?, string?),
	MessageAsync: (self: Store, key: string, id: string, data: Profile) -> (boolean, string?),
	CleanupAsync: (self: Store) -> number,
	GetHealth: (self: Store) -> string,
	StartSessionAsync: (self: Store, key: string, default: Profile?) -> (ProfileSession?, string?),
	StartPlayerSessionAsync: (self: Store, player: Player) -> (ProfileSession?, string?),
	GetSession: (self: Store, key: string) -> ProfileSession?,
	FinalizeAsync: (self: Store, id: string) -> boolean,
	GetMetrics: (self: Store) -> Metrics,
	NewId: (self: Store, retentionSeconds: number) -> string,
	CollectAsync: (self: Store, id: string) -> (boolean, string?),
	OpenAsync: (self: Store, key: string, default: Profile) -> (string?, string?),
	CloseAsync: (self: Store, token: string) -> boolean,
	RenewAsync: (self: Store, token: string) -> boolean,
	ReadAsync: (self: Store, key: string) -> (Profile?, string?),
	UpdateAsync: (self: Store, token: string, transform: (Profile) -> boolean) -> (Profile?, string?),
	TransactionAsync: (
		self: Store,
		id: string,
		keys: { string },
		transform: Transform,
		requiredToken: string?
	) -> Result,
	PrepareAsync: (
		self: Store,
		id: string,
		keys: { string },
		transform: Transform,
		requiredToken: string?
	) -> Result,
	CommitAsync: (self: Store, id: string) -> Result?,
	AbortAsync: (self: Store, id: string) -> Result?,
	StatusAsync: (self: Store, id: string) -> Result?,
	ResumeAsync: (self: Store, id: string) -> Result?,
	Destroy: (self: Store) -> (),
}

export type Session = { Server: string, Token: string, Expires: number, AllowsReservations: boolean? }
export type Reservation = {
	Ticket: string?,
	Attempt: string,
	Deadline: number,
	Keys: { string },
	ExpiresAt: number?,
}
export type Record = {
	Data: Profile,
	Version: number,
	Owner: Session?,
	Pending: string?,
	Reservation: Reservation?,
	Proposed: Profile?,
	Schema: number?,
	LastUpdate: string?,
}
export type Change = { Version: number, Data: Profile?, IsReady: boolean?, Token: string?, Server: string? }
export type Transaction = {
	Keys: { string },
	ExpiresAt: number?,
	Manual: boolean?,
	Attempt: string?,
	Compacted: boolean?,
	Handoffs: { [string]: string }?,
	IsPrepared: boolean?,
	Ticket: string?,
	Plan: { [string]: Change },
	Deadline: number,
	Status: "Preparing" | "Committed" | "Aborted",
	Reason: string?,
}
export type Memory = {
	Put: (string, any, number) -> boolean,
	Get: (string) -> any,
	Spawn: (() -> ()) -> (),
}
export type Backend = {
	ListVersions: ((string, number) -> { VersionInfo })?,
	GetVersion: ((string, string) -> any)?,
	ListReceipts: (() -> { string })?,
	Notify: ((string, string) -> ())?,
	Report: ((string, string?) -> ())?,
	Memory: Memory?,
	Server: string,
	Parallel: ((number, (number) -> ()) -> ())?,
	Defer: ((() -> ()) -> ())?,
	Now: () -> number,
	Wait: (number) -> (),
	Guid: () -> string,
	Get: (string, boolean?) -> any,
	Update: (string, (any) -> any, boolean?, (() -> string?)?) -> any,
	Send: (string, string, string, number, string?) -> boolean?,
	RequestRelease: ((string, string, string) -> ())?,
	Remove: ((string) -> ())?,
	Available: ((boolean, number) -> boolean)?,
	CanRetry: ((any) -> boolean)?,
}
export type State = {
	_profiles: { [string]: Managed },
	_template: Profile,
	_autoSave: number,
	_acquireTimeout: number,
	_acquiring: { [string]: boolean },
	_backend: Backend,
	_tokens: { [string]: string },
	_lease: number,
	_timeout: number,
	_poll: number,
	_cache: { [string]: Record },
	_flights: { [string]: { Count: number, HasOverlap: boolean } },
	_uncertain: { [string]: string },
	_opening: { [string]: string },
	_held: { [string]: string },
	_decisions: { [string]: Transaction },
	_ring: { string },
	_next: number,
	_migrations: { Migration },
	_cacheLeases: boolean,
	_parallel: boolean,
}

return {}
