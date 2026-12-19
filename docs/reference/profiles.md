# Store and session API

Accord exports a server-only module. Use a dot on `Accord` and a colon on stores and sessions. A trailing `?` marks an optional argument or a value that can be nil. Calls ending in `Async` may yield and throw. Handle service failures with `pcall` separately from an unsuccessful return.

## Create a store

| Call | Returns | Purpose |
| --- | --- | --- |
| `Accord.New(name, options?)` | `Store` | Live Roblox DataStore, messaging and optional MemoryStore handoff. |
| `Accord.Mock(name, options?)` | `Store` | In-memory data shared by mock handles of the same name within one server. |
| `store:Destroy()` | Nothing | Close managed profiles concurrently and disconnect workers. |

See [options and defaults](options.md). If a managed close fails, `Destroy()` can throw and leave the handle available for recovery. Close raw tokens explicitly before destroying the store.

## Managed sessions

| Call | Returns | Behavior |
| --- | --- | --- |
| `store:StartPlayerSessionAsync(player)` | `ProfileSession?, string?` | Claim `User_<UserId>` and handle departure automatically. |
| `store:StartSessionAsync(key, default?)` | `ProfileSession?, string?` | Claim a named record. The caller ends it. |
| `store:GetSession(key)` | `ProfileSession?` | Find a local managed handle without a network call. |
| `store:ReadAsync(key)` | `Profile?, string?` | Copy the committed data, excluding local unsaved edits. |

A `ProfileSession` contains `Key`, `Token` and `Data`. Keep the token on the server. Use `Data` for mutable gameplay fields. Check [acquisition failures](../operations/troubleshooting.md#loading-a-profile) when a start call returns nil.

| Session method | Returns | Behavior |
| --- | --- | --- |
| `profile:IsActive()` | `boolean` | Check local lease validity and whether closing has begun. |
| `profile:Reconcile()` | Nothing | Recursively fill missing string fields from the session template. |
| `profile:SaveAsync()` | `boolean, string?` | Save a changed draft or refresh a clean one. |
| `profile:RefreshAsync(discardChanges?)` | `boolean, string?` | Refresh from committed data. Pass true only to intentionally discard edits. |
| `profile:EndSessionAsync()` | `boolean, string?` | Save and release the session. |
| `profile:OnSessionEnd(callback)` | Disconnect function | Receive `Closed`, `SessionLost` or `SaveFailed`. A late subscriber receives the existing reason. |
| `profile:OnSave(callback)` | Disconnect function | Runs `callback(closing)` just before every save attempt, including the final one. Edits made here are saved. Must not yield. |
| `profile:OnRefresh(callback)` | Disconnect function | Runs after committed data, such as a trade, replaces the session's data. Use it to re-send state to clients. |
| `profile:OnMessage(handler)` | Disconnect function | Set one handler receiving `(id, data)` and returning a boolean. |

## Direct writes with raw tokens

Use this lower-level API if you want each write to go through a conditional DataStore update. These methods do not create an editable `profile.Data` session.

| Call | Returns | Behavior |
| --- | --- | --- |
| `store:OpenAsync(key, default)` | `string?, string?` | Try ownership once. Return a token or a reason. A successful live store starts renewal. |
| `store:RenewAsync(token)` | `boolean` | Extend a valid lease immediately. |
| `store:UpdateAsync(token, transform)` | `Profile?, string?` | Apply a pure, non-yielding `(draft) -> boolean` and return saved data. |
| `store:CloseAsync(token)` | `boolean` | Release the token. A managed token routes through its session's close logic. |

`UpdateAsync` can invoke a transform multiple times. Reject a change with false. A managed token returns `ManagedSession` on this method. After an ambiguous open, retry on the same store instance. After an ambiguous increment, do not repeat the increment blindly. Use a [transaction ID](transactions.md#receipt-lifetime) when a change needs durable deduplication.

## Offline administration

| Call | Returns |
| --- | --- |
| `store:ViewAsync(key)` | `View?, string?` |
| `store:EditOfflineAsync(key, expectedVersion, transform)` | `View?, string?` |
| `store:ListVersionsAsync(key, limit?)` | Array of `VersionInfo`, newest first. Default 30, range 1–100. |
| `store:ReadVersionAsync(key, version)` | `Profile?, string?` |
| `store:RestoreVersionAsync(key, version, expectedVersion)` | `View?, string?` |

A `View` holds `Data`, numeric `Version` and boolean `IsLocked`. A `VersionInfo` holds string `Version`, millisecond timestamp `CreatedTime` and boolean `IsDeleted`. Read [offline edits and backups](../guides/backups.md) before restoring a profile.

## Messages and diagnostics

| Call | Returns or callback |
| --- | --- |
| `store:MessageAsync(key, id, data)` | `boolean, string?`. Queue an instruction for an existing profile. |
| `store:GetHealth()` | `"Healthy"` or `"Degraded"` for this handle. |
| `store:GetMetrics()` | A copy of the cumulative `Metrics` counters. |
| `Accord.OnError(callback)` | Disconnect function. Callback receives `(storeName, operation, detail)`. |
| `Accord.OnHealthChanged(callback)` | Disconnect function. Callback receives `(storeName, health, operation)`. |

`Metrics` has `Reads`, `Updates`, `Removes`, `Messages`, `BudgetWaits`, `MemoryReads`, `MemoryWrites`, `MemoryHits` and `MemoryFallbacks`. Subtract two snapshots to measure an interval. Read counters describe adapter operations, not completed trades.

## Keys and data

Keys and IDs must contain 1–48 ASCII letters, digits, underscores or hyphens. The format `E_<timestamp>_<hex>` is reserved for expiring transaction IDs.

Store plain tables with UTF-8 strings, finite numbers, booleans and nested tables. Choose string keys or a dense array starting at 1 for each table. Metatables, cyclic references, sparse or mixed arrays and unsupported values are rejected. The nesting limit is 64 tables. Keep space for the stored profile and its transaction metadata.
