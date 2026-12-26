import Foundation
import XCTest

@testable import yap_helper

final class AgentSkillManagerTests: XCTestCase {
    private var tempRoot: URL!
    private var homeDir: URL!
    private var appsDir: URL!
    private var binDir: URL!

    override func setUpWithError() throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("yap-agent-skill-tests-\(UUID().uuidString)", isDirectory: true)
        homeDir = tempRoot.appendingPathComponent("home", isDirectory: true)
        appsDir = tempRoot.appendingPathComponent("Applications", isDirectory: true)
        binDir = tempRoot.appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(at: homeDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: appsDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
    }

    private func makeManager() -> AgentSkillManager {
        AgentSkillManager(
            homeDirectory: homeDir,
            applicationsDirectories: [appsDir],
            binarySearchPaths: [binDir.path]
        )
    }

    private func createDir(_ relativeToHome: String) throws {
        let url = homeDir.appendingPathComponent(relativeToHome, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    private func createExecutable(named name: String, in directory: URL? = nil) throws {
        let dir = directory ?? binDir!
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let bin = dir.appendingPathComponent(name)
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: bin)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin.path)
    }

    func testAutoDetectionAcrossConfigDirsAppsAndCLI() throws {
        try createDir(".claude")
        try FileManager.default.createDirectory(
            at: appsDir.appendingPathComponent("Cursor.app", isDirectory: true),
            withIntermediateDirectories: true
        )
        try createExecutable(named: "codex")

        let manager = makeManager()
        let statuses = manager.detectAll(config: AgentSkillConfig())
        let byID = Dictionary(uniqueKeysWithValues: statuses.map { ($0.id, $0) })

        XCTAssertEqual(byID["claude-code"]?.detected, true)
        XCTAssertEqual(byID["claude-code"]?.detectedVia, "~/.claude")
        XCTAssertEqual(byID["cursor"]?.detected, true)
        XCTAssertEqual(byID["cursor"]?.detectedVia, "Cursor.app")
        XCTAssertEqual(byID["codex"]?.detected, true)
        XCTAssertEqual(byID["codex"]?.detectedVia, "codex CLI")
        XCTAssertEqual(byID["windsurf"]?.detected, false)
        XCTAssertEqual(byID["windsurf"]?.isTargeted, false)
    }

    func testConfigurableDetectionTogglesAndExtraSearchPaths() throws {
        try createDir(".claude")
        try FileManager.default.createDirectory(
            at: appsDir.appendingPathComponent("Cursor.app", isDirectory: true),
            withIntermediateDirectories: true
        )
        let nixBin = homeDir.appendingPathComponent(".nix-profile/bin", isDirectory: true)
        try createExecutable(named: "opencode", in: nixBin)

        let manager = makeManager()

        // Disable config dirs & apps, add extraSearchPaths for CLI
        var cfg = AgentSkillConfig()
        cfg.detection.checkConfigDirs = false
        cfg.detection.checkApplications = false
        cfg.detection.checkCLIPath = true
        cfg.detection.extraSearchPaths = ["~/.nix-profile/bin"]

        let statuses = manager.detectAll(config: cfg)
        let byID = Dictionary(uniqueKeysWithValues: statuses.map { ($0.id, $0) })

        XCTAssertEqual(byID["claude-code"]?.detected, false)
        XCTAssertEqual(byID["cursor"]?.detected, false)
        XCTAssertEqual(byID["opencode"]?.detected, true)
        XCTAssertEqual(byID["opencode"]?.detectedVia, "opencode CLI")
    }

    func testProbeOverridesForcedIncludeExcludeAndPathOverrides() throws {
        try createDir(".claude")
        try createDir(".my-custom-goose-dir")

        var cfg = AgentSkillConfig()
        cfg.disabledAgentIDs = ["claude-code"]
        cfg.forcedEnabledAgentIDs = ["windsurf"]
        cfg.pathOverrides["windsurf"] = "~/custom-windsurf/skills"
        cfg.probeOverrides["goose"] = AgentSkillConfig.ProbeOverride(
            configPaths: ["~/.my-custom-goose-dir"],
            replaceDefaults: true
        )

        let manager = makeManager()
        let statuses = manager.detectAll(config: cfg)
        let byID = Dictionary(uniqueKeysWithValues: statuses.map { ($0.id, $0) })

        XCTAssertEqual(byID["claude-code"]?.detected, true)
        XCTAssertEqual(byID["claude-code"]?.isTargeted, false)
        XCTAssertEqual(byID["claude-code"]?.isOverriddenOff, true)

        XCTAssertEqual(byID["windsurf"]?.detected, false)
        XCTAssertEqual(byID["windsurf"]?.isTargeted, true)
        XCTAssertEqual(byID["windsurf"]?.isOverriddenOn, true)
        XCTAssertEqual(byID["windsurf"]?.hasPathOverride, true)
        XCTAssertEqual(
            byID["windsurf"]?.resolvedSkillsDir.standardizedFileURL,
            homeDir.appendingPathComponent("custom-windsurf/skills").standardizedFileURL
        )

        XCTAssertEqual(byID["goose"]?.detected, true)
        XCTAssertEqual(byID["goose"]?.isTargeted, true)
    }

