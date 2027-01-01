#include "ServerRenderer.h"
#include "GSCInterpreter.h"
#include "VulkanContext.h"
#include "Scene.h"
#include "BORGVRMetaData.h"

#include <algorithm>
#include <charconv>
#include <cmath>
#include <fstream>
#include <sstream>
#include <iomanip>
#include <iostream>
#include <stdexcept>

namespace server_renderer {

namespace {
float number(const std::string& text) {
  size_t end = 0;
  auto value = std::stof(text, &end);
  if (!std::isfinite(value) || end != text.size()) throw std::runtime_error("invalid number: " + text);
  return value;
}

uint32_t dimension(const std::string& text, uint32_t limit=4096) {
  uint32_t n = 0;
  const auto end = text.data()+text.size();
  auto result = std::from_chars(text.data(), end, n);
  if (result.ec != std::errc{} || result.ptr != end || n == 0 || n > limit)
    throw std::runtime_error("expected integer in 1.."+std::to_string(limit));
  return n;
}

// Area filter in premultiplied sRGB. Keep the original viewport for LOD
// and sampling, and convert to straight alpha only at the PNG boundary.
void downsampleScreenshot(View& frame,std::vector<uint8_t>& pixels,uint32_t width) {
  const auto w=frame.width,h=frame.height;
  const auto height=std::max(1u,(width*h+w/2)/w);
  std::vector<uint8_t> result(size_t(width)*height*4);
  for (uint32_t y=0;y<height;++y) for (uint32_t x=0;x<width;++x) {
    uint64_t sum[4]={};
    for (auto j=y*h/height;j*height<(y+1)*h;++j) {
      auto dy=std::min((j+1)*height,(y+1)*h)-std::max(j*height,y*h);
      for (auto i=x*w/width;i*width<(x+1)*w;++i) {
        auto dx=std::min((i+1)*width,(x+1)*w)-std::max(i*width,x*w);
        const auto* p=&pixels[4*(j*w+i)];
        auto weight=uint64_t(dx)*dy*p[3];
        sum[3]+=weight;
        for (int c=0;c<3;++c) sum[c]+=weight*p[c];
      }
    }
    auto* out=&result[4*(y*width+x)];
    out[3]=uint8_t((sum[3]+w*h/2)/(w*h));
    if (out[3]) for (int c=0;c<3;++c) out[c]=uint8_t((sum[c]+sum[3]/2)/sum[3]);
  }
  frame.width=width;
  frame.height=height;
  pixels.swap(result);
}

std::string stateValue(const View& v,const Volume& volume,const std::string& field) {
  auto tuple=[](const auto& values) {
    std::ostringstream s;
    s.imbue(std::locale::classic());
    s<<std::setprecision(9)<<"[";
    for (size_t i=0;i<values.size();++i) s<<(i?",":"")<<values[i];
    return s.str()+"]";
  };
  auto boolean=[](bool b){return b?"true":"false";};
  auto numeric=[](auto value) {
    std::ostringstream s;
    s.imbue(std::locale::classic());
    s<<std::setprecision(9)<<value;
    return s.str();
  };
  const char* modes[]={"transfer_function","transfer_function_lighting","isovalue",
                       "transfer_function_2d","transfer_function_2d_lighting"};
  if (field=="rendererReady") return boolean(!volume.levels.empty());
  if (field=="renderMode") return modes[unsigned(v.mode)];
  if (field=="dataset.description" && volume.fileInfo) return volume.fileInfo->datasetDescription();
  if (field=="dataset.id") return volume.datasetID;
  if (field=="transferFunctionCount") return std::to_string(volume.color?0:volume.channels);
  if (field=="normalizedIsoValue") return numeric(v.iso);
  if (field=="measurementCount") return std::to_string(v.measurements.size());
  if (field=="objectCount") return std::to_string(v.markers.size()+v.meshes.size());
  if (field=="renderingOptions.parallelProjection") return boolean(v.parallel);
  if (field=="renderingOptions.screenFieldOfViewDegrees") return numeric(v.fov);
  if (field=="renderingOptions.alphaEpsilon") return numeric(v.epsilon);
  if (field=="renderingOptions.brickVisualizationEnabled") return boolean(v.bricks);
  if (field=="renderingOptions.residentBricksVisible") return boolean(v.resident);
  if (field=="renderingOptions.emptyBricksVisible") return boolean(v.empty);
  if (field=="annotationVisibility.objects") return boolean(!v.hideMarkers);
  if (field=="annotationVisibility.measurements") return boolean(!v.hideMeasurements);
  if (field=="background.mode") return v.backgroundMode;
  if (field=="renderingOptions.datasetBoundingBoxVisible") return boolean(v.box);
  if (field=="renderingOptions.missingBricksVisible") return boolean(v.missing);
  if (field=="renderingOptions.subbrickSkipping") return boolean(v.subbrickSkipping);
  if (field=="renderingOptions.lodBlending") return boolean(v.lodBlending);
  if (field=="renderingOptions.opacityAdaptiveSampling") return boolean(v.adaptive);
  const Vec3 scale{v.zoom,v.zoom,v.zoom};
  if (field=="transform")
    return "{\"rotation\":"+tuple(v.rotation)+",\"scale\":"+tuple(scale)+",\"translation\":"+tuple(v.translation)+"}";
  auto component=[&](const std::string& name,const auto& values) -> std::string {
    if (field==name) return tuple(values);
    for (size_t i=0;i<values.size();++i)
      if (field==name+"."+std::to_string(i)) return numeric(values[i]);
    return {};
  };
  if (field.rfind("dataset.",0)==0 && !volume.levels.empty()) {
    const auto& base=volume.levels.front();
    const std::array<uint32_t,3> dims{base.width,base.height,base.depth};
    auto physical=volume.extent;
    for (auto& side:physical) side*=volume.longestMeters;
    for (const auto& value:{component("dataset.dimensions",dims),component("dataset.physicalExtentMeters",physical)})
      if (!value.empty()) return value;
  }
  auto background=[&](size_t i) {
    auto rgb=v.background[i];
    return Vec4{rgb[0],rgb[1],rgb[2],v.backgroundAlpha[i]};
  };
  for (const auto& value:{component("clipMinimum",v.low),component("clipMaximum",v.high),
                         component("lighting.direction",v.light.direction),component("lighting.ambient",v.light.ambient),
                         component("lighting.diffuse",v.light.diffuse),component("lighting.specular",v.light.specular),
                         component("background.primary",background(0)),component("background.secondary",background(1)),
                         component("transform.rotation",v.rotation),component("transform.scale",scale),
                         component("transform.translation",v.translation)})
    if (!value.empty()) return value;
  throw std::runtime_error("unknown state field: "+field);
}
} // namespace

std::string stdioAnalysis(const std::string& dataset,const std::string& prompt,
                          const std::string& png,const std::string& visualization) {
  std::cout<<"BVR1 "<<document::base64(dataset)<<' '<<document::base64(prompt)<<' '
           <<document::base64(png)<<' '<<document::base64(visualization)<<std::endl;
  std::string line;
  if (!std::getline(std::cin,line) || line.compare(0,3,"OK ") || line.size()>131072)
    throw std::runtime_error("invalid or missing response from analysis adapter");
  auto answer=document::decode64(line.substr(3));
  if (answer.empty()) throw std::runtime_error("empty analysis response");
  return answer;
}

struct RendererSession::Impl {
  std::ostream& log;
  DatasetLookup lookup;
  AssetLookup meshLookup;
  Analysis analysis;
  std::optional<uint32_t> selected;
  std::unique_ptr<VulkanContext> context;
  View view;
  SceneSession scene;
  bool opened = false;
  std::optional<View> pickFrame;
  std::vector<Vec3> pickPositions;
  struct Capture { Preview image; std::string reference; double change=0; };
  std::unordered_map<std::string,Capture> frames;
  unsigned serial=0;
  std::filesystem::path scriptDirectory;
  GSCInterpreter::Variables variables;
  GSCInterpreter gsc;

