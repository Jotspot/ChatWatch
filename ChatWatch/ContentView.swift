import SwiftUI

/// The one sign-in and directory, shared by the UI and Siri's intents (which run in the app's process).
@MainActor
final class AppModel {
    static let shared = AppModel()

    let auth: GoogleAuth
    let directory: Directory

    private init() {
        auth = GoogleAuth()
        directory = Directory(api: ChatAPI(auth: auth))
    }
}

struct ContentView: View {
    private let auth = AppModel.shared.auth
    private let directory = AppModel.shared.directory
    private let keys = Keys.shared
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        NavigationStack {
            if !keys.hasSeenSetup {
                // First launch: bring your own Groq key for dictation, or skip (dictation asks again later).
                GroqKeyView(reason: .firstLaunch)
            } else if auth.isSignedIn {
                SpaceList()
            } else {
                SignInView(auth: auth)
            }
        }
        .environment(directory)
        // The app may be suspended once the wrist goes down, so write the saved copy now rather than later.
        .onChange(of: scenePhase) { if scenePhase != .active { directory.save() } }
    }
}

/// Sign in with Google through the user's own OAuth client (an iOS client in their own Cloud project; see README).
struct SignInView: View {
    let auth: GoogleAuth
    private let keys = Keys.shared
    @State private var draft = ""
    @State private var isEditingClient = false

    private var hasClient: Bool { Config.isValidClientID(keys.clientID) }

    var body: some View {
        ScrollView {
            VStack(spacing: 10) {
                Text("Google Chat")
                    .font(.headline)
                if hasClient && !isEditingClient {
                    Button {
                        Task { await auth.signIn() }
                    } label: {
                        if auth.isWorking { ProgressView() } else { Text("Sign in with Google") }
                    }
                    .disabled(auth.isWorking)
                    Button("Change Client ID") {
                        draft = keys.clientID
                        isEditingClient = true
                    }
                    .font(.footnote)
                } else {
                    Text("Enter the iOS OAuth client ID from your own Google Cloud project. The README walks through it.")
                        .font(.footnote)
                        .foregroundStyle(Theme.secondary)
                    TextField("…apps.googleusercontent.com", text: $draft)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    if !draft.isEmpty && !Config.isValidClientID(draft.trimmingCharacters(in: .whitespaces)) {
                        Text("That doesn't look like a client ID. It ends in .apps.googleusercontent.com.")
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                    Button("Save") {
                        keys.setClientID(draft)
                        isEditingClient = false
                    }
                    .disabled(!Config.isValidClientID(draft.trimmingCharacters(in: .whitespaces)))
                    if isEditingClient {
                        Button("Cancel") { isEditingClient = false }
                    }
                }
                if let error = auth.error {
                    Text(error)
                        .font(.footnote)
                        .foregroundStyle(.red)
                }
            }
            .multilineTextAlignment(.center)
        }
    }
}

/// Conversations, Messages-style: photo, name, time and the last message.
struct SpaceList: View {
    private static let pollInterval: Duration = .seconds(10)

    @Environment(Directory.self) private var directory
    @Environment(\.scenePhase) private var scenePhase
    @State private var spaces: [ChatSpace]
    @State private var error: String?
    /// Nothing to show yet: no saved list and no answer from Google.
    @State private var isLoading: Bool
    /// Google has answered at least once this launch (the saved list may be showing before that).
    @State private var hasLoaded = false
    @State private var unreadOnly = false
    @State private var isComposing = false
    @State private var editsKey = false
    /// A chat just started from Compose, opened on top of the list.
    @State private var opened: ChatSpace?

    private var auth: GoogleAuth { directory.api.auth }
    private var shown: [ChatSpace] { unreadOnly ? spaces.filter(directory.isUnread) : spaces }

    init() {
        // Last launch's list, so it's on screen at once; the first poll replaces it.
        let saved = AppModel.shared.directory.savedSpaces
        _spaces = State(initialValue: saved)
        _isLoading = State(initialValue: saved.isEmpty)
    }

