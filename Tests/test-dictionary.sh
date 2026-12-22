#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
work="$(mktemp -d /private/tmp/momonga-dictionary.XXXXXXXX)"
trap 'rm -rf "$work"' EXIT
frameworks="${MOMONGA_STAGE:-dist/stage}/Momonga.app/Contents/Frameworks"
[[ -f "$frameworks/librime.1.dylib" ]] || { echo "Build the input method first." >&2; exit 1; }
frameworks="$(cd "$frameworks" && pwd)"
# MOMONGA_TEST_LM=1: 长句增强's language model filter goes in front, with the model the schemes
# suite caches when it runs with MOMONGA_TEST_LM=1.
lm="${MOMONGA_TEST_LM:+${MOMONGA_TEST_ASSETS:-$HOME/Library/Caches/app.momonga.tests/pinyin}/gpt2.gguf}"
[[ -z "$lm" || -f "$lm" ]] || { echo "No cached language model: run the schemes suite with MOMONGA_TEST_LM=1." >&2; exit 1; }
mkdir -p "$work"/{shared,user/dicts,prebuilt,build,log,tmp,home}
clang -Wall -Wextra -Werror -I MomongaIME/include Tests/Dictionary/probe.c \
  "$frameworks/librime.1.dylib" -Xlinker -rpath -Xlinker "$frameworks" -o "$work/probe"
if [[ $# -eq 1 ]]; then
  cp "$1/added.dict.yaml" "$work/added"
  cp "$1/removed.dict.yaml" "$work/removed"
  cp "$1/integrated.dict.yaml" "$work/user/wanxiang.dict.yaml"
else
  printf '%s\n' '---' 'name: wanxiang' 'import_tables:' '  - personal' '  - dicts/zi' '...' > "$work/user/wanxiang.dict.yaml"
  printf '%s\n' '---' 'name: personal' 'version: "1"' 'sort: by_weight' '...' > "$work/removed"
  cp "$work/removed" "$work/added"
  printf '蓝汀测试\tlan ting ce shi\t1000\n' >> "$work/added"
  printf '小飞鼠\txiao fei shu\t1000\nMomonga\tmomonga\t1000\n' >> "$work/added"
fi
cd "$work"
if ! grep -q '^version:' user/wanxiang.dict.yaml; then
  sed -i '' '/^name: wanxiang$/a\
version: "1.0"
' user/wanxiang.dict.yaml
fi
export HOME="$work/home" CFFIXED_USER_HOME="$work/home" TMPDIR="$work/tmp/"
cat > shared/default.yaml <<'YAML'
config_version: "1.0"
schema_list:
  - schema: wanxiang
YAML
cat > shared/wanxiang.schema.yaml <<'YAML'
schema:
  schema_id: wanxiang
  name: Test Pinyin
  version: "1.0"
engine:
  processors:
    - speller
    - selector
    - navigator
    - express_editor
  segmentors:
    - abc_segmentor
    - fallback_segmentor
  translators:
    - script_translator
speller:
  alphabet: abcdefghijklmnopqrstuvwxyz
translator:
  dictionary: wanxiang
  enable_user_dict: false
  enable_sentence: false
  enable_completion: false
YAML
if [[ -n "$lm" ]]; then
  printf 'patch:\n  engine/filters: [lm_rerank_filter]\n  lm_rerank/model: "%s"\n' "$lm" > user/wanxiang.custom.yaml
fi
printf '%s\n' '---' 'name: zi' 'version: "1"' 'sort: by_weight' '...' > user/dicts/zi.dict.yaml
printf '兰亭测试\tlan ting ce shi\t100\n' >> user/dicts/zi.dict.yaml
printf '小飞书\txiao fei shu\t100\nMomongaTest\tmomonga\t100\n' >> user/dicts/zi.dict.yaml
check() {
  echo "librime $1 $2"
  ./probe "$1" "$2" 2>log/stderr || {
    cat log/stderr >&2
    grep -h "^[WE]" log/* 2>/dev/null | sort -u >&2 || true
    exit 1
  }
}
cp removed user/personal.dict.yaml
check deploy absent
cp added user/personal.dict.yaml
check deploy present
check restart present
cp removed user/personal.dict.yaml
check deploy absent
check restart absent
if [[ -n "$lm" ]]; then
  # librime logs an error when it can't create a component.
  if grep -rs lm_rerank_filter log; then echo "The filter didn't load" >&2; exit 1; fi
  echo "With 长句增强's language model filter"
fi
