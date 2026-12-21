import Foundation
import UserNotifications
#if os(iOS)
import AVFoundation
#endif

/// iOS forwards these background actions from an unlocked, paired Apple Watch.
/// Only this process knows which live call the notification represents.
struct WatchCallAlert {
    static let prefix = "fonado.ringing."
    static let answer = "fonado.ring.answer"
    static let decline = "fonado.ring.decline"
    static let full = "fonado.ring"
    static let declineOnly = "fonado.ring.declineOnly"

    let callID: UUID
    let identifier = prefix + UUID().uuidString
    let canAnswer: Bool
    var wristToken: UUID? = nil
    var category: String {
        #if FONADO_WRIST
        if canAnswer, wristToken != nil { return WristPacket.category }
        #endif
        return canAnswer ? Self.full : Self.declineOnly
    }

    static var categories: Set<UNNotificationCategory> {
        let accept = UNNotificationAction(identifier: answer, title: "Am iPhone annehmen", options: [])
        let reject = UNNotificationAction(identifier: decline, title: "Ablehnen", options: [.destructive])
        var values: Set<UNNotificationCategory> = [
            UNNotificationCategory(identifier: full, actions: [accept, reject], intentIdentifiers: [], options: []),
            UNNotificationCategory(identifier: declineOnly, actions: [reject], intentIdentifiers: [], options: [])
        ]
        #if FONADO_WRIST
        // Foreground actions run on the device on which they were tapped.
        // Keep the existing background actions on iPhone.
        let join = UNNotificationAction(identifier: WristPacket.action, title: "Auf Watch annehmen", options: [.foreground])
        values.insert(UNNotificationCategory(identifier: WristPacket.category, actions: [join, accept, reject],
                                              intentIdentifiers: [], options: []))
        #endif
        return values
    }

    func request(for contact: Contact?) -> UNNotificationRequest {
        let content = UNMutableNotificationContent()
        content.categoryIdentifier = category
        content.title = "Eingehender Anruf"
        content.body = Self.caller(contact)
        #if FONADO_WRIST
        if canAnswer, let wristToken { content.userInfo = [WristPacket.key: wristToken.uuidString] }
        #endif
        // The native incoming call already owns the ringtone and audio route.
        return UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
    }

    static func caller(_ contact: Contact?) -> String {
        guard let contact, SIPConnectedLine.validNumber(contact.number),
              !SIPConnectedLine.anonymous(contact.name) else { return "Unbekannter Anrufer" }
        func safeLabel(_ raw: String) -> String? {
            let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, text != contact.number, text.count <= 80, text.utf8.count <= 192,
                  text.rangeOfCharacter(from: .controlCharacters) == nil,
                  !text.contains("@"), !text.contains("://") else { return nil }
            return text
        }
        guard let name = safeLabel(contact.name) else { return contact.number }
        // Only the authenticated company lookup uses this ID prefix. Do not
        // publish roles, addresses, contact IDs or other CRM fields.
        if contact.id.hasPrefix("ldap:"), let company = safeLabel(contact.role),
           company != "Adressbuch", company.caseInsensitiveCompare(name) != .orderedSame {
            return "\(name) · \(company) · \(contact.number)"
        }
        return "\(name) · \(contact.number)"
    }

    func action(requestID: String, category: String, actionID: String,
                microphoneAllowed: Bool) -> IncomingCallCoordinator.RingAction? {
        guard requestID == identifier, category == self.category else { return nil }
        switch actionID {
        case Self.answer where canAnswer && microphoneAllowed: return .answer
        case Self.decline: return .decline
        default: return nil
        }
    }
}

/// One lookup per incoming identity. The phone and the watch can await the
/// same result. It cannot be reused by the next call or by a different number.
@MainActor
final class WatchCallerLookup {
    var resolve: (String) async -> Contact? = { _ in nil }
    private var task: Task<Contact?, Never>?
    private var key: (call: UUID, number: String)?
    private(set) var resolved: Contact?
    private(set) var pending = false

