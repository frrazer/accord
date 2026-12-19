# Get started

Install Accord with Wally, then run a two-player transfer in Studio. The example uses a mock store, so it needs no API key, live data or second player.

## 1. Install the server package

Add the dependency to your project's `wally.toml`. If the section already exists, add only the line for Accord.

```toml title="wally.toml"
[server-dependencies]
Accord = "frrazer/accord@0.1.0"
```

```sh
wally install
```

Map `ServerPackages` into `ServerStorage` in your Rojo project. Merge this example with your existing tree.

```json title="default.project.json"
{
  "name": "Example",
  "tree": {
    "$className": "DataModel",
    "ServerStorage": {
      "$className": "ServerStorage",
      "ServerPackages": { "$path": "ServerPackages" }
    }
  }
}
```

Sync with Rojo. The server should see `ServerStorage.ServerPackages.Accord`. If you imported the standalone model directly under `ServerStorage`, use `require(ServerStorage.Accord)` instead.

## 2. Run a transfer

Create a server Script under `ServerScriptService`, paste the example and press **Play**. This intentionally uses assertions so a failed step stops the demo at the relevant line.

```lua title="ServerScriptService/FirstTrade.server.luau"
--!strict

local ServerStorage = game:GetService("ServerStorage")
local Accord = require(ServerStorage.ServerPackages.Accord)

local store = Accord.Mock("FirstTrade")
local alice = assert(store:StartSessionAsync("Alice", { Coins = 100 }))
local bob = assert(store:StartSessionAsync("Bob", { Coins = 40 }))
local id = store:NewId(3600)

local function transfer(profiles: { [string]: Accord.Profile }): boolean
	if profiles.Alice.Coins < 25 then
		return false
	end
	profiles.Alice.Coins -= 25
	profiles.Bob.Coins += 25
	return true
end

local keys = { alice.Key, bob.Key }
local result = store:TransactionAsync(id, keys, transfer, alice.Token)
assert(result.Status == "Committed")
print(result.Status, alice.Data.Coins, bob.Data.Coins)

local replay = store:TransactionAsync(id, keys, transfer, alice.Token)
assert(replay.Status == "Committed")
assert(alice.Data.Coins == 75 and bob.Data.Coins == 65)
store:Destroy()
```

## 3. Check the result

The Output window should show **Committed 75 65**. The second submission uses the same ID, so Alice pays only once. Change the amount to more than 100 on a fresh run to see the commit assertion fail after the callback rejects the transfer.

!!! tip "Reset the demo"
    Mock handles with the same name in the same server share data. Stop Play and start a new session to reset all mock data.

## 4. Connect a player

Continue with [player profiles](guides/profiles.md) for a complete join handler. For live testing, replace `Accord.Mock("FirstTrade")` with `Accord.New("AccordSandbox")` in a separate test experience. Use `pcall` around yielding calls and handle both thrown errors and returned reasons.

!!! warning "Keep real player data separate"
    A live store uses Roblox services even in Studio. Do not point this demo at a production namespace. A mock never switches to live storage, and a live store never silently falls back to the mock.
