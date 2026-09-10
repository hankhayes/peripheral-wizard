import CoreMIDI
import Foundation
import Observation
import os

/// A connected MIDI source as shown in the device list.
struct MIDIDevice: Identifiable, Hashable, Sendable {
    let id: MIDIUniqueID   // transient CoreMIDI unique id (list identity)
    let key: String        // stable name/model
    let name: String
}

/// Single source of truth for the UI. Main-actor isolated; SwiftUI observes it.
@MainActor
@Observable
final class AppModel {
    @ObservationIgnored static let log = Logger(subsystem: "com.hank.PeripheralWizard", category: "routing")

    /// Currently-connected sources.
    var devices: [MIDIDevice] = []

    /// Learned inventory, per device. `deviceKey -> (signature -> Control)`.
    var controlsByDevice: [String: [InputSignature: Control]] = [:]

    /// Last-known raw *model* name (as CoreMIDI reports it) for every device key we've ever seen —
    /// the basis for auto-naming. The *user-facing* name is `displayNameByDevice`.
    var knownDeviceNames: [String: String] = [:]

    /// User-facing controller names, `deviceKey -> name`. Editable (see `renameController`); defaults
    /// to the model name, disambiguated with a "(N)" suffix for identical units. Observed so the
    /// sidebar/title update live on rename. Persisted in each `DeviceProfile`.
    var displayNameByDevice: [String: String] = [:]

    /// Last-seen CoreMIDI unique id per controller — how a physical unit is re-identified on
    /// reconnect (see `resolveDeviceKeys`). `MIDIUniqueID` == `Int32`. Persisted; runtime-observed
    /// isn't needed (no UI reads it), so it stays out of the observation graph.
    @ObservationIgnored var uniqueIDByDevice: [String: MIDIUniqueID] = [:]

    /// Controller keys whose identity (name + unique id) is worth persisting even with no controls
    /// yet — anything loaded from disk, or renamed / annotated before discovery. Keeps `saveNow` from
    /// dropping a just-renamed-but-empty controller while still not persisting every transient plug-in.
    @ObservationIgnored private var pinnedKeys: Set<String> = []

    /// "Get Info" metadata per controller: when first connected (recorded), plus user-entered owner
    /// and notes. Observed so the info window edits/render live. Persisted in each `DeviceProfile`.
    var firstConnectedByDevice: [String: Date] = [:]
    var ownerByDevice: [String: String] = [:]
    var notesByDevice: [String: String] = [:]

    /// Mapping scenes per device. `deviceKey -> [MappingScene]`.
    var scenesByDevice: [String: [MappingScene]] = [:]

    /// The active scene per device. `deviceKey -> MappingScene.id`.
    var activeSceneByDevice: [String: UUID] = [:]

    /// Controller-replica canvas layout per device. `deviceKey -> ControllerLayout`.
    var layoutByDevice: [String: ControllerLayout] = [:]

    /// The device currently in discovery mode (accepts newly-actuated controls), if any.
    /// Runtime-only; not persisted.
    var discoveringDeviceKey: String?

    /// Builder "listen to bind" mode: true while the next actuated control should be captured
    /// to bind a widget (see `capturedBindSignature`). Runtime-only, observable so the Builder
    /// reflects it live.
    var isListeningForBind = false
    /// The signature captured by the last "listen to bind" actuation. The Builder consumes it
    /// (writes it into its draft widget) then calls `endBindListening` to clear it. Runtime-only.
    var capturedBindSignature: InputSignature?
    /// While listening, only actuations from this device are captured. Runtime-only, not observed.
    @ObservationIgnored private var listeningDeviceKey: String?

    /// Builder edit-session mirror, so navigation (view-mode switch, device switch) can prompt
    /// before discarding unsaved Builder edits. Set by `BuilderView`. Runtime-only.
    var isBuilderEditing = false
    var builderHasUnsavedChanges = false
    /// Bumped by a navigation guard to ask the on-screen Builder to commit (Save) or drop (Discard)
    /// its draft; `BuilderView` observes these and then leaves edit mode. Runtime-only.
    private(set) var builderCommitRequest = 0
    private(set) var builderDiscardRequest = 0

