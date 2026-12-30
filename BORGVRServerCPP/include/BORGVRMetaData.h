#pragma once

#include <cstdint>
#include <string>
#include <vector>

template <typename T>
struct Vec3 {
  T x{};
  T y{};
  T z{};
};

enum class ComponentType : uint8_t { UnsignedInteger = 0, SignedInteger = 1, FloatingPoint = 2 };
enum class ChannelInterpretation : uint8_t {
  IndependentChannels = 0, RGB = 1, RGBA = 2,
  RGB_ASTC4x4 = 3, RGBA_ASTC4x4 = 4, RGB_ASTC8x8 = 5, RGBA_ASTC8x8 = 6
};
inline ChannelInterpretation colorInterpretation(ChannelInterpretation value) {
  if (value == ChannelInterpretation::RGB_ASTC4x4 || value == ChannelInterpretation::RGB_ASTC8x8) return ChannelInterpretation::RGB;
  if (value == ChannelInterpretation::RGBA_ASTC4x4 || value == ChannelInterpretation::RGBA_ASTC8x8) return ChannelInterpretation::RGBA;
  return value;
}
inline int astcBlockSize(ChannelInterpretation value) {
  if (value == ChannelInterpretation::RGB_ASTC4x4 || value == ChannelInterpretation::RGBA_ASTC4x4) return 4;
  if (value == ChannelInterpretation::RGB_ASTC8x8 || value == ChannelInterpretation::RGBA_ASTC8x8) return 8;
  return 0;
}
struct ProvenanceEntry {
  int64_t timestampMilliseconds = 0;
  std::string text;
  bool operator==(const ProvenanceEntry& other) const {
    return timestampMilliseconds == other.timestampMilliseconds && text == other.text;
  }
};

struct ComponentRange {
  double minValue = 0;
  double maxValue = 0;
};

struct BrickMetadata {
  int64_t offset = 0;  // absolute byte offset in the dataset file
  int64_t size = 0;    // stored byte size (may be compressed)
  double minValue = 0;  // union of componentRanges; not used for TF visibility
  double maxValue = 0;  // union of componentRanges; not used for TF visibility
  std::vector<ComponentRange> componentRanges;
};

struct LevelMetadata {
  Vec3<int> size{};
  Vec3<int> totalBricks{};
  int prevBricks = 0;
};

#if SERVER_RENDERER
namespace server_renderer { struct VolumeExport; }
#endif
class BORGVRMetaData {
public:
  static constexpr int kVersion = 6;

  BORGVRMetaData() = default;
  explicit BORGVRMetaData(const std::string& filename);

  // Parse metadata from a byte buffer that starts with the "BORGVR" magic bytes.
  void parseFromBytes(const uint8_t* data, size_t size);

  // Load from dataset file: reads first 8 bytes as metadata offset (UInt64 LE) and parses from there.
  void loadFromFile(const std::string& filename);

  // Serialize in the same layout as Swift `BORGVRMetaData.toData()`.
  enum class Mode { Basic, Hist, Full };
  std::vector<uint8_t> toBytes(Mode mode = Mode::Full) const;

  // Accessors
  int width() const { return width_; }
  int height() const { return height_; }
  int depth() const { return depth_; }
  float voxelSpacingX() const { return voxelSpacingX_; }
  float voxelSpacingY() const { return voxelSpacingY_; }
  float voxelSpacingZ() const { return voxelSpacingZ_; }
  int componentCount() const { return componentCount_; }
  int bytesPerComponent() const { return bytesPerComponent_; }
  ComponentType componentType() const { return componentType_; }
  ChannelInterpretation channelInterpretation() const { return channelInterpretation_; }
  int64_t fullBrickByteCount() const;
  const std::vector<ProvenanceEntry>& provenance() const { return provenance_; }
  const std::string& meta() const { return meta_; }
  int brickSize() const { return brickSize_; }
  int overlap() const { return overlap_; }
  double minValue() const { return minValue_; }
  double maxValue() const { return maxValue_; }
  const std::vector<ComponentRange>& componentRanges() const { return componentRanges_; }
  bool compression() const { return compression_; }

  const std::string& uniqueID() const { return uniqueID_; }
  const std::string& datasetDescription() const { return datasetDescription_; }
  const std::string& metaDescription() const { return metaDescription_; }

  const std::vector<LevelMetadata>& levelMetadata() const { return levelMetadata_; }
  const std::vector<BrickMetadata>& brickMetadata() const { return brickMetadata_; }
  const std::vector<uint8_t>& histogramBlock() const { return histogramBlock_; }
#if SERVER_RENDERER
  friend struct server_renderer::VolumeExport;
  std::vector<uint64_t> histogramCounts() const;
  void setHistogram(const std::vector<uint64_t>& counts);
#endif
  const std::vector<uint8_t>& gradientBounds() const { return gradientBounds_; }

  const BrickMetadata& getBrickMetadata(int index) const { return brickMetadata_.at(static_cast<size_t>(index)); }

  const BrickMetadata& getBrickMetadata(int level, int x, int y, int z) const;

  static Vec3<int> calculateOutputBrickCount(Vec3<int> size, int brickSize, int overlap);
  static int calculateLevelCount(Vec3<int> size, int brickSize, int overlap);

private:
  void computeLevelMetadata();

  int version_ = kVersion;
  std::vector<uint8_t> histogramBlock_;
  std::vector<uint8_t> gradientBounds_;
  int width_ = 0;
  int height_ = 0;
  int depth_ = 0;

  float voxelSpacingX_ = 0.0f;
  float voxelSpacingY_ = 0.0f;
  float voxelSpacingZ_ = 0.0f;

  int componentCount_ = 0;
  int bytesPerComponent_ = 0;
  ComponentType componentType_ = ComponentType::UnsignedInteger;
  ChannelInterpretation channelInterpretation_ = ChannelInterpretation::IndependentChannels;
  std::vector<ProvenanceEntry> provenance_;
  std::string meta_;

  int brickSize_ = 0;
  int overlap_ = 0;

  double minValue_ = 0;
  double maxValue_ = 0;
  std::vector<ComponentRange> componentRanges_;

  bool compression_ = false;

  std::string uniqueID_;
  std::string datasetDescription_;
  std::string metaDescription_;

  std::vector<LevelMetadata> levelMetadata_;
  std::vector<BrickMetadata> brickMetadata_;
};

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
