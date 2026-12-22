import Foundation

extension AvailabilitySnapshot {
    var visibleCallTeams: [CallTeam] {
        callTeams.filter { team in
            team.enabled != false && (team.canEditStaffing == true || team.participant(selfUserID) != nil)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}

extension AvailabilitySnapshot.CallTeam {
    func participant(_ userID: String) -> AvailabilitySnapshot.Member? {
        members.first { $0.targetType == "user" && $0.targetID == userID && $0.enabled != false }
    }

    /// Keep a normal member's view limited to their own participation.
    func visibleMembers(for userID: String) -> [AvailabilitySnapshot.Member] {
        guard canEditStaffing == true else { return [participant(userID)].compactMap { $0 } }
        // The server returns routing order. Alphabetizing would mislead sequential teams.
        return members.filter { $0.enabled == true }
    }

    var description: String {
        switch strategy {
        case "simultaneous": return "DW \(self.extension) · Bei allen gleichzeitig"
        case "sequential": return "DW \(self.extension) · Nacheinander nach Priorität"
        case "round_robin": return "DW \(self.extension) · Abwechselnd"
        default: return "DW \(self.extension)"
        }
    }
}

extension AvailabilitySnapshot.Member: Identifiable {
    var id: String { targetType + ":" + targetID }
    var name: String {
        if let displayName, !displayName.isEmpty { return displayName }
        return targetType == "user" ? "Teilnehmer" : "Gerät"
    }

    func isAssigned(in draft: CallTeamDraft?) -> Bool {
        if targetType == "user", let selected = draft?.selection[targetID] { return selected }
        return assigned ?? (enabled != false)
    }

    func isReachable(in draft: CallTeamDraft?) -> Bool {
        guard isAssigned(in: draft) else { return false }
        return assigned == false ? eligibleIfAssigned == true : effective.eligible
    }

    func status(in draft: CallTeamDraft?, now: Date = Date()) -> String {
        guard isAssigned(in: draft) else { return "Nicht eingeteilt" }
        if isReachable(in: draft) { return "Erreichbar" }
        if let end = temporaryPauseUntil, end > now.timeIntervalSince1970 {
            let until = Date(timeIntervalSince1970: end)
            let day = Calendar.current.isDate(until, inSameDayAs: now) ? Date.FormatStyle.DateStyle.omitted : .abbreviated
            return "Pause bis " + until.formatted(date: day, time: .shortened)
        }
        return assigned == false ? reasonIfAssigned ?? "Nicht erreichbar" : effective.reasonText
    }
}

/// Freeze the complete set of editable people and their revisions on first edit.
/// Presence updates may change the preview but may never rebase a pending save.
struct CallTeamDraft: Sendable {
    struct Person: Encodable, Equatable, Sendable {
        let targetID: String
        let expectedRevision: Int
        let assigned: Bool
        enum CodingKeys: String, CodingKey {
            case targetID = "target_id", expectedRevision = "expected_revision", assigned
        }
    }

    struct Request: Encodable, Sendable {
        let tenantID, teamID: String
        let expectedRevision: Int
        let members: [Person]
        let confirmEmpty: Bool
        enum CodingKeys: String, CodingKey {
            case tenantID = "tenant_id", teamID = "team_id", expectedRevision = "expected_revision"
            case members, confirmEmpty = "confirm_empty"
        }
    }

    let context: TeamContext
    let teamID: String
    private let revision: Int
    private let original: [Person]
    private(set) var selection: [String: Bool]

    init?(team: AvailabilitySnapshot.CallTeam, context: TeamContext) {
        guard team.enabled == true, team.canEditStaffing == true, let revision = team.revision else { return nil }
        var people: [Person] = []
        var selection: [String: Bool] = [:]
        for member in team.members where member.canAssign == true {
            guard member.targetType == "user", member.enabled == true, !member.targetID.isEmpty,
                  selection[member.targetID] == nil, let assigned = member.assigned else { return nil }
            people.append(Person(targetID: member.targetID, expectedRevision: member.revision, assigned: assigned))
            selection[member.targetID] = assigned
        }
        self.context = context
        self.teamID = team.id
        self.revision = revision
        self.original = people.sorted { $0.targetID < $1.targetID }
        self.selection = selection
    }

    func isCurrent(for team: AvailabilitySnapshot.CallTeam, context: TeamContext) -> Bool {
        guard context == self.context, team.id == teamID, team.revision == revision,
              let current = CallTeamDraft(team: team, context: context) else { return false }
        return current.original == original
    }

    mutating func setAssigned(_ assigned: Bool, for targetID: String) {
        guard selection[targetID] != nil else { return }
        selection[targetID] = assigned
    }

    var hasChanges: Bool { original.contains { selection[$0.targetID] != $0.assigned } }

    func request(confirmEmpty: Bool) -> Request {
        let members = original.map { person in
            Person(targetID: person.targetID, expectedRevision: person.expectedRevision,
                   assigned: selection[person.targetID] ?? person.assigned)
        }
        return Request(tenantID: context.tenantID, teamID: teamID, expectedRevision: revision,
                       members: members, confirmEmpty: confirmEmpty)
    }
}

enum CallTeamSaveResult: Decodable, Equatable, Sendable {
    case saved
    case confirmationRequired(String)

    enum CodingKeys: String, CodingKey { case status, fallbackLabel = "fallback_label" }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        switch try values.decode(String.self, forKey: .status) {
        case "saved": self = .saved
        case "confirmation_required":
            self = .confirmationRequired(try values.decode(String.self, forKey: .fallbackLabel))
        default:
            throw DecodingError.dataCorruptedError(forKey: .status, in: values,
                debugDescription: "Die Änderung der Besetzung wurde nicht bestätigt.")
        }
    }
}
