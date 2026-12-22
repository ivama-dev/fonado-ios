import Combine
import Foundation

/// Shared iOS/macOS presentation state. Authentication and HTTP remain in CustomerAccount.
@MainActor
final class TeamDirectory: ObservableObject {
    @Published private(set) var context: TeamContext?
    @Published private(set) var snapshot: TeamSnapshot?
    @Published private(set) var isLoading = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var isSavingName = false
    @Published private(set) var nameError: String?
    private var generation = 0
    var didLoadTeam: (TeamContext, TeamSnapshot?) -> Void = { _, _ in }

    func setContext(_ value: TeamContext?) {
        guard context != value else { return }
        generation += 1
        context = value
        snapshot = nil
        isLoading = false
        errorMessage = nil
        isSavingName = false
        nameError = nil
    }

    func refresh(using load: () async throws -> TeamSnapshot) async {
        guard let context, !isSavingName else { return }
        generation += 1
        let request = generation
        isLoading = true
        errorMessage = nil
        defer { if request == generation { isLoading = false } }
        do {
            let result = try await load().validated(for: context)
            try Task.checkCancellation()
            guard request == generation, self.context == context else { return }
            snapshot = result
            didLoadTeam(context, result)
        } catch is CancellationError {
            return
        } catch {
            guard request == generation, self.context == context else { return }
            // Never leave a removed colleague callable after a failed refresh.
            snapshot = nil
            // Only the short-lived, display-only index can outlive a network outage.
            if !IncomingTeamNames.isTransportFailure(error) { didLoadTeam(context, nil) }
            errorMessage = error.localizedDescription
        }
    }

    func saveName(using save: () async throws -> TeamSnapshot) async {
        guard let context, !isSavingName, !isLoading else { return }
        generation += 1
        let request = generation
        isSavingName = true
        nameError = nil
        defer { if request == generation { isSavingName = false } }
        do {
            let result = try await save().validated(for: context)
            try Task.checkCancellation()
            guard request == generation, self.context == context else { return }
            snapshot = result
            didLoadTeam(context, result)
        } catch is CancellationError {
            return
        } catch {
            guard request == generation, self.context == context else { return }
            nameError = error.localizedDescription
        }
    }

