# Schema migrations

Use `profile:Reconcile()` when adding a missing default. Use a migration to rename a field, convert an old value or remove obsolete data.

## Rename a field

Suppose version zero stored a balance in `Gold` and version one stores it in `Coins`. This example deliberately stops on ambiguous records so an existing balance cannot be overwritten.

```lua
--!strict

local ServerStorage = game:GetService("ServerStorage")
local Accord = require(ServerStorage.ServerPackages.Accord)

local function renameBalance(data: Accord.Profile)
	if data.Gold ~= nil then
		assert(data.Coins == nil and type(data.Gold) == "number", "Check balance")
		data.Coins = data.Gold
		data.Gold = nil
	end
end

local store = Accord.Mock("MigrationTest", {
	Template = { Coins = 0 },
	Migrations = { renameBalance },
})
```

New profiles receive the current template and current schema number. To exercise this migration, first create and close a profile with `{ Gold = 20 }` in another mock handle of the same name **without** migrations. Then open it with the updated handle and verify that `Coins` equals 20 and `Gold` is absent.

## Roll out a change

1. Append pure, non-yielding functions to the ordered `Migrations` array. Leave previously shipped entries in place.
2. Test both fresh profiles and copies of old data in an isolated namespace. Check balances, inventory identities and missing fields.
3. Drain old servers and pending trades before changing the schema. Keep a recovery copy of the original data.
4. Deploy the same array to every reader and writer. Missing steps run on open in the write that acquires the lease.

Reads and transaction reservations refuse mismatched schemas. An older build cannot safely open a newer profile. Plan a forward correction before deploying a migration that removes data.

!!! note "Importing from another library"
    Migrations operate on Accord records. Export other formats separately, validate them and import into a fresh Accord namespace. Keep one writer per namespace throughout the cutover.