    func clear() {
        task?.cancel()
        task = nil
        key = nil
        pending = false
        resolved = nil
    }

    static func eligible(_ contact: Contact?) -> Bool {
        guard let contact, !SIPConnectedLine.anonymous(contact.name),
              SIPConnectedLine.validNumber(contact.number) else { return false }
        let digits = contact.number.drop(while: { $0 == "+" })
        return (7...20).contains(digits.count)
    }

    func begin(call: UUID, caller: Contact?) {
        guard let caller, Self.eligible(caller) else { clear(); return }
        let number = caller.number
        if key?.call == call && key?.number == number { return }
        clear()
        key = (call, number)
        pending = true
        let lookup = resolve
        task = Task { [weak self] in
            guard !Task.isCancelled else { return nil }
            let match = await lookup(number)
            guard !Task.isCancelled, let self, self.key?.call == call, self.key?.number == number else { return nil }
            self.pending = false
            guard let match, match.id.hasPrefix("ldap:"), match.number == number,
                  !SIPConnectedLine.anonymous(match.name) else { return nil }
            self.resolved = match
            return match
        }
    }

    func sharedMatch(call: UUID, number: String) async -> Contact? {
        let caller = Contact(id: number, name: number, role: "", number: number)
        guard Self.eligible(caller) else { return nil }
        begin(call: call, caller: caller)
        let match = await task?.value
        guard !Task.isCancelled, key?.call == call, key?.number == number else { return nil }
        return match
    }

    func display(call: UUID, fallback: Contact?) -> Contact? {
        guard key?.call == call, key?.number == fallback?.number, Self.eligible(fallback), let resolved else {
            return fallback
        }
        return resolved
    }
}

#if os(iOS)
@MainActor
final class WatchCallNotifications: NSObject, UNUserNotificationCenterDelegate {
    nonisolated static let enabledKey = "fonado.watch.incomingCalls"
    private nonisolated static let testID = "fonado.watch.test"
    private let center = UNUserNotificationCenter.current()
    private weak var coordinator: IncomingCallCoordinator?
    private var alert: WatchCallAlert?
    private var delivery: Task<Void, Never>?
    let directory = WatchCallerLookup()

    func match(_ number: String, fallback: (String) async -> Contact?) async -> Contact? {
        guard !Task.isCancelled else { return nil }
        guard enabled else { return await fallback(number) }
        guard SIPConnectedLine.validNumber(number),
              (7...20).contains(number.drop(while: { $0 == "+" }).count) else { return nil }
        guard let id = coordinator?.systemID else { return await fallback(number) }
        return await directory.sharedMatch(call: id, number: number)
    }
    private var enabled: Bool { UserDefaults.standard.bool(forKey: Self.enabledKey) }
    private var microphoneAllowed: Bool { AVAudioApplication.shared.recordPermission == .granted }

    func start(coordinator: IncomingCallCoordinator?) {
        self.coordinator = coordinator
        #if FONADO_WRIST
        WristPhone.shared.start(coordinator)
        WristPhone.shared.callerLabel = { [weak self] id in
            guard let self, let coordinator = self.coordinator, coordinator.systemID == id else { return nil }
            return WatchCallAlert.caller(self.directory.display(call: id, fallback: coordinator.presentedCaller))
        }
        #endif
        center.delegate = self
        center.setNotificationCategories(WatchCallAlert.categories)
        coordinator?.onRingingChange = { [weak self] id in self?.ringChanged(id) }
        // A terminated process may have left an alert in Notification Center.
        Task {
            let delivered = await center.deliveredNotifications()
            let stale = delivered.map(\.request.identifier).filter {
                $0.hasPrefix(WatchCallAlert.prefix) && $0 != alert?.identifier
            }
            if !stale.isEmpty { center.removeDeliveredNotifications(withIdentifiers: stale) }
        }
    }

