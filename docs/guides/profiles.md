# Player profiles

A managed session gives one server the right to edit a profile. Your game changes fields in memory. Accord renews ownership, saves progress, and releases the lock when the player leaves.

## Load on join

Use one store per namespace on each server. This example uses `Accord.Mock` so you can test it immediately. Replace it with `Accord.New` only after [setting up a test namespace](../operations/rollout.md).

```lua title="ServerScriptService/Players.server.luau"
--!strict

local Players = game:GetService("Players")
local ServerStorage = game:GetService("ServerStorage")
local Accord = require(ServerStorage.ServerPackages.Accord)

local store = Accord.Mock("PlayerData", {
	Template = { Coins = 0, Items = {} },
})

Players.PlayerAdded:Connect(function(player)
	local profile = store:StartPlayerSessionAsync(player)
	if not profile then
		player:Kick("Your data could not be loaded. Please rejoin.")
		return
	end
	profile:Reconcile()
	profile.Data.Coins += 10
end)
```

That is the whole lifecycle. Accord autosaves every 60 seconds, then saves and releases the lock when the player leaves or the server shuts down.

??? example "Production version with error handling"
    This adds `pcall`, a guard against double loading, a kick when the session ends early, and support for players who joined before the script ran.

    ```lua title="ServerScriptService/Players.server.luau"
    --!strict

    local Players = game:GetService("Players")
    local ServerStorage = game:GetService("ServerStorage")
    local Accord = require(ServerStorage.ServerPackages.Accord)

    local store = Accord.Mock("PlayerData", {
    	Template = { Coins = 0, Items = {}, Settings = { Music = true } },
    	AutoSaveSeconds = 60,
    })
    local loading: { [Player]: boolean } = {}

    local function load(player: Player)
    	if loading[player] then
    		return
    	end
    	loading[player] = true
    	local ok, profile, reason = pcall(store.StartPlayerSessionAsync, store, player)
    	loading[player] = nil
    	if not ok or not profile then
    		warn("Profile unavailable", reason or profile)
    		if player.Parent == Players and reason ~= "PlayerLeft" then
    			player:Kick("Your data could not be loaded. Please rejoin.")
    		end
    		return
    	end
    	profile:OnSessionEnd(function(why)
    		if why ~= "Closed" and player.Parent == Players then
    			player:Kick("Your data session ended. Please rejoin.")
    		end
    	end)
    	if profile:IsActive() then
    		profile:Reconcile()
    		print(player.Name, profile.Data.Coins)
    	end
    end

    Players.PlayerAdded:Connect(load)
    for _, player in ipairs(Players:GetPlayers()) do
    	task.spawn(load, player)
    end
    ```

`StartPlayerSessionAsync` uses `"User_" .. player.UserId`. A new profile receives its own copy of the template. `Reconcile()` fills missing string fields recursively. It preserves false values, existing arrays and other saved fields. Use a [migration](migrations.md) for renames or type changes.

## Make an ordinary change

Once the player has loaded, retrieve the profile from the same store. Check ownership again after any yield. Pass the instance created above to this helper.

```lua
--!strict

local ServerStorage = game:GetService("ServerStorage")
local Accord = require(ServerStorage.ServerPackages.Accord)

local function setMusic(store: Accord.Store, player: Player, enabled: boolean)
	local profile = store:GetSession("User_" .. player.UserId)
	if profile and profile:IsActive() then
		profile.Data.Settings.Music = enabled
	end
end
```

Never replace the session's `Data` property. Edit its fields. Refreshes preserve the root table but can replace nested tables, so avoid keeping an inventory reference across a yield.

## React to saves and trades

Two hooks cover the moments when Accord touches the data itself.

```lua
profile:OnSave(function(closing)
	if closing then
		profile.Data.LastSeenAt = os.time()
	end
end)

profile:OnRefresh(function()
	sendToClient(player, profile.Data)
end)
```

`OnSave` runs just before each save attempt. `closing` is true for the final save when the session ends, which can run more than once if that save is retried. If a trade changes the profile while a save is waiting, Accord discards the edits made by `OnSave`, loads the trade's result and runs `OnSave` again, so make those edits safe to repeat. `OnRefresh` runs when a committed change from outside, such as a trade, replaces the session's data. Nested tables are new after a refresh, so re-read them.

## When progress becomes durable

| Event | What Accord does |
| --- | --- |
| Normal play | Checks every 60 seconds by default and writes changed data. |
| Manual checkpoint | `profile:SaveAsync()` saves the current draft. Edits during the write remain dirty. |
| Save with a lost reply | The call throws, but the write may have landed. The draft counts as unsaved until a later save or refresh confirms it. |
| Trade | Flushes pending local edits before proposing the trade. These edits survive an aborted trade. |
| Player leaves | Attempts to save and release the lease in one conditional write. |
| Graceful shutdown | Attempts to close managed sessions concurrently within the shutdown window. |
| Abrupt crash | The lease expires naturally. Progress since the last successful write can be lost. |

Use [transactions](trades.md) for grants that need deduplication. A successful change to `profile.Data` alone is never proof of a durable grant.

## What happens on a server hop?

1. The new server attempts to claim the key. If another server owns it, Accord requests a release.
2. The old server checks the session token and confirms that the player left. A request cannot evict a connected player.
3. The new server retries with a delay of one to five seconds. A crashed owner's lock must expire. The default lease is 120 seconds and renews every 40 seconds.
4. The new server claims the key through a conditional write. Leaving during loading cancels the attempt. An acquired but cancelled session is released.

The default acquisition deadline is 130 seconds. See [options](../reference/options.md) for customization and [troubleshooting](../operations/troubleshooting.md) for return reasons.

## Shared data

Use `store:StartSessionAsync("Guild_42", { Members = {} })` for records without a player. The optional default replaces the template for that session. Call `profile:EndSessionAsync()` yourself when finished. A player departure cannot automatically close a guild session.

## When a save conflicts

If another transaction changes a profile after you edit it, the save can return `false, "Conflict"`. Stop editing and compare the draft with `store:ReadAsync(profile.Key)`. Keep a copy of any change you can independently verify. Only then use `profile:RefreshAsync(true)` to discard the draft and load committed data. Reapply validated changes individually. Copying back the whole inventory can reverse a completed trade.

A save whose reply was lost is not a conflict. The next save recognizes its own earlier write and carries on. With `ParallelTransactions`, trades from other servers can finish before the save is confirmed. The save can then still return `Conflict`.
