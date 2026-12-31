#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
frameworks="$(cd "${MOMONGA_STAGE:-dist/stage}/Momonga.app/Contents/Frameworks" && pwd -P)"
work="$(mktemp -d /private/tmp/momonga-schemes.XXXXXXXX)"
trap 'rm -rf "$work"' EXIT
mkdir -p "$work"/{shared,user,log,home,tmp}
# New installs with the real pinned schemes, set up by Momonga's own code from the
# cached assets the continuous-input suite uses.
assets="${MOMONGA_TEST_ASSETS:-$HOME/Library/Caches/app.momonga.tests/pinyin}"
# 长句增强 is its language model on Apple silicon, as the app installs it there. MOMONGA_TEST_LM=1:
# the new 万象 install has it on too, so every 万象 check below runs with the model, not only those
# with 长句增强. Only the record of a new install then differs, by those files.
lm="${MOMONGA_TEST_LM:-}"
export MOMONGA_PREPARE_TOOL="$work/prepare"
prepare="$PWD/Tests/Dictionary/prepare-pinyin.sh"
# new-ice-lm: a new install of 雾凇 with 长句增强 turned on from its row (V2.1-ICE-6), in either mode.
roots=(new-base new-ice new-bundled with-model first-start new-ice-lm)
[[ -z "$lm" ]] || roots=(new-lm new-ice new-bundled with-lm first-start new-ice-lm)
MOMONGA_TEST_ASSETS="$assets" bash Tests/Dictionary/prepare-pinyin.sh "$work/new" "${roots[@]}"
if [[ -n "$lm" ]]; then
  mv "$work/new/new-lm" "$work/new/new-base"
  mv "$work/new/with-lm" "$work/new/with-model"
  echo "万象 with 长句增强: $(grep -c lm_rerank_filter "$work/new/new-base/wanxiang.custom.yaml") filter line," \
    "model $(ls "$work/new/new-base/lm_rerank" 2>/dev/null || echo missing)"
fi
assets="$(cd "$assets" && pwd -P)"

# With 全拼 and 繁体字 off, a new install is byte for byte what 2.0 wrote before 双拼 (v2 at
# 0819fe8), apart from one line in 万象's file that leaves out its typo rules while 拼音容错 is
# off, and Momonga's filter (V2-E1-2), listed in 万象's file and 雾凇's schema, and in the
# built-in pinyin's file for the list of learned words (V2-L1-1).
# Every file counts by content; the record of 万象's files lists them in any order.
fix=$(cat <<'YAML'
  speller/algebra: {__patch: ['wanxiang_algebra:/base/全拼', {'@24': 'erase/^$/', __append: ['derive/(.+)(\d)/$1/']}]}
YAML
)
capitals="  'engine/filters/@before 0': lua_filter@*momonga_filter  # Momonga"
manifest() {
  (
    cd "$1"
    find . -type f ! -name .momonga-wanxiang-files.json ! -name wanxiang.custom.yaml ! -path ./lua/momonga_filter.lua -print0 | LC_ALL=C sort -z \
      | while IFS= read -r -d '' file; do
          if [[ "$file" == ./momonga_ice.schema.yaml ]]; then
            echo "$(sed 's/  filters: \[lua_filter@\*momonga_filter, /  filters: [/' "$file" | shasum -a 256 | cut -c1-64)  $file"
          elif [[ "$file" == ./luna_pinyin_simp.custom.yaml ]]; then
            echo "$(grep -vxF -e "$capitals" "$file" | shasum -a 256 | cut -c1-64)  $file"
          else
            shasum -a 256 "$file"
          fi
        done
    if [[ -f .momonga-wanxiang-files.json ]]; then
      echo "$(plutil -convert xml1 -o - .momonga-wanxiang-files.json | shasum -a 256 | cut -c1-64)  ./.momonga-wanxiang-files.json"
    fi
    if [[ -f wanxiang.custom.yaml ]]; then
      echo "$(grep -vxF -e "$fix" -e "$capitals" wanxiang.custom.yaml | shasum -a 256 | cut -c1-64)  ./wanxiang.custom.yaml"
    fi
  )
}
[[ "$(grep -cxF -e "$capitals" "$work/new/new-base/wanxiang.custom.yaml")" == 1 ]]
[[ "$(grep -cxF -e "$capitals" "$work/new/new-bundled/luna_pinyin_simp.custom.yaml")" == 1 ]]
# The filter those lines list is in the Rime folder next to them, never in the shared data:
# a listed filter librime-lua can't find empties every menu, and Squirrel shares the folder.
# Every run below has no Lua of Momonga's anywhere else.
for root in new-base new-ice with-model new-bundled; do
  grep -qxF 'return { init = init, func = filter, fini = fini }' "$work/new/$root/lua/momonga_filter.lua"
done
[[ -z "$(find "$frameworks/../SharedSupport" -name '*.lua')" ]]
grep -qxF '  filters: [lua_filter@*momonga_filter, simplifier@emoji, simplifier@traditionalize, uniquifier]' \
  "$work/new/new-ice/momonga_ice.schema.yaml"
[[ "$(grep -cxF -e "$fix" "$work/new/new-base/wanxiang.custom.yaml")" == 1 ]]
for pinned in new-base:9e63f4474fe456fac8334629d952377d4a9806188fc30bc7ed41eddb6f6fcdc0 \
              new-ice:90a599d7ed0d3463e7de03b61ebda3e6cbdf3ae9372cca4ce0959c6a108ebf2a \
              new-bundled:9c584c9a60482739a228ff7ac7783f8d23e2cf0f2f137e54e95b27267822cc75; do
  [[ -z "$lm" || ${pinned%%:*} != new-base ]] || continue
  if [[ "$(manifest "$work/new/${pinned%%:*}" | shasum -a 256 | cut -c1-64)" != "${pinned#*:}" ]]; then
    echo "${pinned%%:*} differs from a new install before 双拼:" >&2
    manifest "$work/new/${pinned%%:*}" >&2
    exit 1
  fi
done
echo "New installs: as before 双拼"
export HOME="$work/home" CFFIXED_USER_HOME="$work/home" TMPDIR="$work/tmp/"
for probe in schemes defaults spelling shape rerank; do
  clang -Wall -Wextra -Werror -I MomongaIME/include "Tests/Dictionary/$probe.c" \
    "$frameworks/librime.1.dylib" -Xlinker -rpath -Xlinker "$frameworks" -o "$work/$probe"
done
swiftc -parse-as-library -import-objc-header MomongaIME/sources/Squirrel-Bridging-Header.h -I MomongaIME/include \
  "$frameworks/librime.1.dylib" -Xlinker -rpath -Xlinker "$frameworks" \
  MomongaIME/sources/{BridgingFunctions,LearnedWords,IMKTransport}.swift Tests/Dictionary/Forget.swift -o "$work/forget"
swiftc -parse-as-library -import-objc-header MomongaIME/sources/Squirrel-Bridging-Header.h -I MomongaIME/include \
  "$frameworks/librime.1.dylib" -Xlinker -rpath -Xlinker "$frameworks" \
  MomongaIME/sources/{BridgingFunctions,LearnedWords,IMKTransport}.swift Tests/Dictionary/Learned.swift -o "$work/learned"
swiftc -parse-as-library -lz -larchive \
  Momonga/Sources/{FuzzyPinyin,IcePinyin,IcePinyinLayouts,PinyinLayout,L10n,RimePatchText,RimeSyncConfiguration,UpdateArchive}.swift \
  Tests/Dictionary/FuzzyRules.swift -o "$work/fuzzy"
