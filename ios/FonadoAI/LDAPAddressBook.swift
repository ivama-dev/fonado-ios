import Combine
import Foundation

enum LDAPAddressBookError: LocalizedError {
    case unavailable
    case rateLimited
    var errorDescription: String? {
        switch self {
        case .unavailable: return "Das Adressbuch ist für diese Firma nicht verfügbar."
        case .rateLimited: return "Zu viele Adressbuchanfragen. Bitte versuche es in Kürze erneut."
        }
    }
}

struct LDAPContact: Decodable, Identifiable, Equatable {
    let id, name, email, company: String
    let phones: [Phone]
    let thumbnail: String?
    let firstName, lastName, position, street, street2, city, postalCode, countryCode, website: String?

    enum CodingKeys: String, CodingKey {
        case id, name, email, company, phones, thumbnail, street, street2, city, website
        case firstName = "first_name", lastName = "last_name", position = "function"
        case postalCode = "zip", countryCode = "country_code"
    }

    struct Phone: Decodable, Equatable, Hashable {
        let label, value: String

        var displayLabel: String {
            switch label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "phone", "telephonenumber": return "Festnetz"
            case "mobile", "mobilephone": return "Handy"
            case "homephone": return "Privat"
            case "fax", "facsimiletelephonenumber": return "Fax"
            default: return "Telefon"
            }
        }
    }

    var displayName: String {
        name.isEmpty ? [firstName, lastName].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " ") : name
    }

    var cardName: String {
        let personName = [firstName, lastName]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        if !personName.isEmpty { return personName }

        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let organization = company.trimmingCharacters(in: .whitespacesAndNewlines)
        if title.isEmpty { return organization.isEmpty ? "Kontakt" : organization }

        if !organization.isEmpty,
           let prefix = title.range(of: organization + ",", options: [.anchored, .caseInsensitive]) {
            let remainder = title[prefix.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
            if !remainder.isEmpty { return remainder }
        }
        return title
    }

    var cardCompany: String? {
        let organization = company.trimmingCharacters(in: .whitespacesAndNewlines)
        return !organization.isEmpty && organization.caseInsensitiveCompare(cardName) != .orderedSame ? organization : nil
    }

    var addressLines: [String] {
        let locality = [postalCode, city].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " ")
        return [street, street2, locality, countryCode].compactMap { $0 }.filter { !$0.isEmpty }
    }

    var emailURL: URL? {
        let recipient = email.trimmingCharacters(in: .whitespaces)
        let atom = #"[\p{L}\p{M}\p{N}!#$%&'*+/=?^_\x60{|}~-]+"#
        let domainLabel = #"[\p{L}\p{N}](?:[\p{L}\p{M}\p{N}-]{0,61}[\p{L}\p{M}\p{N}])?"#
        let mailbox = "\\A\(atom)(?:\\.\(atom))*@\(domainLabel)(?:\\.\(domainLabel))*\\z"
        // Keep separators and mail headers out of the URI, including in imported addresses.
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~@")
        guard recipient.utf8.count <= 254,
              recipient.range(of: mailbox, options: .regularExpression) != nil,
              let encoded = recipient.addingPercentEncoding(withAllowedCharacters: allowed) else { return nil }
        return URL(string: "mailto:\(encoded)")
    }

    var websiteURL: URL? {
        guard let website, let components = URLComponents(string: website),
              let scheme = components.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil else { return nil }
        return components.url
    }

    func callContact(_ phone: Phone) -> Contact {
        Contact(id: "ldap:\(id):\(phone.value)", name: displayName.isEmpty ? phone.value : displayName,
                role: company.isEmpty ? "Adressbuch" : company, number: phone.value)
    }
}

struct LDAPSearchResult: Decodable {
    let tenant_id: String
    let contacts: [LDAPContact]
    let truncated: Bool
}

/// Results exist only in memory and belong to one authenticated company session.
@MainActor
final class LDAPAddressBook: ObservableObject {
    @Published private(set) var context: TeamContext?
    @Published private(set) var enabled = false
    @Published private(set) var configured = false
    @Published private(set) var contacts: [LDAPContact] = []
    @Published private(set) var loading = false
    @Published private(set) var error: String?
    @Published private(set) var truncated = false
    @Published private(set) var searched = false
    private var generation = 0

    func setContext(_ context: TeamContext?, enabled: Bool, configured: Bool) {
        guard self.context != context || self.enabled != enabled || self.configured != configured else { return }
        clear()
        self.context = context
        self.enabled = context != nil && enabled
        self.configured = context != nil && configured
    }

    func clear() {
        generation += 1
        contacts = []; error = nil; truncated = false; loading = false; searched = false
    }