    var body: some View {
        // Swipe sideways between DMs/group chats and named spaces, like Chat's own tabs.
        TabView {
            page("Chats", spaces: shown.filter { $0.spaceType != "SPACE" }, showsAccount: true)
            page("Spaces", spaces: shown.filter { $0.spaceType == "SPACE" }, showsAccount: false)
        }
        .tabViewStyle(.page)
        .navigationDestination(for: ChatSpace.self) { ThreadView(space: $0) }
        .navigationDestination(item: $opened) { ThreadView(space: $0) }
        .sheet(isPresented: $editsKey) {
            GroqKeyView(reason: .settings) { editsKey = false }
        }
        .sheet(isPresented: $isComposing) {
            ComposeView { space in
                if !spaces.contains(space) { spaces.insert(space, at: 0) }
                opened = space
            }
            .environment(directory)
        }
        // Chat has no push for third-party apps, so the list polls while the app is in front. Raising your wrist
        // (back to active) restarts this, which refreshes straight away.
        .task(id: scenePhase) {
            guard scenePhase == .active else { return }
            while !Task.isCancelled {
                await load()
                try? await Task.sleep(for: Self.pollInterval)
            }
        }
        // Coming back from a thread: show what you just sent or read without waiting for the next poll.
        .onAppear { if hasLoaded { Task { await load() } } }
        // Siri's "Open … in Google Chat" (or a cold launch from it) asks for a chat through the directory.
        .task(id: directory.requestedChat) {
            guard let name = directory.requestedChat else { return }
            if !hasLoaded { await load() }
            opened = spaces.first { $0.name == name }
                ?? ChatSpace(name: name, displayName: nil, spaceType: "DIRECT_MESSAGE", lastActiveTime: nil)
            directory.requestedChat = nil
        }
        .task(id: unreadOnly) {
            // Rows only load as they scroll into view, so fetch every read state before filtering.
            if unreadOnly { await directory.loadReadStates(spaces) }
        }
        .onChange(of: auth.needsMoreAccess) {
            // Just granted new scopes: look everyone up again.
            directory.reset()
        }
    }

    /// One page of the list. The account rows (re-sign-in, errors, Sign Out) go on the first page only.
    private func page(_ title: String, spaces pageSpaces: [ChatSpace], showsAccount: Bool) -> some View {
        List {
            if showsAccount && auth.needsMoreAccess {
                Button {
                    Task { await auth.signIn() }
                } label: {
                    Label("Sign in again to show names and photos", systemImage: "person.crop.circle.badge.exclamationmark")
                        .font(.footnote)
                }
                .disabled(auth.isWorking)
            }
            if showsAccount, let error = error ?? auth.error {
                Text(error)
                    .font(.footnote)
                    .foregroundStyle(.red)
            }
            ForEach(pageSpaces) { space in
                NavigationLink(value: space) {
                    SpaceRow(space: space)
                }
                // A tighter leading inset than the default, so names and previews get the width.
                .listRowInsets(EdgeInsets(top: 6, leading: 6, bottom: 6, trailing: 8))
            }
            if pageSpaces.isEmpty && !spaces.isEmpty {
                Text(unreadOnly ? "Nothing unread" : "None yet")
                    .foregroundStyle(Theme.tertiary)
                    .frame(maxWidth: .infinity)
            }
            if showsAccount {
                if let problem = directory.problem {
                    Text(problem)
                        .font(.footnote)
                        .foregroundStyle(Theme.tertiary)
                }
                // Change or remove the Groq key for dictation.
                Button {
                    editsKey = true
                } label: {
                    Label(Keys.shared.hasGroqKey ? "Dictation Key" : "Add Dictation Key", systemImage: "key")
                }
                Button("Sign Out", role: .destructive) {
                    auth.signOut()
                    directory.reset()
                    directory.forgetContacts()
                    directory.forgetSaved()
                }
            }
        }
        .listStyle(.plain)
        .overlay { if isLoading && spaces.isEmpty { ProgressView() } }
        .navigationTitle(unreadOnly ? "Unread" : title)
        .refreshable { await load() }
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button {
                    unreadOnly.toggle()
                } label: {
                    // watchOS 26 draws toolbar buttons as glass circles itself; the glyph turns Google blue while filtering.
                    Image(systemName: "line.3.horizontal.decrease")
                        .foregroundStyle(unreadOnly ? Theme.accent : .white)
                }
                .accessibilityLabel(unreadOnly ? "Show all chats" : "Show unread only")
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    isComposing = true
                } label: {
                    Image(systemName: "square.and.pencil")
                        .foregroundStyle(.white)
                }
                .accessibilityLabel("New chat")
            }
        }
    }

    private func load() async {
        do {
            let fresh = try await directory.api.spaces()
            if fresh != spaces { spaces = fresh }  // the 10 s poll usually brings nothing new; don't redraw the list
            directory.savedSpaces = fresh
            if !hasLoaded { hasLoaded = true }
            if error != nil { error = nil }
            // Learn who every DM is with (once each), so Siri knows everyone you can message.
            let spaces = spaces
            Task { await directory.learnContacts(spaces) }
        } catch where !error.isCancellation {
            self.error = error.localizedDescription
        } catch {}
        if isLoading { isLoading = false }
    }
}

