import Contacts
import SwiftUI

struct ContactsTabView: View {
    @EnvironmentObject private var customer: CustomerAccount

    var body: some View {
        ContactSearchView(team: customer.teamDirectory, book: customer.addressBook)
    }
}

private struct ContactSearchView: View {
    @EnvironmentObject private var customer: CustomerAccount
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    @ObservedObject var team: TeamDirectory
    @ObservedObject var book: LDAPAddressBook
    @StateObject private var directory = ContactsDirectory()
    @State private var query = ""
    @FocusState private var searching: Bool
    @State private var selection: Selection?
    @State private var visible = false
    @State private var retry = 0
    @State private var completed: BookRequest?
    @State private var batch: (input: SearchInput, hits: [ContactHit])?

    // Key the work by actual search data, not by presence / registration updates.
    private struct SearchInput: Equatable, Sendable {
        let active: Bool
        let query: String
        let devices: [DeviceContact]
        let members: [TeamMember]
        let companies: [LDAPContact]

        func results() -> [ContactHit] {
            ContactHit.results(query: query, devices: devices, members: members, companies: companies)
        }
    }

    private struct Selection: Identifiable {
        let id: String
        let mode: ContactSheetMode
    }

    private struct BookRequest: Equatable {
        let context: TeamContext?
        let term: String
        let retry: Int
    }

    private var active: Bool { visible && scenePhase == .active }
    private var term: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var hasBook: Bool { book.enabled && book.configured }
    private var bookRequest: BookRequest? {
        guard active, hasBook, term.unicodeScalars.count >= 2 else { return nil }
        return BookRequest(context: book.context, term: term, retry: retry)
    }

    // A user can select a different company in Team. Never mix that company's
    // extensions with the active line's external directory.
    private var otherTeam: Bool {
        guard let tenant = customer.activeCloudMembership?.id, let context = team.context else { return false }
        return context.tenantID != tenant
    }
    private var searchTeam: TeamContext? {
        active && !term.isEmpty && !otherTeam ? team.context : nil
    }
    private var sources: String {
        var labels = [String]()
        if directory.canRead { labels.append("iPhone") }
        if hasBook { labels.append("Odoo") }
        if team.context != nil && !otherTeam { labels.append("Team") }
        guard labels.count > 1, let last = labels.popLast() else { return labels.first ?? "Kontakte" }
        return labels.joined(separator: ", ") + " und " + last
    }

    private var searchHint: String {
        if searching && hasBook { return "Ab zwei Zeichen geht dein Suchtext auch an Odoo." }
        return sources == "iPhone" ? "iPhone-Kontakte" : "\(sources) durchsuchen"
    }

