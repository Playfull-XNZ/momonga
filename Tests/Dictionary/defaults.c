#include <limits.h>
#include <rime_api.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

// A new install that Momonga's own code set up, with the real pinned schemes. Every
// 词库 gets the same settings: Shift+space reaches the app, the backtick types 「·」,
// nine candidates a page, Shift and Caps Lock commit the code and switch to English,
// and emoji wherever the scheme has emoji data.
enum { kShift = 1 << 0, kRelease = 1 << 30, kShiftL = 0xffe1, kShiftR = 0xffe2 };

static RimeApi *api;
static RimeSessionId session;

static int committed(const char *expected) {
  RIME_STRUCT(RimeCommit, commit);
  int received = api->get_commit(session, &commit);
  int ok = expected ? received && commit.text && !strcmp(commit.text, expected) : !received;
  if (received) api->free_commit(&commit);
  const char *raw = api->get_input(session);
  return ok && (!raw || !*raw);
}

static int type(const char *input) {
  for (const char *p = input; *p; ++p)
    if (!api->process_key(session, *p, 0)) return 0;
  return 1;
}

static int fail(const char *what) {
  fprintf(stderr, "%s\n", what);
  return 0;
}

// `first` lists the leading candidates in order. `anywhere` must be on the first page,
// and a `full` page shows nine.
static int candidates(const char *input, const char *first[], const char *anywhere, int full) {
  if (!type(input)) return fail("typing failed");
  RIME_STRUCT(RimeContext, context);
  if (!api->get_context(session, &context)) return fail("no context");
  RimeMenu menu = context.menu;
  int ok = menu.page_size == 9 && (!full || menu.num_candidates == 9);
  for (int i = 0; ok && first && first[i]; ++i)
    ok = menu.candidates[i].text && !strcmp(menu.candidates[i].text, first[i]);
  int found = !anywhere;
  for (int i = 0; ok && !found && i < menu.num_candidates; ++i)
    found = menu.candidates[i].text && !strcmp(menu.candidates[i].text, anywhere);
  printf("%s:", input);
  for (int i = 0; i < menu.num_candidates; ++i) printf(" %s", menu.candidates[i].text);
  printf(" (page size %d)\n", menu.page_size);
  api->free_context(&context);
  api->clear_composition(session);
  return ok && found;
}

static int switch_key(const char *name) {
  RimeConfig config = {0};
  if (!api->config_open("default", &config)) return 0;
  char path[64];
  snprintf(path, sizeof path, "ascii_composer/switch_key/%s", name);
  const char *value = api->config_get_cstring(&config, path);
  int ok = value && !strcmp(value, "commit_code");
  api->config_close(&config);
  return ok;
}

static int check(const char *schema) {
  char current[64] = {0};
  if (!api->get_current_schema(session, current, sizeof current) || strcmp(current, schema))
    return fail("wrong schema");
  api->set_option(session, "ascii_mode", False);
  // V2-T5-6: 万象 bound Shift+space to "next scheme" even with nothing typed.
  if (api->process_key(session, ' ', kShift) || api->process_key(session, ' ', kShift | kRelease) ||
      !committed(NULL)) return fail("Shift+space did not reach the app");
  if (!api->get_current_schema(session, current, sizeof current) || strcmp(current, schema))
    return fail("Shift+space switched the scheme");
  // V2-T5-5: nine candidates a page and emoji on. Check before anything is typed:
  // 万象 puts a space before English that follows English it committed.
  int pinyin = !strcmp(schema, "luna_pinyin_simp");
  if (!candidates("shi", NULL, pinyin ? NULL : "🔟", 1)) return fail("candidates for shi");
  if (!pinyin) {
    // Kept from before: English completion and the backslash still work.
    const char *english[] = {"passenger", "passengers", NULL};
    if (!candidates("passen", english, NULL, 0) || !candidates("passenger", english, NULL, 0))
      return fail("English completion");
    if (!candidates("kaixin", NULL, "😄", 0)) return fail("no emoji for kaixin");
    if (!api->process_key(session, '\\', 0) || !committed("、")) return fail("backslash did not type 、");
  }
  // V2-T5-4: the backtick types the middle dot in every 词库.
  if (!api->process_key(session, '`', 0) || !committed("·")) return fail("backtick did not type ·");
  // V2-T5-5: Shift and Caps Lock commit the code and switch to English.
  if (!switch_key("Shift_L") || !switch_key("Shift_R") || !switch_key("Caps_Lock"))
    return fail("Shift or Caps Lock does not commit the code");
  for (int key = kShiftL; key <= kShiftR; ++key) {
    if (!type("ni")) return fail("typing failed");
    api->process_key(session, key, 0);
    api->process_key(session, key, kShift | kRelease);
    if (!committed("ni") || !api->get_option(session, "ascii_mode")) return fail("Shift did not commit ni");
    api->set_option(session, "ascii_mode", False);
  }
  return 1;
}

int main(int argc, char **argv) {
  // 万象's Lua components open their files by path, so give absolute folders.
  char shared[PATH_MAX], user[PATH_MAX], log[PATH_MAX];
  if (argc != 2 || !realpath("shared", shared) || !realpath("user", user) || !realpath("log", log)) return 2;
  RIME_STRUCT(RimeTraits, traits);
  traits.app_name = "rime.momonga_defaults_test";
  traits.shared_data_dir = shared;
  traits.user_data_dir = user;
  traits.log_dir = log;
  traits.min_log_level = 1;
  api = rime_get_api();
  api->setup(&traits);
  api->deployer_initialize(&traits);
  api->initialize(&traits);
  session = api->deploy() ? api->create_session() : 0;
  int ok = session && check(argv[1]);
  if (!ok) fprintf(stderr, "New-install settings failed for %s\n", argv[1]);
  if (session) api->destroy_session(session);
  api->finalize();
  return ok ? 0 : 1;
}
