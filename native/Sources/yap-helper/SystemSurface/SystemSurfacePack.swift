import Foundation

/// Pack 3, System Surface: its settings. Both put something of the user's where other apps can see
/// it, so both are off until they are asked for.
struct MacSystemSurfaceConfig: Codable, Equatable, Sendable {
    /// Titles and dates of meetings in Spotlight. macOS 15 and later.
    var spotlightMeetings = false
    /// A readable copy of every meeting in the Yap Meetings folder.
    var meetingsFolder = false

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        spotlightMeetings = c.tolerant(.spotlightMeetings, default: spotlightMeetings)
        meetingsFolder = c.tolerant(.meetingsFolder, default: meetingsFolder)
    }

    var switches: MeetingSurfaces.Switches { .init(folder: meetingsFolder, spotlight: spotlightMeetings) }
}

/// Shortcuts, Spotlight and the Yap Meetings folder.
final class SystemSurfacePack: MacSystemPack {
    private var surface: SystemSurface?
    private var surfaces: MeetingSurfaces?

    func install(_ actions: MacSystemActions, config: Config) {
        let library = MeetingSurfaceLibrary()
        var spotlight: MeetingSpotlight?
        if #available(macOS 15, *) {
            spotlight = MeetingSpotlight(
                library: library, index: SystemSpotlightIndex(), marker: SpotlightClearMarker(SpotlightClearMarker.standard))
        }
        let surfaces = MeetingSurfaces(
            library: library, folder: MeetingsFolder(library: library), spotlight: spotlight,
            privacy: actions.privacy, pass: actions.privacyPass)
        self.surfaces = surfaces
        surfaces.apply(config.system.systemSurface.switches)
        MainActor.assumeIsolated {
            let surface = SystemSurface(actions, library: library, isOff: config.paused)
            self.surface = surface
            SystemSurface.use(surface)
        }
    }

    func configChanged(from old: Config, to new: Config) {
        MainActor.assumeIsolated { surface?.isOff = new.paused }
        let vaultChanged = old.ambientEncryptWithSecureEnclave != new.ambientEncryptWithSecureEnclave
        if vaultChanged || old.system.systemSurface != new.system.systemSurface {
            surfaces?.apply(new.system.systemSurface.switches)
        }
    }

    func privacyClosed() {
        surfaces?.privacyClosed()
        MainActor.assumeIsolated { surface?.privacyClosed() }
    }

    func shutdown() {
        MainActor.assumeIsolated {
            surface?.privacyClosed()
            SystemSurface.use(nil)
        }
        surfaces?.stop()
        surfaces = nil
    }
}
