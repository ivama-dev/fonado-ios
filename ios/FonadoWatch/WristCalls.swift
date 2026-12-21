import AVFoundation
import CallKit
import Combine
import Foundation
import UserNotifications
import WatchConnectivity

/// Joining a ringing call from the watch starts a local CallKit audio session.
/// No dial string is submitted to the phone. The existing iPhone call must still
/// be ringing when the watch has received its first microphone buffer.
@MainActor
final class WristCalls: NSObject, ObservableObject {
    static let shared = WristCalls()
    enum Phase { case checking, waiting, ringing, starting, speaking, stopped }
    @Published private(set) var phase: Phase = .checking
    @Published private(set) var message = "Verbinde mit iPhone …"
    @Published private(set) var caller = ""
    @Published private(set) var muted = false
    @Published private(set) var permission = AVAudioApplication.shared.recordPermission
    private let provider: CXProvider
    private let controller = CXCallController()
    private let session = WCSession.default
    private let audio = WristAudio()
    private var offer: UUID?
    private var token: UUID?
    private var queryID: UUID?
    private var localID: UUID?
    private var monitoring: Task<Void, Never>?
    private var checking: Task<Void, Never>?
    private var window: WristWindow?
    private var started: ContinuousClock.Instant = .now
    private var lastReply: ContinuousClock.Instant?
    private var firstMic = false
    private var accepted = false
    private var activated = false
    private var hasStarted = false
    private var preparing = false
    private var identityUpdates: Task<Void, Never>?

    private override init() {
        let config = CXProviderConfiguration()
        config.supportedHandleTypes = [.generic]
        config.maximumCallGroups = 1
        config.maximumCallsPerCallGroup = 1
        config.includesCallsInRecents = false
        provider = CXProvider(configuration: config)
        super.init()
        provider.setDelegate(self, queue: .main)
        UNUserNotificationCenter.current().delegate = self
        session.delegate = self
        session.activate()
    }

    var busy: Bool { token != nil }

    func requestPermission() async {
        if AVAudioApplication.shared.recordPermission == .undetermined {
            _ = await AVAudioApplication.requestRecordPermission()
        }
        permission = AVAudioApplication.shared.recordPermission
        if !busy { check() }
    }

