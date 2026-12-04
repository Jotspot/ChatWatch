import AVFoundation
import SwiftUI
import WatchKit

/// Swipe-to-talk: records while the finger is up on the reply pill, then has Whisper on Groq (your own key) type it out.
@MainActor
@Observable
final class Dictation {
    /// Longer recordings stop by themselves.
    static let maxLength: TimeInterval = 60
    /// Shorter than this counts as a slip, not a message.
    private static let minLength: TimeInterval = 0.5

    enum State {
        case idle
        case recording(since: Date)
        case transcribing
        case done(String)
        case failed(String)
    }

    private(set) var state: State = .idle
    /// Recent loudness, 0…1, oldest first: the pill's live waveform.
    private(set) var levels: [CGFloat] = Array(repeating: 0, count: Dictation.levelCount)
    static let levelCount = 14
    @ObservationIgnored private var recorder: AVAudioRecorder?
    /// Whether the finger is still down; letting go during the first-time permission prompt means don't record.
    @ObservationIgnored private var held = false
    private let file = URL.temporaryDirectory.appending(path: "Dictation.m4a")

    var isRecording: Bool { if case .recording = state { true } else { false } }
    var recordingSince: Date? { if case .recording(let since) = state { since } else { nil } }
    /// Transcribing, or a result to show.
    var hasResult: Bool {
        switch state {
        case .transcribing, .done, .failed: true
        case .idle, .recording: false
        }
    }

