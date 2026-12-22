// lm_rerank_filter: 长句增强's language model. Nova's GPT-2 (nova-model v1) picks a sentence for the
// whole input; the menu is librime's own, with the model's choice in front of librime's sentence.
//
// Per key:
//   - librime's sentence for the whole input comes among the first candidates. When it has at least
//     3 characters, all of them Han characters the model knows, a second script_translator of the
//     schema, which only makes sentences and hears no keys or commits, makes up to 15 for the same
//     input. These are scored after librime's: log p(sentence | text before the cursor). They share
//     prefixes in one prefix tree of KV cells (Nova's tree_lm.h), so a key runs only the prefixes it
//     adds. librime itself keeps one sentence: more in the menu would hide words with the same text
//     and take its four places for guesses (拼音容错).
//   - Scoring stops when the key's time budget is used up, after at least one batch. The sentences
//     done so far count; the tree keeps the rest of the work for the next key.
//   - Scoring that takes more than 50 ms means a busy or slow Mac: for the next second the model
//     sits out, so typing keeps up.
//   - When the model prefers another sentence, it goes in front of librime's, and the same text
//     further down goes away. Otherwise the menu stays as it is.
//   - When a word for the whole input follows librime's sentence, such as 你好 guessed for "nihap",
//     the menu stays as it is too: a sentence in front would push the word down.
//   - A word of two or more characters that the person picked before keeps its place in librime's
//     sentence: another sentence goes in front only with the same word over the same syllables.
//     Picked single characters don't count, or the model would stop helping after a day of typing.
//   - The second translator makes sentences of what was typed only. librime's may have a corrected
//     reading (拼音容错); then one of what was typed may still go before it. A reading that the
//     spelling rules mark as a correction never moves up either.
//   - Until the model is loaded, while it runs the context or sits out, or if it is missing or
//     damaged, the menu stays as it is.
//
// Context: the session property lm_rerank_context, the text before the cursor ("-" or nothing:
// none), of which the model reads the last 50 characters. A new value runs on a background thread
// as soon as it is set, before the first letter when the input method sets it early enough. What was
// already picked in this composition (its last 50 characters, as the dictionary gave them, before
// 繁体字 changes them) starts every sentence, so a pick needs no new context.
//
// Schema options: lm_rerank/model, the model file (relative paths are in the user folder; default
// lm_rerank/gpt2.gguf); lm_rerank/sentences, how many the second translator makes (default 15; 0:
// no second translator, so nothing to choose from); and lm_rerank/report, which puts what the
// filter did for the last key into the property lm_rerank: "ms=<time> items=<sentences>
// done=<scored> moved=<1 when the model put another sentence first> … learned=<the person's words
// in librime's sentence> …", or "ms=<time> <why the model didn't choose>".
// For tests: LM_RERANK_SYNC=1 loads the model and runs the context on the key path,
// LM_RERANK_BUDGET_MS sets the budget and LM_RERANK_SLOW_MS the time after which the model sits out.

#include <rime/candidate.h>
#include <rime/common.h>
#include <rime/config.h>
#include <rime/context.h>
#include <rime/deployer.h>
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
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <memory>
#include <mutex>
#include <set>
#include <stdexcept>
#include <string>
#include <thread>
#include <typeinfo>
#include <unordered_map>
#include <vector>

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

constexpr char kProperty[] = "lm_rerank_context";
constexpr size_t kContextChars = 50;  // more reads worse with this model (N2's long-context rows)
constexpr size_t kMinChars = 3;
constexpr int kSentences = 15;        // what the second translator makes (N2's choice)
constexpr int kCells = 1024;          // KV cells, 36 KB each: the context and the prefixes
constexpr int kBatch = 32;            // nodes per run of the model, which bounds its buffers
constexpr double kBudgetMs = 15;
constexpr double kSlowMs = 50;          // scoring slower than this ...
constexpr auto kRest = std::chrono::seconds(1);  // ... leaves the model out this long
constexpr int kThreads = 4;
constexpr size_t kOthersBefore = 4;   // whole-input candidates of other kinds before the sentences
constexpr int64_t kKeepSeconds = 60;  // the model stays this long after the last session's filter
// nova-model release v1, gpt2.gguf.
constexpr off_t kModelSize = 116198144;
constexpr char kModelSha256[] = "b72e0c8728e05454677373c700aba7860c8595c589d73b39683e3de2671708e3";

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

