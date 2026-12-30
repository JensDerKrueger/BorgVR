import SwiftUI
import UniformTypeIdentifiers

private struct ProfileDocument: Transferable {
  let data: Data

  static var transferRepresentation: some TransferRepresentation {
    DataRepresentation(exportedContentType: .json) { $0.data }
  }
}

struct VoiceProfileTransfer: View {
  private struct Transfer: Identifiable {
    let id = UUID()
    let file: VoiceProfileArchive.File?
  }

  @ObservedObject var settings: VoiceAgentSettings
  @State private var choosing = false
  @State private var transfer: Transfer?
  @State private var errorText: String?

  var body: some View {
    #if os(macOS)
    let importLabel = voiceAgentText("Import")
    let exportLabel = voiceAgentText("Export")
    #else
    let importLabel = voiceAgentText("Import model profiles")
    let exportLabel = voiceAgentText("Export model profiles")
    #endif
    Button(importLabel, systemImage: "square.and.arrow.down") {
      errorText = nil
      choosing = true
    }
    .help(voiceAgentText("Import model profiles"))
    .fileImporter(isPresented: $choosing, allowedContentTypes: [.json]) { result in
      do {
        let data = try VoiceAgentModelProfileEditor.readFile(result.get(), limit: VoiceProfileArchive.File.maximumBytes)
        transfer = Transfer(file: try .read(data))
      } catch {
        errorText = error.localizedDescription
      }
    }
    .sheet(item: $transfer) { item in
      ProfileTransferSheet(settings: settings, file: item.file)
    }
    .alert(voiceAgentText("Import failed"), isPresented: Binding(
      get: { errorText != nil }, set: { if !$0 { errorText = nil } }
    )) {
      Button(voiceAgentText("OK")) { errorText = nil }
    } message: { Text(errorText ?? "") }
    Button(exportLabel, systemImage: "square.and.arrow.up") {
      errorText = nil
      transfer = Transfer(file: nil)
    }
    .help(voiceAgentText("Export model profiles"))
    .disabled(settings.profiles.isEmpty)
  }
}

private struct ProfileTransferSheet: View {
  @Environment(\.dismiss) private var dismiss
  @ObservedObject var settings: VoiceAgentSettings
  let file: VoiceProfileArchive.File?
  @State private var archive: VoiceProfileArchive?
  @State private var preview: [VoiceAgentProfile] = []
  @State private var includeTokens = false
  @State private var encrypt = true
  @State private var password = ""
  @State private var confirmation = ""
  @State private var busy = false
  @State private var errorText: String?
  @State private var confirmPlaintext = false
  @State private var document: ProfileDocument?
  @State private var saving = false

  private var canProceed: Bool {
    if let file { return archive != nil || (file.encrypted && !password.isEmpty) }
    return !encrypt || (!password.isEmpty && password == confirmation)
  }

  var body: some View {
    NavigationStack {
      Form {
        if let file {
          if let archive {
            Text(voiceAgentText("Existing profiles and access tokens will be kept. Only import files you trust."))
            ForEach(Array(preview.enumerated()), id: \.element.id) { index, profile in
              VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: profile.selectionTitle).font(.headline)
                Text(verbatim: profile.origin ?? "").font(.callout).textSelection(.enabled)
                if archive.entries[index].accessToken != nil {
                  Label(voiceAgentText("Access token"), systemImage: "key")
                }
                if !profile.trustedCertificate.isEmpty {
                  Label(voiceAgentText("Server certificate"), systemImage: "checkmark.shield")
                }
                if profile.sharesImages {
                  Label(voiceAgentText("Share render images"), systemImage: "photo")
                }
              }
              .font(.caption)
            }
          } else if file.encrypted {
            SecureField(voiceAgentText("Password"), text: $password)
          }
        } else {
          Toggle(voiceAgentText("Include access tokens"), isOn: $includeTokens)
          Toggle(voiceAgentText("Encrypt export"), isOn: $encrypt)
          if encrypt {
            SecureField(voiceAgentText("Password"), text: $password)
            SecureField(voiceAgentText("Confirm password"), text: $confirmation)
            if !confirmation.isEmpty && confirmation != password {
              Text(voiceAgentText("Passwords do not match.")).foregroundStyle(.red)
            }
          } else if includeTokens {
            Label(voiceAgentText("Anyone with the file can read and use the access tokens."),
                  systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
          }
        }
        if busy { ProgressView().controlSize(.small) }
        if let errorText { Text(errorText).foregroundStyle(.red) }
      }
      .formStyle(.grouped)
      .disabled(busy)
      .navigationTitle(voiceAgentText(file == nil ? "Export model profiles" : "Import model profiles"))
      .safeAreaInset(edge: .bottom) {
        HStack {
          Button(voiceAgentText("Cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
          Spacer()
          Button(voiceAgentText(file == nil ? "Export" : archive == nil ? "Unlock" : "Import")) {
            if let archive {
              do { try settings.importProfiles(archive); dismiss() }
              catch { errorText = error.localizedDescription }
            } else if let file {
              unlock(file)
            } else if !encrypt && includeTokens {
              confirmPlaintext = true
            } else {
              prepareExport()
            }
          }
          .buttonStyle(.borderedProminent)
          .keyboardShortcut(.defaultAction)
          .disabled(!canProceed)
        }
        .disabled(busy)
        .padding()
        .background(.bar)
      }
    }
    #if os(macOS)
    .frame(minWidth: 450, idealWidth: 500, minHeight: 340, idealHeight: 440)
    #endif
    .interactiveDismissDisabled(busy)
    .onAppear {
      if let file, !file.encrypted, archive == nil { unlock(file) }
    }
    .alert(voiceAgentText("Export access tokens without encryption?"), isPresented: $confirmPlaintext) {
      Button(voiceAgentText("Cancel"), role: .cancel) {}
      Button(voiceAgentText("Export"), role: .destructive) { prepareExport() }
    } message: {
      Text(voiceAgentText("Anyone with the file can read and use the access tokens."))
    }
    .fileExporter(isPresented: $saving, item: document, contentTypes: [.json],
                  defaultFilename: "BorgVR-ModelProfiles") { result in
      document = nil
      switch result {
      case .success: dismiss()
      case .failure(let error): errorText = error.localizedDescription
      }
    } onCancellation: {
      document = nil
    }
  }

  private func prepareExport() {
    busy = true
    errorText = nil
    let passphrase = encrypt ? password : nil
    Task {
      defer { busy = false }
      do {
        let profiles = try settings.profileArchive(includeTokens: includeTokens)
        let data = try await Task.detached {
          try VoiceProfileArchive.File.encode(profiles, password: passphrase)
        }.value
        document = ProfileDocument(data: data)
        saving = true
      } catch { errorText = error.localizedDescription }
    }
  }

  private func unlock(_ file: VoiceProfileArchive.File) {
    busy = true
    errorText = nil
    let passphrase = password
    Task {
      defer { busy = false }
      do {
        let decoded = try await Task.detached { try file.open(password: passphrase) }.value
        preview = try decoded.validatedProfiles()
        archive = decoded
        password = ""
      } catch { errorText = error.localizedDescription }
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
