import Foundation

/// Only the persistent value is used for ongoing trust. The old device number
/// is useful once, to verify registrations written before volume UUIDs.
public struct GitDirectoryIdentity: Sendable {
    public let current: String
    public let legacy: String
    public let created: Date

    public init(volume: UUID?, device: UInt64, inode: UInt64, birthSeconds: Int, birthNanoseconds: Int) {
        created = Date(timeIntervalSince1970: Double(birthSeconds) + Double(birthNanoseconds) / 1_000_000_000)
        legacy = "\(device):\(inode)"
        if let volume {
            current = "v2:\(volume.uuidString):\(inode):\(birthSeconds):\(birthNanoseconds)"
        } else {
            current = legacy
        }
    }

    public static func legacyInode(_ value: String?) -> UInt64? {
        guard let value else { return nil }
        let parts = value.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, UInt64(parts[0]) != nil else { return nil }
        return UInt64(parts[1])
    }
}
