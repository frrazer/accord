# Accord

Accord is a server-only Roblox DataStore library for player profiles and shared game data. Edit a profile in memory, autosave progress, and use recoverable transactions when a change spans multiple profiles.

## Documentation

Start with the [Studio quickstart](docs/quickstart.md), [player profile guide](docs/guides/profiles.md), [transaction guide](docs/guides/trades.md) or [API reference](docs/reference/profiles.md). See the [test results](docs/operations/testing.md) for live trade timings and crash recovery checks.

The searchable site uses [Zensical](https://zensical.org/docs/get-started/). From the repository root with [uv](https://docs.astral.sh/uv/) installed, run `uvx zensical@0.1.7 serve` for live previews or `uvx zensical@0.1.7 build --clean --strict` for a static build. Open `site/index.html` locally. Copy the entire `site` directory when sharing it. Offline search uses the bundled [iframe-worker 1.0.4](https://github.com/squidfunk/iframe-worker) shim and its MIT license.

## Install the beta

Add Accord to your Wally manifest and run `wally install`. Map `ServerPackages` into `ServerStorage` in your Rojo project. Accord has no runtime dependencies.

```toml
[server-dependencies]
Accord = "frrazer/accord@0.1.0"
```

The examples below assume the standalone model is in `ServerStorage`. With Wally, change the require path to `ServerStorage.ServerPackages.Accord`. Start with `Accord.Mock` or a separate test namespace. This beta uses its own record format. Migrate existing player data explicitly before switching libraries.

## Player profiles

Create one store per namespace on the server. A new profile gets its own copy of the template. Call `Reconcile()` to fill missing string fields in existing profiles, including nested settings. Existing values and array contents are preserved. Use migrations for renames and conversions.

```luau
--!strict

local Players = game:GetService("Players")
local ServerStorage = game:GetService("ServerStorage")
local Accord = require(ServerStorage.Accord)

local store = Accord.New("PlayerData", {
	Template = { Coins = 0, Items = {}, Settings = { Music = true } },
	AutoSaveSeconds = 60,
	AcquireTimeoutSeconds = 130,
})

local function load(player: Player)
	local ok, profile = pcall(store.StartPlayerSessionAsync, store, player)
	if not ok or not profile then
		if player.Parent == Players then
			player:Kick("Your data could not be loaded. Please rejoin.")
		end
		return
	end
	profile:OnSessionEnd(function(reason)
		if reason ~= "Closed" and player.Parent == Players then
			player:Kick("Your data session ended. Please rejoin.")
		end
	end)
	if profile:IsActive() then
		profile:Reconcile()
		profile.Data.Coins += 1
	end
end

Players.PlayerAdded:Connect(load)
for _, player in ipairs(Players:GetPlayers()) do
	task.spawn(load, player)
end
```

`StartPlayerSessionAsync(player)` uses the key `"User_" .. player.UserId` and automatically saves and releases the session on departure. `store:GetSession(key)` returns the local session or nil. Check `profile:IsActive()` before editing, especially after yielding. Keep the session and its token on the server. Stop editing when a close begins.

For shared data, use `store:StartSessionAsync("Guild_42", { Members = {} })`. The optional second argument replaces the store template for that session. Call `profile:EndSessionAsync()` when finished.

### Session acquisition and server hops

Both managed start methods wait for an existing owner or a pending trade. Accord asks the previous server to save and release the matching session. That server checks the session token and independently confirms the player has left. A message cannot evict a connected player or close a shared profile. The new server always claims ownership through a conditional DataStore write. If messaging fails or the old server crashed, Accord keeps checking for release or lease expiry.

`AcquireTimeoutSeconds` defaults to `LeaseSeconds + 10` (130 seconds with the default lease). Retries back off from one to five seconds. Set it to zero to try once and return `Locked` or `Busy` immediately on contention. Raw `OpenAsync` always uses the single-attempt policy. Request retries and service calls can still take time.

| Start result | Meaning |
| --- | --- |
| `nil, "Timeout"` | The acquisition deadline passed. A service call already in progress can finish later. |
| `nil, "PlayerLeft"` | The player left while loading. Accord releases a claim that arrived during cancellation. |
| `nil, "Closed"` | The store started shutting down during acquisition. |
| `nil, "Locked"` | Another local load or active local session already owns the key, or waiting is disabled. |
| `nil, "Busy"` | Waiting is disabled and the profile has unresolved work. |

Use `pcall` for service errors. Never substitute empty data after a load failure.

### Saving and recovery

- Edit fields of `profile.Data` directly. Autosave checks every 60 seconds by default and skips unchanged writes. An abrupt crash can lose edits since the last successful save. Call `profile:SaveAsync()` for an immediate checkpoint. Changes made during a save stay dirty for the next one.
- `SaveAsync()`, `RefreshAsync()` and `EndSessionAsync()` return a boolean and optional reason. Wrap yielding operations in `pcall` for service failures. Retry `Busy` after the outstanding operation finishes. A successful close saves and releases ownership in one conditional write.
- `profile:OnSessionEnd(callback)` returns a disconnect function. The callback receives `Closed`, `SessionLost` or `SaveFailed`. On departure, Accord retries transient close failures with a 25-second deadline checked between attempts. An unresolved conflict or exhausted retries stop renewal and report the failure. Unsaved edits can be lost. A remaining lease expires naturally. Handle `SaveFailed` in server diagnostics.
- `store:Destroy()` attempts to close all managed sessions concurrently. If a close fails it raises an error and keeps the store available for recovery. Accord also attempts this on server shutdown. The platform shutdown deadline can interrupt saves.

### Trading with loaded profiles

Use `store:TransactionAsync(id, { sender.Key, recipient.Key }, transform, sender.Token)` for a trade. Validate ownership, consent, item IDs and amounts on the server. Change the transaction drafts inside the callback. Never deduct or grant the same items separately in `profile.Data`. Generate the ID on the server and reuse it on retries.

Accord saves pending local edits before proposing a trade. These edits stay saved even if the trade aborts. Keep gameplay edits to the affected profiles paused during the trade. A standard remote owner with unsaved changes can refuse a reservation. Save both sides before submitting a cross-server trade. Parallel reservations can bypass the remote owner's in-memory data.

Clean local profiles refresh after commit. A remote owner may learn the decision later. Call `profile:RefreshAsync()` before relying on a remote result. The root data table stays the same, but refresh can replace nested tables. `store:ReadAsync(key)` reads committed data and excludes unsaved edits.

An older draft cannot overwrite a newer committed version. A stale save returns `false, "Conflict"` and keeps the local edits for inspection. Stop editing, compare with `ReadAsync`, then use `profile:RefreshAsync(true)` only if you intend to discard those edits. Reapply only changes you can independently validate. Never copy the stale balance or inventory back wholesale.

## Studio mock stores

Use `Accord.Mock("Test", options)` in place of `Accord.New` for an in-memory store. Mock handles with the same name in one server share data, locks and messages. They never open a live data store, subscribe to Roblox messaging or use MemoryStore. The mock retains the latest 100 profile writes per key for the life of the server. It does not simulate Roblox budgets, network faults or hourly version retention. Live stores never fall back to mock data.

## Offline access and backups

Use these APIs from trusted server administration code. Wrap calls in `pcall`. A view is an independent snapshot of committed data. It excludes unsaved edits. The numeric `view.Version` protects a conditional write against intervening changes. A string `backup.Version` identifies a Roblox backup. These identifiers have different purposes.

```luau
--!strict

local ServerStorage = game:GetService("ServerStorage")
local Accord = require(ServerStorage.Accord)
local store = Accord.New("PlayerData")

local function changeSetting(key: string)
	local view, reason = store:ViewAsync(key)
	if not view or view.IsLocked then
		return nil, reason or "Locked"
	end
	return store:EditOfflineAsync(key, view.Version, function(data)
		data.Settings.Music = false
		return true
	end)
end
```

| Method | Result |
| --- | --- |
| `ViewAsync(key)` | A snapshot containing `Data`, `Version` and `IsLocked`, or nil and a reason. |
| `EditOfflineAsync(key, expectedVersion, transform)` | The new view if the transform accepts and the existing profile is still unlocked at the expected version. |
| `ListVersionsAsync(key, limit?)` | Newest available backups first. Each entry has `Version`, `CreatedTime` in milliseconds and `IsDeleted`. Requests up to 30 entries by default, maximum 100. |
| `ReadVersionAsync(key, backupVersion)` | A copy of the historical data. Missing backups, pending transaction snapshots and incompatible schemas return `Missing`, `PendingVersion` or `MigrationRequired`. |
| `RestoreVersionAsync(key, backupVersion, expectedVersion)` | Conditionally writes the selected data as a new current version. Historical locks, reservations and tokens are never restored. |

Offline writes refuse active leases, unresolved trades and stale versions. Inspect `Locked`, `Busy` and `Conflict` before retrying. [Roblox version history](https://create.roblox.com/docs/cloud-services/data-stores/versioning-listing-and-caching) can replace a backup during the same UTC hour. If a selected version disappears, inspect the new list. Accord never substitutes a different version.

**Restoring one profile can duplicate traded items or undo one side of a transfer.** Check related accounts and receipts before restoring. Use a compensating transaction for economic corrections that affect multiple profiles.

## Cross-server profile messages

`store:MessageAsync(key, id, data)` queues a table for an existing profile, including an offline one. It returns true when the queue accepts the message. A matching ID already in the queue is accepted once. Reusing a queued ID with different data returns `Conflict`. Missing profiles and full queues return `Missing` and `Full`. The queue holds 32 messages per key. Each payload has a 16 KiB validation budget including table, field and value overhead.

```luau
--!strict

local ServerStorage = game:GetService("ServerStorage")
local Accord = require(ServerStorage.Accord)

local function listen(profile: Accord.ProfileSession)
	return profile:OnMessage(function(_id, message)
		if message.Kind == "SetMusic" and type(message.Enabled) == "boolean" then
			profile.Data.Settings.Music = message.Enabled
			return true
		end
		return false
	end)
end
```

Register one handler per managed session. The returned function disconnects it. Return true to acknowledge. Returning false or throwing keeps the message at the front and delays subsequent messages. A notification wakes the owner, which reads the stored queue. A ten-second polling fallback handles missed notifications. Delivery processes up to eight messages per pass.

Delivery is **at least once**. A crash between applying a change and acknowledging it can repeat the callback. Make handlers idempotent. Use a durable transaction ID for a grant and acknowledge only a verified terminal outcome. Keep message IDs unique. Do not submit arbitrary client-supplied messages.

Messages add `m:<key>` entries alongside existing `p:<key>` profiles and `t:<id>` receipts. No profile conversion is required for this change. Upgrade readers before enabling senders. Stop senders and drain queues before rolling back. Include message keys and any profile data in receipts in your deletion and retention procedures. Queued messages have no automatic expiry.

## Error and health events

Subscribe once using `Accord.OnError(function(storeName, operation, detail) ... end)` and `Accord.OnHealthChanged(function(storeName, health, operation) ... end)`. Each returns a disconnect function. `store:GetHealth()` starts at `Healthy`. A failed monitored storage or messaging operation marks the handle `Degraded` until the same operation succeeds. Session, delivery and transform failures also emit errors without declaring a service outage. Health describes observed operations on the handle. It is not a Roblox availability probe. Treat error strings as server diagnostics and redact them before forwarding.

## Run locally

Use Aftman for the Roblox toolchain and Rokit for Lune. From PowerShell run

```powershell
./scripts/install.ps1
./scripts/check.ps1
```

The check formats and analyses the source, runs deterministic tests and creates three files in `dist`.

| File | Use |
| --- | --- |
| `Accord.rbxm` | Import under ServerStorage in a test experience. |
| `AccordDev.rbxlx` | Open as a separate Studio place. Enable UnitTestRunner and press Play to run the fake backend suite. |
| `accord.zip` | Inspect the local Wally package. |

For live editing, use `rojo serve dev.project.json --address 127.0.0.1` and connect the Studio plugin to port 34872. The default project builds only the library. For a Wally release, use an alias named `Accord` under `[server-dependencies]` and require it from your server packages folder.

## Choosing a write path

For direct writes, open a raw token with `store:OpenAsync(key, defaultProfile)` and use `store:UpdateAsync(token, transform)`. A managed token returns `nil, "ManagedSession"` here. This path uses Roblox's conditional write directly and returns a fresh copy. The transform must be pure, must not yield, and must return a boolean. It can run multiple times. A short-lived mutation marker protects the library's own retries. If an intervening write makes the result ambiguous, the call can throw. Do not blindly repeat an increment. Use `TransactionAsync` with a durable ID for operations requiring deduplication across retries or restarts.

Use `store:TransactionAsync(id, keys, transform, requiredToken)` for a trade. The optional fourth argument binds the intent to an initiating session. Supply the token captured when the player authorised the request. Pass a string or `nil`; any other value raises an error rather than skipping the check. A session change before that key is reserved prevents the stale owner from preparing. A durable reservation survives disconnects. Other trusted servers can continue a prepared transaction. The server must still validate the player's request, amounts, ownership and permissions.

## Make a transfer

Use the same dedicated store name on each server. Open profiles on join with `store:OpenAsync(key, defaultProfile)`. Keep the returned token and call `store:CloseAsync(token)` on leave. If an open loses its response, retry it on the same store instance. It remembers the acquisition token. A competing owner gets `nil, "Locked"` during an active lease. A pending transaction may return `nil, "Busy"` on takeover. Resolve it before proceeding.

```luau
--!strict

local ServerStorage = game:GetService("ServerStorage")
local Accord = require(ServerStorage.Accord)
local store = Accord.New("AccordSandbox")

local function transfer(id: string, sender: string, recipient: string, token: string)
	assert(sender ~= recipient, "expected distinct profiles")
	return store:TransactionAsync(id, { sender, recipient }, function(profiles)
		local source = profiles[sender]
		local destination = profiles[recipient]
		if source.Coins < 100 then
			return false
		end
		source.Coins -= 100
		destination.Coins += 100
		return true
	end, token)
end
```

Both profiles must already exist. Wrap service calls with `pcall`. Give each intent a durable, globally unique ID and reuse it for every retry. The first proposal wins for the same ID and key set. Accord cannot compare callbacks. The library normalises the set of keys and rejects duplicates. IDs and keys accept 1 to 48 ASCII letters, digits, underscores and hyphens. The pattern `E_<timestamp>_<hex>` is reserved for expiring IDs.

The callback receives independent working copies. Return true to propose the changes or false to record rejection. Concurrent callers can both compute proposals. Keep external actions out of the callback. Use plain JSON-compatible tables with string fields or dense arrays. The combined proposal must fit one DataStore entry. Each profile needs space for its current and proposed values.

## Faster two-profile trades

Set `ParallelTransactions = true` on every participating store before opening sessions. This opts each active owner into direct reservations by trusted Accord servers. The lease still controls ordinary profile writes. An active owner that did not opt in causes an abort with `IncompatibleLease`. The default stays off.

```luau
--!strict

local ServerStorage = game:GetService("ServerStorage")
local Accord = require(ServerStorage.Accord)
local store = Accord.New("TradeSandbox", { ParallelTransactions = true })
```

Use the same `TransactionAsync` call as above. For automatic trades with exactly two distinct keys, Accord writes the transaction marker and reserves both profiles concurrently. Each reservation checks the session, schema and pending work, and returns the stored profile. The callback runs on these values. A single conditional decision write then commits both results together. The committed plan must fit in one DataStore entry. Each profile needs room for its reservation metadata. Manual confirmation and other key counts use the original protocol.

On a fresh successful call, `result.CommittedProfiles[key]` contains an independent copy of that profile at commit time. This lets the server show the outcome without another read. Share only the fields a player is allowed to see. Check for the optional field before using it. Replays and status lookups omit the snapshots. Use `ReadAsync` when you need the latest state.

A clean commit takes four UpdateAsync calls in two network rounds, with no messages or MemoryStore access. After returning, Accord folds the results into the two profiles and compacts the receipt in three more updates. It can safely read either result from the decision during cleanup. This mode disables lease caching, including for ordinary reads. Expect one fresh read per profile and possibly a decision lookup during cleanup. Contention, throttling, larger payloads and overlapping cleanup can add delays or abort the trade.

If the coordinator disappears before the decision, no other server has the callback. A marker stays `Preparing` until timeout. If a reservation reached storage before its marker, status can be nil while the profile is busy. Access after the deadline resolves abandoned reservations as aborted. After a commit, a lost cleanup task leaves the durable results readable. Retry `store:FinalizeAsync(id)` to finish cleanup and remove the profile copies from the receipt. It returns false for unknown, unresolved or standard transactions. Track outstanding IDs if cleanup matters for storage or privacy.

Deploy this protocol to all readers and writers before enabling it. Existing profiles need no data conversion. Close and reopen active sessions to opt in. Before rolling back to an older build, drain writers and resolve outstanding reservations and receipts using the current build.

## Optional MemoryStore handoff

Pass `{ UseMemoryStore = true }` to `Accord.New` on both owners to try the handoff. The default is off. A hit saves one DataStore read and adds a MemoryStore write and read. Same-owner transactions skip it. The coordinator still needs the profile contents, so it uses the owner in the snapshot instead of maintaining a second session directory.

Accord sends the first remote participant's proposed profile to a temporary hash map in parallel with the durable proposal write. The notification can carry the ticket only when the stored proposal matches and the cache write has completed. The owner checks the ticket, key, target and deadline. Its durable vote checks the saved profile against the original plan. An inconsistent amount aborts the trade. Only DataStore decides the outcome. Each reservation made from a packet gets its own attempt ID, and the decision records which attempt voted. If a packet is replayed or altered after the decision, it can leave a stale marker. The next read or write discards that marker without applying it.

The temporary packet contains user data. Its lifetime is the decision timeout rounded up, capped at 60 seconds. Payloads above 30,000 JSON bytes, late writes, missing entries and service errors fall back to normal DataStore reads. A service error pauses cache attempts on that instance for 10 seconds. Keep the namespace private to Accord. The cache adds service traffic and does not reduce the number of durable writes.

## Prepared trades

For a trade that already has a confirmation step, use `PrepareAsync(id, keys, transform, requiredToken)` instead of `TransactionAsync`. It accepts the same arguments. After both reservations persist, it returns `Prepared`. Hold the same ID and exact terms through confirmation. The game server must verify both players' approvals before calling `CommitAsync(id)`. Any trusted server with the ID can finish a prepared trade. Cancel via `AbortAsync(id)` if the offer changes or either player backs out.

```luau
--!strict

local ServerStorage = game:GetService("ServerStorage")
local Accord = require(ServerStorage.Accord)
local store = Accord.New("TradeSandbox", { UseMemoryStore = true })

local function prepare(id: string, sender: string, recipient: string, token: string)
	assert(sender ~= recipient, "expected distinct profiles")
	return store:PrepareAsync(id, { sender, recipient }, function(profiles)
		if profiles[sender].Coins < 100 then
			return false
		end
		profiles[sender].Coins -= 100
		profiles[recipient].Coins += 100
		return true
	end, token)
end

local function finish(id: string, hasBothApprovals: boolean)
	if hasBothApprovals then
		return store:CommitAsync(id)
	end
	return store:AbortAsync(id)
end
```

The preparation window starts at proposal creation. It includes network delays and the time spent waiting for players. Profile reads and other changes can return `Busy` throughout. A late confirmation aborts with `Timeout`. A premature commit returns `Preparing` while votes are missing. An unknown ID returns nil. Only `Committed` indicates success. `ResumeAsync` can finish collecting votes for a manual trade but cannot authorise it. After an ambiguous response, check the outcome and retry the same authorised operation with the same ID. A terminal decision is final. Never switch commit modes on an existing ID. Prepared trades require every participating server to run the updated protocol.

## Recovery

| API or result | Meaning |
| --- | --- |
| `ReadAsync(key)` | Returns a copy, or nil with a reason such as `Missing`, `Busy` or `MigrationRequired`. |
| `StatusAsync(id)` | Looks up the decision, returning nil for an unknown ID. Expired pending work can be aborted here. |
| `ResumeAsync(id)` | Continues a standard proposal or checks a parallel decision without rerunning the callback. |
| `Prepared` | All participants have reserved their changes. A trusted server must explicitly commit or abort before timeout. |
| `Committed` | All participants reserved their expected versions. Reads reflect the new data immediately through Accord. |
| `Aborted` | The changes cannot take effect. A future trade needs a new ID and fresh authorisation. |
| `Unavailable` | This attempt could not submit a proposal. Inspect `Reason`. Recheck status before retrying an ambiguous request. Never retry an expired ID as a new transfer. |

A thrown network error can mean a write succeeded. Back off and resume the original ID. If the record is absent, retry the same authorised intent under its original, unexpired ID. Never grant a second reward or issue a refund solely because a request failed.

The default protocol checks earlier snapshot versions again before invoking the callback. All participants then conditionally reserve the same versions. Servers reserve in sorted order, grouping consecutive local votes. A remote notification asks the owner to verify the persisted proposal. Its acknowledgement wakes the coordinator. Only a persisted decision can commit a trade. Access resolves pending records, and the next write folds in the result. Separate reads may straddle a commit.

## Options and maintenance

- `LeaseSeconds` defaults to 120. Leases renew every third of their lifetime. Close sessions before `Destroy()`, which cancels renewal tasks and disconnects messaging. Unreleased leases expire naturally.
- `CacheLeases` defaults to true. Snapshots are cached only for owned sessions and bypassed during the final quarter of a lease. Overlapping writes invalidate the cache. This assumes consistent clocks with less skew than that margin. Set it to false for uncached reads. No other writer, restore tool or instance may edit the underlying keys outside Accord.
- `TimeoutSeconds` defaults to 20. It limits the decision window. Platform calls can take longer. `PollSeconds` defaults to 2 and caps retry waits. The Roblox adapter waits up to 1.5 seconds for a notification acknowledgement before checking the durable decision.
- `Retries` defaults to four additional attempts after retryable failures, with bounded exponential backoff. Standard read and write budgets are checked before each request. Ordinary requests leave `ReservedBudget` (default 4) for session opens, renewals and closes. They wait up to `BudgetWaitSeconds` (default 10) for budget before failing. Service failures can still reach callers.
- `Migrations` is an ordered array of pure, non-yielding functions that mutate a draft on open. Existing unversioned profiles start at zero. New defaults must already be current. Migrations and lease acquisition share one write. Reads and reservations refuse mismatched schemas. Drain old servers before changing the array. Rehearse upgrades in a dedicated namespace.
- Standard decisions discard draft data immediately. Parallel commits keep both profiles until compaction. The local cache holds up to 512 decisions. Ordinary IDs retain a durable receipt indefinitely. For bounded retention, create and save an ID with `store:NewId(seconds)`. Its lifetime must exceed the decision timeout by at least 60 seconds. Expired submissions are rejected.
- After a further 60 seconds an expired receipt becomes eligible for collection. Every `CleanupSeconds` (default 120, minimum 10, zero disables scheduling), each live store checks one page of up to ten `t:E_` keys. Use `store:CleanupAsync()` to run one pass, or `store:CollectAsync(id)` for a specific receipt. Active owners and unresolved work defer removal. Collection can advance profile versions and consumes listing, read, write and removal budgets. Limit scheduling to designated servers in large deployments. Collection does not erase historical versions.
- Use a new namespace for this experimental build or stop all earlier versions before upgrading. Do not mix protocol versions.

## Verification and performance

Run `lune run Stress.luau 1 50000 200000` for 50,000 deterministic waves of four overlapping transfers, followed by 200,000 clean transfers. Reproduce one wave with `lune run Stress.luau 29293 1`. The scheduler interleaves reads, conditional writes and responses. It injects server loss, conflicting writers, dropped and duplicate deliveries, reordering, throttling and lost write acknowledgements. Each wave ends with expiry, session takeover and replay checks. It compares balances and item ownership against an independent ledger after each persisted mutation.

The stress harness enables the optional handoff and simulates read and write failures, late writes and complete cache loss. With seed 1 the 200,000 contested attempts produced 49,018 commits, 128,359 aborts and 22,623 attempts without a proposal. All 200,000 clean transfers committed. Neither run detected a balance, item ownership or decision violation.

Use `lune run Stress.luau 1 50000 200000 parallel` to schedule concurrent reservation requests, interrupted coordinators, competing trades and retries. The clean phase explicitly finalizes each trade and checks both stored profiles.

`store:GetMetrics()` returns cumulative adapter attempts for reads, updates, removals, messages and budget waits. It also reports `MemoryReads`, `MemoryWrites`, `MemoryHits` (decoded packets) and `MemoryFallbacks` (adapter misses and errors). Subtract snapshots across all participants. A single Studio Play smoke test with the Roblox services measured the following warm paths including readback, excluding opening, closing and background lease renewal. Times are individual observations, not latency guarantees.

| Operation | GetAsync | UpdateAsync | Messages | Elapsed |
| --- | ---: | ---: | ---: | ---: |
| Single owned profile | 0 | 1 | 0 | 0.30 s |
| Two profiles on one owner | 1 | 4 | 0 | 1.49 s |
| Two store instances in one Studio server | 4 | 5 | 2 | 2.59 s |

When the remote participant comes first in sorted order its subsequent read can require one more decision lookup. The clean simulator alternates ownership and counts one notification per trade. It models the wait without a separate network acknowledgement. Cold profiles, contention, budget waits, retries and maintenance cost more. [Roblox charges UpdateAsync against both read and write budgets](https://create.roblox.com/docs/cloud-services/data-stores/error-codes-and-limits).

### Parallel transaction experiment

One Studio Play server ran interleaved trades with small coin and item profiles already open. Timings start before `TransactionAsync` and include the callback, durable decision and return of any committed snapshots. They exclude session setup, background cleanup and independent verification reads. The two-owner cases used separate Accord instances in the same server. These trials measured clean requests with no budget waits.

| Path | Trials | Median | Range | Under 1 s | DataStore calls before return | Background updates |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Standard, two owners | 3 | 3.058 s | 3.045-3.208 s | 0/3 | 9 | 0 |
| Parallel, two owners | 10 | 0.827 s | 0.792-1.046 s | 9/10 | 4 | 3 |
| Parallel, one owner | 5 | 0.895 s | 0.833-1.108 s | 4/5 | 4 | 3 |

Each parallel trade returned the correct snapshots. Both owners then reread their profiles concurrently to verify the persisted outcome. Including those separate reads, the two-owner parallel median was 1.137 s. The rereads used three GetAsync calls across the two owners while cleanup was in progress. The standard path served its follow-up reads from cache. The samples are too small to rank the two parallel ownership arrangements or promise a one-second deadline.

With seed 1, the parallel stress test committed all 200,000 clean trades. Among 200,000 competing intents, 67,088 committed, 112,113 aborted and 20,799 had no transaction marker at recovery lookup. No balance, item or decision check failed. The scheduler injects server loss and faults and deliberately overlaps trades on just four profiles. The abort rate is specific to this workload.

### MemoryStore experiment

Two store instances in one Studio Play server used real DataStoreService and MessagingService. Each comparison used the same small coin and item exchange with a local first key and already open profiles. For each mode, three trades were measured from submission through decision. The follow-up balance checks and session setup were outside the timer.

| Path | Samples in seconds | Median | DataStore calls | MemoryStore calls |
| --- | --- | ---: | ---: | ---: |
| Automatic, handoff off | 2.958, 3.220, 2.919 | 2.958 | 9 | 0 |
| Automatic, handoff on | 2.820, 2.899, 3.021 | 2.899 | 8 | 2 |
| Manual preparation, handoff on | 2.903, 2.766, 3.045 | 2.903 | 8 | 2 |
| Final confirmation alone | 0.497, 0.317, 0.412 | 0.412 | 1 | 0 |

The small automatic timing difference falls within the observed variation. The prepared path shifts work earlier and adds one write in total. The mixed configuration with only the coordinator enabled also committed via durable fallback.

The Studio smoke test exercised real persistence, session exclusion, transfer, duplicate replay and reloading both profiles. See [Live multi-server testing](#live-multi-server-testing) for runs on separate Roblox servers. Real network partitions, servers with players, long-running budget behaviour and production player data remain untested.

## Live multi-server testing

The `live` folder runs Accord on real Roblox servers via Open Cloud Luau Execution tasks. Each task runs in its own headless server, and a place allows up to 10 at once. The driver uploads `dist/Accord.rbxm`, so the place doesn't need republishing. Every run writes to a fresh `AccordLive_<run>` data store. Create a user API key restricted to the experience with the `universe.place.luau-execution-session` read and write scopes. Save it to a file outside the repository.

Set `ACCORD_UNIVERSE_ID` and `ACCORD_PLACE_ID` in your environment before running a live test. See the [PowerShell setup](docs/operations/testing.md#run-a-live-test-safely).

- `lune run live/Smoke.luau <key file>` checks that two servers share DataStore, MemoryStore and MessagingService.
- `lune run live/Lifecycle.luau <key file>` checks two live servers for autosave, lock transfer, queued delivery, offline edits, version handling and receipt listing in a fresh namespace.
- `lune run live/Soak.luau <key file> bench <standard|memory|parallel>` has one server trade with a second for 75 seconds.
- `lune run live/Soak.luau <key file> soak <mode>` runs three servers trading paced transfers across six profiles.
- `lune run live/Soak.luau <key file> crash <mode>` also lets one server's task time out partway through its trades.
- `lune run live/Soak.luau <key file> verify <scenario> <mode> <stamp>` re-verifies a run from the timestamp in its name.

After the traders stop, verifier tasks resolve every trade ID, take over each profile and read it back. The driver then replays the deterministic trade plan. It checks every balance against the committed trades, every item exists exactly once, and initiator reports match the final decision. Results go to `dist/live`.

Without players online, the whole experience gets 300 standard reads and 300 writes per minute, shared by all servers, and each server gets 60 of each. That allows roughly 30 standard-mode trades a minute across the experience, so the soak paces its traders. Live servers with players get much larger budgets.

On 2026-12-19, the two-server benchmarks committed every trade that wasn't throttled, with no integrity failures.

| Mode | Committed | Median | p95 |
| --- | ---: | ---: | ---: |
| Standard | 30 | 2.40 s | 2.80 s |
| MemoryStore | 26 | 2.45 s | 3.15 s |
| Parallel | 27 | 1.90 s | 3.72 s |

Parallel mode sends every request from the initiating server, so back-to-back trades waited on that server's budget. Its first trade took 0.72 s. An unpaced three-server soak and a crash run, where one server stopped mid-trade, both passed the balance and item checks. Throttling caused many aborts and lost leases in the unpaced runs. As a result, sessions now keep a reserved request budget (`ReservedBudget`, default 4), failed renewals retry within two seconds, and ordinary requests wait up to `BudgetWaitSeconds` (default 10) for budget before failing.
