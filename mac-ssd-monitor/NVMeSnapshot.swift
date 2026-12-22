//
//  NVMeSnapshot.swift
//  mac-ssd-monitor
//

import Foundation

nonisolated enum NVMeUnits {
    /// NVMe specification: 1 data unit = 1,000 × 512-byte sectors.
    static let bytesPerDataUnit: Double = 512_000.0
    /// Decimal GB (10^9 bytes), matching macOS Finder, Disk Utility, and SSD TBW specs.
    static let bytesPerDecimalGB: Double = 1_000_000_000.0

    static func dataUnitsToGB(_ units: Counter128) -> Double {
        (units.doubleValue * bytesPerDataUnit) / bytesPerDecimalGB
    }
}

nonisolated struct Counter128: Equatable, Comparable, Sendable {
    let high: UInt64
    let low: UInt64

    static let zero = Counter128(high: 0, low: 0)

    static func < (lhs: Counter128, rhs: Counter128) -> Bool {
        if lhs.high != rhs.high {
            return lhs.high < rhs.high
        }
        return lhs.low < rhs.low
    }

    var isZero: Bool {
        high == 0 && low == 0
    }

    /// Exact integer subtraction returning `nil` if `self < other`.
    func subtracting(_ other: Counter128) -> Counter128? {
        if self < other {
            return nil
        }
        let (lowDiff, borrow) = low.subtractingReportingOverflow(other.low)
        let highDiff = high - other.high - (borrow ? 1 : 0)
        return Counter128(high: highDiff, low: lowDiff)
    }

    var doubleValue: Double {
        // 2^64 is represented exactly in IEEE 754 Double.
        Double(high) * 18_446_744_073_709_551_616.0 + Double(low)
    }

    var displayString: String {
        if high == 0 {
            return String(low)
        }
        return String(format: "0x%llx%016llx", high, low)
    }
}

nonisolated struct NVMeSnapshot: Equatable, Sendable {
    /// Shown when the drive doesn't report a model name.
    static let fallbackModelName = "Built-in NVMe SSD"
    private static let celsiusZeroInKelvin = 273.15

    let timestamp: TimeInterval
    let model: String
    let serialHash: String
    let dataUnitsWritten: Counter128
    let mediaErrors: Counter128
    let errorLogEntries: Counter128
    let criticalWarning: UInt8
    let temperatureKelvin: UInt16
    let availableSparePercent: UInt8
    let availableSpareThresholdPercent: UInt8
    let percentageUsed: UInt8
    let powerOnHours: Counter128

    var temperatureCelsius: Int? {
        guard temperatureKelvin > 0 else { return nil }
        return Int((Double(temperatureKelvin) - Self.celsiusZeroInKelvin).rounded())
    }

    var totalWrittenGB: Double {
        NVMeUnits.dataUnitsToGB(dataUnitsWritten)
    }

    /// Deterministic FNV-1a 64-bit hex digest so drive replacement is detected
    /// without storing the raw hardware serial number in logs.
    static func hashSerial(_ rawSerial: String) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in rawSerial.utf8 {
            hash ^= UInt64(byte)
            hash &*= 0x100000001b3
        }
        return String(format: "%016llx", hash)
    }
}

nonisolated enum NVMeReaderError: LocalizedError, Sendable {
    case deviceNotFound
    case plugInFailed(Int32)
    case interfaceFailed(Int32)
    case smartReadFailed(Int32)
    case invalidArgument

    var errorDescription: String? {
        switch self {
        case .deviceNotFound:
            return "No built-in NVMe SMART-capable drive was found."
        case .plugInFailed(let code):
            return String(format: "Failed to open NVMe SMART plug-in (IOReturn 0x%x).", UInt32(bitPattern: code))
        case .interfaceFailed(let code):
            return String(format: "Failed to query NVMe SMART interface (0x%x).", UInt32(bitPattern: code))
        case .smartReadFailed(let code):
            return String(format: "NVMe SMARTReadData failed (IOReturn 0x%x).", UInt32(bitPattern: code))
        case .invalidArgument:
            return "Invalid argument passed to NVMe reader."
        }
    }
}

nonisolated protocol NVMeReading: Sendable {
    func read(at timestamp: TimeInterval) throws -> NVMeSnapshot
}

nonisolated struct IOKitNVMeReader: NVMeReading {
    func read(at timestamp: TimeInterval) throws -> NVMeSnapshot {
        var raw = NVMeRawSMARTReading()
        var ioStatus: Int32 = 0
        let status = nvme_read_internal_smart(&raw, &ioStatus)

        switch status {
        case NVMeReadStatusSuccess:
            let model = withUnsafeBytes(of: raw.model) { buffer in
                decodeCString(buffer) ?? ""
            }
            let serial = withUnsafeBytes(of: raw.serial) { buffer in
                decodeCString(buffer) ?? ""
            }
            return NVMeSnapshot(
                timestamp: timestamp,
                model: model.isEmpty ? NVMeSnapshot.fallbackModelName : model,
                serialHash: NVMeSnapshot.hashSerial(serial),
                dataUnitsWritten: Counter128(high: raw.dataUnitsWrittenHigh, low: raw.dataUnitsWrittenLow),
                mediaErrors: Counter128(high: raw.mediaErrorsHigh, low: raw.mediaErrorsLow),
                errorLogEntries: Counter128(high: raw.errorLogEntriesHigh, low: raw.errorLogEntriesLow),
                criticalWarning: raw.criticalWarning,
                temperatureKelvin: raw.temperatureKelvin,
                availableSparePercent: raw.availableSpare,
                availableSpareThresholdPercent: raw.availableSpareThreshold,
                percentageUsed: raw.percentageUsed,
                powerOnHours: Counter128(high: raw.powerOnHoursHigh, low: raw.powerOnHoursLow)
            )
        case NVMeReadStatusDeviceNotFound:
            throw NVMeReaderError.deviceNotFound
        case NVMeReadStatusPlugInFailed:
            throw NVMeReaderError.plugInFailed(ioStatus)
        case NVMeReadStatusInterfaceFailed:
            throw NVMeReaderError.interfaceFailed(ioStatus)
        case NVMeReadStatusSMARTReadFailed:
            throw NVMeReaderError.smartReadFailed(ioStatus)
        default:
            throw NVMeReaderError.invalidArgument
        }
    }

    private func decodeCString(_ buffer: UnsafeRawBufferPointer) -> String? {
        let bytes = buffer.prefix { $0 != 0 }
        return String(decoding: bytes, as: UTF8.self)
    }
}
