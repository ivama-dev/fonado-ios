import SwiftUI

struct AddressBookEntry: View {
    @ObservedObject var directory: LDAPAddressBook

    var body: some View {
        if directory.enabled {
            Section {
                NavigationLink {
                    AddressBookView(directory: directory)
                } label: {
                    Label("Adressbuch", systemImage: "book.closed")
                        .font(FonadoStyle.font(.headline))
                }
            }
        }
    }
}

private struct AddressBookView: View {
    @EnvironmentObject private var customer: CustomerAccount
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @ObservedObject var directory: LDAPAddressBook
    @State private var query = ""
    @State private var retry = 0

    private struct SearchRequest: Hashable {
        let context: TeamContext?
        let available: Bool
        let query: String
        let retry: Int
    }

    private var request: SearchRequest {
        SearchRequest(context: directory.context, available: directory.enabled && directory.configured,
                      query: query, retry: retry)
    }

    var body: some View {
        content
            .background(FonadoStyle.background)
            .navigationTitle("Adressbuch")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always),
                        prompt: "Name, E-Mail oder Telefonnummer")
            .task(id: request) {
                let search = request
                guard !Task.isCancelled else { return }
                directory.clear()
                guard search.available, !search.query.isEmpty else { return }
                do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
                guard search == request, !Task.isCancelled else { return }
                await customer.searchAddressBook(search.query)
            }
            .onChange(of: directory.context) { _, _ in query = "" }
            .onDisappear { directory.clear() }
    }

    @ViewBuilder private var content: some View {
        if !directory.enabled {
            ContentUnavailableView("Adressbuch nicht verfügbar", systemImage: "book.closed")
        } else if !directory.configured {
            ContentUnavailableView("Adressbuch wird eingerichtet", systemImage: "book.closed",
                                   description: Text("Die Verbindung muss in der Kundenverwaltung eingerichtet werden."))
        } else if directory.loading {
            ProgressView("Kontakte suchen …").frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let message = directory.error {
            ContentUnavailableView {
                Label("Suche fehlgeschlagen", systemImage: "exclamationmark.magnifyingglass")
            } description: {
                Text(message)
            } actions: {
                Button("Erneut suchen") { retry += 1 }
            }
        } else if directory.contacts.isEmpty {
            ContentUnavailableView(
                directory.searched ? "Keine Kontakte gefunden" : "Firmenadressbuch durchsuchen",
                systemImage: "magnifyingglass",
                description: Text(directory.searched
                    ? "Versuche einen anderen Namen, eine andere E-Mail-Adresse oder Telefonnummer."
                    : "Gib mindestens zwei Zeichen eines Namens, einer E-Mail-Adresse oder Telefonnummer ein.")
            )
        } else {
            let columns = horizontalSizeClass == .compact || dynamicTypeSize.isAccessibilitySize
                ? [GridItem(.flexible(), alignment: .top)] : [GridItem(.adaptive(minimum: 300), alignment: .top)]
            ScrollView {
                LazyVGrid(columns: columns, spacing: 12) {
                    ForEach(directory.contacts) { contact in
                        AddressBookCard(contact: contact)
                    }
                }
                .padding(16)
                if directory.truncated {
                    Text("Weitere Treffer vorhanden. Bitte grenze die Suche ein.")
                        .font(FonadoStyle.font(.footnote))
                        .foregroundStyle(.secondary)
                        .padding([.horizontal, .bottom], 16)
                }
            }
            .scrollDismissesKeyboard(.interactively)
        }
    }
}

private struct AddressBookCard: View {
    @EnvironmentObject private var phone: PhoneStore
    let contact: LDAPContact

    private var initials: String {
        contact.cardName.split(whereSeparator: \.isWhitespace).prefix(2)
            .compactMap(\.first).map(String.init).joined().uppercased()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 12) {
                ProfilePortrait(thumbnail: contact.thumbnail, initials: initials, size: 48)
                VStack(alignment: .leading, spacing: 3) {
                    Text(contact.cardName)
                        .font(FonadoStyle.font(.headline))
                        .accessibilityAddTraits(.isHeader)
                    if let company = contact.cardCompany { Text(company).foregroundStyle(.secondary) }
                    if let position = contact.position, !position.isEmpty { Text(position).foregroundStyle(.secondary) }
                }
                .fixedSize(horizontal: false, vertical: true)
            }

            if let email = contact.emailURL {
                Link(destination: email) {
                    Label(contact.email, systemImage: "envelope")
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .foregroundStyle(FonadoStyle.accent)
                .tint(FonadoStyle.accent)
                .accessibilityLabel("Neue E-Mail an \(contact.email)")
            } else if !contact.email.isEmpty {
                Label(contact.email, systemImage: "envelope").foregroundStyle(.secondary)
            }
            if !contact.addressLines.isEmpty {
                Label(contact.addressLines.joined(separator: ", "), systemImage: "mappin")
                    .foregroundStyle(.secondary)
            }
            if let website = contact.websiteURL {
                Link(destination: website) {
                    Label(website.path.hasPrefix("/odoo/contacts/") ? "In Odoo öffnen" : (website.host ?? website.absoluteString),
                          systemImage: "arrow.up.right.square")
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .foregroundStyle(FonadoStyle.accent)
                .tint(FonadoStyle.accent)
            }

            if !contact.phones.isEmpty {
                Divider()
                ForEach(Array(contact.phones.enumerated()), id: \.offset) { _, number in
                    phoneRow(number)
                }
            }
        }
        .font(FonadoStyle.font(.subheadline))
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(FonadoStyle.surface, in: RoundedRectangle(cornerRadius: 14))
        .overlay {
            RoundedRectangle(cornerRadius: 14).strokeBorder(.primary.opacity(0.10))
                .allowsHitTesting(false)
        }
        .accessibilityElement(children: .contain)
    }

    private func phoneRow(_ number: LDAPContact.Phone) -> some View {
        let destination = contact.callContact(number)
        let favorite = phone.favorites.contains { $0.id == destination.id }
        return HStack(spacing: 4) {
            VStack(alignment: .leading, spacing: 3) {
                Text(number.displayLabel).font(FonadoStyle.font(.caption)).foregroundStyle(.secondary)
                Text(number.value).textSelection(.enabled)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
            Button { phone.toggleFavorite(destination) } label: {
                Image(systemName: favorite ? "star.fill" : "star")
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("\(number.displayLabel) \(number.value): \(favorite ? "Aus Favoriten entfernen" : "Zu Favoriten hinzufügen")")
            Button { phone.start(destination) } label: {
                Image(systemName: "phone")
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("\(number.displayLabel) \(number.value) anrufen")
            .disabled(phone.registration != .registered || phone.busy)
        }
        .buttonStyle(.borderless)
        .tint(FonadoStyle.accent)
    }
}
