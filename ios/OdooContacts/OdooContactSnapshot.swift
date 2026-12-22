import CryptoKit
import Foundation

struct OdooProviderContact: Codable, Equatable, Sendable {
    let id, name, first_name, last_name, company, email, position: String
    let phones: [Phone]

    struct Phone: Codable, Equatable, Sendable {
        let label, value: String
    }

    // The host checks the active tenant and permission before supplying its team.
    // Count all owners first, including the current user and unusable names.
    static func teamCards(_ rows: [(id: String, name: String, number: String?)],
                          selfID: String, company: String) -> [OdooProviderContact] {
        func validID(_ id: String) -> Bool {
            (1...96).contains(id.utf8.count) && id.utf8.allSatisfy {
                (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
            }
        }
        func title(_ text: String) -> String? {
            let trimmed = text.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, !trimmed.precomposedStringWithCompatibilityMapping.contains("@"),
                  trimmed.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil else { return nil }
            return trimmed
        }
        guard validID(selfID), let firm = title(company) else { return [] }
        var users = [String: Int](), owners = [String: Int]()
        for row in rows {
            users[row.id, default: 0] += 1
            if let number = row.number { owners[number, default: 0] += 1 }
        }
        return rows.compactMap { row -> OdooProviderContact? in
            guard row.id != selfID, validID(row.id), users[row.id] == 1,
                  let number = row.number, owners[number] == 1,
                  number.utf8.count == 3, number.hasPrefix("5"), number.utf8.allSatisfy({ (48...57).contains($0) }),
                  let name = title(row.name), name.rangeOfCharacter(from: .letters) != nil else { return nil }
            return Self(id: "team:" + row.id, name: name, first_name: "", last_name: "",
                        company: firm, email: "", position: "", phones: [.init(label: "extension", value: number)])
        }.sorted { $0.id < $1.id }
    }
}

struct OdooContactSnapshot: Codable, Sendable {
    let tenantID, accountID, generation: String
    let contacts: [OdooProviderContact]
    let date: Date

    fileprivate func validate() throws {
        var ids = Set<String>()
        guard [tenantID, accountID, generation].allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }),
              date.timeIntervalSince1970.isFinite,
              contacts.allSatisfy({ !$0.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                  ids.insert($0.id).inserted }) else { throw OdooSnapshotError.invalidSnapshot }
        // Check the shared file on both sides. A malformed team card must not
        // introduce an outside number, extra personal fields or a duplicate.
        let team = contacts.filter { $0.id.hasPrefix("team:") }
        if let first = team.first {
            let input = team.map { (id: String($0.id.dropFirst(5)), name: $0.name, number: $0.phones.first?.value) }
            guard OdooProviderContact.teamCards(input, selfID: accountID, company: first.company)
                    == team.sorted(by: { $0.id < $1.id }) else { throw OdooSnapshotError.invalidSnapshot }
        }
    }

    // Length-prefixed fields avoid ambiguous concatenation and keep source IDs out of system identifiers.
    func identifier(_ contact: OdooProviderContact) -> String {
        var digest = SHA256()
        for value in [tenantID, accountID, contact.id] {
            digest.update(data: Data("\(value.utf8.count):".utf8))
            digest.update(data: Data(value.utf8))
        }
        return "odoo." + Data(digest.finalize()).base64EncodedString()
    }
}

enum OdooSnapshotError: Error { case noContainer, invalidSnapshot, expiredPage, expiredAnchor }

// Persist only one complete snapshot. The journal stores indexes and opaque IDs,
// never old contact fields. It is intentionally dropped on account/tenant changes.
private struct OdooChangeSet: Codable, Sendable {
    let base: Data
    let deleted: [String]
    let updated: [Int]

    init?(from previous: OdooProviderState, to current: OdooContactSnapshot) {
        base = previous.marker
        // On first activation Contacts may already have enumerated the empty
        // provider between enable() and publication of the first download.
        guard let old = previous.snapshot else {
            deleted = []
            updated = Array(current.contacts.indices)
            return
        }
        guard old.tenantID == current.tenantID, old.accountID == current.accountID else { return nil }
        let byID = Dictionary(uniqueKeysWithValues: old.contacts.map { ($0.id, $0) })
        let kept = Set(current.contacts.map(\.id))
        deleted = old.contacts.filter { !kept.contains($0.id) }.map { old.identifier($0) }
        updated = current.contacts.indices.filter { byID[current.contacts[$0].id] != current.contacts[$0] }
    }
}

private struct OdooStoredPayload: Codable {
    let snapshot: OdooContactSnapshot
    let changes: OdooChangeSet?
}

struct OdooProviderState: Sendable {
    let marker: Data
    let snapshot: OdooContactSnapshot?
    private let changes: OdooChangeSet?