  VulkanContext& gpu() {
    if (!context) context = std::make_unique<VulkanContext>(selected);
    return *context;
  }

  Impl(std::ostream& output, DatasetLookup datasets, AssetLookup meshes, Analysis adapter)
    : log(output), lookup(std::move(datasets)), meshLookup(std::move(meshes)), analysis(std::move(adapter)) {
    using Args = GSCInterpreter::Args;
    gsc.command("log", [this](const Args& args) {
      if (args.size() != 1) throw std::runtime_error("expected log <text>");
      log << args.front() << '\n';
    });
    gsc.command("vkdevice", [this](const Args& args) {
      if (context) throw std::runtime_error("select vkdevice before first Vulkan operation");
      if (args.size() != 1) throw std::runtime_error("expected vkdevice <index>");
      const auto& text = args.front();
      const auto end = text.data() + text.size();
      uint32_t index = 0;
      auto parsed = std::from_chars(text.data(), end, index);
      if (parsed.ec != std::errc{} || parsed.ptr != end) throw std::runtime_error("invalid Vulkan device index");
      selected = index;
    });
    gsc.command("vkinfo", [this](const Args& args) {
      if (!args.empty()) throw std::runtime_error("vkinfo takes no arguments");
      const auto& c = gpu();
      log << "Vulkan " << c.version() << " | device " << c.deviceIndex() << " | " << c.deviceName() << '\n';
    });
    gsc.value("vkinfo", [this](const Args& args) -> std::string {
      if (args.size() == 1) {
        if (args[0] == "device") return gpu().deviceName();
        if (args[0] == "index") return std::to_string(gpu().deviceIndex());
        if (args[0] == "version") return gpu().version();
      }
      throw std::runtime_error("expected vkinfo device|index|version");
    });
    gsc.command("vktest", [this](const Args& args) {
      if (!args.empty()) throw std::runtime_error("vktest takes no arguments");
      gpu().testOffscreen();
      log << "Vulkan 16x16 RGBA readback and 16 atomic slots OK\n";
    });
    SceneSession::resetRendering(view);
    scene.registerCommands(gsc,view,log);
    gsc.value("getstate",[this](const Args& args){
      if (args.size()!=1) throw std::runtime_error("expected getstate <field>");
      if (!opened && args.front()!="rendererReady" && args.front().rfind("renderingOptions.",0)!=0 &&
          args.front().rfind("background.",0)!=0)
        throw std::runtime_error("open a dataset before reading "+args.front());
      return stateValue(view,scene.metadata,args.front());
    });
    gsc.command("setdir",[this](const Args& args){
      if (args.size()!=1) throw std::runtime_error("expected setdir <directory>");
      gsc.setDirectory(args.front());
    });
    gsc.command("brickcache", [this](const Args& args) {
      if (args.size() != 1) throw std::runtime_error("expected brickcache <MiB>");
      view.cacheMiB = dimension(args[0]);
    });
    gsc.command("bricklod", [this](const Args& args) {
      if (args.size() != 1) throw std::runtime_error("expected bricklod auto|<level>");
      if (args[0] == "auto") view.lod.reset();
      else view.lod = args[0] == "0" ? 0u : dimension(args[0]);
    });
    gsc.command("opendataset", [this](const Args& args) {
      if (args.size() != 1) throw std::runtime_error("expected opendataset <path or UUID>");
      auto dataset = lookup ? lookup(args.front()) : std::filesystem::path{};
      if (dataset.empty()) dataset = gsc.resolve(args.front());
      auto volume=loadVolume(dataset,log);
      SceneSession next;
      next.meshLookup=[this,dir=dataset.parent_path(),scriptDir=scriptDirectory](const std::string& id) {
        if (meshLookup) {
          auto asset=meshLookup(id);
          if (!asset.empty()) return asset;
        }
        for (auto& root:{dir,scriptDir}) {
          auto candidate=root/(id+".mesh");
          if (std::filesystem::is_regular_file(candidate)) return candidate;
        }
        throw std::runtime_error("mesh not in catalog: "+id);
      };
      next.metadata.datasetID=volume.datasetID;
      next.metadata.extent=volume.extent;
      next.metadata.normalizedMaximum=volume.normalizedMaximum;
      next.metadata.longestMeters=volume.longestMeters;
      next.metadata.channels=volume.channels;
      next.metadata.color=volume.color;
      next.metadata.bytesPerVoxel=volume.bytesPerVoxel;
      next.metadata.levels=volume.levels;
      next.metadata.side=volume.side;
      next.metadata.border=volume.border;
      next.metadata.fileInfo=volume.fileInfo;
      next.metadata.readBrick=volume.readBrick;
      next.metadata.maximaByChannel=volume.maximaByChannel;
      gpu().open(std::move(volume), view.cacheMiB);
      scene=std::move(next);
      pickFrame.reset();
      pickPositions.clear();
      static_cast<Edits&>(view)={};
      view.measurements.clear();
      view.markers.clear();
      view.meshes.clear();
      SceneSession::resetRendering(view);
      opened = true;
    });
    // Nothing is queued between GSC commands. Only captures drive paging.
    for (auto cmd:{"waitloaded","waitidle","waitframes"}) {
      gsc.command(cmd,[this,cmd](const Args& args) {
        if (!opened || args.size()>1 || (std::string(cmd)=="waitframes" && args.empty()))
          throw std::runtime_error(std::string("invalid ")+cmd+" or no open dataset");
        if (!args.empty() && args[0]!="0") dimension(args[0],INT32_MAX);
      });
    }
    auto setIso = [this](const Args& args) {
      if (args.size() != 1) throw std::runtime_error("expected isovalueNormalized <0..1>");
      const auto iso = number(args[0]);
      if (iso < 0 || iso > 1) throw std::runtime_error("isovalue outside 0..1");
      view.iso = iso;
    };
    gsc.command("isovalueNormalized", setIso);
    gsc.command("isovaluenormalized", setIso);
    gsc.command("isovalue", [this](const Args& args){
      if (!opened || args.size()!=1) throw std::runtime_error("expected isovalue <raw fraction> after opendataset");
      view.iso=std::clamp(number(args[0])/scene.metadata.normalizedMaximum,0.f,1.f);
    });
    gsc.command("setrotationquaternion", [this](const Args& args) {
      if (args.size() != 4) throw std::runtime_error("expected setrotationquaternion x y z w");
      auto rotation = view.rotation;
      double norm = 0;
      for (size_t i = 0; i < 4; ++i) {
        rotation[i] = number(args[i]);
        norm += double(rotation[i])*rotation[i];
      }
      if (!norm) throw std::runtime_error("zero quaternion");
      for (auto& item : rotation) item = float(item/std::sqrt(norm));
      view.rotation = rotation;
    });
    gsc.command("resetrotation", [this](const Args& args) {
      if (!args.empty()) throw std::runtime_error("resetrotation takes no arguments");
      view.rotation = {0, 0, 0, 1};
    });
    auto scale = [this](const Args& args) {
      if (args.size() != 1) throw std::runtime_error("expected setscale <positive factor>");
      const auto zoom = number(args.front());
      if (zoom <= 0) throw std::runtime_error("scale must be positive");
      view.zoom = zoom;
    };
    gsc.command("setscale",scale);
    gsc.command("zoom",scale);
    auto setSize = [this](const Args& args) {
      const auto width = dimension(args[0],8192);
      view.height = dimension(args[1],8192);
      view.width = width;
    };
    gsc.command("rendersize", [setSize](const Args& args) {
      if (args.size() != 2) throw std::runtime_error("expected rendersize <width> <height>");
      setSize(args);
    });
    gsc.command("resize", [setSize](const Args& args) {
      if (args.size()!=2 && (args.size()!=4 || args[2]!="pixels" || args[3]!="content"))
        throw std::runtime_error("headless resize requires <width> <height> pixels content");
      setSize(args);
    });
    auto pointAt=[this](const Args& args,bool nearby) {
      if (!opened || args.size()<2) throw std::runtime_error("expected normalized x y after opendataset");
      auto x=number(args[0]),y=number(args[1]);
      // Picking is volume-only: adding annotations does not invalidate depth.
      auto sameDepth=[this](const View& b) {
        return static_cast<const Edits&>(view)==b && view.width==b.width && view.height==b.height &&
          view.lod==b.lod && view.mode==b.mode && view.iso==b.iso && view.zoom==b.zoom &&
          view.rotation==b.rotation && view.translation==b.translation && view.fov==b.fov &&
          view.parallel==b.parallel && view.low==b.low && view.high==b.high &&
          view.tf==b.tf && view.tf2d==b.tf2d && view.epsilon==b.epsilon &&
          view.oversampling==b.oversampling && view.screenSpaceError==b.screenSpaceError &&
          view.sampleJitter==b.sampleJitter && view.adaptive==b.adaptive &&
          view.subbrickSkipping==b.subbrickSkipping && view.lodBlending==b.lodBlending;
      };
      if (!pickFrame || !sameDepth(*pickFrame)) {
        pickFrame=view;
        pickFrame->box=pickFrame->bricks=false;
        pickFrame->markers.clear();
        pickFrame->meshes.clear();
        pickFrame->measurements.clear();
        gpu().render(*pickFrame,&pickPositions);
      }
      return pick(view,scene.metadata.extent,pickPositions,x,y,nearby);
    };
    for (bool screen:{true,false}) gsc.value(screen?"pipette":"samplehistogram",
      [this,screen,pointAt](const Args& args)->std::string {
        const size_t count=screen?3:4;
        if (!opened || (args.size()!=count && args.size()!=count+1))
          throw std::runtime_error("expected channel x y [z for samplehistogram] [value|gradient]");
        const auto& ch=args[0];
        if (ch.size()!=1 || ch[0]<'0' || unsigned(ch[0]-'0')>=scene.metadata.channels || scene.metadata.color)
          throw std::runtime_error("expected an independent scalar channel");
        Vec3 p;
        if (screen) {
          auto hit=pointAt({args[1],args[2]},false);
          if (!hit) return "none";
          p=*hit;
        } else p={number(args[1]),number(args[2]),number(args[3])};
        auto bin=sampleHistogram(scene.metadata,view,p,unsigned(ch[0]-'0'));
        std::ostringstream result;
        result.imbue(std::locale::classic());
        result<<std::setprecision(9);
        if (args.size()==count) result<<'['<<bin[0]<<','<<bin[1]<<']';
        else if (args.back()=="value") result<<bin[0];
        else if (args.back()=="gradient") result<<bin[1];
        else throw std::runtime_error("expected value or gradient");
        return result.str();
      });
    gsc.value("pick",[pointAt](const Args& args)->std::string {
      if (args.size()!=2 && args.size()!=3) throw std::runtime_error("expected pick x y [x|y|z]");
      auto point=pointAt(args,false);
      if (!point) return "none";
      std::ostringstream result;
      result.imbue(std::locale::classic());
      result << std::setprecision(9);
      if (args.size()==3) {
        auto axis=std::string("xyz").find(args[2]);
        if (args[2].size()!=1 || axis>2) throw std::runtime_error("expected x, y or z");
        result << (*point)[axis];
      } else result << '[' << (*point)[0] << ',' << (*point)[1] << ',' << (*point)[2] << ']';
      return result.str();
    });
    gsc.command("zoom_to_fit",[this](const Args& args) {
      if (!opened || !args.empty()) throw std::runtime_error("expected zoom_to_fit after opendataset");
      zoomToFit(view,scene.metadata.extent);
    });
    gsc.command("focus_at",[this,pointAt](const Args& args) {
      if (args.size()!=2 && args.size()!=3) throw std::runtime_error("expected focus_at x y [zoom]");
      auto point=pointAt(args,true);
      if (!point) throw std::runtime_error("no usable depth near selected pixel");
      focusAt(view,scene.metadata.extent,*point,args.size()==3?number(args[2]):2);
    });
    gsc.command("rotate_around_point",[this,pointAt](const Args& args) {
      if (args.size()!=3) throw std::runtime_error("expected rotate_around_point x y degrees");
      auto point=pointAt(args,false);
      if (!point) throw std::runtime_error("no visible volume at selected pixel");
      rotateAroundPoint(view,scene.metadata.extent,*point,number(args[2]));
    });
    auto find=[this](const std::string& id) -> const Capture& {
      auto it=frames.find(id);
      if (it==frames.end()) throw std::runtime_error("unknown capture: "+id);
      return it->second;
    };
    gsc.value("capture",[this,find](const Args& args,const GSCInterpreter::References& references) {
      if (!opened || args.empty() || args.size()>3)
        throw std::runtime_error("expected capture <width> [alpha] [reference] after opendataset");
      size_t next=1;
      bool alpha=true;
      if (next<args.size() && (args[next]=="true" || args[next]=="false")) alpha=args[next++]=="true";
      Capture frame;
      if (next<args.size()) frame.reference=args[next++];
      if (next!=args.size()) throw std::runtime_error("unexpected capture argument");
      for (auto it=frames.begin();it!=frames.end();) {
        if (it->first!=frame.reference && !references(it->first)) it=frames.erase(it);
        else ++it;
      }
      if (frames.size()>=32) throw std::runtime_error("too many captures; unset unused references");
      const auto* previous=frame.reference.empty()?nullptr:&find(frame.reference).image;
      frame.image=gpu().capture(view,dimension(args[0]),alpha,previous,&frame.change);
      auto id="frame:"+std::to_string(++serial);
      frames.emplace(id,std::move(frame));
      return id;
    });
    gsc.value("difference",[this,find](const Args& args) {
      if (args.size()!=2) throw std::runtime_error("expected difference <before> <after>");
      const auto& a=find(args[0]);
      const auto& b=find(args[1]);
      std::ostringstream result;
      result.imbue(std::locale::classic());
      result << std::setprecision(17) << (b.reference==args[0]?b.change:gpu().difference(a.image,b.image));
      return result.str();
    });
    auto straight=[](const Preview& image,View& size) {
      size.width=image.width;
      size.height=image.height;
      auto bytes=image.pixels;
      for (size_t i=0;i<bytes.size();i+=4) if (unsigned a=bytes[i+3]) {
        for (unsigned c=0;c<3;++c) bytes[i+c]=uint8_t(std::min(255u,(bytes[i+c]*255u+a/2)/a));
      }
      return bytes;
    };
    auto prompt=[this,straight](const Args& args) {
      if (!analysis) throw std::runtime_error("prompt requires an explicit analysis adapter");
      if (!opened || args.empty()) throw std::runtime_error("expected prompt <question> after opendataset");
      std::string question;
      for (auto& word:args) question+=(question.empty()?"":" ")+word;
      if (question.empty() || question.size()>16384) throw std::runtime_error("invalid question length");
      auto image=gpu().capture(view,512,true,nullptr,nullptr);
      View size;
      auto pixels=straight(image,size);
      std::ostringstream png;
      writePNG(png,size,pixels);
      return analysis(scene.metadata.datasetID,question,png.str(),document::saveState(view,scene.metadata));
    };
    gsc.value("prompt",prompt);
    gsc.command("prompt",[this,prompt](const Args& args){log<<prompt(args)<<'\n';});
    gsc.command("savecapture",[this,straight,find](const Args& args) {
      if (args.size()!=2) throw std::runtime_error("expected savecapture <frame> <file.png>");
      View size;
      auto bytes=straight(find(args[0]).image,size);
      auto path=gsc.resolve(args[1]);
      if (!path.has_extension()) path+=".png";
      savePNG(path,size,bytes);
    });
    gsc.command("progress",[this](const Args& args) {
      if (args.size()!=2) throw std::runtime_error("expected progress <current> <total>");
      auto current=number(args[0]), total=number(args[1]);
      if (current<0 || total<=0 || current>total || current!=std::floor(current) || total!=std::floor(total))
        throw std::runtime_error("invalid progress");
      log << current << " / " << total << std::endl;
    });
    auto screenshot=[this](const Args& args,bool extended) {
      if (!opened) throw std::runtime_error("screenshot requires an open dataset");
      if (args.empty() || args.size() > 3) throw std::runtime_error("expected screenshot <file.png> [alpha] [width]");
      auto frame = view;
      bool alpha = true;
      size_t next = 1;
      if (next < args.size() && (args[next] == "true" || args[next] == "false"))
        alpha = args[next++] == "true";
      const auto maxWidth=!extended && next<args.size()?dimension(args[next++],INT32_MAX):frame.width;
      if (next != args.size()) throw std::runtime_error("unexpected screenshot argument");
      std::vector<Vec3> positions;
      auto rgba = gpu().render(frame,extended?&positions:nullptr);
      const auto& stats = gpu().pagingStats();
      log << "Paging: LOD " << stats.lod;
      if (stats.maxLod != stats.lod) log << '-' << stats.maxLod;
      log << " | capacity=" << stats.capacity
          << " | astc_block=" << stats.atlasASTCBlock
          << " | passes=" << stats.passes << " | empty=" << stats.empty
          << " | partial=" << stats.partialBricks
          << " | uploads=" << stats.uploads << " | evictions=" << stats.evictions
          << " | uploaded_bytes=" << stats.uploadedBytes << " | gpu_lz4_bricks=" << stats.gpuLz4Bricks << '\n';
      const auto& bottom=frame.bottomColor();
      if (!alpha) for (size_t i=0;i<rgba.size();i+=4) {
        float t=float(i/4/frame.width)/std::max(1u,frame.height-1), a=rgba[i+3]/255.f;
        for (int c=0;c<3;++c) {
          auto bg=(1-t)*frame.background[0][c]+t*bottom[c];
          rgba[i+c]=uint8_t(std::clamp(std::round(a*rgba[i+c]+(1-a)*255*bg),0.f,255.f));
        }
        rgba[i+3]=255;
      }
      if (maxWidth<frame.width) downsampleScreenshot(frame,rgba,maxWidth);
      auto output=gsc.resolve(args.front());
      if (!output.has_extension()) output+=extended?".borgvrcapture":".png";
      if (extended) saveCapture(output,frame,rgba,positions);
      else savePNG(output,frame,rgba);
      log << "Saved " << args.front() << " (" << frame.width << 'x' << frame.height << ")\n";
    };
    gsc.command("screenshot",[screenshot](const Args& args){screenshot(args,false);});
    gsc.command("extendedscreenshot",[screenshot](const Args& args){screenshot(args,true);});
  }

