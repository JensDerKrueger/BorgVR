#include "EditedVolume.h"
#include "TransferReader.h"

#include <algorithm>
#include <cstring>
#include <fstream>
#include <iomanip>

namespace server_renderer {
namespace {
#include "MC33.inc"

using Point=std::array<double,3>;
struct Vertex { Point position,normal; };
constexpr Grid corners[]={{0,0,0},{1,0,0},{1,1,0},{0,1,0},{0,0,1},{1,0,1},{1,1,1},{0,1,1}};
constexpr int edges[][2]={{0,1},{1,2},{2,3},{3,0},{4,5},{5,6},{6,7},{7,4},{0,4},{1,5},{2,6},{3,7}};

double dot(Point a,Point b) {
  return a[0]*b[0]+a[1]*b[1]+a[2]*b[2];
}
Point unit(Point v,Point fallback) {
  auto length=std::sqrt(dot(v,v));
  if (!length) return fallback;
  for (auto& x:v) x/=length;
  return v;
}

struct Surface {
  const Volume& v;
  BrickReader reader;
  const Grid size;
  const Point spacing;
  const double threshold;
  const double positionScale;
  std::ostream& out;
  uint64_t vertices=0,faces=0;

  uint32_t scalar(Grid p) {
    auto src=reader.voxel(0,p);
    uint32_t value=UINT32_MAX;
    for (unsigned c=0;c<v.channels;++c) {
      uint32_t x=0;
      std::memcpy(&x,src+c*v.stride(),v.stride());
      value=std::min(value,x);
    }
    return value;
  }

  // Cell-local OBJ indices keep memory independent of total surface area.
  void cell(Grid p) {
    Grid points[8];
    uint32_t values[8],triangles[17];
    for (int i=0;i<8;++i) {
      for (int j=0;j<3;++j) points[i][j]=p[j]+corners[i][j];
      values[i]=scalar(points[i]);
    }
    auto count=resolveMC33(values,uint32_t(threshold),float(threshold-std::floor(threshold)),patterns,triangles);
    if (!count) return;
    Point normals[8]{};
    for (int i=0;i<8;++i) for (int j=0;j<3;++j) {
      Grid a=points[i],b=a;
      if (a[j]>0) --a[j];
      if (b[j]+1<size[j]) ++b[j];
      normals[i][j]=(double(scalar(a))-scalar(b))/((b[j]-a[j])*spacing[j]);
    }
    Vertex raw[13]{};
    bool used[13]{};
    unsigned index[13]{},valid=0;
    Point fallback{};
    for (unsigned k=0;k<count;++k) {
      unsigned e[3];
      for (int i=0;i<3;++i) {
        auto id=e[i]=(triangles[k]>>(4*i))&15;
        if (used[id]) continue;
        used[id]=true;
        auto& dst=raw[id];
        int a=id==12?0:edges[id][0],b=id==12?6:edges[id][1];
        double t=(id==12 || values[a]==values[b])?.5:
          std::clamp((threshold-values[a])/(double(values[b])-values[a]),0.,1.);
        for (int j=0;j<3;++j) {
          dst.position[j]=(points[a][j]+t*(points[b][j]-points[a][j])+.5-size[j]*.5)*spacing[j];
          if (id==12) for (auto& g:normals) dst.normal[j]+=g[j]/8;
          else dst.normal[j]=(1-t)*normals[a][j]+t*normals[b][j];
        }
      }
      Point normal{},expected{};
      auto& a=raw[e[0]];auto& b=raw[e[1]];auto& c=raw[e[2]];
      for (int j=0;j<3;++j) {
        int x=(j+1)%3,y=(j+2)%3;
        normal[j]=(b.position[x]-a.position[x])*(c.position[y]-a.position[y])-
                  (b.position[y]-a.position[y])*(c.position[x]-a.position[x]);
        expected[j]=a.normal[j]+b.normal[j]+c.normal[j];
      }
      if (!dot(normal,normal)) continue;
      if (dot(normal,expected)<0) {
        std::swap(e[1],e[2]);
        for (auto& x:normal) x=-x;
      }
      if (!valid) fallback=unit(normal,{0,0,1});
      triangles[valid++]=e[0]|(e[1]<<4)|(e[2]<<8);
    }
    if (!valid) return;
    uint64_t start=vertices;
    for (int j=0;j<13;++j) if (used[j]) {
      index[j]=unsigned(++vertices-start);
      auto& a=raw[j].position;
      auto n=unit(raw[j].normal,fallback);
      out<<"v "<<float(a[0]*positionScale)<<' '<<float(a[1]*positionScale)<<' '<<float(a[2]*positionScale)<<'\n'
         <<"vn "<<float(n[0])<<' '<<float(n[1])<<' '<<float(n[2])<<'\n';
    }
    for (unsigned k=0;k<valid;++k) {
      out<<"f";
      for (int i=0;i<3;++i) {
        auto id=start+index[(triangles[k]>>(4*i))&15];
        out<<' '<<id<<"//"<<id;
      }
      out<<'\n';
    }
    faces+=valid;
  }

