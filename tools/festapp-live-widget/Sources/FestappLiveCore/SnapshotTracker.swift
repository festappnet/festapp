public struct Participant: Sendable, Equatable {
    public let id: String
    public let createdAt: String
    public let name: String?

    public init(id: String, createdAt: String, name: String? = nil) {
        self.id = id
        self.createdAt = createdAt
        self.name = name
    }
}

public struct SnapshotChange: Sendable {
    public let count: Int
    public let arrivals: [Participant]
}

public struct SnapshotTracker: Sendable {
    private var previousIDs: Set<String>?

    public init() {}

    public mutating func update(_ participants: [Participant]) -> SnapshotChange {
        var currentIDs: Set<String> = []
        let uniqueParticipants = participants.filter { currentIDs.insert($0.id).inserted }
        let arrivals = previousIDs.map { previous in
            uniqueParticipants.filter { !previous.contains($0.id) }.sorted {
                ($0.createdAt, $0.id) > ($1.createdAt, $1.id)
            }
        } ?? []
        previousIDs = currentIDs
        return SnapshotChange(count: currentIDs.count, arrivals: arrivals)
    }
}
