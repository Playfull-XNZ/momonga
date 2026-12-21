#include <limits.h>
#include <rime_api.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

// 全角字符 (full_shape) and 中文时使用英文标点 (ascii_punct) in a real 词库, in Chinese mode.
//   shape SCHEMA STATE [all]
// STATE is what the two switches start as, ascii_punct then full_shape ("01": only 全角 on),
// which checks the key Momonga wrote for each. With "all", it prints and checks what 123, a
// letter committed as typed with Return, and ,. give in Chinese in all four combinations, and
// what 1 a , . give in English with 全角 off and on, and lists the bindings that toggle full_shape.
enum { kReturn = 0xff0d };

static RimeApi *api;
static RimeSessionId session;

static int fail(const char *what) {
  fprintf(stderr, "%s\n", what);
  return 0;
}

// What one key gives from nothing typed: the text 小飞鼠 commits, or the key itself when the app
// gets it. A key that starts a composition shows it, then what the first candidate commits:
// "[,]，" for a comma that waits in the composition and commits ，.
static void key(int code, char *out, size_t size) {
  char typed[8] = {(char)code, 0};
  out[0] = 0;
  if (!api->process_key(session, code, 0)) {
    snprintf(out, size, "%s", typed);
    return;
  }
  RIME_STRUCT(RimeCommit, commit);
  if (api->get_commit(session, &commit)) {
    snprintf(out, size, "%s", commit.text ? commit.text : "");
    api->free_commit(&commit);
    return;
  }
  RIME_STRUCT(RimeContext, context);
  if (api->get_context(session, &context)) {
    snprintf(out, size, "[%s]", context.composition.preedit ? context.composition.preedit : "");
    api->free_context(&context);
  }
  size_t used = strlen(out);
  if (api->select_candidate_on_current_page(session, 0) && api->get_commit(session, &commit)) {
    snprintf(out + used, size - used, "%s", commit.text ? commit.text : "");
    api->free_commit(&commit);
  }
  api->clear_composition(session);
}

// The letter, committed as typed with Return.
static void raw(int code, char *out, size_t size) {
  out[0] = 0;
  if (!api->process_key(session, code, 0) || !api->process_key(session, kReturn, 0)) return;
  RIME_STRUCT(RimeCommit, commit);
  if (api->get_commit(session, &commit)) {
    snprintf(out, size, "%s", commit.text ? commit.text : "");
    api->free_commit(&commit);
  }
  api->clear_composition(session);
}

static int combinations(void) {
  int ok = 1;
  for (int punct = 0; punct <= 1; ++punct) {
    for (int shape = 0; shape <= 1; ++shape) {
      api->set_option(session, "ascii_punct", punct);
      api->set_option(session, "full_shape", shape);
      char one[32], two[32], three[32], letter[32], comma[32], period[32];
      key('1', one, sizeof one);
      key('2', two, sizeof two);
      key('3', three, sizeof three);
      raw('a', letter, sizeof letter);
      key(',', comma, sizeof comma);
      key('.', period, sizeof period);
      printf("  英文标点 %s, 全角 %s: 123 → %s %s %s   a ⏎ → %s   ,. → %s %s\n",
             punct ? "on " : "off", shape ? "on " : "off", one, two, three, letter, comma, period);
      // Off, the app types numbers as they are and Return commits the letter as typed. On, they
      // come out full width.
      ok &= !strcmp(one, shape ? "１" : "1") && !strcmp(three, shape ? "３" : "3") && !strcmp(letter, shape ? "ａ" : "a");
      // Without 英文标点, Chinese marks whatever 全角 says. With it, English marks, full width
      // while 全角 is on.
      ok &= !strcmp(comma, punct ? (shape ? "，" : ",") : "，");
      ok &= !strcmp(period, punct ? (shape ? "．" : ".") : "。");
    }
  }
  // In English the app types every key itself, unless 全角 is on: then 小飞鼠 types it full width.
  api->set_option(session, "ascii_mode", True);
  api->set_option(session, "ascii_punct", False);
  for (int shape = 0; shape <= 1; ++shape) {
    api->set_option(session, "full_shape", shape);
    char one[32], letter[32], comma[32], period[32];
    key('1', one, sizeof one);
    key('a', letter, sizeof letter);
    key(',', comma, sizeof comma);
    key('.', period, sizeof period);
    printf("  English, 全角 %s: 1 a , . → %s %s %s %s\n", shape ? "on " : "off", one, letter, comma, period);
    ok &= !strcmp(one, shape ? "１" : "1") && !strcmp(letter, shape ? "ａ" : "a");
    ok &= !strcmp(comma, shape ? "，" : ",") && !strcmp(period, shape ? "．" : ".");
  }
  api->set_option(session, "ascii_mode", False);
  api->set_option(session, "ascii_punct", False);
  api->set_option(session, "full_shape", False);
  return ok ? 1 : fail("全角字符 or 英文标点 typed something else");
}

