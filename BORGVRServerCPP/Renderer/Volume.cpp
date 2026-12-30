#include "Volume.h"
#include "BORGVRFileData.h"

#include <algorithm>
#include <memory>
#include <fstream>
#include <cstring>
#include <stdexcept>

namespace server_renderer {

// Sliced LDR subset emitted by BorgVRASTCCodec. Decode only requested pages
// into the ordinary filtered RGBA atlas, independent of GPU ASTC support.
void decodeASTC(const std::vector<uint8_t>& input,uint32_t side,uint32_t channels,int block,uint8_t* rgba) {
  if ((block!=4 && block!=8) || !side || side%block || (channels!=3 && channels!=4) ||
      input.size()%16 || input.size()/16/side!=uint64_t(side/block)*(side/block) ||
      input.size()/16%side || !rgba)
    throw std::runtime_error("invalid ASTC brick layout");
  const auto blocks=side/block;
  const int scale=(1024+block/2)/(block-1);
  for (uint32_t z=0;z<side;++z) for (uint32_t by=0;by<blocks;++by) for (uint32_t bx=0;bx<blocks;++bx) {
    auto src=input.data()+((size_t(z)*blocks+by)*blocks+bx)*16;
    auto bits=[&](int offset,int n) {
      int value=0;
      for (int i=0;i<n;++i) value|=((src[(offset+i)/8]>>((offset+i)%8))&1)<<i;
      return value;
    };
    int mode=bits(0,11),gx=4,gy=4,planes=1;
    std::array<int,4> a{},b{};
    int weights[16]{};
    if ((mode&511)==0x1fc) {
      if (mode&512) throw std::runtime_error("ASTC HDR not supported");
      for (int c=0;c<4;++c) a[c]=(bits(64+c*16,16)+128)/257;
    } else {
      if (mode==0x402) {gy=2;planes=2;}
      else if (mode==0x54e) {gx=2;planes=2;}
      else if (mode!=0x42) throw std::runtime_error("unsupported ASTC block mode");
      if (bits(11,2) || bits(13,4)!=12 || (planes==2 && bits(94,2)!=3))
        throw std::runtime_error("unsupported ASTC endpoints");
      for (int c=0;c<4;++c) {a[c]=bits(17+c*16,8);b[c]=bits(25+c*16,8);}
      if (a[0]+a[1]+a[2]>b[0]+b[1]+b[2]) {
        for (auto v:{&a,&b}) for (int c=0;c<2;++c) (*v)[c]=((*v)[c]+(*v)[2])/2;
        std::swap(a,b);
      }
      constexpr int levels[]={0,21,43,64};
      for (int i=0;i<16;++i) weights[i]=levels[bits(127-2*i,1)+2*bits(126-2*i,1)];
    }
    for (int y=0;y<block;++y) for (int x=0;x<block;++x) {
      int sx=(scale*x*(gx-1)+32)/64,sy=(scale*y*(gy-1)+32)/64;
      int fx=sx%16,fy=sy%16,w=(fx*fy+8)/16;
      int factors[]={16-fx-fy+w,fx-w,fy-w,w};
      auto dst=rgba+4*(((size_t(z)*side+by*block+y)*side)+bx*block+x);
      dst[3]=255;
      for (unsigned c=0;c<channels;++c) {
        int weight=8;
        for (int k=0;k<4;++k) if (factors[k]) {
          auto i=((sy/16+k/2)*gx+sx/16+k%2)*planes+(planes==2 && c==3);
          weight+=factors[k]*weights[i];
        }
        weight/=16;
        dst[c]=uint8_t((a[c]*(64-weight)+b[c]*weight+32)/64);
      }
    }
  }
}

Volume loadVolume(const std::filesystem::path& path, std::ostream& log) {
  auto file = std::make_shared<BORGVRFileData>(path.string());
  const auto& m = file->metadata();
  const auto stride = static_cast<uint32_t>(m.bytesPerComponent());
  if (m.componentCount() < 1 || m.componentCount() > 4 || m.componentType() != ComponentType::UnsignedInteger ||
      (astcBlockSize(m.channelInterpretation()) && stride!=1) ||
      (stride != 1 && stride != 2 && !(stride==4 && m.componentCount()==1)))
    throw std::runtime_error("expected unsigned 8/16-bit channels, UInt32 scalar or RGB(A) voxels");

  Volume v{};
  v.side = m.brickSize();
  v.border = m.overlap();
  v.channels = uint32_t(m.componentCount());
  v.color = m.channelInterpretation() != ChannelInterpretation::IndependentChannels;
  v.bytesPerVoxel = (v.channels == 3 ? 4 : v.channels)*stride;
  v.datasetID=m.uniqueID();
  v.fileInfo=std::shared_ptr<const BORGVRMetaData>(file,&m);
  const float range = float(v.fullRange());
  if (!v.color) for (uint32_t c=0; c<v.channels; ++c)
    v.maximaByChannel[c] = std::max(1.f, float(m.componentRanges().at(c).maxValue))/range;
  v.normalizedMaximum = v.maximaByChannel[0];
  const double x = double(m.width()) * m.voxelSpacingX();
  const double y = double(m.height()) * m.voxelSpacingY();
  const double z = double(m.depth()) * m.voxelSpacingZ();
  const double longest = std::max({x, y, z});
  v.longestMeters = float(longest);
  v.extent = {float(x/longest), float(y/longest), float(z/longest)};
  if (*std::min_element(v.extent.begin(), v.extent.end()) <= 0)
    throw std::runtime_error("invalid physical aspect ratio");
  const auto& levels = m.levelMetadata();
  for (size_t i = 0; i < levels.size(); ++i) {
    const auto& level = levels[i];
    const uint32_t first = level.prevBricks;
    const uint32_t end = i+1 < levels.size() ? levels[i+1].prevBricks : uint32_t(m.brickMetadata().size());
    v.levels.push_back({uint32_t(level.size.x), uint32_t(level.size.y), uint32_t(level.size.z),
                        first, end-first});
  }
  v.maxima.reserve(m.brickMetadata().size());
  for (const auto& brick : m.brickMetadata()) {
    v.maxima.push_back(uint32_t(brick.maxValue));
    for (const auto& bounds:brick.componentRanges)
      v.brickRanges.push_back({uint32_t(bounds.minValue),uint32_t(bounds.maxValue)});
  }
  v.gradientBounds=m.gradientBounds();
  v.astcBlock=astcBlockSize(m.channelInterpretation());
  if (v.astcBlock) {
    if (v.side%v.astcBlock || size_t(m.fullBrickByteCount())!=size_t(v.side/v.astcBlock)*
        (v.side/v.astcBlock)*v.side*16) throw std::runtime_error("invalid ASTC brick layout");
    v.readASTC=[file](uint32_t id,uint8_t* dst,size_t size) {
      file->getBrick(int(id),dst,size);
    };
  }
  if (m.compression() && v.channels!=3 && !astcBlockSize(m.channelInterpretation())) {
    v.storedBlock=[file](uint32_t id)->Volume::Block {
      const auto& brick=file->metadata().getBrickMetadata(int(id));
      const auto* p=file->storedBytes(brick);
      const size_t size=brick.size;
      if (size>=file->fullBrickSize() || size<4) return {p,size};
      if (!std::memcmp(p,"bv4-",4)) return {};
      if (std::memcmp(p,"bv41",4)) return {p,size};
      // Only strip a complete single-block Apple stream. Subsequent
      // blocks can refer to history from the preceding block.
      auto u32=[](const uint8_t* b) {
        return uint32_t(b[0]) | uint32_t(b[1])<<8 | uint32_t(b[2])<<16 | uint32_t(b[3])<<24;
      };
      if (size<=16 || u32(p+4)!=file->fullBrickSize() || u32(p+8)!=size-16 ||
          std::memcmp(p+size-4,"bv4$",4)) return {};
      return {p+12,size-16};
    };
  }
  v.readBrick = [file,stride](uint32_t id, uint8_t* out, size_t bytes) {
    const auto& meta=file->metadata();
    if (int block=astcBlockSize(meta.channelInterpretation())) {
      std::vector<uint8_t> encoded(static_cast<size_t>(meta.fullBrickByteCount()));
      file->getBrick(int(id),encoded.data(),encoded.size());
      if (bytes/4!=size_t(meta.brickSize())*meta.brickSize()*meta.brickSize())
        throw std::runtime_error("invalid ASTC destination");
      return decodeASTC(encoded,meta.brickSize(),meta.componentCount(),block,out);
    }
    if (meta.componentCount() != 3) return file->getBrick(int(id), out, bytes);
    // Vulkan lacks portable three-channel filtered 3D images. Expand in-place.
    file->getBrick(int(id), out, bytes/4*3);
    for (size_t n = bytes/(4*stride); n-- > 0;) {
      std::copy_backward(out+n*3*stride, out+(n+1)*3*stride, out+(n*4+3)*stride);
      std::fill_n(out+(n*4+3)*stride, stride, 255);
    }
  };
  log << "Opened " << path.filename().string() << " | " << m.width() << 'x' << m.height() << 'x'
      << m.depth() << " | " << v.channels << " x " << stride*8 << " bit | " << levels.size() << " levels\n";
  return v;
}

namespace {
using Bytes = std::vector<uint8_t>;

void append32(Bytes& data, uint32_t n) {
  for (int shift = 24; shift >= 0; shift -= 8) data.push_back(uint8_t(n >> shift));
}

void chunk(std::ostream& out, const char* type, const Bytes& data) {
  static const auto table = [] {
    std::array<uint32_t, 256> values{};
    for (uint32_t i = 0; i < values.size(); ++i) {
      uint32_t crc = i;
      for (int bit = 0; bit < 8; ++bit) crc = (crc >> 1) ^ ((crc & 1) ? 0xedb88320u : 0u);
      values[i] = crc;
    }
    return values;
  }();
  uint32_t crc = 0xffffffffu;
  auto update = [&](uint8_t b) { crc = table[(crc ^ b) & 255] ^ (crc >> 8); };
  for (int i = 0; i < 4; ++i) update(type[i]);
  for (auto byte : data) update(byte);
  Bytes words;
  append32(words, uint32_t(data.size()));
  append32(words, ~crc);
  out.write(reinterpret_cast<const char*>(words.data()), 4);
  out.write(type, 4);
  if (!data.empty()) out.write(reinterpret_cast<const char*>(data.data()), data.size());
  out.write(reinterpret_cast<const char*>(words.data()+4), 4);
}
} // namespace

// PNG with unfiltered rows and stored DEFLATE blocks. No platform image library.
void writePNG(std::ostream& out, const View& view, const Bytes& rgba) {
  const size_t row = size_t(view.width)*4;
  if (rgba.size() != row*view.height) throw std::runtime_error("invalid RGBA image size");
  Bytes header;
  append32(header, view.width);
  append32(header, view.height);
  header.insert(header.end(), {8, 6, 0, 0, 0});

  Bytes data{0x78, 0x01};
  const size_t total = rgba.size() + view.height;
  data.reserve(total + 5*(total/65535 + 1) + 6);
  uint32_t a = 1, b = 0;
  size_t pixelByte = 0;
  for (size_t i = 0; i < total; ++i) {
    if (i % 65535 == 0) {
      const auto len = uint16_t(std::min<size_t>(65535, total-i));
      data.insert(data.end(), {uint8_t(i+len == total), uint8_t(len), uint8_t(len >> 8),
                               uint8_t(~len), uint8_t((len >> 8) ^ 255)});
    }
    const uint8_t byte = (i % (row+1) == 0) ? 0 : rgba[pixelByte++];
    data.push_back(byte);
    a = (a+byte) % 65521;
    b = (b+a) % 65521;
  }
  append32(data, (b << 16) | a);

  out.write("\x89PNG\r\n\x1a\n", 8);
  chunk(out, "IHDR", header);
  chunk(out, "sRGB", {0});
  chunk(out, "IDAT", data);
  chunk(out, "IEND", {});
}

void savePNG(const std::filesystem::path& path, const View& view, const Bytes& rgba) {
  if (path.extension() != ".png" || std::filesystem::is_symlink(path))
    throw std::runtime_error("expected a .png output file, not a symbolic link");
  std::ofstream out(path, std::ios::binary);
  writePNG(out,view,rgba);
  out.close();
  if (!out) throw std::runtime_error("cannot write " + path.u8string());
}

void saveCapture(const std::filesystem::path& path, const View& view, const Bytes& rgba,
                 const std::vector<Vec3>& positions) {
  if (path.extension()!=".borgvrcapture" || std::filesystem::is_symlink(path))
    throw std::runtime_error("expected a .borgvrcapture output file, not a symbolic link");
  if (positions.size()!=size_t(view.width)*view.height) throw std::runtime_error("invalid position count");
  std::ofstream out(path,std::ios::binary);
  auto little=[&](uint32_t n) {
    for (unsigned i=0;i<4;++i) out.put(char(n>>(8*i)));
  };
  out.write("BVRPOS1\n",8);
  little(view.width);
  little(view.height);
  little(0);
  writePNG(out,view,rgba);
  const auto length=uint32_t(std::streamoff(out.tellp())-20);
  for (auto i=length%4;i && i<4;++i) out.put(0);
  static_assert(sizeof(Vec3)==12);
  const uint32_t one=1;
  if (*reinterpret_cast<const unsigned char*>(&one)==1)
    out.write(reinterpret_cast<const char*>(positions.data()),std::streamsize(positions.size()*12));
  else for (const auto& point:positions) for (float f:point) {
    uint32_t bits;
    std::memcpy(&bits,&f,4);
    little(bits);
  }
  out.seekp(16);
  little(length);
  out.close();
  if (!out) throw std::runtime_error("cannot write "+path.u8string());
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
