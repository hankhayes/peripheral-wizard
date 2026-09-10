import Foundation

/// Encodes outbound MIDI 1.0 messages — the mirror of `MIDIDecoder`. Pure and testable.
///
/// Used for **LED feedback**: on this class of controller a control's LED is addressed by the
/// same note the control emits, so we echo the control's own signature back to the board's
/// destination as a Note On. Velocity 0 turns the LED off; higher velocities select
/// color/brightness on RGB pads.
enum MIDIEncoder {
    /// A 3-byte MIDI 1.0 Note On. `velocity == 0` is the conventional Note Off (LED off).
    static func noteOn(channel: Int, number: Int, velocity: Int) -> [UInt8] {
        [0x90 | UInt8(channel & 0x0F),
         UInt8(number & 0x7F),
         UInt8(max(0, min(127, velocity)))]
    }

    /// A 3-byte MIDI 1.0 Control Change.
    static func controlChange(channel: Int, number: Int, value: Int) -> [UInt8] {
        [0xB0 | UInt8(channel & 0x0F),
         UInt8(number & 0x7F),
         UInt8(max(0, min(127, value)))]
    }

    /// The LED message for a control: echoes its own signature back as a Note On.
    /// Returns nil for controls with no note address (CC faders/knobs — no LED to drive here).
    static func led(for signature: InputSignature, velocity: Int) -> [UInt8]? {
        switch signature.kind {
        case .noteOn, .noteOff:
            return noteOn(channel: signature.channel, number: signature.number, velocity: velocity)
        default:
            return nil
        }
    }
}