    func start() async {
        held = true
        guard await AVAudioApplication.requestRecordPermission() else {
            state = .failed("Allow the microphone for Google Chat in Settings > Privacy & Security > Microphone.")
            return
        }
        guard held, recorder == nil else { return }
        do {
            try await Self.setSessionActive(true)
            guard held else { Self.deactivateSession(); return }  // let go while the session was starting
            guard self.recorder == nil else { return }
            // 16 kHz mono AAC: what Whisper listens at, and a small upload.
            let recorder = try AVAudioRecorder(url: file, settings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 16_000,
                AVNumberOfChannelsKey: 1,
                AVEncoderAudioQualityKey: AVAudioQuality.medium.rawValue,
            ])
            recorder.isMeteringEnabled = true
            guard recorder.record(forDuration: Self.maxLength) else { throw AppError("Couldn't start recording.") }
            self.recorder = recorder
            levels = Array(repeating: 0, count: Self.levelCount)
            state = .recording(since: .now)
            WKInterfaceDevice.current().play(.start)
            // About 16 readings a second while this recording lasts.
            Task {
                while self.recorder === recorder {
                    recorder.updateMeters()
                    let decibels = CGFloat(recorder.averagePower(forChannel: 0))  // -160 (silence) … 0 (loudest)
                    levels = Array(levels.dropFirst()) + [min(max((decibels + 50) / 45, 0), 1)]
                    try? await Task.sleep(for: .milliseconds(60))
                }
            }
            // The recorder stops at maxLength on its own; transcribe what it got even if the finger is still down.
            Task {
                try? await Task.sleep(for: .seconds(Self.maxLength))
                if self.recorder === recorder { await stop() }
            }
        } catch {
            state = .failed(error.localizedDescription)
        }
    }

    /// The finger lifted: transcribe, unless it was too short to be a message.
    func stop() async {
        held = false
        guard let recorder, let since = recordingSince else { return }
        recorder.stop()
        self.recorder = nil
        Self.deactivateSession()
        WKInterfaceDevice.current().play(.stop)
        guard Date.now.timeIntervalSince(since) >= Self.minLength else {
            recorder.deleteRecording()
            state = .idle
            return
        }
        state = .transcribing
        do {
            let text = try await Self.transcribe(try Data(contentsOf: file))
            // Dismissed while transcribing: drop it.
            guard case .transcribing = state else { return }
            state = text.isEmpty ? .failed("Didn't catch anything. Hold to try again.") : .done(text)
        } catch {
            if case .transcribing = state { state = .failed(error.localizedDescription) }
        }
    }

    /// Demo mode: the swipe-up recording pill ("recording") or the transcript sheet ("transcript"), no microphone needed.
    func showDemo(_ phase: String) {
        switch phase {
        case "recording":
            levels = (0..<Self.levelCount).map { CGFloat(0.2 + 0.7 * abs(sin(Double($0) * 1.3))) }
            state = .recording(since: .now.addingTimeInterval(-4))
        case "transcript":
            state = .done("Running 5 minutes late, save me a spot on the trail!")
        default:
            break
        }
    }

    /// Back to idle, throwing away any recording or result.
    func reset() {
        held = false
        recorder?.stop()
        recorder?.deleteRecording()
        recorder = nil
        Self.deactivateSession()
        state = .idle
    }

    /// Turning the audio session on or off blocks while the system sets up audio; on the main thread that froze the UI
    /// (and Xcode warned "This method can lead to UI unresponsiveness"), so it happens in the background.
    /// Each change waits for the one before, so a quick release-and-swipe can't switch the session off after it's back on.
    private static func setSessionActive(_ active: Bool) async throws {
        let previous = sessionWork
        let work = Task.detached(priority: .userInitiated) {
            await previous?.value
            let session = AVAudioSession.sharedInstance()
            if active { try session.setCategory(.record, mode: .default) }
            try session.setActive(active)
        }
        sessionWork = Task { _ = try? await work.value }
        try await work.value
    }

    private static var sessionWork: Task<Void, Never>?

    private static func deactivateSession() {
        Task { try? await setSessionActive(false) }
    }

    /// Uploads the clip to the OpenAI-style transcription endpoint in `Config` and returns the text.
    private static func transcribe(_ audio: Data) async throws -> String {
        let boundary = "ChatWatch-\(UUID().uuidString)"
        var body = Data()
        func field(_ name: String, _ value: String) {
            body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
        }
        field("model", Config.transcriptionModel)
        field("response_format", "json")
        field("temperature", "0")
        field("language", "en")  // English only: skips language detection, which misheard short clips as other languages
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"message.m4a\"\r\nContent-Type: audio/m4a\r\n\r\n".utf8))
        body.append(audio)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))

        var request = URLRequest(url: Config.transcriptionURL)
        request.httpMethod = "POST"
        request.setValue("Bearer \(Keys.shared.groqKey)", forHTTPHeaderField: "Authorization")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        let (data, response) = try await URLSession.shared.upload(for: request, from: body)

        struct Result: Decodable { let text: String }
        struct Failure: Decodable { struct Detail: Decodable { let message: String? }; let error: Detail }
        let status = (response as? HTTPURLResponse)?.statusCode
        // Groq's firewall answers 403 "Access denied" for some networks (often cellular or a VPN), whatever the key.
        if status == 403 { throw AppError("Groq blocked the network your watch is on. Try again on Wi-Fi, or with the iPhone's VPN off.") }
        guard status == 200 else {
            let message = (try? JSONDecoder().decode(Failure.self, from: data))?.error.message
            throw AppError(message ?? "Transcription failed.")
        }
        return try JSONDecoder().decode(Result.self, from: data).text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// After letting go: the transcript to check, then Send (or close it and hold again to redo).
struct TranscriptView: View {
    let dictation: Dictation
    /// The message you're replying to, shown in the bubble as it will be sent.
    let quote: Quote?
    let onSend: (String) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 10) {
            switch dictation.state {
            case .done(let text):
                // Your bubble as it will look in the thread, reply quote and all.
                ScrollView {
                    BubbleContent(text: text, quote: quote, textColor: Theme.mineText)
                        .background(Theme.mine, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
                Button {
                    onSend(text)
                    dismiss()
                } label: {
                    Label("Send", systemImage: "arrow.up")
                        .foregroundStyle(Theme.onAccent)
                }
                .buttonStyle(.borderedProminent)
                .tint(Theme.accent)
            case .failed(let message):
                Text(message)
                    .font(.footnote)
                    .multilineTextAlignment(.center)
            case .transcribing, .idle, .recording:
                ProgressView()
                Text("Transcribing…")
                    .foregroundStyle(Theme.secondary)
            }
        }
    }
}
