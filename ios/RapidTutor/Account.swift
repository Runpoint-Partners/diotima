import Foundation
import Security
import SwiftUI

/// Small Keychain wrapper (this device only, available after first unlock so background work can read it).
enum Keychain {
    private static let service = "com.samgaddis.rapidtutor"

    static func get(_ key: String) -> String? {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                    kSecAttrAccount as String: key, kSecReturnData as String: true]
        var out: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func set(_ key: String, _ value: String?) {
        let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                   kSecAttrAccount as String: key]
        SecItemDelete(base as CFDictionary)
        guard let value else { return }
        var add = base
        add[kSecValueData as String] = Data(value.utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(add as CFDictionary, nil)
    }
}

/// The signed-in account (Sign in with Apple), its free time and credit, and the learner's own key.
@MainActor
final class AccountState: ObservableObject {
    static let shared = AccountState()

    /// Anonymous id for this install. Used only by older TestFlight builds' accounts; kept for compatibility.
    nonisolated static var userID: String {
        if let id = Keychain.get("userID") { return id }
        let id = UUID().uuidString
        Keychain.set("userID", id)
        return id
    }

    /// Our session token from /auth/apple, sent as a Bearer token on every request.
    nonisolated static var token: String? { Keychain.get("sessionToken") }

    /// TestFlight installs get the tester allowance (3 hours); App Store installs get 10 minutes.
    nonisolated static var channel: String {
        Bundle.main.appStoreReceiptURL?.lastPathComponent == "sandboxReceipt" ? "testflight" : "appstore"
    }

    @Published private(set) var signedIn = AccountState.token != nil
    @Published private(set) var freeSecondsLeft: Double?
    @Published private(set) var freeSecondsLimit: Double = 600
    @Published private(set) var balanceCents: Int = 0
    @Published private(set) var autoRecharge = false
    @Published private(set) var hasCard = false
    @Published private(set) var rechargeChargeCents = 1061
    @Published private(set) var ownKey: String? = Keychain.get("openaiKey")

    var usingOwnKey: Bool { ownKey != nil }
    var canUseDiotimaKey: Bool { (freeSecondsLeft ?? 1) > 0 || balanceCents > 0 }
    var outOfFreeTime: Bool { !usingOwnKey && !canUseDiotimaKey }

    func signIn(identityToken: String, email: String?) async throws {
        let reply = try await Backend.json("auth/apple", ["identityToken": identityToken, "channel": Self.channel, "email": email ?? ""])
        guard let token = reply["token"] as? String else { throw TutorError.server("Couldn't sign in. Try again.") }
        Keychain.set("sessionToken", token)
        signedIn = true
        if let acct = reply["account"] as? [String: Any] { apply(acct) }
    }

    func signOut() {
        Keychain.set("sessionToken", nil)
        signedIn = false
        freeSecondsLeft = nil
    }

    func deleteAccount() async throws {
        try await Backend.json("account/delete", [:])
        removeKey()
        signOut()
    }

    func refresh() async {
        guard signedIn, let reply = try? await Backend.json("account", [:]) else { return }
        apply(reply)
    }

    func apply(_ reply: [String: Any]) {
        func num(_ k: String) -> Double? { reply[k] as? Double ?? (reply[k] as? Int).map(Double.init) }
        if let v = num("freeSeconds") ?? num("left") { freeSecondsLeft = v }
        if let v = num("limit") { freeSecondsLimit = v }
        if let v = num("balanceCents") { balanceCents = Int(v) }
        if let v = reply["autoRecharge"] as? Bool { autoRecharge = v }
        if let v = reply["hasCard"] as? Bool { hasCard = v }
        if let v = num("rechargeChargeCents") { rechargeChargeCents = Int(v) }
    }

    /// Opens Stripe Checkout in Safari for $10 of credit (US storefront external purchase link).
    func buyCredit() async throws {
        let reply = try await Backend.json("billing/checkout", [:])
        guard let raw = reply["url"] as? String, let url = URL(string: raw) else { throw TutorError.server("Couldn't open checkout.") }
        await UIApplication.shared.open(url)
    }

    func setAutoRecharge(_ on: Bool) async {
        if let reply = try? await Backend.json("billing/auto", ["on": on]) { apply(reply) }
    }

    /// Checks the key with OpenAI before saving it.
    func saveKey(_ key: String) async throws {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("sk-") else { throw TutorError.server("That doesn't look like an OpenAI API key (they start with sk-).") }
        var request = URLRequest(url: URL(string: "https://api.openai.com/v1/models/gpt-realtime-2.1")!)
        request.setValue("Bearer \(trimmed)", forHTTPHeaderField: "Authorization")
        let (_, response) = try await URLSession.shared.data(for: request)
        switch (response as? HTTPURLResponse)?.statusCode ?? 0 {
        case 200: break
        case 401: throw TutorError.server("OpenAI rejected that key.")
        case 403, 404: throw TutorError.server("That key works but can't use the realtime voice model. Check its project permissions.")
        default: throw TutorError.server("Couldn't check the key with OpenAI. Try again.")
        }
        Keychain.set("openaiKey", trimmed)
        ownKey = trimmed
    }

    func removeKey() {
        Keychain.set("openaiKey", nil)
        ownKey = nil
    }

