import Foundation
import UserNotifications

@main
struct WatchCallNotificationChecks {
    static func main() {
        let id = UUID()
        let alert = WatchCallAlert(callID: id, canAnswer: true)
        let limited = WatchCallAlert(callID: id, canAnswer: false)
        let categories = WatchCallAlert.categories
        let actions = categories.first { $0.identifier == alert.category }!.actions
        let restricted = categories.first { $0.identifier == limited.category }!.actions
        precondition(actions.map(\.title) == ["Am iPhone annehmen", "Ablehnen"])
        precondition(restricted.map(\.identifier) == [actions[1].identifier])
        precondition(actions[1].options.contains(.destructive))
        precondition((actions + restricted).allSatisfy { !$0.options.contains(.foreground) },
                     "Only background actions are forwarded back to the iPhone")

        func contact(_ name: String, _ number: String = "204") -> Contact {
            Contact(id: "private-id", name: name, role: "private-role", number: number)
        }
        let request = alert.request(for: contact("Anna Berger"))
        precondition(request.content.body == "Anna Berger · 204")
        precondition(request.content.categoryIdentifier == alert.category && request.trigger == nil)
        precondition(request.content.sound == nil && request.content.userInfo.isEmpty)
        precondition(!request.identifier.contains(id.uuidString))
        precondition(alert.request(for: contact("204")).content.body == "204")
        precondition(alert.request(for: contact("Alice\nBob")).content.body == "204")
        for item in [nil, contact("Anonym"), contact("Secret", "anonymous"), contact("Secret", "sip:204@example.invalid")] {
            precondition(alert.request(for: item).content.body == "Unbekannter Anrufer")
        }

        func action(_ item: WatchCallAlert, _ actionID: String, mic: Bool = true) -> IncomingCallCoordinator.RingAction? {
            item.action(requestID: item.identifier, category: item.category, actionID: actionID, microphoneAllowed: mic)
        }
        let answer = actions[0].identifier, decline = actions[1].identifier
        precondition(action(alert, answer) == .answer && action(alert, decline) == .decline)
        precondition(action(alert, answer, mic: false) == nil && action(limited, answer) == nil)
        precondition(action(limited, decline, mic: false) == .decline)
        precondition(action(alert, UNNotificationDefaultActionIdentifier) == nil)
        precondition(action(alert, UNNotificationDismissActionIdentifier) == nil)
        precondition(alert.action(requestID: limited.identifier, category: alert.category,
                                  actionID: decline, microphoneAllowed: true) == nil)
        precondition(alert.action(requestID: alert.identifier, category: limited.category,
                                  actionID: decline, microphoneAllowed: true) == nil)
        print("PASS: Apple Watch background actions, caller privacy, microphone access and notification identity")
    }
}
