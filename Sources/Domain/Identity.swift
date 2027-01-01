import Foundation

public struct Identifier<Tag>: Hashable, Codable, Sendable, CustomStringConvertible {
    public let rawValue: UUID

    public init(_ value: UUID = UUID()) { rawValue = value }
    public var description: String { rawValue.uuidString.lowercased() }

    public init(from decoder: Decoder) throws { rawValue = try UUID(from: decoder) }
    public func encode(to encoder: Encoder) throws { try rawValue.encode(to: encoder) }
}

public enum Identity {
    public enum Project {}
    public enum Container {}
    public enum Builder {}
    public enum Network {}
    public enum Lease {}
    public enum Transaction {}
    public enum Instance {}
    public enum Generation {}
}

public typealias ProjectID = Identifier<Identity.Project>
public typealias ContainerID = Identifier<Identity.Container>
public typealias BuilderID = Identifier<Identity.Builder>
public typealias NetworkID = Identifier<Identity.Network>
public typealias LeaseID = Identifier<Identity.Lease>
public typealias TransactionID = Identifier<Identity.Transaction>
public typealias InstanceID = Identifier<Identity.Instance>
public typealias Generation = Identifier<Identity.Generation>
