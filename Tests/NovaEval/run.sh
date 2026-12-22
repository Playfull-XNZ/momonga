#!/usr/bin/env bash
# Scores whole sentences typed in one go, the way nova-eval (github.com/nova-ime/nova-eval, the
# public test set of Nova 星语) scores input methods. A developer tool: Tests/run.sh and CI don't
# run it, and it downloads nothing until someone starts it. nova-eval's own tools do the work,
# unchanged: replay/rime_replay types each sentence's keys one by one into a new librime session
# and takes the first candidate after the last key, and nova_eval/score.py scores the answers.
#
#   bash Tests/NovaEval/run.sh [SETUP...]           (default: wanxiang-gram wanxiang ice nova-a)
#   bash Tests/NovaEval/run.sh --report [SETUP...]  only the summary (default: every setup with answers)
#
#   wanxiang-gram      小飞鼠 as this checkout's code installs it: 万象 with 长句增强, set up as a new
#                      install (full pinyin, 拼音容错 and 模糊拼音 off), typed in full pinyin without
#                      separators. On 2.0 code, 2.0 as it ships; once the app installs the reranker
#                      itself, the same as lm
#   wanxiang           the same without 长句增强
#   ice                雾凇 as 小飞鼠 ships it
#   nova-a             nova-eval's 「开源输入法 A」: upstream 万象 pro 18.1.8 for 自然码, with the
#                      grammar model and its own defaults, typed in 自然码
#   wanxiang-gram-zrm  wanxiang-gram with 拼音方式 自然码, typed in 自然码
#   wanxiang-gram-sep  wanxiang-gram typed with ' before syllables that start with a, o or e
#   lm                 小飞鼠 2.1: wanxiang-gram with Nova's GPT-2 reranking 万象's sentences (the
#                      librime filter lm_rerank_filter), without the text before the cursor
#   lm-context         lm with the text before the cursor: the context column goes to the session
#                      property lm_rerank_context before the first key ("-" when it is empty), as
#                      the input method passes it. Rime itself ignores the context.
#
# NOVA_EVAL_SET picks the sentences (default nova-eval; "nova-eval long" scores both):
#   nova-eval  nova-eval's 5736 sentences in 23 domains, each with at most 30 characters before it
#   long       600 clauses of HC3-Chinese human answers with the 150 characters before each, made
#              by longctx.py (full pinyin only, so not nova-a or wanxiang-gram-zrm)
#
# The lm setups need the reranker in librime's rime-plugins folder: a 2.1 stage has it, or
# NOVA_EVAL_LM_PLUGIN names a librime-lm-rerank.dylib to add to a copy of the runtime. Unless the
# app's own install already put lm_rerank_filter into wanxiang.custom.yaml, the prototype's patch
# is added (万象 hands over 30 whole sentences, the filter goes first). The model, nova-model v1's
# gpt2.gguf, goes to lm_rerank/gpt2.gguf in the Rime folder: downloaded and checked, or taken from
# NOVA_EVAL_LM_MODEL. LM_RERANK_SYNC=1 makes the plugin load it before the first key; any other
# LM_RERANK_* setting reaches the plugin and goes into the notes.
#
# Results go to dist/nova-eval (dist/nova-eval/long for the long set): summary.md, and for each
# setup out.tsv (the answers), results.tsv (each sentence, right or wrong, with its time),
# timing.tsv and the scorer's own output.
#   MOMONGA_STAGE         librime and its plugins from this stage (default: dist/stage when it is
#                         built, else the pinned Squirrel runtime the build takes them from)
#   NOVA_EVAL_LOCK        lock file for the heavy steps (deploying, replaying, timing). With it,
#                         nova-eval goes in quarters and the lock is let go in between
#   NOVA_EVAL_BUILD_LOCK  lock file for the builds; never held together with NOVA_EVAL_LOCK
#   NOVA_EVAL_JOBS        sessions at once (default 2)
#   NOVA_EVAL_SPLITS      only these values of nova-eval's split column, e.g. "eval0", added to the
#                         answers the setup already has: each of eval0..eval3 has a quarter of
#                         every domain
#   NOVA_EVAL_LIMIT       only the first N sentences (of each quarter)
#   NOVA_EVAL_SAMPLE      only every Nth sentence, counted over the whole set, so every domain keeps
#                         its share; with NOVA_EVAL_EVERY at the same N, the timing types them all
#   NOVA_EVAL_EVERY       also time every Nth sentence the way the input method types (default 8,
#                         0: off)
#   NOVA_EVAL_TIMING_ONLY=1  only time again, keeping the setup's answers
#   NOVA_EVAL_DIST        the results folder (default dist/nova-eval)
#
# For example, 小飞鼠 2.1 against 2.0 on both sets, from a stage built with the reranker:
#   MOMONGA_STAGE=dist/stage NOVA_EVAL_SET="nova-eval long" NOVA_EVAL_LOCK=… NOVA_EVAL_BUILD_LOCK=… \
#     bash Tests/NovaEval/run.sh wanxiang-gram lm lm-context
set -euo pipefail

