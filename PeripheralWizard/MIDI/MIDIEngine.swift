import CoreMIDI
import Foundation

/// Sink for outbound MIDI (LED feedback). `AppModel` decides *what* to light and sends the
/// bytes through this; `MIDIEngine` implements it against the real destination endpoints.
@MainActor
protocol MIDIOutput: AnyObject {
    func send(_ bytes: [UInt8], toDeviceKey key: String)
}

/// Owns the CoreMIDI client + input port, connects every source, hands the incoming
/// `MIDIEventList` to `MIDIDecoder`, and publishes the results into `AppModel` on the
/// main actor. Reacts to hot-plug via the notify block. Also owns an output port for
/// driving LEDs back to each board's destination endpoint.
final class MIDIEngine: @unchecked Sendable {
    private let model: AppModel
    private var client = MIDIClientRef()
    private var inputPort = MIDIPortRef()
    private var outputPort = MIDIPortRef()

    // Connected-source bookkeeping. Only mutated on the main actor (in `rescan`).
    private var tokens: [MIDIUniqueID: SourceToken] = [:]
    // Destination endpoints we can send to, keyed by device name. Mutated only in `rescan`.
    private var destinations: [String: MIDIEndpointRef] = [:]

    init(model: AppModel) {
        self.model = model
    }

    deinit {
        if inputPort != 0 { MIDIPortDispose(inputPort) }
        if outputPort != 0 { MIDIPortDispose(outputPort) }
        if client != 0 { MIDIClientDispose(client) }
    }

