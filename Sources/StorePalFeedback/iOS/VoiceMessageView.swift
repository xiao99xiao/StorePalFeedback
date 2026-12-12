#if os(iOS)
import AVFoundation
import SwiftUI

func timeLabel(_ time: TimeInterval) -> String {
    let seconds = Int(time)
    return String(format: "%d:%02d", seconds / 60, seconds % 60)
}

struct VoiceMessageButton: View {
    let clip: FeedbackDraftAttachment?
    var availableBytes = 5 * 1024 * 1024
    let update: (FeedbackDraftAttachment?) -> Void
    @State private var editing = false

    var body: some View {
        HStack {
            Button { editing = true } label: {
                Label(L10n.string(clip == nil ? "voice.record" : "voice.label"),
                      systemImage: clip == nil ? "mic.fill" : "waveform")
                    .frame(minHeight: 44)
            }
            .accessibilityIdentifier("voice.edit")
            Spacer()
            if let clip {
                Text(timeLabel(clip.duration ?? 0)).monospacedDigit().foregroundStyle(.secondary)
                Button(role: .destructive) { update(nil) } label: {
                    Image(systemName: "trash").frame(minWidth: 44, minHeight: 44)
                }
                .accessibilityLabel(L10n.string("voice.remove"))
            } else {
                Text(timeLabel(VoiceRecorder.limit)).font(.callout).foregroundStyle(.secondary)
            }
        }
        .buttonStyle(.borderless)
        .sheet(isPresented: $editing) {
            VoiceEditor(initial: clip, availableBytes: availableBytes, update: update)
                .presentationDetents([.fraction(0.65), .large])
                .presentationDragIndicator(.visible)
        }
    }
}

private struct VoiceEditor: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @StateObject private var audio: VoiceRecorder
    let availableBytes: Int
    let update: (FeedbackDraftAttachment?) -> Void

    init(initial: FeedbackDraftAttachment?, availableBytes: Int, update: @escaping (FeedbackDraftAttachment?) -> Void) {
        self.availableBytes = availableBytes
        self.update = update
        _audio = StateObject(wrappedValue: VoiceRecorder(clip: initial))
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    if audio.recording || audio.clip != nil {
                        VoiceTimeline(audio: audio)
                    } else if audio.issue == "voice.denied" {
                        Image(systemName: "mic.slash.fill").font(.largeTitle).foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                    }
                    if audio.recording {
                        Button { audio.finish() } label: {
                            Label(L10n.string("voice.stop"), systemImage: "stop.fill").frame(minHeight: 44)
                        }
                        .buttonStyle(.borderedProminent).tint(.red)
                        .accessibilityIdentifier("voice.stop")
                    } else if audio.requesting {
                        ProgressView()
                    } else {
                        if let issue = audio.issue {
                            Text(L10n.string(issue)).foregroundStyle(.secondary)
                            if issue == "voice.denied" {
                                Button(L10n.string("voice.settings")) {
                                    if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                                }
                            }
                        }
                        if let clip = audio.clip {
                            VStack(spacing: 8) {
                                Button { audio.togglePlayback() } label: {
                                    Label(L10n.string(audio.playing ? "voice.pause" : "voice.play"),
                                          systemImage: audio.playing ? "pause.fill" : "play.fill").frame(maxWidth: .infinity)
                                }
                                .buttonStyle(.bordered)
                                Button { update(clip); dismiss() } label: {
                                    Text(L10n.string("voice.use")).frame(maxWidth: .infinity)
                                }
                                .buttonStyle(.borderedProminent)
                                .disabled(clip.data.count > availableBytes)
                                .accessibilityIdentifier("voice.use")
                            }
                            .controlSize(.large)
                            if clip.data.count > availableBytes {
                                Text(L10n.attachTotalTooLarge).foregroundStyle(.red)
                            }
                        }
                        if audio.issue != "voice.denied" {
                            Button { Task { await audio.start() } } label: {
                                Label(L10n.string("voice.again"), systemImage: "arrow.counterclockwise")
                                    .frame(minHeight: 44)
                            }
                        }
                    }
                    if audio.issue != "voice.denied" {
                        Text(L10n.string("voice.hint")).font(.footnote).foregroundStyle(.secondary)
                    }
                }
                .multilineTextAlignment(.center)
                .padding()
                .frame(maxWidth: .infinity)
            }
            .navigationTitle(L10n.string(audio.recording ? "voice.recording" : "voice.label"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.string("voice.cancel")) { dismiss() }
                }
            }
        }
        .task {
            if audio.clip == nil { await audio.start() }
        }
        .task(id: audio.recording || audio.playing) {
            while !Task.isCancelled && (audio.recording || audio.playing) {
                try? await Task.sleep(for: .milliseconds(100))
                if !Task.isCancelled { audio.tick() }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in audio.interrupt() }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)) { _ in audio.interrupt() }
        .onDisappear { audio.close() }
    }
}

private struct VoiceTimeline: View {
    @ObservedObject var audio: VoiceRecorder
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let duration = audio.recording ? VoiceRecorder.limit : audio.clip?.duration ?? VoiceRecorder.limit
        let levels = audio.levels
        let live = audio.recording
        let progress = audio.elapsed / duration
        VStack(spacing: 12) {
            Text("\(timeLabel(audio.elapsed)) / \(timeLabel(duration))")
                .font(.title.bold()).monospacedDigit()
                .accessibilityAddTraits(.updatesFrequently)
            if !reduceMotion || !live {
                VoiceWaveform(levels: levels, live: live, progress: progress)
                    .frame(height: 56)
            }
            ProgressView(value: min(1, progress)).tint(live ? .red : .accentColor)
                .accessibilityHidden(true)
        }
    }
}

struct VoiceWaveform: View {
    let levels: [Float]
    let live: Bool
    var progress: Double = 0

    var body: some View {
        Canvas { context, size in
            let count = max(1, Int(size.width / 5))
            let step = size.width / CGFloat(count)
            for i in 0..<count {
                let index = live ? levels.count - count + i : i * levels.count / count
                let value = levels.indices.contains(index) ? CGFloat(levels[index]) : 0
                let height = max(4, size.height * value)
                let rect = CGRect(x: CGFloat(i) * step, y: (size.height - height) / 2, width: step * 0.6, height: height)
                let color: Color = live ? .red : (Double(i) / Double(count) < progress ? .accentColor : .accentColor.opacity(0.5))
                context.fill(Path(roundedRect: rect, cornerRadius: step / 2), with: .color(color))
            }
        }
        .accessibilityHidden(true)
    }
}
#endif
