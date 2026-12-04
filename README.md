# ChatWatch

Google Chat on your Apple Watch, no iPhone app needed. Read and reply to DMs, group chats and spaces, with reactions, quoted replies, photos, unread badges, Siri shortcuts and optional swipe-up voice dictation.

<p align="center">
  <img src="screenshots/list.png" width="200" alt="Chat list">
  <img src="screenshots/thread.png" width="200" alt="A conversation">
  <img src="screenshots/dictation.png" width="200" alt="Swipe up on the reply bar to dictate">
  <img src="screenshots/transcript.png" width="200" alt="The transcript, ready to send">
</p>

> Not affiliated with or endorsed by Google. "Google Chat" is a trademark of Google LLC.

## What you need

- An Apple Watch on watchOS 10 or later
- A **Google Workspace** account (work or school) with Google Chat. The Chat API doesn't serve personal @gmail.com accounts, and your admin may need to allow third-party apps.
- About 10 minutes in Google Cloud Console to make your own sign-in client (free; below)
- Optional: a free [Groq](https://console.groq.com) API key for voice dictation

## Why you bring your own Google client

ChatWatch reads and sends your messages, which Google treats as sensitive access. A single shared sign-in client would need Google's app verification and would be capped at 100 hand-approved test users until then. Instead, each person makes their own client in their own Google Cloud project. Your messages go straight from your watch to Google; nothing passes through anyone else's project or server.

## 1. Make your Google sign-in client

In [Google Cloud Console](https://console.cloud.google.com), signed in with the account you'll use on the watch:

1. **Create a project** (any name).
2. **Enable two APIs** (APIs & Services → Library): **Google Chat API** and **People API**.
3. **Configure the Chat API** (APIs & Services → Google Chat API → Configuration). Google requires this even though ChatWatch isn't a bot: give it a name (e.g. "ChatWatch"), an avatar URL (any image URL) and a description, turn off interactive features, and save.
4. **Set up the consent screen** (Google Auth Platform → Branding): app name and your email.
   - **Audience → Internal** if your Workspace lets you pick it. Best option: no test-user list, and sign-in doesn't expire.
   - Otherwise **External**, then add your own address under **Test users**. In Testing mode Google signs you out every 7 days; publishing the app (still unverified, for your own use) stops that.
5. **Create the client** (Google Auth Platform → Clients → Create client): type **iOS**, bundle ID as shown in Xcode under Signing (Google doesn't check it for this sign-in flow, but it's required). Copy the **Client ID** (`1234-abc….apps.googleusercontent.com`).

## 2. Install the app

**Build from source (recommended):**

1. Open `ChatWatch.xcodeproj` in Xcode 16 or later.
2. Target **ChatWatch** → **Signing & Capabilities**: pick your Team (a free Personal Team works) and change the bundle ID if Xcode asks for a unique one.
3. Turn on **Developer Mode** on the watch (Settings → Privacy & Security), choose the watch as the run destination, and press Run.

With a free Apple account the app stops opening after 7 days; press Run again to renew it.

**Sideload store:** see [Sideloading](#sideloading).

## 3. First launch

<img src="screenshots/setup.png" width="180" align="right" alt="First-launch key page">

1. **Dictation key** (optional): paste your Groq key, or tap **Skip for Now**. You can add it later; swiping up to dictate without a key asks for one, and **Dictation Key** at the bottom of the chat list changes or removes it.
2. **Client ID**: paste the client ID from step 1, then **Sign in with Google**. Google may warn that the app isn't verified (it's your own project); tap **Continue**.

Typing long keys on a watch is painful: when the text field opens, your iPhone shows a notification to type on the phone's keyboard, where you can paste.

Keys stay on the watch: the Groq key in the keychain, the client ID in the app's settings.

## Features

- Chats and Spaces tabs, unread badges and an unread-only filter
- Messages-style threads with grouped bubbles, photos and quoted replies
- Double tap to 👍, long press for reactions, swipe a message right to reply
- Send photos and quick replies; start new DMs and group chats
- **Swipe up on the reply bar to dictate** (Whisper via your Groq key); tap for the normal keyboard
- Siri: "Send a Google Chat to *name*", "Open Google Chat"
- Opens instantly with your last list, names and photos cached

## Demo mode

Launch with `-DemoMode YES` (Xcode: Product → Scheme → Edit Scheme → Run → Arguments) to try the app with made-up chats and no Google account. `-DemoOpen spaces/grp1` opens a chat, `-DemoDictation recording` or `transcript` shows dictation in it, and `-DemoSetup YES` shows the first-launch page. The README screenshots come from it.

## Limits

- Messages arrive by polling (every 2 s in an open chat, every 10 s in the list). Third-party apps get no push from Google Chat.
- Replying in a threaded space starts a new thread.
- Groq blocks some networks (often cellular or a VPN) with "Access denied"; dictation then says to try Wi-Fi.

## Sideloading

Add the [app source](https://github.com/Jotspot/altstore-source) (AltStore source format) to a sideload store that can install Apple Watch apps, such as FlareStore. AltStore and SideStore can't install watch apps.

## License

[MIT](LICENSE)
