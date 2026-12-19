import Foundation

public struct KioskDeviceConfig: Sendable, Equatable, Hashable, Codable {
    public enum Environment: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
        case dev
        case stage
        case prod
    }

    public let storeId: String
    public let kioskId: String
    public let terminalId: String
    public let environment: Environment

    public init(
        storeId: String,
        kioskId: String,
        terminalId: String,
        environment: Environment
    ) {
        self.storeId = storeId
        self.kioskId = kioskId
        self.terminalId = terminalId
        self.environment = environment
    }
}