    var body: some View {
        let current = completed != nil && bookRequest == completed
        let input = SearchInput(active: active, query: term,
                                devices: active && directory.canRead ? directory.contacts : [],
                                members: searchTeam == nil ? [] : team.snapshot?.members ?? [],
                                companies: current ? book.contacts : [])
        let ready = batch?.input == input
        // Keep the list in place while adding Odoo hits to this same local search.
        let enriching = !input.companies.isEmpty && batch?.input.companies.isEmpty == true
            && batch?.input.query == term && batch?.input.devices == input.devices
            && batch?.input.members == input.members
        let hits = ready || enriching ? batch?.hits ?? [] : []
        return List {
            if term.isEmpty && directory.contacts.isEmpty && (hasBook || team.context != nil && !otherTeam) {
                Text(searchHint).foregroundStyle(FonadoStyle.secondaryInk)
                    .listRowBackground(Color.clear)
            }
            if !hits.isEmpty {
                Section {
                    ForEach(hits) { hit in
                        SearchContactRow(hit: hit, tenant: team.context) { mode in
                            searching = false
                            selection = Selection(id: hit.id, mode: mode)
                        }
                        .listRowInsets(EdgeInsets(top: 0, leading: 14, bottom: 0, trailing: 6))
                    }
                } header: {
                    Text(term.isEmpty ? searchHint : "\(hits.count) Treffer")
                        .font(FonadoStyle.font(.footnote, weight: .medium))
                        .foregroundStyle(FonadoStyle.secondaryInk).textCase(nil)
                }
            }
            if !term.isEmpty {
                if otherTeam {
                    Button("Zum Team der aktiven Firma wechseln") { customer.selectTeamTenant(nil) }
                } else if team.isLoading && team.snapshot == nil {
                    ProgressView("Team laden …")
                } else if team.errorMessage != nil {
                    Button("Team erneut laden") { Task { await customer.refreshTeam() } }
                }
                if let request = bookRequest {
                    if request != completed || book.loading {
                        ProgressView("Odoo durchsuchen …")
                    } else if book.error != nil {
                        VStack(alignment: .leading, spacing: 6) {
                            if term.unicodeScalars.count > 128 {
                                Text("Bitte kürze die Odoo-Suche auf 128 Zeichen.")
                            } else {
                                Text("Die Suche in Odoo ist gerade nicht möglich.").foregroundStyle(FonadoStyle.secondaryInk)
                                Button("Odoo erneut durchsuchen") { retry += 1 }
                                    .foregroundStyle(FonadoStyle.accent)
                            }
                        }
                    } else if book.truncated {
                        Text("Weitere Treffer in Odoo. Bitte grenze die Suche ein.")
                    }
                } else if hasBook && term.unicodeScalars.count == 1 {
                    Text("Odoo wird ab zwei Zeichen durchsucht.").foregroundStyle(.secondary)
                } else if book.enabled && !book.configured {
                    Text("Das Firmenadressbuch ist noch nicht eingerichtet.").foregroundStyle(.secondary)
                }
            }
            if directory.isLoading {
                ProgressView("iPhone-Kontakte laden …")
            } else if let message = directory.errorMessage, directory.canRead {
                Text(message)
                Button("Erneut versuchen") { Task { await directory.refresh() } }
            }
            if ready && hits.isEmpty && !directory.isLoading && directory.errorMessage == nil &&
                (term.isEmpty ? directory.canRead : !team.isLoading && team.errorMessage == nil
                 && !otherTeam && (bookRequest == nil || current && book.error == nil)) {
                ContentUnavailableView(
                    term.isEmpty ? "Keine Kontakte mit Rufnummer" : "Keine Treffer",
                    systemImage: "person.crop.circle.badge.questionmark",
                    description: Text(term.isEmpty ? "Hier erscheinen deine freigegebenen iPhone-Kontakte mit Telefonnummer."
                                      : "Versuche einen anderen Namen, eine Firma oder eine Telefonnummer.")
                )
            }
            if !directory.canRead {
                accessView
            } else if directory.access == .limited {
                Section {
                    Text("Du siehst nur freigegebene iPhone-Kontakte.").foregroundStyle(.secondary)
                    Button("Freigabe verwalten") { openSettings() }
                }
            }
        }
        .font(FonadoStyle.font(.footnote))
        .scrollContentBackground(.hidden)
        .headerSearch(text: $query, focus: $searching, prompt: "Name, Firma oder Nummer")
        .background(FonadoStyle.background)
        .onAppear { visible = true }
        .onDisappear {
            visible = false
            selection = nil
            directory.clear()
            book.clear()
            completed = nil
            batch = nil
        }
        .task(id: input) {
            guard active else { batch = nil; return }
            let worker = Task.detached(priority: .userInitiated) { input.results() }
            let results = await withTaskCancellationHandler {
                await worker.value
            } onCancel: { worker.cancel() }
            guard !Task.isCancelled else { return }
            batch = (input, results)
            if let selection, !results.contains(where: { $0.id == selection.id }) { self.selection = nil }
        }
        .task(id: active) {
            if active { await directory.refresh() }
            else { selection = nil; directory.clear() }
        }
        .task(id: searchTeam) {
            if searchTeam != nil && !team.isLoading { await customer.refreshTeam() }
        }
        .task(id: bookRequest) {
            let request = bookRequest
            guard !Task.isCancelled else { return }
            completed = nil
            book.clear()
            guard let request else { return }
            do { try await Task.sleep(for: .milliseconds(320)) } catch { return }
            guard request == bookRequest, !Task.isCancelled else { return }
            await customer.searchAddressBook(request.term)
            guard request == bookRequest, !Task.isCancelled else { return }
            completed = request
        }
        .onChange(of: book.context) { _, _ in resetSearch() }
        .onChange(of: team.context) { _, _ in resetSearch() }
        .onReceive(NotificationCenter.default.publisher(for: .CNContactStoreDidChange)) { _ in
            selection = nil
            if active { Task { await directory.refresh() } }
        }
        .refreshable {
            retry += 1
            await directory.refresh()
            if searchTeam != nil { await customer.refreshTeam() }
        }
        .sheet(item: $selection) { selected in
            if let hit = batch?.hits.first(where: { $0.id == selected.id }) {
                ContactOverview(hit: hit, tenant: team.context, mode: selected.mode)
            }
        }
    }

