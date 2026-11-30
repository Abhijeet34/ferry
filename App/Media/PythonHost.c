#include "PythonHost.h"

#include <Python/Python.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int fail(PyConfig *config, PyStatus status, char *error, size_t error_length) {
    snprintf(error, error_length, "%s: %s", status.func ? status.func : "python",
             status.err_msg ? status.err_msg : "unknown error");
    PyConfig_Clear(config);
    return -1;
}

int ferry_python_start(const char *home, const char *app, const char *packages,
                       const char *pycache, char *error, size_t error_length) {
    PyPreConfig preconfig;
    PyPreConfig_InitIsolatedConfig(&preconfig);
    preconfig.utf8_mode = 1;
    PyStatus status = Py_PreInitialize(&preconfig);
    if (PyStatus_Exception(status)) {
        snprintf(error, error_length, "pre-initialize: %s", status.err_msg);
        return -1;
    }

    PyConfig config;
    PyConfig_InitIsolatedConfig(&config);
    config.buffered_stdio = 0;
    config.write_bytecode = 1;
    // Ferry owns the process's signals.
    config.install_signal_handlers = 0;
    status = PyConfig_SetBytesString(&config, &config.home, home);
    if (PyStatus_Exception(status)) return fail(&config, status, error, error_length);
    status = PyConfig_SetBytesString(&config, &config.pycache_prefix, pycache);
    if (PyStatus_Exception(status)) return fail(&config, status, error, error_length);
    status = Py_InitializeFromConfig(&config);
    if (PyStatus_Exception(status)) return fail(&config, status, error, error_length);
    PyConfig_Clear(&config);

    PyObject *site = PyImport_ImportModule("site");
    PyObject *added = site ? PyObject_CallMethod(site, "addsitedir", "s", packages) : NULL;
    PyObject *path = PySys_GetObject("path");  // borrowed
    PyObject *app_path = PyUnicode_FromString(app);
    int inserted = (path && app_path) ? PyList_Insert(path, 0, app_path) : -1;
    Py_XDECREF(app_path);
    Py_XDECREF(added);
    Py_XDECREF(site);
    if (!added || inserted != 0) {
        PyErr_Clear();
        snprintf(error, error_length, "could not set sys.path");
        return -1;
    }
    return 0;
}

/// The pending exception's text, cleared.
static void take_error(char *error, size_t error_length) {
    PyObject *exception = PyErr_GetRaisedException();
    PyObject *text = exception ? PyObject_Str(exception) : NULL;
    const char *utf8 = text ? PyUnicode_AsUTF8(text) : NULL;
    snprintf(error, error_length, "%s", utf8 ? utf8 : "Python raised an exception without text");
    Py_XDECREF(text);
    Py_XDECREF(exception);
    PyErr_Clear();
}

char *ferry_python_call(const char *module, const char *function, const char *argument,
                        char *error, size_t error_length) {
    PyObject *imported = PyImport_ImportModule(module);
    if (!imported) {
        take_error(error, error_length);
        return NULL;
    }
    PyObject *result = PyObject_CallMethod(imported, function, "s", argument);
    Py_DECREF(imported);
    if (!result) {
        take_error(error, error_length);
        return NULL;
    }
    const char *utf8 = PyUnicode_Check(result) ? PyUnicode_AsUTF8(result) : NULL;
    char *copy = utf8 ? strdup(utf8) : NULL;
    if (!copy) {
        if (PyErr_Occurred()) take_error(error, error_length);
        else snprintf(error, error_length, "%s.%s did not return text", module, function);
    }
    Py_DECREF(result);
    return copy;
}
