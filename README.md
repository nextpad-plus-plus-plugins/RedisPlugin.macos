# RedisPlugin for Nextpad++ (macOS)

Native macOS port of the Notepad++ **Redis Plugin** by bakingam1983
(<https://github.com/bakingam1983/Notepad.plus.plus-RedisPlugin>). View your
keys and data from Redis: a docked panel lists every key with its expiration
and memory usage, and loads a key's value into a new tab.

The Windows original is C#/WinForms on Npp.DotNet.Plugin + StackExchange.Redis.
This port is a from-scratch ObjC++/AppKit rewrite with a built-in minimal
RESP2 client (no external dependencies).

## Usage

1. Plugins ▸ Redis ▸ **Open settings file** and set
   `RedisDefaultServer=host:port` (options: `,password=…`, `,user=…`).
2. Plugins ▸ Redis ▸ **Show dialog**, then **Connect**.
3. Select a key and **Load** — the value opens in a new tab.

Key listing uses `SCAN`; sizes come from `MEMORY USAGE`; expiration uses
`EXPIRETIME` (Redis ≥ 7.0) with a `PTTL` fallback on older servers. Only
string keys load (`GET`), as upstream.

## Differences from the Windows plugin (deliberate)

- No default keyboard shortcuts: upstream used Option-only chords (Alt+F10,
  Alt+F5), which this host ignores by design. Bind your own in the Shortcut
  Mapper.
- The menu checkmark tracks the "Show dialog" item (upstream pointed it at a
  separator, so it never showed).
- `EXPIRETIME` fallback to `PTTL` extends support to Redis < 7.0 (upstream's
  client errored there).

## Build

```sh
cmake -S . -B build-rel -DCMAKE_BUILD_TYPE=Release
cmake --build build-rel -j8          # universal dylib, macOS 11+
cmake --build build-rel --target resp_test && ./build-rel/resp_test
cmake --install build-rel            # → ~/Library/Application Support/Nextpad++/plugins/RedisPlugin/
```

## License

The upstream repository publishes no license file. This port is distributed
with the original author's permission pending; port sources © the Nextpad++
project contributors.
