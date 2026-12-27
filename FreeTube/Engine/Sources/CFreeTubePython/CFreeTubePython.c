#define PY_SSIZE_T_CLEAN
#if __has_include(<Python/Python.h>)
#include <Python/Python.h>
#else
#include <Python.h>
#endif

#include "CFreeTubePython.h"
#include <stdlib.h>
#include <string.h>

static ft_eval_js_fn g_eval_js;
static ft_event_fn g_event;
static PyObject *g_dispatch;

// MARK: - The `_freetube` built-in module

static PyObject *mod_eval_js(PyObject *self, PyObject *arg) {
    const char *code = PyUnicode_AsUTF8(arg);
    if (!code) return NULL;
    bool failed = false;
    char *result;
    Py_BEGIN_ALLOW_THREADS
    result = g_eval_js(code, &failed);
    Py_END_ALLOW_THREADS
    if (!result) return PyErr_NoMemory();
    PyObject *value = NULL;
    if (failed) PyErr_SetString(PyExc_RuntimeError, result);
    else value = PyUnicode_DecodeUTF8(result, (Py_ssize_t)strlen(result), "replace");
    free(result);
    return value;
}

static PyObject *mod_emit(PyObject *self, PyObject *args) {
    long long job;
    const char *json;
    if (!PyArg_ParseTuple(args, "Ls", &job, &json)) return NULL;
    bool cancel;
    Py_BEGIN_ALLOW_THREADS
    cancel = g_event((int64_t)job, json);
    Py_END_ALLOW_THREADS
    return PyBool_FromLong(cancel);
}

static PyMethodDef module_methods[] = {
    {"eval_js", mod_eval_js, METH_O, "Run JavaScript and return its result as a string."},
    {"emit", mod_emit, METH_VARARGS, "Send a JSON event; True asks the job to stop."},
    {NULL, NULL, 0, NULL},
};

static struct PyModuleDef module_def = {
    PyModuleDef_HEAD_INIT, "_freetube", NULL, -1, module_methods, NULL, NULL, NULL, NULL,
};

static PyObject *init_module(void) { return PyModule_Create(&module_def); }

// MARK: - Errors

/// Describes and clears the current Python exception.
static char *take_error(const char *where) {
    PyObject *exc = PyErr_GetRaisedException();
    PyObject *text = exc ? PyObject_Repr(exc) : NULL;
    const char *detail = text ? PyUnicode_AsUTF8(text) : NULL;
    if (!detail) { PyErr_Clear(); detail = "unknown error"; }
    size_t size = strlen(where) + strlen(detail) + 3;
    char *out = malloc(size);
    if (out) snprintf(out, size, "%s: %s", where, detail);
    Py_XDECREF(text);
    Py_XDECREF(exc);
    return out;
}

static char *status_error(PyStatus status) {
    return strdup(status.err_msg ? status.err_msg : "Python could not start");
}

// MARK: - Public API

char *ft_python_start(const char *home, const char *const *module_paths, int module_path_count,
                      const char *bytecode_cache, ft_eval_js_fn eval_js, ft_event_fn event) {
    if (Py_IsInitialized()) return strdup("Python is already running");
    g_eval_js = eval_js;
    g_event = event;

    PyPreConfig preconfig;
    PyPreConfig_InitIsolatedConfig(&preconfig);
    preconfig.utf8_mode = 1;
    PyStatus status = Py_PreInitialize(&preconfig);
    if (PyStatus_Exception(status)) return status_error(status);

    if (PyImport_AppendInittab("_freetube", init_module) < 0) return strdup("Could not add _freetube");

    PyConfig config;
    PyConfig_InitIsolatedConfig(&config);
    config.install_signal_handlers = 0;
    config.buffered_stdio = 0;
    config.write_bytecode = bytecode_cache != NULL;

    if (home) {
        status = PyConfig_SetBytesString(&config, &config.home, home);
        if (PyStatus_Exception(status)) goto fail;
    }
    if (bytecode_cache) {
        status = PyConfig_SetBytesString(&config, &config.pycache_prefix, bytecode_cache);
        if (PyStatus_Exception(status)) goto fail;
    }
    status = Py_InitializeFromConfig(&config);
    if (PyStatus_Exception(status)) goto fail;
    PyConfig_Clear(&config);

    char *error = NULL;
    PyObject *sys_path = PySys_GetObject("path");  // borrowed
    for (int i = 0; sys_path && i < module_path_count; i++) {
        PyObject *path = PyUnicode_DecodeFSDefault(module_paths[i]);
        if (!path || PyList_Insert(sys_path, i, path) < 0) error = take_error("sys.path");
        Py_XDECREF(path);
        if (error) break;
    }
    if (!error) {
        PyObject *engine = PyImport_ImportModule("freetube_engine");
        if (engine) g_dispatch = PyObject_GetAttrString(engine, "dispatch");
        Py_XDECREF(engine);
        if (!g_dispatch) error = take_error("freetube_engine");
    }
    PyEval_SaveThread();  // let yt-dlp's own worker threads run between calls
    return error;

fail:
    PyConfig_Clear(&config);
    return status_error(status);
}

char *ft_python_call(const char *name, const char *json) {
    if (!g_dispatch) return strdup("{\"error\":{\"type\":\"EngineError\",\"message\":\"Engine is not running\"}}");
    PyGILState_STATE gil = PyGILState_Ensure();
    char *out = NULL;
    PyObject *result = PyObject_CallFunction(g_dispatch, "ss", name, json);
    if (result) {
        const char *text = PyUnicode_AsUTF8(result);
        if (text) out = strdup(text);
        Py_DECREF(result);
    }
    if (!out) {
        PyErr_Clear();
        out = strdup("{\"error\":{\"type\":\"EngineError\",\"message\":\"Engine call failed\"}}");
    }
    PyGILState_Release(gil);
    return out;
}
