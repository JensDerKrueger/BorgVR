"""GSC preview operations. Candidate generation and policy live in the app assets."""
import base64
import json
import shlex
from pathlib import Path

from .viewer import line, validate


def workflows(state):
    if not state["transferFunctionCount"]:
        return
    root = Path(__file__).resolve().parents[2] / "BorgVRAssistant" / "Resources"
    for path in sorted(root.glob("*-sweep.gsc")):
        source = path.read_text(encoding="utf-8").splitlines()
        headers = [shlex.split(s) for s in source if s.startswith("@")]
        metadata = {k: v for k, *v in headers}
        if state["renderMode"] not in metadata["@modes"]:
            continue
        props = {}
        for tag, *items in headers:
            if tag == "@param":
                key, kind, description, *settings = items
                if kind != "integer":
                    raise ValueError(f"unsupported GSC parameter: {key}")
                fields = {"min":"minimum", "max":"maximum", "default":"default"}
                props[key] = {"type":kind, "description":description}
                for setting in settings:
                    k, v = setting.split("=")
                    props[key][fields[k]] = int(v)
        function = {"name": metadata["@function"][0], "description": metadata["@description"][0],
                    "parameters": {"type":"object", "properties":props, "additionalProperties":False}}
        yield function, "\n".join("" if s.startswith("@") else s for s in source)


