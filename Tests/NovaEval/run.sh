#!/usr/bin/env bash
# Scores whole sentences typed in one go on nova-eval, the public test set of Nova 星语
# (github.com/nova-ime/nova-eval, 5736 sentences). nova-eval's own tools do the work, unchanged:
# replay/rime_replay types each sentence's keys one by one into a new librime session and takes
# the first candidate after the last key, and nova_eval/score.py scores the answers.
#
#   bash Tests/NovaEval/run.sh [SETUP...]           (default: wanxiang-gram wanxiang ice nova-a)
#   bash Tests/NovaEval/run.sh --report [SETUP...]  only the summary, of setups already run
#
#   wanxiang-gram      小飞鼠 as it ships: 万象 with 长句增强, set up as a new install (full pinyin,
#                      拼音容错 and 模糊拼音 off), typed in full pinyin without separators
#   wanxiang           the same without 长句增强
#   ice                雾凇 as 小飞鼠 ships it
#   nova-a             nova-eval's 「开源输入法 A」: upstream 万象 pro 18.1.8 for 自然码, with the
#                      grammar model and its own defaults, typed in 自然码
#   wanxiang-gram-zrm  wanxiang-gram with 拼音方式 自然码, typed in 自然码
#   wanxiang-gram-sep  wanxiang-gram typed with ' before syllables that start with a, o or e
# Rime doesn't read nova-eval's context column, the text before each sentence. No setup uses it.
#
# Results go to dist/nova-eval: summary.md, and for each setup out.tsv (the answers), results.tsv
# (each sentence, right or wrong, with its time), timing.tsv and the scorer's own output.
#   MOMONGA_STAGE     take librime from this stage (default: dist/stage when it is built, else
#                     the pinned Squirrel runtime the build takes it from)
#   NOVA_EVAL_JOBS    sessions at once (default 2)
#   NOVA_EVAL_SPLITS  only these values of nova-eval's split column, e.g. "eval0", added to the
#                     answers the setup already has: each split has a quarter of every domain
#   NOVA_EVAL_LIMIT   only the first N sentences
#   NOVA_EVAL_EVERY   also time every Nth sentence the way the input method types (default 8, 0: off)
#   NOVA_EVAL_TIMING_ONLY=1  only time again, keeping the setup's answers
set -euo pipefail
cd "$(dirname "$0")/../.."
order=(wanxiang-gram wanxiang ice nova-a wanxiang-gram-zrm wanxiang-gram-sep)
report=0
if [[ "${1:-}" == --report ]]; then report=1; shift; fi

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

