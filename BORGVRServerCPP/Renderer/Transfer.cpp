#include "Scene.h"
#include "TransferReader.h"
#include <iomanip>

#include <algorithm>
#include <cmath>
#include <sstream>
#include <stdexcept>
#include <set>

namespace server_renderer {
namespace {
using Pair=std::array<float,2>;
using document::Reader;
using document::check;
struct Primitive {
  std::string id;
  std::string shape;
  Pair center{.5f,.5f},size{.3f,.3f};
  float rotation=0, angle=0, thickness=0, opacity=.7f,softness=.15f;
  bool gradient=false,subtract=false,visible=true,global=false;
  Vec3 color{.95f,.38f,.1f},endColor{1,.95f,.76f};
  std::vector<Pair> vertices;
  std::vector<Vec4> curve;

  explicit Primitive(Reader& r) {
    r.fields([&](auto key){
      if (key=="shape") shape=r.word();
      else if (key=="id") id=document::uuid(r.word());
      else if (key=="center") center=r.vec<2>(-2,3);
      else if (key=="size") size=r.vec<2>(.001f,4);
      else if (key=="rotation") rotation=r.number(-3.141593f,3.141593f);
      else if (key=="gradientAngle") angle=r.number(-3.141593f,3.141593f);
      else if (key=="opacity") opacity=r.number();
      else if (key=="softness") softness=r.number();
      else if (key=="thickness") thickness=r.number(2.f/255,.4f);
      else if (key=="color") color=r.vec<3>();
      else if (key=="endColor") endColor=r.vec<3>();
      else if (key=="gradient") gradient=r.boolean();
      else if (key=="visible") visible=r.boolean();
      else if (key=="subtract") subtract=r.boolean();
      else if (key=="vertices") r.list(64,[&]{vertices.push_back(r.vec<2>());});
      else if (key=="curve") {
        r.fields([&](auto field){
          if (field=="mapping") {
            auto mapping=r.word();
            check(mapping=="local" || mapping=="global");global=mapping=="global";
          } else {
            check(field=="samples");r.list(256,[&]{curve.push_back(r.sample());});
          }
        });
        check(curve.size()==256);
      } else check(false);
    });
    if (id.empty()) id=document::uuid();
    check((shape=="polygon" || vertices.empty()) && (shape=="arc" || !thickness) &&
          (!gradient || curve.empty()));
    check(shape=="ellipse" || shape=="rectangle" || (shape=="polygon" && vertices.size()>=3) ||
          (shape=="arc" && thickness>0 && size[0]>=2*size[1] &&
           thickness<(size[0]*size[0]*.25f+size[1]*size[1])/size[1]));
  }

  void encode(std::ostream& out) const {
    auto vec=[&](const auto& v) {
      out<<'[';
      for (size_t i=0;i<v.size();++i) out<<(i?",":"")<<v[i];
      out<<']';
    };
    out<<"{\"id\":\""<<id<<"\",\"shape\":\""<<shape<<"\",\"center\":";
    vec(center);
    out<<",\"size\":";vec(size);
    out<<",\"rotation\":"<<rotation<<",\"vertices\":[";
    for (size_t i=0;i<vertices.size();++i) { if(i) out<<','; vec(vertices[i]); }
    out<<"],\"color\":";vec(color);
    out<<",\"endColor\":";vec(endColor);
    out<<",\"gradient\":"<<gradient<<",\"gradientAngle\":"<<angle
       <<",\"opacity\":"<<opacity<<",\"softness\":"<<softness
       <<",\"subtract\":"<<subtract<<",\"visible\":"<<visible;
    if (thickness) out<<",\"thickness\":"<<thickness;
    if (!curve.empty()) {
      out<<",\"curve\":{\"mapping\":\""<<(global?"global":"local")<<"\",\"samples\":[";
      for (size_t i=0;i<curve.size();++i) {
        auto pixel=pack(curve[i]);
        out<<(i?",[":"[")<<(pixel&255)<<','<<((pixel>>8)&255)<<','<<((pixel>>16)&255)<<','<<(pixel>>24)<<']';
      }
      out<<"]}";
    }
    out<<'}';
  }

