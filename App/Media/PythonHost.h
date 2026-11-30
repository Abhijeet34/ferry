#pragma once

#include <stddef.h>

/// Starts an isolated CPython whose home is `home` (the bundle's `python` folder), adds
/// `packages` as a site directory and `app` to sys.path, and caches bytecode under `pycache`,
/// since the bundle is read-only. Returns 0, or -1 with a message in `error`. Call once per
/// process, on the thread that makes every later call.
int ferry_python_start(const char *home, const char *app, const char *packages,
                       const char *pycache, char *error, size_t error_length);

/// Calls `module.function(argument)` and returns its str result as UTF-8, which the caller
/// frees; or NULL with the exception's text in `error`.
char *ferry_python_call(const char *module, const char *function, const char *argument,
                        char *error, size_t error_length);
