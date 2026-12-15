import Foundation
import VisionHarnessCore

// MARK: - The harness's Guardian connection
//
// One per app. Holds the client and the session, persists the session token
// in the Keychain (under the app's own service, like every other secret),
// and does the work the harness needs: sign in/out, sync prompts up, and the
// settings page's actions (pull skills, export/import chats, upload projects).

@MainActor
@Observable
public final class GuardianService {
    /// Where the deployment lives (the wizard's address field).
    public static let defaultURL = "https://guardian.503cm.com"

    public private(set) var client: GuardianClient?
    /// The signed-in user for the UI ("Signed in as …").
    public private(set) var accountEmail: String?
    public private(set) var lastError: String?
    /// Set when a sign-in stopped at the 2FA step: the challenge from
    /// Guardian is held here until `verifyTwoFactor(code:)` completes (or
    /// another sign-in replaces it). The settings UI shows the code field.
    public private(set) var pendingTwoFactorChallenge: String?
    /// The email of the sign-in waiting on its 2FA code.
    public private(set) var pendingTwoFactorEmail: String?
    /// The transport whose ETA cache Guardian's shared samples blend into.
    /// Set by AppModel after both are constructed.
    @ObservationIgnored public weak var transport: AppTransport?

    /// Prompts already pushed, so a prompt is never synced twice — and the order they went up in, so the list can
    /// be capped (oldest first out) instead of growing with every prompt ever sent.
    @ObservationIgnored private var pushedPromptIDs: Set<String> = []
    @ObservationIgnored private var pushedOrder: [String] = []
    @ObservationIgnored private let pushedFile: URL
    /// The most prompt ids remembered. A prompt is synced right after it is sent, so only recent ones matter.
    nonisolated static let pushedCap = 10_000
    /// Writes the pushed list off the main thread, in order.
    @ObservationIgnored private let io = DispatchQueue(label: "guardian.pushed-prompts", qos: .utility)

    public init(appSupport: URL, secrets: any SecretStore = AppSecrets.keychain) {
        pushedFile = appSupport.appendingPathComponent("guardian-pushed-prompts.json")
        let address = secrets.read(service: AppIdentity.KeychainService.guardian, account: "address")
            ?? Self.defaultURL
        if let token = secrets.read(service: AppIdentity.KeychainService.guardian, account: "token"), !token.isEmpty {
            let email = secrets.read(service: AppIdentity.KeychainService.guardian, account: "email") ?? ""
            client = try? GuardianClient(baseURL: address.isEmpty ? Self.defaultURL : address,
                                         session: GuardianSession(userID: email, email: email, name: nil, token: token))
            accountEmail = email.isEmpty ? nil : email
        }
        if let data = try? Data(contentsOf: pushedFile),
           let ids = try? JSONDecoder().decode([String].self, from: data) {
            pushedOrder = Self.capped(ids)
            pushedPromptIDs = Set(pushedOrder)
        }
    }

    public var isSignedIn: Bool { client != nil && accountEmail != nil }

    /// Sign in with the Guardian login and remember the session.
    public func signIn(address: String, email: String, password: String,
                       secrets: any SecretStore = AppSecrets.keychain) async -> Bool {
        lastError = nil
        pendingTwoFactorChallenge = nil
        pendingTwoFactorEmail = nil
        do {
            let guardian = try GuardianClient(baseURL: address)
            let session: GuardianSession
            do {
                session = try await guardian.signIn(email: email, password: password)
            } catch GuardianError.twoFactorRequired(let challenge) {
                // The account has TOTP on: hold the challenge and let the UI
                // collect the authenticator code.
                pendingTwoFactorChallenge = challenge
                pendingTwoFactorEmail = email
                lastError = nil
                return false
            }
            try completeSignIn(guardian, session: session, address: address, secrets: secrets)
            return true
        } catch {
            lastError = (error as? GuardianError)?.errorDescription ?? error.localizedDescription
            return false
        }
    }

    /// Finish a sign-in that stopped at the 2FA step. On success the session
    /// is stored exactly like a password-only sign-in.
    @discardableResult
    public func verifyTwoFactor(code: String,
                                secrets: any SecretStore = AppSecrets.keychain) async -> Bool {
        lastError = nil
        guard let challenge = pendingTwoFactorChallenge, let guardian = client else {
            lastError = "No 2FA sign-in is waiting for a code — sign in again."
            return false
        }
        do {
            let session = try await guardian.verifyTwoFactor(challenge: challenge, code: code)
            pendingTwoFactorChallenge = nil
            pendingTwoFactorEmail = nil
            try completeSignIn(guardian, session: session,
                               address: guardian.baseURL.absoluteString, secrets: secrets)
            return true
        } catch {
            lastError = (error as? GuardianError)?.errorDescription ?? error.localizedDescription
            return false
        }
    }

