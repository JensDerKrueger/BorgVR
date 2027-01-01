#include "GSCInterpreter.h"
#include "VulkanContext.h"
#include "ServerRenderer.h"
#include "LZ4.h"
#include "Scene.h"
#include "EditedVolume.h"
#include <fstream>

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstring>
#include <iostream>
#include <sstream>
#include <stdexcept>
#include <string>

using namespace server_renderer;

static void check(bool passed, const char* message) {
  if (!passed) throw std::runtime_error(message);
}

static void testASTC() {
  for (int block:{4,8}) {
    std::vector<uint8_t> bytes(8*(8/block)*(8/block)*16),rgba(8*8*8*4);
    for (size_t i=0;i<bytes.size();i+=16) {
      bytes[i]=0xfc;bytes[i+1]=0xfd;
      std::fill_n(bytes.data()+i+2,6,255);
      for (int c=0;c<4;++c) bytes[i+8+2*c]=bytes[i+9+2*c]=uint8_t(i/16+c);
    }
    for (int channels:{3,4}) {
      decodeASTC(bytes,8,channels,block,rgba.data());
      for (int i=0;i<512;++i) {
        auto id=((i/64)*(8/block)+(i/8%8)/block)*(8/block)+(i%8)/block;
        for (int c=0;c<4;++c) check(rgba[i*4+c]==(c<channels?id+c:255),"ASTC slice or alpha");
      }
    }
    bytes[0]=0;
    bool rejected=false;
    try {decodeASTC(bytes,8,4,block,rgba.data());} catch (const std::exception&) {rejected=true;}
    check(rejected,"unsupported ASTC accepted");
  }
}

static void testScripts() {
  GSCInterpreter gsc;
  std::string log;
  gsc.command("log", [&](const GSCInterpreter::Args& args) { log += args.at(0); });
  gsc.value("double", [](const GSCInterpreter::Args& args) {
    return std::to_string(2 * std::stoi(args.at(0)));
  });
  std::istringstream input(R"gsc(# borgvr.gsccommands
    set i saved
    set x 1 + 4 * 3 / 2
    set y double $x
    if $y == 14
      repeat 3 as i
        repeat 2 as i
          if $i == 1
            break
          endif
          log "inner $i "
        endrepeat
        log "outer $i "
      endrepeat
    else
      log wrong
    endif
    repeat 0
      log wrong
    endrepeat
    set z 3 / 2.0
    if $z >= 1.5
      log "$i $$" # comment
    endif
    unset i
  )gsc");
  gsc.execute(input);
  check(log == "inner 0 outer 0 inner 0 outer 1 inner 0 outer 2 saved $", "loop/expression failed");

  auto fails = [&](const char* text, const char* error) {
    std::istringstream source(text);
    try {
      gsc.execute(source);
    } catch (const std::runtime_error& e) {
      check(std::string(e.what()).find(error) != std::string::npos, e.what());
      return;
    }
    throw std::runtime_error("expected script rejection");
  };
  log.clear();
  fails("log early\nrender", "line 2: unsupported");
  check(log.empty(), "partial execution of invalid script");
  fails("log $x", "undefined variable");
  fails("if 1\nrepeat 1\nendif", "line 3: unmatched");
  fails("repeat 1", "line 1: unclosed");
  fails("break", "line 1: invalid");
  fails("set a 42 / 0", "division by zero");
  fails("set a -9223372036854775808 * -1", "overflow");
  fails("set a 4 +", "missing operand");
  fails("log 'open", "unterminated");
}

static void testBrickDecoder() {
  // A raw segment followed by a compressed match that references the first.
  const uint8_t frames[] = {
    'b','v','4','-', 4,0,0,0, 1,2,3,4,
    'b','v','4','1', 4,0,0,0, 3,0,0,0, 0,4,0,
    'b','v','4','$'
  };
  uint8_t out[8]{};
  check(lz4::decompressBrick(frames, sizeof(frames), out, 8) == 8, "framed brick decode");
  for (int i = 0; i < 8; ++i) check(out[i] == 1 + i%4, "wrong decoded brick value");
  check(!lz4::decompressBrick(frames, sizeof(frames)-1, out, 8), "missing frame terminator");
  check(!lz4::decompressBrick(frames, sizeof(frames), out, 7), "oversized brick");
  const uint8_t raw[] = {0x30, 1, 2, 3};
  check(lz4::decompressBrick(raw, sizeof(raw), out, 8) == 3, "raw LZ4 fallback");
}

static MeshAsset triangle() {
  MeshAsset a;
  a.baseColor={1,0,0};
  for (Vec3 point:{Vec3{-.5f,-.5f,0},Vec3{.5f,-.5f,0},Vec3{0,.5f,0}})
    a.vertices.push_back({point,{0,0,1},{0,0},{1,1,1}});
  a.indices={0,1,2};
  return a;
}

static void writeTriangle(const std::filesystem::path& path,bool badIndex) {
  std::ofstream out(path,std::ios::binary);
  auto integer=[&](uint32_t x) {
    for (int i=0;i<4;++i) out.put(char(x>>(8*i)));
  };
  auto scalar=[&](float x) {
    uint32_t bits;
    std::memcpy(&bits,&x,4);
    integer(bits);
  };
  out.write("BVRMESH1",8);
  integer(2); // version and flags
  out.write(std::string(16,char(0xab)).data(),16);
  integer(1);out.put('T'); // name and empty description
  auto a=triangle();
  for (auto v:{a.baseColor,Vec3{-.5f,-.5f,0},Vec3{.5f,.5f,0}})
    for (float x:v) scalar(x);
  integer(3);integer(3);integer(0);integer(0);
  for (auto& vertex:a.vertices) {
    for (float x:vertex.position) scalar(x);
    for (float x:vertex.normal) scalar(x);
    for (float x:vertex.uv) scalar(x);
    for (float x:vertex.color) scalar(x);
  }
  integer(0);integer(1);integer(badIndex?3:2);
  check(bool(out),"write mesh fixture");
}