    func search(query: String, using load: (String) async throws -> LDAPSearchResult) async {
        guard !Task.isCancelled else { return }
        clear()
        guard let context, enabled, configured else { return }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if query.unicodeScalars.contains(where: { $0.value < 32 }) {
            error = "Die Suche darf keine Steuerzeichen enthalten."
            return
        }
        guard trimmed.unicodeScalars.count >= 2 else { return }
        guard trimmed.unicodeScalars.count <= 128 else {
            error = "Die Suche darf höchstens 128 Zeichen enthalten."
            return
        }
        let request = generation
        loading = true
        defer { if generation == request { loading = false } }
        do {
            let result = try await load(trimmed)
            try Task.checkCancellation()
            guard generation == request, self.context == context else { return }
            guard result.tenant_id == context.tenantID, result.contacts.count <= 100,
                  Set(result.contacts.map(\.id)).count == result.contacts.count else {
                throw CocoaError(.fileReadCorruptFile)
            }
            contacts = result.contacts; truncated = result.truncated; searched = true
        } catch is CancellationError { return }
        catch {
            guard generation == request, self.context == context else { return }
            self.error = error.localizedDescription
        }
    }
}

/// Resolve visible history rows without storing directory data in call-history caches.
@MainActor
final class RecentCallAddressBook: ObservableObject {
    struct Scope: Equatable {
        let team: TeamContext
        let historyGeneration: UUID
    }

    @Published private var matches: [String: Contact] = [:]
    private var scope: Scope?
    private var generation = UUID()
    private var requested: Set<String> = []
    private var pending: [String] = []
    private var worker: Task<Void, Never>?
    private let clock = ContinuousClock()
    private let requestInterval: Duration
    private let retryInterval: Duration
    private var nextRequest: ContinuousClock.Instant?

    init(requestInterval: Duration = .seconds(1), retryInterval: Duration = .seconds(60)) {
        self.requestInterval = requestInterval
        self.retryInterval = retryInterval
    }

    deinit { worker?.cancel() }

    static func lookupNumber(for contact: Contact) -> String? {
        let number = contact.number.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = contact.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard name.isEmpty || name == number else { return nil }
        let allowed = CharacterSet(charactersIn: "0123456789+ ()-./\u{00a0}")
        guard number.unicodeScalars.allSatisfy(allowed.contains) else { return nil }
        let cleaned = number.filter { "0123456789+".contains($0) }
        let canonical = cleaned.hasPrefix("00") ? "+" + cleaned.dropFirst(2) : cleaned
        let digits = canonical.hasPrefix("+") ? canonical.dropFirst() : canonical[...]
        guard (7...20).contains(digits.count), digits.allSatisfy({ "0123456789".contains($0) }) else { return nil }
        // Preserve international (0) notation for the server's country-aware normalization.
        if number.range(of: #"^(?:\+|00)[1-9][0-9]{0,2}\s*\(0\)"#, options: .regularExpression) != nil {
            return number.hasPrefix("00") ? "+" + number.dropFirst(2) : number
        }
        // The server also knows the tenant's country code for national numbers.
        return canonical
    }

    func setScope(_ next: Scope?, reload: Bool = false) {
        guard scope != next || reload else { return }
        generation = UUID()
        worker?.cancel()
        worker = nil
        matches = [:]
        requested.removeAll()
        pending.removeAll()
        scope = next
    }

    func displayContact(_ original: Contact, scope current: Scope?) -> Contact {
        guard let current, scope == current, let number = Self.lookupNumber(for: original),
              let match = matches[number] else { return original }
        return Contact(id: original.id, name: match.name, role: match.role, number: original.number)
    }

    func enqueue(_ original: Contact, scope current: Scope,
                 lookup: @escaping (String) async throws -> Contact?) {
        guard let number = Self.lookupNumber(for: original) else { return }
        setScope(current)
        guard requested.insert(number).inserted else { return }
        pending.append(number)
        guard worker == nil else { return }
        let ticket = generation
        worker = Task { [weak self] in await self?.resolvePending(generation: ticket, lookup: lookup) }
    }

    private func resolvePending(generation ticket: UUID,
                                lookup: (String) async throws -> Contact?) async {
        defer { if generation == ticket { worker = nil } }
        while generation == ticket, !Task.isCancelled, !pending.isEmpty {
            if let nextRequest {
                let wait = clock.now.duration(to: nextRequest)
                if wait > .zero {
                    do { try await Task.sleep(for: wait) } catch { return }
                }
            }
            guard generation == ticket, !Task.isCancelled else { return }
            let number = pending.removeFirst()
            nextRequest = clock.now.advanced(by: requestInterval)
            do {
                let match = try await lookup(number)
                guard generation == ticket, !Task.isCancelled else { return }
                matches[number] = match
            } catch LDAPAddressBookError.rateLimited {
                guard generation == ticket, !Task.isCancelled else { return }
                nextRequest = clock.now.advanced(by: retryInterval)
                pending.insert(number, at: 0)
            } catch {
                guard generation == ticket, !Task.isCancelled else { return }
                // Failed requests may be tried again; a confirmed no-match is cached.
                requested.remove(number)
            }
        }
    }
}
