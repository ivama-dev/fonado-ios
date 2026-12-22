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
    static var enabling: Gate?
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
        Self.events.append("signal-\(complete.contacts.count)")
    }
}

@MainActor final class Source {
    let scope: OdooProviderScope
    var revision = "a", wrongTenant = false, denied = false
    var interrupt = false, changeGenerationOnce = false
    var offsets: [Int] = []
    var pageGate: Gate?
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
        controller.bind(scope, company: "Synthetic " + scope.tenant, load: fetch)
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
        precondition(!c.cleanupPending && !Manager.active)
    }
    static func sync(_ c: Controller) async throws {
        c.synchronize()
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
        c.synchronize()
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
