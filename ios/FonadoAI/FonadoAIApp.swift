import SwiftUI
import UIKit
import Intents
import CarPlay

#if os(iOS) && !targetEnvironment(macCatalyst)
import BackgroundTasks

/// One full import serves both iOS launch opportunities. The shorter refresh
/// window can also run when the phone isn't idle. Neither request is a timer.
@MainActor
final class DailyContactScheduler {
    nonisolated static let processingID = "ai.fonado.ios.contacts.daily"
    nonisolated static let refreshID = "ai.fonado.ios.contacts.retry"
    private let retryKey = "fonado.contacts.daily.retryAt.v1"
    private let customer: CustomerAccount
    private var registered = false
    private var scheduled: Plan?
    private var submission: Task<Void, Never>?
    private var submissionID = UUID()
    private var running: (id: UUID, scope: OdooProviderScope?, task: BGTask, worker: Task<Void, Never>)?

    init(customer: CustomerAccount) { self.customer = customer }

    enum Plan: Equatable, Sendable {
        case disabled
        case enabled(processing: Date?, refresh: Date?)

        static func make(enabled: Bool, lastFullSync: Date?, retry: Date?, now: Date) -> Self {
            guard enabled else { return .disabled }
            let last = lastFullSync.flatMap { $0 <= now ? $0 : nil }
            let due = last?.addingTimeInterval(86400)
            if (due ?? now) <= now, let retry, retry <= now.addingTimeInterval(7200) {
                return .enabled(processing: retry, refresh: retry)
            }
            // A missing timestamp on upgrade is due now. Never add a day to
            // the launch date, which would postpone work on every cold start.
            return .enabled(processing: due, refresh: due?.addingTimeInterval(7200))
        }

        func due(at now: Date) -> Bool {
            guard case .enabled(let date, _) = self else { return false }
            return (date ?? now) <= now
        }
    }

    func register() {
        guard !registered else { return }
        registered = true
        for id in [Self.processingID, Self.refreshID] {
            let accepted = BGTaskScheduler.shared.register(forTaskWithIdentifier: id, using: .main) { [weak self] task in
                MainActor.assumeIsolated {
                    guard let self, #available(iOS 18, *) else { task.setTaskCompleted(success: false); return }
                    self.launch(task)
                }
            }
            if !accepted { NSLog("Fonado: Kontaktabgleich konnte nicht registriert werden.") }
        }
        guard #available(iOS 18, *) else { return }
        customer.odooContacts.onDailyScheduleChanged = { [weak self] in self?.update() }
        update()
    }

    private func plan(at now: Date) -> Plan {
        let provider = customer.odooContacts
        let retry = UserDefaults.standard.object(forKey: retryKey) as? Date
        let next = Plan.make(enabled: provider.backgroundScope != nil, lastFullSync: provider.lastFullSync,
                             retry: retry, now: now)
        if retry != nil, next != .enabled(processing: retry, refresh: retry) {
            UserDefaults.standard.removeObject(forKey: retryKey)
        }
        return next
    }

    // Serialize replacements with cancellation so an in-flight submission
    // cannot restore the requests after the user switches both sources off.
    @discardableResult
    private func update(force: Bool = false) -> Task<Void, Never> {
        if let running, running.scope != customer.odooContacts.backgroundScope { running.worker.cancel() }
        let next = plan(at: Date())
        if !force, scheduled == next, let submission { return submission }
        let previous = submission, id = UUID()
        submissionID = id
        scheduled = next
        let operation = Task { [weak self] in
            await previous?.value
            guard let self, self.scheduled == next else { return }
            let success = await Self.submit(next)
            if !success, self.submissionID == id { self.scheduled = nil }
        }
        submission = operation
        return operation
    }

    nonisolated private static func submit(_ plan: Plan) async -> Bool {
        let scheduler = BGTaskScheduler.shared
        guard case let .enabled(daily, backup) = plan else {
            scheduler.cancel(taskRequestWithIdentifier: processingID)
            scheduler.cancel(taskRequestWithIdentifier: refreshID)
            return true
        }
        let processing = BGProcessingTaskRequest(identifier: processingID)
        processing.requiresNetworkConnectivity = true
        processing.requiresExternalPower = false
        processing.earliestBeginDate = daily
        let refresh = BGAppRefreshTaskRequest(identifier: refreshID)
        refresh.earliestBeginDate = backup
        var success = true
        for request: BGTaskRequest in [processing, refresh] {
            do {
                if #available(iOS 27, *) { try await scheduler.submitTaskRequest(request) }
                else { try scheduler.submit(request) }
            } catch {
                // Still try the other launch window. A later update retries submission.
                success = false
                NSLog("Fonado: iOS hat die Planung des Kontaktabgleichs abgelehnt.")
            }
        }
        return success
    }

