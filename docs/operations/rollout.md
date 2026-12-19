# Security and rollout

Accord coordinates storage between trusted servers. Your game decides which player may perform each action. A session token establishes ownership of a profile lease. A player still needs permission for the operation.

## Before accepting a trade

- Resolve player identities and inventory ownership from server state.
- Validate item IDs, finite amounts, balances, recipient eligibility and the exact terms each player accepted.
- Rate-limit requests on the server. Keep client payloads small and validate their structure.
- Generate the intent ID on the server and persist it before submission. Associate each approval with the original terms.
- Keep tokens, callbacks, service errors and private profile fields off the client.
- Perform economic changes in the transaction drafts. Only announce success after a durable commit.

See [Roblox's client-server boundary guidance](https://create.roblox.com/docs/scripting/security/client-server-boundary) for remote validation and rate limiting.

## Storage and retention

| Key prefix | Contents | Operational responsibility |
| --- | --- | --- |
| `p:` | Profile data, lease and pending reservation metadata | Include player keys in deletion workflows. Use Accord as the only writer. |
| `t:` | Transaction proposal, decision or compact receipt | Choose ID retention and track unfinished parallel cleanup. |
| `m:` | Durable profile inbox | Include queued payloads in deletion workflows. Drain queues before rolling back readers. |

The optional MemoryStore handoff can contain profile data temporarily. Keep the namespace private. Removing a current receipt does not remove historical versions. Do not store authentication secrets in a profile.

## Release checklist

1. Install the [server dependency](../quickstart.md). Keep all game code that uses private player data server-side.
2. Test gameplay against `Accord.Mock`, then use a dedicated live test store. Never mix incompatible formats in one namespace.
3. Verify [migration steps](../guides/migrations.md) against copies of real record shapes. Drain writers and old leases before incompatible upgrades.
4. Exercise a duplicate trade, a failed save, a player leaving during load and a server shutdown. Verify balances **and** item identities after recovery.
5. Monitor [errors and service health](troubleshooting.md#observe-errors-and-service-health), session losses, queue depth in your own workflow and request budgets. Decide which servers run cleanup.
6. Roll out gradually. Keep the previous data source available for reconciliation until you have verified the new one.

!!! warning "Know the recovery limits"
    An abrupt crash can lose uncheckpointed gameplay edits. A single-profile restore can undo one side of a completed trade. Repeated message delivery is possible. Test each case with the economic rules of your own game.
