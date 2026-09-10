import Foundation

/// One widget placed on the controller-replica canvas. Pure layout data plus an optional
/// binding (by `InputSignature`) to a discovered control, so a placed knob/slider/pad can
/// mirror that control's live value and its mapping in the active scene.
///
/// The canvas draws widgets on a fixed cell grid: `col`/`row` are the top-left cell, and
/// `width`/`height` are the size in cells. A knob is 1×1 or 2×2; a pad is 1×1; a slider runs
/// `orientation` for `width`/`height` cells along its long axis; a jogwheel is a platter, so it
/// stays square and resizes 2×2 through 6×6.
struct LayoutWidget: Identifiable, Codable, Hashable {
    enum Shape: String, Codable, Hashable, CaseIterable, Identifiable, Sendable {
        case knob, slider, pad, jogwheel
        var id: String { rawValue }

        /// The `ControlType` this shape implies — used to seed a freshly-bound control's type.
        var controlType: ControlType {
            switch self {
            case .knob:     return .knob
            case .slider:   return .slider
            case .pad:      return .pad
            case .jogwheel: return .jog
            }
        }

        /// For shapes drawn as a resizable square, the side lengths the user may pick, in cells.
        /// Nil for shapes with a fixed or single-axis footprint (knob, pad, slider).
        var squareSideRange: ClosedRange<Int>? {
            switch self {
            case .jogwheel:              return 2...6
            case .knob, .slider, .pad:   return nil
            }
        }

        /// Clamp a requested square side into this shape's allowed range. A no-op for shapes
        /// that aren't resizable squares, so callers don't have to special-case them.
        func clampedSide(_ requested: Int) -> Int {
            guard let range = squareSideRange else { return requested }
            return min(max(requested, range.lowerBound), range.upperBound)
        }
    }

    enum Orientation: String, Codable, Hashable, Sendable {
        case horizontal, vertical
    }

    var id: UUID = UUID()
    var shape: Shape
    var col: Int
    var row: Int
    var width: Int
    var height: Int
    var orientation: Orientation = .horizontal
    var signature: InputSignature? = nil
}

/// A device's canvas layout — the placed widgets. Lives on `DeviceProfile` (per physical board,
/// shared across scenes; scenes only change what each bound control is mapped to).
struct ControllerLayout: Codable, Hashable {
    var widgets: [LayoutWidget] = []
}

/// Pure grid-snap math, kept free of SwiftUI/CoreGraphics (plain `Double`s) so it compiles in
/// the offline swiftc harness. Maps a point in canvas coordinates to the cell it falls in.
func snapToCell(x: Double, y: Double, cellSize: Double) -> (col: Int, row: Int) {
    let col = Int((x / cellSize).rounded(.down))
    let row = Int((y / cellSize).rounded(.down))
    return (max(0, col), max(0, row))
}