    /// The shared tail of both sign-in paths: keep the token, name the account.
    private func completeSignIn(_ guardian: GuardianClient, session: GuardianSession,
                                address: String, secrets: any SecretStore) throws {
        secrets.write(session.token, service: AppIdentity.KeychainService.guardian, account: "token")
        secrets.write(session.email, service: AppIdentity.KeychainService.guardian, account: "email")
        secrets.write(address, service: AppIdentity.KeychainService.guardian, account: "address")
        client = guardian
        accountEmail = session.email
        // The shared ETA cache: what the org's harnesses learned blends
        // into this Mac's cache, so its first estimates start smart.
        Task { [weak self] in
            guard let transport = self?.transport else { return }
            try? await guardian.syncEtas(into: transport.phaseRunner)
        }
    }

    /// Abandon a sign-in that's waiting on its 2FA code.
    public func cancelTwoFactor() {
        pendingTwoFactorChallenge = nil
        pendingTwoFactorEmail = nil
        lastError = nil
    }

    public func signOut(secrets: any SecretStore = AppSecrets.keychain) {
        secrets.write(nil, service: AppIdentity.KeychainService.guardian, account: "token")
        secrets.write(nil, service: AppIdentity.KeychainService.guardian, account: "email")
        client = nil
        accountEmail = nil
    }

    // MARK: Prompt sync (item 4)

    /// Push the chat's prompt history up to Guardian's notebook. Idempotent:
    /// each prompt text+time pair is pushed once. Called after a send when
    /// the user is signed in, and from Settings ("Sync now").
    /// - Returns: how many prompts went up on this call.
    @discardableResult
    public func syncPrompts(_ records: [SessionVMPrompt]) async -> Int {
        guard let client else { return 0 }
        let pending = records.filter { !pushedPromptIDs.contains($0.id) }
        guard !pending.isEmpty else { return 0 }
        let prompts = pending.map {
            GuardianPrompt(text: $0.text, at: $0.at, outcome: $0.outcome, source: $0.chatID)
        }
        do {
            let accepted = try await client.pushPrompts(prompts)
            for record in pending where pushedPromptIDs.insert(record.id).inserted { pushedOrder.append(record.id) }
            if pushedOrder.count > Self.pushedCap {
                let dropped = pushedOrder.prefix(pushedOrder.count - Self.pushedCap)
                pushedPromptIDs.subtract(dropped)
                pushedOrder.removeFirst(dropped.count)
            }
            persistPushed()
            return accepted
        } catch {
            lastError = (error as? GuardianError)?.errorDescription ?? error.localizedDescription
            return 0
        }
    }

    /// The prompt rows the harness hands the service (decoded from the
    /// SessionVM's own type, which VisionHarnessCore cannot see).
    public struct SessionVMPrompt: Sendable {
        public var id: String
        public var text: String
        public var at: Date
        public var outcome: String?
        public var chatID: String
        public init(id: String, text: String, at: Date, outcome: String?, chatID: String) {
            self.id = id
            self.text = text
            self.at = at
            self.outcome = outcome
            self.chatID = chatID
        }
    }

    private func persistPushed() {
        let ids = pushedOrder, file = pushedFile
        io.async {
            if let data = try? JSONEncoder().encode(ids) { try? data.write(to: file, options: .atomic) }
        }
    }

    /// The newest `pushedCap` ids of a list kept oldest first.
    nonisolated static func capped(_ ids: [String]) -> [String] {
        ids.count > pushedCap ? Array(ids.suffix(pushedCap)) : ids
    }

    // MARK: ETA samples up (the multitenant cache)

    /// Push a finished turn's duration to Guardian's shared cache. Called by
    /// the transport when a turn's phases finish; failures are silent (the
    /// local cache already has the sample).
    nonisolated func pushEta(kindRawValue: String, scope: Double, seconds: Double) {
        let kind = TurnPhaseState.TaskKind(rawValue: kindRawValue)
        Task { @MainActor [kind] in
            guard let kind, let client = self.client else { return }
            try? await client.pushEtaSamples([(kind, scope, seconds)])
        }
    }
}
