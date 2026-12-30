"""Deterministic host checks. No network, credentials or model required."""
from concurrent.futures import ThreadPoolExecutor
import json
from pathlib import Path
import sys
import tempfile
import zipfile

root = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(root / "BORGVRServerCPP"))
from Agent.__main__ import Batch
from Agent.native import Action, Library, Run
from Agent.host import Host
from Agent.viewer import Viewer, validate
from Agent.facts import Knowledge
from Renderer.session import RendererSession


def protocol(lib):
    with Run(lib, 10) as run:
        run.turn('Öffne "Test"\n中文')
        for i in range(10):
            run.messages(["rotate_view"], {}, [])
            assert run.decide(str(i), "rotate_view", "{}", "") == Action.TOOL
            run.record({"value":i})
        messages = run.messages([], {"state":1}, [])
        assert messages[0]["content"] == 'Öffne "Test"\n中文'
        assert [x["tool_call_id"] for x in messages if x["role"] == "tool"] == list(map(str, range(2,10)))
        assert json.loads(messages[-1]["content"])["current_context"]["state"] == 1
        assert run.decide("x", "not_offered", "{}", "") == Action.UNAVAILABLE
        run.record({"execution":"not_applied"})
        assert run.decide("a", "ask_user", "{}", "Welches?") == Action.ASK
        run.turn("Welches?", True)
        run.turn("Das zweite.")
        assert run.messages([], {}, [])[-2] == {"role":"assistant", "content":"Welches?"}
        assert run.decide("", "", "{}", "OK") == Action.FINISH
    with Run(lib, 1e-12) as run:
        run.turn("test")
        try:
            run.phase()
        except TimeoutError:
            pass
        else:
            raise AssertionError("deadline not enforced")


def integration(lib, session, work, dataset):
    turn = iter([("not_offered", {}), ("rotate_view", {"axis":[0,1,0],"degrees":"90\nreset"}),
                 ("rotate_view", {"axis":[0,1,0],"degrees":90}),
                 ("rotate_view", {"axis":[0,1,0],"degrees":90}),
                 ("set_iso_value", {"value":0.5}), ("set_iso_value", {"value":0.5}),
                 ("set_transfer_function_mixer", {"bands":[dict(shape="smooth",center=.4,width=.3,
                                                              opacity=.6,color=[1,.5,0])],"include_original":True}),
                 ("sweep_iso", {}), ("sweep_1d_tf", {}), ("get_transfer_function_mixer", {})])
    statuses = []
    viewer = Viewer(session)

    def send(data, timeout):
        body = json.loads(data)
        assert body["chat_template_kwargs"]["enable_thinking"] is False
        if "structured_outputs" in body:
            content = body["messages"][-1]["content"]
            assert content[1]["type"] == "image_url"
            assert json.loads(content[-1]["text"])["request"] == "Drehung"
            return {"choices":[{"finish_reason":"stop", "message":{
                "content":json.dumps({"preview_id":None, "rgb":None, "allow_fallback":False})}}]}
        assert body["messages"][0]["content"] == lib.system
        history = body["messages"][1:]
        if len(history) > 1:
            assert history[-2]["role"] == "tool"
            assert history[-2]["tool_call_id"] == history[-3]["tool_calls"][0]["id"]
            receipt = json.loads(history[-2]["content"])
            statuses.append(receipt["execution"])
            if receipt["operation"] == "get_transfer_function_mixer":
                assert receipt["result"]["include_original"] and len(receipt["result"]["bands"]) == 1
            assert receipt["current_context"]["state"]["renderMode"] == "isovalue"
        name, args = next(turn, ("", {}))
        if not name:
            return {"choices":[{"finish_reason":"stop", "message":{"content":"Erledigt."}}]}
        call = {"id":str(len(statuses)), "type":"function",
                "function":{"name":name, "arguments":json.dumps(args)}}
        return {"choices":[{"finish_reason":"tool_calls", "message":{"tool_calls":[call]}}]}

    host = Host(lib, viewer, send, "test/Qwen")
    with ThreadPoolExecutor(1) as pool:
        batch = Batch(host, work, pool)
        assert batch.run(f"""opendataset "{dataset.as_posix()}"
rendersize 256 256
reset
rendermode iso
setrotationquaternion 0 0 0 1
set before gettransferfunction 0
aprompt "Drehung"
set answer waitprompt 120
expect "$answer" == "Erledigt."
set base gettransferfunction 0 true
expect $before == $base
set recipe gettransferfunctionmixer 0
settransferfunctionmixer 0 "$recipe"
settransferfunctionmixer 0 '{{"bands":[]}}'
set after gettransferfunction 0
expect $before == $after
set v getstate normalizedIsoValue
expect $v == 0.5
saveconversation "test.zip"
""", "test")
    assert statuses == ["not_applied", "not_applied", "applied", "applied", "applied",
                        "unchanged", "applied", "observed", "observed", "observed"], statuses
    assert abs(viewer.snapshot()["transform"]["rotation"][1]) > 0.99999
    with zipfile.ZipFile(work / "test.zip") as archive:
        assert json.loads(archive.read("run/history.json"))[0]["metrics"]["calls"] == 13
        assert json.loads(archive.read("run/requests/001.json"))["model"] == "test/Qwen"


