// lm_rerank_filter: 长句增强's language model. Nova's GPT-2 (nova-model v1) picks a sentence for the
// whole input, or writes one, or picks a short input's word; the menu is librime's own, with the
// model's choice in front of librime's and, on the first page, readings that split a syllable behind
// whole ones (rule S, the last point below).
//
// Per key:
//   - A short input first: when librime's first candidate for the whole input is a word (or sentence)
//     of one or two characters, its words of as many characters among the first candidates (60 for
//     one character, which has many homophones and needs no node, 20 for two) are scored after the
//     text before the cursor and what was picked: log p(word | them), in the key's one call. A word
//     of one character adds ln P(reading | character) from the character table, the plain
//     probability of the reading typed, so that a character seldom read so (校 for "jiao") doesn't
//     come first after a text that makes it likely; one whose reading is under 0.5% there (说 for
//     "yue") never moves up. A word of one character needs no node, as the context's last one has
//     its scores; for two the call runs their first characters. The best goes first and the rest stay
//     in librime's order. Without text before and nothing picked, for one character without the
//     character table, or when librime's first is a word the person picked before or keeps in the
//     个人词典, the menu stays as it is; a guessed reading (拼音容错) never moves up. The budget, the
//     tree, the brake and _lm_rerank_front below hold for it too.
//   - librime's sentence for the whole input comes among the first candidates. When it has at least
//     3 characters, all of them Han characters the model knows, a second script_translator of the
//     schema, which only makes sentences and hears no keys or commits, makes up to 5 for the same
//     input. These are scored after librime's: log p(sentence | text before the cursor). They share
//     prefixes in one prefix tree of KV cells (Nova's tree_lm.h), so a key runs only the prefixes it
//     adds. librime itself keeps one sentence: more in the menu would hide words with the same text
//     and take its four places for guesses (拼音容错).
//   - Then the model writes a sentence of its own over the syllables of librime's sentence (after
//     Nova's nova_lm_filter): at each syllable it tries every character with that reading in the
//     scheme's character table (万象's dicts/zi.dict.yaml, or lm_rerank/characters: 雾凇's 8105;
//     readings under 0.5% of a character's use left out), and
//     keeps the 20 best (8 on the CPU) by log p + 0.5 * ln P(reading | character). The best of the
//     last ones takes the chosen sentence's place when it beats that one's log p by more than 1. It
//     competes only when it covers every syllable, and it isn't written when librime's sentence is a
//     guess of 拼音容错. Its syllables stay done for the next key, which redoes only those whose
//     reading changed; when librime's sentence reads a syllable another way for one key and back at
//     the next (说 "shuo" or 生活 "s'huo"), the syllables cut off come back.
//   - The model runs once a key: one batch of at most 64 nodes on the Neural Engine, whose call
//     takes about as long for one node, or 12 on the CPU, where nodes cost time. Its nodes are,
//     while they fit: librime's sentence's prefixes, the written sentence's next syllable (all its
//     sentences' nodes or none), then the other sentences' prefixes. A sentence without room for
//     all of its nodes puts in those that fit, in order, so one longer than a call runs over
//     several keys. What doesn't fit waits for the next key, and the tree keeps what ran. So the
//     written sentence goes on one syllable a key (more where the tree has the nodes already),
//     which keeps up with typing, as a syllable takes more than one key; the sentences done so far
//     count, and when the written one is behind at a key, the chosen one stands.
//   - The batch takes only nodes expected to end within the key's time budget, 15 ms from the
//     filter's start. A batch takes a fixed time plus a time per node, read off the line through the
//     recent batches' nodes and times, each batch counting half as much as the one after it. The
//     second translator's sentences, too, are made only when they are expected to end within the
//     budget, by the time a letter of input took in its recent runs; without them the model only
//     writes. When no batch has run for a second, as after a busy moment, the first nodes run even
//     when they aren't expected to fit, as a probe, and their time takes the place of the old
//     measure: the line is scaled to go through it. So does the second translator, whose time per
//     letter is then the probe's.
//   - The tree has room for 256 nodes on the Neural Engine (its model's function for 256 cells) or
//     1024 on the CPU. When this key's nodes don't fit, the prefixes of earlier keys go; the context,
//     this key's sentences, the written sentence's last syllable and the syllables last cut off
//     stay, moved down with their cells, so they score as before. Only when that leaves too little
//     room does every prefix go, and the written sentence starts again.
//   - A key that takes the filter more than 50 ms, the second translator's sentences included,
//     means a busy or slow Mac: for the next second the model sits out, so typing keeps up.
//   - When the model prefers another sentence, it goes in front of librime's, and the same text
//     further down goes away. Otherwise the menu stays as it is. The session property
//     _lm_rerank_front names it for the filters behind this one: "<start> <end> <text>", empty on
//     every menu where the model put nothing in front. Momonga's filter keeps a word the person
//     deleted off first place with it, as without the model. The underscore makes librime clear it
//     when a schema is (re)applied, so it never outlives the filter.
//   - When a word for the whole input follows librime's sentence, such as 你好 guessed for "nihap",
//     the menu stays as it is too: a sentence in front would push the word down.
//   - A word of two or more characters that the person picked before, or that is in their 个人词典
//     (personal.dict.yaml), keeps its place where librime's sentence has it: another sentence goes in
//     front only with the same word over the same syllables, and the written one keeps those
//     characters there. Where librime's sentence has another word, the 个人词典's doesn't count.
//     Picked single characters don't count, or the model would stop helping after a day of typing.
//     The 个人词典 is read when a schema loads, again only when the file changed (the app redeploys
//     after every change); of a file over 1 MB only the first MB counts.
//   - The written sentence is a librime sentence of dictionary words, so that choosing it teaches
//     the user dictionary as choosing librime's does: one of the others when it has the same text
//     (nothing moves when that one is already above librime's, such as the person's own phrase),
//     or else librime's words where it agrees with them and elsewhere the dictionary's entries of its
//     text over the typed keys, the fewest of them, with their own readings (tones). When a character
//     has no entry over the typed keys, it isn't offered.
//   - The second translator makes sentences of what was typed only. librime's may have a corrected
//     reading (拼音容错); then one of what was typed may still go before it. A reading that the
//     spelling rules mark as a correction never moves up either.
//   - The model comes in two forms, and the files that are there decide which one runs: Core ML's
//     (gpt2_ane.mlmodelc and gpt2_ane_aux.bin) on the Neural Engine where Core ML lists one, or else
//     the gguf, which ggml runs on the CPU. Every file of the form is checked first, by its size and
//     SHA-256. A damaged file of Core ML's form doesn't make way for the gguf: the app downloads it
//     again, and brings the gguf only where Core ML's form can't run. What loaded, or why nothing
//     did, goes into the file status next to the model, for the app: one of "running neural-engine",
//     "running cpu", "failed neural-engine unsupported" (no Neural Engine, or Core ML can't load the
//     model), "failed neural-engine damaged", "failed cpu damaged" and "failed none missing", and on
//     a second line the cause.
//   - Until the model is loaded, while it runs the context or sits out, or if it is missing or
//     damaged, the menu stays as it is.
//   - Last, also while the model is loading, missing or damaged (rule S): on the menu's first page
//     (the schema's menu/page_size), a candidate that reads the letters of a complete syllable as an
//     initial and the next syllable never stands before one that reads the same letters, over the
//     same input, as whole syllables: for "douxuy", 东欧需要 read "d'ou'xu'y" goes behind 都需要
//     "dou'xu'y". The whole readings move up in their order, the split one comes right behind them,
//     and nothing goes away. librime drops such readings itself only while all of the input spells
//     complete syllables, so with a bare initial at the end a word picked once came first.
//     Complete is the schema's own spelling, read off the syllable graph of the segment's input: a
//     syllable in full or by a fuzzy rule (模糊拼音), in 全拼 as in 双拼; an initial is its
//     abbreviation. A guessed reading (拼音容错) never moves up, and a typed apostrophe is kept:
//     "d'ouxuy" spells no "dou". A word of the 个人词典 and a candidate that isn't
//     script_translator's (a custom phrase, a date, a symbol, English) never move, and nothing moves
//     across them; a whole reading goes in front of a sentence with words of the 个人词典 only with
//     those words over the same letters, as the model's sentences do. The page is taken once, when
//     the menu is made, so it doesn't depend on when it is shown; later pages are as they were, and
//     filters after this one may still add candidates (an emoji behind its word).
//     Where the points above say the menu stays as it is, that is before this rule.
//
// Context: the session property lm_rerank_context, the text before the cursor ("-" or nothing:
// none), of which the model reads the last 50 characters. A new value runs on a background thread
// as soon as it is set, before the first letter when the input method sets it early enough. What was
// already picked in this composition (its last 50 characters, as committed but with 繁体字's
// conversion undone; an emoji stays) starts every sentence, so a pick needs no new context.
//
// Schema options: lm_rerank/model, the gguf, next to which Core ML's form goes too (relative paths
// are in the user folder; default lm_rerank/gpt2.gguf); lm_rerank/characters, the character table
// (relative paths are in the user folder too; default 万象's dicts/zi.dict.yaml, 雾凇 names its 8105);
// lm_rerank/sentences, how many the second translator makes (default 5; 0: no second translator);
// and lm_rerank/report, which puts what the
// filter did for the last key into the property lm_rerank: "ms=<time> items=<sentences>
// done=<scored> moved=<1 when the model put another sentence first> … learned=<the person's words
// in librime's sentence> beam=<the written sentence: off, time (behind), full (the tree had to
// start over), none (a syllable without characters), lost, won or unlisted (won, but not spelled by
// the dictionary)> steps=<its syllables done for this key> bnew=<nodes it ran>
// drop=<nodes the full tree dropped for this key> … more=<0 when the second translator's sentences
// weren't expected to fit> end=<the latest end, in ms after the key began, that a batch or the
// second translator was expected to have> next=<the expected end of the one it didn't start; 0:
// none> probe=<1 when one ran as a probe> fixed=<a batch's fixed time now, in ms> per=<the time a
// node takes now, in ms> best=<the chosen
// sentence's log p; 0: none scored> top=<the written sentence's best score; 0: not written>
// calls=<model calls for this key: 0 or 1> behind=<the syllables the written sentence is behind>
// alt=<1 when syllables cut off came back>", or
// "ms=<time> <why the model didn't choose>" (time: the second translator's sentences didn't fit,
// and there was nothing else to do); either ends in " split=<whole readings rule S moved up>" when
// it moved any.
// For tests: LM_RERANK_SYNC=1 loads the model and runs the context on the key path,
// LM_RERANK_BUDGET_MS sets the budget, LM_RERANK_SLOW_MS the time after which the model sits out,
// LM_RERANK_CELLS the tree's size (at least 64; on the Neural Engine at most its model's largest
// function's), and LM_RERANK_NO_NEURAL_ENGINE=1 takes Core ML's list as one without a Neural Engine,
// as in a virtual machine.

#include <rime/algo/algebra.h>
#include <rime/algo/syllabifier.h>
#include <rime/candidate.h>
#include <rime/common.h>
#include <rime/config.h>
#include <rime/context.h>
#include <rime/deployer.h>
#include <rime/dict/dictionary.h>
#include <rime/engine.h>
#include <rime/filter.h>
#include <rime/gear/translator_commons.h>
#include <rime/registry.h>
#include <rime/schema.h>
#include <rime/segmentation.h>
#include <rime/service.h>
#include <rime/translation.h>
#include <rime/translator.h>
#include <rime_api.h>

#include <CommonCrypto/CommonDigest.h>
#include <dispatch/dispatch.h>
#include <dlfcn.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>

#include <algorithm>
#include <atomic>
#include <cerrno>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <map>
#include <memory>
#include <mutex>
#include <set>
#include <stdexcept>
#include <string>
#include <thread>
#include <typeinfo>
#include <unordered_map>
#include <unordered_set>
#include <vector>

#include "ane_tree_lm.h"
#include "tree_lm.h"

namespace rime {
// Declared in librime's script_translator.cc only; exported from librime.1.dylib.
class ScriptSyllabifier : public PhraseSyllabifier {
 public:
  bool IsCorrection(const Code& code, size_t code_length) const;
};
}  // namespace rime

