import Foundation

protocol LoggerBase {
  func progress(_ message: String, _ progress: Double)
  func warning(_ message: String)
}

final class BorgVRVolumeConversionCancellationToken {
  func checkCancellation() throws {}
}

private enum DICOMCodecStubError: Error {
  case unavailable
}

final class Jpeg2000Reader {
  struct Image {
    let width: Int
    let height: Int
    let pixels: [UInt8]
  }

  init(referenceStoredBitsForNormalization: Int? = nil) {}

  func read(data: Data) throws -> Image {
    throw DICOMCodecStubError.unavailable
  }
}

struct JpegLosslessImage {
  let pixels: [UInt8]
}

final class JpegLosslessReader {
  init() {}

  func read(data: Data) throws -> JpegLosslessImage {
    throw DICOMCodecStubError.unavailable
  }
}

/*
 Copyright (c) 2026 Computer Graphics and Visualization Group, University of
 Duisburg-Essen

 Permission is hereby granted, free of charge, to any person obtaining a copy of
 this software and associated documentation files (the "Software"), to deal in
 the Software without restriction, including without limitation the rights to
 use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of
 the Software, and to permit persons to whom the Software is furnished to do so,
 subject to the following conditions:

 The above copyright notice and this permission notice shall be included in all
 copies or substantial portions of the Software.

 THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
 IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS
 FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR
 COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER
 IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION
 WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.
 */
