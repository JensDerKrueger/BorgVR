#pragma once
#include "Scene.h"
#include "TransferReader.h"
#include <algorithm>
#include <iomanip>
#include <limits>

namespace server_renderer {

// Same normalized intensity coordinates and straight RGBA convention as TF1DMix.
struct TransferMix {
  struct Band {
    std::string id, shape;
    float center=-1, width=0, opacity=-1;
    Vec3 color{-1,-1,-1};
    bool enabled=true;

    float weight(float x) const {
      if (!enabled || opacity==0) return 0;
      float d=std::abs(x-center)/width;
      if (shape=="pulse") return d<=.5f ? opacity : 0;
      if (shape=="gaussian") return opacity*std::exp2(-4*d*d);
      float t=std::clamp((.625f-d)*4,0.f,1.f);
      return opacity*t*t*(3-2*t);
    }
  };

  std::vector<uint32_t> original;
  std::vector<Band> bands;
  bool includeOriginal=false;

  std::vector<uint32_t> samples() const {
    if (bands.empty()) return original;
    std::vector<uint32_t> result(original.size());
    const float intervals=float(std::max<size_t>(1,original.size()-1));
    for (size_t i=0;i<original.size();++i) {
      auto base=includeOriginal?original[i]:0u;
      float peak=float(base>>24)/255, total=peak;
      Vec4 color{};
      for (int k=0;k<3;++k) color[k]=float((base>>(8*k))&255)/255*total;
      for (const auto& band:bands) {
        float w=band.weight(float(i)/intervals);
        peak=std::max(peak,w);
        total+=w;
        for (int k=0;k<3;++k) color[k]+=band.color[k]*w;
      }
      if (peak*255<.5f) continue;
      for (int k=0;k<3;++k) color[k]/=total;
      color[3]=peak;
      result[i]=pack(color);
    }
    return result;
  }

  void readBands(document::Reader& in,bool sidecar) {
    using document::check;
    std::set<std::string> ids;
    in.list(sidecar?65536:64,[&]{
      Band b;
      in.fields([&](const std::string& field){
        if (field=="id" && sidecar) b.id=document::uuid(in.word());
        else if (field=="shape") b.shape=in.word();
        else if (field=="center") b.center=in.number();
        else if (field=="width") b.width=in.number();
        else if (field=="opacity") b.opacity=in.number();
        else if (field=="color") b.color=in.vec<3>();
        else if (field=="enabled") b.enabled=in.boolean();
        else check(false);
      });
      check(b.shape=="pulse" || b.shape=="smooth" || b.shape=="gaussian");
      check(b.center>=0 && b.width>0 && b.opacity>=0 && b.color[0]>=0);
      if (!sidecar) b.id=document::uuid();
      check(!b.id.empty() && ids.insert(b.id).second);
      bands.push_back(std::move(b));
    });
  }

  std::string settings(bool sidecar=false) const {
    std::ostringstream s;
    s.imbue(std::locale::classic());
    s<<std::boolalpha<<std::setprecision(std::numeric_limits<float>::max_digits10)
     <<(sidecar?"{\"includeOriginal\":" : "{\"include_original\":")<<includeOriginal<<",\"bands\":[";
    bool first=true;
    for (auto& b:bands) {
      if (!first) s<<',';
      first=false;
      s<<'{';
      if (sidecar) s<<"\"id\":\""<<b.id<<"\",";
      s<<"\"shape\":\""<<b.shape<<"\",\"center\":"<<b.center<<",\"width\":"<<b.width
       <<",\"opacity\":"<<b.opacity<<",\"color\":["<<b.color[0]<<','<<b.color[1]<<','<<b.color[2]
       <<"],\"enabled\":"<<b.enabled<<'}';
    }
    return s.str()+"]}";
  }
};

inline void setMixer(View& view,unsigned channel,const std::string& json) {
  using document::check;
  auto mix=std::make_shared<TransferMix>();
  document::Reader in(json);
  bool found=false;
  in.fields([&](const std::string& key){
    if (key=="include_original") mix->includeOriginal=in.boolean();
    else {
      check(key=="bands");
      mix->readBands(in,false);
      found=true;
    }
  });
  in.finish();
  check(found);
  const auto& previous=view.mixers[channel];
  if (!previous && mix->bands.empty()) return;
  if (previous && previous->settings()==mix->settings()) return;
  mix->original=previous ? previous->original : view.tf[channel];
  if (mix->original.empty()) mix->original=defaultTransfer(false);
  view.tf[channel]=mix->samples();
  view.mixers[channel]=mix->bands.empty()?nullptr:mix;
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
