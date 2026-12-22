import Foundation

@main
struct TeamDirectoryChecks {
    @MainActor
    static func main() async throws {
        let context = TeamContext(tenantID: "alpha", accountID: "owner", sessionID: UUID())
        let json = #"{"schema_version":1,"tenant_id":"alpha","tenant_name":"Alpha GmbH","revision":3,"self_user_id":"owner","members":[{"id":"anna","name":"Anna Müller","email":"anna@example.at","extension":"101","personal_device_count":2,"personal_devices":[]},{"id":"owner","name":"owner@example.at","email":"owner@example.at","extension":null,"personal_device_count":0,"personal_devices":[]}]}"#
        let snapshot = try JSONDecoder().decode(TeamSnapshot.self, from: Data(json.utf8)).validated(for: context)
        let enrichedJSON = json.replacingOccurrences(of: "\"extension\":\"101\"", with: "\"extension\":\"101\",\"position\":\"Vertrieb\",\"mobile_number\":\"+43 664 1234567\"")
        let enriched = try JSONDecoder().decode(TeamSnapshot.self, from: Data(enrichedJSON.utf8)).validated(for: context)
        precondition(enriched.members[0].position == "Vertrieb")
        precondition(enriched.members[0].mobileNumber == "+43 664 1234567")
        precondition(enriched.members[0].matches("Vertrieb 664"))
        precondition(enriched.members[0].callContact(tenantID: "alpha")?.role == "Vertrieb")
        precondition(snapshot.members[0].position == nil && snapshot.members[0].mobileNumber == nil)
        let anna = snapshot.members[0]
        do {
            let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: file) }
            let now = Date(timeIntervalSince1970: 100000)
            let selection = ["tenant_id":"alpha", "account_id":"owner", "endpoint_id":"ep"]
            let scope = IncomingTeamNames.Scope(selection: selection, endpoint: "ep", device: "device")!
            let binding = ["tenant_id":"alpha", "endpoint_id":"ep", "device_id":"device"]
            precondition(scope.matches(binding) && !scope.matches(nil))
            for key in binding.keys {
                var other = binding
                other[key] = "changed"
                precondition(!scope.matches(other))
            }
            let names = IncomingTeamNames(file: file)
            names.replace(with: enriched, scope: scope, now: now)
            let data = try String(contentsOf: file, encoding: .utf8)
            precondition(!data.contains("@") && !data.contains("664") && !data.contains("Vertrieb"))
            let cold = IncomingTeamNames(file: file)
            precondition(cold.contact("101", scope: scope, now: now)?.name == anna.name)
            for number in ["+101", "0101", "1010", "anonymous", "+43664101"] {
                precondition(cold.contact(number, scope: scope, now: now) == nil)
            }
            for seconds in [-1, 86400] {
                precondition(cold.contact("101", scope: scope, now: now.addingTimeInterval(Double(seconds))) == nil)
            }
            precondition(IncomingTeamNames.Scope(selection: selection, endpoint:"wrong", device:"device") == nil)
            for key in ["tenant_id", "endpoint_id", "account_id", "device_id"] {
                var other = selection
                other[key] = "changed"
                let otherScope = IncomingTeamNames.Scope(selection: other, endpoint: other["endpoint_id"]!,
                                                         device: other["device_id"] ?? "device")!
                precondition(cold.contact("101", scope: otherScope, now: now) == nil)
            }
            let same = TeamMember(id: "other", name: "Test", email: "other@example.invalid",
                                  number: "101", personalDeviceCount: 0, personalDevices: [])
            let duplicate = TeamSnapshot(schemaVersion: 1, tenantID: "alpha", tenantName: "Test", revision: 5,
                                         selfUserID: "owner", members: [anna, same])
            let directory = TeamDirectory()
            directory.setContext(context)
            directory.didLoadTeam = { _, received in
                if let received { cold.replace(with: received, scope: scope, now: now) }
                else { cold.clear() }
            }
            for code: URLError.Code in [.timedOut, .networkConnectionLost, .notConnectedToInternet,
                                        .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed] {
                await directory.refresh { enriched }
                await directory.refresh { throw URLError(code) }
                precondition(directory.snapshot == nil && directory.errorMessage != nil)
                precondition(cold.contact("101", scope: scope, now: now)?.name == anna.name)
                precondition(cold.contact("101", scope: scope, now: now.addingTimeInterval(86400)) == nil)
            }
            for error: Error in [URLError(.userAuthenticationRequired), URLError(.serverCertificateUntrusted),
                                 URLError(.badServerResponse), TeamDirectoryError.invalidResponse] {
                await directory.refresh { enriched }
                cold.offlineScope = scope
                await directory.refresh { throw error }
                precondition(cold.offlineScope == nil && cold.contact("101", scope: scope, now: now) == nil)
                precondition(!FileManager.default.fileExists(atPath: file.path))
            }
            print("PASS: transport failures preserve display names only, invalid or denied responses invalidate them")
            cold.replace(with: duplicate, scope: scope, now: now)
            precondition(IncomingTeamNames(file: file).contact("101", scope: scope, now: now) == nil)
            cold.replace(with: enriched, scope: scope, now: now)
            cold.clear()
            precondition(cold.contact("101", scope: scope, now: now) == nil && !FileManager.default.fileExists(atPath: file.path))
            print("PASS: minimal caller cache, cold start, expiry, exact match, duplicate removal, binding and logout")
        }
        precondition(anna.matches("MULLER"))
        precondition(anna.matches("  Anna 101 "))
        precondition(anna.matches("EXAMPLE.AT"))
        precondition(anna.matches(" "))
        precondition(!anna.matches("Anna 999"))
        precondition(anna.callContact(tenantID: "alpha")?.number == "101")
        precondition(anna.callContact(tenantID: "alpha")?.id != anna.callContact(tenantID: "beta")?.id)
        precondition(snapshot.members[1].callContact(tenantID: "alpha") == nil)
        precondition(snapshot.resolvedContact(number: "101")?.name == "Anna Müller")
        precondition(snapshot.resolvedContact(number: "1") == nil)
        precondition(snapshot.resolvedContact(number: "+43101") == nil)
        precondition(snapshot.members.count == 2) // Two personal devices are never two extra people.
        for malformed in [
            json.replacingOccurrences(of: "\"alpha\"", with: "\"beta\""),
            json.replacingOccurrences(of: "\"self_user_id\":\"owner\"", with: "\"self_user_id\":\"other\""),
            json.replacingOccurrences(of: "\"schema_version\":1", with: "\"schema_version\":2"),
            json.replacingOccurrences(of: "\"extension\":\"101\"", with: "\"extension\":\"sip:secret@host\""),
            json.replacingOccurrences(of: "\"extension\":\"101\"", with: "\"extension\":\"0101\""),
            json.replacingOccurrences(of: "\"id\":\"anna\"", with: "\"id\":\"owner\""),
            json.replacingOccurrences(of: "\"personal_devices\":[]", with: "\"personal_devices\":[{\"id\":\"private\",\"name\":\"Mac\"}]")
        ] {
            do {
                _ = try JSONDecoder().decode(TeamSnapshot.self, from: Data(malformed.utf8)).validated(for: context)
                preconditionFailure("Unsafe response accepted")
            } catch { }
        }
        // The account may deliver history (including its offline cache) before
        // the team arrives. The same row must follow changes without a new call.
        let history = CloudHistoryPayload(schema_version: 1, tenant_id: context.tenantID,
            self_user_id: context.accountID, revision: 1, not_modified: false,
            collector_available: true, last_collected_at: 1700000100, entries: [
                .init(id: UUID().uuidString, number: "101", incoming: true, started_at: 1700000003, duration_seconds: 0, outcome: "missed"),
                .init(id: UUID().uuidString, number: "101", incoming: true, started_at: 1700000002, duration_seconds: 0, outcome: "missed"),
                .init(id: UUID().uuidString, number: "101", incoming: false, started_at: 1700000001, duration_seconds: 12, outcome: "completed"),
                .init(id: UUID().uuidString, number: "101", incoming: true, started_at: 1700000000, duration_seconds: 17, outcome: "completed")
            ])
        let rows = try history.validated(tenant: context.tenantID, user: context.accountID)
        let raw = rows[0].contact
        let recentTeam = TeamDirectory()
        recentTeam.setContext(context)
        precondition(recentTeam.recentContact(raw, context: context) == raw)
        await recentTeam.refresh { snapshot }
        let missed = RecentCallDay.sections(rows, missedOnly: true)
        precondition(missed.count == 1 && missed[0].groups.count == 1 && missed[0].groups[0].calls.count == 2)
        for row in rows {
            let display = recentTeam.recentContact(row.contact, context: context)
            precondition(display.name == "Anna Müller" && display.number == "101" && display.id == row.contact.id)
            precondition(row.contact.name == "101" && UUID(uuidString: display.id) == row.id)
        }
        for other in [nil, TeamContext(tenantID: "beta", accountID: "owner", sessionID: context.sessionID),
                      TeamContext(tenantID: "alpha", accountID: "different", sessionID: context.sessionID),
                      TeamContext(tenantID: "alpha", accountID: "owner", sessionID: UUID())] {
            precondition(recentTeam.recentContact(raw, context: other) == raw)
        }
        for number in ["anonymous", "100", "0101", "*101", "+101", "+436641234101"] {
            let contact = Contact(id: "test", name: number, role: "Anruf", number: number)
            precondition(recentTeam.recentContact(contact, context: context) == contact)
        }
        let named = Contact(id: "old", name: "Original", role: "Anruf", number: "101")
        precondition(recentTeam.recentContact(named, context: context) == named)
        let replacement = TeamMember(id: "b", name: "Bea Berger", email: "b@example.invalid",
                                     number: "101", personalDeviceCount: 0, personalDevices: [])
        func changedTeam(_ updated: [TeamMember]) -> TeamSnapshot {
            TeamSnapshot(schemaVersion: 1, tenantID: "alpha", tenantName: "Alpha", revision: 4,
                         selfUserID: "owner", members: [snapshot.members[1]] + updated)
        }
        await recentTeam.refresh { changedTeam([anna, replacement]) }
        precondition(recentTeam.recentContact(raw, context: context) == raw)
        await recentTeam.refresh { changedTeam([replacement]) }
        precondition(recentTeam.recentContact(raw, context: context).name == "Bea Berger")
        await recentTeam.refresh { throw TeamDirectoryError.invalidResponse }
        precondition(recentTeam.recentContact(raw, context: context) == raw)
        await recentTeam.refresh { snapshot }
        recentTeam.setContext(nil)
        precondition(recentTeam.recentContact(raw, context: context) == raw)
        print("PASS: recent internal calls and missed groups use the current unique team name without altering IDs or callback numbers")
        print("PASS: late team, reassignment, duplicates, unknown and anonymous calls, external suffixes, failed refresh and session isolation")

        let directory = TeamDirectory()
        directory.setContext(context)
        await directory.refresh { snapshot }
        precondition(directory.members(matching: "101").map(\.id) == ["anna"])
        precondition(!directory.isLoading && directory.errorMessage == nil)

        let david = TeamMember(id: "d", name: "Dávid Berger", email: "d@example.at", number: "510", personalDeviceCount: 1, personalDevices: [])
        let selfMember = TeamMember(id: "owner", name: "David Owner", email: "o@example.at", number: "511", personalDeviceCount: 1, personalDevices: [])
        let noNumber = TeamMember(id: "n", name: "David Other", email: "n@example.at", number: nil, personalDeviceCount: 0, personalDevices: [])
        let team = TeamSnapshot(schemaVersion: 1, tenantID: "alpha", tenantName: "Alpha", revision: 4, selfUserID: "owner",
                                members: [selfMember, noNumber, david, anna])
        await directory.refresh { team }
        for query in ["dav", "DÁV", "51", "berg 510", "  David  "] {
            precondition(directory.transferMembers(matching: query, tenantID: "alpha") == [david])
        }
        precondition(directory.transferMembers(matching: "dav", tenantID: "beta").isEmpty)
        precondition(directory.transferMembers(matching: "", tenantID: "alpha").isEmpty)
        for blank in ["", "  "] {
            precondition(directory.transferMembers(matching: blank, tenantID: "alpha", showOnEmpty: true) == [anna, david])
            precondition(directory.transferMembers(matching: blank, tenantID: "beta", showOnEmpty: true).isEmpty)
            precondition(directory.transferMembers(matching: blank, tenantID: nil, showOnEmpty: true).isEmpty)
        }
        let selected = david.callContact(tenantID: "alpha")!
        precondition(directory.transferMember(for: selected, tenantID: "alpha") == david)
        precondition(directory.transferMember(for: selected, tenantID: "beta") == nil)
        precondition(directory.transferMember(for: selfMember.callContact(tenantID: "alpha")!, tenantID: "alpha") == nil)
        let stale = Contact(id: selected.id, name: selected.name, role: selected.role, number: "512")
        precondition(directory.transferMember(for: stale, tenantID: "alpha") == nil)
        let foreign = david.callContact(tenantID: "beta")!
        let own = selfMember.callContact(tenantID: "alpha")!
        let external = Contact(id: "external", name: "Extern", role: "", number: "+43123456789")
        let favorites = [selected, stale, foreign, own, external]
        precondition(directory.transferChoice(selected, tenantID: "alpha", favorites: []) == selected)
        precondition(directory.transferChoice(selected, tenantID: "beta", favorites: favorites) == nil)
        for invalid in [foreign, own, stale] {
            precondition(directory.transferChoice(invalid, tenantID: "alpha", favorites: favorites) == nil)
        }
        precondition(directory.transferChoice(external, tenantID: nil, favorites: favorites) == external)
        precondition(directory.transferChoice(external, tenantID: "alpha", favorites: []) == nil)

        // The entire team remains accessible in a scrollable picker. A reassigned
        // extension must not turn a selected person into a call to someone else.
        let others = (0..<8).map { index in
            TeamMember(id: "other\(index)", name: "Test \(index)", email: "test\(index)@example.invalid",
                       number: String(510 + index), personalDeviceCount: 1, personalDevices: [])
        }
        await directory.refresh {
            TeamSnapshot(schemaVersion: 1, tenantID: "alpha", tenantName: "Alpha", revision: 5, selfUserID: "owner",
                         members: [snapshot.members[1]] + others)
        }
        precondition(directory.transferMembers(matching: "", tenantID: "alpha", showOnEmpty: true) == others)
        precondition(directory.transferMembers(matching: "510", tenantID: "alpha", showOnEmpty: true) == [others[0]])
        precondition(directory.transferChoice(selected, tenantID: "alpha", favorites: favorites) == nil)
        await directory.refresh { snapshot }
        precondition(directory.transferMember(for: selected, tenantID: "alpha") == nil)
        precondition(directory.transferChoice(selected, tenantID: "alpha", favorites: favorites) == nil)
        print("PASS: transfer picker lists all eligible colleagues, filters by name or extension and rejects stale or foreign selections")

        // A different tenant/login invalidates rows synchronously, including delayed old responses.
        var reply: CheckedContinuation<TeamSnapshot, Error>?
        let oldRequest = Task { @MainActor in
            await directory.refresh { try await withCheckedThrowingContinuation { reply = $0 } }
        }
        while reply == nil { await Task.yield() }
        let annaContact = anna.callContact(tenantID: "alpha")!
        precondition(directory.transferChoice(annaContact, tenantID: "alpha", favorites: [annaContact]) == nil)
        precondition(directory.transferChoice(external, tenantID: "alpha", favorites: favorites) == external)
        directory.setContext(TeamContext(tenantID: "beta", accountID: "owner", sessionID: UUID()))
        precondition(directory.snapshot == nil && !directory.isLoading)
        reply?.resume(returning: snapshot)
        await oldRequest.value
        precondition(directory.snapshot == nil)

        directory.setContext(context)
        reply = nil
        let firstRefresh = Task { @MainActor in
            await directory.refresh { try await withCheckedThrowingContinuation { reply = $0 } }
        }
        while reply == nil { await Task.yield() }
        await directory.refresh { snapshot }
        reply?.resume(throwing: TeamDirectoryError.invalidResponse)
        await firstRefresh.value
        precondition(directory.snapshot == snapshot && directory.errorMessage == nil)

        await directory.refresh { throw TeamDirectoryError.invalidResponse }
        precondition(directory.snapshot == nil && directory.errorMessage != nil && !directory.isLoading)
        precondition(directory.transferMembers(matching: "", tenantID: "alpha", showOnEmpty: true).isEmpty)
        precondition(directory.transferChoice(annaContact, tenantID: "alpha", favorites: [annaContact]) == nil)
        await directory.refresh { throw CancellationError() }
        precondition(!directory.isLoading)
        await directory.refresh { snapshot }
        var writes = 0
        await directory.saveName { writes += 1; throw TeamDirectoryError.invalidResponse }
        precondition(writes == 1 && directory.nameError != nil && !directory.isSavingName)
        directory.setContext(nil)
        precondition(directory.snapshot == nil && directory.nameError == nil)
        await directory.refresh { preconditionFailure("Signed-out request") }
        print("PASS: shared Team decoding/search, user-owned devices, extension calls, tenant/login isolation, response races, cancellation and name errors")
    }
}
