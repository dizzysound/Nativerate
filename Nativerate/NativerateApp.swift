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
    
    private var path: SignalPath { renderer.signalPath(overshoot: defaults.overshootProtection) }

    var body: some Scene {
        MenuBarExtra {
            MenuView()
                .environmentObject(controller.outputDevices)
                .environmentObject(controller.bitPerfectCheck)
                .environmentObject(defaults)
        } label: {
            if defaults.userPreferIconStatusBarItem {
                // filled speaker while Exclusive Mode is switched on
                HStack(spacing: 2) {
                    Image(systemName: defaults.userPreferRendererEngine ? "hifispeaker.fill" : "hifispeaker")
                    if let symbol = path.symbol { Image(systemName: symbol).imageScale(.small) }
                }
                .padding(.horizontal, 8)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel((defaults.userPreferRendererEngine ? "Nativerate, Exclusive Mode on" : "Nativerate") + (path.word.map { ", " + $0 } ?? ""))
            }
            else {
                HStack(spacing: 3) {
                    SampleRateLabel()
                        .environmentObject(controller.outputDevices)
                    if let symbol = path.symbol {
                        Image(systemName: symbol).imageScale(.small)
                            .accessibilityLabel(path.word ?? "")
                    }
                }
            }
        }
        .menuBarExtraStyle(.menu)
    }
}