  // Match BorgVRTF2DRaster: inset is one at the center, zero at the border.
  float inset(float x,float y) const {
    if (shape=="ellipse") return 1-std::hypot(2*x,2*y);
    if (shape=="rectangle") return 1-2*std::max(std::abs(x),std::abs(y));
    if (shape=="arc") {
      float a=size[0]*.5f,h=size[1],radius=(a*a+h*h)/(2*h),base=radius-h;
      float u=std::abs(x)*size[0],v=(y+.5f)*h;
      float d=u*base<=a*(v+base)?std::abs(std::hypot(u,v+base)-radius):std::hypot(u-a,v);
      return 1-2*d/thickness;
    }
    x+=.5f;y+=.5f;
    bool inside=false;
    float nearest=1;
    auto a=vertices.back();
    for (auto b:vertices) {
      float u=b[0]-a[0],v=b[1]-a[1];
      if ((a[1]>y)!=(b[1]>y) && x<a[0]+(y-a[1])*u/v) inside=!inside;
      float t=std::clamp(((x-a[0])*u+(y-a[1])*v)/std::max(u*u+v*v,1e-12f),0.f,1.f);
      nearest=std::min(nearest,std::hypot(x-a[0]-t*u,y-a[1]-t*v));
      a=b;
    }
    return inside?2*nearest:-1;
  }
};

struct Cell { Vec3 sum{}; float weight=0,alpha=0,cut=0; };
void rasterize(const Primitive& p,std::vector<Cell>& cells) {
  if (!p.visible || p.opacity==0) return;
  float c=std::cos(p.rotation),s=std::sin(p.rotation);
  float dx=std::cos(p.angle),dy=std::sin(p.angle);
  float span=std::abs(dx)+std::abs(dy);
  dx/=span;dy/=span;
  for (size_t i=0;i<cells.size();++i) {
    float scalar=float(i%256)/255,u=scalar-p.center[0],v=float(i/256)/255-p.center[1];
    float x=(u*c+v*s)/p.size[0],y=(v*c-u*s)/p.size[1];
    float inset=p.inset(x,y);
    if (inset<0) continue;
    float t=p.softness>0?std::min(1.f,inset/p.softness):1;
    float w=p.opacity*t*t*(3-2*t);
    float pos=p.global?scalar:std::clamp(.5f+x*dx+y*dy,0.f,1.f);
    auto rgb=p.color;
    if (!p.curve.empty()) {
      size_t k=size_t(pos*255);
      auto a=p.curve[k],b=p.curve[std::min<size_t>(k+1,255)];
      for (int j=0;j<4;++j) a[j]+=(b[j]-a[j])*(pos*255-k);
      w*=a[3];rgb={a[0],a[1],a[2]};
    } else if (p.gradient) {
      for (int j=0;j<3;++j) rgb[j]+=(p.endColor[j]-rgb[j])*pos;
    }
    auto& cell=cells[i];
    if (p.subtract) cell.cut=std::max(cell.cut,w);
    else {
      cell.alpha=std::max(cell.alpha,w);
      cell.weight+=w;
      for (int j=0;j<3;++j) cell.sum[j]+=rgb[j]*w;
    }
  }
}
} // namespace

std::vector<uint32_t> document::readPrimitives(Reader& r,std::string& description) {
  std::vector<Cell> cells(256*256);
  std::ostringstream encoded;
  encoded.imbue(std::locale::classic());
  encoded<<std::boolalpha<<std::setprecision(9)<<'[';
  std::set<std::string> ids;
  r.list(64,[&]{
    Primitive p(r);
    if (!ids.empty()) encoded<<',';
    check(ids.insert(p.id).second);
    p.encode(encoded);
    rasterize(p,cells);
  });
  encoded<<']';
  description=encoded.str();
  std::vector<uint32_t> out;
  out.reserve(cells.size());
  for (const auto& cell:cells) {
    auto c=cell.sum;
    if (cell.weight>0) for (auto& f:c) f/=cell.weight;
    out.push_back(pack({c[0],c[1],c[2],cell.alpha*(1-cell.cut)}));
  }
  return out;
}

std::vector<uint32_t> transferJSON(const std::string& text,bool twoD,std::string* primitives) {
  Reader r(text);
  std::vector<uint32_t> out;
  std::string description;
  r.input>>std::ws;
  if (!twoD) {
    r.list(65536,[&]{out.push_back(pack(r.sample()));});
    check(!out.empty());
  } else if (r.input.peek()=='{') {
    float version=0;
    r.fields([&](auto key){
      if (key=="version") version=r.number(1,2);
      else { check(key=="primitives");out=document::readPrimitives(r,description); }
    });
    check(!description.empty() && (version==2 || (version==1 && description.find("\"curve\"")==std::string::npos)));
  } else out=document::readPrimitives(r,description);
  r.finish();
  if (primitives) *primitives=std::move(description);
  return out;
}

void setComponent(std::vector<uint32_t>& data,unsigned component,const std::string& text) {
  check(component<4);
  Reader r(text);
  std::vector<Pair> stops;
  r.list(65536,[&]{
    auto p=r.vec<2>();
    check(stops.empty() || p[0]>stops.back()[0]);
    stops.push_back(p);
  });
  r.finish();check(!stops.empty());
  if (data.empty()) data=defaultTransfer(false);
  unsigned shift=8*component;
  size_t k=0;
  for (size_t i=0;i<data.size();++i) {
    float x=float(i)/std::max<size_t>(1,data.size()-1);
    while (k+1<stops.size() && stops[k+1][0]<x) ++k;
    float f=stops[k][1];
    if (x>stops[k][0] && k+1<stops.size())
      f+=(stops[k+1][1]-f)*(x-stops[k][0])/(stops[k+1][0]-stops[k][0]);
    data[i]=(data[i]&~(255u<<shift)) | (uint32_t(f*255+.5f)<<shift);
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