def recall(lib, session, work):
    # First run authors descriptions, second run must choose from text alone.
    def send(payload, timeout):
        request = json.loads(payload)
        if "tools" in request:
            if not any(m["role"] == "tool" for m in request["messages"]):
                call = {"id":"1","type":"function","function":{"name":"sweep_iso","arguments":"{}"}}
                return {"choices":[{"finish_reason":"tool_calls","message":{"tool_calls":[call]}}]}
            text = "ok"
        elif "structured_outputs" in request:
            text = json.dumps({"preview_id":"1","rgb":None,"allow_fallback":False})
        else:
            text = "surface"
        return {"choices":[{"finish_reason":"stop","message":{"content":text}}]}

    for index in range(2):
        host = Host(lib, Viewer(session), send, "test/Qwen", knowledge=work / "series", describe_previews=index==0)
        if index:
            host.knowledge.configure("readonly")
        host.prompt("test")
        phases = [event["phase"] for event,_ in host.trace]
        assert host.used == ["sweep_iso"] and "preview_selection" in phases, phases
        assert ("preview_description" in phases) == (index == 0)
        assert host.trace[0][0]["receipt"]["result"]["preview_applied"]
        assert "data:image" not in host.knowledge.path(host.viewer.snapshot()).read_text()


def capabilities(lib, session, work):
    session.reset(keep_device=True)
    v = Viewer(session, allow_edits=True, allow_clear=True)
    v.output = work
    assert "clear_annotations" not in Viewer(session).catalog(v.snapshot())
    store = Knowledge(lib, work / "knowledge")

    def call(name, /, **args):
        state = v.snapshot()
        tools = v.catalog(state)
        store.offer(state, tools)
        validate(args, tools[name]["parameters"])
        if name in ("remember_view","apply_saved_transfer_function"):
            return store.perform(v,state,name,args["subject"])
        return v.perform(state,name,args)

    dataset = call("search_datasets", query="")["datasets"][0]["id"]
    call("open_dataset",id=dataset)
    v.execute("rendersize",256,256)
    assert v.snapshot()["dataset"]["id"] == dataset
    assert sum(call("get_histogram_1d",bins=32)["counts"]) > 0
    call("wait_until_rendered")
    v.image(work)
    hit = call("pick_screenshot_positions",points=[dict(x=0.5,y=0.5)])["positions"][0]
    assert hit and len(hit) == 3
    key = call("upsert_sphere_marker",position=hit, name='test "a"')["id"]
    assert call("list_objects")[0]["name"] == 'test "a"'
    revision = v.revision()
    call("upsert_sphere_marker",id=key,position=hit,radius=0.02)
    assert len(call("list_objects")) == 1 and v.revision() != revision
    call("remove_object",id=key)
    call("upsert_stroke_marker",points=[dict(position=hit,radius=0.01),dict(position=[.2,.3,.4],radius=.02)])
    point = dict(position=hit)
    key = call("upsert_measurement",kind="length",points=[point,dict(position=[.2,.3,.4])])["id"]
    assert call("list_measurements")[0]["id"] == key
    call("remove_measurement",id=key)
    call("set_annotation_visibility",objects=False)
    assert not v.snapshot()["annotationVisibility"]["objects"]
    call("clear_annotations",confirm=True)
    assert not call("list_objects")
    call("set_render_mode",mode="transfer_function_lighting")
    before = v.value("gettransferfunction",0)
    import base64
    bands = [dict(shape="pulse", center=.25, width=.25, opacity=.5, color=[1,0,0]),
             dict(shape="smooth", center=.25, width=.125, opacity=1, color=[0,0,1]),
             dict(shape="gaussian", center=.75, width=.125, opacity=.5, color=[0,1,0]),
             dict(shape="pulse", center=.5, width=1, opacity=1, color=[1,1,1], enabled=False)]
    call("set_transfer_function_mixer",bands=bands)
    mixed = base64.b64decode(v.value("gettransferfunction",0))
    assert list(mixed[4096:4100]) == [85,0,170,255] and list(mixed[12288:12292]) == [0,255,0,127]
    recipe = call("get_transfer_function_mixer")
    assert len(recipe["bands"]) == 4 and not recipe["bands"][-1]["enabled"]
    call("set_transfer_function_mixer", **recipe)
    assert base64.b64decode(v.value("gettransferfunction",0)) == mixed
    try:
        v.execute("settransferfunctionmixer", 0, json.dumps({"bands":[dict(bands[0],width=0)]}))
        raise AssertionError("invalid width accepted")
    except RuntimeError:
        pass
    assert call("get_transfer_function_mixer") == recipe
    path = (work / "mixer.tf1d").as_posix()
    v.execute("savetf",0,path)
    v.execute("resettf")
    assert not call("get_transfer_function_mixer")["bands"]
    v.execute("loadtf",0,path)
    assert call("get_transfer_function_mixer") == recipe
    call("set_transfer_function_mixer",bands=[])
    assert v.value("gettransferfunction",0) == before
    store.dispatch(v.snapshot(),"setfacts",["first"],work)
    assert call("remember_view",subject="test")["saved_1d_tf"]
    store = Knowledge(lib,work / "knowledge")
    store.configure("readonly")
    tools = {}
    assert store.offer(v.snapshot(),tools)["dataset_knowledge"]["notes"] == "first"
    assert "remember_view" not in tools
    try:
        store.dispatch(v.snapshot(),"clearfacts",[],work)
        raise AssertionError("unexpected write")
    except ValueError:
        pass
    saved = call("save_visualization_state")["id"]
    call("set_transfer_function_component",channel=0,component=0,points=[[0,0],[1,0]])
    assert v.value("gettransferfunction",0) != before
    call("apply_saved_transfer_function",subject="test")
    restored = base64.b64decode(v.value("gettransferfunction",0))
    assert max(abs(x-y) for x,y in zip(base64.b64decode(before),restored)) <= 1
    call("load_visualization_state",id=saved)
    archive = work / "analysis.jsonl"
    archive.write_text(json.dumps(dict(dataset=dataset, description="sample",
        visualization=json.loads(v.saved[saved][1].read_text()))))
    analysis = Knowledge(lib, analysis=archive)
    assert "preanalysis" in analysis.offer(v.snapshot(),{})["dataset_knowledge"]
    call("set_render_mode",mode="isovalue")
    analysis.restore(v,v.snapshot(),"1")
    assert v.snapshot()["renderMode"] == "transfer_function_lighting"
    call("create_edit_state",name="first")
    assert not analysis.offer(v.snapshot(),{})
    assert not store.offer(v.snapshot(),{})
    call("rename_edit_state",id="first",name="second")
    call("configure_volume_brush",channels=[1])
    call("edit_volume",mode="erase",samples=[dict(center_meters=[.1,.1,.1],radius_meters=.01)])
    call("wait_volume_edits")
    assert call("get_volume_edit_state")["modified"]
    call("select_edit_state",id="original")
    call("delete_edit_state",id="second",confirm=True)
    assert not call("get_volume_edit_state")["modified"]
    store.configure("off")
    assert store.offer(v.snapshot(),{}) == {}
    store.configure("on")
    store.dispatch(v.snapshot(),"clearfacts",[],work)
    assert not store.load(v.snapshot())["recipes"]
    call("close_dataset")
    assert not v.snapshot()["rendererReady"]


if __name__ == "__main__":
    lib = Library()
    protocol(lib)
    if "--no-renderer" not in sys.argv:
        with tempfile.TemporaryDirectory() as folder:
            work = Path(folder)
            dataset = Path(sys.argv[1]).resolve() if len(sys.argv) > 1 else root / "head_32.data"
            (work / "test.data").symlink_to(dataset)
            with RendererSession(root / "BORGVRServerCPP/build/borgvr_server", work) as session:
                integration(lib, session, work, dataset)
                recall(lib, session, work)
                capabilities(lib, session, work)
    print("Native agent checks passed")
