import Foundation

let usage = """
Usage: borgvr_v5_to_v6 <input.data> <output.data>
       borgvr_v5_to_v6 --in-place <input.data>
Reads extended v5 or v6. Preserves UUID, brick payloads, layout and provenance.
Close the dataset first. In-place replacement does not keep a backup.
"""

func upgrade(input: URL, output: URL, inPlace: Bool) throws {
  let fm = FileManager.default
  let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey, .fileSizeKey]
  let original = try input.resourceValues(forKeys: keys)
  guard input.pathExtension.lowercased() == "data", output.pathExtension.lowercased() == "data",
        original.isRegularFile == true, original.isSymbolicLink == false else {
    throw BORGVRError.other("Expected regular .data files.")
  }
  if !inPlace && fm.fileExists(atPath: output.path) {
    throw BORGVRError.other("Output already exists. Choose a new path.")
  }
  let temp = output.deletingLastPathComponent().appendingPathComponent(".borgvr-\(UUID()).tmp")
  try fm.copyItem(at: input, to: temp)
  defer { try? fm.removeItem(at: temp) }
  let metadata = try BORGVRMetaData(filename: temp.path)
  let version = metadata.formatVersion
  let start = ContinuousClock.now
  if metadata.channelInterpretation == .independentChannels && !metadata.supportsHistogram {
    throw BORGVRError.other("Cannot histogram non-finite ranges or more than 128 scalar channels.")
  }
  let source = try BORGVRFileData(filename: temp.path, metadata: metadata)
  let histogram = try BorgVRHistogramBuilder.compute(metadata, source: source)
  metadata.setHistogram(histogram)
  try metadata.setGradientBounds(BorgVRHistogramBuilder.gradientBounds(metadata, source: source))
  let handle = try FileHandle(forUpdating: temp)
  defer { try? handle.close() }
  guard let offset = try handle.read(upToCount: 8), offset.count == 8 else {
    throw BORGVRError.other("Missing metadata offset.")
  }
  try handle.seek(toOffset: offset.withUnsafeBytes { $0.loadUnaligned(as: UInt64.self).littleEndian })
  try handle.write(contentsOf: metadata.toData())
  try handle.truncate(atOffset: handle.offset())
  try handle.synchronize()
  try handle.close()
  let saved = try BORGVRMetaData(filename: temp.path)
  guard saved.formatVersion == 6, saved.hasSameStoredVolume(as: metadata),
        zip(saved.brickMetadata, metadata.brickMetadata).allSatisfy({ $0.gradientBounds == $1.gradientBounds }),
        saved.histogram == histogram else { throw BORGVRError.other("Upgrade verification failed.") }
  if inPlace {
    let current = try URL(fileURLWithPath: input.path).resourceValues(forKeys: keys)
    guard current.isSymbolicLink == false, current.fileSize == original.fileSize,
          current.contentModificationDate == original.contentModificationDate else {
      throw BORGVRError.other("Source changed during upgrade.")
    }
    _ = try fm.replaceItemAt(output, withItemAt: temp)
  } else {
    try fm.moveItem(at: temp, to: output)
  }
  print("v\(version) -> v6: \(output.path) (\(histogram == nil ? "color" : "value/gradient histogram and brick gradient ranges"), \(start.duration(to: .now)))")
}

let args = CommandLine.arguments
if args.count == 2, ["--help", "-h"].contains(args[1]) { print(usage); exit(0) }
guard args.count == 3 else { print(usage); exit(2) }
do {
  let inPlace = args[1] == "--in-place"
  let input = URL(fileURLWithPath: inPlace ? args[2] : args[1]).standardizedFileURL
  try upgrade(input: input, output: inPlace ? input : URL(fileURLWithPath: args[2]), inPlace: inPlace)
} catch {
  FileHandle.standardError.write(Data("Upgrade failed: \(error.localizedDescription)\n".utf8))
  exit(1)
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
