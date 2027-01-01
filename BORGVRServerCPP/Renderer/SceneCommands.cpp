#include "Scene.h"
#include "GSCInterpreter.h"
#include "TransferReader.h"
#include <cctype>

#include <algorithm>
#include <cmath>
#include <iomanip>
#include <sstream>
#include <stdexcept>

namespace server_renderer {
namespace {
using Args = GSCInterpreter::Args;
void require(bool ok,const char* why="invalid scene arguments") {
  if (!ok) throw std::runtime_error(why);
}
float scalar(const Args& a,size_t i) {
  size_t end;
  float v=std::stof(a.at(i),&end);
  require(end==a[i].size() && std::isfinite(v) && std::abs(v)<1e10f,"invalid coordinate");
  return v;
}
float unit(const Args& a,size_t i) {
  auto v=scalar(a,i);
  require(v>=0 && v<=1,"expected 0..1");
  return v;
}
bool flag(const Args& a,size_t i=0) {
  auto& v=a.at(i);
  if (v=="true" || v=="1") return true;
  if (v=="false" || v=="0") return false;
  throw std::runtime_error("expected true or false");
}
Vec3 xyz(const Args& a,size_t i) { return {scalar(a,i),scalar(a,i+1),scalar(a,i+2)}; }
Vec3 rgb(const Args& a,size_t i) { return {unit(a,i),unit(a,i+1),unit(a,i+2)}; }
Vec4 rgba(const Args& a,size_t i,bool alpha) {
  return {unit(a,i),unit(a,i+1),unit(a,i+2),alpha?unit(a,i+3):1};
}
Vec4 markerPoint(const Args& a,size_t i,float radius) {
  require(radius>0 && radius<=1,"invalid marker radius");
  return {scalar(a,i),scalar(a,i+1),scalar(a,i+2),radius};
}
template<class T> void upsert(std::vector<T>& list,T item) {
  require(!item.id.empty(),"empty ID");
  for (auto& old:list) if (old.id==item.id) {old=std::move(item);return;}
  list.push_back(std::move(item));
}
template<class T> void remove(std::vector<T>& list,const Args& args) {
  require(args.size()==1);
  auto id=args[0];
  if (id.size()==36) for (char& c:id) c=char(std::toupper(static_cast<unsigned char>(c)));
  auto it=std::find_if(list.begin(),list.end(),[&](const auto& x){
    return x.id==args[0] || x.id==id || x.name==args[0];
  });
  require(it!=list.end(),"unknown annotation");
  list.erase(it);
}
std::vector<uint32_t> ramp(float low,float width,bool rainbow) {
  std::vector<uint32_t> result(4096);
  for (size_t i=0;i<result.size();++i) {
    float x=float(i)/(result.size()-1), t=std::clamp((x-low)/width,0.f,1.f);
    float a=t*t*(3-2*t);
    float hue=4*(1-x);
    auto band=[&](float h){return a*std::clamp(2-std::abs(hue-h),0.f,1.f);};
    result[i]=pack(rainbow?Vec4{band(0),band(2),band(4),a}:Vec4{a,a,a,a});
  }
  return result;
}

void rotate(Vec4& q,unsigned axis,float degrees) {
  unsigned b=(axis+1)%3,c=(axis+2)%3;
  float angle=degrees*0.00872664626f, s=std::sin(angle), co=std::cos(angle);
  auto old=q;
  q[axis]=co*old[axis]+s*old[3];
  q[b]=co*old[b]-s*old[c];
  q[c]=co*old[c]+s*old[b];
  q[3]=co*old[3]-s*old[axis];
  float len=std::sqrt(q[0]*q[0]+q[1]*q[1]+q[2]*q[2]+q[3]*q[3]);
  for (auto& k:q) k/=len;
}
std::string jsonString(const std::string& value) {
  std::ostringstream stream;
  stream << '"';
  for (unsigned char c : value) {
    if (c < 32) stream << "\\u00" << std::hex << std::setw(2) << std::setfill('0') << unsigned(c);
    else {
      if (c == '"' || c == '\\') stream << '\\';
      stream << char(c);
    }
  }
  return stream.str() + '"';
}

template<class T> void vectorJSON(std::ostream& out, const T& v) {
  out << '[';
  for (size_t i=0; i<v.size(); ++i) out << (i?",":"") << v[i];
  out << ']';
}

std::string annotations(const View& v) {
  std::ostringstream out;
  out.imbue(std::locale::classic());
  out << std::setprecision(9) << "{\"objects\":[";
  bool first=true;
  auto item=[&](const auto& entry, const std::string& kind) {
    if (!first) out << ',';
    first=false;
    out << "{\"id\":" << jsonString(entry.id) << ",\"name\":" << jsonString(entry.name)
        << ",\"kind\":" << jsonString(kind);
  };
  for (const auto& m : v.markers) {
    item(m,m.stroke?"stroke":"sphere");
    out << ",\"color\":";
    vectorJSON(out,m.color);
    if (m.origin) { out << ",\"direction_origin\":"; vectorJSON(out,*m.origin); }
    out << ",\"points\":[";
    for (size_t i=0;i<m.points.size();++i) {
      auto& p=m.points[i];
      out << (i?",":"") << "{\"position\":[" << p[0] << ',' << p[1] << ',' << p[2]
          << "],\"radius\":" << p[3] << '}';
    }
    out << "]}";
  }
  for (const auto& mesh:v.meshes) {
    item(mesh,"mesh");
    out << ",\"visible\":" << (mesh.visible?"true":"false") << '}';
  }
  out << "],\"measurements\":[";
  first=true;
  for (const auto& m:v.measurements) {
    item(m,m.kind);
    out << ",\"points\":[";
    for (size_t i=0;i<m.points.size();++i) {
      out << (i?",":"") << "{\"id\":" << jsonString(m.pointIDs.at(i)) << ",\"position\":";
      vectorJSON(out,m.points[i]);
      out << '}';
    }
    out << "]}";
  }
  return out.str()+"]}";
}
} // namespace

std::vector<uint32_t> defaultTransfer(bool twoD) {
  if (!twoD) return ramp(.1f,.3f,false);
  std::vector<uint32_t> out(256*256);
  for (unsigned i=0;i<out.size();++i) {
    float t=(float(i%256)/255-.14f)/.84f;
    if (t>=0 && t<=1) {
      float c=.12f+.88f*t;
      out[i]=pack({c,c,c,.35f});
    }
  }
  return out;
}

void SceneSession::resetRendering(View& v) {
  // Match RenderingParameters.reset(), leaving display settings and edits alone.
  v.rotation={0,0,0,1};
  rotate(v.rotation,1,-.45f/0.01745329252f);
  rotate(v.rotation,0,.25f/0.01745329252f);
  v.translation={}; v.zoom=1; v.spatialView.reset();
  v.low={}; v.high={1,1,1};
  v.tf={}; v.mixers={}; v.tf2d={}; v.primitives={}; v.tfDescriptions={};
  v.mode=Mode::TF; v.iso=.1f; v.bricks=false; v.light=Lighting{};
}

void SceneSession::registerCommands(GSCInterpreter& gsc,View& v,std::ostream& log) {
  registerDocuments(gsc,v,log);
  registerVolumeCommands(gsc,v,log);
  auto open=[this] {require(metadata.bytesPerVoxel!=0,"open a dataset first");};
  auto channel=[this,open](const Args& a) {
    open();
    float n=scalar(a,0);
    require(!metadata.color && n>=0 && n<metadata.channels && n==std::floor(n),"invalid TF channel");
    return unsigned(n);
  };
  auto toggle=[&](const char* command,bool& target) {
    gsc.command(command,[&target](const Args& a){require(a.size()==1); target=flag(a);});
  };
  toggle("showboundingbox",v.box);
  toggle("hideobjects",v.hideMarkers);
  toggle("hidemeasurements",v.hideMeasurements);
  toggle("showmeasurementlabels",v.measurementLabels);
  toggle("setnormalizeisosurfaceexport",v.normalizeIsoSurfaceExport);
  toggle("showbricks",v.bricks);
  toggle("showresidentbricks",v.resident);
  toggle("showemptybricks",v.empty);
  toggle("showmissingbricks",v.missing);
  gsc.command("reset",[&v](const Args& a){require(a.empty());resetRendering(v);});
  toggle("setparallelprojection",v.parallel);
  toggle("setopacityadaptivesampling",v.adaptive);
  toggle("setsubbrickskipping",v.subbrickSkipping);
  toggle("setlodblending",v.lodBlending);
  gsc.command("setsamplejitter",[&v](const Args& a) {
    require(a.size()==1);
    if (a[0]=="blue") v.sampleJitter=SampleJitter::BlueNoise;
    else if (a[0]=="hash") v.sampleJitter=SampleJitter::Hash;
    else if (flag(a)) v.sampleJitter=SampleJitter::Hash;
    else {
      if (v.sampleJitter!=SampleJitter::Off) v.blueNoiseWhenOff=v.sampleJitter==SampleJitter::BlueNoise;
      v.sampleJitter=SampleJitter::Off;
    }
  });
  gsc.command("setoversampling",[&v](const Args& a) {
    require(a.size()==1);
    float rate=scalar(a,0);
    require(rate>=View::minOversampling && rate<=View::maxOversampling,"expected oversampling in 0.1..16");
    v.oversampling=rate;
  });
  gsc.command("setscreenspaceerror",[&v](const Args& a) {
    require(a.size()==1 && scalar(a,0)>0,"expected positive screen-space error");
    v.screenSpaceError=scalar(a,0);
  });
  gsc.command("setalphaepsilon",[&v](const Args& a){require(a.size()==1);v.epsilon=unit(a,0);});
  gsc.command("setfieldofview",[&v](const Args& a) {
    require(a.size()==1);
    float degrees=scalar(a,0);
    require(degrees>=10 && degrees<=120,"expected vertical field of view in 10..120 degrees");
    v.fov=degrees;
  });
  gsc.value("viewangle",[&v](const Args& a){
    require(a.size()==3,"expected viewangle x y z");
    return std::to_string(v.viewAngle(xyz(a,0)));
  });
  gsc.command("settranslation",[&v](const Args& a){
    require(a.size()==2); v.translation={scalar(a,0),scalar(a,1),0};
  });
  for (unsigned axis=0;axis<3;++axis)
    gsc.command(std::string("addrotation")+"xyz"[axis],[&v,axis](const Args& a){
      require(a.size()==1);rotate(v.rotation,axis,scalar(a,0));
    });
  gsc.command("clip",[&v](const Args& a){
    require(a.size()==6,"expected clip xmin xmax ymin ymax zmin zmax");
    Vec3 low{},high{};
    for (unsigned k=0;k<3;++k) {
      low[k]=unit(a,2*k);high[k]=unit(a,2*k+1);
      require(low[k]<=high[k],"inverted clipping interval");
    }
    v.low=low;
    v.high=high;
  });
  gsc.command("resetclip",[&v](const Args& a){require(a.empty());v.low={};v.high={1,1,1};});
  gsc.command("rendermode",[&v](const Args& a){
    require(a.size()==1);
    auto mode=a.front();
    if (mode=="iso" || mode=="isovalue" || mode=="isosurface") v.mode=Mode::Iso;
    else if (mode=="tf" || mode=="transfer" || mode=="transfer_function" || mode=="transferfunction" || mode=="transferfunction1d") v.mode=Mode::TF;
    else if (mode=="lighting" || mode=="tflighting" || mode=="transfer_function_lighting" || mode=="transferfunction1dlighting") v.mode=Mode::LitTF;
    else if (mode=="tf2d" || mode=="transfer_function_2d") v.mode=Mode::TF2D;
    else if (mode=="lighting2d" || mode=="transfer_function_2d_lighting") v.mode=Mode::LitTF2D;
    else throw std::runtime_error("expected iso, tf, lighting, tf2d or lighting2d");
  });
  gsc.command("setmethod",[&v](const Args& a){
    require(a.size()==1 && a[0].size()==1 && a[0][0]>='0' && a[0][0]<='4');
    v.mode=Mode(a[0][0]-'0');
  });
  gsc.command("smoothstep",[&v,channel](const Args& a){
    require(a.size()==3 || a.size()==4,"expected smoothstep channel low width [grayscale|rainbow]");
    float low=unit(a,1),width=scalar(a,2);
    require(width>0 && low+width<=1.5f && (a.size()==3 || a[3]=="grayscale" || a[3]=="rainbow"));
    v.tfDescriptions[channel(a)].clear();
    v.tf[channel(a)]=ramp(low,width,a.size()==4 && a[3]=="rainbow");
    v.mixers[channel(a)].reset();
  });
  gsc.command("resettf",[&v](const Args& a){require(a.empty());v.tf={};v.mixers={};v.tf2d={};v.primitives={};v.tfDescriptions={};});
  gsc.command("settransferfunctionjson",[&v,channel](const Args& a){
    require(a.size()==2);auto c=channel(a);v.tf[c]=transferJSON(a[1],false);v.mixers[c].reset();v.tfDescriptions[c].clear();
  });
  gsc.command("settransferfunctioncomponent",[&v,channel](const Args& a){
    require(a.size()==3 && a[1].size()==1 && a[1][0]>='0' && a[1][0]<='3');
    auto c=channel(a);
    auto samples=v.tf[c];
    setComponent(samples,a[1][0]-'0',a[2]);
    if (samples!=v.tf[c]) {
      v.tf[c]=std::move(samples);
      v.mixers[c].reset();
    }
  });
  gsc.command("settransferfunction2d",[&v,channel](const Args& a){
    require(a.size()==2);auto c=channel(a);v.tf2d[c]=transferJSON(a[1],true,&v.primitives[c]);
  });
  auto light=[&](const char* name,Vec3& color){
    gsc.command(name,[&color](const Args& a){require(a.size()==3);color=rgb(a,0);});
  };
  light("setambientlight",v.light.ambient);
  light("setdiffuselight",v.light.diffuse);
  light("setspecularlight",v.light.specular);
  gsc.command("setlightdirection",[&v](const Args& a){
    require(a.size()==3); v.light.direction=xyz(a,0);require(v.light.direction!=Vec3{});
  });
  gsc.command("resetlighting",[&v](const Args& a){require(a.empty());v.light=Lighting{};});
  gsc.command("background",[&v](const Args& a){
    if (a.size()==1 && (a[0]=="solid" || a[0]=="gradient" || a[0]=="system")) {
      v.backgroundMode=a[0];return;
    }
    if (a.size()==4 && a[0]=="solid") v.background={rgb(a,1),rgb(a,1)};
    else if (a.size()==7 && a[0]=="gradient") v.background={rgb(a,1),rgb(a,4)};
    else if (a.size()==1 && a[0]=="transparent") v.background={};
    else throw std::runtime_error("expected background solid r g b | gradient r g b r g b | transparent");
    v.backgroundMode=a[0]=="gradient"?"gradient":"solid";
    v.backgroundAlpha={1,1};
  });

  for (std::string command:{"addspheremarker","adddirectionalmarker","setspheremarker","addstrokemarker","setstrokemarker"}) {
    gsc.command(command,[&v,open,command](const Args& a){
      open();
      bool set=command[0]=='s';
      require(a.size()>=8);
      Marker m{};
      m.id=a[0];m.name=a[set?1:0];
      if (command.find("stroke")!=std::string::npos) {
        m.stroke=true;
        size_t start=set?6:5, step=set?4:3;
        require((a.size()-start)%step==0);
        m.color=rgba(a,2,set);
        for (size_t i=start;i<a.size();i+=step)
          m.points.push_back(markerPoint(a,i,scalar(a,set?i+3:1)));
      } else {
        require(a.size()==(set?14:command=="adddirectionalmarker"?11:8));
        m.color=rgba(a,set?6:5,set);
        m.points.push_back(markerPoint(a,set?2:1,scalar(a,set?5:4)));
        if (set?flag(a,10):a.size()==11) m.origin=xyz(a,set?11:8);
      }
      if (set) upsert(v.markers,std::move(m)); else v.markers.push_back(std::move(m));
    });
  }
  gsc.command("setmeshinstance",[this,open,&v](const Args& a) {
    open();
    require(a.size()==14 && !a[0].empty() && !a[1].empty(),
            "expected instanceUUID assetUUID name tx ty tz qx qy qz qw sx sy sz visible");
    MeshInstance m;
    m.id=document::uuid(a[0]);
    m.name=a[2];
    m.translation=xyz(a,3);
    m.rotation={scalar(a,6),scalar(a,7),scalar(a,8),scalar(a,9)};
    m.scale=xyz(a,10);
    m.visible=flag(a,13);
    m.normalize(false);
    m.asset=mesh(document::uuid(a[1]));
    upsert(v.meshes,std::move(m));
  });
  gsc.command("removemarker",[&v](const Args& a){remove(v.markers,a);});
  gsc.command("removeobject",[&v](const Args& a){
    require(a.size()==1);
    auto matches=[&](const std::string& text) {
      return std::equal(text.begin(),text.end(),a[0].begin(),a[0].end(),
        [](unsigned char x,unsigned char y){return std::tolower(x)==std::tolower(y);});
    };
    auto erase=[&](auto& list) {
      for (auto it=list.begin();it!=list.end();++it) if (matches(it->id) || matches(it->name)) {
        list.erase(it);return true;
      }
      return false;
    };
    require(erase(v.markers) || erase(v.meshes),"unknown object");
  });
  gsc.command("clearmarkers",[&v](const Args& a){require(a.empty());v.markers.clear();});
  gsc.command("clearobjects",[&v](const Args& a){require(a.empty());v.markers.clear();v.meshes.clear();});
  gsc.command("setmeasurement",[&v,&log,this,open](const Args& a){
    open();
    require(a.size()>=7 && (a.size()-3)%4==0 && a.size()<=3+4*1024 &&
            (a[1]=="length" || a[1]=="area" || a[1]=="volume"),
            "expected setmeasurement id length|area|volume name pointId x y z ...");
    Measurement m{a[0],a[1],a[2],{}};
    // Keep GSC names within the Swift writer's limit, without splitting a UTF-8 scalar.
    size_t chars=0;
    for (size_t i=0;i<m.name.size();++i) {
      if ((m.name[i]&0xc0)!=0x80 && ++chars>80) {m.name.resize(i);break;}
    }
    for (size_t i=3;i<a.size();i+=4) {
      auto position=xyz(a,i+1);
      for (float value:position) require(std::abs(value)<=8,"measurement coordinate outside -8..8");
      m.points.push_back(position);
      m.pointIDs.push_back(a[i].size()==36 ? document::uuid(a[i]) : document::uuid());
    }
    if (m.id.size()==36) m.id=document::uuid(m.id);
    auto previous=std::find_if(v.measurements.begin(),v.measurements.end(),[&](const auto& p){return p.id==m.id;});
    m.uuid=previous!=v.measurements.end()?previous->uuid:document::uuid(m.id.size()==36?m.id:"");
    std::vector<std::array<size_t,2>> edges;
    auto value=measure(metadata,m,edges);
    log<<m.name<<": "<<value<<(m.kind=="length"?" m":m.kind=="area"?" m^2":" m^3")<<'\n';
    upsert(v.measurements,std::move(m));
  });
  gsc.command("removemeasurement",[&v](const Args& a){remove(v.measurements,a);});
  gsc.command("clearmeasurements",[&v](const Args& a){require(a.empty());v.measurements.clear();});
  for (auto cmd:{"preparevolumeedits","waitvolumeedits"})
    gsc.command(cmd,[open](const Args& a){open();require(a.empty() || (a.size()==1 && scalar(a,0)>0));});
  gsc.command("setvolumeeditchannels",[this,open](const Args& a){
    open();require(!a.empty());
    mask=0;
    for (auto& s:a) for (char c:s=="all"?"*":s) {
      if (c=='*') mask=15;
      else if (c>='0' && c<'0'+int(metadata.channels)) mask|=1u<<(c-'0');
      else require(c==',' || c==' ',"invalid edit channel");
    }
    require(mask!=0);
  });
  for (std::string cmd:{"erasevolume","restorevolume","editvolume"})
    gsc.command(cmd,[this,&v,open,cmd](const Args& a){
      open();
      bool multi=cmd=="editvolume";
      require(multi ? a.size()>=5 && (a.size()-1)%4==0 : a.size()==4);
      if (multi) require(a[0]=="erase" || a[0]=="restore");
      bool erase=multi ? a[0]=="erase" : cmd=="erasevolume";
      for (size_t i=multi?1:0;i<a.size();i+=4) {
        auto radius=scalar(a,i+3);
        require(radius>0,"brush radius must be positive (meters)");
        v.edits.push_back({xyz(a,i),radius,erase,mask});
      }
    });
  gsc.command("clearvolumeedits",[&v](const Args& a){require(a.empty());static_cast<Edits&>(v)={};});
  for (std::string cmd:{"neweditstate","duplicateeditstate","selecteditstate","deleteeditstate","renameeditstate"})
    gsc.command(cmd,[this,&v,open,cmd](const Args& a){
      open();require(a.size()==(cmd=="renameeditstate"?2:1));
      if (!active.empty()) states[active]=v;
      auto name=a[0];
      if (cmd=="deleteeditstate" || cmd=="renameeditstate") {
        require(states.count(name),"unknown edit state");
        if (cmd=="renameeditstate") {
          require(!states.count(a[1]) && !a[1].empty() && a[1]!="original");
          states[a[1]]=states.at(name);
          if (active==name) active=a[1];
        } else if (active==name) { active.clear();static_cast<Edits&>(v)={}; }
        states.erase(name);
        return;
      }
      if (cmd=="selecteditstate" && name=="original") {active.clear();static_cast<Edits&>(v)={};return;}
      if (cmd!="selecteditstate") {
        require(!name.empty() && name!="original" && !states.count(name),"duplicate or reserved state name");
        if (cmd=="neweditstate") static_cast<Edits&>(v)={};
        states[name]=v;
      }
      require(states.count(name),"unknown edit state");
      active=name;
      static_cast<Edits&>(v)=states.at(name);
    });
  gsc.value("getannotations",[&v,open](const Args& a) {
    open(); require(a.empty()); return annotations(v);
  });
  gsc.value("geteditstate",[this,&v,open](const Args& a) {
    open(); require(a.empty());
    std::ostringstream out;
    out << "{\"active\":" << jsonString(active.empty()?"original":active)
        << ",\"brushMask\":" << mask << ",\"samples\":" << v.edits.size()
        << ",\"modified\":" << (v.unmodified()?"false":"true") << ",\"states\":[";
    bool first=true;
    for (const auto& entry:states) {
      out << (first?"":",") << jsonString(entry.first);
      first=false;
    }
    return out.str()+"]}";
  });
  gsc.command("logeditstates",[this,&log](const Args& a){
    require(a.empty());
    for (auto& entry:states) log<<(active==entry.first?"* ":"  ")<<entry.first<<'\n';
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
