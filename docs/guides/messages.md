# Profile messages

Use a queued message to send an instruction to an existing profile, even if its player is offline. Accord stores the message first. A notification prompts the current owner to check its inbox.

## Send an instruction

Use the same store namespace on both servers. In this example `store` is your existing Accord store. Generate a unique ID on the server for each new instruction. Keep that ID for retries.

```lua
--!strict

local ServerStorage = game:GetService("ServerStorage")
local Accord = require(ServerStorage.ServerPackages.Accord)

local function sendSetting(store: Accord.Store, key: string, id: string, enabled: boolean)
	local ok, accepted, reason = pcall(store.MessageAsync, store, key, id, {
		Kind = "SetMusic",
		Enabled = enabled,
	})
	if not ok then
		warn("Message outcome unknown", accepted)
	elseif not accepted then
		warn("Message refused", reason)
	end
end
```

A successful response means the queue accepted the instruction. It does not establish that a player has seen it.

## Handle a delivery

Register the handler when the profile loads. This example assumes the template includes `Settings.Music`. The assignment can safely run more than once.

```lua
--!strict

local ServerStorage = game:GetService("ServerStorage")
local Accord = require(ServerStorage.ServerPackages.Accord)

local function listen(profile: Accord.ProfileSession)
	return profile:OnMessage(function(id, data)
		if data.Kind ~= "SetMusic" or type(data.Enabled) ~= "boolean" then
			warn("Review unrecognized message", id)
			return false
		end
		profile.Data.Settings.Music = data.Enabled
		return true
	end)
end
```

Only one handler can be registered per session. Call the returned function to disconnect. Returning true allows Accord to save changed data and acknowledge the message. Returning false or throwing leaves it at the front of the queue. Repair a permanently failing handler promptly because later messages wait behind it.

!!! warning "A message can arrive more than once"
    A crash can occur after saving a change but before removing the message. Setting a preference twice is harmless. Incrementing a balance twice is not. For rewards, persist a separate transaction ID for the grant and check the durable outcome before acknowledging.

## Delivery limits

| Limit or result | Meaning |
| --- | --- |
| 32 pending messages | Further new messages return `Full`. |
| 16 KiB validation budget | Includes field and value overhead. Oversized or unsupported data throws. |
| Eight per pass | Accord processes the queue in order. A ten-second poll backs up notifications. |
| `Missing` | The target profile does not exist. |
| `Conflict` | An existing pending ID carries different data. |
| Repeated ID and data | Accepted once while still pending. The queue does not retain completed IDs. |

Inbox keys use `m:<key>` and have no automatic expiry. Include them in your [privacy and retention process](../operations/rollout.md#storage-and-retention).
