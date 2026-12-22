import Contacts
import Foundation
import Darwin

@main
enum OdooProviderChecks {
    typealias Row = OdooProviderContact
    typealias Snapshot = OdooContactSnapshot
    typealias State = OdooProviderState

    static func row(_ n: Int, renamed: Bool = false) -> Row {
        Row(id: "record-\(n)", name: "Firma, Person \(n)", first_name: renamed ? "Neu" : "Person",
            last_name: "Test \(n)", company: "Firma", email: "person\(n)@example.invalid",
            position: "Support", phones: [.init(label: "phone", value: "+12025550180\(n)")])
    }

    static func snapshot(_ generation: String, _ rows: [Row], tenant: String = "office", user: String = "reader") -> Snapshot {
        Snapshot(tenantID: tenant, accountID: user, generation: generation, contacts: rows,
                 date: Date(timeIntervalSince1970: 1_700_000_000))
    }

    static func allPages(_ state: State, size: Int) throws -> [Row] {
        var offset = 0, items = [Row]()
        var cursor: Data?
        repeat {
            let page = try state.page(marker: cursor, offset: offset, limit: size)
            precondition(page.indexes.lowerBound == offset && page.indexes.count <= size)
            if let snapshot = state.snapshot { items.append(contentsOf: snapshot.contacts[page.indexes]) }
            guard let next = page.next else { break }
            precondition(next > offset && next == items.count)
            cursor = state.marker
            offset = next
        } while true
        return items
    }

    static func reject(_ expected: OdooSnapshotError, _ operation: () throws -> Void) throws {
        do { try operation(); preconditionFailure("Accepted \(expected)") }
        catch let failure as OdooSnapshotError { precondition(failure == expected) }
    }

    static func checkMapping(_ rows: [Row]) {
        for (index, row) in rows.enumerated() {
            autoreleasepool {
                let card = row.contactCard()
                precondition(card.contactType == .person && card.givenName == "Person" && card.familyName == "Test \(index)")
                precondition(card.organizationName == "Firma" && card.jobTitle == "Support")
                precondition(card.emailAddresses.first?.value as String? == row.email)
                precondition(card.phoneNumbers.first?.value.stringValue == row.phones[0].value)
            }
        }
        let company = Row(id: "company", name: "Firma", first_name: "", last_name: "",
                          company: "Firma", email: "", position: "", phones: []).contactCard()
        precondition(company.contactType == .organization && company.organizationName == "Firma")
        precondition(company.phoneNumbers.isEmpty && company.emailAddresses.isEmpty)
        let person = Row(id: "formatted", name: "Firma, Alex Muster", first_name: "", last_name: "",
                         company: "Firma", email: "", position: "", phones: [
                            .init(label: "mobile", value: " 525 "), .init(label: "fax", value: "123"),
                            .init(label: "homephone", value: "321"), .init(label: "phone", value: "123"),
                            .init(label: "telephoneNumber", value: "227"), .init(label: "mobile", value: "")
                         ]).contactCard()
        precondition(person.givenName == "Alex Muster" && person.organizationName == "Firma")
        precondition(person.phoneNumbers.map(\.label) == [CNLabelPhoneNumberMobile, CNLabelPhoneNumberWorkFax, CNLabelHome, CNLabelWork])
        precondition(person.phoneNumbers.map { $0.value.stringValue } == ["525", "123", "321", "227"])
        print("PASS: 3528 synthetic CNMutableContact mappings, organization, fallback name, email and phone labels")
    }

