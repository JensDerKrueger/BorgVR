#pragma once

#include <cstddef>
#include <cstdint>

namespace lz4 {
// Maximum destination size needed by compressBlock.
size_t compressBlockBound(size_t srcSize);

// Compress a raw LZ4 *block* (not the framed format).
// Returns the number of bytes written to dst, or 0 on error.
size_t compressBlock(const uint8_t* src, size_t srcSize, uint8_t* dst, size_t dstCapacity);

// Decompress a raw LZ4 *block* (not the framed format).
// Returns the number of bytes written to dst, or 0 on error.
size_t decompressBlock(const uint8_t* src, size_t srcSize, uint8_t* dst, size_t dstCapacity);

// Bricks may use Apple's COMPRESSION_LZ4 framing instead of a raw block.
size_t decompressBrick(const uint8_t* src, size_t srcSize, uint8_t* dst, size_t dstCapacity);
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