    func check() {
        guard !busy else { return }
        permission = AVAudioApplication.shared.recordPermission
        checking?.cancel()
        offer = nil
        caller = ""
        queryID = nil
        guard session.activationState == .activated else {
            phase = .checking
            message = "Verbinde mit iPhone …"
            return
        }
        guard session.isReachable else {
            phase = .stopped
            message = "iPhone nicht erreichbar. Öffne Fonado am iPhone."
            return
        }
        phase = .checking
        message = "Anruf wird geprüft …"
        let id = UUID()
        queryID = id
        checking = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            guard let self, self.queryID == id else { return }
            self.queryID = nil
            self.phase = .stopped
            self.message = "Keine Antwort vom iPhone."
        }
        send(WristPacket(.query, token: id)) { [weak self] reply in
            guard let self, self.queryID == id, !self.busy else { return }
            self.checking?.cancel()
            self.queryID = nil
            self.phase = .waiting
            switch reply?.kind {
            case .offer:
                guard let reply else { return }
                self.offer = reply.token
                self.caller = String(decoding: reply.body, as: UTF8.self)
                self.message = "Eingehender Anruf"
                self.phase = .ringing
            case .idle: self.message = "iPhone verbunden. Kein eingehender Anruf."
            case .disabled: self.message = "Aktiviere am iPhone unter Telefonie → Apple Watch den Gesprächston."
            case .unavailable: self.message = "Prüfe am iPhone die Mikrofonfreigabe und öffne Fonado erneut."
            default: self.phase = .stopped; self.message = "iPhone nicht erreichbar."
            }
        }
    }

    func answer() {
        if let offer, phase == .ringing { join(offer, name: caller) }
    }

    private func join(_ id: UUID, name: String) {
        guard !busy else { return }
        queryID = nil
        checking?.cancel()
        offer = nil
        caller = name
        phase = .starting
        message = "Verbindung zur Watch …"
        token = id
        started = .now
        window = WristWindow(token: id)
        muted = false
        audio.setMuted(false)
        monitoring = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(15)) } catch { return }
                guard let self, self.token == id else { return }
                self.tick(id)
            }
        }
        Task { [weak self] in
            guard let self else { return }
            await self.requestPermission()
            guard self.token == id else { return }
            guard self.permission == .granted else {
                self.finish("Bitte das Mikrofon der Watch erlauben.")
                return
            }
            self.prepareIfPossible()
        }
    }

    private func prepareIfPossible() {
        guard let id = token, permission == .granted, !preparing, session.activationState == .activated,
              session.isReachable else { return }
        preparing = true
        send(WristPacket(.prepare, token: id)) { [weak self] reply in
            guard let self, self.token == id else { return }
            guard reply?.kind == .prepared, reply?.token == id else {
                self.finish(reply == nil ? "iPhone nicht erreichbar." : "Der Anruf ist nicht mehr verfügbar.")
                return
            }
            if let data = reply?.body, !data.isEmpty { self.caller = String(decoding: data, as: UTF8.self) }
            let uuid = UUID()
            self.localID = uuid
            let action = CXStartCallAction(call: uuid, handle: CXHandle(type: .generic, value: "Fonado"))
            self.controller.request(CXTransaction(action: action)) { [weak self] error in
                guard error != nil else { return }
                Task { @MainActor in
                    guard let self, self.localID == uuid else { return }
                    self.finish("Die Watch kann gerade kein Gespräch starten.")
                }
            }
        }
    }

    private func tick(_ id: UUID) {
        let elapsed = started.duration(to: .now)
        if let lastReply, lastReply.duration(to: .now) >= .milliseconds(1800) {
            finish("Verbindung zum iPhone verloren.")
            return
        }
        if (phase != .speaking && elapsed > .seconds(14)) || (!accepted && elapsed > .seconds(8)) {
            finish("Kein Gesprächston. Prüfe das iPhone.")
            return
        }
        guard activated, let pcm = audio.readMicrophone() else { return }
        if !firstMic {
            firstMic = true
            // Discard all pre-answer samples. Only send speech after consent and
            // confirmation from the matching phone call.
            send(WristPacket(.accept, token: id)) { [weak self] reply in
                guard let self, self.token == id else { return }
                guard reply?.kind == .connecting, reply?.token == id else {
                    self.finish("Annahme nicht möglich. Prüfe das iPhone.")
                    return
                }
                self.accepted = true
                self.updateIdentity(id)
                self.lastReply = .now
            }
            return
        }
        guard accepted, let sequence = window?.next() else { return }
        let packet = WristPacket(.voice, token: id, number: sequence, body: WristPacket.pack(pcm))
        send(packet) { [weak self] response in
            guard let self, self.token == id else { return }
            guard let response, self.window?.take(response, for: sequence) == true else {
                self.window?.remove(sequence)
                return
            }
            switch response.kind {
            case .connecting: self.lastReply = .now
            case .voice:
                self.lastReply = .now
                if self.phase != .speaking, let uuid = self.localID {
                    self.phase = .speaking
                    self.message = "Im Gespräch"
                    self.provider.reportOutgoingCall(with: uuid, connectedAt: Date())
                }
                self.audio.play(response.pcm)
            default: self.finish("Gespräch beendet.", sendClose: false)
            }
        }
    }

    // Refresh a delayed Odoo match in CallKit without generating another alert.
    private func updateIdentity(_ id: UUID) {
        identityUpdates = Task { [weak self] in
            for wait in [500, 1400, 3000] {
                do { try await Task.sleep(for: .milliseconds(wait)) } catch { return }
                guard let self, self.token == id else { return }
                self.send(WristPacket(.identity, token: id)) { [weak self] reply in
                    guard let self, self.token == id, let uuid = self.localID, let reply,
                          reply.token == id, reply.kind == .offer, !reply.body.isEmpty else { return }
                    let name = String(decoding: reply.body, as: UTF8.self)
                    guard self.caller != name else { return }
                    self.caller = name
                    let update = CXCallUpdate()
                    update.localizedCallerName = name
                    self.provider.reportCall(with: uuid, updated: update)
                }
            }
        }
    }

    private func send(_ packet: WristPacket, completion: @escaping @MainActor (WristPacket?) -> Void) {
        guard session.activationState == .activated, session.isReachable else { completion(nil); return }
        session.sendMessageData(packet.data, replyHandler: { bytes in
            Task { @MainActor in completion(WristPacket(bytes)) }
        }, errorHandler: { _ in
            Task { @MainActor in completion(nil) }
        })
    }

    func hangUp() { finish("Gespräch beendet.") }

    private func finish(_ text: String, sendClose: Bool = true, report: Bool = true) {
        guard let id = token else { return }
        let uuid = localID
        monitoring?.cancel()
        monitoring = nil
        identityUpdates?.cancel()
        identityUpdates = nil
        token = nil
        localID = nil
        window = nil
        preparing = false
        activated = false
        firstMic = false
        accepted = false
        lastReply = nil
        audio.stop()
        muted = false
        caller = ""
        if sendClose { send(WristPacket(.close, token: id)) { _ in } }
        if report, let uuid, hasStarted {
            provider.reportCall(with: uuid, endedAt: Date(), reason: phase == .speaking ? .remoteEnded : .failed)
        }
        hasStarted = false
        phase = .stopped
        message = text
    }
}

