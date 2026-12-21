import Contacts
import SwiftUI

enum ContactSheetMode {
    case overview, numbers, favorites
}

private extension ContactHit {
    var initials: String {
        name.split(whereSeparator: \.isWhitespace).prefix(2).compactMap(\.first).map(String.init).joined().uppercased()
    }

    var portrait: String? { member?.picture ?? company?.thumbnail }

    func summary(_ targets: [ContactDestination]) -> String {
        if let member { return member.number.map { "Team · \($0)" } ?? "Team" }
        if device == nil, let organization = company?.cardCompany { return "Odoo · \(organization)" }
        if targets.count > 1 { return "\(source) · \(targets.count) Nummern" }
        if let value = targets.first?.contact.number { return "\(source) · \(value)" }
        return source
    }
}

private struct SearchPresence: View {
    @EnvironmentObject private var customer: CustomerAccount
    let member: TeamMember

    var body: some View {
        let presence = customer.telephonePresence(for: member.id)
        let text = presence.transferStatus(for: member)
        let color: Color = presence.state == "busy" ? .red : presence.state == "unknown" ? .secondary
            : presence.state == "idle" && text == presence.label ? .green : .orange
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 7, height: 7).accessibilityHidden(true)
            Text(text)
        }
        .font(FonadoStyle.font(.footnote))
        .foregroundStyle(FonadoStyle.secondaryInk)
    }
}

struct SearchContactRow: View {
    let hit: ContactHit
    let tenant: TeamContext?
    let open: (ContactSheetMode) -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let targets = hit.destinations(tenantID: tenant?.tenantID)
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(spacing: 2))
        layout {
            Button { open(.overview) } label: {
                HStack(spacing: 12) {
                    if !typeSize.isAccessibilitySize {
                        ProfilePortrait(thumbnail: hit.portrait, initials: hit.initials, size: 42)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text(hit.name).font(FonadoStyle.font(.headline)).foregroundStyle(.primary)
                        let subtitle = Text(hit.summary(targets)).font(FonadoStyle.font(.footnote)).foregroundStyle(FonadoStyle.secondaryInk)
                        if let member = hit.member {
                            ViewThatFits(in: .horizontal) {
                                HStack(spacing: 9) { subtitle; SearchPresence(member: member) }
                                    .fixedSize(horizontal: true, vertical: false)
                                VStack(alignment: .leading, spacing: 3) { subtitle; SearchPresence(member: member) }
                            }
                        } else {
                            subtitle
                        }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity, minHeight: 54, alignment: .leading)
                .padding(.vertical, 10)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("Kontaktdaten anzeigen")
            ContactActions(hit: hit, tenant: tenant, targets: targets, open: open)
        }
    }
}

/// Keep direct calls, the number chooser and favorites on separate controls.
private struct ContactActions: View {
    @EnvironmentObject private var phone: PhoneStore
    @EnvironmentObject private var customer: CustomerAccount
    let hit: ContactHit
    let tenant: TeamContext?
    let targets: [ContactDestination]
    var open: ((ContactSheetMode) -> Void)?
    var close: (() -> Void)?
    var favoritesOnly = false

    private var allowed: Bool {
        guard let member = hit.member else { return true }
        return tenant != nil && customer.teamContext == tenant && member.id != tenant?.accountID
            && customer.activeCloudMembership?.id == tenant?.tenantID
            && customer.teamDirectory.snapshot?.members.contains(member) == true
    }

    private var canCall: Bool {
        if let member = hit.member { return customer.canCallTeamMember(member) }
        return phone.registration == .registered && !phone.busy
    }

