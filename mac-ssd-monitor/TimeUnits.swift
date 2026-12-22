//
//  TimeUnits.swift
//  mac-ssd-monitor
//

import Foundation

nonisolated enum TimeUnits {
    static let minute: TimeInterval = 60
    static let hour: TimeInterval = 60 * minute
    static let day: TimeInterval = 24 * hour
}
