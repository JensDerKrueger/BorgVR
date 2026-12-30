"""Synchronous host bindings. All borrowed C strings are copied on return."""
import ctypes as c
from enum import IntEnum
import json
from pathlib import Path
import sys


class Action(IntEnum):
    MODEL, TOOL, ASK, FINISH, UNAVAILABLE, TIMEOUT = range(6)


def encode(value):
    return json.dumps(value, ensure_ascii=False, allow_nan=False, sort_keys=True,
                      separators=(",", ":")).encode()


def utf8(text):
    if not isinstance(text, str) or "\0" in text:
        raise ValueError("invalid native string")
    return text.encode()


P, S, I = c.c_void_p, c.c_char_p, c.c_int
Callback = c.CFUNCTYPE(P, S, c.c_size_t, c.POINTER(S))


class Library:
    def __init__(self, path=None):
        suffix = {"darwin": "dylib", "win32": "dll"}.get(sys.platform, "so")
        default = Path(__file__).resolve().parents[1] / "build" / ("libborgvr_agent." + suffix)
        self.lib = lib = c.CDLL(str(Path(path or default).resolve(strict=True)))
        for key, result, *args in [
            ("create", P, c.c_double), ("destroy", None, P), ("instructions", S),
            ("function_rule", S), ("disable_thinking", I, S), ("phase", I, P), ("turn", I, P, I, S),
            ("request_options", S, I), ("preview_prefix", S), ("preview_suffix", S), ("preview_schema", S),
            ("curve", c.c_size_t, S, c.c_size_t, c.POINTER(c.c_uint)), ("knowledge_tool", S, I),
            ("offer", I, P, S), ("decide", I, P, S, S, S, S, S),
            ("record", I, P, S), ("messages", S, P, I, S, S),
            ("script", I, S, S, S, Callback),
        ]:
            f = getattr(lib, "bvr_" + key)
            f.restype, f.argtypes = result, args
        self.system = (lib.bvr_instructions() + lib.bvr_function_rule()).decode()
        self.options = json.loads(lib.bvr_request_options(0))
        self.preview_schema = json.loads(lib.bvr_preview_schema())
        self.prefix = lib.bvr_preview_prefix().decode()
        self.suffix = lib.bvr_preview_suffix().decode()

    def script(self, source, commands, values, dispatch):
        error = buffer = None
        detail = "GSC execution failed"

        @Callback
        def invoke(name, argc, args):
            nonlocal error, buffer, detail
            try:
                if not name:
                    detail = args[0].decode(errors="replace")
                    return None
                value = dispatch(name.decode(), [arg.decode() for arg in args[:argc]])
                buffer = c.create_string_buffer(utf8("" if value is None else value))
                return c.addressof(buffer)
            except BaseException as exc:
                error = exc
                return None

        if self.lib.bvr_script(utf8(source), utf8(commands), utf8(values), invoke):
            if error is not None:
                if not isinstance(error, Exception):
                    raise error
                raise RuntimeError(f"{detail}: {error}") from error
            raise RuntimeError(detail)


def check(result):
    if result == Action.TIMEOUT:
        raise TimeoutError("agent deadline exceeded")
    if result < 0:
        raise ValueError("invalid native agent transition")
    return Action(result)


class Run:
    def __init__(self, library, seconds):
        self.lib = library.lib
        self.handle = self.lib.bvr_create(seconds)
        if not self.handle:
            raise ValueError("cannot create agent")

    def __enter__(self):
        return self

    def __exit__(self, *exc):
        self.lib.bvr_destroy(self.handle)
        self.handle = None

    def turn(self, text, question=False):
        check(self.lib.bvr_turn(self.handle, question, utf8(text)))

    def phase(self):
        return check(self.lib.bvr_phase(self.handle))

    def messages(self, names, context, images):
        for name in names:
            check(self.lib.bvr_offer(self.handle, utf8(name)))
        data = self.lib.bvr_messages(self.handle, 0, encode(context), encode(images))
        if not data:
            self.phase()
            raise ValueError("cannot build native messages")
        return json.loads(data)

    def decide(self, call_id, name, arguments, text):
        return check(self.lib.bvr_decide(self.handle, utf8(call_id), utf8(name),
                                         utf8(arguments), utf8(text), b"[]"))

    def record(self, fields):
        check(self.lib.bvr_record(self.handle, encode(fields)))
