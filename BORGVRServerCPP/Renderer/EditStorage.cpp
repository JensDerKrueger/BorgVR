#include "EditedVolume.h"
#include "TransferReader.h"
#include <chrono>
#include <cstring>
#include <fstream>
#include <map>
#include <sstream>
#include <cmath>

namespace server_renderer {
namespace {
namespace fs=std::filesystem;
using document::uuid;
void require(bool ok) {
  if (!ok) throw std::runtime_error("invalid or incompatible Swift edit state");
}
using Bytes=std::string;
Bytes read(const fs::path& path) {
  require(!fs::is_symlink(path) && fs::is_regular_file(path));
  auto n=fs::file_size(path);
  require(n<=(1ull<<30));
  Bytes bytes(size_t(n),'\0');
  std::ifstream in(path,std::ios::binary);
  require(bool(in.read(bytes.data(),std::streamsize(n))));
  return bytes;
}
void write(const fs::path& path,const Bytes& data) {
  std::ofstream out(path,std::ios::binary);
  out.write(data.data(),std::streamsize(data.size()));
  out.close();
  if (!out) throw std::runtime_error("cannot write "+path.u8string());
}

// Binary property list primitives used by PropertyListEncoder. Parse references
// on demand so cache revisions and pending worker data need not be materialized.
uint64_t number(const Bytes& data,size_t at,unsigned width) {
  require(width<=8 && at<=data.size() && width<=data.size()-at);
  uint64_t n=0;
  while (width--) n=(n<<8)|uint8_t(data[at++]);
  return n;
}
struct Plist {
  const Bytes& data;
  uint64_t count,root,table;
  unsigned offsetSize,refSize;
  explicit Plist(const Bytes& b):data(b) {
    require(b.size()>=40 && b.compare(0,8,"bplist00")==0);
    size_t t=b.size()-32;
    offsetSize=uint8_t(b[t+6]);refSize=uint8_t(b[t+7]);
    count=number(b,t+8,8);root=number(b,t+16,8);table=number(b,t+24,8);
    require(table>=8 && table<=t && offsetSize && offsetSize<=8 && refSize && refSize<=8 &&
            count<=(t-table)/offsetSize && root<count);
  }
  size_t offset(uint64_t index) const {
    require(index<count);
    auto pos=number(data,table+index*offsetSize,offsetSize);
    require(pos>=8 && pos<table);
    return size_t(pos);
  }
  uint64_t integer(uint64_t id) const {
    auto p=offset(id);
    unsigned tag=uint8_t(data[p++]);
    require(tag>=16 && tag<=20);
    if (tag==20) {require(number(data,p,8)==0);p+=8;tag=19;}
    return number(data,p,1u<<(tag-16));
  }
  double real(uint64_t id) const {
    auto p=offset(id);
    uint8_t tag=data[p++];
    if (tag==0x22) {
      auto bits=uint32_t(number(data,p,4));float v;
      std::memcpy(&v,&bits,4);return v;
    }
    require(tag==0x23);
    auto bits=number(data,p,8);double v;
    std::memcpy(&v,&bits,8);return v;
  }
  size_t start(uint64_t id,unsigned type,size_t& n) const {
    auto p=offset(id);
    uint8_t tag=data[p++];
    require((tag>>4)==type);
    n=tag&15;
    if (n==15) {
      require(p<table);
      unsigned kind=uint8_t(data[p++]);
      require(kind>=16 && kind<=19);
      unsigned width=1u<<(kind-16);
      auto length=number(data,p,width);
      require(length<=table);
      n=size_t(length);p+=width;
    }
    size_t stride=type==13?2*refSize:type==10?refSize:1;
    require(p<=table && n<=(table-p)/stride);
    return p;
  }
  Bytes string(uint64_t id,unsigned type=5) const {
    size_t n;
    size_t p=start(id,type,n);
    if (type==5) require(n<=256);
    return data.substr(p,n);
  }
  uint64_t field(uint64_t id,const char* key,bool optional=false) const {
    size_t n;
    auto p=start(id,13,n);
    require(n<=64);
    for (size_t i=0;i<n;++i)
      if (string(number(data,p+i*refSize,refSize))==key)
        return number(data,p+(n+i)*refSize,refSize);
    require(optional);
    return count;
  }
  std::vector<uint64_t> array(uint64_t id,size_t limit) const {
    size_t n;
    auto p=start(id,10,n);
    require(n<=limit);
    std::vector<uint64_t> result;
    for (size_t i=0;i<n;++i) result.push_back(number(data,p+i*refSize,refSize));
    return result;
  }
};

struct Encoder {
  Bytes bytes="bplist00";
  std::vector<size_t> positions;
  using Ref=unsigned;
  void big(uint64_t value,int width=8) {
    while (width) bytes+=char(value>>(8*--width));
  }
  Ref object(unsigned tag) {
    positions.push_back(bytes.size());
    bytes+=char(tag);
    return unsigned(positions.size()-1);
  }
  Ref list(unsigned type,size_t size) {
    auto id=object(type*16+unsigned(std::min<size_t>(15,size)));
    if (size>=15) {bytes+=char(0x13);big(size);}
    return id;
  }
  Ref integer(uint64_t n) {
    auto id=object(0x13);big(n);return id;
  }
  Ref real(double d,bool date=false) {
    auto id=object(date?0x33:0x23);uint64_t bits;
    std::memcpy(&bits,&d,8);big(bits);return id;
  }
  Ref text(const Bytes& s) {
    if (s.find_first_not_of("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_. ")!=Bytes::npos) {
      auto u=fs::u8path(s).u16string();
      auto id=list(6,u.size());
      for (auto c:u) big(c,2);
      return id;
    }
    auto id=list(5,s.size());bytes+=s;return id;
  }
  Ref blob(const Bytes& data) {
    auto id=list(4,data.size());bytes+=data;return id;
  }
  Ref array(std::initializer_list<Ref> a={}) {
    auto id=list(10,a.size());
    for (auto i:a) big(i,1);
    return id;
  }
  Ref dict(std::initializer_list<std::pair<Bytes,Ref>> entries) {
    std::vector<Ref> keys;
    for (auto& pair:entries) keys.push_back(text(pair.first));
    auto id=list(13,keys.size());
    for (auto i:keys) big(i,1);
    for (auto& pair:entries) big(pair.second,1);
    return id;
  }
  Bytes finish(Ref top) {
    require(positions.size()<256);
    size_t table=bytes.size();
    for (auto p:positions) big(p);
    big(0x0801);big(positions.size());big(top);big(table);
    return std::move(bytes);
  }
};

// Replay complete Swift journal records, ignoring only an incomplete trailing
// write. Never truncate another process's journal or reuse its cached bricks.
void replay(const Bytes& data,EditMask& mask,uint64_t checkpoint) {
  size_t p=0;
  auto little=[&] {
    uint64_t n=0;
    for (unsigned j=0;j<8;++j) n|=uint64_t(uint8_t(data[p++]))<<(8*j);
    return n;
  };
  auto revision=checkpoint;
  while (data.size()-p>=16) {
    auto length=little(),expected=little();
    require(length && length<=16*1024*1024);
    if (length>data.size()-p) break;
    auto bytes=data.substr(p,length);p+=length;
    uint64_t hash=0xcbf29ce484222325ULL;
    for (uint8_t b:bytes) hash=(hash^b)*0x100000001b3ULL;
    require(hash==expected);
    Plist batch(bytes);
    auto field=[&](const char* key){return batch.field(batch.root,key);};
    auto next=batch.integer(field("revision"));
    if (next<=checkpoint) continue;
    require(next==revision+1);
    revision=next;
    auto mode=batch.string(field("mode"));
    require(mode=="erase" || mode=="restore");
    auto channels=field("channels");
    auto selected=batch.field(channels,"selected",true);
    uint32_t bits=0;
    if (selected==batch.count) {
      batch.field(channels,"all");
      bits=mask.all;
    } else for (auto item:batch.array(batch.field(selected,"_0"),4)) {
      auto c=batch.integer(item);
      require(c<4 && (mask.all&(1u<<c)) && !(bits&(1u<<c)));
      bits|=1u<<c;
    }
    auto samples=batch.array(field("samples"),65536);
    require(bits && !samples.empty());
    for (auto sample:samples) {
      auto coords=batch.array(batch.field(sample,"center"),3);
      require(coords.size()==3);
      std::array<double,3> center{};
      for (int i=0;i<3;++i) {
        center[i]=batch.real(coords[i]);
        require(std::isfinite(center[i]));
      }
      mask.paint(center,batch.real(batch.field(sample,"radius")),mode=="erase",bits);
    }
  }
}
} // namespace

Edits loadEditState(const fs::path& dir,const Volume& volume,std::ostream& log) {
  require(!fs::is_symlink(dir));
  auto data=read(dir/"mask.checkpoint");
  Plist p(data);
  auto field=[&](const char* name){return p.field(p.root,name);};
  require(p.integer(field("version"))==3);
  if (uuid(p.string(field("datasetID")))!=uuid(volume.datasetID))
    throw std::runtime_error("edit state belongs to another dataset");
  auto mask=std::make_shared<EditMask>(volume);
  auto ref=field("mask");
  auto size=p.array(p.field(ref,"size"),3),spacing=p.array(p.field(ref,"spacing"),3);
  require(size.size()==3 && spacing.size()==3 && p.integer(p.field(ref,"componentCount"))==volume.channels);
  for (int i=0;i<3;++i)
    require(p.integer(size[i])==uint64_t(mask->bounds.hi[i]) && p.real(spacing[i])==mask->spacing[i]);
  mask->decode(p.string(p.field(ref,"nodes"),4));
  auto journal=dir/"brush.journal";
  if (fs::exists(journal)) replay(read(journal),*mask,p.integer(field("revision")));
  log<<"Loaded edit state "<<dir.u8string()<<'\n';
  return {{},mask->root?mask:nullptr};
}

void saveEditState(const fs::path& root,const Volume& v,const Edits& e,const std::string& name,std::ostream& log) {
  require(!name.empty() && name.size()<=800);
  auto mask=materializeMask(v,e);
  if (!mask) mask=std::make_shared<EditMask>(v);
  auto id=uuid(),dataset=uuid(v.datasetID);
  auto size=mask->bounds.hi;
  auto step=mask->spacing;
  Encoder p,info;
  auto tree=p.dict({{"size",p.array({p.integer(size[0]),p.integer(size[1]),p.integer(size[2])})},
                    {"spacing",p.array({p.real(step[0]),p.real(step[1]),p.real(step[2])})},
                    {"componentCount",p.integer(v.channels)},{"nodes",p.blob(mask->encode())}});
  // New snapshot epoch (as in Swift install): no inherited pending workers,
  // operation IDs or brick revisions. The receiving client rebuilds its caches.
  auto checkpoint=p.dict({{"version",p.integer(3)},{"datasetID",p.text(dataset)},{"editStateID",p.text(id)},
                          {"revision",p.integer(mask->root?1:0)},{"mask",tree},{"pending",p.array()},
                          {"operationIDs",p.array()}});
  const double now=std::chrono::duration<double>(std::chrono::system_clock::now().time_since_epoch()).count()-978307200.;
  auto catalog=info.dict({{"id",info.text(id)},{"datasetID",info.text(dataset)},{"name",info.text(name)},
                          {"kind",info.text("copy")},{"createdAt",info.real(now,true)},{"modifiedAt",info.real(now,true)}});
  fs::create_directories(root);
  auto target=root/id,temp=root/("."+id+".tmp");
  require(fs::create_directory(temp));
  try {
    write(temp/"mask.checkpoint",p.finish(checkpoint));
    write(temp/"edit-state.plist",info.finish(catalog));
    fs::rename(temp,target);
  } catch (...) {
    std::error_code ignored;
    fs::remove_all(temp,ignored);
    throw;
  }
  log<<"Saved edit state "<<target.u8string()<<'\n';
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
