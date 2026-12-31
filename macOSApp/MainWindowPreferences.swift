import Foundation

enum MainWindowPreferences {
  static let sceneID = "BorgVRMain"

  // Without a scene ID, SwiftUI included the entire view type and process-specific
  // addresses in the frame key. Only touch this app's old main-window entries.
  static func migrateLegacyFrames(in defaults: UserDefaults = .standard, domain: String? = Bundle.main.bundleIdentifier) {
    guard let domain, let values = defaults.persistentDomain(forName: domain) else { return }
    let oldKeys = values.keys.filter { key in
      key.hasPrefix("NSWindow Frame SwiftUI.WindowGroup<") &&
        (key.contains("BorgVR.ContentView,") || key.contains("BorgVR.ContentView>")) &&
        key.range(of: #">-1-AppWindow-[0-9]+$"#, options: .regularExpression) != nil
    }
    guard !oldKeys.isEmpty else { return }

    // Free space before writing a new key. Never replace the entire settings domain.
    for key in oldKeys { defaults.removeObject(forKey: key) }

    let mainKey = "NSWindow Frame \(sceneID)-AppWindow-1"
    guard values[mainKey] == nil else { return }
    // Defaults have no per-key timestamps. Only restore an unambiguous first window.
    let frames = Set(oldKeys.filter { $0.hasSuffix("-AppWindow-1") }.compactMap { values[$0] as? String })
    if frames.count == 1, let frame = frames.first, !frame.isEmpty {
      defaults.set(frame, forKey: mainKey)
    }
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
