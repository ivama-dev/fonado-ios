import Foundation

struct OdooProviderScope: Equatable, Codable, Sendable {
    let tenant: String
    let account: String
}

enum OdooExportError: Error { case changed, invalid, denied }

/// Only complete generations for a single authenticated user can reach the extension.
struct OdooDirectoryDownload {
    struct Request: Encodable {
        let tenant_id: String
        let offset: Int
        let generation: String?
    }
    struct Page: Decodable {
        let schema_version: Int
        let tenant_id, self_user_id, generation: String
        let total, offset: Int
        let contacts: [OdooProviderContact]
    }
    private var ids = Set<String>()
    private var phones = Set<String>()
    private var contacts: [OdooProviderContact] = []
    private var total: Int?
    private var generation: String?
    let scope: OdooProviderScope
    init(scope: OdooProviderScope) { self.scope = scope }

    var request: Request { Request(tenant_id: scope.tenant, offset: contacts.count, generation: generation) }

    private static func digest(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    mutating func receive(_ page: Page) throws -> OdooContactSnapshot? {
        guard page.schema_version == 1, page.tenant_id == scope.tenant, page.self_user_id == scope.account,
              !scope.tenant.isEmpty, !scope.account.isEmpty, Self.digest(page.generation),
              (0...50000).contains(page.total), page.offset == contacts.count,
              page.contacts.count <= 200, contacts.count + page.contacts.count <= page.total,
              !page.contacts.isEmpty || page.total == 0 else { throw OdooExportError.invalid }
        if let generation, generation != page.generation { throw OdooExportError.changed }
        guard total == nil || total == page.total else { throw OdooExportError.invalid }
        total = page.total
        generation = page.generation
        for contact in page.contacts {
            guard Self.digest(contact.id), ids.insert(contact.id).inserted, !contact.name.isEmpty || !contact.company.isEmpty,
                  contact.phones.count <= 32 else { throw OdooExportError.invalid }
            for phone in contact.phones {
                guard ["phone","mobile"].contains(phone.label), phone.value.first == "+",
                      (8...16).contains(phone.value.utf8.count), phone.value.dropFirst().first != "0",
                      phone.value.utf8.dropFirst().allSatisfy({ (48...57).contains($0) }),
                      phones.insert(phone.value).inserted else { throw OdooExportError.invalid }
            }
        }
        contacts.append(contentsOf: page.contacts)
        guard contacts.count == page.total else { return nil }
        return OdooContactSnapshot(tenantID: scope.tenant, accountID: scope.account,
                                   generation: page.generation, contacts: contacts, date: Date())
    }
}

#if os(iOS) && !targetEnvironment(macCatalyst)
import SwiftUI
import ContactProvider

/// No session, Odoo credentials or private address-book access in the extension.
/// Only the explicit switch is allowed to call the system permission dialog.
@MainActor
final class OdooContactsController: ObservableObject {
    typealias Scope = OdooProviderScope
    typealias Loader = (OdooDirectoryDownload.Request) async throws -> OdooDirectoryDownload.Page
    @Published private(set) var company: String?
    @Published private(set) var enabled = false
    @Published private(set) var working = false
    @Published private(set) var count: Int?
    @Published private(set) var lastSync: Date?
    @Published private(set) var progress: String?
    @Published private(set) var error: String?
    @Published private(set) var cleanupPending = false

    private var scope: Scope?
    private var load: Loader?
    private var task: Task<Void, Never>?
    private var operation = UUID()
    private var attemptedAt: Date?
    private let defaults = UserDefaults.standard
    private let bindingKey = "fonado.odoo.provider.enabled.v1"
    private let pendingKey = "fonado.odoo.provider.cleanup.v1"
    private let lastSyncKey = "fonado.odoo.provider.lastSync.v1"

    private var saved: Scope? {
        guard let data = defaults.data(forKey: bindingKey) else { return nil }
        return try? JSONDecoder().decode(Scope.self, from: data)
    }

    init() {
        cleanupPending = defaults.bool(forKey: pendingKey)
        if cleanupPending { deactivate(); return }
        guard #available(iOS 18, *), saved == nil else { return }
        // A missing or unreadable opt-in cannot authorize a surviving domain.
        if defaults.object(forKey: bindingKey) != nil || (try? ContactProviderManager().isEnabled) == true {
            deactivate()
        } else {
            try? OdooContactStore.clear()
        }
    }

