"""A yt-dlp JS challenge provider that runs the EJS solver in JavaScriptCore.

yt-dlp's built-in providers pipe the EJS solver script into deno, node, bun or
QuickJS as a child process; iOS cannot start one. This provider hands the same
script to an in-process JSGlobalContext through JavaScriptCore's public C API,
loaded with ctypes, so the solver itself is unchanged and its hash is still
checked by EJSBaseJCP.

Importing this module registers the provider.
"""

from __future__ import annotations

import ctypes

# EJSBaseJCP is private yt-dlp API (jsc/_builtin); it owns script loading and hash checks,
# which a plugin should not duplicate. A yt-dlp upgrade can break this import.
from yt_dlp.extractor.youtube.jsc._builtin.ejs import EJSBaseJCP
from yt_dlp.extractor.youtube.jsc.provider import (
    JsChallengeProviderError,
    register_preference,
    register_provider,
)

_JSC_PATH = '/System/Library/Frameworks/JavaScriptCore.framework/JavaScriptCore'


def _load_jsc():
    try:
        lib = ctypes.CDLL(_JSC_PATH)
    except OSError:
        return None
    vp = ctypes.c_void_p
    lib.JSGlobalContextCreate.argtypes = [vp]
    lib.JSGlobalContextCreate.restype = vp
    lib.JSGlobalContextRelease.argtypes = [vp]
    lib.JSGlobalContextRelease.restype = None
    lib.JSStringCreateWithUTF8CString.argtypes = [ctypes.c_char_p]
    lib.JSStringCreateWithUTF8CString.restype = vp
    lib.JSStringRelease.argtypes = [vp]
    lib.JSStringRelease.restype = None
    lib.JSStringGetMaximumUTF8CStringSize.argtypes = [vp]
    lib.JSStringGetMaximumUTF8CStringSize.restype = ctypes.c_size_t
    lib.JSStringGetUTF8CString.argtypes = [vp, ctypes.c_char_p, ctypes.c_size_t]
    lib.JSStringGetUTF8CString.restype = ctypes.c_size_t
    lib.JSEvaluateScript.argtypes = [vp, vp, vp, vp, ctypes.c_int, ctypes.POINTER(vp)]
    lib.JSEvaluateScript.restype = vp
    lib.JSValueToStringCopy.argtypes = [vp, vp, ctypes.POINTER(vp)]
    lib.JSValueToStringCopy.restype = vp
    return lib


_jsc = _load_jsc()


def _to_python(ctx, value) -> str:
    js_string = _jsc.JSValueToStringCopy(ctx, value, None)
    if not js_string:
        return '<unprintable>'
    try:
        size = _jsc.JSStringGetMaximumUTF8CStringSize(js_string)
        buffer = ctypes.create_string_buffer(size)
        _jsc.JSStringGetUTF8CString(js_string, buffer, size)
        return buffer.value.decode('utf-8')
    finally:
        _jsc.JSStringRelease(js_string)


def evaluate(source: str) -> str:
    """Evaluates `source` in a fresh context and returns everything it passed to console.log."""
    # The solver reports through console.log, which a bare JSGlobalContext does not route
    # anywhere readable; collect the lines and return them as the script's completion value.
    wrapped = (
        'globalThis.console = (() => { const out = []; const noop = () => {};'
        ' return { __out: out, log: (...a) => out.push(a.map(String).join(" ")),'
        ' info: noop, warn: noop, error: noop, debug: noop }; })();\n'
        f'{source}\n;console.__out.join("\\n")'
    )
    ctx = _jsc.JSGlobalContextCreate(None)
    if not ctx:
        raise JsChallengeProviderError('JSGlobalContextCreate returned NULL')
    script = _jsc.JSStringCreateWithUTF8CString(wrapped.encode('utf-8'))
    try:
        exception = ctypes.c_void_p()
        result = _jsc.JSEvaluateScript(ctx, script, None, None, 1, ctypes.byref(exception))
        if exception.value:
            raise JsChallengeProviderError(f'JavaScriptCore threw: {_to_python(ctx, exception)}')
        if not result:
            raise JsChallengeProviderError('JavaScriptCore returned no value')
        return _to_python(ctx, result)
    finally:
        _jsc.JSStringRelease(script)
        _jsc.JSGlobalContextRelease(ctx)


@register_provider
class JavaScriptCoreJCP(EJSBaseJCP):
    PROVIDER_NAME = 'javascriptcore'
    PROVIDER_VERSION = '0.1.0'
    JS_RUNTIME_NAME = 'javascriptcore'
    BUG_REPORT_LOCATION = 'Python/ferry_jsc.py in the ferry repository'

    def is_available(self, /) -> bool:
        # The base class asks yt-dlp for a configured runtime binary; this one is in-process.
        return _jsc is not None and self._available

    def _run_js_runtime(self, stdin: str, /) -> str:
        return evaluate(stdin)


@register_preference(JavaScriptCoreJCP)
def preference(provider, requests) -> int:
    return 1000
