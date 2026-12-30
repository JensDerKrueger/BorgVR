#include "EditedVolume.h"
#include "BORGVRMetaData.h"

#include <algorithm>
#include <cmath>
#include <cstring>
#include <stdexcept>

namespace server_renderer {
bool Region::overlaps(const Region& other) const {
  for (int i=0;i<3;++i) if (lo[i]>=other.hi[i] || hi[i]<=other.lo[i]) return false;
  return true;
}

EditMask::EditMask(const Volume& v) {
  const auto& base=v.levels.at(0);
  bounds={{},{base.width,base.height,base.depth}};
  all=(1u<<v.channels)-1;
  if (v.fileInfo) spacing={v.fileInfo->voxelSpacingX(),v.fileInfo->voxelSpacingY(),v.fileInfo->voxelSpacingZ()};
  else for (int i=0;i<3;++i) spacing[i]=double(v.extent[i])*v.longestMeters/bounds.hi[i];
}

void EditMask::paint(std::array<double,3> center,double radius,bool erase,uint32_t channels) {
  double scale=0;
  for (int i=0;i<3;++i) scale=std::max(scale,spacing[i]*bounds.hi[i]);
  Vec3 step{},pos{};
  for (int i=0;i<3;++i) { step[i]=float(spacing[i]/scale);pos[i]=float(center[i]/scale); }
  float r=float(radius/scale);
  if (!(r>0) || !std::isfinite(r*r)) throw std::runtime_error("invalid brush radius");
  auto squared=[](Vec3 a){return std::fma(a[2],a[2],std::fma(a[1],a[1],a[0]*a[0]));};
  channels&=all;
  auto apply=[&](auto&& self,uint32_t node,const Region& region)->uint32_t {
    const auto next=erase?node|channels:node&~channels;
    if (node<16 && next==node) return node;
    Vec3 nearDist{},farDist{};
    for (int i=0;i<3;++i) {
      float a=(float(region.lo[i])+.5f)*step[i]-pos[i];
      float b=(float(region.hi[i])-.5f)*step[i]-pos[i];
      nearDist[i]=std::max({a,0.f,-b});
      farDist[i]=std::max(std::abs(a),std::abs(b));
    }
    if (squared(nearDist)>r*r) return node;
    if (squared(farDist)<=r*r) {
      if (node<16) return next;
      if (channels==all) return erase?all:0;
    }
    if (node<16) {
      auto old=node;
      node=uint32_t(nodes.size())+16;
      nodes.emplace_back().fill(old);
    }
    uint32_t first=0;
    bool same=true;
    region.children([&](unsigned i,Region child) {
      auto value=self(self,nodes[node-16][i],child);
      nodes[node-16][i]=value;
      if (!i) first=value;
      same&=value==first;
    });
    return same?first:node;
  };
  root=apply(apply,root,bounds);
}

bool EditMask::overlaps(const Region& box) const {
  auto query=[&](auto&& self,uint32_t n,const Region& area)->bool {
    if (!n || !box.overlaps(area)) return false;
    if (n<16) return true;
    bool result=false;
    area.children([&](unsigned i,Region part){if (!result) result=self(self,nodes[n-16][i],part);});
    return result;
  };
  return query(query,root,bounds);
}

uint32_t EditMask::at(Grid p) const {
  auto box=bounds;
  auto n=root;
  while (n>=16) {
    unsigned index=0,bit=1;
    for (int i=0;i<3;++i) if (box.hi[i]-box.lo[i]>1) {
      auto mid=(box.hi[i]+box.lo[i])/2;
      if (p[i]<mid) box.hi[i]=mid;
      else { box.lo[i]=mid;index+=bit; }
      bit*=2;
    }
    n=nodes[n-16][index];
  }
  return n;
}

std::string EditMask::encode() const {
  std::string bytes;
  auto append=[&](auto&& self,uint32_t n,const Region& box)->void {
    if (n<16) {
      if (n==0 || n==all) bytes+=char(n!=0);
      else {bytes+=char(3);bytes+=char(n);bytes.append(3,'\0');}
    } else {
      bytes+=char(2);
      box.children([&](unsigned i,Region part){self(self,nodes[n-16][i],part);});
    }
  };
  append(append,root,bounds);
  return bytes;
}

void EditMask::decode(const std::string& data) {
  size_t offset=0;
  auto invalid=[](){throw std::runtime_error("invalid Swift edit mask");};
  auto parse=[&](auto&& self,const Region& box)->uint32_t {
    if (offset>=data.size()) invalid();
    unsigned tag=uint8_t(data[offset++]);
    if (tag<2) return tag*all;
    if (tag==3) {
      if (data.size()-offset<4) invalid();
      uint32_t value=uint8_t(data[offset]);
      if (!value || value>=all || data[offset+1] || data[offset+2] || data[offset+3]) invalid();
      offset+=4;
      return value;
    }
    if (tag!=2) invalid();
    uint32_t id=uint32_t(nodes.size());
    nodes.emplace_back();
    box.children([&](unsigned i,Region child) {
      if (child.hi==box.hi && child.lo==box.lo) invalid();
      nodes[id][i]=self(self,child);
    });
    return id+16;
  };
  root=parse(parse,bounds);
  if (offset!=data.size()) invalid();
}

std::shared_ptr<const EditMask> materializeMask(const Volume& v,const Edits& e) {
  if (e.edits.empty()) return e.checkpoint;
  auto mask=e.checkpoint?std::make_shared<EditMask>(*e.checkpoint):std::make_shared<EditMask>(v);
  for (const auto& b:e.edits)
    mask->paint({b.center[0],b.center[1],b.center[2]},b.radius,b.erase,b.channels);
  return mask->root?mask:nullptr;
}

BrickLayout::BrickLayout(const Volume& v,uint32_t id) {
  auto end=std::upper_bound(v.levels.begin(),v.levels.end(),id,
    [](uint32_t index,const VolumeLevel& l){return index<l.first;});
  level=uint32_t(end-v.levels.begin()-1);
  const auto& l=v.levels.at(level);
  size={l.width,l.height,l.depth};
  int64_t n=v.side-2*v.border;
  id-=l.first;
  for (int i=0;i<3;++i) {
    auto count=(size[i]+n-1)/n;
    origin[i]=id%count*n-v.border;
    id=uint32_t(id/count);
  }
}
Region BrickLayout::region(const Volume& v) const {
  Region box;
  auto scale=int64_t(1)<<level;
  for (int i=0;i<3;++i) {
    box.lo[i]=origin[i]*scale;
    box.hi[i]=(origin[i]+v.side)*scale;
  }
  return box;
}

BrickReader::BrickReader(const Volume& source,const EditMask* edits)
  : v(source),mask(edits),page(size_t(v.side)*v.side*v.side*v.bytesPerVoxel) {}

const uint8_t* BrickReader::voxel(unsigned level,Grid p) {
  const auto& l=v.levels.at(level);
  uint32_t n=v.side-2*v.border;
  auto nx=(l.width+n-1)/n,ny=(l.height+n-1)/n;
  uint32_t id=l.first+uint32_t(p[0]/n+nx*(p[1]/n+ny*(p[2]/n)));
  auto found=cache.find(id);
  if (found==cache.end()) {
    std::vector<uint8_t> bytes(page);
    read(id,bytes.data());
    if (slots.size()>=std::max<size_t>(1,(32u<<20)/page)) {
      cache.erase(slots[hand]);
      slots[hand]=id;
      hand=(hand+1)%slots.size();
    } else slots.push_back(id);
    found=cache.emplace(id,std::move(bytes)).first;
  }
  return found->second.data()+v.bytesPerVoxel*((p[0]%n+v.border)+v.side*
      ((p[1]%n+v.border)+v.side*(p[2]%n+v.border)));
}

void BrickReader::read(uint32_t id,uint8_t* out) {
  if (!mask) return v.readBrick(id,out,page);
  BrickLayout layout(v,id);
  if (!mask->overlaps(layout.region(v))) return v.readBrick(id,out,page);
  unsigned stride=v.stride();
  std::vector<uint8_t> original;
  if (!layout.level) {
    original.resize(page);
    v.readBrick(id,original.data(),page);
  }
  // Match BorgVRVolumeEditMaterializer: clamp border voxels and downsample
  // from child interiors with integer truncation at each level.
  for (int64_t z=0;z<v.side;++z) for (int64_t y=0;y<v.side;++y) for (int64_t x=0;x<v.side;++x) {
    Grid p{x,y,z};
    for (int i=0;i<3;++i) p[i]=std::clamp(p[i]+layout.origin[i],int64_t(0),layout.size[i]-1);
    auto dest=out+(x+v.side*(y+v.side*z))*v.bytesPerVoxel;
    if (!layout.level) {
      Grid q=p;
      for (int i=0;i<3;++i) q[i]-=layout.origin[i];
      auto src=original.data()+(q[0]+v.side*(q[1]+v.side*q[2]))*v.bytesPerVoxel;
      std::memcpy(dest,src,v.bytesPerVoxel);
      auto erased=mask->at(p);
      for (unsigned c=0;c<v.channels;++c) if (erased&(1u<<c)) std::memset(dest+c*stride,0,stride);
    } else {
      auto& child=v.levels[layout.level-1];
      uint64_t sum[4]={},count=0;
      for (int j=0;j<8;++j) {
        Grid q{p[0]*2+(j&1),p[1]*2+((j>>1)&1),p[2]*2+(j>>2)};
        if (q[0]>=child.width || q[1]>=child.height || q[2]>=child.depth) continue;
        auto src=voxel(layout.level-1,q);
        ++count;
        for (unsigned c=0;c<v.channels;++c) {
          uint32_t value=0;
          std::memcpy(&value,src+c*stride,stride);
          sum[c]+=value;
        }
      }
      if (!count) throw std::runtime_error("invalid child brick extent");
      for (unsigned c=0;c<v.channels;++c) {
        auto mean=sum[c]/count;
        std::memcpy(dest+c*stride,&mean,stride);
      }
    }
    if (v.channels==3) {
      bool opaque=!v.color || std::any_of(dest,dest+3*stride,[](uint8_t b){return b!=0;});
      std::memset(dest+3*stride,opaque?255:0,stride);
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
