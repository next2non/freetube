#ifndef CFREETUBEPYTHON_H
#define CFREETUBEPYTHON_H

#include <stdbool.h>
#include <stdint.h>

/// Runs JavaScript. Returns a malloc'd result, or a malloc'd message with `*failed` set.
/// Called without the GIL.
typedef char *(*ft_eval_js_fn)(const char *code, bool *failed);

/// Receives one JSON event for a job. Return true to cancel the job.
/// Called without the GIL, possibly from a yt-dlp worker thread.
typedef bool (*ft_event_fn)(int64_t job, const char *json);

/// Starts the interpreter and imports `freetube_engine`. Returns NULL, or a malloc'd error message.
/// Call once, from the thread that will make every later `ft_python_call`.
char *ft_python_start(const char *home,
                      const char *const *module_paths, int module_path_count,
                      const char *bytecode_cache,
                      ft_eval_js_fn eval_js, ft_event_fn event);

/// Calls `freetube_engine.dispatch(name, json)`. Returns malloc'd JSON; free it with `free`.
char *ft_python_call(const char *name, const char *json);

#endif
