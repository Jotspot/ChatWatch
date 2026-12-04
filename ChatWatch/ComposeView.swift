import SwiftUI

/// Pick one person for a DM or several for a group chat, from people seen in your chats or by email.
struct ComposeView: View {
    let onStart: (ChatSpace) -> Void
    @Environment(Directory.self) private var directory
    @Environment(\.dismiss) private var dismiss
    /// Chat user names in the order picked: "users/123" or "users/someone@example.com".
    @State private var chosen: [String] = []
    @State private var added: [String] = []
    @State private var isWorking = false
    @State private var error: String?

    /// Everyone the directory has looked up, plus addresses typed in, alphabetically.
    private var candidates: [(user: String, name: String, photo: URL?)] {
        let known = directory.people.map { (user: $0.key, name: $0.value.name, photo: $0.value.photo) }
        let typed = added.map { (user: $0, name: String($0.dropFirst("users/".count)), photo: URL?.none) }
        return (typed + known.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending })
    }

    var body: some View {
        NavigationStack {
            List {
                TextFieldLink(prompt: Text("Email address")) {
                    Label("Add by email", systemImage: "at")
                } onSubmit: { email in
                    let email = email.trimmingCharacters(in: .whitespaces).lowercased()
                    guard email.contains("@") else { return }
                    let user = "users/\(email)"
                    if !added.contains(user) { added.insert(user, at: 0) }
                    if !chosen.contains(user) { chosen.append(user) }
                }
                if let error {
                    Text(error)
                        .font(.footnote)
                        .foregroundStyle(.red)
                }
                ForEach(candidates, id: \.user) { person in
                    Button {
                        if let index = chosen.firstIndex(of: person.user) { chosen.remove(at: index) } else { chosen.append(person.user) }
                    } label: {
                        HStack(spacing: 8) {
                            Avatar(name: person.name, photo: person.photo, size: 26)
                            Text(person.name)
                                .lineLimit(1)
                            Spacer(minLength: 0)
                            if chosen.contains(person.user) {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(Theme.accent)
                            }
                        }
                    }
                }
            }
            .navigationTitle("New Chat")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        Task { await start() }
                    } label: {
                        if isWorking {
                            ProgressView()
                        } else {
                            Text(chosen.count > 1 ? "Group" : "Start")
                                .foregroundStyle(Theme.onAccent)  // readable on the blue-filled button
                        }
                    }
                    .tint(Theme.accent)  // the one blue-filled button; elsewhere toolbar buttons stay plain glass
                    .disabled(chosen.isEmpty || isWorking)
                }
            }
        }
    }

    private func start() async {
        isWorking = true
        defer { isWorking = false }
        do {
            let space = try await directory.api.startChat(with: chosen)
            dismiss()
            onStart(space)
        } catch {
            self.error = error.localizedDescription
        }
    }
}
