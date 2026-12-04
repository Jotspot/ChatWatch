import Foundation

struct ChatSpace: Codable, Identifiable, Hashable {
    let name: String  // "spaces/AAAA…"
    let displayName: String?
    let spaceType: String?  // "SPACE", "GROUP_CHAT" or "DIRECT_MESSAGE"
    let lastActiveTime: Date?

    var id: String { name }
    var title: String {
        if let displayName, !displayName.isEmpty { return displayName }
        return spaceType == "DIRECT_MESSAGE" ? "Direct message" : "Group chat"
    }
}

struct ChatUser: Decodable {
    let name: String  // "users/123…"
    let displayName: String?
    let type: String?  // "HUMAN" or "BOT"
}

struct ChatAttachment: Codable {
    /// Points at uploaded content; Chat's media endpoint downloads it, and messages are sent with it.
    struct DataRef: Codable {
        let resourceName: String?
        let attachmentUploadToken: String?
    }

    let contentName: String?
    let contentType: String?
    let source: String?  // "UPLOADED_CONTENT" or "DRIVE_FILE" (Drive files have no data ref)
    let attachmentDataRef: DataRef?

    var isImage: Bool { contentType?.hasPrefix("image/") == true && attachmentDataRef?.resourceName != nil }
}

/// Codable so the directory can save recent messages between launches; it encodes back to Google's own shape.
struct ChatMessage: Codable, Identifiable {
    struct Sender: Codable { let name: String? }
    struct Reaction: Hashable { let emoji: String; let count: Int }

    let name: String
    let sender: Sender?
    let createTime: Date
    let text: String?
    let attachment: [ChatAttachment]?
    /// Emoji and how many people reacted with each, in Chat's order. Changed locally to show your reaction at once.
    var reactions: [Reaction]
    /// The message this one replies to (Chat's quote), as "spaces/…/messages/…".
    let quotedName: String?
    /// Google's own text for when this message last changed (created or edited). Quoting it must send this exactly,
    /// nanoseconds and all, which the Date (rounded to seconds) can't give back.
    let changeStamp: String

    var id: String { name }
    var attachments: [ChatAttachment] { attachment ?? [] }
    var bodyText: String? { text.flatMap { $0.isEmpty ? nil : $0 } }
    /// One line for the list: the text, else what was attached.
    var previewText: String {
        if let bodyText { return bodyText }
        if let first = attachments.first {
            return first.isImage ? "📷 Photo" : "📎 \(first.contentName ?? "Attachment")"
        }
        return "[Card or unsupported message]"
    }

    private enum CodingKeys: String, CodingKey {
        case name, sender, createTime, lastUpdateTime, text, attachment, emojiReactionSummaries, quotedMessageMetadata
    }

    private struct Summary: Codable {
        struct Emoji: Codable { let unicode: String? }
        let emoji: Emoji?
        let reactionCount: Int?
    }
    private struct Quoted: Codable { let name: String }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = try container.decode(String.self, forKey: .name)
        sender = try container.decodeIfPresent(Sender.self, forKey: .sender)
        createTime = try container.decode(Date.self, forKey: .createTime)
        text = try container.decodeIfPresent(String.self, forKey: .text)
        attachment = try container.decodeIfPresent([ChatAttachment].self, forKey: .attachment)
        // Reactions and quotes are extras: if Google changes their shape, still show the message.
        let summaries = (try? container.decodeIfPresent([Summary].self, forKey: .emojiReactionSummaries)) ?? nil
        reactions = (summaries ?? []).compactMap { summary in
            // Custom (workspace) emoji have no unicode; they can't be drawn here.
            guard let emoji = summary.emoji?.unicode, let count = summary.reactionCount, count > 0 else { return nil }
            return Reaction(emoji: emoji, count: count)
        }
        quotedName = ((try? container.decodeIfPresent(Quoted.self, forKey: .quotedMessageMetadata)) ?? nil)?.name
        let created = try container.decode(String.self, forKey: .createTime)
        let edited = try container.decodeIfPresent(String.self, forKey: .lastUpdateTime)
        changeStamp = edited.flatMap { $0.isEmpty ? nil : $0 } ?? created
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(name, forKey: .name)
        try container.encodeIfPresent(sender, forKey: .sender)
        try container.encode(createTime, forKey: .createTime)
        try container.encode(changeStamp, forKey: .lastUpdateTime)
        try container.encodeIfPresent(text, forKey: .text)
        try container.encodeIfPresent(attachment, forKey: .attachment)
        try container.encode(reactions.map { Summary(emoji: .init(unicode: $0.emoji), reactionCount: $0.count) },
                             forKey: .emojiReactionSummaries)
        try container.encodeIfPresent(quotedName.map(Quoted.init), forKey: .quotedMessageMetadata)
    }
}

