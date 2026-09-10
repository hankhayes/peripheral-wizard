import Foundation

/// A named set of mappings that belongs to a device profile. A device can hold several
/// scenes; exactly one is active at a time, and the active scene's mappings are what the
/// board fires. Switching scenes re-purposes the same physical controls (e.g. a "Music"
/// scene vs a "Lights" scene on the same pads).
///
/// Named `MappingScene` to avoid colliding with SwiftUI's `Scene` protocol — this type
/// lives only in the model layer. Mappings are stored as an array (directly `Codable`);
/// `AppModel` builds a signature-keyed lookup for routing.
struct MappingScene: Identifiable, Codable, Hashable {
    var id: UUID = UUID()
    var name: String
    var mappings: [Mapping] = []

    /// Signature-keyed view of this scene's mappings, for O(1) routing lookups.
    var mappingsBySignature: [InputSignature: Mapping] {
        Dictionary(mappings.map { ($0.signature, $0) }, uniquingKeysWith: { _, last in last })
    }
}
