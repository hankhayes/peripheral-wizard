import Foundation

/// A learned device inventory plus its mapping scenes, persisted as JSON. This is the
/// single source of truth for a device: the controls discovered during its discovery
/// phase, the scenes (named mapping sets) built on top of them, and which scene is active.
/// Everything for a device loads together when the board is plugged in.
struct DeviceProfile: Codable {
    let deviceKey: String
    /// The raw model name CoreMIDI reports for the device (used to auto-name new units).
    var deviceName: String
    /// The user-facing name, editable and distinct from `deviceName` so two identical units can be
    /// told apart. Defaults to the model name (with a "(N)" suffix assigned at discovery time).
    var displayName: String
    var controls: [Control]
    var scenes: [MappingScene] = []
    var activeSceneID: UUID? = nil
    var layout: ControllerLayout = ControllerLayout()
    /// Last-seen CoreMIDI unique id — how the same physical unit is re-identified on reconnect
    /// (survives replug for USB gear). `Int32?` == `MIDIUniqueID?`; nil for pre-identity profiles.
    var lastUniqueID: Int32? = nil
    /// When this controller was first connected (as far as the app has recorded), plus free-form
    /// "Get Info" metadata the user can fill in.
    var firstConnected: Date? = nil
    var owner: String = ""
    var notes: String = ""

    init(deviceKey: String, deviceName: String, displayName: String? = nil, controls: [Control],
         scenes: [MappingScene] = [], activeSceneID: UUID? = nil,
         layout: ControllerLayout = ControllerLayout(), lastUniqueID: Int32? = nil,
         firstConnected: Date? = nil, owner: String = "", notes: String = "") {
        self.deviceKey = deviceKey
        self.deviceName = deviceName
        self.displayName = displayName ?? deviceName
        self.controls = controls
        self.scenes = scenes
        self.activeSceneID = activeSceneID
        self.layout = layout
        self.lastUniqueID = lastUniqueID
        self.firstConnected = firstConnected
        self.owner = owner
        self.notes = notes
    }

    // Tolerant decode so profiles written before scenes/layout/identity existed still load: the
    // synthesized decoder would throw on the missing keys, so decode the newer fields only if
    // present. Migration then fills in defaults (`displayName` falls back to the model name).
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        deviceKey = try c.decode(String.self, forKey: .deviceKey)
        deviceName = try c.decode(String.self, forKey: .deviceName)
        displayName = try c.decodeIfPresent(String.self, forKey: .displayName) ?? deviceName
        controls = try c.decode([Control].self, forKey: .controls)
        scenes = try c.decodeIfPresent([MappingScene].self, forKey: .scenes) ?? []
        activeSceneID = try c.decodeIfPresent(UUID.self, forKey: .activeSceneID)
        layout = try c.decodeIfPresent(ControllerLayout.self, forKey: .layout) ?? ControllerLayout()
        lastUniqueID = try c.decodeIfPresent(Int32.self, forKey: .lastUniqueID)
        firstConnected = try c.decodeIfPresent(Date.self, forKey: .firstConnected)
        owner = try c.decodeIfPresent(String.self, forKey: .owner) ?? ""
        notes = try c.decodeIfPresent(String.self, forKey: .notes) ?? ""
    }
}

/// Loads and saves device profiles to
/// `~/Library/Application Support/PeripheralWizard/profiles.json`.
struct ProfileStore {
    let url: URL

    init() {
        let base = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = base.appendingPathComponent("PeripheralWizard", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.init(url: dir.appendingPathComponent("profiles.json"))
    }

    /// Designated init — also used by tests to target a temp file.
    init(url: URL) {
        self.url = url
    }

    func load() -> [String: DeviceProfile] {
        guard let data = try? Data(contentsOf: url) else { return [:] }
        return (try? JSONDecoder().decode([String: DeviceProfile].self, from: data)) ?? [:]
    }

    func save(_ profiles: [String: DeviceProfile]) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(profiles) else { return }
        try? data.write(to: url, options: .atomic)
    }
}