namespace lm_rerank {

using std::string;
using std::u32string;
using std::vector;
using Clock = std::chrono::steady_clock;
using Terms = std::unordered_set<string>;

constexpr char kProperty[] = "lm_rerank_context";
constexpr char kFront[] = "_lm_rerank_front";  // what the model put in front, for Momonga's filter
constexpr size_t kContextChars = 50;  // more reads worse with this model (N2's long-context rows)
constexpr size_t kMinChars = 3;
// A short input: librime's first candidate a word of at most this many characters, compared with its
// words of as many characters among the first kShortPullOne candidates for one character (many
// homophones, and no node needed) or kShortPull for two.
constexpr size_t kShortChars = 2;
constexpr size_t kShortPull = 20;
constexpr size_t kShortPullOne = 60;
constexpr int kSentences = 5;         // what the second translator makes
// KV cells for the context and the prefixes, and the most nodes of one call (one call per key): on
// the CPU 1024 cells of 36 KB and 12 nodes, as a node costs time there; on the Neural Engine the
// model's function for 256 cells, whose call takes about as long for 1 node as for its 64.
constexpr int kCells = 1024;
constexpr int kBatch = 12;
constexpr int kAneCells = 256;
constexpr int kAneBatch = 64;
constexpr double kBudgetMs = 15;
constexpr double kSlowMs = 50;          // scoring slower than this ...
constexpr auto kRest = std::chrono::seconds(1);  // ... leaves the model out this long
constexpr int kThreads = 4;
constexpr size_t kOthersBefore = 4;   // whole-input candidates of other kinds before the sentences
constexpr int64_t kKeepSeconds = 60;  // the model stays this long after the last session's filter
// The written sentence (G1's C15): its width (on the CPU, where nodes cost time, and on the Neural
// Engine), the weight of the reading term, the margin in nats by which it must beat the chosen
// sentence, the share under which a reading is left out, and the table.
constexpr size_t kBeamWidth = 8;
constexpr size_t kAneBeamWidth = 20;
constexpr double kReadingWeight = 0.5;
constexpr double kBeamMargin = 1.0;
constexpr double kRareShare = 0.005;
constexpr char kCharacterTable[] = "dicts/zi.dict.yaml";  // 万象's; lm_rerank/characters names another
constexpr char kTermsFile[] = "personal.dict.yaml";  // the 个人词典
constexpr size_t kTermsBytes = 1 << 20;               // of it read at most
// nova-model release v1, gpt2.gguf.
constexpr off_t kModelSize = 116198144;
constexpr char kModelSha256[] = "b72e0c8728e05454677373c700aba7860c8595c589d73b39683e3de2671708e3";
// Core ML's form of the same model, next to the gguf: converted by tools/gguf_to_coreml.py and
// compiled, and the tables the backend reads itself. The app installs these exact files.
struct PinnedFile {
  const char* name;
  off_t size;
  const char* sha256;
};
constexpr PinnedFile kAneFiles[] = {
    {"gpt2_ane.mlmodelc/analytics/coremldata.bin", 243, "820f89a251bb654ac84d1447b2d73d81f1c86cc368257cb4fc70231db7e0cd21"},
    {"gpt2_ane.mlmodelc/coremldata.bin", 632, "ff2407070975a5403bc363f0e0b5dca9994d52c868d25fde740a4e55433cf748"},
    {"gpt2_ane.mlmodelc/model.mil", 413102, "20806682d9f925f550b6ebae13ac7f157e7da1fb4db98121278a1610d2bbed46"},
    {"gpt2_ane.mlmodelc/weights/weight.bin", 118681744, "24ad2d028fac78cb4b7b3112935d58479a7a9c03d67db800a36d5e52858560b1"},
    {"gpt2_ane_aux.bin", 37315264, "a221231284976f175725a9f4919daf06f2a5ad17bbc0f244406b8a298dbdab16"},
};

static double ms_since(Clock::time_point t) {
  return std::chrono::duration<double, std::milli>(Clock::now() - t).count();
}

static u32string decode(const string& s) {
  u32string out;
  for (size_t i = 0; i < s.size();) {
    unsigned char c = s[i];
    int n = c < 0x80 ? 1 : c < 0xe0 ? 2 : c < 0xf0 ? 3 : 4;
    char32_t cp = n == 1 ? c : c & (0x7f >> n);
    for (int k = 1; k < n && i + k < s.size(); k++) cp = (cp << 6) | (s[i + k] & 0x3f);
    out.push_back(cp);
    i += n;
  }
  return out;
}

static string encode(char32_t c) {
  string s;
  if (c < 0x80) {
    s += (char)c;
  } else if (c < 0x800) {
    s += (char)(0xc0 | (c >> 6));
    s += (char)(0x80 | (c & 0x3f));
  } else if (c < 0x10000) {
    s += (char)(0xe0 | (c >> 12));
    s += (char)(0x80 | ((c >> 6) & 0x3f));
    s += (char)(0x80 | (c & 0x3f));
  } else {
    s += (char)(0xf0 | (c >> 18));
    s += (char)(0x80 | ((c >> 12) & 0x3f));
    s += (char)(0x80 | ((c >> 6) & 0x3f));
    s += (char)(0x80 | (c & 0x3f));
  }
  return s;
}

static bool is_han(char32_t c) {
  return (c >= 0x4e00 && c <= 0x9fff) || (c >= 0x3400 && c <= 0x4dbf) || (c >= 0xf900 && c <= 0xfaff) ||
         (c >= 0x20000 && c <= 0x2ffff);
}

// Letters with tone marks (and ü) as the keys type them.
static const std::map<char32_t, char>& plain_letters() {
  static const auto* map = new std::map<char32_t, char>{
      {U'ā', 'a'}, {U'á', 'a'}, {U'ǎ', 'a'}, {U'à', 'a'}, {U'ē', 'e'}, {U'é', 'e'}, {U'ě', 'e'}, {U'è', 'e'},
      {U'ī', 'i'}, {U'í', 'i'}, {U'ǐ', 'i'}, {U'ì', 'i'}, {U'ō', 'o'}, {U'ó', 'o'}, {U'ǒ', 'o'}, {U'ò', 'o'},
      {U'ū', 'u'}, {U'ú', 'u'}, {U'ǔ', 'u'}, {U'ù', 'u'}, {U'ǖ', 'v'}, {U'ǘ', 'v'}, {U'ǚ', 'v'}, {U'ǜ', 'v'},
      {U'ü', 'v'}, {U'ń', 'n'}, {U'ň', 'n'}, {U'ǹ', 'n'}, {U'ḿ', 'm'}};
  return *map;
}

// A syllable of librime's code without tones, lower case, as the character table has it; "" when it
// has another letter.
static string toneless(const string& syllable) {
  string out;
  for (char32_t c : decode(syllable)) {
    if (c < 0x80) out += (char)(c >= 'A' && c <= 'Z' ? c + 32 : c);
    else if (auto it = plain_letters().find(c); it != plain_letters().end()) out += it->second;
    else return "";
  }
  return out;
}

// A reading in the character table as the keys type it: tone marks and other combining marks off,
// ü as v, lower case; "" unless that leaves letters a to z only.
static string plain_reading(const string& reading) {
  string out;
  bool bare_u = false;  // the last letter was a u without marks, which a combining diaeresis makes v
  for (char32_t c : decode(reading)) {
    if (c >= 0x300 && c <= 0x36f) {  // combining marks
      if (c == 0x308 && bare_u) out.back() = 'v';
      bare_u = false;
    } else if (c < 0x80) {
      if (!((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z'))) return "";
      out += (char)(c >= 'A' && c <= 'Z' ? c + 32 : c);
      bare_u = out.back() == 'u';
    } else {
      static const std::map<char32_t, char> kUpper = {
          {U'Ā', 'a'}, {U'Á', 'a'}, {U'Ǎ', 'a'}, {U'À', 'a'}, {U'Ē', 'e'}, {U'É', 'e'}, {U'Ě', 'e'}, {U'È', 'e'},
          {U'Ī', 'i'}, {U'Í', 'i'}, {U'Ǐ', 'i'}, {U'Ì', 'i'}, {U'Ō', 'o'}, {U'Ó', 'o'}, {U'Ǒ', 'o'}, {U'Ò', 'o'},
          {U'Ū', 'u'}, {U'Ú', 'u'}, {U'Ǔ', 'u'}, {U'Ù', 'u'}, {U'Ǖ', 'v'}, {U'Ǘ', 'v'}, {U'Ǚ', 'v'}, {U'Ǜ', 'v'},
          {U'Ü', 'v'}, {U'Ń', 'n'}, {U'Ň', 'n'}, {U'Ǹ', 'n'}, {U'Ḿ', 'm'}, {U'ê', 'e'}, {U'Ê', 'e'},
          {U'ế', 'e'}, {U'Ế', 'e'}, {U'ề', 'e'}, {U'Ề', 'e'}};
      auto it = plain_letters().find(c);
      if (it == plain_letters().end() && (it = kUpper.find(c)) == kUpper.end()) return "";
      out += it->second;
      bare_u = false;
    }
  }
  return out;
}

// A whole number as Python's int() reads one: spaces around, a sign; anything else isn't one.
static bool parse_weight(const string& s, long long* out) {
  size_t i = 0, n = s.size();
  while (i < n && (s[i] == ' ' || s[i] == '\t' || s[i] == '\r' || s[i] == '\v' || s[i] == '\f')) i++;
  while (n > i && (s[n - 1] == ' ' || s[n - 1] == '\t' || s[n - 1] == '\r' || s[n - 1] == '\v' || s[n - 1] == '\f'))
    n--;
  bool negative = false;
  if (i < n && (s[i] == '+' || s[i] == '-')) negative = s[i++] == '-';
  if (i == n) return false;
  long long value = 0;
  for (; i < n; i++) {
    if (s[i] < '0' || s[i] > '9' || value > 100000000000000LL) return false;
    value = value * 10 + (s[i] - '0');
  }
  *out = negative ? -value : value;
  return true;
}

struct Reading {
  int token;
  double lshare;  // ln of the reading's share of the character's use; 0 for its only reading
  string text;    // the character
};

// The prefix tree on one of two backends with the same answers (within FP16): Momonga's ggml TreeLM
// on the CPU, or Nova's AneTreeLM, Core ML on the Neural Engine, with gpt2_ane.mlmodelc and
// gpt2_ane_aux.bin from Nova's tools/gguf_to_coreml.py.
class Scorer {
 public:
  bool load_cpu(const string& path, int threads, int cells) {
    cpu_ = std::make_unique<nova_lm::TreeLM>();
    cpu_cells_ = cells;
    return cpu_->load(path, threads, cells);
  }
  bool load_ane(const string& path, int cells) {
    ane_ = std::make_unique<nova_lm::AneTreeLM>();
    return ane_->load(path, 0, cells);
  }
  bool is_ane() const { return ane_ != nullptr; }
  // The most nodes the tree holds: the cells asked for, or on the Neural Engine at most its model's
  // largest function's.
  int cap() const { return ane_ ? ane_->cap() : cpu_cells_; }
  const vector<string>& tokens() const { return ane_ ? ane_->tokens() : cpu_->tokens(); }
  int size() const { return ane_ ? ane_->size() : cpu_->size(); }
  void truncate(int keep) { ane_ ? ane_->truncate(keep) : cpu_->truncate(keep); }
  int add(int parent, int token) { return ane_ ? ane_->add(parent, token) : cpu_->add(parent, token); }
  // only_last: the context, whose inner nodes need no scores (the CPU skips their logits; Core ML
  // runs whole buckets anyway).
  void flush(bool only_last = false) { ane_ ? ane_->flush() : cpu_->flush(only_last); }
  float logp(int node, int token) { return ane_ ? ane_->logp(node, token) : cpu_->logp(node, token); }
  vector<int> compact(vector<char> keep) { return ane_ ? ane_->compact(std::move(keep)) : cpu_->compact(std::move(keep)); }

 private:
  std::unique_ptr<nova_lm::TreeLM> cpu_;
  std::unique_ptr<nova_lm::AneTreeLM> ane_;
  int cpu_cells_ = 0;
};

struct Model {
  Scorer lm;
  std::unordered_map<char32_t, int> vocab;
  int cls = -1, unk = -1;
  // Syllable without tones -> its characters in the table's order (by code point). Empty without
  // the character table: then the model only picks.
  std::unordered_map<string, vector<Reading>> readings;
  // By the backend: the tree's size (LM_RERANK_CELLS for tests; at most what the backend holds), the
  // most nodes of a call and the written sentence's width.
  int cells = kCells, batch = kBatch;
  size_t beam_width = kBeamWidth;
  // `tree` guards the rest: [CLS] and the context in cells 0.., then the sentence prefixes.
  std::mutex tree;
  vector<int> context;                          // empty until a context runs
  std::unordered_map<uint64_t, int> prefixes;  // (parent node, token) -> node
  uint64_t generation = 0;                      // new whenever nodes are dropped or moved
  // The recent batches of sentence nodes (not the context's), each counting half as much as the
  // one after it: the sums of the line through their nodes and times (weights, nodes, nodes²,
  // times, nodes × times), for a batch's fixed time and the time a node takes now; and when the
  // last one ended.
  double fit_w = 0, fit_n = 0, fit_nn = 0, fit_t = 0, fit_nt = 0;
  Clock::time_point batch_end;
};

// One model per process, shared by every session: loaded with the first filter, kept until a
// minute after the last.
struct State {
  std::mutex lock;  // held only briefly, never while the model runs
  std::shared_ptr<Model> model;
  string file;      // path, size and time of the model file (and the character table) that `model` or `failed` is for
  bool loading = false, failed = false;
  int filters = 0;
  uintptr_t idle = 0;  // how often `filters` fell to 0, so that a late release can tell
  vector<int> wanted;  // the context the background thread runs next
  bool running = false;
};

static State& state() {
  static State* s = new State;  // never destroyed: a background thread may outlive exit
  return *s;
}

static void release_if_idle(void* idle) {
  std::lock_guard<std::mutex> lock(state().lock);
  if (state().filters > 0 || state().idle != reinterpret_cast<uintptr_t>(idle)) return;
  state().model.reset();  // freed when a background thread lets go of it too
  state().file.clear();
}

static string trimmed(const string& s, const char* around = " \t") {
  size_t a = s.find_first_not_of(around), b = s.find_last_not_of(around);
  return a == string::npos ? string() : s.substr(a, b - a + 1);
}

// The words of the 个人词典 (personal.dict.yaml in the user folder, which the app imports into the
// schema's dictionary), as librime reads the file: after the header's "...", the column named text
// in the header's columns (the first by default). Of a file over 1 MB only the first MB counts, so
// that loading a schema stays quick; lines that aren't entries count for nothing.
static void read_terms(const string& path, Terms* terms) {
  int fd = open(path.c_str(), O_RDONLY);
  if (fd < 0) return;
  string data(kTermsBytes, '\0');
  size_t size = 0;
  for (ssize_t n; size < data.size() && (n = read(fd, &data[size], data.size() - size)) > 0;) size += (size_t)n;
  close(fd);
  data.resize(size);
  if (size == kTermsBytes) data.resize(data.rfind('\n') == string::npos ? 0 : data.rfind('\n') + 1);
  vector<string> columns;
  bool body = false, listing = false;
  size_t column = 0;
  for (size_t at = 0; at < data.size();) {
    size_t stop = std::min(data.find('\n', at), data.size());
    string line = data.substr(at, stop - at);
    at = stop + 1;
    if (!line.empty() && line.back() == '\r') line.pop_back();
    if (!body) {
      string item = trimmed(line);
      if (item == "...") {
        body = true;
        auto text = std::find(columns.begin(), columns.end(), "text");
        if (!columns.empty() && text == columns.end()) return;
        column = columns.empty() ? 0 : (size_t)(text - columns.begin());
      } else if (item.empty() || item[0] == '#') {
        // blank or a comment
      } else if (listing && item.compare(0, 2, "- ") == 0) {
        columns.push_back(trimmed(item.substr(2), " \t'\""));
      } else if ((listing = line.compare(0, 8, "columns:") == 0)) {
        string value = trimmed(line.substr(8));
        if (!value.empty() && value.front() == '[' && value.back() == ']') {
          listing = false;
          for (size_t a = 1, b; a < value.size(); a = b + 1) {
            b = std::min(value.find(',', a), value.size() - 1);
            if (string name = trimmed(value.substr(a, b - a), " \t'\""); !name.empty()) columns.push_back(name);
          }
        }
      }
      continue;
    }
    if (line.empty() || line[0] == '#') continue;
    size_t a = 0;
    for (size_t k = 0; k < column && a != string::npos; k++)
      if ((a = line.find('\t', a)) != string::npos) a++;
    if (a == string::npos) continue;
    size_t b = line.find('\t', a);
    string text = line.substr(a, b == string::npos ? string::npos : b - a);
    if (decode(text).size() >= 2) terms->insert(text);
  }
}

// The 个人词典's words, read when a schema loads, and again only when the file changed: the app
// redeploys after every change, which loads the schemas again.
static std::shared_ptr<const Terms> personal_terms(const string& path) {
  static std::mutex* lock = new std::mutex;
  static string* identity = new string;  // the file's when it was read
  static auto* terms = new std::shared_ptr<const Terms>(std::make_shared<Terms>());
  struct stat st;
  string now = stat(path.c_str(), &st) != 0 ? string()
               : path + "\n" + std::to_string(st.st_ino) + "\n" + std::to_string(st.st_size) + "\n" +
                     std::to_string(st.st_mtimespec.tv_sec) + "." + std::to_string(st.st_mtimespec.tv_nsec);
  std::lock_guard<std::mutex> guard(*lock);
  if (now != *identity) {
    auto fresh = std::make_shared<Terms>();
    if (!now.empty()) read_terms(path, fresh.get());
    *terms = std::move(fresh);
    *identity = now;
  }
  return *terms;
}

// The pinned files only: a damaged file would crash ggml, which trusts the sizes inside it, and
// Core ML's form is checked as strictly. The model stays memory-mapped while in use, so the app
// never writes into its files: it downloads to another name, checks, renames, and removes with
// unlink. Empty when the file (NAME, in the model's folder) is the one pinned; otherwise the cause.
static string checked(const string& path, const string& name, off_t size, const char* sha256) {
  int fd = open(path.c_str(), O_RDONLY);
  if (fd < 0) return name + (errno == ENOENT ? " is missing." : " can't be opened.");
  struct stat st;
  if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode)) return close(fd), name + " isn't a file.";
  if (st.st_size != size) return close(fd), name + " has another size.";
  CC_SHA256_CTX sha;
  CC_SHA256_Init(&sha);
  vector<char> buf(1 << 20);
  bool read_all = true;
  for (ssize_t n; (n = read(fd, buf.data(), buf.size())) != 0;) {
    if (n < 0 && errno == EINTR) continue;
    if (n < 0) {
      read_all = false;
      break;
    }
    CC_SHA256_Update(&sha, buf.data(), (CC_LONG)n);
  }
  close(fd);
  if (!read_all) return name + " can't be read.";
  unsigned char digest[CC_SHA256_DIGEST_LENGTH];
  CC_SHA256_Final(digest, &sha);
  char hex[2 * CC_SHA256_DIGEST_LENGTH + 1];
  for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) std::snprintf(hex + 2 * i, 3, "%02x", digest[i]);
  return strcmp(hex, sha256) ? name + " has another SHA-256." : string();
}

static bool exists(const string& path) {
  struct stat st;
  return stat(path.c_str(), &st) == 0;
}

// Whether Core ML lists a Neural Engine on this Mac (a virtual machine has none).
static bool neural_engine() {
  return !getenv("LM_RERANK_NO_NEURAL_ENGINE") && nova_lm::AneTreeLM::neural_engine();
}

// status in the model's folder, for the app (its LanguageModel.Status): STATUS, and the cause on a
// second line. Written under another name and renamed over the old one, only into a folder that is
// there.
static void write_status(const string& dir, const string& status, const string& cause) {
  struct stat st;
  if (stat(dir.c_str(), &st) != 0 || !S_ISDIR(st.st_mode)) return;
  string temporary = dir + "/.status-" + std::to_string(getpid());
  string text = status + "\n" + (cause.empty() ? "" : cause + "\n");
  int fd = open(temporary.c_str(), O_WRONLY | O_CREAT | O_TRUNC, 0644);
  if (fd < 0) return;
  bool ok = write(fd, text.data(), text.size()) == (ssize_t)text.size();
  ok = close(fd) == 0 && ok;
  if (!ok || rename(temporary.c_str(), (dir + "/status").c_str()) != 0) unlink(temporary.c_str());
}

// The character table (万象's, or the one lm_rerank/characters names: 雾凇's 8105 has the same
// columns): for every character, each reading as the keys type it and its share of the
// character's weight over all its readings (a weight of 0 counts as 1), as G1's readings.py (after
// Nova's rare_readings.py) wrote the table the written sentence was measured with, shares rounded to
// six digits like there. Kept: Han characters the model knows, readings with a share of 0.5% or more.
static void read_readings(Model& m, const string& path) {
  FILE* f = fopen(path.c_str(), "r");
  if (!f) return;
  std::map<char32_t, std::map<string, long long>> weights;
  bool body = false;
  char* buf = nullptr;
  size_t cap = 0;
  for (ssize_t n; (n = getline(&buf, &cap, f)) > 0;) {
    string line(buf, (size_t)n);
    if (line.compare(0, 3, "...") == 0) {
      body = true;
      continue;
    }
    if (!body || line[0] == '#') continue;
    while (!line.empty() && (line.back() == '\n' || line.back() == '\r')) line.pop_back();
    size_t a = line.find('\t'), b = a == string::npos ? a : line.find('\t', a + 1);
    if (b == string::npos) continue;
    size_t c = line.find('\t', b + 1);
    u32string character = decode(line.substr(0, a));
    long long weight;
    string code = plain_reading(line.substr(a + 1, b - a - 1));
    if (character.size() != 1 || code.empty() ||
        !parse_weight(line.substr(b + 1, c == string::npos ? string::npos : c - b - 1), &weight))
      continue;
    weights[character[0]][code] += weight;
  }
  free(buf);
  fclose(f);
  for (const auto& [character, codes] : weights) {
    long long total = 0;
    for (const auto& [code, weight] : codes) total += weight;
    auto known = is_han(character) ? m.vocab.find(character) : m.vocab.end();
    if (total <= 0 || known == m.vocab.end()) continue;
    for (const auto& [code, weight] : codes) {
      char digits[32];
      std::snprintf(digits, sizeof digits, "%.6g", (double)std::max(weight, 1LL) / (double)total);
      double share = strtod(digits, nullptr);
      if (share < kRareShare) continue;
      m.readings[code].push_back({known->second, share >= 1 ? 0.0 : std::log(share), encode(character)});
    }
  }
}

// The model on one backend, or nullptr when it doesn't load: Core ML's form (gpt2_ane.mlmodelc)
// on the Neural Engine, or the gguf on the CPU.
static std::shared_ptr<Model> loaded(const string& path, bool ane, const string& table) {
  auto m = std::make_shared<Model>();
  if (ane) m->cells = kAneCells, m->batch = kAneBatch, m->beam_width = kAneBeamWidth;
  if (const char* e = getenv("LM_RERANK_CELLS")) m->cells = std::max(64, atoi(e));
  bool ok = false;
  try {
    ok = ane ? m->lm.load_ane(path, m->cells) : m->lm.load_cpu(path, kThreads, m->cells);
  } catch (...) {
    ok = false;
  }
  const auto& tokens = ok ? m->lm.tokens() : vector<string>();
  for (int i = 0; i < (int)tokens.size(); i++) {
    if (tokens[i] == "[CLS]") m->cls = i;
    else if (tokens[i] == "[UNK]") m->unk = i;
    else if (u32string t = decode(tokens[i]); t.size() == 1) m->vocab.emplace(t[0], i);
  }
  if (!ok || m->cls < 0 || m->unk < 0) return nullptr;
  m->cells = m->lm.cap();  // fewer than asked when the Neural Engine's model has no function so large
  try {
    read_readings(*m, table);
  } catch (...) {
    m->readings.clear();
  }
  return m;
}

// The form whose files are in the model's folder: Core ML's where Core ML lists a Neural Engine,
// the gguf where Core ML's isn't there or can't run. A damaged file of Core ML's form stops it, and
// the gguf doesn't take its place: the app downloads Core ML's again.
static void load(string path, string table, string file) {
  const string dir = path.substr(0, path.rfind('/')), gguf = path.substr(path.rfind('/') + 1);
  const bool ane = exists(dir + "/gpt2_ane.mlmodelc") || exists(dir + "/gpt2_ane_aux.bin");
  std::shared_ptr<Model> m;
  string status = "failed none missing", cause = "Neither gpt2_ane.mlmodelc nor " + gguf + " is there.";
  if (ane && !neural_engine()) {
    status = "failed neural-engine unsupported", cause = "Core ML lists no Neural Engine on this Mac.";
  } else if (ane) {
    string bad;
    for (const auto& f : kAneFiles)
      if (bad.empty()) bad = checked(dir + "/" + f.name, f.name, f.size, f.sha256);
    if (!bad.empty())
      status = "failed neural-engine damaged", cause = bad;
    else if ((m = loaded(dir + "/gpt2_ane.mlmodelc", true, table)))
      status = "running neural-engine", cause = "";
    else
      status = "failed neural-engine unsupported", cause = "Core ML can't load gpt2_ane.mlmodelc.";
  }
  if (!m && exists(path) && (!ane || status == "failed neural-engine unsupported")) {
    if (string bad = checked(path, gguf, kModelSize, kModelSha256); !bad.empty())
      status = "failed cpu damaged", cause = bad;
    else if ((m = loaded(path, false, table)))
      status = "running cpu", cause = "";
    else
      status = "failed cpu damaged", cause = "ggml can't load " + gguf + ".";
  }
  {
    std::lock_guard<std::mutex> lock(state().lock);
    if (state().file != file) return;  // another file came meanwhile
    state().loading = false;
    if (!m) state().failed = true;
    else if (state().filters > 0) state().model = m;
  }
  write_status(dir, status, cause);
}

// [CLS] and the last characters of the text before the cursor, white space as one space.
static vector<int> context_tokens(const Model& m, const string& text) {
  u32string chars;
  for (char32_t c : text == "-" ? u32string() : decode(text)) {
    if (c < 0x20 || c == U' ' || c == U'\u3000' || c == U'\ufffc') {
      if (!chars.empty() && chars.back() != U' ') chars += U' ';
    } else if (c != U'\u200b' && c != U'\u200c' && c != U'\u200d' && c != U'\ufeff') {
      chars += c;
    }
  }
  vector<int> tokens{m.cls};
  for (size_t i = chars.size() > kContextChars ? chars.size() - kContextChars : 0; i < chars.size(); i++) {
    char32_t c = chars[i] >= U'A' && chars[i] <= U'Z' ? chars[i] + 32 : chars[i];  // a lower-case vocabulary
    auto it = m.vocab.find(c);
    tokens.push_back(it == m.vocab.end() ? m.unk : it->second);
  }
  return tokens;
}

// A new number each time any model's tree drops or moves nodes, so that a node id is good only for
// the tree it came from.
static uint64_t next_generation() {
  static std::atomic<uint64_t> n{0};
  return ++n;
}

// Under m.tree. A new context drops every prefix.
static void run_context(Model& m, const vector<int>& want) {
  m.context.clear();
  m.prefixes.clear();
  m.generation = next_generation();
  m.lm.truncate(0);
  int parent = -1;
  for (int t : want) parent = m.lm.add(parent, t);
  m.lm.flush(true);
  m.context = want;
}

// A batch's fixed time and the time a node takes now, in ms: the weighted least squares line
// through the recent batches' nodes and times. While their sizes are all alike, or where the line
// would give a negative time, it goes through 0 instead (a node takes their time over their nodes),
// or stays flat (every batch takes their mean time). 0 and 0 before the first batch.
static std::pair<double, double> batch_cost(const Model& m) {
  if (m.fit_n <= 0) return {0, 0};
  double spread = m.fit_w * m.fit_nn - m.fit_n * m.fit_n;
  if (spread > 1e-6 * m.fit_w * m.fit_nn) {
    double per = (m.fit_w * m.fit_nt - m.fit_n * m.fit_t) / spread;
    double fixed = (m.fit_t - per * m.fit_n) / m.fit_w;
    if (per < 0) return {m.fit_t / m.fit_w, 0};
    if (fixed >= 0) return {fixed, per};
  }
  return {0, m.fit_t / m.fit_n};
}

// Under m.tree: runs the sentence nodes added since the last run, `nodes` of them, and keeps the
// time they took. A probe's time takes the place of the old measure: the line is scaled to go
// through it, keeping its shape.
static void run_batch(Model& m, int nodes, bool probe) {
  auto start = Clock::now();
  m.lm.flush();
  if (nodes <= 0) return;
  m.batch_end = Clock::now();
  double ms = std::chrono::duration<double, std::milli>(m.batch_end - start).count();
  auto [fixed, per] = batch_cost(m);
  if (double was = fixed + per * nodes; probe && was > 0) {
    m.fit_t *= ms / was;
    m.fit_nt *= ms / was;
  }
  m.fit_w = m.fit_w / 2 + 1;
  m.fit_n = m.fit_n / 2 + nodes;
  m.fit_nn = m.fit_nn / 2 + (double)nodes * nodes;
  m.fit_t = m.fit_t / 2 + ms;
  m.fit_nt = m.fit_nt / 2 + nodes * ms;
}

// Under m.tree: every prefix goes, the context stays.
static void drop_prefixes(Model& m) {
  m.lm.truncate((int)m.context.size());
  m.prefixes.clear();
  m.generation = next_generation();
}

// The background thread: runs the newest wanted context until none is left.
static void run_contexts(std::shared_ptr<Model> m) {
  for (;;) {
    vector<int> want;
    {
      std::lock_guard<std::mutex> lock(state().lock);
      want = state().wanted;
    }
    {
      std::lock_guard<std::mutex> tree(m->tree);
      if (m->context != want) {
        try {
          run_context(*m, want);
        } catch (...) {
          m->context.clear();
        }
      }
    }
    std::lock_guard<std::mutex> lock(state().lock);
    if (state().wanted == want) {
      state().running = false;
      return;
    }
  }
}

static void want_context(const std::shared_ptr<Model>& m, vector<int> want) {
  std::lock_guard<std::mutex> lock(state().lock);
  state().wanted = std::move(want);
  if (state().running) return;
  state().running = true;
  std::thread(run_contexts, m).detach();
}

// A phrase's syllable splitter, which librime keeps for its sentences (protected in Phrase).
struct PhraseAccess : rime::Phrase {
  static const rime::an<rime::PhraseSyllabifier>& of(const rime::Phrase& p) { return p.*(&PhraseAccess::syllabifier_); }
};

// librime's own sentences, which script_translator made: other components may use the type name.
// Sets `corrected` when one of its syllables is a guess of 拼音容错.
static bool librime_sentence(const rime::Candidate& c, bool* corrected) {
  if (c.type() != "sentence" || strcmp(typeid(c).name(), "N4rime8SentenceE")) return false;
  const auto& s = static_cast<const rime::Sentence&>(c);
  auto* syllabifier = PhraseAccess::of(s).get();
  if (!syllabifier || strcmp(typeid(*syllabifier).name(), "N4rime17ScriptSyllabifierE")) return false;
  *corrected = static_cast<rime::ScriptSyllabifier*>(syllabifier)->IsCorrection(s.code(), s.end() - s.start());
  return true;
}

// A word or sentence of script_translator's for exactly the typed syllables (no completion), of Han
// characters only: their number in `chars`, and in `corrected` whether a syllable is a guess of 拼音容错.
static bool script_word(const rime::Candidate& c, bool* corrected, size_t* chars) {
  const char* name = typeid(c).name();
  if (strcmp(name, "N4rime6PhraseE") && strcmp(name, "N4rime8SentenceE")) return false;
  const auto& p = static_cast<const rime::Phrase&>(c);
  auto* syllabifier = PhraseAccess::of(p).get();
  if (!syllabifier || strcmp(typeid(*syllabifier).name(), "N4rime17ScriptSyllabifierE") || !p.is_exact_match())
    return false;
  u32string text = decode(p.text());
  if (text.empty() || !std::all_of(text.begin(), text.end(), is_han)) return false;
  *corrected = static_cast<rime::ScriptSyllabifier*>(syllabifier)->IsCorrection(p.code(), p.end() - p.start());
  *chars = text.size();
  return true;
}

// Whether a word of librime's sentence is the person's own: of two or more characters, picked at
// least once or in the 个人词典.
static bool own_word(const rime::DictEntry& e, const Terms& terms) {
  return decode(e.text).size() >= 2 && (e.commit_count > 0 || terms.count(e.text));
}

// The words of one of librime's sentences, each where it starts and ends in the input. With
// `terms`, only the person's own words (own_word).
struct Word {
  size_t start, end;
  string text;
  rime::Code code;
  bool operator==(const Word& o) const {
    return start == o.start && end == o.end && text == o.text && code == o.code;
  }
};
static vector<Word> words(const rime::Candidate& sentence, const Terms* terms) {
  const auto& s = static_cast<const rime::Sentence&>(sentence);  // librime_sentence checked the class
  vector<Word> out;
  size_t at = 0;
  for (size_t i = 0; i < s.components().size() && i < s.word_lengths().size(); i++) {
    const auto& e = s.components()[i];
    size_t end = at + s.word_lengths()[i];
    if (!terms || own_word(e, *terms)) out.push_back({at, end, e.text, e.code});
    at = end;
  }
  return out;
}

// An engine nobody types into, for the second translator: it hears none of the real commits,
// deletions or keys, so it never learns a word twice, deletes a second one or ends the user
// dictionary's transaction (Backspace right after a commit forgets what it learned). Its schema
// is the real one with its own translator part: up to `sentences` sentences, and without
// 拼音容错's corrector only of what was typed. librime copies the nodes it writes to, so the real
// schema stays as it is; the dictionaries and the user's words are the same.
struct QuietEngine : rime::Engine {
  QuietEngine(const rime::Schema& real, int sentences) {
    auto* config = new rime::Config;
    config->SetItem("", real.config()->GetMap(""));
    config->SetInt("translator/max_sentences", sentences);
    config->SetDouble("translator/sentence_cutoff_threshold", 100);  // as many as asked for
    config->SetBool("translator/enable_correction", false);
    config->SetBool("translator/contextual_suggestions", false);
    config->SetBool("translator/enable_word_completion", false);
    schema_.reset(new rime::Schema(real.schema_id(), config));
  }
};

// The rest of the menu without the text the model put first.
class Without : public rime::Translation {
 public:
  Without(rime::an<rime::Translation> rest, string text) : rest_(std::move(rest)), text_(std::move(text)) {
    Skip();
  }
  bool Next() override {
    if (exhausted()) return false;
    rest_->Next();
    Skip();
    return true;
  }
  rime::an<rime::Candidate> Peek() override { return exhausted() ? nullptr : rest_->Peek(); }