extension WristCalls: UNUserNotificationCenterDelegate {
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler completion: @escaping () -> Void) {
        let content = response.notification.request.content
        let caller = content.body
        let token = (content.userInfo[WristPacket.key] as? String).flatMap(UUID.init(uuidString:))
        let joinHere = response.actionIdentifier == WristPacket.action && content.categoryIdentifier == WristPacket.category
        Task { @MainActor in
            if joinHere, let token { self.join(token, name: caller) }
            else { self.check() }
            completion()
        }
    }
}

extension WristCalls: WCSessionDelegate {
    nonisolated func session(_ session: WCSession, activationDidCompleteWith state: WCSessionActivationState, error: Error?) {
        Task { @MainActor in
            if state != .activated {
                if self.busy { self.finish("Kopplung prüfen.") }
                else { self.phase = .stopped; self.message = "Kopplung prüfen." }
            } else if self.busy { self.prepareIfPossible() }
            else { self.check() }
        }
    }
    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        Task { @MainActor in
            if self.busy { self.prepareIfPossible() } else { self.check() }
        }
    }
}

// CXProvider delivers all callbacks on .main as configured at initialization.
extension WristCalls: @preconcurrency CXProviderDelegate {
    func providerDidReset(_ provider: CXProvider) {
        finish("Gespräch beendet.", report: false)
    }
    func provider(_ provider: CXProvider, perform action: CXStartCallAction) {
        guard action.callUUID == localID, !hasStarted else { action.fail(); return }
        do {
            try AVAudioSession.sharedInstance().setCategory(.playAndRecord, mode: .voiceChat)
            hasStarted = true
            let update = CXCallUpdate()
            update.localizedCallerName = caller
            update.supportsHolding = false
            update.supportsGrouping = false
            update.supportsUngrouping = false
            update.supportsDTMF = false
            provider.reportCall(with: action.callUUID, updated: update)
            provider.reportOutgoingCall(with: action.callUUID, startedConnectingAt: Date())
            action.fulfill()
        } catch {
            action.fail()
            finish("Watch-Audio nicht verfügbar.", report: false)
        }
    }
    func provider(_ provider: CXProvider, didActivate audioSession: AVAudioSession) {
        guard busy, hasStarted, !activated else { return }
        do {
            try audio.start()
            activated = true
        } catch { finish("Mikrofon oder Lautsprecher nicht verfügbar.") }
    }
    func provider(_ provider: CXProvider, didDeactivate audioSession: AVAudioSession) {
        if activated { finish("Gesprächston unterbrochen.") }
    }
    func provider(_ provider: CXProvider, perform action: CXSetMutedCallAction) {
        guard action.callUUID == localID else { action.fail(); return }
        muted = action.isMuted
        audio.setMuted(muted)
        action.fulfill()
    }
    func provider(_ provider: CXProvider, perform action: CXEndCallAction) {
        guard action.callUUID == localID else { action.fail(); return }
        finish("Gespräch beendet.", report: false)
        action.fulfill()
    }
    func provider(_ provider: CXProvider, timedOutPerforming action: CXAction) {
        if let call = action as? CXCallAction, call.callUUID == localID {
            finish("Der Anruf konnte nicht aufgebaut werden.")
        }
    }
}
