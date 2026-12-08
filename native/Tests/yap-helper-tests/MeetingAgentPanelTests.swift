import Foundation
import XCTest

@testable import yap_helper

final class MeetingAgentPanelTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-panel-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let dir { try? FileManager.default.removeItem(at: dir) }
    }

    private static let richJSON = """
        {
          "schemaVersion": 1,
          "updatedAt": "2026-12-08T10:00:00Z",
          "panels": [
            {
              "id": "summary",
              "title": "Summary",
              "source": { "agent": "claude-code", "updatedAt": "2026-12-08T10:00:00Z" },
              "blocks": [
                { "type": "markdown", "text": "### Gist\\nShip on Friday. Pricing at [01:12]." },
                { "type": "checklist", "id": "todo", "title": "Action items", "items": [
                  { "text": "Send deck", "assignee": "Priya", "due": "Fri", "timestampSeconds": 72 },
                  { "id": "legal", "text": "Legal review", "checked": true }
                ] },
                { "type": "list", "style": "timestamp", "items": [ { "text": "Intro", "timestampSeconds": 0 } ] },
                { "type": "facts", "items": [ { "label": "Customer", "value": "Acme", "url": "https://acme.test" } ] },
                { "type": "callout", "tone": "accent", "title": "Risk", "text": "Legal." },
                { "type": "sparkline", "id": "future", "points": [1, 2, 3] }
              ]
            }
          ]
        }
        """

    private func decode(_ json: String) throws -> MeetingAgentSurface {
        try JSONDecoder().decode(MeetingAgentSurface.self, from: Data(json.utf8))
    }

    private func checklist(_ surface: MeetingAgentSurface, panel: String = "summary") -> ChecklistBlock? {
        for case .checklist(let b) in surface.panels.first(where: { $0.id == panel })?.blocks ?? [] { return b }
        return nil
    }

    // MARK: Schema

    func testDecodesAllBlockTypesWithForwardCompatibleUnknown() throws {
        let surface = try decode(Self.richJSON)
        let blocks = try XCTUnwrap(surface.panels.first?.blocks)
        XCTAssertEqual(blocks.map(\.typeName), ["markdown", "checklist", "list", "facts", "callout", "sparkline"])
        XCTAssertEqual(blocks.map(\.id), ["markdown-1", "todo", "list-3", "facts-4", "callout-5", "future"])
        XCTAssertFalse(blocks[5].isRenderable)
        XCTAssertEqual(blocks.filter(\.isRenderable).count, 5)
        if case .list(let list) = blocks[2] { XCTAssertEqual(list.style, .timestamp) } else { XCTFail() }
        if case .callout(let c) = blocks[4] { XCTAssertEqual(c.tone, .accent) } else { XCTFail() }

        let encoded = try JSONEncoder().encode(surface)
        XCTAssertEqual(try JSONDecoder().decode(MeetingAgentSurface.self, from: encoded), surface)
    }

    func testZeroChromeForEmptyInvalidOrUnknownOnlyInput() throws {
        XCTAssertTrue(try decode(#"{"updatedAt":"","panels":[]}"#).renderablePanels.isEmpty)
        XCTAssertTrue(
            try decode(#"{"updatedAt":"","panels":[{"id":"x","title":"X","blocks":[{"type":"chart"}]}]}"#)
                .renderablePanels.isEmpty)
        XCTAssertTrue(
            try decode(
                #"{"updatedAt":"","panels":[{"id":"x","title":"X","blocks":[{"type":"checklist","items":[]},{"type":"markdown","text":"  "}]}]}"#
            ).renderablePanels.isEmpty)
        XCTAssertNil(MeetingAgentPanelStore.loadSurface(in: dir), "missing file")
        try Data("{ not json".utf8).write(to: MeetingAgentPanelStore.panelsURL(in: dir))
        XCTAssertNil(MeetingAgentPanelStore.loadSurface(in: dir), "invalid JSON shows nothing, no error chrome")
    }

    func testDeterministicItemIDs() throws {
        let a = ChecklistItem(text: "  Send the   Deck ")
        let b = ChecklistItem(text: "send the deck")
        XCTAssertEqual(a.id, b.id)
        XCTAssertTrue(a.id.hasPrefix("item-"))
        XCTAssertEqual(a.id.count, "item-".count + 12)
        XCTAssertNotEqual(a.id, ChecklistItem(text: "send the deck today").id)
        let block = ChecklistBlock(items: [ChecklistItem(text: "Same"), ChecklistItem(text: "same")])
        XCTAssertEqual(Set(block.items.map(\.id)).count, 2, "duplicates get a suffix")
    }

    // MARK: 3-way merge

    func testUserToggleBeatsStaleRewriteButAgentIntentWins() {
        var state = MeetingAgentPanelState()
        // Agent says not done; the user checks it.
        state.setChecked(true, panelId: "p", itemId: "i", contentChecked: false)
        XCTAssertEqual(state.checks["p/i"], .init(checked: true, base: false))
        // The agent rewrites the panel without changing its mind: the user still wins.
        XCTAssertTrue(state.effectiveChecked(panelId: "p", itemId: "i", contentChecked: false))

        // The user un-checks something the agent marked done; a rewrite keeps the user's choice.
        state.setChecked(false, panelId: "p", itemId: "j", contentChecked: true)
        XCTAssertFalse(state.effectiveChecked(panelId: "p", itemId: "j", contentChecked: true))
        // The agent deliberately changes its value: the agent wins.
        XCTAssertFalse(state.effectiveChecked(panelId: "p", itemId: "j", contentChecked: false))

        // Toggling back to the agent's value drops the override.
        state.setChecked(false, panelId: "p", itemId: "i", contentChecked: false)
        XCTAssertNil(state.checks["p/i"])
    }

    func testPruneDropsOverridesTheAgentOverruledOrRemoved() throws {
        let surface = MeetingAgentSurface(panels: [
            AgentPanel(id: "p", title: "P", blocks: [
                .checklist(ChecklistBlock(items: [ChecklistItem(id: "a", text: "A", checked: true), ChecklistItem(id: "b", text: "B")]))
            ])
        ])
        var state = MeetingAgentPanelState(
            checks: [
                "p/a": .init(checked: true, base: false),  // agent now says true: overruled
                "p/b": .init(checked: true, base: false),  // still valid
                "p/gone": .init(checked: true, base: false),
            ],
            collapsedPanelIds: ["p", "old"])
        state.prune(against: surface)
        XCTAssertEqual(Array(state.checks.keys), ["p/b"])
        XCTAssertEqual(state.collapsedPanelIds, ["p"])
        let merged = surface.merged(with: state)
        XCTAssertEqual(checklist(merged, panel: "p")?.items.map(\.checked), [true, true])
    }

    func testCheckOffsSurviveAgentRewritesThroughTheStore() throws {
        let panel = try MeetingAgentPanelStore.decodePanelsInput(Data(
            #"{"id":"todo","title":"To-do","blocks":[{"type":"checklist","items":[{"text":"Send deck"},{"text":"Book room"}]}]}"#.utf8))
        try MeetingAgentPanelStore.upsert(panel, in: dir, agent: "codex")
        let written = try XCTUnwrap(MeetingAgentPanelStore.loadSurface(in: dir))
        let item = try XCTUnwrap(checklist(written, panel: "todo")?.items.first)
        try MeetingAgentPanelStore.updateState(in: dir) {
            $0.setChecked(true, panelId: "todo", itemId: item.id, contentChecked: item.checked)
        }
        // The agent rewrites the panel from scratch (no ids, slightly different whitespace).
        let rewrite = try MeetingAgentPanelStore.decodePanelsInput(Data(
            #"[{"id":"todo","title":"To-do","blocks":[{"type":"checklist","items":[{"text":"send  deck"},{"text":"Book room"},{"text":"New"}]}]}]"#.utf8))
        let after = try MeetingAgentPanelStore.upsert(rewrite, in: dir, agent: "codex")
        let state = MeetingAgentPanelStore.loadState(in: dir)
        XCTAssertEqual(checklist(after.merged(with: state), panel: "todo")?.items.map(\.checked), [true, false, false])
        XCTAssertEqual(after.panels.first?.source?.agent, "codex")
        XCTAssertNotNil(after.panels.first?.source?.updatedAt)

        // `panel check` re-asserting the agent's old value does not undo the user's check-off…
        _ = try MeetingAgentPanelStore.check(panelId: "todo", itemId: item.id, checked: false, in: dir)
        let reloaded = try XCTUnwrap(MeetingAgentPanelStore.loadSurface(in: dir))
        XCTAssertEqual(checklist(reloaded.merged(with: MeetingAgentPanelStore.loadState(in: dir)), panel: "todo")?.items.first?.checked, true)
        // …while changing it is the agent's intent and wins.
        _ = try MeetingAgentPanelStore.check(panelId: "todo", itemId: item.id, checked: true, in: dir)
        let state2 = MeetingAgentPanelStore.loadState(in: dir).pruned(against: try XCTUnwrap(MeetingAgentPanelStore.loadSurface(in: dir)))
        XCTAssertTrue(state2.checks.isEmpty, "agent caught up with the user: the override is pruned")

        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent(".agent_panels.lock").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent(".agent_panel_state.lock").path))
    }

    func testUpsertMergesByIdAndRemoveAllDeletesBothFiles() throws {
        let a = AgentPanel(id: "a", title: "A", blocks: [.markdown(MarkdownBlock(text: "one"))])
        let b = AgentPanel(id: "b", title: "B", blocks: [.markdown(MarkdownBlock(text: "two"))])
        try MeetingAgentPanelStore.upsert([a, b], in: dir)
        var a2 = a
        a2.title = "A2"
        let after = try MeetingAgentPanelStore.upsert([a2], in: dir)
        XCTAssertEqual(after.panels.map(\.title), ["A2", "B"])
        try MeetingAgentPanelStore.updateState(in: dir) { $0.collapsedPanelIds = ["b"] }
        try MeetingAgentPanelStore.remove(panelId: "a", in: dir)
        XCTAssertEqual(MeetingAgentPanelStore.loadSurface(in: dir)?.panels.map(\.id), ["b"])
        try MeetingAgentPanelStore.remove(panelId: nil, in: dir)
        XCTAssertFalse(FileManager.default.fileExists(atPath: MeetingAgentPanelStore.panelsURL(in: dir).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: MeetingAgentPanelStore.stateURL(in: dir).path))
    }

    // MARK: Limits

    func testWriteLimitsAreHardErrorsAndReadsAreClamped() throws {
        let tooMany = (0..<13).map { AgentPanel(id: "p\($0)", title: "P", blocks: [.markdown(MarkdownBlock(text: "x"))]) }
        XCTAssertThrowsError(try MeetingAgentPanelStore.set(MeetingAgentSurface(panels: tooMany), in: dir))

        let items = (0..<101).map { ChecklistItem(id: "i\($0)", text: "Item \($0)") }
        let bigBlock = AgentPanel(id: "big", title: "Big", blocks: [.checklist(ChecklistBlock(items: items))])
        XCTAssertThrowsError(try MeetingAgentPanelStore.upsert([bigBlock], in: dir))

        let huge = AgentPanel(id: "huge", title: "Huge", blocks: [.markdown(MarkdownBlock(text: String(repeating: "x", count: 300_000)))])
        XCTAssertThrowsError(try MeetingAgentPanelStore.upsert([huge], in: dir))

        let unknown = AgentPanel(id: "u", title: "U", blocks: [.unknown(id: "t", rawType: "table")])
        XCTAssertThrowsError(try MeetingAgentPanelStore.upsert([unknown], in: dir))
        XCTAssertThrowsError(try MeetingAgentPanelStore.upsert([AgentPanel(id: "bad id!", title: "X", blocks: [])], in: dir))
        XCTAssertFalse(FileManager.default.fileExists(atPath: MeetingAgentPanelStore.panelsURL(in: dir).path))

        // A hand-written file over the limits is clamped, not rejected, on read.
        let raw = MeetingAgentSurface(panels: (0..<15).map {
            AgentPanel(id: "p\($0)", title: "P", blocks: [.checklist(ChecklistBlock(items: items))])
        })
        try JSONEncoder().encode(raw).write(to: MeetingAgentPanelStore.panelsURL(in: dir))
        let clamped = try XCTUnwrap(MeetingAgentPanelStore.loadSurface(in: dir))
        XCTAssertEqual(clamped.panels.count, MeetingAgentSurface.maxPanels)
        XCTAssertEqual(clamped.panels.first.flatMap { checklist(MeetingAgentSurface(panels: [$0]), panel: $0.id) }?.items.count, 100)
    }

    // MARK: URLs, timestamps, markdown

    func testURLPolicy() {
        XCTAssertNotNil(AgentURLPolicy.safeURL("https://example.com/a"))
        XCTAssertNotNil(AgentURLPolicy.safeURL("http://example.com"))
        XCTAssertNotNil(AgentURLPolicy.safeURL("mailto:a@b.c"))
        XCTAssertNil(AgentURLPolicy.safeURL("javascript:alert(1)"))
        XCTAssertNil(AgentURLPolicy.safeURL("file:///etc/passwd"))
        XCTAssertNil(AgentURLPolicy.safeURL("shortcuts://run-shortcut?name=x"))
        XCTAssertNil(AgentURLPolicy.safeURL("linear://issue/1"))
        XCTAssertNotNil(AgentURLPolicy.safeURL("linear://issue/1", customSchemes: ["Linear"]))
        XCTAssertNil(AgentURLPolicy.safeURL("file:///x", customSchemes: ["file"]), "blocked even when configured")
        XCTAssertNil(AgentURLPolicy.safeURL("https://"))
    }

    func testTimestampsAndInlineLinks() throws {
        XCTAssertEqual(AgentTimestamp.parse("[01:12]"), 72)
        XCTAssertEqual(AgentTimestamp.parse("[1:02:03]"), 3723)
        XCTAssertNil(AgentTimestamp.parse("[01:72]"))
        XCTAssertEqual(AgentTimestamp.matches(in: "a [00:05] b [10:00]").map(\.seconds), [5, 600])

        let attributed = AgentInlineText.attributed(
            "See [00:42], [docs](https://x.test) and [evil](javascript:alert(1))", customSchemes: [])
        let links = attributed.runs.compactMap(\.link)
        XCTAssertEqual(links.map(\.absoluteString), ["yap-ts:42", "https://x.test"])
        XCTAssertEqual(AgentInlineText.seconds(fromTimestampURL: links[0]), 42)
    }

    func testMarkdownSubsetParsing() {
        let lines = AgentMarkdownView.parse("### Heading\nfirst line\nsecond line\n\n- bullet\n1. one\n2) two\n#nospace")
        XCTAssertEqual(lines, [
            .heading("Heading"), .paragraph("first line second line"), .gap, .bullet("bullet"),
            .numbered("1", "one"), .numbered("2", "two"), .paragraph("#nospace"),
        ])
    }

    func testCombinedMarkdownIncludesMergedPanelsBetweenNotesAndTranscript() throws {
        let surface = try decode(Self.richJSON)
        let item = try XCTUnwrap(checklist(surface)?.items.first)
        var state = MeetingAgentPanelState()
        state.setChecked(true, panelId: "summary", itemId: item.id, contentChecked: false)
        let doc = MeetingTranscriptDocument(
            id: "m", title: "Review", createdAt: "2026-12-08T10:00:00Z",
            segments: [MeetingSegment(speakerId: "A", speakerLabel: "Ann", start: 3, end: 5, text: "Hello")])
        let md = MeetingExport.combinedMarkdown(for: doc, notes: "my notes", agentSurface: surface, panelState: state)
        let notesAt = try XCTUnwrap(md.range(of: "## Notes"))
        let panelAt = try XCTUnwrap(md.range(of: "## Summary"))
        let transcriptAt = try XCTUnwrap(md.range(of: "## Transcript"))
        XCTAssertLessThan(notesAt.lowerBound, panelAt.lowerBound)
        XCTAssertLessThan(panelAt.lowerBound, transcriptAt.lowerBound)
        XCTAssertTrue(md.contains("- [x] Send deck (@Priya · due Fri · [01:12])"))
        XCTAssertTrue(md.contains("- [x] Legal review"))
        XCTAssertTrue(md.contains("- [00:00] Intro"))
        XCTAssertTrue(md.contains("- **Customer:** Acme"))
        XCTAssertTrue(md.contains("> **Risk** Legal."))
        XCTAssertFalse(md.contains("sparkline"))
        // No notes and no panels: unchanged transcript export.
        XCTAssertEqual(MeetingExport.combinedMarkdown(for: doc, notes: " "), doc.renderMarkdown())
    }

    // MARK: Live watcher

    func testWatcherIgnoresNotesWritesAndFiresOnAtomicPanelReplacement() throws {
        let surfaces = LockedBox<[MeetingAgentSurface?]>([])
        let first = expectation(description: "initial")
        let update = expectation(description: "panels")
        let watcher = MeetingPanelWatcher(
            ioQueue: DispatchQueue(label: "watch-test"), callbackQueue: .main, debounce: 0.05,
            directoryForId: { _ in self.dir }
        ) { _, surface, _ in
            let count = surfaces.mutate { $0.append(surface); return $0.count }
            if count == 1 { first.fulfill() }
            if count == 2 { update.fulfill() }
        }
        watcher.watch(meetingId: "m")
        wait(for: [first], timeout: 5)
        let decodesAfterStart = watcher.decodeCount

        for i in 0..<3 {
            try AtomicFileWriter.write(Data("notes \(i)".utf8), to: dir.appendingPathComponent("notes.md"))
            usleep(80_000)
        }
        usleep(300_000)
        XCTAssertEqual(watcher.decodeCount, decodesAfterStart, "notes.md autosaves never decode panel JSON")

        try MeetingAgentPanelStore.upsert(
            [AgentPanel(id: "s", title: "Summary", blocks: [.markdown(MarkdownBlock(text: "Done"))])], in: dir)
        wait(for: [update], timeout: 5)
        XCTAssertNil(surfaces.value[0])
        XCTAssertEqual(surfaces.value[1]?.panels.map(\.id), ["s"])
        watcher.watch(meetingId: nil)
    }

    // MARK: Rail layout rules

    private func previewDoc(id: String = "m") -> MeetingTranscriptDocument {
        MeetingTranscriptDocument(id: id, title: "T", createdAt: "2026-12-08T10:00:00Z")
    }

    private var panelSurface: MeetingAgentSurface {
        MeetingAgentSurface(panels: [AgentPanel(id: "s", title: "Summary", blocks: [.markdown(MarkdownBlock(text: "Hi"))])])
    }

    func testRailAutoOpensOnlyOnSelectionAndNeverHijacksOnLiveArrival() {
        let store = AppStore(config: Config(), state: DaemonState())

        // Agent panels and no notes: opens on the Agent tab.
        store.setPreviewMeeting(doc: previewDoc(), notes: "", agentSurface: panelSurface)
        XCTAssertTrue(store.selectedMeetingHasAgentPanels)
        XCTAssertTrue(store.showsSavedMeetingCompanionRail)
        XCTAssertEqual(store.companionRailTab, .agent)

        // Notes win over machine output.
        store.setPreviewMeeting(doc: previewDoc(id: "n"), notes: "mine", agentSurface: panelSurface)
        XCTAssertEqual(store.companionRailTab, .notes)
        XCTAssertTrue(store.showsSavedMeetingCompanionRail)

        // Neither: the rail stays closed, full-width transcript.
        store.setPreviewMeeting(doc: previewDoc(id: "e"), notes: "")
        XCTAssertFalse(store.showsSavedMeetingCompanionRail)
        XCTAssertFalse(store.selectedMeetingHasAgentPanels)

        // Panels arrive live: the layout does not move; a quiet dot appears instead.
        store.applyAgentPanels(meetingId: "e", surface: panelSurface, state: MeetingAgentPanelState())
        XCTAssertFalse(store.showsSavedMeetingCompanionRail)
        XCTAssertTrue(store.hasUnseenAgentPanelsUpdate)
        store.showAgentPanels()
        XCTAssertTrue(store.showsSavedMeetingCompanionRail)
        XCTAssertEqual(store.companionRailTab, .agent)
        XCTAssertFalse(store.hasUnseenAgentPanelsUpdate)

        // Rail open on Notes: an update never switches tabs.
        store.setPreviewMeeting(doc: previewDoc(id: "x"), notes: "mine", agentSurface: panelSurface)
        var changed = panelSurface
        changed.panels[0].title = "Updated"
        store.applyAgentPanels(meetingId: "x", surface: changed, state: MeetingAgentPanelState())
        XCTAssertEqual(store.companionRailTab, .notes)
        XCTAssertTrue(store.hasUnseenAgentPanelsUpdate)

        // Updates for another meeting are ignored.
        store.applyAgentPanels(meetingId: "other", surface: nil, state: MeetingAgentPanelState())
        XCTAssertEqual(store.selectedMeetingAgentSurface, changed)
    }

    func testChecklistToggleIsOptimisticAndReportsPreviousState() throws {
        let store = AppStore(config: Config(), state: DaemonState())
        let surface = try decode(Self.richJSON)
        store.setPreviewMeeting(doc: previewDoc(), notes: "", agentSurface: surface)
        var calls: [(String, Bool, Bool)] = []
        store.onToggleAgentChecklistItem = { _, panelId, blockId, item, checked, previous in
            XCTAssertEqual(panelId, "summary")
            XCTAssertEqual(blockId, "todo")
            calls.append((item.id, checked, previous))
        }
        store.toggleAgentChecklistItem(panelId: "summary", blockId: "todo", itemId: "legal")
        XCTAssertEqual(calls.first?.1, false)
        XCTAssertEqual(calls.first?.2, true)
        let merged = store.selectedMeetingRenderablePanels
        XCTAssertEqual(checklist(MeetingAgentSurface(panels: merged))?.items.last?.checked, false)
    }
}

/// Minimal thread-safe box for test callbacks.
final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: T

    init(_ value: T) { _value = value }

    var value: T {
        lock.lock()
        defer { lock.unlock() }
        return _value
    }

    func mutate<R>(_ body: (inout T) -> R) -> R {
        lock.lock()
        defer { lock.unlock() }
        return body(&_value)
    }
}
