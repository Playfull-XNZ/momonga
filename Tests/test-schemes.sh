#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
frameworks="$(cd "${MOMONGA_STAGE:-dist/stage}/Momonga.app/Contents/Frameworks" && pwd -P)"
work="$(mktemp -d /private/tmp/momonga-schemes.XXXXXXXX)"
trap 'rm -rf "$work"' EXIT
mkdir -p "$work"/{shared,user,log,home,tmp}
# New installs with the real pinned schemes, set up by Momonga's own code from the
# cached assets the continuous-input suite uses.
MOMONGA_TEST_ASSETS="${MOMONGA_TEST_ASSETS:-$HOME/Library/Caches/app.momonga.tests/pinyin}" \
  bash Tests/Dictionary/prepare-pinyin.sh "$work/new" new-base new-ice new-bundled
export HOME="$work/home" CFFIXED_USER_HOME="$work/home" TMPDIR="$work/tmp/"
for probe in schemes defaults; do
  clang -Wall -Wextra -Werror -I MomongaIME/include "Tests/Dictionary/$probe.c" \
    "$frameworks/librime.1.dylib" -Xlinker -rpath -Xlinker "$frameworks" -o "$work/$probe"
done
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
swiftc -parse-as-library Momonga/Sources/FuzzyPinyin.swift Tests/Dictionary/FuzzyRules.swift -o "$work/fuzzy"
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
