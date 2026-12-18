# Squirrel in Momonga

Momonga maintains a modified fork of [rime/squirrel](https://github.com/rime/squirrel) in this directory. Upstream Squirrel is licensed under the [GNU General Public License, version 3](LICENSE.txt). The original copyright notices and [upstream README](UPSTREAM.md) are retained. Momonga is maintained independently.

## Changes through 2026-12-18

The comparison baseline is [Squirrel 1.1.2, 2026-11-27](https://github.com/rime/squirrel/tree/5304e300cf5c57eb25b0541440aaf3c9921168b6). The imported source tree has no upstream commit ancestry in this repository. This revision identifies the runtime build and a reference for reviewing changes.

- The input method has its own launch guard, bundle ID, input source IDs, installation path, icons, localized menus and companion commands.
- The candidate panel supports a capsule layout, inline placement and an expanded grid. The default theme uses horizontal candidates.
- Input clients support dictation preview and insertion over a local, authenticated socket. The companion and input method share the transport implementation.
- The input method reports deployment results, validates YAML, handles update health checks and coordinates optional iCloud dictionary sync.
- The root build scripts compile the modified Swift frontend and stage it with pinned runtime components. The upstream build and packaging files in this directory are retained for reference.

See the [build guide](../docs/guide.md#构建与测试) for build instructions and [third-party notices](../THIRD_PARTY_NOTICES.md) for runtime versions, sources and licenses.
