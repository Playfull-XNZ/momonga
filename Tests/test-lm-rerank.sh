#!/usr/bin/env bash
# 长句增强's language model filter (MomongaIME/lm-rerank) with the real model, on a small dictionary
# whose sentences are known: what may move, what never moves, guessed readings, the time budget,
# the text before the cursor, loading in the background, sitting out on a busy Mac, Momonga's own
# filter behind it, the sentence the model writes itself, the 个人词典, the model's memory a minute
# after the filter, which form of the model runs, and a missing or damaged model. On the CPU's form;
# MOMONGA_TEST_NEURAL_ENGINE=1 runs the checks on Core ML's, which needs it in the test assets.
set -euo pipefail
cd "$(dirname "$0")/.."
frameworks="$(cd "${MOMONGA_STAGE:-dist/stage}/Momonga.app/Contents/Frameworks" && pwd -P)"
plugin="$frameworks/rime-plugins/librime-lm-rerank.dylib"
if [[ "$(lipo -archs "$frameworks/librime.1.dylib")" != arm64 ]]; then
  # V2-N3: Intel keeps 长句增强 as it was, without the plugin.
  [[ ! -e "$plugin" ]] || { echo "The Intel runtime has the language model filter" >&2; exit 1; }
  echo "Intel: no language model filter"
  exit 0
fi
[[ -f "$plugin" ]] || { echo "No $plugin" >&2; exit 1; }
assets="${MOMONGA_TEST_ASSETS:-$HOME/Library/Caches/app.momonga.tests/pinyin}"
mkdir -p "$assets"
model="$assets/gpt2.gguf"
model_sha=b72e0c8728e05454677373c700aba7860c8595c589d73b39683e3de2671708e3
if [[ ! -f "$model" ]]; then
  echo "Downloading gpt2.gguf (116 MB)"
  curl -q -fsSL --proto '=https' --proto-redir '=https' --retry 3 --max-filesize 116198144 \
    -o "$model.part" https://github.com/nova-ime/nova-model/releases/download/v1/gpt2.gguf
  mv "$model.part" "$model"
fi
[[ "$(shasum -a 256 "$model" | cut -d ' ' -f1)" == "$model_sha" ]] || { echo "Invalid $model" >&2; exit 1; }
work="$(mktemp -d /private/tmp/momonga-lm-rerank.XXXXXXXX)"
trap 'rm -rf "$work"' EXIT
mkdir -p "$work"/{home,tmp,models}
export HOME="$work/home" CFFIXED_USER_HOME="$work/home" TMPDIR="$work/tmp/"
clang -Wall -Wextra -Werror -I MomongaIME/include Tests/Dictionary/rerank.c \
  "$frameworks/librime.1.dylib" -Xlinker -rpath -Xlinker "$frameworks" -o "$work/rerank"
# The model's two forms, each in a folder of its own as the app keeps one: the gguf, and Core ML's
# (gpt2_ane.mlmodelc and gpt2_ane_aux.bin) from the test assets, unpacked or in the app's archive.
# Copies, as the plugin writes its status next to the model; the plugin checks every file.
cp -c "$model" "$work/models/cpu.gguf" 2>/dev/null || cp "$model" "$work/models/cpu.gguf"
mkdir -p "$work/models/cpu" "$work/models/ane"
mv "$work/models/cpu.gguf" "$work/models/cpu/gpt2.gguf"
if [[ -d "$assets/gpt2_ane.mlmodelc" && -f "$assets/gpt2_ane_aux.bin" ]]; then
  cp -cR "$assets/gpt2_ane.mlmodelc" "$assets/gpt2_ane_aux.bin" "$work/models/ane/" 2>/dev/null ||
    cp -R "$assets/gpt2_ane.mlmodelc" "$assets/gpt2_ane_aux.bin" "$work/models/ane/"
elif [[ -f "$assets/gpt2-ane-v1.zip" ]]; then
  tar -xf "$assets/gpt2-ane-v1.zip" -C "$work/models/ane"
fi
neural=""
[[ ! -f "$work/models/ane/gpt2_ane_aux.bin" ]] || neural=1
ane="${MOMONGA_TEST_NEURAL_ENGINE:+1}"
[[ -z "$ane" || -n "$neural" ]] || { echo "No gpt2_ane.mlmodelc and gpt2_ane_aux.bin in $assets" >&2; exit 1; }
model="$work/models/cpu/gpt2.gguf"
[[ -z "$ane" ]] || model="$work/models/ane/gpt2.gguf"

# Each word's weight decides librime's own order. 金田 and 田七 outweigh 今天 and 天气, so librime puts
# 金田田七很好 first; GPT-2 prefers 今天天气很好. "jing tian" reads 经天; the correction rule lets
# "jing" stand for "jin" too, as 拼音容错 does, which makes 金田 and 今天 guesses there. For "shi shi"
# the text before decides: 实施 after 政策, 时事 after 新闻.
dictionary() {
  printf '%s\n' '---' 'name: lmtest' 'version: "1"' 'sort: by_weight' '...'
  printf '%s\t%s\t%s\n' 今天 'jin tian' 100 金田 'jin tian' 1000 天气 'tian qi' 100 田七 'tian qi' 1000 \
    很好 'hen hao' 1000 经天 'jing tian' 1000 今 jin 10 金 jin 10 经 jing 10 天 tian 10 田 tian 10 \
    气 qi 10 七 qi 10 很 hen 10 好 hao 10 我们 'wo men' 1000 去 qu 1000 学校 'xue xiao' 1000 握 wo 10 \
    门 men 10 区 qu 10 图书馆 'tu shu guan' 1000 图书 'tu shu' 100 A股 'a gu' 1000 事实 'shi shi' 1000 \
    实施 'shi shi' 100 时事 'shi shi' 10 重要 'zhong yao' 1000 中药 'zhong yao' 100 政策 'zheng ce' 1000 \
    新闻 'xin wen' 1000 \
    事 shi 10 实 shi 10 是 shi 10 中 zhong 10 要 yao 10 药 yao 10
}
# A fresh Rime folder: NAME [MODEL [RULE]]. With a model, 长句增强's patch as the app writes it, with
# its report on. max_homophones as 万象 has it; a custom phrase for "jintiantianqi", as the person adds them.
root() {
  local dir="$work/$1" rule="${3:-derive/^jin$/jing/correction}"
  mkdir -p "$dir"/{shared,user,log}
  printf 'config_version: "1"\nschema_list: [{schema: lmtest}]\n' > "$dir/shared/default.yaml"
  cat > "$dir/user/lmtest.schema.yaml" <<YAML
schema: {schema_id: lmtest, name: lmtest, version: "1"}
switches:
  - {name: ascii_mode}
engine:
  processors: [speller, selector, navigator, express_editor]
  segmentors: [abc_segmentor, fallback_segmentor]
  translators: [script_translator, table_translator@custom_phrase]
speller:
  alphabet: abcdefghijklmnopqrstuvwxyz
  algebra: ["$rule"]
translator:
  dictionary: lmtest
  max_homophones: 8
custom_phrase: {dictionary: "", user_dict: custom_phrase, db_class: stabledb, initial_quality: 99}
menu:
  page_size: 10
YAML
  dictionary > "$dir/user/lmtest.dict.yaml"
  printf '好天气\tjintiantianqi\t1\n' > "$dir/user/custom_phrase.txt"
  [[ -n "${2:-}" ]] || return 0
  # The plugin makes 5 sentences of its own for the app; 30 here give it more to choose from on a
  # small dictionary.
  cat > "$dir/user/lmtest.custom.yaml" <<YAML
patch:
  'engine/filters/@before 00': lm_rerank_filter
  lm_rerank/model: $2
  lm_rerank/sentences: 30
  lm_rerank/report: true
YAML
}
# 万象's character table, here a small one, for the folder NAME: the characters of the sentence the
# model writes (C15), and how often each is read so, which a short input of one character counts too.
characters() {
  mkdir -p "$work/$1/user/dicts"
  {
    printf '%s\n' '---' 'name: zi' 'version: "1"' 'sort: by_weight' '...'
    printf '%s\t%s\t%s\n' 今 jīn 100 金 jīn 100 经 jīng 100 天 tiān 100 田 tián 100 气 qì 100 七 qī 100 \
      很 hěn 100 好 hǎo 100 好 hào 10 事 shì 100 实 shí 100 是 shì 100 时 shí 100 施 shī 100 \
      中 zhōng 100 中 zhòng 10 重 zhòng 100 要 yào 100 要 yāo 10 药 yào 100
  } > "$work/$1/user/dicts/zi.dict.yaml"
}
# The probe's lines for these arguments, in the folder NAME. The model loads and reads the
# context on the key path, unless ASYNC is set. It sits out after slow scoring only where a
# check sets LM_RERANK_SLOW_MS: this Mac may be busy.
probe() {
  local name=$1
  shift
  (cd "$work/$name" && export LM_RERANK_SLOW_MS="${LM_RERANK_SLOW_MS:-100000}" &&
    if [[ -n "${ASYNC:-}" ]]; then "$work/rerank" lmtest "$@"; else
    LM_RERANK_SYNC=1 "$work/rerank" lmtest "$@"; fi) 2>"$work/$name/stderr" ||
    { cat "$work/$name/stderr" >&2; exit 1; }
}
# Field 2 (the candidates) or 3 (the filter's report) of the line for INPUT.
menu() { awk -F '\t' -v input="$2" '$1 == input { print $2; exit }' <<< "$1"; }
report() { awk -F '\t' -v input="$2" '$1 == input { print $3; exit }' <<< "$1"; }
expect() {  # WHAT GOT WANTED
  [[ "$2" == "$3" ]] || { printf '%s\n  got:    %s\n  wanted: %s\n' "$1" "$2" "$3" >&2; exit 1; }
}