    static func clock(_ seconds: Double) -> String {
        let m = Int(seconds / 60)
        return m >= 60 ? "\(m / 60)h \(m % 60)m" : "\(m)m"
    }

    static func dollars(_ cents: Int) -> String { String(format: "$%.2f", Double(cents) / 100) }
}

/// Settings: free time left, and "use your own OpenAI key".
struct SettingsSheet: View {
    @ObservedObject private var account = AccountState.shared
    @Environment(\.dismiss) private var dismiss
    var reason: String?
    @State private var key = ""
    @State private var checking = false
    @State private var error: String?
    @State private var choosingVoice = false
    @State private var buying = false
    @State private var confirmingDelete = false
    @State private var editingReminder = false
    @EnvironmentObject private var store: CourseStore

    var body: some View {
        NavigationStack {
            Form {
                if let reason, !reason.isEmpty {
                    Section { Text(reason).foregroundStyle(Theme.gold) }
                }
                Section {
                    if account.usingOwnKey {
                        Label("Using your own OpenAI key", systemImage: "key.fill")
                    }
                    if let left = account.freeSecondsLeft, left > 0 {
                        HStack {
                            Text("Free time")
                            Spacer()
                            Text("\(AccountState.clock(left)) left").foregroundStyle(.secondary)
                        }
                    }
                    HStack {
                        Text("Credit")
                        Spacer()
                        Text(AccountState.dollars(account.balanceCents)).foregroundStyle(.secondary)
                    }
                    Button {
                        Task { buying = true; do { try await account.buyCredit() } catch { self.error = error.localizedDescription }; buying = false }
                    } label: {
                        HStack {
                            Text("Add $10 of credit")
                            Spacer()
                            if buying { ProgressView() } else { Text(AccountState.dollars(account.rechargeChargeCents)).foregroundStyle(.secondary) }
                        }
                    }
                    if account.hasCard {
                        Toggle("Auto-recharge $10 when low", isOn: Binding(get: { account.autoRecharge }, set: { on in Task { await account.setAutoRecharge(on) } }))
                            .tint(Theme.gold)
                    }
                } header: {
                    Text("Account")
                } footer: {
                    Text("Credit pays for sessions and primers at our cost (what OpenAI and ElevenLabs charge us) plus 20%. The 20% covers card fees and running Diotima. Or add your own OpenAI key below and pay OpenAI directly. Payment opens in Safari.")
                }
                Section("Diotima") {
                    Button { choosingVoice = true } label: {
                        HStack { Label("Voice", systemImage: "waveform"); Spacer(); Text(TutorVoice.current.capitalized).foregroundStyle(.secondary) }
                    }
                    Button { editingReminder = true } label: {
                        HStack {
                            Label("Daily learning reminder", systemImage: "bell")
                            Spacer()
                            Text(Reminders.global?.enabled == true ? "On" : "Off").foregroundStyle(.secondary)
                        }
                    }
                }
                Section {
                    if let own = account.ownKey {
                        HStack {
                            Text("sk-…" + own.suffix(4)).font(.body.monospaced())
                            Spacer()
                            Button("Remove", role: .destructive) { account.removeKey() }
                        }
                    } else {
                        SecureField("sk-…", text: $key)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                        Button {
                            Task {
                                checking = true; error = nil
                                do { try await account.saveKey(key); key = "" } catch { self.error = error.localizedDescription }
                                checking = false
                            }
                        } label: {
                            if checking { ProgressView() } else { Text("Save key") }
                        }
                        .disabled(key.isEmpty || checking)
                        if let error { Text(error).foregroundStyle(.orange).font(.footnote) }
                    }
                } header: {
                    Text("Your own OpenAI API key")
                } footer: {
                    Text("With your own key, sessions and primers bill your OpenAI account instead of your Diotima credit. The key stays on this iPhone; sessions connect from your phone straight to OpenAI. For a primer it's sent to Diotima's server for that one job, so it can finish in the background, then deleted. Primers made with your key use OpenAI's voices. Get a key at platform.openai.com/api-keys.")
                }
                Section {
                    Button("Sign out") { account.signOut(); dismiss() }
                    Button("Delete account", role: .destructive) { confirmingDelete = true }
                } footer: {
                    Text("Deleting removes your account, free time and credit from Diotima's server. Courses on this iPhone stay.")
                }
            }
            .confirmationDialog("Delete your account?", isPresented: $confirmingDelete, titleVisibility: .visible) {
                Button("Delete account", role: .destructive) {
                    Task { do { try await account.deleteAccount(); dismiss() } catch { self.error = error.localizedDescription } }
                }
            } message: {
                Text("Your remaining credit (\(AccountState.dollars(account.balanceCents))) is lost. This can't be undone.")
            }
            .scrollContentBackground(.hidden)
            .background(Theme.night)
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() }.bold() } }
            .task { await account.refresh() }
            .sheet(isPresented: $choosingVoice) { VoicePickerSheet(speed: UserDefaults.standard.object(forKey: "speed") as? Double ?? 1.1) }
            .sheet(isPresented: $editingReminder) {
                ReminderSheet(title: "Daily learning", subtitle: "One nudge a day to spend a few minutes with Diotima on whatever you studied last.",
                              reminder: Reminders.global) { r in
                    Reminders.global = r
                    Reminders.reschedule(store.courses)
                }
            }
        }
        .tint(Theme.gold)
        .preferredColorScheme(.dark)
    }
}
