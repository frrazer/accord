# Trades and recovery

Use a transaction when two or more changes must stand or fall together. A transfer takes an ID, the profile keys, a pure callback, and an optional initiating session token.

## Before submitting

- Validate the players, their ownership, the exact offer and both approvals on the server. Rate-limit client requests.
- Assign a unique ID to the authorized intent and **save it before submitting**. Reuse it only for that exact intent. Accord cannot compare callbacks or detect a changed amount on replay.
- Pause gameplay edits on the affected profiles. Save dirty remote profiles on their owning servers. A coordinator can only flush local sessions.
- Capture the initiating player's token at authorization time. Passing it prevents a stale owner from starting a new proposal after losing the session.

## Transfer coins

Pass the ID, both profile keys and a callback that edits the drafts. `sender` and `recipient` are loaded sessions, and `id` is one you can recover after a restart.

```lua
local keys = { sender.Key, recipient.Key }
local result = store:TransactionAsync(id, keys, function(drafts)
	local from = drafts[sender.Key]
	local to = drafts[recipient.Key]
	if from.Coins < amount then
		return false
	end
	from.Coins -= amount
	to.Coins += amount
	return true
end, sender.Token)
```

Return `false` to abort. Nothing changes unless every profile commits.

??? example "Full helper with input checks"
    ```lua title="Transfer.luau"
    --!strict

    local ServerStorage = game:GetService("ServerStorage")
    local Accord = require(ServerStorage.ServerPackages.Accord)

    local function transfer(
    	store: Accord.Store,
    	id: string,
    	sender: Accord.ProfileSession,
    	recipient: Accord.ProfileSession,
    	amount: number
    ): Accord.Result
    	assert(sender:IsActive() and recipient:IsActive())
    	assert(sender.Key ~= recipient.Key)
    	assert(amount > 0 and amount < math.huge and amount % 1 == 0)
    	local keys = { sender.Key, recipient.Key }
    	return store:TransactionAsync(id, keys, function(drafts)
    		local from = drafts[sender.Key]
    		local to = drafts[recipient.Key]
    		if from.Coins < amount then
    			return false
    		end
    		from.Coins -= amount
    		to.Coins += amount
    		return true
    	end, sender.Token)
    end

    return transfer
    ```

Wrap the call in `pcall`. Only `result.Status == "Committed"` means the transfer succeeded. Clean local sessions refresh after commit. The remote owner may learn the outcome later. Use `RefreshAsync()` before relying on a remote result.

!!! warning "Keep the callback pure"
    Change only the draft tables and return a boolean. Do not yield, fire remotes, grant items outside the drafts, or make another DataStore request inside the callback. Multiple callers can compute proposals. Only one decision wins.

## How the decision works

1. **Read.** The coordinator reads the current profiles and runs your callback on independent copies.
2. **Reserve.** Each participant checks the expected version and session conditions before reserving the profile. Competing writes can cause the trade to abort.
3. **Decide.** Accord records a durable commit or abort. Notifications help participants find work. The recorded decision determines the result.
4. **Apply.** Accord reads or folds the committed changes into each profile. The underlying keys can finish at different times. Always read through Accord.

Two independent reads can straddle a commit. Use a transaction callback when a rule needs a consistent decision about several profiles.

## Add a confirmation step

Use `PrepareAsync` instead of `TransactionAsync` to reserve terms while the players confirm them.

| Phase | Server action |
| --- | --- |
| Offer | Validate terms, record a new ID and call `PrepareAsync` with the same arguments as a transfer. |
| Reserved | On `Prepared`, display the exact reserved terms. Check both players' confirmations against this offer. |
| Accepted | Call `CommitAsync(id)`. Check the returned status before showing success. |
| Cancelled or changed | Call `AbortAsync(id)`. Give any changed offer a fresh ID. |

The decision window starts at proposal creation. The default is 20 seconds, including service delays. A manual trade never authorizes itself. `ResumeAsync` can finish collecting reservations but cannot approve the trade.

## Recover a lost reply

A thrown error can follow a successful write. Record the failure, back off and look up the original ID with `StatusAsync`. Use `ResumeAsync` when automatic work needs to continue.

| Observed state | Safe next step |
| --- | --- |
| `Committed` | Treat the transfer as complete. Refresh affected sessions. |
| `Aborted` | No transfer took effect. A new authorized intent needs a new ID. |
| `Preparing` | Retry recovery with the same ID. Do not rerun rewards. |
| `Prepared` | Require the original approvals, or abort. |
| `Unavailable` | Check the reason and look up the ID before retrying. |
| `nil` | No decision was found. Check expiry. Retry only the same authorized, unexpired intent with the same ID. |

An expired ID is never permission to issue a second transfer. Retain your own evidence for reconciliation after receipt cleanup.

## Choose the write path

Start with the standard protocol. Optional MemoryStore handoff can replace a read with a short-lived packet checked against the durable proposal. Temporary packets contain profile data. A missed handoff falls back to DataStore.

`ParallelTransactions = true` lets trusted servers reserve two profiles directly for an automatic trade. The initiating server pays the request cost. This bypasses remote in-memory edits and disables lease caching. Deploy compatible readers and reopen sessions before enabling it. See [transaction options](../reference/options.md#transaction-options) and [measured costs](../operations/testing.md).