 private:
  void Skip() {
    while (!rest_->exhausted() && rest_->Peek() && rest_->Peek()->text() == text_) rest_->Next();
    set_exhausted(rest_->exhausted());
  }
  rime::an<rime::Translation> rest_;
  string text_;
};

class LmRerankFilter : public rime::Filter {
 public:
  explicit LmRerankFilter(const rime::Ticket& ticket) : Filter(ticket) {
    if (name_space_ == "filter") name_space_ = "lm_rerank";
    string model = "lm_rerank/gpt2.gguf", characters = kCharacterTable;
    int sentences = kSentences;
    if (auto* config = engine_->schema() ? engine_->schema()->config() : nullptr) {
      config->GetString(name_space_ + "/model", &model);
      config->GetString(name_space_ + "/characters", &characters);
      config->GetInt(name_space_ + "/sentences", &sentences);
      config->GetBool(name_space_ + "/report", &report_);
      if (sentences > 0) {
        quiet_.reset(new QuietEngine(*engine_->schema(), sentences));
        if (auto* component = rime::Translator::Require("script_translator"))
          sentences_.reset(component->Create(rime::Ticket(quiet_.get(), "translator")));
      }
      // As script_translator reads them: for the written sentence's syllables, words and comment.
      if (!config->GetString("translator/delimiter", &delimiters_)) config->GetString("speller/delimiter", &delimiters_);
      if (delimiters_.empty()) delimiters_ = " ";
      config->GetBool("translator/enable_completion", &completion_);
      config->GetBool("translator/strict_spelling", &strict_);
      config->GetInt("translator/spelling_hints", &spelling_hints_);
      config->GetBool("translator/always_show_comments", &always_comments_);
      comment_format_.Load(config->GetList("translator/comment_format"));
      for (size_t i = 0, n = config->GetListSize("translator/dictionary_exclude"); i < n; i++)
        if (string word; config->GetString("translator/dictionary_exclude/@" + std::to_string(i), &word))
          blacklist_.insert(word);
      if (auto* component = rime::Dictionary::Require("dictionary")) {
        dict_.reset(component->Create(rime::Ticket(engine_, "translator")));
        if (dict_ && (!dict_->Load() || !dict_->prism())) dict_.reset();
      }
    }
    auto user = rime::Service::instance().deployer().user_data_dir;
    if (!model.empty() && model[0] != '/') model = (user / model).string();
    path_ = model;
    if (characters.empty()) characters = kCharacterTable;
    table_ = characters[0] == '/' ? characters : (user / characters).string();
    terms_ = personal_terms((user / kTermsFile).string());
    sync_ = getenv("LM_RERANK_SYNC") != nullptr;
    if (const char* e = getenv("LM_RERANK_BUDGET_MS")) budget_ms_ = atof(e);
    if (const char* e = getenv("LM_RERANK_SLOW_MS")) slow_ms_ = atof(e);
    auto signature = [](const string& path) {
      struct stat st;
      return stat(path.c_str(), &st) == 0
                 ? path + "\n" + std::to_string(st.st_size) + "\n" + std::to_string(st.st_mtimespec.tv_sec)
                 : string();
    };
    // Either form's files, whichever are there: new ones load the model again, and so does a new
    // character table. Without any, every new filter looks again, and the load says what's missing.
    const string dir = path_.substr(0, path_.rfind('/'));
    string file;
    for (const string& p : {path_, dir + "/gpt2_ane_aux.bin", dir + "/gpt2_ane.mlmodelc/weights/weight.bin"})
      if (string id = signature(p); !id.empty()) file += id + "\n";
    if (!file.empty()) file += signature(table_);
    {
      std::lock_guard<std::mutex> lock(state().lock);
      ++state().filters;
      if (state().file != file || file.empty()) {
        state().file = file;
        state().model.reset();
        state().loading = false;
        state().failed = false;
      }
    }
    Acquire();
    notifier_ = engine_->context()->property_update_notifier().connect(
        [this](rime::Context* ctx, const string& name) {
          if (name == kProperty) TakeContext(ctx);
        });
  }

