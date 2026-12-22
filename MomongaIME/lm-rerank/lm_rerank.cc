// lm_rerank_filter: 长句增强's language model. Nova's GPT-2 (nova-model v1) picks among the
// sentences librime made for the whole input; every other candidate keeps its order.
//
// Per key:
//   - The candidates that cover the whole input come first, librime's sentences in one block among
//     them. The sentences of at least 3 characters, all of them Han characters the model knows, are
//     scored in librime's order: log p(sentence | text before the cursor). They share prefixes in
//     one prefix tree of KV cells (Nova's tree_lm.h), so a key runs only the prefixes it adds.
//   - Scoring stops when the key's time budget is used up, after at least one batch. The sentences
//     done so far count; the tree keeps the rest of the work for the next key.
//   - Scoring that takes more than 50 ms means a busy or slow Mac: for the next second the model
//     sits out, so typing keeps up.
//   - When the model prefers another sentence, it goes first and librime's first right behind it.
//     Otherwise librime's first stays alone, as without the model. The other sentences, which
//     librime makes only for this, are left out.
//   - A sentence with a corrected reading (拼音容错) never moves up. librime's first may be one; then
//     a sentence of what was typed may still go before it.
//   - Until the model is loaded, while it runs the context or sits out, or if it is missing or
//     damaged, only librime's first sentence stays.
//
// Context: the session property lm_rerank_context, the text before the cursor ("-" or nothing:
// none), of which the model reads the last 50 characters. A new value runs on a background thread
// as soon as it is set, before the first letter when the input method sets it early enough. What was
// already picked in this composition (its last 50 characters) starts every sentence, so a pick needs
// no new context.
//
// Schema options: lm_rerank/model, the model file (relative paths are in the user folder; default
// lm_rerank/gpt2.gguf), and lm_rerank/report, which puts what the filter did for the last key into
// the property lm_rerank: "ms=<time> items=<sentences> done=<scored> moved=<1 when the model put
// another sentence first> …", or "ms=<time> <why the model didn't choose>".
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
#include <rime_api.h>

#include <CommonCrypto/CommonDigest.h>
#include <dispatch/dispatch.h>
#include <dlfcn.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>

#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <memory>
#include <mutex>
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

class LmRerankFilter : public rime::Filter {
 public:
  explicit LmRerankFilter(const rime::Ticket& ticket) : Filter(ticket) {
    if (name_space_ == "filter") name_space_ = "lm_rerank";
    string model = "lm_rerank/gpt2.gguf";
    if (auto* config = engine_->schema() ? engine_->schema()->config() : nullptr) {
      config->GetString(name_space_ + "/model", &model);
      config->GetBool(name_space_ + "/report", &report_);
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
    return segment->HasTag("abc");
  }

  rime::an<rime::Translation> Apply(rime::an<rime::Translation> translation,
                                    rime::CandidateList* candidates) override {
    if (!translation) return translation;
    vector<rime::an<rime::Candidate>> pulled;
    vector<size_t> sentences;  // in `pulled`, librime's order
    vector<bool> corrected;
    for (size_t others = 0; !translation->exhausted();) {
      auto c = translation->Peek();
      if (!c || c->start() != start_ || c->end() != end_) break;
      bool guess = false;
      if (librime_sentence(*c, &guess)) {
        sentences.push_back(pulled.size());
        corrected.push_back(guess);
      } else if (!sentences.empty() || ++others > kOthersBefore) {
        break;
      }
      pulled.push_back(c);
      translation->Next();
    }
    if (sentences.size() < 2) Report("no choice", Clock::now());  // so that no older report stays
    if (pulled.empty()) return translation;
    size_t first = sentences.empty() ? pulled.size() : sentences[0];
    size_t chosen = sentences.size() >= 2 ? Choose(pulled, sentences, corrected) : first;
    auto head = rime::New<rime::FifoTranslation>();
    for (size_t i = 0, k = 0; i < pulled.size(); i++) {
      bool sentence = k < sentences.size() && sentences[k] == i;
      if (sentence) k++;
      if (i == first && chosen != first) head->Append(pulled[chosen]);
      if (!sentence || i == first) head->Append(pulled[i]);
    }
    rime::an<rime::Translation> merged = head + translation;
    return merged;
  }

 private:
  struct Item {
    size_t index;  // in `pulled`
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

  // What was already picked in this composition, before this segment.
  string Picked() const {
    string text;
    for (const auto& segment : engine_->context()->composition())
      if (segment.end <= start_ && segment.status >= rime::Segment::kSelected)
        if (auto c = segment.GetSelectedCandidate()) text += c->text();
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

  // The sentence to show first: librime's first unless the model prefers another one.
  size_t Choose(const vector<rime::an<rime::Candidate>>& pulled, const vector<size_t>& sentences,
                const vector<bool>& corrected) {
    auto t0 = Clock::now();
    const size_t first = sentences[0];
    if (t0 < resting_until_) return Report("resting", t0), first;
    auto m = Acquire();
    if (!m) return Report("no model", t0), first;  // loading, missing or damaged
    std::unique_lock<std::mutex> tree(m->tree, std::try_to_lock);
    if (!tree) return Report("busy", t0), first;
    auto want = context_tokens(*m, engine_->context()->get_property(kProperty));
    if (m->context != want) {
      if (!sync_) {
        tree.unlock();
        want_context(m, std::move(want));
        return Report("context", t0), first;
      }
      try {
        run_context(*m, want);
      } catch (...) {
        m->context.clear();
        return Report("failed", t0), first;
      }
    }
    vector<int> picked = context_tokens(*m, Picked());
    picked.erase(picked.begin());  // [CLS]
    vector<Item> items;
    for (size_t k = 0; k < sentences.size(); k++) {
      Item item{sentences[k], corrected[k], picked};
      u32string text = decode(pulled[item.index]->text());
      for (char32_t c : text) {
        auto it = m->vocab.find(c);
        if (!is_han(c) || it == m->vocab.end()) break;
        item.tokens.push_back(it->second);
      }
      if (text.size() < kMinChars || item.tokens.size() != picked.size() + text.size()) {
        if (k == 0) return Report("unscored", t0), first;  // nothing to compare with
        continue;
      }
      items.push_back(std::move(item));
    }
    if (items.size() < 2) return Report("unscored", t0), first;
    size_t done = 0;
    auto scoring = Clock::now();
    try {
      done = Score(*m, items, t0);
    } catch (...) {
      m->context.clear();
      return Report("failed", t0), first;
    }
    // A Mac this busy or slow needs the time for typing: the model sits out for a while.
    if (ms_since(scoring) > slow_ms_) resting_until_ = Clock::now() + kRest;
    // librime's first competes even as a guess; the other guesses never move up.
    const Item* best = &items[0];
    size_t guesses = items[0].corrected;
    for (size_t k = 1; k < done; k++) {
      guesses += items[k].corrected;
      if (!items[k].corrected && items[k].score > best->score) best = &items[k];
    }
    if (report_) {
      char line[160];
      std::snprintf(line, sizeof line,
                    "ms=%.2f items=%zu done=%zu moved=%d new=%d nodes=%d ctx=%zu picked=%zu guesses=%zu",
                    ms_since(t0), items.size(), done, best->index != first, new_nodes_, m->lm.size(),
                    m->context.size(), picked.size(), guesses);
      engine_->context()->set_property("lm_rerank", line);
    }
    return best->index;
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