static void testCameraAndDocuments() {
  View v;
  v.width=v.height=101;
  Vec3 extent{1,1,1};
  for (bool parallel:{true,false}) {
    v.parallel=parallel;
    v.rotation={0,0,0,1};
    zoomToFit(v,extent);
    float fit=1/(1/v.visibleHeight()+(parallel?0:.5f/View::cameraDistance));
    check(std::abs(v.zoom-fit)<1e-5 && v.translation==Vec3{},"fit to projected box");
    std::vector<Vec3> positions(101*101,{NAN,NAN,NAN});
    positions[50*101+54]={.5f+4*v.visibleHeight()/(101*v.zoom),.5f,.5f};
    check(!pick(v,extent,positions,.5f,.5f,false),"empty pixel produced a hit");
    auto hit=pick(v,extent,positions,.5f,.5f,true);
    check(hit && std::abs((*hit)[0]-.5f)<1e-5 && (*hit)[2]==.5f,"neighbor changed the focus point");
    focusAt(v,extent,{.75f,.5f,.5f},2);
    check(std::abs(v.zoom-2*fit)<1e-5 && std::abs(v.translation[0]+fit/2)<1e-5,"focus scale");
    rotateAroundPoint(v,extent,{.75f,.5f,.5f},90);
    check(std::abs(v.translation[0])<1e-5 && std::abs(v.translation[1]-fit/2)<1e-5,"clockwise pivot");
  }

  SceneSession scene;
  scene.metadata.bytesPerVoxel=1;
  scene.metadata.datasetID="90C26C6A-5A02-40EA-AA59-37E3E7022BF9";
  GSCInterpreter gsc;
  std::ostringstream log;
  scene.registerCommands(gsc,v,log);
  namespace fs=std::filesystem;
  auto path=fs::temp_directory_path()/("borgvr-"+std::to_string(std::chrono::steady_clock::now().time_since_epoch().count()));
  check(fs::create_directory(path),"temporary state directory");
  struct Cleanup {
    fs::path dir;
    ~Cleanup() {std::error_code ignored;fs::remove_all(dir,ignored);}
  } cleanup{path};
  gsc.setDirectory(path.u8string());
  auto exec=[&](std::string cmd) {
    std::istringstream input(cmd+"\n");
    gsc.execute(input);
  };
  auto doc=[&](std::string cmd,std::string ext) {
    exec(cmd+" '"+(path/("saved."+ext)).generic_u8string()+"'");
  };
  {
    const View before=v;
    const auto swift=path/"Swift settings.borgvrsettings";
    std::ofstream(swift)<<R"({"format":"BorgVR Settings","formatVersion":1,"includesCredentials":true,
      "settings":{"serverPassword":"never copy","serversData":[{"name":"a\nb","extra":null}],
      "oversampling":0.1,"oversamplingMode":"dynamic","lodBlending":false,"screenFieldOfView":55,
      "blueNoiseJitter":false,"sampleJitter":true,"renderBackgroundMode":"gradient",
      "renderBackgroundPrimaryRed":0.75,"atlasSizeMB":512,"showDatasetBoundingBox":true}})";
    exec("loadsettings 'Swift settings'");
    check(v.oversampling==.1f && !v.lodBlending && v.fov==55 && v.sampleJitter==SampleJitter::Hash &&
          v.backgroundMode=="gradient" && v.background[0][0]==.75f && v.cacheMiB==512 && v.box &&
          v.rotation==before.rotation && v.translation==before.translation,"Swift settings import");
    v.cacheMiB=4;
    v.lod=2;
    exec("savesettings preset\nsavesettings preset false");
    std::ifstream saved(path/"preset.borgvrsettings");
    std::string text((std::istreambuf_iterator<char>(saved)),{});
    check(text.find("never copy")==std::string::npos && text.find("serversData")==std::string::npos &&
          text.find("\"includesCredentials\": false")!=std::string::npos,"settings leaked unrelated values");
    v=View{};
    exec("loadsettings preset.borgvrsettings");
    check(v.cacheMiB==4 && v.lod==2 && v.width==101 && v.height==101 && v.fov==55 &&
          !v.lodBlending && v.sampleJitter==SampleJitter::Hash,"settings roundtrip");
    std::ofstream(swift)<<R"({"format":"BorgVR Settings","formatVersion":1,
      "settings":{"screenFieldOfView":40,"lodBlending":true,"alphaEpsilon":2}})";
    bool rejected=false;
    try {exec("loadsettings 'Swift settings'");} catch (const std::exception&) {rejected=true;}
    check(rejected && v.fov==55 && !v.lodBlending,"partial settings import on error");
    v=before;
  }
  exec("setmeasurement 00000000-0000-4000-8000-000000000001 length Measure "
       "00000000-0000-4000-8000-000000000002 -.25 0 0 "
       "00000000-0000-4000-8000-000000000003 1 1 0");
  doc("savemeasurements","measurement");
  auto measureFile=path/"saved.measurement";
  check(fs::file_size(measureFile)==32+16+4+2+7+4+2*28,"Swift measurement layout");
  auto expected=v.measurements.at(0);
  exec("clearmeasurements");
  doc("loadmeasurements","measurement");
  check(v.measurements.size()==1 && v.measurements[0].id==expected.id &&
        v.measurements[0].points==expected.points && v.measurements[0].pointIDs==expected.pointIDs &&
        v.measurements[0].name==expected.name && v.measurements[0].kind=="length","measurement round trip");
  exec("loadmeasurements '"+measureFile.generic_u8string()+"' false");
  check(v.measurements.size()==2 && v.measurements[0].id!=v.measurements[1].id &&
        v.measurements[0].pointIDs[0]!=v.measurements[1].pointIDs[0],"measurement merge collisions");
  fs::resize_file(measureFile,fs::file_size(measureFile)-1);
  bool failed=false;
  try {doc("loadmeasurements","measurement");} catch (const std::exception&) {failed=true;}
  check(failed && v.measurements.size()==2,"truncated measurements replaced existing data");
  exec("clearmeasurements");
  exec("setmeasurement a length Start p 0 0 0");
  exec("setmeasurement b area Line p 0 0 0 q .5 0 0 r 1 0 0");
  exec("setmeasurement c volume Flat p 0 0 0 q 1 0 0 r 1 1 0 s 0 1 0");
  check(annotationGeometry(scene.metadata,v).mesh.indices.size()==8*6,"incomplete measurement handles");
  exec("clearmeasurements");

  auto meshFile=path/"triangle.mesh";
  scene.meshLookup=[&](const std::string&){return meshFile;};
  std::string instance="setmeshinstance 01234567-89ab-cdef-0123-456789abcdef "
                       "abababab-abab-abab-abab-abababababab Triangle .2 .3 .4 0 0 0 2 2 1 1 ";
  writeTriangle(meshFile,true);
  bool invalid=false;
  try {exec(instance+"true");} catch (const std::exception&) {invalid=true;}
  check(invalid && v.meshes.empty(),"invalid triangle index accepted");
  writeTriangle(meshFile,false);
  exec(instance+"true");
  exec(instance+"false");
  check(v.meshes.size()==1 && !v.meshes[0].visible,"mesh upsert");
  exec("smoothstep 0 .4 .1 rainbow");
  v.background[1]={1,1,1};
  v.spatialView=std::array<float,16>{1,0,0,0,0,1,0,0,0,0,1,0,.1f,0,-1,1};
  exec("settransferfunction2d 0 '[{\"shape\":\"ellipse\",\"opacity\":0.41}]'");
  exec("addspheremarker test .2 .3 .4 .02 1 0 0");
  doc("savestate","json"); doc("savemarkers","marker");
  doc("savetf 0","tf1d"); doc("savetf 0","tf2d");
  auto saved=v;
  v=View{};
  doc("loadstate","json");
  check(v.tf==saved.tf,"state lost 1D transfer");
  check(v.bottomColor()==saved.background[0] && v.background==saved.background,"unexpected background gradient");
  check(v.spatialView==saved.spatialView,"state lost spatial pose");
  check(v.tf2d==saved.tf2d && v.primitives==saved.primitives,"state lost 2D transfer");
  for (int i=0;i<4;++i)
    check(std::abs(v.rotation[i]-saved.rotation[i])<1e-6f,"state lost rotation");
  check(v.zoom==saved.zoom && v.translation==saved.translation && v.markers.empty(),"visualization roundtrip");
  v=View{};
  doc("loadtf 0","tf1d"); doc("loadtf 0","tf2d"); doc("loadmarkers","marker");
  check(v.tf==saved.tf && v.tf2d==saved.tf2d && v.markers.size()==1 &&
        v.markers.front().uuid==saved.markers.front().uuid,"TF and marker roundtrip");
  check(v.meshes.size()==1 && v.meshes[0].asset->indices==triangle().indices &&
        v.meshes[0].id==saved.meshes[0].id && !v.meshes[0].visible &&
        v.meshes[0].translation==Vec3{.2f,.3f,.4f} && v.meshes[0].scale[0]==2 &&
        v.meshes[0].rotation[3]==1,"mesh instance roundtrip");
  exec("removeobject triangle");
  check(v.meshes.empty() && v.markers.size()==1,"mesh removal");
  exec(instance+"true");
  exec("clearobjects");
  check(v.meshes.empty() && v.markers.empty(),"object removal");
  scene.metadata.datasetID[0]='0';
  bool rejected=false;
  try {doc("loadstate","json");} catch (const std::exception&) {rejected=true;}
  check(rejected && v.zoom==1,"wrong dataset accepted");
  scene.metadata.datasetID[0]='9';
  fs::resize_file(path/"saved.json",fs::file_size(path/"saved.json")-2);
  rejected=false;
  try {doc("loadstate","json");} catch (const std::exception&) {rejected=true;}
  check(rejected && v.zoom==1,"truncated file applied partially");

  exec("set map gettransferfunction 0\nsettransferfunction 0 $map");
  exec("set map2 gettransferfunction2d 0\nsettransferfunction2d 0 $map2");
  check(v.tf==saved.tf && v.tf2d==saved.tf2d,"transfer query roundtrip");
  Volume volume{4,0,2,{1,1,1},1,{{4,4,4,0,1},{2,2,2,1,1}},{255,255},
    [](uint32_t,uint8_t* out,size_t bytes){std::fill_n(out,bytes,255);}};
  volume.channels=2;
  volume.datasetID=scene.metadata.datasetID;
  Edits brush;
  brush.edits.push_back({{.375f,.375f,.375f},.1f,true,2});
  Vec3 center{.375f,.375f,.375f};
  check(sampleHistogram(volume,brush,center,0)[0]==1 && sampleHistogram(volume,brush,center,1)[0]==0,
        "pipette ignored edit channels");
  auto states=path/"edits";
  saveEditState(states,volume,brush,"Mask",log);
  auto state=fs::directory_iterator(states)->path();
  auto loaded=loadEditState(state,volume,log);
  check(loaded.checkpoint && loaded.checkpoint->at({1,1,1})==2 &&
        loaded.checkpoint->at({1,1,2})==0,"edit checkpoint changed shape or channels");
  BrickReader pages(volume,loaded.checkpoint.get());
  auto pixel=pages.voxel(0,{1,1,1});
  check(pixel[0]==255 && pixel[1]==0,"wrong channel erased");
  pixel=pages.voxel(1,{0,0,0});
  check(pixel[0]==255 && pixel[1]==223,"edited LOD not rebuilt");
  exportIsoSurface(path/"surface.obj",volume,loaded,.5f,log);
  std::ifstream mesh(path/"surface.obj");
  unsigned faces=0;
  for (std::string line;std::getline(mesh,line);) if (line.rfind("f ",0)==0) ++faces;
  check(faces==8,"MC33 did not extract the edited voxel");
  exportIsoSurface(path/"unit.obj",volume,loaded,.5f,log,true);
  std::ifstream meters(path/"surface.obj"),normalized(path/"unit.obj");
  unsigned vertices=0;
  for (std::string line,other;std::getline(meters,line);) {
    check(bool(std::getline(normalized,other)),"truncated normalized OBJ");
    if (line.rfind("v ",0)==0) {
      std::istringstream a(line.substr(2)),b(other.substr(2));
      for (int k=0;k<3;++k) {
        double x,y;
        check(bool(a>>x) && bool(b>>y) && std::abs(y-2*x)<1e-6,"wrong OBJ scale or origin");
      }
      ++vertices;
    } else if (line[0]!='#') check(line==other,"normalization changed OBJ normals or topology");
  }
  check(vertices && normalized.peek()==EOF,"normalized OBJ vertex count");
  volume.datasetID[0]='0';
  rejected=false;
  try {loadEditState(state,volume,log);} catch (const std::exception&) {rejected=true;}
  check(rejected,"foreign checkpoint accepted");
  volume.datasetID[0]='9';
  fs::resize_file(state/"mask.checkpoint",16);
  rejected=false;
  try {loadEditState(state,volume,log);} catch (const std::exception&) {rejected=true;}
  check(rejected,"truncated checkpoint accepted");
}

