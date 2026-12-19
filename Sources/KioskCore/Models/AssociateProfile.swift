import Foundation

public struct AssociateProfile: Sendable, Equatable, Hashable, Codable {
    public let associateId: String
    public let displayName: String
    public let roles: [String]
    public let permissions: [String]
    public let storeId: String

    public init(
        associateId: String,
        displayName: String,
        roles: [String] = [],
        permissions: [String] = [],
        storeId: String
    ) {
        self.associateId = associateId
        self.displayName = displayName
        self.roles = roles
        self.permissions = permissions
        self.storeId = storeId
    }
}