    func bind(_ next: Scope, company name: String, load: @escaping Loader) {
        guard #available(iOS 18, *) else { return }
        if next != scope {
            if let saved, saved != next { deactivate() }
            else if scope != nil && working { deactivate() }
            self.scope = next
            attemptedAt = nil
        }
        company = name
        self.load = load
        guard !working, !cleanupPending, saved == next else { return }
        do {
            guard try ContactProviderManager().isEnabled else { deactivate(); return }
        } catch { self.error = "Der iPhone-Kontaktanbieter ist derzeit nicht erreichbar."; return }
        enabled = true
        if let attemptedAt, Date().timeIntervalSince(attemptedAt) < 300 { return }
        synchronize(userInitiated: false)
    }

    func willSelect(_ next: Scope) {
        if let previous = scope ?? saved, previous != next { revoke() }
    }

    func revoke() {
        company = nil
        scope = nil
        load = nil
        if working || enabled || defaults.object(forKey: bindingKey) != nil || cleanupPending { deactivate() }
    }

    // Only explicit sign-out waits. Session expiry can run inside the download itself.
    func revokeAndWait() async -> Bool {
        revoke()
        await task?.value
        return !cleanupPending
    }

    // Serialize system operations, including a sign-out while enable() awaits iOS.
    private func enqueue(_ work: @escaping @MainActor (UUID) async -> Void) {
        let pending = task
        pending?.cancel()
        let id = UUID()
        operation = id
        working = true
        error = nil
        progress = nil
        task = Task { @MainActor [weak self] in
            await pending?.value
            guard let self, self.operation == id else { return }
            await work(id)
            if self.operation == id {
                self.working = false
                self.progress = nil
                self.task = nil
            }
        }
    }

    func deactivate() {
        guard #available(iOS 18, *) else { return }
        if cleanupPending && working { return }
        defaults.set(true, forKey: pendingKey)
        defaults.removeObject(forKey: bindingKey)
        defaults.removeObject(forKey: lastSyncKey)
        cleanupPending = true
        enabled = false
        count = nil
        lastSync = nil
        attemptedAt = nil
        // Revoke the data source immediately. An older download can no longer publish.
        try? OdooContactStore.clear()
        enqueue { [weak self] id in
            guard let self else { return }
            var failed = false
            do { try OdooContactStore.clear() } catch { failed = true }
            do {
                let manager = try ContactProviderManager()
                do { try await manager.reset() }
                catch ContactProviderError.domainNotRegistered {}
                catch { failed = true }
                if manager.isEnabled { try await manager.disable() }
            } catch ContactProviderError.domainNotRegistered {}
            catch { failed = true }
            guard self.operation == id else { return }
            if failed {
                self.error = "Entfernen noch nicht bestätigt. Bitte erneut versuchen oder den Anbieter in den iPhone-Einstellungen ausschalten."
            } else {
                self.cleanupPending = false
                self.defaults.removeObject(forKey: self.pendingKey)
            }
        }
    }

