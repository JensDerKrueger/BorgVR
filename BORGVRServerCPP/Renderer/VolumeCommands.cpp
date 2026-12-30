#include "Scene.h"
#include "EditedVolume.h"
#include "GSCInterpreter.h"
#include "TransferReader.h"
#include "BORGVRMetaData.h"
#include "LZ4.h"

#include <algorithm>
#include <charconv>
#include <chrono>
#include <cstring>
#include <fstream>
#include <cctype>
#include <cstdlib>
#ifdef _WIN32
#include <process.h>
#else
#include <cerrno>
#include <spawn.h>
#include <sys/wait.h>
#include <unistd.h>
#ifdef __APPLE__
#include <crt_externs.h>
#else
extern char** environ;
#endif
#endif

namespace server_renderer {
namespace {
namespace fs=std::filesystem;
using Args=GSCInterpreter::Args;
using Bytes=std::vector<uint8_t>;
using document::check;
unsigned indexArgument(const std::string& text) {
  unsigned n;
  auto end=text.data()+text.size();
  auto result=std::from_chars(text.data(),end,n);
  if (result.ec!=std::errc{} || result.ptr!=end) throw std::runtime_error("expected unsigned integer");
  return n;
}
void check(bool valid,const char* message) {
  if (!valid) throw std::runtime_error(message);
}

// Only the operator selects the executable. Never pass script text to a shell.
void convert(Args args) {
  fs::path executable;
#ifdef _WIN32
  wchar_t* path=nullptr;
  if (!_wdupenv_s(&path,nullptr,L"BORGVR_CONVERTER") && path) {
    executable=path;
    std::free(path);
  }
  check(executable.extension()==L".exe","BORGVR_CONVERTER must point to an .exe");
#else
  if (auto path=std::getenv("BORGVR_CONVERTER")) executable=path;
#endif
  check(executable.is_absolute() && fs::is_regular_file(executable),
        "set BORGVR_CONVERTER to the absolute path of TerminalConverterApp");
  args.insert(args.begin(),executable.u8string());
  for (auto& arg:args) check(arg.find('\0')==std::string::npos,"invalid conversion argument");
#ifdef _WIN32
  // _wspawnv joins arguments with spaces. Escape them according to the CRT rules.
  std::vector<std::wstring> quoted;
  for (const auto& arg:args) {
    std::wstring word=L"\"";
    size_t slash=0;
    for (auto c:fs::u8path(arg).wstring()) {
      if (c==L'\\') {++slash;continue;}
      word.append(c==L'"'?2*slash+1:slash,L'\\');
      word+=c;
      slash=0;
    }
    word.append(2*slash,L'\\');
    quoted.push_back(word+L'"');
  }
  std::vector<const wchar_t*> argv;
  for (auto& arg:quoted) argv.push_back(arg.c_str());
  argv.push_back(nullptr);
  check(_wspawnv(_P_WAIT,executable.c_str(),argv.data())==0,"volume conversion failed");
#else
  std::vector<char*> argv;
  for (auto& arg:args) argv.push_back(arg.data());
  argv.push_back(nullptr);
  pid_t child=0;
  posix_spawn_file_actions_t actions;
  check(!posix_spawn_file_actions_init(&actions),"cannot prepare converter");
#ifdef __APPLE__
  auto env=*_NSGetEnviron();
#else
  auto env=environ;
#endif
  int error=posix_spawn_file_actions_adddup2(&actions,STDERR_FILENO,STDOUT_FILENO);
  if (!error) error=posix_spawn(&child,executable.c_str(),&actions,nullptr,argv.data(),env);
  posix_spawn_file_actions_destroy(&actions);
  check(!error,"could not start TerminalConverterApp");
  int status=0;
  pid_t result;
  do {result=waitpid(child,&status,0);} while (result<0 && errno==EINTR);
  check(result==child && WIFEXITED(status) && WEXITSTATUS(status)==0,"volume conversion failed");
#endif
}

void registerConversion(GSCInterpreter& gsc) {
  struct Options { unsigned brick=32,overlap=2,border=0; };
  auto opt=std::make_shared<Options>();
  for (std::string name:{"setimportbricksize","setimportoverlap","setbordermode"}) {
    gsc.command(name,[opt,name](const Args& args){
      check(args.size()==1,"expected one import setting");
      auto n=indexArgument(args[0]);
      if (name=="setbordermode") {
        check(n<=2,"border mode must be 0, 1 or 2");
        opt->border=n;
      } else {
        check(n>0,"brick size and overlap must be positive");
        (name=="setimportbricksize"?opt->brick:opt->overlap)=n;
      }
    });
  }
  for (std::string name:{"importfile","importdirectory","exportdataset"}) {
    gsc.command(name,[&gsc,name,opt](const Args& args){
      check(args.size()==3,"expected source, destination and description or LoD");
      auto src=fs::absolute(gsc.resolve(args[0])),dst=fs::absolute(gsc.resolve(args[1]));
      bool exporting=name=="exportdataset";
      if (!dst.has_extension()) dst+=exporting?".nrrd":".data";
      check(fs::exists(src) && !fs::exists(fs::symlink_status(dst)),"missing input or existing output");
      if (exporting) {
        convert({"E",src.u8string(),dst.u8string(),std::to_string(indexArgument(args[2]))});
      } else {
        auto ext=src.extension().u8string();
        std::transform(ext.begin(),ext.end(),ext.begin(),[](unsigned char c){return char(std::tolower(c));});
        static const std::map<std::string,std::string> formats{
          {".dat","Q"},{".nrrd","N"},{".nhdr","N"},{".pvm","P"},{".i3m","I"},
          {".zip","I"},{".ozx","Z"},{".zarr","Z"},{".uvf","V"},{".vff","F"}};
        check(name=="importdirectory" || formats.count(ext),"unsupported input format");
        check(opt->overlap<=(opt->brick-1)/2,"brick too small for overlap");
        const char* borders[]={"zero","clamp","repeat"};
        auto description=args[2].empty()?"Imported from "+src.stem().u8string():args[2];
        check(description.rfind("--",0)!=0,"invalid dataset description");
        convert({name=="importdirectory"?"D":formats.at(ext),src.u8string(),dst.u8string(),
                 description,std::to_string(opt->brick),std::to_string(opt->overlap),
                 "--border-mode",borders[opt->border]});
      }
      check(fs::is_regular_file(dst),"converter did not produce the requested output");
    });
  }
}

double sample(const uint8_t* src,unsigned width) {
  uint32_t value=0;
  std::memcpy(&value,src,width);
  return value;
}

// Both the histogram and the pipette use the Swift histogram's 256x256 lattice.
static std::array<unsigned,2> histogramBin(double value,double squaredGradient,double scale) {
  auto bin=[](double f){return unsigned(std::min(255.,f+.5));};
  return {bin(value*scale),bin(std::sqrt(squaredGradient)*(scale/std::sqrt(3.)))};
}

// Central differences in source voxel units, not physical coordinates.
// Only interiors contribute counts. At zero overlap, fetch adjacent pages.
std::vector<uint64_t> scan(const Volume& v,const EditMask* mask,const std::vector<ComponentRange>& ranges,
                           std::vector<uint8_t>* bounds=nullptr) {
  BrickReader reader(v,mask);
  const auto& base=v.levels[0];
  const int n=int(v.side),b=int(v.border);
  const unsigned bytes=v.bytesPerVoxel,width=v.stride();
  const ptrdiff_t steps[]={bytes,ptrdiff_t(n)*bytes,ptrdiff_t(n)*n*bytes};
  std::vector<uint64_t> counts(65536*v.channels);
  Bytes data(size_t(n)*n*n*bytes);
  auto total=bounds?v.levels.back().first+v.levels.back().count:base.count;
  if (bounds) bounds->resize(size_t(total)*2*v.channels);
  for (uint32_t id=0;id<total;++id) {
    reader.read(id,data.data());
    BrickLayout layout(v,id);
    for (unsigned c=0;c<v.channels;++c) {
      double maximum=ranges.at(c).maxValue;
      double scale=maximum>0?255/maximum:0;
      auto value=[&](const uint8_t* p){return sample(p+c*width,width);};
      if (!layout.level) {
        for (int z=b;z<n-b;++z) for (int y=b;y<n-b;++y) for (int x=b;x<n-b;++x) {
          Grid q{layout.origin[0]+x,layout.origin[1]+y,layout.origin[2]+z};
          if (q[0]>=layout.size[0] || q[1]>=layout.size[1] || q[2]>=layout.size[2]) continue;
          auto ptr=data.data()+x*steps[0]+y*steps[1]+z*steps[2];
          double sq=0;
          for (int a=0;a<3;++a) {
            auto neighbor=[&](int direction) {
              Grid pos=q;pos[a]+=direction;
              if (pos[a]<0 || pos[a]>=layout.size[a]) return value(ptr);
              if (!b && (pos[a]<layout.origin[a] || pos[a]>=layout.origin[a]+n))
                return value(reader.voxel(0,pos));
              return value(ptr+direction*steps[a]);
            };
            auto d=neighbor(1)-neighbor(-1);
            sq+=d*d;
          }
          auto bin=histogramBin(value(ptr),sq,scale);
          ++counts[65536*c+256*bin[1]+bin[0]];
        }
      }
      if (!bounds) continue;
      // The shortest possible interpolated vector can be shorter than
      // any voxel gradient. Bound the three signed components separately.
      auto dest=bounds->data()+2*(size_t(id)*v.channels+c);
      if (n<=2) {dest[0]=0;dest[1]=255;continue;}
      int inset=std::min(n/2,std::max(1,b-1));
      double low[3]={1e10,1e10,1e10},high[3]={-1e10,-1e10,-1e10},maxSq=0;
      for (int z=inset;z<n-inset;++z) for (int y=inset;y<n-inset;++y) for (int x=inset;x<n-inset;++x) {
        auto ptr=data.data()+x*steps[0]+y*steps[1]+z*steps[2];
        double sq=0;
        for (int i=0;i<3;++i) {
          double d=value(ptr+steps[i])-value(ptr-steps[i]);
          low[i]=std::min(low[i],d);high[i]=std::max(high[i],d);sq+=d*d;
        }
        maxSq=std::max(maxSq,sq);
      }
      double minSq=0;
      for (int i=0;i<3;++i) {auto d=std::max({0.,low[i],-high[i]});minSq+=d*d;}
      dest[0]=uint8_t(std::min(255.,std::floor(std::sqrt(minSq)*scale/std::sqrt(3.))));
      dest[1]=uint8_t(std::min(255.,std::ceil(std::sqrt(maxSq)*scale/std::sqrt(3.))));
    }
  }
  return counts;
}

void payload(std::ofstream& out,const uint8_t* data,size_t length) {
  out.write(reinterpret_cast<const char*>(data),std::streamsize(length));
}
void writePage(std::ofstream& out,const Bytes& data,Bytes& compressed) {
  // Swift's COMPRESSION_LZ4 expects framed bricks, unlike metadata blocks.
  if (!compressed.empty() && data.size()<=UINT32_MAX) {
    auto n=lz4::compressBlock(data.data(),data.size(),compressed.data(),compressed.size());
    if (n && n+16<data.size()) {
      uint32_t sizes[]={uint32_t(data.size()),uint32_t(n)};
      out.write("bv41",4);
      out.write(reinterpret_cast<const char*>(sizes),8);
      payload(out,compressed.data(),n);
      out.write("bv4$",4);
      return;
    }
  }
  payload(out,data.data(),data.size());
}
} // namespace

struct VolumeExport {
  static void save(const Volume& v,const Edits& e,const Args& args,std::ostream& log) {
    auto path=fs::u8path(args[0]);
    if (!path.has_extension()) path+=".data";
    if (path.extension()!=".data" || fs::exists(path) || fs::is_symlink(path))
      throw std::runtime_error("export requires a new .data file");
    auto mask=materializeMask(v,e);
    auto info=*v.fileInfo;
    // Persist decoded edits without another lossy ASTC encoding step.
    info.channelInterpretation_=colorInterpretation(info.channelInterpretation_);
    info.version_=BORGVRMetaData::kVersion;
    info.uniqueID_=document::uuid();
    if (args.size()==3) {info.datasetDescription_=args[1];info.metaDescription_=args[2];}
    auto now=std::chrono::system_clock::now().time_since_epoch();
    info.provenance_.push_back({std::chrono::duration_cast<std::chrono::milliseconds>(now).count(),
      "Materialized volume edits into a new dataset; source dataset: "+v.datasetID+"; tool: BorgVRServer"});
    auto temp=path.parent_path()/("."+info.uniqueID_+".tmp");
    try {
      std::ofstream out;
      out.exceptions(std::ios::badbit|std::ios::failbit);
      out.open(temp,std::ios::binary);
      uint64_t offset=0;
      out.write(reinterpret_cast<const char*>(&offset),8);
      BrickReader reader(v,mask.get());
      size_t voxels=size_t(v.side)*v.side*v.side;
      Bytes data(voxels*v.bytesPerVoxel),packed(voxels*v.stride()*v.channels),compressed;
      if (info.compression_) compressed.resize(lz4::compressBlockBound(packed.size()));
      for (auto& range:info.componentRanges_) range={double(UINT32_MAX),0};
      info.minValue_=info.componentRanges_.empty()?0:double(UINT32_MAX);info.maxValue_=0;
      for (uint32_t i=0;i<info.brickMetadata_.size();++i) {
        auto& m=info.brickMetadata_[i];
        reader.read(i,data.data());
        m.offset=out.tellp();
        for (auto& range:m.componentRanges) range={double(UINT32_MAX),0};
        for (size_t j=0;j<voxels;++j) {
          auto pixel=data.data()+j*v.bytesPerVoxel;
          if (v.channels==3) std::memcpy(packed.data()+j*3*v.stride(),pixel,3*v.stride());
          for (unsigned c=0;c<m.componentRanges.size();++c) {
            auto x=sample(pixel+(v.color?3:c)*v.stride(),v.stride());
            auto& range=m.componentRanges[c];
            range.minValue=std::min(range.minValue,x);range.maxValue=std::max(range.maxValue,x);
          }
        }
        m.minValue=m.componentRanges.empty()?0:double(UINT32_MAX);m.maxValue=0;
        for (unsigned c=0;c<m.componentRanges.size();++c) {
          auto range=m.componentRanges[c];
          m.minValue=std::min(m.minValue,range.minValue);m.maxValue=std::max(m.maxValue,range.maxValue);
          auto& global=info.componentRanges_[c];
          global.minValue=std::min(global.minValue,range.minValue);
          global.maxValue=std::max(global.maxValue,range.maxValue);
        }
        info.minValue_=std::min(info.minValue_,m.minValue);info.maxValue_=std::max(info.maxValue_,m.maxValue);
        writePage(out,v.channels==3?packed:data,compressed);
        m.size=int64_t(out.tellp())-m.offset;
      }
      if (!v.color) info.setHistogram(scan(v,mask.get(),info.componentRanges_,&info.gradientBounds_));
      offset=uint64_t(out.tellp());
      auto metadata=info.toBytes();
      payload(out,metadata.data(),metadata.size());
      out.seekp(0);out.write(reinterpret_cast<const char*>(&offset),8);
      out.close();
      // Re-read before publishing. A concurrent export must not be overwritten.
      BORGVRMetaData verified(temp.string());
      fs::create_hard_link(temp,path);
      fs::remove(temp);
    } catch (...) {
      std::error_code ignored;
      fs::remove(temp,ignored);
      throw;
    }
    log<<"Exported "<<path.u8string()<<" | "<<info.uniqueID_<<'\n';
  }
};

std::array<float,2> sampleHistogram(const Volume& v,const Edits& edits,Vec3 position,unsigned channel) {
  if (v.color || channel>=v.channels || v.levels.empty())
    throw std::runtime_error("expected an independent scalar channel");
  const auto& base=v.levels.front();
  Grid size{base.width,base.height,base.depth},p{};
  for (int i=0;i<3;++i) {
    if (!(position[i]>=0 && position[i]<=1)) throw std::runtime_error("expected normalized coordinates");
    p[i]=std::min(size[i]-1,int64_t(position[i]*float(size[i])));
  }
  auto mask=materializeMask(v,edits);
  BrickReader reader(v,mask.get());
  auto value=[&](Grid q){return sample(reader.voxel(0,q)+channel*v.stride(),v.stride());};
  double sq=0;
  for (int a=0;a<3;++a) {
    Grid lo=p,hi=p;
    if (p[a]>0) --lo[a];
    if (p[a]+1<size[a]) ++hi[a];
    double d=value(hi)-value(lo);
    sq+=d*d;
  }
  double maximum=v.fileInfo?v.fileInfo->componentRanges().at(channel).maxValue:v.maximaByChannel[channel]*v.fullRange();
  auto bin=histogramBin(value(p),sq,maximum>0?255/maximum:0);
  return {bin[0]/255.f,bin[1]/255.f};
}

void SceneSession::registerVolumeCommands(GSCInterpreter& gsc,View& v,std::ostream& log) {
  registerConversion(gsc);
  auto opened=[this] {
    if (!metadata.fileInfo) throw std::runtime_error("open a dataset first");
  };
  for (bool twoD:{false,true}) gsc.value(twoD?"gethistogram2d":"gethistogram1d",
      [this,&v,twoD,opened](const Args& a) {
    opened();
    check(a.size()==1 || a.size()==2);
    auto c=indexArgument(a[0]),bins=a.size()==2?indexArgument(a[1]):256;
    if (metadata.color || c>=metadata.channels || !bins || 256%bins)
      throw std::runtime_error("expected scalar channel and 1,2,4,8,16,32,64,128 or 256 bins");
    if (histogram.empty() || !(histogramEdits==v)) {
      auto mask=materializeMask(metadata,v);
      auto counts=mask?std::vector<uint64_t>{}:metadata.fileInfo->histogramCounts();
      if (counts.empty()) counts=scan(metadata,mask.get(),metadata.fileInfo->componentRanges());
      histogramEdits=v;
      histogram=std::move(counts);
    }
    unsigned rows=twoD?bins:1;
    std::vector<uint64_t> reduced(rows*bins);
    for (unsigned i=0;i<65536;++i)
      reduced[(i/256*rows/256)*bins+i%256*bins/256]+=histogram.at(c*65536+i);
    std::ostringstream result;
    result.imbue(std::locale::classic());
    result<<"{\"channel\":"<<c<<",\"valueBins\":"<<bins<<",\"gradientBins\":"<<rows
          <<",\"available\":true,\"counts\":[";
    for (unsigned i=0;i<reduced.size();++i) result<<(i?",":"")<<reduced[i];
    return result.str()+"]}";
  });
  gsc.value("hasvolumeedits",[this,&v,opened](const Args& a) {
    opened(); check(a.empty());
    return materializeMask(metadata,v)?"true":"false";
  });
  gsc.value("volumeeditsbusy",[opened](const Args& a) {opened();check(a.empty());return "false";});
  gsc.fileCommand("saveeditstate",[this,&v,opened,&log](const Args& a) {
    opened();check(a.size()==1 || a.size()==2);
    saveEditState(fs::u8path(a[0]),metadata,v,a.size()==2?a[1]:active.empty()?"Server":active,log);
  });
  gsc.fileCommand("loadeditstate",[this,&v,opened,&log](const Args& a) {
    opened();check(a.size()==1 || a.size()==2);
    auto dir=fs::u8path(a[0]);
    auto name=a.size()==2?a[1]:dir.filename().u8string();
    check(!name.empty() && name!="original" && !states.count(name));
    auto loaded=loadEditState(dir,metadata,log);
    if (!active.empty()) states[active]=v;
    states[name]=loaded;
    active=name;
    static_cast<Edits&>(v)=std::move(loaded);
  });
  gsc.fileCommand("exportisosurface",[this,&v,opened,&log](const Args& a) {
    opened(); check(a.size()==1 || a.size()==2);
    float threshold=v.iso;
    if (a.size()==2) {
      document::Reader arg(a[1]);
      threshold=arg.number();
      arg.finish();
    }
    exportIsoSurface(fs::u8path(a[0]),metadata,v,threshold,log,v.normalizeIsoSurfaceExport);
  });
  gsc.fileCommand("exportediteddataset",[this,&v,opened,&log](const Args& a) {
    opened(); check(a.size()==1 || a.size()==3);
    VolumeExport::save(metadata,v,a,log);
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
