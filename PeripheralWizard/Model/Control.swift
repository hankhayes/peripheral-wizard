import Foundation

/// Inferred (or user-set) kind of a physical control. MIDI doesn't advertise this,
/// so we infer it from what values we observe, and let the user override.
enum ControlType: String, Codable, CaseIterable, Identifiable, Sendable {
    case unknown
    case button
    case toggle
    case slider
    case knob
    case jog
    case pad

    var id: String { rawValue }

    var label: String {
        switch self {
        case .unknown: return "Unknown"
        case .button:  return "Button"
        case .toggle:  return "Toggle"
        case .slider:  return "Slider"
        case .knob:    return "Knob"
        case .jog:     return "Jog Wheel"
        case .pad:     return "Pad"
        }
    }

    var symbol: String {
        switch self {
        case .unknown: return "questionmark.circle"
        case .button:  return "circle.circle"
        case .toggle:  return "switch.2"
        case .slider:  return "slider.horizontal.3"
        case .knob:    return "dial.medium"
        case .jog:     return "arrow.triangle.2.circlepath"
        case .pad:     return "square.grid.2x2.fill"
        }
    }
}

/// One entry in a device's input inventory. Persisted fields describe the control
/// (identity, label, inferred type, learning stats); runtime fields track live state
/// and are not written to disk.
struct Control: Identifiable, Codable {
    let signature: InputSignature
    var label: String
    var type: ControlType = .unknown
    var typeLocked: Bool = false          // user set the type; stop auto-inferring
    var order: Int = 0                    // user-defined display order (grid/list drag-reorder)

    // Learning stats (persisted so inference survives relaunch).
    var sawIntermediate: Bool = false     // a value strictly between 0 and 127
    var velocityVaried: Bool = false      // a note velocity strictly between 0 and 127

    // Relative-encoder (jog) evidence, persisted alongside the other learning stats. A jog
    // reports rotation as small signed deltas around the two's-complement wrap point, so it
    // only ever sends values just above 0 or just below 128 — and never a resting 0 or a
    // mid-range position, which is what tells it apart from an absolute fader or knob.
    var relativeForwardTicks: Int = 0     // values in 1...8   (clockwise deltas), capped
    var relativeReverseTicks: Int = 0     // values in 120...127 (anticlockwise deltas), capped
    var sawAbsoluteValue: Bool = false    // saw 0 or a mid-range value — rules a jog out

    // Runtime only (excluded from Codable).
    var lastValue: Int = 0
    var lastActuated: Date = .distantPast
    var actuationCount: Int = 0
    /// Accumulated jog rotation in ticks, signed. Deliberately runtime-only: it's a virtual
    /// position with no hardware counterpart to resync against, so it starts at 0 each launch.
    var jogTicks: Int = 0
    /// The most recent jog tick delta — direction of travel, for the live readouts.
    var lastJogDelta: Int = 0

    var id: InputSignature { signature }

    /// How many ticks in *each* direction establish a relative encoder. Two is enough: an
    /// absolute control can't reach both ends of the range without passing through the middle,
    /// which sets `sawAbsoluteValue` and disqualifies it outright.
    static let relativeTickEvidenceNeeded = 2

    /// Ticks in one full revolution of a jog platter — 720 (0.5° per tick), measured on the
    /// DJControl Inpulse 500. Used to turn accumulated ticks into an on-screen angle.
    static let jogTicksPerRevolution = 720.0

    enum CodingKeys: String, CodingKey {
        case signature, label, type, typeLocked, order, sawIntermediate, velocityVaried
        case relativeForwardTicks, relativeReverseTicks, sawAbsoluteValue
    }

    init(signature: InputSignature, label: String, type: ControlType = .unknown) {
        self.signature = signature
        self.label = label
        self.type = type
    }