    /// Whether we drive LED feedback for a device (default on). Runtime-only for now.
    var ledEnabledByDevice: [String: Bool] = [:]

    /// Rolling debug log of raw events.
    var recentLog: [String] = []

    @ObservationIgnored private let store: ProfileStore
    @ObservationIgnored private let mappingStore: MappingStore
    @ObservationIgnored private let router: ActionRouter
    /// Outbound MIDI sink for LED feedback (the engine). Weak — the engine owns us.
    @ObservationIgnored weak var output: (any MIDIOutput)?
    /// Velocity used to light a mapped control. (Velocity selects color on RGB pads; a
    /// per-mapping color picker + palette map is the next step.)
    @ObservationIgnored static let ledOnColor = 127
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private var highResFilter = HighResCCFilter()
    /// Signature-keyed mappings of each device's *active* scene — the routing hot path.
    @ObservationIgnored private var activeMappingCache: [String: [InputSignature: Mapping]] = [:]

    /// Production entry point.
    convenience init() {
        self.init(store: ProfileStore(), mappingStore: MappingStore(), router: ActionRouter())
    }

    /// Designated init — tests inject temp-file stores and a mock-backed router.
    /// (`router` has no default: `ActionRouter.init` is main-actor isolated and can't be
    /// evaluated as a nonisolated default-argument expression under Swift 6.)
    init(store: ProfileStore = ProfileStore(),
         mappingStore: MappingStore = MappingStore(),
         router: ActionRouter) {
        self.store = store
        self.mappingStore = mappingStore
        self.router = router
        loadFromDisk()
    }

    /// Load device profiles (controls + scenes), migrating any legacy flat `mappings.json`
    /// into a default scene the first time we see a profile without scenes.
    private func loadFromDisk() {
        // Legacy mappings, grouped by the device they bind (old global mappings.json).
        var legacyByDevice: [String: [Mapping]] = [:]
        for mapping in mappingStore.load() {
            legacyByDevice[mapping.signature.deviceKey, default: []].append(mapping)
        }
        var migrated = false

        for (key, profile) in store.load() {
            var dict: [InputSignature: Control] = [:]
            for control in profile.controls { dict[control.signature] = control }
            controlsByDevice[key] = dict
            knownDeviceNames[key] = profile.deviceName
            displayNameByDevice[key] = profile.displayName
            if let uid = profile.lastUniqueID { uniqueIDByDevice[key] = uid }
            if let d = profile.firstConnected { firstConnectedByDevice[key] = d }
            ownerByDevice[key] = profile.owner
            notesByDevice[key] = profile.notes
            pinnedKeys.insert(key)          // loaded → keep persisting its identity
            layoutByDevice[key] = profile.layout

            var scenes = profile.scenes
            var activeID = profile.activeSceneID
            if scenes.isEmpty {
                let scene = MappingScene(name: "Scene 1", mappings: legacyByDevice[key] ?? [])
                scenes = [scene]
                activeID = scene.id
                migrated = true        // structural upgrade — persist it below
            }
            scenesByDevice[key] = scenes
            activeSceneByDevice[key] = activeID ?? scenes.first?.id
        }

        // Legacy mappings for a device that has no saved inventory: keep them anyway.
        for (key, legacy) in legacyByDevice
        where controlsByDevice[key] == nil && !legacy.isEmpty {
            controlsByDevice[key] = [:]
            knownDeviceNames[key] = key
            let scene = MappingScene(name: "Scene 1", mappings: legacy)
            scenesByDevice[key] = [scene]
            activeSceneByDevice[key] = scene.id
            migrated = true
        }

        rebuildMappingCache()
        if migrated { saveNow() }
    }

    // MARK: - Ingest

