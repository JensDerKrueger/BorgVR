#include "Scene.h"
#include "BorgVRFormatConstants.h"
#include "GSCInterpreter.h"
#include "TransferReader.h"
#include "TransferMixer.h"
#include "BorgVRContentID.h"

#include <algorithm>
#include <cstring>
#include <fstream>
#include <iomanip>
#include <random>
#include <type_traits>

namespace server_renderer {
namespace document {
namespace fs=std::filesystem;
using Args=GSCInterpreter::Args;

static fs::path file(const std::string& name,const char* extension) {
  auto path=fs::u8path(name);
  if (!path.has_extension()) path+=extension;
  if (path.extension()!=extension || fs::is_symlink(path))
    throw std::runtime_error(std::string("expected regular ")+extension+" file: "+name);
  return path;
}

static std::string read(const fs::path& path,size_t limit) {
  auto size=fs::file_size(path);
  if (size>limit) throw std::runtime_error("file too large: "+path.u8string());
  std::string bytes(size,'\0');
  std::ifstream input(path,std::ios::binary);
  if (!input.read(bytes.data(),std::streamsize(size))) throw std::runtime_error("cannot read "+path.u8string());
  return bytes;
}

static void write(const fs::path& path,const std::string& data) {
  auto temp=path;
  temp+="."+uuid()+".tmp";
  try {
    std::ofstream out(temp,std::ios::binary);
    out.write(data.data(),std::streamsize(data.size()));
    out.close();
    if (!out) throw std::runtime_error("cannot write "+path.u8string());
    fs::rename(temp,path);
  } catch (...) {
    std::error_code ignored;
    fs::remove(temp,ignored);
    throw;
  }
}

// One allowlist for import and export. These are session preferences, not
// dataset state: never touch TFs, pose, edits or a running server's services.
struct Settings {
  View& view;
  bool jitter=view.sampleJitter!=SampleJitter::Off;
  bool blue=jitter?view.sampleJitter==SampleJitter::BlueNoise:view.blueNoiseWhenOff;
  int lod=view.lod?int(*view.lod):-1;
  std::string sampling="static";

  template<class Field> void fields(Field field) {
    field("screenSpaceError",view.screenSpaceError,.001f,100);
    field("oversampling",view.oversampling,View::minOversampling,View::maxOversampling);
    field("oversamplingMode",sampling);
    field("sampleJitter",jitter);
    field("blueNoiseJitter",blue);
    field("alphaEpsilon",view.epsilon);
    field("subbrickSkipping",view.subbrickSkipping);
    field("opacityAdaptiveSampling",view.adaptive);
    field("lodBlending",view.lodBlending);
    field("parallelProjection",view.parallel);
    field("screenFieldOfView",view.fov,10,120);
    field("showDatasetBoundingBox",view.box);
    field("normalizeIsoSurfaceExport",view.normalizeIsoSurfaceExport);
    field("renderBackgroundMode",view.backgroundMode);
    for (unsigned i=0;i<2;++i) {
      std::string key=i?"renderBackgroundSecondary":"renderBackgroundPrimary";
      field(key+"Red",view.background[i][0]);
      field(key+"Green",view.background[i][1]);
      field(key+"Blue",view.background[i][2]);
      field(key+"Alpha",view.backgroundAlpha[i]);
    }
    // Swift ignores these headless-only fields. Its showBrickVisualization
    // preference controls button visibility, not the diagnostic render mode.
    field("vulkanWidth",view.width,1,8192);
    field("vulkanHeight",view.height,1,8192);
    field("vulkanBrickLOD",lod,-1,4096);
    field("vulkanShowBricks",view.bricks);
    field("vulkanResidentBricks",view.resident);
    field("vulkanEmptyBricks",view.empty);
    field("vulkanMissingBricks",view.missing);
    field("vulkanHideObjects",view.hideMarkers);
    field("vulkanHideMeasurements",view.hideMeasurements);
    field("vulkanMeasurementLabels",view.measurementLabels);
  }

  std::string encode() {
    std::ostringstream out;
    out.imbue(std::locale::classic());
    out<<std::setprecision(9)<<std::boolalpha
       <<"{\n  \"format\": \"BorgVR Settings\",\n  \"formatVersion\": 1,\n"
         "  \"includesCredentials\": false,\n  \"settings\": {\n";
    // Swift's atlasSizeMB has a 128 MiB minimum.
    out<<"    \""<<(view.cacheMiB<128?"vulkanBrickCacheMiB":"atlasSizeMB")<<"\": "<<view.cacheMiB;
    fields([&](const std::string& key,const auto& value,float lo=0,float hi=1) {
      using T=std::decay_t<decltype(value)>;
      out<<",\n    \""<<key<<"\": ";
      if constexpr (std::is_same_v<T,std::string>) out<<std::quoted(value);
      else {
        if (!(value>=lo && value<=hi)) throw std::runtime_error("setting outside archive range: "+key);
        out<<value;
      }
    });
    return out.str()+"\n  }\n}\n";
  }