    private func launch(_ task: BGTask) {
        guard running == nil else {
            // Both launches may have consumed their requests. Restore the
            // same windows without starting a second download.
            update(force: true)
            task.setTaskCompleted(success: true)
            return
        }
        let now = Date(), id = UUID()
        let scope = customer.odooContacts.backgroundScope
        let due = plan(at: now).due(at: now)
        // Arm both replacements before attempting network work. A kill or
        // locked keychain must leave a retry even without a completion callback.
        if due { UserDefaults.standard.set(now.addingTimeInterval(7200), forKey: retryKey) }
        let armed = update(force: true)
        let worker = Task { [weak self] in
            await armed.value
            guard let self, self.running?.id == id else { return }
            var success = !due
            if due, !Task.isCancelled, self.customer.odooContacts.backgroundScope == scope {
                success = await self.customer.refreshContactsInBackground()
            }
            guard self.running?.id == id else { return }
            await self.update().value
            self.finish(id, success: success && !Task.isCancelled)
        }
        running = (id, scope, task, worker)
        task.expirationHandler = { @Sendable [weak self] in
            Task { @MainActor in
                guard let self, self.running?.id == id else { return }
                self.running?.worker.cancel()
                self.update()
                self.finish(id, success: false)
            }
        }
    }

    private func finish(_ id: UUID, success: Bool) {
        guard let active = running, active.id == id else { return }
        running = nil
        active.task.expirationHandler = nil
        active.task.setTaskCompleted(success: success)
    }
}
#endif

/// Created before the first scene; a future PushKit cold start must not depend on a view.
@MainActor
final class FonadoAppDelegate: NSObject, UIApplicationDelegate {
    static weak var current: FonadoAppDelegate?
    let phone: PhoneStore = {
        #if DEBUG
        if TeamPreview.enabled { return PhoneStore(previewCore: TeamPreviewCore()) }
        #endif
        return PhoneStore()
    }()
    private lazy var callIntentHandler = FonadoCallIntentHandler(phone: phone)
    let customer: CustomerAccount = {
        #if DEBUG
        if TeamPreview.enabled { return CustomerAccount(teamPreview: true) }
        #endif
        return CustomerAccount()
    }()
    override init() {
        super.init()
        Self.current = self
        #if DEBUG
        if TeamPreview.enabled { return }
        #endif
        customer.attach(phone: phone)
    }
    #if os(iOS) && !targetEnvironment(macCatalyst)
    private lazy var dailyContacts = DailyContactScheduler(customer: customer)
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        #if DEBUG
        if TeamPreview.enabled { return true }
        #endif
        let environment = ProcessInfo.processInfo.environment
        if environment["XCTestConfigurationFilePath"] == nil && environment["XCODE_RUNNING_FOR_PREVIEWS"] != "1" {
            dailyContacts.register()
        }
        return true
    }
    #endif
    // The CarPlay role is declared in CarPlay-Info.plist. Returning its delegate
    // through UIApplicationDelegateAdaptor wraps it in SwiftUI's scene delegate,
    // which does not implement CarPlay's interface-controller callbacks. UIKit
    // must instantiate the native CarPlay delegate directly from the manifest.
    func application(_ application: UIApplication, continue userActivity: NSUserActivity,
                     restorationHandler: @escaping ([UIUserActivityRestoring]?) -> Void) -> Bool {
        return phone.continueCallActivity(userActivity)
    }
    func application(_ application: UIApplication, handlerFor intent: INIntent) -> Any? {
        // Only the separate CarPlay configuration advertises this capability.
        guard Bundle.main.object(forInfoDictionaryKey: "fonadoCarPlayEnabled") as? Bool == true else { return nil }
        return intent is INStartCallIntent ? callIntentHandler : nil
    }
}

@main
@MainActor
struct FonadoAIApp: App {
    @UIApplicationDelegateAdaptor(FonadoAppDelegate.self) private var delegate
    @Environment(\.scenePhase) private var scenePhase
    var body: some Scene {
        WindowGroup {
            CustomerEntryView()
                .environmentObject(delegate.phone)
                .environmentObject(delegate.customer)
                #if DEBUG
                .safeAreaInset(edge: .bottom) {
                    if TeamPreview.enabled { Text("Vorschau · Beispieldaten").font(FonadoStyle.font(.caption)).foregroundStyle(.secondary).padding(8) }
                }
                #endif
                .tint(FonadoStyle.accent)
                .font(FonadoStyle.font(.body))
                .foregroundStyle(FonadoStyle.ink)
                .onChange(of: scenePhase, initial:true) { _, phase in
                    delegate.customer.setPresenceForeground(phase == .active)
                    if phase == .active { Task { await delegate.customer.refresh() } }
                }
                .onContinueUserActivity("INStartCallIntent") { activity in
                    delegate.phone.continueCallActivity(activity)
                }
                .onContinueUserActivity("INStartAudioCallIntent") { activity in
                    delegate.phone.continueCallActivity(activity)
                }
        }
    }
}
