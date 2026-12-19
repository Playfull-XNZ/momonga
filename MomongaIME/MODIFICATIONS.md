# Squirrel in Momonga

Momonga maintains a modified fork of [rime/squirrel](https://github.com/rime/squirrel) in this directory. Upstream Squirrel is licensed under the [GNU General Public License, version 3](LICENSE.txt). The original copyright notices and [upstream README](UPSTREAM.md) are retained. Momonga is maintained independently.

## Changes on 2026-12-20

- Build two signed icon variants with the same input source IDs. Keep the default icon and the 中 icon in sync across input modes.
- Track the active dictation target across focus changes and report preview availability to the companion.
- Send diagnostic events without input content when diagnostics are enabled.
- Schedule background read-ahead for the local Wanxiang language model and lookup table.

## Changes on 2026-12-19

- Use one AppKit capsule and glass background in the input method and settings preview. Keep a separate preedit line and Rime paging for applications that disable inline composition.
- Load appearance preferences independently of Rime and share the color scheme, accent, shape and glass settings with the dictation overlay. Default to system blue and scale number labels with the font. Preserve the selected candidate when the geometry changes. Retire the alternate renderer, vertical layouts and Squirrel theme overrides.
- Remove the unused upstream Xcode project, installer and packaging scripts. The root scripts build both applications.
- Require an enabled parent source before selecting an input mode and prefer enabled entries in a duplicate catalog.
- Validate caret geometry and window identity before reusing cached placement.
- Reuse capsule geometry when only the selection changes. Keep candidate indices and hit testing in sync.
- Clear the previous client's dictation preview on focus changes and recheck the active controller after callbacks.
- Check composition ownership across reentrant client calls and ignore stale commit and deactivation callbacks.
- Report busy input sessions to the updater without exposing marked text. Defer background sync during composition and source transitions.
- Recheck secure input after client lookups. Leave new keyboard input intact if a dictation result arrives late.
- Serialize manual and automatic sync with settings writes. Coalesce manual requests while input or maintenance is active.
- Retain the X11 key definitions used by the frontend and check their values against the bundled librime.

## Changes through 2026-12-18

The comparison baseline is [Squirrel 1.1.2, 2026-11-27](https://github.com/rime/squirrel/tree/5304e300cf5c57eb25b0541440aaf3c9921168b6). The imported source tree has no upstream commit ancestry in this repository. This revision identifies the runtime build and a reference for reviewing changes.

- The input method has its own launch guard, bundle ID, input source IDs, installation path, icons, localized menus and companion commands.
- The candidate panel supports a capsule layout, inline placement and an expanded grid. The default theme uses horizontal candidates.
- Input clients support dictation preview and insertion over a local, authenticated socket. The companion and input method share the transport implementation.
- The input method reports deployment results, validates YAML, handles update health checks and coordinates optional iCloud dictionary sync.
- The root build scripts compile the modified Swift frontend and stage it with pinned runtime components.

See the [build guide](../docs/guide.md#构建与测试) for build instructions and [third-party notices](../THIRD_PARTY_NOTICES.md) for runtime versions, sources and licenses.