    private func resetSearch() {
        selection = nil
        query = ""
        completed = nil
        book.clear()
    }

    private var accessView: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("iPhone-Kontakte", systemImage: "person.crop.circle")
                .font(FonadoStyle.font(.headline))
            if directory.access == .restricted {
                Text("Der Zugriff ist durch die Geräteeinstellungen eingeschränkt.")
            } else {
                if term.isEmpty {
                    Text("Deine iPhone-Kontakte werden auf dem Gerät durchsucht.").foregroundStyle(.secondary)
                }
                if directory.access == .notRequested {
                    Button("Kontakte freigeben") { Task { await directory.requestAccess() } }
                } else {
                    Button("Einstellungen öffnen") { openSettings() }
                }
            }
            if let message = directory.errorMessage { Text(message).foregroundStyle(.secondary) }
        }
        .buttonStyle(.borderless)
        .font(FonadoStyle.font(.subheadline))
        .padding(.vertical, 6)
    }

    private func openSettings() {
        if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
    }
}

/// Separate from the call button, so managing a favorite never starts a call.
struct DeviceContactFavoriteButton: View {
    @EnvironmentObject private var phone: PhoneStore
    let person: DeviceContact
    @State private var choosingNumber = false
    private func isFavorite(_ number: DevicePhoneNumber) -> Bool {
        let id = person.callContact(for: number).id
        return phone.favorites.contains { $0.id == id }
    }
    private var hasFavorite: Bool { person.numbers.contains { isFavorite($0) } }
    var body: some View {
        Group {
            if person.numbers.count == 1, let number = person.numbers.first {
                Button { phone.toggleFavorite(person.callContact(for: number)) } label: {
                    icon
                }
                .accessibilityLabel("\(person.name): \(isFavorite(number) ? "Aus Favoriten entfernen" : "Zu Favoriten hinzufügen")")
            } else {
                Button { choosingNumber = true } label: { icon }
                .accessibilityLabel("\(person.name): Favoriten-Rufnummern auswählen")
            }
        }
        .buttonStyle(.borderless)
        .tint(FonadoStyle.accent)
        .sheet(isPresented: $choosingNumber) {
            DeviceContactNumbersView(person: person, onCall: nil)
        }
    }
    private var icon: some View {
        Image(systemName: hasFavorite ? "star.fill" : "star")
            .font(FonadoStyle.font(.title3)).foregroundStyle(FonadoStyle.accent)
            .frame(width: 44, height: 44).contentShape(Rectangle())
    }
}

/// The same explicit number list is available from both the contact and its star.
struct DeviceContactNumbersView: View {
    @EnvironmentObject private var phone: PhoneStore
    @Environment(\.dismiss) private var dismiss
    let person: DeviceContact
    let onCall: ((Contact) -> Void)?
    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(person.numbers) { number in
                        let contact = person.callContact(for: number)
                        let favorite = phone.favorites.contains { $0.id == contact.id }
                        HStack(spacing: 12) {
                            if let onCall {
                                Button {
                                    dismiss()
                                    onCall(contact)
                                } label: {
                                    HStack {
                                        numberLabel(number)
                                        Spacer()
                                        Image(systemName: "phone").foregroundStyle(FonadoStyle.accent)
                                    }.contentShape(Rectangle())
                                }
                                .buttonStyle(.borderless)
                                .accessibilityLabel("\(number.label), \(number.value), anrufen")
                            } else {
                                numberLabel(number)
                                Spacer()
                            }
                            Button { phone.toggleFavorite(contact) } label: {
                                Image(systemName: favorite ? "star.fill" : "star")
                                    .font(FonadoStyle.font(.title3)).foregroundStyle(FonadoStyle.accent)
                                    .frame(width: 44, height: 44).contentShape(Rectangle())
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("\(number.label), \(number.value): \(favorite ? "Aus Favoriten entfernen" : "Zu Favoriten hinzufügen")")
                        }
                    }
                } footer: {
                    Text("Jede Rufnummer kann einzeln als Favorit gespeichert werden. Ein ausgefüllter Stern zeigt deine Auswahl.")
                }
                if let notice = phone.notice { Text(notice).foregroundStyle(.secondary) }
            }
            .navigationTitle(person.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Fertig") { dismiss() } } }
        }
        .tint(FonadoStyle.accent)
    }
    private func numberLabel(_ number: DevicePhoneNumber) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(number.label).font(FonadoStyle.font(.subheadline)).foregroundStyle(.secondary)
            Text(number.value).foregroundStyle(.primary)
        }.padding(.vertical, 4)
    }
}
