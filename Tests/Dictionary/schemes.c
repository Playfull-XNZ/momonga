#include <rime_api.h>
#include <stdio.h>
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

int main(int argc, char **argv) {
  if (argc != 4 || (strcmp(argv[1], "deploy") && strcmp(argv[1], "restart"))) return 2;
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
  int ready = !strcmp(argv[1], "restart") || api->deploy();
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
  if (!ok) fprintf(stderr, "%s failed: expected %s (%s), active schema '%s'\n",
                   argv[1], argv[2], argv[3], current);
  if (session) api->destroy_session(session);
  api->finalize();
  return ok ? 0 : 1;
}