# Each 双拼 layout's rules are upstream's own.
"$work/fuzzy" layouts "$assets/full.zip"
(
  cd "$work/new"
  for root in new-base:wanxiang new-ice:momonga_ice new-bundled:luna_pinyin_simp; do
    mkdir "${root%%:*}-run" "${root%%:*}-run/log"
    ln -s "$frameworks/../SharedSupport" "${root%%:*}-run/shared"
    mv "${root%%:*}" "${root%%:*}-run/user"
    echo "New install: ${root#*:}"
    (cd "${root%%:*}-run" && "$work/defaults" "${root#*:}") 2>"$work/log/defaults" || { cat "$work/log/defaults" >&2; exit 1; }
  done
  # Deployed, the one line changes only 万象's spelling rules: the rule that drops tones moves
  # after its typo rules, so they match nothing.
  cp -Rp new-base-run before-run
  grep -vxF -e "$fix" new-base-run/user/wanxiang.custom.yaml > before-run/user/wanxiang.custom.yaml
  touch -t 203001010000 before-run/user/wanxiang.custom.yaml
  (cd before-run && "$work/spelling" wanxiang hoa+好) >/dev/null 2>"$work/log/spelling" || { cat "$work/log/spelling" >&2; exit 1; }
  diff <(ls before-run/user/build) <(ls new-base-run/user/build)
  for file in new-base-run/user/build/*; do
    case "${file##*/}" in
      wanxiang.schema.yaml | wanxiang.prism.bin | *.userdb) ;;
      *) cmp "$file" "before-run/user/build/${file##*/}" ;;
    esac
  done
  echo "万象 deployed: $("$work/fuzzy" compiled before-run/user/build/wanxiang.schema.yaml new-base-run/user/build/wanxiang.schema.yaml)"
  rm -rf before-run
)
# The language model loads on the key path and scores every sentence wherever it runs below, so the
# checks see its choices whatever else this Mac is doing. Exported in a subshell.
model_on() { export LM_RERANK_SYNC=1 LM_RERANK_BUDGET_MS=100000 LM_RERANK_SLOW_MS=100000; }
# V2.1-ICE-6: 雾凇 with 长句增强 keeps a new install's settings: nine a page, emoji, English, the
# backslash and backtick, Shift. Without the model (Intel) it is 雾凇 alone.
(
  cd "$work/new"
  mkdir ice-with-model-run ice-with-model-run/log
  ln -s "$frameworks/../SharedSupport" ice-with-model-run/shared
  mv new-ice-lm ice-with-model-run/user
  patch=ice-with-model-run/user/momonga_ice.custom.yaml
  [[ -f "$patch" ]] || echo 'patch:' > "$patch"
  cp "$patch" "$patch.new"
  echo "New install with 长句增强: momonga_ice, model $(ls ice-with-model-run/user/lm_rerank 2>/dev/null || echo missing)"
  (cd ice-with-model-run && model_on && "$work/defaults" momonga_ice) 2>"$work/log/defaults" ||
    { cat "$work/log/defaults" >&2; exit 1; }
)

