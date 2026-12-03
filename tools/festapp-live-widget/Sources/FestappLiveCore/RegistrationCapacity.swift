import Foundation

public struct RegistrationForm: Decodable, Sendable, Identifiable, Equatable {
    public let id: Int64
    public let title: String?
    public let capacity: RegistrationCapacity?
    public let registrationMode: String?

    public init(id: Int64, title: String?, capacity: RegistrationCapacity?, registrationMode: String?) {
        self.id = id
        self.title = title
        self.capacity = capacity
        self.registrationMode = registrationMode
    }
}

public struct RegistrationCapacity: Decodable, Sendable, Equatable {
    public let limit: Int?
    public let occupiedPeople: Int
    public let remainingPublic: Int?

    public init(limit: Int?, occupiedPeople: Int, remainingPublic: Int?) {
        self.limit = limit
        self.occupiedPeople = occupiedPeople
        self.remainingPublic = remainingPublic
    }

    public var isValid: Bool {
        guard occupiedPeople >= 0 else { return false }
        if let limit { return limit > 0 && (0...limit).contains(remainingPublic ?? -1) }
        return remainingPublic == nil
    }

    public func effectiveTarget(_ requested: Int?) -> Int? {
        guard let requested, requested > 0 else { return nil }
        return min(requested, limit ?? requested)
    }

    public func fraction(of capacity: Int) -> Double {
        guard capacity > 0 else { return 0 }
        return min(Double(occupiedPeople) / Double(capacity), 1)
    }
}
