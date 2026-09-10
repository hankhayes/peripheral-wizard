import CoreMIDI
import Foundation

/// The kind of MIDI message, normalized to what this app cares about.
/// Note-off is folded into `.noteOn` with `value == 0` so a pad/button is one control.
enum MIDIKind: String, Codable, Hashable, Sendable {
    case noteOn
    case noteOff
    case controlChange
    case programChange
    case pitchBend
    case aftertouch
    case polyAftertouch
}

/// A single decoded MIDI event. Value type, `Sendable` — safe to hand across threads.
struct MIDIEvent: Sendable {
    let deviceKey: String      // stable name/model, survives reconnects
    let deviceName: String
    let channel: Int           // 0–15
    let kind: MIDIKind
    let number: Int            // note / controller / program number
    let value: Int             // 0–127
    let timeStamp: MIDITimeStamp
}

/// The stable identity of a control — ignores `value`, so all actuations of the
/// same physical control collapse to one key. This is the mapping key.
struct InputSignature: Hashable, Codable, Sendable {
    let deviceKey: String
    let channel: Int
    let kind: MIDIKind
    let number: Int
}

extension MIDIEvent {
    var signature: InputSignature {
        InputSignature(deviceKey: deviceKey, channel: channel, kind: kind, number: number)
    }

    var debugLine: String {
        "\(deviceName)  ch\(channel + 1)  \(kind.rawValue) #\(number) = \(value)"
    }
}

extension InputSignature {
    var shortLabel: String {
        switch kind {
        case .controlChange:  return "CC \(number)"
        case .noteOn, .noteOff: return "Note \(number)"
        case .programChange:  return "PC \(number)"
        case .pitchBend:      return "Pitch Bend"
        case .aftertouch:     return "Aftertouch"
        case .polyAftertouch: return "Poly AT \(number)"
        }
    }
}

/// Immutable per-source identity handed to the receive block via `connRefCon`.
final class SourceToken: Sendable {
    let key: String
    let name: String
    let uniqueID: MIDIUniqueID
    init(key: String, name: String, uniqueID: MIDIUniqueID) {
        self.key = key
        self.name = name
        self.uniqueID = uniqueID
    }
}
