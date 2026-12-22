# 长句增强's language model

`librime-lm-rerank.dylib` is a librime plugin with one filter, `lm_rerank_filter`. With 长句增强 on, the filter makes up to 15 whole-input sentences of its own with 万象's dictionaries, grammar and the user's words (30 took too long), scores them and 万象's own sentence with GPT-2, and puts the one the model prefers in front of 万象's. The model also writes a sentence itself, character by character over the syllables of 万象's sentence, from 万象's character table (`dicts/zi.dict.yaml`); it goes first only when it beats the chosen one clearly, and it is spelled with the dictionary's words so that choosing it teaches the user dictionary like any sentence. Nothing else in the candidate list moves. librime itself keeps making one sentence: more in its menu would hide words with the same text and use up its places for 拼音容错's guesses. See the comment at the top of [lm_rerank.cc](lm_rerank.cc) for the rules.

- Apple silicon only. `scripts/build-lm-rerank.sh` builds it with the Command Line Tools from pinned ggml, librime and Boost sources.
- The model is `gpt2.gguf` from [nova-ime/nova-model](https://github.com/nova-ime/nova-model) release `v1` (116,198,144 bytes, SHA-256 `b72e0c8728e05454677373c700aba7860c8595c589d73b39683e3de2671708e3`), licensed under the GPL-3.0. The plugin loads only that file.

## tree_lm.h

[tree_lm.h](tree_lm.h) is Nova's scorer from [nova-ime/nova-macos](https://github.com/nova-ime/nova-macos) at commit `1fd649233ccd855f848877092db58dd09ff3b230`, file `nova-lm/tree_lm.h` (SHA-256 `755089c468ad78f85e91a0ca45a1d10db54e3c0ee943d9f4012c5b68b630234a`), modified for Momonga on 2026-12-23: `compact()` was added, which drops nodes of the prefix tree and moves the kept ones down with their KV cells. Nothing else changed. Copyright the Nova 星语 authors. It is licensed under the GNU General Public License, version 3, the same license as Momonga ([LICENSE](../../LICENSE)).
