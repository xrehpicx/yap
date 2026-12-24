import SwiftUI
import UIKit
import YapCore
import YapMesh

/// Hold to record, let go to send. Slide away to cancel, slide up to go on without the finger. For whoever does
/// not hold and slide, one press begins, and there are buttons for the rest.
struct YapChatMicButton: View {
    @ObservedObject var recorder: YapMeshVoiceRecorder
    let voice: YapChatVoiceService
    let explain: (String) -> Void
    @Environment(\.layoutDirection) private var direction
    @State private var drag = CGSize.zero
    @State private var isDown = false
    /// Falls back by itself, also when the system takes the finger away and the gesture never ends.
    @GestureState private var isTouched = false

    static let cancelAt: CGFloat = 96
    static let lockAt: CGFloat = 64

    /// Toward the leading edge.
    private var away: CGFloat { max(0, direction == .leftToRight ? -drag.width : drag.width) }

    var body: some View {
        Image(systemName: "mic.fill")
            .font(.system(size: 18, weight: .semibold))
            .foregroundStyle(recorder.phase == .held ? YapEditorialPalette.accentInk : YapEditorialPalette.ink)
            .frame(width: 44, height: 44)
            .background { if recorder.phase == .held { Circle().fill(YapEditorialPalette.accent) } }
            .yapChatGlass(in: Circle())
            .scaleEffect(recorder.phase == .held ? 1.15 : 1)
            .offset(x: direction == .leftToRight ? -away : away, y: min(0, max(-Self.lockAt, drag.height)))
            .overlay(alignment: .top) {
                if recorder.phase == .held {
                    Image(systemName: "lock.fill").font(.system(size: 14, weight: .semibold)).frame(width: 36, height: 44)
                        .yapChatGlass(in: Capsule(), isInteractive: false).offset(y: -72).accessibilityHidden(true)
                }
            }
            // On the screen, not on the button: the button may move under the finger.
            .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .global)
                .updating($isTouched) { _, isTouched, _ in isTouched = true }
                .onChanged(moved).onEnded { _ in letGo() })
            .onChange(of: isTouched) { _, isTouched in if !isTouched { DispatchQueue.main.async(execute: taken) } }
            .accessibilityElement()
            .accessibilityLabel("Record a Voice Note")
            .accessibilityHint("Starts recording. Send, Preview and Delete are beside it.")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { start(isHeld: false) }
            .accessibilityIdentifier("chat_mic")
    }

    private func start(isHeld: Bool) {
        if let obstacle = voice.obstacle { return explain(obstacle) }
        recorder.start(isHeld: isHeld)
        if recorder.isRecording { YapHaptics.medium() }
    }

    private func moved(_ value: DragGesture.Value) {
        if !isDown {
            isDown = true
            start(isHeld: true)
        }
        guard recorder.phase == .held else { return }
        drag = value.translation
        if away >= Self.cancelAt {
            recorder.cancel()
            drag = .zero
            YapHaptics.warning()
        } else if drag.height <= -Self.lockAt {
            recorder.lock()
            drag = .zero
            YapHaptics.light()
        }
    }

    /// No finger, and nobody let go: a menu or an alert took it. It does not go on, and is not sent unasked.
    private func taken() {
        guard isDown, !isTouched else { return }
        isDown = false
        drag = .zero
        recorder.interrupt()
    }

    private func letGo() {
        isDown = false
        drag = .zero
        if recorder.phase == .held { recorder.finish() }
    }
}

/// In place of the field while a note is recorded, or listened to before it goes.
struct YapChatVoiceRecorderView: View {
    @ObservedObject var recorder: YapMeshVoiceRecorder
    @ObservedObject var player: YapChatPlayer
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize

