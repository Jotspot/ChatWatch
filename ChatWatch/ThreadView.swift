import PhotosUI
import SwiftUI
import WatchKit

/// One conversation, laid out like Messages in Google Chat's colors. Polls while it's on screen.
struct ThreadView: View {
    private static let pollInterval: Duration = .seconds(2)
    /// Messages from one person closer together than this share a group (one name, one photo).
    private static let groupGap: TimeInterval = 5 * 60
    /// A gap longer than this gets a time label above it.
    private static let timeGap: TimeInterval = 15 * 60
    /// Empty space at the end of the scroll, so the last message can scroll clear of the floating reply bar.
    private static let barRoom: CGFloat = 50
    private static let bottomID = "bottom"
    /// With at least this many unread, opening the thread starts at the divider instead of the bottom.
    private static let unreadJump = 4

    let space: ChatSpace
    @Environment(Directory.self) private var directory
    @Environment(\.scenePhase) private var scenePhase
    @State private var messages: [ChatMessage] = []
    @State private var error: String?
    /// Sent from here and not confirmed by Google yet, shown as faded bubbles labeled "Sending…".
    @State private var pending: [Outgoing] = []
    /// Reactions you've added from here ("message emoji"), so tapping one again shows as taking it back.
    @State private var myReactions: Set<String> = []
    @State private var showsPlusMenu = false
    /// Hold-to-talk on the reply pill.
    @State private var dictation = Dictation()
    /// Swiped up to dictate without a Groq key: ask for one.
    @State private var asksForKey = false
    /// Long-pressed: shows the reaction picker.
    @State private var reactingTo: ChatMessage?
    /// Swiped right (or Reply picked): the next message quotes it.
    @State private var replyingTo: ChatMessage?
    /// Briefly lit up after tapping a quote of it.
    @State private var highlighted: String?
    /// Where the next older page starts; nil before the first load and once the conversation's start is loaded.
    @State private var olderToken: String?
    @State private var reachedStart = false
    @State private var isLoadingOlder = false
    /// The messages on screen came from Google this visit (before that they're the prefetched page).
    @State private var isLive = false
    /// When you'd last read this chat before opening it; messages after it sit below the unread divider.
    /// Kept for the visit even though opening marks the chat read; sending a message clears it.
    @State private var readUntil: Date?
    /// Decided where to start (at the divider or the bottom), so later messages don't jump back to the divider.
    @State private var placedUnread = false

    private var api: ChatAPI { directory.api }

    /// Set once the prefetched page is on screen, so coming back from a sheet doesn't put it back.
    @State private var seeded = false

    /// The page the list row prefetched (or saved last launch): the thread shows at once, then the live page
    /// replaces it. Its older token isn't used until then, so scrolling up can't mix the two.
    /// Done in onAppear (before the first frame) rather than init: reading the directory in init made the list behind
    /// this view redraw on every poll.
    private func seed() {
        guard !seeded else { return }
        seeded = true
        let info = directory.spaces[space.name]
        if messages.isEmpty { messages = info?.recent?.messages ?? [] }
        if let lastRead = info?.lastRead, lastRead != .distantPast { readUntil = lastRead }
    }

    /// The first message you hadn't seen: someone else's, newer than when you last read the chat.
    private var firstUnread: String? {
        guard let readUntil else { return nil }
        return messages.first { $0.createTime > readUntil && $0.sender?.name != api.auth.userName }?.id
    }

    private func unreadCount(from first: String?) -> Int {
        guard let first, let index = messages.firstIndex(where: { $0.id == first }) else { return 0 }
        return messages[index...].filter { $0.sender?.name != api.auth.userName }.count
    }

