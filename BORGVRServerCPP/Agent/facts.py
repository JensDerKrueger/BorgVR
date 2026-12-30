"""Scoped, opt-in file storage for trusted headless GSC sessions."""
import base64
import ctypes
import json
import os
import tempfile
import uuid
from pathlib import Path


def stops(lib, raw):
    indices = (ctypes.c_uint * 128)()
    n = len(raw) // 4
    count = lib.bvr_curve(raw, n, indices)
    return [{"x": i / (n - 1), "rgba": list(raw[i*4:i*4+4])} for i in indices[:count]]


def expand(curve, count):
    points = curve["stops"]
    x = [p["x"] for p in points]
    if not (2 <= count <= 65536 and 2 <= len(x) <= 128 and x[0] == 0 and x[-1] == 1
            and all(a < b for a, b in zip(x, x[1:]))
            and all(len(p["rgba"]) == 4 and all(type(c) is int and 0 <= c <= 255
                    for c in p["rgba"]) for p in points)):
        raise ValueError("invalid saved RGBA stops")
    raw = bytearray()
    right = 1
    for i in range(count):
        u = i / (count - 1)
        while x[right] < u:
            right += 1
        t = (u - x[right-1]) / (x[right] - x[right-1])
        raw.extend(int(a*(1-t) + b*t + 0.5) for a,b in
                   zip(points[right-1]["rgba"], points[right]["rgba"]))
    return base64.b64encode(raw).decode()