  ~LmRerankFilter() override {
    notifier_.disconnect();
    std::lock_guard<std::mutex> lock(state().lock);
    // Sessions come and go, and a redeploy replaces them all: the model goes only when 长句增强
    // has been gone for a while.
    if (--state().filters == 0)
      dispatch_after_f(dispatch_time(DISPATCH_TIME_NOW, kKeepSeconds * NSEC_PER_SEC),
                       dispatch_get_global_queue(QOS_CLASS_UTILITY, 0),
                       reinterpret_cast<void*>(++state().idle), release_if_idle);
  }

  bool AppliesToSegment(rime::Segment* segment) override {
    // Every new menu starts without the model's sentence, also where this filter sits out.
    SetFront(string());
    start_ = segment->start;
    end_ = segment->end;
    tags_ = segment->tags;
    return segment->HasTag("abc");
  }

  rime::an<rime::Translation> Apply(rime::an<rime::Translation> translation,
                                    rime::CandidateList* candidates) override {
    if (!translation) return translation;
    return Unsplit(Rerank(translation));
  }

 private:
  // The model's step: its choice in front of librime's, or the menu as it is.
  rime::an<rime::Translation> Rerank(const rime::an<rime::Translation>& translation) {
    if (auto shown = ApplyShort(translation)) return shown;
    // Whole-input candidates up to librime's sentence, which comes after at most a few others.
    vector<rime::an<rime::Candidate>> pulled;
    bool found = false, corrected = false;
    while (!found && pulled.size() <= kOthersBefore && !translation->exhausted()) {
      auto c = translation->Peek();
      if (!c || c->start() != start_ || c->end() != end_) break;
      found = librime_sentence(*c, &corrected);
      pulled.push_back(c);
      translation->Next();
    }
    // A word for the whole input after librime's sentence, such as 你好 guessed for "nihap", would
    // go down behind the model's: the menu stays as it is.
    auto next = found && !translation->exhausted() ? translation->Peek() : nullptr;
    bool word = next && next->start() == start_ && next->end() == end_ &&
                (next->type() == "phrase" || next->type() == "user_phrase");
    if (!found || word) Report(word ? "word" : "no choice", Clock::now());  // no older report stays
    if (pulled.empty()) return translation;
    auto chosen = found && !word ? Choose(pulled, corrected) : nullptr;
    auto head = rime::New<rime::FifoTranslation>();
    for (size_t i = 0; i < pulled.size(); i++) {
      if (chosen && i + 1 == pulled.size()) head->Append(chosen);
      head->Append(pulled[i]);
    }
    if (!chosen) return head + translation;
    SetFront(std::to_string(start_) + " " + std::to_string(end_) + " " + chosen->text());
    return head + rime::New<Without>(translation, chosen->text());
  }