    /// Not the id of any message.
    private static let preview = Data("preview".utf8)

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 10) {
                if recorder.phase == .preview { listen } else { meter }
            }
            .frame(minHeight: 44)
            if recorder.phase == .held {
                HStack(spacing: 4) {
                    Image(systemName: "chevron.backward")
                    Text("Slide to cancel")
                }
                .font(.yap(13, relativeTo: .footnote, limit: 1.6)).foregroundStyle(.secondary).padding(.bottom, 8)
            } else { keys }
            if recorder.isRecording, !recorder.words.isEmpty {
                Text(recorder.words).font(.yap(13, relativeTo: .footnote, limit: 2)).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.head).padding(.bottom, 10)
                    .accessibilityLabel("Heard so far: \(recorder.words)")
                    .accessibilityIdentifier("chat_recorder_words")
            }
        }
        .padding(.horizontal, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .yapChatGlass(in: RoundedRectangle(cornerRadius: 22, style: .continuous), isInteractive: false)
        .onDisappear { if player.current == Self.preview { player.stop() } }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat_recorder")
    }

    @ViewBuilder private var meter: some View {
        Circle().fill(YapEditorialPalette.stop).frame(width: 9, height: 9).accessibilityHidden(true)
        Text(YapMeshWords.clock(recorder.seconds)).font(YapChatType.figures(15, .medium, relativeTo: .subheadline, limit: 1.4))
            .foregroundStyle(recorder.isNearlyOver ? YapEditorialPalette.ochre : YapEditorialPalette.ink)
            .accessibilityLabel("Recording, \(YapMeshWords.clock(recorder.seconds))")
        // Four times a second when things are not to move.
        TimelineView(.periodic(from: .now, by: reduceMotion ? 0.25 : 0.05)) { _ in
            Canvas { context, size in
                let step: CGFloat = 4, levels = recorder.levels.suffix(Int(size.width / step))
                for (index, level) in levels.reversed().enumerated() {
                    let height = max(2, CGFloat(level) * size.height)
                    let rect = CGRect(x: size.width - CGFloat(index + 1) * step, y: (size.height - height) / 2, width: 2.4, height: height)
                    context.fill(Path(roundedRect: rect, cornerRadius: 1.2), with: .color(YapEditorialPalette.accent))
                }
            }
        }
        .frame(height: 26)
        .accessibilityHidden(true)
    }

    @ViewBuilder private var listen: some View {
        if let note = recorder.note {
            Button {
                player.toggle(Self.preview, duration: note.duration, file: { note.audio }, failed: { recorder.hint = $0 })
            } label: {
                Image(systemName: player.current == Self.preview && player.isPlaying ? "pause.fill" : "play.fill").yapChatTarget()
            }
            .buttonStyle(.plain)
            .accessibilityLabel(player.isPlaying ? "Pause" : "Play")
            // How far it is, is the clock's: the player says only what plays.
            YapChatPlayhead(clock: player.clock(of: Self.preview)) {
                YapChatWaveform(
                    bars: note.waveform, progress: player.progress(of: Self.preview), filled: YapEditorialPalette.ink, rest: .secondary)
            }
            .frame(height: 26).accessibilityHidden(true)
            Text(YapMeshWords.clock(note.duration)).font(YapChatType.figures(13, relativeTo: .footnote, limit: 1.4)).foregroundStyle(.secondary)
        }
    }

    private var keys: some View {
        HStack(spacing: 4) {
            Button { recorder.cancel() } label: { Image(systemName: "trash").yapChatTarget() }
                .accessibilityLabel("Delete")
                .accessibilityIdentifier("chat_recorder_delete")
            Spacer(minLength: 0)
            if recorder.phase == .locked {
                Button { recorder.stopForPreview() } label: { Image(systemName: "stop.fill").foregroundStyle(YapEditorialPalette.stop).yapChatTarget() }
                    .accessibilityLabel("Stop and Preview")
                    .accessibilityIdentifier("chat_recorder_stop")
                Spacer(minLength: 0)
            }
            Button { recorder.finish() } label: {
                Image(systemName: "arrow.up").font(.system(size: 16, weight: .bold)).foregroundStyle(YapEditorialPalette.canvas)
                    .frame(width: 44, height: 44).background(YapEditorialPalette.ink, in: Circle())
            }
            .accessibilityLabel("Send")
            .accessibilityIdentifier("chat_recorder_send")
        }
        .buttonStyle(.plain)
        .font(.system(size: 17, weight: .semibold))
        .padding(.bottom, 6)
    }
}
