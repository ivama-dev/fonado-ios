#!/usr/bin/env python3
"""Verify the contact schedule and both app manifests, without accounts or device access."""
from pathlib import Path
import plistlib
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
app = (root / "FonadoAI/FonadoAIApp.swift").read_text()
ids = {"ai.fonado.ios.contacts.daily", "ai.fonado.ios.contacts.retry"}
for relative in ("FonadoAI/Info.plist", "Configuration/CarPlay-Info.plist"):
    info = plistlib.loads((root / relative).read_bytes())
    assert sorted(info["BGTaskSchedulerPermittedIdentifiers"]) == sorted(ids)
    assert {"audio", "voip", "processing", "fetch"} <= set(info["UIBackgroundModes"])
    assert {"INStartCallIntent", "INStartAudioCallIntent"} <= set(info["NSUserActivityTypes"])
    if "CarPlay" in relative:
        scenes = info["UIApplicationSceneManifest"]["UISceneConfigurations"]
        assert scenes["CPTemplateApplicationSceneSessionRoleApplication"][0]["UISceneDelegateClassName"].endswith("FonadoCarPlaySceneDelegate")
launch = app.split("didFinishLaunchingWithOptions", 1)[1].split("dailyContacts.register()", 1)[0]
assert all(marker in launch for marker in ["TeamPreview.enabled", "XCTestConfigurationFilePath", "XCODE_RUNNING_FOR_PREVIEWS"])
assert app.count("dailyContacts.register()") == 1 and "customer.attach(phone: phone)" in app
print("PASS: both manifests, launch registration, preview/test guards, VoIP and CarPlay", flush=True)

product = app.split("import BackgroundTasks", 1)[1].split("\n#endif", 1)[0]
assert "final class DailyContactScheduler" in product
assert all('"' + identifier + '"' in product for identifier in ids)

account = r'''
import Foundation
struct OdooProviderScope: Equatable { let account: String }
@MainActor final class Contacts {
    var backgroundScope: OdooProviderScope?
    var lastFullSync: Date?
    var onDailyScheduleChanged: (() -> Void)?
    func changed() { onDailyScheduleChanged?() }
}
@MainActor final class CustomerAccount {
    let odooContacts = Contacts()
    var started = 0, cancelled = 0
    var succeed = false, hold = false
    func refreshContactsInBackground() async -> Bool {
        started += 1
        while hold && !Task.isCancelled { try? await Task.sleep(nanoseconds: 1_000_000) }
        if Task.isCancelled { cancelled += 1; return false }
        if succeed { odooContacts.lastFullSync = Date(); odooContacts.changed() }
        return succeed
    }
}
'''