  void decode(const std::string& bytes) {
    Reader in(bytes);
    bool format=false, version=false, settings=false, cache=false;
    auto integer=[&](float lo,float hi) {
      auto n=in.number(lo,hi);
      check(n==std::floor(n));
      return int(n);
    };
    in.fields([&](const std::string& name){
      if (name=="format") format=in.word()=="BorgVR Settings";
      else if (name=="formatVersion") version=in.number()==1;
      else if (name=="includesCredentials") in.boolean();
      else if (name=="settings") {
        settings=true;
        in.fields([&](const std::string& key){
          if (key=="atlasSizeMB" || key=="vulkanBrickCacheMiB") {
            check(!cache);
            cache=true;
            view.cacheMiB=key=="atlasSizeMB"?std::min(4096,integer(128,1000000)):integer(1,4096);
            return;
          }
          bool found=false;
          fields([&](const std::string& field,auto& value,float lo=0,float hi=1){
            if (field!=key) return;
            found=true;
            using T=std::decay_t<decltype(value)>;
            if constexpr (std::is_same_v<T,bool>) value=in.boolean();
            else if constexpr (std::is_same_v<T,std::string>) value=in.word();
            else if constexpr (std::is_integral_v<T>) value=integer(lo,hi);
            else value=in.number(lo,hi);
          });
          if (!found) in.skipValue();
        },true);
      } else in.skipValue();
    });
    in.finish();
    check(format && version && settings);
    check(sampling=="static" || sampling=="dynamic");
    const auto& mode=view.backgroundMode;
    check(mode=="system" || mode=="solid" || mode=="gradient" || mode=="passthrough");
    view.sampleJitter=!jitter?SampleJitter::Off:blue?SampleJitter::BlueNoise:SampleJitter::Hash;
    view.blueNoiseWhenOff=blue;
    if (lod<0) view.lod.reset(); else view.lod=uint32_t(lod);
  }
};

static std::string uuidText(const std::string& bytes) {
  std::ostringstream result;
  result<<std::hex<<std::uppercase<<std::setfill('0');
  for (int i=0;i<16;++i) {
    if (i==4 || i==6 || i==8 || i==10) result<<'-';
    result<<std::setw(2)<<unsigned(uint8_t(bytes[i]));
  }
  return result.str();
}

static std::string uuidBytes(const std::string& text) {
  check(text.size()==36);
  auto digit=[](char c) {
    if (c>='0' && c<='9') return c-'0';
    if (c>='a' && c<='f') return c-'a'+10;
    check(c>='A' && c<='F');
    return c-'A'+10;
  };
  std::string result;
  for (size_t i=0;i<36;i+=2) {
    if (i==8 || i==13 || i==18 || i==23) {check(text[i]=='-');++i;}
    result+=char(16*digit(text[i])+digit(text[i+1]));
  }
  return result;
}

std::string uuid(const std::string& existing) {
  if (!existing.empty()) return uuidText(uuidBytes(existing));
  static thread_local std::mt19937 generator(std::random_device{}());
  std::string bytes(16,'\0');
  for (auto& b:bytes) b=char(generator()&255);
  bytes[6]=char((bytes[6]&15)|64);
  bytes[8]=char((bytes[8]&63)|128);
  return uuidText(bytes);
}

// MarkerDataReader/Writer: little-endian integers and IEEE floats, packed
// vectors (no SIMD padding), UUIDs in canonical byte order.
struct Input {
  const std::string& bytes;
  size_t cursor=0;
  std::string take(size_t n) {
    check(n<=bytes.size()-cursor);
    cursor+=n;
    return bytes.substr(cursor-n,n);
  }
  uint32_t integer(unsigned width=4) {
    check(width<=bytes.size()-cursor);
    uint32_t value=0;
    for (unsigned i=0;i<width;++i) value|=uint32_t(uint8_t(bytes[cursor++]))<<(8*i);
    return value;
  }
  float scalar() {
    auto bits=integer();
    float f;
    std::memcpy(&f,&bits,4);
    check(std::isfinite(f));
    return f;
  }
  template<size_t N> std::array<float,N> vec() {
    std::array<float,N> v;
    for (auto& f:v) f=scalar();
    return v;
  }
  void finish() const { check(cursor==bytes.size()); }
};

struct Output {
  std::string bytes;
  void integer(uint32_t value,unsigned width=4) {
    for (unsigned i=0;i<width;++i) bytes+=char(value>>(8*i));
  }
  void scalar(float f) {
    check(std::isfinite(f));
    uint32_t bits;
    std::memcpy(&bits,&f,4);
    integer(bits);
  }
  template<size_t N> void vec(const std::array<float,N>& value) {
    for (auto f:value) scalar(f);
  }
};

static const std::string alphabet="ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
std::string base64(const std::string& bytes) {
  std::string result;
  unsigned bits=0,n=0;
  for (uint8_t b:bytes) {
    bits=(bits<<8)|b;
    n+=8;
    while (n>=6) {n-=6;result+=alphabet[(bits>>n)&63];}
  }
  if (n) result+=alphabet[(bits<<(6-n))&63];
  while (result.size()%4) result+='=';
  return result;
}
std::string decode64(const std::string& text) {
  check(text.size()%4==0);
  unsigned bits=0,n=0;
  std::string bytes;
  for (auto c:text) {
    if (c=='=') break;
    auto digit=alphabet.find(c);
    check(digit!=std::string::npos);
    bits=(bits<<6)|unsigned(digit);
    n+=6;
    if (n>=8) {n-=8;bytes+=char(bits>>n);}
  }
  check(base64(bytes)==text);
  return bytes;
}

static void readView(View& v,const Volume& volume,const std::string& bytes) {
  Input in{bytes};
  check(in.take(8)=="BVRSTATE" && in.integer(2)==1);
  auto flags=in.integer(2);
  check(flags<=3);
  if (in.take(16)!=uuidBytes(volume.datasetID)) throw std::runtime_error("view belongs to another dataset");
  auto mode=in.integer();
  check(mode<=4);
  v.mode=Mode(mode);
  v.iso=in.scalar();
  check(v.iso>=0 && v.iso<=1);
  v.low=in.vec<3>(); v.high=in.vec<3>();
  for (unsigned i=0;i<3;++i) check(0<=v.low[i] && v.low[i]<=v.high[i] && v.high[i]<=1);
  v.light.direction=in.vec<3>();
  auto norm=[](const auto& a) {
    double n=0;
    for (auto f:a) n+=double(f)*f;
    check(n>1e-6);
    return std::sqrt(n);
  };
  norm(v.light.direction);
  v.light.ambient=in.vec<3>(); v.light.diffuse=in.vec<3>(); v.light.specular=in.vec<3>();
  if (flags&1) {
    v.rotation=in.vec<4>();
    const double length=norm(v.rotation);
    for (auto& f:v.rotation) f=float(f/length);
    v.zoom=in.scalar();
    check(v.zoom>0);
    v.translation={in.scalar(),in.scalar(),0};
  }
  v.spatialView.reset();
  if (flags&2) {
    auto a=in.vec<16>();
    auto det=a[0]*(a[5]*a[10]-a[6]*a[9])-a[4]*(a[1]*a[10]-a[2]*a[9])+a[8]*(a[1]*a[6]-a[2]*a[5]);
    check(std::isfinite(det) && std::abs(det)>1e-8 && std::abs(a[3])<.0001 && std::abs(a[7])<.0001 &&
          std::abs(a[11])<.0001 && std::abs(a[15]-1)<.0001);
    v.spatialView=a;
  }
  in.finish();
}
static std::string encodeView(const View& v,const Volume& volume) {
  Output o{"BVRSTATE"};
  o.integer(1,2);
  o.integer(v.spatialView?3:1,2);
  o.bytes+=uuidBytes(volume.datasetID);
  o.integer(uint32_t(v.mode));
  o.scalar(v.iso); o.vec(v.low); o.vec(v.high);
  o.vec(v.light.direction); o.vec(v.light.ambient); o.vec(v.light.diffuse); o.vec(v.light.specular);
  o.vec(v.rotation); o.scalar(v.zoom); o.scalar(v.translation[0]); o.scalar(v.translation[1]);
  if (v.spatialView) o.vec(*v.spatialView);
  return o.bytes;
}

static void readBackground(Reader& reader,View& v) {
  unsigned fields=0;
  reader.fields([&](const std::string& field){
    if (field=="mode") {
      v.backgroundMode=reader.word();
      check(v.backgroundMode=="gradient" || v.backgroundMode=="solid" ||
            v.backgroundMode=="system" || v.backgroundMode=="passthrough");
    } else {
      check(field=="primary" || field=="secondary");
      auto c=reader.vec<4>();
      unsigned i=field=="primary"?0:1;
      std::copy_n(c.begin(),3,v.background[i].begin());
      v.backgroundAlpha[i]=c[3];
    }
    ++fields;
  });
  check(fields==3);
}

static void loadState(View& v,const Volume& volume,const std::string& text) {
  Reader reader(text);
  unsigned count=volume.color?0:volume.channels;
  bool format=false,version=false,view=false,background=false,functions=false;
  reader.fields([&](const std::string& key) {
    if (key=="format") format=reader.word()=="borgvr.visualization";
    else if (key=="version") version=reader.number()==1;
    else if (key=="viewState") {
      auto data=reader.word();
      check(data.size()<=5464);
      readView(v,volume,decode64(data));
      view=true;
    } else if (key=="fieldOfViewDegrees") v.fov=reader.number(10,120);
    else if (key=="parallelProjection") v.parallel=reader.boolean();
    else if (key=="background") {
      readBackground(reader,v);
      background=true;
    } else if (key=="transferFunctions") {
      std::set<unsigned> seen;
      reader.list(count,[&]{
        unsigned channel=count;
        std::vector<uint32_t> samples;
        reader.fields([&](const std::string& field){
          if (field=="channel") {
            float n=reader.number(0,3);
            check(n==std::floor(n));
            channel=unsigned(n);
          } else {
            check(field=="samples");
            reader.list(65536,[&]{samples.push_back(pack(reader.sample()));});
          }
        });
        check(channel<count && seen.insert(channel).second && !samples.empty());
        v.tf[channel]=std::move(samples);
        v.mixers[channel].reset();
        v.tfDescriptions[channel].clear();
      });
      functions=seen.size()==count;
    } else if (key=="transferFunctions2D") {
      unsigned c=0;
      reader.list(count,[&]{
        v.tf2d[c]=readPrimitives(reader,v.primitives[c]);
        ++c;
      });
      check(c==count);
    } else check(false);
  });
  reader.finish();
  check(format && version && view && background && functions);
}

static const std::string& primitives(View& v,unsigned channel) {
  auto& json=v.primitives[channel];
  if (json.empty()) {
    // Same editable rectangle as TransferFunction2D.initial.
    transferJSON(R"([{"shape":"rectangle","center":[0.56,0.5],"size":[0.84,1],"color":[0.12,0.12,0.12],"endColor":[1,1,1],"gradient":true,"opacity":0.35,"softness":0}])",true,&json);
  }
  return json;
}
static std::string backgroundText(const View& v) {
  std::ostringstream out;
  out.imbue(std::locale::classic());
  out<<std::setprecision(9)<<"{\"mode\":\""<<v.backgroundMode<<"\"";
  for (unsigned i=0;i<2;++i) {
    out<<(i?",\"secondary\":[":",\"primary\":[");
    for (auto f:v.background[i]) out<<f<<',';
    out<<v.backgroundAlpha[i]<<']';
  }
  return out.str()+"}";
}

std::string saveState(View& v,const Volume& volume) {
  std::ostringstream out;
  out.imbue(std::locale::classic());
  out<<std::setprecision(9)<<std::boolalpha;
  out<<"{\"format\":\"borgvr.visualization\",\"version\":1,\"viewState\":\""<<base64(encodeView(v,volume))
     <<"\",\"fieldOfViewDegrees\":"<<v.fov<<",\"parallelProjection\":"<<v.parallel
     <<",\"background\":"<<backgroundText(v)<<",\"transferFunctions\":[";
  unsigned count=volume.color?0:volume.channels;
  for (unsigned c=0;c<count;++c) {
    if (c) out<<',';
    out<<"{\"channel\":"<<c<<",\"samples\":[";
    const auto& data=v.tf[c];
    auto fallback=data.empty()?defaultTransfer(false):std::vector<uint32_t>{};
    bool first=true;
    for (uint32_t color:data.empty()?fallback:data) {
      out<<(first?"[":",[")<<(color&255)<<','<<((color>>8)&255)<<','<<((color>>16)&255)<<','<<(color>>24)<<']';
      first=false;
    }
    out<<"]}";
  }
  out<<"],\"transferFunctions2D\":[";
  for (unsigned c=0;c<count;++c) out<<(c?",":"")<<primitives(v,c);
  out<<"]}";
  check(out.tellp()<=16000000);
  return out.str();
}

static std::string transferDocument(View& v,unsigned channel) {
  const auto& json=primitives(v,channel);
  const char* version=json.find("\"curve\"")==std::string::npos?"1":"2";
  return std::string("{\"version\":")+version+",\"primitives\":"+json+"}";
}

static std::string rgbaBytes(const std::vector<uint32_t>& table) {
  Output bytes{};
  for (auto sample:table) bytes.integer(sample);
  return std::move(bytes.bytes);
}

static std::string rgbaID(const std::vector<uint32_t>& table) {
  auto bytes=rgbaBytes(table);
  return md5Hex(reinterpret_cast<const uint8_t*>(bytes.data()),bytes.size());
}

// Sidecars are optional. A stale recipe must never override the flat .tf1d.
static std::shared_ptr<const TransferMix> readMixer(const fs::path& path,const std::vector<uint32_t>& samples) {
  try {
    if (fs::is_symlink(path) || !fs::is_regular_file(path)) return {};
    auto mix=std::make_shared<TransferMix>();
    Reader in(read(path,4194304));
    std::string id,original;
    bool version=false,include=false;
    in.fields([&](const std::string& field){
      if (field=="version") version=in.number(1,1)==1;
      else if (field=="rgbaID") id=in.word();
      else if (field=="originalRGBA") original=decode64(in.word());
      else if (field=="includeOriginal") { mix->includeOriginal=in.boolean(); include=true; }
      else if (field=="bands") mix->readBands(in,true);
      else check(false);
    });
    in.finish();
    check(version && include && !mix->bands.empty() && original.size()==4*samples.size() && id==rgbaID(samples));
    Input data{original};
    for (size_t i=0;i<samples.size();++i) mix->original.push_back(data.integer());
    return mix;
  } catch (const std::exception&) { return {}; }
}

static void transfer(View& v,const Volume& volume,const Args& args,bool save) {
  check(args.size()==1 || args.size()==2);
  unsigned c=0;
  if (args.size()==2) {
    check(args[0].size()==1 && args[0][0]>='0' && args[0][0]<='3');
    c=unsigned(args[0][0]-'0');
  }
  check(!volume.color && c<volume.channels);
  const auto& name=args.back();
  if (fs::u8path(name).extension()==".tf2d") {
    auto path=file(name,".tf2d");
    if (save) write(path,transferDocument(v,c));
    else v.tf2d[c]=transferJSON(read(path,1048576),true,&v.primitives[c]);
    return;
  }
  auto path=file(name,".tf1d");
  auto sidecar=path;
  sidecar+=".mixer.json";
  if (save) {
    Output out{"BTF1"};
    const auto& desc=v.tfDescriptions[c];
    auto fallback=v.tf[c].empty()?defaultTransfer(false):std::vector<uint32_t>{};
    const auto& samples=v.tf[c].empty()?fallback:v.tf[c];
    check(desc.size()<=65536 && !samples.empty() && samples.size()<=65536);
    out.integer(2);
    out.integer(uint32_t(desc.size()));
    out.integer(uint32_t(samples.size()));
    out.bytes+=desc;
    for (auto sample:samples) out.integer(sample);
    check(!fs::is_symlink(sidecar));
    write(path,out.bytes);
    if (const auto& mix=v.mixers[c]) {
      auto json=mix->settings(true);
      json.pop_back();
      json+=",\"version\":1,\"rgbaID\":\""+rgbaID(samples)+"\",\"originalRGBA\":\""+base64(rgbaBytes(mix->original))+"\"}";
      write(sidecar,json);
    } else if (fs::is_regular_file(sidecar)) fs::remove(sidecar);
  } else {
    auto bytes=read(path,16+65536*5);
    Input in{bytes};
    uint32_t length=0;
    if (bytes.compare(0,4,"BTF1")==0) {
      in.take(4);
      check(in.integer()==2);
      length=in.integer();
    }
    auto count=in.integer();
    check(length<=65536 && count>0 && count<=65536);
    auto desc=in.take(length);
    std::vector<uint32_t> samples(count);
    for (auto& sample:samples) sample=in.integer();
    in.finish();
    v.tf[c]=std::move(samples);
    v.mixers[c]=readMixer(sidecar,v.tf[c]);
    v.tfDescriptions[c]=std::move(desc);
  }
}

static std::shared_ptr<MeshAsset> readMesh(const fs::path& path,const std::string& id) {
  using namespace BorgVRFormat;
  auto bytes=read(file(path.u8string(),".mesh"),kMaximumMeshFileBytes);
  Input in{bytes};
  check(in.take(8)=="BVRMESH1" && in.integer(2)==kMeshVersion && !in.integer(2));
  auto asset=std::make_shared<MeshAsset>();
  asset->id=uuidText(in.take(16));
  if (asset->id!=id) throw std::runtime_error("mesh UUID mismatch: "+path.u8string());
  auto name=in.integer(2),description=in.integer(2);
  check(name<=kMaximumMeshNameBytes && description<=kMaximumMeshDescriptionBytes);
  asset->name=in.take(name);
  asset->description=in.take(description);
  asset->baseColor=in.vec<3>();
  asset->low=in.vec<3>();
  asset->high=in.vec<3>();
  auto vertices=in.integer(),indices=in.integer(),encoding=in.integer(1);
  check(!in.integer(1) && !in.integer(2));
  auto length=in.integer();
  check(vertices>0 && vertices<=10000000 && indices>0 && indices<=30000000 && indices%3==0 &&
        encoding<=2 && (encoding==0)==(length==0) && length<=256*1024*1024 &&
        bytes.size()-in.cursor==44ull*vertices+4ull*indices+length);
  asset->vertices.resize(vertices);
  for (auto& vertex:asset->vertices)
    vertex={in.vec<3>(),in.vec<3>(),in.vec<2>(),in.vec<3>()};
  asset->indices.resize(indices);
  for (auto& i:asset->indices) { i=in.integer();check(i<vertices); }
  if (encoding) asset->texture=decodeMeshTexture(encoding,in.take(length));
  in.finish();
  return asset;
}

static constexpr size_t maxMeasurementPoints=1000000;
static constexpr size_t maxMeasurementNameBytes=512;
static constexpr const char* measurementKinds[]={"length","area","volume"};

static void validateMeasurementPoint(Vec3 p) {
  for (auto v:p) check(v>=-8 && v<=8);
}

static std::string saveMeasurements(View& view,const Volume& volume) {
  using namespace BorgVRFormat;
  Output out{"BVRMEASR"};
  out.integer(kMeasurementVersion,2);out.integer(0,2);
  out.bytes+=uuidBytes(volume.datasetID);
  check(view.measurements.size()<=kMaximumMeasurementCount);
  out.integer(uint32_t(view.measurements.size()));
  std::set<std::string> ids,points;
  for (auto& m:view.measurements) {
    auto kind=std::find(std::begin(measurementKinds),std::end(measurementKinds),m.kind);
    check(kind!=std::end(measurementKinds) && m.name.size()<=maxMeasurementNameBytes);
    check(!m.points.empty() && m.points.size()<=maxMeasurementPoints-points.size());
    if (m.uuid.empty()) m.uuid=uuid(m.id.size()==36?m.id:"");
    check(ids.insert(m.uuid).second);
    out.bytes+=uuidBytes(m.uuid);
    out.integer(uint32_t(kind-measurementKinds)+1); // UInt8 kind + three reserved bytes
    out.integer(uint32_t(m.name.size()),2);out.bytes+=m.name;
    out.integer(uint32_t(m.points.size()));
    if (m.pointIDs.empty()) for (size_t i=0;i<m.points.size();++i) m.pointIDs.push_back(uuid());
    check(m.pointIDs.size()==m.points.size());
    for (size_t i=0;i<m.points.size();++i) {
      check(points.insert(m.pointIDs[i]).second);
      validateMeasurementPoint(m.points[i]);
      out.bytes+=uuidBytes(m.pointIDs[i]);out.vec(m.points[i]);
    }
    check(out.bytes.size()<=kMaximumMeasurementFileBytes);
  }
  return out.bytes;
}

static void loadMeasurements(View& v,const Volume& volume,const std::string& bytes,bool replace,std::ostream& log) {
  using namespace BorgVRFormat;
  Input in{bytes};
  check(in.take(8)=="BVRMEASR" && in.integer(2)==kMeasurementVersion);
  in.integer(2);
  if (in.take(16)!=uuidBytes(volume.datasetID)) log<<"Warning: measurements belong to a different dataset\n";
  auto count=in.integer();
  auto result=replace?std::vector<Measurement>{}:v.measurements;
  check(result.size()+count<=kMaximumMeasurementCount);
  std::set<std::string> ids,points,fileIDs,filePoints;
  size_t total=0;
  for (auto& m:result) {
    ids.insert(m.uuid);
    points.insert(m.pointIDs.begin(),m.pointIDs.end());
    total+=m.points.size();
  }
  auto nextID=[&](auto& existing,auto& incoming) {
    auto id=uuidText(in.take(16));
    check(incoming.insert(id).second); // duplicates within the file are invalid
    while (!existing.insert(id).second) id=uuid();
    return id;
  };
  for (unsigned i=0;i<count;++i) {
    Measurement m;
    m.id=m.uuid=nextID(ids,fileIDs);
    auto kind=in.integer(1);in.take(3);
    check(kind>=1 && kind<=3);
    m.kind=measurementKinds[kind-1];
    auto length=in.integer(2);
    check(length<=maxMeasurementNameBytes);
    m.name=in.take(length);
    auto n=in.integer();
    check(total+n<=maxMeasurementPoints);
    total+=n;
    for (unsigned j=0;j<n;++j) {
      m.pointIDs.push_back(nextID(points,filePoints));
      auto p=in.vec<3>();
      validateMeasurementPoint(p);
      m.points.push_back(p);
    }
    if (n) result.push_back(std::move(m));
  }
  in.finish();
  v.measurements=std::move(result);
}

static std::string saveMarkers(View& v,const Volume& volume) {
  Output o{"BVRMARKR"};
  o.integer(4,2); o.integer(0,2);
  o.bytes+=uuidBytes(volume.datasetID);
  check(v.markers.size()<=100000);
  o.integer(uint32_t(v.markers.size()));
  size_t total=0;
  for (auto& m:v.markers) {
    check(m.name.size()<=512 && !m.points.empty() && (m.stroke || m.points.size()==1));
    total+=m.points.size();
    check(total<=1000000);
    o.integer(m.stroke?2:1,1);
    o.integer(m.origin?1:0,1);
    o.integer(0,2);
    if (m.uuid.empty()) m.uuid=uuid();
    o.bytes+=uuidBytes(m.uuid);
    o.integer(uint32_t(m.name.size()),2);
    o.bytes+=m.name;
    o.vec(m.color);
    o.integer(uint32_t(m.points.size()));
    for (const auto& p:m.points) o.vec(p);
    if (!m.stroke) {
      auto p=m.points.front();
      o.vec(m.origin.value_or(m.hiddenOrigin.value_or(Vec3{p[0],p[1],p[2]})));
    }
  }
  check(v.meshes.size()<=100000);
  o.integer(uint32_t(v.meshes.size()));
  auto text=[&](const std::string& value,size_t limit) {
    check(value.size()<=limit);
    o.integer(uint32_t(value.size()),2);
    o.bytes+=value;
  };
  for (const auto& m:v.meshes) {
    const auto& a=*m.asset;
    o.bytes+=uuidBytes(m.id);
    o.bytes+=uuidBytes(a.id);
    text(m.name,BorgVRFormat::kMaximumMeshNameBytes);
    text(a.name,BorgVRFormat::kMaximumMeshNameBytes);
    text(a.description,BorgVRFormat::kMaximumMeshDescriptionBytes);
    o.vec(a.low);o.vec(a.high);
    o.vec(m.translation);o.vec(m.rotation);o.vec(m.scale);
    o.integer(m.visible?1:0);
    check(o.bytes.size()<=BorgVRFormat::kMaximumMarkerFileBytes);
  }
  check(o.bytes.size()<=64*1024*1024);
  return o.bytes;
}

static void loadMarkers(View& v,SceneSession& scene,const std::string& bytes,bool replace,std::ostream& log) {
  Input in{bytes};
  check(in.take(8)=="BVRMARKR" && in.integer(2)==4 && in.integer(2)==0);
  if (in.take(16)!=uuidBytes(scene.metadata.datasetID)) log<<"Warning: markers belong to a different dataset\n";
  auto count=in.integer();
  auto markers=replace?std::vector<Marker>{}:v.markers;
  check(count+markers.size()<=100000);
  std::set<std::string> ids;
  auto meshes=replace?std::vector<MeshInstance>{}:v.meshes;
  for (const auto& m:meshes) ids.insert(m.id);
  size_t total=0;
  for (auto& m:markers) {
    ids.insert(m.uuid);
    total+=m.points.size();
  }
  for (unsigned i=0;i<count;++i) {
    auto kind=in.integer(1),direction=in.integer(1);
    check((kind==1 || kind==2) && direction<=(kind==1?1u:0u) && in.integer(2)==0);
    Marker m{};
    m.stroke=kind==2;
    m.uuid=uuidText(in.take(16));
    while (!ids.insert(m.uuid).second) m.uuid=uuid();
    m.id=m.uuid;
    auto length=in.integer(2);
    check(length<=512);
    m.name=in.take(length);
    m.color=in.vec<4>();
    for (auto f:m.color) check(f>=0 && f<=1);
    auto points=in.integer();
    check(points>0 && (m.stroke || points==1) && points<=1000000 && (total+=points)<=1000000);
    for (unsigned j=0;j<points;++j) {
      auto p=in.vec<4>();
      check(p[3]>0);
      m.points.push_back(p);
    }
    if (!m.stroke) (direction?m.origin:m.hiddenOrigin)=in.vec<3>();
    markers.push_back(std::move(m));
  }
  auto meshCount=in.integer();
  check(meshCount<=100000-meshes.size());
  auto text=[&](size_t limit) {
    auto n=in.integer(2);check(n<=limit);
    return in.take(n);
  };
  for (unsigned i=0;i<meshCount;++i) {
    MeshInstance m;
    m.id=uuidText(in.take(16));
    while (!ids.insert(m.id).second) m.id=uuid();
    auto asset=uuidText(in.take(16));
    m.name=text(BorgVRFormat::kMaximumMeshNameBytes);
    // The catalog owns the authoritative asset name, description and bounds.
    text(BorgVRFormat::kMaximumMeshNameBytes);
    text(BorgVRFormat::kMaximumMeshDescriptionBytes);
    in.vec<3>();in.vec<3>();
    m.translation=in.vec<3>();m.rotation=in.vec<4>();m.scale=in.vec<3>();
    m.visible=(in.integer()&1)!=0;
    m.normalize(true);
    m.asset=scene.mesh(asset);
    meshes.push_back(std::move(m));
  }
  in.finish();
  v.markers=std::move(markers);
  v.meshes=std::move(meshes);
}
} // namespace document

void MeshInstance::normalize(bool fromDocument) {
  double n=0;
  for (float x:rotation) n+=double(x)*x;
  if (n<=1e-6) {
    document::check(fromDocument);
    rotation={0,0,0,1};
  } else for (auto& x:rotation) x=float(x/std::sqrt(n));
  for (auto& x:scale) {
    document::check(fromDocument || x>0);
    x=std::clamp(std::abs(x),1e-6f,1e6f);
  }
}

std::shared_ptr<const MeshAsset> SceneSession::mesh(const std::string& id) {
  if (auto asset=meshes[id].lock()) return asset;
  if (!meshLookup) throw std::runtime_error("no mesh catalog");
  auto asset=document::readMesh(meshLookup(id),id);
  meshes[id]=asset;
  return asset;
}

void SceneSession::registerDocuments(GSCInterpreter& gsc,View& v,std::ostream& log) {
  using namespace document;
  auto opened=[this] {
    if (metadata.datasetID.empty()) throw std::runtime_error("open a dataset first");
  };
  auto channel=[this,opened](const Args& a) {
    opened();
    check(!metadata.color && !a.empty() && a[0].size()==1 && a[0][0]>='0' && a[0][0]<'0'+int(metadata.channels));
    return unsigned(a[0][0]-'0');
  };
  gsc.value("gettransferfunction",[&v,channel](const Args& a) {
    check(a.size()==1 || (a.size()==2 && (a[1]=="true" || a[1]=="false" || a[1]=="0" || a[1]=="1")));
    auto c=channel(a);
    bool original=a.size()==2 && (a[1]=="true" || a[1]=="1");
    const auto& data=original && v.mixers[c]?v.mixers[c]->original:v.tf[c];
    return base64(rgbaBytes(data.empty()?defaultTransfer(false):data));
  });
  gsc.command("settransferfunction",[&v,channel](const Args& a) {
    check(a.size()==2 && a[1].size()<=349528);
    auto c=channel(a);
    auto data=decode64(a[1]);
    check(!data.empty() && data.size()%4==0 && data.size()<=65536*4);
    Input in{data};
    std::vector<uint32_t> samples(data.size()/4);
    for (auto& sample:samples) sample=in.integer();
    v.tf[c]=std::move(samples);
    v.mixers[c].reset();
    v.tfDescriptions[c].clear();
  });
  gsc.value("gettransferfunctionmixer",[&v,channel](const Args& a) {
    check(a.size()==1);
    auto& mix=v.mixers[channel(a)];
    return mix?mix->settings():TransferMix{}.settings();
  });
  gsc.command("settransferfunctionmixer",[&v,channel](const Args& a) {
    check(a.size()==2);
    setMixer(v,channel(a),a[1]);
  });
  gsc.value("gettransferfunction2d",[&v,channel](const Args& a) {
    check(a.size()==1);
    return transferDocument(v,channel(a));
  });
  gsc.value("getbackground",[&v](const Args& a) {
    check(a.empty());
    return backgroundText(v);
  });
  gsc.command("setbackgroundstate",[&v](const Args& a) {
    check(a.size()==1);
    Reader reader(a[0]);
    View next=v;
    readBackground(reader,next);
    reader.finish();
    v=std::move(next);
  });
  gsc.command("setbackground",[&v](const Args& a) {
    check(a.size()==4);
    Reader reader("["+a[0]+","+a[1]+","+a[2]+","+a[3]+"]");
    auto color=reader.vec<4>();
    reader.finish();
    v.backgroundMode="solid";
    std::copy_n(color.begin(),3,v.background[0].begin());
    v.backgroundAlpha[0]=color[3];
  });
  for (auto command:{"loadtf","settffile","savetf","savetffile"}) {
    gsc.fileCommand(command,[this,&v,opened,command](const Args& a){
      opened();
      transfer(v,metadata,a,std::string(command).find("save")==0);
    },true);
  }
  gsc.fileCommand("savesettings",[&v](const Args& a){
    if (a.size()!=1 && !(a.size()==2 && (a[1]=="false" || a[1]=="0")))
      throw std::runtime_error("expected savesettings <file> [false]; Vulkan does not export credentials");
    write(file(a[0],".borgvrsettings"),Settings{v}.encode());
  });
  gsc.fileCommand("loadsettings",[&v](const Args& a){
    check(a.size()==1);
    auto bytes=read(file(a[0],".borgvrsettings"),24*1024*1024);
    View next=v;
    Settings{next}.decode(bytes);
    v=std::move(next);
  });
  for (auto command:{"savestate","savevisualizationstate"}) {
    gsc.fileCommand(command,[this,&v,opened](const Args& a){
      opened(); check(a.size()==1);
      write(file(a[0],".json"),saveState(v,metadata));
    });
  }
  for (auto command:{"loadstate","loadvisualizationstate","setviewstate"}) {
    gsc.command(command,[this,&v,opened,command,&gsc](const Args& a){
      opened(); check(a.size()==1);
      View next=v;
      if (std::string(command)=="setviewstate") readView(next,metadata,decode64(a[0]));
      else loadState(next,metadata,read(file(gsc.resolve(a[0]).u8string(),".json"),16000000));
      v=std::move(next);
    });
  }
  gsc.fileCommand("savemeasurements",[this,&v,opened](const Args& a) {
    opened();check(a.size()==1);
    write(file(a[0],".measurement"),saveMeasurements(v,metadata));
  });
  gsc.fileCommand("loadmeasurements",[this,&v,opened,&log](const Args& a) {
    opened();check(a.size()==1 || (a.size()==2 && (a[1]=="true" || a[1]=="false")));
    loadMeasurements(v,metadata,read(file(a[0],".measurement"),BorgVRFormat::kMaximumMeasurementFileBytes),
                     a.size()==1 || a[1]=="true",log);
  });
  gsc.fileCommand("savemarkers",[this,&v,opened](const Args& a){
    opened(); check(a.size()==1);
    write(file(a[0],".marker"),saveMarkers(v,metadata));
  });
  gsc.fileCommand("loadmarkers",[this,&v,&log,opened](const Args& a){
    opened(); check(a.size()==1 || (a.size()==2 && (a[1]=="true" || a[1]=="false")));
    loadMarkers(v,*this,read(file(a[0],".marker"),64*1024*1024),a.size()==1 || a[1]=="true",log);
  });
}
} // namespace server_renderer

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