/// The few Google Chat REST calls the app needs, made as the signed-in user.
@MainActor
struct ChatAPI {
    let auth: GoogleAuth

    /// All spaces and DMs, most recently active first.
    func spaces() async throws -> [ChatSpace] {
        struct Page: Decodable { let spaces: [ChatSpace]?; let nextPageToken: String? }
        var spaces: [ChatSpace] = []
        var token: String?
        repeat {
            var query = [URLQueryItem(name: "pageSize", value: "1000")]
            if let token { query.append(URLQueryItem(name: "pageToken", value: token)) }
            let page: Page = try await request("GET", "spaces", query: query)
            spaces += page.spaces ?? []
            token = page.nextPageToken.flatMap { $0.isEmpty ? nil : $0 }
        } while token != nil
        return spaces.sorted { ($0.lastActiveTime ?? .distantPast) > ($1.lastActiveTime ?? .distantPast) }
    }

    /// The newest messages in a space, oldest first.
    func messages(in space: String, count: Int = 30) async throws -> [ChatMessage] {
        try await messagePage(in: space, count: count).messages
    }

    /// A page of messages, oldest first: the newest ones, or with `token` the page before an earlier one.
    /// `older` is the token for the page before this one, nil at the start of the conversation.
    func messagePage(in space: String, count: Int = 30,
                     before token: String? = nil) async throws -> (messages: [ChatMessage], older: String?) {
        struct Page: Decodable { let messages: [ChatMessage]?; let nextPageToken: String? }
        var query = [
            URLQueryItem(name: "pageSize", value: String(count)),
            URLQueryItem(name: "orderBy", value: "createTime desc"),
        ]
        if let token { query.append(URLQueryItem(name: "pageToken", value: token)) }
        let page: Page = try await request("GET", "\(space)/messages", query: query)
        return ((page.messages ?? []).reversed(), page.nextPageToken.flatMap { $0.isEmpty ? nil : $0 })
    }

    /// The people in a space (not bots). `displayName` is usually empty when acting as a user.
    func members(of space: String) async throws -> [ChatUser] {
        struct Membership: Decodable { let member: ChatUser? }
        struct Page: Decodable { let memberships: [Membership]? }
        let page: Page = try await request("GET", "\(space)/members", query: [URLQueryItem(name: "pageSize", value: "100")])
        return (page.memberships ?? []).compactMap(\.member).filter { $0.type != "BOT" }
    }

    /// Names and photos from the People API, keyed by Chat user ("users/123"; People calls the same ID "people/123").
    func people(_ users: [String]) async throws -> [String: Person] {
        struct Name: Decodable { let displayName: String? }
        struct Photo: Decodable { let url: String?; let `default`: Bool? }
        struct Found: Decodable { let names: [Name]?; let photos: [Photo]? }
        struct Item: Decodable { let requestedResourceName: String; let person: Found? }
        struct Response: Decodable { let responses: [Item]? }

        var query = users.map { URLQueryItem(name: "resourceNames", value: $0.replacingOccurrences(of: "users/", with: "people/")) }
        query.append(URLQueryItem(name: "personFields", value: "names,photos"))
        for source in ["READ_SOURCE_TYPE_PROFILE", "READ_SOURCE_TYPE_CONTACT", "READ_SOURCE_TYPE_DOMAIN_CONTACT"] {
            query.append(URLQueryItem(name: "sources", value: source))
        }
        let response: Response = try await request("GET", "https://people.googleapis.com/v1/people:batchGet", query: query)

        var people: [String: Person] = [:]
        for item in response.responses ?? [] {
            guard let found = item.person,
                  let name = found.names?.lazy.compactMap(\.displayName).first(where: { !$0.isEmpty }) else { continue }
            // Google's generated letter avatar is `default`; drawing our own initials looks better.
            let photo = found.photos?.first { $0.default != true }?.url.flatMap(Person.photoURL)
            people[item.requestedResourceName.replacingOccurrences(of: "people/", with: "users/")] = Person(name: name, photo: photo)
        }
        return people
    }

