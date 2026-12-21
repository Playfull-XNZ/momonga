#include <limits.h>
#include <rime/key_table.h>
#include <rime_api.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

// What a real 词库 offers for typed letters, with the spelling rules Momonga wrote.
// Each argument after the schema is an input, optionally with checks: "sih" prints the
// first page, "hoa+好" needs 好 there for the whole input, "sih-是" fails if it is there,
// "sih^似乎" needs 似乎 first, and "nihc=ni hao" needs that preedit, which is then printed.
// "kandian>看点" then picks 看点 as a person would, so the user dictionary learns it, and
// "yiguizhengtu!异轨征途" deletes it from there as Control-Shift-Delete does. "AI#AI" needs
// AI on the page exactly once, and "jiaogeiEA~交给EA" presses Space until nothing is left
// and needs that to commit 交给EA.
// A candidate that covers only part of the input is printed with "…" and never counts.
// Highlighting shows what a candidate would commit without committing it, so the other
// checks teach the user dictionary nothing and the order stays the same from one input to
// the next. Capital letters are typed with Shift.
static RimeApi *api;
static RimeSessionId session;

// 万象 puts a space before some English words, as in " AI". Checks ignore spaces at either end.
static int same(const char *text, const char *word) {
  while (*text == ' ') ++text;
  size_t length = strlen(text);
  while (length && text[length - 1] == ' ') --length;
  return length == strlen(word) && !strncmp(text, word, length);
}

static int check(const char *argument) {
  char input[32], text[16][64], preedit[128] = "";
  int full[16];
  size_t length = strcspn(argument, "+-^=>!#~");
  if (!length || length >= sizeof input) return 0;
  snprintf(input, sizeof input, "%.*s", (int)length, argument);
  for (const char *p = input; *p; ++p)
    if (!api->process_key(session, *p, *p >= 'A' && *p <= 'Z' ? kShiftMask : 0)) return 0;
  RIME_STRUCT(RimeContext, context);
  if (!api->get_context(session, &context)) return 0;
  if (context.composition.preedit) snprintf(preedit, sizeof preedit, "%s", context.composition.preedit);
  int count = context.menu.num_candidates < 16 ? context.menu.num_candidates : 16;
  for (int i = 0; i < count; ++i)
    snprintf(text[i], sizeof text[i], "%s", context.menu.candidates[i].text);
  api->free_context(&context);
  printf("%-8s", input);
  for (int i = 0; i < count; ++i) {
    // False when the candidate is highlighted already, as the first one is.
    api->highlight_candidate_on_current_page(session, (size_t)i);
    RIME_STRUCT(RimeContext, preview);
    int shown = api->get_context(session, &preview);
    full[i] = shown && preview.menu.highlighted_candidate_index == i && preview.commit_text_preview
              && !strcmp(preview.commit_text_preview, text[i]);
    if (shown) api->free_context(&preview);
    printf(" %s%s", text[i], full[i] ? "" : "…");
  }
  if (strchr(argument, '=')) printf("  [%s]", preedit);
  printf("\n");
  for (const char *p = argument + length; *p; ) {
    char sign = *p++, word[64];
    size_t size = strcspn(p, "+-^=>!#~");
    snprintf(word, sizeof word, "%.*s", (int)size, p);
    p += size;
    if (sign == '=' || sign == '^') {
      int ok = sign == '=' ? !strcmp(preedit, word) : count > 0 && full[0] && same(text[0], word);
      if (!ok) {
        fprintf(stderr, "%s %s %s\n", input, sign == '=' ? "does not show" : "does not put first", word);
        return 0;
      }
      continue;
    }
    if (sign == '~') {
      char committed[128] = "";
      api->highlight_candidate_on_current_page(session, 0);
      for (int presses = 0; presses < 8 && api->get_context(session, &context); ++presses) {
        int composing = context.composition.length > 0;
        api->free_context(&context);
        if (!composing) break;
        RIME_STRUCT(RimeCommit, commit);
        if (api->process_key(session, ' ', 0) && api->get_commit(session, &commit)) {
          strncat(committed, commit.text, sizeof committed - strlen(committed) - 1);
          api->free_commit(&commit);
        }
      }
      if (!same(committed, word)) {
        fprintf(stderr, "%s commits %s with Space, not %s\n", input, committed, word);
        return 0;
      }
      continue;
    }
    int found = -1, times = 0;
    for (int i = 0; i < count; ++i) if (full[i] && same(text[i], word)) found = i, ++times;
    if (sign == '#') {
      if (times != 1) {
        fprintf(stderr, "%s offers %s %d times\n", input, word, times);
        return 0;
      }
      continue;
    }
    if (sign == '>' || sign == '!') {
      if (found < 0) {
        fprintf(stderr, "%s does not offer %s to %s\n", input, word, sign == '>' ? "pick" : "delete");
        return 0;
      }
      if (sign == '>') {
        RIME_STRUCT(RimeCommit, commit);
        if (!api->select_candidate_on_current_page(session, (size_t)found) || !api->get_commit(session, &commit)) return 0;
        int ok = commit.text && same(commit.text, word);
        api->free_commit(&commit);
        if (!ok) return 0;
      } else if (!api->delete_candidate_on_current_page(session, (size_t)found)) {
        return 0;
      }
      continue;
    }
    if ((found >= 0) != (sign == '+')) {
      fprintf(stderr, "%s %s %s\n", input, sign == '+' ? "does not offer" : "offers", word);
      return 0;
    }
  }
  api->clear_composition(session);
  return 1;
}

int main(int argc, char **argv) {
  // 万象's Lua components open their files by path, so give absolute folders.
  char shared[PATH_MAX], user[PATH_MAX], log[PATH_MAX];
  if (argc < 3 || !realpath("shared", shared) || !realpath("user", user) || !realpath("log", log)) return 2;
  RIME_STRUCT(RimeTraits, traits);
  traits.app_name = "rime.momonga_spelling_test";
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
  if (ok) api->set_option(session, "ascii_mode", False);
  for (int i = 2; ok && i < argc; ++i) ok = check(argv[i]);
  if (!ok) fprintf(stderr, "Spelling check failed in %s (active schema '%s')\n", argv[1], current);
  if (session) api->destroy_session(session);
  api->finalize();
  return ok ? 0 : 1;
}
