"""Vulkan host capabilities, independent of the model transport."""
import base64
import json
import math
import hashlib

from . import capabilities
from pathlib import Path
import struct
import zlib


TOOLS = json.loads(Path(__file__).with_name("tools.json").read_text(encoding="utf-8"))


def validate(value, schema):
    """The closed subset of JSON Schema used by the local tool bindings."""
    kind = schema["type"]
    if kind == "object" and isinstance(value, dict):
        properties = schema["properties"]
        if value.keys() - properties.keys() or set(schema.get("required", [])) - value.keys():
            raise ValueError("unexpected or missing argument")
        for key, item in value.items():
            validate(item, properties[key])
    elif kind == "array" and isinstance(value, list):
        if not schema["minItems"] <= len(value) <= schema["maxItems"]:
            raise ValueError("wrong array length")
        for item in value:
            validate(item, schema["items"])
    elif kind in ("integer", "number") and type(value) in (float, int):
        if kind == "integer" and type(value) is not int:
            raise ValueError("expected integer")
        if not (schema.get("minimum", -1e30) <= value <= schema.get("maximum", 1e30)
                and schema.get("exclusiveMinimum", -math.inf) < value < schema.get("exclusiveMaximum", math.inf)):
            raise ValueError("out of range")
    elif kind == "boolean" and type(value) is bool:
        return
    elif kind == "string" and isinstance(value, str) and value in schema.get("enum", [value]):
        if (not value.strip() and schema.get("minLength",1)) or "\0" in value or len(value) > schema.get("maxLength",65536):
            raise ValueError("expected text")
    else:
        raise ValueError(f"expected {kind} matching tool definition")


def line(name, *args):
    def operand(a):
        if isinstance(a, str):
            if any(ord(ch) < 32 for ch in a):
                raise ValueError("control character in GSC argument")
            return json.dumps(a.replace("$", "$$"), ensure_ascii=False)
        return json.dumps(a, separators=(",", ":"), allow_nan=False)
    return " ".join([name, *map(operand, args)])


def rotate(old, axis, degrees):
    norm = math.hypot(*axis)
    if not norm:
        raise ValueError("zero axis")
    angle = math.radians(degrees) / 2
    x, y, z = [v / norm * math.sin(angle) for v in axis]
    w = math.cos(angle)
    a, b, d, e = old
    return [w*a+x*e+y*d-z*b, w*b+y*e+z*a-x*d, w*d+z*e+x*b-y*a, w*e-x*a-y*b-z*d]


def compact_png(png):
    # Volume.cpp writes one IDAT with stored DEFLATE blocks. Repack the scanlines
    # losslessly; leave the renderer, colour space and alpha channel untouched.
    offset = 8
    while offset + 12 <= len(png):
        size, tag = struct.unpack_from(">I4s", png, offset)
        end = offset + size + 12
        if tag == b"IDAT":
            data = zlib.compress(zlib.decompress(png[offset+8:end-4]), 3)
            return (png[:offset] + struct.pack(">I", len(data)) + tag + data +
                    struct.pack(">I", zlib.crc32(tag + data)) + png[end:])
        offset = end
    raise ValueError("renderer PNG has no image data")