static void testPipette() {
  // Adjacent bricks without overlap: the central difference must cross the boundary.
  Volume step{4,0,1,{1,.5f,.5f},1,{{8,4,4,0,2}},{0,85},
    [](uint32_t brick,uint8_t* out,size_t bytes){std::fill_n(out,bytes,brick?85:0);}};
  step.maximaByChannel[0]=85.f/255.f;
  auto left=sampleHistogram(step,{}, {.49f,.5f,.5f},0);
  auto right=sampleHistogram(step,{}, {.5f,.5f,.5f},0);
  check(left[0]==0 && right[0]==1 && right[1]==147.f/255 && left[1]==right[1],"pipette across bricks");
  auto last=sampleHistogram(step,{}, {1,1,1},0);
  check(last[0]==1 && last[1]==0,"pipette at maximum corner");
  step.color=true;
  bool rejected=false;
  try {sampleHistogram(step,{}, {0,0,0},0);} catch (const std::exception&) {rejected=true;}
  check(rejected,"pipette accepted direct color data");
}

static void testScene() {
  SceneSession scene;
  scene.metadata.extent={1,.5f,.25f};
  scene.metadata.longestMeters=2;
  scene.metadata.bytesPerVoxel=1;
  GSCInterpreter gsc;
  View view;
  std::ostringstream log;
  scene.registerCommands(gsc,view,log);
  gsc.command("checkangle",[](const GSCInterpreter::Args& args){
    check(std::abs(std::stof(args.at(0))-std::stof(args.at(1)))<.05f,"viewangle");
  });
  std::istringstream input(R"gsc(
    setsubbrickskipping false
    setsamplejitter true
    setnormalizeisosurfaceexport true
    setoversampling 1.5
    setscreenspaceerror .4
    set front viewangle 0 0 5
    checkangle $front 0
    addrotationy 90
    settranslation .1 -.2
    set back viewangle 1 0 0
    checkangle $back 180
    setparallelprojection true
    setfieldofview 63
    set side viewangle 0 0 1
    checkangle $side 90
    setmeasurement A length path p 0 0 0 q 1 0 0 r 1 1 0
    setmeasurement B area plane p 0 0 0 q 1 0 0 r 1 1 0 s 0 1 0 t .5 .5 0
    setmeasurement C volume box a 0 0 0 b 1 0 0 c 1 1 0 d 0 1 0 e 0 0 1 f 1 0 1 g 1 1 1 h 0 1 1
    addspheremarker front .5 .5 1 .01 1 0 0
    addstrokemarker line .005 1 0 0 0 0 0 1 1 1
    showboundingbox true
    setlodblending false
    clip .2 1 0 .4 .1 .9
    neweditstate before
    erasevolume .1 .2 .3 .01
    duplicateeditstate after
    restorevolume .1 .2 .3 .01
    selecteditstate before
    settransferfunctionjson 0 '[[0,0,0,0],[0,255,255,255]]'
    settransferfunctioncomponent 0 0 '[[0,0],[1,1]]'
    settransferfunction2d 0 '[{"shape":"rectangle","center":[0.5,0.5],"size":[1,1],"opacity":1},{"shape":"ellipse","subtract":true,"opacity":1}]'
  )gsc");
  gsc.execute(input);
  check(view.normalizeIsoSurfaceExport && !view.lodBlending && !view.subbrickSkipping && view.sampleJitter==SampleJitter::Hash && view.oversampling==1.5f &&
        view.screenSpaceError==.4f,"sampling controls");
  check(view.box && view.low[0]==.2f && view.high[1]==.4f && view.markers.size()==2,"scene commands");
  check(view.edits.size()==1 && view.edits[0].erase,"edit snapshots");
  auto diagonal=transferJSON(R"([{"shape":"rectangle","size":[1,1],"gradient":true,"gradientAngle":0.78539816,"color":[0,0,0],"endColor":[1,1,1]}])",true);
  check((diagonal[64*256+64]&255)==64,"diagonal TF2D gradient");
  check(view.tf[0].at(1)==0xffffffff && view.tf2d[0].at(128*256+128)>>24==0 &&
        view.tf2d[0].at(64*256+64)>>24==255,"transfer functions");
  std::vector<std::array<size_t,2>> edges;
  for (size_t i=0;i<3;++i)
    check(std::abs(measure(scene.metadata,view.measurements.at(i),edges)-(3.-i))<1e-8,"measurement geometry");
  check(edges.size()==12,"unexpected internal edges on cube");
  std::vector<uint8_t> pixels(view.width*view.height*4);
  drawOverlay(scene.metadata,view,pixels);
  check(std::count(pixels.begin(),pixels.end(),255)>100,"missing overlays");
}

