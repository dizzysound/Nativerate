//
//  NativerateApp.swift
//  Nativerate
//
//  Created by Vincent Neo on 18/4/22.
//

import SwiftUI

@main
struct NativerateApp: App {
    
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    
    @State private var controller = MenuBarController.shared
    @ObservedObject private var defaults = Defaults.shared
    @ObservedObject private var renderer = RendererOutput.shared
    @ObservedObject private var updateNotice = UpdateNotice.shared
    
    private var path: SignalPath { renderer.signalPath(overshoot: defaults.overshootProtection) }

    var body: some Scene {
        MenuBarExtra {
            MenuView()
                .environmentObject(controller.outputDevices)
                .environmentObject(defaults)
        } label: {
            let display = defaults.menuBarDisplay
            let update = updateNotice.available != nil
            if display.showsIcon {
                // filled speaker while Exclusive Mode is switched on
                Image(nsImage: MenuBarDisplay.iconImage(filled: defaults.userPreferRendererEngine, mark: display.showsMark ? path.symbol : nil, updateDot: update))
                .accessibilityElement(children: .ignore)
                .accessibilityLabel((defaults.userPreferRendererEngine ? "Nativerate, Exclusive Mode on" : "Nativerate") + (display.showsMark ? (path.word.map { ", " + $0 } ?? "") : "") + (update ? ", update available" : ""))
            }
            else {
                HStack(spacing: 3) {
                    SampleRateLabel(shortRate: display == .rate)
                        .environmentObject(controller.outputDevices)
                    // A MenuBarExtra label keeps only one Image, so the mark and the dot share it.
                    if update {
                        Image(nsImage: MenuBarDisplay.iconImage(filled: nil, mark: path.symbol, updateDot: true))
                            .accessibilityLabel((path.word.map { $0 + ", " } ?? "") + "update available")
                    } else if let symbol = path.symbol {
                        Image(systemName: symbol).imageScale(.small)
                            .accessibilityLabel(path.word ?? "")
                    }
                }
            }
        }
        .menuBarExtraStyle(.menu)
    }
}