static bool is_han(char32_t c) {
  return (c >= 0x4e00 && c <= 0x9fff) || (c >= 0x3400 && c <= 0x4dbf) || (c >= 0xf900 && c <= 0xfaff) ||
         (c >= 0x20000 && c <= 0x2ffff);
}

struct Model {
  nova_lm::TreeLM lm;
  std::unordered_map<char32_t, int> vocab;
  int cls = -1, unk = -1;
  // `tree` guards the rest: [CLS] and the context in cells 0.., then the sentence prefixes.
  std::mutex tree;
  vector<int> context;                          // empty until a context runs
  std::unordered_map<uint64_t, int> prefixes;  // (parent node, token) -> node
};

// One model per process, shared by every session: loaded with the first filter, kept until a
// minute after the last.
struct State {
  std::mutex lock;  // held only briefly, never while the model runs
  std::shared_ptr<Model> model;
  string file;      // path, size and time of the model file that `model` or `failed` is for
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

// The pinned model only: a damaged file would crash ggml, which trusts the sizes inside it. The
// model stays memory-mapped while in use, so the app never writes into the file: it downloads to
// another name, checks, renames, and removes with unlink.
static bool verified(const string& path) {
  int fd = open(path.c_str(), O_RDONLY);
  if (fd < 0) return false;
  struct stat st;
  bool ok = fstat(fd, &st) == 0 && st.st_size == kModelSize;
  CC_SHA256_CTX sha;
  CC_SHA256_Init(&sha);
  vector<char> buf(1 << 20);
  for (ssize_t n; ok && (n = read(fd, buf.data(), buf.size())) != 0;) {
    if (n < 0) ok = false;
    else CC_SHA256_Update(&sha, buf.data(), (CC_LONG)n);
  }
  close(fd);
  unsigned char digest[CC_SHA256_DIGEST_LENGTH];
  CC_SHA256_Final(digest, &sha);
  char hex[2 * CC_SHA256_DIGEST_LENGTH + 1];
  for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) std::snprintf(hex + 2 * i, 3, "%02x", digest[i]);
  return ok && !strcmp(hex, kModelSha256);
}