#if !defined(__APPLE__) || defined(SERVER_MOLTENVK)
static void testRaycast(VulkanContext& device) {
  // Along the center ray at 90 degrees the LOD ratio rises from 1.7
  // to 2.13 at the second brick. Only the coarse level contains a hit.
  Volume levels{32,0,1,{1,1,1},1,{{64,64,64,0,8},{32,32,32,8,1}},
    std::vector<uint32_t>(9,255),[](uint32_t id,uint8_t* data,size_t n){
      std::fill_n(data,n,id==8?255:0);
    }};
  device.open(levels);
  View camera;
  camera.width=73;
  camera.height=37;
  camera.fov=90;
  auto hit=[&]{return device.render(camera)[(18*73+36)*4+3]==255;};
  check(hit() && device.pagingStats().lod==0 && device.pagingStats().maxLod==1,"perspective LOD transition");
  camera.parallel=true;
  // Ratio ~2.08: the blended scalar is above .1 but still below .95.
  check(hit() && device.pagingStats().lod==0 && device.pagingStats().maxLod==1,"missing blended LOD");
  camera.iso=.95f;
  check(!hit(),"expected interpolation before ISO classification");
  camera.lodBlending=false;
  check(hit() && device.pagingStats().lod==1,"orthographic LOD");
  camera.lodBlending=true;
  camera.fov=60;
  check(!camera.needsLODBlend(levels,.7f),"near camera selected dual pipeline");
  check(!hit() && device.pagingStats().maxLod==0,"orthographic FOV ignored");
  camera.lod=1;
  check(!camera.needsLODBlend(levels,1.f),"fixed LOD selected dual pipeline");
  check(hit(),"forced coarse LOD");
  camera.parallel=false;
  camera.lod=0;
  camera.fov=90;
  check(!hit(),"forced fine LOD");

  // A 16-bit box occupies the left half, with background above and below.
  Volume v{8, 0, 2, {1, 0.5f, 1}, 0.5f, {{8, 4, 8, 0, 1}}, {0x6000},
    [](uint32_t, uint8_t* out, size_t bytes) {
      std::fill_n(out, bytes, 0);
      for (size_t i = 0; i < bytes/2; ++i) if (i%8 < 4) out[2*i+1] = 0x60;
    }};
  device.open(std::move(v));
  View view;
  view.parallel = true;
  view.zoom = .95f*view.visibleHeight();
  view.width = 65;
  view.height = 63;
  view.iso = 0.6f;
  auto alpha = [&](const std::vector<uint8_t>& pixels, int x, int y) {
    return pixels.at((y*view.width + x)*4 + 3);
  };
  auto image = device.render(view);
  check(alpha(image, 16, 31) == 255 && !alpha(image, 48, 31) && !alpha(image, 16, 5),
        "16-bit threshold or aspect ratio");
  check(device.render(view) == image && device.pagingStats().uploads == 0, "warm frame reloaded");
  MeshInstance mesh;
  mesh.asset=std::make_shared<MeshAsset>(triangle());
  mesh.translation[2]=.6f;
  view.meshes={mesh};
  std::vector<Vec3> picks;
  auto withMesh=device.render(view,&picks);
  auto left=31*view.width+24, right=31*view.width+40;
  check(withMesh[left*4]>200 && withMesh[left*4+1]==0 && withMesh[right*4+3]==255,
        "mesh should cover the box and extend beyond it");
  check(std::isfinite(picks[left][0]) && std::isnan(picks[right][0]),"mesh interfered with volume picking");
  view.meshes[0].translation[2]=-.6f;
  auto behind=device.render(view);
  check(behind[left*4+1]==image[left*4+1] && behind[left*4+1]>0 && behind[right*4+3]==255,
        "volume did not occlude mesh");
  view.meshes[0].visible=false;
  check(device.render(view)==image,"invisible mesh rendered");
  view.meshes.clear();
  view.rotation = {0, 1, 0, 0};
  image = device.render(view);
  check(!alpha(image, 16, 31) && alpha(image, 48, 31) == 255, "rotation");
  view.iso = 0.9f;
  check(!alpha(device.render(view), 48, 31) && device.pagingStats().empty == 1, "changed threshold ignored");
  view.iso = 0.6f;
  check(device.render(view) == image && device.pagingStats().uploads == 0, "resident page not reactivated");
  view.edits={{{.25f,.25f,.5f},.65f,true,1}};
  check(!alpha(device.render(view),48,31),"brush did not erase");
  view.edits.push_back({{.25f,.25f,.5f},.65f,false,1});
  check(device.render(view)==image,"brush did not restore original");
  view.markers.push_back({"A","A",{1,0,0,1},{{.24f,.5f,.9f,.06f}},{}});
  check(device.render(view)==image,"marker behind opaque volume");
  view.markers[0].points[0][2]=0;
  std::vector<Vec3> hits;
  auto front=device.render(view,&hits);
  check(std::isnan(hits[0][0]) && hits[31*view.width+48][2]>.12f,
        "empty background or foreground marker produced a false volume hit");
  auto center=(31*view.width+48)*4;
  check(front[center]>front[center+1],"missing foreground marker");
  view.hideMarkers=true;
  view.low[0]=.6f;
  check(!alpha(device.render(view),48,31),"clip failed");
  view.low={};
  view.tf[0]={0,0xff0000ff};
  for (auto mode:{Mode::TF,Mode::LitTF,Mode::TF2D,Mode::LitTF2D}) {
    view.mode=mode;
    auto frame=device.render(view);
    check(alpha(frame,48,31)>0 && !alpha(frame,16,31),"TF render failed");
  }
  Volume color{4,0,4,{1,1,1},1,{{4,4,4,0,1}},{0},[](uint32_t,uint8_t* out,size_t n){
    for (size_t i=0;i<n;i+=4) {out[i]=out[i+2]=0;out[i+1]=255;out[i+3]=64;}
  }};
  color.channels=4;
  color.color=true;
  device.open(std::move(color));
  view.edits.clear();
  auto rgba=device.render(view);
  center=(31*view.width+40)*4;
  check(rgba[center]==0 && rgba[center+1]==255 && rgba[center+3]>=174 && rgba[center+3]<=176,"RGBA projection");

  // 16 x 64^3 pages along the central ray. The small cache holds only four.
  Volume stack{64,0,1,{1,1,1},1,{{64,64,1024,0,16}},std::vector<uint32_t>(16,255),
      [](uint32_t,uint8_t* data,size_t n){std::fill_n(data,n,255);}};
  view.mode=Mode::TF;
  view.tf[0]={0,0x010000ff};
  view.lod=0;
  view.adaptive=false;
  device.open(stack,8);
  auto full=device.render(view,&hits);
  auto firstHit=hits[center/4];
  // The earlier half turn puts the low-Z face towards the viewer.
  check(firstHit[2]>0 && firstHit[2]<.01f,"first TF contribution lost across misses");
  device.open(stack,1);
  check(device.render(view,&hits)==full && hits[center/4]==firstHit && device.pagingStats().evictions>0 && full[center+3]>245,
        "accumulator did not survive eviction");

  // A 30 degree turn about Y places the two middle vertical edges in front
  // of and behind the opaque cube at x=78 and x=122, respectively.
  Volume cube{8,0,1,{1,1,1},1,{{8,8,8,0,1}},{255},
    [](uint32_t,uint8_t* data,size_t n){std::fill_n(data,n,255);}};
  device.open(cube);
  view=View{};
  view.width=view.height=201;
  view.parallel=true;
  view.zoom=.8f*view.visibleHeight();
  view.rotation={0,.258819045f,0,.965925826f};
  view.hideMarkers=true;
  auto opaque=device.render(view);
  view.box=true;
  auto box=device.render(view);
  size_t nearEdge=(100*201+78)*4,farEdge=(100*201+122)*4;
  // With solid bars the pixel center is just inside the edge (up to .0015/.75 in linear RGB).
  check(box[nearEdge]<=7 && std::abs(int(box[nearEdge+1])-188)<=1 && box[nearEdge+2]==255,"front edge lost");
  check(std::equal(box.begin()+farEdge,box.begin()+farEdge+4,opaque.begin()+farEdge),
        "back edge visible through opaque volume");
  view.mode=Mode::TF;
  view.tf[0]={0,0x10000000};
  auto translucent=device.render(view);
  check(translucent[farEdge]>0 && translucent[farEdge]<255 && translucent[farEdge+3]==255,
        "back edge not attenuated by volume");
  view.tf[0]={0,0};
  auto clear=device.render(view);
  check(clear[farEdge]==255 && clear[farEdge+2]<=7,"back edge lost behind transparent volume");
  view=View{};
  view.width=view.height=129;
  view.parallel=true;
  view.zoom=.95f*view.visibleHeight();
  view.light.specular={0,0,0}; // Keep the white cube below saturation to see the measurement tint.
  view.measurements={{"A","area","square",{{.2f,.2f,.5f},{.8f,.2f,.5f},{.8f,.8f,.5f},{.2f,.8f,.5f}}}};
  view.width=view.height=641;
  static constexpr uint8_t noise[]={
#include "BlueNoise128.inc"
  };
  static_assert(sizeof(noise)==128*128);
  unsigned histogram[256]{};
  for (auto v:noise) ++histogram[v];
  for (auto n:histogram) check(n==64,"unbalanced screen-door ranks");
  // Inside the projected hull, away from edges, handles and the numeric label.
  auto checkTile=[&](unsigned threshold) {
    view.hideMeasurements=true;
    auto reference=device.render(view);
    view.hideMeasurements=false;
    auto image=device.render(view);
    unsigned written=0;
    for (unsigned y=352;y<480;++y) for (unsigned x=256;x<384;++x) {
      size_t p=(y*view.width+x)*4;
      bool same=std::equal(reference.begin()+p,reference.begin()+p+4,image.begin()+p);
      check(same==(noise[(y%128)*128+x%128]>=threshold),"wrong screen-door pixel");
      if (same) continue;
      check(image[p+3]==255,"screen-door sample was blended instead of opaque");
      ++written;
    }
    check(written==threshold*64,"incorrect screen-door coverage");
  };
  checkTile(0); // Completely hidden behind opaque voxels.
  view.high[2]=.4f;
  checkTile(88); // 34.375% of a 128x128 tile, in front of an ISO surface.
  auto labeled=device.capture(view,127,true);
  check(labeled.pixels==device.capture(view,127,true).pixels,"measurement preview readback changed");
  view.mode=Mode::TF;
  view.tf[0]={0,0x10000000};
  checkTile(88);
  view.tf[0]={0,0};
  checkTile(88); // Holes must also preserve the transparent background.
  view.measurements={{"B","volume","hull",{
    {.2f,.2f,.1f},{.8f,.2f,.1f},{.8f,.8f,.1f},{.2f,.8f,.1f},
    {.2f,.2f,.9f},{.8f,.2f,.9f},{.8f,.8f,.9f},{.2f,.8f,.9f}}}};
  checkTile(60); // 23.4375%, not two independently blended front and back faces.
}