inputs=(jintiantianqihenhao jintiantianqi womenquxuexiao tushuguan qiqi agutianqi jingtiantianqihenhao)
root today
today="$(probe today "${inputs[@]}")"
root lm "$model"
lm="$(probe lm "${inputs[@]}")"

# What may move: a sentence the model prefers goes first, librime's first right behind it, and
# everything else follows in librime's order. librime's other sentences stay out, as without the model.
first_today="$(menu "$today" jintiantianqihenhao)"
expect "Whole sentences" "$(menu "$lm" jintiantianqihenhao)" "今天天气很好 $first_today"
echo "Moves: 今天天气很好 before 金田田七很好"
# What never moves: the person's own phrase before the sentences, the sentence when the model
# agrees, a word for the whole input (librime then makes no sentences), sentences with other
# characters than Han ones, and a short input (two characters here) with no text before it.
expect "Custom phrase" "$(menu "$lm" jintiantianqi)" "$(menu "$today" jintiantianqi | sed 's/^好天气 /好天气 今天天气 /')"
[[ "$(menu "$today" jintiantianqi)" == 好天气\ 金田田七\ * ]] || { echo "No custom phrase first" >&2; exit 1; }
for input in womenquxuexiao tushuguan qiqi agutianqi; do
  expect "Unchanged: $input" "$(menu "$lm" "$input")" "$(menu "$today" "$input")"
done
[[ "$(report "$lm" womenquxuexiao)" == *" items=4 "* ]] || { echo "Not scored: womenquxuexiao" >&2; exit 1; }
[[ "$(report "$lm" agutianqi)" == *" unscored" ]] || { echo "Scored: agutianqi" >&2; exit 1; }
[[ "$(report "$lm" qiqi)" == *" short no context" ]] || { echo "Scored: qiqi" >&2; exit 1; }
# Every key leaves its own report, so the developer edition never records an older one.
[[ "$(report "$lm" tushuguan)" == *" no choice" ]] || { echo "No report for tushuguan" >&2; exit 1; }
echo "Unchanged: a custom phrase, the model agreeing, a word for the whole input, 气气, A股田七"

# Guessed readings never move up. For "jing…" librime makes 金田… and 今天… as guesses too, and the
# model picks among what was typed. The same rule without the correction tag makes them readings
# like any other, and then 今天天气很好 goes first.
guess="$(menu "$lm" jingtiantianqihenhao)"
[[ "$guess" == 经天* && "$(report "$lm" jingtiantianqihenhao)" == *" guesses=16 "* ]] ||
  { echo "A guessed reading moved up: $guess ($(report "$lm" jingtiantianqihenhao))" >&2; exit 1; }
root plain "$model" 'derive/^jin$/jing/'
plain="$(probe plain jingtiantianqihenhao)"
expect "Without the tag" "$(menu "$plain" jingtiantianqihenhao | cut -d ' ' -f1)" 今天天气很好
echo "Guessed readings stay down: $(cut -d ' ' -f1-2 <<< "$guess")"

# The budget: a batch starts only when it is expected to end within it, and so do the second
# translator's sentences. With none, nothing fits, so only probes run, when nothing has run for a
# second (as before the first request): the second translator, and the first sentence that needs
# nodes, on its own. The next request at once runs neither and keeps librime's order; a second later
# the next sentence runs, and the tree still has the first.
root budget "$model"
budget="$(LM_RERANK_BUDGET_MS=0 probe budget '!jintiantianqihenhao' '!jintiantianqihenhao' '~1100' '!jintiantianqihenhao')"
steps="$(cut -f3 <<< "$budget" | sed -E 's/^ms=[0-9.]+ //' |
  sed -E 's/^items=([0-9]+) done=([0-9]+) .* more=([01]) end=[0-9.]+ next=([0-9.]+) probe=([01]) .*/\2 of \1, more \3, next \4, probe \5/' |
  sed -E 's/next 0\.00,/next none,/; s/next [0-9.]+,/next later,/' | tr '\n' ';')"
expect "Per request" "$steps" "1 of 16, more 1, next later, probe 1;time;2 of 16, more 1, next later, probe 1;"
expect "Meanwhile" "$(sed -n 2p <<< "$budget" | cut -f2)" "$first_today"
echo "Budget: only probes, at most one a second, one sentence each: 1 of 16 sentences, nothing, then 2"

# V2-N3-1: memory stays put. The prefix tree has a fixed number of cells (36 MB when all are used);
# when it is full the old prefixes go (V2-N3-18), and the model runs one batch a key. The prototype ran
# a full tree at once and grew by 90 MB. Long inputs typed without a budget fill the tree.
root memory "$model"
a=jintiantianqihenhao b=womenquxuexiao
fill=()
for input in $a $a$b $b$a $a$a $a$b$a $b$a$b $a$a$a $b$b$a $a$b$b $b$a$a $a$a$b $b$b$b$a $a$a$a$b; do
  fill+=("$input")
