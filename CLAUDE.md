# CLAUDE.md

ChatWatch: a watch-only (no iPhone companion) SwiftUI app for Google Chat. No tests, packages or lint setup; the source is the Swift files in `ChatWatch/`.

## Building

The user builds and tests the app themselves in Xcode. Don't run builds unless asked; say in your reply that the change wasn't compiled. When asked (Xcode is on an external drive):

```bash
DEVELOPER_DIR=/Volumes/TARDIS/Applications/Xcode.app/Contents/Developer xcodebuild -scheme ChatWatch -sdk watchsimulator -derivedDataPath build CODE_SIGNING_ALLOWED=NO build
```

- The project uses a synchronized folder group: new `.swift` files in `ChatWatch/` join the target automatically.
- Info.plist values are `INFOPLIST_KEY_*` build settings in `project.pbxproj`; there is no Info.plist file.

## How it works

- **Sign-in** (`GoogleAuth.swift`): OAuth authorization code + PKCE in `ASWebAuthenticationSession` on the watch, against an **iOS** OAuth client (no client secret; redirect is the reversed client ID scheme, see `Config.swift`). Public builds ship no client: each user enters the client ID from their own Cloud project on the sign-in screen (`Keys.clientID`, UserDefaults; `Config.defaultClientID` can bake one in). Tokens remember the issuing client (`Tokens.client`) so refreshes keep working if the setting changes. Tokens live in the keychain as one JSON item. Access tokens refresh automatically; `invalid_grant` signs out.
- The `openid` scope is only there for the ID token's `sub`, which is the user's Chat ID (`users/{sub}`), used to mark your own messages.
- **Chat API** (`ChatAPI.swift`): `spaces.list` (sorted by `lastActiveTime`), `spaces.messages.list` (newest 30), `spaces.messages.create`. Timestamps have up to nanosecond fractions, so the decoder strips the fraction.
- **Older messages**: scrolling to the top of a thread hits a `ProgressView` sentinel that loads the previous 30 (`messagePage(before:)`, Chat's `pageToken`), then scrolls the former top message back to the top so your place holds. Polls fetch only the newest page and merge it with the older ones (`load`). Tapping a quote loads up to 5 older pages to reach the original.
- **Polling** (no push for third-party apps): an open thread every 2 s, the list every 10 s (re-sorting by `lastActiveTime`; rows reload their preview when it changes). Both key their `.task` on `scenePhase`, so they stop when the wrist goes down and load at once when it comes back up; the list also reloads `onAppear` (back from a thread).
- **Names and photos** (`Directory.swift`): with user auth, Chat sends no display names and DMs have no space name. So `Directory` lists members of unnamed chats (`chat.memberships.readonly`) and looks people up with People API `people:batchGet` (`users/123` in Chat = `people/123` in People), batching lookups made within 150 ms. It also caches each space's last message for the list preview. Needs the People API enabled in the Cloud project. Lookup failures show under the list (`problem`).
- **Saved between launches** (`Directory` snapshot, `Application Support/Directory.json`): the list, people (names + photo URLs), each space's members, preview, read time and newest page (`recent`, for the 25 most recent chats). Restored in `Directory.init` (only for the same signed-in user), so launch shows the list, names and photos at once; written 2 s after changes (`scheduleSave`) and whenever the wrist goes down. Sign Out deletes it. Models are `Codable`; `ChatMessage.encode` writes Google's own shape, read back with `ChatAPI.decoder`.
- **Snappiness**: list rows load members, read state and the newest 20 messages in parallel; that page is the thread's stand-in, so opening a chat shows messages at once and the first live page replaces it. DM members come from the snapshot (they never change).
- **Keeping the main thread free** (the app used to freeze): JSON is decoded in `Task.detached` (`ChatAPI.request`; `decoder` is `nonisolated(unsafe)`, and dates drop their fraction by hand, not by regex); profile and attachment photos download and shrink off the main thread (with in-flight dedupe); the snapshot encodes off it. Every write to `Directory.spaces`/`people` redraws every list row, so writes are skipped when nothing changed; polls don't reassign `messages`/`spaces` when the result is the same (`ThreadView.sameContent`). `ThreadView` seeds from the directory in `onAppear`, not `init` (reading it in `init` made the list behind it observe and redraw on every poll). `ReplyBar` takes the `Dictation` object, so the waveform redraws only the bar.
- Cancelled requests (rows scrolling away, reloads, wrist down) are ignored via `Error.isCancellation`; showing them put "cancelled" on screen every launch.
- Tokens remember the scopes asked for; when `Config.scopes` grows, the list shows a "Sign in again" button (`needsMoreAccess`), and granting it resets the directory.

## UI

Messages-style layout in Google Chat dark colors (`Theme.swift`):
- List: 34 pt photo or colored initials, name, time (`Date.listLabel`), two-line preview ("You: …", first name in groups).
- Thread: your bubbles right in `Theme.mine`, others left in `Theme.theirs`. Messages from one sender within 5 min form a group: inner corners shrink to 5 pt (Google Chat's shape), the photo sits beside the last bubble, and in group chats the name sits above the first. Gaps over 15 min get a centered time (`Date.threadLabel`).

- The list is a horizontal page `TabView`: "Chats" (DMs and group chats) and "Spaces" (named spaces). Each page has its own title and toolbar; account rows (re-sign-in, errors, Sign Out) are on Chats only.
- List time labels are short ("3:08 PM", "Wed", "10/28") and the name has layout priority, so names don't get cut off by the time.
- List rows: photo at the row's leading edge (tight `listRowInsets`), centered vertically, with unread as a blue badge on the photo's top-left corner.
- Toolbar: unread filter (leading) and compose (trailing), plain toolbar buttons (watchOS 26 draws them as glass circles; adding `.glass` stretched them into pills) with white glyphs; the filter glyph turns blue while on. The app sets no global `.tint`: watchOS fills toolbar buttons with it, which turned them solid blue. Only Compose's Start button is tinted.
- The reply bar copies Messages: a round + (photo picker and quick replies) and a capsule `TextFieldLink` labeled "Google Chat". It floats in a `ZStack` over the scroll (not inside it), so it stays put while you scroll. The `ZStack` ignores the bottom safe area, so the bar sits on the screen's bottom edge (the user's choice; it was briefly raised because holding it there clashed with watchOS 27.2's app switcher); a clear spacer at the end of the scroll (`barRoom`) lets the last message clear it.
- Thread gestures (`MessageRow`): double tap toggles your 👍, long press opens `ReactionPicker` (emoji + Reply), swiping a message right replies. The swipe is a `simultaneousGesture` that only reacts to rightward drags, so vertical scrolling still works.
- Liquid Glass via `glassBackground(_:)` in `Theme.swift`: `glassEffect` on watchOS 26+, `.ultraThinMaterial` below (deployment target is watchOS 10). Same pattern as RadarWatch.
- Profile photos go through `PhotoCache` (`Theme.swift`): memory for the session, plus files in Caches named by the URL's SHA-1, so they survive relaunches. `Avatar` starts with the in-memory copy, so cached photos show without the initials flashing first. Only real images (HTTP 200 that decode) are written. Photos looked "uncached" before the snapshot because the photo URL itself was unknown at launch until People API answered.
- App icon: the Google Chat logo on white (`Assets.xcassets/AppIcon.appiconset/AppIcon.png`, 1024 px). Personal use only; it's Google's logo.

## Unread and compose

- Read state comes from `users/me/spaces/*/spaceReadState` (`chat.users.readstate`). A space is unread when its last message isn't yours and is newer than `lastReadTime`; unknown counts as read. Opening a thread marks it read on Google's side too.
- Unread divider (`UnreadDivider` in `ThreadView`): the thread keeps the read time from before it opened (`readUntil`), and a blue "N unread messages" line sits above the first newer message not from you. With 4+ unread, the thread opens at the divider instead of the bottom. Sending clears it. Opened without a known read time (e.g. from Siri), it fetches the read state first.
- Rows load lazily, so turning the filter on fetches every space's read state first (`loadReadStates`, 8 at a time).
- Compose (`ComposeView`) offers everyone the directory has looked up, plus addresses typed in (`users/{email}` works in Chat). One person: `spaces:findDirectMessage`, else `spaces:setup` with `DIRECT_MESSAGE`; several: `spaces:setup` with `GROUP_CHAT` (`chat.spaces.create`).

## Attachments

- Showing: uploaded images (`attachmentDataRef.resourceName`) download through `GET /v1/media/{resourceName}?alt=media` with the user's token (`thumbnailUri`/`downloadUri` need browser cookies, so they're unused). `Directory.image` keeps a 300 px copy per resource so polling doesn't redownload. Other files and Drive files show as a name chip.
- Sending: the + sheet has a `PhotosPicker` (only photos synced to the watch). The photo is shrunk to 1600 px JPEG, uploaded with `upload/v1/{space}/attachments:upload?uploadType=multipart`, then posted as a message with that `attachmentDataRef`.

## Sending

- Sends are optimistic (`ThreadView.post`): the message appears at once as a faded `OutgoingRow` with "Sending…", the reply bar is free immediately, and Google's response (the created message) replaces it without waiting for a poll. Failures stay as "Not sent. Tap to retry."

## Reactions and replies

- Messages carry only counts (`emojiReactionSummaries`), not who reacted, so `toggleReaction` lists `{message}/reactions` filtered to your user and emoji: delete yours if found, else create. Custom workspace emoji (no unicode) are skipped. Reactions are optimistic: `ThreadView.react` changes the count at once (guessing "add" unless you added it this session), then corrects it from `toggleReaction`'s result (true = added) or reverts on failure. `chat.messages` covers all three calls.
- While replying, `ReplyingBanner` above the bar shows the same `QuoteCard` (one line) that the sent bubble will carry, in a glass card with an ×.
- Replies are Chat quotes: `quotedMessageMetadata { name, lastUpdateTime }` on `messages.create`. `lastUpdateTime` must be Google's exact timestamp text (last edit, else creation), so `ChatMessage` keeps it raw as `changeStamp`; the decoded `Date` drops the fraction. Quotes look like Google Chat's: a darker `QuoteCard` (quote mark, photo, name, text) inside the top of the reply's bubble (`BubbleContent`). They're resolved from the loaded messages, else fetched once with `messages.get` (`Directory.message(_:)`). Tapping a quote scrolls to the original (`ThreadView.jump`) and lights it up for ~1.4 s; if it's further back than 5 more pages, the watch buzzes instead.

## Dictation

- `Dictation.swift`: swiping up from the reply pill records 16 kHz mono AAC with `AVAudioRecorder` until you let go (60 s max, under 0.5 s is ignored), uploads it to an OpenAI-style `/audio/transcriptions` endpoint (Groq's free `whisper-large-v3-turbo` by default, `language=en`), and shows `TranscriptView` with Send. A quick tap still opens the system input. Sends go through `ThreadView.send`, so they reply to the quoted message too.
- The swipe is a `highPriorityGesture` `DragGesture` that latches a `@GestureState` once the finger is 20 pt up; it resets on lift or cancel, and `onChange` of it starts/stops recording. High priority keeps the lift from also firing the `TextFieldLink`; a plain tap never becomes a drag, so it still opens the keyboard. Animation (no circle: the mic bubble that rose above the pill was removed at the user's request): the pill rubber-bands, swells, and turns red glass (`glassBackground(_:tint:)`) with a breathing dot, timer and a live `Waveform` from `Dictation.levels` (recorder metering, ~16/s); the + collapses so the pill fills the row; release springs it back. (Holding was the first design; it clashed with watchOS 27.2's app switcher at the bottom edge.)
- Groq's firewall answers 403 "Access denied. Please check your network settings." for some networks regardless of the key (the same key and request work from the user's Mac on Wi-Fi in Singapore); the app says to try Wi-Fi or turn off the iPhone's VPN. Switching providers is the fix if that network is needed.
- The transcript sheet shows your text as the outgoing bubble (`BubbleContent` in `Theme.mine`), with the reply's quote card if replying.
- **Bring your own key** (`Keys.swift`): the Groq key is entered on the watch and kept in the keychain (`SecretStore`); none ships in the binary. `GroqKeyView` is shown on first launch (Save or Skip, `Keys.hasSeenSetup`), as a sheet when you swipe up to dictate without a key, and from "Dictation Key" above Sign Out in the list. Saving checks the key against Groq's `/models` and only rejects a 401.
- Switching to Aqua's Avalon is a `Config` change (URL and model, see the comment there) plus entering an Aqua key.
- The audio session is switched on/off in `Task.detached` (`setSessionActive`, chained so changes apply in order): on the main thread it froze the UI and Xcode warned "can lead to UI unresponsiveness".
- Mic permission text is `INFOPLIST_KEY_NSMicrophoneUsageDescription` in `project.pbxproj`.

## Demo mode

- `Demo.swift`: launched with `-DemoMode YES`, `ChatAPI.perform` answers every Chat/People call with made-up chats, `GoogleAuth` starts signed in as `users/me` (nothing touches the keychain), and the first-launch key page is skipped unless `-DemoSetup YES`. `-DemoOpen spaces/grp1` opens a chat via `Directory.requestedChat`; `-DemoDictation recording|transcript` then puts `Dictation` in that state (`showDemo`, no microphone). README screenshots are taken this way with `xcrun simctl launch … -DemoMode YES` and `simctl io screenshot` (this Xcode install has no Simulator.app, so no taps).
- In demo mode only, a thread waits for its messages, then 2 s later re-scrolls to the bottom (names arrive after the first layout and left the newest message under the reply bar) and applies `-DemoDictation`.
- Device Hub (`com.apple.dt.Devices`) can show the simulator and take drags/clicks, but `simctl install` can hang while it's attached; `simctl shutdown` + boot clears it.

## Siri

- The display name is "Google Chat" (`INFOPLIST_KEY_CFBundleDisplayName`), so "Open Google Chat" works and `.applicationName` in phrases is "Google Chat".
- `Siri.swift`: `SendMessageIntent` (asks for the text, posts to the DM) and `OpenChatIntent` (opens the app; sets `Directory.requestedChat`, which `SpaceList` turns into `opened`). `ChatShortcuts` holds the phrases.
- The account is a **free Personal Team** (7-day profiles), which can't have the Siri capability, so there's no SiriKit `INSendMessageIntent` extension. Phrases that sound like Siri's built-in messaging ("Send a message to X on Google Chat") get "hasn't added support for this app yet". App Shortcut phrases therefore lead with or say "a Google Chat" ("Send a Google Chat to Antonio", "Send a Google Chat" → "Who to?"). `ChatWatchApp.init` calls `updateAppShortcutParameters()` every launch.
- Intents run in the app's process and use `AppModel.shared` (the same `GoogleAuth`/`Directory` as the UI).
- Contacts are DMs only (`ChatContact.id` is the DM space). `Directory.learnContacts` fetches members of every DM once per launch, and `saveContacts` keeps names in UserDefaults (`SavedContacts`) and calls `updateAppShortcutParameters()` so Siri recognizes new names. Sign Out clears them.

## Known gaps

- True instant delivery needs the Workspace Events API pushing to a Pub/Sub topic the watch pulls from (needs Cloud setup and the `pubsub` scope); not built, so threads poll.

- Replies in threaded spaces start a new thread (a quote only works within one thread).
- Read receipts (others' photos beside the last message they've seen) aren't possible: `spaceReadState` only returns the caller's own read state.