  // Rule S (see the top): the first page, with split readings behind whole ones of the same letters.
  rime::an<rime::Translation> Unsplit(rime::an<rime::Translation> translation) {
    if (!dict_ || !translation || translation->exhausted()) return translation;
    const size_t size = std::max(engine_->schema()->page_size(), 1);  // the menu's, as librime pages it
    vector<rime::an<rime::Candidate>> page;
    while (page.size() < size && !translation->exhausted()) {
      auto c = translation->Peek();
      if (!c) break;
      page.push_back(c);
      translation->Next();
    }
    const string& input = engine_->context()->input();
    rime::SyllableGraph graph;
    if (start_ < end_ && end_ <= input.size())
      rime::Syllabifier(delimiters_, completion_, strict_)
          .BuildSyllableGraph(input.substr(start_, end_ - start_), *dict_->prism(), &graph);
    vector<Cut> cuts;
    for (const auto& c : page) cuts.push_back(CutOf(c, graph));
    size_t moved = 0;
    for (size_t i = 0; i < page.size(); i++) {
      if (!cuts[i].script || cuts[i].pinned || cuts[i].splits.empty()) continue;
      // The whole readings of the same letters after it, up to a candidate that never moves. One goes
      // in front only with the 个人词典's words of those it passes, over the same letters.
      vector<size_t> whole;
      vector<Word> keep = cuts[i].own;
      for (size_t j = i + 1; j < page.size() && cuts[j].script && !cuts[j].pinned; j++) {
        if (page[j]->start() == page[i]->start() && page[j]->end() == page[i]->end() && cuts[j].splits.empty() &&
            !cuts[j].guess && ReadsWhole(cuts[j], cuts[i]) && Keeps(cuts[j], keep))
          whole.push_back(j);
        else
          keep.insert(keep.end(), cuts[j].own.begin(), cuts[j].own.end());
      }
      if (whole.empty()) continue;
      vector<rime::an<rime::Candidate>> order(page.begin(), page.begin() + i);
      vector<Cut> order_cuts(cuts.begin(), cuts.begin() + i);
      for (size_t j : whole) order.push_back(page[j]), order_cuts.push_back(cuts[j]);
      for (size_t j = i; j < page.size(); j++)
        if (std::find(whole.begin(), whole.end(), j) == whole.end()) order.push_back(page[j]), order_cuts.push_back(cuts[j]);
      page.swap(order);
      cuts.swap(order_cuts);
      moved += whole.size();
      i += whole.size();  // to the split reading, now behind them
    }
    if (moved) {
      auto* ctx = engine_->context();
      // The model's sentence, when it named one, is no longer in front.
      const string front = ctx->get_property(kFront);
      if (!front.empty() && front != std::to_string(start_) + " " + std::to_string(end_) + " " + page[0]->text())
        SetFront(string());
      if (report_) ctx->set_property("lm_rerank", ctx->get_property("lm_rerank") + " split=" + std::to_string(moved));
    }
    auto head = rime::New<rime::FifoTranslation>();
    for (const auto& c : page) head->Append(c);
    if (translation->exhausted()) return head;
    return head + translation;
  }

  // A candidate's syllables as rule S reads them.
  struct Cut {
    bool script = false;  // script_translator's word or sentence, with its syllables
    bool pinned = false;  // a word of the 个人词典: never moves
    bool guess = false;   // a syllable that the schema's spelling has only as a correction, or not as typed
    vector<size_t> at;    // where its syllables start and end in the segment's input
    vector<rime::SpellingType> types;
    // Letters of a complete syllable that it reads as an initial and the next syllable: from, to.
    vector<std::pair<size_t, size_t>> splits;
    vector<Word> parts;  // its words (a sentence's, or itself), where they are in the segment's input
    vector<Word> own;    // those of two or more characters in the 个人词典
  };

  Cut CutOf(const rime::an<rime::Candidate>& c, const rime::SyllableGraph& graph) {
    Cut cut;
    cut.pinned = terms_ && terms_->count(c->text());
    auto phrase = rime::As<rime::Phrase>(rime::Candidate::GetGenuineCandidate(c));
    if (!phrase) return cut;
    auto* syllabifier = PhraseAccess::of(*phrase).get();
    if (!syllabifier || strcmp(typeid(*syllabifier).name(), "N4rime17ScriptSyllabifierE")) return cut;
    const rime::Spans spans = phrase->spans();
    const rime::Code& code = phrase->code();
    if (code.empty() || spans.Count() != code.size() || spans.start() < start_) return cut;
    for (size_t v = spans.start();;) {
      cut.at.push_back(v - start_);
      size_t next = spans.NextStop(v);
      if (next == v) break;
      v = next;
    }
    if (cut.at.size() != code.size() + 1) return cut;
    for (size_t k = 0; k < code.size(); k++) {
      const rime::EdgeProperties* e = Edge(graph, cut.at[k], cut.at[k + 1], code[k]);
      if (!e || e->is_correction) cut.guess = true;
      cut.types.push_back(e ? e->type : rime::kInvalidSpelling);
    }
    for (size_t k = 0; k + 1 < code.size(); k++)
      if (cut.types[k] == rime::kAbbreviation && Complete(graph, cut.at[k], cut.at[k + 2]))
        cut.splits.emplace_back(cut.at[k], cut.at[k + 2]);
    const size_t from = phrase->start() - start_;
    const rime::Phrase& p = *phrase;
    if (!strcmp(typeid(p).name(), "N4rime8SentenceE")) {
      for (auto& w : words(p, nullptr)) cut.parts.push_back({from + w.start, from + w.end, w.text, w.code});
    } else {
      cut.parts.push_back({from, phrase->end() - start_, phrase->text(), code});
    }
    if (terms_)
      for (const auto& w : cut.parts)
        if (decode(w.text).size() >= 2 && terms_->count(w.text)) cut.own.push_back(w);
    cut.script = true;
    return cut;
  }

  // Whether `cut` has each of these words over the same letters.
  static bool Keeps(const Cut& cut, const vector<Word>& own) {
    for (const auto& w : own)
      if (std::find(cut.parts.begin(), cut.parts.end(), w) == cut.parts.end()) return false;
    return true;
  }

  static const rime::EdgeProperties* Edge(const rime::SyllableGraph& graph, size_t from, size_t to,
                                          rime::SyllableId id) {
    auto ends = graph.edges.find(from);
    if (ends == graph.edges.end()) return nullptr;
    auto spellings = ends->second.find(to);
    if (spellings == ends->second.end()) return nullptr;
    auto e = spellings->second.find(id);
    return e == spellings->second.end() ? nullptr : &e->second;
  }

  // Whether the letters from..to spell one complete syllable: in full, or by a fuzzy rule (模糊拼音),
  // as the schema spells it, and not only as a correction.
  static bool Complete(const rime::SyllableGraph& graph, size_t from, size_t to) {
    auto ends = graph.edges.find(from);
    if (ends == graph.edges.end()) return false;
    auto spellings = ends->second.find(to);
    if (spellings == ends->second.end()) return false;
    for (const auto& [id, e] : spellings->second)
      if (e.type <= rime::kFuzzySpelling && !e.is_correction) return true;
    return false;
  }

  // Whether `whole` reads the letters of each of `split`'s splits as whole syllables of its own.
  static bool ReadsWhole(const Cut& whole, const Cut& split) {
    for (const auto& [from, to] : split.splits) {
      auto a = std::find(whole.at.begin(), whole.at.end(), from), c = std::find(whole.at.begin(), whole.at.end(), to);
      if (a == whole.at.end() || c == whole.at.end()) return false;
      for (auto k = a - whole.at.begin(); k < c - whole.at.begin(); k++)
        if (whole.types[k] > rime::kFuzzySpelling) return false;
    }
    return true;
  }

  struct Item {
    rime::an<rime::Candidate> sentence;
    bool corrected;
    vector<int> tokens;
    double score = -INFINITY;
  };

  // The written sentence's syllables (from librime's sentence) and the person's characters in them.
  struct Plan {
    vector<string> syllables;  // without tones, as the character table has them
    vector<int> pins;          // the token of the person's own word's character there, else -1
    vector<string> pin_texts;
  };

  // One of the beam's sentences so far.
  struct Hyp {
    string text;
    double lm = 0, reading = 0;
    int from = -1;   // the sentence one character shorter: its place in the step before (the root's: 0)
    int token = -1;  // the last character
    int node = -1;   // the last character's node, once it has run and while the tree keeps it
  };

  // What the beam did on earlier keys. Its scores hold for the same context and picked text; the
  // tree may drop or move its nodes meanwhile, and a dropped one runs again when it is needed.
  struct Beam {
    vector<int> context, picked;  // the model's context and the picked text, as tokens
    uint64_t generation = 0;      // the tree's, for the nodes
    vector<Hyp> root;             // the empty sentence; its node is the picked text's last
    vector<string> syllables;
    vector<int> pins;
    vector<vector<Hyp>> steps;    // steps[i]: the best after syllables 0..i
    bool restarted = false;       // the tree started over since the beam last covered the plan
  };

  // The beam's steps from syllable k on that the last plan change cut off, as when librime's sentence
  // reads an early syllable another way for one key (说 "shuo" or 生活 "s'huo") and back at the next.
  // The steps before k are the beam's own. When a later plan reads those syllables the old way again,
  // they come back instead of being redone a syllable per key.
  struct Alt {
    size_t k = 0;
    vector<vector<Hyp>> steps;
    vector<string> syllables;
    vector<int> pins;
  };

  enum class BeamEnd { kDone, kTime, kFull, kNone };

  std::shared_ptr<Model> Acquire() {
    std::unique_lock<std::mutex> lock(state().lock);
    if (state().model || state().loading || state().failed) return state().model;
    state().loading = true;
    string path = path_, table = table_, file = state().file;
    if (!sync_) {
      std::thread(load, path, table, file).detach();
      return nullptr;
    }
    lock.unlock();
    load(path, table, file);
    lock.lock();
    return state().model;
  }

  // What was already picked in this composition, before this segment, as it was committed but in
  // 简体: 繁体字's conversion is undone, other filters' changes (an emoji, a replacement) stay.
  string Picked() const {
    string text;
    for (const auto& segment : engine_->context()->composition())
      if (segment.end <= start_ && segment.status >= rime::Segment::kSelected)
        if (auto c = segment.GetSelectedCandidate()) text += Unconverted(c)->text();
    return text;
  }

  // The candidate under librime's simplifier as it converts to 繁体: it puts its text in a shadow of
  // the candidate it converts, with Han characters in the place of Han characters. Its other uses
  // (emoji) and other filters' shadows change more, and stay.
  static rime::an<rime::Candidate> Unconverted(rime::an<rime::Candidate> c) {
    if (auto unique = rime::As<rime::UniquifiedCandidate>(c)) c = unique->items().front();
    while (auto shadow = rime::As<rime::ShadowCandidate>(c)) {
      u32string text = decode(shadow->text()), inner = decode(shadow->item()->text());
      if (text.size() != inner.size()) break;
      for (size_t i = 0; i < text.size(); i++)
        if (text[i] != inner[i] && !(is_han(text[i]) && is_han(inner[i]))) return c;
      c = shadow->item();
    }
    return c;
  }

  // Only a change, since every change of a property notifies the input method.
  void SetFront(const string& value) {
    auto* ctx = engine_->context();
    if (ctx->get_property(kFront) != value) ctx->set_property(kFront, value);
  }

  void TakeContext(rime::Context* ctx) {
    std::shared_ptr<Model> m;
    {
      std::lock_guard<std::mutex> lock(state().lock);
      m = state().model;
    }
    if (m && !sync_) want_context(m, context_tokens(*m, ctx->get_property(kProperty)));
  }

