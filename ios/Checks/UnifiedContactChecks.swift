import Foundation

@main
struct UnifiedContactChecks {
    static func main() {
        let name = "Anna Müller"
        let mobile = "0664 000 0101", international = "+43 (664) 000-0101", office = "+43 1 000 0234"
        func device(_ id: String, _ numbers: [String], _ label: String = "Anna Müller") -> DeviceContact {
            DeviceContact(id: id, name: label, numbers: numbers.enumerated().map {
                DevicePhoneNumber(id: String($0.offset), label: "Telefon", value: $0.element)
            }, organization: "Bauhaus")
        }
        func remote(_ id: String, _ numbers: [String], _ label: String = "Anna Müller",
                    phoneType: String = "phone") -> LDAPContact {
            LDAPContact(id: id, name: label, email: "anna@example.test", company: "Alpinbau",
                        phones: numbers.map { LDAPContact.Phone(label: phoneType, value: $0) },
                        thumbnail: nil, firstName: nil, lastName: nil, position: nil,
                        street: nil, street2: nil, city: nil, postalCode: nil, countryCode: nil, website: nil)
        }
        let anna = device("1", [mobile]), other = device("2", ["102"], "Zoe Berger")
        let odoo = remote("1", [international, office], "Alpinbau, Anna Müller")
        let member = TeamMember(id: "1", name: name, email: "am@example.test", number: "101",
                                personalDeviceCount: 0, personalDevices: [], mobileNumber: international)
        func search(_ term: String, _ devices: [DeviceContact] = [], _ companies: [LDAPContact] = [],
                    _ members: [TeamMember] = []) -> [ContactHit] {
            ContactHit.results(query: term, devices: devices, members: members, companies: companies)
        }

        let initial = search("   ", [other, anna], [odoo], [member])
        precondition(initial.compactMap(\.device) == [other, anna])
        precondition(initial.allSatisfy { $0.company == nil && $0.member == nil })
        let first = search("a", [anna], [odoo], [member])
        precondition(first.count == 2 && first.allSatisfy { $0.company == nil })
        precondition(search("Bauhaus", [anna]).first?.device == anna)
        precondition(search("00436640000101", [anna]).first?.device == anna)
        precondition(search("Anna 5", [anna]).isEmpty)
        precondition(search("am@example.test", [], [], [member]).first?.member == member)
        precondition(search("06640000101", [], [], [member]).first?.member == member)
        precondition(search("664000", [], [], [member]).first?.member == member)
        precondition(search("Wien", [], [odoo]).first?.company == odoo, "Keep server-side matches")
        precondition(search("Anna", [], [remote("2", [])]).first?.company?.phones.isEmpty == true)
        print("PASS: initial device order, source availability, search by organization, number and team e-mail")

        let hits = search("MULLER", [anna], [odoo], [member])
        precondition(hits.count == 2 && Set(hits.map(\.id)).count == 2)
        let linked = hits.first { $0.device == anna }
        precondition(linked?.company == odoo && linked?.member == nil && linked?.id == initial.last?.id)
        precondition(hits.first { $0.member == member }?.company == nil)
        precondition(search("Alpinbau", [anna], [odoo]).first?.device == anna)
        precondition(search("Anna", [device("1", [mobile, mobile])], [odoo]).count == 1)
        precondition(search("Anna", [anna], [remote("2", [international], "Anna Berger")]).count == 2)
        precondition(search("Anna", [anna], [remote("2", [office])]).count == 2)
        precondition(search("Anna", [device("1", ["101"])], [remote("1", ["101"])]).count == 2)
        precondition(search("Anna", [device("1", ["101"])], [odoo]).count == 2)
        precondition(search("Anna", [anna, device("2", [mobile])], [odoo]).count == 3)
        precondition(search("Anna", [anna], [odoo, remote("2", [mobile])]).count == 3)
        precondition(search("Anna", [anna, device("2", [office])], [odoo]).count == 3)
        precondition(search("Anna", [device("1", [mobile, office])],
                            [remote("1", [mobile]), remote("2", [office])]).count == 3)
        precondition(search("Anna", [anna, device("2", [mobile], "Otto Kern")], [odoo]).count == 2)
        print("PASS: stable device identity, linked contact, ambiguous names, switchboards and team isolation")

        let destinations = linked!.destinations(tenantID: nil)
        let savedDevice = anna.callContact(for: anna.numbers[0])
        let savedCompany = odoo.callContact(odoo.phones[0])
        precondition(destinations.count == 2 && destinations[0].contact == savedDevice)
        precondition(destinations[0].source == linked?.source && destinations[1].source == "Odoo")
        precondition(destinations[0].favorite(in: [savedCompany]) == savedCompany)
        precondition(destinations[0].favorite(in: [savedDevice]) == savedDevice)
        precondition(destinations[1].favorite(in: [savedCompany, savedDevice]) == nil)
        precondition(destinations[1].contact == odoo.callContact(odoo.phones[1]))
        let teamHit = hits.first { $0.member == member }!
        precondition(teamHit.destinations(tenantID: nil).isEmpty)
        let teamNumbers = teamHit.destinations(tenantID: "alpha")
        precondition(teamNumbers.count == 1 && teamNumbers[0].contact == member.callContact(tenantID: "alpha"))
        precondition(teamNumbers[0].favorite(in: [member.callContact(tenantID: "beta")!]) == nil)
        let fax = remote("fax", [international], phoneType: "facsimileTelephoneNumber")
        precondition(search("Anna", [anna], [fax]).count == 2)
        precondition(search("Anna", [], [fax]).first!.destinations(tenantID: "alpha").isEmpty)
        let localFax = DeviceContact(id: "fax", name: name,
            numbers: [.init(id: "fx", label: "Fax", value: international, isFax: true)])
        precondition(search("Anna", [localFax], [odoo]).count == 2)
        precondition(search("Anna", [localFax]).first!.destinations(tenantID: nil).isEmpty)
        print("PASS: deduplicated call destinations, device and Odoo favorite identities, tenant-bound team calls and fax exclusion")

        let sameExtension = device("3", ["101"], "Alfred Binder")
        let byNumber = search("101", [anna, sameExtension], [], [member])
        precondition(byNumber.map(\.id) == ["team:1", "device:3", "device:1"])
        let byName = search("Anna", [anna, device("3", [office], "Anna")], [], [member])
        precondition(byName.first?.name == "Anna")
        let large = (0..<5_001).map { device(String($0), ["+43 660 200 \($0)"], "Person \($0)") }
        precondition(search("Person 5000", large, [odoo], [member]).count == 2)
        print("PASS: exact extension, number and name before partial matches, 5,001 local contacts")
    }
}