    static func checkTeamCards(_ storage: OdooSnapshotFile) throws {
        typealias Member = (id: String, name: String, number: String?)
        func cards(_ rows: [Member]) -> [Row] {
            Row.teamCards(rows, selfID: "reader", company: "Beispiel GmbH")
        }
        let members: [Member] = [
            ("b", "Robin Beispiel", "550"), ("reader", "Ich", "510"), ("a", "  Tina Test  ", "525"),
            ("c", "Doppelt", "511"), ("d", "Auch doppelt", "511"),
            ("e", "Andere Person", "510"), ("f", "name@example.invalid", "512"),
            ("g", "Noch ein Name", "512"), ("h", "name@example.invalid", "513"),
            ("i", "Falscher\nName", "514"), ("j", " ", "515"), ("k", "Ohne Nummer", nil),
            ("l", "Doppelte ID", "516"), ("l", "Weitere Nummer", "517"), ("", "Ohne ID", "518"),
            ("m", "519", "519"), ("n", "Name＠Beispiel", "520")
        ]
        let team = cards(members)
        precondition(team == cards(Array(members.reversed())))
        precondition(team.map { $0.id } == ["team:a", "team:b"] && team.map { $0.name } == ["Tina Test", "Robin Beispiel"])
        for (person, number) in zip(team, ["525", "550"]) {
            precondition(person.phones == [.init(label: "extension", value: number)])
            let card = person.contactCard()
            precondition(card.contactType == .person && card.givenName == person.name && card.familyName.isEmpty)
            precondition(card.organizationName == "Beispiel GmbH" && card.emailAddresses.isEmpty && card.jobTitle.isEmpty)
            precondition(card.phoneNumbers.count == 1 && card.phoneNumbers[0].label == "Fonado intern")
            precondition(card.phoneNumbers[0].value.stringValue == number)
        }
        precondition(cards([("reader", "Ich", "525")]).isEmpty)
        precondition(Row.teamCards(members, selfID: "", company: "Beispiel GmbH").isEmpty)
        precondition(Row.teamCards(members, selfID: "reader", company: "").isEmpty)
        for number in ["", "5", "50", "112", "122", "133", "144", "911", "499", "600", "5250",
                       "0525", "+525", "525 ", " 525", "5-25", "*525#", "525\n", "５２５", "5٢٥"] {
            precondition(cards([("bad", "Test", number)]).isEmpty)
        }
        precondition(cards([("low", "Anfang", "500"), ("high", "Ende", "599")]).count == 2)
        print("PASS: team 525/550, exact 500–599 range, own, ambiguous, invalid and unsafe entries excluded")

        let external = row(0)
        let both = snapshot("unchanged-odoo", [external] + team)
        try storage.replace(both)
        let first = try State(data: storage.data())
        let fetched = try allPages(first, size: 1)
        precondition(fetched == both.contacts && both.identifier(external) != both.identifier(team[0]))
        let malformed = Row(id: "team:bad", name: "Test", first_name: "", last_name: "",
                            company: "Beispiel GmbH", email: "", position: "", phones: [.init(label: "extension", value: "112")])
        try reject(.invalidSnapshot) { try storage.replace(snapshot("unsafe", [malformed])) }
        try reject(.invalidSnapshot) { try storage.replace(snapshot("own", team, user: "a")) }
        let changed = cards([("a", "Tina Neu", "526")])
        let reduced = snapshot("unchanged-odoo", [external] + changed)
        try storage.replace(reduced)
        let second = try State(data: storage.data())
        let delta = try second.batch(marker: first.marker, offset: 0, limit: 200)
        precondition(reduced.identifier(changed[0]) == both.identifier(team[0]))
        precondition(Array(delta.updated) == [1] && Array(delta.deleted) == [both.identifier(team[1])])
        try storage.replace(snapshot("unchanged-odoo", [external]))
        let final = try State(data: storage.data())
        let removal = try final.batch(marker: second.marker, offset: 0, limit: 200)
        precondition(final.snapshot?.contacts == [external] && removal.updated.isEmpty)
        precondition(Array(removal.deleted) == [both.identifier(team[0])])
        print("PASS: Odoo and team coexist, stable team ID after rename and reassignment, team-only deletion")
    }

