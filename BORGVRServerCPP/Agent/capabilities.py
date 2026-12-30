"""Additional renderer capabilities. The model never supplies GSC code or a file path."""
import json
import uuid


def obj(properties, *required):
    return dict(type="object", properties=properties, required=list(required), additionalProperties=False)


def array(items, minimum, maximum):
    return dict(type="array", minItems=minimum, maxItems=maximum, items=items)


def choice(*values):
    return dict(type="string", enum=list(values))


def tool(name, text, props=None, *required):
    return dict(name=name, description=text, parameters=obj(props or {}, *required))


def new_id():
    return str(uuid.uuid4()).upper()


text = dict(type="string", maxLength=120)
boolean = dict(type="boolean")
unit = dict(type="number", minimum=0, maximum=1)
positive = dict(type="number", exclusiveMinimum=0)
xyz = array(unit, 3, 3)
radius = dict(positive, maximum=1)
marker = dict(id=text, name=text, color=array(unit,4,4))
sample = obj(dict(center_meters=array(dict(type="number", minimum=0),3,3), radius_meters=positive),
             "center_meters", "radius_meters")
point = obj(dict(id=text, position=xyz), "position")
stroke = obj(dict(position=xyz, radius=radius), "position", "radius")
histogram = tool("get_histogram_1d", "Voxel counts by increasing scalar value. Bins must be powers of two.",
                 dict(channel=dict(type="integer",minimum=0,maximum=3), bins=dict(type="integer",minimum=1,maximum=256)))
common = [
    tool("get_application_state", "Read current dataset and visualization settings."),
    tool("get_command_history", "Recent operations and confirmed outcomes in this session."),
    tool("search_datasets", "Search local dataset descriptions by all terms. Omit query to browse.",
         dict(query=dict(type="string",minLength=0,maxLength=256),limit=dict(type="integer",minimum=1,maximum=20),
              cursor=text)),
    tool("open_dataset", "Open a local catalog ID from search_datasets. Replaces the session view.", dict(id=text), "id")
]
scene = [
    tool("close_dataset", "Return to the catalog. Session annotations and edits are discarded."),
    tool("wait_until_rendered", "Render and wait for paging to complete."),
    tool("pick_screenshot_positions", "Pick visible normalized volume XYZ or null in order. Image XY from top left.",
         dict(points=array(obj(dict(x=unit,y=unit),"x","y"),1,64)), "points"),
    tool("list_objects", "List markers, strokes and placed meshes."),
    tool("list_measurements", "List measurements and points."),
    tool("upsert_sphere_marker", "Create or replace by ID. Use picked normalized XYZ; radius is normalized.",
         dict(marker, position=xyz, radius=radius, direction_origin=xyz, shows_direction=boolean), "position"),
    tool("upsert_stroke_marker", "Create or replace a stroke from normalized XYZ and radii.",
         dict(marker, points=array(stroke,1,1024)), "points"),
    tool("upsert_measurement", "Create or replace a measurement. Use normalized volume XYZ.",
         dict(id=text, name=text, kind=choice("length","area","volume"), points=array(point,1,1024)), "kind","points"),
    tool("remove_object", "Remove one session object by ID.", dict(id=text),"id"),
    tool("remove_measurement", "Remove one session measurement by ID.", dict(id=text),"id"),
    tool("set_annotation_visibility", "Show or hide objects and/or measurements.",
         dict(objects=boolean, measurements=boolean)),
    tool("get_volume_edit_state", "Read the current session copy, brush channel mask and saved session copies.")
]
editing = [
    tool("create_edit_state", "Select a new session copy, optionally duplicating current edits.",
         dict(name=text,duplicate=boolean)),
    tool("select_edit_state", "Select a session copy by name or original.",dict(id=text),"id"),
    tool("rename_edit_state", "Rename a session copy by name.",dict(id=text, name=text),"id","name"),
    tool("configure_volume_brush", "Set one-based channels for edit_volume. Omit channels to reset to all.",
         dict(channels=array(dict(type="integer",minimum=1,maximum=4),1,4))),
    tool("edit_volume", "Erase or restore on an active copy. Centers in meters from volume minimum.",
         dict(mode=choice("erase","restore"),samples=array(sample,1,256)), "mode","samples"),
    tool("wait_volume_edits", "Wait for local edit operations.")
]
destructive = [
    tool("delete_edit_state", "Delete an inactive session copy by name.",dict(id=text,confirm=boolean),"id","confirm"),
    tool("clear_annotations", "Remove session annotations, preserving meshes.",
         dict(scope=choice("all","markers","measurements"),confirm=boolean),"confirm")
]
save = tool("save_visualization_state", "Save visualization settings in this run. Returns an ID.")
export = tool("export_edited_dataset", "Export an edited copy to a new .data file in this run.")


