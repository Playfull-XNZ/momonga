#include <rime_api.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

// A live Rime session can return a non-null pointer for an empty composition.
// Interleave two clients and abandon every possible prefix in one of them.
static int check_prefixes(RimeApi *api, RimeSessionId session, const char *input) {
  RimeSessionId other = api->create_session();
  if (!other) return 0;
  int ok = api->process_key(other, 'x', 0);
  for (size_t n = 0; ok && n <= strlen(input); ++n) {
    for (size_t i = 0; ok && i < n; ++i)
      ok = api->process_key(session, input[i], 0);
    const char *raw = api->get_input(session);
    ok = ok && raw && strlen(raw) == n && !strncmp(raw, input, n) && api->get_caret_pos(session) == n;
    for (int i = 0; ok && i < 2; ++i) {
      api->clear_composition(session);
      raw = api->get_input(session);
      ok = (!raw || !*raw) && api->get_caret_pos(session) == 0;
      RIME_STRUCT(RimeCommit, unexpected);
      if (api->get_commit(session, &unexpected)) {
        api->free_commit(&unexpected);
        ok = 0;
      }
      raw = api->get_input(other);
      ok = ok && raw && !strcmp(raw, "x");
    }
    if (!ok) fprintf(stderr, "Failed to isolate %s at prefix %zu\n", input, n);
  }
  api->destroy_session(other);
  return ok;
}

static int check_word(RimeApi *api, RimeSessionId session, const char *input, const char *word) {
  if (!check_prefixes(api, session, input)) return 0;
  for (const char *p = input; *p; ++p) {
    if (!api->process_key(session, *p, 0)) return 0;
  }
  RIME_STRUCT(RimeContext, context);
  if (!api->get_context(session, &context)) return 0;
  int ok = context.menu.num_candidates == 1
        && context.menu.candidates
        && context.menu.candidates[0].text
        && !strcmp(context.menu.candidates[0].text, word);
  api->free_context(&context);
  if (!ok || !api->select_candidate(session, 0)) return 0;
  RIME_STRUCT(RimeCommit, commit);
  if (!api->get_commit(session, &commit)) return 0;
  ok = commit.text && !strcmp(commit.text, word);
  api->free_commit(&commit);
  if (ok) printf("%s -> %s\n", input, word);
  return ok;
}

// ASCII punctuation passes through to the client. Chinese punctuation and
// numeric selections must each produce exactly one complete commit.
static int check_key(RimeApi *api, RimeSessionId session, int key, const char *expected) {
  int handled = api->process_key(session, key, 0);
  RIME_STRUCT(RimeCommit, commit);
  int received = api->get_commit(session, &commit);
  int ok = expected ? handled && received && commit.text && !strcmp(commit.text, expected)
                    : !handled && !received;
  if (received) api->free_commit(&commit);
  const char *raw = api->get_input(session);
  if (!ok || (raw && *raw) || api->get_caret_pos(session)) return 0;
  RIME_STRUCT(RimeCommit, extra);
  if (!api->get_commit(session, &extra)) return 1;
  api->free_commit(&extra);
  return 0;
}

static int check_emoji(RimeApi *api, RimeSessionId session, int enabled, int ascii) {
  if (!!api->get_option(session, "emoji") != enabled ||
      !!api->get_option(session, "ascii_punct") != ascii) return 0;
  const char *examples[][4] = {
    {"kaixin", "开心", "😄", NULL}, {"hongxin", "红心", "❤️", NULL},
    {"chengxuyuan", "程序员", "👨‍💻", "👩‍💻"}, {"zhongguo", "中国", "🇨🇳", NULL},
    {"yi", "一", "1️⃣", NULL}
  };
  for (size_t i = 0; i < sizeof examples / sizeof examples[0]; ++i) {
    const char **item = examples[i];
    int count = !enabled ? 1 : item[3] ? 3 : 2;
    for (int j = 0; j < count; ++j) {
      for (const char *p = item[0]; *p; ++p)
        if (!api->process_key(session, *p, 0)) return 0;
      // Two entries per page force a round trip before selecting 👩‍💻.
      int page = j / 2, index = j % 2;
      if (page && (!api->change_page(session, 0) || !api->change_page(session, 1) ||
                   !api->change_page(session, 0))) return 0;
      RIME_STRUCT(RimeContext, context);
      if (!api->get_context(session, &context)) return 0;
      RimeMenu menu = context.menu;
      int remaining = count - page * 2;
      int ok = menu.page_no == page && menu.num_candidates == (remaining > 2 ? 2 : remaining)
            && !!menu.is_last_page == (remaining <= 2) && menu.candidates
            && menu.candidates[index].text && !strcmp(menu.candidates[index].text, item[j + 1]);
      api->free_context(&context);
      if (!ok || !check_key(api, session, '1' + index, item[j + 1]) ||
          !check_key(api, session, ',', ascii ? NULL : "，")) {
        fprintf(stderr, "Emoji selection %s[%d] expected %s, emoji=%d ascii_punct=%d\n",
                item[0], j, item[j + 1], enabled, ascii);
        return 0;
      }
    }
  }
  return 1;
}