    func synchronize(userInitiated: Bool = true) {
        guard #available(iOS 18, *), !working, !cleanupPending, let scope, let load else { return }
        let activating = !enabled
        guard !activating || userInitiated else { return }
        attemptedAt = Date()
        enqueue { [weak self] id in
            guard let self else { return }
            var started = false
            @MainActor func check() throws {
                guard self.operation == id, !Task.isCancelled, self.scope == scope else { throw CancellationError() }
            }
            do {
                let manager = try ContactProviderManager()
                if !activating && !manager.isEnabled { self.deactivate(); return }
                self.progress = "Firmenadressbuch wird geprüft …"
                let stored = try await Task.detached(priority: .utility) { try OdooContactStore.read() }.value
                try check()
                if let stored {
                    guard !activating, self.saved == scope, stored.accountID == scope.account,
                          stored.tenantID == scope.tenant else {
                        self.deactivate()
                        self.error = "Eine frühere Kontaktliste wird entfernt. Bitte aktiviere den Anbieter anschließend erneut."
                        return
                    }
                    self.count = stored.contacts.count
                    self.lastSync = self.defaults.object(forKey: self.lastSyncKey) as? Date
                }
                var snapshot: OdooContactSnapshot?
                for attempt in 0...1 {
                    var download = OdooDirectoryDownload(scope: scope)
                    do {
                        repeat {
                            try check()
                            let page = try await load(download.request)
                            try check()
                            self.progress = "\(page.offset + page.contacts.count) von \(page.total) Kontakten"
                            snapshot = try download.receive(page)
                        } while snapshot == nil
                        break
                    } catch OdooExportError.changed where attempt == 0 { continue }
                }
                guard let snapshot else { throw OdooExportError.invalid }
                try check()
                self.progress = "An iOS übergeben …"
                if activating {
                    self.defaults.set(true, forKey: self.pendingKey)
                    started = true
                    if !manager.isEnabled { try await manager.enable() }
                    try check()
                    guard manager.isEnabled else { throw ContactProviderError.deniedByUser }
                    // An old, disabled domain must never contribute content to a new login.
                    try await manager.reset()
                    try check()
                }
                guard manager.isEnabled else { self.deactivate(); return }
                if stored?.generation != snapshot.generation {
                    try OdooContactStore.replace(snapshot)
                }
                try check()
                try await manager.signalEnumerator()
                try check()
                guard manager.isEnabled else { self.deactivate(); return }
                self.defaults.set(try JSONEncoder().encode(scope), forKey: self.bindingKey)
                // Unchanged generations retain their original file and change journal.
                let checkedAt = Date()
                self.defaults.set(checkedAt, forKey: self.lastSyncKey)
                self.defaults.removeObject(forKey: self.pendingKey)
                self.count = snapshot.contacts.count
                self.lastSync = checkedAt
                self.enabled = true
            } catch {
                guard self.operation == id else { return }
                if started || (error as? OdooExportError) == .denied || (error as? OdooExportError) == .invalid {
                    self.deactivate()
                }
                switch error {
                case ContactProviderError.deniedByUser:
                    self.error = "iOS hat den Zugriff nicht freigegeben. Prüfe die Kontaktanbieter in den Einstellungen."
                case OdooExportError.denied:
                    self.error = "Für dieses Konto ist das Odoo-Adressbuch nicht freigegeben."
                case OdooExportError.invalid:
                    self.error = "Der abgerufene Kontaktbestand konnte nicht bestätigt werden."
                default:
                    self.error = "Der Abgleich ist fehlgeschlagen. Prüfe die Verbindung und versuche es erneut."
                }
            }
        }
    }
}

@available(iOS 18, *)
struct OdooContactsLink: View {
    @ObservedObject var provider: OdooContactsController
    var body: some View {
        if provider.company != nil || provider.enabled || provider.cleanupPending {
            NavigationLink { OdooContactsSettings(provider: provider) } label: {
                Label("Odoo-Kontakte", systemImage: "person.crop.rectangle.stack")
            }
        }
    }
}

@available(iOS 18, *)
private struct OdooContactsSettings: View {
    @ObservedObject var provider: OdooContactsController
    @State private var confirmRemoval = false

    var body: some View {
        Form {
            Section {
                Toggle(isOn: Binding(get: { provider.enabled }, set: { value in
                    if value { provider.synchronize() } else { confirmRemoval = true }
                })) {
                    Label("Auf dem iPhone anzeigen", systemImage: "person.crop.rectangle.stack")
                }.disabled(provider.working || provider.cleanupPending || provider.company == nil)
                if let company = provider.company { LabeledContent("Firma", value: company) }
            } header: { SettingsHeader("Firmenadressbuch") } footer: {
                Text("Die Odoo-Kontakte erscheinen als eigene, schreibgeschützte Liste in Kontakte und stehen Telefon, Mail und Apps mit Kontaktzugriff zur Verfügung. Deine privaten Kontakte bleiben unverändert. Fonado überträgt sie nicht an Odoo.")
            }
            Section {
                if let count = provider.count { LabeledContent("An iOS übergeben", value: String(count)) }
                if let date = provider.lastSync { LabeledContent("Letzter Abgleich mit Fonado", value: date.formatted(date: .abbreviated, time: .shortened)) }
                if provider.working {
                    HStack { ProgressView(); Text(provider.progress ?? "Bitte warten …") }
                } else if provider.cleanupPending {
                    Button("Entfernen erneut versuchen") { provider.deactivate() }
                } else if provider.enabled {
                    Button("Jetzt aktualisieren") { provider.synchronize() }
                        .disabled(provider.company == nil)
                }
                if let message = provider.error { Text(message).foregroundStyle(.secondary) }
            } footer: {
                Text("Fonado prüft regelmäßig beim Öffnen, ob es Änderungen gibt. Mehrfach vergebene Telefonnummern bleiben ausgespart. Beim Ausschalten oder Abmelden entfernt Fonado nur die eigene Liste.")
            }
        }
        .navigationTitle("Odoo-Kontakte")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("Odoo-Kontakte von diesem iPhone entfernen?", isPresented: $confirmRemoval) {
            Button("Odoo-Liste entfernen", role: .destructive) { provider.deactivate() }
            Button("Abbrechen", role: .cancel) {}
        } message: { Text("Die Originale in Odoo und deine privaten Kontakte bleiben erhalten.") }
    }
}
#endif