private struct SpaceRow: View {
    let space: ChatSpace
    @Environment(Directory.self) private var directory

    var body: some View {
        let title = directory.title(for: space)
        let face = directory.person(directory.face(for: space))
        let last = directory.spaces[space.name]?.lastMessage
        let unread = directory.isUnread(space)

        HStack(spacing: 7) {
            Avatar(name: face?.name ?? title, photo: face?.photo, size: 34)
                // Unread is a badge on the photo rather than a dot beside it, so the photo can sit at the edge.
                .overlay(alignment: .topLeading) {
                    if unread {
                        Circle()
                            .fill(Theme.accent)
                            .frame(width: 10, height: 10)
                            .overlay(Circle().stroke(.black, lineWidth: 2))
                            .offset(x: -2, y: -2)
                    }
                }
            VStack(alignment: .leading, spacing: 1) {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    // The name gets the room; the time label is kept short ("Wed") so it rarely has to give way.
                    Text(title)
                        .font(.system(size: 16, weight: unread ? .bold : .semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .layoutPriority(1)
                    Spacer(minLength: 0)
                    if let date = last?.createTime ?? space.lastActiveTime {
                        Text(date.listLabel)
                            .font(.system(size: 12))
                            .foregroundStyle(Theme.tertiary)
                            .lineLimit(1)
                            .fixedSize()
                    }
                }
                if let last {
                    Text(preview(of: last))
                        .font(.system(size: 14))
                        .foregroundStyle(unread ? Theme.mineText : Theme.secondary)
                        .lineLimit(2)
                }
            }
        }
        .padding(.vertical, 2)
        // Reloads when the space has new activity, or after the directory is reset.
        .task(id: [space.lastActiveTime?.timeIntervalSince1970 ?? 0, Double(directory.generation)]) {
            await directory.load(space)
        }
    }

    private func preview(of message: ChatMessage) -> String {
        if message.sender?.name == directory.api.auth.userName { return "You: \(message.previewText)" }
        if space.spaceType != "DIRECT_MESSAGE", let sender = directory.person(message.sender?.name) {
            return "\(sender.firstName): \(message.previewText)"
        }
        return message.previewText
    }
}

extension Date {
    /// "3:08 PM", "Wed" or "10/28": Messages' list labels, shortened to leave room for the name on a watch.
    var listLabel: String {
        let calendar = Calendar.current
        if calendar.isDateInToday(self) { return formatted(date: .omitted, time: .shortened) }
        if let days = calendar.dateComponents([.day], from: self, to: .now).day, days < 7 {
            return formatted(.dateTime.weekday(.abbreviated))
        }
        return formatted(.dateTime.month(.defaultDigits).day())
    }

    /// "Today 3:08 PM", "Yesterday 3:08 PM" or "Tue, Oct 28 3:08 PM", above a gap in a thread.
    var threadLabel: String {
        let calendar = Calendar.current
        let time = formatted(date: .omitted, time: .shortened)
        if calendar.isDateInToday(self) { return "Today \(time)" }
        if calendar.isDateInYesterday(self) { return "Yesterday \(time)" }
        return formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day().hour().minute())
    }
}
