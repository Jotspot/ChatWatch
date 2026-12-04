import AppIntents
import SwiftUI

@main
struct ChatWatchApp: App {
    init() {
        // Registers the current Siri phrases and contact names on every launch, not only when a name is learned.
        ChatShortcuts.updateAppShortcutParameters()
        if let chat = Demo.openChat { AppModel.shared.directory.requestedChat = chat }
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}