order=(wanxiang-gram wanxiang ice nova-a wanxiang-gram-zrm wanxiang-gram-sep lm lm-context)
nova_commit=548065dc900821a39224f5d7f3cd856e48ebebee
nova_files="29a7859b5b6ac4c95cb4eca065a87d9398499b90696a297fba11c72e0f61566b  data/nova-eval.tsv
cb0e678839e567806dbf15419af009be7b948415306f49960c950bee7bba4957  nova_eval/score.py
8bab992849e355cc30d7ccb998f1c4f8545b8371c3acd1d062badc420b9af860  replay/rime_replay.c"
# The runtime build-and-deploy.sh takes librime and its plugins from.
squirrel_url=https://api.github.com/repos/rime/squirrel/releases/assets/798835418
squirrel_sha=2ec51af09c108e4b1dbb04e518c114c3e652d399a184b0b5f41f31bc9d4f3346
# nova-eval's README named 「开源输入法 A」 before 548065d: 万象拼音 pro 18.1.8, 自然码.
pro_url=https://github.com/amzxyz/rime-wanxiang/releases/download/v18.1.8/rime-wanxiang-zrm-fuzhu.zip
pro_sha=cd4ce8e745fbedd5a269f80e92023a7f88e8a994e8ded26b2192e8e0a4e5e644
# Nova's GPT-2 (GPL-3.0), which the reranker runs. The v1 tag: Nova's releases/latest moved on.
model_url=https://github.com/nova-ime/nova-model/releases/download/v1/gpt2.gguf
model_sha=b72e0c8728e05454677373c700aba7860c8595c589d73b39683e3de2671708e3
# The long set: human answers from HC3-Chinese (CC-BY-SA-4.0), read with pypinyin as nova-eval was.
hc3_commit=09a687b8dc164b89e7df95abf15df3b216bc31c2
hc3_files="04eb6995caef39b32afe05e369de49ae6ad1ddded973f31e3f91be938a0c9d5c  baike.jsonl
ccac1bec153b57646ace3dbd4fdb677e7d66a789127119ffeab9ac56aa01df83  open_qa.jsonl
c8cd18b06c419f04ea1a7116896f2066c2fc9d9bf4ef6f9fe73f490498200963  psychology.jsonl"
pypinyin_url=https://files.pythonhosted.org/packages/b9/7b/4cabc76fcc21c3c7d5c671d8783984d30ac9d3bb387c4ba784fca3cdfa3a/pypinyin-0.55.0-py2.py3-none-any.whl
pypinyin_sha=d53b1e8ad2cdb815fb2cb604ed3123372f5a28c6f447571244aca36fc62a286f
long_sha=39d9d0a9e47c17eca10ca5b74df6adcac4cbe0dbb15ce07d1b176ee109799a92  # the nova-lm prototype's rows

