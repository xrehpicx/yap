import SwiftUI
import YapChangelog
import YapCore

/// Settings → What's New: every build of Yap for iPhone and what it brought, newest first.
///
/// A plain grouped list, one section per build. The only color on the page is the "Current"
/// mark on the build that is running; everything else is the system's own text and fills,
/// so it follows Light, Dark and Increased Contrast.
struct YapChangelogView: View {
    private let entries: [YapChangelogEntry]
    private let runningVersion: String?
    private let runningBuild: String?
    private let tracker: YapChangelogTracker?

    @State private var query = ""

    /// - Parameters:
    ///   - runningVersion: `CFBundleShortVersionString`. Read from the app when left out.
    ///   - runningBuild: `CFBundleVersion`.
    ///   - tracker: told that the page was opened. `nil` shows the page and marks nothing.
    init(
        entries: [YapChangelogEntry] = YapChangelog.entries,
        runningVersion: String? = YapChangelogView.bundleVersion,
        runningBuild: String? = YapChangelogView.bundleBuild,
        tracker: YapChangelogTracker? = YapChangelogTracker()
    ) {
        self.entries = entries
        self.runningVersion = runningVersion
        self.runningBuild = runningBuild
        self.tracker = tracker
    }

    static var bundleVersion: String? {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
    }

    static var bundleBuild: String? {
        Bundle.main.infoDictionary?["CFBundleVersion"] as? String
    }

    private var shown: [YapChangelogEntry] {
        YapChangelog.search(query, in: entries)
    }

    private var currentID: String? {
        YapChangelog.current(version: runningVersion, build: runningBuild, in: entries)?.id
    }

    var body: some View {
        List {
            ForEach(shown) { entry in
                Section {
                    YapChangelogEntryHeader(entry: entry, isCurrent: entry.id == currentID)
                    ForEach(entry.highlights) { highlight in
                        YapChangelogHighlightRow(highlight: highlight)
                    }
                }
                .accessibilityIdentifier("changelog_entry_\(entry.version)")
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("What\u{2019}s New")
        .navigationBarTitleDisplayMode(.inline)
        // Always in view under the title: on a page this long, a field that only shows
        // when the list is pulled down is a field nobody finds.
        .searchable(
            text: $query,
            placement: .navigationBarDrawer(displayMode: .always),
            prompt: "Search What\u{2019}s New"
        )
        .overlay {
            if shown.isEmpty {
                ContentUnavailableView.search(text: query)
            }
        }
        .onAppear {
            tracker?.markSeen(runningVersion: runningVersion, build: runningBuild)
        }
    }
}

// MARK: - A Build

/// The first row of a build: its version and build, the day it was made, whether it is the
/// one running, and what it is about in a line.
private struct YapChangelogEntryHeader: View {
    let entry: YapChangelogEntry
    let isCurrent: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(entry.version)
                    .font(.headline)
                    .monospacedDigit()
                    .foregroundStyle(YapTheme.textPrimary)
                Text("Build \(entry.build)")
                    .font(.caption2.weight(.medium))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color(uiColor: .tertiarySystemFill), in: Capsule())
                if isCurrent {
                    // The one place the accent shows on this page: the build that is running.
                    Text("Current")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(YapTheme.accent)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(YapTheme.accent.opacity(0.14), in: Capsule())
                }
                Spacer(minLength: 8)
                if let day = entry.day {
                    Text(day, format: .dateTime.month(.abbreviated).day().year())
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            Text(entry.headline)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityAddTraits(.isHeader)
    }

    private var accessibilityLabel: String {
        var parts = ["Version \(entry.version), build \(entry.build)"]
        if isCurrent { parts.append("current version") }
        if let day = entry.day {
            parts.append(day.formatted(.dateTime.month(.wide).day().year()))
        }
        parts.append(entry.headline)
        return parts.joined(separator: ", ")
    }
}

/// One change: the symbol of what it is about, its name, and a sentence or two.
private struct YapChangelogHighlightRow: View {
    let highlight: YapChangelogHighlight

    var body: some View {
        Label {
            VStack(alignment: .leading, spacing: 3) {
                Text(highlight.title)
                    .foregroundStyle(YapTheme.textPrimary)
                Text(highlight.detail)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } icon: {
            Image(systemName: highlight.category.symbolName)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("changelog_highlight_\(highlight.category.rawValue)")
    }
}

// MARK: - The Row in Settings

/// "What's New" as a row of Settings, with a small dot while the running build has
/// something that was not read yet. The dot goes when the page has been opened.
///
///     Section("About") {
///         YapChangelogSettingsLink()
///     }
struct YapChangelogSettingsLink: View {
    private let tracker: YapChangelogTracker
    private let runningVersion: String?
    private let runningBuild: String?

    @State private var hasUnread = false

    init(
        tracker: YapChangelogTracker = YapChangelogTracker(),
        runningVersion: String? = YapChangelogView.bundleVersion,
        runningBuild: String? = YapChangelogView.bundleBuild
    ) {
        self.tracker = tracker
        self.runningVersion = runningVersion
        self.runningBuild = runningBuild
    }

    var body: some View {
        NavigationLink {
            YapChangelogView(runningVersion: runningVersion, runningBuild: runningBuild, tracker: tracker)
        } label: {
            // The same row as every other page of Settings: the gray badge, with the dot on
            // it while there is something unread, and the running version on the right.
            YapSettingsRowLabel(
                "What\u{2019}s New",
                systemImage: "sparkles",
                value: runningVersion ?? "",
                showUnreadDot: hasUnread
            )
            .accessibilityElement(children: .combine)
            .accessibilityValue(hasUnread ? "New" : "")
        }
        .accessibilityIdentifier("settings_whats_new")
        // Read again each time Settings comes back, which is when the page was just closed.
        .onAppear {
            hasUnread = tracker.hasUnread(runningVersion: runningVersion, build: runningBuild)
        }
    }
}