dist="$(pwd -P)/dist/nova-eval"
setups=("$@")
if [[ ${#setups[@]} -eq 0 && $report == 1 ]]; then
  for setup in "${order[@]}"; do [[ ! -f "$dist/$setup/meta.json" ]] || setups+=("$setup"); done
fi
[[ ${#setups[@]} -gt 0 ]] || setups=(wanxiang-gram wanxiang ice nova-a)
for setup in "${setups[@]}"; do
  [[ " ${order[*]} " == *" $setup "* ]] || { echo "Unknown setup $setup" >&2; exit 2; }
done
jobs="${NOVA_EVAL_JOBS:-2}" limit="${NOVA_EVAL_LIMIT:-0}" every="${NOVA_EVAL_EVERY:-8}"
splits="${NOVA_EVAL_SPLITS:-}" timing_only="${NOVA_EVAL_TIMING_ONLY:-0}"
# The app's sources need the SwiftUI macro plugin, which CLT for macOS 27 lacks (as in team-test.sh).
sdk=/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk
[[ -n "${SDKROOT:-}" || ! -d "$sdk" ]] || export SDKROOT="$sdk"
cache="${MOMONGA_NOVA_EVAL_CACHE:-$HOME/Library/Caches/app.momonga.tests/nova-eval}"
mkdir -p "$cache"
cache="$(cd "$cache" && pwd -P)"
work="$(mktemp -d /private/tmp/momonga-nova-eval.XXXXXXXX)"
trap 'rm -rf "$work"' EXIT
export GIT_TERMINAL_PROMPT=0

# nova-eval at the pinned commit. Its data stays in the cache, out of the repository.
nova="$cache/nova-eval-$nova_commit"
if [[ ! -d "$nova" ]]; then
  echo "Downloading nova-eval $nova_commit"
  tmp="$(mktemp -d "$cache/.download.XXXXXXXX")"
  git -C "$tmp" init -q
  git -C "$tmp" -c credential.helper= fetch -q --depth 1 https://github.com/nova-ime/nova-eval.git "$nova_commit"
  git -C "$tmp" -c advice.detachedHead=false checkout -q FETCH_HEAD
  [[ "$(git -C "$tmp" rev-parse HEAD)" == "$nova_commit" ]]
  rm -rf "$tmp/.git"
  mv "$tmp" "$nova"
fi
(cd "$nova" && shasum -a 256 -c --quiet <<< "$nova_files") || { echo "nova-eval differs from the pinned files" >&2; exit 1; }
summary() {
  local done=()
  for setup in "${setups[@]}"; do [[ ! -f "$dist/$setup/meta.json" ]] || done+=("$setup"); done
  [[ ${#done[@]} -gt 0 ]] || { echo "No answers in $dist yet" >&2; exit 1; }
  python3 -I -B Tests/NovaEval/harness.py report --nova "$nova" --dist "$dist" "${done[@]}"
  echo "Results: $dist"
}
if [[ $report == 1 ]]; then summary; exit; fi

# librime and its plugins as the app ships them.
stage="${MOMONGA_STAGE:-dist/stage}"
if [[ -n "${MOMONGA_STAGE:-}" || -d "$stage/Momonga.app" ]]; then
  contents="$(cd "$stage/Momonga.app/Contents" && pwd -P)"
else
  contents="$cache/squirrel-${squirrel_sha:0:16}"
  if [[ ! -d "$contents" ]]; then
    tmp="$(mktemp -d "$cache/.download.XXXXXXXX")"
    if [[ -n "${MOMONGA_SQUIRREL_PKG:-}" ]]; then
      cp "$MOMONGA_SQUIRREL_PKG" "$tmp/Squirrel.pkg"
    else
      echo "Downloading the Squirrel runtime"
      curl --fail --silent --show-error --location --proto '=https' --retry 2 \
        -H 'Accept: application/octet-stream' "$squirrel_url" -o "$tmp/Squirrel.pkg"
    fi
    [[ "$(shasum -a 256 "$tmp/Squirrel.pkg" | cut -d ' ' -f1)" == "$squirrel_sha" ]] || {
      echo "Squirrel runtime checksum mismatch" >&2; exit 1
    }
    pkgutil --expand-full "$tmp/Squirrel.pkg" "$tmp/runtime"
    seed="$tmp/runtime/Squirrel-component.pkg/Payload/Squirrel.app/Contents"
    mkdir -p "$tmp/Contents/Frameworks"
    ditto "$seed/SharedSupport" "$tmp/Contents/SharedSupport"
    ditto "$seed/Frameworks/rime-plugins" "$tmp/Contents/Frameworks/rime-plugins"
    cp "$seed/Frameworks/librime.1.dylib" "$tmp/Contents/Frameworks/"
    # The shared data as build-and-deploy.sh leaves it. Its squirrel.yaml is only the panel's.
    shared="$tmp/Contents/SharedSupport"
    rm "$shared/"{grammar.yaml,zh-hant-t-essay-bgc.gram,zh-hant-t-essay-bgw.gram}
    sed -i '' 's/^  - schema: quick5$/  # Momonga (2026-12-18): quick5 is not bundled./' "$shared/default.yaml"
    awk '{ if ($0 == "  - schema: luna_pinyin") print "  - schema: luna_pinyin_simp"; print }' \
      "$shared/default.yaml" > "$shared/default.yaml.tmp" && mv "$shared/default.yaml.tmp" "$shared/default.yaml"
    mv "$tmp/Contents" "$contents"
    rm -rf "$tmp"
  fi
fi
frameworks="$contents/Frameworks" shared="$contents/SharedSupport"
librime="$frameworks/librime.1.dylib"
note="librime $librime (sha256 $(shasum -a 256 "$librime" | cut -c1-12)), Momonga $(git rev-parse --short HEAD)"
echo "$note"
link=("$librime" -Xlinker -rpath -Xlinker "$frameworks")
clang -O2 -I MomongaIME/include "$nova/replay/rime_replay.c" "${link[@]}" -o "$work/rime_replay"
clang -O2 -Wall -Wextra -Werror -I MomongaIME/include Tests/NovaEval/timing.c "${link[@]}" -o "$work/timing"

# Rime folders made by the app's own code from its pinned assets, as a new install has them.
roots=()
for setup in "${setups[@]}"; do
  case "$setup" in
    wanxiang) roots+=(new-base) ;;
    ice) roots+=(new-ice) ;;
    *) roots+=(new-with-model) ;;  # nova-a takes the verified grammar model from there
  esac
done
read -r -a roots <<< "$(printf '%s\n' "${roots[@]}" | sort -u | tr '\n' ' ')"
nice -n 15 bash Tests/Dictionary/prepare-pinyin.sh "$work/roots" "${roots[@]}" > "$work/prepare.log" 2>&1 || {
  tail -40 "$work/prepare.log" >&2; exit 1
}
grep -E '^(Downloading|Verified)' "$work/prepare.log" || true
if [[ " ${setups[*]} " == *" wanxiang-gram-zrm "* ]]; then
  # 拼音方式 自然码, written the way the settings write it.
  swiftc -parse-as-library -lz -larchive \
    Momonga/Sources/{FuzzyPinyin,IcePinyin,IcePinyinLayouts,PinyinLayout,L10n,RimePatchText,RimeSyncConfiguration,UpdateArchive}.swift \
    Tests/Dictionary/FuzzyRules.swift -o "$work/fuzzy" 2> "$work/fuzzy.log" || { cat "$work/fuzzy.log" >&2; exit 1; }
  cp -Rpc "$work/roots/new-with-model" "$work/roots/zrm"
  "$work/fuzzy" apply wanxiang "$work/roots/zrm/wanxiang.custom.yaml" \
    algebra="$work/roots/zrm/wanxiang_algebra.yaml" layout=ziranma
fi
if [[ " ${setups[*]} " == *" nova-a "* ]]; then
  pro="$cache/rime-wanxiang-zrm-fuzhu-v18.1.8.zip"
  if [[ ! -f "$pro" ]]; then
    echo "Downloading 万象 pro 18.1.8 for 自然码"
    curl -fsSL --proto '=https' --proto-redir '=https' --retry 3 --max-time 300 "$pro_url" -o "$work/pro.zip"
    [[ "$(shasum -a 256 "$work/pro.zip" | cut -d ' ' -f1)" == "$pro_sha" ]] || { echo "万象 pro checksum mismatch" >&2; exit 1; }
    mv "$work/pro.zip" "$pro"
  fi
  [[ "$(shasum -a 256 "$pro" | cut -d ' ' -f1)" == "$pro_sha" ]] || { echo "万象 pro checksum mismatch" >&2; exit 1; }
  mkdir "$work/roots/nova-a"
  (cd "$work/roots/nova-a" && unzip -q "$pro")
  ln "$work/roots/new-with-model/wanxiang-lts-zh-hans.gram" "$work/roots/nova-a/"
fi

export HOME="$work/home" CFFIXED_USER_HOME="$work/home" TMPDIR="$work/tmp/"
mkdir -p "$HOME" "$TMPDIR" "$dist"
data="$nova/data/nova-eval.tsv" timed="$work/timed.tsv"
# The sentences timed: those typed, then every NOVA_EVAL_EVERYth of them.
awk -F '\t' -v splits=" $splits " -v limit="$limit" 'NR == 1 { print; next }
  (splits == "  " || index(splits, " " $2 " ")) && (limit == 0 || n++ < limit)' "$data" > "$timed"
deployed=" "
for setup in "${setups[@]}"; do
  sep=none
  case "$setup" in
    wanxiang-gram) root=new-with-model schema=wanxiang keys=pinyin title="小飞鼠 as it ships: 万象 with 长句增强, full pinyin" ;;
    wanxiang) root=new-base schema=wanxiang keys=pinyin title="万象 without 长句增强, full pinyin" ;;
    ice) root=new-ice schema=momonga_ice keys=pinyin title="雾凇 as 小飞鼠 ships it, full pinyin" ;;
    nova-a) root=nova-a schema=wanxiang_pro keys=zrm title="万象 pro 18.1.8 自然码 with the grammar model, typed in 自然码" ;;
    wanxiang-gram-zrm) root=zrm schema=wanxiang keys=zrm title="小飞鼠 with 长句增强 and 拼音方式 自然码, typed in 自然码" ;;
    wanxiang-gram-sep) root=new-with-model schema=wanxiang keys=pinyin sep=auto
                       title="小飞鼠 as it ships, typed with ' before syllables that start with a, o or e" ;;
  esac
  echo "==> $setup: $title"
  if [[ "$deployed" != *" $root "* ]]; then
    "$work/rime_replay" --schema "$schema" --shared "$shared" --limit 0 "$work/roots/$root" "$data" \
      > /dev/null 2> "$work/deploy-$root.log"
    [[ -f "$work/roots/$root/build/$schema.schema.yaml" ]] || { cat "$work/deploy-$root.log" >&2; exit 1; }
    grep -E '^[EF][0-9]' "$work/deploy-$root.log" >&2 || true
    deployed+="$root "
  fi
  if [[ "$timing_only" == 1 ]]; then
    [[ -f "$dist/$setup/meta.json" ]] || { echo "$setup has no answers yet, so no timing" >&2; continue; }
    mkdir -p "$work/run-$setup/shard-0"
    cp -Rpc "$work/roots/$root" "$work/run-$setup/shard-0/user"
  else
    [[ -n "$splits" ]] || rm -rf "${dist:?}/$setup"
    python3 -I -B Tests/NovaEval/harness.py replay --bin "$work/rime_replay" --root "$work/roots/$root" \
      --shared "$shared" --data "$data" --work "$work/run-$setup" --out "$dist/$setup" --jobs "$jobs" \
      --limit "$limit" --splits "$splits" --title "$title" --note "$note" \
      -- --schema "$schema" --keys "$keys" --sep "$sep"
    python3 -I -B "$nova/nova_eval/score.py" --data "$data" "$dist/$setup/out.tsv" > "$dist/$setup/score.txt"
    python3 -I -B "$nova/nova_eval/score.py" --strict --data "$data" "$dist/$setup/out.tsv" > "$dist/$setup/score-strict.txt"
  fi
  if [[ "$every" -gt 0 && "$sep" == none ]]; then
    # One process for a minute or so, at the priority the input method has, so it measures what
    # a user waits for. In a used copy: the replay committed nothing, so its user dictionary is empty.
    if [[ -z "$splits" ]]; then rm -f "$dist/$setup/timing-load.txt" "$dist/$setup/timing.tsv"; fi
    sysctl -n vm.loadavg >> "$dist/$setup/timing-load.txt"
    "$work/timing" "$work/run-$setup/shard-0/user" "$shared" "$schema" "$timed" "$keys" "$every" \
      > "$work/timing.tsv" 2> "$work/timing-$setup.log" || { cat "$work/timing-$setup.log" >&2; exit 1; }
    sysctl -n vm.loadavg >> "$dist/$setup/timing-load.txt"
    python3 -I -B Tests/NovaEval/harness.py merge --data "$data" "$work/timing.tsv" "$dist/$setup/timing.tsv"
  fi
  rm -rf "$work/run-$setup"
done
summary
