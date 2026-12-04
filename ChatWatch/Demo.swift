import Foundation

/// Made-up chats for screenshots and trying the UI without a Google account. Off unless the app is launched with
/// `-DemoMode YES` (Xcode: scheme → Run → Arguments; simulator: `xcrun simctl launch <device> <bundle> -DemoMode YES`).
/// `-DemoOpen spaces/dm1` also opens that chat, `-DemoDictation recording|transcript` shows dictation in it, and
/// `-DemoSetup YES` shows the first-launch key page.
/// Every Chat and People API call is answered here; nothing goes to Google.
enum Demo {
    static let isOn = UserDefaults.standard.bool(forKey: "DemoMode")
    static var openChat: String? { isOn ? UserDefaults.standard.string(forKey: "DemoOpen") : nil }
    static var showsSetup: Bool { isOn && UserDefaults.standard.bool(forKey: "DemoSetup") }
    /// `-DemoDictation recording` or `transcript`: shows swipe-up dictation in the opened chat.
    static var dictation: String? { isOn ? UserDefaults.standard.string(forKey: "DemoDictation") : nil }

    static let me = "users/me"

    private static let people = [
        "users/1": "Ana Lim", "users/2": "Marcus Lee", "users/3": "Sofia Ruiz",
        "users/4": "Dan Okoro", "users/5": "Hana Sato",
    ]

    /// (space, type, display name, members other than you, last read minutes ago)
    private static let spaces: [(String, String, String?, [String], Double)] = [
        ("spaces/dm1", "DIRECT_MESSAGE", nil, ["users/1"], 6),
        ("spaces/grp1", "GROUP_CHAT", nil, ["users/2", "users/3"], 0),
        ("spaces/dm2", "DIRECT_MESSAGE", nil, ["users/2"], 0),
        ("spaces/sp1", "SPACE", "Design Team", ["users/3", "users/4"], 120),
        ("spaces/sp2", "SPACE", "Product Launch", ["users/4", "users/5"], 0),
        ("spaces/dm3", "DIRECT_MESSAGE", nil, ["users/5"], 0),
        ("spaces/dm4", "DIRECT_MESSAGE", nil, ["users/4"], 0),
    ]

    /// (sender, minutes ago, text, reactions)
    private static let messages: [String: [(String, Double, String, [String: Int])]] = [
        "spaces/dm1": [
            ("users/1", 14, "Are we still on for lunch tomorrow?", [:]),
            (me, 13, "Yes! 12:30 at the usual place?", [:]),
            ("users/1", 12, "Perfect 🙌", [:]),
            ("users/1", 12, "Can you bring the slides from today's review?", [:]),
            (me, 8, "Sure, I'll send them tonight", ["👍": 1]),
            ("users/1", 3, "Thanks! See you then", [:]),
        ],
        "spaces/grp1": [
            ("users/2", 56, "Who's in for the hike Saturday?", [:]),
            ("users/3", 55, "Me! 🙋‍♀️", [:]),
            (me, 52, "Count me in", [:]),
            ("users/2", 50, "Trail starts at 7, bring water", ["👍": 2]),
            ("users/3", 30, "I'll drive 🚗", ["❤️": 2]),
        ],
        "spaces/dm2": [
            ("users/2", 200, "Got the tickets!", [:]),
            (me, 190, "Nice, thanks!", [:]),
        ],
        "spaces/sp1": [("users/3", 70, "New mockups are up in the folder", [:])],
        "spaces/sp2": [("users/4", 1500, "Launch checklist updated ✅", [:])],
        "spaces/dm3": [("users/5", 2900, "Happy birthday! 🎂", ["🎉": 1])],
        "spaces/dm4": [(me, 7300, "See you Monday", [:])],
    ]

    private static func stamp(_ minutesAgo: Double) -> String {
        ISO8601DateFormatter().string(from: .now.addingTimeInterval(-minutesAgo * 60))
    }

    private static func json(_ object: Any) -> Data {
        (try? JSONSerialization.data(withJSONObject: object)) ?? Data("{}".utf8)
    }

    /// The body Google would send for this call.
    static func response(_ method: String, _ path: String, query: [URLQueryItem]) -> Data {
        if path == "spaces" {
            return json(["spaces": spaces.map { space -> [String: Any] in
                var item: [String: Any] = ["name": space.0, "spaceType": space.1,
                                           "lastActiveTime": stamp(messages[space.0]?.last?.1 ?? 9999)]
                if let name = space.2 { item["displayName"] = name }
                return item
            }])
        }
        if path.hasSuffix("/spaceReadState") {
            let space = path.replacingOccurrences(of: "users/me/", with: "").replacingOccurrences(of: "/spaceReadState", with: "")
            let ago = method == "PATCH" ? 0 : (spaces.first { $0.0 == space }?.4 ?? 0)
            return json(["lastReadTime": stamp(ago)])
        }
        if path.hasSuffix("/members") {
            let space = String(path.dropLast("/members".count))
            let members = [me] + (spaces.first { $0.0 == space }?.3 ?? [])
            return json(["memberships": members.map { ["member": ["name": $0, "type": "HUMAN"]] }])
        }
        if path.hasSuffix("/messages") {
            let space = String(path.dropLast("/messages".count))
            let list = (messages[space] ?? []).enumerated().reversed().map { index, message -> [String: Any] in
                [
                    "name": "\(space)/messages/\(index)",
                    "sender": ["name": message.0],
                    "createTime": stamp(message.1),
                    "text": message.2,
                    "emojiReactionSummaries": message.3.map { ["emoji": ["unicode": $0.key], "reactionCount": $0.value] },
                ]
            }
            return json(["messages": list])
        }
        if path.hasSuffix("people:batchGet") {
            let names = query.filter { $0.name == "resourceNames" }.compactMap(\.value)
            return json(["responses": names.map { resource -> [String: Any] in
                let user = resource.replacingOccurrences(of: "people/", with: "users/")
                return ["requestedResourceName": resource,
                        "person": ["names": [["displayName": people[user] ?? "You"]]]]
            }])
        }
        return Data("{}".utf8)
    }
}
