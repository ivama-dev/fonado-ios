import AVFoundation
import Foundation
import WatchConnectivity

/// Only handles immediate requests from the paired app. Never buffer messages
/// via userInfo, applicationContext or files, even when the link is lost.
@MainActor
final class WristPhone: NSObject, WCSessionDelegate {
    static let shared = WristPhone()
    static let setting = "fonado.watch.duplex"
    private weak var coordinator: IncomingCallCoordinator?
    private var offer: (token: UUID, id: UUID, caller: String)?
    var callerLabel: (UUID) -> String? = { _ in nil }
    private var ticket: WristTicket?
    private var timeout: Task<Void, Never>?
    private var cardStarted = false
    private var cardAvailable = false
    private var session: WCSession?
    private var mediaActive = false
    private var lastMedia: ContinuousClock.Instant?

    func start(_ coordinator: IncomingCallCoordinator?) {
        guard let coordinator, WCSession.isSupported() else { return }
        self.coordinator = coordinator
        let wc = WCSession.default
        session = wc
        wc.delegate = self
        wc.activate()
    }

    var enabled: Bool {
        let defaults = UserDefaults.standard
        return defaults.bool(forKey: WatchCallNotifications.enabledKey)
            && defaults.bool(forKey: Self.setting)
    }
    private var available: Bool {
        guard enabled, cardAvailable, let session, session.activationState == .activated else { return false }
        return session.isPaired && session.isWatchAppInstalled
            && AVAudioApplication.shared.recordPermission == .granted
    }

    var prepareCard: (() -> Bool)? {
        didSet { cardAvailable = false; refreshCard() }
    }

    func refreshCard() {
        guard enabled, !cardAvailable else { return }
        cardAvailable = prepareCard?() ?? false
    }

    func present(id: UUID, caller: String) -> UUID? {
        guard available, coordinator?.ringingCall?.id == id else { return nil }
        let token = UUID()
        offer = (token, id, caller)
        return token
    }

    func clearOffer() {
        offer = nil
        if ticket?.accepted == nil { ticket = nil }
    }

    func disabled() {
        clearOffer()
        close(terminate: true)
    }

    func targets(_ sipID: UUID) -> Bool {
        guard let ticket, ticket.accepted != nil else { return false }
        return coordinator?.systemID == ticket.systemID && coordinator?.sipID == sipID
    }

    func startCard(for id: UUID) throws {
        guard targets(id), ticket?.expired() == false, available, !cardStarted else {
            throw PhoneError.message("Die Apple Watch ist nicht bereit.")
        }
        fonado_watch_start()
        cardStarted = true
    }

    func stopCard() {
        if cardStarted { fonado_watch_stop() }
        cardStarted = false
        mediaActive = false
        lastMedia = nil
    }

    func finished() {
        clearOffer()
        close(terminate: false)
    }

    private func close(terminate: Bool) {
        let previous = ticket
        ticket = nil
        timeout?.cancel()
        timeout = nil
        stopCard()
        if terminate, let previous, previous.accepted != nil,
           let coordinator, coordinator.systemID == previous.systemID {
            // End precisely this call, including an answer still waiting for SIP.
            // Never reopen the phone microphone when the watch disappears.
            _ = coordinator.end(id: previous.systemID)
        }
    }

    private func monitor() {
        timeout?.cancel()
        timeout = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
                guard let self, let ticket, let since = ticket.accepted else { return }
                let starting = !mediaActive && since.duration(to: .now) > .seconds(10)
                let lostMedia = lastMedia.map { $0.duration(to: .now) > .seconds(2) } ?? false
                if ticket.expired() || starting || lostMedia || !available || coordinator?.systemID != ticket.systemID {
                    coordinator?.trace("Apple Watch: Sprachverbindung beendet.")
                    close(terminate: true)
                    return
                }
            }
        }
    }

    private func receive(_ data: Data) -> Data {
        guard let packet = WristPacket(data) else { return Data() }
        let token = packet.token
        func reply(_ kind: WristPacket.Kind, _ body: Data = Data()) -> Data {
            WristPacket(kind, token: token, number: packet.number, body: body).data
        }
        if packet.kind == .close {
            if ticket?.token == token { close(terminate: true) }
            return reply(.ended)
        }
        guard let coordinator, available else {
            return reply(packet.kind == .query ? (enabled ? .unavailable : .disabled) : .ended)
        }

        switch packet.kind {
        case .query:
            guard let offer, coordinator.ringingCall?.id == offer.id else { return reply(.idle) }
            return WristPacket(.offer, token: offer.token, body: Data((callerLabel(offer.id) ?? offer.caller).utf8)).data
        case .prepare:
            guard let offer, offer.token == token, coordinator.ringingCall?.id == offer.id,
                  ticket?.accepted == nil else { return reply(.ended) }
            ticket = WristTicket(token: token, systemID: offer.id)
            return reply(.prepared, Data((callerLabel(offer.id) ?? offer.caller).utf8))
        case .identity:
            guard let active = ticket, active.token == token, active.accepted != nil,
                  let label = callerLabel(active.systemID) else { return reply(.ended) }
            return reply(.offer, Data(label.utf8))
        case .accept:
            guard offer?.token == token, var next = ticket,
                  next.accept(token: token, ring: coordinator.ringingCall?.id) else { return reply(.ended) }
            // Set the ticket before the system answers, which clears the offer.
            ticket = next
            guard coordinator.respondToRing(.answer, id: next.systemID), ticket?.token == token else {
                close(terminate: false)
                return reply(.ended)
            }
            monitor()
            return reply(.connecting)
        case .voice:
            guard var current = ticket, current.token == token, current.accepted != nil,
                  current.systemID == coordinator.systemID else { return reply(.ended) }
            guard current.consume(packet, call: coordinator.systemID) else { return reply(.connecting) }
            ticket = current
            guard cardStarted, fonado_watch_ready() else { return reply(.connecting) }
            mediaActive = true
            lastMedia = .now
            let mic = packet.pcm
            mic.withUnsafeBufferPointer { fonado_watch_write($0.baseAddress, $0.count) }
            var speaker = [Int16](repeating: 0, count: WristPacket.samples)
            _ = speaker.withUnsafeMutableBufferPointer { fonado_watch_read($0.baseAddress, $0.count) }
            return reply(.voice, WristPacket.pack(speaker))
        default: return reply(.ended)
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveMessageData data: Data,
                             replyHandler: @escaping (Data) -> Void) {
        Task { @MainActor in replyHandler(self.receive(data)) }
    }
    nonisolated func session(_ session: WCSession, activationDidCompleteWith state: WCSessionActivationState,
                             error: Error?) {}
    nonisolated func sessionDidBecomeInactive(_ session: WCSession) {
        Task { @MainActor in self.disabled() }
    }
    nonisolated func sessionDidDeactivate(_ session: WCSession) {
        Task { @MainActor in self.disabled(); session.activate() }
    }
    nonisolated func sessionWatchStateDidChange(_ session: WCSession) {
        Task { @MainActor in if !self.available { self.disabled() } }
    }
}
