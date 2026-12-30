import CommonCrypto
import CryptoKit
import Foundation

/// Portable values only. Device-specific Keychain accounts never come from the file.
struct VoiceProfileArchive: Codable, Sendable {
  struct Entry: Codable, Sendable {
    let provider: VoiceAgentModelProvider
    let name: String
    let address: String?
    let model: String?
    let sharesImages: Bool
    let certificate: Data?
    let accessToken: String?

    @MainActor
    func profile() throws -> VoiceAgentProfile {
      var draft = VoiceAgentProfile(provider: provider, name: name)
      draft.sharesImages = sharesImages
      switch provider {
      case .openAI:
        guard address == nil, certificate == nil, let model else { throw ArchiveError.invalid }
        draft.model = model
      case .vllm:
        guard let address, model == nil else { throw ArchiveError.invalid }
        draft.address = address
        if let certificate {
          draft.certificate = try VoiceAgentTLS.certificateData(certificate)
          draft.certificateOrigin = draft.origin
        }
      }
      guard name.count <= 100, draft.isConfigured else { throw ArchiveError.invalid }
      if let accessToken { try VoiceAgentEndpoint.validateToken(accessToken) }
      return draft
    }
  }

  let entries: [Entry]
  let selected: Int
  let assignments: [String: Int]

  enum ArchiveError: LocalizedError {
    case invalid, unlock, encryption, capacity

    var errorDescription: String? {
      switch self {
      case .invalid: voiceAgentText("Invalid or unsupported model profile file.")
      case .unlock: voiceAgentText("Incorrect password or damaged profile file.")
      case .encryption: voiceAgentText("Could not encrypt model profiles.")
      case .capacity: voiceAgentText("The import would exceed the model profile limit.")
      }
    }
  }

  @MainActor
  func validatedProfiles() throws -> [VoiceAgentProfile] {
    guard !entries.isEmpty, entries.count <= VoiceAgentSettings.maximumProfiles,
          entries.indices.contains(selected),
          assignments.allSatisfy({ VoiceAgentSettings.ModelRole(rawValue: $0.key) != nil && entries.indices.contains($0.value) })
    else { throw ArchiveError.invalid }
    return try entries.map { try $0.profile() }
  }

  struct File: Codable, Sendable {
    static let maximumBytes = 6 * 1024 * 1024
    private static let identifier = "BorgVR.ModelProfiles.v1"
    private let format: String
    private let profiles: VoiceProfileArchive?
    private let salt: Data?
    private let sealed: Data?

    var encrypted: Bool { sealed != nil }

    static func read(_ data: Data) throws -> File {
      guard data.count <= maximumBytes, let file = try? JSONDecoder().decode(Self.self, from: data),
            file.format == identifier,
            (file.profiles != nil && file.salt == nil && file.sealed == nil) ||
            (file.profiles == nil && file.salt?.count == 16 && file.sealed != nil)
      else { throw ArchiveError.invalid }
      return file
    }

    static func encode(_ archive: VoiceProfileArchive, password: String?) throws -> Data {
      let encoder = JSONEncoder()
      let file: Self
      if let password {
        let salt = SymmetricKey(size: .bits128).withUnsafeBytes { Data($0) }
        let key = try deriveKey(password, salt: salt)
        let box = try AES.GCM.seal(encoder.encode(archive), using: key, authenticating: Data(identifier.utf8))
        guard let combined = box.combined else { throw ArchiveError.encryption }
        file = Self(format: identifier, profiles: nil, salt: salt, sealed: combined)
      } else {
        file = Self(format: identifier, profiles: archive, salt: nil, sealed: nil)
      }
      encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
      let data = try encoder.encode(file)
      guard data.count <= maximumBytes else { throw ArchiveError.capacity }
      return data
    }

    func open(password: String) throws -> VoiceProfileArchive {
      if let profiles { return profiles }
      guard let sealed, let salt,
            let key = try? Self.deriveKey(password, salt: salt),
            let box = try? AES.GCM.SealedBox(combined: sealed),
            let data = try? AES.GCM.open(box, using: key, authenticating: Data(Self.identifier.utf8)),
            let archive = try? JSONDecoder().decode(VoiceProfileArchive.self, from: data)
      else { throw ArchiveError.unlock }
      return archive
    }

    // The v1 format fixes the KDF parameters; file contents cannot increase the cost.
    private static func deriveKey(_ password: String, salt: Data) throws -> SymmetricKey {
      let passphrase = password.precomposedStringWithCanonicalMapping
      guard !passphrase.isEmpty else { throw ArchiveError.encryption }
      var bytes = [UInt8](repeating: 0, count: 32)
      defer { _ = bytes.withUnsafeMutableBytes { $0.initializeMemory(as: UInt8.self, repeating: 0) } }
      let status = salt.withUnsafeBytes { buffer in
        CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), passphrase, passphrase.utf8.count,
                              buffer.bindMemory(to: UInt8.self).baseAddress, salt.count,
                              CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), 600_000, &bytes, 32)
      }
      guard status == kCCSuccess else { throw ArchiveError.encryption }
      return SymmetricKey(data: bytes)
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
