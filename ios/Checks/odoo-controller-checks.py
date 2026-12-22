#!/usr/bin/env python3
"""Run the product's Odoo controller and snapshot logic without an Apple account or real contacts."""
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
source = (root / 'FonadoAI/OdooContactsController.swift').read_text()
# Compile the production controller on macOS, excluding only the platform and view wrappers.
before, ios = source.split('#if os(iOS) && !targetEnvironment(macCatalyst)', 1)
controller = ios[:ios.index('\n}\n', ios.index('final class OdooContactsController')) + 3]
controller = controller.replace('import SwiftUI', 'import Combine').replace('import ContactProvider', '')
controller = controller.replace('UserDefaults.standard', 'MemoryDefaults.shared')
storage = (root / 'OdooContacts/OdooContactSnapshot.swift').read_text()
start = storage.index('    static func sharedFile()')
end = storage.index('\n    }', start) + len('\n    }')
storage = storage[:start] + '''
    static func sharedFile() throws -> OdooSnapshotFile {
        OdooSnapshotFile(directory: URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true))
    }''' + storage[end:]
if 'UserDefaults.standard' in controller or 'containerURL(' in storage or 'import ContactProvider' in controller:
    raise RuntimeError("The test bindings need updating. Refusing to access production storage or Contacts.")

stubs = r'''
@MainActor final class MemoryDefaults {
    static let shared = MemoryDefaults()
    var values: [String: Any] = [:]
    func bool(forKey key: String) -> Bool { values[key] as? Bool ?? false }
    func data(forKey key: String) -> Data? { values[key] as? Data }
    func object(forKey key: String) -> Any? { values[key] }
    func set(_ value: Any?, forKey key: String) { values[key] = value }
    func removeObject(forKey key: String) { values.removeValue(forKey: key) }
}

@MainActor final class Gate {
    private var continuation: CheckedContinuation<Void, Never>?
    var waiting: Bool { continuation != nil }
    func stop() async { await withCheckedContinuation { continuation = $0 } }
    func release() { let saved = continuation; continuation = nil; saved!.resume() }
}

enum ContactProviderError: Error { case domainNotRegistered, deniedByUser, cannotEnumerate }
@MainActor final class ContactProviderManager {
    static var active = false, deny = false, failReset = false
    static var enabling: Gate?, signaling: Gate?
    static var events: [String] = []
    init() throws {}
    var isEnabled: Bool { Self.active }
    func enable() async throws {
        Self.events.append("enable")
        if let gate = Self.enabling { await gate.stop() }
        if Self.deny { throw ContactProviderError.deniedByUser }
        Self.active = true
    }
    func reset() async throws {
        Self.events.append("reset")
        if Self.failReset { throw ContactProviderError.cannotEnumerate }
    }
    func disable() async throws { Self.events.append("disable"); Self.active = false }
    func signalEnumerator() async throws {
        guard let complete = try OdooContactStore.read(), Self.active else {
            preconditionFailure("Signaled while unavailable or before publishing the complete snapshot")
        }
        if let gate = Self.signaling { await gate.stop() }
        Self.events.append("signal-\(complete.contacts.count)")
    }
}

@MainActor final class Source {
    let scope: OdooProviderScope
    var revision = "a", wrongTenant = false, denied = false
    var interrupt = false, changeGenerationOnce = false
    var offsets: [Int] = []
    var pageGate: Gate?, teamGate: Gate?
    var teamCalls = 0, teamDenied = false
    var names = ["525": "Mara Beispiel", "550": "Alex Muster"]
    func team() async throws -> [OdooProviderContact] {
        teamCalls += 1
        if let teamGate { await teamGate.stop() }
        if teamDenied { throw OdooExportError.denied }
        return names.keys.sorted().map { ext in
            OdooProviderContact(id: "team:" + ext, name: names[ext]!, first_name: "", last_name: "",
                                company: "Example", email: "", position: "",
                                phones: [.init(label: "extension", value: ext)])
        }
    }
    init(_ scope: OdooProviderScope) { self.scope = scope }
    func fetch(_ request: OdooDirectoryDownload.Request) async throws -> OdooDirectoryDownload.Page {
        precondition(request.tenant_id == scope.tenant)
        offsets.append(request.offset)
        if denied { throw OdooExportError.denied }
        precondition(request.offset == 0 ? request.generation == nil : request.generation == String(repeating: revision, count: 64))
        if request.offset > 0 {
            if let gate = pageGate { await gate.stop() }
            if interrupt { throw URLError(.networkConnectionLost) }
            if changeGenerationOnce { revision = "c"; changeGenerationOnce = false }
        }
        let row = OdooProviderContact(id: String(repeating: request.offset == 0 ? "1" : "2", count: 64),
            name: "Test \(revision) \(request.offset)", first_name: "Test", last_name: "", company: "Example",
            email: "", position: "", phones: [.init(label: "mobile", value: "+1202555018\(request.offset)")])
        return .init(schema_version: 1, tenant_id: wrongTenant ? "other" : scope.tenant, self_user_id: scope.account,
                     generation: String(repeating: revision, count: 64), total: 2, offset: request.offset, contacts: [row])
    }
    func bind(_ controller: OdooContactsController) {
        controller.bind(scope, company: "Synthetic " + scope.tenant, team: team, load: fetch)
    }
    func background(_ controller: OdooContactsController) async -> Bool {
        await controller.refreshInBackground(scope: scope, team: team, load: fetch)
    }
}
'''

