//
//  DeviceMenuItem.swift
//  Nativerate
//
//  Created by Vincent Neo on 26/6/22.
//

import Cocoa

class DeviceMenuItem: NSMenuItem {
    var device: HALAudioDevice?
    
    init(title string: String, action selector: Selector?, keyEquivalent charCode: String, device: HALAudioDevice? = nil) {
        self.device = device
        super.init(title: string, action: selector, keyEquivalent: charCode)
    }
    
    required init(coder: NSCoder) {
        super.init(coder: coder)
    }
}