class Knowledge:
    def __init__(self, library, directory=None, analysis=None):
        self.lib = library.lib
        self.directory = Path(directory).resolve() if directory else None
        self.mode = "off"
        self.views = {}
        self.analyzed = None
        if analysis:
            self.mode = "readonly"
            with Path(analysis).open(encoding="utf-8") as source:
                for i, line in enumerate(source, 1):
                    if i > 32 or len(line) > 16000000:
                        raise ValueError("analysis exceeds 32 records or 16 MB per record")
                    row = json.loads(line)
                    ident = uuid.UUID(row["dataset"])
                    if self.analyzed not in (None,ident) or row["visualization"]["format"] != "borgvr.visualization":
                        raise ValueError("inconsistent preanalysis")
                    self.analyzed = ident
                    self.views[str(i)] = (row["description"][:512], row["visualization"])
        if self.directory:
            self.directory.mkdir(mode=0o700, parents=True, exist_ok=True)
            self.mode = "on"

    def configure(self, mode):
        if mode not in ("off", "readonly", "on") or (mode != "off" and not self.directory and not (mode == "readonly" and self.views)):
            raise ValueError("setfactcache off|readonly|on (reading/writing requires --knowledge DIR)")
        self.mode = mode

    def path(self, state, writing=False):
        if self.mode == "off" or (writing and self.mode != "on"):
            raise ValueError("dataset knowledge disabled or read only")
        if not state.get("dataset"):
            raise ValueError("no open dataset")
        # A renderer edit state has no persistent UUID; never reuse base evidence for it.
        if state["editing"]["active"] != "original" or state["editing"]["modified"]:
            raise ValueError("no persistent identity for this edit state")
        if not self.directory:
            return None
        return self.directory / ("base-" + str(uuid.UUID(state["dataset"]["id"])) + ".json")

    def load(self, state):
        path = self.path(state)
        if path is None:
            return {"dataset":state["dataset"]["id"],"editState":"base","facts":"","recipes":[]}
        if path.is_symlink():
            raise ValueError("invalid knowledge path")
        try:
            with path.open("rb") as stream:
                raw = stream.read(1024*1024+1)
        except FileNotFoundError:
            return {"dataset": state["dataset"]["id"], "editState":"base", "facts":"", "recipes":[]}
        data = json.loads(raw)
        if (len(raw) > 1024*1024 or data["editState"] != "base" or
                uuid.UUID(data["dataset"]) != uuid.UUID(state["dataset"]["id"])):
            raise ValueError("wrong dataset knowledge archive")
        return data

    def save(self, state, data):
        path = self.path(state, True)
        if len(data["facts"].encode()) > 16384:
            raise ValueError("notes exceed 16 KiB")
        with tempfile.NamedTemporaryFile(dir=self.directory, delete=False) as out:
            try:
                out.write(json.dumps(data, ensure_ascii=False, allow_nan=False).encode())
                out.close()
                os.replace(out.name, path)
            finally:
                Path(out.name).unlink(missing_ok=True)

    def dispatch(self, state, command, args, folder):
        if command == "clearallfacts":
            if self.mode != "on":
                raise ValueError("knowledge writes disabled")
            for path in self.directory.glob("base-*.json"):
                try:
                    key = uuid.UUID(path.stem[5:])
                except ValueError:
                    continue
                if path.name == f"base-{key}.json":
                    path.unlink()
        elif command == "clearfacts":
            self.path(state, True).unlink(missing_ok=True)
        elif command == "getfacts":
            return self.document(self.load(state))
        elif command == "exportfacts":
            path = folder / args[0]
            if not path.suffix:
                path = path.with_suffix(".json")
            data = self.load(state)
            with path.open("x", encoding="utf-8") as out:
                json.dump(data, out, ensure_ascii=False, indent=2)
        elif command == "setfacts":
            if not args[0].strip():
                raise ValueError("use clearfacts to reset knowledge")
            current = self.load(state)
            if args[0] != self.document(current):
                self.save(state, {**current, "facts":args[0].strip()})

    def series(self, state, key, rows=None):
        if (self.mode == "off" or state["editing"]["modified"]
                or state["editing"]["active"] != "original"):
            return []
        data = self.load(state)
        groups = data.get("series", {})
        if rows is not None and self.mode == "on":
            # Never persist an image, frame handle, or the user's request.
            groups[key] = rows
            if len(json.dumps(groups, ensure_ascii=False).encode()) <= 32768:
                self.save(state,{**data,"series":groups})
        return groups.get(key, [])

    @staticmethod
    def document(data):
        parts = [data["facts"]]
        for name, rows in data.get("series",{}).items():
            parts.append(name + "\n" + "\n".join(f"{i}. {row['settings']}; {row['description']}"
                                                for i,row in enumerate(rows,1)))
        return "\n\n".join(filter(None,parts))

    def offer(self, state, tools):
        if (self.mode == "off" or not state.get("dataset") or state["editing"]["modified"]
                or state["editing"]["active"] != "original"):
            return {}
        data = self.load(state)
        views, subjects = [], []
        for recipe in data["recipes"][:16]:
            view = {k:v for k,v in recipe.items() if k != "transferFunction"}
            if (state["transferFunctionCount"] == 1 and recipe.get("transferFunction")
                    and recipe.get("renderMode") in ("transfer_function","transfer_function_lighting")):
                view["saved_1d_tf"] = True
                subjects.append(recipe["subject"])
            views.append(view)
        for save, name in enumerate(("apply_saved_transfer_function", "remember_view")):
            if (save and self.mode != "on") or (not save and not subjects):
                continue
            subject = {"type":"string", **({"maxLength":120} if save else {"enum":subjects})}
            tools[name] = dict(name=name, description=self.lib.bvr_knowledge_tool(save).decode(),
                               parameters=dict(type="object", required=["subject"], additionalProperties=False,
                                               properties={"subject":subject}))
        context = {}
        if views:
            context["saved_views"] = views
        if data["facts"]:
            context["notes"] = data["facts"]
        if self.analyzed == uuid.UUID(state["dataset"]["id"]):
            context["preanalysis"] = [{"id":key,"description":row[0]} for key,row in self.views.items()]
            tools["restore_analyzed_view"] = dict(name="restore_analyzed_view",
                description="Restore a preanalysis view by ID including camera, clipping and rendering settings. Verify the result.",
                parameters=dict(type="object", required=["id"], additionalProperties=False,
                                properties={"id":dict(type="string",enum=list(self.views))}))
        return {"dataset_knowledge":context} if context else {}

    def restore(self, viewer, state, key):
        if (self.mode == "off" or self.analyzed != uuid.UUID(state["dataset"]["id"])
                or state["editing"]["modified"] or state["editing"]["active"] != "original"):
            raise ValueError("wrong preanalysis scope")
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "view.json"
            path.write_text(json.dumps(self.views[key][1], allow_nan=False),encoding="utf-8")
            viewer.execute("loadstate", path.as_posix())

    def perform(self, v, state, name, subject):
        data = self.load(state)
        def curve():
            return base64.b64decode(v.value("gettransferfunction", 0), validate=True)
        if name == "remember_view":
            if len(subject.encode()) > 240:
                raise ValueError("subject too long")
            keys = ("transform","lighting","renderMode","clipMinimum","clipMaximum")
            recipe = {k:state[k] for k in keys}
            recipe["subject"] = subject
            if state["renderMode"] == "isovalue":
                recipe["normalizedIsoValue"] = state["normalizedIsoValue"]
            elif state["transferFunctionCount"] == 1:
                points = stops(self.lib, curve())
                if points:
                    recipe["transferFunction"] = {"stops":points}
            data["recipes"] = [recipe] + [r for r in data["recipes"]
                                          if r["subject"].casefold() != subject.casefold()][:15]
            self.save(state, data)
            return {"saved":subject, "saved_1d_tf":"transferFunction" in recipe}
        recipe = next((r for r in data["recipes"] if r["subject"] == subject), None)
        if not recipe or recipe.get("renderMode") not in ("transfer_function","transfer_function_lighting"):
            raise ValueError("unknown saved curve")
        raw = expand(recipe["transferFunction"], len(curve())//4)
        v.execute("rendermode", recipe["renderMode"])
        v.execute("settransferfunction", 0, raw)
