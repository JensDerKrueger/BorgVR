#pragma once

#include "Volume.h"
#include <memory>
#include <optional>
#include <string>

namespace server_renderer {

struct Preview {
  uint32_t width=0, height=0;
  std::vector<uint8_t> pixels; // premultiplied sRGB
};

// A compute queue and device, with no window, surface or swapchain.
class VulkanContext final {
public:
  explicit VulkanContext(std::optional<uint32_t> deviceIndex = {});
  ~VulkanContext();
  VulkanContext(const VulkanContext&) = delete;
  VulkanContext& operator=(const VulkanContext&) = delete;

  const std::string& deviceName() const { return name_; }
  const std::string& version() const { return version_; }
  uint32_t deviceIndex() const { return index_; }
  void testOffscreen();
  void open(Volume volume, uint32_t cacheMiB = 256);
  void closeVolume();
  const PagingStats& pagingStats() const { return stats_; }
  std::vector<uint8_t> render(const View& view, std::vector<Vec3>* positions = nullptr);

  Preview capture(const View&, uint32_t maxWidth, bool alpha,
                  const Preview* reference=nullptr, double* difference=nullptr);
  double difference(const Preview&, const Preview&);

private:
  void renderFrame(const View&, std::vector<Vec3>*, bool download=true);
  struct Native;
  std::unique_ptr<Native> native_;
  std::string name_, version_;
  PagingStats stats_;
  uint32_t index_ = 0;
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