    // Hash the actual atomic file, so a reused server generation or a scope
    // change cannot accidentally resume an old page. Absence means signed out.
    init(data: Data?, cached: OdooProviderState? = nil) throws {
        guard let data else { marker = Data([0]); snapshot = nil; changes = nil; return }
        let fingerprint = Data(SHA256.hash(data: data))
        if let cached, cached.marker == fingerprint { self = cached; return }
        let payload = try JSONDecoder().decode(OdooStoredPayload.self, from: data)
        try payload.snapshot.validate()
        if let diff = payload.changes {
            guard diff.updated.allSatisfy(payload.snapshot.contacts.indices.contains) else {
                throw OdooSnapshotError.invalidSnapshot
            }
        }
        marker = fingerprint
        snapshot = payload.snapshot
        changes = payload.changes
    }

    // nil is reserved for ContactItemPage.initialPage. All other pages must
    // continue the exact same generation or restart through pageExpired.
    func page(marker requested: Data?, offset: Int, limit: Int) throws -> (indexes: Range<Int>, next: Int?) {
        let total = snapshot?.contacts.count ?? 0
        guard requested == nil ? offset == 0 : (requested == marker && offset > 0 && offset < total)
        else { throw OdooSnapshotError.expiredPage }
        let end = offset + min(total - offset, Self.batchSize(limit))
        return (offset..<end, end < total ? end : nil)
    }

    struct Batch {
        let deleted: ArraySlice<String>
        let updated: ArraySlice<Int>
        let marker: Data
        let offset: Int
        let moreComing: Bool
    }

    func batch(marker requested: Data, offset: Int, limit: Int) throws -> Batch {
        if requested == marker && offset == 0 {
            return Batch(deleted: [], updated: [], marker: marker, offset: 0, moreComing: false)
        }
        guard let changes else { throw OdooSnapshotError.expiredAnchor }
        // A partially applied delta belongs to *both* generations. Its cursor
        // must never be treated as a completed anchor by a later replacement.
        let cursor = Data([1]) + marker
        let count = changes.deleted.count + changes.updated.count
        guard (requested == changes.base && offset == 0) ||
              (requested == cursor && offset > 0 && offset < count) else {
            throw OdooSnapshotError.expiredAnchor
        }
        let end = offset + min(count - offset, Self.batchSize(limit))
        let split = changes.deleted.count
        let more = end < count
        return Batch(deleted: changes.deleted[min(offset, split)..<min(end, split)],
                     updated: changes.updated[max(0, offset - split)..<max(0, end - split)],
                     marker: more ? cursor : marker, offset: more ? end : 0, moreComing: more)
    }

    private static func batchSize(_ suggested: Int) -> Int { suggested > 0 ? min(suggested, 200) : 100 }
}

// The host is the sole writer. The extension sees the entire old file or the
// entire replacement, including the corresponding change journal, in one read.
struct OdooSnapshotFile: Sendable {
    let directory: URL
    private var file: URL { directory.appendingPathComponent("contacts-v1.json") }

    func data() throws -> Data? {
        do { return try Data(contentsOf: file) }
        catch CocoaError.fileReadNoSuchFile { return nil }
    }

    func read() throws -> OdooContactSnapshot? {
        // Only the host treats an invalid cache as a request for a complete
        // download. The extension propagates that failure instead of publishing
        // an empty or partial dataset. Access errors must remain distinguishable.
        let stored = try data()
        do { return try OdooProviderState(data: stored).snapshot }
        catch is DecodingError { return nil }
        catch OdooSnapshotError.invalidSnapshot { return nil }
    }

    func replace(_ snapshot: OdooContactSnapshot) throws {
        try snapshot.validate()
        let existing = try data()
        // A complete refresh repairs an unreadable format without using an
        // invalid delta. File access failures above still propagate to the host.
        let previous = try? OdooProviderState(data: existing)
        let changes = previous.flatMap { OdooChangeSet(from: $0, to: snapshot) }
        let encoded = try JSONEncoder().encode(OdooStoredPayload(snapshot: snapshot, changes: changes))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var location = directory
        var flags = URLResourceValues()
        flags.isExcludedFromBackup = true
        try location.setResourceValues(flags)
        #if os(iOS)
        try encoded.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try encoded.write(to: file, options: .atomic)
        #endif
    }

    func clear() throws {
        do { try FileManager.default.removeItem(at: file) }
        catch CocoaError.fileNoSuchFile { return }
    }
}

enum OdooContactStore {
    private static let writes = NSLock()
    static func sharedFile() throws -> OdooSnapshotFile {
        guard let group = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: "group.ai.fonado.ios.odoo"
        ) else { throw OdooSnapshotError.noContainer }
        return OdooSnapshotFile(directory: group.appendingPathComponent("OdooContacts", isDirectory: true))
    }

    static func read() throws -> OdooContactSnapshot? { try sharedFile().read() }
    static func replace(_ snapshot: OdooContactSnapshot) throws {
        try writes.withLock { try sharedFile().replace(snapshot) }
    }
    static func clear() throws {
        try writes.withLock { try sharedFile().clear() }
    }
}
