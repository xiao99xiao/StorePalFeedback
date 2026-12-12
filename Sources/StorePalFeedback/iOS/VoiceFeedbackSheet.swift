#if os(iOS)
import AVFoundation
import SwiftUI

/// One sheet owns the entire draft. Lifting a finger never starts a network request.
struct VoiceFeedbackSheet: View {
    @ObservedObject var model: FeedbackModel
    @Binding var detent: PresentationDetent
    let close: () -> Void
    let openStandard: (_ history: Bool) -> Void

    @StateObject private var audio = VoiceRecorder(clip: nil)
    @State private var retaking = false
    @State private var expanded = false
    @State private var importing = false
    @FocusState private var editingEmail: Bool
    @Environment(\.openURL) private var openURL

    private var preview: Bool { model.recording != nil && !retaking }
    private var blocked: Bool { model.otherFiles.count >= 3 || model.remainingVoiceBytes <= 0 }

    var body: some View {
        VStack(spacing: 0) {
            header
            GeometryReader { bounds in
                ScrollView {
                    VStack(spacing: 12) {
                        if model.didSubmit {
                            success
                        } else if preview {
                            review
                        } else {
                            capture
                        }
                    }
                    .padding(.horizontal, 24)
                    .padding(.vertical, 12)
                    .frame(maxWidth: .infinity, minHeight: bounds.size.height)
                }
                .scrollDismissesKeyboard(.interactively)
            }
        }
        .presentationDragIndicator(.visible)
        .interactiveDismissDisabled(audio.recording || model.isSubmitting || model.recording != nil)
        .feedbackImporter($importing, model: model)
        .onChange(of: audio.clip?.id) { _ in
            guard let take = audio.clip, take.id != model.recording?.id else { return }
            model.setRecording(take)
            if model.recording?.id == take.id {
                retaking = false
                expanded = !model.message.isEmpty
                if expanded { detent = .fraction(0.74) }
            } else {
                // A larger retake can exceed the combined attachment limit.
                audio.restore(model.recording)
            }
        }
        .task(id: audio.recording || audio.playing) {
            while !Task.isCancelled && (audio.recording || audio.playing) {
                try? await Task.sleep(for: .milliseconds(100))
                if !Task.isCancelled { audio.tick() }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in audio.interrupt() }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)) { _ in audio.interrupt() }
        .onDisappear { audio.interrupt() }
    }

    private var header: some View {
        HStack {
            Button { audio.pause(); close() } label: {
                Image(systemName: "xmark").frame(width: 44, height: 44)
            }
            .accessibilityLabel(L10n.close)
            Text(L10n.string("voice.title")).font(.headline).frame(maxWidth: .infinity)
            Button { openStandard(true) } label: {
                Image(systemName: "bubble.left.and.bubble.right").frame(width: 44, height: 44)
            }
            .accessibilityLabel(L10n.string("conversation.title"))
            .opacity(model.recording == nil ? 1 : 0)
            .disabled(model.recording != nil)
        }
        .foregroundStyle(.primary)
        .padding(.horizontal, 12)
        .padding(.top, 14)
        .disabled(audio.recording || model.isSubmitting)
    }

    @ViewBuilder private var capture: some View {
        if blocked || (model.errorMessage != nil && !model.otherFiles.isEmpty) {
            Text(model.errorMessage ?? L10n.attachTotalTooLarge).font(.footnote).foregroundStyle(.red)
            if !retaking { FeedbackFiles(model: model, importing: $importing) }
        }
        if !blocked {
            HoldToRecord(audio: audio)
            if let issue = audio.issue {
                Text(L10n.string(issue)).font(.footnote).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                if issue == "voice.denied" {
                    Button(L10n.string("voice.settings")) {
                        if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                    }
                }
            }
        }
        if audio.recording {
            Text(L10n.string("voice.release")).font(.callout.weight(.medium)).foregroundStyle(.red)
                .frame(minHeight: 44)
        } else {
            Button {
                if retaking { retaking = false } else { openStandard(false) }
            } label: {
                Label(L10n.string(retaking ? "voice.previous" : "voice.text"),
                      systemImage: retaking ? "arrow.uturn.backward" : "keyboard")
                    .font(.callout.weight(.medium)).frame(minHeight: 44)
            }
        }
    }

    @ViewBuilder private var review: some View {
        VStack(spacing: 12) {
            VoicePlayback(audio: audio) {
                audio.pause()
                model.errorMessage = nil
                editingEmail = false
                detent = .fraction(0.52)
                retaking = true
            }
            if audio.issue == "voice.failed" { Text(L10n.string("voice.failed")).font(.footnote) }
            HStack(spacing: 12) {
                Image(systemName: "envelope").foregroundStyle(.secondary).accessibilityHidden(true)
                TextField(L10n.string("voice.email"), text: $model.email)
                    .accessibilityLabel(L10n.string("voice.email"))
                    .textContentType(.emailAddress).keyboardType(.emailAddress)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .submitLabel(.done).focused($editingEmail)
                if !model.email.isEmpty && !model.validEmail && !editingEmail {
                    Image(systemName: "exclamationmark.circle").foregroundStyle(.red)
                }
            }
            .padding(.horizontal, 16)
            .frame(minHeight: 54)
            .background(Color(uiColor: .tertiarySystemFill), in: RoundedRectangle(cornerRadius: 15))
            if !model.validEmail && !editingEmail && !model.email.isEmpty {
                Text(L10n.string("voice.invalid")).font(.footnote).foregroundStyle(.red)
            }
            DisclosureGroup(isExpanded: $expanded) {
                VStack(alignment: .leading, spacing: 12) {
                    LabeledContent(L10n.category) {
                        Picker(L10n.category, selection: $model.voiceCategory) {
                            ForEach(FeedbackCategory.allCases, id: \.rawValue) { Text($0.displayName).tag($0) }
                        }.pickerStyle(.menu).labelsHidden()
                    }
                    TextField(L10n.string("voice.note"), text: $model.message, axis: .vertical)
                        .lineLimit(1...5).padding(12)
                        .background(Color(uiColor: .tertiarySystemFill), in: RoundedRectangle(cornerRadius: 12))
                    FeedbackFiles(model: model, importing: $importing)
                    Text(L10n.string("voice.diagnostics")).font(.footnote).foregroundStyle(.secondary)
                }
                .padding(.bottom, 12)
                .frame(maxWidth: .infinity, alignment: .leading)
            } label: {
                HStack {
                    Text(L10n.string("voice.more"))
                    if !model.otherFiles.isEmpty { Label("\(model.otherFiles.count)", systemImage: "paperclip") }
                }
                .font(.callout).foregroundStyle(Color(uiColor: .secondaryLabel)).frame(minHeight: 44)
            }
            .accessibilityIdentifier("voice.options")
            .onChange(of: expanded) { value in
                editingEmail = false
                detent = value ? .fraction(0.74) : .fraction(0.52)
            }
            if let notice = model.contextNotice { Text(notice).font(.footnote).foregroundStyle(.secondary) }
            if model.message.utf16.count > 5000 { Text(L10n.string("status.validation")).font(.footnote).foregroundStyle(.red) }
            if let error = model.errorMessage { Text(error).font(.footnote).foregroundStyle(.red) }
            Button {
                editingEmail = false
                audio.pause()
                Task {
                    await model.submit()
                    if model.didSubmit {
                        audio.restore(nil)
                        detent = .fraction(0.52)
                    }
                }
            } label: {
                HStack {
                    if model.isSubmitting { ProgressView() }
                    Text(L10n.submit).font(.headline)
                }.frame(maxWidth: .infinity, minHeight: 26)
            }
            .buttonStyle(.borderedProminent).controlSize(.large)
            .disabled(!model.canSubmit)
        }
        .disabled(model.isSubmitting)
    }

    private var success: some View {
        VStack(spacing: 16) {
            Image(systemName: "checkmark.circle.fill").font(.largeTitle).foregroundStyle(.green)
            Text(L10n.successTitle).font(.title2.bold())
            Text(L10n.successSubtitle).foregroundStyle(.secondary).multilineTextAlignment(.center)
            Button(L10n.close, action: close).buttonStyle(.borderedProminent)
            Button(L10n.sendAnother) {
                model.resetDraft()
                expanded = false
                detent = .fraction(0.52)
            }
        }
    }
}