static void testVisibility(VulkanContext& device) {
  Volume u32{8,0,4,{1,1,1},1,{{8,8,8,0,1}},{0x80000000u},[](uint32_t,uint8_t* data,size_t n){
    for (size_t i=0;i<n;++i) data[i]=i%4==3?128:0;
  }};
  device.open(u32);
  View v;
  v.width=v.height=65;
  v.parallel=true;
  const unsigned center=4*(32*65+32)+3;
  v.iso=.49f;
  check(device.render(v)[center]>0,"UInt32 sample below .49");
  v.iso=.51f;
  check(!device.render(v)[center],"UInt32 sample above .51");

  Volume dual{8,0,2,{1,1,1},1,{{8,8,8,0,1}},{255},[](uint32_t,uint8_t* data,size_t n){
    for (size_t i=0;i<n;++i) data[i]=(i%2)?32:255;
  }};
  dual.channels=2;
  dual.brickRanges={{255,255},{32,32}};
  dual.gradientBounds={0,0,0,0};
  device.open(dual);
  check(!device.render(v)[center] && device.pagingStats().empty==1,"ISO must include both channels");
  v.mode=Mode::TF2D;
  v.tf2d[0].assign(65536,0);
  v.tf2d[1].assign(65536,0);
  v.tf2d[1][200*256+32]=0xffffffff;
  check(!device.render(v)[center] && device.pagingStats().empty==1,"impossible gradient fetched");
  v.tf2d[1][32]=0xffffffff;
  check(device.render(v)[center] && !device.pagingStats().empty,"second-channel opacity ignored");
  v.mode=Mode::TF;
  v.epsilon=.2f;
  v.tf[0]={0}; v.tf[1]={0x10ffffff};
  check(!device.render(v)[center] && device.pagingStats().empty==1,"epsilon did not cull brick");
  v.tf[0]={0x40ff0000};
  auto withEpsilon=device.render(v);
  v.epsilon=0;
  check(withEpsilon[center] && withEpsilon==device.render(v),"epsilon discarded individual samples");
}