    var body: some View {
        // The bar sits over the scroll rather than in it, so it stays put while you scroll back through older messages.
        ZStack(alignment: .bottom) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 2) {
                        // Scrolling up to here loads the 30 messages before these.
                        if olderToken != nil {
                            ProgressView()
                                .frame(height: 30)
                                .onAppear { Task { await loadOlder(keepingPlaceWith: proxy) } }
                        } else if reachedStart && !messages.isEmpty {
                            Text("Start of conversation")
                                .font(.system(size: 11))
                                .foregroundStyle(Theme.tertiary)
                                .padding(.vertical, 6)
                        }
                        // Worked out once per update, not once per row.
                        let unread = firstUnread
                        let unreadTotal = unreadCount(from: unread)
                        ForEach(Array(messages.enumerated()), id: \.element.id) { index, _ in
                            row(at: index, unread: unread, unreadTotal: unreadTotal) { name in
                                Task { await jump(to: name, with: proxy) }
                            }
                        }
                        ForEach(pending) { outgoing in
                            OutgoingRow(outgoing: outgoing) { Task { await deliver(outgoing.id) } }
                                .transition(.move(edge: .bottom).combined(with: .opacity))
                        }
                        if let error {
                            Text(error)
                                .font(.footnote)
                                .foregroundStyle(.red)
                        }
                        Color.clear
                            .frame(height: Self.barRoom + (replyingTo == nil ? 0 : 40))
                            .id(Self.bottomID)
                    }
                }
                .defaultScrollAnchor(.bottom)
                .onChange(of: messages.last?.id) { scrollToLatest(proxy) }
                .onChange(of: readUntil) { scrollToLatest(proxy) }
                .onAppear(perform: seed)
                .task {
                    await Task.yield()  // once the rows are laid out
                    scrollToLatest(proxy)
                    // Demo mode (screenshots): names arrive after the first layout, so settle at the bottom again.
                    if Demo.isOn {
                        while messages.isEmpty, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(200)) }
                        try? await Task.sleep(for: .seconds(2))
                        guard !Task.isCancelled else { return }
                        proxy.scrollTo(Self.bottomID, anchor: .bottom)
                        if let phase = Demo.dictation { dictation.showDemo(phase) }
                    }
                }
                .onChange(of: pending.count) {
                    withAnimation { proxy.scrollTo(Self.bottomID, anchor: .bottom) }
                }
            }

            VStack(spacing: 4) {
                if let replyingTo {
                    ReplyingBanner(quote: quote(of: replyingTo)) { self.replyingTo = nil }
                }
                ReplyBar(dictation: dictation,
                         onPlus: { showsPlusMenu = true },
                         onHold: { down in
                             guard Keys.shared.hasGroqKey else {
                                 if down { asksForKey = true }
                                 return
                             }
                             Task { if down { await dictation.start() } else { await dictation.stop() } }
                         },
                         onSend: { text in Task { await send(text) } })
            }
            .padding(.horizontal, 8)  // clears the display's rounded corners
            .padding(.bottom, 4)
        }
        .ignoresSafeArea(edges: .bottom)  // the bar sits on the screen's bottom edge, like Messages
        .navigationTitle(directory.title(for: space))
        .sheet(isPresented: $showsPlusMenu) {
            PlusMenu { text in
                showsPlusMenu = false
                Task { await send(text) }
            } onPhoto: { photo in
                showsPlusMenu = false
                Task { await sendPhoto(photo) }
            }
        }
        // The transcript, once you let go; closing it throws the recording away.
        .sheet(isPresented: Binding(get: { dictation.hasResult }, set: { if !$0 { dictation.reset() } })) {
            TranscriptView(dictation: dictation, quote: replyingTo.map(quote(of:))) { text in Task { await send(text) } }
        }
        .onDisappear { dictation.reset() }
        .sheet(isPresented: $asksForKey) {
            GroqKeyView(reason: .dictation) { asksForKey = false }
        }
        .sheet(item: $reactingTo) { message in
            ReactionPicker(message: message) { emoji in
                reactingTo = nil
                Task { await react(emoji, to: message) }
            } onReply: {
                reactingTo = nil
                replyingTo = message
            }
        }
        .task(id: scenePhase) {
            // Cancelled when the view goes away or the wrist goes down, so polling only runs while you're looking;
            // raising your wrist restarts it with an immediate load.
            guard scenePhase == .active else { return }
            while !Task.isCancelled {
                await load()
                try? await Task.sleep(for: Self.pollInterval)
            }
        }
    }

    private func row(at index: Int, unread: String?, unreadTotal: Int,
                     onQuoteTap: @escaping (String) -> Void) -> some View {
        let message = messages[index]
        let previous = index > 0 ? messages[index - 1] : nil
        let next = index + 1 < messages.count ? messages[index + 1] : nil
        let showsTime = previous.map { message.createTime.timeIntervalSince($0.createTime) > Self.timeGap } ?? true
        let startsGroup = !Self.sameGroup(previous, message)
        let isMine = message.sender?.name == api.auth.userName

        return VStack(spacing: 2) {
            if message.id == unread {
                UnreadDivider(count: unreadTotal)
            }
            if showsTime {
                Text(message.createTime.threadLabel)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Theme.tertiary)
                    .padding(.top, 8)
                    .padding(.bottom, 2)
            }
            MessageRow(message: message,
                       sender: directory.person(message.sender?.name),
                       quote: message.quotedName.map { name in
                           // Older than the loaded messages: fetched on its own, so the quote still shows.
                           (messages.first { $0.name == name } ?? directory.message(name)).map(quote(of:))
                               ?? Quote(name: "", fullName: "", photo: nil, text: "…", target: name)
                       },
                       isHighlighted: highlighted == message.id,
                       onQuoteTap: { message.quotedName.map(onQuoteTap) },
                       isMine: isMine,
                       showsName: !isMine && startsGroup && space.spaceType != "DIRECT_MESSAGE",
                       startsGroup: startsGroup,
                       endsGroup: !Self.sameGroup(message, next),
                       onReact: { emoji in Task { await react(emoji, to: message) } },
                       onLongPress: { reactingTo = message },
                       onReply: { replyingTo = message })
        }
        .padding(.top, startsGroup && !showsTime ? 6 : 0)
    }

    private func quote(of message: ChatMessage) -> Quote {
        let isMine = message.sender?.name == api.auth.userName
        let person = isMine ? nil : directory.person(message.sender?.name)
        return Quote(name: isMine ? "You" : person?.firstName ?? "",
                     fullName: isMine ? "You" : person?.name ?? "",
                     photo: person?.photo,
                     text: message.previewText,
                     target: message.name)
    }

    /// Scrolls to the quoted message and lights it up for a moment, loading older pages (up to 5) to reach it.
    /// If it's further back than that, the watch buzzes instead.
    private func jump(to name: String, with proxy: ScrollViewProxy) async {
        var pages = 0
        while !messages.contains(where: { $0.id == name }), olderToken != nil, pages < 5 {
            await loadOlder(keepingPlaceWith: proxy)
            pages += 1
        }
        guard messages.contains(where: { $0.id == name }) else {
            WKInterfaceDevice.current().play(.failure)
            return
        }
        WKInterfaceDevice.current().play(.click)
        withAnimation(.smooth(duration: 0.4)) { proxy.scrollTo(name, anchor: .center) }
        withAnimation(.easeOut(duration: 0.2)) { highlighted = name }
        Task {
            try? await Task.sleep(for: .seconds(1.4))
            if highlighted == name { withAnimation(.easeInOut(duration: 0.5)) { highlighted = nil } }
        }
    }

    /// The bottom, as usual; but the first time there's a pile of unread, the divider at the top of the screen,
    /// so you read down from where you left off.
    private func scrollToLatest(_ proxy: ScrollViewProxy) {
        if !placedUnread, readUntil != nil, !messages.isEmpty {
            placedUnread = true
            if let firstUnread, unreadCount(from: firstUnread) >= Self.unreadJump {
                proxy.scrollTo(firstUnread, anchor: .top)  // the divider is the top of that message's row
                return
            }
        }
        proxy.scrollTo(Self.bottomID, anchor: .bottom)
    }

    private static func sameContent(_ first: [ChatMessage], _ second: [ChatMessage]) -> Bool {
        first.count == second.count && zip(first, second).allSatisfy { a, b in
            a.id == b.id && a.changeStamp == b.changeStamp && a.reactions == b.reactions
        }
    }

    private static func sameGroup(_ first: ChatMessage?, _ second: ChatMessage?) -> Bool {
        guard let first, let second else { return false }
        return first.sender?.name == second.sender?.name
            && second.createTime.timeIntervalSince(first.createTime) < groupGap
    }

    /// The newest page, merged with any older pages already loaded (so polling doesn't drop what you scrolled back to).
    private func load() async {
        do {
            let page = try await api.messagePage(in: space.name)
            let newest = page.messages
            if !isLive {
                // Opened from the list without a known read time (e.g. from Siri): ask before marking it read.
                if readUntil == nil, directory.spaces[space.name]?.lastRead == nil,
                   let lastRead = (try? await api.lastRead(space.name)) ?? nil, lastRead != .distantPast {
                    readUntil = lastRead
                }
                // The prefetched page is only a stand-in; start over from Google's.
                messages = newest
                olderToken = page.older
                reachedStart = page.older == nil
                isLive = true
            } else {
                let cutoff = newest.first?.createTime ?? .distantFuture
                let older = messages.filter { message in
                    message.createTime < cutoff && !newest.contains { $0.id == message.id }
                }
                // Most polls bring nothing new; assigning anyway redrew every bubble every 2 s.
                let merged = older + newest
                if !Self.sameContent(merged, messages) { messages = merged }
            }
            if error != nil { error = nil }
            directory.noteRecent(newest, older: page.older, in: space.name)
            directory.lookUp(messages.compactMap(\.sender?.name))
            await directory.markRead(space.name)
        } catch where !error.isCancellation {
            self.error = error.localizedDescription
        } catch {}
    }

    /// The page before the oldest loaded message, added above it without moving what's on screen.
    private func loadOlder(keepingPlaceWith proxy: ScrollViewProxy) async {
        guard let token = olderToken, !isLoadingOlder else { return }
        isLoadingOlder = true
        defer { isLoadingOlder = false }
        do {
            let page = try await api.messagePage(in: space.name, before: token)
            let anchor = messages.first?.id
            let earlier = page.messages.filter { message in !messages.contains { $0.id == message.id } }
            messages = earlier + messages
            olderToken = page.older
            reachedStart = page.older == nil
            directory.lookUp(earlier.compactMap(\.sender?.name))
            // Once the new rows are laid out, put the message that was at the top back at the top.
            await Task.yield()
            if let anchor { proxy.scrollTo(anchor, anchor: .top) }
        } catch where !error.isCancellation {
            self.error = error.localizedDescription
        } catch {}
    }

    private func send(_ text: String) async {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        await post(preview: text) { try await api.send(text, quoting: $0, to: space.name) }
    }

    /// Uploads a photo from the watch's library as a JPEG (shrunk, to keep the upload quick), then posts it.
    private func sendPhoto(_ item: PhotosPickerItem) async {
        await post(preview: "📷 Photo") { quoted in
            guard let data = try await item.loadTransferable(type: Data.self),
                  let jpeg = UIImage.downsampled(from: data, maxPixels: 1600)?.jpegData(compressionQuality: 0.8) else {
                throw AppError("Couldn't read that photo.")
            }
            let ref = try await api.upload(jpeg, filename: "Photo.jpg", contentType: "image/jpeg", to: space.name)
            return try await api.send(attachment: ref, quoting: quoted, to: space.name)
        }
    }

    /// Shows the message straight away as "Sending…" (the bar is free again at once), as a reply to `replyingTo`
    /// if one is picked, then sends it.
    private func post(preview: String, _ send: @escaping (ChatMessage?) async throws -> ChatMessage) async {
        let outgoing = Outgoing(text: preview, quoted: replyingTo, quote: replyingTo.map(quote(of:)), send: send)
        replyingTo = nil
        placedUnread = true
        withAnimation { readUntil = nil }  // you've answered, so it's all read
        withAnimation(.snappy) { pending.append(outgoing) }
        await deliver(outgoing.id)
    }

    /// Sends (or retries) a pending message. Google's reply is the real message, so it takes the pending one's
    /// place without waiting for the next poll.
    private func deliver(_ id: UUID) async {
        guard let outgoing = pending.first(where: { $0.id == id }) else { return }
        setFailed(id, false)
        do {
            let sent = try await outgoing.send(outgoing.quoted)
            withAnimation(.snappy) {
                pending.removeAll { $0.id == id }
                if !messages.contains(where: { $0.id == sent.id }) { messages.append(sent) }
            }
            directory.noteLatest(sent, in: space.name)
        } catch {
            setFailed(id, true)
            self.error = error.localizedDescription
        }
    }

    private func setFailed(_ id: UUID, _ failed: Bool) {
        if let index = pending.firstIndex(where: { $0.id == id }) { pending[index].failed = failed }
    }

    /// Shows the change at once, then tells Google. Messages don't say whether a reaction is yours, so the guess
    /// (add, unless you added it here) is corrected by Google's answer, and undone if the call fails.
    private func react(_ emoji: String, to message: ChatMessage) async {
        WKInterfaceDevice.current().play(.click)
        let key = "\(message.id) \(emoji)"
        let adding = !myReactions.contains(key)
        withAnimation(.bouncy) { adjust(emoji, on: message.id, by: adding ? 1 : -1) }
        do {
            let added = try await api.toggleReaction(emoji, on: message.name)
            if added != adding { withAnimation(.bouncy) { adjust(emoji, on: message.id, by: added ? 2 : -2) } }
            if added { myReactions.insert(key) } else { myReactions.remove(key) }
        } catch {
            withAnimation { adjust(emoji, on: message.id, by: adding ? -1 : 1) }
            self.error = error.localizedDescription
        }
    }

    private func adjust(_ emoji: String, on id: String, by change: Int) {
        guard let index = messages.firstIndex(where: { $0.id == id }) else { return }
        var reactions = messages[index].reactions
        if let at = reactions.firstIndex(where: { $0.emoji == emoji }) {
            let count = reactions[at].count + change
            if count > 0 { reactions[at] = .init(emoji: emoji, count: count) } else { reactions.remove(at: at) }
        } else if change > 0 {
            reactions.append(.init(emoji: emoji, count: change))
        }
        messages[index].reactions = reactions
    }
}

