import SwiftUI

/// The Chats tab: the list, the open chat, and who it is with. In a narrow window one after the other.
struct ChatsView: View {
    @ObservedObject var store: AppStore
    @ObservedObject var model: ChatsModel
    @ObservedObject private var desk: MeshDesk
    @Environment(\.colorScheme) private var scheme
    @Environment(\.yapTabVisibility) private var tab
    /// For a page that is shown by itself, as in a picture of it.
    @StateObject private var alone = TabVisibilityModel(isActive: true, isWindowOnScreen: true)

    /// Narrower than this the list and the chat take turns.
    static let stacked: CGFloat = 640
    /// Narrower than this the pane at the right is over the chat.
    static let threePanes: CGFloat = 860

    init(store: AppStore) {
        self.store = store
        model = store.chats
        desk = store.mesh
    }

    var body: some View {
        Group { if desk.isLocked { ChatsLockedView(desk: desk) } else { GeometryReader { panes($0.size.width) } } }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            // A row of the list has a line of its chat — shield only while Chats is the active tab.
            .tabAwareChatShield(!desk.isLocked && desk.conversations.contains { !$0.allowsScreenshots }, visibility: tab)
            .modifier(ChatsTabWatch(visibility: tab ?? alone, onLeave: { model.left() }) { model.setShown($0) })
    }

    @ViewBuilder private func panes(_ width: CGFloat) -> some View {
        if width < Self.stacked {
            if let thread = model.thread {
                if model.showsInfo { info(thread) } else { chat(thread, isCovered: false) { model.open(nil) } }
            } else { ChatListView(model: model, desk: desk) }
        } else {
            HStack(spacing: 0) {
                ChatListView(model: model, desk: desk).frame(width: min(max(width * 0.3, 260), 340))
                line
                if let thread = model.thread {
                    chat(thread, isCovered: model.showsInfo && width < Self.threePanes, nil).frame(maxWidth: .infinity)
                        .overlay(alignment: .trailing) {
                            if model.showsInfo, width < Self.threePanes {
                                info(thread).frame(width: 280).background(Palette.paper(scheme)).overlay(alignment: .leading) { line }
                            }
                        }
                    if model.showsInfo, width >= Self.threePanes {
                        line
                        info(thread).frame(width: 280)
                    }
                } else {
                    VStack(spacing: 6) {
                        Image(systemName: "bubble.left.and.bubble.right").font(.system(size: 22, weight: .light)).foregroundStyle(.secondary)
                        Text("No Chat Open").font(.system(size: 13.5, weight: .semibold))
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
    }

    private var line: some View { Rectangle().fill(Surface.hairline(scheme)).frame(width: 0.5) }

    // Everything of a chat in this window is under the same shield as the chat.
    private func chat(_ thread: ChatThreadModel, isCovered: Bool, _ goBack: (() -> Void)?) -> some View {
        ChatThreadView(thread: thread, model: model, desk: desk, store: store, isUnderInfo: isCovered, goBack: goBack).id(ObjectIdentifier(thread))
    }

    private func info(_ thread: ChatThreadModel) -> some View {
        ChatInfoView(thread: thread, model: model, desk: desk) { model.showsInfo = false }
    }
}

private struct ChatsTabWatch: ViewModifier {
    @ObservedObject var visibility: TabVisibilityModel
    let onLeave: () -> Void
    let onChange: (Bool) -> Void

    func body(content: Content) -> some View {
        content.onChange(of: visibility.isActive) { _, isActive in if !isActive { onLeave() } }.onChange(of: visibility.isActive && visibility.isWindowOnScreen, initial: true) { _, isShown in onChange(isShown) }
    }
}

/// No name, no count and no time.
struct ChatsLockedView: View {
    @ObservedObject var desk: MeshDesk
    @ObservedObject private var gate: PeoplePrivacyGate

    init(desk: MeshDesk) {
        self.desk = desk
        gate = desk.gate
    }

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "lock.fill").font(.system(size: 22, weight: .light)).foregroundStyle(.secondary)
            Text("Chats are locked").font(.system(size: 13.5, weight: .semibold))
            Text(gate.canUnlock ? "The Ambient Vault is on. Unlock Chats to read and send."
                : gate.isShut ? "Chats are back when this Mac is unlocked." : "Turn off Privacy Mute to read and send.")
                .font(.system(size: 11.5)).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 320)
            if gate.canUnlock { Button("Unlock") { gate.unlock() }.buttonStyle(MatteButtonStyle(prominent: true)) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