    /// When you last read the space (in any Chat client), or nil if Google has none.
    func lastRead(_ space: String) async throws -> Date? {
        struct ReadState: Decodable { let lastReadTime: Date? }
        let state: ReadState = try await request("GET", "users/me/\(space)/spaceReadState")
        return state.lastReadTime
    }

    /// Marks the space read up to now, which clears it as unread in Chat everywhere.
    func markRead(_ space: String) async throws {
        struct ReadState: Decodable { let lastReadTime: Date? }
        let _: ReadState = try await request("PATCH", "users/me/\(space)/spaceReadState",
                                             query: [URLQueryItem(name: "updateMask", value: "lastReadTime")],
                                             body: ["lastReadTime": Date.now.ISO8601Format()])
    }

    /// The DM with one person, or a new group chat with several. Users are "users/123" or "users/someone@example.com".
    func startChat(with users: [String]) async throws -> ChatSpace {
        if users.count == 1, let existing: ChatSpace = try? await request("GET", "spaces:findDirectMessage",
                                                                          query: [URLQueryItem(name: "name", value: users[0])]) {
            return existing
        }
        struct Member: Encodable { let name: String; var type = "HUMAN" }
        struct Membership: Encodable { let member: Member }
        struct Space: Encodable { let spaceType: String }
        struct Setup: Encodable { let space: Space; let memberships: [Membership] }
        return try await request("POST", "spaces:setup", body: Setup(
            space: Space(spaceType: users.count == 1 ? "DIRECT_MESSAGE" : "GROUP_CHAT"),
            memberships: users.map { Membership(member: Member(name: $0)) }))
    }

    /// Posts a message; with `quoting`, it's a reply that shows the quoted message above it, as Chat's Reply does.
    @discardableResult
    func send(_ text: String = "", attachment: ChatAttachment.DataRef? = nil, quoting quoted: ChatMessage? = nil,
              to space: String) async throws -> ChatMessage {
        struct Item: Encodable { let attachmentDataRef: ChatAttachment.DataRef }
        struct Quote: Encodable { let name: String; let lastUpdateTime: String }
        struct Body: Encodable { let text: String?; let attachment: [Item]?; let quotedMessageMetadata: Quote? }
        return try await request("POST", "\(space)/messages", body: Body(
            text: text.isEmpty ? nil : text,
            attachment: attachment.map { [Item(attachmentDataRef: $0)] },
            quotedMessageMetadata: quoted.map { Quote(name: $0.name, lastUpdateTime: $0.changeStamp) }))
    }

    /// One message, for quotes of messages older than the loaded ones.
    func message(_ name: String) async throws -> ChatMessage {
        try await request("GET", name)
    }

    /// Adds your reaction to a message, or takes it back if you'd already reacted with that emoji.
    /// (Messages only carry counts, so this asks Google whether one of them is yours.) Returns true if it added one.
    @discardableResult
    func toggleReaction(_ emoji: String, on message: String) async throws -> Bool {
        struct Reaction: Decodable { let name: String }
        struct Page: Decodable { let reactions: [Reaction]? }
        struct Empty: Decodable {}
        let me = auth.userName ?? "users/me"
        let page: Page = try await request("GET", "\(message)/reactions", query: [
            URLQueryItem(name: "filter", value: "emoji.unicode = \"\(emoji)\" AND user.name = \"\(me)\""),
        ])
        if let mine = page.reactions?.first {
            let _: Empty = try await request("DELETE", mine.name)
            return false
        } else {
            struct Emoji: Encodable { let unicode: String }
            struct Body: Encodable { let emoji: Emoji }
            let _: Reaction = try await request("POST", "\(message)/reactions", body: Body(emoji: Emoji(unicode: emoji)))
            return true
        }
    }