    /// Ingest a batch of events from the MIDI thread (already hopped to main).
    func ingest(_ incoming: [MIDIEvent]) {
        // Collapse 14-bit high-res CC pairs (fader MSB/LSB) into a single control.
        let filtered = highResFilter.filter(incoming)
        let events = filtered.events
        var inventoryChanged = false

        // Self-heal: drop any phantom LSB controls a pre-fix session already discovered.
        for signature in filtered.suppressedLSBSignatures
        where controlsByDevice[signature.deviceKey]?[signature] != nil {
            controlsByDevice[signature.deviceKey]?[signature] = nil
            inventoryChanged = true
        }

        for event in events {
            knownDeviceNames[event.deviceKey] = event.deviceName
            // Builder is waiting for a control to bind on this device.
            let listening = isListeningForBind && event.deviceKey == listeningDeviceKey

            if var control = controlsByDevice[event.deviceKey]?[event.signature] {
                // Known control — always keep its live value fresh + fire its mapping.
                let priorType = control.type
                control.observe(event)
                controlsByDevice[event.deviceKey]?[event.signature] = control
                if control.type != priorType { inventoryChanged = true }
            } else if isDiscovering(event.deviceKey) || listening {
                // Discovery mode, or touch-to-bind — a newly-actuated control joins the inventory.
                var control = Control(signature: event.signature, label: event.signature.shortLabel)
                control.observe(event)
                var dict = controlsByDevice[event.deviceKey] ?? [:]
                // New controls append to the end of the user's order.
                control.order = (dict.values.map(\.order).max() ?? -1) + 1
                dict[event.signature] = control
                controlsByDevice[event.deviceKey] = dict
                ensureScene(device: event.deviceKey)
                inventoryChanged = true
            }
            // else: not discovering + unknown control → ignore (no phantom controls).

            recentLog.append(event.debugLine)

            // Touch-to-bind: capture the first actuation for the Builder, and don't fire its
            // mapped action (the tap is meant to bind, not trigger).
            if listening {
                capturedBindSignature = event.signature
                isListeningForBind = false
                listeningDeviceKey = nil
                continue
            }

            if let mapping = activeMappingCache[event.deviceKey]?[event.signature] {
                Self.log.notice("routed \(event.debugLine, privacy: .public) → \(mapping.targetID, privacy: .public)/\(mapping.actionID, privacy: .public)")
                router.route(event, mapping: mapping)
            } else if event.kind == .noteOn && event.value > 0 {
                Self.log.notice("no mapping: \(event.debugLine, privacy: .public)")
            }

            // Hardware feedback: flash the pressed button's own LED, then let it go dark.
            if event.kind == .noteOn, event.value > 0,
               controlsByDevice[event.deviceKey]?[event.signature] != nil {
                flashLED(event.signature, device: event.deviceKey)
            }
        }

        if recentLog.count > 300 { recentLog.removeFirst(recentLog.count - 300) }
        if inventoryChanged { scheduleSave() }
    }

    // MARK: - Discovery

    /// A device accepts new controls when explicitly discovering, or when it has none yet
    /// (so a brand-new board just works without a manual step).
    func isDiscovering(_ key: String) -> Bool {
        discoveringDeviceKey == key || (controlsByDevice[key]?.isEmpty ?? true)
    }

    func startDiscovery(device key: String) { discoveringDeviceKey = key }
    func finishDiscovery() { discoveringDeviceKey = nil }

    // MARK: - Controller identity (per physical unit)

    /// The user-facing name for a controller key: the custom name if set, else the model name, else
    /// the key itself.
    func displayName(for key: String) -> String {
        displayNameByDevice[key] ?? knownDeviceNames[key] ?? key
    }

    /// The raw model name captured from CoreMIDI on first connection (shared by all units of a model).
    func modelName(for key: String) -> String { knownDeviceNames[key] ?? key }

    /// "Get Info" fields.
    func firstConnected(for key: String) -> Date? { firstConnectedByDevice[key] }
    func owner(for key: String) -> String { ownerByDevice[key] ?? "" }
    func notes(for key: String) -> String { notesByDevice[key] ?? "" }

    /// Edit owner / notes. Pins the controller so the metadata persists even before discovery.
    func setOwner(_ owner: String, for key: String) {
        ownerByDevice[key] = owner
        pinnedKeys.insert(key)
        scheduleSave()
    }
    func setNotes(_ notes: String, for key: String) {
        notesByDevice[key] = notes
        pinnedKeys.insert(key)
        scheduleSave()
    }

    /// Rename a controller. Pins it so the name survives even before the device is discovered, and
    /// refreshes the connected-device list so the sidebar/title update immediately.
    func renameController(_ key: String, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        displayNameByDevice[key] = trimmed
        pinnedKeys.insert(key)
        if let i = devices.firstIndex(where: { $0.key == key }) {
            devices[i] = MIDIDevice(id: devices[i].id, key: key, name: trimmed)
        }
        scheduleSave()
    }