    var body: some View {
        if let first = targets.first, allowed {
            let marked = targets.contains { $0.favorite(in: phone.favorites) != nil }
            let title = open == nil ? "\(first.label) \(first.contact.number)" : hit.name
            HStack(spacing: 0) {
                if !favoritesOnly {
                    Button {
                        guard allowed, canCall else { return }
                        if targets.count > 1 { open?(.numbers); return }
                        close?()
                        if let member = hit.member { customer.callTeamMember(member) }
                        else { phone.start(first.contact) }
                    } label: {
                        Image(systemName: "phone")
                            .foregroundStyle(canCall ? FonadoStyle.accent : FonadoStyle.secondaryInk.opacity(0.55))
                            .frame(width: 44, height: 44).contentShape(Rectangle())
                    }
                    .accessibilityLabel(targets.count > 1 ? "\(title), Rufnummer auswählen" : "\(title) anrufen")
                    .disabled(!canCall)
                }
                Button {
                    guard allowed else { return }
                    if targets.count > 1 { open?(.favorites) }
                    else { phone.toggleFavorite(first.favorite(in: phone.favorites) ?? first.contact) }
                } label: {
                    Image(systemName: marked ? "star.fill" : "star")
                        .foregroundStyle(FonadoStyle.accent)
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .accessibilityLabel(targets.count > 1 ? "\(title), Favoriten auswählen" :
                    "\(title), \(marked ? "aus Favoriten entfernen" : "zu Favoriten hinzufügen")")
            }
            .buttonStyle(.borderless)
            .font(.system(size: 18))
            .tint(FonadoStyle.accent)
        }
    }
}

/// Contact details never become part of the search index or a server request.
private struct DeviceDetails: Sendable {
    var position = ""
    var emails: [String] = []
    var addresses: [String] = []
    var websites: [String] = []
    var portrait: Data?

    nonisolated static func read(_ id: String) throws -> Self {
        let keys: [CNKeyDescriptor] = [CNContactJobTitleKey, CNContactEmailAddressesKey,
            CNContactPostalAddressesKey, CNContactUrlAddressesKey, CNContactThumbnailImageDataKey]
            .map { $0 as CNKeyDescriptor }
        let card = try CNContactStore().unifiedContact(withIdentifier: id, keysToFetch: keys)
        return DeviceDetails(
            position: card.jobTitle,
            emails: card.emailAddresses.map { $0.value as String },
            addresses: card.postalAddresses.map { CNPostalAddressFormatter.string(from: $0.value, style: .mailingAddress) },
            websites: card.urlAddresses.map { $0.value as String },
            portrait: card.thumbnailImageData)
    }
}

struct ContactOverview: View {
    @EnvironmentObject private var phone: PhoneStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    let hit: ContactHit
    let tenant: TeamContext?
    let mode: ContactSheetMode
    @State private var details = DeviceDetails()
    @State private var detailsUnavailable = false

    private var title: String {
        switch mode {
        case .overview: return "Kontakt"
        case .numbers: return "Rufnummer auswählen"
        case .favorites: return "Favoriten auswählen"
        }
    }

    private func distinct(_ values: [String?]) -> [String] {
        var seen = Set<String>()
        return values.compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
    }

    var body: some View {
        let targets = hit.destinations(tenantID: tenant?.tenantID)
        NavigationStack {
            ScrollView {
                VStack(spacing: 18) {
                    identity
                    if !targets.isEmpty {
                        VStack(spacing: 0) {
                            ForEach(targets) { line in
                                if line.id != targets.first?.id { Divider() }
                                numberRow(line)
                            }
                        }
                        .padding(.horizontal, 14)
                        .background(FonadoStyle.surface, in: RoundedRectangle(cornerRadius: 22))
                    }
                    if mode == .overview { information }
                    if detailsUnavailable {
                        Text("Zusätzliche iPhone-Kontaktdaten konnten nicht geladen werden.")
                            .font(FonadoStyle.font(.footnote)).foregroundStyle(FonadoStyle.secondaryInk)
                    }
                    if let notice = phone.notice { Text(notice).font(FonadoStyle.font(.footnote)).foregroundStyle(FonadoStyle.secondaryInk) }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .frame(maxWidth: 620)
                .frame(maxWidth: .infinity)
            }
            .background(FonadoStyle.background)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Fertig") { dismiss() } }
            }
        }
        .tint(FonadoStyle.accent)
        .presentationDetents(typeSize.isAccessibilitySize ? [.large] : [mode == .overview ? .fraction(0.84) : .medium, .large])
        .presentationDragIndicator(.visible)
        .task(id: hit.device?.id) {
            guard mode == .overview, let id = hit.device?.id else { return }
            let worker = Task.detached(priority: .userInitiated) { try DeviceDetails.read(id) }
            let card = try? await worker.value
            guard !Task.isCancelled else { return }
            guard let card else { detailsUnavailable = true; return }
            details = card
        }
    }

