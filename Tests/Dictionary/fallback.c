#include <rime_api.h>
#include <stdio.h>
#include <string.h>

static int check(RimeApi *api, RimeSessionId session, const char *expected) {
  for (const char *p = "zhongguo"; *p; ++p) {
    if (!api->process_key(session, *p, 0)) return 0;
  }
  RIME_STRUCT(RimeContext, context);
  if (!api->get_context(session, &context)) return 0;
  int selected = -1;
  if (context.menu.candidates) {
    for (int i = 0; i < context.menu.num_candidates; ++i) {
      const char *text = context.menu.candidates[i].text;
      if (text && !strcmp(text, expected)) selected = i;
    }
  }
  api->free_context(&context);
  if (selected < 0 || !api->select_candidate(session, (size_t)selected)) return 0;
  RIME_STRUCT(RimeCommit, commit);
  if (!api->get_commit(session, &commit)) return 0;
  int ok = commit.text && !strcmp(commit.text, expected);
  api->free_commit(&commit);
  if (ok) printf("luna_pinyin_simp: zhongguo -> %s\n", expected);
  return ok;
}

int main(void) {
  RIME_STRUCT(RimeTraits, traits);
  traits.app_name = "rime.momonga_fallback_test";
  traits.shared_data_dir = ".";
  traits.user_data_dir = "../user";
  traits.log_dir = "../log";
  traits.min_log_level = 1;
  RimeApi *api = rime_get_api();
  api->setup(&traits);
  api->deployer_initialize(&traits);
  api->initialize(&traits);
  RimeSessionId session = api->deploy() ? api->create_session() : 0;
  char current[64] = {0};
  int ok = session && api->get_current_schema(session, current, sizeof current)
                   && !strcmp(current, "luna_pinyin_simp") && check(api, session, "中国");
  if (ok) {
    api->set_option(session, "zh_hans", 0);
    api->set_option(session, "zh_hant", 1);
    ok = check(api, session, "中國");
  }
  if (session) api->destroy_session(session);
  api->finalize();
  if (!ok) fprintf(stderr, "Luna Pinyin deployment, candidate or commit failed\n");
  return ok ? 0 : 1;
}
