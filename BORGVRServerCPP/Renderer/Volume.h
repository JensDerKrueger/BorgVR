#pragma once

#include <array>
#include <cstdint>
#include <filesystem>
#include <functional>
#include <iosfwd>
#include <memory>
#include <optional>
#include <string>
#include <vector>

class BORGVRMetaData;
namespace server_renderer {

using Vec3 = std::array<float, 3>;
using Vec4 = std::array<float, 4>;

struct TransferMix;

struct VolumeLevel {
  uint32_t width, height, depth, first, count;
};

struct IntensityRange {
  uint32_t low=UINT32_MAX, high=0;
  bool overlaps(IntensityRange other) const {
    return low<=high && other.low<=other.high && high>=other.low && low<=other.high;
  }
};

struct Volume {
  uint32_t side, border, bytesPerVoxel;
  std::array<float, 3> extent;
  float normalizedMaximum;
  std::vector<VolumeLevel> levels;
  std::vector<uint32_t> maxima;
  std::function<void(uint32_t, uint8_t*, size_t)> readBrick;
  float longestMeters = 1;
  uint32_t channels = 1;
  bool color = false;
  Vec4 maximaByChannel{1,1,1,1};
  std::string datasetID{};
  std::vector<IntensityRange> brickRanges{}; // brick major, then channel (only alpha for RGBA)
  std::vector<uint8_t> gradientBounds{};
  std::shared_ptr<const BORGVRMetaData> fileInfo{};
  // Borrowed independent LZ4 block, full-size raw brick, or {} for CPU-only decoding.
  struct Block { const uint8_t* data; size_t size; };
  std::function<Block(uint32_t)> storedBlock{};
  uint32_t astcBlock=0;
  std::function<void(uint32_t,uint8_t*,size_t)> readASTC{};
  double fullRange() const { return stride()==1?255.:stride()==2?65535.:4294967295.; }
  Vec3 renderingBorder() const {
    const auto& base = levels.front();
    float n = float(border + 1);
    return {n/base.width, n/base.height, n/base.depth};
  }
  uint32_t stride() const { return bytesPerVoxel / (channels == 3 ? 4 : channels); }
};

struct PagingStats {
  uint32_t lod = 0, maxLod = 0, capacity = 0, passes = 0, empty = 0;
  uint32_t partialBricks = 0;
  uint64_t uploads = 0, evictions = 0, uploadedBytes = 0;
  uint64_t gpuLz4Bricks = 0;
  uint32_t atlasASTCBlock = 0;
};

struct Brush {
  Vec3 center;
  float radius;
  bool erase;
  uint32_t channels;
  bool operator==(const Brush& b) const {
    return center == b.center && radius == b.radius && erase == b.erase && channels == b.channels;
  }
};

struct Marker {
  std::string id, name;
  Vec4 color;
  std::vector<Vec4> points; // normalized position and radius
  std::optional<Vec3> origin;
  bool stroke=false;
  std::optional<Vec3> hiddenOrigin{};
  std::string uuid{};
};

struct MeshVertex {
  Vec3 position,normal;
  std::array<float,2> uv;
  Vec3 color;
};

struct MeshTexture {
  uint32_t width=1,height=1;
  std::vector<uint8_t> rgba{255,255,255,255};
};
MeshTexture decodeMeshTexture(unsigned encoding,const std::string& data);

struct MeshAsset {
  std::string id,name,description;
  Vec3 baseColor{1,1,1},low{},high{};
  std::vector<MeshVertex> vertices;
  std::vector<uint32_t> indices;
  MeshTexture texture;
};
struct MeshInstance {
  std::string id,name;
  std::shared_ptr<const MeshAsset> asset;
  Vec3 translation{},scale{1,1,1};
  Vec4 rotation{0,0,0,1};
  bool visible=true;
  void normalize(bool fromDocument);
};

struct Measurement {
  std::string id, kind, name;
  std::vector<Vec3> points;
  std::vector<std::string> pointIDs{};
  std::string uuid{};
};

struct Lighting {
  Vec3 direction{0,0,1}, ambient{.15f,.15f,.15f}, diffuse{.8f,.8f,.8f}, specular{1,1,1};
};

enum class Mode : uint32_t { TF, LitTF, Iso, TF2D, LitTF2D };
enum class SampleJitter { Off, Hash, BlueNoise };

struct EditMask;
struct Edits {
  std::vector<Brush> edits;
  std::shared_ptr<const EditMask> checkpoint;
  bool operator==(const Edits& other) const {return checkpoint==other.checkpoint && edits==other.edits;}
  bool unmodified() const { return !checkpoint && edits.empty(); }
};

struct View : Edits {
  uint32_t width = 512, height = 512;
  uint32_t cacheMiB = 256; // Atlas budget for the next dataset.
  std::optional<uint32_t> lod;
  float iso = 0.1f;
  static constexpr float cameraDistance = 2.4f, nearZ = .05f, farZ = 100.f;
  float zoom = 1.f, screenSpaceError = .25f;
  std::array<float, 4> rotation{0, 0, 0, 1};
  Mode mode = Mode::Iso;
  Vec3 low{}, high{1,1,1}, translation{};
  float fov = 45, epsilon = 0;
  bool parallel = false, box = false, hideMarkers = false, hideMeasurements = false;
  bool measurementLabels = true;
  bool normalizeIsoSurfaceExport = false;
  bool adaptive = true, subbrickSkipping = true;
  bool lodBlending = true;
  bool blueNoiseWhenOff = true; // Preserve Swift's independent jitter preference.
  SampleJitter sampleJitter = SampleJitter::BlueNoise;
  static constexpr float minOversampling = .1f, maxOversampling = 16.f;
  float oversampling = 2.f;
  bool bricks = false, resident = true, empty = true, missing = true;
  Lighting light;
  std::array<std::vector<uint32_t>, 4> tf, tf2d;
  std::array<std::shared_ptr<const TransferMix>,4> mixers{};
  std::vector<Marker> markers;
  std::vector<MeshInstance> meshes;
  std::vector<Measurement> measurements;
  std::array<Vec3,2> background{};
  std::array<float,2> backgroundAlpha{1,1};
  std::string backgroundMode="solid";
  const Vec3& bottomColor() const { return background[backgroundMode=="gradient"?1:0]; }
  std::array<std::string,4> primitives{}, tfDescriptions{};
  std::optional<std::array<float,16>> spatialView{};
  float visibleHeight() const;
  float projectedScale() const { return zoom / visibleHeight(); }
  float perspective() const { return parallel ? 0.f : visibleHeight() / cameraDistance; }
  bool needsLODBlend(const Volume&, float depthScale) const;
  float viewAngle(Vec3 direction) const;
};

void decodeASTC(const std::vector<uint8_t>& input,uint32_t side,uint32_t channels,int block,uint8_t* rgba);
Volume loadVolume(const std::filesystem::path& file, std::ostream& log);
void writePNG(std::ostream&, const View&, const std::vector<uint8_t>&);
void savePNG(const std::filesystem::path& file, const View& view, const std::vector<uint8_t>& rgba);
void saveCapture(const std::filesystem::path&, const View&, const std::vector<uint8_t>& rgba,
                 const std::vector<Vec3>& positions);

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