  void extract() {
    const auto stride=v.side-2*v.border;
    for (uint32_t id=0;id<v.levels[0].count;++id) {
      auto lo=BrickLayout(v,id).origin;
      Grid hi;
      for (int i=0;i<3;++i) {
        lo[i]+=v.border;
        hi[i]=std::min(lo[i]+stride,size[i]-1);
      }
      for (auto z=lo[2];z<hi[2];++z) for (auto y=lo[1];y<hi[1];++y)
        for (auto x=lo[0];x<hi[0];++x) cell({x,y,z});
    }
  }
};
} // namespace

void exportIsoSurface(std::filesystem::path path,const Volume& v,const Edits& e,float iso,std::ostream& log,bool normalize) {
  namespace fs=std::filesystem;
  if (v.color) throw std::runtime_error("isosurface requires independent scalar channels");
  if (!(iso>=0 && iso<=1)) throw std::runtime_error("isosurface threshold outside 0..1");
  if (path.extension()!=".obj" && path.extension()!=".OBJ") path+=".obj";
  if (fs::exists(path)) throw std::runtime_error("OBJ already exists");
  if (path.has_parent_path()) fs::create_directories(path.parent_path());
  auto temp=path.parent_path()/("."+document::uuid()+".tmp");
  auto mask=materializeMask(v,e);
  EditMask layout(v);
  try {
    std::ofstream out;
    out.imbue(std::locale::classic());
    out.exceptions(std::ios::badbit|std::ios::failbit);
    out.open(temp,std::ios::binary);
    double longest=0;
    for (int i=0;i<3;++i) longest=std::max(longest,layout.spacing[i]*layout.bounds.hi[i]);
    if (!(longest>0) || !std::isfinite(longest)) throw std::runtime_error("invalid volume extent");
    const double threshold=iso*v.fullRange();
    out<<"# BorgVR Marching Cubes isosurface\n# Raw isovalue: "<<std::setprecision(17)<<threshold
       <<"\n# Coordinates are centered on the source volume.\n"
       <<(normalize ? "# The longest source-volume axis is normalized to [-1, 1]; coordinates are unitless.\n"
                     : "# Coordinates are expressed in meters.\n")
       <<"o BorgVR_Isosurface\n"<<std::setprecision(9);
    Surface surface{v,BrickReader(v,mask.get()),layout.bounds.hi,layout.spacing,threshold,normalize?2/longest:1,out};
    surface.extract();
    if (!surface.faces) throw std::runtime_error("no isosurface at requested threshold");
    out.close();
    fs::create_hard_link(temp,path);
    log<<"Saved "<<path.u8string()<<": "<<surface.vertices<<" vertices, "<<surface.faces<<" triangles\n";
  } catch (...) {
    std::error_code ec;
    fs::remove(temp,ec);
    throw;
  }
  fs::remove(temp);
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