static void testBrickView(VulkanContext& device) {
  Volume volume{8,0,1,{1,1,1},1,{{16,16,16,0,8},{8,8,8,8,1}},
    std::vector<uint32_t>(9,255),[](uint32_t,uint8_t* data,size_t n){std::memset(data,255,n);}};
  device.open(volume);
  View v;
  check(v.sampleJitter==SampleJitter::BlueNoise,"expected blue noise by default");
  v.width=v.height=65;
  v.parallel=true;
  v.lod=0;
  v.bricks=true;
  auto probe=[&](int channel,int count) {
    auto image=device.render(v);
    auto p=image.data()+4*(32*65+32);
    check(!device.pagingStats().uploads && !device.pagingStats().evictions,"brick view paged data");
    check(std::abs(int(p[3])-25.5*count)<=1,"wrong brick traversal count");
    for (int c=0;c<3;++c) if (p[c]!=(c==channel?255:0)) {
      std::cerr<<"expected channel "<<channel<<", got "<<int(p[0])<<' '<<int(p[1])<<' '<<int(p[2])<<' '<<int(p[3])<<'\n';
      throw std::runtime_error("wrong brick classification");
    }
  };
  probe(2,1); // No fallback resident: one missing root.
  std::vector<Vec3> hits;
  device.render(v,&hits);
  check(!device.pagingStats().uploads && hits.size()==65*65 && std::isnan(hits[32*65+32][2]),
        "diagnostic capture generated volume hits");
  probe(2,1);
  v.missing=false;
  probe(-1,0);
  v.bricks=false;
  v.lod=1;
  device.render(v);
  v.lod=0;
  v.bricks=v.missing=true;
  probe(2,1); // Coarse fallback is still a miss at the requested level.
  v.bricks=false;
  device.render(v);
  v.bricks=true;
  // The opaque ISO hit terminates the ray in front of the second page.
  auto mixed=device.render(v);
  const auto center=4*(32*65+32);
  check(mixed[center]>180 && mixed[center+2]>180 && mixed[center+3]==51 &&
        !device.pagingStats().uploads,"expected one resident and one missing brick");
  v.bricks=false;
  v.mode=Mode::TF;
  v.tf[0]={0x010000ff};
  device.render(v);
  v.bricks=true;
  probe(0,2);
  v.resident=false;
  probe(-1,0);
  v.mode=Mode::TF;
  v.tf[0]={0};
  probe(1,1); // Empty siblings merge into a single empty subtree.
  v.empty=false;
  probe(-1,0);
  v.mode=Mode::Iso;
  v.resident=true;
  probe(0,2);
}

static void testLongTraversal(VulkanContext& device) {
  // The last page begins beyond t=0.9999. Only that page may be requested.
  constexpr uint32_t count=12001;
  for (bool reverse:{false,true}) {
    const uint32_t last=reverse?count-1:0;
    Volume volume{8,0,1,{1,1,1},1,{{8,8,8*count,0,count}},
      std::vector<uint32_t>(count,0),[last](uint32_t page,uint8_t* data,size_t n) {
        check(page==last,"long ray requested an empty brick");
        std::memset(data,255,n);
      }};
    volume.maxima[last]=255;
    device.open(volume,4);
    View v;
    v.width=v.height=3;
    v.lod=0;
    v.parallel=true;
    v.iso=.5f;
    if (reverse) v.rotation={0,1,0,0};
    auto image=device.render(v);
    check(image[4*4+3]==255 && device.pagingStats().uploads==1,
          "ray did not reach the last brick");
  }
}

