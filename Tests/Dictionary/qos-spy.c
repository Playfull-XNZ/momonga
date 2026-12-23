#include <dlfcn.h>
#include <pthread.h>
#include <pthread/qos.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

// Loaded into the probe with DYLD_INSERT_LIBRARIES by test-lm-rerank.sh: the QoS classes of the
// threads that 长句增强's language model filter makes. The main thread runs at user-interactive, as an
// app's main thread does. At exit, one line in the file QOS_SPY names for every thread started from
// code in librime-lm-rerank.dylib that was joined, as ggml joins a batch's workers (the plugin's own
// threads are detached): "main" or "other" for the thread that made it, then that thread's QoS class
// and the new thread's own, in hex (21 user-interactive, 15 default).
typedef struct {
  pthread_t thread;
  void *(*start)(void *);
  void *arg;
  int from_main, in_plugin, joined;
  unsigned maker_qos, own_qos;
} Made;

enum { kMax = 1 << 15 };
static Made made[kMax];
static int count;
static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;

static void *started(void *p) {
  Made *m = p;
  m->own_qos = (unsigned)qos_class_self();
  return m->start(m->arg);
}

static int spy_create(pthread_t *thread, const pthread_attr_t *attr, void *(*start)(void *), void *arg) {
  pthread_mutex_lock(&lock);
  Made *m = count < kMax ? &made[count++] : NULL;
  pthread_mutex_unlock(&lock);
  if (!m) return pthread_create(thread, attr, start, arg);
  Dl_info info;
  m->start = start;
  m->arg = arg;
  m->from_main = pthread_main_np();
  m->in_plugin = dladdr((const void *)start, &info) && info.dli_fname && strstr(info.dli_fname, "librime-lm-rerank");
  m->maker_qos = (unsigned)qos_class_self();
  pthread_t new_thread;
  int result = pthread_create(&new_thread, attr, started, m);
  if (result == 0) {
    pthread_mutex_lock(&lock);
    m->thread = new_thread;
    pthread_mutex_unlock(&lock);
    *thread = new_thread;
  }
  return result;
}

static int spy_join(pthread_t thread, void **value) {
  pthread_mutex_lock(&lock);
  for (int i = count - 1; i >= 0; --i) {
    if (made[i].thread == thread && !made[i].joined) {
      made[i].joined = 1;
      break;
    }
  }
  pthread_mutex_unlock(&lock);
  return pthread_join(thread, value);
}

__attribute__((used, section("__DATA,__interpose"))) static const struct {
  const void *replacement, *original;
} interposed[] = {
  {(const void *)spy_create, (const void *)pthread_create},
  {(const void *)spy_join, (const void *)pthread_join},
};

__attribute__((constructor)) static void spy_start(void) {
  pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
}

__attribute__((destructor)) static void spy_report(void) {
  const char *path = getenv("QOS_SPY");
  FILE *out = path ? fopen(path, "w") : NULL;
  if (!out) return;
  pthread_mutex_lock(&lock);
  for (int i = 0; i < count; ++i) {
    if (made[i].joined && made[i].in_plugin)
      fprintf(out, "%s\t%x\t%x\n", made[i].from_main ? "main" : "other", made[i].maker_qos, made[i].own_qos);
  }
  pthread_mutex_unlock(&lock);
  fclose(out);
}
