# Offline edits and backups

Use trusted server tools for maintenance. Accord can inspect an active account, but a conditional offline write requires an existing, unlocked profile with no unresolved transaction.

## Two kinds of version

| Identifier | Type | Purpose |
| --- | --- | --- |
| `view.Version` | Number | Detect a change since you inspected the current profile. |
| `backup.Version` | String | Select a specific backup from Roblox version history. |

`store:ViewAsync(key)` returns an independent copy of committed `Data`, its `Version` and `IsLocked`. Editing this copy has no effect on storage. The store never exposes another server's unsaved changes.

## Change an offline setting

Use the numeric version from the view you inspected. Invoke this helper through `pcall` and check both return values.

```lua
--!strict

local ServerStorage = game:GetService("ServerStorage")
local Accord = require(ServerStorage.ServerPackages.Accord)

local function disableMusic(store: Accord.Store, key: string): (Accord.View?, string?)
	local view, reason = store:ViewAsync(key)
	if not view then
		return nil, reason
	end
	if view.IsLocked then
		return nil, "Locked"
	end
	return store:EditOfflineAsync(key, view.Version, function(data)
		if type(data.Settings) ~= "table" then
			return false
		end
		data.Settings.Music = false
		return true
	end)
end
```

Accord checks ownership and version again at write time. If a player joins during your edit, handle `Locked`. If another write wins, inspect the new data before trying again. The callback returning false yields `Rejected`.

## Restore a backup

1. Load a fresh `ViewAsync(key)` and record the numeric version. Stop if locked.
2. Call `ListVersionsAsync(key, 10)` for recent backups. Review `CreatedTime` and skip entries with `IsDeleted`.
3. Use `ReadVersionAsync(key, backup.Version)` to inspect the intended data. Check related accounts and receipts.
4. Call `RestoreVersionAsync(key, backup.Version, view.Version)` only after approving the exact change. Verify the returned view.

A restore writes data as a new current version. It never restores old locks, session tokens or reservations. An unresolved historical row returns `PendingVersion`. Incompatible schemas return `MigrationRequired`.

!!! danger "Do not roll back one side of a trade"
    Restoring a player who already sent an item can create a second copy. Use a [compensating transaction](trades.md) to correct the related profiles together.

[Roblox version history](https://create.roblox.com/docs/cloud-services/data-stores/versioning-listing-and-caching) can replace a backup during the same UTC hour. If a previously listed version returns `Missing`, inspect the current list again. Never silently restore a different version. The Studio mock retains individual writes, so this distinction matters in live testing.
