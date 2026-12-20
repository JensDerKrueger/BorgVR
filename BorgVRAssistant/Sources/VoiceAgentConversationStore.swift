import CryptoKit
import Foundation

/// Implemented by the host. The assistant does not own the application's keychain policy.
public protocol AssistantSecretStore {
  static func string(account: String) throws -> String?
  static func setString(_ value: String, account: String) throws
  static func delete(account: String) throws
}

/// One opt-in local conversation. The encryption key is not backed up or shared.
struct VoiceAgentConversationStore {
  typealias History = VoiceAgentCommandHistory<VoiceAgentContext?>
  private struct Archive: Codable {
    let version: Int
    let owner: UUID
    let history: History
  }

  let file: URL
  private let cipher: AssistantArchiveCipher
  private static let maximumBytes = 3 * 1024 * 1024

  init(secrets: any AssistantSecretStore.Type,
       file: URL = URL.applicationSupportDirectory.appending(path: "BorgVR/AssistantConversation/conversation.sealed"),
       keyAccount: String = "voice-agent-conversation-key") {
    self.file = file
    self.cipher = AssistantArchiveCipher(secrets: secrets, keyAccount: keyAccount)
  }

  func load(owner: UUID) throws -> History? {
    let handle: FileHandle
    do {
      handle = try FileHandle(forReadingFrom: file)
    } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
      return nil
    }
    defer { try? handle.close() }
    let sealed = try handle.read(upToCount: Self.maximumBytes + 1) ?? Data()
    guard sealed.count <= Self.maximumBytes else {
      throw VoiceAgentError.protocolViolation
    }
    let plaintext = try cipher.open(sealed)
    let archive = try JSONDecoder().decode(Archive.self, from: plaintext)
    guard archive.version == 1 else { throw VoiceAgentError.protocolViolation }
    return archive.owner == owner ? archive.history : nil
  }

  func save(_ history: History, owner: UUID) throws {
    guard !history.isEmpty else { return }
    let data = try JSONEncoder().encode(Archive(version: 1, owner: owner, history: history))
    let sealed = try cipher.seal(data)
    guard sealed.count <= Self.maximumBytes else { throw VoiceAgentError.protocolViolation }
    let directory = file.deletingLastPathComponent()
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                            attributes: [.posixPermissions: 0o700])
    var excluded = directory
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    try excluded.setResourceValues(values)
    try sealed.write(to: file, options: .atomic)
  }

  func remove() throws {
    do { try FileManager.default.removeItem(at: file) }
    catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {}
    // A dormant key does not retain conversation data, but rotate it with the archive.
    try cipher.removeKey()
  }
}

struct AssistantArchiveCipher {
  let secrets: any AssistantSecretStore.Type
  let keyAccount: String

  func removeKey() throws { try secrets.delete(account: keyAccount) }

  func open(_ data: Data) throws -> Data {
    guard let key = try encryptionKey(create: false) else { throw VoiceAgentError.protocolViolation }
    return try AES.GCM.open(AES.GCM.SealedBox(combined: data), using: key)
  }

  func seal(_ data: Data) throws -> Data {
    guard let key = try encryptionKey(create: true),
          let sealed = try AES.GCM.seal(data, using: key).combined else { throw VoiceAgentError.protocolViolation }
    return sealed
  }

  private func encryptionKey(create: Bool) throws -> SymmetricKey? {
    if let saved = try secrets.string(account: keyAccount) {
      guard let data = Data(base64Encoded: saved), data.count == 32 else { throw VoiceAgentError.protocolViolation }
      return SymmetricKey(data: data)
    }
    guard create else { return nil }
    let key = SymmetricKey(size: .bits256)
    let raw = key.withUnsafeBytes { Data($0).base64EncodedString() }
    try secrets.setString(raw, account: keyAccount)
    return key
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