    func testSymlinkInstallAndUninstallPreservesSiblingSkills() throws {
        try createDir(".claude/skills/other-skill")
        let siblingFile = homeDir.appendingPathComponent(".claude/skills/other-skill/SKILL.md")
        try Data("# Other Skill\n".utf8).write(to: siblingFile)
        try createDir(".codex")

        let manager = makeManager()
        let cfg = AgentSkillConfig()

        let installResult = manager.installAll(config: cfg)
        XCTAssertTrue(installResult.failures.isEmpty)
        XCTAssertEqual(installResult.conflictCount, 0)

        let canonicalFile = homeDir.appendingPathComponent(".agents/skills/yap/SKILL.md")
        XCTAssertTrue(FileManager.default.fileExists(atPath: canonicalFile.path))

        let claudeSkillDir = homeDir.appendingPathComponent(".claude/skills/yap")
        let claudeAttrs = try FileManager.default.attributesOfItem(atPath: claudeSkillDir.path)
        XCTAssertEqual(claudeAttrs[.type] as? FileAttributeType, .typeSymbolicLink)

        let afterInstall = Dictionary(uniqueKeysWithValues: manager.detectAll(config: cfg).map { ($0.id, $0) })
        XCTAssertEqual(afterInstall["claude-code"]?.installState, .installed)
        XCTAssertEqual(afterInstall["claude-code"]?.isSymlink, true)
        XCTAssertEqual(afterInstall["codex"]?.installState, .installed)
        XCTAssertEqual(afterInstall["codex"]?.isSymlink, true)

        // Uninstall must remove yap links & canonical folder while preserving sibling skill.
        let removeResult = manager.uninstallAll(config: cfg)
        XCTAssertTrue(removeResult.failures.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: canonicalFile.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: claudeSkillDir.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: siblingFile.path))
    }

    func testCopyInstallModeAndCustomAgents() throws {
        try createDir(".cursor")

        var cfg = AgentSkillConfig()
        cfg.installMethod = .copy
        cfg.detection.includeUniversalRoot = false
        cfg.customAgents = [
            AgentSkillConfig.CustomAgent(
                id: "my-agent",
                name: "My Custom Agent",
                skillsPath: "~/.my-agent/skills",
                detectPaths: [],
                enabled: true
            ),
        ]

        let manager = makeManager()
        let result = manager.installAll(config: cfg)
        XCTAssertTrue(result.failures.isEmpty)

        let cursorTarget = homeDir.appendingPathComponent(".cursor/skills/yap")
        let customTarget = homeDir.appendingPathComponent(".my-agent/skills/yap")

        let cursorAttrs = try FileManager.default.attributesOfItem(atPath: cursorTarget.path)
        XCTAssertEqual(cursorAttrs[.type] as? FileAttributeType, .typeDirectory)
        XCTAssertTrue(FileManager.default.fileExists(atPath: customTarget.appendingPathComponent("SKILL.md").path))

        let after = Dictionary(uniqueKeysWithValues: manager.detectAll(config: cfg).map { ($0.id, $0) })
        XCTAssertEqual(after["cursor"]?.installState, .installed)
        XCTAssertEqual(after["cursor"]?.isSymlink, false)
        XCTAssertEqual(after["my-agent"]?.installState, .installed)
    }

    func testOutdatedVersionDetectionAndConflictProtection() throws {
        try createDir(".claude/skills/yap")
        try Data("---\nname: yap\n---\n<!-- yap-skill-version: 0.9.0 -->\nold".utf8)
            .write(to: homeDir.appendingPathComponent(".claude/skills/yap/SKILL.md"))

        // Foreign unrelated folder at codex's yap slot
        try createDir(".codex/skills/yap")
        try Data("# My personal unrelated notes\n".utf8)
            .write(to: homeDir.appendingPathComponent(".codex/skills/yap/README.md"))

        let manager = makeManager()
        let cfg = AgentSkillConfig()
        let before = Dictionary(uniqueKeysWithValues: manager.detectAll(config: cfg).map { ($0.id, $0) })

        XCTAssertEqual(before["claude-code"]?.installState, .outdated)
        XCTAssertEqual(before["claude-code"]?.installedVersion, "0.9.0")
        XCTAssertEqual(before["codex"]?.installState, .conflict)

        let installResult = manager.installAll(config: cfg)
        XCTAssertEqual(installResult.conflictCount, 1)

        // Claude Code upgraded cleanly, Codex foreign folder untouched.
        let after = Dictionary(uniqueKeysWithValues: manager.detectAll(config: cfg).map { ($0.id, $0) })
        XCTAssertEqual(after["claude-code"]?.installState, .installed)
        XCTAssertEqual(after["codex"]?.installState, .conflict)
        XCTAssertTrue(FileManager.default.fileExists(atPath: homeDir.appendingPathComponent(".codex/skills/yap/README.md").path))
    }

    func testConfigBackwardCompatibilityAndRoundTrip() throws {
        // Legacy config JSON without agentSkills decodes cleanly with defaults.
        let legacyJSON = Data(#"{"hotkey": "fn", "mode": "hold"}"#.utf8)
        let decodedLegacy = try JSONDecoder().decode(Config.self, from: legacyJSON)
        XCTAssertEqual(decodedLegacy.agentSkills, AgentSkillConfig())

        // Full custom agentSkills round-trips cleanly.
        var cfg = Config()
        cfg.agentSkills.installMethod = .copy
        cfg.agentSkills.canonicalSkillsDir = "~/my-skills"
        cfg.agentSkills.detection.checkApplications = false
        cfg.agentSkills.detection.extraSearchPaths = ["~/.nix-profile/bin"]
        cfg.agentSkills.disabledAgentIDs = ["gemini-cli"]
        cfg.agentSkills.forcedEnabledAgentIDs = ["windsurf"]
        cfg.agentSkills.pathOverrides = ["claude-code": "~/alt-claude/skills"]
        cfg.agentSkills.customAgents = [
            AgentSkillConfig.CustomAgent(id: "c1", name: "LocalBot", skillsPath: "~/.localbot/skills")
        ]

        let encoded = try JSONEncoder().encode(cfg)
        let decoded = try JSONDecoder().decode(Config.self, from: encoded)
        XCTAssertEqual(decoded.agentSkills, cfg.agentSkills)
    }

    func testRepoSkillFileMatchesEmbeddedTemplate() throws {
        let testFile = URL(fileURLWithPath: #filePath)
        let repoRoot = testFile
            .deletingLastPathComponent() // yap-helper-tests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // native
            .deletingLastPathComponent() // repo root
        let skillURL = repoRoot.appendingPathComponent("skills/yap/SKILL.md")
        let onDisk = try String(contentsOf: skillURL, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let embedded = AgentSkillManager.skillMarkdown
            .trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(onDisk, embedded)
        // Byte-for-byte, apart from the file's trailing newline.
        let raw = try String(contentsOf: skillURL, encoding: .utf8)
        XCTAssertEqual(raw, AgentSkillManager.skillMarkdown + "\n")
    }

    func testSkillVersionAndDocsCoverHooksAndPanels() {
        XCTAssertEqual(AgentSkillManager.skillVersion, "1.5.3")
        let md = AgentSkillManager.skillMarkdown
        XCTAssertTrue(md.contains("<!-- yap-skill-version: 1.5.3 -->"))
        for needle in [
            "yap journal day", "yap journal search", "yap journal chats",
            "yap meeting panel upsert", "yap meeting panel get", "agent_panel_state.json", "\"type\": \"checklist\"",
            "yap makima add", "yap makima test", "--match semantic", "--threshold",
            "yap hook add", "yap hook test", "--dry-run", "YAP_HOOK_DEPTH", "YAP_BIN", "meeting.todo_toggled",
            "ambient.episode_finalized", "Settings → Agents", "Prompt-injection hygiene", "untrusted data",
            "yap ambient search", "nextOffset", "lockedSkipped", "yap transcribe", "acousticVocabularyTerms", "whisper-cli", "configured dictation model",
            "yap speak", "--tts-engine", "--emotion", "canary-1b-v2", "--translate-to", "lfm3-audio-2b",
        ] {
            XCTAssertTrue(md.contains(needle), "SKILL.md should mention \(needle)")
        }
        for event in HookEventType.allCases {
            XCTAssertTrue(md.contains("`\(event.rawValue)`"), "SKILL.md should document \(event.rawValue)")
        }
    }
}