/// "3 unread messages" between two thin lines, above the first message you hadn't seen (as Google Chat does).
private struct UnreadDivider: View {
    let count: Int

    var body: some View {
        HStack(spacing: 6) {
            line
            Text(count == 1 ? "1 unread message" : "\(count) unread messages")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Theme.accent)
                .lineLimit(1)
                .fixedSize()
            line
        }
        .padding(.vertical, 6)
        .accessibilityElement(children: .combine)
    }

    private var line: some View {
        Capsule()
            .fill(Theme.accent.opacity(0.6))
            .frame(height: 1)
    }
}

/// A message on its way: shown at once, replaced by the real one when Google confirms it.
private struct Outgoing: Identifiable {
    let id = UUID()
    /// The text, or "📷 Photo".
    let text: String
    let quoted: ChatMessage?
    let quote: Quote?
    let send: (ChatMessage?) async throws -> ChatMessage
    var failed = false
}

/// Your bubble, faded until it's sent, with "Sending…" under it; if it fails, tapping it tries again.
private struct OutgoingRow: View {
    let outgoing: Outgoing
    let onRetry: () -> Void

    var body: some View {
        VStack(alignment: .trailing, spacing: 3) {
            BubbleContent(text: outgoing.text, quote: outgoing.quote, textColor: Theme.mineText)
                .background(Theme.mine, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .opacity(outgoing.failed ? 1 : 0.6)
            Text(outgoing.failed ? "Not sent. Tap to retry." : "Sending…")
                .font(.system(size: 11))
                .foregroundStyle(outgoing.failed ? .red : Theme.tertiary)
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .padding(.leading, 24)
        .padding(.top, 4)
        .contentShape(Rectangle())
        .onTapGesture { if outgoing.failed { onRetry() } }
    }
}

/// Who and what a reply quotes.
struct Quote {
    /// Short: first name or "You" (the replying banner).
    let name: String
    /// Full name or "You" (inside the bubble).
    let fullName: String
    let photo: URL?
    let text: String
    /// The quoted message, to jump to.
    let target: String
}

/// A bubble's inside: a reply's quote card on top (Google Chat's layout), then the text. Either can be missing.
struct BubbleContent: View {
    let text: String?
    let quote: Quote?
    let textColor: Color
    var onQuoteTap: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let quote {
                QuoteCard(quote: quote)
                    .onTapGesture(perform: onQuoteTap)
            }
            if let text {
                Text(text)
                    .font(.system(size: 16))
                    .foregroundStyle(textColor)
                    .padding(.horizontal, quote == nil ? 0 : 6)
                    .padding(.bottom, quote == nil ? 0 : 2)
            }
        }
        .padding(.horizontal, quote == nil ? 10 : 4)
        .padding(.vertical, quote == nil ? 6 : 4)
    }
}