    /// Every controller key we know about (connected, saved, or seen this session) — the universe
    /// for name collisions and same-model adoption.
    private var knownControllerKeys: Set<String> {
        Set(controlsByDevice.keys)
            .union(scenesByDevice.keys)
            .union(layoutByDevice.keys)
            .union(displayNameByDevice.keys)
            .union(knownDeviceNames.keys)
            .union(uniqueIDByDevice.keys)
    }

    /// The default name for a newly-seen unit of `model`: the first free name in
    /// `[model, "model (2)", "model (3)", …]` not already used by another controller — so a second
    /// identical unit becomes "model (2)", but if the first was renamed, "model" is free again.
    private func defaultName(forModel model: String) -> String {
        let used = Set(knownControllerKeys.map { displayName(for: $0) })
        if !used.contains(model) { return model }
        var n = 2
        while used.contains("\(model) (\(n))") { n += 1 }
        return "\(model) (\(n))"
    }

    /// A saved controller of `model` that isn't currently connected (its last unique id isn't among
    /// the present ones) and hasn't already been claimed this scan — eligible to be re-identified as
    /// a reconnected unit whose unique id changed on replug. Prefers the earliest-named instance.
    private func adoptableController(model: String, claimed: Set<String>,
                                     presentUniqueIDs: Set<MIDIUniqueID>) -> String? {
        let candidates = knownControllerKeys.filter { key in
            knownDeviceNames[key] == model
                && !claimed.contains(key)
                && !(uniqueIDByDevice[key].map(presentUniqueIDs.contains) ?? false)
                && (controlsByDevice[key] != nil || pinnedKeys.contains(key))   // only real saved units
        }
        return candidates.sorted { displayName(for: $0) < displayName(for: $1) }.first
    }

    /// Resolve the connected sources (unique id + reported model name) to stable per-unit controller
    /// keys, so two identical controllers get separate inventories/mappings. Matching order:
    ///   1. a controller last seen with this unique id (same physical unit — survives replug),
    ///   2. an offline saved controller of the same model (reclaimed if its unique id changed),
    ///   3. a brand-new controller with an auto-assigned name (see `defaultName`).
    /// Mutates the registry; new/renamed identity is persisted by `saveNow`. Returns
    /// `uniqueID -> deviceKey` for the engine to key its source tokens.
    func resolveDeviceKeys(_ sources: [(uniqueID: MIDIUniqueID, name: String)]) -> [MIDIUniqueID: String] {
        var result: [MIDIUniqueID: String] = [:]
        var claimed = Set<String>()
        let presentUniqueIDs = Set(sources.map(\.uniqueID))
        var created = false

        // (1) Exact unique-id match.
        var unresolved: [(uniqueID: MIDIUniqueID, name: String)] = []
        for src in sources {
            if let key = uniqueIDByDevice.first(where: { $0.value == src.uniqueID && !claimed.contains($0.key) })?.key {
                claimed.insert(key)
                knownDeviceNames[key] = src.name   // refresh reported model name
                result[src.uniqueID] = key
            } else {
                unresolved.append(src)
            }
        }

        // (2) Adopt an offline saved controller of the same model (unique id changed on replug).
        var stillUnresolved: [(uniqueID: MIDIUniqueID, name: String)] = []
        for src in unresolved {
            if let key = adoptableController(model: src.name, claimed: claimed,
                                             presentUniqueIDs: presentUniqueIDs) {
                claimed.insert(key)
                uniqueIDByDevice[key] = src.uniqueID
                result[src.uniqueID] = key
            } else {
                stillUnresolved.append(src)
            }
        }

        // (3) A brand-new controller, auto-named against the ones already known/claimed. Compute the
        // name *before* registering the key, so the unit doesn't count its own model name as taken.
        for src in stillUnresolved {
            let key = UUID().uuidString
            let name = defaultName(forModel: src.name)
            knownDeviceNames[key] = src.name
            displayNameByDevice[key] = name
            uniqueIDByDevice[key] = src.uniqueID
            claimed.insert(key)
            result[src.uniqueID] = key
            created = true
        }

        // Record "first connected" the first time we resolve a controller (new units, or existing
        // ones that predate this field). Set once, then preserved — never overwritten on reconnect.
        var changed = created
        for key in Set(result.values) where firstConnectedByDevice[key] == nil {
            firstConnectedByDevice[key] = Date()
            changed = true
        }
        if changed { scheduleSave() }
        return result
    }

