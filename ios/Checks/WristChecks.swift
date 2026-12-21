import Foundation
import UserNotifications

@main
struct WristChecks {
    @MainActor static func main() async {
        let start = ContinuousClock.now
        let systemID = UUID(), id = UUID(), wrongID = UUID()
        let alert = WatchCallAlert(callID: systemID, canAnswer: true, wristToken: id)
        let request = alert.request(for: nil)
        let buttons = WatchCallAlert.categories.first { $0.identifier == request.content.categoryIdentifier }!.actions
        precondition(buttons.map(\.title) == ["Auf Watch annehmen", "Am iPhone annehmen", "Ablehnen"])
        precondition(buttons[0].identifier == WristPacket.action && buttons[0].options.contains(.foreground))
        precondition(!buttons[1].options.contains(.foreground) && buttons[2].options == .destructive)
        precondition(request.content.userInfo.count == 1 && request.content.userInfo[WristPacket.key] as? String == id.uuidString)
        precondition(alert.action(requestID: alert.identifier, category: alert.category,
                                  actionID: WristPacket.action, microphoneAllowed: true) == nil)
        let restricted = WatchCallAlert(callID: systemID, canAnswer: false, wristToken: id)
        precondition(restricted.category == WatchCallAlert.declineOnly && restricted.request(for: nil).content.userInfo.isEmpty)
        print("PASS: watch foreground action only for enabled offers, opaque identifier, no iPhone auto-answer")

        let directory = WatchCallerLookup()
        let number = "+43123456789"
        let incoming = Contact(id: number, name: number, role: "Eingehend", number: number)
        let match = Contact(id: "ldap:123", name: "Anna Berger", role: "Beispiel GmbH", number: number)
        var requests = 0
        directory.resolve = { query in
            requests += 1
            precondition(query == number)
            await Task.yield()
            return match
        }
        directory.begin(call: id, caller: Contact(id: "", name: "Anonym", role: "", number: number))
        directory.begin(call: id, caller: Contact(id: "", name: "Team", role: "", number: "501"))
        precondition(!directory.pending && requests == 0)
        directory.begin(call: id, caller: incoming)
        precondition(directory.pending && directory.display(call: id, fallback: incoming) == incoming)
        let result = await directory.sharedMatch(call: id, number: number)
        precondition(requests == 1 && result == match)
        let display = directory.display(call: id, fallback: incoming)
        let label = "Anna Berger · Beispiel GmbH · " + number
        precondition(alert.request(for: display).content.body == label)
        precondition(directory.display(call: wrongID, fallback: incoming) == incoming)
        precondition(directory.display(call: id, fallback: nil) == nil)
        let duplicate = Contact(id: "ldap:345", name: "Firma", role: "FIRMA", number: number)
        precondition(WatchCallAlert.caller(duplicate) == "Firma · " + number)
        let invalid = Contact(id: "ldap:345", name: "Kunde", role: "ab@example.invalid", number: number)
        precondition(WatchCallAlert.caller(invalid) == "Kunde · " + number)
        let packet = WristPacket(.prepared, token: id, body: Data(label.utf8))
        precondition(WristPacket(packet.data)?.body == Data(label.utf8))
        directory.begin(call: wrongID, caller: incoming)
        directory.clear()
        await Task.yield()
        precondition(directory.resolved == nil && !directory.pending)
        print("PASS: Odoo name + company, single shared lookup, no anonymous or internal query, invalid, late and unrelated matches")

        let samples = (0..<WristPacket.samples).map { Int16(30000 * sin(2 * Double.pi * 440 * Double($0) / 16000)) }
        let message = WristPacket(.voice, token: id, number: 1, body: WristPacket.pack(samples))
        let wire = message.data
        let received = WristPacket(wire)!
        precondition(received.token == id && received.number == 1 && received.kind == .voice)
        precondition(received.pcm.count == samples.count && wire.count == 982)
        let error = zip(samples, received.pcm).map { abs(Int($0) - Int($1)) }.max()!
        precondition(error <= 520)
        let limits: [Int16] = [.min,-1,0,1,.max]
        precondition(Array(WristPacket.pack(limits)) == [0,127,255,255,128])
        for i in 0..<wire.count { precondition(WristPacket(wire.prefix(i)) == nil) }
        precondition(WristPacket(wire + Data([0])) == nil)
        var wrong = wire
        wrong[0] = 2
        precondition(WristPacket(wrong) == nil)
        let garbage = WristPacket(.accept, token: id, body: Data([1])).data
        precondition(WristPacket(garbage) == nil)
        print("PASS: 440 Hz, 16 kHz, 60 ms roundtrip, levels, message size limits and truncated frames")

        var ticket = WristTicket(token: id, systemID: systemID, now: start)
        precondition(!ticket.consume(received, call: systemID, now: start))
        precondition(!ticket.accept(token: wrongID, ring: systemID, now: start))
        precondition(!ticket.accept(token: id, ring: nil, now: start))
        precondition(!ticket.accept(token: id, ring: wrongID, now: start))
        var delayed = ticket
        precondition(!delayed.accept(token: id, ring: systemID, now: start + .seconds(8)))
        precondition(ticket.accept(token: id, ring: systemID, now: start))
        precondition(!ticket.accept(token: id, ring: systemID, now: start))
        precondition(!ticket.consume(received, call: wrongID, now: start))
        precondition(ticket.consume(received, call: systemID, now: start))
        precondition(!ticket.consume(received, call: systemID, now: start))
        precondition(ticket.expired(now: start + .seconds(2)))
        precondition(!ticket.consume(WristPacket(.voice, token: id, number: 2, body: received.body),
                                     call: systemID, now: start + .seconds(2)))
        print("PASS: no speech before acceptance, rejected stale, ended, repeated and wrong call, loss of pairing")

        var window = WristWindow(token: id)
        for n in 1...5 { precondition(window.next(now: start) == UInt32(n)) }
        precondition(window.next(now: start) == nil)
        precondition(!window.take(received, for: 2, now: start))
        precondition(!window.take(WristPacket(.ended, token: wrongID, number: 2), for: 2, now: start))
        let second = WristPacket(.voice, token: id, number: 2, body: received.body)
        precondition(window.take(second, for: 2, now: start + .milliseconds(90)))
        precondition(!window.take(received, for: 1, now: start + .milliseconds(130)))
        precondition(!window.take(WristPacket(.voice, token: id, number: 3, body: received.body), for: 3,
                                  now: start + .milliseconds(650)))
        precondition(window.next(now: start) == 6)
        print("PASS: bounded in-flight speech, reordered and late replies discarded")
    }
}
