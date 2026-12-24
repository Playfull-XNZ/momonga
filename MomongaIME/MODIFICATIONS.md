# Squirrel in Momonga

Momonga maintains a modified fork of [rime/squirrel](https://github.com/rime/squirrel) in this directory. Upstream Squirrel is licensed under the [GNU General Public License, version 3](LICENSE.txt). The original copyright notices and [upstream README](UPSTREAM.md) are retained. Momonga is maintained independently.

## Changes for 2.1

- Make librime's penalty for a syllable read from a neighbouring key 100 times stricter. The build changes `kCorrectionCredibility` (`src/rime/algo/syllabifier.cc`) in the pinned librime 1.17.0 from log(0.01) to log(0.0001), in both the arm64 and the x86_64 code, and checks every byte before and after (`scripts/patch-librime.sh`). With 拼音容错 on, a word picked once or 长句增强 no longer turns a correct reading into a guessed one as easily.
- Put letters typed with capitals (`EA`, `iPhone`) first as typed, ahead of the English completions 万象 and 雾凇 offer for them, with a Lua filter (`lua/momonga_filter.lua`). The companion writes it into the Rime folder together with the line that lists it, so Squirrel sharing the folder finds it too. The shared data has no Lua.
- Delete learned words through one function (`LearnedWords.forget`), used by Control-Shift-Delete. It sets the context property `momonga_forget` to the candidate's index while librime deletes it. The filter then lists a hash of the word as the 词库 gave it, before 繁体字 changes it, in `momonga_forgotten.list`, and keeps it off first place until it is picked again, since the sentence maker could put it together again from pieces learned with it. During the deletion the filter offers a plain copy as the first candidate, so the second user dictionary 万象's auto_phrase keeps doesn't delete the next word as well.
- List and delete learned words for the companion's 词典 page over the dictation socket (`learnedWords`, `forgetLearned`). The input method reads its user dictionary in a session of its own, one letter per turn of the main thread, through Momonga's filter (context properties `momonga_learned` and `momonga_learned_target`), and deletes with `LearnedWords.forget`. It ignores that session's notifications. The built-in pinyin's file lists the filter too, so this works in every 词库. Listing writes nothing to disk, and nothing about the words goes to the log.

## Changes on 2026-12-21

- Keep Settings, Voice Dictation, Dictation History and Personal Dictionary in the input menu. Show Sync Now only while sync is set up, including while automatic sync is paused. Reload and Open Config Folder move to the companion's Input page. Open companion pages by their new names.
- Pass digits, `-`, `=` and `+` to Rime when they continue input that the schema's recognizer patterns match. Leave Backspace and its modifier combinations to the application when nothing is composed.
- Show the Chinese/English hint only for switches the user makes, and turn it on by default. Follow the system accent color by default. Keep the candidate grid still when Reduce Motion is on.
- Remove the dictation palette relay and the Accessibility focus check. Keep the dictation socket in the account's private temporary folder.
- Deliver dictation to a panel field that the input method already serves. After an application round trip, insert only into the field where dictation started. Do not let Secure Input held by another application block a field that the input method serves.
- Report an insertion as missing only when the editor shows that the text did not arrive.
- Compare other Macs' word-frequency exports by content, and let librime's success finish a sync without waiting for the iCloud upload.
- Remove the diagnostic trace and its request, cleanup of the retired JSON bridge, unread reply fields and unused helpers.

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
- Send Rime keys other than letters without the Caps Lock modifier while letters are open, so Space, Return, Backspace and Esc act on them as without Caps Lock.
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
