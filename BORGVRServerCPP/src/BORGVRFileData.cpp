#include "BORGVRFileData.h"
#include "BORGVRDataBase.h"
#include "LZ4.h"

#include <cstring>

BORGVRFileData::BORGVRFileData(const std::string& filename)
  : metadata_(filename),
    mmf_(filename) {

  fullBrickSize_ = static_cast<size_t>(metadata_.fullBrickByteCount());
  if (fullBrickSize_ == 0) {
    throw BorgVRException(BorgVRDataErrorCode::InvalidArgument, "Computed fullBrickSize is 0.");
  }
}

void BORGVRFileData::getRawBrick(const BrickMetadata& brickMeta,
                                uint8_t* outputBuffer,
                                size_t outputCapacity) const {
  if (!outputBuffer) {
    throw BorgVRException(BorgVRDataErrorCode::InvalidArgument, "outputBuffer is null.");
  }
  const auto* src = storedBytes(brickMeta);
  if (size_t(brickMeta.size) > outputCapacity) {
    throw BorgVRException(BorgVRDataErrorCode::InvalidArgument, "outputBuffer too small for raw brick.");
  }
  std::memcpy(outputBuffer, src, size_t(brickMeta.size));
}

const uint8_t* BORGVRFileData::storedBytes(const BrickMetadata& brickMeta) const {
  if (brickMeta.size < 0 || brickMeta.offset < 0) {
    throw BorgVRException(BorgVRDataErrorCode::InvalidArgument, "Negative brick offset/size.");
  }
  const size_t size = static_cast<size_t>(brickMeta.size);
  const size_t off = static_cast<size_t>(brickMeta.offset);

  if (off > mmf_.size() || size > mmf_.size()-off) {
    throw BorgVRException(BorgVRDataErrorCode::IoError, "Brick range out of bounds of mapped file.");
  }

  return mmf_.data() + off;
}

void BORGVRFileData::getBrick(int index,
                             uint8_t* outputBuffer,
                             size_t outputCapacity) const {
  const auto& brickMeta = metadata_.getBrickMetadata(index);

  if (!outputBuffer) {
    throw BorgVRException(BorgVRDataErrorCode::InvalidArgument, "outputBuffer is null.");
  }

  if (outputCapacity < fullBrickSize_) {
    throw BorgVRException(BorgVRDataErrorCode::InvalidArgument, "outputBuffer too small for full brick.");
  }

  const auto* src = storedBytes(brickMeta);
  const size_t storedSize = static_cast<size_t>(brickMeta.size);

  if (metadata_.compression() && storedSize < fullBrickSize_) {
    const size_t outSize = lz4::decompressBrick(src, storedSize, outputBuffer, fullBrickSize_);
    if (outSize == 0) {
      throw BorgVRException(BorgVRDataErrorCode::DecompressionFailed, "LZ4 decompression failed.");
    }
    if (outSize != fullBrickSize_) {
      throw BorgVRException(BorgVRDataErrorCode::DecompressedSizeMismatch,
                            "Decompressed size mismatch (expected " + std::to_string(fullBrickSize_) +
                            ", got " + std::to_string(outSize) + ")");
    }
  } else {
    // Uncompressed (or already full-sized) brick: copy stored bytes.
    if (storedSize != fullBrickSize_) {
      throw BorgVRException(BorgVRDataErrorCode::InvalidArgument, "Invalid uncompressed brick size.");
    }
    std::memcpy(outputBuffer, src, storedSize);
  }
}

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
