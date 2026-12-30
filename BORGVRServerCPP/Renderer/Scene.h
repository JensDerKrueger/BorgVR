#pragma once

#include "Volume.h"
#include <map>

namespace server_renderer {
namespace document {
std::string saveState(View&,const Volume&);
std::string base64(const std::string&);
std::string decode64(const std::string&);
}
class GSCInterpreter;

struct SceneSession {
  static void resetRendering(View&);
  Volume metadata{};
  std::function<std::filesystem::path(const std::string&)> meshLookup;
  std::map<std::string,std::weak_ptr<const MeshAsset>> meshes;
  std::shared_ptr<const MeshAsset> mesh(const std::string& id);
  uint32_t mask = 15;
  std::map<std::string,Edits> states;
  std::string active;
  Edits histogramEdits;
  std::vector<uint64_t> histogram;
  void registerVolumeCommands(GSCInterpreter&, View&, std::ostream&);
  void registerDocuments(GSCInterpreter&, View&, std::ostream&);
  void registerCommands(GSCInterpreter&, View&, std::ostream&);
};
std::array<float,2> sampleHistogram(const Volume&,const Edits&,Vec3 position,unsigned channel);
void zoomToFit(View&, Vec3 extent);
void focusAt(View&, Vec3 extent, Vec3 point, float zoom);
void rotateAroundPoint(View&, Vec3 extent, Vec3 point, float degrees);
std::optional<Vec3> pick(const View&, Vec3 extent, const std::vector<Vec3>&,
                         float x, float y, bool nearby=false);
struct AnnotationGeometry {
  MeshAsset mesh;
  // Consecutive index ranges: markers, translucent surfaces, edges, screen-space handles.
  uint32_t surfaces=0,edges=0,handles=0;
};
AnnotationGeometry annotationGeometry(const Volume&,const View&);
void drawBox(const Volume&, const View&, uint32_t* depthAndColor);
void drawOverlay(const Volume&, const View&, std::vector<uint8_t>&);
double measure(const Volume&, const Measurement&, std::vector<std::array<size_t,2>>& edges);
std::vector<uint32_t> defaultTransfer(bool twoDimensions);
std::vector<uint32_t> transferJSON(const std::string&, bool twoDimensions, std::string* primitives=nullptr);
void setComponent(std::vector<uint32_t>&, unsigned component, const std::string&);
uint32_t pack(Vec4 color);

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