bindings = r'''
@MainActor final class MemoryDefaults {
    static let shared = MemoryDefaults()
    var data = [String: Date]()
    func object(forKey key: String) -> Any? { data[key] }
    func set(_ value: Date, forKey key: String) { data[key] = value }
    func removeObject(forKey key: String) { data[key] = nil }
}
class BGTask {
    var expirationHandler: (@Sendable () -> Void)?
    var results = [Bool]()
    func setTaskCompleted(success: Bool) {
        precondition(results.isEmpty, "task finished twice")
        results.append(success)
    }
}
final class BGProcessingTask: BGTask {}
final class BGAppRefreshTask: BGTask {}
class BGTaskRequest {
    let identifier: String
    var earliestBeginDate: Date?
    init(identifier: String) { self.identifier = identifier }
}
final class BGProcessingTaskRequest: BGTaskRequest {
    var requiresNetworkConnectivity = false, requiresExternalPower = true
}
final class BGAppRefreshTaskRequest: BGTaskRequest {}
final class BGTaskScheduler: @unchecked Sendable {
    static let shared = BGTaskScheduler()
    private let lock = NSLock()
    private var requests = [String: BGTaskRequest]()
    private var submits = 0, cancellations = 0
    private var failNext = false
    var count: Int { lock.withLock { submits } }
    var removed: Int { lock.withLock { cancellations } }
    var pending: [String: BGTaskRequest] { lock.withLock { requests } }
    func rejectOne() { lock.withLock { failNext = true } }
    @MainActor var handlers = [String: (BGTask) -> Void]()
    @MainActor func register(forTaskWithIdentifier id: String, using queue: DispatchQueue?,
                            launchHandler: @escaping (BGTask) -> Void) -> Bool {
        precondition(handlers[id] == nil && queue?.label == DispatchQueue.main.label)
        handlers[id] = launchHandler
        return true
    }
    @MainActor func deliver(_ id: String) -> BGTask {
        lock.withLock { requests[id] = nil }
        let task: BGTask = id == DailyContactScheduler.processingID ? BGProcessingTask() : BGAppRefreshTask()
        handlers[id]!(task)
        return task
    }
    func submit(_ request: BGTaskRequest) throws {
        if let daily = request as? BGProcessingTaskRequest {
            precondition(daily.requiresNetworkConnectivity && !daily.requiresExternalPower)
        }
        try lock.withLock {
            if failNext { failNext = false; throw URLError(.notConnectedToInternet) }
            submits += 1
            requests[request.identifier] = request
        }
    }
    func submitTaskRequest(_ request: BGTaskRequest) async throws { try submit(request) }
    func cancel(taskRequestWithIdentifier id: String) {
        lock.withLock { requests[id] = nil; cancellations += 1 }
    }
}
'''

