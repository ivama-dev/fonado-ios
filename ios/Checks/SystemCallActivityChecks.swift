import Foundation
import Intents

@main
struct SystemCallActivityChecks {
    static func main() {
        func person(_ value: String) -> INPerson {
            INPerson(personHandle: INPersonHandle(value: value, type: .phoneNumber),
                     nameComponents: nil, displayName: value, image: nil,
                     contactIdentifier: nil, customIdentifier: nil)
        }
        func intent(_ contacts: [INPerson]?, video: Bool = false, record: INCallRecord? = nil) -> INStartCallIntent {
            INStartCallIntent(callRecordFilter: nil, callRecordToCallBack: record,
                              audioRoute: .unknown, destinationType: .normal,
                              contacts: contacts, callCapability: video ? .videoCall : .audioCall)
        }
        precondition(SystemCallActivity.contact(from: intent([person("100")]))?.number == "100")
        let teamCaller = INPerson(personHandle: INPersonHandle(value: "550", type: .phoneNumber),
                                  nameComponents: nil, displayName: "Alex Beispiel", image: nil,
                                  contactIdentifier: nil, customIdentifier: nil)
        let callback = SystemCallActivity.contact(from: intent([teamCaller]))
        precondition(callback?.name == "Alex Beispiel" && callback?.number == "550")
        for number in ["525", "550"] {
            let member = Contact(id: "team:a:\(number)", name: "Anna Müller", role: "Team", number: number)
            let address = "Anna Müller · DW \(number)"
            let numeric = Contact(id: number, name: member.name, role: "Anrufliste", number: number)
            precondition(TeamCallHandle.isProviderNumber(number))
            precondition(TeamCallHandle.callback(numeric, confirmed: member) == member)
            precondition(TeamCallHandle.callback(numeric, confirmed: nil) == nil)
            let reassigned = Contact(id: "team:a:another", name: "Andere Person", role: "Team", number: number)
            precondition(TeamCallHandle.callback(numeric, confirmed: reassigned) == nil)
            let different = Contact(id: "team:b:\(number)", name: member.name, role: "Team", number: number)
            precondition(TeamCallHandle.callback(member, confirmed: different) == nil)
            precondition(TeamCallHandle.callback(numeric, confirmed: numeric) == nil)
            let lookup: (String) -> Contact? = { $0 == number ? member : nil }
            let cached = Contact(id: "incoming-team:" + number, name: member.name, role: "Eingehend", number: number)
            precondition(TeamCallHandle.value(for: member) == address && TeamCallHandle.value(for: cached) == address)
            func teamPerson(_ handle: String) -> INPerson {
                INPerson(personHandle: INPersonHandle(value: handle, type: .unknown), nameComponents: nil,
                         displayName: "untrusted", image: nil, contactIdentifier: nil, customIdentifier: nil)
            }
            let incoming = teamPerson(address)
            let missed = INCallRecord(__identifier: "missed", dateCreated: nil, callRecordType: .missed,
                                      callCapability: .audioCall, callDuration: nil, unseen: true,
                                      participants: [incoming], numberOfCalls: 1, isCallerIdBlocked: false)
            precondition(SystemCallActivity.contact(from: intent(nil, record: missed), resolveTeam: lookup) == member)
            precondition(SystemCallActivity.contact(from: intent([teamPerson(address.lowercased())]), resolveTeam: lookup) == member)
            precondition(SystemCallActivity.contact(from: intent([incoming])) == nil)
            precondition(SystemCallActivity.contact(from: intent([incoming, incoming]), resolveTeam: lookup) == nil)
            precondition(SystemCallActivity.contact(from: intent([incoming], video: true), resolveTeam: lookup) == nil)
            let handoff = NSUserActivity(activityType: "INStartCallIntent")
            handoff.userInfo = ["fonado_request": "team", "fonado_number": address]
            precondition(SystemCallActivity.request(from: handoff, resolveTeam: lookup)?.contact == member)
            precondition(SystemCallActivity.request(from: handoff) == nil)
            for value in ["Andere Person · DW \(number)", "Anna Müller \(number)", address + "9",
                          address + "#", address + "\n", "Anna Müller · DW +\(number)", "X · DW 111 · DW \(number)"] {
                precondition(SystemCallActivity.contact(from: intent([teamPerson(value)]), resolveTeam: lookup) == nil)
            }
        }
        for number in ["0", "0123", "+43525", "1234567", "anonym", "５２５", "*525#"] {
            precondition(TeamCallHandle.value(for: Contact(id: "team:a:u", name: "Test", role: "Team", number: number)) == nil)
        }
        for number in ["50", "112", "144", "499", "600", "5250", "５２５", "+43525", "525\n", "*525#"] {
            precondition(!TeamCallHandle.isProviderNumber(number))
        }
        print("PASS: verified numeric 5xx targets, no mismatched names, foreign teams or external suffixes")
        precondition(TeamCallHandle.value(for: Contact(id: "local", name: "Test", role: "Kontakt", number: "525")) == nil)
        print("PASS: verified PBX callback via Recents, missed record or handoff, cold cache, changed names and malformed handles")
        precondition(SystemCallActivity.contact(from: intent([person("+1 202 555 0133")]))?.number == "+12025550133")
        precondition(SystemCallActivity.contact(from: intent([person("100")], video: true)) == nil)
        precondition(SystemCallActivity.contact(from: intent([person("100"), person("101")])) == nil)
        precondition(SystemCallActivity.contact(from: intent([person("sip:100@example.com")])) == nil)
        precondition(SystemCallActivity.contact(from: intent([person("Unbekannt")])) == nil)
        precondition(SystemCallActivity.contact(from: intent(nil)) == nil)
        let record = INCallRecord(__identifier: "missed-call", dateCreated: nil,
                                  callRecordType: .missed, callCapability: .audioCall,
                                  callDuration: nil, unseen: true, participants: [person("101")],
                                  numberOfCalls: 1, isCallerIdBlocked: false)
        precondition(SystemCallActivity.contact(from: intent(nil, record: record))?.number == "101")
        let blocked = INCallRecord(__identifier: "private-call", dateCreated: nil,
                                   callRecordType: .missed, callCapability: .audioCall,
                                   callDuration: nil, unseen: true, participants: [person("101")],
                                   numberOfCalls: 1, isCallerIdBlocked: true)
        precondition(SystemCallActivity.contact(from: intent(nil, record: blocked)) == nil)
        let handoff = NSUserActivity(activityType: "INStartCallIntent")
        handoff.userInfo = ["fonado_request": "once", "fonado_number": "100"]
        precondition(SystemCallActivity.request(from: handoff)?.contact.number == "100")
        precondition(SystemCallActivity.request(from: handoff)?.id == "once")
        let unsupported = NSUserActivity(activityType: "unrelated")
        unsupported.userInfo = handoff.userInfo
        precondition(SystemCallActivity.request(from: unsupported) == nil)
        let missingIdentity = NSUserActivity(activityType: "INStartCallIntent")
        missingIdentity.userInfo = ["fonado_number": "100"]
        precondition(SystemCallActivity.request(from: missingIdentity) == nil)
        print("PASS: system redial, internal/E.164 normalization, call-record fallback, video/group/anonymous/invalid rejection and handoff identity")
    }
}