static void load(string path, string file) {
  auto m = std::make_shared<Model>();
  bool ok = false;
  try {
    ok = verified(path) && m->lm.load(path, kThreads, kCells);
  } catch (...) {
    ok = false;
  }
  const auto& tokens = ok ? m->lm.tokens() : vector<string>();
  for (int i = 0; i < (int)tokens.size(); i++) {
    if (tokens[i] == "[CLS]") m->cls = i;
    else if (tokens[i] == "[UNK]") m->unk = i;
    else if (u32string t = decode(tokens[i]); t.size() == 1) m->vocab.emplace(t[0], i);
  }
  ok = ok && m->cls >= 0 && m->unk >= 0;
  std::lock_guard<std::mutex> lock(state().lock);
  if (state().file != file) return;  // another file came meanwhile
  state().loading = false;
  if (!ok) state().failed = true;
  else if (state().filters > 0) state().model = m;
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

// Under m.tree. A new context drops every prefix.
static void run_context(Model& m, const vector<int>& want) {
  m.context.clear();
  m.prefixes.clear();
  m.lm.truncate(0);
  int parent = -1;
  for (int t : want) parent = m.lm.add(parent, t);
  m.lm.flush(true);
  m.context = want;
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

// librime's own sentences, which script_translator made: other components may use the type name.
// Sets `corrected` when one of its syllables is a guess of 拼音容错.
static bool librime_sentence(const rime::Candidate& c, bool* corrected) {
  if (c.type() != "sentence" || strcmp(typeid(c).name(), "N4rime8SentenceE")) return false;
  struct Access : rime::Phrase {
    static rime::PhraseSyllabifier* of(const rime::Phrase& p) { return (p.*(&Access::syllabifier_)).get(); }
  };
  const auto& s = static_cast<const rime::Sentence&>(c);
  auto* syllabifier = Access::of(s);
  if (!syllabifier || strcmp(typeid(*syllabifier).name(), "N4rime17ScriptSyllabifierE")) return false;
  *corrected = static_cast<rime::ScriptSyllabifier*>(syllabifier)->IsCorrection(s.code(), s.end() - s.start());
  return true;
}

// The words of one of librime's sentences, each where it starts and ends in the input. With
// `picked`, only words of two or more characters the person picked at least once.
struct Word {
  size_t start, end;
  string text;
  rime::Code code;
  bool operator==(const Word& o) const {
    return start == o.start && end == o.end && text == o.text && code == o.code;
  }
};
static vector<Word> words(const rime::Candidate& sentence, bool picked) {
  const auto& s = static_cast<const rime::Sentence&>(sentence);  // librime_sentence checked the class
  vector<Word> out;
  size_t at = 0;
  for (size_t i = 0; i < s.components().size() && i < s.word_lengths().size(); i++) {
    const auto& e = s.components()[i];
    size_t end = at + s.word_lengths()[i];
    if (!picked || (e.commit_count > 0 && decode(e.text).size() >= 2))
      out.push_back({at, end, e.text, e.code});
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
    string model = "lm_rerank/gpt2.gguf";
    int sentences = kSentences;
    if (auto* config = engine_->schema() ? engine_->schema()->config() : nullptr) {
      config->GetString(name_space_ + "/model", &model);
      config->GetInt(name_space_ + "/sentences", &sentences);
      config->GetBool(name_space_ + "/report", &report_);
      if (sentences > 0) {
        quiet_.reset(new QuietEngine(*engine_->schema(), sentences));
        if (auto* component = rime::Translator::Require("script_translator"))
          sentences_.reset(component->Create(rime::Ticket(quiet_.get(), "translator")));
      }
    }
    if (!model.empty() && model[0] != '/')
      model = (rime::Service::instance().deployer().user_data_dir / model).string();
    path_ = model;
    sync_ = getenv("LM_RERANK_SYNC") != nullptr;
    if (const char* e = getenv("LM_RERANK_BUDGET_MS")) budget_ms_ = atof(e);
    if (const char* e = getenv("LM_RERANK_SLOW_MS")) slow_ms_ = atof(e);
    struct stat st;
    string file = stat(path_.c_str(), &st) == 0
                      ? path_ + "\n" + std::to_string(st.st_size) + "\n" + std::to_string(st.st_mtimespec.tv_sec)
                      : "";
    {
      std::lock_guard<std::mutex> lock(state().lock);
      ++state().filters;
      if (state().file != file || file.empty()) {
        state().file = file;
        state().model.reset();
        state().loading = false;
        state().failed = file.empty();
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
    start_ = segment->start;
    end_ = segment->end;
    tags_ = segment->tags;
    return segment->HasTag("abc");
  }

  rime::an<rime::Translation> Apply(rime::an<rime::Translation> translation,
                                    rime::CandidateList* candidates) override {
    if (!translation) return translation;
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
    return head + rime::New<Without>(translation, chosen->text());
  }

 private:
  struct Item {
    rime::an<rime::Candidate> sentence;
    bool corrected;
    vector<int> tokens;
    double score = -INFINITY;
  };

  std::shared_ptr<Model> Acquire() {
    std::unique_lock<std::mutex> lock(state().lock);
    if (state().model || state().loading || state().failed) return state().model;
    state().loading = true;
    string path = path_, file = state().file;
    if (!sync_) {
      std::thread(load, path, file).detach();
      return nullptr;
    }
    lock.unlock();
    load(path, file);
    lock.lock();
    return state().model;
  }

  // What was already picked in this composition, before this segment, as the dictionary gave it:
  // the filters after this one (繁体字 and others) don't change what the model reads.
  string Picked() const {
    string text;
    for (const auto& segment : engine_->context()->composition())
      if (segment.end <= start_ && segment.status >= rime::Segment::kSelected)
        if (auto c = segment.GetSelectedCandidate()) text += rime::Candidate::GetGenuineCandidate(c)->text();
    return text;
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
  // the second translator's, or none.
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
    // The others need the words the person picked in librime's, where librime has them.
    auto kept = words(*pulled.back(), true);
    size_t left_out = 0;
    for (auto& [sentence, guess] : More(pulled)) {
      auto own = kept.empty() ? vector<Word>() : words(*sentence, false);
      auto has = [&](const Word& w) { return std::find(own.begin(), own.end(), w) != own.end(); };
      if (std::all_of(kept.begin(), kept.end(), has)) add(sentence, guess); else left_out++;
    }
    if (items.size() < 2) return Report(left_out ? "learned" : "unscored", t0), nullptr;
    size_t done = 0;
    auto scoring = Clock::now();
    try {
      done = Score(*m, items, t0);
    } catch (...) {
      m->context.clear();
      return Report("failed", t0), nullptr;
    }
    // A Mac this busy or slow needs the time for typing: the model sits out for a while.
    if (ms_since(scoring) > slow_ms_) resting_until_ = Clock::now() + kRest;
    // librime's competes even as a guess; the other guesses never move up.
    const Item* best = &items[0];
    size_t guesses = items[0].corrected;
    for (size_t k = 1; k < done; k++) {
      guesses += items[k].corrected;
      if (!items[k].corrected && items[k].score > best->score) best = &items[k];
    }
    if (report_) {
      char line[160];
      std::snprintf(line, sizeof line,
                    "ms=%.2f items=%zu done=%zu moved=%d new=%d nodes=%d ctx=%zu picked=%zu learned=%zu "
                    "guesses=%zu",
                    ms_since(t0), items.size(), done, best != &items[0], new_nodes_, m->lm.size(),
                    m->context.size(), picked.size(), kept.size(), guesses);
      engine_->context()->set_property("lm_rerank", line);
    }
    return best == &items[0] ? nullptr : best->sentence;
  }

  // The second translator's sentences for this segment, each with whether it has a guess, without
  // the texts already in `pulled`.
  vector<std::pair<rime::an<rime::Candidate>, bool>> More(const vector<rime::an<rime::Candidate>>& pulled) {
    vector<std::pair<rime::an<rime::Candidate>, bool>> more;
    if (!sentences_) return more;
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
    return more;
  }

  // Scores the items in order, a batch of new nodes at a time, until the budget is used up.
  // Returns how many are done. Under m.tree.
  size_t Score(Model& m, vector<Item>& items, Clock::time_point t0) {
    const int tail = (int)m.context.size() - 1;
    new_nodes_ = 0;
    // An item needs the nodes of its prefixes: the last character takes its score from the one before.
    auto node = [&](int parent, int token) {
      auto it = m.prefixes.find((uint64_t)(uint32_t)parent << 32 | (uint32_t)token);
      return it == m.prefixes.end() ? -1 : it->second;
    };
    auto missing = [&](const Item& item) {
      int k = 0, last = (int)item.tokens.size() - 1;
      for (int parent = tail; k < last && (parent = node(parent, item.tokens[k])) >= 0;) k++;
      return last - k;
    };
    auto add = [&](const Item& item) {
      for (int k = 0, parent = tail; k + 1 < (int)item.tokens.size(); k++) {
        int id = node(parent, item.tokens[k]);
        if (id < 0) {
          id = m.lm.add(parent, item.tokens[k]);
          if (id < 0) throw std::runtime_error("tree full");
          new_nodes_++;
          m.prefixes.emplace((uint64_t)(uint32_t)parent << 32 | (uint32_t)item.tokens[k], id);
        }
        parent = id;
      }
    };
    auto score = [&](Item& item) {
      double s = m.lm.logp(tail, item.tokens[0]);
      for (int k = 1, parent = tail; k < (int)item.tokens.size(); k++) {
        parent = node(parent, item.tokens[k - 1]);
        s += m.lm.logp(parent, item.tokens[k]);
      }
      item.score = std::isfinite(s) ? s : -INFINITY;
    };
    size_t done = 0, added = 0;  // items scored, items whose nodes are in the tree
    auto flush = [&]() {
      m.lm.flush();
      for (; done < added; done++) score(items[done]);
    };
    for (int pending = 0; added < items.size(); added++) {
      int need = missing(items[added]);
      if (m.lm.size() + need > kCells) {  // full: keep the context, start the prefixes over
        flush();
        pending = 0;
        m.lm.truncate((int)m.context.size());
        m.prefixes.clear();
        need = missing(items[added]);
      }
      if (pending > 0 && pending + need > kBatch) {
        flush();
        pending = 0;
        if (ms_since(t0) >= budget_ms_) break;
      }
      add(items[added]);
      pending += need;
    }
    flush();
    return done;
  }

  void Report(const char* why, Clock::time_point t0) {
    if (!report_) return;
    char line[96];
    std::snprintf(line, sizeof line, "ms=%.2f %s", ms_since(t0), why);
    engine_->context()->set_property("lm_rerank", line);
  }

  string path_;
  bool sync_ = false, report_ = false;
  double budget_ms_ = kBudgetMs, slow_ms_ = kSlowMs;
  Clock::time_point resting_until_;  // see kSlowMs
  int new_nodes_ = 0;  // for the report
  size_t start_ = 0, end_ = 0;
  std::set<string> tags_;  // the segment's
  std::unique_ptr<QuietEngine> quiet_;
  std::unique_ptr<rime::Translator> sentences_;  // the second one; goes before its engine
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