  // The sentence to put in front of librime's, the last of `pulled`: the model's choice among it and
  // the second translator's, or its own, or none.
  rime::an<rime::Candidate> Choose(const vector<rime::an<rime::Candidate>>& pulled, bool corrected) {
    auto t0 = Clock::now();
    if (t0 < resting_until_) return Report("resting", t0), nullptr;
    auto m = Acquire();
    if (!m) return Report("no model", t0), nullptr;  // loading, missing or damaged
    std::unique_lock<std::mutex> tree(m->tree, std::try_to_lock);
    if (!tree) return Report("busy", t0), nullptr;
    auto want = context_tokens(*m, engine_->context()->get_property(kProperty));
    if (m->context != want) {
      if (!sync_) {
        tree.unlock();
        want_context(m, std::move(want));
        return Report("context", t0), nullptr;
      }
      try {
        run_context(*m, want);
      } catch (...) {
        m->context.clear();
        return Report("failed", t0), nullptr;
      }
    }
    vector<int> picked = context_tokens(*m, Picked());
    picked.erase(picked.begin());  // [CLS]
    SyncBeam(*m, picked);
    // Sentences the model can score: at least 3 characters, all of them Han ones it knows.
    vector<Item> items;
    auto add = [&](const rime::an<rime::Candidate>& sentence, bool guess) {
      Item item{sentence, guess, picked};
      u32string text = decode(sentence->text());
      for (char32_t c : text) {
        auto it = m->vocab.find(c);
        if (!is_han(c) || it == m->vocab.end()) break;
        item.tokens.push_back(it->second);
      }
      if (text.size() >= kMinChars && item.tokens.size() == picked.size() + text.size())
        items.push_back(std::move(item));
    };
    add(pulled.back(), corrected);
    if (items.empty()) return Report("unscored", t0), nullptr;  // nothing to compare with
    beam_steps_ = beam_new_ = 0;
    dropped_ = 0;
    end_ms_ = next_ms_ = 0;
    probe_ = probing_ = false;
    // A Mac this busy or slow needs the time for typing: after a key that took the filter more than
    // slow_ms_, the second translator's sentences included, the model sits out for a while.
    auto brake = [&]() {
      if (ms_since(t0) > slow_ms_) resting_until_ = Clock::now() + kRest;
    };
    // The others need the person's own words in librime's, where librime has them.
    auto kept = words(*pulled.back(), terms_.get());
    size_t left_out = 0;
    bool skipped = false;
    for (auto& [sentence, guess] : More(pulled, t0, &skipped)) {
      auto own = kept.empty() ? vector<Word>() : words(*sentence, nullptr);
      auto has = [&](const Word& w) { return std::find(own.begin(), own.end(), w) != own.end(); };
      if (std::all_of(kept.begin(), kept.end(), has)) add(sentence, guess); else left_out++;
    }
    // The written sentence goes over librime's syllables, so not over a guess of 拼音容错.
    Plan plan;
    bool beam = !corrected && MakePlan(*m, *pulled.back(), &plan);
    if (items.size() < 2 && !beam)
      return brake(), Report(skipped ? "time" : left_out ? "learned" : "unscored", t0), nullptr;
    size_t done = 0;
    BeamEnd end = BeamEnd::kTime;
    try {
      done = OneCall(*m, items, beam ? &plan : nullptr, t0, &end);
    } catch (...) {
      m->context.clear();
      return Report("failed", t0), nullptr;
    }
    brake();
    // librime's competes even as a guess; the other guesses never move up.
    const Item* best = &items[0];
    size_t guesses = items[0].corrected;
    for (size_t k = 1; k < done; k++) {
      guesses += items[k].corrected;
      if (!items[k].corrected && items[k].score > best->score) best = &items[k];
    }
    rime::an<rime::Candidate> shown = best == &items[0] ? nullptr : best->sentence;
    const char* written = !beam                    ? "off"
                          : end == BeamEnd::kTime ? "time"
                          : end == BeamEnd::kFull ? "full"
                          : end == BeamEnd::kNone ? "none"
                                                  : "lost";
    double written_score = 0;
    if (beam && end == BeamEnd::kDone) {
      const auto& last = beam_.steps.back();
      const Hyp& top = *std::max_element(last.begin(), last.end(), [](const Hyp& x, const Hyp& y) {
        return x.lm + kReadingWeight * x.reading < y.lm + kReadingWeight * y.reading;
      });
      written_score = top.lm + kReadingWeight * top.reading;
      if (written_score > best->score + kBeamMargin) {
        auto own = Written(pulled, top.text, items);
        written = own ? "won" : "unlisted";
        if (own) shown = std::find(pulled.begin(), pulled.end(), own) == pulled.end() ? own : nullptr;
      }
    }
    if (report_) {
      auto cost = batch_cost(*m);
      char line[384];
      std::snprintf(line, sizeof line,
                    "ms=%.2f items=%zu done=%zu moved=%d new=%d nodes=%d ctx=%zu picked=%zu learned=%zu beam=%s "
                    "steps=%zu bnew=%zu drop=%d guesses=%zu more=%d end=%.2f next=%.2f probe=%d fixed=%.2f "
                    "per=%.3f best=%.4f top=%.4f calls=%d behind=%d alt=%d",
                    ms_since(t0), items.size(), done, shown != nullptr, new_nodes_, m->lm.size(),
                    m->context.size(), picked.size(), kept.size(), written, beam_steps_, beam_new_, dropped_,
                    guesses, !skipped, end_ms_, next_ms_, probe_, cost.first, cost.second, done ? best->score : 0.0,
                    written_score, calls_, beam ? behind_ : 0, alt_back_);
      engine_->context()->set_property("lm_rerank", line);
    }
    return shown;
  }

  // A short input: librime's first candidate for the whole input is its word, or sentence, of 1 to
  // kShortChars characters. Its first kShortPull candidates for the whole input (kShortPullOne for
  // one character) come out of the translation, and the model's choice among those words of as many
  // characters goes in front (see ChooseShort); the others follow in librime's order. nullptr for
  // any other input, and then nothing was taken from the translation.
  rime::an<rime::Translation> ApplyShort(const rime::an<rime::Translation>& translation) {
    auto first = translation->Peek();
    bool corrected = false;
    size_t chars = 0;
    if (!first || first->start() != start_ || first->end() != end_ || !script_word(*first, &corrected, &chars) ||
        chars > kShortChars)
      return nullptr;
    const size_t pull = chars == 1 ? kShortPullOne : kShortPull;
    vector<rime::an<rime::Candidate>> pulled;
    while (pulled.size() < pull && !translation->exhausted()) {
      auto c = translation->Peek();
      if (!c || c->start() != start_ || c->end() != end_) break;
      pulled.push_back(c);
      translation->Next();
    }
    size_t chosen = ChooseShort(pulled, chars);
    auto head = rime::New<rime::FifoTranslation>();
    head->Append(pulled[chosen]);
    for (size_t i = 0; i < pulled.size(); i++)
      if (i != chosen) head->Append(pulled[i]);
    if (chosen > 0) SetFront(std::to_string(start_) + " " + std::to_string(end_) + " " + pulled[chosen]->text());
    return head + translation;
  }

  // The place in `pulled` of the word to put first, 0 (librime's first) to leave the menu as it is:
  // the best of its words of `chars` characters that the model knows by log p(word | text before the
  // cursor, what was picked), from this key's one call; for one character plus ln P(reading |
  // character) from the character table (ReadingShare). A word of one character needs no node, as
  // the context's last one has its scores; for two, the call runs the first characters. librime's
  // first competes even as a guess, and with no share when the table hasn't its reading; other
  // guesses, and other characters without their reading there, never move up. Nothing moves without
  // text before and nothing picked, for one character without the table, or when librime's first is
  // the person's own word.
  size_t ChooseShort(const vector<rime::an<rime::Candidate>>& pulled, size_t chars) {
    auto t0 = Clock::now();
    if (t0 < resting_until_) return Report("resting", t0), 0;
    auto m = Acquire();
    if (!m) return Report("no model", t0), 0;
    std::unique_lock<std::mutex> tree(m->tree, std::try_to_lock);
    if (!tree) return Report("busy", t0), 0;
    auto want = context_tokens(*m, engine_->context()->get_property(kProperty));
    if (m->context != want) {
      if (!sync_) {
        tree.unlock();
        want_context(m, std::move(want));
        return Report("context", t0), 0;
      }
      try {
        run_context(*m, want);
      } catch (...) {
        m->context.clear();
        return Report("failed", t0), 0;
      }
    }
    vector<int> picked = context_tokens(*m, Picked());
    picked.erase(picked.begin());  // [CLS]
    if (m->context.size() <= 1 && picked.empty()) return Report("short no context", t0), 0;
    if (chars == 1 && (m->readings.empty() || !dict_)) return Report("short no table", t0), 0;
    vector<Item> items;
    vector<size_t> at;      // each item's place in `pulled`
    vector<double> shares;  // each item's ln P(reading | character); 0 for two characters
    size_t rare = 0;        // characters left out for their reading
    for (size_t i = 0; i < pulled.size(); i++) {
      bool guess = false;
      size_t n = 0;
      if (!script_word(*pulled[i], &guess, &n) || n != chars) continue;
      Item item{pulled[i], guess, picked};
      for (char32_t c : decode(pulled[i]->text())) {
        auto it = m->vocab.find(c);
        if (it == m->vocab.end()) break;
        item.tokens.push_back(it->second);
      }
      if (item.tokens.size() != picked.size() + chars) continue;
      double share = 0;
      if (chars == 1 && !ReadingShare(*m, *pulled[i], item.tokens.back(), &share) && i > 0) {
        rare++;
        continue;
      }
      items.push_back(std::move(item));
      at.push_back(i);
      shares.push_back(share);
    }
    if (items.size() < 2 || at[0] != 0) return Report("short unscored", t0), 0;
    if (own_word(static_cast<const rime::Phrase&>(*pulled[0]).entry(), *terms_))
      return Report("short learned", t0), 0;
    beam_steps_ = beam_new_ = 0;
    dropped_ = 0;
    end_ms_ = next_ms_ = 0;
    probe_ = probing_ = false;
    size_t done = 0;
    BeamEnd end = BeamEnd::kTime;
    try {
      done = OneCall(*m, items, nullptr, t0, &end);
    } catch (...) {
      m->context.clear();
      return Report("failed", t0), 0;
    }
    if (ms_since(t0) > slow_ms_) resting_until_ = Clock::now() + kRest;
    for (size_t k = 0; k < done; k++) items[k].score += shares[k];
    size_t best = 0, guesses = items[0].corrected;
    for (size_t k = 1; k < done; k++) {
      guesses += items[k].corrected;
      if (!items[k].corrected && items[k].score > items[best].score) best = k;
    }
    if (report_) {
      char line[256];
      std::snprintf(line, sizeof line,
                    "ms=%.2f short items=%zu done=%zu moved=%d new=%d nodes=%d ctx=%zu picked=%zu guesses=%zu "
                    "rare=%zu probe=%d best=%.4f first=%.4f calls=%d",
                    ms_since(t0), items.size(), done, best > 0, new_nodes_, m->lm.size(), m->context.size(),
                    picked.size(), guesses, rare, probe_, done ? items[best].score : 0.0,
                    done ? items[0].score : 0.0, calls_);
      engine_->context()->set_property("lm_rerank", line);
    }
    return at[best];
  }

  // ln P(reading | character) of a word of one character, from the character table: the share of
  // the character's use that its reading in the dictionary (the typed one, or 拼音容错's guess) has
  // there. False when the table hasn't that reading, as when it's under 0.5% of the character's use.
  bool ReadingShare(const Model& m, const rime::Candidate& word, int token, double* lshare) {
    vector<string> raw;
    if (!dict_->Decode(static_cast<const rime::Phrase&>(word).code(), &raw) || raw.size() != 1) return false;
    auto found = m.readings.find(toneless(raw[0]));
    if (found == m.readings.end()) return false;
    for (const auto& r : found->second)
      if (r.token == token) return *lshare = r.lshare, true;
    return false;
  }

  // The second translator's sentences for this segment, each with whether it has a guess, without
  // the texts already in `pulled`. Like a batch, they are made only when they are expected to end
  // within the budget, by the time a letter of input took in the recent runs, each counting half as
  // much as the one after it; otherwise *skipped is set and there are none, unless the translator
  // hasn't run for kRest: then it runs as a probe, whose time per letter replaces the measure.
  vector<std::pair<rime::an<rime::Candidate>, bool>> More(const vector<rime::an<rime::Candidate>>& pulled,
                                                          Clock::time_point t0, bool* skipped) {
    vector<std::pair<rime::an<rime::Candidate>, bool>> more;
    if (!sentences_) return more;
    double letters = (double)(end_ - start_);
    double end = ms_since(t0) + (more_letters_ > 0 ? letters * more_ms_ / more_letters_ : 0);
    bool probe = false;
    if (end <= budget_ms_) {
      end_ms_ = std::max(end_ms_, end);
    } else if (Clock::now() - more_end_ >= kRest) {
      probe_ = probe = true;
    } else {
      next_ms_ = end;
      *skipped = true;
      return more;
    }
    auto start = Clock::now();
    const string& input = engine_->context()->input();
    quiet_->context()->set_input(input);  // where the translator reads the input's length
    rime::Segment segment((int)start_, (int)end_);
    segment.tags = tags_;
    auto t = sentences_->Query(input.substr(start_, end_ - start_), segment);
    for (bool guess = false; t && !t->exhausted(); t->Next()) {
      auto c = t->Peek();
      if (!c || c->end() != end_ || !librime_sentence(*c, &guess)) break;
      if (std::none_of(pulled.begin(), pulled.end(), [&](const auto& p) { return p->text() == c->text(); }))
        more.emplace_back(c, guess);
    }
    more_end_ = Clock::now();
    double ms = std::chrono::duration<double, std::milli>(more_end_ - start).count();
    more_ms_ = probe ? ms : more_ms_ / 2 + ms;  // a probe's time takes the old measure's place
    more_letters_ = probe ? letters : more_letters_ / 2 + letters;
    return more;
  }