# Downloads URL to FILE once, then checks it.
fetch() {
  if [[ ! -f "$3" ]]; then
    echo "Downloading $1"
    curl --fail --silent --show-error --location --proto '=https' --proto-redir '=https' --retry 2 \
      -H 'Accept: application/octet-stream' "$1" -o "$3.part"
    mv "$3.part" "$3"
  fi
  [[ "$(shasum -a 256 "$3" | cut -d ' ' -f1)" == "$2" ]] || { echo "Checksum mismatch: $3" >&2; rm -f "$3"; exit 1; }
}
with_heavy_lock() { if [[ -n "${NOVA_EVAL_LOCK:-}" ]]; then lockf -k "$NOVA_EVAL_LOCK" "$@"; else "$@"; fi; }
with_build_lock() { if [[ -n "${NOVA_EVAL_BUILD_LOCK:-}" ]]; then lockf -k "$NOVA_EVAL_BUILD_LOCK" "$@"; else "$@"; fi; }

describe() {
  sep=none context=""
  case "$1" in
    wanxiang-gram) root=new-with-model schema=wanxiang keys=pinyin title="小飞鼠 as the app installs it: 万象 with 长句增强, full pinyin" ;;
    wanxiang) root=new-base schema=wanxiang keys=pinyin title="万象 without 长句增强, full pinyin" ;;
    ice) root=new-ice schema=momonga_ice keys=pinyin title="雾凇 as 小飞鼠 ships it, full pinyin" ;;
    nova-a) root=nova-a schema=wanxiang_pro keys=zrm title="万象 pro 18.1.8 自然码 with the grammar model, typed in 自然码" ;;
    wanxiang-gram-zrm) root=zrm schema=wanxiang keys=zrm title="小飞鼠 with 长句增强 and 拼音方式 自然码, typed in 自然码" ;;
    wanxiang-gram-sep) root=new-with-model schema=wanxiang keys=pinyin sep=auto
                       title="小飞鼠 as the app installs it, typed with ' before syllables that start with a, o or e" ;;
    lm) root=lm schema=wanxiang keys=pinyin title="小飞鼠 2.1: 长句增强 with GPT-2 reranking, without the text before the cursor" ;;
    lm-context) root=lm schema=wanxiang keys=pinyin context=lm_rerank_context
                title="小飞鼠 2.1: 长句增强 with GPT-2 reranking, with the text before the cursor" ;;
  esac
}

# The long set, made once: longctx.py's 600 rows, checked against the ones the prototype scored.
make_long() {
  [[ ! -f "$longctx" ]] || return 0
  local hc3="$cache/hc3-chinese-${hc3_commit:0:7}" lib="$cache/pypinyin-0.55.0" tmp name
  if [[ ! -d "$hc3" ]]; then
    tmp="$(mktemp -d "$cache/.download.XXXXXXXX")"
    for name in baike open_qa psychology; do
      fetch "https://huggingface.co/datasets/Hello-SimpleAI/HC3-Chinese/resolve/$hc3_commit/$name.jsonl" \
        "$(sed -n "s/  $name.jsonl\$//p" <<< "$hc3_files")" "$tmp/$name.jsonl"
    done
    mv "$tmp" "$hc3"
  fi
  (cd "$hc3" && shasum -a 256 -c --quiet <<< "$hc3_files") || { echo "HC3-Chinese differs from the pinned files" >&2; exit 1; }
  if [[ ! -d "$lib" ]]; then
    tmp="$(mktemp -d "$cache/.download.XXXXXXXX")"
    fetch "$pypinyin_url" "$pypinyin_sha" "$tmp/pypinyin.whl"
    unzip -q "$tmp/pypinyin.whl" -d "$tmp/lib"
    mv "$tmp/lib" "$lib"
    rm -rf "$tmp"
  fi
  python3 -I -B "$work/longctx.py" --lib "$lib" "$work/longctx.tsv" "$hc3"/{baike,open_qa,psychology}.jsonl
  [[ "$(shasum -a 256 "$work/longctx.tsv" | cut -d ' ' -f1)" == "$long_sha" ]] || {
    echo "longctx.py made other rows than the nova-lm prototype scored" >&2; exit 1
  }
  mv "$work/longctx.tsv" "$longctx"
}

