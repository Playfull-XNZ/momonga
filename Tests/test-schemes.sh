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
MOMONGA_TEST_ASSETS="$assets" bash Tests/Dictionary/prepare-pinyin.sh "$work/new" new-base new-ice new-bundled
assets="$(cd "$assets" && pwd -P)"
export HOME="$work/home" CFFIXED_USER_HOME="$work/home" TMPDIR="$work/tmp/"
for probe in schemes defaults spelling; do
  clang -Wall -Wextra -Werror -I MomongaIME/include "Tests/Dictionary/$probe.c" \
    "$frameworks/librime.1.dylib" -Xlinker -rpath -Xlinker "$frameworks" -o "$work/$probe"
done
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
)

# 拼音容错 and 模糊音 in the real 词库, with the rules Momonga writes. Each change gets its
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
  patch=user/wanxiang.custom.yaml
  cp "$patch" "$patch.new"
  # 万象's own spelling takes some swapped letters, such as hoa, with or without 拼音容错.
  spell "万象, 拼音容错 off (new install)" wanxiang nihap-你好 hoa+好 sih zuh
  { cat "$patch.new"; echo '  translator/enable_correction: true'; } > "$patch"
  touch -t 203001010001 "$patch"
  spell "万象, 拼音容错 on" wanxiang nihap+你好 hoa+好 sih zuh
  cp "$patch.new" "$patch"
  touch -t 203001010002 "$patch"
  spell "万象, 拼音容错 off again" wanxiang nihap-你好
)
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
