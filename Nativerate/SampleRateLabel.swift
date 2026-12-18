//
//  SampleRateLabel.swift
//  Nativerate
//
//  Created by Vincent Neo on 23/6/25.
//

import SwiftUI

struct SampleRateLabel: View {
    @EnvironmentObject private var outputDevices: OutputDevices
    @ObservedObject private var renderer = RendererOutput.shared
    /// Menu bar "Rate" option: show "96k" instead of the full text. Visual only; the spoken label stays full.
    var shortRate = false

    private var text: String {
        let base = baseText
        let fromRate = renderer.dacName != nil ? renderer.resampledFromRate : outputDevices.resampledFromRate
        guard let from = fromRate, outputDevices.currentSampleRate != nil else { return base }
        return base + String(format: " (resampled from %g kHz)", from / 1000)
    }

    private var baseText: String {
        guard let currentSampleRate = outputDevices.currentSampleRate else { return "Unknown" }
        // Exclusive Mode: the rate is the virtual device's, which has no source depth; the engine
        // knows the track's (Bit Depth Switching is hidden there, so it shows either way)
        if renderer.dacName != nil {
            return String(format: "%.1f kHz / ", currentSampleRate) + renderer.sourceText
        } else if outputDevices.enableBitDepthDetection {
            if let bitDepth = outputDevices.currentBitDepth {
                return String(format: "%.1f kHz / %d bit", currentSampleRate, bitDepth)
            } else {
                return String(format: "%.1f kHz / ? bit", currentSampleRate)
            }
        } else {
            return String(format: "%.1f kHz", currentSampleRate)
        }
    }

    private var shownText: String {
        if shortRate, let rate = outputDevices.currentSampleRate { return MenuBarDisplay.shortRate(kHz: rate) }
        return text
    }

    var body: some View {
        Text(shownText)
            .monospacedDigit()
            .accessibilityLabel("Sample rate: " + text.replacingOccurrences(of: " kHz", with: " kilohertz").replacingOccurrences(of: " / ", with: ", "))
    }
}
