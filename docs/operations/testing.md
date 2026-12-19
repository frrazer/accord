# Performance and testing

These measurements describe the Accord test experience. Use them to choose what to measure in your own game. They are not latency guarantees.

## Two-server trade times

Each mode ran for 75 seconds on two headless Roblox servers. Times cover committed trades only. The 95th percentile is the time by which approximately 95% of those commits completed.

| Mode | Commits | Median | 95th percentile |
| --- | ---: | ---: | ---: |
| Standard | 30 | 2.40 s | 2.80 s |
| MemoryStore handoff | 26 | 2.45 s | 3.15 s |
| Parallel | 27 | 1.90 s | 3.72 s |

Parallel had the lowest median in this small sample. Standard had the lowest 95th percentile. Back-to-back parallel trades concentrated request usage on the initiating server. Start with standard mode and measure both typical and slower trades before switching.

## Crash recovery

The paced standard tests ran three servers against six profiles, starting with 6,000 coins and 18 unique items. In the crash test, one server stopped after 100 seconds.

| Scenario | Attempts checked | Committed | Aborted | No proposal |
| --- | ---: | ---: | ---: | ---: |
| Paced soak | 78 | 29 | 33 | 16 |
| Forced timeout | 69 | 28 | 26 | 15 |

Both runs preserved every expected balance and every item exactly once. The verifier accounted for 18 attempts from the interrupted server. No surviving server reported a lost session or failed close. The returned metrics recorded no budget waits, so these runs do not establish how the reserve behaves under sustained exhaustion.

## Beta verification

The release passed 109 tests in both Lune and Studio. The Studio player test checked automatic saving, departure, rejoin and shutdown. A separate two-server test checked delivery, takeover, offline edits and available backup versions. A real player teleport between production servers remains untested.

## Reproduce the local checks

From the source checkout, run the setup script once, then run the project checks.

```powershell
./scripts/install.ps1
./scripts/check.ps1
```

To exercise the transaction simulator, run both modes with the same seed. Each command schedules 10,000 waves of four competing intents and 5,000 clean transfers.

```sh
lune run Stress.luau 120719 10000 5000
lune run Stress.luau 120719 10000 5000 parallel
```

The simulator injects dropped replies, retries, throttling and server failures. Use `lune run Stress.luau 120719 1` to inspect a single wave.

## Run a live test safely

The Open Cloud scripts in `live/` write to real Roblox services. Set the two IDs to your own test experience in the same shell. Rebuild the model with `rojo build default.project.json --output dist/Accord.rbxm`.

Keep the key file outside the repository and restrict it to the test universe's `universe.place.luau-execution-session` read and write scopes. Pass its path as the first argument. Run these separately to avoid competing for the same request budget.

```powershell
$env:ACCORD_UNIVERSE_ID = "<test universe ID>"
$env:ACCORD_PLACE_ID = "<test place ID>"
$keyFile = Read-Host "Path to your Open Cloud key file"
lune run live/Lifecycle.luau $keyFile
lune run live/Soak.luau $keyFile soak standard
lune run live/Soak.luau $keyFile crash standard
```

Inspect `dist/live` for verifier errors, unresolved IDs, session loss and failed closes as well as the overall result.
