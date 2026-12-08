//
//  ExclusiveReadings.swift
//  Nativerate
//

import Foundation

/// The track readings only Exclusive Mode produces (samples off the bit grid, near the grid, Music's
/// Sound Check line). They stay in RendererOutput after the engine stops, so a reader that wants the
/// Standard Mode state must not use them unless a DAC is held.
struct ExclusiveReadings<Line> {
    let offGrid: Bool
    let nearGrid: Int
    let soundCheck: Line?

    init(dacHeld: Bool, offGrid: Bool, nearGrid: Int, soundCheck: Line?) {
        self.offGrid = dacHeld && offGrid
        self.nearGrid = dacHeld ? nearGrid : 0
        self.soundCheck = dacHeld ? soundCheck : nil
    }
}