int main(int argc, char **argv) {
  if (argc != 4 || (strcmp(argv[1], "deploy") && strcmp(argv[1], "restart") && strcmp(argv[1], "launch"))) return 2;
  RIME_STRUCT(RimeTraits, traits);
  traits.app_name = "rime.momonga_schemes_test";
  traits.shared_data_dir = "./shared";
  traits.user_data_dir = "./user";
  traits.log_dir = "./log";
  traits.min_log_level = 1;
  RimeApi *api = rime_get_api();
  api->setup(&traits);
  api->deployer_initialize(&traits);
  api->initialize(&traits);
  int ready = strcmp(argv[1], "deploy") || api->deploy();
  // "launch" runs the input method's startup check. It deploys files that
  // changed while the input method was not running.
  if (!strcmp(argv[1], "launch")) {
    api->start_maintenance(False);
    api->join_maintenance_thread();
  }
  RimeSessionId session = ready ? api->create_session() : 0;
  char current[64] = {0};
  int ok = session && api->get_current_schema(session, current, sizeof current)
                   && !strcmp(current, argv[2]);
  if (ok && !strcmp(current, "wanxiang")) {
    RimeConfig config = {0};
    ok = api->schema_open(current, &config);
    if (ok) {
      ok = !api->config_get_cstring(&config, "grammar/language");
      api->config_close(&config);
    }
  }
  ok = ok && check_word(api, session, "wanxiang", argv[3])
          && check_word(api, session, "xiaofeishu", "小飞鼠");
  const char *fuzzy = getenv("CHECK_FUZZY");
  if (ok && fuzzy) {
    int enabled = !strcmp(fuzzy, "on");
    ok = !!api->get_option(session, "ascii_punct") == enabled
      && check_word(api, session, "wuanxiang", argv[3])
      && check_word(api, session, "zhongguo", "中国");
    const char *examples[][2] = {{"zongguo", "中国"}, {"cifan", "吃饭"}, {"chihan", "吃饭"},
                                  {"sanshen", "上升"}, {"lihao", "你好"}, {"sengling", "森林"}, {"len", "人"}};
    for (size_t i = 0; ok && i < sizeof examples / sizeof examples[0]; ++i) {
      if (enabled) {
        ok = check_word(api, session, examples[i][0], examples[i][1]);
      } else {
        for (const char *p = examples[i][0]; *p; ++p) api->process_key(session, *p, 0);
        RIME_STRUCT(RimeContext, context);
        if (api->get_context(session, &context)) {
          for (int j = 0; j < context.menu.num_candidates; ++j)
            if (!strcmp(context.menu.candidates[j].text, examples[i][1])) ok = 0;
          api->free_context(&context);
        }
        api->clear_composition(session);
      }
      if (!ok) fprintf(stderr, "Fuzzy %s failed for %s\n", fuzzy, examples[i][0]);
    }
  }
  const char *emoji = getenv("CHECK_EMOJI");
  if (ok && emoji)
    ok = !strcmp(current, "momonga_ice") && check_emoji(api, session, emoji[0] == '1', emoji[1] == '1');
  if (!ok) fprintf(stderr, "%s failed: expected %s (%s), active schema '%s'\n",
                   argv[1], argv[2], argv[3], current);
  if (session) api->destroy_session(session);
  api->finalize();
  return ok ? 0 : 1;
}