def offers(v, state):
    yield from common
    if not state.get("dataset"):
        return
    yield from scene
    if state["transferFunctionCount"]:
        yield histogram
    if v.allow_edits:
        yield from editing
    if v.allow_clear:
        yield from destructive
    if v.output:
        yield save
        ids = [key for key, (dataset, _) in v.saved.items() if dataset == state["dataset"]["id"]]
        if ids:
            yield tool("load_visualization_state", "Restore settings saved in this run.", dict(id=choice(*ids)), "id")
        if v.allow_edits and state["editing"]["modified"]:
            yield export


def perform(v, state, name, args):
    cmd = v.execute
    if name == "get_application_state":
        return state
    if name == "get_command_history":
        return v.history[-20:]
    if name == "search_datasets":
        terms = args.get("query","").casefold().split()
        rows = [dict(id=k,description=d[:384]) for k,d in sorted(v.datasets.items(), key=lambda p:(p[1],p[0]))
                if all(t in d.casefold() for t in terms)]
        start = int(args.get("cursor","0"))
        if start < 0:
            raise ValueError("invalid cursor")
        end = start + args.get("limit", 20)
        return dict(datasets=rows[start:end], cursor=str(end) if end < len(rows) else None)
    if name in ("open_dataset","close_dataset"):
        if name == "open_dataset":
            if args["id"] not in v.datasets:
                raise ValueError("use a catalog ID returned by search_datasets")
            cmd("opendataset", args["id"])
        else:
            v.session.reset(keep_device=True)
            if v.output:
                cmd("setdir", v.output.as_posix())
    elif name == "get_histogram_1d":
        return json.loads(v.value("gethistogram1d", args.get("channel",0), args.get("bins",64)))
    elif name == "pick_screenshot_positions":
        values = [v.value("pick", p["x"], p["y"]) for p in args["points"]]
        return dict(positions=[None if x == "none" else json.loads(x) for x in values])
    elif name == "wait_until_rendered":
        cmd("waitloaded")
        return {"ready":True}
    elif name in ("list_measurements", "list_objects"):
        return v.annotations[name[5:]]
    elif name.startswith("upsert_"):
        key = args.get("id") or new_id()
        title = args.get("name",key)
        color = args.get("color",[1,0,0,1])
        if name == "upsert_sphere_marker":
            origin = args.get("direction_origin",[0,0,0])
            cmd("setspheremarker",key,title,*args["position"],args.get("radius",0.01),*color,
                args.get("shows_direction","direction_origin" in args),*origin)
        elif name == "upsert_stroke_marker":
            cmd("setstrokemarker",key,title,*color,*(n for p in args["points"] for n in (*p["position"],p["radius"])))
        elif name == "upsert_measurement":
            points = [n for p in args["points"] for n in (p.get("id") or new_id(),*p["position"])]
            result = cmd("setmeasurement",key,args["kind"],title,*points)
            return dict(id=key, measurement=result.strip())
        else:
            raise ValueError("unknown annotation")
        return dict(id=key)
    elif name in ("remove_measurement","remove_object"):
        kind = "measurements" if name == "remove_measurement" else "objects"
        if not any(item["id"] == args["id"] for item in v.annotations[kind]):
            raise ValueError("unknown annotation ID")
        cmd(name.replace("_",""),args["id"])
    elif name == "set_annotation_visibility":
        for key in args:
            cmd("hide"+key,not args[key])
    elif name == "clear_annotations" and v.allow_clear and args["confirm"]:
        if args.get("scope") != "markers":
            cmd("clearmeasurements")
        if args.get("scope") != "measurements":
            cmd("clearmarkers")
    elif name == "get_volume_edit_state":
        return state["editing"]
    elif name == "select_edit_state":
        cmd("selecteditstate", args["id"])
    elif name == "create_edit_state":
        cmd("duplicateeditstate" if args.get("duplicate") else "neweditstate",args.get("name") or new_id())
    elif name == "rename_edit_state":
        cmd("renameeditstate", args["id"], args["name"])
    elif name == "delete_edit_state" and v.allow_clear and args["confirm"] and args["id"] != state["editing"]["active"]:
        cmd("deleteeditstate",args["id"])
    elif name == "configure_volume_brush":
        cmd("setvolumeeditchannels", *(i-1 for i in args["channels"])) if args.get("channels") else cmd("setvolumeeditchannels","all")
    elif name == "edit_volume":
        if state["editing"]["active"] == "original":
            raise ValueError("create or select an edit copy first")
        cmd("editvolume",args["mode"],*(n for p in args["samples"] for n in (*p["center_meters"],p["radius_meters"])))
    elif name == "wait_volume_edits":
        cmd("waitvolumeedits")
        return {"ready":True}
    elif name == "load_visualization_state":
        cmd("loadstate",v.saved[args["id"]][1].as_posix())
    elif name in ("save_visualization_state","export_edited_dataset"):
        key = new_id()
        settings = name == "save_visualization_state"
        path = v.output / (key + (".json" if settings else ".data"))
        cmd("savestate" if settings else "exportediteddataset",path.as_posix())
        if not path.is_file():
            raise RuntimeError("renderer did not create the requested file")
        if settings:
            v.saved[key] = (state["dataset"]["id"],path)
        return dict(id=key, file=path.name)
    else:
        raise ValueError("operation unavailable or not confirmed")