static void testImaging(VulkanContext& device) {
  testLongTraversal(device);
  testBrickView(device);
  // First component fills the brick. Only the left quarter crosses the
  // isovalue in both components, including interpolation at the boundary.
  Volume dual{36,2,2,{1,1,1},1,{{32,32,32,0,1}},{255},[](uint32_t,uint8_t* data,size_t n) {
    for (size_t i=0;i<n/2;++i) {
      data[2*i]=255;
      data[2*i+1]=i%36<10?255:0;
    }
  }};
  dual.channels=2;
  device.open(dual);
  View v;
  v.width=128; v.height=96; v.parallel=true; v.zoom=v.visibleHeight();
  v.iso=.5f;
  auto reference=device.render(v);
  check(reference[4*(128*48+32)+3] && !reference[4*(128*48+64)+3],"multi-channel ISO");
  check(device.pagingStats().partialBricks==1,"missing mixed page");
  v.bricks=true;
  auto diagnostic=device.render(v);
  auto left=4*(128*48+32),right=4*(128*48+96);
  check(diagnostic[left]==255 && diagnostic[right+1]==255 && diagnostic[left+3]==102 &&
        diagnostic[right+3]==102,"expected four subbricks per ray on the mixed page");
  v.bricks=false;
  v.subbrickSkipping=false;
  check(reference==device.render(v),"skipping changed ISO result");
  v.subbrickSkipping=true;
  v.oversampling=1;
  v.sampleJitter=SampleJitter::BlueNoise;
  auto a=device.capture(v,64,true);
  check(a.width==64 && a.height==48 && a.pixels[3]==0,"preview dimensions");
  double fraction=-1;
  auto b=device.capture(v,64,true,&a,&fraction);
  check(fraction==0 && device.difference(a,b)==0,"identical captures differ");
  v.rotation={0,1,0,0};
  b=device.capture(v,64,true,&a,&fraction);
  check(fraction==1 && device.difference(b,a)==1,"preview changes or reference comparison");
  auto c=device.capture(v,256,false);
  check(c.width==128 && c.pixels[3]==255 && device.difference(c,a)==0,"background or upscaling");
  Preview dark{2,1,{0,0,0,255,0,0,0,255}},light{2,1,{15,0,0,255,16,0,0,255}};
  check(device.difference(dark,light)==.5,"preview color threshold");
}

// Logical 1024^3 R16 volume. Generate only requested 36^3 bricks, including
// two halo voxels. The analytic silhouette is independent of the cache.
static Volume sphere() {
  Volume v{36, 2, 2, {1,1,1}, 1, {{1024,1024,1024,0,32768}}, {}, {}};
  auto offset = [](uint32_t id, int shift) { return int((id >> shift) & 31)*32 - 512 - 2; };
  for (uint32_t id = 0; id < 32768; ++id) {
    int nearest2 = 0;
    for (int shift : {0,5,10}) {
      int d = std::max(0, std::abs(offset(id, shift)+18)-18);
      nearest2 += d*d;
    }
    v.maxima.push_back(nearest2 <= 384*384 ? 65535 : 0);
  }
  v.readBrick = [offset](uint32_t id, uint8_t* out, size_t) {
    auto squared = [](int v) { float c = v + 0.5f; return c*c; };
    for (int z = 0; z < 36; ++z) {
      float zz = squared(offset(id, 10)+z);
      for (int y = 0; y < 36; ++y) {
        float yz = zz + squared(offset(id, 5)+y);
        for (int x = 0; x < 36; ++x) {
          const uint8_t value = yz + squared(offset(id, 0)+x) < 384*384 ? 255 : 0;
          *out++ = value;
          *out++ = value;
        }
      }
    }
  };
  return v;
}

static void testResumedFrame(VulkanContext& device) {
  // Four translucent layers: the color and strongest hit must survive eviction.
  Volume layers{36,2,1,{1,1,1},1,{{128,128,128,0,64}},std::vector<uint32_t>(64,255),
    [](uint32_t id,uint8_t* data,size_t n){std::memset(data,32+56*(id/16),n);}};
  View v;
  v.width=127; v.height=113; v.parallel=true; v.zoom=v.visibleHeight();
  v.mode=Mode::TF;
  v.tf[0]={0x05ff0000,0x010000ff};
  v.sampleJitter=SampleJitter::BlueNoise;
  std::vector<Vec3> hits,actualHits;
  device.open(layers,4);
  const auto reference=device.render(v,&hits);
  const auto preview=device.capture(v,63,true);
  check(device.pagingStats().uploads==0,"reference needs a resident atlas");
  device.open(layers,1);
  auto actual=device.render(v,&actualHits);
  check(device.pagingStats().evictions>0 && device.pagingStats().passes>2,"no layer evictions");
  check(reference==actual && hits.size()==actualHits.size(),"resumed translucent image differs");
  const auto center=(v.width*v.height)/2;
  check(reference[4*center+3]>0 && reference[4*center+3]<255 && std::isfinite(hits[center][2]),
        "expected translucent center with a valid hit");
  for (size_t i=0;i<hits.size();++i) for (int c=0;c<3;++c)
    check(hits[i][c]==actualHits[i][c] || (std::isnan(hits[i][c]) && std::isnan(actualHits[i][c])),
          "resumed picking position differs");
  check(device.capture(v,63,true).pixels==preview.pixels,"paged preview differs");
  auto resized=v;
  resized.width=257; resized.height=193; resized.box=true; resized.tf[0]={0};
  device.render(resized);
  check(device.render(v)==reference,"stale pages or masks after changing buffer layout");
}

static void testPackedUpload(VulkanContext& device) {
  // 125 voxels leave a partial workgroup. Distinct 16-bit components
  // exercise both halves of a word and the second word of an RGBA voxel.
  View v;
  v.width=v.height=65;
  v.parallel=true;
  const size_t center=4*(32*65+32);
  Volume rg{5,0,4,{1,1,1},1,{{5,5,5,0,1}},{65535},[](uint32_t,uint8_t* data,size_t n){
    const uint16_t pixel[]={65535,16384};
    for (size_t i=0;i<n;i+=sizeof(pixel)) std::memcpy(data+i,pixel,sizeof(pixel));
  }};
  rg.channels=2;
  device.open(std::move(rg));
  v.iso=.24f;
  check(device.render(v)[center+3]>0,"RG16 second component below .24");
  v.iso=.26f;
  check(!device.render(v)[center+3],"RG16 second component above .26");

  Volume rgba{5,0,8,{1,1,1},1,{{5,5,5,0,1}},{65535},[](uint32_t,uint8_t* data,size_t n){
    const uint16_t pixel[]={0,16384,49151,65535};
    for (size_t i=0;i<n;i+=sizeof(pixel)) std::memcpy(data+i,pixel,sizeof(pixel));
  }};
  rgba.channels=4;
  rgba.color=true;
  device.open(std::move(rgba));
  v.mode=Mode::TF;
  const auto image=device.render(v);
  // The final framebuffer converts linear 0.25 and 0.75 to sRGB.
  check(!image[center] && image[center+1]==137 && image[center+2]==225 && image[center+3]==255,
        "RGBA16 upload changed channel values");
}

