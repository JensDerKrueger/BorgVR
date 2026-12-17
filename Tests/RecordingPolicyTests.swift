import Foundation
@testable import BorgVR

#if os(visionOS)
@main
#endif
@MainActor
enum RecordingPolicyTests {
  static func main() throws {
    #if os(visionOS)
    let values = StoredAppModel.values
    #else
    let values = AppSettings.values
    #endif
    let recorded = BorgVRSettingsStore.recordingKeys
    let local = BorgVRSettingsStore.localOnlyRecordingKeys
    let missing = Set(values.keys).subtracting(recorded).subtracting(local)
    precondition(missing.isEmpty, "Unclassified settings: \(missing.sorted())")
    precondition(recorded.isDisjoint(with: local), "Recording policies overlap")

    let suite = "BorgVR.RecordingTests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = BorgVRSettingsStore(defaultValues: values, defaults: defaults)
    let data = try store.exportForRecording()
    let archive = try JSONSerialization.jsonObject(with: data) as? [String: Any]
    guard let settings = archive?["settings"] as? [String: Any] else {
      fatalError("Missing recorded settings")
    }
    let expected = Set(values.keys).subtracting(local)
    precondition(Set(settings.keys) == expected, "Unexpected recording keys: \(expected.symmetricDifference(settings.keys))")
    print("Recording policy passed for \(values.count) settings")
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
