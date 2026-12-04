import Foundation
import Observation
import UIKit

struct Person: Hashable, Codable {
    let name: String
    let photo: URL?

    var firstName: String { name.split(separator: " ").first.map(String.init) ?? name }

    /// Google photo URLs end in a size ("…=s100"); ask for one that suits a watch.
    static func photoURL(_ string: String) -> URL? {
        URL(string: string.replacingOccurrences(of: #"=s\d+(-c)?$"#, with: "", options: .regularExpression) + "=s96-c")
    }
}

/// The newest page of a conversation, kept so opening it shows messages at once while the live page loads.
struct RecentPage: Codable {
    var messages: [ChatMessage]
    /// Token for the page before these.
    var older: String?
}

/// Names, photos and last messages, cached so list rows don't refetch as they scroll by, and saved to disk
/// (`Snapshot`) so a launch shows the list, names and photos straight away instead of initials and a spinner.
@MainActor
@Observable
final class Directory {
    struct SpaceInfo: Codable {
        /// The other people in a DM or group chat (not filled for named spaces, which can be huge).
        var others: [String] = []
        var lastMessage: ChatMessage?
        /// When you last read it; nil until Google says.
        var lastRead: Date?
        /// Fetched with the row, so the thread opens instantly.
        var recent: RecentPage?
    }

    /// Messages a list row fetches: the preview plus enough to open the thread without waiting.
    private static let prefetchCount = 20

    let api: ChatAPI
    private(set) var people: [String: Person] = [:]
    private(set) var spaces: [String: SpaceInfo] = [:]
    /// The latest lookup failure, shown under the list (e.g. People API not enabled).
    private(set) var problem: String?
    /// Bumped by `reset()`, so list rows load again.
    private(set) var generation = 0
    /// Messages fetched for quotes (see `message(_:)`).
    private(set) var quotedMessages: [String: ChatMessage] = [:]
    /// A DM Siri asked to open; the list opens it and clears this.
    var requestedChat: String?
    /// The list as last loaded (also from the last launch), so it shows before `spaces.list` answers.
    @ObservationIgnored var savedSpaces: [ChatSpace] = [] {
        didSet { if savedSpaces != oldValue { scheduleSave() } }
    }

    @ObservationIgnored private var membersLoaded: Set<String> = []
    /// DM spaces seen this session, for the contacts Siri knows.
    @ObservationIgnored private var directMessages: Set<String> = []
    @ObservationIgnored private var requested: Set<String> = []
    @ObservationIgnored private var pending: Set<String> = []
    @ObservationIgnored private var flush: Task<Void, Never>?
    /// Quoted messages that aren't among a thread's loaded ones, fetched once each.
    @ObservationIgnored private var requestedMessages: Set<String> = []
    /// Attachment photos, already shrunk to bubble size, so polling doesn't download them again.
    @ObservationIgnored private var images: [String: UIImage] = [:]
    @ObservationIgnored private var loadingImages: [String: Task<UIImage?, Never>] = [:]
    @ObservationIgnored private var saveTask: Task<Void, Never>?

    init(api: ChatAPI) {
        self.api = api
        restore()
    }

    func reset() {
        people = [:]
        spaces = [:]
        problem = nil
        membersLoaded = []
        requested = []
        pending = []
        generation += 1
    }

    // MARK: Names

    func person(_ user: String?) -> Person? {
        user.flatMap { people[$0] }
    }

    /// What iMessage would call the conversation: the space name, else the people in it.
    func title(for space: ChatSpace) -> String {
        if let name = space.displayName, !name.isEmpty { return name }
        let others = (spaces[space.name]?.others ?? []).compactMap { people[$0] }
        switch others.count {
        case 0: return space.title
        case 1: return others[0].name
        default: return ListFormatter.localizedString(byJoining: others.map(\.firstName))
        }
    }

    /// The person whose photo stands for a DM or group chat; nil for named spaces.
    func face(for space: ChatSpace) -> String? {
        guard space.displayName?.isEmpty != false else { return nil }
        return spaces[space.name]?.others.first
    }

    // MARK: Loading

    /// Members (for unnamed chats) and the last message, for a row in the list.
    func load(_ space: ChatSpace) async {
        // All three at once; one after another made each row wait for three round trips.
        async let members: Void = loadMembers(space)
        async let readState: Void = loadReadState(space.name)
        do {
            let page = try await api.messagePage(in: space.name, count: Self.prefetchCount)
            noteRecent(page.messages, older: page.older, in: space.name)
        } catch where !error.isCancellation {
            problem = error.localizedDescription
        } catch {}
        _ = await (members, readState)
    }

    /// The newest page of a space, from a list row or an open thread.
    func noteRecent(_ messages: [ChatMessage], older: String?, in space: String) {
        // An open thread polls every 2 s; only a new message is worth redrawing the list and writing to disk.
        if let recent = spaces[space]?.recent, recent.messages.map(\.id) == messages.map(\.id) { return }
        spaces[space, default: SpaceInfo()].recent = RecentPage(messages: messages, older: older)
        noteLatest(messages.last, in: space)
        scheduleSave()
    }

    /// Who's in an unnamed chat, fetched once per session.
    private func loadMembers(_ space: ChatSpace) async {
        guard space.displayName?.isEmpty != false, !membersLoaded.contains(space.name) else { return }
        membersLoaded.insert(space.name)
        if space.spaceType == "DIRECT_MESSAGE" {
            directMessages.insert(space.name)
            // Who a DM is with never changes, so the saved copy is enough; just refresh their name and photo.
            if let others = spaces[space.name]?.others, !others.isEmpty {
                lookUp(others)
                return
            }
        }
        do {
            let members = try await api.members(of: space.name)
            for member in members where people[member.name] == nil {
                if let name = member.displayName, !name.isEmpty { people[member.name] = Person(name: name, photo: nil) }
            }
            let others = members.map(\.name).filter { $0 != api.auth.userName }
            if spaces[space.name]?.others != others { spaces[space.name, default: SpaceInfo()].others = others }
            lookUp(members.map(\.name))
            saveContacts()
            scheduleSave()
        } catch {
            membersLoaded.remove(space.name)
            if !error.isCancellation { problem = error.localizedDescription }
        }
    }

    // MARK: Siri contacts

    /// Who every DM is with, not just the rows scrolled into view, so Siri can message anyone you have a DM with.
    func learnContacts(_ spaces: [ChatSpace]) async {
        let unknown = spaces.filter { $0.spaceType == "DIRECT_MESSAGE" && !membersLoaded.contains($0.name) }
        await withTaskGroup(of: Void.self) { group in
            for (index, space) in unknown.enumerated() {
                if index >= 8 { await group.next() }  // 8 requests at a time
                group.addTask { await self.loadMembers(space) }
            }
        }
    }

    func forgetContacts() {
        SavedContacts.all = []
        ChatShortcuts.updateAppShortcutParameters()
    }

    /// Adds DMs whose person now has a name to the saved list, keeping ones from earlier launches.
    private func saveContacts() {
        var contacts = SavedContacts.all
        var changed = false
        for space in directMessages {
            guard let user = spaces[space]?.others.first, let person = people[user], !person.name.isEmpty else { continue }
            let contact = SavedContacts.Contact(space: space, name: person.name)
            if let index = contacts.firstIndex(where: { $0.space == space }) {
                if contacts[index] != contact { contacts[index] = contact; changed = true }
            } else {
                contacts.append(contact)
                changed = true
            }
        }
        guard changed else { return }
        SavedContacts.all = contacts
        ChatShortcuts.updateAppShortcutParameters()  // so Siri recognizes the new names in phrases
    }

    // MARK: Quotes

    /// A message a reply quotes, when it's older than what the thread loaded. Nil until fetched; the view updates then.
    func message(_ name: String) -> ChatMessage? {
        if let message = quotedMessages[name] { return message }
        if !requestedMessages.contains(name) {
            requestedMessages.insert(name)
            Task {
                guard let message = try? await api.message(name) else { return }
                quotedMessages[name] = message
                if let sender = message.sender?.name { lookUp([sender]) }
            }
        }
        return nil
    }

    // MARK: Attachments

    /// An attached photo, downloaded once and shrunk so only a bubble-sized bitmap stays in memory.
    func image(_ resourceName: String) async -> UIImage? {
        if let cached = images[resourceName] { return cached }
        if let task = loadingImages[resourceName] { return await task.value }
        let task = Task<UIImage?, Never> {
            guard let data = try? await api.download(resourceName) else { return nil }
            // Shrinking a full-size photo takes a while; doing it on the main thread froze the thread view.
            return await Task.detached(priority: .userInitiated) { UIImage.downsampled(from: data, maxPixels: 300) }.value
        }
        loadingImages[resourceName] = task
        let image = await task.value
        loadingImages[resourceName] = nil
        images[resourceName] = image
        return image
    }

    // MARK: Unread

    /// Newer activity than you've read, not counting your own messages. Unknown read state counts as read.
    func isUnread(_ space: ChatSpace) -> Bool {
        guard let info = spaces[space.name], let lastRead = info.lastRead else { return false }
        if let last = info.lastMessage {
            return last.sender?.name != api.auth.userName && last.createTime > lastRead
        }
        return (space.lastActiveTime ?? .distantPast) > lastRead
    }

    /// Read states for many spaces at once, for the unread filter (rows only load as they scroll into view).
    func loadReadStates(_ spaces: [ChatSpace]) async {
        await withTaskGroup(of: Void.self) { group in
            for (index, space) in spaces.enumerated() {
                if index >= 8 { await group.next() }  // 8 requests at a time
                group.addTask { await self.loadReadState(space.name) }
            }
        }
    }

    private func loadReadState(_ space: String) async {
        do {
            let lastRead = try await api.lastRead(space) ?? .distantPast
            // Every change to `spaces` redraws every list row, so leave it alone when nothing changed.
            guard spaces[space]?.lastRead != lastRead else { return }
            spaces[space, default: SpaceInfo()].lastRead = lastRead
            scheduleSave()
        } catch where !error.isCancellation {
            problem = error.localizedDescription
        } catch {}
    }

    /// Called when a thread is on screen; tells Google too, so Chat on your phone agrees.
    func markRead(_ space: String) async {
        guard let last = spaces[space]?.lastMessage, last.createTime > (spaces[space]?.lastRead ?? .distantPast) else { return }
        spaces[space, default: SpaceInfo()].lastRead = .now
        do {
            try await api.markRead(space)
        } catch where !error.isCancellation {
            problem = error.localizedDescription
        } catch {}
    }

    /// Keeps the list's preview current when a thread loads newer messages.
    func noteLatest(_ message: ChatMessage?, in space: String) {
        guard let message else { return }
        if let old = spaces[space]?.lastMessage, old.createTime > message.createTime { return }
        if spaces[space]?.lastMessage?.id == message.id, spaces[space]?.lastMessage?.reactions == message.reactions { return }
        spaces[space, default: SpaceInfo()].lastMessage = message
        if let sender = message.sender?.name { lookUp([sender]) }
    }

    /// Queues people to fetch; lookups made within a moment of each other go out as one batch request.
    func lookUp(_ users: [String]) {
        let new = Set(users).subtracting(requested).subtracting([api.auth.userName ?? ""])
        guard !new.isEmpty else { return }
        requested.formUnion(new)
        pending.formUnion(new)
        guard flush == nil else { return }
        flush = Task {
            try? await Task.sleep(for: .milliseconds(150))
            while !pending.isEmpty {
                let batch = Array(pending.prefix(200))  // batchGet's limit
                pending.subtract(batch)
                do {
                    for (user, person) in try await api.people(batch) {
                        // Keep a name Chat gave if People has none; take People's photo either way.
                        let updated = Person(name: person.name.isEmpty ? (people[user]?.name ?? "") : person.name,
                                             photo: person.photo)
                        if people[user] != updated { people[user] = updated }  // unchanged: no redraw
                    }
                } catch {
                    requested.subtract(batch)  // try again next time they're needed
                    problem = error.localizedDescription
                }
            }
            flush = nil
            saveContacts()
            scheduleSave()
        }
    }

    // MARK: Saved between launches

    /// What the app knew when it last ran. Tagged with the account, so another sign-in starts clean.
    private struct Snapshot: Codable {
        var user: String?
        var spaces: [ChatSpace]
        var people: [String: Person]
        var info: [String: SpaceInfo]
    }

    /// Only the most recent conversations keep their messages on disk; the rest keep the preview.
    private static let savedThreads = 25
    private static var snapshotFile: URL {
        URL.applicationSupportDirectory.appending(path: "Directory.json")
    }

    private func restore() {
        guard let user = api.auth.userName,
              let data = try? Data(contentsOf: Self.snapshotFile),
              let snapshot = try? ChatAPI.decoder.decode(Snapshot.self, from: data),
              snapshot.user == user else { return }
        savedSpaces = snapshot.spaces
        people = snapshot.people
        spaces = snapshot.info
        saveTask?.cancel()  // restoring isn't a change
        saveTask = nil
    }

    /// Saves a couple of seconds after the last change, so a burst of row loads writes once.
    func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task {
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            save()
        }
    }

    /// Writes now; also called when the wrist goes down, since the app may be suspended after that.
    func save() {
        saveTask?.cancel()
        saveTask = nil
        guard let user = api.auth.userName else { return }
        let keep = Set(savedSpaces.prefix(Self.savedThreads).map(\.name))
        var info = spaces
        for name in info.keys where !keep.contains(name) { info[name]?.recent = nil }
        let snapshot = Snapshot(user: user, spaces: savedSpaces, people: people, info: info)
        let file = Self.snapshotFile
        // Encoding hundreds of messages is real work; the main thread only copies the values.
        Task.detached(priority: .utility) {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            guard let data = try? encoder.encode(snapshot) else { return }
            try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: file, options: .atomic)
        }
    }

    /// Sign Out: nothing of this account stays on the watch.
    func forgetSaved() {
        savedSpaces = []
        saveTask?.cancel()  // the didSet just scheduled one
        saveTask = nil
        try? FileManager.default.removeItem(at: Self.snapshotFile)
    }
}
