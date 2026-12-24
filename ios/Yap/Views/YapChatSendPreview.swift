import SwiftUI
import YapCore
import YapMesh

/// The one look at something before it goes: what it is, whose voices are in it, and how long it stays.
struct YapChatSendPreview: View {
    let draft: YapChatDraft
    let name: String
    let media: YapChatMediaService
    let send: (YapChatDraft) -> Void

    private enum Keep: String, CaseIterable, Identifiable {
        case always = "Until I take it back", day = "1 day", week = "1 week"
        var id: String { rawValue }
        var expires: Date? { self == .always ? nil : Date().addingTimeInterval(self == .day ? 86_400 : 7 * 86_400) }
    }

    @State private var caption = ""
    @State private var keep = Keep.always
    /// Nobody is named to somebody else unless it was said.
    @State private var givesNames = false
    /// Nobody keeps a copy unless it was said.
    @State private var maySave = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                content
                TextField("Add a caption", text: $caption, axis: .vertical).lineLimit(1...4)
                    .font(.yap(17, relativeTo: .body, limit: 2.6))
                    .padding(12).frame(minHeight: 44)
                    .background(YapEditorialPalette.stage, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .accessibilityIdentifier("chat_caption")
                if let notice = draft.notice {
                    Label(notice, systemImage: "person.wave.2").font(.yap(14, relativeTo: .subheadline, limit: 2.6))
                        .fixedSize(horizontal: false, vertical: true).accessibilityIdentifier("chat_voices")
                }
                if draft.namesOthers {
                    Toggle("Tell \(name) who they are", isOn: $givesNames).font(.yap(15, relativeTo: .subheadline, limit: 2.6))
                        .frame(minHeight: 44).accessibilityIdentifier("chat_names")
                }
                HStack {
                    Text("Keep").font(.yap(15, relativeTo: .subheadline, limit: 2.6))
                    Spacer()
                    Picker("Keep", selection: $keep) { ForEach(Keep.allCases) { Text($0.rawValue).tag($0) } }
                        .pickerStyle(.menu).frame(minHeight: 44).accessibilityIdentifier("chat_keep")
                }
                if [.photo, .video, .file].contains(draft.outgoing.kind) {
                    Toggle("\(name) can keep a copy", isOn: $maySave).font(.yap(15, relativeTo: .subheadline, limit: 2.6))
                        .frame(minHeight: 44).accessibilityIdentifier("chat_may_save")
                }
                Text(maySave ? "A copy they keep stays with them when you take yours back."
                    : "It stays yours. \(name) can’t save it or pass it on, and you can take it back.")
                    .font(.yap(13, relativeTo: .footnote, limit: 2.6)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            .padding(YapEditorialPalette.margin)
        }
        .safeAreaInset(edge: .bottom) {
            Button("Send to \(name)") {
                var finished = draft.lines.isEmpty ? draft : media.finished(draft, givesNames: givesNames)
                finished.outgoing.caption = String(caption.trimmingCharacters(in: .whitespacesAndNewlines).prefix(1_000))
                finished.outgoing.expires = keep.expires
                finished.outgoing.maySave = maySave
                send(finished)
            }
            .buttonStyle(YapPrimaryButtonStyle())
            .padding(.horizontal, YapEditorialPalette.margin).padding(.vertical, 8)
            .accessibilityIdentifier("chat_preview_send")
        }
        .yapEditorialCanvas()
        .navigationTitle(YapMeshWords.name(draft.outgoing.kind).capitalized)
        .navigationBarTitleDisplayMode(.inline)
    }

    @ViewBuilder private var content: some View {
        if let image = draft.image {
            Image(uiImage: image).resizable().scaledToFit().frame(maxWidth: .infinity, maxHeight: 340)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous)).accessibilityLabel("The photo")
        } else {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Image(systemName: YapMeshWords.symbol(draft.outgoing.kind))
                    Text(!draft.outgoing.name.isEmpty ? draft.outgoing.name
                        : draft.outgoing.title.isEmpty ? YapMeshWords.moment(draft.outgoing.time) : draft.outgoing.title).fontWeight(.semibold)
                    Spacer()
                    if draft.outgoing.kind != .file {
                        Text(YapMeshWords.clock(draft.outgoing.duration)).monospacedDigit().foregroundStyle(.secondary)
                    }
                }
                .font(.yap(15, relativeTo: .subheadline, limit: 2.6))
                if draft.outgoing.kind == .clip, draft.outgoing.file.isEmpty {
                    Text("Words only: this part has no audio.").font(.yap(13, relativeTo: .footnote, limit: 2.6)).foregroundStyle(.secondary)
                }
                ForEach(Array(draft.lines.prefix(12).enumerated()), id: \.offset) { _, line in
                    (Text("\(line.speaker) ").fontWeight(.semibold) + Text(line.text)).font(.yap(14, relativeTo: .subheadline, limit: 2.6))
                }
                if draft.lines.count > 12 { Text("And \(draft.lines.count - 12) more lines").font(.yap(13, relativeTo: .footnote, limit: 2.6)).foregroundStyle(.secondary) }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .yapEditorialCard()
        }
    }
}