checks = r'''
@main @MainActor enum Check {
    typealias Scheduler = DailyContactScheduler
    typealias Plan = Scheduler.Plan
    static let daily = Scheduler.processingID, backup = Scheduler.refreshID
    static let system = BGTaskScheduler.shared
    static func wait(_ condition: () -> Bool, line: Int = #line) async {
        for _ in 0..<3000 {
            if condition() { return }
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        preconditionFailure("timeout at line \(line)")
    }
    static func main() async {
        let now = Date(), nextDay = now.addingTimeInterval(86400)
        let retry = now.addingTimeInterval(7200)
        let normal = Plan.enabled(processing: nextDay, refresh: nextDay.addingTimeInterval(7200))
        precondition(Plan.make(enabled: false, lastFullSync: now, retry: retry, now: now) == .disabled)
        precondition(Plan.make(enabled: true, lastFullSync: now, retry: nil, now: now) == normal)
        precondition(Plan.make(enabled: true, lastFullSync: now, retry: nil, now: retry) == normal)
        precondition(!normal.due(at: now) && normal.due(at: nextDay))
        precondition(Plan.make(enabled: true, lastFullSync: nextDay, retry: nil, now: now).due(at: now))
        precondition(Plan.make(enabled: true, lastFullSync: nil, retry: nil, now: now).due(at: now))
        precondition(Plan.make(enabled: true, lastFullSync: nil, retry: retry, now: now) == .enabled(processing: retry, refresh: retry))

        let customer = CustomerAccount(), provider = customer.odooContacts
        let scheduler = Scheduler(customer: customer)
        scheduler.register()
        scheduler.register()
        precondition(system.handlers.count == 2)
        await wait { system.removed == 2 }
        precondition(system.pending.isEmpty)
        let user = OdooProviderScope(account: "example")
        provider.backgroundScope = user
        provider.lastFullSync = now
        provider.changed()
        await wait { system.pending.count == 2 }
        precondition(system.pending[daily] is BGProcessingTaskRequest && system.pending[backup] is BGAppRefreshTaskRequest)
        precondition(system.pending[daily]?.earliestBeginDate == nextDay)
        precondition(system.pending[backup]?.earliestBeginDate == nextDay.addingTimeInterval(7200))
        for _ in 0..<10 { provider.changed() }
        let early = system.deliver(backup)
        await wait { early.results == [true] }
        precondition(customer.started == 0 && system.pending.count == 2 && system.count == 4)
        print("PASS: register once, no work when disabled or early, fixed 24h and 26h windows")

        provider.lastFullSync = nil
        provider.changed()
        await wait { system.pending[daily]?.earliestBeginDate == nil && system.pending.count == 2 }
        customer.hold = true
        let initial = system.deliver(daily)
        await wait { customer.started == 1 && system.pending.count == 2 }
        let overlap = system.deliver(backup)
        await wait { customer.started == 1 && !overlap.results.isEmpty && system.pending.count == 2 }
        precondition(overlap.results == [true] && system.pending.count == 2)
        let armed = system.pending[daily]!.earliestBeginDate!
        precondition(abs(armed.timeIntervalSinceNow - 7200) < 10 && system.pending[backup]?.earliestBeginDate == armed)
        let expire = initial.expirationHandler!
        await Task.detached { expire(); expire() }.value
        await wait { initial.results == [false] && customer.cancelled == 1 }
        precondition(system.pending.count == 2)
        system.handlers.removeAll() // simulated new process, same durable retry timestamp
        let relaunched = Scheduler(customer: customer)
        let count = system.count
        relaunched.register()
        await wait { system.count == count + 2 }
        precondition(system.pending[daily]?.earliestBeginDate == armed)
        print("PASS: expiration cancels the import once, overlapping launch coalesced, retry survives restart")

        customer.hold = false
        MemoryDefaults.shared.data.removeAll() // simulate elapsed retry
        let locked = system.deliver(backup)
        await wait { locked.results == [false] }
        precondition(customer.started == 2 && system.pending.count == 2)
        MemoryDefaults.shared.data.removeAll()
        customer.succeed = true
        let unlocked = system.deliver(backup)
        await wait { unlocked.results == [true] }
        let full = provider.lastFullSync!
        precondition(customer.started == 3 && MemoryDefaults.shared.data.isEmpty)
        precondition(system.pending[daily]?.earliestBeginDate == full.addingTimeInterval(86400))
        precondition(system.pending[backup]?.earliestBeginDate == full.addingTimeInterval(93600))
        print("PASS: failure retains retries, successful full refresh replaces both windows")

        provider.lastFullSync = nil
        customer.hold = true
        let revoked = system.deliver(daily)
        await wait { customer.started == 4 }
        provider.backgroundScope = nil
        provider.changed()
        await wait { customer.cancelled == 2 && revoked.results == [false] && system.pending.isEmpty }
        precondition(MemoryDefaults.shared.data.isEmpty)
        let obsolete = system.deliver(backup)
        await wait { obsolete.results == [true] }
        precondition(customer.started == 4 && system.pending.isEmpty)

        system.rejectOne()
        provider.backgroundScope = user
        provider.changed()
        await wait { system.pending[backup] != nil }
        for _ in 0..<20 where system.pending[daily] == nil {
            try? await Task.sleep(nanoseconds: 2_000_000)
            provider.changed()
        }
        await wait { system.pending.count == 2 }
        print("PASS: revocation cancels work and both requests, stale launch ignored, submission failure recovers")
        withExtendedLifetime((scheduler, relaunched)) {}
    }
}
'''

with tempfile.TemporaryDirectory(prefix="fonado-daily-check-") as directory:
    work = Path(directory)
    file = work / "Check.swift"
    compiler = ["xcrun", "swiftc", "-swift-version", "5", "-parse-as-library", "-module-cache-path", work / "modules"]
    sdk = subprocess.check_output(["xcrun", "--sdk", "iphoneos", "--show-sdk-path"], text=True).strip()
    file.write_text("import BackgroundTasks\n" + account + product)
    subprocess.run(compiler + ["-sdk", sdk, "-target", "arm64-apple-ios17.0", "-typecheck", file], check=True)
    synthetic = product.replace("UserDefaults.standard", "MemoryDefaults.shared")
    assert "UserDefaults" not in synthetic
    file.write_text(account + bindings + synthetic + checks)
    subprocess.run(compiler + [file, "-o", work / "check"], check=True)
    subprocess.run([work / "check"], cwd=work, timeout=30, check=True)
