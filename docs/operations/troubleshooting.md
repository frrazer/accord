# Troubleshooting

Treat a returned refusal and a thrown service error separately. `pcall` tells you whether the call completed. Its second and third results may still contain a nil profile and a reason.

## Loading a profile

| Symptom | Check and action |
| --- | --- |
| `Locked` | Check for duplicate join handlers or a local session. Managed acquisition can also return immediately if waiting is disabled. Use `GetSession` to find the existing handle. |
| `Busy` | Wait for a pending operation or trade to finish. Retry with backoff. |
| `Timeout` | The acquisition deadline elapsed. A crashed owner's lease may still be active. Check the store name and lease settings before retrying. |
| `PlayerLeft` | The caller left during loading. Stop the join flow. |
| `Closed` | The store started shutting down. Stop issuing requests on this handle. |
| `Missing` | Confirm the exact store and key. A read does not create a profile. |
| `MigrationRequired` | Check that all servers use the same ordered migrations. Open with a compatible build to run pending upgrades. |

Never load an empty replacement after an uncertain request. Doing so risks overwriting existing progress.

## Saving and trading

**A save threw an error.** The write may have landed without a reply. Keep the session open and save again. Autosave retries by itself. Accord recognizes its own earlier write and never treats another write as its own.

**A save returned `Conflict`.** Something else changed the profile. Stop editing. Read the committed profile and compare it with the draft. `RefreshAsync(true)` discards local edits. Use it only after deciding what to preserve.

**The session ended.** `Closed` means normal closure. For `SessionLost`, stop gameplay writes immediately. A `SaveFailed` event on departure means the last draft may not have persisted. Investigate the associated failure and allow any remaining lease to expire.

**A trade timed out.** Recover by [the original ID](../guides/trades.md#recover-a-lost-reply). An exception, missing reply or absent local snapshot is not an instruction to grant a refund.

**A trade aborted with `IncompatibleLease`.** Check parallel mode on every server and reopen existing sessions after upgrading the fleet.

**Raw updates return `ManagedSession`.** Use `profile.Data` and `SaveAsync` for managed profiles. Use `OpenAsync` for a raw token.

**A message never arrives.** Confirm a handler is registered, check the first queued message for a rejection and wait for the polling fallback. A failed handler blocks following messages.

## Observe errors and service health

```lua
--!strict

local ServerStorage = game:GetService("ServerStorage")
local Accord = require(ServerStorage.ServerPackages.Accord)

local stopErrors = Accord.OnError(function(name, operation, detail)
	warn(name, operation, detail)
end)

local stopHealth = Accord.OnHealthChanged(function(name, health, operation)
	print(name, health, operation)
end)
```

Register once at server startup. Call `stopErrors()` and `stopHealth()` to disconnect. Redact sensitive details before forwarding logs.

A handle starts `Healthy`. A failed monitored operation can mark it `Degraded`. Recovery requires the failed operation to succeed again. Session, transform and delivery errors also produce diagnostic events without declaring a service outage.

## Budget pressure

Compare two `GetMetrics()` snapshots across all participating servers. Rising `BudgetWaits` means calls waited for quota. It does not count failed trades. Slow bursts, reduce unnecessary reads, and spread receipt cleanup across time. Check the initiating server first if parallel transactions are slower than expected.