done
memory="$(LM_RERANK_BUDGET_MS=100000 probe memory "${fill[@]}")"
nodes=($(sed -n 's/.* nodes=\([0-9]*\) .*/\1/p' <<< "$memory"))
footprints=($(cut -f4 <<< "$memory"))
restart=0
for ((i = 1; i < ${#nodes[@]}; i++)); do (( nodes[i] > nodes[i - 1] || restart )) || restart=$i; done
(( restart > 0 )) || { echo "The prefix tree never filled: ${nodes[*]}" >&2; exit 1; }
most="$(printf '%s\n' "${footprints[@]}" | sort -n | tail -1)"
(( most - footprints[0] <= 50 )) || { echo "Memory grew from ${footprints[0]} to $most MB" >&2; exit 1; }
(( footprints[${#footprints[@]} - 1] - footprints[restart] <= 2 )) ||
  { echo "Memory grew after the tree started over: ${footprints[*]}" >&2; exit 1; }
echo "Memory: ${footprints[0]} MB after the first input, at most $most MB, the tree full after $restart inputs"
# The Neural Engine's first load in a new home compiles the model, which Core ML keeps in
# ~/Library/Caches. That leaves about 100 MB more in the process until macOS needs memory; the loads
# after it, as above, don't. Only noted.
[[ -z "$ane" ]] ||
  echo "First load, while Core ML compiles the model: $(sed -n 1p <<< "$lm" | cut -f4) MB"

# V2-N3-28: the model goes a minute after the last filter, not at a redeploy that keeps 长句增强
# (the redeploy replaces every session). The minute starts when the redeploy closes the sessions,
# before librime's check; libdispatch may add up to 6 s. Redeployed into a schema without the
# filter, the probe still has the model 50 s later and not 70 s later.
root release "$model"
sed 's/schema_id: lmtest, name: lmtest,/schema_id: lmtest_off, name: lmtest_off,/' "$work/release/user/lmtest.schema.yaml" \
  > "$work/release/user/lmtest_off.schema.yaml"
printf 'config_version: "1"\nschema_list: [{schema: lmtest}, {schema: lmtest_off}]\n' > "$work/release/shared/default.yaml"
release="$(probe release '!jintiantianqihenhao' '*lmtest_off' '~50000' '!jintian' '~20000' '!jintian')"
after=($(cut -f4 <<< "$release"))
[[ ${#after[@]} -eq 3 && "$(sed -n 1p <<< "$release" | cut -f3)" == ms=* &&
   -z "$(sed -n 2,3p <<< "$release" | cut -f3 | tr -d '\n')" ]] ||
  { printf 'The release probe:\n%s\n' "$release" >&2; exit 1; }
# The model on the CPU frees about 100 MB; on the Neural Engine, which holds its weights, about 85.
freed=100
[[ -z "$ane" ]] || freed=80
(( after[1] - after[0] <= 5 && after[0] - after[1] <= 5 && after[1] - after[2] >= freed )) ||
  { echo "Memory with the model, 50 s and 70 s after the redeploy: ${after[*]} MB" >&2; exit 1; }
echo "Release: ${after[0]} MB with the model, ${after[1]} MB 50 s after the redeploy without it, ${after[2]} MB at 70 s"

# A phrase the person picked is never pushed down: 金田田七很好, picked once, comes first.
root picked "$model"
picked="$(probe picked 'jintiantianqihenhao#金田田七很好' jintiantianqihenhao)"
expect "Picked" "$(tail -1 <<< "$picked" | cut -f2 | cut -d ' ' -f1)" 金田田七很好
echo "Picked phrases stay first"

# The text before the cursor: the model reads its last 50 characters, and nothing without it.
root context "$model"
long="$(printf '天%.0s' {1..80})"
context="$(probe context jintiantianqihenhao "@$long" jintiantianqihenhao @- jintiantianqihenhao)"
expect "Contexts" "$(sed -n 's/.* ctx=\([0-9]*\) .*/\1/p' <<< "$context" | tr '\n' ' ')" "1 51 1 "
# What was picked earlier in the same input counts as text before too: "shi shi hen zhong yao"
# reads 实施很重要 after 政策, whether 政策 is before the cursor or picked first. The picked text
# starts every sentence instead of changing the context, so the menu right after the pick has the
# model's choice, not one that comes only with the next key.
root picking "$model"
picking="$(LM_RERANK_BUDGET_MS=100000 probe picking shishihenzhongyao @政策 shishihenzhongyao @- \
  'zhengceshishihenzhongyao#政策' =)"
first() { sed -n "$1p" <<< "$picking" | cut -f2 | cut -d ' ' -f1; }
alone="$(first 1)"
expect "After 政策 before the cursor" "$(first 2)" 实施很重要
expect "After picking 政策" "$(first 4)" 实施很重要
[[ "$(sed -n 4p <<< "$picking" | cut -f3)" == *" ctx=1 picked=2 "* && "$alone" != 实施很重要 ]] ||
  { printf 'The picked text made no difference:\n%s\n' "$picking" >&2; exit 1; }
echo "Context: none, the last 50 characters, none; 实施很重要 after a picked 政策, $alone alone"
# A short input reads the text before it too: when librime's first candidate is a word of one or two
# characters, its words of as many characters are compared after that text in the key's one call, and
# the model's choice goes first, the rest in librime's order. "shi shi" reads 实施 after 政策 and
# "shi" reads 是 after 这 (a word of one character needs no call: the context's last node has its
# score); with nothing before, the menus stay librime's. A word picked before stays first, and a
# guessed reading never moves up: after 我们, "jing tian" stays 经天, not 今天 (a guess of 拼音容错 here).
# A word of one character comes from the first 60 candidates and counts how often the character is
# read so. Four syllables have 万象's characters here, in its order up to 说 (11th for "yue"), 省
# (13th for "xing"), 校 (25th for "jiao") and 室 (27th for "shi"), and the character table has their
# readings' shares in 万象's: 说 is "yue" in under 0.5% of its use, 省 "xing" in 5%, 校 "jiao" in 15%,
# 室 "shi" in all. With a table that has no other readings, 说 comes first after "，" and 校 after 入;
# with the shares 说 never moves up, 省 doesn't come first after "。" nor 校 after 入, and 室 still
# does after 录音.
homophones() {  # NAME [shares|single]: the words, and in the table with those shares or no other readings
  local dir="$work/$1" table="${2:-}" line syllable w c
  for line in 'yue 月 越 约 乐 阅 跃 悦 岳 粤 曰 说' 'xing 行 性 姓 型 星 形 兴 幸 醒 刑 杏 腥 省' \
      'jiao 叫 交 教 较 角 脚 焦 矫 徼 椒 嚼 胶 缴 觉 敫 饺 搅 娇 轿 郊 蕉 浇 酵 骄 校' \
      'shi 时 十 拾 使 市 式 视 饰 史 诗 世 师 食 试 适 示 始 识 士 势 失 施 石 室'; do
    set -- $line
    syllable=$1
    shift
    w=$#
    for c; do
      printf '%s\t%s\t%s\n' "$c" "$syllable" $((w--)) >> "$dir/user/lmtest.dict.yaml"
      [[ -z "$table" ]] || printf '%s\t%s\t100\n' "$c" "$syllable" >> "$dir/user/dicts/zi.dict.yaml"
    done
  done
  [[ "$table" != shares ]] || printf '%s\t%s\t%s\n' 说 shuō 99600 说 shuì 300 乐 lè 9900 行 háng 18 \
    省 shěng 1900 校 xiào 567 角 jué 11 觉 jué 1011 >> "$dir/user/dicts/zi.dict.yaml"
}
root short "$model"
characters short
homophones short shares
root short-plain
homophones short-plain
root short-single "$model"
characters short-single
homophones short-single single
short="$(probe short shishi shi @政策 shishi @这 shi @我们 jingtian @- 'shishi#事实' @政策 shishi \
  @， yue @。 xing @入 jiao @录音 shi)"
plain="$(probe short-plain shishi shi jingtian)"
single="$(probe short-single @， yue @入 jiao)"
line() { sed -n "$1p" <<< "$short" | cut -f"$2"; }
librime() { sed -n "$1p" <<< "$plain" | cut -f2; }
expect "Short, nothing before" "$(line 1 2)|$(line 2 2)" "$(librime 1)|$(librime 2)"
expect "Short, after 政策" "$(line 3 2 | cut -d ' ' -f1-2)" "实施 $(librime 1 | cut -d ' ' -f1)"
expect "Short, after 这" "$(line 4 2 | cut -d ' ' -f1)" 是
[[ "$(librime 1)" != 实施\ * && "$(librime 2)" != 是\ * && "$(line 3 3)" == *" short items="*" moved=1 "* &&
   "$(line 4 3)" == *" moved=1 "*" calls=0" ]] || { printf 'Short inputs:\n%s\n%s\n' "$short" "$plain" >&2; exit 1; }
expect "Short, a guess" "$(line 5 2)" "$(librime 3)"
[[ "$(librime 3)" == 经天\ * && "$(line 5 3)" == *" moved=0 "*" guesses=2 "* ]] ||
  { printf 'Short guesses:\n%s\n' "$short" >&2; exit 1; }
expect "Short, picked before" "$(line 7 2 | cut -d ' ' -f1)" 事实
[[ "$(line 7 3)" == *" short learned" ]] || { printf 'Short, picked:\n%s\n' "$short" >&2; exit 1; }
echo "Short inputs: 实施 after 政策, 是 after 这 (no call), librime's alone; a picked 事实 and the guessed 今天 stay"
[[ "$(sed -n 1p <<< "$single" | cut -f2)" == 说\ * && "$(sed -n 2p <<< "$single" | cut -f2)" == 校\ * ]] ||
  { printf 'No other readings:\n%s\n' "$single" >&2; exit 1; }
yue="$(line 8 2 | cut -d ' ' -f1)" xing="$(line 9 2 | cut -d ' ' -f1)" jiao="$(line 10 2 | cut -d ' ' -f1)"
[[ $yue != 说 && "$(line 8 3)" == *" rare=1 "* && $xing != 省 && $jiao != 校 ]] ||
  { printf 'Rare readings:\n%s\n' "$short" >&2; exit 1; }
expect "Short, 室 after 录音" "$(line 11 2 | cut -d ' ' -f1)" 室
echo "Short, one character: $yue, $xing and $jiao, not 说, 省 and 校 (说 and 校 without the other readings); 室, the 27th, after 录音"
# V2-N3-13: the model reads what was picked with 繁体字's conversion undone, as 简体. In
# 通繁 the menu shows 新聞時事很重要 for "xin wen shi shi hen zhong yao". With 新聞 picked, 時事很重要
# stays first, as after a simplified 新闻; read as 新聞, the rest went back to 事實很重要.
root traditional "$model"
ln -s "$frameworks/../SharedSupport/opencc" "$work/traditional/shared/opencc"
cat >> "$work/traditional/user/lmtest.custom.yaml" <<'YAML'
  switches/@next: {name: trad, reset: 1}
  engine/filters/@next: simplifier
  simplifier: {opencc_config: s2t.json, option_name: trad}
YAML
traditional="$(LM_RERANK_BUDGET_MS=100000 probe traditional 'xinwenshishihenzhongyao#新聞' =)"
expect "通繁, the whole input" "$(sed -n 1p <<< "$traditional" | cut -f2 | cut -d ' ' -f1)" 新聞時事很重要
expect "通繁, after picking 新聞" "$(sed -n 2p <<< "$traditional" | cut -f2 | cut -d ' ' -f1)" 時事很重要
[[ "$(sed -n 2p <<< "$traditional" | cut -f3)" == *" picked=2 "* ]] ||
  { printf 'Nothing picked:\n%s\n' "$traditional" >&2; exit 1; }
echo "通繁: 時事很重要 after a picked 新聞, as in the whole sentence"
# Only 繁体字's conversion is undone: an emoji, which librime's simplifier also puts in a shadow of
# the word, is read as it was committed. 📰 for 新闻 is one character, not two.
root emoji "$model"
mkdir -p "$work/emoji/user/opencc"
printf '新闻\t新闻 📰\n' > "$work/emoji/user/opencc/emoji.txt"
cat > "$work/emoji/user/opencc/emoji.json" <<'JSON'
{"name": "emoji", "segmentation": {"type": "mmseg", "dict": {"type": "text", "file": "emoji.txt"}},
 "conversion_chain": [{"dict": {"type": "text", "file": "emoji.txt"}}]}
JSON
cat >> "$work/emoji/user/lmtest.custom.yaml" <<'YAML'
  switches/@next: {name: emoji, reset: 1}
  engine/filters/@next: simplifier@emoji
  emoji: {opencc_config: emoji.json, option_name: emoji}
YAML
emoji="$(LM_RERANK_BUDGET_MS=100000 probe emoji 'xinwenshishihenzhongyao#📰' =)"
[[ "$(sed -n 2p <<< "$emoji" | cut -f3)" == *" picked=1 "* ]] ||
  { printf 'The emoji was read as another text:\n%s\n' "$emoji" >&2; exit 1; }
echo "Emoji: a picked 📰 is read as 📰, not as the 新闻 under it"

# In the background, the model loads and then reads the context. Meanwhile 万象 stays as it is;
# then the model's choice comes. Its one call a request may not have scored every sentence yet, so
# for a request or two librime's may stay first or another of them come first; behind it the menu
# stays librime's. A new session finds the model still there.
root async "$model"
waits=()
for _ in {1..50}; do waits+=('~100' '!jintiantianqihenhao'); done
async="$(ASYNC=1 probe async jintiantianqihenhao "${waits[@]}" '^' '!jintiantianqihenhao')"
[[ "$(tail -1 <<< "$async" | cut -f3)" == *" items=16 "* ]] || { echo "A new session waits for the model again" >&2; exit 1; }
expect "Before the model" "$(head -1 <<< "$async" | cut -f2)" "$first_today"
# A request may also find the model busy with the context, which is librime's first too.
steps="$(cut -f3 <<< "$async" | sed 's/^ms=[0-9.]* //; s/^items=.*/scored/' | grep -v busy | uniq | tr '\n' ' ')"
expect "Steps in the background" "$steps" "no model context scored "
before="$(awk -F '\t' '$3 !~ /items=/ { print $2 }' <<< "$async" | sort -u)"
after="$(awk -F '\t' '$3 ~ /items=/ { print $2 }' <<< "$async" | tail -1)"
odd="$(awk -F '\t' -v today="$(menu "$today" jintiantianqihenhao)" -v rest="$(menu "$lm" jintiantianqihenhao | cut -d ' ' -f2-)" \
  '$3 ~ /items=/ { r = $2; sub(/^[^ ]* /, "", r); if ($2 != today && r != rest) print $2 }' <<< "$async")"
expect "Meanwhile" "$before" "$first_today"
expect "Then" "$after" "$(menu "$lm" jintiantianqihenhao)"
expect "Behind the model's" "$odd" ""
echo "In the background: $(grep -c 'no model' <<< "$async") requests before the model, then its choice"

# V2-N3-26: a batch's workers run at the QoS class of the thread that runs the batch with them: a
# key's at the class of the input method's main thread, user-interactive; those of the threads that
# load the model and read the text before the cursor at theirs, the default. ggml made them without
# the attribute, which starts every worker at the default class, below the key waiting for them;
# with all cores busy a batch took about 1.5 times as long. A helper loaded into the probe runs its
# main thread at user-interactive, as an app's is, and notes the threads the plugin makes and joins
# (ggml's workers; the plugin's own threads are detached).
# Core ML's form on the Neural Engine makes no ggml workers.
if [[ -z "$ane" ]]; then
clang -Wall -Wextra -Werror -dynamiclib Tests/Dictionary/qos-spy.c -o "$work/qos-spy.dylib"
root qos "$model"
DYLD_INSERT_LIBRARIES="$work/qos-spy.dylib" QOS_SPY="$work/qos/workers.tsv" LM_RERANK_BUDGET_MS=100000 ASYNC=1 \
  probe qos jintiantianqihenhao "${waits[@]}" @政策 '~500' '!shishihenzhongyao' > /dev/null
[[ -f "$work/qos/workers.tsv" ]] || { echo "The QoS helper didn't load" >&2; exit 1; }
workers() { grep -c "$1" "$work/qos/workers.tsv" || true; }
keys="$(workers $'^main\t21\t21$')" background="$(workers $'^other\t15\t15$')"
if (( keys < 3 || background < 3 || keys + background != $(workers .) )); then
  echo "Workers by maker, the maker's QoS class and their own:" >&2
  sort "$work/qos/workers.tsv" | uniq -c >&2
  exit 1
fi
echo "QoS: $keys workers of keys at user-interactive, $background of the background threads at the default class"
fi

# V2-N3-5: a busy Mac. After slow scoring (here any) the model sits out for a second, with librime's
# first sentence meanwhile, and then chooses again: a sentence in front of librime's, from those its
# two calls have scored by then.
root brake "$model"
brake="$(LM_RERANK_SLOW_MS=0 probe brake '!jintiantianqihenhao' '!jintiantianqihenhao' '~1100' '!jintiantianqihenhao')"
steps="$(cut -f3 <<< "$brake" | sed 's/^ms=[0-9.]* //; s/^items=.*/scored/' | tr '\n' ' ')"
expect "After slow scoring" "$steps" "scored resting scored "
expect "Sitting out" "$(sed -n 2p <<< "$brake" | cut -f2)" "$first_today"
back="$(sed -n 3p <<< "$brake" | cut -f2)"
[[ "${back%% *}" != "$first_today" && "${back#* }" == "$(menu "$lm" jintiantianqihenhao | cut -d ' ' -f2-)" ]] ||
  { printf 'Back: %s\n  wanted a sentence in front of %s\n' "$back" "$(menu "$today" jintiantianqihenhao)" >&2; exit 1; }
echo "Brake: after slow scoring, a second of librime's first, then the model's choice"

# Momonga's own filter in the folder NAME, listed as the app lists it for 万象.
momonga_filter() {
  mkdir "$work/$1/user/lua"
  sed -n '/static let source = #"""/,/^"""#$/p' Momonga/Sources/MomongaFilter.swift | sed '1d;$d' \
    > "$work/$1/user/lua/momonga_filter.lua"
  [[ -f "$work/$1/user/lmtest.custom.yaml" ]] || echo 'patch:' > "$work/$1/user/lmtest.custom.yaml"
  echo "  'engine/filters/@before 0': lua_filter@*momonga_filter" >> "$work/$1/user/lmtest.custom.yaml"
}
# V2-N3-9: Momonga's own filter right behind the model's, as the app lists both for 万象. A sentence
# deleted from the menu (Control-Shift-Delete) stays off first place even when the model puts it first.
root momonga "$model"
momonga_filter momonga
momonga="$(probe momonga 'jintiantianqihenhao-0' jintiantianqihenhao)"
[[ -s "$work/momonga/user/momonga_forgotten.list" ]] || { echo "Nothing deleted" >&2; exit 1; }
expect "Before deleting" "$(sed -n 1p <<< "$momonga" | cut -f2)" "$(menu "$lm" jintiantianqihenhao)"
expect "Deleted" "$(sed -n 2p <<< "$momonga" | cut -f2)" "$(menu "$lm" jintiantianqihenhao | awk '{t = $1; $1 = $2; $2 = t; print}')"
[[ "$(sed -n 2p <<< "$momonga" | cut -f3)" == *" moved=1 "* ]] || { echo "The model didn't put it first" >&2; exit 1; }
echo "Behind the model, Momonga's filter keeps a deleted 今天天气很好 second, which the model puts first"
# V2-N3-20: Control-Shift-Delete on librime's sentence behind the model's. Without the model the next
# candidate comes first and the deleted one second; with it the model's sentence stays in front of
# them, and the rest is the menu without the model. Momonga's filter checked only the model's
# sentence and left the deleted 金田田七很好 second, and with the model's deleted too it came first.
# The model names its sentence for the filter in _lm_rerank_front, empty where it put none in front.
root front "$model"
momonga_filter front
root front-plain
momonga_filter front-plain
front="$(probe front jintiantianqihenhao '%_lm_rerank_front' 'jintiantianqihenhao-1' jintiantianqihenhao \
  'jintiantianqihenhao-0' jintiantianqihenhao tushuguan '%_lm_rerank_front')"
without="$(probe front-plain 'jintiantianqihenhao-0' jintiantianqihenhao | sed -n 2p | cut -f2)"
shown() { sed -n "$1p" <<< "$front" | cut -f2; }
expect "librime's deleted" "$(shown 4)" "今天天气很好 $without"
expect "Both deleted" "$(shown 6)" "$(cut -d ' ' -f1-2 <<< "$without") 今天天气很好 $(cut -d ' ' -f3- <<< "$without")"
[[ "$(sed -n 6p <<< "$front" | cut -f3)" == *" moved=1 "* ]] || { echo "The model didn't put it first" >&2; exit 1; }
expect "Named" "$(shown 2)" "0 19 今天天气很好"
expect "None in front" "$(shown 8)" ""
echo "Deleted behind the model's sentence: $(shown 4 | cut -d ' ' -f1-3), both deleted: $(shown 6 | cut -d ' ' -f1-3)"

# V2-N3-10: the model's sentences come from a second translator that hears no keys or commits, so
# the user dictionary learns as without the model. The model's 今天天气很好, picked, counts once;
# Backspace right after forgets it; Control-Shift-Delete deletes it and keeps 经天, picked in between.
# Without the model the same happens to librime's 金田田七很好. The companion's list reads the learned
# words.
steps=('jintiantianqihenhao#0' '<' '^' '?j' 'jintiantianqihenhao#0' '^' '?j' 'jingtian#经天' '^' '?j'
  'jintiantianqihenhao-0' '^' '?j')
root learning "$model"
momonga_filter learning
root learning-plain
momonga_filter learning-plain
learning="$(probe learning "${steps[@]}" | grep '^?' | cut -f2 | tr '\n' '|')"
plain="$(probe learning-plain "${steps[@]}" | grep '^?' | cut -f2 | tr '\n' '|')"
expect "Learned without the model" "${plain//金田田七很好/今天天气很好}" "$learning"
expect "Learned" "$(cut -d '|' -f1,2,4 <<< "$learning")" "|今天天气很好:1|经天:1"
echo "Learning with the model: the model's sentence counts once, Backspace forgets it, deleting keeps the rest"

# The written sentence (C15): with 万象's character table, here a small one (characters), the model
# also writes a sentence of its own, a character at a time over the syllables of librime's sentence,
# and puts it first when it beats the best of the others by more than 1 nat. Without the time limit
# here, so that it always finishes.
# A folder NAME with the table and without the second translator, so that only the written
# sentence can move.
written() {
  root "$1" "$model"
  characters "$1"
  sed -i '' 's/sentences: 30/sentences: 0/' "$work/$1/user/lmtest.custom.yaml"
}
# V2-N3-14: the written 今天天气很好 goes before librime's 金田田七很好, and the rest of the menu stays
# as without the model. Where librime's is better nothing moves, and a syllable without characters
# in the table writes nothing. Without the table nothing is written.
written written
writing="$(LM_RERANK_BUDGET_MS=100000 probe written jintiantianqihenhao shishihenzhongyao womenquxuexiao)"
expect "Written" "$(menu "$writing" jintiantianqihenhao)" "今天天气很好 $first_today"
[[ "$(report "$writing" jintiantianqihenhao)" == *" beam=won "* ]] ||
  { echo "Not written: $(report "$writing" jintiantianqihenhao)" >&2; exit 1; }
[[ "$(menu "$writing" shishihenzhongyao)" == 事实很重要\ * && "$(report "$writing" shishihenzhongyao)" == *" beam=lost "* ]] ||
  { echo "Moved: $(menu "$writing" shishihenzhongyao) ($(report "$writing" shishihenzhongyao))" >&2; exit 1; }
expect "No characters" "$(menu "$writing" womenquxuexiao)" "$(menu "$today" womenquxuexiao)"
[[ "$(report "$writing" womenquxuexiao)" == *" beam=none "* ]] || { echo "Written without characters" >&2; exit 1; }
root unwritten "$model"
sed -i '' 's/sentences: 30/sentences: 0/' "$work/unwritten/user/lmtest.custom.yaml"
unwritten="$(LM_RERANK_BUDGET_MS=100000 probe unwritten jintiantianqihenhao)"
expect "Without the table" "$(menu "$unwritten" jintiantianqihenhao)" "$first_today"
[[ "$(report "$unwritten" jintiantianqihenhao)" == *" unscored" ]] || { echo "Written without the table" >&2; exit 1; }
echo "Written: 今天天气很好 before 金田田七很好; nothing where librime's is better, without characters or without the table"
# V2.1-ICE-5: lm_rerank/characters names another table, as 雾凇's patch names its 8105.dict.yaml: in
# the Rime folder or by its full path, the same table writes the same sentence, and a name with no
# file writes nothing, though 万象's is there.
written named
mkdir -p "$work/named/user/momonga_ice/cn_dicts"
mv "$work/named/user/dicts/zi.dict.yaml" "$work/named/user/momonga_ice/cn_dicts/8105.dict.yaml"
echo '  lm_rerank/characters: momonga_ice/cn_dicts/8105.dict.yaml' >> "$work/named/user/lmtest.custom.yaml"
written named-full
mv "$work/named-full/user/dicts/zi.dict.yaml" "$work/named-full/table.yaml"
echo "  lm_rerank/characters: $work/named-full/table.yaml" >> "$work/named-full/user/lmtest.custom.yaml"
written named-missing
echo '  lm_rerank/characters: momonga_ice/cn_dicts/8105.dict.yaml' >> "$work/named-missing/user/lmtest.custom.yaml"
for name in named named-full; do
  named="$(LM_RERANK_BUDGET_MS=100000 probe "$name" jintiantianqihenhao)"
  expect "Written from $name" "$(menu "$named" jintiantianqihenhao)" "今天天气很好 $first_today"
  [[ "$(report "$named" jintiantianqihenhao)" == *" beam=won "* ]] ||
    { echo "Not written from $name: $(report "$named" jintiantianqihenhao)" >&2; exit 1; }
done
named="$(LM_RERANK_BUDGET_MS=100000 probe named-missing jintiantianqihenhao)"
expect "Named table missing" "$(menu "$named" jintiantianqihenhao)" "$first_today"
[[ "$(report "$named" jintiantianqihenhao)" == *" unscored" ]] || { echo "Written without the named table" >&2; exit 1; }
echo "Named table: the same sentence from it in the Rime folder or by its full path, none when it is missing"
# V2-N3-21: a written sentence with the text of a candidate already above librime's, here the
# person's own phrase, moves nothing. It went in front of librime's too, and the menu had the text twice.
written written-phrase
printf '%s\t%s\t1\n' 今天天气很好 jintiantianqihenhao >> "$work/written-phrase/user/custom_phrase.txt"
phrase="$(LM_RERANK_BUDGET_MS=100000 probe written-phrase jintiantianqihenhao)"
expect "The person's phrase" "$(menu "$phrase" jintiantianqihenhao)" "今天天气很好 $first_today"
[[ "$(report "$phrase" jintiantianqihenhao)" == *" moved=0 "*" beam=won "* ]] ||
  { echo "Not written: $(report "$phrase" jintiantianqihenhao)" >&2; exit 1; }
echo "Written as the person's own phrase: once, where the phrase is"

# V2-N3-15: choosing the written sentence teaches the user dictionary as choosing librime's does:
# it counts once, as one phrase, in the companion's list; typed again it comes first, also without
# the model; Control-Shift-Delete deletes it. Deleted before it was ever chosen, it stays off first
# place although the model writes it again, also in a new session.
written written-learning
momonga_filter written-learning
learned="$(LM_RERANK_BUDGET_MS=100000 probe written-learning 'jintiantianqihenhao#0' '^' '?j' '?t' '?h' jintiantianqihenhao)"
expect "Learned" "$(grep '^?' <<< "$learned" | cut -f2 | tr '\n' '|')" "今天天气很好:1|||"
expect "Typed again" "$(tail -1 <<< "$learned" | cut -f2 | cut -d ' ' -f1)" 今天天气很好
sleep 1  # librime sees a changed file by its time in seconds
grep -v lm_rerank "$work/written-learning/user/lmtest.custom.yaml" > "$work/without.yaml"
mv "$work/without.yaml" "$work/written-learning/user/lmtest.custom.yaml"
without="$(LM_RERANK_BUDGET_MS=100000 probe written-learning jintiantianqihenhao 'jintiantianqihenhao-0' '^' '?j')"
expect "Without the model" "$(head -1 <<< "$without" | cut -f2 | cut -d ' ' -f1)" 今天天气很好
[[ "$(head -1 <<< "$without" | cut -f3)" == "" ]] || { echo "The model is still there" >&2; exit 1; }
expect "Deleted" "$(tail -1 <<< "$without" | cut -f2)" ""
written written-deleted
momonga_filter written-deleted
deleted="$(LM_RERANK_BUDGET_MS=100000 probe written-deleted 'jintiantianqihenhao-0' jintiantianqihenhao '^' jintiantianqihenhao)"
for line in 2 3; do
  expect "Deleted, written again ($line)" "$(sed -n "${line}p" <<< "$deleted" | cut -f2 | cut -d ' ' -f1-2)" "金田田七很好 今天天气很好"
  [[ "$(sed -n "${line}p" <<< "$deleted" | cut -f3)" == *" beam=won "* ]] || { echo "Not written again" >&2; exit 1; }
done
echo "Written and chosen: learned once and whole, first again also without the model, deleted; deleted unchosen: second"

# V2-N3-16: a word the person picked keeps its place in the written sentence: after 金田 it writes
# 金田天气很好, after 今天 then 今天天气很好.
written written-pins
pins="$(LM_RERANK_BUDGET_MS=100000 probe written-pins 'jintian#金田' jintiantianqihenhao 'jintian#今天' jintiantianqihenhao)"
expect "After 金田" "$(sed -n 2p <<< "$pins" | cut -f2 | cut -d ' ' -f1)" 金田天气很好
expect "After 今天" "$(sed -n 4p <<< "$pins" | cut -f2 | cut -d ' ' -f1)" 今天天气很好
[[ "$(sed -n 2p <<< "$pins" | cut -f3)" == *" learned=1 beam=won "* ]] || { echo "Not pinned: $pins" >&2; exit 1; }
echo "Picked words stay in the written sentence: 金田天气很好"

# V2-N3-17: nothing is written over a guess of 拼音容错. Without 经 in the dictionary librime's
# sentence for "jing…" reads it as "jin", a guess, and as before the model only picks among
# sentences of what was typed: here none.
root written-guess "$model"
characters written-guess
sed -i '' '/^经/d' "$work/written-guess/user/lmtest.dict.yaml"
guessed="$(LM_RERANK_BUDGET_MS=100000 probe written-guess jingtiantianqihenhao)"
[[ "$(menu "$guessed" jingtiantianqihenhao)" == 金田田七很好\ * &&
   "$(report "$guessed" jingtiantianqihenhao)" == *" moved=0 "*" beam=off "*" guesses=16 "* ]] ||
  { echo "Written over a guess: $guessed" >&2; exit 1; }
echo "Over a guess: nothing written"

# V2-N3-18: when the written sentences need more of the tree than is free, the old prefixes go and
# the kept nodes move down with their cells. So 256 cells, with drops on the way, give the same menus
# and the same scores (of the chosen sentence and the written one, to float precision: 0.001 on the
# CPU; 0.1 on the Neural Engine, which computes in float16 and whose results change a little with the
# nodes that share a batch) as a tree with room for everything (2048 cells, no drops), and as the
# CPU's 1024. Typed, as the model runs once a key and writes a syllable a key; so 128 cells still hold
# the longest written sentence, but the fewest, 64, don't: it starts over ("full") and librime's
# stands. The Neural Engine's tree has at most its model's largest function's 1024 cells, and the
# plugin takes that limit from it: asked for 2048, it drops prefixes for the last input, which needs
# more, and scores it. There the measure for 256 cells is 1024, on the first six inputs, which fit.
a=jintiantianqihenhao c=shishihenzhongyao
long=("$a$c" "$c$a" "$a$c$a" "$c$a$c" "$a$a$c" "$c$c$a" "$a$c$c$a")
scores() { sed -n 's/.* best=\([-0-9.]*\) top=\([-0-9.]*\).*/\1 \2/p' <<< "$1"; }
typed=("${long[@]}") roomy=2048 sizes=(1024 256) near=0.001
if [[ -n "$ane" ]]; then
  written cells-asked
  asked="$(LM_RERANK_CELLS=2048 LM_RERANK_BUDGET_MS=100000 probe cells-asked "${long[@]}")"
  held=($(sed -n 's/.* nodes=\([0-9]*\) .*/\1/p' <<< "$asked"))
  peak="$(printf '%s\n' "${held[@]}" | sort -n | tail -1)"
  [[ "$(scores "$asked" | wc -l)" -eq ${#long[@]} && "$(scores "$asked" | grep -c ' 0.0000$')" -eq 0 ]] &&
    (( ${#held[@]} == ${#long[@]} && peak <= 1024 && held[6] < held[5] )) ||
    { echo "2048 cells asked on the Neural Engine: $asked" >&2; exit 1; }
  typed=("${long[@]:0:6}") roomy=1024 sizes=(256) near=0.1
fi
written cells-$roomy
room="$(LM_RERANK_CELLS=$roomy LM_RERANK_BUDGET_MS=100000 probe cells-$roomy "${typed[@]}")"
(( $(grep -c ' drop=0 ' <<< "$room") == ${#typed[@]} )) || { echo "$roomy cells dropped nodes: $room" >&2; exit 1; }
[[ "$(scores "$room" | wc -l)" -eq ${#typed[@]} && "$(scores "$room" | grep -c ' 0.0000$')" -eq 0 ]] ||
  { echo "Scores missing: $room" >&2; exit 1; }
for cells in "${sizes[@]}"; do
  written cells-$cells
  tree="$(LM_RERANK_CELLS=$cells LM_RERANK_BUDGET_MS=100000 probe cells-$cells "${typed[@]}")"
  expect "$cells cells" "$(cut -f2 <<< "$tree")" "$(cut -f2 <<< "$room")"
  paste -d ' ' <(scores "$room") <(scores "$tree") |
    awk -v near=$near 'function d(x, y) { return x > y ? x - y : y - x } NF != 4 || d($1, $3) > near || d($2, $4) > near { exit 1 }' ||
    { printf 'Scores differ with %s cells:\n%s\n' $cells "$(paste <(scores "$room") <(scores "$tree"))" >&2; exit 1; }
done
most="$(sed -n 's/.* nodes=\([0-9]*\) .*/\1/p' <<< "$room" | sort -n | tail -1)"
(( most > 256 )) || { echo "The written sentences never needed more than 256 cells: $most" >&2; exit 1; }
written cells-64
fewest="$(LM_RERANK_CELLS=64 LM_RERANK_BUDGET_MS=100000 probe cells-64 "${long[@]}")"
[[ "$(tail -1 <<< "$fewest" | cut -f3)" == *" beam=full "* &&
   "$(tail -1 <<< "$fewest" | cut -f2 | cut -d ' ' -f1)" == 金田田七很好事实很重要事实很重要金田田七很好 ]] ||
  { echo "64 cells: $(tail -1 <<< "$fewest")" >&2; exit 1; }
tree="Tree: $(sed 's/ / and /' <<< "${sizes[*]}") cells as $roomy (which grew to $most nodes), menus and scores"
[[ -z "$ane" ]] || tree+="; 2048 asked, at most $peak nodes"
echo "$tree; 64 cells full, librime's stands"

# V2-N3-30: a sentence whose nodes don't all fit the key's one call (12 on the CPU, 64 on the Neural
# Engine) puts in as many as fit, in order, and the rest go in on the next keys; the tree keeps them.
# A sentence used to go in whole or not at all, so one that needed more than a call never ran, nor
# did the sentences after it: after a long input that came at once (here 16 characters), an early
# edit in a long input, or a model more than a call behind (where only probes run, on a busy Mac),
# librime's order stood to the end of the input. Each key still makes at most one call of at most
# those nodes, and a sentence that has left the list takes no room from the live ones: the next
# input runs as in a new tree. On the Neural Engine the input is 66 characters.
calls() {  # NAME: a Rime folder as the app sets one up, with the character table and 5 sentences
  root "$1" "$model"
  characters "$1"
  sed -i '' 's/sentences: 30/sentences: 5/' "$work/$1/user/lmtest.custom.yaml"
}
field() { sed -n "${1}p" <<< "$3" | cut -f3 | sed -n "s/.* $2=\([^ ]*\).*/\1/p"; }  # LINE FIELD LINES
within() {  # LINES: one call a key at most, of at most $most nodes
  awk -F '\t' -v most=$most '{ s = " " $3; n = 0; c = 0
      if (match(s, / new=[0-9]+/)) n += substr(s, RSTART + 5, RLENGTH - 5)
      if (match(s, / bnew=[0-9]+/)) n += substr(s, RSTART + 6, RLENGTH - 6)
      if (match(s, / calls=[0-9]+/)) c = substr(s, RSTART + 7, RLENGTH - 7) + 0
      if (n > most || c > 1) exit 1 }' <<< "$1" || { printf 'More than one call of %s nodes:\n%s\n' $most "$1" >&2; exit 1; }
}
a=jintiantianqihenhao b=womenquxuexiao c=shishihenzhongyao
most=12 chars=16 long="$a$c$b"
[[ -z "$ane" ]] || most=64 chars=66 long="$a$a$a$a$a$a$a$a$a$a$a"
calls at-once
once="$(LM_RERANK_BUDGET_MS=100000 probe at-once "!$long" "!$long")"
within "$once"
[[ "$(field 1 done "$once") $(field 1 new "$once")" == "0 $most" && "$(field 2 done "$once")" -ge 1 ]] ||
  { echo "A long input at once: $once" >&2; exit 1; }
calls departed
departed="$(LM_RERANK_BUDGET_MS=100000 probe departed "!$long" "!$c")"
calls fresh
fresh="$(LM_RERANK_BUDGET_MS=100000 probe fresh "!$c")"
within "$departed"
for f in done items new bnew; do
  expect "After a sentence that left the list ($f)" "$(field 2 $f "$departed")" "$(field 1 $f "$fresh")"
done
expect "After a sentence that left the list" "$(sed -n 2p <<< "$departed" | cut -f2)" "$(cut -f2 <<< "$fresh")"
summary="A long input at once ($chars characters): $most of its nodes, then scored; the next input as in a new tree"
if [[ -z "$ane" ]]; then
  # An early edit: the first word of the typed input becomes another.
  edit="women${long#jintian}"
  calls edited
  edited="$(LM_RERANK_BUDGET_MS=100000 probe edited "$long" "!$edit" "!$edit")"
  within "$edited"
  [[ "$(field 1 done "$edited")" -ge 1 && "$(field 2 done "$edited") $(field 2 new "$edited")" == "0 12" &&
     "$(field 3 done "$edited")" -ge 1 ]] || { echo "An early edit: $edited" >&2; exit 1; }
  # Behind: with no time only probes run, at most one a second, so the tree is far behind the 27
  # characters typed. Each probe puts in 12 of the sentence's nodes, and by the third it is scored.
  longer="$a$c$b$a$c"
  calls behind
  behind="$(LM_RERANK_BUDGET_MS=0 probe behind "$longer" '~1100' "!$longer" '~1100' "!$longer" '~1100' "!$longer")"
  within "$behind"
  [[ "$(field 2 done "$behind") $(field 2 new "$behind") $(field 2 probe "$behind")" == "0 12 1" &&
     "$(field 4 done "$behind")" -ge 1 ]] || { echo "Behind: $behind" >&2; exit 1; }
  # Only part of a sentence's nodes on every key, and still it finishes: of its 26 nodes, 12 and
  # 12, then the rest.
  calls parts
  parts="$(LM_RERANK_BUDGET_MS=100000 probe parts "!$longer" "!$longer" "!$longer")"
  within "$parts"
  [[ "$(field 1 done "$parts")/$(field 1 new "$parts") $(field 2 done "$parts")/$(field 2 new "$parts")" == "0/12 0/12" &&
     "$(field 3 done "$parts")" -ge 1 ]] || { echo "Part by part: $parts" >&2; exit 1; }
  summary+="; after an early edit, behind by more than a call, and over three calls"
fi
echo "$summary"

# V2-N3-19: a word in the 个人词典 keeps its place where librime's sentence has it, as a picked word
# does, among the other sentences and in the written one. The app writes the words into
# personal.dict.yaml and imports it into the dictionary. With the name 金田 there, librime's
# 金田田七很好 gives way to 金田天气很好, not to 今天天气很好; once 今天 is picked, librime's sentence
# has 今天 there and 金田 doesn't bind. The file is read when the schema loads and again after a
# redeploy when it changed. Without one nothing changes (the checks above); without the header's end
# it has no words, broken lines count for nothing, and of a file over 1 MB only the first MB counts.
terms() {  # NAME [LINE...]: the 个人词典 as the app writes it, the lines in its block, imported
  local user="$work/$1/user"
  shift
  { printf '%s\n' '---' 'name: personal' 'version: "1"' 'sort: by_weight' '...' '# BEGIN SQUIRREL_APP_TERMS'
    printf '%s\n' "$@"
    echo '# END SQUIRREL_APP_TERMS'; } > "$user/personal.dict.yaml"
  if ! grep -q '^import_tables:' "$user/lmtest.dict.yaml"; then
    awk '$0 == "..." && !done { print "import_tables:"; print "  - personal"; done = 1 } { print }' \
      "$user/lmtest.dict.yaml" > "$work/dict.yaml"
    mv "$work/dict.yaml" "$user/lmtest.dict.yaml"
  fi
}
jintian=$'金田\tjin tian\t1000'
root terms "$model"
terms terms "$jintian"
listed="$(LM_RERANK_BUDGET_MS=100000 probe terms jintiantianqihenhao)"
[[ "$(menu "$listed" jintiantianqihenhao)" == 金田天气很好\ * && "$(report "$listed" jintiantianqihenhao)" == *" learned=1 "* ]] ||
  { echo "Replaced although in the 个人词典: $listed" >&2; exit 1; }
written terms-written
terms terms-written "$jintian"
listed="$(LM_RERANK_BUDGET_MS=100000 probe terms-written jintiantianqihenhao 'jintian#今天' jintiantianqihenhao)"
expect "个人词典, written" "$(sed -n 1p <<< "$listed" | cut -f2 | cut -d ' ' -f1)" 金田天气很好
[[ "$(sed -n 1p <<< "$listed" | cut -f3)" == *" learned=1 beam=won "* ]] || { echo "Not kept: $listed" >&2; exit 1; }
expect "个人词典, after picking 今天" "$(sed -n 3p <<< "$listed" | cut -f2 | cut -d ' ' -f1)" 今天天气很好
# Taken out of the file while the input method runs: after the redeploy it no longer binds.
written terms-changed
terms terms-changed "$jintian"
(cd "$work/terms-changed" && LM_RERANK_SYNC=1 LM_RERANK_SLOW_MS=100000 LM_RERANK_BUDGET_MS=100000 \
  "$work/rerank" lmtest jintiantianqihenhao '~5000' '*' jintiantianqihenhao > out.txt 2> stderr) &
changing=$!
for ((i = 0; i < 600; i++)); do [[ -s "$work/terms-changed/out.txt" ]] && break; sleep 0.1; done
terms terms-changed
wait "$changing" || { cat "$work/terms-changed/stderr" >&2; exit 1; }
expect "个人词典 changed" "$(cut -f2 "$work/terms-changed/out.txt" | cut -d ' ' -f1 | tr '\n' ' ')" "金田天气很好 今天天气很好 "
# Other files, not imported so that only the filter reads them (金田 is in the dictionary anyway):
# the first candidate and learned= with each.
variant() {
  written "$1"
  cat > "$work/$1/user/personal.dict.yaml"
  local line
  line="$(LM_RERANK_BUDGET_MS=100000 probe "$1" jintiantianqihenhao)"
  echo "$(cut -f2 <<< "$line" | cut -d ' ' -f1) $(grep -o 'learned=[0-9]*' <<< "$line")"
}
header() { printf '%s\n' '---' 'name: personal' 'version: "1"' 'sort: by_weight'; }
filler() { for ((i = 0; i < 100000; i++)); do printf '词%d\tci\t1\n' "$i"; done; }
expect "个人词典 without the header's end" "$({ header; echo "$jintian"; } | variant terms-open)" "今天天气很好 learned=0"
expect "个人词典 with broken lines" "$({ header; echo '...'; printf '\xff\xfe\x00\n\t\t\t\n\tjin\t1\n\xe9\x87\n'
  printf '%s\r\n' "$jintian"; } | variant terms-broken)" "金田天气很好 learned=1"
expect "个人词典 with its own columns" "$({ header; printf '%s\n' 'columns:' '  - code' '  - text' '...'
  printf 'jin tian\t金田\n'; } | variant terms-columns)" "金田天气很好 learned=1"
expect "个人词典 over 1 MB, in the first" "$({ header; echo '...'; echo "$jintian"; filler; } | variant terms-early)" \
  "金田天气很好 learned=1"
expect "个人词典 over 1 MB, after it" "$({ header; echo '...'; filler; echo "$jintian"; } | variant terms-late)" \
  "今天天气很好 learned=0"
echo "个人词典: 金田天气很好 instead of 今天天气很好, not after picking 今天 or taking it out; broken and huge files"

# V2.1-SP-1 (rule S): a reading that splits the letters of a complete syllable into an initial and
# the next syllable goes behind one that reads them as whole syllables, also while the model is
# missing. librime keeps initials (简拼) while the input ends in one, and puts a word picked before
# first: after 东欧需要 was picked once, "douxuy" showed it, read "d'ou'xu'y", before 都需要 (and the
# shorter 东欧 before 都, both over "dou", so the report counts two moved up). A typed
# apostrophe is the person's own split; a word of the 个人词典 never moves; a guessed reading
# (拼音容错, here 多需要 by "dou" for "duo") never moves up while 都需要 does, but one by a fuzzy rule
# (模糊拼音) does, and makes "dou" complete; the menu is the same when the input comes at once.
# Without the filter librime alone shows the split first, which the first check needs.
abbreviated() {  # NAME MODEL RULE WORD...: a folder with initials, the apostrophe, RULE and the words
  local name=$1 patch="$work/$1/user/lmtest.custom.yaml" rule=$3
  root "$name" "$2"
  shift 3
  [[ -f "$patch" ]] || echo 'patch:' > "$patch"
  printf '  speller/algebra: ["abbrev/^([a-z]).+$/$1/", "%s"]\n' "$rule" >> "$patch"
  echo "  speller/delimiter: \" '\"" >> "$patch"
  { printf '%s\n' '---' 'name: lmtest' 'version: "1"' 'sort: by_weight' '...'
    printf '%s\n' "$@"; } > "$work/$name/user/lmtest.dict.yaml"
}
guessed='derive/^duo$/dou/correction'
words=($'东欧\tdong ou\t1000' $'需要\txu yao\t1000' $'东\tdong\t100' $'欧\tou\t100' $'需\txu\t100'
  $'要\tyao\t100')
whole=($'都需要\tdou xu yao\t1000' $'都\tdou\t100' "${words[@]}")
duo=($'多需要\tduo xu yao\t1000' $'多\tduo\t100' "${words[@]}")
two() { cut -d ' ' -f1,2 <<< "$1"; }
abbreviated split "$model" "$guessed" "${whole[@]}"
split="$(probe split 'dongouxuyao#东欧需要' douxuy '!douxuy' "d'ouxuy")"
expect "Split reading behind the whole one" "$(two "$(menu "$split" douxuy)")" "都需要 东欧需要"
expect "Shorter readings too" "$(menu "$split" douxuy)" "都需要 东欧需要 都 东欧 东"
[[ "$(report "$split" douxuy)" == *" split=2" ]] || { echo "Not reported: $split" >&2; exit 1; }
expect "The same at once" "$(sed -n 3p <<< "$split" | cut -f2)" "$(menu "$split" douxuy)"
expect "Typed apostrophe" "$(menu "$split" "d'ouxuy" | cut -d ' ' -f1)" 东欧需要
picked() { two "$(probe "$1" 'dongouxuyao#东欧需要' douxuy | sed -n 2p | cut -f2)"; }
abbreviated split-plain "" "$guessed" "${whole[@]}"
expect "librime alone" "$(picked split-plain)" "东欧需要 都需要"
abbreviated split-missing "$work/split-missing/none/gpt2.gguf" "$guessed" "${whole[@]}"
expect "Without a model" "$(picked split-missing)" "都需要 东欧需要"
abbreviated split-terms "$model" "$guessed" "${whole[@]}"
terms split-terms $'东欧需要\tdong ou xu yao\t1'
expect "个人词典" "$(picked split-terms | cut -d ' ' -f1)" 东欧需要
abbreviated split-guess "$model" "$guessed" $'多需要\tduo xu yao\t1000' $'多\tduo\t100' "${whole[@]}"
order() { tr ' ' '\n' <<< "$1" | grep -x -e 东欧需要 -e 多需要 -e 都需要 | tr '\n' ' '; }
expect "Guess" "$(order "$(probe split-guess 'dongouxuyao#东欧需要' douxuy | sed -n 2p | cut -f2)")" \
  "都需要 东欧需要 多需要 "
abbreviated split-fuzzy "$model" 'fuzz/^duo$/dou/' "${duo[@]}"
expect "Fuzzy" "$(picked split-fuzzy)" "多需要 东欧需要"
echo "Rule S: 都需要 before the picked 东欧需要 for douxuy, at once and without a model too; d'ouxuy, the 个人词典 and a guess unmoved; fuzzy moves"

# A missing or damaged model: 万象 as without the model, no delay and no message; the status next to
# the model says why.
head -c 1048576 "$work/models/cpu/gpt2.gguf" > "$work/models/truncated.gguf"
cp "$work/models/cpu/gpt2.gguf" "$work/models/flipped.gguf"
printf 'X' | dd of="$work/models/flipped.gguf" bs=1 seek=60000000 conv=notrunc 2>/dev/null
status() { tr '\n' '|' < "$1/status"; }
for broken in "missing:failed none missing|Neither gpt2_ane.mlmodelc nor missing.gguf is there.|" \
              "truncated:failed cpu damaged|truncated.gguf has another size.|" \
              "flipped:failed cpu damaged|flipped.gguf has another SHA-256.|"; do
  name="${broken%%:*}"
  root "$name" "$work/models/$name.gguf"
  result="$(probe "$name" "${inputs[@]}")"
  for input in "${inputs[@]}"; do
    expect "$name model: $input" "$(menu "$result" "$input")" "$(menu "$today" "$input")"
  done
  [[ "$(report "$result" jintiantianqihenhao)" == *" no model" ]] || { echo "Scored with a $name model" >&2; exit 1; }
  expect "Status with a $name model" "$(status "$work/models")" "${broken#*:}"
  echo "Model $name: as without the model"
done

# The files decide the form, and the plugin says in status which one runs or why none does: Core
# ML's where Core ML lists a Neural Engine (LM_RERANK_NO_NEURAL_ENGINE=1 takes its list as a virtual
# machine's), the gguf where Core ML's isn't there or can't run. A damaged file of Core ML's form stops
# it although a gguf is there: the app downloads it again. Into a folder that isn't there nothing is
# written.
forms() {  # NAME [gguf] [ane]: a folder with these forms, and a Rime folder NAME with its model
  local dir="$work/forms/$1" name=$1 form
  shift
  mkdir -p "$dir"
  for form; do
    if [[ $form == gguf ]]; then cp -c "$work/models/cpu/gpt2.gguf" "$dir/"; fi
    if [[ $form == ane ]]; then cp -cR "$work/models/ane/gpt2_ane.mlmodelc" "$work/models/ane/gpt2_ane_aux.bin" "$dir/"; fi
  done
  root "$name" "$dir/gpt2.gguf"
}
form() {  # NAME STATUS [ENV...]: the status after a key, and the key scored only while a form runs
  local name=$1 want=$2 result
  shift 2
  result="$(export LM_RERANK_BUDGET_MS=100000 "$@"; probe "$name" jintiantianqihenhao)"
  expect "Status ($name)" "$(status "$work/forms/$name")" "$want"
  if [[ $want == running* ]]; then
    [[ "$(cut -f3 <<< "$result")" == *" items="* ]] || { echo "Not scored ($name): $result" >&2; exit 1; }
  else
    [[ "$(cut -f3 <<< "$result")" == *" no model" && "$(cut -f2 <<< "$result")" == "$first_today" ]] ||
      { echo "Scored without a model ($name): $result" >&2; exit 1; }
  fi
}
forms gguf gguf
form gguf "running cpu|"
mkdir -p "$work/forms/none"
root none "$work/forms/none/gpt2.gguf"
form none "failed none missing|Neither gpt2_ane.mlmodelc nor gpt2.gguf is there.|"
root absent "$work/forms/absent/gpt2.gguf"
probe absent jintiantianqihenhao > /dev/null
[[ ! -e "$work/forms/absent" ]] || { echo "A status where no folder was" >&2; exit 1; }
seen=("gguf: running cpu" "none: failed none missing" "no folder: no status")
if [[ -n "$neural" ]]; then
  forms ane ane
  form ane "running neural-engine|"
  forms both ane gguf
  form both "running neural-engine|"
  forms vm ane
  form vm "failed neural-engine unsupported|Core ML lists no Neural Engine on this Mac.|" LM_RERANK_NO_NEURAL_ENGINE=1
  forms vm-gguf ane gguf
  form vm-gguf "running cpu|" LM_RERANK_NO_NEURAL_ENGINE=1
  forms ane-flipped ane gguf
  printf 'X' | dd of="$work/forms/ane-flipped/gpt2_ane_aux.bin" bs=1 seek=20000000 conv=notrunc 2>/dev/null
  form ane-flipped "failed neural-engine damaged|gpt2_ane_aux.bin has another SHA-256.|"
  forms ane-short ane
  rm "$work/forms/ane-short/gpt2_ane.mlmodelc/weights/weight.bin"
  form ane-short "failed neural-engine damaged|gpt2_ane.mlmodelc/weights/weight.bin is missing.|"
  seen+=("Core ML's: on the Neural Engine, also before a gguf; without one unsupported, or the gguf; damaged")
else
  seen+=("Core ML's form isn't in the test assets: unchecked")
fi
echo "Forms: $(printf '%s; ' "${seen[@]}" | sed 's/; $//')"

# V2-N3-12: nova-eval's replays only score answers, so harness.py lifts the time limit unless the
# caller sets it. A stand-in for rime_replay answers each sentence with the limits it was given.
mkdir -p "$work/nova/root"
cat > "$work/nova/replay" <<'SH'
#!/bin/bash
for data; do :; done
tail -n +2 "$data" | while IFS=$'\t' read -r id _; do
  printf '%s\t%s,%s\n' "$id" "${LM_RERANK_BUDGET_MS-}" "${LM_RERANK_SLOW_MS-}"
done
SH
chmod +x "$work/nova/replay"
printf 'id\tsentence\n1\t今天\n2\t天气\n3\t很好\n' > "$work/nova/data.tsv"
limits() {
  rm -rf "$work/nova/run" "$work/nova/out"
  python3 -I -B Tests/NovaEval/harness.py replay --bin "$work/nova/replay" --root "$work/nova/root" \
    --shared "$work/nova/root" --data "$work/nova/data.tsv" --work "$work/nova/run" --out "$work/nova/out" \
    --jobs 2 --title limits --note limits -- > /dev/null
  cut -f2 "$work/nova/out/out.tsv" | sort -u | tr '\n' ' '
}
expect "Replay limits" "$(unset LM_RERANK_BUDGET_MS LM_RERANK_SLOW_MS; limits)" "100000,100000 "
expect "Replay limits as set" "$(unset LM_RERANK_BUDGET_MS; export LM_RERANK_SLOW_MS=50; limits)" "100000,50 "
echo "nova-eval's replays: no time limit unless asked"