    // Tolerant decode, for the same reason `DeviceProfile` has one: the synthesized decoder
    // throws `keyNotFound` on a missing key even when the property has a default, and
    // `ProfileStore.load` turns any throw into an empty dictionary — so one unknown key in an
    // older `profiles.json` would silently wipe every device's inventory, mappings and layout.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        signature = try c.decode(InputSignature.self, forKey: .signature)
        label = try c.decode(String.self, forKey: .label)
        type = try c.decodeIfPresent(ControlType.self, forKey: .type) ?? .unknown
        typeLocked = try c.decodeIfPresent(Bool.self, forKey: .typeLocked) ?? false
        order = try c.decodeIfPresent(Int.self, forKey: .order) ?? 0
        sawIntermediate = try c.decodeIfPresent(Bool.self, forKey: .sawIntermediate) ?? false
        velocityVaried = try c.decodeIfPresent(Bool.self, forKey: .velocityVaried) ?? false
        relativeForwardTicks = try c.decodeIfPresent(Int.self, forKey: .relativeForwardTicks) ?? 0
        relativeReverseTicks = try c.decodeIfPresent(Int.self, forKey: .relativeReverseTicks) ?? 0
        sawAbsoluteValue = try c.decodeIfPresent(Bool.self, forKey: .sawAbsoluteValue) ?? false
    }

    /// Fold a fresh event into this control: update live state and re-infer the type
    /// (unless the user has locked it).
    mutating func observe(_ event: MIDIEvent) {
        lastValue = event.value
        lastActuated = Date()
        actuationCount += 1

        switch event.kind {
        case .controlChange:
            if event.value > 0 && event.value < 127 { sawIntermediate = true }
            noteRelativeEvidence(event.value)
        case .pitchBend, .aftertouch, .polyAftertouch:
            if event.value > 0 && event.value < 127 { sawIntermediate = true }
        case .noteOn, .noteOff:
            if event.value > 0 && event.value < 127 { velocityVaried = true }
        case .programChange:
            break
        }

        if !typeLocked {
            type = inferredType
        }

        // A jog reports rotation, not position, so its raw value is a delta. Fold it into a
        // running virtual position — that's the only thing the UI can meaningfully render.
        // `&+=` because a long session accumulates without bound and must not trap.
        //
        // Accumulate for a jog *candidate* too, not just a confirmed one: detection needs a few
        // ticks in each direction, and waiting for it would silently discard the opening of the
        // very first turn and park the platter at an offset. A control the user has locked to
        // some other type is excluded — they've said to treat it as absolute — and one already
        // ruled out by an absolute value stops accumulating.
        if event.kind == .controlChange, type == .jog || (!typeLocked && !sawAbsoluteValue) {
            lastJogDelta = Control.relativeTickDelta(event.value)
            jogTicks &+= lastJogDelta
        }
    }

    /// Fold one Control Change value into the relative-encoder evidence. Counters are capped at
    /// the detection threshold so they stay small on disk and can't drift over a long session.
    private mutating func noteRelativeEvidence(_ value: Int) {
        switch value {
        case 1...8:
            relativeForwardTicks = min(relativeForwardTicks + 1, Control.relativeTickEvidenceNeeded)
        case 120...127:
            relativeReverseTicks = min(relativeReverseTicks + 1, Control.relativeTickEvidenceNeeded)
        default:
            // 0 (a resting rail) or anything mid-range — only an absolute control reports these.
            sawAbsoluteValue = true
        }
    }

    /// Decode a relative-encoder Control Change value into a signed tick delta (two's complement:
    /// 1…63 forward, 127…65 back). The DJControl Inpulse 500's platters send a fixed ±1 per
    /// message at 720 ticks per revolution — speed is carried by the message *rate*, never the
    /// value — but the same encoding covers encoders that send larger steps.
    static func relativeTickDelta(_ value: Int) -> Int {
        value < 64 ? value : value - 128
    }

    /// True once this control has shown the relative-encoder signature: deltas in both directions
    /// and never an absolute value. An absolute fader or knob can't produce this — reaching both
    /// ends of the range means passing through the middle, which sets `sawAbsoluteValue`.
    var looksRelative: Bool {
        signature.kind == .controlChange
            && !sawAbsoluteValue
            && relativeForwardTicks >= Control.relativeTickEvidenceNeeded
            && relativeReverseTicks >= Control.relativeTickEvidenceNeeded
    }

    /// Best-guess type from what we've seen. An absolute slider vs a knob, and button vs toggle,
    /// can't be told apart from MIDI alone, so we pick the common default and let the user fix it.
    /// A *jog* is the exception: a relative encoder's value pattern is unmistakable (see
    /// `looksRelative`), so it's detected rather than guessed.
    var inferredType: ControlType {
        switch signature.kind {
        case .controlChange:
            if looksRelative { return .jog }
            return sawIntermediate ? .slider : .button
        case .noteOn, .noteOff:
            return velocityVaried ? .pad : .button
        case .pitchBend, .aftertouch, .polyAftertouch:
            return .slider
        case .programChange:
            return .button
        }
    }
}