    private var identity: some View {
        VStack(spacing: 6) {
            if mode == .overview {
                if let data = details.portrait, let photo = UIImage(data: data) {
                    Image(uiImage: photo).resizable().scaledToFill().frame(width: 88, height: 88)
                        .clipShape(Circle()).accessibilityHidden(true)
                } else {
                    ProfilePortrait(thumbnail: hit.portrait, initials: hit.initials, size: 88)
                }
            }
            Text(hit.name).font(FonadoStyle.font(.title2, weight: .bold)).accessibilityAddTraits(.isHeader)
            if mode == .overview {
                let info = distinct([hit.company?.position, hit.member?.position, details.position,
                                     hit.company?.cardCompany, hit.device?.organization])
                    .filter { $0.caseInsensitiveCompare(hit.name) != .orderedSame }
                if !info.isEmpty {
                    Text(info.joined(separator: " · ")).font(FonadoStyle.font(.subheadline)).foregroundStyle(FonadoStyle.secondaryInk)
                }
            }
            HStack(spacing: 10) {
                Text(hit.source).font(FonadoStyle.font(.footnote, weight: .semibold)).foregroundStyle(FonadoStyle.accent)
                if let member = hit.member { SearchPresence(member: member) }
            }
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
    }

    private func numberRow(_ line: ContactDestination) -> some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2))
            : AnyLayout(HStackLayout(spacing: 4))
        return layout {
            VStack(alignment: .leading, spacing: 5) {
                Text(hit.company != nil && hit.device != nil ? "\(line.label) · \(line.source)" : line.label)
                    .font(FonadoStyle.font(.footnote)).foregroundStyle(FonadoStyle.secondaryInk)
                Text(line.contact.number).font(FonadoStyle.font(.headline)).textSelection(.enabled)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            ContactActions(hit: hit, tenant: tenant, targets: [line], close: { dismiss() }, favoritesOnly: mode == .favorites)
        }
        .padding(.vertical, 12)
    }

    private var information: some View {
        let emails = distinct([hit.company?.email, hit.member?.email] + details.emails)
        let addresses = distinct([hit.company?.addressLines.joined(separator: ", ")] + details.addresses)
        let sites = distinct([hit.company?.website] + details.websites)
        let deviceFax = hit.device?.numbers.filter(\.isFax).map(\.value) ?? []
        let companyFax = hit.company?.phones.filter { $0.displayLabel == "Fax" }.map(\.value) ?? []
        let fax = distinct(deviceFax + companyFax)
        return VStack(spacing: 0) {
            if let mobile = hit.member?.mobileNumber, !mobile.isEmpty {
                field("Mobil", icon: "iphone", text: mobile)
            }
            ForEach(emails, id: \.self) { email in
                field("E-Mail", icon: "envelope", text: email, url: LDAPContact.emailURL(for: email))
            }
            ForEach(addresses, id: \.self) { address in
                field("Adresse", icon: "mappin.and.ellipse", text: address)
            }
            ForEach(sites, id: \.self) { site in
                if let url = LDAPContact.websiteURL(for: site) {
                    let isOdoo = site == hit.company?.website && url.path.hasPrefix("/odoo/contacts/")
                    field(isOdoo ? "Odoo" : "Webseite", icon: isOdoo ? "person.text.rectangle" : "globe",
                          text: isOdoo ? "In Odoo öffnen" : (url.host ?? site), url: url)
                } else if !site.contains("://") {
                    field("Webseite", icon: "globe", text: site)
                }
            }
            ForEach(fax, id: \.self) { value in field("Fax", icon: "printer", text: value) }
            if let status = hit.member?.availability, !status.description.isEmpty {
                field("Status", icon: "text.bubble", text: status.description)
            }
        }
        .padding(.horizontal, 16)
        .background(FonadoStyle.surface, in: RoundedRectangle(cornerRadius: 22))
    }

    private func field(_ label: String, icon: String, text: String, url: URL? = nil) -> some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: icon).foregroundStyle(FonadoStyle.accent).frame(width: 24).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(label).foregroundStyle(FonadoStyle.secondaryInk).font(FonadoStyle.font(.footnote))
                if let url {
                    Link(destination: url) {
                        HStack(spacing: 6) {
                            Text(text).multilineTextAlignment(.leading)
                            Spacer(minLength: 0)
                            Image(systemName: "arrow.up.right").font(.footnote)
                        }.foregroundStyle(FonadoStyle.accent).contentShape(Rectangle())
                    }
                } else {
                    Text(text).textSelection(.enabled)
                }
            }
            .font(FonadoStyle.font(.callout))
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        }
        .padding(.vertical, 10)
    }
}
