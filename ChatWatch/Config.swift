import Foundation

enum Config {
    /// Optional: bake your own OAuth client ID into your build so the sign-in screen doesn't ask for one.
    /// Leave empty for public builds; each person then enters the iOS client ID from their own Google Cloud project
    /// (see README). Client IDs aren't secret, but sharing one means its owner has to approve every user.
    static let defaultClientID = ""

    /// The client ID in use: the one entered on the watch, else `defaultClientID`.
    @MainActor static var clientID: String { Keys.shared.clientID }

    /// Google's iOS clients redirect to the client ID reversed ("com.googleusercontent.apps.1234-abc"), used as a URL scheme.
    static func redirectScheme(for clientID: String) -> String {
        clientID.split(separator: ".").reversed().joined(separator: ".")
    }
    static func redirectURI(for clientID: String) -> String { redirectScheme(for: clientID) + ":/oauthredirect" }

    /// An iOS OAuth client ID looks like "1234-abc.apps.googleusercontent.com".
    static func isValidClientID(_ id: String) -> Bool {
        id.hasSuffix(".apps.googleusercontent.com") && !id.contains(" ") && id.count > 30
    }

    static let scopes = [
        "openid",  // only for the ID token's `sub`, which is your Chat user ID
        "https://www.googleapis.com/auth/chat.spaces.readonly",
        "https://www.googleapis.com/auth/chat.messages",
        "https://www.googleapis.com/auth/chat.users.readstate",  // unread dots, and marking chats read
        "https://www.googleapis.com/auth/chat.spaces.create",    // new DMs and group chats
        // Chat doesn't send names to apps acting as a user, so names and photos come from the People API.
        "https://www.googleapis.com/auth/chat.memberships.readonly",
        "profile",
        "https://www.googleapis.com/auth/contacts.readonly",
        "https://www.googleapis.com/auth/directory.readonly",
    ]

    // MARK: Dictation

    // The Groq key is entered on the watch (`Keys.groqKey`, kept in the keychain); none ships in the app.
    /// Any OpenAI-style `/audio/transcriptions` endpoint works; for Aqua's Avalon use
    /// "https://api.aquavoice.com/v1/audio/transcriptions" with model "avalon-v1.5" and an Aqua key.
    static let transcriptionURL = URL(string: "https://api.groq.com/openai/v1/audio/transcriptions")!
    static let transcriptionModel = "whisper-large-v3-turbo"
}
