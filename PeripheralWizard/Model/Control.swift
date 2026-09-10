import Foundation

/// Inferred (or user-set) kind of a physical control. MIDI doesn't advertise this,
/// so we infer it from what values we observe, and let the user override.
enum ControlType: String, Codable, CaseIterable, Identifiable, Sendable {
    case unknown
    case button
    case toggle
    case slider
    case knob
    case pad

    var id: String { rawValue }

    var label: String {
        switch self {
        case .unknown: return "Unknown"
        case .button:  return "Button"
        case .toggle:  return "Toggle"
        case .slider:  return "Slider"
        case .knob:    return "Knob"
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

    // Runtime only (excluded from Codable).
    var lastValue: Int = 0
    var lastActuated: Date = .distantPast
    var actuationCount: Int = 0

    var id: InputSignature { signature }

    enum CodingKeys: String, CodingKey {
        case signature, label, type, typeLocked, order, sawIntermediate, velocityVaried
    }

    init(signature: InputSignature, label: String, type: ControlType = .unknown) {
        self.signature = signature
        self.label = label
        self.type = type
    }

    /// Fold a fresh event into this control: update live state and re-infer the type
    /// (unless the user has locked it).
    mutating func observe(_ event: MIDIEvent) {
        lastValue = event.value
        lastActuated = Date()
        actuationCount += 1

        switch event.kind {
        case .controlChange, .pitchBend, .aftertouch, .polyAftertouch:
            if event.value > 0 && event.value < 127 { sawIntermediate = true }
        case .noteOn, .noteOff:
            if event.value > 0 && event.value < 127 { velocityVaried = true }
        case .programChange:
            break
        }

        if !typeLocked {
            type = inferredType
        }
    }

    /// Best-guess type from what we've seen. Slider vs knob and button vs toggle can't
    /// be told apart from MIDI alone, so we pick the common default and let the user fix it.
    var inferredType: ControlType {
        switch signature.kind {
        case .controlChange:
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
