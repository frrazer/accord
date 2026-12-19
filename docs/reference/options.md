# Options and defaults

Pass an optional table to `Accord.New(name, options)` or `Accord.Mock(name, options)`. Start with the defaults. Use the same protocol and migration settings across every server sharing a namespace.

## Profile options

| Option | Default | Effect |
| --- | --- | --- |
| `Template` | `{}` | Default profile for new managed sessions. Each gets a copy. |
| `Migrations` | `{}` | Ordered array of non-yielding functions that upgrade a profile on open. |
| `AutoSaveSeconds` | `60` | Interval between managed save checks. Positive and finite. |
| `LeaseSeconds` | `120` | Lifetime of a session lease. Renewal normally runs every third of the lease. |
| `AcquireTimeoutSeconds` | `LeaseSeconds + 10` | Time to wait for ownership. Zero tries once. An in-flight request can finish later. |
| `CacheLeases` | `true` | Cache snapshots only for locally owned leases. Bypassed during the final quarter of the lease and disabled in parallel mode. |

The default renewal interval is 40 seconds. A renewal error shortens the next delay to at most two seconds. Keep clocks consistent and always access Accord data through Accord.

## Transaction options

| Option | Default | Effect |
| --- | --- | --- |
| `TimeoutSeconds` | `20` | Positive decision window for a proposal. Include player confirmation and network delays. |
| `PollSeconds` | `2` | Positive polling interval for coordination. The acknowledgement wait is capped at 1.5 seconds. |
| `ParallelTransactions` | `false` | Enable direct reservations for automatic, two-key trades. Disables lease caching. |
| `UseMemoryStore` | `false` | Try a temporary handoff for a remote standard participant. Disabled in mock stores. |

### Parallel mode

All participating owners must opt in and reopen their leases. An incompatible active lease can cause `IncompatibleLease`. The initiating server makes the requests, which can concentrate budget usage. Remote unsaved edits are invisible to direct reservations. Pause edits and checkpoint both sides first.

The background finalizer folds results into participant profiles and compacts the receipt. Retry `FinalizeAsync(id)` if cleanup matters and the coordinator disappeared. Keep the protocol compatible across all readers until pending work and old leases have drained.

### MemoryStore handoff

Use this option on both owners. Same-owner trades skip the handoff. The temporary packet can contain player data. A successful handoff can replace one DataStore read, but every durable decision still uses DataStore. Misses and service errors fall back to the standard protocol.

## Request budgets

| Option | Default | Valid range |
| --- | --- | --- |
| `Retries` | `4` | 0–8 additional failed attempts, integer. |
| `ReservedBudget` | `4` | 0–100 requests held back from ordinary work, integer. |
| `BudgetWaitSeconds` | `10` | 0–60 seconds to wait for budget. |

Session acquisition, renewal and release can use the reserve. Waiting for budget does not count as a failed request. Backoff and service latency can extend the total duration beyond a configured wait.

## Maintenance

`CleanupSeconds` defaults to **120**. Use zero to disable scheduling or a finite value of at least ten seconds. Each enabled live store checks one page of up to ten expiring receipt keys per pass. Large deployments can designate specific servers to sweep and turn scheduling off elsewhere. See [receipt lifetime](transactions.md#receipt-lifetime).