    // MARK: - Builder widget binding (touch-to-bind)

    /// Begin listening for a control to bind to a Builder widget: the next actuated control on
    /// `key` is captured into `capturedBindSignature` (and discovered if new, so touching a
    /// not-yet-seen control binds it). Its mapped action is *not* fired while listening.
    func beginBindListening(device key: String) {
        listeningDeviceKey = key
        capturedBindSignature = nil
        isListeningForBind = true
    }

    /// Stop listening and clear any captured signature (used to cancel, and after the Builder
    /// has consumed the capture).
    func endBindListening() {
        isListeningForBind = false
        listeningDeviceKey = nil
        capturedBindSignature = nil
    }

    /// Ask the on-screen Builder to commit its draft (Save) — driven by the unsaved-changes prompt.
    func requestBuilderCommit() { builderCommitRequest += 1 }
    /// Ask the on-screen Builder to drop its draft (Discard) — driven by the unsaved-changes prompt.
    func requestBuilderDiscard() { builderDiscardRequest += 1 }

    // MARK: - Inventory editing

    func setLabel(_ label: String, for signature: InputSignature, device key: String) {
        guard controlsByDevice[key]?[signature] != nil else { return }
        controlsByDevice[key]?[signature]?.label = label
        scheduleSave()
    }

    func setType(_ type: ControlType, for signature: InputSignature, device key: String) {
        guard controlsByDevice[key]?[signature] != nil else { return }
        controlsByDevice[key]?[signature]?.type = type
        controlsByDevice[key]?[signature]?.typeLocked = true
        scheduleSave()
    }

    /// Wipe a device's controls *and* scenes and drop it back into discovery from scratch.
    func clearInventory(device key: String) {
        controlsByDevice[key] = [:]
        scenesByDevice[key] = nil
        activeSceneByDevice[key] = nil
        layoutByDevice[key] = nil
        discoveringDeviceKey = key
        rebuildMappingCache()
        scheduleSave()
    }

    /// Controls for a device, in the user's chosen order. `order` is the drag-reorder position
    /// (grid/list); ties fall back to kind then number so a freshly-migrated inventory (every
    /// control still `order == 0`) keeps its old stable arrangement until the user drags something.
    func controls(for key: String?) -> [Control] {
        guard let key, let dict = controlsByDevice[key] else { return [] }
        return dict.values.sorted {
            if $0.order != $1.order { return $0.order < $1.order }
            if $0.signature.kind != $1.signature.kind {
                return $0.signature.kind.rawValue < $1.signature.kind.rawValue
            }
            return $0.signature.number < $1.signature.number
        }
    }

    /// Apply a new control order (grid drag-and-drop, or list `.onMove`). The view passes the
    /// full ordered signature list; we renumber each control's persisted `order` densely.
    func reorderControls(_ order: [InputSignature], device key: String) {
        guard controlsByDevice[key] != nil else { return }
        var next = 0
        for signature in order where controlsByDevice[key]?[signature] != nil {
            controlsByDevice[key]?[signature]?.order = next
            next += 1
        }
        scheduleSave()
    }

    // MARK: - Scenes

    func scenes(for key: String?) -> [MappingScene] {
        guard let key else { return [] }
        return scenesByDevice[key] ?? []
    }

    func activeSceneID(for key: String) -> UUID? { activeSceneByDevice[key] }

    func activeScene(for key: String) -> MappingScene? {
        guard let id = activeSceneByDevice[key] else { return nil }
        return scenesByDevice[key]?.first { $0.id == id }
    }

    func setActiveScene(_ id: UUID, device key: String) {
        guard scenesByDevice[key]?.contains(where: { $0.id == id }) == true else { return }
        activeSceneByDevice[key] = id
        rebuildMappingCache()
        scheduleSave()
    }