# V2-N3-9: the pinned librime builds 万象 with 长句增强's language model filter first, Momonga's own
# filter next, then 万象's, as installed, after turning 长句增强 off (Momonga's then comes first)
# and on again, and after a 词库 update: the app's own steps on one folder, deployed after each.
if [[ -n "$lm" && -d "$work/new/new-base-run/user/lm_rerank" ]]; then
  steps="$work/new/steps-run"
  filters() {
    awk '/^engine:/ {e = 1; next} e && /^[^ ]/ {e = 0} e && /^  filters:/ {f = 1; next}
         f && !/^    - / {f = 0} f {sub(/^    - /, ""); gsub(/"/, ""); printf "%s ", $0}' "$steps/user/build/wanxiang.schema.yaml"
  }
  cp -Rp "$work/new/new-base-run" "$steps"
  installed="$(filters)"
  [[ "$installed" == "lm_rerank_filter lua_filter@*momonga_filter lua_filter@*wanxiang."* ]] ||
    { echo "The filters as installed: $installed" >&2; exit 1; }
  stamp=0
  for step in off on update; do
    MOMONGA_TEST_ASSETS="$assets" bash Tests/Dictionary/prepare-pinyin.sh "$work/steps" "$step:$steps/user" >/dev/null
    touch -t "$(printf '2030010400%02d' $stamp)" "$steps/user/wanxiang.custom.yaml"
    stamp=$((stamp + 1))
    (cd "$steps" && "$work/defaults" wanxiang) >/dev/null 2>"$work/log/defaults" || { cat "$work/log/defaults" >&2; exit 1; }
    wanted="$installed"
    [[ $step != off ]] || wanted="${installed#lm_rerank_filter }"
    [[ "$(filters)" == "$wanted" ]] || { printf '%s: %s\nwanted: %s\n' "$step" "$(filters)" "$wanted" >&2; exit 1; }
    if [[ $step == off ]]; then [[ ! -e "$steps/user/lm_rerank" ]]; else [[ -f "$steps/user/lm_rerank/gpt2.gguf" ]]; fi
  done
  # librime logs an error for a component it can't create.
  if grep -rs "error creating" "$steps/log"; then echo "A component didn't load" >&2; exit 1; fi
  echo "万象's filters: $(cut -d ' ' -f1-3 <<< "$installed")…, after off without the first, the same on again and after an update"
  rm -rf "$steps"
fi

# The model's lines against those without it: the same, or the same but for one candidate the
# model put earlier, by its own report. Prints the input and that candidate.
moved() {
  paste "$1" "$2" | awk -F '\t' '
    $1 != $5 { print "Different inputs: " $1 " / " $5 > "/dev/stderr"; bad = 1; next }
    $2 == $6 { next }
    {
      n = split($2, m, " "); k = split($6, b, " ")
      for (i = 1; i <= n && m[i] == b[i]; i++);
      x = m[i]; mm = ""; bb = ""; c = 0
      for (j = 1; j <= n; j++) if (m[j] != x) { mm = mm " " m[j]; c++ }
      for (j = 1; j <= k && c > 0; j++) if (b[j] != x) { bb = bb " " b[j]; c-- }
      if (mm != bb || $3 !~ / moved=1 /) {
        printf "%s\n  with the model: %s (%s)\n  without:        %s\n", $1, $2, $3, $6 > "/dev/stderr"
        bad = 1; next
      }
      print $1 "\t" x
    }
    END { exit bad }'
}
# V2-N3-10: with 长句增强's language model and 拼音容错 on, nihap offered neither 你好 nor 你号. librime
# made 15 sentences for the model to choose from: one of guessed readings hid the word 你好 of the same
# text, the filter dropped it with the other extra sentences, and those still took the four places
# for guessed readings, 你号's too. Squirrel and earlier versions share the file but not the filter,
# so they would have listed all 15. Now librime makes one sentence, as without the model, and the
# filter makes its own with a second translator. With the model, each menu is the one without it but for one
# sentence it moved or put in front: four words picked once and 在 30 times, then each input of
# lm-menu-inputs.txt, with 拼音容错 off and on, every sentence scored.
if [[ -n "$lm" && -d "$work/new/new-base-run/user/lm_rerank" ]]; then
  read -r -a inputs <<< "$(grep -v '^#' Tests/Dictionary/lm-menu-inputs.txt | tr '\n' ' ')"
  # librime as Squirrel and earlier versions have it: the same, without the model's filter.
  mkdir -p "$work/bare/rime-plugins"
  cp -c "$frameworks/librime.1.dylib" "$work/bare/"
  for plugin in "$frameworks"/rime-plugins/*.dylib; do
    [[ $plugin == */librime-lm-rerank.dylib ]] || cp -c "$plugin" "$work/bare/rime-plugins/"
  done
  clang -Wall -Wextra -Werror -I MomongaIME/include Tests/Dictionary/rerank.c \
    "$work/bare/librime.1.dylib" -Xlinker -rpath -Xlinker "$work/bare" -o "$work/rerank-bare"
  (
    cd "$work/new"
    export LM_RERANK_SYNC=1 LM_RERANK_BUDGET_MS=100000 LM_RERANK_SLOW_MS=100000
    # A copy of the new install, NAME: WITH or without the model's filter, 拼音容错 off or on, the
    # filter's report on and 30 candidates a page.
    copy() {
      rm -rf "$1-run"
      cp -Rpc new-base-run "$1-run"
      rm -rf "$1-run/log" && mkdir "$1-run/log"
      local patch="$1-run/user/wanxiang.custom.yaml"
      [[ $3 == off ]] || "$work/fuzzy" apply wanxiang "$patch" correction algebra="$1-run/user/wanxiang_algebra.yaml"
      { if [[ $2 == with ]]; then cat "$patch"; else grep -v lm_rerank_filter "$patch"; fi
        printf '  %s\n' 'menu/page_size: 30' 'lm_rerank/report: true' "${@:4}"; } > "$1-run/patch"
      mv "$1-run/patch" "$patch"
      touch -t 203001030000 "$patch"
    }
    rerank() {  # NAME PROBE STEPS…
      (cd "$1-run" && "$2" wanxiang "${@:3}") 2>"$work/log/rerank" || { cat "$work/log/rerank" >&2; exit 1; }
    }
    menu() { awk -F '\t' -v input="$2" '$1 == input { print $2; exit }' "$1"; }
    first() { menu "$@" | cut -d ' ' -f1; }
    report() { awk -F '\t' -v input="$2" '$1 == input { print $3; exit }' "$1"; }
    steps=('shishi#实施' 'kandian#看点' 'yuanzhuo#圆桌' 'shiyan#誓言')
    for _ in {1..30}; do steps+=('zai#在'); done
    steps+=(nihap xiexiw jintiantianqihenhao kanduan)
    for input in "${inputs[@]}"; do steps+=("!$input"); done
    for correction in off on; do
      copy "model-$correction" with $correction
      copy "plain-$correction" without $correction
      rerank "model-$correction" "$work/rerank" "${steps[@]}" > "model-$correction.txt"
      rerank "plain-$correction" "$work/rerank" "${steps[@]}" > "plain-$correction.txt"
      moved "model-$correction.txt" "plain-$correction.txt" > "moved-$correction.txt"
      (( $(wc -l < "moved-$correction.txt") >= 5 )) ||
        { echo "The model moved too little with 拼音容错 $correction:" >&2; cat "moved-$correction.txt" >&2; exit 1; }
    done
    for word in 你好 你号; do [[ " $(menu model-on.txt nihap) " == *" $word "* ]] || { echo "nihap without $word" >&2; exit 1; }; done
    [[ " $(menu model-on.txt xiexiw) " == *" 谢谢 "* ]] || { echo "xiexiw without 谢谢" >&2; exit 1; }
    echo "万象 with the language model: ${#steps[@]} menus as without it, but for a sentence in front in" \
      "$(grep -c . moved-off.txt) with 拼音容错 off and $(grep -c . moved-on.txt) on; nihap has 你好 and 你号"
    # A word of two or more characters the person picked keeps its place: 看点 and 誓言, picked once,
    # stay in the sentence, by the filter's report. A picked single character doesn't hold a better
    # sentence back: after 30 picks librime's sentence has the person's 在 (fewer leave its own), the
    # model's 再.
    for case in zhegekandian:看点 shiyanhenzhongyao:誓言; do
      input="${case%%:*}" why="$(report model-off.txt "${case%%:*}")"
      [[ "$(first model-off.txt "$input")" == *"${case#*:}"* && ($why == *" learned=1 "* || $why == *" learned") ]] ||
        { echo "$input: $(menu model-off.txt "$input") ($why)" >&2; exit 1; }
    done
    [[ "$(first plain-off.txt zhegefanganwomenzaitaolunyixia)" == 这个方案我们在讨论一下 &&
       "$(first model-off.txt zhegefanganwomenzaitaolunyixia)" == 这个方案我们再讨论一下 ]] ||
      { echo "A picked 在 held the model back: $(menu model-off.txt zhegefanganwomenzaitaolunyixia)" >&2; exit 1; }
    echo "Picked words: 看点 and 誓言 stay in the sentence, a picked 在 lets 这个方案我们再讨论一下 go first"

    # Squirrel and earlier versions leave out the filter they don't have, with an error, and their
    # menus are those without it.
    copy bare with off
    rerank bare "$work/rerank-bare" "${steps[@]}" > bare-off.txt
    diff <(cut -f1-2 plain-off.txt) <(cut -f1-2 bare-off.txt) >&2 || { echo "Without the filter, other menus" >&2; exit 1; }
    errors="$(cat bare-run/log/*.ERROR.* | sed -n 's/^E.*\] //p' | sort | uniq -c | sed 's/^ *//')" || true
    [[ "$errors" == "2 error creating filter: 'lm_rerank_filter'" ]] || { echo "librime's errors: $errors" >&2; exit 1; }
    echo "Without the filter (Squirrel, earlier versions): the menus without the model, librime's error once per schema"

    # Learning as without the model, in the companion's list of learned words: a pick of librime's
    # sentence behind the one the model put in front, a pick and Backspace, two picks, and
    # Control-Shift-Delete. Backspace forgets nothing here, with or without the model: 万象's
    # auto_phrase ends librime's transaction at every commit (test-lm-rerank.sh checks Backspace
    # without 万象). The model's own sentence, picked, counts once. Both have 7 syllables, the most
    # 万象 learns as one word (translator/max_word_length).
    steps=('^' '?t' 'tamenyiqikandianying#她们一起看电影' '^' '?t' 'tamenzaigongsijiaban#他们在公司加班' '<'
      tianqi '^' '?t' 'tianqi#天气' 'tianqi#天气' '^' '?t' 'tianqi-0' tianqi '^' '?t')
    copy learning-model with off
    copy learning-plain without off
    rerank learning-model "$work/rerank" "${steps[@]}" > learning-model.txt
    rerank learning-plain "$work/rerank" "${steps[@]}" > learning-plain.txt
    [[ "$(menu learning-model.txt tamenyiqikandianying)" == "他们一起看电影 她们一起看电影 "* &&
       "$(first learning-plain.txt tamenyiqikandianying)" == 她们一起看电影 ]] ||
      { echo "Not the model's sentence in front: $(menu learning-model.txt tamenyiqikandianying)" >&2; exit 1; }
    diff <(grep '^?' learning-plain.txt) <(grep '^?' learning-model.txt) >&2 || { echo "Learned otherwise" >&2; exit 1; }
    (( $(wc -l < learning-model-run/user/momonga_forgotten.list) == 1 ))
    copy own with off
    rerank own "$work/rerank" 'tamenyiqikandianying#他们一起看电影' '^' '?t' > own.txt
    [[ " $(grep '^?' own.txt | cut -f2) " == *" 他们一起看电影:1 "* ]] || { echo "The model's own: $(cat own.txt)" >&2; exit 1; }
    echo "Learning with the model: $(grep '^?' learning-model.txt | tail -1 | cut -f2), as without it; its own sentence counts once"

    # Memory: the second translator shares librime's dictionaries, so it adds little; 20 redeploys
    # after the long inputs add nothing. A process's footprint after its first long input is one of
    # two values about 17 MB apart (malloc's small blocks), with or without the second translator,
    # and having malloc return its free pages first doesn't change that. Five fresh processes a side,
    # taken in turn: the check fails only when both the lowest and the highest are more than 10 MB
    # up, since either alone also fails when one side's five all land on the other value.
    longs=()
    for input in "${inputs[@]}"; do (( ${#input} < 15 )) || longs+=("!$input"); done
    nones=() ones=()
    for _ in 1 2 3 4 5; do
      copy memory-none with off 'lm_rerank/sentences: 0'
      rerank memory-none "$work/rerank" "${longs[0]}" > memory-none.txt
      nones+=("$(cut -f4 memory-none.txt)")
      copy memory with off
      rerank memory "$work/rerank" "${longs[0]}" > memory.txt
      ones+=("$(cut -f4 memory.txt)")
    done
    lowest() { printf '%s\n' "$@" | sort -n | head -1; }
    highest() { printf '%s\n' "$@" | sort -n | tail -1; }
    none="$(lowest "${nones[@]}")" one="$(lowest "${ones[@]}")"
    none_top="$(highest "${nones[@]}")" one_top="$(highest "${ones[@]}")"
    redeploys=()
    for _ in {1..20}; do redeploys+=('*' '!jintiantianqihenhao'); done
    copy memory with off
    rerank memory "$work/rerank" "${longs[@]}" "${redeploys[@]}" > memory.txt
    after=($(tail -20 memory.txt | cut -f4))
    (( one - none <= 10 || one_top - none_top <= 10 )) || {
      echo "The second translator took $none → $one MB at the lowest, $none_top → $one_top MB at the highest" \
        "(${nones[*]} / ${ones[*]})" >&2
      exit 1
    }
    (( after[19] - after[0] <= 2 )) || { echo "Memory grew with redeploys: ${after[*]}" >&2; exit 1; }
    echo "Memory: ${none}–${none_top} MB without the second translator, ${one}–${one_top} MB with it" \
      "(${nones[*]} / ${ones[*]}); ${after[0]} → ${after[19]} MB over 20 redeploys"
    for name in {model,plain}-{off,on} bare learning-{model,plain} own memory{,-none}; do rm -rf "$name-run" "$name.txt"; done
    rm moved-{off,on}.txt bare-off.txt
  )
fi

# V2.1-ICE-6: 长句增强 with 雾凇. The pinned librime builds 雾凇 with the language model's filter first,
# Momonga's own next, then 雾凇's, naming 雾凇's own character table, as installed, after turning
# 长句增强 off (Momonga's then comes first, and the model's lines and files are gone) and on again, and
# after 雾凇 is installed again: the app's own steps on one folder, deployed after each with a new
# install's settings. With the model, each menu is the one with the filter but without the model's
# file but for one sentence it moved or put in front: four words picked once and 在 30 times, then
# each input of lm-menu-inputs.txt. Without the file only rule S works, as in 万象, where these
# inputs show it as often: a reading that splits a syllable into an initial and the next one (走红 for
# zhong) goes behind the whole readings of the same letters on the first page, as the filter reports.
schema_filters() {  # FILE: the filters of a schema librime built, on one line
  awk '/^engine:/ {e = 1; next} e && /^[^ ]/ {e = 0} e && /^  filters:/ {f = 1; next}
       f && !/^    - / {f = 0} f {sub(/^    - /, ""); gsub(/"/, ""); printf "%s ", $0}' "$1"
}
if [[ -d "$work/new/ice-with-model-run/user/lm_rerank" ]]; then
  read -r -a inputs <<< "$(grep -v '^#' Tests/Dictionary/lm-menu-inputs.txt | tr '\n' ' ')"
  (
    cd "$work/new"
    model_on
    ice_filters="lm_rerank_filter lua_filter@*momonga_filter simplifier@emoji simplifier@traditionalize uniquifier "
    built=ice-with-model-run/user/build/momonga_ice.schema.yaml
    [[ "$(schema_filters "$built")" == "$ice_filters" ]] ||
      { echo "雾凇's filters as installed: $(schema_filters "$built")" >&2; exit 1; }
    table="$(awk '/^lm_rerank:/ {l = 1; next} l && /^[^ ]/ {l = 0} l && /^  characters:/ {gsub(/"/, "", $2); print $2}' "$built")"
    [[ "$table" == momonga_ice/cn_dicts/8105.dict.yaml && -f "ice-with-model-run/user/$table" ]] ||
      { echo "雾凇's character table: $table" >&2; exit 1; }
    cp -Rp ice-with-model-run ice-steps-run
    rm -rf ice-steps-run/log && mkdir ice-steps-run/log
    stamp=0
    for step in off on reinstall-ice; do
      MOMONGA_TEST_ASSETS="$assets" bash "$prepare" "$work/steps" "$step:$work/new/ice-steps-run/user" >/dev/null
      touch -t "$(printf '2030010500%02d' $stamp)" ice-steps-run/user/momonga_ice.custom.yaml
      stamp=$((stamp + 1))
      (cd ice-steps-run && "$work/defaults" momonga_ice) >/dev/null 2>"$work/log/defaults" ||
        { cat "$work/log/defaults" >&2; exit 1; }
      wanted="$ice_filters" lines=1
      [[ $step != off ]] || { wanted="${ice_filters#lm_rerank_filter }"; lines=0; }
      got="$(schema_filters ice-steps-run/user/build/momonga_ice.schema.yaml)"
      [[ "$got" == "$wanted" ]] || { printf '%s: %s\nwanted: %s\n' "$step" "$got" "$wanted" >&2; exit 1; }
      for key in lm_rerank_filter lm_rerank/model lm_rerank/characters; do
        [[ "$(grep -c "$key" ice-steps-run/user/momonga_ice.custom.yaml)" == "$lines" ]] ||
          { echo "$step: $key in 雾凇's file" >&2; cat ice-steps-run/user/momonga_ice.custom.yaml >&2; exit 1; }
      done
      if [[ $step == off ]]; then [[ ! -e ice-steps-run/user/lm_rerank ]]; else [[ -f ice-steps-run/user/lm_rerank/gpt2.gguf ]]; fi
      [[ ! -e ice-steps-run/user/wanxiang.custom.yaml ]] || { echo "$step: a file of 万象's" >&2; exit 1; }
    done
    if grep -rs "error creating" ice-steps-run/log ice-with-model-run/log; then echo "A component didn't load" >&2; exit 1; fi
    echo "雾凇's filters: $(cut -d ' ' -f1-3 <<< "$ice_filters")…, with 雾凇's character table;" \
      "after off without the first, the same on again and installed again"
    rm -rf ice-steps-run
    # A copy, NAME: with or without the model's filter line, the filter's report on, 30 a page.
    copy() {
      rm -rf "$1-run"
      cp -Rpc ice-with-model-run "$1-run"
      rm -rf "$1-run/log" && mkdir "$1-run/log"
      local patch="$1-run/user/momonga_ice.custom.yaml"
      { if [[ $2 == with ]]; then cat "$patch"; else grep -v lm_rerank_filter "$patch"; fi
        printf '  %s\n' 'menu/page_size: 30' 'lm_rerank/report: true'; } > "$1-run/patch"
      mv "$1-run/patch" "$patch"
      touch -t 203001030000 "$patch"
    }
    steps=('shishi#实施' 'kandian#看点' 'yuanzhuo#圆桌' 'shiyan#誓言')
    for _ in {1..30}; do steps+=('zai#在'); done
    steps+=(jintiantianqihenhao)
    for input in "${inputs[@]}"; do steps+=("!$input"); done
    for side in with nomodel without; do
      copy "ice-$side" "${side/nomodel/with}"
      [[ $side != nomodel ]] || rm "ice-$side-run/user/lm_rerank/gpt2.gguf"
      (cd "ice-$side-run" && "$work/rerank" momonga_ice "${steps[@]}") > "ice-$side.txt" 2>"$work/log/rerank" ||
        { cat "$work/log/rerank" >&2; exit 1; }
    done
    moved ice-with.txt ice-nomodel.txt > ice-moved.txt
    (( $(wc -l < ice-moved.txt) >= 5 )) || { echo "The model moved too little in 雾凇:" >&2; cat ice-moved.txt >&2; exit 1; }
    # Where the menu without the model's file isn't 雾凇's own, the filter moved whole readings up.
    split="$(paste ice-nomodel.txt ice-without.txt | awk -F '\t' '
      $1 != $5 { print "Different inputs: " $1 " / " $5 > "/dev/stderr"; bad = 1; next }
      $2 == $6 { next }
      $3 !~ / split=[1-9]/ { printf "%s\n  filter: %s (%s)\n  without: %s\n", $1, $2, $3, $6 > "/dev/stderr"; bad = 1; next }
      { n++ }
      END { print n + 0; exit bad }')" || exit 1
    echo "雾凇 with the language model: ${#steps[@]} menus as without its file but for a sentence in front in" \
      "$(grep -c . ice-moved.txt); without its file as 雾凇's own but for rule S in $split"
    rm -rf ice-with-run ice-nomodel-run ice-without-run ice-with.txt ice-nomodel.txt ice-without.txt ice-moved.txt
  )
fi

# V2-203-1: the full dictionary comes with the app and is compiled before the input method first
# runs. Its first start compiles nothing and knows 机械迷城, which 万象 alone gets wrong.
(
  cd "$work/new"
  mkdir first-start-run first-start-run/log
  ln -s "$frameworks/../SharedSupport" first-start-run/shared
  mv first-start first-start-run/user
  cd first-start-run
  stat -f '%N %m' user/build/*.bin > built
  "$work/spelling" wanxiang 'jixiemicheng^机械迷城' 'xiaofeishu^小飞鼠' 'nihao^你好' 2>"$work/log/spelling" ||
    { cat "$work/log/spelling" >&2; exit 1; }
  # Only luna_pinyin's or a user's own files may be new.
  stat -f '%N %m' $(cut -d ' ' -f1 built) | diff built -
  echo "First start: the full dictionary, nothing left to compile"
)

# 拼音容错 and 模糊拼音 in the real 词库, with the rules Momonga writes. Each change gets its
# own time because librime records configuration timestamps in whole seconds.
spell() {
  echo "$1"
  "$work/spelling" "${@:2}" 2>"$work/log/spelling" || { cat "$work/log/spelling" >&2; exit 1; }
}
(
  cd "$work/new/new-ice-run"
  patch=user/momonga_ice.custom.yaml schema=user/momonga_ice.schema.yaml
  [[ -f "$patch" ]] || echo 'patch:' > "$patch"
  cp "$patch" "$patch.new"
  # V2-W4-1: 雾凇's typo rules made 「sih 似乎」 and 「zuh 组合」 spellings of shi and zhu, so
  # typing a full syllable and then an initial gave 是 and 主. 拼音容错 is off by default.
  spell "雾凇, 拼音容错 off (new install)" momonga_ice sih-是-时-事+似乎 zuh-主+组合 hoa-好
  { cat "$patch.new"; "$work/fuzzy" patch - correction; } > "$patch"
  touch -t 203001010001 "$patch"
  spell "雾凇, 拼音容错 on" momonga_ice sih+是 zuh+主 hoa+好
  { cat "$patch.new"; "$work/fuzzy" patch z,r correction; } > "$patch"
  touch -t 203001010002 "$patch"
  spell "雾凇, 拼音容错 on with z ↔ zh and r ↔ l" momonga_ice hoa+好 zongguo+中国 len+人
  { cat "$patch.new"; "$work/fuzzy" patch z,r; } > "$patch"
  touch -t 203001010003 "$patch"
  spell "雾凇, 拼音容错 off with z ↔ zh and r ↔ l" momonga_ice sih-是+似乎 hoa-好 zongguo+中国 len+人
  { cat "$patch.new"; "$work/fuzzy" patch z; } > "$patch"
  touch -t 203001010004 "$patch"
  spell "雾凇, 拼音容错 off with z ↔ zh" momonga_ice len-人 zongguo+中国
  # Earlier versions installed the schema with the rules in it. Momonga rebuilds it at
  # its first start, exactly as a new install has it, so 拼音容错 starts off there too.
  cp "$patch.new" "$patch"
  cp "$schema" "$schema.new"
  "$work/fuzzy" legacy "$assets/full.zip" "$schema.new" > "$schema"
  touch -t 203001010005 "$patch" "$schema"
  spell "雾凇, schema from an earlier version" momonga_ice sih+是 hoa+好
  "$work/fuzzy" regenerate "$schema"
  cmp "$schema" "$schema.new"
  touch -t 203001010006 "$schema"
  spell "雾凇, schema rebuilt" momonga_ice sih-是+似乎 zuh-主+组合 hoa-好
)
(
  cd "$work/new/new-base-run"
  patch=user/wanxiang.custom.yaml algebra=user/wanxiang_algebra.yaml
  cp "$patch" "$patch.new"
  # V2-W5-1: 万象's own full-pinyin rules read swapped letters even with 拼音容错 off, so
  # 「sih 似乎」 and 「zuh 组合」 gave shi and zhu there too. Off, Momonga leaves them out.
  spell "万象, 拼音容错 off (new install)" wanxiang 'sih^似乎-是' 'zuh^组合-主' hoa-好 nihap-你好 'nihao^你好' 'zhongguo^中国'
  "$work/fuzzy" apply wanxiang "$patch" correction algebra="$algebra"
  touch -t 203001010001 "$patch"
  spell "万象, 拼音容错 on: upstream's rules" wanxiang nihap+你好 'hoa^好' 'sih^是' zuh+主
  "$work/fuzzy" apply wanxiang "$patch" pairs=z,r algebra="$algebra"
  touch -t 203001010002 "$patch"
  spell "万象, 拼音容错 off with z ↔ zh and r ↔ l" wanxiang nihap-你好 hoa-好 'sih^似乎' zongguo+中国 len+人
  # Earlier versions have upstream's rules with 拼音容错 off. Momonga writes its own at its first
  # start, and after an update for the rules it brings. 1.4.1's translator/enable_correction:
  # true means 拼音容错 is on, which keeps upstream's rules.
  grep -vxF -e "$fix" "$patch.new" > "$patch"
  touch -t 203001010003 "$patch"
  spell "万象, from an earlier version" wanxiang 'hoa^好' 'sih^是' zuh+主 nihap-你好
  "$work/fuzzy" recompose "$patch" "$algebra"
  cmp "$patch" "$patch.new"
  { grep -vxF -e "$fix" "$patch.new"; echo '  translator/enable_correction: true'; } > "$patch"
  cp "$patch" "$patch.on"
  "$work/fuzzy" recompose "$patch" "$algebra"
  cmp "$patch" "$patch.on"
  # A release whose typo rules Momonga doesn't know keeps upstream's rules. 拼音容错 then only
  # switches 万象's own correction.
  cp "$algebra" "$algebra.new"
  grep -vF -e 'derive/([tl])eng$/$1en/' "$algebra.new" > "$algebra"
  cp "$patch.new" "$patch"
  "$work/fuzzy" recompose "$patch" "$algebra"
  ! grep -q 'speller/algebra:' "$patch"
  touch -t 203001010004 "$patch" "$algebra"
  spell "万象, other typo rules" wanxiang hoa+好 nihap-你好
  mv "$algebra.new" "$algebra"
  "$work/fuzzy" recompose "$patch" "$algebra"
  cmp "$patch" "$patch.new"
  touch -t 203001010005 "$patch" "$algebra"
  spell "万象, 拼音容错 off again" wanxiang hoa-好 nihap-你好 'sih^似乎-是'
)

# V2-E1-1: with 拼音容错 on, a reading guessed from a neighbouring key counted for too much.
# One pick of 看点 was enough for kanduan to give 看点 instead of 砍断, zgr gave zgrep, and
# with 长句增强 jitituchenghongse gave 具体日程红色. The bundled librime's penalty for a
# guessed key is 100 times stricter. 长句增强's language model picks among the typed readings
# only (V2-N3-2), so the guess stays off the page. Picking a word teaches the user dictionary,
# so these run in copies.
(
  cd "$work/new"
  cp -Rp new-base-run correction-run
  mkdir with-model-run with-model-run/log
  ln -s "$frameworks/../SharedSupport" with-model-run/shared
  mv with-model with-model-run/user
  for run in correction-run with-model-run; do
    "$work/fuzzy" apply wanxiang "$run/user/wanxiang.custom.yaml" correction algebra="$run/user/wanxiang_algebra.yaml"
    touch -t 203001010100 "$run/user/wanxiang.custom.yaml"
  done
  (cd correction-run && spell "万象, 拼音容错 on, 看点 picked three times" wanxiang 'kanduan^砍断+看点' \
    'kandian>看点' 'kandian>看点' 'kandian>看点' 'kanduan^砍断+看点' nihap+你好 'zgr^中国人')
  (cd with-model-run && spell "万象 with 长句增强, 拼音容错 on" wanxiang 'jitituchenghongse-具体日程红色' 'zgr^中国人')
)

# V2.1-ICE-7: switching 万象 ⇄ 雾凇 with 长句增强 on, as from either 词库's row. In a new install of
# 万象, 长句增强 is turned on from its row; 雾凇 then installs into that folder and gets its lines
# there, the model being there. After every switch each 词库's file has one copy of the lines, the
# table only in 雾凇's and Momonga's own filter once in 万象's, and the 词库 in use builds with the
# model's filter first, keeps a new install's settings, and types with the model running.
if [[ -d "$work/new/with-model-run/user/lm_rerank" ]]; then
  (
    cd "$work/new"
    model_on
    cp -Rpc new-base-run switch-run
    rm -rf switch-run/log && mkdir switch-run/log
    [[ -d switch-run/user/lm_rerank ]] ||
      MOMONGA_TEST_ASSETS="$assets" bash "$prepare" "$work/steps" "on:$work/new/switch-run/user" >/dev/null
    stamp=0
    for target in ice wanxiang ice wanxiang ice; do
      MOMONGA_TEST_ASSETS="$assets" bash "$prepare" "$work/steps" "$target:$work/new/switch-run/user" >/dev/null
      touch -t "$(printf '2030010600%02d' $stamp)" switch-run/user/default.custom.yaml
      stamp=$((stamp + 1))
      schema=momonga_ice first="lm_rerank_filter lua_filter@*momonga_filter simplifier@emoji "
      [[ $target == ice ]] || { schema=wanxiang first="lm_rerank_filter lua_filter@*momonga_filter lua_filter@*wanxiang."; }
      (cd switch-run && "$work/defaults" "$schema") >/dev/null 2>"$work/log/defaults" || { cat "$work/log/defaults" >&2; exit 1; }
      got="$(schema_filters "switch-run/user/build/$schema.schema.yaml")"
      [[ "$got" == "$first"* ]] || { echo "Switched to $schema: $got" >&2; exit 1; }
      rm -f switch-run/user/lm_rerank/status
      (cd switch-run && spell "Switched to $schema with 长句增强" "$schema" 'nihao^你好' 'zhongguo+中国' \
        'jintiantianqihenhao+今天天气很好')
      [[ "$(head -1 switch-run/user/lm_rerank/status 2>/dev/null)" == "running cpu" ]] ||
        { echo "Switched to $schema: the model didn't run" >&2; exit 1; }
      for file in wanxiang momonga_ice; do
        patch="switch-run/user/$file.custom.yaml" table=1
        [[ $file == momonga_ice ]] || table=0
        [[ "$(grep -c lm_rerank_filter "$patch") $(grep -c lm_rerank/model "$patch") $(grep -c lm_rerank/characters "$patch")" == "1 1 $table" ]] ||
          { echo "Switched to $schema: $file.custom.yaml" >&2; cat "$patch" >&2; exit 1; }
      done
      [[ "$(grep -cxF -e "$capitals" switch-run/user/wanxiang.custom.yaml)" == 1 ]]
    done
    if grep -rs "error creating" switch-run/log; then echo "A component didn't load" >&2; exit 1; fi
    echo "万象 ⇄ 雾凇 with 长句增强: 5 switches, one copy of the lines in each file, the model's filter first, typing with the model"
    rm -rf switch-run
  )
fi

# V2-E1-2: two or more capitals gave English words that start with them: EA offered EAR, EAT
# and EACH but not EA, Space committed EAR, and jiaogeiEA could give 交给ear. What was typed
# now comes first, once; lower case and Unicode codes stay as they were.
# V2.1-EN-1: so do letters with any capital, where a longer word or other capitals came first:
# iPhone gave iPhone Duo and not iPhone, iOS gave iOS版, Vision gave vision.
# The built-in pinyin commits capitals as typed by itself. 万象 puts a space between English
# words committed one after another, so the sentence goes first.
(
  cd "$work/new"
  (cd new-base-run && spell "万象, capitals" wanxiang 'jiaogeiEA~交给EA' 'EA^EA~EA' 'HR^HR' 'VR^VR' \
    'AI^AI#AI' 'CEO^CEO#CEO' 'ea^鄂A' 'Ea^Ea' 'U4E00^一' \
    'iPhone^iPhone~iPhone' 'iPad^iPad' 'iOS^iOS' 'macOS^macOS' 'Vision^Vision' 'iphone^iPhone' 'niA-niA')
  (cd new-ice-run && spell "雾凇, capitals" momonga_ice 'jiaogeiEA~交给EA' 'EA^EA~EA' 'HR^HR#HR' 'VR^VR' \
    'AI^AI#AI' 'CEO^CEO#CEO' 'ea^ear' 'Ea^Ea' 'iPhone^iPhone~iPhone' 'iOS^iOS' 'Vision^Vision')
  (cd ice-with-model-run && model_on && spell "雾凇 with 长句增强, capitals" momonga_ice 'jiaogeiEA~交给EA' 'EA^EA~EA' \
    'HR^HR#HR' 'VR^VR' 'AI^AI#AI' 'CEO^CEO#CEO' 'ea^ear' 'Ea^Ea' 'iPhone^iPhone~iPhone' 'iOS^iOS' 'Vision^Vision')
  (cd new-bundled-run && spell "Built-in pinyin, capitals" luna_pinyin_simp 'jiaogeiEA~交给EA' 'EA~EA' 'AI~AI' 'ea^额啊')
)

# V2-E1-3: after Control-Shift-Delete a word 万象 had learned came first again with 长句增强,
# put together from pieces learned along with it, and 万象's auto_phrase also deleted the word
# that came first next. With 繁体字 on, the deleted word came first all the same. Forget.swift
# deletes as the input method does, in copies.
(
  cd "$work/new"
  forget() {
    echo "$1"
    rm -rf forget-run
    cp -Rp "$2" forget-run
    if [[ -f forget-run/user/momonga_ice.custom.yaml.new ]]; then
      mv forget-run/user/momonga_ice.custom.yaml.new forget-run/user/momonga_ice.custom.yaml
      touch -t 203001020000 forget-run/user/momonga_ice.custom.yaml
    fi
    (cd forget-run && "$work/forget" "${@:3}") 2>"$work/log/forget" || { cat "$work/log/forget" >&2; exit 1; }
  }
  forget "万象, delete a learned word" new-base-run wanxiang
  forget "万象 with 繁体字, delete a learned word" new-base-run wanxiang traditional
  forget "万象 with 长句增强, delete a learned word" with-model-run wanxiang
  forget "万象 with 长句增强 and 繁体字, delete a learned word" with-model-run wanxiang traditional
  forget "雾凇, delete a learned word" new-ice-run momonga_ice
  forget "雾凇 with 繁体字, delete a learned word" new-ice-run momonga_ice traditional
  (model_on; forget "雾凇 with 长句增强, delete a learned word" ice-with-model-run momonga_ice)
  (model_on; forget "雾凇 with 长句增强 and 繁体字, delete a learned word" ice-with-model-run momonga_ice traditional)
  rm -rf forget-run
)

# V2-L1-1: the companion's list of learned words: listed, deleted, 50,000 more entries timed.
# Each 词库, 长句增强, and 小鹤双拼, whose keys differ from the codes the list holds.
(
  cd "$work/new"
  learned() {
    echo "$1"
    rm -rf "learned-$2"
    cp -Rp "$2" "learned-$2"
    [[ -z "${layout:-}" ]] || "$work/fuzzy" apply "$target" "learned-$2/user/$3.custom.yaml" \
      algebra="learned-$2/user/wanxiang_algebra.yaml" layout="$layout"
    (cd "learned-$2" && "$work/learned" "$3" "${@:4}") 2>"$work/log/learned" || { cat "$work/log/learned" >&2; exit 1; }
    rm -rf "learned-$2"
  }
  learned "万象, learned words" new-base-run wanxiang wanxiang
  learned "万象 with 长句增强, learned words" with-model-run wanxiang wanxiang
  learned "雾凇, learned words" new-ice-run momonga_ice momonga_ice
  (model_on; learned "雾凇 with 长句增强, learned words" ice-with-model-run momonga_ice momonga_ice)
  learned "Built-in pinyin, learned words" new-bundled-run luna_pinyin_simp luna_pinyin
  layout=flypy target=wanxiang learned "万象 in 小鹤双拼, learned words" new-base-run wanxiang wanxiang yigvvgtu uiyj
  [[ -f new-ice-run/user/momonga_ice.custom.yaml ]] || echo 'patch:' > new-ice-run/user/momonga_ice.custom.yaml
  layout=flypy target=ice learned "雾凇 in 小鹤双拼, learned words" new-ice-run momonga_ice momonga_ice yigvvgtu uiyj
)

# 拼音方式: each 双拼 layout in both real 词库, with the rules Momonga writes, and 繁体字.
# 模糊拼音 works on full pinyin before a layout's own rules, so it holds in every layout.
# 雾凇 shows full pinyin while typing; 万象 shows the keys, as upstream does.
layouts="flypy ziranma mspy sogou abc ziguang jiajia"
# The keys for 你好, 中国, 小飞鼠 and 明天.
keys() {
  case "$1" in
    flypy) echo "小鹤 nihc vsgo xnfwuu mktm" ;;
    ziranma) echo "自然码 nihk vsgo xcfzuu mytm" ;;
    mspy) echo "微软 nihk vsgo xcfzuu m;tm" ;;
    sogou) echo "搜狗 nihk vsgo xcfzuu m;tm" ;;
    abc) echo "智能ABC nihk asgo xzfqvu mytw" ;;
    ziguang) echo "紫光 nihq uhgo xbfkiu m;tf" ;;
    jiajia) echo "拼音加加 nihd vygo xkfwiu mqtj" ;;
  esac
}
for scheme in momonga_ice:ice:new-ice:雾凇 wanxiang:wanxiang:new-base:万象 momonga_ice:ice:ice-with-model:雾凇+长句增强; do
  IFS=: read -r schema target root name <<< "$scheme"
  (
    cd "$work/new/$root-run"
    # V2.1-ICE-6: with 长句增强 too, its lines kept by every choice.
    [[ $root != ice-with-model ]] || model_on
    patch="user/$schema.custom.yaml" algebra=user/wanxiang_algebra.yaml
    # The choices Momonga writes, then any extra line.
    apply() {
      cp "$patch.new" "$patch"
      "$work/fuzzy" apply "$target" "$patch" algebra="$algebra" "$@"
      [[ -z "${extra:-}" ]] || echo "$extra" >> "$patch"
      [[ $root != ice-with-model || "$(grep -c -e lm_rerank_filter -e lm_rerank/model -e lm_rerank/characters "$patch")" == 3 ]] || { echo "长句增强's lines: $*" >&2; cat "$patch" >&2; exit 1; }
      touch -t "$(printf '2030010200%02d' "$stamp")" "$patch"
      stamp=$((stamp + 1))
    }
    stamp=0
    printf '小飞鼠\txiao fei shu\t1000\n' >> user/personal.dict.yaml
    for layout in $layouts; do
      read -r title nihao zhongguo xiaofeishu mingtian <<< "$(keys "$layout")"
      checks=("$nihao+你好" "$zhongguo+中国" "$xiaofeishu+小飞鼠" "$mingtian+明天" EA^EA 'AI^AI#AI')
      [[ "$target" == wanxiang ]] || checks[0]="$nihao+你好=ni hao"
      [[ "$layout" != flypy ]] || checks+=(zsgo-中国 lf-人 nihx-你好)
      # In 双拼 v is a key, so 雾凇's v symbols give way to it: ve types 这, not ē.
      [[ "$layout" != flypy || "$target" == wanxiang ]] || checks+=(ve^这)
      apply layout="$layout"
      spell "$name, $title" "$schema" "${checks[@]}"
    done
    apply layout=flypy pairs=z,r
    spell "$name, 小鹤 with z ↔ zh and r ↔ l" "$schema" zsgo+中国 lf+人 nihc+你好
    apply layout=mspy pairs=z,r
    spell "$name, 微软 with z ↔ zh and r ↔ l" "$schema" zsgo+中国 lf+人 'm;tm+明天'
    # The semicolon types a key, also when Chinese uses English punctuation.
    for layout in mspy sogou ziguang; do
      read -r title nihao zhongguo xiaofeishu mingtian <<< "$(keys "$layout")"
      extra='  switches/@1/reset: 1' apply layout="$layout"
      spell "$name, $title with English punctuation" "$schema" "$mingtian+明天" "$nihao+你好"
    done
    if [[ "$target" == wanxiang ]]; then
      # 万象's 拼音容错 also takes nearby keys in 双拼.
      apply layout=flypy correction
      spell "$name, 小鹤 with 拼音容错" "$schema" nihx+你好 nihc+你好
      # 万象 shows emoji only for words that stay the same in traditional characters.
      traditional=(zhongguo+中國-🇨🇳 nihao+你好+👋)
    else
      traditional=(zhongguo+中國+🇨🇳)
    fi
    apply traditional
    spell "$name, 繁体字" "$schema" "${traditional[@]}" xiaofeishu+小飛鼠 EA^EA
    apply layout=flypy traditional
    spell "$name, 繁体字 in 小鹤" "$schema" vsgo+中國 xnfwuu+小飛鼠 EA^EA
  )
done

# V2-W18-7: 全角字符 and 中文时使用英文标点 in each real 词库, in Chinese and in English: first
# as a new install has them, then with the keys Momonga writes for both.
for root in new-base:wanxiang:wanxiang new-ice:momonga_ice:ice new-bundled:luna_pinyin_simp:bundled; do
  IFS=: read -r dir schema target <<< "$root"
  (
    cd "$work/new/$dir-run"
    patch="user/$schema.custom.yaml"
    [[ -f "$patch" ]] || echo 'patch:' > "$patch"
    [[ -f "$patch.new" ]] || cp "$patch" "$patch.new"
    shape() {
      echo "$1"
      "$work/shape" "${@:2}" 2>"$work/log/shape" || { cat "$work/log/shape" >&2; exit 1; }
    }
    cp "$patch.new" "$patch"
    touch -t 203001030000 "$patch"
    shape "全角字符: $schema, new install" "$schema" 00 all
    "$work/fuzzy" apply "$target" "$patch" punct fullshape
    touch -t 203001030001 "$patch"
    shape "全角字符: $schema, 英文标点 and 全角 on" "$schema" 11
  )
done
cd "$work"
printf 'config_version: "1"\nschema_list: [{schema: wanxiang}]\n' > shared/default.yaml
printf '%s\n' '---' 'name: personal' 'version: "1"' '...' > user/personal.dict.yaml
printf '小飞鼠\txiao fei shu\t1000\n' >> user/personal.dict.yaml

make_scheme() {
  cat > "user/$1.schema.yaml" <<YAML
schema:
  schema_id: $1
  name: $1
  version: "1"
switches:
  - {name: ascii_mode}
  - {name: ascii_punct, reset: 0}
engine:
  processors: [speller, selector, navigator, express_editor]
  segmentors: [abc_segmentor, fallback_segmentor]
  translators: [script_translator]
speller:
  alphabet: abcdefghijklmnopqrstuvwxyz
  algebra: ["derive/^wan$/wuan/"]
translator:
  dictionary: $1
  enable_user_dict: false
  enable_sentence: false
  enable_completion: false
YAML
  printf '%s\n' '---' "name: $1" 'version: "1"' 'import_tables: [personal]' '...' > "user/$1.dict.yaml"
  printf '%s\twan xiang\t1000\n' "$2" >> "user/$1.dict.yaml"
  printf '中国\tzhong guo\t1000\n吃饭\tchi fan\t1000\n上升\tshang sheng\t1000\n你好\tni hao\t1000\n森林\tsen lin\t1000\n' >> "user/$1.dict.yaml"
  printf '人\tren\t1000\n' >> "user/$1.dict.yaml"
}

# Different words for the same input expose stale dictionaries after switching.
make_scheme wanxiang 万象
make_scheme momonga_ice 万向
printf '开心\tkai xin\t1000\n红心\thong xin\t1000\n程序员\tcheng xu yuan\t1000\n一\tyi\t1000\n' >> user/momonga_ice.dict.yaml
printf 'grammar:\n  language: wanxiang-lts-zh-hans\n' >> user/wanxiang.schema.yaml
printf 'patch:\n  grammar/language: null\n' > user/wanxiang.custom.yaml

check() {
  echo "librime $1 $2"
  ./schemes "$@" 2>log/stderr || { cat log/stderr >&2; exit 1; }
}

switch_scheme() {
  printf 'patch:\n  schema_list: [{schema: %s}]  # Momonga\n' "$1" > user/default.custom.yaml
  # librime records configuration timestamps in whole seconds.
  touch -t "$3" user/default.custom.yaml
  check deploy "$1" "$2"
  check restart "$1" "$2"
}

check deploy wanxiang 万象
switch_scheme momonga_ice 万向 202501010001
switch_scheme wanxiang 万象 202501010002

# V2-T5-2: Momonga saves while the input method is not running. Its startup
# check must deploy the newer file without an explicit deployment request.
# librime only looks for files newer than its last build, so use a later time.
printf 'patch:\n  schema_list: [{schema: momonga_ice}]  # Momonga\n' > user/default.custom.yaml
touch -t "$(date -v+2M +%Y%m%d%H%M)" user/default.custom.yaml
check launch momonga_ice 万向
check restart momonga_ice 万向
switch_scheme wanxiang 万象 202501010004

# Exercise the compiled prism, not only the YAML or a regex simulation.
for scheme in wanxiang momonga_ice; do
  if [[ "$scheme" == wanxiang ]]; then word=万象; else word=万向; fi
  patch="user/$scheme.custom.yaml"
  [[ -f "$patch" ]] || echo 'patch:' > "$patch"
  cp "$patch" "$patch.clean"
  echo '  switches/@1/reset: 1' >> "$patch"
  ./fuzzy >> "$patch"
  touch -t 202501010005 "$patch"
  export CHECK_FUZZY=on
  switch_scheme "$scheme" "$word" 202501010005
  mv "$patch.clean" "$patch"
  touch -t 202501010006 "$patch"
  export CHECK_FUZZY=off
  switch_scheme "$scheme" "$word" 202501010006
done
unset CHECK_FUZZY

# A small offline OpenCC dictionary exercises the same simplifier and switch
# positions as Rime Ice. Keep the Chinese entry alongside each emoji.
mkdir -p user/opencc
cat > user/opencc/momonga_ice_emoji.json <<'JSON'
{
  "name": "Emoji",
  "segmentation": {"type":"mmseg","dict":{"type":"text","file":"momonga_ice_emoji.txt"}},
  "conversion_chain": [{"dict":{"type":"text","file":"momonga_ice_emoji.txt"}}]
}
JSON
printf '开心\t开心 😄\n红心\t红心 ❤️\n程序员\t程序员 👨‍💻 👩‍💻\n中国\t中国 🇨🇳\n一\t一 1️⃣\n' > user/opencc/momonga_ice_emoji.txt
patch=user/momonga_ice.custom.yaml
cat > "$patch.base" <<'YAML'
patch:
  switches/+:
    - {name: traditionalization}
    - {name: emoji, reset: 1}
  engine/processors: [speller, punctuator, selector, navigator, express_editor]
  engine/segmentors: [abc_segmentor, punct_segmentor, fallback_segmentor]
  engine/translators: [punct_translator, script_translator]
  engine/filters: [simplifier@emoji, uniquifier]
  emoji: {option_name: emoji, opencc_config: momonga_ice_emoji.json}
  punctuator/half_shape: {",": {commit: "，"}}
  menu/page_size: 2
YAML

# Each pair is (emoji, ascii_punct). Verify defaults, disable, then re-enable.
stamp=10
for options in default 00 01 11 10; do
  cp "$patch.base" "$patch"
  if [[ "$options" == default ]]; then
    export CHECK_EMOJI=10
  else
    export CHECK_EMOJI="$options"
    printf '  switches/@3/reset: %s\n  switches/@1/reset: %s\n' "${options:0:1}" "${options:1:1}" >> "$patch"
  fi
  echo "Rime Ice (emoji, ascii_punct) $options"
  touch -t "2025010100$stamp" "$patch"
  switch_scheme momonga_ice 万向 "2025010100$stamp"
  stamp=$((stamp + 1))
done
