#include <ctype.h>
#include <limits.h>
#include <mach/mach.h>
#include <rime_api.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

// The first page for typed inputs, one line each: the input, its candidates, what the
// language model filter reported (property lm_rerank, with lm_rerank/report on), and the
// process footprint in MB.
// Arguments after the schema:
//   jintian     types the letters one by one, prints, and clears the input
//   !jintian    sets the whole input at once, as a second request for the same letters does
//   jintian#1   types, prints, and picks candidate 1 (or the one with the text after #), which
//               the user dictionary learns
//   jintian-0   types, prints, and deletes candidate 0 as Control-Shift-Delete does
//               (LearnedWords.forget): property momonga_forget, then librime's deletion
//   <           presses Backspace, as right after a commit
//   ?j          prints the learned words whose codes start with j, as the companion's list reads
//               them through Momonga's filter: "text:times picked", separated by spaces. Reading
//               them adds a listener of commits to the session, as the list's own session has.
//   =           prints the menu as it is, after picking part of the input; =#1 (or =#text) then
//               picks from it
//   @text       sets the text before the cursor (property lm_rerank_context)
//   %name       prints the session property name: "%name<TAB>value", such as _lm_rerank_front
//   ~100        waits 100 ms
//   ^           closes the session and opens a new one, as when an app quits and another starts
//   *           redeploys as the input method does: librime stops and starts with a full check;
//               *name then opens the session in the schema name instead
static RimeApi *api;
static RimeSessionId session;

static int open_session(const char *schema) {
  session = api->create_session();
  if (!session || !api->select_schema(session, schema)) return 0;
  api->set_option(session, "ascii_mode", False);
  return 1;
}

// A candidate's text, with a tab or line break in it written as \t or \n so that each input stays one
// line of four fields (雾凇 lists a tab for "ta", after "tab").
static void print_text(const char *text) {
  for (const char *c = text; *c; ++c) {
    if (*c == '\t') fputs("\\t", stdout);
    else if (*c == '\n') fputs("\\n", stdout);
    else putchar(*c);
  }
}

static int show(const char *argument) {
  char input[1024];
  const char *pick = strchr(argument, '#');
  const char *forget = strchr(argument, '-');
  int at_once = argument[0] == '!', as_is = argument[0] == '=' && (!argument[1] || argument[1] == '#');
  if (at_once) argument++;
  size_t length = pick ? (size_t)(pick - argument) : forget ? (size_t)(forget - argument) : strlen(argument);
  if (!length || length >= sizeof input) return 0;
  snprintf(input, sizeof input, "%.*s", (int)length, argument);
  if (at_once) {
    if (!api->set_input(session, input)) return 0;
  } else if (!as_is) {
    for (const char *p = input; *p; ++p)
      if (!api->process_key(session, *p, 0)) return 0;
  }
  RIME_STRUCT(RimeContext, context);
  if (!api->get_context(session, &context)) return 0;
  printf("%s\t", input);
  int picked = pick && isdigit((unsigned char)pick[1]) ? atoi(pick + 1) : -1;
  for (int i = 0; i < context.menu.num_candidates; ++i) {
    if (i) putchar(' ');
    print_text(context.menu.candidates[i].text);
    if (pick && !strcmp(context.menu.candidates[i].text, pick + 1)) picked = i;
  }
  api->free_context(&context);
  char report[256] = "";
  api->get_property(session, "lm_rerank", report, sizeof report - 1);
  api->set_property(session, "lm_rerank", "");
  task_vm_info_data_t vm;
  mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
  long footprint = task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vm, &count) == KERN_SUCCESS
                       ? (long)(vm.phys_footprint >> 20) : -1;
  printf("\t%s\t%ld\n", report, footprint);
  fflush(stdout);
  if (pick) return picked >= 0 && api->select_candidate_on_current_page(session, (size_t)picked);
  int deleted = 1;
  if (forget) {
    api->set_property(session, "momonga_forget", forget + 1);
    deleted = api->delete_candidate(session, (size_t)atoi(forget + 1));
    api->set_property(session, "momonga_forget", "");
  }
  api->clear_composition(session);
  return deleted;
}

static int learned(const char *letter) {
  static char result[1 << 16];
  result[0] = 0;
  api->set_property(session, "momonga_learned", letter);
  api->get_property(session, "momonga_learned_result", result, sizeof result - 1);
  printf("?%s\t", letter);
  // Lines of text, text as shown, code, times picked and weight; the last one ends with a break too.
  int count = 0;
  for (char *line = result, *end; (end = strchr(line, '\n')); line = end + 1) {
    *end = 0;
    char *field[5] = {line};
    int n = 1;
    for (char *c = line; *c && n < 5; ++c)
      if (*c == '\t') { *c = 0; field[n++] = c + 1; }
    if (n == 5) printf("%s%s:%s", count++ ? " " : "", field[0], field[3]);
  }
  printf("\n");
  fflush(stdout);
  return 1;
}

static int property(const char *name) {
  char value[1024] = "";
  api->get_property(session, name, value, sizeof value - 1);
  printf("%%%s\t%s\n", name, value);
  fflush(stdout);
  return 1;
}

static int redeploy(const char *schema) {
  api->destroy_session(session);
  api->finalize();
  api->initialize(NULL);
  if (api->start_maintenance(True)) api->join_maintenance_thread();
  return open_session(schema);
}

int main(int argc, char **argv) {
  char shared[PATH_MAX], user[PATH_MAX], log[PATH_MAX];
  if (argc < 2 || !realpath("shared", shared) || !realpath("user", user) || !realpath("log", log)) return 2;
  RIME_STRUCT(RimeTraits, traits);
  traits.app_name = "rime.momonga_rerank_test";
  traits.shared_data_dir = shared;
  traits.user_data_dir = user;
  traits.log_dir = log;
  traits.min_log_level = 1;
  api = rime_get_api();
  api->setup(&traits);
  api->deployer_initialize(&traits);
  api->initialize(&traits);
  int ok = api->deploy() && open_session(argv[1]);
  for (int i = 2; ok && i < argc; ++i) {
    if (argv[i][0] == '@') api->set_property(session, "lm_rerank_context", argv[i] + 1);
    else if (argv[i][0] == '~') usleep((useconds_t)atoi(argv[i] + 1) * 1000);
    else if (argv[i][0] == '^') ok = api->destroy_session(session) && open_session(argv[1]);
    else if (argv[i][0] == '*') ok = redeploy(argv[i][1] ? argv[i] + 1 : argv[1]);
    else if (argv[i][0] == '<') api->process_key(session, 0xff08, 0);  // XK_BackSpace, unhandled after a commit
    else if (argv[i][0] == '?') ok = learned(argv[i] + 1);
    else if (argv[i][0] == '%') ok = property(argv[i] + 1);
    else ok = show(argv[i]);
  }
  if (!ok) fprintf(stderr, "Rerank probe failed in %s\n", argv[1]);
  if (session) api->destroy_session(session);
  api->finalize();
  return ok ? 0 : 1;
}
