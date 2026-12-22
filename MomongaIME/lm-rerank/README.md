# 长句增强's language model

`librime-lm-rerank.dylib` is a librime plugin with one filter, `lm_rerank_filter`. With 长句增强 on, the filter makes up to 15 whole-input sentences of its own with 万象's dictionaries, grammar and the user's words (30 took too long), scores them and 万象's own sentence with GPT-2, and puts the one the model prefers in front of 万象's. The model also writes a sentence itself, character by character over the syllables of 万象's sentence, from 万象's character table (`dicts/zi.dict.yaml`); it goes first only when it beats the chosen one clearly, and it is spelled with the dictionary's words so that choosing it teaches the user dictionary like any sentence. Words of two or more characters that the person picked before or put in the 个人词典 keep their places where 万象's sentence has them. Nothing else in the candidate list moves. The session property `_lm_rerank_front` names the sentence it put in front (empty when there is none), so that Momonga's own filter, right behind it, keeps a word the person deleted off first place as it does without the model. librime itself keeps making one sentence: more in its menu would hide words with the same text and use up its places for 拼音容错's guesses. See the comment at the top of [lm_rerank.cc](lm_rerank.cc) for the rules.

- Apple silicon only. `scripts/build-lm-rerank.sh` builds it with the Command Line Tools from pinned ggml, librime and Boost sources.
- The model is `gpt2.gguf` from [nova-ime/nova-model](https://github.com/nova-ime/nova-model) release `v1` (116,198,144 bytes, SHA-256 `b72e0c8728e05454677373c700aba7860c8595c589d73b39683e3de2671708e3`), licensed under the GPL-3.0. The plugin loads only that file.

## librime beyond its public API

librime's public API is `rime_api.h`. Like librime's own plugins, this one is compiled against the headers librime installs for plugins (`INSTALL_PRIVATE_HEADERS`), here from the pinned source (commit `33e78140`, librime 1.17.0 as the pinned Squirrel ships it), and it runs only with that librime: `scripts/build-lm-rerank.sh` stops when the source pin changes, `scripts/patch-librime.sh` when the binary does. What it uses, and what a change would break:

| librime | For | If it changes |
|---|---|---|
| `Filter`, `Translator`, `Translation`, `FifoTranslation`, `Candidate`, `Ticket`, `Registry`, `Component` | the filter, the second translator, the menu | the plugin doesn't load or the filter isn't made: 长句增强 types as without the model |
| `Engine` (subclassed: the second translator's engine sets its protected `schema_`), `Schema`, `Config`, `Context`, `Segment`, `Service`, `Deployer` | settings, the input and what was picked, the user folder, the property notifier (Boost.Signals2, hence the same Boost) | other members or sizes: crashes |
| `Sentence`, `Phrase`, `DictEntry`, `Code` (`rime/gear/translator_commons.h`, `rime/dict/vocabulary.h`) | librime's sentence word by word (`components`, `word_lengths`, `commit_count`, `code`); the written sentence (`Extend`, `set_syllabifier`) | wrong words kept or learned; other members: crashes |
| `Phrase::syllabifier_`, protected, read through a subclass | the syllable splitter of librime's sentence, which the written one takes over so that it learns like librime's | read at the wrong place: crashes |
| `ScriptSyllabifier::IsCorrection`, declared only in `script_translator.cc` (the plugin declares it again), and the class names `rime::Sentence` and `rime::ScriptSyllabifier`, compared with `typeid` | whether librime's sentence is a guess of 拼音容错 | another name: the model never moves anything; another signature: the plugin doesn't load |
| `Dictionary`, `Prism`, `SyllableGraph`, `Syllabifier` (`rime/dict/dictionary.h`, `rime/algo/syllabifier.h`) | the syllables of librime's sentence (`Decode`) and the dictionary's words over the typed keys (`BuildSyllableGraph`, `Lookup`) | written sentences spelled otherwise or not at all |
| `Projection` (`rime/algo/algebra.h`) | the written sentence's comment, as `script_translator` formats it | another comment |
| `Candidate::GetGenuineCandidate` | the picked text before 繁体字 and other filters change it | the model reads converted text |

`rime/dict/dictionary.h` includes `string_table.h`, which includes `marisa.h`. The build writes a stand-in that only names marisa's three classes: they appear only in `string_table.h`, as members of `StringTable` and `StringTableBuilder`, and other librime types hold those only through `the<>`, a pointer, so no type the plugin uses has marisa's inside; the plugin has no symbol of either class, and stand-ins of other sizes and kinds give the same bytes. The build script checks the first part again on every build.

## tree_lm.h

[tree_lm.h](tree_lm.h) is Nova's scorer from [nova-ime/nova-macos](https://github.com/nova-ime/nova-macos) at commit `1fd649233ccd855f848877092db58dd09ff3b230`, file `nova-lm/tree_lm.h` (SHA-256 `755089c468ad78f85e91a0ca45a1d10db54e3c0ee943d9f4012c5b68b630234a`), modified for Momonga on 2026-12-23: `compact()` was added, which drops nodes of the prefix tree and moves the kept ones down with their KV cells. Nothing else changed. Copyright the Nova 星语 authors. It is licensed under the GNU General Public License, version 3, the same license as Momonga ([LICENSE](../../LICENSE)).