class Previews:
    def __init__(self, viewer, folder, host, function, recall):
        self.v, self.folder, self.host = viewer, folder, host
        self.function, self.recall = function, recall
        self.remaining = host.remaining
        self.rows = []
        self.pending = []
        self.frames = {}
        self.options = []
        self.selected = None
        self.rgb = None
        self.working = False
        self.result = {"preview_applied": False}

    @staticmethod
    def settings(fields):
        if "isovalue" in fields:
            return f"ISO {float(fields['isovalue']):g}"
        light = "lit" if int(fields["lighting"]) else "unlit"
        return (f"smoothstep grayscale ch{fields['channel']} "
                f"{float(fields['threshold']):g} to {float(fields['opaque_from']):g}; {light}")

    def select_rows(self, policy, rows, historical):
        if not rows:
            return "none"
        choice = self.host.choose_text(policy,rows,historical)
        if choice["preview_id"] is None:
            return "none"
        fields = rows[int(choice["preview_id"])-1]["fields"]
        self.selected = {**fields,"id":choice["preview_id"]}
        if "isovalue" not in fields and self.rgb is None:
            self.rgb = choice.get("rgb")
        return "colored" if self.rgb else "original"

    def run(self, library, state, source, args):
        self.channel = args.get("channel", 0)
        if self.channel >= state["transferFunctionCount"]:
            raise ValueError("unavailable channel")
        self.before = state
        self.mix = self.v.value("gettransferfunctionmixer", self.channel)
        self.tf = self.v.value("gettransferfunction", self.channel, True)
        self.series = self.function + ":" + str(self.channel)
        direct = int(not self.host.describe_previews)
        preamble = (f"set model 1\nset can_select_images {direct}\nset can_transfer_function 1\n"
                    "set can_transfer_function_lighting 1\nset channel " + str(self.channel) + "\n")
        try:
            library.script(preamble + source,
                           "storetf storeiso restoretf restoreiso smoothstep rendermode isovalue "
                           "progress emit publish describe refine apply_preview apply_colored_preview",
                           "recall capture difference select_images select selected", self.dispatch)
            if self.pending:
                self.host.knowledge.series(state,self.series,self.pending)
            return self.result
        finally:
            if self.working:
                self.restore()
            for var in self.frames.values():
                self.v.execute("unset", var)

    def restore(self):
        self.v.execute("settransferfunction", self.channel, self.tf)
        if json.loads(self.mix)["bands"]:
            self.v.execute("settransferfunctionmixer", self.channel, self.mix)
        self.v.execute("isovalueNormalized", self.before["normalizedIsoValue"])
        self.v.execute("rendermode", self.before["renderMode"])
        self.working = False

    def dispatch(self, name, args):
        self.remaining()
        if name == "recall":
            rows = self.host.knowledge.series(self.before,self.series) if self.recall else []
            return self.select_rows(args[0],rows,True)
        if name == "describe":
            keys = ("isovalue","channel","threshold","opaque_from","lighting")
            self.rows = [{"description":self.host.describe(args[1],png), "settings":self.settings(fields),
                          "fields":{k:fields[k] for k in keys if k in fields}} for fields,png in self.options]
            if not self.pending:
                self.pending = self.rows
            return
        if name == "select":
            return self.select_rows(args[0],self.rows,False)
        if name in ("storetf", "storeiso"):
            self.working = True
        elif name in ("restoretf", "restoreiso"):
            self.restore()
        elif name in ("smoothstep", "rendermode", "isovalue"):
            self.v.execute("isovalueNormalized" if name == "isovalue" else name, *args)
        elif name == "capture":
            # Use a distinct renderer variable for each live GSC reference.
            var = next("_frame" + str(i) for i in range(32) if "_frame" + str(i) not in self.frames.values())
            frame = self.v.session.execute(f"set {var} " + line("capture", *args) + f"\nlog ${var}").strip()
            self.frames[frame] = var
            return frame
        elif name == "release":
            self.v.execute("unset", self.frames.pop(args[0]))
        elif name == "difference":
            return self.v.value("difference", *args)
        elif name == "emit":
            if args[0] == "preview":
                fields = dict(zip(args[2::2], args[3::2]))
                fields["id"] = args[1]
                self.options.append((fields, self.v.image(self.folder, args[1])))
            elif args[0] == "note":
                self.result["note"] = args[1]
            elif args[0] == "finding":
                self.result.setdefault(args[1], []).append(float(args[2]))
        elif name == "refine":
            self.options.clear()
        elif name == "selected":
            return self.selected[args[0]]
        elif name == "select_images":
            if self.options:
                choice = self.host.choose(args[0], self.options)
                key = choice["preview_id"]
                if key is not None:
                    self.selected = next(fields for fields, _ in self.options if fields["id"] == key)
                    if choice.get("rgb") is not None and "isovalue" not in self.selected:
                        validate(choice["rgb"], {"type":"array", "minItems":3, "maxItems":3,
                                 "items":{"type":"number", "minimum":0, "maximum":1}})
                        self.rgb = choice["rgb"]
            return "colored" if self.rgb else "original" if self.selected else "none"
        elif name in ("apply_preview", "apply_colored_preview"):
            self.apply()
        elif name not in ("progress", "publish"):
            raise ValueError(f"unsupported workflow command {name}")

    def apply(self):
        fields = self.selected
        self.working = True
        if "isovalue" in fields:
            self.v.execute("rendermode", "isovalue")
            self.v.execute("isovalueNormalized", fields["isovalue"])
        else:
            if self.rgb is not None:
                validate(self.rgb, {"type":"array","minItems":3,"maxItems":3,
                                    "items":{"type":"number","minimum":0,"maximum":1}})
            lo = float(fields["threshold"])
            self.v.execute("rendermode", "transfer_function_lighting" if int(fields["lighting"]) else "transfer_function")
            self.v.execute("smoothstep", self.channel, lo, float(fields["opaque_from"])-lo, "grayscale")
            if self.rgb and self.rgb != [1,1,1]:
                data = bytearray(base64.b64decode(self.v.value("gettransferfunction", self.channel)))
                for i in range(0, len(data), 4):
                    for j, scale in enumerate(self.rgb):
                        data[i+j] = round(data[i+3]*scale)
                self.v.execute("settransferfunction", self.channel, base64.b64encode(data).decode())
        self.working = False
        self.result.update(preview_applied=True, selected=fields, rgb=self.rgb)