    /// Add a new (empty) scene and switch to it. Returns its id.
    @discardableResult
    func addScene(device key: String, name: String? = nil) -> UUID {
        var list = scenesByDevice[key] ?? []
        let scene = MappingScene(name: name ?? "Scene \(list.count + 1)")
        list.append(scene)
        scenesByDevice[key] = list
        activeSceneByDevice[key] = scene.id
        rebuildMappingCache()
        scheduleSave()
        return scene.id
    }

    func renameScene(_ id: UUID, to name: String, device key: String) {
        guard let idx = scenesByDevice[key]?.firstIndex(where: { $0.id == id }) else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        scenesByDevice[key]?[idx].name = trimmed
        scheduleSave()
    }

    /// Duplicate a scene (fresh ids) and switch to the copy. Returns the copy's id.
    @discardableResult
    func duplicateScene(_ id: UUID, device key: String) -> UUID? {
        guard let src = scenesByDevice[key]?.first(where: { $0.id == id }) else { return nil }
        var copy = src
        copy.id = UUID()
        copy.name = "\(src.name) copy"
        copy.mappings = src.mappings.map { var m = $0; m.id = UUID(); return m }
        scenesByDevice[key]?.append(copy)
        activeSceneByDevice[key] = copy.id
        rebuildMappingCache()
        scheduleSave()
        return copy.id
    }

    /// Delete a scene. Never deletes the last remaining scene.
    func deleteScene(_ id: UUID, device key: String) {
        guard let list = scenesByDevice[key], list.count > 1,
              let idx = list.firstIndex(where: { $0.id == id }) else { return }
        scenesByDevice[key]?.remove(at: idx)
        if activeSceneByDevice[key] == id {
            activeSceneByDevice[key] = scenesByDevice[key]?.first?.id
        }
        rebuildMappingCache()
        scheduleSave()
    }

    /// Ensure a device has at least one scene, active. Called when its first control appears.
    private func ensureScene(device key: String) {
        if scenesByDevice[key]?.isEmpty ?? true {
            let scene = MappingScene(name: "Scene 1")
            scenesByDevice[key] = [scene]
            activeSceneByDevice[key] = scene.id
            rebuildMappingCache()
        } else if activeSceneByDevice[key] == nil {
            activeSceneByDevice[key] = scenesByDevice[key]?.first?.id
            rebuildMappingCache()
        }
    }

    // MARK: - Mappings (scoped to each device's active scene)

    func mapping(for signature: InputSignature) -> Mapping? {
        activeMappingCache[signature.deviceKey]?[signature]
    }

    func setMapping(_ mapping: Mapping) {
        let key = mapping.signature.deviceKey
        ensureScene(device: key)
        guard let sceneID = activeSceneByDevice[key],
              let sceneIdx = scenesByDevice[key]?.firstIndex(where: { $0.id == sceneID })
        else { return }
        if let i = scenesByDevice[key]![sceneIdx].mappings
            .firstIndex(where: { $0.signature == mapping.signature }) {
            scenesByDevice[key]![sceneIdx].mappings[i] = mapping
        } else {
            scenesByDevice[key]![sceneIdx].mappings.append(mapping)
        }
        rebuildMappingCache()
        scheduleSave()
    }

    func removeMapping(for signature: InputSignature) {
        let key = signature.deviceKey
        guard let sceneID = activeSceneByDevice[key],
              let sceneIdx = scenesByDevice[key]?.firstIndex(where: { $0.id == sceneID })
        else { return }
        scenesByDevice[key]![sceneIdx].mappings.removeAll { $0.signature == signature }
        rebuildMappingCache()
        scheduleSave()
    }

    private func rebuildMappingCache() {
        var cache: [String: [InputSignature: Mapping]] = [:]
        for (key, scenes) in scenesByDevice {
            guard let activeID = activeSceneByDevice[key],
                  let scene = scenes.first(where: { $0.id == activeID }) else { continue }
            cache[key] = scene.mappingsBySignature
        }
        activeMappingCache = cache
        syncAllLEDs()   // reflect the new active-scene mappings on the board (no-op until wired)
    }

    // MARK: - Board layout

    func layout(for key: String?) -> ControllerLayout {
        guard let key else { return ControllerLayout() }
        return layoutByDevice[key] ?? ControllerLayout()
    }

