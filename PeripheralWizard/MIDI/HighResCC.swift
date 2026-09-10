import Foundation

/// Collapses 14-bit high-resolution Control Change pairs down to a single control.
///
/// Per the MIDI 1.0 spec, CC numbers 0–31 (MSB, coarse byte) are paired with 32–63
/// (LSB, fine byte): controller *N*'s fine byte is controller *N+32*. Hardware with
/// 14-bit faders (e.g. the DJControl Inpulse 500's pitch faders) emits both messages
/// per move. Left alone, that surfaces as two controls — a smooth "CC N" and a jumpy
/// phantom "CC N+32", because the LSB cycles 0→127→0 rapidly as the true value climbs.
///
/// We keep the MSB and drop the LSB. The MSB already spans the full range at 7-bit
/// resolution, and folding the LSB back down to a 7-bit value is a no-op
/// (`((MSB << 7) | LSB) >> 7 == MSB`), so there is nothing to gain by keeping it — the
/// app's whole model is 0–127.
///
/// An LSB is only treated as paired when its MSB partner was seen recently on the same
/// device+channel, so a device that legitimately uses a CC in 32–63 as a standalone
/// control (and never sends the matching MSB) is left untouched.
struct HighResCCFilter {
    /// Events to actually ingest, plus the signatures of any LSB messages that were
    /// dropped as fine bytes — so the caller can prune phantom controls that a prior
    /// (pre-fix) session may already have discovered.
    struct Result {
        let events: [MIDIEvent]
        let suppressedLSBSignatures: [InputSignature]
    }

    /// How recently the MSB must have been seen for an LSB to count as its fine byte.
    /// 14-bit pairs always arrive within a couple of milliseconds; this is generous.
    static let pairingWindow: TimeInterval = 0.25

    private struct MSBKey: Hashable {
        let device: String
        let channel: Int
        let msb: Int
    }

    private var lastMSBSeen: [MSBKey: TimeInterval] = [:]

    mutating func filter(
        _ events: [MIDIEvent],
        now: TimeInterval = Date().timeIntervalSinceReferenceDate
    ) -> Result {
        var kept: [MIDIEvent] = []
        kept.reserveCapacity(events.count)
        var suppressed: [InputSignature] = []

        for event in events {
            guard event.kind == .controlChange else { kept.append(event); continue }
            let num = event.number

            if num < 32 {
                // Coarse byte — record that we've seen it, and pass it through.
                lastMSBSeen[MSBKey(device: event.deviceKey, channel: event.channel, msb: num)] = now
                kept.append(event)
            } else if num < 64 {
                // Potential fine byte for MSB (num - 32).
                let key = MSBKey(device: event.deviceKey, channel: event.channel, msb: num - 32)
                if let seen = lastMSBSeen[key], now - seen <= Self.pairingWindow {
                    suppressed.append(event.signature)   // paired LSB — drop it
                } else {
                    kept.append(event)                   // standalone CC — keep it
                }
            } else {
                kept.append(event)
            }
        }

        return Result(events: kept, suppressedLSBSignatures: suppressed)
    }
}
