import Foundation

/// How a control's actuations drive its action.
enum Behavior: String, Codable, CaseIterable, Identifiable, Sendable {
    case trigger      // fire once on press (value 0 → >0)
    case momentary    // active while held
    case toggle       // flip state on each press
    case continuous   // value tracks the action (slider → volume)

    var id: String { rawValue }

    var label: String {
        switch self {
        case .trigger:    return "Trigger"
        case .momentary:  return "Momentary"
        case .toggle:     return "Toggle"
        case .continuous: return "Continuous"
        }
    }
}

/// Maps a raw MIDI value (0–127) onto a target's output range, with optional inversion.
struct Transform: Codable, Hashable, Sendable {
    var outMin: Double
    var outMax: Double
    var invert: Bool = false

    func apply(_ value: Int) -> Double {
        let fraction = max(0, min(1, Double(value) / 127.0))
        let adjusted = invert ? (1 - fraction) : fraction
        return outMin + adjusted * (outMax - outMin)
    }
}

/// A binding from a discovered control to a target action.
struct Mapping: Identifiable, Codable, Hashable {
    var id: UUID = UUID()
    var signature: InputSignature
    var targetID: String
    var actionID: String
    var behavior: Behavior
    var transform: Transform?
    var params: [String: String] = [:]
}

extension Mapping {
    /// Human-readable summary, e.g. "Spotify ▸ Volume".
    var summary: String {
        let target = TargetCatalog.target(targetID)?.displayName ?? targetID
        let action = TargetCatalog.action(target: targetID, action: actionID)?.title ?? actionID
        return "\(target) ▸ \(action)"
    }
}