  // The node of `token` after `parent`, or -1.
  static int Node(const Model& m, int parent, int token) {
    auto it = m.prefixes.find((uint64_t)(uint32_t)parent << 32 | (uint32_t)token);
    return it == m.prefixes.end() ? -1 : it->second;
  }

  // The node of `token` after `parent`, added (to run at the next flush) if it is new; -1 when the
  // tree is full.
  static int Child(Model& m, int parent, int token, size_t* added) {
    int id = Node(m, parent, token);
    if (id >= 0) return id;
    if ((id = m.lm.add(parent, token)) < 0) return -1;
    m.prefixes.emplace((uint64_t)(uint32_t)parent << 32 | (uint32_t)token, id);
    ++*added;
    return id;
  }

  // Whether `need` more nodes may go into the batch that has `pending`: when the whole batch is
  // expected to end within the budget, by a batch's fixed time and the time a node takes now.
  // Otherwise only as a probe: a batch's first nodes when no batch has run for kRest, so that a
  // measure from a busy moment doesn't keep the model out. Under m.tree.
  bool Fits(const Model& m, Clock::time_point t0, int pending, int need) {
    if (need <= 0) return true;
    auto [fixed, per] = batch_cost(m);
    double end = ms_since(t0) + fixed + (pending + need) * per;
    if (end <= budget_ms_) {
      end_ms_ = std::max(end_ms_, end);
      return true;
    }
    if (pending == 0 && Clock::now() - m.batch_end >= kRest) return probing_ = probe_ = true;
    next_ms_ = end;
    return false;
  }

  // This key's one call of the model. The nodes it needs go into one batch of at most m.batch, in
  // this order while they fit, and fit the budget: librime's sentence's prefixes, the written
  // sentence's next syllable (the nodes of the sentences it extends, all or none), then the other
  // sentences' prefixes; a sentence without room for all of its nodes puts in those that fit, in
  // order. What doesn't fit waits for the next key; the tree keeps what ran. After the call the
  // items whose nodes are there are scored, in order, and the written sentence goes on over every
  // syllable whose nodes are there: one a key when it keeps up, more where the tree had the nodes
  // already. Returns how many items are scored; *end is kDone only when the written sentence covers
  // every syllable. Under m.tree.
  size_t OneCall(Model& m, vector<Item>& items, const Plan* plan, Clock::time_point t0, BeamEnd* end) {
    const int tail = (int)m.context.size() - 1;
    new_nodes_ = 0;
    calls_ = behind_ = alt_back_ = 0;
    size_t keep = 0;
    if (plan) {
      keep = Valid(*plan);
      SpliceAlt(*plan, &keep);
      beam_.steps.resize(keep);
      beam_.syllables.resize(keep);
      beam_.pins.resize(keep);
    }
    // An item needs the nodes of its prefixes: the last character takes its score from the one before.
    auto missing = [&](const Item& item) {
      int k = 0, last = (int)item.tokens.size() - 1;
      for (int parent = tail; k < last && (parent = Node(m, parent, item.tokens[k])) >= 0;) k++;
      return last - k;
    };
    // Room first, for as much as one call takes of what this key wants: nodes can't move while they
    // wait for the call. The tree drops what this key doesn't use. Shared prefixes count more than once.
    int want = plan ? (int)beam_.picked.size() + std::max(0, NextNeed(*plan)) : 0;
    for (const auto& item : items) want += missing(item);
    want = std::min(want, m.batch);
    if (m.lm.size() + want > m.cells && !MakeRoom(m, items, (int)keep - 1, want)) {
      beam_.restarted = true;
      beam_.steps.clear();
      beam_.syllables.clear();
      beam_.pins.clear();
    }
    size_t added = 0;  // this call's nodes
    auto fits = [&](int need) {
      return need <= 0 || ((int)added + need <= m.batch && m.lm.size() + need <= m.cells &&
                           Fits(m, t0, (int)added, need));
    };
    auto add = [&](const Item& item) {
      for (int k = 0, parent = tail; k + 1 < (int)item.tokens.size(); k++)
        if ((parent = Child(m, parent, item.tokens[k], &added)) < 0) return false;
      return true;
    };
    // An item without room in the call for all its nodes, time aside, gets the room there is: its
    // first missing nodes, in order, when a batch of that many fits the budget. The rest wait for the
    // next keys and the tree keeps these, so a sentence that needs more than a call still runs.
    auto part = [&](const Item& item, int need) {
      int room = std::min(m.batch - (int)added, m.cells - m.lm.size());
      if (room <= 0 || room >= need || !Fits(m, t0, (int)added, room)) return;
      const size_t upto = added + room;
      for (int k = 0, parent = tail; added < upto && k + 1 < (int)item.tokens.size(); k++)
        if ((parent = Child(m, parent, item.tokens[k], &added)) < 0) return;
    };
    vector<char> in(items.size(), 0);  // the items whose nodes are there after the call
    size_t next = 0;
    auto take = [&](size_t upto) {
      for (; next < upto; next++) {
        int need = missing(items[next]);
        if (!fits(need)) return part(items[next], need), false;
        if (!add(items[next])) return false;
        in[next] = 1;
      }
      return true;
    };
    bool room = take(std::min<size_t>(1, items.size()));
    // The written sentence's empty one (its node is the picked text's last, item 0's too) and the
    // nodes of its next syllable.
    const bool beam = plan && room && !items.empty() && in[0];
    if (beam) {
      int start = tail;
      for (int t : beam_.picked) start = Child(m, start, t, &added);
      if (beam_.root.empty()) beam_.root = {Hyp()};  // scored after the call
      beam_.root[0].node = start;
      size_t before = added;
      if (int need = NextNeed(*plan); need >= 0 && fits(need)) EnsureNext(m, &added);
      beam_new_ += added - before;
    }
    if (room) take(items.size());
    new_nodes_ = (int)(added - beam_new_);  // the sentences' (beam_new_: the written one's, this key)
    if (added > 0) {
      run_batch(m, (int)added, probing_);
      probing_ = false;
      calls_++;
    }
    size_t done = 0;
    while (done < items.size() && (in[done] || missing(items[done]) == 0)) {
      Item& item = items[done++];
      double s = m.lm.logp(tail, item.tokens[0]);
      for (int k = 1, parent = tail; k < (int)item.tokens.size(); k++) {
        parent = Node(m, parent, item.tokens[k - 1]);
        s += m.lm.logp(parent, item.tokens[k]);
      }
      item.score = std::isfinite(s) ? s : -INFINITY;
    }
    // Behind (kTime), or behind since the tree started over (kFull), until the beam covers the plan.
    *end = beam_.restarted ? BeamEnd::kFull : BeamEnd::kTime;
    if (plan) behind_ = (int)(plan->syllables.size() - beam_.steps.size());
    if (!beam) return done;
    if (beam_.steps.empty()) {
      Hyp& root = beam_.root[0];
      root.lm = 0;
      for (int k = 0, parent = tail; k < (int)beam_.picked.size(); k++) {
        root.lm += m.lm.logp(parent, beam_.picked[k]);
        parent = Node(m, parent, beam_.picked[k]);
      }
    }
    if (!AdvanceBeam(m, *plan)) return *end = BeamEnd::kNone, done;
    if (behind_ == 0) *end = BeamEnd::kDone, beam_.restarted = false;
    return done;
  }

  // Before the beam is cut back to *keep steps for this plan. When the steps cut off last time start
  // at *keep too and read the plan's next syllables, they come back (and *keep grows), and the beam's
  // own steps from there are kept in their place. Otherwise the steps about to go are kept.
  void SpliceAlt(const Plan& plan, size_t* keep) {
    const size_t have = beam_.steps.size(), k = *keep;
    if (alt_.k > k) alt_ = Alt();  // the steps it shares with the beam are about to change
    size_t match = 0;
    if (alt_.k == k)
      while (match < alt_.steps.size() && k + match < plan.syllables.size() &&
             alt_.syllables[match] == plan.syllables[k + match] && alt_.pins[match] == plan.pins[k + match])
        match++;
    if (match == 0 && k >= have) return;
    Alt cut;
    cut.k = k;
    cut.steps.assign(std::make_move_iterator(beam_.steps.begin() + k), std::make_move_iterator(beam_.steps.end()));
    cut.syllables.assign(beam_.syllables.begin() + k, beam_.syllables.end());
    cut.pins.assign(beam_.pins.begin() + k, beam_.pins.end());
    beam_.steps.resize(k);
    beam_.syllables.resize(k);
    beam_.pins.resize(k);
    for (size_t i = 0; i < match; i++) {
      beam_.steps.push_back(std::move(alt_.steps[i]));
      beam_.syllables.push_back(alt_.syllables[i]);
      beam_.pins.push_back(alt_.pins[i]);
    }
    *keep = k + match;
    alt_back_ = match > 0;
    alt_ = std::move(cut);
  }

  // How many nodes the beam's next syllable needs (the sentences it extends, with their missing
  // ancestors; shared ones count more than once), or -1 when the beam covers the plan.
  int NextNeed(const Plan& plan) {
    const size_t i = beam_.steps.size();
    if (i >= plan.syllables.size() || (i == 0 && beam_.root.empty())) return -1;
    int need = 0;
    for (int j = 0; j < (int)Step((int)i - 1).size(); j++) need += Missing((int)i - 1, j);
    return need;
  }

  // Adds the nodes of the beam's next syllable. Under m.tree.
  void EnsureNext(Model& m, size_t* added) {
    const int last = (int)beam_.steps.size() - 1;
    for (int j = 0; j < (int)Step(last).size(); j++) Ensure(m, last, j, added);
  }

  // After the call: the beam goes on over every syllable whose sentences' nodes have run, and
  // behind_ is the syllables left. False when a syllable has no characters (no written sentence for
  // this input). Under m.tree.
  bool AdvanceBeam(Model& m, const Plan& plan) {
    for (size_t i = beam_.steps.size(); i < plan.syllables.size(); i++) {
      const int last = (int)i - 1;
      const vector<Hyp>& from = Step(last);
      if (std::any_of(from.begin(), from.end(), [](const Hyp& h) { return h.node < 0; })) break;
      vector<Reading> pinned;
      const vector<Reading>* readings = &pinned;
      if (plan.pins[i] >= 0) {
        pinned.push_back({plan.pins[i], 0.0, plan.pin_texts[i]});
      } else {
        auto found = m.readings.find(plan.syllables[i]);
        if (found == m.readings.end() || found->second.empty()) return behind_ = 0, false;
        readings = &found->second;
      }
      vector<Hyp> next;
      for (int j = 0; j < (int)from.size(); j++) {
        const Hyp& h = from[j];
        for (const auto& r : *readings) {
          double lm = h.lm + m.lm.logp(h.node, r.token), reading = h.reading + r.lshare;
          double s = lm + kReadingWeight * reading;
          if (next.size() == m.beam_width && s <= next.back().lm + kReadingWeight * next.back().reading) continue;
          Hyp n;
          n.text = h.text + r.text;
          n.lm = lm;
          n.reading = reading;
          n.from = j;
          n.token = r.token;
          auto at = std::find_if(next.begin(), next.end(),
                                 [&](const Hyp& o) { return o.lm + kReadingWeight * o.reading < s; });
          next.insert(at, std::move(n));
          if (next.size() > m.beam_width) next.pop_back();
        }
      }
      // Nodes the tree has already (an earlier key ran them, as before librime read the input
      // another way): the beam goes on over them in this call. Every node in the tree has run.
      for (auto& n : next) n.node = Node(m, from[n.from].node, n.token);
      beam_.steps.push_back(std::move(next));
      beam_.syllables.push_back(plan.syllables[i]);
      beam_.pins.push_back(plan.pins[i]);
      beam_steps_++;
    }
    behind_ = (int)(plan.syllables.size() - beam_.steps.size());
    return true;
  }

  // The syllables of librime's sentence for the written one, and the characters of the person's
  // words in it, which keep their places. False when there is no written sentence for it: no
  // character table, a syllable or a word of the person's that doesn't go character by character.
  bool MakePlan(const Model& m, const rime::Candidate& sentence, Plan* plan) {
    if (m.readings.empty() || !dict_) return false;
    const auto& s = static_cast<const rime::Sentence&>(sentence);
    vector<string> raw;
    if (!dict_->Decode(s.code(), &raw) || raw.empty()) return false;
    for (const auto& syllable : raw) {
      plan->syllables.push_back(toneless(syllable));
      if (plan->syllables.back().empty()) return false;
    }
    plan->pins.assign(raw.size(), -1);
    plan->pin_texts.assign(raw.size(), string());
    size_t at = 0;
    for (const auto& e : s.components()) {
      u32string text = decode(e.text);
      if (own_word(e, *terms_)) {
        if (text.size() != e.code.size() || at + text.size() > raw.size()) return false;
        for (size_t k = 0; k < text.size(); k++) {
          auto it = is_han(text[k]) ? m.vocab.find(text[k]) : m.vocab.end();
          if (it == m.vocab.end()) return false;
          plan->pins[at + k] = it->second;
          plan->pin_texts[at + k] = encode(text[k]);
        }
      }
      at += e.code.size();
    }
    return at == raw.size();
  }

