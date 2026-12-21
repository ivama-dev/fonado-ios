import Foundation

/// A random handle for a single ringing alert. No SIP identifiers, tokens or
/// account credentials travel over the paired, interactive WCSession channel.
struct WristPacket {
    static let category = "fonado.ring.wrist.v1"
    static let action = "fonado.wrist.join"
    static let key = "wristAlert"
    static let samples = 960 // 60 ms of mono speech at 16 kHz
    enum Kind: UInt8 {
        case query = 1, idle, disabled, offer, prepare, prepared, accept, connecting
        case voice, ended, close, unavailable, identity
    }

    let kind: Kind
    let token: UUID
    let number: UInt32
    let body: Data

    init(_ kind: Kind, token: UUID, number: UInt32 = 0, body: Data = Data()) {
        self.kind = kind
        self.token = token
        self.number = number
        self.body = body
    }

    var data: Data {
        var bytes = Data([1, kind.rawValue])
        var id = token.uuid
        withUnsafeBytes(of: &id) { bytes.append(contentsOf: $0) }
        var n = number.bigEndian
        withUnsafeBytes(of: &n) { bytes.append(contentsOf: $0) }
        bytes.append(body)
        return bytes
    }

    init?(_ bytes: Data) {
        guard (22...22 + Self.samples).contains(bytes.count) else { return nil }
        let header = Array(bytes.prefix(22))
        guard header[0] == 1, let op = Kind(rawValue: header[1]) else { return nil }
        let id = header.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(fromByteOffset: 2, as: uuid_t.self)) }
        let n = header.suffix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        let payload = Data(bytes.dropFirst(22))
        switch op {
        case .voice:
            guard n > 0, payload.count == Self.samples else { return nil }
        case .offer, .prepared:
            guard n == 0, payload.count <= 512, String(data: payload, encoding: .utf8) != nil else { return nil }
        case .connecting, .ended: guard payload.isEmpty else { return nil }
        default: guard n == 0, payload.isEmpty else { return nil }
        }
        self.init(op, token: id, number: n, body: payload)
    }

    // Logarithmic 8-bit companding halves the message size. The native call
    // remains at its negotiated codec and rate. No files or background queue.
    static func pack(_ pcm: [Int16]) -> Data {
        Data(pcm.map { value -> UInt8 in
            let biased = min(32635, abs(Int(value))) + 132
            let exp = Int.bitWidth - biased.leadingZeroBitCount - 8
            let mantissa = (biased >> (exp + 3)) & 15
            return ~UInt8((value < 0 ? 128 : 0) | (exp << 4) | mantissa)
        })
    }

    var pcm: [Int16] {
        body.map { octet in
            let word = Int(~octet)
            let magnitude = (((word & 15) << 3) + 132) << ((word >> 4) & 7)
            return Int16((word & 128) == 0 ? magnitude - 132 : 132 - magnitude)
        }
    }
}

/// Reject previous calls and old audio even if a reply races another
/// connection. Keep a hard cap on unacknowledged packets.
struct WristWindow {
    let token: UUID
    private(set) var sent: UInt32 = 0
    private(set) var received: UInt32 = 0
    private(set) var pending = [UInt32: ContinuousClock.Instant]()

    mutating func next(now: ContinuousClock.Instant = .now) -> UInt32? {
        guard pending.count < 5, sent < UInt32.max else { return nil }
        sent += 1
        pending[sent] = now
        return sent
    }
    mutating func remove(_ number: UInt32) { pending[number] = nil }
    mutating func take(_ packet: WristPacket, for number: UInt32, now: ContinuousClock.Instant = .now) -> Bool {
        guard packet.token == token, packet.number == number,
              let started = pending.removeValue(forKey: number), number > received,
              started.duration(to: now) < .milliseconds(520) else { return false }
        received = number
        return true
    }
}

/// No acknowledgement or media may start another call after a stale tap.
/// The prepare stage is silent. The iPhone only answers when watch audio runs.
struct WristTicket {
    let token: UUID
    let systemID: UUID
    private let created: ContinuousClock.Instant
    private(set) var accepted: ContinuousClock.Instant?
    private(set) var lastPacket: ContinuousClock.Instant?
    private var sequence: UInt32 = 0
    init(token: UUID, systemID: UUID, now: ContinuousClock.Instant = .now) {
        self.token = token
        self.systemID = systemID
        self.created = now
    }

    mutating func accept(token: UUID, ring: UUID?, now: ContinuousClock.Instant = .now) -> Bool {
        guard self.token == token, systemID == ring, accepted == nil,
              created.duration(to: now) < .seconds(8) else { return false }
        accepted = now
        lastPacket = now
        return true
    }

    mutating func consume(_ packet: WristPacket, call: UUID?, now: ContinuousClock.Instant = .now) -> Bool {
        guard packet.kind == .voice, packet.token == token, call == systemID,
              packet.number > sequence, let lastPacket,
              lastPacket.duration(to: now) < .seconds(2) else { return false }
        sequence = packet.number
        self.lastPacket = now
        return true
    }

    func expired(now: ContinuousClock.Instant = .now) -> Bool {
        if let lastPacket { return lastPacket.duration(to: now) >= .seconds(2) }
        return created.duration(to: now) >= .seconds(8)
    }
}
