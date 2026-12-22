// Times typing the way the input method does it: one session for every sentence, and after each
// key the context the candidate panel shows. nova-eval's rime_replay, which does the scoring, opens
// a new session for each sentence and reads the candidates once, after the last key.
//
//   timing USER_DIR SHARED_DIR SCHEMA DATA zrm|pinyin EVERY [CONTEXT_PROPERTY] > timing.tsv
//
// Types every EVERYth sentence of DATA (nova-eval.tsv), the keys from the zrm or pinyin column,
// pinyin without separators as rime_replay types it by default. With CONTEXT_PROPERTY, each
// sentence's context column goes to that session property before its first key ("-" when it is
// empty), as rime_replay --context-prop does and the input method would. Nothing is committed, so
// the user dictionary learns nothing. A first, untimed sentence brings the dictionaries and the
// models into memory, as the input method's read-ahead does. Prints for each sentence:
//   id<TAB>milliseconds for all its keys<TAB>milliseconds for the slowest key<TAB>first candidate
//   <TAB>each key's milliseconds, separated by commas
#include <rime_api.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

static double now_ms(void) {
  struct timespec ts;
  clock_gettime(CLOCK_UPTIME_RAW, &ts);
  return ts.tv_sec * 1e3 + ts.tv_nsec / 1e6;
}

// Splits a line at tabs in place and returns the number of fields.
static int split(char *line, char **fields, int max) {
  int n = 0;
  fields[n++] = line;
  for (char *c = line; *c && n < max; ++c)
    if (*c == '\t') { *c = 0; fields[n++] = c + 1; }
  return n;
}

static int column(char **header, int n, const char *name) {
  for (int i = 0; i < n; ++i)
    if (!strcmp(header[i], name)) return i;
  fprintf(stderr, "No column %s\n", name);
  exit(1);
}

int main(int argc, char **argv) {
  if ((argc != 7 && argc != 8) || (strcmp(argv[5], "zrm") && strcmp(argv[5], "pinyin")) || atoi(argv[6]) < 1) {
    fprintf(stderr, "usage: timing USER_DIR SHARED_DIR SCHEMA DATA zrm|pinyin EVERY [CONTEXT_PROPERTY]\n");
    return 2;
  }
  int every = atoi(argv[6]);
  const char *context_property = argc == 8 ? argv[7] : NULL;
  FILE *data = fopen(argv[4], "r");
  if (!data) { perror(argv[4]); return 1; }
  static char header_line[4096], line[1 << 16], keys[4096], *header[16], *fields[16];
  if (!fgets(header_line, sizeof header_line, data)) return 1;
  header_line[strcspn(header_line, "\r\n")] = 0;
  int columns = split(header_line, header, 16);
  int id_column = column(header, columns, "id"), keys_column = column(header, columns, argv[5]);
  int context_column = context_property ? column(header, columns, "context") : -1;

  RIME_STRUCT(RimeTraits, traits);
  traits.app_name = "rime.momonga_nova_eval_timing";
  traits.shared_data_dir = argv[2];
  traits.user_data_dir = argv[1];
  traits.log_dir = "";
  traits.min_log_level = 2;
  RimeApi *api = rime_get_api();
  api->setup(&traits);
  api->initialize(&traits);
  if (api->start_maintenance(False)) api->join_maintenance_thread();
  RimeSessionId session = api->create_session();
  if (!session || !api->select_schema(session, argv[3])) {
    fprintf(stderr, "Couldn't open a session with %s\n", argv[3]);
    return 1;
  }
  if (context_property) api->set_property(session, context_property, "-");
  for (const char *c = "zhegeshurufayongqilaizenmeyang"; *c; ++c) api->process_key(session, *c, 0);
  RIME_STRUCT(RimeContext, warm);
  if (api->get_context(session, &warm)) api->free_context(&warm);
  for (long row = 0; fgets(line, sizeof line, data); ++row) {
    line[strcspn(line, "\r\n")] = 0;
    if (row % every || split(line, fields, 16) < columns) continue;
    size_t n = 0;
    for (const char *c = fields[keys_column]; *c && n + 1 < sizeof keys; ++c)
      if (*c != ' ') keys[n++] = *c;
    keys[n] = 0;
    api->clear_composition(session);
    if (context_property) {
      const char *text = fields[context_column];
      api->set_property(session, context_property, *text ? text : "-");
    }
    double total = 0, slowest = 0;
    char first[8192] = "", spent_list[1 << 14] = "";
    size_t listed = 0;
    for (const char *c = keys; *c; ++c) {
      double start = now_ms();
      api->process_key(session, (unsigned char)*c, 0);
      RIME_STRUCT(RimeContext, context);
      if (api->get_context(session, &context)) {
        if (!c[1] && context.menu.num_candidates > 0 && context.menu.candidates[0].text)
          snprintf(first, sizeof first, "%s", context.menu.candidates[0].text);
        api->free_context(&context);
      }
      double spent = now_ms() - start;
      if (listed < sizeof spent_list - 32)
        listed += snprintf(spent_list + listed, sizeof spent_list - listed, "%s%.3f", listed ? "," : "", spent);
      total += spent;
      if (spent > slowest) slowest = spent;
    }
    for (char *c = first; *c; ++c)
      if (*c == '\t' || *c == '\n') *c = ' ';
    printf("%s\t%.3f\t%.3f\t%s\t%s\n", fields[id_column], total, slowest, first, spent_list);
  }
  api->clear_composition(session);
  api->destroy_session(session);
  api->finalize();
  fclose(data);
  return 0;
}
