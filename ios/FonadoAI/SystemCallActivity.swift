import Foundation
import Intents

/// A PBX extension is meaningful only within this phone's team. Give Phone a
/// readable app-specific address even when it displays the raw handle in Recents.
/// Never derive a dial string from the display name or from a partial match.
enum TeamCallHandle {
    private static let separator = " · DW "

    static func isAddress(_ value: String) -> Bool {
        value.range(of: separator, options: .caseInsensitive) != nil
    }

    private static func isExtension(_ number: String) -> Bool {
        (2...6).contains(number.utf8.count) && number.first != "0"
            && number.utf8.allSatisfy { (48...57).contains($0) }
    }

    static func isProviderNumber(_ number: String) -> Bool {
        number.utf8.count == 3 && number.first == "5" && isExtension(number)
    }

    // A numeric item in Phone may outlive the account, an assignment or a
    // contact card. The PBX, never a contact's display name, supplies the target.
    static func callback(_ proposed: Contact, confirmed: Contact?) -> Contact? {
        guard isProviderNumber(proposed.number), let confirmed,
              confirmed.number == proposed.number, confirmed.id.hasPrefix("team:"),
              value(for: confirmed) != nil else { return nil }
        if proposed.id.hasPrefix("team:"), proposed.id != confirmed.id { return nil }
        let name = proposed.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let actual = confirmed.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard name.isEmpty || name == proposed.number || actual.caseInsensitiveCompare(name) == .orderedSame
        else { return nil }
        return confirmed
    }

    static func value(for contact: Contact) -> String? {
        guard contact.id.hasPrefix("team:") || contact.id == "incoming-team:" + contact.number,
              isExtension(contact.number) else { return nil }
        let name = contact.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != contact.number, !name.contains("@"),
              name.rangeOfCharacter(from: .controlCharacters) == nil,
              !isAddress(name) else { return nil }
        return name + separator + contact.number
    }

    static func resolve(_ address: String, using lookup: (String) -> Contact?) -> Contact? {
        guard let marker = address.range(of: separator, options: .caseInsensitive) else { return nil }
        let number = String(address[marker.upperBound...])
        guard isExtension(number), let current = lookup(number), current.number == number,
              let expected = value(for: current), expected.caseInsensitiveCompare(address) == .orderedSame
        else { return nil }
        return current
    }
}

/// Decode only explicit, single-person audio call requests. Never guess a number
/// from a contact name or choose a participant from a group call.
enum SystemCallActivity {
    static let types = ["INStartCallIntent", "INStartAudioCallIntent"]

    static func contact(from intent: INIntent, resolveTeam: (String) -> Contact? = { _ in nil }) -> Contact? {
        if let call = intent as? INStartCallIntent {
            guard call.callCapability != .videoCall, call.callRecordToCallBack?.__isCallerIdBlocked?.boolValue != true else { return nil }
            if let contacts = call.contacts, !contacts.isEmpty { return contact(contacts, resolveTeam: resolveTeam) }
            guard let record = call.callRecordToCallBack,
                  record.callCapability != .videoCall else { return nil }
            return contact(record.participants, resolveTeam: resolveTeam)
        }
        #if os(iOS)
        // Older CallKit versions can deliver this activity from Phone Recents.
        if let call = intent as? INStartAudioCallIntent { return contact(call.contacts, resolveTeam: resolveTeam) }
        #endif
        return nil
    }

    static func contact(_ people: [INPerson]?, resolveTeam: (String) -> Contact?) -> Contact? {
        guard let people, people.count == 1, let person = people.first,
              let handle = person.personHandle, handle.type != .emailAddress,
              let value = handle.value else { return nil }
        guard let number = try? SIPAccount.normalizedNumber(value) else {
            return TeamCallHandle.resolve(value, using: resolveTeam)
        }
        return Contact(id: number, name: person.displayName.isEmpty ? number : person.displayName,
                       role: "Anrufliste", number: number)
    }

    static func request(from activity: NSUserActivity, resolveTeam: (String) -> Contact? = { _ in nil }) -> (contact: Contact, id: String)? {
        guard types.contains(activity.activityType) else { return nil }
        let contact: Contact
        if let intent = activity.interaction?.intent {
            guard let decoded = Self.contact(from: intent, resolveTeam: resolveTeam) else { return nil }
            contact = decoded
        } else {
            // Existing in-app Siri/CarPlay handoff uses an explicit one-use ID.
            guard activity.activityType == "INStartCallIntent",
                  let id = activity.userInfo?["fonado_request"] as? String, !id.isEmpty,
                  let value = activity.userInfo?["fonado_number"] as? String else { return nil }
            if let number = try? SIPAccount.normalizedNumber(value) {
                contact = Contact(id: number, name: activity.userInfo?["fonado_name"] as? String ?? number,
                                  role: "Anrufliste", number: number)
            } else if let member = TeamCallHandle.resolve(value, using: resolveTeam) {
                contact = member
            } else { return nil }
        }
        let id = activity.userInfo?["fonado_request"] as? String
            ?? activity.interaction?.identifier ?? activity.interaction?.intent.identifier ?? UUID().uuidString
        // Preserve identity if SwiftUI and UIApplication deliver the same activity.
        activity.addUserInfoEntries(from: ["fonado_request": id])
        return (contact, id)
    }
}
