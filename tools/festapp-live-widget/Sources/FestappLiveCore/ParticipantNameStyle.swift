import Foundation

public enum ParticipantNameStyle: String, CaseIterable, Identifiable, Sendable {
    case hidden, givenName, initials, fullName

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .hidden: "Bez jména"
        case .givenName: "Jen křestní jméno"
        case .initials: "Iniciály"
        case .fullName: "Jméno a příjmení"
        }
    }

    public func format(givenName: String?, surname: String?) -> String? {
        guard self != .hidden else { return nil }
        let given = givenName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let family = surname?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let name: String
        switch self {
        case .hidden: return nil
        case .givenName: name = given
        case .initials:
            name = [given.first, family.first].compactMap { $0 }.map { $0.uppercased() + "." }.joined(separator: " ")
        case .fullName: name = [given, family].filter { !$0.isEmpty }.joined(separator: " ")
        }
        return name.isEmpty ? nil : name
    }
}
