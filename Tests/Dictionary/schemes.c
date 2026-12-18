#include <rime_api.h>
#include <stdio.h>
#include <string.h>

static int check_word(RimeApi *api, RimeSessionId session, const char *input, const char *word) {
  for (const char *p = input; *p; ++p) {
    if (!api->process_key(session, *p, 0)) return 0;
  }
  RIME_STRUCT(RimeContext, context);
  if (!api->get_context(session, &context)) return 0;
  int ok = context.menu.num_candidates == 1 && !strcmp(context.menu.candidates[0].text, word);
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