summary() {  # SET
  local dist="$dist_root" data="$nova/data/nova-eval.tsv" done=() setup
  if [[ $1 == long ]]; then
    dist="$dist_root/long" data="$longctx"
    [[ -f "$data" ]] || { echo "The long set isn't made yet" >&2; return 1; }
  fi
  for setup in "${listed[@]}"; do [[ ! -f "$dist/$setup/meta.json" ]] || done+=("$setup"); done
  [[ ${#done[@]} -gt 0 ]] || { echo "No answers in $dist yet" >&2; return 1; }
  "${harness[@]}" report --nova "$nova" --data "$data" --set "$1" --dist "$dist" "${done[@]}"
  echo "Results: $dist"
}

main() {
  cd "$(dirname "$0")/../.."
  local report=0 setup testset
  if [[ "${1:-}" == --report ]]; then report=1; shift; fi
  # The summary lists every setup with answers, unless --report names some.
  setups=(wanxiang-gram wanxiang ice nova-a) listed=("${order[@]}")
  if [[ $# -gt 0 ]]; then
    for setup in "$@"; do
      [[ " ${order[*]} " == *" $setup "* ]] || { echo "Unknown setup $setup" >&2; exit 2; }
    done
    setups=("$@")
    [[ $report == 0 ]] || listed=("$@")
  fi
  read -r -a sets <<< "${NOVA_EVAL_SET:-nova-eval}"
  for testset in "${sets[@]}"; do
    [[ $testset == nova-eval || $testset == long ]] || { echo "Unknown set $testset (nova-eval or long)" >&2; exit 2; }
  done
  jobs="${NOVA_EVAL_JOBS:-2}" limit="${NOVA_EVAL_LIMIT:-0}" every="${NOVA_EVAL_EVERY:-8}" sample="${NOVA_EVAL_SAMPLE:-0}"
  splits="${NOVA_EVAL_SPLITS:-}" timing_only="${NOVA_EVAL_TIMING_ONLY:-0}"
  mkdir -p "${NOVA_EVAL_DIST:-dist/nova-eval}"
  dist_root="$(cd "${NOVA_EVAL_DIST:-dist/nova-eval}" && pwd -P)"
  # The app's sources need the SwiftUI macro plugin, which CLT for macOS 27 lacks (as in team-test.sh).
  local sdk=/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk
  [[ -n "${SDKROOT:-}" || ! -d "$sdk" ]] || export SDKROOT="$sdk"
  cache="${MOMONGA_NOVA_EVAL_CACHE:-$HOME/Library/Caches/app.momonga.tests/nova-eval}"
  mkdir -p "$cache"
  cache="$(cd "$cache" && pwd -P)"
  work="$(mktemp -d /private/tmp/momonga-nova-eval.XXXXXXXX)"
  trap 'rm -rf "$work"' EXIT
  export GIT_TERMINAL_PROMPT=0
  # The run keeps the scripts it started with, whatever happens to the files meanwhile.
  cp Tests/NovaEval/harness.py Tests/NovaEval/longctx.py "$work/"
  harness=(python3 -I -B "$work/harness.py")
  longctx="$cache/longctx-${long_sha:0:16}.tsv"

  # nova-eval at the pinned commit. Its data stays in the cache, out of the repository.
  nova="$cache/nova-eval-$nova_commit"
  if [[ ! -d "$nova" ]]; then
    echo "Downloading nova-eval $nova_commit"
    local tmp
    tmp="$(mktemp -d "$cache/.download.XXXXXXXX")"
    git -C "$tmp" init -q
    git -C "$tmp" -c credential.helper= fetch -q --depth 1 https://github.com/nova-ime/nova-eval.git "$nova_commit"
    git -C "$tmp" -c advice.detachedHead=false checkout -q FETCH_HEAD
    [[ "$(git -C "$tmp" rev-parse HEAD)" == "$nova_commit" ]]
    rm -rf "$tmp/.git"
    mv "$tmp" "$nova"
  fi
  (cd "$nova" && shasum -a 256 -c --quiet <<< "$nova_files") || { echo "nova-eval differs from the pinned files" >&2; exit 1; }
  if [[ $report == 1 ]]; then
    for testset in "${sets[@]}"; do summary "$testset" || true; done
    return
  fi

  # librime and its plugins as the app ships them.
  local stage="${MOMONGA_STAGE:-dist/stage}" contents
  if [[ -n "${MOMONGA_STAGE:-}" || -d "$stage/Momonga.app" ]]; then
    contents="$(cd "$stage/Momonga.app/Contents" && pwd -P)"
  else
    contents="$cache/squirrel-${squirrel_sha:0:16}"
    if [[ ! -d "$contents" ]]; then
      local tmp
      tmp="$(mktemp -d "$cache/.download.XXXXXXXX")"
      if [[ -n "${MOMONGA_SQUIRREL_PKG:-}" ]]; then cp "$MOMONGA_SQUIRREL_PKG" "$tmp/Squirrel.pkg"; fi
      fetch "$squirrel_url" "$squirrel_sha" "$tmp/Squirrel.pkg"
      pkgutil --expand-full "$tmp/Squirrel.pkg" "$tmp/runtime"
      local seed="$tmp/runtime/Squirrel-component.pkg/Payload/Squirrel.app/Contents"
      mkdir -p "$tmp/Contents/Frameworks"
      ditto "$seed/SharedSupport" "$tmp/Contents/SharedSupport"
      ditto "$seed/Frameworks/rime-plugins" "$tmp/Contents/Frameworks/rime-plugins"
      cp "$seed/Frameworks/librime.1.dylib" "$tmp/Contents/Frameworks/"
      # The shared data as build-and-deploy.sh leaves it. Its squirrel.yaml is only the panel's.
      local data_dir="$tmp/Contents/SharedSupport"
      rm "$data_dir/"{grammar.yaml,zh-hant-t-essay-bgc.gram,zh-hant-t-essay-bgw.gram}
      sed -i '' 's/^  - schema: quick5$/  # Momonga (2026-12-18): quick5 is not bundled./' "$data_dir/default.yaml"
      awk '{ if ($0 == "  - schema: luna_pinyin") print "  - schema: luna_pinyin_simp"; print }' \
        "$data_dir/default.yaml" > "$data_dir/default.yaml.tmp" && mv "$data_dir/default.yaml.tmp" "$data_dir/default.yaml"
      mv "$tmp/Contents" "$contents"
      rm -rf "$tmp"
    fi
  fi
  frameworks="$contents/Frameworks" shared="$contents/SharedSupport"
  local wants_lm=0
  for setup in "${setups[@]}"; do [[ $setup != lm* ]] || wants_lm=1; done
  if [[ -n "${NOVA_EVAL_LM_PLUGIN:-}" ]]; then
    # librime loads the plugins next to itself, so the reranker joins a copy of the runtime's.
    mkdir -p "$work/Frameworks/rime-plugins"
    cp "$frameworks/librime.1.dylib" "$work/Frameworks/"
    cp "$frameworks"/rime-plugins/*.dylib "$NOVA_EVAL_LM_PLUGIN" "$work/Frameworks/rime-plugins/"
    frameworks="$work/Frameworks"
  fi
  local reranker
  reranker="$(grep -l lm_rerank_filter "$frameworks"/rime-plugins/*.dylib 2>/dev/null | head -1 || true)"
  if [[ $wants_lm == 1 && -z "$reranker" ]]; then
    echo "No reranker (lm_rerank_filter) in $frameworks/rime-plugins: take a 2.1 stage or set NOVA_EVAL_LM_PLUGIN" >&2
    exit 2
  fi
  local librime="$frameworks/librime.1.dylib"
  local commit
  commit="$(git rev-parse --short HEAD)"
  git diff --quiet HEAD || commit+=" with uncommitted changes"
  note="librime $librime (sha256 $(shasum -a 256 "$librime" | cut -c1-12)), Momonga $commit"
  echo "$note"
  local link=("$librime" -Xlinker -rpath -Xlinker "$frameworks")
  with_build_lock clang -O2 -I MomongaIME/include "$nova/replay/rime_replay.c" "${link[@]}" -o "$work/rime_replay"
  with_build_lock clang -O2 -Wall -Wextra -Werror -I MomongaIME/include Tests/NovaEval/timing.c "${link[@]}" -o "$work/timing"

  # Rime folders made by the app's own code from its pinned assets, as a new install has them.
  local roots=()
  for setup in "${setups[@]}"; do
    case "$setup" in
      wanxiang) roots+=(new-base) ;;
      ice) roots+=(new-ice) ;;
      *) roots+=(new-with-model) ;;  # nova-a takes the checked grammar model from there, lm all of it
    esac
  done
  read -r -a roots <<< "$(printf '%s\n' "${roots[@]}" | sort -u | tr '\n' ' ')"
  with_build_lock nice -n 15 bash Tests/Dictionary/prepare-pinyin.sh "$work/roots" "${roots[@]}" > "$work/prepare.log" 2>&1 || {
    tail -40 "$work/prepare.log" >&2; exit 1
  }
  grep -E '^(Downloading|Verified)' "$work/prepare.log" || true
  if [[ " ${setups[*]} " == *" wanxiang-gram-zrm "* ]]; then
    # 拼音方式 自然码, written the way the settings write it.
    with_build_lock swiftc -parse-as-library -lz -larchive \
      Momonga/Sources/{FuzzyPinyin,IcePinyin,IcePinyinLayouts,PinyinLayout,L10n,RimePatchText,RimeSyncConfiguration,UpdateArchive}.swift \
      Tests/Dictionary/FuzzyRules.swift -o "$work/fuzzy" 2> "$work/fuzzy.log" || { cat "$work/fuzzy.log" >&2; exit 1; }
    cp -Rpc "$work/roots/new-with-model" "$work/roots/zrm"
    "$work/fuzzy" apply wanxiang "$work/roots/zrm/wanxiang.custom.yaml" \
      algebra="$work/roots/zrm/wanxiang_algebra.yaml" layout=ziranma
  fi
  if [[ " ${setups[*]} " == *" nova-a "* ]]; then
    local pro="$cache/rime-wanxiang-zrm-fuzhu-v18.1.8.zip"
    fetch "$pro_url" "$pro_sha" "$pro"
    mkdir "$work/roots/nova-a"
    (cd "$work/roots/nova-a" && unzip -q "$pro")
    ln "$work/roots/new-with-model/wanxiang-lts-zh-hans.gram" "$work/roots/nova-a/"
  fi
  local lm_note=""
  if [[ $wants_lm == 1 ]]; then
    local model="$cache/gpt2-v1.gguf" patch="the prototype's patch"
    if [[ ! -f "$model" && -n "${NOVA_EVAL_LM_MODEL:-}" ]]; then
      cp -c "$NOVA_EVAL_LM_MODEL" "$model" 2>/dev/null || cp "$NOVA_EVAL_LM_MODEL" "$model"
    fi
    fetch "$model_url" "$model_sha" "$model"
    cp -Rpc "$work/roots/new-with-model" "$work/roots/lm"
    mkdir -p "$work/roots/lm/lm_rerank"
    ln "$model" "$work/roots/lm/lm_rerank/gpt2.gguf" 2>/dev/null || cp -c "$model" "$work/roots/lm/lm_rerank/gpt2.gguf"
    if grep -q lm_rerank_filter "$work/roots/lm/wanxiang.custom.yaml"; then
      patch="the app's own patch"
    else
      cat >> "$work/roots/lm/wanxiang.custom.yaml" <<'YAML'
  translator/max_sentences: 30  # nova-eval harness: the lm_rerank prototype's patch
  translator/sentence_cutoff_threshold: 100
  'engine/filters/@before 0': lm_rerank_filter
YAML
    fi
    lm_note=", reranker $(basename "$reranker") (sha256 $(shasum -a 256 "$reranker" | cut -c1-12)), gpt2.gguf v1, $patch"
    lm_note+="$(env | grep '^LM_RERANK_' | LC_ALL=C sort | sed 's/^/, /' | tr -d '\n' || true)"
  fi

  export HOME="$work/home" CFFIXED_USER_HOME="$work/home" TMPDIR="$work/tmp/" LM_RERANK_SYNC=1
  mkdir -p "$HOME" "$TMPDIR"
  local deployed=" " data dist chunks fresh chunk timing_splits options setup_note
  for testset in "${sets[@]}"; do
    if [[ $testset == long ]]; then
      make_long
      data="$longctx" dist="$dist_root/long"
    else
      data="$nova/data/nova-eval.tsv" dist="$dist_root"
    fi
    mkdir -p "$dist"
    fresh=1 timing_splits=""
    if [[ $testset == nova-eval && -n "$splits" ]]; then
      chunks=("$splits") fresh=0 timing_splits="$splits"
    elif [[ $testset == nova-eval && -n "${NOVA_EVAL_LOCK:-}" ]]; then
      chunks=(eval0 eval1 eval2 eval3)
    else
      chunks=("")
    fi
    for setup in "${setups[@]}"; do
      describe "$setup"
      if [[ $testset == long && $keys != pinyin ]]; then echo "==> $setup: the long set has no 自然码 keys"; continue; fi
      echo "==> $setup ($testset): $title"
      if [[ "$deployed" != *" $root "* ]]; then
        with_heavy_lock nice -n 15 "$work/rime_replay" --schema "$schema" --shared "$shared" --limit 0 \
          "$work/roots/$root" "$data" > /dev/null 2> "$work/deploy-$root.log"
        [[ -f "$work/roots/$root/build/$schema.schema.yaml" ]] || { cat "$work/deploy-$root.log" >&2; exit 1; }
        grep -E '^[EF][0-9]' "$work/deploy-$root.log" >&2 || true
        deployed+="$root "
      fi
      options=(--schema "$schema" --keys "$keys" --sep "$sep")
      [[ -z "$context" ]] || options+=(--context-prop "$context")
      setup_note="$note"
      [[ $root != lm ]] || setup_note+="$lm_note"
      if [[ "$timing_only" == 1 ]]; then
        [[ -f "$dist/$setup/meta.json" ]] || { echo "$setup has no answers yet, so no timing" >&2; continue; }
      else
        [[ $fresh == 0 ]] || rm -rf "${dist:?}/$setup"
        for chunk in "${chunks[@]}"; do
          with_heavy_lock "${harness[@]}" replay --bin "$work/rime_replay" --root "$work/roots/$root" \
            --shared "$shared" --data "$data" --work "$work/run-$setup" --out "$dist/$setup" --jobs "$jobs" \
            --limit "$limit" --sample "$sample" --splits "$chunk" --title "$title" --note "$setup_note" -- "${options[@]}"
          rm -rf "$work/run-$setup"
        done
        python3 -I -B "$nova/nova_eval/score.py" --data "$data" "$dist/$setup/out.tsv" > "$dist/$setup/score.txt"
        python3 -I -B "$nova/nova_eval/score.py" --strict --data "$data" "$dist/$setup/out.tsv" > "$dist/$setup/score-strict.txt"
        if [[ $root == lm ]] && grep -q lm_rerank "$dist/$setup/errors.txt"; then
          echo "librime couldn't run the reranker, see $dist/$setup/errors.txt" >&2
          exit 1
        fi
      fi
      if [[ "$every" -gt 0 && "$sep" == none ]]; then
        # One process at the priority the input method has, so it measures what a user waits for,
        # in a fresh copy of the deployed folder.
        rm -rf "$work/timing-user"
        cp -Rpc "$work/roots/$root" "$work/timing-user"
        with_heavy_lock "${harness[@]}" timing --bin "$work/timing" --user "$work/timing-user" --shared "$shared" \
          --schema "$schema" --keys "$keys" --data "$data" --out "$dist/$setup" --work "$work/timing-run" \
          --every "$every" --splits "$timing_splits" --context-prop "$context"
      fi
    done
    summary "$testset"
  done
}

# Everything runs inside main, which bash reads whole before it starts, so a run isn't disturbed
# when this file changes.
main "$@"; exit
