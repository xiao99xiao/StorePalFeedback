#if os(iOS)
import AVFoundation
import Combine
import UIKit

/// One editor owns the recording and playback session. Only a confirmed clip
/// leaves this editor. A cancelled retake never modifies the original draft.
@MainActor
final class VoiceRecorder: ObservableObject {
    static let limit: TimeInterval = 60

    // An abrupt process exit can bypass onDisappear. Clear our own scratch
    // directory once per launch, never while another scene is recording.
    static let scratchDirectory: URL = {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("app.storepal.voice", isDirectory: true)
        try? FileManager.default.removeItem(at: directory)
        return directory
    }()

    @Published private(set) var clip: FeedbackDraftAttachment?
    @Published private(set) var recording = false
    @Published private(set) var playing = false
    @Published private(set) var elapsed: TimeInterval = 0
    @Published private(set) var levels: [Float] = []
    @Published private(set) var issue: String?
    @Published private(set) var requesting = false
    private var recorder: AVAudioRecorder?
    private var player: AVAudioPlayer?
    private var restoreSession: (() -> Void)?
    private var closed = false

    init(clip: FeedbackDraftAttachment?) {
        self.clip = clip
        levels = clip?.levels ?? []
    }

    static var configured: Bool {
        guard let usage = Bundle.main.object(forInfoDictionaryKey: "NSMicrophoneUsageDescription") as? String else { return false }
        return !usage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    // A system permission alert interrupts a touch. Require a fresh press
    // after the alert, even if iOS returns the result before gesture cleanup.
    func beginHold() {
        guard !closed, !requesting, !recording, Self.configured else { return }
        let granted: Bool
        if #available(iOS 17, *) {
            granted = AVAudioApplication.shared.recordPermission == .granted
        } else {
            granted = AVAudioSession.sharedInstance().recordPermission == .granted
        }
        if granted { beginRecording() }
        else { Task { await start(permissionOnly: true) } }
    }

    func start(permissionOnly: Bool = false) async {
        guard !closed, !requesting, !recording, Self.configured else { return }
        pause()
        requesting = true
        defer { requesting = false }
        let granted: Bool
        if #available(iOS 17, *) {
            granted = await AVAudioApplication.requestRecordPermission()
        } else {
            granted = await withCheckedContinuation { continuation in
                AVAudioSession.sharedInstance().requestRecordPermission { continuation.resume(returning: $0) }
            }
        }
        guard !closed, !Task.isCancelled else { return }
        guard granted else { issue = "voice.denied"; return }
        issue = nil
        guard !permissionOnly else { return }
        // Permission prompts briefly deactivate the scene.
        if UIApplication.shared.applicationState == .inactive {
            try? await Task.sleep(for: .milliseconds(300))
        }
        guard !closed, !Task.isCancelled else { return }
        beginRecording()
    }

    private func beginRecording() {
        guard UIApplication.shared.applicationState == .active else { return }
        pause()
        let url = Self.scratchDirectory.appendingPathComponent(UUID().uuidString + ".m4a")
        do {
            try FileManager.default.createDirectory(at: Self.scratchDirectory, withIntermediateDirectories: true,
                                                     attributes: [.protectionKey: FileProtectionType.complete])
            try activate(.record)
            let input = try AVAudioRecorder(url: url, settings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 24000,
                AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 64000
            ])
            input.isMeteringEnabled = true
            guard input.record(forDuration: Self.limit) else { throw CocoaError(.fileWriteUnknown) }
            recorder = input
            recording = true
            elapsed = 0
            levels = []
            issue = nil
        } catch {
            try? FileManager.default.removeItem(at: url)
            deactivate()
            issue = "voice.failed"
        }
    }

    func tick() {
        if let recorder {
            guard recorder.isRecording else { finish(); return }
            recorder.updateMeters()
            elapsed = recorder.currentTime
            levels.append(max(0, min(1, (recorder.averagePower(forChannel: 0) + 55) / 55)))
            if elapsed >= Self.limit { finish() }
        } else if let player {
            elapsed = player.currentTime
            if !player.isPlaying { pause(); elapsed = 0 }
        }
    }

    func finish() {
        guard let recorder else { return }
        self.recorder = nil
        recorder.stop()
        deactivate()
        recording = false
        elapsed = 0
        defer { try? FileManager.default.removeItem(at: recorder.url) }
        do {
            let bytes = try Data(contentsOf: recorder.url)
            let duration = try AVAudioPlayer(data: bytes).duration
            guard duration >= 1 else { issue = "voice.short"; levels = clip?.levels ?? []; return }
            clip = FeedbackDraftAttachment(fileName: "voice.m4a", mimeType: "audio/mp4", data: bytes,
                                           duration: min(duration, Self.limit), levels: levels)
        } catch {
            levels = clip?.levels ?? []
            issue = "voice.failed"
        }
    }

    func togglePlayback() {
        guard let clip, !recording else { return }
        if playing { pause(); return }
        do {
            try activate(.playback)
            let audio = try AVAudioPlayer(data: clip.data)
            audio.currentTime = elapsed
            guard audio.play() else { throw CocoaError(.fileReadUnknown) }
            player = audio
            playing = true
            issue = nil
        } catch {
            deactivate()
            issue = "voice.failed"
        }
    }

    func interrupt() {
        if recording { finish() } else { pause() }
    }

    func restore(_ draft: FeedbackDraftAttachment?) {
        pause()
        clip = draft
        levels = draft?.levels ?? []
        elapsed = 0
        issue = nil
    }

    func close() {
        closed = true
        if let recorder {
            recorder.stop()
            try? FileManager.default.removeItem(at: recorder.url)
            self.recorder = nil
        }
        pause()
    }

    func pause() {
        if let player { elapsed = player.currentTime; player.stop() }
        player = nil
        playing = false
        deactivate()
    }

    private func activate(_ category: AVAudioSession.Category) throws {
        let session = AVAudioSession.sharedInstance()
        let previous = (session.category, session.mode, session.categoryOptions)
        try session.setCategory(category, mode: .default)
        restoreSession = {
            guard session.category == category else { return }
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
            try? session.setCategory(previous.0, mode: previous.1, options: previous.2)
        }
        try session.setActive(true)
    }

    private func deactivate() {
        restoreSession?()
        restoreSession = nil
    }
}
#endif
