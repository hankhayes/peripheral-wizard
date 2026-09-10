import CoreMIDI

/// Pure decoding of a CoreMIDI `MIDIEventList` (UMP, protocol 1.0) into `MIDIEvent`s.
/// No shared state and no dependencies beyond the value types — safe to call directly
/// from the MIDI thread, and trivial to exercise in isolation.
enum MIDIDecoder {

    static func parseEventList(
        _ listPtr: UnsafePointer<MIDIEventList>, source: SourceToken) -> [MIDIEvent] {
        var events: [MIDIEvent] = []
        let numPackets = Int(listPtr.pointee.numPackets)
        guard numPackets > 0,
              let packetOffset = MemoryLayout<MIDIEventList>.offset(of: \.packet)
        else { return events }

        var packet = UnsafeRawPointer(listPtr)
            .advanced(by: packetOffset)
            .assumingMemoryBound(to: MIDIEventPacket.self)

        for _ in 0..<numPackets {
            let pkt = packet.pointee
            let wordCount = Int(pkt.wordCount)
            withUnsafeBytes(of: pkt.words) { raw in
                let words = raw.baseAddress!.assumingMemoryBound(to: UInt32.self)
                var i = 0
                while i < wordCount {
                    let word = words[i]
                    let messageType = (word >> 28) & 0xF
                    if messageType == 0x2,  // MIDI 1.0 channel voice
                       let event = decodeMIDI1(word, source: source, timeStamp: pkt.timeStamp) {
                        events.append(event)
                    }
                    i += umpWordCount(messageType)
                }
            }
            packet = UnsafePointer(MIDIEventPacketNext(packet))
        }
        return events
    }

    /// UMP message length in 32-bit words, by message-type nibble.
    private static func umpWordCount(_ messageType: UInt32) -> Int {
        switch messageType {
        case 0x0, 0x1, 0x2: return 1
        case 0x3, 0x4:      return 2
        case 0x5:           return 4
        default:            return 1
        }
    }

    private static func decodeMIDI1(
        _ word: UInt32, source: SourceToken, timeStamp: MIDITimeStamp) -> MIDIEvent? {
        let status = UInt8((word >> 16) & 0xFF)
        let data1 = Int((word >> 8) & 0x7F)
        let data2 = Int(word & 0x7F)
        let channel = Int(status & 0x0F)

        let kind: MIDIKind
        var number = 0
        var value = 0
        switch status & 0xF0 {
        case 0x80: kind = .noteOn;         number = data1; value = 0        // note off
        case 0x90: kind = .noteOn;         number = data1; value = data2    // vel 0 == off
        case 0xA0: kind = .polyAftertouch; number = data1; value = data2
        case 0xB0: kind = .controlChange;  number = data1; value = data2
        case 0xC0: kind = .programChange;  number = data1; value = 0
        case 0xD0: kind = .aftertouch;     number = 0;     value = data1
        case 0xE0:
            kind = .pitchBend
            value = ((data2 << 7) | data1) >> 7    // 14-bit → 0–127
        default:
            return nil                              // system / real-time — ignore
        }

        return MIDIEvent(
            deviceKey: source.key, deviceName: source.name, channel: channel,
            kind: kind, number: number, value: value, timeStamp: timeStamp)
    }
}
