# RedProbe — in-app test package for RedisPlugin.macos

Offline tests already green: `cmake --build build-rel --target resp_test &&
./build-rel/resp_test` → **27 checks, 0 failures** (RESP2 client against a
scripted mock server: config parsing, SCAN paging + sorting, MEMORY USAGE
formatting parity, EXPIRETIME + PTTL fallback, binary-safe GET, AUTH-first,
refused-connection error path).

## Run (orchestrator only)

1. Install the plugin: `cmake --install build-rel` (dylib only; the plugin has
   no toolbar icon — upstream's SetToolBarIcon was empty).
2. Install `probe/RedProbe.dylib` to `plugins/RedProbe/RedProbe.dylib`.
3. No config seeding needed: the probe starts its own fake Redis server on a
   loopback ephemeral port at NPPN_READY and OVERWRITES
   `plugins/Config/RedisPlugin.ini` with `[Strings]
   RedisDefaultServer=127.0.0.1:<port>` before the panel first opens.
4. Launch with a keeper tab; wait for
   `/tmp/claude-502/g09b-probe/red-probe-done` (~12 s), read `red-probe.log`.

Self-driving: toggles the panel via Plugins ▸ Redis ▸ Show dialog, verifies
the server field was prefilled from the ini, clicks Connect (fake server
answers SCAN with zebra+apple, MEMORY USAGE 1536, EXPIRETIME), verifies the
grid (2 rows, sorted, Load enabled), selects row 0, clicks Load, verifies the
new tab contains the fake GET value, closes its tab, toggles the panel away.

## Expected PASS list (13) — validated 2026-12-28, ALL PASS

- seeded RedisPlugin.ini with fake server address
- menu 'About' present / menu 'Open settings file' present (2)
- menu 'Show dialog' invoked
- RedisKeyTableView present after toggle
- server field prefilled from ini
- Connect button found
- key grid shows 2 rows
- keys sorted, first is 'apple'
- Load button enabled after connect
- key value loaded into new tab
- menu toggled again to hide
- panel hidden after second toggle

## Cleanup

Remove `plugins/RedProbe/`, `/tmp/claude-502/g09b-probe/red-*`, and the
probe-written `plugins/Config/RedisPlugin.ini` (pristine state).

## Manual checks for the visual pass

Connect against a real Redis (error alerts for bad address/timeouts), About
dialog with project-page button, Open settings file opens the ini in a tab,
panel dock-side memory.
