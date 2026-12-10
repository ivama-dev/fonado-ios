import Foundation

@main
struct LDAPAddressBookChecks {
    @MainActor static func main() async throws {
        let context = TeamContext(tenantID: "alpha", accountID: "owner", sessionID: UUID())
        let book = LDAPAddressBook()
        let json = #"{"tenant_id":"alpha","contacts":[{"id":"anna","name":"Anna Berger","email":"anna@example.test","company":"Beispiel","phones":[{"label":"mobile","value":"+436641234567"}]}],"truncated":false}"#
        let result = try JSONDecoder().decode(LDAPSearchResult.self, from: Data(json.utf8))
        book.setContext(context, enabled: true, configured: true)
        await book.search(query: "a") { _ in fatalError("Short searches must not use the network") }
        precondition(book.contacts.isEmpty && !book.loading)
        await book.search(query: " Anna ") { query in
            precondition(query == "Anna")
            return result
        }
        await book.search(query: "A\u{301}") { _ in result }
        precondition(book.contacts.count == 1, "The service counts Unicode scalars, including combining marks")
        for invalid in [String(repeating: "ä", count: 129), "Anna\t"] {
            await book.search(query: invalid) { _ in fatalError("Invalid searches must not use the network") }
            precondition(book.contacts.isEmpty && book.error != nil)
        }
        await book.search(query: "Anna") { _ in result }
        precondition(book.contacts.count == 1 && book.searched && !book.loading)
        precondition(book.contacts[0].addressLines.isEmpty && book.contacts[0].websiteURL == nil)
        precondition(book.contacts[0].thumbnail == nil)
        precondition(book.contacts[0].cardName == "Anna Berger" && book.contacts[0].cardCompany == "Beispiel")
        let contact = book.contacts[0].callContact(book.contacts[0].phones[0])
        precondition(contact.name == "Anna Berger" && contact.number == "+436641234567" && contact.role == "Beispiel")
        precondition(book.contacts[0].emailURL?.absoluteString == "mailto:anna@example.test")
        for address in ["fragen+cc&antwort#1@example.test", "jörg@büro.example"] {
            let fixture = json.replacingOccurrences(of: "anna@example.test", with: address)
            let response = try JSONDecoder().decode(LDAPSearchResult.self, from: Data(fixture.utf8))
            let mailURL = response.contacts[0].emailURL!
            let link = URLComponents(url: mailURL, resolvingAgainstBaseURL: false)!
            precondition(link.scheme == "mailto" && link.path == address && link.query == nil && link.fragment == nil)
        }
        for invalid in ["", "anna", "anna@example.test,bob@example.test", "anna@example.test;bob@example.test",
                        "anna@example.test?bcc=hidden", #"anna@example.test\r\nBcc: other@example.test"#] {
            let fixture = json.replacingOccurrences(of: "anna@example.test", with: invalid)
            let response = try JSONDecoder().decode(LDAPSearchResult.self, from: Data(fixture.utf8))
            precondition(response.contacts[0].emailURL == nil)
        }

        let cardNames: [(name: String, company: String, firstName: String, lastName: String,
                         cardName: String, cardCompany: String?)] = [
            ("Beispiel GmbH, Max Muster", "Beispiel GmbH", " Max ", " Muster ", "Max Muster", "Beispiel GmbH"),
            ("BEISPIEL GMBH,   Alex Berger", "Beispiel GmbH", "", "  ", "Alex Berger", "Beispiel GmbH"),
            ("Beispiel GmbH & Co, Alex Berger", "Beispiel GmbH", "", "", "Beispiel GmbH & Co, Alex Berger", "Beispiel GmbH"),
            ("Beispiel GmbH", "BEISPIEL GMBH", "", "", "Beispiel GmbH", nil),
            (" ", " Beispiel GmbH ", "", "", "Beispiel GmbH", nil),
            ("", "", "", "", "Kontakt", nil)
        ]
        for expected in cardNames {
            let data = try JSONSerialization.data(withJSONObject: [
                "id": "card", "name": expected.name, "company": expected.company, "email": "", "phones": [],
                "first_name": expected.firstName, "last_name": expected.lastName
            ])
            let card = try JSONDecoder().decode(LDAPContact.self, from: data)
            precondition(card.cardName == expected.cardName && card.cardCompany == expected.cardCompany)
            precondition(card.callContact(book.contacts[0].phones[0]).name == (card.displayName.isEmpty ? "+436641234567" : card.displayName))
        }
        for (label, expected) in [("phone", "Festnetz"), ("telephoneNumber", "Festnetz"), ("mobile", "Handy"),
                                  ("homePhone", "Privat"), ("facsimileTelephoneNumber", "Fax"), ("otherPhone", "Telefon")] {
            precondition(LDAPContact.Phone(label: label, value: "+431234567").displayLabel == expected)
        }

        let detailedJSON = #"{"id":"max","name":"","first_name":"Max","last_name":"Muster","company":"Beispiel","email":"","phones":[],"function":"Serviceleitung","street":"Musterstraße 1","street2":"Stiege 2","city":"Wien","zip":"1010","country_code":"AT","website":"https://example.test/"}"#
        let detailed = try JSONDecoder().decode(LDAPContact.self, from: Data(detailedJSON.utf8))
        precondition(detailed.displayName == "Max Muster" && detailed.position == "Serviceleitung")
        precondition(detailed.addressLines == ["Musterstraße 1", "Stiege 2", "1010 Wien", "AT"])
        precondition(detailed.websiteURL?.absoluteString == "https://example.test/")
        let odooURL = "https://example.test/odoo/contacts/1797"
        let directLink = detailedJSON.replacingOccurrences(of: "https://example.test/", with: odooURL)
        let odooContact = try JSONDecoder().decode(LDAPContact.self, from: Data(directLink.utf8))
        precondition(odooContact.websiteURL?.absoluteString == odooURL)
        let photoJSON = detailedJSON.replacingOccurrences(of: #""id":"max""#, with: #""id":"max","thumbnail":"/9j/2Q==""#)
        let withPhoto = try JSONDecoder().decode(LDAPContact.self, from: Data(photoJSON.utf8))
        precondition(withPhoto.thumbnail == "/9j/2Q==" && withPhoto.cardName == detailed.cardName)
        for unsafeWebsite in ["javascript:alert(1)", "https://user@example.test", "file:///private/tmp/file", "https:///path"] {
            let unsafe = detailedJSON.replacingOccurrences(of: "https://example.test/", with: unsafeWebsite)
            let response = try JSONDecoder().decode(LDAPContact.self, from: Data(unsafe.utf8))
            precondition(response.websiteURL == nil)
        }

        var reply: CheckedContinuation<LDAPSearchResult, Error>?
        let oldRequest = Task { @MainActor in
            await book.search(query: "Anna") { _ in try await withCheckedThrowingContinuation { reply = $0 } }
        }
        while reply == nil { await Task.yield() }
        precondition(book.contacts.isEmpty)
        await book.search(query: "Anna Berger") { _ in result }
        reply?.resume(throwing: CocoaError(.fileReadCorruptFile)); await oldRequest.value
        precondition(book.contacts.count == 1 && book.error == nil && !book.loading)

        reply = nil
        let tenantRequest = Task { @MainActor in
            await book.search(query: "Anna") { _ in try await withCheckedThrowingContinuation { reply = $0 } }
        }
        while reply == nil { await Task.yield() }
        book.setContext(TeamContext(tenantID: "beta", accountID: "owner", sessionID: UUID()), enabled: true, configured: true)
        reply?.resume(returning: result); await tenantRequest.value
        precondition(book.contacts.isEmpty && !book.loading)

        book.setContext(context, enabled: true, configured: true)
        let foreign = LDAPSearchResult(tenant_id: "other", contacts: result.contacts, truncated: false)
        await book.search(query: "Anna") { _ in foreign }
        precondition(book.contacts.isEmpty && book.error != nil)
        await book.search(query: "Anna") { _ in result }
        book.setContext(context, enabled: false, configured: true)
        precondition(book.contacts.isEmpty && !book.enabled)
        await book.search(query: "Anna") { _ in fatalError("Disabled directory must not search") }
        book.setContext(nil, enabled: true, configured: true)
        precondition(!book.enabled && !book.configured && book.contacts.isEmpty)
        print("PASS: address book decoding, card names, phone labels, contact details, website and mail links, call actions, query races, tenant changes, foreign replies, disable and logout")
    }
}