private struct HoldToRecord: View {
    @ObservedObject var audio: VoiceRecorder
    @GestureState private var held = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let live = audio.recording
        let tint: Color = live ? .red : .accentColor
        VStack(spacing: 18) {
            VStack(spacing: 6) {
                if live {
                    Text("\(timeLabel(audio.elapsed)) / 1:00").font(.title2.bold()).monospacedDigit()
                    if !reduceMotion {
                        VoiceWaveform(levels: audio.levels, live: true).frame(width: 186, height: 26)
                    }
                } else {
                    Text(L10n.string("voice.hold")).font(.title2.bold())
                    Text(L10n.string("voice.limit")).font(.subheadline).foregroundStyle(.secondary)
                }
            }
            .multilineTextAlignment(.center).frame(minHeight: 66)
            ZStack {
                Circle().fill(tint.opacity(0.06))
                Circle().fill(tint.opacity(0.12)).padding(12)
                Circle().fill(tint).padding(24)
                if audio.requesting { ProgressView().tint(.white) }
                else { Image(systemName: "mic.fill").font(.system(size: 44)).foregroundStyle(.white) }
            }
            .frame(width: 156, height: 156)
            .contentShape(Circle())
            .gesture(DragGesture(minimumDistance: 0).updating($held) { _, pressed, _ in pressed = true })
            .onChange(of: held) { pressed in
                if pressed { audio.beginHold() } else { audio.finish() }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(L10n.string(live ? "voice.stop" : "voice.record"))
            .accessibilityAddTraits(.isButton)
            .accessibilityIdentifier("voice.hold")
            .accessibilityAction { if live { audio.finish() } else { audio.beginHold() } }
        }
        .onChange(of: live) { _ in UIImpactFeedbackGenerator(style: .light).impactOccurred() }
    }
}

private struct VoicePlayback: View {
    @ObservedObject var audio: VoiceRecorder
    let retake: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Button { audio.togglePlayback() } label: {
                Image(systemName: audio.playing ? "pause.fill" : "play.fill")
                    .foregroundStyle(.white).frame(width: 46, height: 46)
                    .background(Color.accentColor, in: Circle())
            }
            .accessibilityLabel(L10n.string(audio.playing ? "voice.pause" : "voice.play"))
            let duration = audio.clip?.duration ?? 1
            VoiceWaveform(levels: audio.clip?.levels ?? [], live: false, progress: audio.elapsed / duration)
                .frame(height: 32)
            Text(timeLabel(audio.elapsed > 0 ? audio.elapsed : duration))
                .font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
            Button(L10n.string("voice.retake"), action: retake)
                .font(.subheadline.weight(.medium)).frame(minWidth: 44, minHeight: 44)
        }
        .padding(12)
        .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 20))
    }
}
#endif
