import Foundation

public struct Repository: Identifiable, Codable, Hashable, Sendable {
    public var id: String { path }
    public let path: String
    public let gitDirectory: String
    public let commonDirectory: String
    public var name: String
    public var trusted: Bool
    public var favorite: Bool
    public var group: String
    public var lastOpened: Date
    public var pendingCheckout: Bool
    public private(set) var identity: String?
    public var needsVolumeReview: Bool?
    public var inspectionReason: String?
    public var linkedWorktree: Bool { gitDirectory != commonDirectory }

    public init(path: String, gitDirectory: String, commonDirectory: String,
                name: String, trusted: Bool = false, favorite: Bool = false,
                group: String = "", lastOpened: Date = .now, pendingCheckout: Bool = false, inspectionReason: String? = nil, identity: String? = nil) {
        self.path = path; self.gitDirectory = gitDirectory
        self.commonDirectory = commonDirectory; self.name = name
        self.trusted = trusted; self.favorite = favorite
        self.group = group; self.lastOpened = lastOpened
        self.pendingCheckout = pendingCheckout; self.inspectionReason = inspectionReason; self.identity = identity
    }

    public func upgradingIdentity(_ observed: GitDirectoryIdentity) -> Self {
        guard let inode = GitDirectoryIdentity.legacyInode(identity),
              observed.current != observed.legacy else { return self }
        var result = self
        result.identity = observed.current
        if observed.created > lastOpened {
            // The directory did not exist when this registration was last verified.
            result.trusted = false
        } else if identity != observed.legacy {
            result.trusted = false
            if trusted && !pendingCheckout && inode == GitDirectoryIdentity.legacyInode(observed.legacy) {
                // A matching inode alone cannot distinguish two different volumes.
                result.needsVolumeReview = true
            }
        }
        return result
    }
}