    static func main() throws {
        // Never open the App Group, address book, network or any real account.
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let storage = OdooSnapshotFile(directory: root)
        defer { try? FileManager.default.removeItem(at: root) }
        func load(_ cache: State? = nil) throws -> State { try State(data: storage.data(), cached: cache) }

        try storage.clear()
        let absent = try load()
        precondition(absent.snapshot == nil && !absent.marker.isEmpty)
        let rows = (0..<3528).map { row($0) }
        let original = snapshot("first", rows)
        try storage.replace(original)
        let first = try load()
        let backup = try root.resourceValues(forKeys: [.isExcludedFromBackupKey])
        // macOS may report false for an already system-excluded temporary root.
        // Confirm that Foundation wrote the exclusion attribute in that case.
        let excluded = getxattr(root.path, "com.apple.metadata:com_apple_backup_excludeItem", nil, 0, 0, 0) > 0
        precondition(backup.isExcludedFromBackup == true || excluded)
        let saved = try storage.read()
        precondition(saved?.contacts == rows && first.marker != absent.marker)
        for size in [1, 113, 200, Int.max] {
            let fetched = try allPages(first, size: size)
            precondition(fetched == rows)
        }
        // An early enumeration can finish before the first file exists.
        var earlyMarker = absent.marker, earlyOffset = 0, earlyIndexes = [Int]()
        repeat {
            let batch = try first.batch(marker: earlyMarker, offset: earlyOffset, limit: 127)
            precondition(batch.deleted.isEmpty)
            earlyIndexes.append(contentsOf: batch.updated)
            earlyMarker = batch.marker; earlyOffset = batch.offset
            if !batch.moreComing { break }
        } while true
        precondition(earlyIndexes == Array(rows.indices) && earlyMarker == first.marker)
        print("PASS: activation race, empty provider anchor resumes all 3528 first-download contacts")
        let unchanged = try first.batch(marker: first.marker, offset: 0, limit: 50)
        precondition(unchanged.updated.isEmpty && unchanged.deleted.isEmpty && !unchanged.moreComing)
        try reject(.expiredPage) { _ = try first.page(marker: first.marker, offset: -1, limit: 25) }
        try reject(.expiredPage) { _ = try first.page(marker: first.marker, offset: Int.max, limit: 25) }
        try reject(.expiredAnchor) { _ = try first.batch(marker: Data(), offset: -1, limit: 25) }
        try reject(.invalidSnapshot) { try storage.replace(snapshot("a", [rows[0], rows[0]])) }
        try reject(.invalidSnapshot) { try storage.replace(snapshot("b", rows, tenant: "")) }
        try reject(.invalidSnapshot) { try storage.replace(snapshot("b", rows, user: "")) }
        try reject(.invalidSnapshot) { try storage.replace(snapshot("", rows)) }
        let preserved = try load(first)
        precondition(preserved.marker == first.marker)
        print("PASS: atomic snapshot, backup exclusion, deterministic 3528-row paging and invalid replacements")
        checkMapping(rows)

        // Reorder, delete 217, rename 2 and add 1. Replay the persisted journal
        // in batches that cross the boundary between deletions and updates.
        var edited = Array(rows.dropFirst(217).reversed())
        edited[0] = row(3527, renamed: true)
        edited[1] = row(3526, renamed: true)
        edited.append(row(4000))
        let replacement = snapshot("second", edited)
        try storage.replace(replacement)
        let second = try load(first)
        try reject(.expiredPage) { _ = try second.page(marker: first.marker, offset: 113, limit: 113) }
        precondition(original.identifier(rows[3527]) == replacement.identifier(edited[0]))
        var mirrored = Dictionary(uniqueKeysWithValues: rows.map { (original.identifier($0), $0) })
        var marker = first.marker, offset = 0, deletes = 0, updates = 0
        let interrupted = try second.batch(marker: marker, offset: 0, limit: 109)
        precondition(interrupted.moreComing)
        repeat {
            let batch = try second.batch(marker: marker, offset: offset, limit: 109)
            precondition(batch.deleted.count + batch.updated.count <= 109)
            for key in batch.deleted {
                let removed = mirrored.removeValue(forKey: key)
                precondition(removed != nil)
                deletes += 1
            }
            for index in batch.updated {
                let changed = edited[index]
                mirrored[replacement.identifier(changed)] = changed
                updates += 1
            }
            marker = batch.marker
            offset = batch.offset
            if !batch.moreComing { break }
        } while true
        precondition(marker == second.marker && offset == 0 && deletes == 217 && updates == 3)
        precondition(mirrored == Dictionary(uniqueKeysWithValues: edited.map { (replacement.identifier($0), $0) }))
        print("PASS: resumable batches of updates and deletions, stable identifiers and reordered source")

        // A complete, intentionally empty dataset must remove ALL remaining IDs.
        try storage.replace(snapshot("second", []))
        let empty = try load(second)
        let noRows = try allPages(empty, size: 31)
        precondition(noRows.isEmpty && empty.marker != second.marker)
        try reject(.expiredAnchor) { _ = try empty.batch(marker: first.marker, offset: 0, limit: 31) }
        try reject(.expiredAnchor) { _ = try empty.batch(marker: interrupted.marker, offset: interrupted.offset, limit: 31) }
        repeat {
            let batch = try empty.batch(marker: marker, offset: offset, limit: 31)
            for id in batch.deleted { mirrored.removeValue(forKey: id) }
            marker = batch.marker; offset = batch.offset
            if !batch.moreComing { break }
        } while true
        precondition(mirrored.isEmpty && marker == empty.marker)
        let otherTenant = snapshot("first", [rows[0]], tenant: "other")
        let otherUser = snapshot("first", [rows[0]], tenant: "other", user: "next")
        precondition(original.identifier(rows[0]) != otherTenant.identifier(rows[0]))
        precondition(otherTenant.identifier(rows[0]) != otherUser.identifier(rows[0]))
        try storage.replace(otherTenant)
        let tenantState = try load(empty)
        try reject(.expiredAnchor) { _ = try tenantState.batch(marker: empty.marker, offset: 0, limit: 31) }
        try storage.replace(otherUser)
        let userState = try load(tenantState)
        try reject(.expiredAnchor) { _ = try userState.batch(marker: tenantState.marker, offset: 0, limit: 31) }
        let written = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        precondition(written.count == 1)
        try Data("incomplete".utf8).write(to: written[0], options: .atomic)
        let unreadable = try storage.read()
        precondition(unreadable == nil)
        do { _ = try load(userState); preconditionFailure("Extension published corrupt cache") }
        catch is DecodingError {}
        try storage.replace(otherUser)
        let repaired = try storage.read()
        precondition(repaired?.contacts == otherUser.contacts)
        print("PASS: bad cache rejected by extension, repaired by complete host refresh")
        try storage.clear()
        try storage.clear()
        let cleared = try load(userState)
        let missing = try storage.read()
        precondition(missing == nil && cleared.snapshot == nil)
        try reject(.expiredPage) { _ = try cleared.page(marker: userState.marker, offset: 1, limit: 31) }
        try reject(.expiredAnchor) { _ = try cleared.batch(marker: userState.marker, offset: 0, limit: 31) }
        print("PASS: empty dataset, same generation with changed content, expired pages/anchors, tenant switch, account switch and logout")
        try checkTeamCards(storage)
    }
}