static void testLZ4Paging(VulkanContext& device) {
  // Odd page size, raw pages, a long literal run and overlapping matches.
  constexpr unsigned side=29, size=side*side*side, count=512;
  std::vector<uint8_t> raw(size,180), packed(lz4::compressBlockBound(size));
  uint32_t seed=1;
  for (int i=0;i<3500;i++) {
    seed=1664525u*seed+1013904223u;
    raw[i]=uint8_t(seed>>24);
  }
  packed.resize(lz4::compressBlock(raw.data(),size,packed.data(),packed.size()));
  check(!packed.empty() && packed.size()<size,"LZ4 test fixture");
  Volume volume{side,2,1,{1,.5f,1.f/32},1,{{800,400,25,0,count}},
                std::vector<uint32_t>(count,255),{}};
  volume.readBrick=[&](uint32_t,uint8_t* out,size_t n){std::memcpy(out,raw.data(),n);};
  View v;
  v.parallel=true;
  v.zoom=v.visibleHeight();
  v.width=v.height=160;
  v.mode=Mode::TF;
  v.tf[0]={0,0x24ffffff};
  device.open(volume,16);
  const auto reference=device.render(v);
  check(device.pagingStats().uploads==count,"incomplete LZ4 fixture");
  bool corrupt=false;
  volume.storedBlock=[&](uint32_t id)->Volume::Block {
    static const uint8_t bad[]={0,0,0}; // zero match distance
    if (corrupt) return {bad,sizeof(bad)};
    const auto& data=id%5?packed:raw;
    return {data.data(),data.size()};
  };
  device.open(volume,16);
  check(device.render(v)==reference,"mixed LZ4 upload differs");
  const auto decoded=device.pagingStats().gpuLz4Bricks;
  if (decoded) { // devices without writable storage images use CPU uploads
    check(decoded==count-(count+4)/5,"raw bricks counted as GPU LZ4");
    corrupt=true;
    device.open(volume,16);
    bool rejected=false;
    try { device.render(v); } catch (const std::runtime_error& e) {
      rejected=std::string(e.what()).find("LZ4")!=std::string::npos;
    }
    check(rejected,"invalid GPU LZ4 match accepted");
    corrupt=false;
    check(device.render(v)==reference,"bad LZ4 batch poisoned cache");
  }
  device.open(volume,1);
  check(device.render(v)==reference && !device.pagingStats().gpuLz4Bricks,"small LZ4 batch");
}

static void testPaging(VulkanContext& device) {
  testLZ4Paging(device);
  testPackedUpload(device);
  testResumedFrame(device);
  View view;
  view.iso = 0.5f;
  view.parallel = true;
  view.zoom = view.visibleHeight();
  view.lod = 0;
  view.width = view.height = 512;
  std::vector<uint8_t> reference;
  for (auto cache : {128u, 4u}) {
    device.open(sphere(), cache);
    auto start = std::chrono::steady_clock::now();
    auto image = device.render(view);
    auto elapsed = std::chrono::duration<double>(std::chrono::steady_clock::now()-start).count();
    auto stats = device.pagingStats();
    std::cout << "1024^3 R16, " << cache << " MiB: " << elapsed << " s, passes=" << stats.passes
              << ", capacity=" << stats.capacity << ", uploads=" << stats.uploads
              << ", evictions=" << stats.evictions << ", bytes=" << stats.uploadedBytes << '\n';
    check(stats.partialBricks>0, "no 16-bit subbrick classification");
    check(stats.uploads < 32768 && stats.empty > 0, "not demand paged");
    if (cache == 4) check(stats.evictions > 0 && stats.passes > 2, "no pressure on cache");
    for (int y = 0; y < 512; ++y) {
      for (int x = 0; x < 512; ++x) {
        auto alpha = (y*512+x)*4 + 3;
        const double radius = std::hypot(x-255.5, y-255.5);
        if (std::abs(radius-192)>1 && image[alpha]!=(radius<192?255:0))
          throw std::runtime_error("unexpected sphere alpha "+std::to_string(image[alpha])+
                                   " at "+std::to_string(x)+","+std::to_string(y)+
                                   " cache="+std::to_string(cache)+" red="+std::to_string(image[alpha-3])+
                                   " next="+std::to_string(image.at(alpha+4))+
                                   " right="+std::to_string(image[y*2048+2047]));
        if (!reference.empty()) check(image[alpha] == reference[alpha], "cache changed silhouette");
      }
    }
    reference = std::move(image);
  }
}
#endif

int main(int argc, char** argv) {
  try {
    // Same CLI as the server, for standalone GPU test machines without a server installation.
    if (argc==5 && std::string(argv[1])=="-d" &&
        (std::string(argv[3])=="--gsc" || std::string(argv[3])=="--gsc-agent")) {
      std::map<std::string,std::filesystem::path> catalog;
      for (const auto& entry:std::filesystem::directory_iterator(argv[2]))
        if (entry.path().extension()==".data")
          catalog[loadVolume(entry.path(),std::cerr).datasetID]=entry.path();
      const bool agent=std::string(argv[3])=="--gsc-agent";
      runGSC(argv[4],agent?std::cerr:std::cout,[&](const std::string& id){return catalog[id];},
             {},agent?stdioAnalysis:Analysis{});
      return 0;
    }
    testScripts();
    testASTC();
    testBrickDecoder();
    testPipette();
    testScene();
    testCameraAndDocuments();
    if (argc >= 2) {
#if defined(__APPLE__) && !defined(SERVER_MOLTENVK)
      try {
        runGSC(argv[1], std::cout);
        throw std::runtime_error("missing runtime error without MoltenVK");
      } catch (const std::runtime_error& e) {
        check(std::string(e.what()).find("Vulkan unavailable:") != std::string::npos, e.what());
      }
      std::cout << "Mac without MoltenVK: verified runtime diagnostic, no GPU test\n";
#else
      for (int i = 0; i < 2; ++i) runGSC(argv[1], std::cout);
      if (argc == 2) {
        VulkanContext device;
        testRaycast(device);
        testImaging(device);
        testVisibility(device);
        testPaging(device);
      }
      for (int i = 2; i < argc; ++i) {
        VulkanContext device(static_cast<uint32_t>(std::stoul(argv[i])));
        std::cout << "Testing device " << device.deviceIndex() << ": " << device.deviceName() << '\n';
        device.testOffscreen();
        testRaycast(device);
        testImaging(device);
        testVisibility(device);
        testPaging(device);
      }
#endif
    }
    std::cout << "Server renderer tests passed\n";
    return 0;
  } catch (const std::exception& e) {
    std::cerr << e.what() << '\n';
    return 1;
  }
}

/*
 Copyright (c) 2026 Computer Graphics and Visualization Group, University of Duisburg-Essen

 Permission is hereby granted, free of charge, to any person obtaining a copy of this
 software and associated documentation files (the "Software"), to deal in the Software
 without restriction, including without limitation the rights to use, copy, modify,
 merge, publish, distribute, sublicense, and/or sell copies of the Software, and to
 permit persons to whom the Software is furnished to do so, subject to the following
 conditions:

 The above copyright notice and this permission notice shall be included in all copies or
 substantial portions of the Software.

 THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED,
 INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A
 PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS
 BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR
 OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS
 IN THE SOFTWARE.
 */
