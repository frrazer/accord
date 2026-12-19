# Accord

Follow the [boilerplate code style](https://github.com/frrazer/roblox-game-boilerplate/blob/master/AGENTS.md#code-style). This project distributes a server-only Wally library.

Use `--!strict` as the first line of every Luau file. Keep explanations in the docs and omit comments in code. Keep the README short. Use PascalCase for public members, types and modules, camelCase for locals and _camelCase for private fields. Format with StyLua using tabs, double quotes and a width of 110.

Keep Roblox services in the package entry point. Inject storage, transport and time for deterministic tests. Keep the same tests runnable from Studio and Lune. Avoid changing the persistent schema without a migration plan.

Run `./scripts/install.ps1` on first setup and after manifest changes. Run `./scripts/check.ps1` before handing off changes. Do not edit generated dependencies, type definitions, sourcemaps or build output.