    private func ringChanged(_ id: UUID?) {
        delivery?.cancel()
        #if FONADO_WRIST
        WristPhone.shared.clearOffer()
        #endif
        delivery = nil
        if let alert {
            remove(alert.identifier)
            self.alert = nil
        }
        guard let id, enabled else { return }
        directory.begin(call: id, caller: coordinator?.ringingCall?.contact)
        delivery = Task {
            // The native incoming UI and SIP never wait on the directory. Give
            // the one mirrored alert a short, bounded chance to contain the name.
            let started = ContinuousClock.now
            while let ring = coordinator?.ringingCall, ring.id == id, enabled, !Task.isCancelled {
                if let contact = ring.contact { directory.begin(call: id, caller: contact) }
                let elapsed = started.duration(to: .now)
                if elapsed >= .milliseconds(1300) ||
                   (elapsed >= .milliseconds(350) && ring.contact != nil && !directory.pending) { break }
                do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
            }
            guard !Task.isCancelled, enabled, let ring = coordinator?.ringingCall, ring.id == id else { return }
            let label = directory.display(call: id, fallback: ring.contact)
            var current = WatchCallAlert(callID: id, canAnswer: microphoneAllowed)
            #if FONADO_WRIST
            if current.canAnswer {
                current.wristToken = WristPhone.shared.present(id: id, caller: WatchCallAlert.caller(label))
            }
            #endif
            alert = current
            do {
                try await center.add(current.request(for: label))
            } catch {
                if alert?.identifier == current.identifier {
                    alert = nil
                    coordinator?.trace("Apple Watch: Anrufmitteilung konnte nicht erstellt werden.")
                }
                return
            }
            // The caller can hang up while the system is processing add().
            if Task.isCancelled || alert?.identifier != current.identifier || coordinator?.ringingCall?.id != id {
                remove(current.identifier)
            }
        }
    }

    private func remove(_ identifier: String) {
        center.removePendingNotificationRequests(withIdentifiers: [identifier])
        center.removeDeliveredNotifications(withIdentifiers: [identifier])
    }

    func disable() {
        directory.clear()
        ringChanged(nil)
        #if FONADO_WRIST
        WristPhone.shared.disabled()
        #endif
        remove(Self.testID)
    }

    static func scheduleTest() async throws {
        let content = UNMutableNotificationContent()
        content.title = "Fonado · Testmitteilung"
        content.body = "Die Mitteilung ist angekommen. Dies ist kein Anruf."
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: 10, repeats: false)
        let center = UNUserNotificationCenter.current()
        try await center.add(UNNotificationRequest(identifier: testID, content: content, trigger: trigger))
        if !UserDefaults.standard.bool(forKey: enabledKey) {
            center.removePendingNotificationRequests(withIdentifiers: [testID])
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler completion: @escaping @Sendable (UNNotificationPresentationOptions) -> Void) {
        // Fonado already shows the incoming call when the app is in use.
        let isTest = notification.request.identifier == Self.testID
        Task { @MainActor in completion(isTest ? [.banner] : []) }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler completion: @escaping @Sendable () -> Void) {
        let request = response.notification.request
        let requestID = request.identifier, category = request.content.categoryIdentifier
        let actionID = response.actionIdentifier
        // UIKit can synchronously snapshot the backgrounded app in this callback.
        // The async delegate bridge can resume on a worker queue on iOS 27.
        Task { @MainActor in
            handle(requestID: requestID, category: category, actionID: actionID)
            completion()
        }
    }

    private func handle(requestID: String, category: String, actionID: String) {
        guard enabled, let alert,
              let action = alert.action(requestID: requestID, category: category, actionID: actionID,
                                        microphoneAllowed: microphoneAllowed) else { return }
        coordinator?.respondToRing(action, id: alert.callID)
    }
}
#endif
