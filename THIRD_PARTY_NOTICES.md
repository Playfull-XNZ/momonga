# Third-party notices

This inventory covers the inputs selected by the Momonga build scripts. The companion app embeds a copy of the input method in `MomongaIME.zip`. The same notices apply to both copies. The GPL v3 text is in `LICENSE` in the source tree and `LICENSE.txt` in the application resources. Other license texts are in [licenses](licenses/).

## Squirrel and Rime

Momonga builds a modified Squirrel frontend from the [Momonga source tree](https://github.com/Playfull-XNZ/momonga). For a published build, select its matching release tag and see `MomongaIME/MODIFICATIONS.md` and the build scripts there. Upstream [Squirrel](https://github.com/rime/squirrel/tree/5304e300cf5c57eb25b0541440aaf3c9921168b6) is distributed under GPL v3. Its [credits](https://github.com/rime/squirrel/blob/5304e300cf5c57eb25b0541440aaf3c9921168b6/README.md) identify the contributors to the code, input schemes and artwork.

The runtime comes from the [27 November 2026 nightly build](https://github.com/rime/squirrel/actions/runs/45935107718). The January stable release uses the same package name and a different checksum. The build imports the engine, plugins, two command-line tools and shared Rime data. It replaces the frontend, input settings, icons and localized strings. The Sparkle framework and Plum installer are excluded.

| Upstream artifact | SHA-256 |
| --- | --- |
| [Squirrel-1.1.2.pkg, asset 798835418](https://api.github.com/repos/rime/squirrel/releases/assets/798835418) | `2ec51af09c108e4b1dbb04e518c114c3e652d399a184b0b5f41f31bc9d4f3346` |
| [rime-33e7814-macOS-universal.tar.bz2](https://github.com/rime/librime/releases/download/1.17.0/rime-33e7814-macOS-universal.tar.bz2) | `11d8dc663c6ec06d5ccb6111ba664a9e7b631b703ac6acd07cffbac664021850` |
| [rime-deps-33e7814-macOS-universal.tar.bz2](https://github.com/rime/librime/releases/download/1.17.0/rime-deps-33e7814-macOS-universal.tar.bz2) | `dfe6047e87be271963d7466bd1a6e3d9e660c30e5e73e4bb94e8782c0a6ac8df` |

[Squirrel's dependency script](https://github.com/rime/squirrel/blob/5304e300cf5c57eb25b0541440aaf3c9921168b6/action-install.sh) identifies the two Rime archives. The first archive's `version-info.txt` records the plugin revisions. Both architecture UUIDs for each of the six Mach-O files matched across that archive and the Squirrel package. Packaging changes signatures and executable search paths. The hashes above refer to upstream downloads. Momonga changes one constant in librime 1.17.0 in both architectures: the penalty for a syllable read from a neighbouring key (`kCorrectionCredibility` in `src/rime/algo/syllabifier.cc`, 拼音容错) is log(0.0001) instead of log(0.01). `scripts/patch-librime.sh` makes and checks the change; `MomongaIME/MODIFICATIONS.md` records it.

| Bundled code | Source revision | License |
| --- | --- | --- |
| librime 1.17.0, Rime headers, `rime_deployer`, `rime_dict_manager` | [rime/librime](https://github.com/rime/librime/tree/33e78140250125871856cdc5b42ddc6a5fcd3cd4) | [BSD-3-Clause](licenses/librime.txt) |
| Lua plugin | [hchunhui/librime-lua](https://github.com/hchunhui/librime-lua/tree/ec52e48ea18f11af37717a01c337f853215cf70b) | [BSD-3-Clause](licenses/librime-lua.txt) |
| Lua 5.4.8 | [Lua source in the plugin dependency branch](https://github.com/hchunhui/librime-lua/tree/fa40fadd8af1e5b1fbd55703ccbd54476956d74c/lua5.4) | [MIT](licenses/Lua-5.4.8.txt) |
| Prediction plugin | [rime/librime-predict](https://github.com/rime/librime-predict/tree/920bd41ebf6f9bf6855d14fbe80212e54e749791) | [BSD-3-Clause](licenses/librime-predict.txt) |

On Apple silicon the input method also has `librime-lm-rerank.dylib`, 长句增强's (Long Sentence Boost's) language model filter. `scripts/build-lm-rerank.sh` compiles it from Momonga's [lm_rerank.cc](MomongaIME/lm-rerank/lm_rerank.cc), Nova's scorer [tree_lm.h](MomongaIME/lm-rerank/tree_lm.h) from [nova-ime/nova-macos](https://github.com/nova-ime/nova-macos/tree/1fd649233ccd855f848877092db58dd09ff3b230) (GPL v3, with one function added for Momonga; see [its README](MomongaIME/lm-rerank/README.md)), Nova's Core ML backend [ane_tree_lm.mm](MomongaIME/lm-rerank/ane_tree_lm.mm) with [tree_lm_iface.h](MomongaIME/lm-rerank/tree_lm_iface.h) from [nova-ime/nova-macos](https://github.com/nova-ime/nova-macos/tree/4848d272d36acd88a088b41a121bdd535b5a9aa9) (GPL v3, modified for Momonga as its README says), [ggml 1.3.0](https://github.com/ggml-org/ggml/tree/1b7fc2e968acd728a254926a97e673ce375e0942), linked in statically under the [MIT license](licenses/ggml.txt), and the headers of the librime and Boost versions listed here. It fetches these source archives by checksum:

| Source archive | SHA-256 |
| --- | --- |
| [ggml-1b7fc2e968acd728a254926a97e673ce375e0942.tar.gz](https://github.com/ggml-org/ggml/archive/1b7fc2e968acd728a254926a97e673ce375e0942.tar.gz) | `599f23a93a771419598462322a404708e2d41a243600f31dca6fd79bb43d7c5a` |
| [librime-33e78140250125871856cdc5b42ddc6a5fcd3cd4.tar.gz](https://github.com/rime/librime/archive/33e78140250125871856cdc5b42ddc6a5fcd3cd4.tar.gz) | `d3f48c2c58f718402229031d8d95fde9cac07ababa8fecf7d18b91946f27fee6` |
| [boost-1.89.0-b2-nodocs.tar.xz](https://github.com/boostorg/boost/releases/download/boost-1.89.0/boost-1.89.0-b2-nodocs.tar.xz) | `875cc413afa6b86922b6df3b2ad23dec4511c8a741753e57c1129e7fa753d700` |

The Lua binary reports 5.4.8. Its [build script](https://github.com/hchunhui/librime-lua/blob/ec52e48ea18f11af37717a01c337f853215cf70b/action-install.sh) fetched a moving branch. The linked snapshot contains the matching version and copyright notice. The archive records no separate Lua commit.

### Native dependencies and headers

The [librime build](https://github.com/rime/librime/blob/33e78140250125871856cdc5b42ddc6a5fcd3cd4/.github/workflows/macos-build.yml) and its [dependency tree](https://github.com/rime/librime/tree/33e78140250125871856cdc5b42ddc6a5fcd3cd4/deps) specify the following components. These notices cover static dependencies and headers as well as libraries. The system supplies Apple's frameworks, libarchive and zlib.

| Project | License and notice |
| --- | --- |
| [Boost 1.89.0](https://github.com/boostorg/boost/tree/boost-1.89.0) | [Boost Software License 1.0](licenses/Boost.txt) |
| [Darts-clone](https://github.com/rime/librime/tree/33e78140250125871856cdc5b42ddc6a5fcd3cd4/include) | [BSD-3-Clause](licenses/darts-clone.txt) |
| [glog](https://github.com/google/glog/tree/7b134a5c82c0c0b5698bb6bf7a835b230c5638e4) | [BSD-3-Clause](licenses/glog.txt) |
| [LevelDB](https://github.com/google/leveldb/tree/99b3c03b3284f5886f9ef9a4ef703d57373e61be) | [BSD-3-Clause](licenses/LevelDB.txt) |
| [MARISA](https://github.com/s-yata/marisa-trie/tree/3e87d53b78e15f2f43783d5e376561a8c9722051) and [OpenCC's bundled copy](https://github.com/BYVoid/OpenCC/tree/556ed22496d650bd0b13b6c163be9814637970ae/deps/marisa-0.2.6) | BSD-2-Clause option under the [MARISA](licenses/marisa-trie.txt) and [OpenCC dependency](licenses/OpenCC-marisa.txt) terms |
| [OpenCC 1.1.9](https://github.com/BYVoid/OpenCC/tree/556ed22496d650bd0b13b6c163be9814637970ae) by Carbo Kuo and contributors | [Apache-2.0](licenses/OpenCC.txt) |
| [RapidJSON headers in OpenCC](https://github.com/BYVoid/OpenCC/tree/556ed22496d650bd0b13b6c163be9814637970ae/deps/rapidjson-1.1.0) | [MIT and upstream notices](licenses/RapidJSON.txt) |
| [UTF8-CPP](https://github.com/rime/librime/blob/33e78140250125871856cdc5b42ddc6a5fcd3cd4/include/utf8.h) | [Boost Software License 1.0](licenses/UTF8-CPP.txt) |
| [X11 keysym headers](https://github.com/rime/librime/tree/33e78140250125871856cdc5b42ddc6a5fcd3cd4/include/X11) | [The Open Group and Digital Equipment Corporation notices](licenses/X11.txt) |
| [yaml-cpp](https://github.com/jbeder/yaml-cpp/tree/2f86d13775d119edbb69af52e5f566fd65c6953b) | [MIT](licenses/yaml-cpp.txt) |

## Bundled input data

The following source snapshots contain the original schemes, configuration and dictionary files imported from Squirrel's `SharedSupport`. Momonga removes the unavailable Quick5 entry from the staged `default.yaml` (2026-12-18). Each linked repository includes the [LGPL v3 text](licenses/LGPL-3.0.txt). File-level copyright, attribution and license notices remain in the data files.

| Data | Matching source |
| --- | --- |
| Default configuration, key bindings, punctuation and symbols | [rime-prelude](https://github.com/rime/rime-prelude/tree/082425ea0684bca36474415d4a0e8db9b016487e) |
| Essay vocabulary | [rime-essay](https://github.com/rime/rime-essay/tree/d95eeae056df429ecf993038c325a216f0b28c5b) |
| Bopomofo, Zhuyin and Detenele | [rime-bopomofo](https://github.com/rime/rime-bopomofo/tree/6085c9a38a4a728047862b33d67eee18aa86f3b9) |
| Cangjie 5 | [rime-cangjie](https://github.com/rime/rime-cangjie/tree/fcb3d7dd94ac1304663d575727d24d8107f6b082) |
| Luna Pinyin and Quanpin | [rime-luna-pinyin](https://github.com/rime/rime-luna-pinyin/tree/84685a7e7793e43278ca29368977b79d74d37a03) |
| Stroke | [rime-stroke](https://github.com/rime/rime-stroke/tree/1e8fff9b9494ddec23b0cbc526bcfd8171a6fd48) |
| Terra Pinyin | [rime-terra-pinyin](https://github.com/rime/rime-terra-pinyin/tree/723e51bc266cf9464530c1ddedb856aa18e3da34) |

- Four Cangjie dictionary headers specify GPL without a version. They credit the 五倉世紀 tables, 惜緣 and 佛振. The repository also includes LGPL v3. Both statements are preserved.
- Luna Pinyin and Terra Pinyin credit [CC-CEDICT](https://cc-cedict.org/wiki/), maintained by its contributors and published by MDBG. The Terra dictionary names [CC BY-SA 3.0](https://creativecommons.org/licenses/by-sa/3.0/) for that reference. Luna also credits Android Pinyin, Chewing, 三拼簡繁詞庫, OpenCC and 萌典.
- The Stroke dictionary credits the [CNS11643 database](https://www.cns11643.gov.tw/), 北大中文論壇 and 超級筆畫. The distributed file retains the contributors' attribution.
- All 28 conversion files in `SharedSupport/opencc` match the Rime dependency archive byte for byte. [OpenCC source data](https://github.com/BYVoid/OpenCC/tree/556ed22496d650bd0b13b6c163be9814637970ae/data) and its [Apache-2.0 license](licenses/OpenCC.txt) accompany the source references above.
- [SimplifiedText.swift](MomongaIME/sources/SimplifiedText.swift) holds a 繁→简 character table taken from OpenCC 1.1.9's `TSCharacters` and `STCharacters` as librime ships them: the characters that are never 简体, each with the first 简体 character `TSCharacters` gives. Apache-2.0, as above.

## Optional downloads

The companion ships a Python worker, dependency lock files and a model manifest under `Momonga/Resources/Runtime`. The following downloads take place separately.

| Feature | Source and terms |
| --- | --- |
| Rime Ice | [2026.06.30](https://github.com/iDvel/rime-ice/tree/2026.06.30) by Dvel and contributors, [GPL v3](https://github.com/iDvel/rime-ice/blob/2026.06.30/LICENSE). On 2026-12-18 Momonga adapted the full-pinyin schema, dictionary imports, English input, punctuation and Emoji paths for separate installation. On 2026-12-21 the schema's automatic typo-correction rules became optional: the installed schema leaves them out, and Momonga adds them back unchanged, in their original order, while its 拼音容错 (Typo Tolerance) setting is on. When a 双拼 (Shuangpin) layout is chosen, Momonga applies that layout's spelling rules, input display format and alphabet from the upstream `double_pinyin*.schema.yaml` files, copied unchanged. Only selected data files are installed, along with the upstream license. Lua extensions are excluded. See [IcePinyin.swift](Momonga/Sources/IcePinyin.swift) for the pinned archive digest, file list and transformations. |
| Wanxiang Pinyin | [Base v18.4.1](https://github.com/amzxyz/rime-wanxiang/tree/v18.4.1) and [nightly dictionaries](https://github.com/amzxyz/rime-wanxiang/releases/tag/dict-nightly) from amzxyz. The [project license](https://github.com/amzxyz/rime-wanxiang/blob/v18.4.1/LICENSE) is CC BY 4.0. The app includes the unmodified base archive `rime-wanxiang-base.zip`. During installation Momonga adds references to a personal dictionary and to `momonga_words.dict.yaml` and preserves existing user overrides. Its settings patch picks upstream's own full-pinyin or 双拼 (Shuangpin) spelling rules; while its 拼音容错 (Typo Tolerance) setting is off, the patch moves the rule that drops tone digits after the letter-swap rules, so those rules have no effect. |
| Extra words | `momonga_words.dict.yaml`, included in the app: words of four or more characters from Rime Ice's `ext.dict.yaml` (2026.06.30, GPL v3) that Wanxiang lacks, with Wanxiang's tone marks. `scripts/extra-words.py` makes it during the build (2026-12-22). |
| 长句增强's language model (Apple silicon) | Nova 星语's GPT-2, `gpt2.gguf` from the [v1 release of nova-ime/nova-model](https://github.com/nova-ime/nova-model/releases/tag/v1), GPL v3. A Mac downloads one of two forms. With a Neural Engine: the model converted on 2026-12-24 by the plugin's [gguf_to_coreml.py](MomongaIME/lm-rerank/tools/gguf_to_coreml.py) and compiled by Core ML (`gpt2_ane.mlmodelc` and `gpt2_ane_aux.bin`), packed in one zip archive of 132,437,208 bytes, SHA-256 `adcb84230a1ce95044736e81cea7538299389ad7eb7cfd255adca4bf30f108af`. Without one: `gpt2.gguf` unchanged, 116,198,144 bytes, SHA-256 `b72e0c8728e05454677373c700aba7860c8595c589d73b39683e3de2671708e3`. [LanguageModel.swift](Momonga/Sources/LanguageModel.swift) lists every file's size and digest. |
| Local speech runtime | [uv 0.14.0](https://github.com/astral-sh/uv/tree/0.14.0) (MIT or Apache-2.0), [CPython 3.12.16](https://docs.python.org/3.12/license.html) and packages from PyPI. The lock files `qwen3ASR.txt` and `mlxWhisper.txt` specify versions and hashes. The recognition packages [qwen3-asr-mlx 0.3.0](https://pypi.org/project/qwen3-asr-mlx/0.3.0/) and [mlx-whisper 0.4.3](https://pypi.org/project/mlx-whisper/0.4.3/) both declare MIT. |
| Qwen3-ASR weights | The MLX Community model cards for [0.6B 4-bit](https://huggingface.co/mlx-community/Qwen3-ASR-0.6B-4bit/tree/313d850181767edf09f00a9c289becca70e58cd0), [1.7B 4-bit](https://huggingface.co/mlx-community/Qwen3-ASR-1.7B-4bit/tree/78a389c776a5483b2d0d4ea5494e11012e0d6159) and [1.7B 8-bit](https://huggingface.co/mlx-community/Qwen3-ASR-1.7B-8bit/tree/a8379a2e2f9e313c9292cdf1af4055ab56d50d55) declare Apache-2.0. |
| Whisper weights | The [original Whisper Large v3 Turbo model card](https://huggingface.co/openai/whisper-large-v3-turbo) declares MIT. The [MLX conversion card](https://huggingface.co/mlx-community/whisper-large-v3-turbo/blob/a4aaeec0636e6fef84abdcbe3544cb2bf7e9f6fb/README.md) does not specify a separate license. |

Review the upstream file-level terms before redistributing downloaded assets. The local model manifest records the revisions and checksums used for installation.
