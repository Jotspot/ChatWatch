import Foundation
import Observation
import Security
import SwiftUI

/// What each person brings to the app themselves: their own Google OAuth client ID and their own Groq key.
/// Nothing like this ships in the binary, so the app can be shared publicly.
@MainActor
@Observable
final class Keys {
    static let shared = Keys()

    /// Groq API key for swipe-up dictation (keychain). Empty means dictation asks for one.
    private(set) var groqKey: String
    /// OAuth client ID of an iOS client in the user's own Google Cloud project (not secret, so UserDefaults).
    private(set) var clientID: String
    /// The first-launch key page has been answered (saved or skipped), so it doesn't come back on its own.
    private(set) var hasSeenSetup: Bool

    private static let clientIDKey = "GoogleClientID"
    private static let seenKey = "SeenKeySetup"

    private init() {
        groqKey = SecretStore.load("GroqKey") ?? ""
        clientID = UserDefaults.standard.string(forKey: Self.clientIDKey) ?? Config.defaultClientID
        hasSeenSetup = Demo.isOn ? !Demo.showsSetup : UserDefaults.standard.bool(forKey: Self.seenKey)
    }

    var hasGroqKey: Bool { !groqKey.isEmpty }

    func setGroqKey(_ key: String) {
        groqKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
        SecretStore.save("GroqKey", groqKey.isEmpty ? nil : groqKey)
        markSetupSeen()
    }

    func setClientID(_ id: String) {
        clientID = id.trimmingCharacters(in: .whitespacesAndNewlines)
        UserDefaults.standard.set(clientID, forKey: Self.clientIDKey)
    }

    func markSetupSeen() {
        hasSeenSetup = true
        UserDefaults.standard.set(true, forKey: Self.seenKey)
    }

    /// Asks Groq whether the key works. Only a definite "no" (401) counts as bad: a blocked network
    /// (Groq's firewall answers 403 for some) or no connection shouldn't stop someone saving their key.
    static func checkGroqKey(_ key: String) async -> String? {
        var request = URLRequest(url: URL(string: "https://api.groq.com/openai/v1/models")!)
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 15
        guard let (_, response) = try? await URLSession.shared.data(for: request) else { return nil }
        return (response as? HTTPURLResponse)?.statusCode == 401 ? "Groq didn't accept that key." : nil
    }

    /// "gsk_…8sl" for showing which key is saved without showing the key.
    var maskedGroqKey: String {
        guard groqKey.count > 8 else { return groqKey.isEmpty ? "None" : "Saved" }
        return "\(groqKey.prefix(4))…\(groqKey.suffix(3))"
    }
}

/// One string per name in the watch's keychain.
enum SecretStore {
    private static func query(_ name: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: name]
    }

    static func load(_ name: String) -> String? {
        var query = query(name)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func save(_ name: String, _ value: String?) {
        SecItemDelete(query(name) as CFDictionary)
        guard let value else { return }
        var query = query(name)
        query[kSecValueData as String] = Data(value.utf8)
        query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(query as CFDictionary, nil)
    }
}

/// Enter, change or remove the Groq key. Shown on first launch (with Skip), when you swipe up to dictate
/// without a key, and from the "Dictation Key" button at the bottom of the chat list.
struct GroqKeyView: View {
    enum Reason { case firstLaunch, dictation, settings }

    let reason: Reason
    var onDone: () -> Void = {}

    private let keys = Keys.shared
    @State private var draft = ""
    @State private var isChecking = false
    @State private var problem: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                Text(intro)
                    .font(.footnote)
                    .foregroundStyle(Theme.secondary)
                Text("Free key: console.groq.com → API Keys. Tip: paste it from your iPhone's keyboard.")
                    .font(.footnote)
                    .foregroundStyle(Theme.tertiary)

                TextField(keys.hasGroqKey ? "New key (\(keys.maskedGroqKey))" : "gsk_…", text: $draft)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()

                Button {
                    Task { await save() }
                } label: {
                    if isChecking { ProgressView() } else { Text("Save Key").foregroundStyle(Theme.onAccent) }
                }
                .buttonStyle(.borderedProminent)
                .tint(Theme.accent)
                .disabled(draft.trimmingCharacters(in: .whitespaces).isEmpty || isChecking)

                if let problem {
                    Text(problem)
                        .font(.footnote)
                        .foregroundStyle(.red)
                }

                switch reason {
                case .firstLaunch, .dictation:
                    Button(reason == .firstLaunch ? "Skip for Now" : "Not Now") {
                        keys.markSetupSeen()
                        onDone()
                    }
                case .settings:
                    if keys.hasGroqKey {
                        Button("Remove Key", role: .destructive) {
                            keys.setGroqKey("")
                            onDone()
                        }
                    }
                }
            }
        }
        .navigationTitle("Dictation")
    }

    private var intro: String {
        switch reason {
        case .firstLaunch:
            "Swipe up on the reply bar to talk; Whisper on Groq types it out. Add your own Groq key to turn it on, or skip and add it later."
        case .dictation:
            "Dictation needs your own Groq API key. Add one to swipe up and talk."
        case .settings:
            keys.hasGroqKey ? "Saved key: \(keys.maskedGroqKey). Enter a new one to replace it." : "No key saved, so dictation is off."
        }
    }

    private func save() async {
        let key = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        isChecking = true
        problem = await Keys.checkGroqKey(key)
        isChecking = false
        guard problem == nil else { return }
        keys.setGroqKey(key)
        draft = ""
        onDone()
    }
}
