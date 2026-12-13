import Foundation

@main
struct PVMMetadataTests {
  static func main() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("fixture.pvm")
    func write(_ text: String, terminate: Bool = true) throws {
      var data = Data("PVM3\n1 1 1\n1 1 1\n1\n".utf8)
      data.append(42)
      data.append(contentsOf: text.utf8)
      if terminate { data.append(contentsOf: [0, 0, 0, 0]) }
      try data.write(to: file)
    }
    let longCredit = String(repeating: "Official attribution and acquisition details. ", count: 30)
    try write(longCredit)
    let parser = try PVMParser(filename: file.path)
    precondition(parser.datasetDescription == longCredit, "Long PVM3 attribution was truncated")
    try write(String(repeating: "x", count: (1 << 20) + 1))
    do {
      _ = try PVMParser(filename: file.path)
      preconditionFailure("Oversized metadata accepted")
    } catch PVMParser.Error.invalidHeader { }
    try write("Missing terminator", terminate: false)
    do {
      _ = try PVMParser(filename: file.path)
      preconditionFailure("Unterminated metadata accepted")
    } catch PVMParser.Error.invalidHeader { }
    print("PVM3 metadata tests passed (long attributions, bounded size, terminators).")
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
