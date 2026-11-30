#pragma once

#include <stddef.h>

/// Starts an isolated CPython whose home is `home` (the bundle's `python` folder), adds
/// `packages` as a site directory and `app` to sys.path, and caches bytecode under
/// `pycache`. Returns 0, or -1 with a message in `error`. Call once per process.
int ferry_python_start(const char *home, const char *app, const char *packages,
                       const char *pycache, char *error, size_t error_length);

/// Runs `code` in `__main__` on the calling thread, which must be the one that called
/// ferry_python_start. Returns 0, or -1 if the code raised (the traceback goes to stderr).
int ferry_python_run(const char *code);
