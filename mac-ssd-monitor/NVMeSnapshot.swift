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

    static func dataUnitsToGB(_ units: UInt64) -> Double {
        (Double(units) * bytesPerDataUnit) / bytesPerDecimalGB
    }
}

nonisolated extension UInt64 {
    /// `nil` if the counter went backwards, which means it was reset.
    func subtracting(_ earlier: UInt64) -> UInt64? {
        self >= earlier ? self - earlier : nil
    }
}

nonisolated struct NVMeSnapshot: Codable, Equatable, Sendable {
    /// Shown when the drive doesn't report a model name.
    static let fallbackModelName = "Built-in NVMe SSD"
    private static let celsiusZeroInKelvin = 273.15

    let timestamp: TimeInterval
    let model: String
    let serialHash: String
    let dataUnitsWritten: UInt64
    let mediaErrors: UInt64
    let errorLogEntries: UInt64
    let criticalWarning: UInt8
    let temperatureKelvin: UInt16
    let availableSparePercent: UInt8
    let availableSpareThresholdPercent: UInt8
    let percentageUsed: UInt8
    let powerOnHours: UInt64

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
                dataUnitsWritten: raw.dataUnitsWritten,
                mediaErrors: raw.mediaErrors,
                errorLogEntries: raw.errorLogEntries,
                criticalWarning: raw.criticalWarning,
                temperatureKelvin: raw.temperatureKelvin,
                availableSparePercent: raw.availableSpare,
                availableSpareThresholdPercent: raw.availableSpareThreshold,
                percentageUsed: raw.percentageUsed,
                powerOnHours: raw.powerOnHours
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
