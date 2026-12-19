#include <rime_api.h>
#include <stdio.h>
#include <string.h>

static int check_candidates(RimeApi *api, RimeSessionId session, const char *input,
                            const char *expected, const char *control, int present) {
  api->clear_composition(session);
  for (const char *p = input; *p; ++p) {
    if (!api->process_key(session, *p, 0)) {
      fprintf(stderr, "Key %c rejected for %s\n", *p, input);
      return 0;
    }
  }
  RimeCandidateListIterator iterator = {0};
  if (!api->candidate_list_begin(session, &iterator)) {
    fprintf(stderr, "Cannot enumerate candidates for %s\n", input);
    return 0;
  }
  int matches_expected = 0, control_count = 0, selected = -1;
  printf("%s:", input);
  while (api->candidate_list_next(&iterator)) {
    const char *text = iterator.candidate.text;
    printf(" [%s]", text ? text : "(null)");
    if (!text) continue;
    if (!strcmp(text, expected)) {
      ++matches_expected;
      selected = iterator.index;
    }
    if (!strcmp(text, control)) ++control_count;
  }
  printf("\n");
  api->candidate_list_end(&iterator);
  // The control word must survive deletion. An empty or broken dictionary
  // would otherwise appear to pass the absence check.
  if (control_count != 1 || matches_expected != present) return 0;
  if (!present) return 1;
  if (selected != 0 || !api->select_candidate(session, (size_t)selected)) return 0;
  RIME_STRUCT(RimeCommit, commit);
  if (!api->get_commit(session, &commit)) return 0;
  int matches = commit.text && !strcmp(commit.text, expected);
  if (matches) printf("commit: %s\n", commit.text);
  api->free_commit(&commit);
  return matches;
}

int main(int argc, char **argv) {
  if (argc != 3
      || (strcmp(argv[1], "deploy") && strcmp(argv[1], "restart"))
      || (strcmp(argv[2], "present") && strcmp(argv[2], "absent"))) {
    fprintf(stderr, "Usage: %s <deploy|restart> <present|absent>\n", argv[0]);
    return 2;
  }
  RIME_STRUCT(RimeTraits, traits);
  traits.app_name = "rime.momonga_test";
  traits.distribution_name = "Momonga dictionary test";
  traits.distribution_code_name = "momonga_test";
  traits.distribution_version = "1";
  traits.shared_data_dir = "./shared";
  traits.user_data_dir = "./user";
  traits.prebuilt_data_dir = "./prebuilt";
  traits.staging_dir = "./build";
  traits.log_dir = "./log";
  traits.min_log_level = 1;
  RimeApi *api = rime_get_api();
  api->setup(&traits);
  api->deployer_initialize(&traits);
  api->initialize(&traits);
  if (!strcmp(argv[1], "deploy") && !api->deploy()) {
    fprintf(stderr, "librime deployment failed\n");
    api->finalize();
    return 1;
  }
  RimeSessionId session = api->create_session();
  int success = 0;
  if (session && api->select_schema(session, "wanxiang")) {
    const int present = !strcmp(argv[2], "present");
    success = check_candidates(api, session, "lantingceshi", "蓝汀测试", "兰亭测试", present)
           && check_candidates(api, session, "xiaofeishu", "小飞鼠", "小飞书", present)
           && check_candidates(api, session, "momonga", "Momonga", "MomongaTest", present);
  }
  if (session) api->destroy_session(session);
  api->finalize();
  return success ? 0 : 1;
}