/// The quoted message inside a reply: quote mark, their photo and name, then what they said, on a darker card.
struct QuoteCard: View {
    let quote: Quote
    var lines = 2

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                Image(systemName: "quote.opening")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(Theme.quoteMark)
                if !quote.fullName.isEmpty {
                    if quote.fullName != "You" {
                        Avatar(name: quote.fullName, photo: quote.photo, size: 14)
                    }
                    Text(quote.fullName)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Theme.mineText)
                        .lineLimit(1)
                }
            }
            Text(quote.text)
                .font(.system(size: 13))
                .foregroundStyle(Theme.secondary)
                .lineLimit(lines)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.quoteCard, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

/// Above the reply bar while replying: the same quote card the sent reply will carry (quote mark, photo, name, text),
/// so what you see while writing matches the bubble that gets sent. The × cancels.
private struct ReplyingBanner: View {
    let quote: Quote
    let onCancel: () -> Void

    var body: some View {
        HStack(spacing: 2) {
            QuoteCard(quote: quote, lines: 1)
            Button(action: onCancel) {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(Theme.secondary)
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Cancel reply")
        }
        .padding(4)
        .glassBackground(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}

/// Messages' input row: a round + button and a capsule field. Tapping the field opens the system input (dictation,
/// Scribble, keyboard); swiping up from it records a message for Whisper until you let go.
private struct ReplyBar: View {
    // Messages' proportions: a smaller + circle beside a taller pill.
    private static let buttonSize: CGFloat = 30
    private static let fieldHeight: CGFloat = 38
    /// How far up the finger has to go to start recording.
    private static let swipeToRecord: CGFloat = 20

    /// Read here rather than passed in, so the waveform's ~16 updates a second redraw only the bar, not the thread.
    let dictation: Dictation
    let onPlus: () -> Void
    /// true when a swipe up starts recording, false when the finger lifts. nil turns the swipe off. Without a Groq key
    /// the thread still gets the swipe, and asks for a key instead of recording.
    let onHold: ((Bool) -> Void)?
    let onSend: (String) -> Void
    /// Latches on once the finger is far enough up, and resets by itself however the touch ends (lifted or
    /// cancelled), so recording can't get stuck on.
    @GestureState private var isHolding = false
    /// How far up the finger is (0 when not dragging), driving the mic bubble and the pill's lift.
    @GestureState private var pull: CGFloat = 0

    private var recordingSince: Date? { dictation.recordingSince }
    private var levels: [CGFloat] { dictation.levels }
    private var isRecording: Bool { recordingSince != nil }
    /// 0…1 toward starting a recording.
    private var progress: CGFloat { min(pull / Self.swipeToRecord, 1) }
    /// The pill follows the finger, then resists past the threshold (rubber band).
    private var lift: CGFloat {
        pull <= Self.swipeToRecord ? -pull * 0.5 : -(Self.swipeToRecord * 0.5 + sqrt(pull - Self.swipeToRecord) * 2)
    }

    var body: some View {
        HStack(spacing: 6) {
            Button(action: onPlus) {
                Image(systemName: "plus")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: Self.buttonSize, height: Self.buttonSize)
                    .glassBackground(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Photos and quick replies")
            .opacity(isRecording ? 0 : 1)
            .frame(width: isRecording ? 0 : Self.buttonSize)  // the pill takes the whole row while recording

            TextFieldLink(prompt: Text("Google Chat")) {
                label
                    .padding(.horizontal, 14)
                    .frame(maxWidth: .infinity, minHeight: Self.fieldHeight, alignment: .leading)
                    .glassBackground(Capsule(), tint: isRecording ? .red.opacity(0.45) : nil)
            } onSubmit: { text in
                onSend(text)
            }
            .buttonStyle(.plain)
            .scaleEffect(isRecording ? 1.04 : 1 + progress * 0.03)
            .offset(y: lift)
            // A drag wins over the field's tap, so letting go doesn't also open the keyboard; a plain tap never moves
            // far enough to be a drag.
            .highPriorityGesture(
                DragGesture(minimumDistance: 8)
                    .updating($isHolding) { drag, holding, _ in
                        if drag.translation.height <= -Self.swipeToRecord { holding = true }
                    }
                    .updating($pull) { drag, pull, _ in
                        pull = max(-drag.translation.height, 0)
                    },
                including: onHold == nil ? .subviews : .all)
            .onChange(of: isHolding) { onHold?(isHolding) }
        }
        .animation(.interactiveSpring(response: 0.25, dampingFraction: 0.7), value: pull)
        // Snaps into recording with a bounce, and springs back down on release.
        .animation(.bouncy(duration: 0.4, extraBounce: 0.2), value: isRecording)
    }

    @ViewBuilder
    private var label: some View {
        if let since = recordingSince {
            HStack(spacing: 6) {
                // A breathing red dot.
                PhaseAnimator([1.0, 0.35]) { opacity in
                    Circle()
                        .fill(.red)
                        .frame(width: 8, height: 8)
                        .opacity(opacity)
                } animation: { _ in .easeInOut(duration: 0.6) }
                TimelineView(.periodic(from: since, by: 1)) { context in
                    Text(Duration.seconds(context.date.timeIntervalSince(since)).formatted(.time(pattern: .minuteSecond)))
                        .font(.system(size: 15, weight: .medium).monospacedDigit())
                        .foregroundStyle(.white)
                        .contentTransition(.numericText())
                }
                Waveform(levels: levels)
            }
            .transition(.asymmetric(insertion: .scale(scale: 0.8).combined(with: .opacity), removal: .opacity))
        } else {
            Text("Google Chat")
                .font(.system(size: 17))
                .foregroundStyle(Theme.inputPlaceholder)
                .lineLimit(1)
                .transition(.opacity)
        }
    }
}

/// Live bars from the microphone's loudness, newest on the right.
private struct Waveform: View {
    let levels: [CGFloat]

    var body: some View {
        HStack(spacing: 2) {
            ForEach(levels.indices, id: \.self) { index in
                Capsule()
                    .fill(.white.opacity(0.5 + 0.5 * levels[index]))
                    .frame(width: 2.5, height: 3 + levels[index] * 18)
            }
        }
        .frame(height: 21)
        .animation(.easeOut(duration: 0.08), value: levels)
    }
}

/// Behind the + button: a photo from the watch's library, or a quick reply. One tap sends.
private struct PlusMenu: View {
    private static let replies = ["👍", "❤️", "😂", "OK", "Thanks!", "On my way!", "Sounds good", "Can't talk right now"]

    let onPick: (String) -> Void
    let onPhoto: (PhotosPickerItem) -> Void
    @State private var photo: PhotosPickerItem?

    var body: some View {
        List {
            PhotosPicker(selection: $photo, matching: .images) {
                Label("Photo", systemImage: "photo")
            }
            ForEach(Self.replies, id: \.self) { reply in
                Button(reply) { onPick(reply) }
            }
        }
        .onChange(of: photo) {
            if let photo { onPhoto(photo) }
        }
    }
}

/// After a long press: react with an emoji (tapping one you already used takes it back), or reply.
private struct ReactionPicker: View {
    private static let emoji = ["👍", "❤️", "😂", "😮", "😢", "🙏", "🔥", "🎉"]

    let message: ChatMessage
    let onReact: (String) -> Void
    let onReply: () -> Void

    var body: some View {
        ScrollView {
            VStack(spacing: 10) {
                Text(message.previewText)
                    .font(.system(size: 14))
                    .foregroundStyle(Theme.secondary)
                    .lineLimit(3)
                    .frame(maxWidth: .infinity, alignment: .leading)
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 4), spacing: 6) {
                    ForEach(Self.emoji, id: \.self) { emoji in
                        Button { onReact(emoji) } label: {
                            Text(emoji)
                                .font(.system(size: 24))
                                .frame(width: 40, height: 40)
                                .glassBackground(Circle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                Button(action: onReply) {
                    Label("Reply", systemImage: "arrowshape.turn.up.left")
                }
            }
        }
    }
}

/// A bubble, with the sender's photo beside the last one of their group and their name above the first (group chats only).
/// Double tap gives it a 👍, a long press opens the reaction picker, and swiping it right replies.
private struct MessageRow: View {
    private static let avatarSize: CGFloat = 22
    private static let round: CGFloat = 16
    /// Corners where bubbles in a group meet, as in Google Chat.
    private static let joined: CGFloat = 5
    /// How far a swipe has to go to start a reply.
    private static let swipeToReply: CGFloat = 45

    let message: ChatMessage
    let sender: Person?
    let quote: Quote?
    /// Just jumped to from a quote of it.
    let isHighlighted: Bool
    let onQuoteTap: () -> Void
    let isMine: Bool
    let showsName: Bool
    let startsGroup: Bool
    let endsGroup: Bool
    let onReact: (String) -> Void
    let onLongPress: () -> Void
    let onReply: () -> Void
    @State private var swipe: CGFloat = 0

    var body: some View {
        layout
            // Lit up for a moment when a quote of it is tapped.
            .background {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(Theme.accent.opacity(isHighlighted ? 0.25 : 0))
                    .padding(-3)
            }
            .scaleEffect(isHighlighted ? 1.03 : 1)
            .animation(.bouncy(duration: 0.35), value: isHighlighted)
            .offset(x: swipe)
            // The reply arrow appears behind the row as it slides right.
            .background(alignment: .leading) {
                Image(systemName: "arrowshape.turn.up.left.fill")
                    .font(.system(size: 14))
                    .foregroundStyle(swipe >= Self.swipeToReply ? Theme.accent : Theme.tertiary)
                    .opacity(min(swipe / Self.swipeToReply, 1))
                    .padding(.leading, 4)
            }
            .contentShape(Rectangle())
            // Alongside the scroll's own drag, so up and down still scrolls; only rightward drags count.
            .simultaneousGesture(
                DragGesture(minimumDistance: 12)
                    .onChanged { drag in
                        let dx = drag.translation.width
                        guard dx > 0, dx > abs(drag.translation.height) else { return }
                        let reached = swipe >= Self.swipeToReply
                        swipe = min(dx * 0.6, Self.swipeToReply + 10)  // a little resistance
                        if !reached && swipe >= Self.swipeToReply { WKInterfaceDevice.current().play(.click) }
                    }
                    .onEnded { _ in
                        if swipe >= Self.swipeToReply { onReply() }
                        withAnimation(.spring(duration: 0.25)) { swipe = 0 }
                    }
            )
    }

    @ViewBuilder
    private var layout: some View {
        if isMine {
            VStack(alignment: .trailing, spacing: 3) {
                content
                reactions
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
            .padding(.leading, 24)
        } else {
            VStack(alignment: .leading, spacing: 2) {
                if showsName {
                    Text(sender?.name ?? "")
                        .font(.system(size: 12))
                        .foregroundStyle(Theme.tertiary)
                        .padding(.leading, Self.avatarSize + 14)
                }
                // The photo lines up with the bubble's bottom; reactions go underneath, so they don't push it down.
                HStack(alignment: .bottom, spacing: 4) {
                    if endsGroup {
                        Avatar(name: sender?.name ?? "?", photo: sender?.photo, size: Self.avatarSize)
                    } else {
                        Color.clear.frame(width: Self.avatarSize, height: Self.avatarSize)
                    }
                    content
                    Spacer(minLength: 12)
                }
                reactions
                    .padding(.leading, Self.avatarSize + 4)
            }
        }
    }

    /// Attachments above the text as Chat shows them; a reply's quote sits inside the text bubble (or a bubble of
    /// its own above a photo). A message with neither text nor attachments says it can't be shown.
    private var content: some View {
        let text = message.bodyText ?? (message.attachments.isEmpty ? message.previewText : nil)
        return VStack(alignment: isMine ? .trailing : .leading, spacing: 3) {
            if quote != nil && text == nil {
                bubble(nil)
            }
            ForEach(Array(message.attachments.enumerated()), id: \.offset) { _, attachment in
                AttachmentView(attachment: attachment, isMine: isMine)
            }
            if let text {
                bubble(text)
            }
        }
        .onTapGesture(count: 2) { onReact("👍") }
        .onLongPressGesture(minimumDuration: 0.4, perform: onLongPress)
    }

    /// Chips under the bubble (nothing when there are none); tapping one adds (or takes back) your reaction with that emoji.
    @ViewBuilder
    private var reactions: some View {
        // Nothing at all without reactions, so the stacks above add no gap for it.
        if !message.reactions.isEmpty {
            HStack(spacing: 3) {
                ForEach(message.reactions, id: \.self) { reaction in
                    Button { onReact(reaction.emoji) } label: {
                        Text(reaction.count > 1 ? "\(reaction.emoji) \(reaction.count)" : reaction.emoji)
                            .font(.system(size: 12))
                            .foregroundStyle(Theme.theirsText)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Theme.theirs, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    /// The text (and a reply's quote) in Chat's bubble shape.
    private func bubble(_ text: String?) -> some View {
        let top = startsGroup ? Self.round : Self.joined
        let bottom = endsGroup ? Self.round : Self.joined
        let shape = isMine
            ? UnevenRoundedRectangle(topLeadingRadius: Self.round, bottomLeadingRadius: Self.round,
                                     bottomTrailingRadius: bottom, topTrailingRadius: top, style: .continuous)
            : UnevenRoundedRectangle(topLeadingRadius: top, bottomLeadingRadius: bottom,
                                     bottomTrailingRadius: Self.round, topTrailingRadius: Self.round, style: .continuous)
        return BubbleContent(text: text, quote: quote, textColor: isMine ? Theme.mineText : Theme.theirsText,
                             onQuoteTap: onQuoteTap)
            .background(isMine ? Theme.mine : Theme.theirs, in: shape)
    }
}

/// An attached photo, or a chip naming any other file (Drive files and documents can't be opened on the watch).
private struct AttachmentView: View {
    private static let width: CGFloat = 130

    let attachment: ChatAttachment
    let isMine: Bool
    @Environment(Directory.self) private var directory
    @State private var image: UIImage?

    var body: some View {
        if attachment.isImage, let resource = attachment.attachmentDataRef?.resourceName {
            Group {
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                } else {
                    (isMine ? Theme.mine : Theme.theirs)
                        .aspectRatio(4 / 3, contentMode: .fit)
                        .overlay(ProgressView())
                }
            }
            .frame(maxWidth: Self.width)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .task(id: resource) { image = await directory.image(resource) }
        } else {
            Label(attachment.contentName ?? "Attachment",
                  systemImage: attachment.source == "DRIVE_FILE" ? "doc.text" : "paperclip")
                .font(.system(size: 14))
                .lineLimit(1)
                .foregroundStyle(isMine ? Theme.mineText : Theme.theirsText)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(isMine ? Theme.mine : Theme.theirs, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
    }
}