class Viewer:
    def __init__(self, session, *, allow_edits=False, allow_clear=False):
        self.session = session
        self.width = 512
        self.datasets = session.catalog()
        self.allow_edits = allow_edits
        self.allow_clear = allow_clear
        self.saved = {}
        self.history = []
        self.output = None
        self.annotations = {}

    def execute(self, name, *args):
        return self.session.execute(line(name, *args))

    def value(self, name, *args):
        return self.session.execute("set _v " + line(name, *args) + "\nlog $_v").rstrip("\r\n")

    def snapshot(self):
        if self.value("getstate","rendererReady") != "true":
            return {"rendererReady":False, "transferFunctionCount":0}
        names = ("rendererReady annotationVisibility.objects annotationVisibility.measurements renderMode normalizedIsoValue clipMinimum clipMaximum transform transferFunctionCount "
                 "measurementCount objectCount dataset.dimensions dataset.physicalExtentMeters "
                 "lighting.ambient lighting.diffuse lighting.direction lighting.specular "
                 "renderingOptions.parallelProjection renderingOptions.screenFieldOfViewDegrees "
                 "renderingOptions.datasetBoundingBoxVisible").split()
        lines = ["set _v getstate " + field + "\nlog $_v" for field in names]
        fields = self.session.execute("\n".join(lines)).splitlines()
        if len(fields) != len(names):
            raise RuntimeError("incomplete renderer state")
        state = {"background": json.loads(self.value("getbackground"))}
        for field, raw in zip(names, fields):
            group, _, key = field.partition(".")
            dest = state.setdefault(group, {}) if key else state
            dest[key or group] = raw if field == "renderMode" else json.loads(raw)
        state["dataset"]["description"] = self.value("getstate", "dataset.description")
        state["dataset"]["id"] = self.value("getstate", "dataset.id")
        state["editing"] = json.loads(self.value("geteditstate"))
        self.annotations = json.loads(self.value("getannotations"))
        return state

    def revision(self):
        return hashlib.sha256(json.dumps(self.annotations, sort_keys=True).encode()).digest()

    def image(self, folder, frame=None):
        path = folder / "frame.png"
        if frame:
            self.execute("savecapture", frame, path.as_posix())
        else:
            self.execute("screenshot", path.as_posix(), True, self.width)
        return base64.b64encode(compact_png(path.read_bytes())).decode("ascii")

    def catalog(self, state):
        scalar = state["transferFunctionCount"] > 0
        tools = {f["name"]:f for f in capabilities.offers(self,state)}
        tools.update({f["name"]: f for f in TOOLS if f["name"] == "ask_user" or
                      (state["rendererReady"] and (scalar or f["name"] not in
                ("get_transfer_function", "set_transfer_function_component", "get_transfer_function_mixer",
                 "set_transfer_function_mixer", "set_iso_value", "set_render_mode")))})
        return tools

    def cut(self, state, side, fraction):
        lo, hi = state["clipMinimum"][:], state["clipMaximum"][:]
        angles = [float(self.value("viewangle", *v)) for v in ((1,0,0), (0,1,0), (0,0,1))]
        i = max(range(3), key=lambda k: abs(angles[k]-90))
        delta = (hi[i]-lo[i])*fraction
        if (angles[i] < 90) == (side == "viewer"):
            hi[i] -= delta
        else:
            lo[i] += delta
        return lo, hi

    def perform(self, state, name, args):
        cmd = self.execute
        if name == "capture_screenshot":
            self.width = args.get("max_width", 512)
        elif name == "get_background":
            return state["background"]
        elif name == "set_background":
            data = {**state["background"], **args}
            cmd("setbackgroundstate", json.dumps(data))
        elif name == "set_bounding_box":
            cmd("showboundingbox", args["visible"])
        elif name == "set_render_mode":
            cmd("rendermode", args["mode"])
        elif name == "set_iso_value":
            cmd("isovalueNormalized", args["value"])
        elif name == "zoom_to_fit":
            cmd("zoom_to_fit")
        elif name == "focus_at":
            cmd("focus_at", args["x"], args["y"], args.get("zoom", 2))
        elif name == "rotate_around_point":
            cmd("rotate_around_point", args["x"], args["y"], args["degrees"])
        elif name == "rotate_view":
            cmd("setrotationquaternion", *rotate(state["transform"]["rotation"], **args))
        elif name == "set_transform":
            scale = args.get("scale", [1,1,1])
            translation = args.get("translation", [0,0,0])
            if not args or min(scale) <= 0 or len(set(scale)) != 1 or translation[2] != 0:
                raise ValueError("expected uniform positive scale or screen transform")
            if "rotation" in args:
                cmd("setrotationquaternion", *args["rotation"])
            if "scale" in args:
                cmd("setscale", scale[0])
            if "translation" in args:
                cmd("settranslation", *translation[:2])
        elif name in ("set_clipping", "clip_relative"):
            lo, hi = (self.cut(state, **args) if name == "clip_relative"
                      else (args["minimum"], args["maximum"]))
            cmd("clip", *(n for pair in zip(lo, hi) for n in pair))
        elif name == "set_lighting":
            for key, op in (("direction","setlightdirection"), ("ambient","setambientlight"),
                            ("diffuse","setdiffuselight"), ("specular","setspecularlight")):
                if key in args:
                    cmd(op, *args[key])
        elif name == "set_screen_projection":
            if "parallel" in args:
                cmd("setparallelprojection", args["parallel"])
            if "field_of_view_degrees" in args:
                cmd("setfieldofview", args["field_of_view_degrees"])
        elif name == "reset_state":
            scope = args["scope"]
            if scope == "transform":
                self.session.execute("resetrotation\nsettranslation 0 0\nsetscale 1")
            else:
                cmd({"clipping":"resetclip", "transfer_function":"resettf", "lighting":"resetlighting"}[scope])
        elif name in ("set_transfer_function_component", "get_transfer_function",
                      "get_transfer_function_mixer", "set_transfer_function_mixer"):
            channel = args.get("channel", 0)
            if channel >= state["transferFunctionCount"]:
                raise ValueError("unknown TF channel")
            if name == "get_transfer_function_mixer":
                return json.loads(self.value("gettransferfunctionmixer", channel))
            if name == "set_transfer_function_mixer":
                mix = {k:v for k,v in args.items() if k != "channel"}
                cmd("settransferfunctionmixer", channel, json.dumps(mix, separators=(",", ":"), allow_nan=False))
                return {"channel":channel, "bandCount":len(mix["bands"])}
            if name == "get_transfer_function":
                raw = base64.b64decode(self.value("gettransferfunction", channel, args.get("original", False)))
                count = len(raw)//4
                size = min(count, 192)
                indices = [4*round(i*(count-1)/max(1,size-1)) for i in range(size)]
                return {"samples": [list(raw[i:i+4]) for i in indices], "originalSampleCount": count,
                        "samplesArePreview": count > size}
            cmd("settransferfunctioncomponent", channel, args["component"], args["points"])
        else:
            return capabilities.perform(self, state, name, args)
        return None
