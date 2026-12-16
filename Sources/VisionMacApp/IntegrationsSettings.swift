import SwiftUI
import VisionHarnessCore

// MARK: - Settings ▸ Integrations
//
// ElevenLabs and Meshy: the user's own API key for each, kept in the Keychain. A key is typed into a secure field,
// shown afterwards only as its last four characters, tested against the service's cheapest call off the main thread,
// and removed with one button. While a key is saved, its tool is offered to the agent; the key itself never is.

struct IntegrationsSettings: View {
    var body: some View {
        Form {
            Section {
                Text("Your own accounts with services the agent can use besides its model. Keys stay in the Keychain on this Mac: the agent gets the tools, never the keys, and each use spends from your account.")
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(Integration.allCases) { integration in
                IntegrationSection(integration: integration)
            }
        }
        .formStyle(.grouped)
    }
}

private struct IntegrationSection: View {
    let integration: Integration
    @Environment(AppModel.self) private var model
    @State private var draft = ""
    /// The saved key's last four characters, read off the main thread.
    @State private var masked: String?
    @State private var problem: String?
    @State private var testing = false
    @State private var result: IntegrationCheck?
    @State private var confirmingRemove = false

    private var configured: Bool { model.config.configuredIntegrations.contains(integration) }

    var body: some View {
        Section {
            Text(integration.summary)
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if configured {
                LabeledContent("API key") {
                    HStack(spacing: 8) {
                        Text(masked ?? "Saved")
                            .font(.system(.body, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .accessibilityLabel("Saved key ending \(masked.map { String($0.suffix(4)) } ?? "")")
                        Button(testing ? "Testing…" : "Test") { test() }
                            .disabled(testing)
                        Button("Remove", role: .destructive) { confirmingRemove = true }
                    }
                }
            }
            HStack {
                SecureField(configured ? "Replace the key" : "API key", text: $draft)
                    .textContentType(.password)
                    .onSubmit(save)
                Button("Save", action: save)
                    .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            if let problem {
                Label(problem, systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let result {
                Label(result.message, systemImage: result.ok ? "checkmark.circle" : "xmark.octagon")
                    .font(.caption).foregroundStyle(result.ok ? Color.green : Color.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            HStack {
                Text(integration.keyHint)
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                Link("Get a key…", destination: integration.keyPage)
                    .font(.caption)
            }
        } header: {
            HStack {
                Text(integration.displayName)
                if configured {
                    Text("· \(integration.toolName)")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .task(id: configured) { await loadMask() }
        .confirmationDialog("Remove the \(integration.displayName) key?", isPresented: $confirmingRemove) {
            Button("Remove Key", role: .destructive) { remove() }
        } message: {
            Text("It's deleted from the Keychain and the agent loses \(integration.toolName). You can paste it again later.")
        }
    }

    private func loadMask() async {
        guard configured else {
            masked = nil
            return
        }
        let keys = model.config.integrationKeys, integration = integration
        masked = await Task.detached(priority: .userInitiated) {
            keys.key(for: integration).map(Integration.mask)
        }.value
    }

    private func save() {
        let key = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return }
        if let found = Integration.keyProblem(key, for: integration) {
            problem = found
            return
        }
        problem = nil
        model.config.setIntegrationKey(key, for: integration)
        forgetAccountDetails()
        draft = ""
        masked = Integration.mask(key)
        test()
    }

    private func remove() {
        model.config.setIntegrationKey(nil, for: integration)
        forgetAccountDetails()
        masked = nil
        result = nil
        problem = nil
    }

    /// A new or removed key may be another account's: its remembered voice list goes, and is listed again from the
    /// new key when the voice picker next appears.
    private func forgetAccountDetails() {
        if integration == .elevenLabs { ReadAloudSettings.cachedVoices = [] }
    }

    /// Ask the service whether the saved key works (off the main thread), and show what it said.
    private func test() {
        testing = true
        result = nil
        let keys = model.config.integrationKeys, integration = integration
        Task {
            let check = await Task.detached(priority: .userInitiated) { () -> IntegrationCheck in
                guard let key = keys.key(for: integration) else {
                    return IntegrationCheck(ok: false, message: "No key is saved.")
                }
                return await IntegrationCheck.run(integration, key: key)
            }.value
            testing = false
            result = check
        }
    }
}

// MARK: - Settings ▸ General ▸ Voice: the ElevenLabs voice

/// The voice and model Read Aloud uses with ElevenLabs. The account's voices are listed from ElevenLabs (off the main
/// thread) and remembered, so the picker has them straight away next time.
struct ElevenLabsVoiceSettings: View {
    @Environment(AppModel.self) private var model
    @AppStorage(ReadAloudSettings.elevenLabsVoiceKey) private var voiceID = ""
    @AppStorage(ReadAloudSettings.elevenLabsVoiceNameKey) private var voiceName = ""
    @AppStorage(ReadAloudSettings.elevenLabsModelKey) private var modelID = ElevenLabsClient.defaultModel
    @State private var voices: [ElevenLabsVoice] = ReadAloudSettings.cachedVoices
    @State private var loading = false
    @State private var failure: String?

    private var configured: Bool { model.config.configuredIntegrations.contains(.elevenLabs) }

    var body: some View {
        if !configured {
            HStack {
                Text("Add an ElevenLabs key in Integrations to use its voices. Until then the system voice reads.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                Button("Integrations…") { model.settingsTab = .integrations }
            }
        } else {
            Picker("ElevenLabs voice", selection: Binding(
                get: { voiceID },
                set: { id in
                    voiceID = id
                    voiceName = voices.first { $0.id == id }?.name ?? ""
                })) {
                Text("Default (\(ElevenLabsClient.fallbackVoice.name))").tag("")
                ForEach(voices) { voice in
                    Text(voice.category.map { "\(voice.name) · \($0)" } ?? voice.name).tag(voice.id)
                }
                if !voiceID.isEmpty, !voices.contains(where: { $0.id == voiceID }) {
                    Text(voiceName.isEmpty ? voiceID : voiceName).tag(voiceID)
                }
            }
            Picker("ElevenLabs model", selection: $modelID) {
                ForEach(ElevenLabsClient.models) { option in
                    Text(option.name).tag(option.id)
                }
            }
            HStack {
                Text(failure ?? "Each reply read uses one ElevenLabs character per character of text. If a request fails, the system voice reads instead.")
                    .font(.caption).foregroundStyle(failure == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(Color.orange))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                Button(loading ? "Listing…" : "Refresh Voices") { Task { await loadVoices() } }
                    .disabled(loading)
            }
            .task(id: configured) {
                if voices.isEmpty { await loadVoices() }
            }
        }
    }

    private func loadVoices() async {
        loading = true
        failure = nil
        let keys = model.config.integrationKeys
        let outcome = await Task.detached(priority: .userInitiated) { () -> Result<[ElevenLabsVoice], IntegrationError> in
            guard let key = keys.key(for: .elevenLabs) else { return .failure(IntegrationError("No ElevenLabs key is saved.")) }
            do {
                return .success(try await ElevenLabsClient(key: key).voices())
            } catch let error as IntegrationError {
                return .failure(error)
            } catch {
                return .failure(IntegrationError(error.localizedDescription))
            }
        }.value
        loading = false
        switch outcome {
        case .success(let list):
            voices = list
            ReadAloudSettings.cachedVoices = list
            if let chosen = list.first(where: { $0.id == voiceID }) { voiceName = chosen.name }
        case .failure(let error):
            failure = "Couldn't list voices: \(error.message)"
        }
    }
}