// Bindings in the deployed schema, which includes what it imports from default.yaml.
static void bindings(const char *schema) {
  RimeConfig config = {0};
  if (!api->schema_open(schema, &config)) return;
  int count = (int)api->config_list_size(&config, "key_binder/bindings"), found = 0;
  for (int i = 0; i < count; ++i) {
    char path[64];
    snprintf(path, sizeof path, "key_binder/bindings/@%d/toggle", i);
    const char *toggle = api->config_get_cstring(&config, path);
    if (!toggle || strcmp(toggle, "full_shape")) continue;
    snprintf(path, sizeof path, "key_binder/bindings/@%d/accept", i);
    const char *accept = api->config_get_cstring(&config, path);
    snprintf(path, sizeof path, "key_binder/bindings/@%d/when", i);
    const char *when = api->config_get_cstring(&config, path);
    printf("  %s toggles full_shape (when %s)\n", accept ? accept : "?", when ? when : "?");
    found = 1;
  }
  if (!found) printf("  No key binding toggles full_shape (%d bindings)\n", count);
  api->config_close(&config);
}

int main(int argc, char **argv) {
  // 万象's Lua components open their files by path, so give absolute folders.
  char shared[PATH_MAX], user[PATH_MAX], log[PATH_MAX];
  if (argc < 3 || strlen(argv[2]) != 2 || !realpath("shared", shared) || !realpath("user", user)
      || !realpath("log", log)) return 2;
  RIME_STRUCT(RimeTraits, traits);
  traits.app_name = "rime.momonga_shape_test";
  traits.shared_data_dir = shared;
  traits.user_data_dir = user;
  traits.log_dir = log;
  traits.min_log_level = 1;
  api = rime_get_api();
  api->setup(&traits);
  api->deployer_initialize(&traits);
  api->initialize(&traits);
  session = api->deploy() ? api->create_session() : 0;
  char current[64] = {0};
  int ok = session && api->get_current_schema(session, current, sizeof current) && !strcmp(current, argv[1]);
  if (!ok) fail("wrong schema");
  if (ok) {
    int punct = api->get_option(session, "ascii_punct"), shape = api->get_option(session, "full_shape");
    printf("  Starts with 英文标点 %s and 全角 %s\n", punct ? "on" : "off", shape ? "on" : "off");
    ok = punct == (argv[2][0] == '1') && shape == (argv[2][1] == '1');
    if (!ok) fail("The switches start in another state than the keys Momonga wrote say");
  }
  if (ok && argc > 3 && !strcmp(argv[3], "all")) {
    api->set_option(session, "ascii_mode", False);
    ok = combinations();
    bindings(argv[1]);
  }
  if (!ok) fprintf(stderr, "全角字符 check failed in %s (active schema '%s')\n", argv[1], current);
  if (session) api->destroy_session(session);
  api->finalize();
  return ok ? 0 : 1;
}
