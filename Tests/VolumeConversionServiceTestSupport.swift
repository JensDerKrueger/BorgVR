import Foundation

enum DicomParser {
  static var decodedVolumes: [URL: DicomVolume] = [:]
  typealias DicomOrientation = BorgVRVolumeOrientation

  struct DicomVolume {
    var sourceFiles: [URL] = []
    let voxelData: Data
    let width: Int
    let height: Int
    let depth: Int
    let bytesPerVoxel: Int
    let voxelSpacing: Vec3<Float>
    let orientation: DicomOrientation?
    let origin: Vec3<Float>?
    let frameOfReferenceUID: String?
    let isSigned: Bool
    let pixelPaddingValue: Int32?
    let modality: String?
    let patientName: String?
    let seriesDate: String?
    var provenance: [DicomProvenanceMetadata.Event] = []
    var hasPhysicalVoxelSpacing = true
  }

  enum DicomParsingError: Swift.Error {
    case noValidFilesFound
  }

  static func decodeVolume(
    from urls: [URL],
    logger: LoggerBase?,
    cancellationToken: BorgVRVolumeConversionCancellationToken?
  ) throws -> DicomVolume {
    if let volume = urls.compactMap({ decodedVolumes[$0.resolvingSymlinksInPath().standardizedFileURL] }).first { return volume }
    throw DicomParsingError.noValidFilesFound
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
