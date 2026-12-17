#if os(macOS)
import Foundation

enum BorgVRAutomaticVolumeConversion {
  /// Probes readers rather than relying on an extension. Returns original inputs for cleanup.
  static func convert(
    source: URL, destination: URL, settings: BorgVRVolumeConversionSettings,
    logger: LoggerBase?, cancellationToken: BorgVRVolumeConversionCancellationToken,
    description: String? = nil, physicalSizeMeters: Vec3<Float>? = nil,
    provenance: [BORGVRProvenanceEntry] = [], toolIdentification: String = BORGVRToolIdentification.current,
    validateSources: @escaping ([URL]) throws -> Void
  ) throws -> [URL] {
    let isDirectory = try source.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true
    let cancellationCheck = { try cancellationToken.checkCancellation() }
    let request: (BorgVRVolumeConversionSource) -> BorgVRVolumeConversionRequest = {
      BorgVRVolumeConversionRequest(source: $0, destinationURL: destination,
        datasetDescription: description ?? source.deletingPathExtension().lastPathComponent,
        metaDescription: "", settings: settings, physicalSizeMeters: physicalSizeMeters,
        provenance: provenance + [BORGVRProvenanceEntry("Auto-import source: \(source.lastPathComponent)")],
        toolIdentification: toolIdentification)
    }
    var readers: [(String, () throws -> any VolumeFileParser)] = [
      ("Zarr", { try ZarrParser(filename: source.path, cancellationCheck: cancellationCheck) })
    ]
    if !isDirectory {
      readers += [
        ("QVIS", { try QVISParser(filename: source.path) }),
        ("NRRD", { try NRRDParser(filename: source.path, validateSource: { try validateSources([source, $0]) }) }),
        ("PVM", { try PVMParser(filename: source.path) }),
        ("IV3Dm", { try I3MParser(filename: source.path) }),
        ("UVF", { try UVFParser(filename: source.path, cancellationCheck: cancellationCheck,
          log: { logger?.info($0) }) }),
        ("VFF", { try VFFParser(filename: source.path, cancellationCheck: cancellationCheck,
          log: { logger?.info($0) }) })
      ]
      let preferred: String = switch source.pathExtension.lowercased() {
        case "dat": "QVIS"
        case "nrrd", "nhdr": "NRRD"
        case "pvm": "PVM"
        case "i3m", "zip": "IV3Dm"
        case "uvf": "UVF"
        case "vff": "VFF"
        default: "Zarr"
      }
      readers.sort { $0.0 == preferred && $1.0 != preferred }
    }
    for (name, read) in readers {
      try cancellationToken.checkCancellation()
      let parser: any VolumeFileParser
      do { parser = try read() }
      catch is CancellationError { throw CancellationError() }
      catch { logger?.dev("Auto-import: \(name) reader did not accept \(source.lastPathComponent)."); continue }
      defer {
        if parser.dataIsTempCopy { try? FileManager.default.removeItem(atPath: parser.absoluteFilename) }
      }
      let sources = [source] + parser.sourceFiles
      try validateSources(sources)
      logger?.info("Auto-import: reading \(source.lastPathComponent) as \(name).")
      try BorgVRVolumeConversionService.convert(request(.raw(BorgVRRawVolumeSource(
        url: URL(fileURLWithPath: parser.absoluteFilename), offset: parser.offset,
        size: parser.size, bytesPerComponent: parser.bytesPerComponent,
        componentCount: parser.components, voxelSpacing: parser.voxelSpacing,
        hasPhysicalVoxelSpacing: parser.hasPhysicalVoxelSpacing,
        channelInterpretation: parser.channelInterpretation
      ))), logger: logger, cancellationToken: cancellationToken)
      return sources
    }
    if isDirectory {
      try validateSources([source])
      // DICOM also conforms to UTType.image. Let the DICOM reader identify
      // the series before considering a generic image sequence.
      logger?.info("Auto-import: trying \(source.lastPathComponent) as DICOM.")
      try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
      do {
        let sources = try BorgVRVolumeConversionService.convertDICOMDirectory(source,
          request: request(.dicomDirectory(source)), stagedURL: destination,
          logger: logger, cancellationToken: cancellationToken)
        try validateSources(sources)
        return sources
      } catch DicomParser.DicomParsingError.noValidFilesFound {
        try cancellationToken.checkCancellation()
        let images = try BorgVRImageSequenceImporter.imageFiles(in: source)
        guard !images.isEmpty else { throw DicomParser.DicomParsingError.noValidFilesFound }
        try validateSources(images)
        logger?.info("Auto-import: reading \(source.lastPathComponent) as an image sequence (requires physical X/Y/Z size).")
        try BorgVRVolumeConversionService.convert(request(.imageSequence(source)),
          logger: logger, cancellationToken: cancellationToken)
        return [source]
      }
    }
    throw CocoaError(.fileReadCorruptFile)
  }
}
#endif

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