  // The beam's sentences after syllable i (i = -1: the empty one).
  vector<Hyp>& Step(int i) { return i < 0 ? beam_.root : beam_.steps[i]; }

  void ForgetNodes() {
    for (auto& h : beam_.root) h.node = -1;
    for (auto& step : beam_.steps)
      for (auto& h : step) h.node = -1;
    for (auto& step : alt_.steps)
      for (auto& h : step) h.node = -1;
  }

  // The beam's scores hold for the same context and picked text, its nodes for the same tree.
  void SyncBeam(const Model& m, const vector<int>& picked) {
    if (beam_.context != m.context || beam_.picked != picked) {
      beam_ = Beam();
      alt_ = Alt();
      beam_.context = m.context;
      beam_.picked = picked;
    } else if (beam_.generation != m.generation) {
      ForgetNodes();  // another session's typing dropped or moved them
    }
    beam_.generation = m.generation;
  }

  // How many of the beam's steps hold for this plan: their syllables and picked characters are the same.
  size_t Valid(const Plan& plan) const {
    size_t keep = 0;
    while (keep < beam_.steps.size() && keep < plan.syllables.size() &&
           beam_.syllables[keep] == plan.syllables[keep] && beam_.pins[keep] == plan.pins[keep])
      keep++;
    return keep;
  }

  // Under m.tree, every node run: room for `need` more nodes. Keeps the context, the items'
  // prefixes, the beam's sentences at step `frontier` (-1: the empty one) and the last ones cut off
  // (alt_), each with its ancestors; the other prefixes go. When that leaves too little room, every prefix goes and this
  // returns false.
  bool MakeRoom(Model& m, const vector<Item>& items, int frontier, int need) {
    const int before = m.lm.size(), tail = (int)m.context.size() - 1;
    vector<char> keep(before, 0);
    std::fill(keep.begin(), keep.begin() + tail + 1, 1);
    for (const auto& item : items)
      for (int k = 0, p = tail; k + 1 < (int)item.tokens.size() && (p = Node(m, p, item.tokens[k])) >= 0; k++)
        keep[p] = 1;
    auto mark = [&](int node) {
      if (node >= 0 && node < before) keep[node] = 1;
    };
    for (const auto& h : beam_.root) mark(h.node);
    if (frontier < (int)beam_.steps.size() && !beam_.root.empty()) {
      for (int j = 0; j < (int)Step(frontier).size(); j++) {
        int i = frontier, at = j;  // the nearest sentence on the way back whose node is there
        for (; i >= 0 && Step(i)[at].node < 0; i--) at = Step(i)[at].from;
        if (i >= 0) mark(Step(i)[at].node);
      }
    }
    if (!alt_.steps.empty() && alt_.k <= beam_.steps.size()) {
      for (int j = 0; j < (int)alt_.steps.back().size(); j++) {
        int i = (int)alt_.steps.size() - 1, at = j;  // on the way back, into the beam's steps before k
        for (; i >= 0 && alt_.steps[i][at].node < 0; i--) at = alt_.steps[i][at].from;
        if (i >= 0) {
          mark(alt_.steps[i][at].node);
          continue;
        }
        int b = (int)alt_.k - 1;
        for (; b >= 0 && Step(b)[at].node < 0; b--) at = Step(b)[at].from;
        if (b >= 0) mark(Step(b)[at].node);
      }
    }
    vector<int> id = m.lm.compact(keep);
    std::unordered_map<uint64_t, int> prefixes;
    for (const auto& [key, node] : m.prefixes)
      if (id[node] >= 0) prefixes.emplace((uint64_t)(uint32_t)id[(int)(key >> 32)] << 32 | (key & 0xffffffffu), id[node]);
    m.prefixes.swap(prefixes);
    m.generation = next_generation();
    for (auto& h : beam_.root) h.node = h.node >= 0 && h.node < before ? id[h.node] : -1;
    for (auto& step : beam_.steps)
      for (auto& h : step) h.node = h.node >= 0 && h.node < before ? id[h.node] : -1;
    for (auto& step : alt_.steps)
      for (auto& h : step) h.node = h.node >= 0 && h.node < before ? id[h.node] : -1;
    beam_.generation = m.generation;
    dropped_ += before - m.lm.size();
    if (m.lm.size() + need <= m.cells) return true;
    dropped_ += m.lm.size() - (tail + 1);
    drop_prefixes(m);
    ForgetNodes();
    beam_.generation = m.generation;
    return false;
  }

  // How many nodes Step(i)[j] lacks, with the sentences before it (at most).
  int Missing(int i, int j) {
    int n = 0;
    for (; i >= 0 && Step(i)[j].node < 0; j = Step(i)[j].from, i--) n++;
    return n;
  }

  // The node of Step(i)[j], adding it and the missing ones before it; -1 when the tree is full.
  int Ensure(Model& m, int i, int j, size_t* added) {
    Hyp& h = Step(i)[j];
    if (h.node < 0 && i >= 0) {
      int parent = Ensure(m, i - 1, h.from, added);
      if (parent >= 0) h.node = Child(m, parent, h.token, added);
    }
    return h.node;
  }

  // The written sentence as librime's sentence of the same keys, so that choosing it teaches the
  // user dictionary: a candidate of `pulled` (the whole-input ones up to librime's sentence) or the
  // second translator's sentence when it has this text; else librime's words where they agree with
  // it, and between them the fewest dictionary entries of its text over the typed keys, with their
  // own readings. nullptr when a character has no such entry.
  rime::an<rime::Candidate> Written(const vector<rime::an<rime::Candidate>>& pulled, const string& text,
                                    const vector<Item>& items) {
    for (const auto& c : pulled)
      if (c->text() == text) return c;
    for (const auto& item : items)
      if (item.sentence->text() == text) return item.sentence;
    if (!dict_) return nullptr;
    const auto& s = static_cast<const rime::Sentence&>(*pulled.back());
    u32string chars = decode(text);
    string input = engine_->context()->input().substr(start_, end_ - start_);
    rime::SyllableGraph graph;
    rime::Syllabifier(delimiters_, completion_, strict_).BuildSyllableGraph(input, *dict_->prism(), &graph);
    vector<std::pair<rime::DictEntry, size_t>> parts;  // entries and where they end in the segment
    size_t at = 0, syllable = 0, from = 0, first_syllable = 0;
    bool open = false;  // librime's words from `from` on don't agree
    auto close = [&]() {
      if (!open) return true;
      open = false;
      return Words(graph, from, at, chars.substr(first_syllable, syllable - first_syllable), &parts);
    };
    for (size_t i = 0; i < s.components().size() && i < s.word_lengths().size(); i++) {
      const auto& e = s.components()[i];
      size_t n = e.code.size();
      u32string own = decode(e.text);
      if (own.size() == n && syllable + n <= chars.size() && chars.compare(syllable, n, own) == 0) {
        if (!close()) return nullptr;
        parts.push_back({e, at + s.word_lengths()[i]});
      } else if (!open) {
        open = true;
        from = at;
        first_syllable = syllable;
      }
      at += s.word_lengths()[i];
      syllable += n;
    }
    if (syllable != chars.size() || at != input.size() || !close()) return nullptr;
    auto out = rime::New<rime::Sentence>(s.language());
    out->set_start(start_);
    out->set_end(start_);
    for (const auto& [entry, end] : parts) out->Extend(entry, start_ + end, s.weight());
    out->set_quality(s.quality());
    out->set_syllabifier(PhraseAccess::of(s));
    out->set_preedit(s.preedit());  // the same keys
    string spelling = Spell(out->code());
    if (!spelling.empty() && (always_comments_ || spelling != out->preedit())) out->set_comment(spelling);
    return out;
  }

  // The fewest dictionary entries that spell `chars` from `from` to `to` (positions in the segment)
  // along the typed keys' syllables, longer words first, appended to `out` with where each ends.
  bool Words(const rime::SyllableGraph& graph, size_t from, size_t to, const u32string& chars,
             vector<std::pair<rime::DictEntry, size_t>>* out) {
    using Place = std::pair<size_t, size_t>;  // a position and how many characters are spelled
    std::map<Place, std::pair<Place, rime::an<rime::DictEntry>>> way;  // the step that reached it
    std::map<size_t, vector<std::pair<size_t, rime::an<rime::DictEntry>>>> entries;  // by start
    std::deque<Place> queue{{from, 0}};
    way[{from, 0}] = {{from, 0}, nullptr};
    while (!queue.empty()) {
      Place here = queue.front();
      queue.pop_front();
      if (here == Place{to, chars.size()}) {
        vector<std::pair<rime::DictEntry, size_t>> path;
        for (Place p = here; p != Place{from, 0}; p = way[p].first) path.push_back({*way[p].second, p.first});
        out->insert(out->end(), path.rbegin(), path.rend());
        return true;
      }
      auto list = entries.find(here.first);
      if (list == entries.end()) {
        list = entries.emplace(here.first, vector<std::pair<size_t, rime::an<rime::DictEntry>>>()).first;
        if (auto collector = dict_->Lookup(graph, here.first, &blacklist_)) {
          for (auto it = collector->rbegin(); it != collector->rend(); ++it) {
            if (it->first > to) continue;
            for (auto& iter = it->second; !iter.exhausted(); iter.Next())
              if (auto e = iter.Peek(); e && !e->text.empty() && chars.find(decode(e->text)) != u32string::npos)
                list->second.emplace_back(it->first, e);
          }
        }
      }
      for (const auto& [end, e] : list->second) {
        u32string t = decode(e->text);
        if (here.second + t.size() > chars.size() || chars.compare(here.second, t.size(), t) != 0) continue;
        Place there{end, here.second + t.size()};
        if (way.count(there)) continue;
        way[there] = {here, e};
        queue.push_back(there);
      }
    }
    return false;
  }

  // The comment librime gives its sentences: their spelling, with tones.
  string Spell(const rime::Code& code) {
    vector<string> syllables;
    if ((int)code.size() > spelling_hints_ || !dict_->Decode(code, &syllables) || syllables.empty()) return "";
    string out;
    for (size_t i = 0; i < syllables.size(); i++) out += (i ? string(1, delimiters_[0]) : string()) + syllables[i];
    comment_format_.Apply(&out);
    return out;
  }

  void Report(const char* why, Clock::time_point t0) {
    if (!report_) return;
    char line[96];
    std::snprintf(line, sizeof line, "ms=%.2f %s", ms_since(t0), why);
    engine_->context()->set_property("lm_rerank", line);
  }

  string path_, table_;
  std::shared_ptr<const Terms> terms_;  // the 个人词典's words, as when the schema loaded
  bool sync_ = false, report_ = false;
  double budget_ms_ = kBudgetMs, slow_ms_ = kSlowMs;
  Clock::time_point resting_until_;  // see kSlowMs
  int new_nodes_ = 0;  // for the report
  size_t beam_steps_ = 0, beam_new_ = 0;
  int dropped_ = 0;  // nodes the tree dropped for this key
  // For the report too: this key's model calls, the syllables the written sentence is behind after
  // it, and whether cut-off steps came back.
  int calls_ = 0, behind_ = 0, alt_back_ = 0;
  // For the report too: the latest end, in ms after the key began, that a batch of this key was
  // expected to have; the expected end of the one it didn't start (0: none); whether one ran as a
  // probe.
  double end_ms_ = 0, next_ms_ = 0;
  bool probe_ = false;
  bool probing_ = false;  // the batch being filled started as a probe
  // The second translator's recent runs, each counting half as much as the one after it: their
  // time and the letters they read; and when the last one ended. See More.
  double more_ms_ = 0, more_letters_ = 0;
  Clock::time_point more_end_;
  size_t start_ = 0, end_ = 0;
  std::set<string> tags_;  // the segment's
  std::unique_ptr<QuietEngine> quiet_;
  std::unique_ptr<rime::Translator> sentences_;  // the second one; goes before its engine
  std::unique_ptr<rime::Dictionary> dict_;       // librime's, for syllables, words and comments
  string delimiters_;
  bool completion_ = true, strict_ = false, always_comments_ = false;
  int spelling_hints_ = 0;
  rime::Projection comment_format_;
  rime::hash_set<string> blacklist_;
  Beam beam_;
  Alt alt_;
  rime::connection notifier_;
};

}  // namespace lm_rerank

static void rime_lm_rerank_initialize() {
  // librime unloads its plugins at exit, when a thread or timer of this one may still run.
  Dl_info info;
  if (dladdr(reinterpret_cast<void*>(&rime_lm_rerank_initialize), &info))
    dlopen(info.dli_fname, RTLD_NOW | RTLD_NODELETE);
  rime::Registry::instance().Register("lm_rerank_filter", new rime::Component<lm_rerank::LmRerankFilter>);
}

static void rime_lm_rerank_finalize() {}

RIME_REGISTER_MODULE(lm_rerank)
