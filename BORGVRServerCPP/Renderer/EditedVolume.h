#pragma once
#include "Volume.h"
#include <unordered_map>

namespace server_renderer {
using Grid=std::array<int64_t,3>;
struct Region {
  Grid lo,hi;
  bool overlaps(const Region&) const;
  template<class F> void children(F visit) const {
    // Swift BorgVRVoxelRegion: z/y/x, midpoint rounded down, no empty halves.
    Grid n{},mid{};
    for (int i=0;i<3;++i) {
      n[i]=hi[i]-lo[i]>1?2:1;
      mid[i]=(lo[i]+hi[i])/2;
    }
    unsigned index=0;
    for (int z=0;z<n[2];++z) for (int y=0;y<n[1];++y) for (int x=0;x<n[0];++x) {
      Region child=*this;
      Grid side{x,y,z};
      for (int i=0;i<3;++i) if (n[i]==2) (side[i]?child.lo:child.hi)[i]=mid[i];
      visit(index++,child);
    }
  }
};

// Values below 16 are channel bitmasks, the others index groups of child nodes.
struct EditMask {
  Region bounds;
  std::array<double,3> spacing;
  uint32_t all,root=0;
  std::vector<std::array<uint32_t,8>> nodes;
  explicit EditMask(const Volume&);
  void paint(std::array<double,3> center,double radius,bool erase,uint32_t channels);
  bool overlaps(const Region&) const;
  uint32_t at(Grid p) const;
  std::string encode() const;
  void decode(const std::string&);
};
std::shared_ptr<const EditMask> materializeMask(const Volume&,const Edits&);
void saveEditState(const std::filesystem::path&,const Volume&,const Edits&,const std::string&,std::ostream&);
void exportIsoSurface(std::filesystem::path,const Volume&,const Edits&,float,std::ostream&,bool normalize=false);
Edits loadEditState(const std::filesystem::path&,const Volume&,std::ostream&);

struct BrickLayout {
  Grid size,origin;
  uint32_t level;
  BrickLayout(const Volume&,uint32_t id);
  Region region(const Volume&) const;
};

class BrickReader {
  const Volume& v;
  const EditMask* mask;
  size_t page;
  std::unordered_map<uint32_t,std::vector<uint8_t>> cache;
  std::vector<uint32_t> slots;
  size_t hand=0;
public:
  BrickReader(const Volume&,const EditMask*);
  void read(uint32_t id,uint8_t* out);
  const uint8_t* voxel(unsigned level,Grid position);
};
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
