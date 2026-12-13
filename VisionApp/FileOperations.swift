import Foundation

func copyFile(from sourceURL: URL, toDir destinationDirURL: URL, logger: GUILogger?) -> URL? {
  let destinationURL = destinationDirURL.appendingPathComponent(sourceURL.lastPathComponent)
  let fileManager = FileManager.default
  do {
    let destinationDirectory = destinationURL.deletingLastPathComponent()
    if !fileManager.fileExists(atPath: destinationDirectory.path) {
      try fileManager.createDirectory(at: destinationDirectory, withIntermediateDirectories: true)
    }
    if fileManager.fileExists(atPath: destinationURL.path) {
      try fileManager.removeItem(at: destinationURL)
    }
    try fileManager.copyItem(at: sourceURL, to: destinationURL)
    logger?.info(String(localized: "File copied successfully", table: "ImportMessages"))
    return destinationURL
  } catch {
    logger?.error(String(format: String(localized: "Error copying file: %@", table: "ImportMessages"), error.localizedDescription))
    return nil
  }
}

func findLocalDataset(id: String) -> (url: URL, source: RuntimeAppModel.DatasetSource)? {
  let localDatasets = listLocalDatasets()
  if let match = localDatasets.first(where: { $0.0 == id }) {
    return (match.1, match.2)
  }
  return nil
}

private func listLocalDatasets() -> [(String, URL, RuntimeAppModel.DatasetSource)] {
  var datasets: [(String, URL, RuntimeAppModel.DatasetSource)] = []

  if let datasetURLs = Bundle.main.urls(forResourcesWithExtension: "data", subdirectory: nil) {
    for url in datasetURLs {
      if let data = try? BORGVRMetaData(url: url) {
        datasets.append((
          data.uniqueID,
          url,
          .builtIn
        ))
      }
    }
  }

  let fileManager = FileManager.default
  if let documentsURL = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first {
    if let files = try? fileManager.contentsOfDirectory(at: documentsURL, includingPropertiesForKeys: nil) {
      let datasetURLs = files.filter { $0.pathExtension.lowercased() == "data" }
      for url in datasetURLs {
        if let data = try? BORGVRMetaData(url: url) {
          datasets.append((
            data.uniqueID,
            url,
            .local
          ))
        }
      }
    }
  }

  return datasets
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