  void run(std::istream& source, const std::filesystem::path& directory) {
    scriptDirectory = directory;
    gsc.execute(source, variables);
    log.flush();
  }
};

RendererSession::RendererSession(std::ostream& log, DatasetLookup lookup, AssetLookup meshes, Analysis analysis)
  : impl_(std::make_unique<Impl>(log, std::move(lookup), std::move(meshes), std::move(analysis))) {}

RendererSession::~RendererSession() = default;

void RendererSession::reset(bool keepDevice) {
  auto next = std::make_unique<Impl>(impl_->log, impl_->lookup, impl_->meshLookup, impl_->analysis);
  if (keepDevice) {
    if (impl_->context) impl_->context->closeVolume();
    next->selected = impl_->selected;
    next->context = std::move(impl_->context);
  }
  impl_ = std::move(next);
}

void RendererSession::execute(const std::string& source) {
  std::istringstream input(source);
  impl_->run(input, {});
}

void RendererSession::runFile(const std::filesystem::path& path) {
  try {
    std::ifstream file(path);
    if (!file) throw std::runtime_error("cannot open script");
    impl_->run(file, path.parent_path());
  } catch (const std::exception& error) {
    throw std::runtime_error(path.u8string() + ": " + error.what());
  }
}

void runGSC(const std::filesystem::path& path, std::ostream& log, const DatasetLookup& lookup,
            const AssetLookup& meshLookup, const Analysis& analysis) {
  RendererSession(log, lookup, meshLookup, analysis).runFile(path);
}

namespace {
// Script output must never be interpreted as a message from the adapter.
class SessionLog final : public std::streambuf {
  char buffer[8192];
public:
  SessionLog() { setp(buffer, buffer + sizeof buffer); }
  int sync() override {
    if (pptr() != pbase()) {
      std::cout << "LOG " << document::base64(std::string(pbase(), pptr())) << '\n';
      setp(buffer, buffer + sizeof buffer);
    }
    return std::cout ? 0 : -1;
  }
  int_type overflow(int_type ch) override {
    if (sync() != 0) return traits_type::eof();
    if (!traits_type::eq_int_type(ch, traits_type::eof())) {
      *pptr() = traits_type::to_char_type(ch);
      pbump(1);
    }
    return traits_type::not_eof(ch);
  }
};
} // namespace

void runStdioSession(const DatasetLookup& lookup, const AssetLookup& meshLookup, const DatasetCatalog& catalog) {
  SessionLog buffer;
  std::ostream log(&buffer);
  RendererSession session(log, lookup, meshLookup, stdioAnalysis);
  std::string line;
  while (std::getline(std::cin, line)) {
    try {
      if (line == "RESET") session.reset();
      else if (line == "CATALOG" && catalog) {
        catalog([&](const std::string& id, const std::string& description) {
          log << document::base64(id) << ':' << document::base64(description) << '\n';
        });
        log.flush();
      }
      else if (line == "CLEAR") session.reset(true);
      else if (line.compare(0, 4, "RUN ") == 0) session.execute(document::decode64(line.substr(4)));
      else if (line.compare(0, 5, "FILE ") == 0)
        session.runFile(std::filesystem::u8path(document::decode64(line.substr(5))));
      else throw std::runtime_error("expected RUN, FILE, CLEAR or RESET");
      std::cout << "DONE" << std::endl;
    } catch (const std::exception& e) {
      log.flush();
      std::cout << "ERROR " << document::base64(e.what()) << std::endl;
    }
  }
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