    /// The bytes of an uploaded attachment (`attachmentDataRef.resourceName`).
    func download(_ resourceName: String) async throws -> Data {
        try await perform("GET", "media/\(resourceName)", query: [URLQueryItem(name: "alt", value: "media")])
    }

    /// Uploads a file to a space; send a message with the returned ref to post it.
    func upload(_ data: Data, filename: String, contentType: String, to space: String) async throws -> ChatAttachment.DataRef {
        // Multipart: JSON metadata, then the file.
        let boundary = "ChatWatch-\(UUID().uuidString)"
        var body = Data()
        body.append(Data("--\(boundary)\r\nContent-Type: application/json; charset=UTF-8\r\n\r\n".utf8))
        body.append(try JSONEncoder().encode(["filename": filename]))
        body.append(Data("\r\n--\(boundary)\r\nContent-Type: \(contentType)\r\n\r\n".utf8))
        body.append(data)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))

        struct Uploaded: Decodable { let attachmentDataRef: ChatAttachment.DataRef }
        let response = try await perform("POST", "https://chat.googleapis.com/upload/v1/\(space)/attachments:upload",
                                         query: [URLQueryItem(name: "uploadType", value: "multipart")],
                                         body: body, contentType: "multipart/related; boundary=\(boundary)")
        return try Self.decoder.decode(Uploaded.self, from: response).attachmentDataRef
    }

    // MARK: Requests

    private struct APIError: Decodable {
        struct Detail: Decodable { let message: String? }
        let error: Detail
    }

    private func request<T: Decodable>(_ method: String, _ path: String, query: [URLQueryItem] = [],
                                       body: (any Encodable)? = nil) async throws -> T {
        let data = try await perform(method, path, query: query,
                                     body: try body.map { try JSONEncoder().encode($0) }, contentType: "application/json")
        // Decoded off the main thread: a thread polls every 2 s and the list loads many rows at once, and decoding
        // pages of messages on the main thread is what made scrolling and taps freeze.
        return try await Task.detached(priority: .userInitiated) { try ChatAPI.decoder.decode(T.self, from: data) }.value
    }

    /// Sends a request with the access token and returns the raw response body, or throws Google's error message.
    private func perform(_ method: String, _ path: String, query: [URLQueryItem] = [],
                         body: Data? = nil, contentType: String? = nil) async throws -> Data {
        if Demo.isOn { return Demo.response(method, path, query: query) }
        var components = URLComponents(string: path.hasPrefix("https://") ? path : "https://chat.googleapis.com/v1/\(path)")!
        if !query.isEmpty { components.queryItems = query }
        var request = URLRequest(url: components.url!)
        request.httpMethod = method
        request.setValue("Bearer \(try await auth.accessToken())", forHTTPHeaderField: "Authorization")
        if let body {
            request.setValue(contentType, forHTTPHeaderField: "Content-Type")
            request.httpBody = body
        }

        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            let message = (try? JSONDecoder().decode(APIError.self, from: data))?.error.message
            throw AppError(message ?? "Chat error \(status).")
        }
        return data
    }

    /// Also reads the directory's saved copy (written with `.iso8601` dates). Used off the main thread; decoding
    /// doesn't change it, and ISO8601DateFormatter is thread-safe.
    nonisolated(unsafe) static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        let formatter = ISO8601DateFormatter()
        decoder.dateDecodingStrategy = .custom { decoder in
            let string = try decoder.singleValueContainer().decode(String.self)
            // Google sends up to nanoseconds ("…41.123456789Z"); seconds are plenty here. Cut the fraction by hand:
            // a regex per timestamp was slow with hundreds of them per poll.
            var trimmed = string
            if let dot = trimmed.firstIndex(of: ".") {
                let end = trimmed[dot...].dropFirst().firstIndex { !$0.isNumber } ?? trimmed.endIndex
                trimmed.removeSubrange(dot..<end)
            }
            guard let date = formatter.date(from: trimmed) else {
                throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Bad date \(string)"))
            }
            return date
        }
        return decoder
    }()
}