    // History keeps its own IDs, dial strings and cached values. Resolve just
    // the displayed name against the current, validated team on each render.
    func recentContact(_ original: Contact, context expected: TeamContext?) -> Contact {
        guard let expected, context == expected,
              original.name.isEmpty || original.name == original.number,
              (2...6).contains(original.number.count),
              let match = snapshot?.resolvedContact(number: original.number),
              !match.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return original }
        return Contact(id: original.id, name: match.name, role: original.role, number: original.number)
    }

    // A user can browse a different company in Team. Only the phone's company
    // can supply extension targets for the active call.
    func transferMembers(matching query: String, tenantID: String?, showOnEmpty: Bool = false) -> [TeamMember] {
        let terms = query.split(whereSeparator: \.isWhitespace).map(String.init)
        guard showOnEmpty || !terms.isEmpty, let context, context.tenantID == tenantID,
              let snapshot, snapshot.tenantID == context.tenantID else { return [] }
        let matches = snapshot.members.filter { member in
            guard member.id != context.accountID, let number = member.number else { return false }
            return terms.allSatisfy { term in
                number.hasPrefix(term) || member.name.localizedStandardContains(term)
            }
        }
        func rank(_ member: TeamMember) -> Int {
            guard let term = terms.first else { return 0 }
            if member.number == term { return 0 }
            if member.number?.hasPrefix(term) == true ||
                member.name.range(of: term, options: [.anchored, .caseInsensitive, .diacriticInsensitive]) != nil { return 1 }
            return 2
        }
        return matches.sorted {
            let left = rank($0), right = rank($1)
            if left != right { return left < right }
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
    }

    // Re-check the identity and number on submission. A refresh can remove a
    // person or reassign their extension while the picker is open.
    func transferMember(for contact: Contact, tenantID: String?) -> TeamMember? {
        guard let context, context.tenantID == tenantID, let snapshot,
              let member = snapshot.presenceMember(for: contact), member.id != context.accountID,
              member.number == contact.number, member.callContact(tenantID: context.tenantID)?.id == contact.id
        else { return nil }
        return member
    }

    // A selected team favorite must resolve to the same person and extension.
    // Never reinterpret a stale selection as a manually typed number.
    func transferChoice(_ contact: Contact, tenantID: String?, favorites: [Contact]) -> Contact? {
        if contact.id.hasPrefix("team:") {
            guard !isLoading, let tenantID,
                  let member = transferMember(for: contact, tenantID: tenantID) else { return nil }
            return member.callContact(tenantID: tenantID)
        }
        return favorites.contains(contact) ? contact : nil
    }

    func members(matching query: String) -> [TeamMember] {
        (snapshot?.members ?? []).filter { $0.matches(query) }.sorted {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
    }
}

/// Only the exact extension and display name are needed before the first scene.
/// Never persist a TeamSnapshot (it contains personal devices, pictures and presence).
@MainActor
final class IncomingTeamNames {
    struct Scope: Codable, Equatable {
        let tenant, owner, endpoint, device: String

        init?(selection: [String: String]?, endpoint: String, device: String) {
            guard let tenant = selection?["tenant_id"], !tenant.isEmpty,
                  let owner = selection?["account_id"], !owner.isEmpty,
                  !device.isEmpty, !endpoint.isEmpty, selection?["endpoint_id"] == endpoint else { return nil }
            self.tenant = tenant
            self.owner = owner
            self.endpoint = endpoint
            self.device = device
        }

        func matches(_ binding: [String: String]?) -> Bool {
            binding?["tenant_id"] == tenant && binding?["device_id"] == device && binding?["endpoint_id"] == endpoint
        }
    }

    private struct Index: Codable {
        let scope: Scope
        let date: Date
        let names: [String: String]
    }

    private let file: URL
    private var index: Index?
    // In memory only, and only until the next successful membership read.
    var offlineScope: Scope?

    static func isTransportFailure(_ error: Error) -> Bool {
        guard let error = error as? URLError else { return false }
        switch error.code {
        case .notConnectedToInternet, .networkConnectionLost, .timedOut,
             .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed: return true
        default: return false
        }
    }

    init(file: URL = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("fonado-incoming-team-v1.json")) {
        self.file = file
        // Load once at startup, before PushKit registration. Never read a file in its callback.
        if let data = try? Data(contentsOf: file) {
            index = try? JSONDecoder().decode(Index.self, from: data)
        }
    }

    func clear() {
        offlineScope = nil
        index = nil
        try? FileManager.default.removeItem(at: file)
    }

    func replace(with team: TeamSnapshot, scope: Scope, now: Date = Date()) {
        guard team.tenantID == scope.tenant, team.selfUserID == scope.owner else { clear(); return }
        var names: [String: String] = [:]
        var seen = Set<String>()
        for member in team.members {
            guard let number = member.callContact(tenantID: team.tenantID)?.number else { continue }
            let name = member.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard seen.insert(number).inserted, !name.isEmpty, name != member.email,
                  name.rangeOfCharacter(from: .controlCharacters) == nil else {
                names.removeValue(forKey: number)
                continue
            }
            names[number] = name
        }
        let current = Index(scope: scope, date: now, names: names)
        index = current
        do {
            let data = try JSONEncoder().encode(current)
            #if os(iOS)
            try data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            #else
            try data.write(to: file, options: .atomic)
            #endif
        } catch {
            // Do not revive a reassigned extension from an older file at the next launch.
            try? FileManager.default.removeItem(at: file)
        }
    }

    func isFresh(for scope: Scope, now: Date = Date()) -> Bool {
        guard let index, index.scope == scope else { return false }
        return (0..<86400).contains(now.timeIntervalSince(index.date))
    }

    func contact(_ number: String, scope: Scope, now: Date = Date()) -> Contact? {
        guard isFresh(for: scope, now: now), let name = index?.names[number] else { return nil }
        return Contact(id: "incoming-team:" + number, name: name, role: "Eingehend", number: number)
    }
}
