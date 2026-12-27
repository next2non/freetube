// Drives the shipped C bridge and Python engine on a desktop. See run_tests.py.
#include "CFreeTubePython.h"
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static atomic_int progress_events, cancel_job;

static char *read_all(const char *path) {
    FILE *f = fopen(path, "rb"); if (!f) return strdup("");
    fseek(f, 0, SEEK_END); long n = ftell(f); rewind(f);
    char *b = malloc(n + 1); size_t got = fread(b, 1, n, f); b[got] = 0; fclose(f); return b;
}

// Stand-in for JavaScriptCore: a bare V8 context with no browser, Node or Deno globals.
static char *eval_js(const char *code, bool *failed) {
    char dir[] = "/tmp/ftjsXXXXXX"; if (!mkdtemp(dir)) return NULL;
    char in[64], out[64], cmd[512];
    snprintf(in, 64, "%s/in.js", dir); snprintf(out, 64, "%s/out", dir);
    FILE *f = fopen(in, "wb"); fputs(code, f); fclose(f);
    snprintf(cmd, 512, "node -e 'const fs=require(\"fs\");try{process.stdout.write(String(require(\"vm\").runInNewContext(fs.readFileSync(\"%s\",\"utf8\"))))}catch(e){process.stdout.write(String(e));process.exitCode=3}' > %s", in, out);
    *failed = system(cmd) != 0;
    char *r = read_all(out); unlink(in); unlink(out); rmdir(dir); return r;
}

static bool on_event(int64_t job, const char *json) {
    if (strstr(json, "\"progress\"")) progress_events++;
    if (getenv("VERBOSE")) fprintf(stderr, "[job %lld] %s\n", (long long)job, json);
    return atomic_load(&cancel_job) == job && job != 0;
}

static int argc_; static char **argv_;

static void *worker(void *unused) {
    (void)unused;
    const char *paths[8]; int n = 0;
    char *list = strdup(getenv("ENGINE_PATHS"));
    for (char *p = strtok(list, ":"); p; p = strtok(NULL, ":")) paths[n++] = p;
    char *error = ft_python_start(getenv("ENGINE_HOME"), paths, n, getenv("ENGINE_CACHE"), eval_js, on_event);
    if (error) { printf("START FAILED %s\n", error); exit(1); }
    for (int i = 1; i + 1 < argc_; i += 2) {
        if (!strcmp(argv_[i], "cancel")) { cancel_job = atoi(argv_[i + 1]); continue; }
        progress_events = 0;
        char *r = ft_python_call(argv_[i], argv_[i + 1]);
        printf("%s\t%d\t%s\n", argv_[i], (int)progress_events, r); fflush(stdout);
        free(r);
    }
    return NULL;
}

int main(int argc, char **argv) {
    argc_ = argc; argv_ = argv;
    pthread_attr_t a; pthread_t t;
    pthread_attr_init(&a); pthread_attr_setstacksize(&a, 16 << 20);
    pthread_create(&t, &a, worker, NULL);
    pthread_join(t, NULL);
    return 0;
}
