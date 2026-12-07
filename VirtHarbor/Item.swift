//
//  Item.swift
//  VirtHarbor
//
//  Created by k on 07.12.2026.
//

import Foundation
import SwiftData

@Model
final class Item {
    var timestamp: Date
    
    init(timestamp: Date) {
        self.timestamp = timestamp
    }
}
