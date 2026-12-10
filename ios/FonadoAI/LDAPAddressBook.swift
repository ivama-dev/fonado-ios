import Combine
import Foundation

enum LDAPAddressBookError: LocalizedError {
    case unavailable
    var errorDescription: String? { "Das Adressbuch ist für diese Firma nicht verfügbar." }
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
