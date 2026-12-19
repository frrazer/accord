# Accord

A server-only Roblox DataStore library. Player profiles with autosaving and session locking, plus transactions that span multiple profiles and survive crashes.

**[Documentation](https://frrazer.github.io/accord/)** · [Quickstart](https://frrazer.github.io/accord/quickstart.html) · [API reference](https://frrazer.github.io/accord/reference/profiles.html)

> Accord is in beta. Try it with `Accord.Mock` or a test experience before using it on real player data.

## Install

```toml
[server-dependencies]
Accord = "frrazer/accord@0.1.0"
```

Run `wally install` and map `ServerPackages` into `ServerStorage`.

## Use

```lua
local store = Accord.New("PlayerData", {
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

Accord autosaves, then saves and releases the lock when the player leaves or the server shuts down.

Move coins between two players with a transaction. It either commits on both profiles or changes nothing.

```lua
local keys = { sender.Key, recipient.Key }
local result = store:TransactionAsync(store:NewId(3600), keys, function(drafts)
	if drafts[sender.Key].Coins < 25 then
		return false
	end
	drafts[sender.Key].Coins -= 25
	drafts[recipient.Key].Coins += 25
	return true
end)
```

## Develop

```powershell
./scripts/install.ps1
./scripts/check.ps1
```

The check formats, analyses, runs the tests and builds into `dist`. Preview the docs with `uvx zensical@0.1.7 serve`.

## License

[MIT](LICENSE)
