# Transaction API

All transaction methods belong to a store. See [trades and recovery](../guides/trades.md) for a working transfer and the recovery decision table.

## Submit

`store:TransactionAsync(id, keys, transform, requiredToken?) → Result`

Submit an automatic transaction. Every profile must already exist. Supply a nonempty array of distinct keys. The optional session token must belong to a participant. Use the token from the server that accepted the player's request.

`store:PrepareAsync(id, keys, transform, requiredToken?) → Result`

Reserve changes for explicit confirmation. The callback has the same signature as an automatic trade. The standard protocol handles manual trades even when parallel mode is on.

A `Transform` receives a dictionary of draft profiles indexed by key and returns a boolean. Each draft is a copy. Return true to propose it or false to reject. Do not add or remove participants in the callback.

!!! warning "An ID represents one intent"
    A replay can return the first decision without executing your callback. Reusing an ID for different profile sets or a different confirmation mode is an error. Accord cannot detect different offers for the same keys and mode.

## Decide and recover

| Call | Returns | Purpose |
| --- | --- | --- |
| `store:CommitAsync(id)` | `Result?` | Commit a prepared manual trade once authorized. |
| `store:AbortAsync(id)` | `Result?` | Cancel a manual trade that has no final decision. |
| `store:StatusAsync(id)` | `Result?` | Inspect a decision. Looking up overdue pending work can abort it. |
| `store:ResumeAsync(id)` | `Result?` | Continue a standard proposal or inspect a parallel decision. Never approves a manual trade. |
| `store:FinalizeAsync(id)` | `boolean` | Finish parallel cleanup. Returns false for standard, unknown or unresolved work. |

A nil result indicates no matching decision was found. It does not prove a service call failed before writing. Look up the same ID again after a delay if the outcome is ambiguous.

## Result

| Field | Type | Meaning |
| --- | --- | --- |
| `Id` | `string` | Original transaction ID. |
| `Status` | `string` | One of the five states below. |
| `Reason` | `string?` | Detail such as `Conflict`, `Rejected`, `Busy` or `Timeout`. |
| `CommittedProfiles` | Dictionary of profiles, optional | Snapshots from a fresh successful parallel commit. Absent on replay or lookup. |

- **Committed** — the durable decision applies all changes.
- **Aborted** — the decision rejects all changes.
- **Preparing** — the transaction has yet to reach a final decision.
- **Prepared** — all reservations are held pending explicit approval.
- **Unavailable** — the attempt could not submit a proposal. Inspect the reason.

The first two states are final. A parallel snapshot reflects commit time. Use `ReadAsync` when you need the latest value.

## Receipt lifetime

| Call | Return | Behavior |
| --- | --- | --- |
| `store:NewId(retentionSeconds)` | `string` | Create an expiring ID. Supply an integer from `TimeoutSeconds + 60` through 315,360,000. |
| `store:CollectAsync(id)` | `boolean, string?` | Attempt to remove one eligible receipt after checking its participants. |
| `store:CleanupAsync()` | `number` | Run one cleanup pass and return the number collected. Reports zero if another pass is active. |

Ordinary IDs keep receipts indefinitely. An expiring ID stops accepting new submissions at expiry. After another 60 seconds, cleanup can advance participant versions and remove the receipt. `Retained` means the deadline has not passed, `Permanent` means the receipt is ineligible, and `Busy` means a participant or decision still blocks cleanup.

Keep IDs long enough for all retries and reconciliation. [Scheduled cleanup](options.md#maintenance) does not remove historical Roblox versions.
