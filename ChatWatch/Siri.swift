import AppIntents
import Foundation

/// The people you have DMs with, kept between launches so Siri knows their names before the app has loaded anything.
enum SavedContacts {
    struct Contact: Codable, Equatable {
        let space: String  // the DM, "spaces/…"
        let name: String
    }

    private static let key = "SiriContacts"

    static var all: [Contact] {
        get { UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode([Contact].self, from: $0) } ?? [] }
        set { UserDefaults.standard.set(try? JSONEncoder().encode(newValue), forKey: key) }
    }
}

/// Someone you can message, as Siri sees them: the DM with them, under their name (first name works too).
struct ChatContact: AppEntity {
    static var typeDisplayRepresentation: TypeDisplayRepresentation = "Person"
    static var defaultQuery = ChatContactQuery()

    let id: String
    let name: String

    var displayRepresentation: DisplayRepresentation {
        let first = name.split(separator: " ").first.map(String.init) ?? name
        return DisplayRepresentation(title: "\(name)", subtitle: nil, image: nil, synonyms: first == name ? [] : ["\(first)"])
    }
}

struct ChatContactQuery: EntityStringQuery {
    func entities(for identifiers: [String]) async throws -> [ChatContact] {
        Self.contacts.filter { identifiers.contains($0.id) }
    }

    func entities(matching string: String) async throws -> [ChatContact] {
        let words = string.lowercased().split(separator: " ")
        return Self.contacts.filter { contact in
            let name = contact.name.lowercased()
            return words.allSatisfy { name.contains($0) }
        }
    }

    /// Also what Siri learns names from for the spoken phrases (see `updateAppShortcutParameters()`).
    func suggestedEntities() async throws -> [ChatContact] {
        Self.contacts
    }

    private static var contacts: [ChatContact] {
        SavedContacts.all.map { ChatContact(id: $0.space, name: $0.name) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }
}

/// "Send a message to Antonio using Google Chat": Siri asks for the text (dictation), then it's posted to your DM.
struct SendMessageIntent: AppIntent {
    static var title: LocalizedStringResource = "Send Message"
    static var description = IntentDescription("Sends a Google Chat message to someone you have a DM with.")

    // Asked for when the phrase didn't name anyone ("Send a Google Chat").
    @Parameter(title: "To", requestValueDialog: IntentDialog("Who to?"))
    var contact: ChatContact

    @Parameter(title: "Message", requestValueDialog: IntentDialog("What's the message?"))
    var text: String

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let model = AppModel.shared
        guard model.auth.isSignedIn else { throw AppError("Open Google Chat on your watch and sign in first.") }
        try await model.directory.api.send(text, to: contact.id)
        return .result(dialog: "Sent to \(contact.name).")
    }
}

/// "Google Chat Antonio": opens your DM with them.
struct OpenChatIntent: AppIntent {
    static var title: LocalizedStringResource = "Open Chat"
    static var description = IntentDescription("Opens your Google Chat DM with someone.")
    static var openAppWhenRun = true

    @Parameter(title: "Person")
    var contact: ChatContact

    @MainActor
    func perform() async throws -> some IntentResult {
        AppModel.shared.directory.requestedChat = contact.id
        return .result()
    }
}

/// Siri phrases. Each must name the app; `\.$contact` matches the saved contacts' names.
///
/// "Send a message to Antonio on Google Chat" sounds like Siri's built-in messaging, which only reaches apps with a
/// SiriKit Intents extension (and that needs the Siri capability, which a free Personal Team can't have). Siri
/// answers those with "hasn't added support for this app yet" before it looks at App Shortcuts. So the phrases lead
/// with "Google Chat" or call it "a Google Chat", which Siri treats as this app's own shortcut. The phrases without
/// a name ask "Who to?", which is the dependable one if Siri mishears a name.
struct ChatShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: SendMessageIntent(), phrases: [
            "Send a \(.applicationName) to \(\.$contact)",
            "Send \(\.$contact) a \(.applicationName)",
            "Send a \(.applicationName) message to \(\.$contact)",
            "\(.applicationName) message \(\.$contact)",
            "\(.applicationName) send a message to \(\.$contact)",
            "Send a \(.applicationName)",
            "Send a \(.applicationName) message",
            "\(.applicationName) send a message",
            "New \(.applicationName) message",
            "Send a message to \(\.$contact) using \(.applicationName)",
            "Send a message to \(\.$contact) on \(.applicationName)",
            "Message \(\.$contact) on \(.applicationName)",
        ], shortTitle: "Send Message", systemImageName: "paperplane")
        AppShortcut(intent: OpenChatIntent(), phrases: [
            "\(.applicationName) \(\.$contact)",
            "Open \(\.$contact) in \(.applicationName)",
            "Open my chat with \(\.$contact) in \(.applicationName)",
        ], shortTitle: "Open Chat", systemImageName: "bubble.left.and.bubble.right")
    }
}