    @MainActor
    func start() {
        // Hot-plug: CoreMIDI posts setup changes off the main thread; hop to main.
        let notifyBlock: MIDINotifyBlock = { [weak self] notification in
            let id = notification.pointee.messageID
            guard id == .msgSetupChanged || id == .msgObjectAdded || id == .msgObjectRemoved
            else { return }
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.rescan() } }
        }

        var newClient = MIDIClientRef()
        let clientStatus = MIDIClientCreateWithBlock(
            "PeripheralWizard" as CFString, &newClient, notifyBlock)
        guard clientStatus == noErr else {
            NSLog("MIDIClientCreateWithBlock failed: \(clientStatus)")
            return
        }
        client = newClient

        // The receive block runs on the high-priority MIDI thread. It only captures
        // `model` (a Sendable @MainActor reference); decoding is a pure static func.
        let model = self.model
        let receiveBlock: MIDIReceiveBlock = { listPtr, srcConnRefCon in
            guard let refCon = srcConnRefCon else { return }
            let token = Unmanaged<SourceToken>.fromOpaque(refCon).takeUnretainedValue()
            let events = MIDIDecoder.parseEventList(listPtr, source: token)
            guard !events.isEmpty else { return }
            DispatchQueue.main.async { MainActor.assumeIsolated { model.ingest(events) } }
        }

        var newPort = MIDIPortRef()
        let portStatus = MIDIInputPortCreateWithProtocol(
            client, "Input" as CFString, ._1_0, &newPort, receiveBlock)
        guard portStatus == noErr else {
            NSLog("MIDIInputPortCreateWithProtocol failed: \(portStatus)")
            return
        }
        inputPort = newPort

        // Output port for LED feedback. Non-fatal if it fails — input still works.
        var outPort = MIDIPortRef()
        let outStatus = MIDIOutputPortCreate(client, "Output" as CFString, &outPort)
        if outStatus == noErr {
            outputPort = outPort
        } else {
            NSLog("MIDIOutputPortCreate failed: \(outStatus)")
        }
        model.output = self

        rescan()
    }

    /// Send raw MIDI bytes to a device's destination endpoint (by stable name). No-op if we
    /// have no output port or no destination for that device.
    @MainActor
    func send(_ bytes: [UInt8], toDeviceKey key: String) {
        guard outputPort != 0, !bytes.isEmpty, let dest = destinations[key] else { return }
        var packetList = MIDIPacketList()
        let packet = MIDIPacketListInit(&packetList)
        var mutable = bytes
        _ = MIDIPacketListAdd(&packetList, 1024, packet, 0, mutable.count, &mutable)
        MIDISend(outputPort, dest, &packetList)
    }

    /// Connect any newly-appeared sources, drop vanished ones, refresh the device list.
    @MainActor
    func rescan() {
        let count = MIDIGetNumberOfSources()
        var present = Set<MIDIUniqueID>()
        var sources: [(endpoint: MIDIEndpointRef, uniqueID: MIDIUniqueID, name: String)] = []

        for index in 0..<count {
            let source = MIDIGetSource(index)
            guard source != 0 else { continue }

            let uid = intProperty(source, kMIDIPropertyUniqueID) ?? MIDIUniqueID(index)
            let name = stringProperty(source, kMIDIPropertyDisplayName)
                ?? stringProperty(source, kMIDIPropertyName)
                ?? "MIDI Source \(index)"

            present.insert(uid)
            sources.append((source, uid, name))
        }

        // Resolve each source to a stable per-unit controller key (so two identical boards get
        // separate inventories/mappings) and its user-facing name.
        let keysByUID = model.resolveDeviceKeys(sources.map { (uniqueID: $0.uniqueID, name: $0.name) })

        var deviceList: [MIDIDevice] = []
        for src in sources {
            let key = keysByUID[src.uniqueID] ?? src.name
            deviceList.append(MIDIDevice(id: src.uniqueID, key: key, name: model.displayName(for: key)))

            if tokens[src.uniqueID] == nil {
                // The token carries the resolved controller key (its `name` stays the raw model name,
                // used for auto-naming/logging). Strong ref lives in `tokens`; refCon is unretained.
                let token = SourceToken(key: key, name: src.name, uniqueID: src.uniqueID)
                let refCon = Unmanaged.passUnretained(token).toOpaque()
                let status = MIDIPortConnectSource(inputPort, src.endpoint, refCon)
                if status == noErr {
                    tokens[src.uniqueID] = token
                } else {
                    NSLog("MIDIPortConnectSource(\(src.name)) failed: \(status)")
                }
            }
        }

        // Forget sources that went away (endpoint is already gone; drop the token).
        for uid in Set(tokens.keys).subtracting(present) {
            tokens.removeValue(forKey: uid)
        }

        // Destination endpoints for LED output. CoreMIDI keys these by name, so map each present
        // source's controller key to a same-named destination. (Two identical units share a name, so
        // their LED output still collides on one endpoint — per-unit LED pairing is a later step.)
        var destByName: [String: MIDIEndpointRef] = [:]
        for index in 0..<MIDIGetNumberOfDestinations() {
            let dst = MIDIGetDestination(index)
            guard dst != 0 else { continue }
            let name = stringProperty(dst, kMIDIPropertyDisplayName)
                ?? stringProperty(dst, kMIDIPropertyName)
                ?? "MIDI Destination \(index)"
            destByName[name] = dst
        }
        var dests: [String: MIDIEndpointRef] = [:]
        for src in sources {
            let key = keysByUID[src.uniqueID] ?? src.name
            if let dst = destByName[src.name] { dests[key] = dst }
        }
        destinations = dests

        model.devices = deviceList.sorted { $0.name < $1.name }
        // Light up whatever's mapped now that destinations + devices are current.
        model.syncAllLEDs()
    }
}

extension MIDIEngine: MIDIOutput {}

// MARK: - CoreMIDI property helpers

private func stringProperty(_ object: MIDIObjectRef, _ property: CFString) -> String? {
    var value: Unmanaged<CFString>?
    guard MIDIObjectGetStringProperty(object, property, &value) == noErr,
          let cf = value?.takeRetainedValue() else { return nil }
    return cf as String
}

private func intProperty(_ object: MIDIObjectRef, _ property: CFString) -> MIDIUniqueID? {
    var value: Int32 = 0
    guard MIDIObjectGetIntegerProperty(object, property, &value) == noErr else { return nil }
    return value
}