tests = r'''
@main @MainActor
struct ControllerChecks {
    typealias Manager = ContactProviderManager
    typealias Controller = OdooContactsController
    static func wait(_ ready: () -> Bool) async throws {
        for _ in 0..<3000 {
            if ready() { return }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        preconditionFailure("Controller did not reach expected state")
    }
    static func empty(_ c: Controller) throws {
        let snapshot = try OdooContactStore.read()
        precondition(snapshot == nil && !c.enabled && c.count == nil && c.lastSync == nil)
        precondition(c.backgroundScope == nil && c.lastFullSync == nil)
        precondition(!c.cleanupPending && !Manager.active)
    }
    static func sync(_ c: Controller) async throws {
        if c.enabled { c.synchronize() } else { c.set(.odoo, enabled: true) }
        try await wait { !c.working }
    }
    static func change(_ c: Controller, _ source: Controller.Source, _ enabled: Bool) async throws {
        c.set(source, enabled: enabled)
        try await wait { !c.working }
    }
    static func main() async throws {
        let a = Source(.init(tenant: "office", account: "user"))
        let c = Controller()
        a.bind(c)
        c.synchronize(userInitiated: false)
        precondition(!c.working && a.offsets.isEmpty && Manager.events.isEmpty)
        a.interrupt = true
        try await sync(c)
        try empty(c)
        precondition(a.offsets == [0, 1] && !Manager.events.contains("enable") && c.error != nil)
        a.interrupt = false
        Manager.deny = true
        try await sync(c)
        try empty(c)
        precondition(c.error != nil && !Manager.events.contains("signal-2"))
        Manager.deny = false
        Manager.events = []
        try await sync(c)
        precondition(c.enabled && c.count == 2 && c.lastSync != nil && c.error == nil)
        precondition(Manager.events.contains("enable") && Manager.events.last == "signal-2")
        let first = try OdooContactStore.read()!
        precondition(first.tenantID == a.scope.tenant && first.accountID == a.scope.account && first.contacts.count == 2)
        print("PASS: explicit opt-in, interrupted initial page, system denial, activation with two complete pages")

        a.revision = "b"
        a.interrupt = true
        Manager.events = []
        try await sync(c)
        let retained = try OdooContactStore.read()!
        precondition(retained.contacts == first.contacts && retained.generation == first.generation)
        precondition(!Manager.events.contains("signal-2") && c.error != nil && c.enabled)
        a.interrupt = false
        a.offsets = []
        a.changeGenerationOnce = true
        try await sync(c)
        let retried = try OdooContactStore.read()!
        precondition(a.offsets == [0,1,0,1] && retried.contacts.allSatisfy { $0.name.hasPrefix("Test c ") })
        precondition(Manager.events.last == "signal-2")
        print("PASS: old full data retained on transport failure, changed generation retried from offset zero")

        a.denied = true
        try await sync(c)
        try empty(c)
        precondition(Manager.events.contains("reset") && Manager.events.contains("disable"))
        a.denied = false
        try await sync(c)
        precondition(c.enabled)
        Manager.active = false
        a.bind(c)
        try await wait { !c.working }
        try empty(c)
        try await sync(c)
        a.wrongTenant = true
        try await sync(c)
        try empty(c)
        a.wrongTenant = false
        print("PASS: removal on server denial, iOS permission withdrawal and mismatched tenant response")

        let enableGate = Gate()
        Manager.enabling = enableGate
        Manager.events = []
        c.set(.odoo, enabled: true)
        try await wait { enableGate.waiting }
        c.revoke()
        enableGate.release()
        try await wait { !c.working }
        try empty(c)
        precondition(c.company == nil && !Manager.events.contains("signal-2"))
        Manager.enabling = nil
        print("PASS: logout while the iOS enable request is suspended cannot publish data")

        a.bind(c)
        try await sync(c)
        let b = Source(.init(tenant: "branch", account: a.scope.account))
        let pageGate = Gate()
        a.pageGate = pageGate
        Manager.events = []
        c.synchronize()
        try await wait { pageGate.waiting }
        c.willSelect(b.scope)
        b.bind(c)
        let revoked = try OdooContactStore.read()
        precondition(revoked == nil && !c.enabled)
        pageGate.release()
        try await wait { !c.working }
        try empty(c)
        precondition(!Manager.events.contains("signal-2") && b.offsets.isEmpty)
        try await sync(c)
        let switched = try OdooContactStore.read()!
        precondition(switched.tenantID == b.scope.tenant && switched.accountID == b.scope.account)
        let d = Source(.init(tenant: b.scope.tenant, account: "another-user"))
        d.bind(c)
        try await wait { !c.working }
        try empty(c)
        precondition(d.offsets.isEmpty)
        print("PASS: delayed page cannot cross a tenant change, same-tenant user change requires explicit activation")

        try await sync(c)
        precondition(c.enabled)
        Manager.failReset = true
        let revokedCleanly = await c.revokeAndWait()
        precondition(!revokedCleanly && !c.working)
        let absent = try OdooContactStore.read()
        precondition(absent == nil && c.cleanupPending && !c.enabled && c.error != nil)
        Manager.failReset = false
        let restored = Controller()
        try await wait { !restored.working }
        try empty(restored)
        precondition(MemoryDefaults.shared.values.isEmpty)
        print("PASS: failed reset leaves no snapshot, cleanup survives restart and is retried")

        // No domain is allowed to survive loss of the saved user opt-in.
        try OdooContactStore.replace(first)
        Manager.active = true
        let orphan = Controller()
        try await wait { !orphan.working }
        try empty(orphan)
        let clean = Source(a.scope)
        clean.bind(orphan)
        try await sync(orphan)
        let originalStamp = orphan.lastSync!
        let originalData = try OdooContactStore.sharedFile().data()
        let reopened = Controller()
        Manager.events = []
        clean.bind(reopened)
        try await wait { !reopened.working }
        let unchanged = try OdooContactStore.sharedFile().data()
        precondition(reopened.enabled && reopened.count == 2 && reopened.lastSync! >= originalStamp)
        precondition(unchanged == originalData && !Manager.events.contains("enable"))
        let complete = await reopened.revokeAndWait()
        precondition(complete && !reopened.working)
        try empty(reopened)
        precondition(MemoryDefaults.shared.values.isEmpty)
        print("PASS: orphaned provider removed, valid saved binding reopens without another prompt, clean awaited logout")

        clean.bind(reopened)
        try await sync(reopened)
        try OdooContactStore.replace(switched)
        clean.offsets = []
        try await sync(reopened)
        try empty(reopened)
        precondition(clean.offsets.isEmpty)
        print("PASS: conflicting on-disk account scope is removed before another download")

        let source = Source(a.scope)
        // Build 20 stores only the tenant/account pair. Updating the app must
        // never cause an implicit team grant or a fresh system prompt.
        MemoryDefaults.shared.set(try JSONEncoder().encode(source.scope), forKey: "fonado.odoo.provider.enabled.v1")
        try OdooContactStore.replace(first)
        Manager.active = true
        Manager.events = []
        let upgraded = Controller()
        source.bind(upgraded)
        try await wait { !upgraded.working }
        precondition(upgraded.odooEnabled && !upgraded.teamEnabled && source.teamCalls == 0)
        precondition(!Manager.events.contains("enable") && upgraded.count == 2)
        precondition(!upgraded.includesTeamNumber("525", name: "Mara Beispiel", scope: source.scope))
        print("PASS: Build 20 migration preserves only the previous Odoo consent")

        source.offsets = []
        let gate = Gate()
        Manager.signaling = gate
        upgraded.set(.team, enabled: true)
        try await wait { gate.waiting }
        precondition(!upgraded.includesTeamNumber("525", name: "Mara Beispiel", scope: source.scope))
        gate.release()
        try await wait { !upgraded.working }
        Manager.signaling = nil
        precondition(upgraded.teamEnabled && upgraded.odooEnabled && upgraded.count == 4)
        precondition(source.offsets.isEmpty && !Manager.events.contains("enable"))
        let merged = try OdooContactStore.read()!
        precondition(merged.contacts.suffix(2).elementsEqual(first.contacts))
        precondition(upgraded.includesTeamNumber("525", name: "Mara Beispiel", scope: source.scope))
        precondition(!upgraded.includesTeamNumber("525", name: "Alex Muster", scope: source.scope))
        precondition(!upgraded.includesTeamNumber("525", name: "Mara Beispiel", scope: b.scope))
        precondition(!upgraded.includesTeamNumber("550", name: "Alex Muster",
                                                    scope: .init(tenant: source.scope.tenant, account: "wrong")))
        let cold = Controller()
        precondition(cold.includesTeamNumber("550", name: "Alex Muster", scope: source.scope))
        Manager.active = false
        precondition(!cold.includesTeamNumber("550", name: "Alex Muster", scope: source.scope))
        Manager.active = true
        print("PASS: team requires explicit consent and successful iOS signal, exact scope and name, including cold launch")

        source.names["525"] = "Mara Neu"
        source.names["550"] = nil
        upgraded.refreshTeamIfEnabled()
        try await wait { !upgraded.working }
        precondition(upgraded.count == 3 && source.offsets.isEmpty)
        precondition(!upgraded.includesTeamNumber("525", name: "Mara Beispiel", scope: source.scope))
        precondition(upgraded.includesTeamNumber("525", name: "Mara Neu", scope: source.scope))
        precondition(!upgraded.includesTeamNumber("550", name: "Alex Muster", scope: source.scope))
        let updated = try OdooContactStore.read()!
        precondition(updated.contacts.suffix(2).elementsEqual(first.contacts))
        let calls = source.teamCalls
        Manager.events = []
        try await change(upgraded, .team, false)
        let remaining = try OdooContactStore.read()!
        precondition(remaining.contacts == first.contacts && !upgraded.teamEnabled && upgraded.odooEnabled)
        precondition(!upgraded.includesTeamNumber("525", name: "Mara Neu", scope: source.scope))
        precondition(Manager.events == ["signal-2"] && source.teamCalls == calls && source.offsets.isEmpty)
        try await change(upgraded, .odoo, false)
        try empty(upgraded)
        print("PASS: team rename and deletion with unchanged Odoo data, offline partial removal, final disable")

        source.interrupt = true
        Manager.events = []
        try await change(upgraded, .team, true)
        precondition(upgraded.teamEnabled && !upgraded.odooEnabled && source.offsets.isEmpty)
        precondition(Manager.events == ["enable", "reset", "signal-1"])
        try await change(upgraded, .odoo, true)
        precondition(upgraded.teamEnabled && !upgraded.odooEnabled && upgraded.count == 1)
        precondition(upgraded.includesTeamNumber("525", name: "Mara Neu", scope: source.scope))
        source.interrupt = false
        try await change(upgraded, .odoo, true)
        precondition(upgraded.teamEnabled && upgraded.odooEnabled && upgraded.count == 3)
        source.offsets = []
        Manager.events = []
        try await change(upgraded, .odoo, false)
        precondition(upgraded.teamEnabled && !upgraded.odooEnabled && upgraded.count == 1)
        precondition(Manager.events == ["signal-1"] && source.offsets.isEmpty)
        source.teamDenied = true
        try await sync(upgraded)
        try empty(upgraded)
        precondition(!upgraded.includesTeamNumber("525", name: "Mara Neu", scope: source.scope))
        print("PASS: team-only activation, interrupted Odoo add, Odoo-only removal, global access revocation")

        source.teamDenied = false
        let delayedTeam = Gate()
        source.teamGate = delayedTeam
        Manager.events = []
        upgraded.set(.team, enabled: true)
        try await wait { delayedTeam.waiting }
        upgraded.revoke()
        delayedTeam.release()
        try await wait { !upgraded.working }
        try empty(upgraded)
        precondition(!Manager.events.contains("enable") && !Manager.events.contains("signal-1"))
        precondition(MemoryDefaults.shared.values.isEmpty)
        print("PASS: logout cancels delayed team activation without publishing or prompting")
        try await daily()
    }

    static func daily() async throws {
        let fg = Source(.init(tenant: "daily", account: "user"))
        let bg = Source(fg.scope)
        let first = Controller()
        Manager.events = []
        let absent = await bg.background(first)
        precondition(!absent && bg.teamCalls == 0 && bg.offsets.isEmpty && Manager.events.isEmpty)
        var notices = 0
        first.onDailyScheduleChanged = { notices += 1 }
        fg.bind(first)
        try await change(first, .team, true)
        precondition(first.lastFullSync != nil && first.backgroundScope == fg.scope && notices == 1)
        Manager.events = []
        let teamOnly = await bg.background(first)
        precondition(teamOnly && bg.teamCalls == 1 && bg.offsets.isEmpty && Manager.events == ["signal-2"])
        try await change(first, .odoo, true)
        precondition(first.lastFullSync == nil && first.lastSync != nil && notices == 3)
        precondition(fg.offsets == [0, 1] && bg.offsets.isEmpty)
        try await sync(first)
        let initialFull = first.lastFullSync!
        first.refreshTeamIfEnabled()
        try await wait { !first.working }
        precondition(first.lastFullSync == initialFull && notices == 5)
        print("PASS: no background activation, team-only opt-in, selection and partial refresh preserve full-sync semantics")

        let cold = Controller()
        precondition(cold.company == nil && cold.backgroundScope == fg.scope && cold.lastFullSync == initialFull)
        let foreign = Source(.init(tenant: "other", account: fg.scope.account))
        let otherUser = Source(.init(tenant: fg.scope.tenant, account: "other"))
        let wrongTenant = await foreign.background(cold)
        let wrongUser = await otherUser.background(cold)
        precondition(!wrongTenant && !wrongUser && foreign.teamCalls == 0 && otherUser.teamCalls == 0)
        precondition(foreign.offsets.isEmpty && otherUser.offsets.isEmpty && cold.backgroundScope == fg.scope)
        Manager.events = []
        bg.revision = "b"
        bg.names["525"] = "Mara Update"
        let completed = await bg.background(cold)
        let updated = try OdooContactStore.read()!
        precondition(completed && cold.company == nil && Manager.events == ["signal-4"])
        precondition(bg.teamCalls == 2 && bg.offsets == [0, 1] && cold.lastFullSync! > initialFull)
        precondition(updated.contacts.first?.name == "Mara Update" && updated.contacts.last?.name == "Test b 1")
        precondition(cold.includesTeamNumber("525", name: "Mara Update", scope: fg.scope))
        print("PASS: saved scope survives cold launch, rejects wrong tenant and account, refreshes both sources without bind or enable")

        let original = try OdooContactStore.sharedFile().data()
        let previous = cold.lastFullSync
        Manager.events = []
        bg.revision = "c"
        bg.names["525"] = "Mara New"
        bg.interrupt = true
        let offline = await bg.background(cold)
        let intact = try OdooContactStore.sharedFile().data()
        precondition(!offline && original == intact && cold.lastFullSync == previous && cold.error != nil)
        precondition(cold.backgroundScope == fg.scope && Manager.events.isEmpty)
        fg.offsets = []
        fg.bind(cold)
        try await wait { !cold.working }
        precondition(fg.offsets == [0, 1] && cold.lastFullSync! > previous! && cold.error == nil)
        print("PASS: offline second page publishes no team subset, foreground retries immediately with its own loaders")

        bg.interrupt = false
        let interrupted = Gate()
        bg.pageGate = interrupted
        let baseline = try OdooContactStore.sharedFile().data()
        let beforeExpiry = cold.lastFullSync
        Manager.events = []
        let pending = Task { await bg.background(cold) }
        try await wait { interrupted.waiting }
        let duplicate = await bg.background(cold)
        fg.offsets = []
        cold.synchronize()
        cold.set(.team, enabled: false)
        pending.cancel()
        interrupted.release()
        let expired = await pending.value
        bg.pageGate = nil
        let preserved = try OdooContactStore.sharedFile().data()
        precondition(!expired && !duplicate && fg.offsets.isEmpty && baseline == preserved)
        precondition(!cold.working && cold.lastFullSync == beforeExpiry && cold.error == nil && Manager.events.isEmpty)
        precondition(cold.backgroundScope == fg.scope && cold.teamEnabled && cold.odooEnabled)
        print("PASS: expiration cancels the queued download, keeps consent and data, concurrent operations cannot race")

        let pausedSignal = Gate()
        Manager.signaling = pausedSignal
        let publishing = Task { await bg.background(cold) }
        try await wait { pausedSignal.waiting }
        publishing.cancel()
        pausedSignal.release()
        let unconfirmed = await publishing.value
        Manager.signaling = nil
        precondition(!unconfirmed && cold.lastFullSync == beforeExpiry && cold.backgroundScope == fg.scope)
        let retry = Controller()
        precondition(!retry.cleanupPending && retry.backgroundScope == fg.scope)
        precondition(!retry.includesTeamNumber("525", name: "Mara New", scope: fg.scope))
        precondition(!retry.includesTeamNumber("525", name: "Mara Beispiel", scope: fg.scope))
        let written = try OdooContactStore.sharedFile().data()
        Manager.events = []
        let signaled = await bg.background(retry)
        let confirmed = try OdooContactStore.sharedFile().data()
        precondition(signaled && written == confirmed && Manager.events == ["signal-4"])
        precondition(retry.includesTeamNumber("525", name: "Mara New", scope: fg.scope))
        print("PASS: termination during iOS signaling retains the complete generation and re-signals it on cold launch")

        fg.bind(retry)
        try await wait { !retry.working }
        var schedules = [OdooProviderScope?]()
        retry.onDailyScheduleChanged = { [weak retry] in schedules.append(retry?.backgroundScope) }
        try await change(retry, .team, false)
        precondition(retry.lastFullSync == nil && retry.odooEnabled && !retry.teamEnabled)
        bg.offsets = []
        let oldTeamCalls = bg.teamCalls
        let odooOnly = await bg.background(retry)
        precondition(odooOnly && bg.teamCalls == oldTeamCalls && bg.offsets == [0, 1] && retry.lastFullSync != nil)
        let logout = Gate()
        bg.pageGate = logout
        Manager.events = []
        let late = Task { await bg.background(retry) }
        try await wait { logout.waiting }
        retry.revoke()
        let immediatelyRemoved = try OdooContactStore.read()
        precondition(immediatelyRemoved == nil && retry.backgroundScope == nil && retry.lastFullSync == nil)
        precondition(schedules == [fg.scope, fg.scope, nil])
        logout.release()
        let stale = await late.value
        bg.pageGate = nil
        try await wait { !retry.working }
        try empty(retry)
        precondition(!stale && Manager.events == ["reset", "disable"])
        print("PASS: Odoo-only selection, scheduling notifications, logout removes storage before delayed page resumes")

        fg.bind(retry)
        try await change(retry, .team, true)
        Manager.events = []
        bg.teamDenied = true
        let denied = await bg.background(retry)
        try empty(retry)
        precondition(!denied && Manager.events == ["reset", "disable"])
        try await change(retry, .odoo, true)
        bg.offsets = []
        Manager.events = []
        Manager.active = false
        let disabled = await bg.background(retry)
        try empty(retry)
        precondition(!disabled && bg.offsets.isEmpty && Manager.events == ["reset"])
        precondition(MemoryDefaults.shared.values.isEmpty)
        print("PASS: server denial and disabled system provider stop scheduling, never prompt and clear snapshots")
    }
}
'''

with tempfile.TemporaryDirectory(prefix='fonado-odoo-controller-') as tmp:
    work = Path(tmp)
    swift = work / 'ControllerChecks.swift'
    swift.write_text(before + controller + stubs + tests)
    shared = work / 'Snapshot.swift'
    shared.write_text(storage)
    binary = work / 'checks'
    subprocess.run(['xcrun', 'swiftc', '-swift-version', '5', '-parse-as-library',
                    '-module-cache-path', work / 'modules', swift, shared, '-o', binary], check=True)
    subprocess.run([binary, work / 'synthetic-group'], cwd=work, check=True, timeout=30)
