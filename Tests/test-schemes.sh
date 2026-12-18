#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
frameworks="$(cd "${MOMONGA_STAGE:-dist/stage}/Momonga.app/Contents/Frameworks" && pwd -P)"
work="$(mktemp -d /private/tmp/momonga-schemes.XXXXXXXX)"
trap 'rm -rf "$work"' EXIT
mkdir -p "$work"/{shared,user,log,home,tmp}
export HOME="$work/home" CFFIXED_USER_HOME="$work/home" TMPDIR="$work/tmp/"
clang -Wall -Wextra -Werror -I MomongaIME/include Tests/Dictionary/schemes.c \
  "$frameworks/librime.1.dylib" -Xlinker -rpath -Xlinker "$frameworks" -o "$work/schemes"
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
engine:
  processors: [speller, selector, navigator, express_editor]
  segmentors: [abc_segmentor, fallback_segmentor]
  translators: [script_translator]
speller:
  alphabet: abcdefghijklmnopqrstuvwxyz
translator:
  dictionary: $1
  enable_user_dict: false
  enable_sentence: false
  enable_completion: false
YAML
  printf '%s\n' '---' "name: $1" 'version: "1"' 'import_tables: [personal]' '...' > "user/$1.dict.yaml"
  printf '%s\twan xiang\t1000\n' "$2" >> "user/$1.dict.yaml"
}

# Different words for the same input expose stale dictionaries after switching.
make_scheme wanxiang 万象
make_scheme momonga_ice 万向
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