    /// Replace a device's placed widgets wholesale — the commit path for the builder's
    /// edit-mode draft buffer. Preserves any non-widget layout fields.
    func setLayout(widgets: [LayoutWidget], device key: String) {
        var layout = layoutByDevice[key] ?? ControllerLayout()
        layout.widgets = widgets
        layoutByDevice[key] = layout
        scheduleSave()
    }

    // MARK: - Builder scroll position (session-scoped)

    /// The Builder grid's saved center point per device (grid-local content px at the viewport
    /// center). Runtime-only and never persisted, so the grid re-centers at the next app launch,
    /// but a position the user scrolled to survives view-mode / device switches within a session.
    @ObservationIgnored private var builderScrollCenterByDevice: [String: CGPoint] = [:]

    func builderScrollCenter(for key: String) -> CGPoint? { builderScrollCenterByDevice[key] }

    func setBuilderScrollCenter(_ point: CGPoint, for key: String) {
        builderScrollCenterByDevice[key] = point
    }

    // MARK: - LED feedback

    /// LED feedback is on unless the user turned it off for this device.
    func ledEnabled(_ key: String) -> Bool { ledEnabledByDevice[key] ?? true }

    /// Toggle LED feedback for a device: light the mapped controls, or turn them all off.
    func setLEDFeedback(_ on: Bool, device key: String) {
        ledEnabledByDevice[key] = on
        if on { syncLEDs(device: key) } else { allLEDsOff(device: key) }
    }

    func syncAllLEDs() {
        for key in controlsByDevice.keys { syncLEDs(device: key) }
    }

    /// Idle LED state is all-off; a press is shown by a brief flash (`flashLED`). So syncing
    /// just clears every note LED back to the idle (dark) state.
    func syncLEDs(device key: String) {
        allLEDsOff(device: key)
    }

    /// Turn off every note LED we know about on a device.
    func allLEDsOff(device key: String) {
        guard let output, let controls = controlsByDevice[key] else { return }
        for signature in controls.keys {
            if let bytes = MIDIEncoder.led(for: signature, velocity: 0) {
                output.send(bytes, toDeviceKey: key)
            }
        }
    }

    /// Briefly light a pressed control's LED to acknowledge the tap, then let it go dark.
    private func flashLED(_ signature: InputSignature, device key: String) {
        guard let output, ledEnabled(key),
              let onBytes = MIDIEncoder.led(for: signature, velocity: Self.ledOnColor) else { return }
        output.send(onBytes, toDeviceKey: key)
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard let self else { return }
            if let offBytes = MIDIEncoder.led(for: signature, velocity: 0) {
                self.output?.send(offBytes, toDeviceKey: key)
            }
        }
    }

    // MARK: - Persistence

    private func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard let self, !Task.isCancelled else { return }
            self.saveNow()
        }
    }

    private func saveNow() {
        var profiles: [String: DeviceProfile] = [:]
        let keys = Set(controlsByDevice.keys)
            .union(scenesByDevice.keys)
            .union(layoutByDevice.keys)
            .union(pinnedKeys)
        for key in keys {
            let controls = controlsByDevice[key] ?? [:]
            let scenes = scenesByDevice[key] ?? []
            let layout = layoutByDevice[key] ?? ControllerLayout()
            // Nothing worth persisting: no controls, no bindings, no canvas widgets — and no reason
            // to remember its identity (not pinned by a rename or a prior load).
            let empty = controls.isEmpty && scenes.allSatisfy({ $0.mappings.isEmpty }) && layout.widgets.isEmpty
            if empty && !pinnedKeys.contains(key) { continue }
            profiles[key] = DeviceProfile(
                deviceKey: key,
                deviceName: knownDeviceNames[key] ?? key,
                displayName: displayName(for: key),
                controls: Array(controls.values),
                scenes: scenes,
                activeSceneID: activeSceneByDevice[key],
                layout: layout,
                lastUniqueID: uniqueIDByDevice[key],
                firstConnected: firstConnectedByDevice[key],
                owner: ownerByDevice[key] ?? "",
                notes: notesByDevice[key] ?? "")
        }
        store.save(profiles)
    }
}
