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
import CryptoKit

/// No session, Odoo credentials or private address-book access in the extension.
/// Only the explicit switch is allowed to call the system permission dialog.
@MainActor
final class OdooContactsController: ObservableObject {
    typealias Scope = OdooProviderScope
    typealias Loader = (OdooDirectoryDownload.Request) async throws -> OdooDirectoryDownload.Page
    typealias TeamLoader = @MainActor () async throws -> [OdooProviderContact]
    enum Source: String, Identifiable {
        case team = "Interne Durchwahlen"
        case odoo = "Odoo-Kontakte"
        var id: String { rawValue }
    }
    private struct BindingRecord: Codable {
        let scope: Scope
        let team, odoo: Bool
        let published: Set<Data>
        // Older versions only recorded the last check of *any* source.
        // Never count that as a complete refresh of this selection.
        let fullSync: Date?
    }
    var onDailyScheduleChanged: (() -> Void)?
    @Published private(set) var company: String?
    @Published private(set) var teamEnabled = false
    @Published private(set) var odooEnabled = false
    var enabled: Bool { teamEnabled || odooEnabled }
    @Published private(set) var working = false
    @Published private(set) var count: Int?
    @Published private(set) var lastSync: Date?
    @Published private(set) var progress: String?
    @Published private(set) var error: String?
    @Published private(set) var cleanupPending = false

    private var scope: Scope?
    private var load: Loader?
    private var loadTeam: TeamLoader?
    private var task: Task<Bool, Never>?
    private var operation = UUID()
    private var attemptedAt: Date?
    private let defaults = UserDefaults.standard
    private let legacyKey = "fonado.odoo.provider.enabled.v1"
    private let bindingKey = "fonado.contacts.provider.sources.v2"
    private let pendingKey = "fonado.odoo.provider.cleanup.v1"
    private let signalKey = "fonado.contacts.provider.needsSignal.v1"
    private let lastSyncKey = "fonado.odoo.provider.lastSync.v1"

    private var hasBinding: Bool {
        defaults.object(forKey: bindingKey) != nil || defaults.object(forKey: legacyKey) != nil
    }
    private var binding: BindingRecord? {
        if defaults.object(forKey: bindingKey) != nil {
            guard let data = defaults.data(forKey: bindingKey),
                  let record = try? JSONDecoder().decode(BindingRecord.self, from: data),
                  record.team || record.odoo else { return nil }
            return record
        }
        // Build 20 granted only Odoo. It never implies consent to publish the team.
        guard let data = defaults.data(forKey: legacyKey),
              let previous = try? JSONDecoder().decode(Scope.self, from: data) else { return nil }
        return BindingRecord(scope: previous, team: false, odoo: true, published: [], fullSync: nil)
    }
    private var saved: Scope? { binding?.scope }

    // The scheduler can run before a scene has bound its authenticated loaders.
    // A pending removal must never be treated as permission to download again.
    var backgroundScope: Scope? {
        guard #available(iOS 18, *), !cleanupPending, !defaults.bool(forKey: pendingKey),
              let saved, scope == nil || scope == saved,
              !saved.tenant.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !saved.account.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return saved
    }

    var lastFullSync: Date? {
        guard backgroundScope != nil else { return nil }
        return binding?.fullSync
    }

    // PushKit can arrive before the first scene. Keep only compact fingerprints
    // of acknowledged names in the consent record, never names or dial strings.
    private static func fingerprint(_ number: String, _ name: String) -> Data {
        Data(SHA256.hash(data: Data((number + ":" + name).utf8)))
    }

    func includesTeamNumber(_ number: String, name: String, scope expected: Scope) -> Bool {
        guard #available(iOS 18, *), !defaults.bool(forKey: signalKey), backgroundScope == expected,
              let binding, binding.scope == expected, binding.team,
              binding.published.contains(Self.fingerprint(number, name)) else { return false }
        return (try? ContactProviderManager().isEnabled) == true
    }

    init() {
        cleanupPending = defaults.bool(forKey: pendingKey)
        if cleanupPending { deactivate(); return }
        guard #available(iOS 18, *), saved == nil else { return }
        // A missing or unreadable opt-in cannot authorize a surviving domain.
        if hasBinding || (try? ContactProviderManager().isEnabled) == true {
            deactivate()
        } else {
            try? OdooContactStore.clear()
        }
    }

    func bind(_ next: Scope, company name: String, team: @escaping TeamLoader, load: @escaping Loader) {
        guard #available(iOS 18, *) else { return }
        if next != scope {
            if let saved, saved != next { deactivate() }
            else if scope != nil && working { deactivate() }
            self.scope = next
            attemptedAt = nil
        }
        company = name
        self.load = load
        self.loadTeam = team
        guard !working, !cleanupPending, let binding, binding.scope == next else { return }
        do {
            guard try ContactProviderManager().isEnabled else { deactivate(); return }
        } catch { self.error = "Der iPhone-Kontaktanbieter ist derzeit nicht erreichbar."; return }
        teamEnabled = binding.team
        odooEnabled = binding.odoo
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
        loadTeam = nil
        if working || enabled || hasBinding || cleanupPending { deactivate() }
        else { onDailyScheduleChanged?() }
    }

    // Only explicit sign-out waits. Session expiry can run inside the download itself.
    func revokeAndWait() async -> Bool {
        revoke()
        _ = await task?.value
        return !cleanupPending
    }

    // Serialize system operations, including a sign-out while enable() awaits iOS.
    @discardableResult
    private func enqueue(_ work: @escaping @MainActor (UUID) async -> Bool) -> Task<Bool, Never> {
        let pending = task
        pending?.cancel()
        let id = UUID()
        operation = id
        working = true
        error = nil
        progress = nil
        let queued = Task { @MainActor [weak self] in
            _ = await pending?.value
            guard let self, self.operation == id else { return false }
            let completed = await work(id)
            if self.operation == id {
                self.working = false
                self.progress = nil
                self.task = nil
            }
            return completed
        }
        task = queued
        return queued
    }

    func deactivate() {
        guard #available(iOS 18, *) else { return }
        if cleanupPending && working { return }
        defaults.set(true, forKey: pendingKey)
        defaults.removeObject(forKey: legacyKey)
        defaults.removeObject(forKey: bindingKey)
        defaults.removeObject(forKey: lastSyncKey)
        defaults.removeObject(forKey: signalKey)
        cleanupPending = true
        teamEnabled = false
        odooEnabled = false
        count = nil
        lastSync = nil
        attemptedAt = nil
        // Revoke the data source immediately. An older download can no longer publish.
        try? OdooContactStore.clear()
        onDailyScheduleChanged?()
        enqueue { [weak self] id in
            guard let self else { return false }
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
            guard self.operation == id else { return false }
            if failed {
                self.error = "Entfernen noch nicht bestätigt. Bitte erneut versuchen oder den Anbieter in den iPhone-Einstellungen ausschalten."
            } else {
                self.cleanupPending = false
                self.defaults.removeObject(forKey: self.pendingKey)
            }
            return !failed
        }
    }

    func set(_ source: Source, enabled value: Bool) {
        guard !working, !cleanupPending, scope != nil else { return }
        let team = source == .team ? value : teamEnabled
        let odoo = source == .odoo ? value : odooEnabled
        guard team != teamEnabled || odoo != odooEnabled else { return }
        guard team || odoo else { deactivate(); return }
        refresh(team: team, odoo: odoo, fetchTeam: source == .team && value,
                fetchOdoo: source == .odoo && value)
    }

    func synchronize(userInitiated: Bool = true) {
        guard enabled else { return } // Only the two explicit switches can grant consent.
        refresh(team: teamEnabled, odoo: odooEnabled, fetchTeam: teamEnabled, fetchOdoo: odooEnabled)
    }

    func refreshTeamIfEnabled() {
        guard teamEnabled else { return }
        refresh(team: true, odoo: odooEnabled, fetchTeam: true, fetchOdoo: false)
    }

    private struct BackgroundInputs {
        let scope: Scope
        let team: TeamLoader
        let load: Loader
    }

    // Keep the foreground loaders intact. A background launch has no UI and
    // can only refresh the exact sources that this account already opted into.
    func refreshInBackground(scope expected: Scope, team: @escaping TeamLoader,
                             load: @escaping Loader) async -> Bool {
        guard !working, backgroundScope == expected, let binding, binding.scope == expected else { return false }
        attemptedAt = nil // Failure must not throttle the next foreground retry.
        guard !Task.isCancelled else { return false }
        teamEnabled = binding.team
        odooEnabled = binding.odoo
        let inputs = BackgroundInputs(scope: expected, team: team, load: load)
        guard let job = refresh(team: binding.team, odoo: binding.odoo, fetchTeam: binding.team,
                                fetchOdoo: binding.odoo, background: inputs) else { return false }
        // The serialized job is unstructured so that logout can also cancel it.
        let result = await withTaskCancellationHandler {
            await job.value
        } onCancel: {
            job.cancel()
        }
        if cleanupPending { _ = await task?.value }
        return result && !Task.isCancelled && backgroundScope == expected
    }

    private static func validateTeam(_ rows: [OdooProviderContact]) throws -> Set<Data> {
        var numbers = Set<String>(), ids = Set<String>(), fingerprints = Set<Data>()
        for row in rows {
            guard row.id.hasPrefix("team:"), row.id.count > 5, ids.insert(row.id).inserted,
                  !row.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  row.phones.count == 1, let phone = row.phones.first, phone.label == "extension",
                  phone.value.utf8.count == 3, phone.value.first == "5",
                  phone.value.utf8.allSatisfy({ (48...57).contains($0) }),
                  numbers.insert(phone.value).inserted else { throw OdooExportError.invalid }
            fingerprints.insert(fingerprint(phone.value, row.name))
        }
        return fingerprints
    }

    @discardableResult
    private func refresh(team: Bool, odoo: Bool, fetchTeam: Bool, fetchOdoo: Bool,
                         background: BackgroundInputs? = nil) -> Task<Bool, Never>? {
        guard #available(iOS 18, *), !working, !cleanupPending,
              let scope = background?.scope ?? scope, let load = background?.load ?? load,
              let loadTeam = background?.team ?? loadTeam else { return nil }
        let activating = background == nil && !enabled
        guard activating || backgroundScope == scope else { return nil }
        let removing = (teamEnabled && !team) || (odooEnabled && !odoo)
        let selectionChanged = team != teamEnabled || odoo != odooEnabled
        let full = team == fetchTeam && odoo == fetchOdoo
        let previousFullSync = selectionChanged ? nil : lastFullSync
        if background == nil && (fetchOdoo || activating || !odoo) { attemptedAt = Date() }
        // Removal must work offline. Mark it pending before reading the other
        // source, so a process exit cannot restore a revoked selection.
        if removing { defaults.set(true, forKey: pendingKey) }
        return enqueue { [weak self] id in
            guard let self else { return false }
            var changingConsent = removing
            @MainActor func check() throws {
                guard self.operation == id, !Task.isCancelled,
                      self.scope == scope || (background != nil && self.scope == nil) else { throw CancellationError() }
            }
            do {
                try check()
                let manager = try ContactProviderManager()
                if !activating && !manager.isEnabled { self.deactivate(); return false }
                let stored = try await Task.detached(priority: .utility) { try OdooContactStore.read() }.value
                try check()
                if let stored {
                    guard !activating, self.saved == scope, stored.accountID == scope.account,
                          stored.tenantID == scope.tenant else {
                        self.deactivate()
                        self.error = "Eine frühere Kontaktliste wird entfernt. Bitte aktiviere den Anbieter anschließend erneut."
                        return false
                    }
                    self.count = stored.contacts.count
                    self.lastSync = self.defaults.object(forKey: self.lastSyncKey) as? Date
                } else if (team && !fetchTeam) || (odoo && !fetchOdoo) {
                    // A partial refresh cannot reconstruct the other source.
                    throw OdooSnapshotError.invalidSnapshot
                }
                // Read the other source only from the same authorized snapshot.
                // Toggling one source never contacts the other service.
                var internalRows = team && self.teamEnabled ? stored?.contacts.filter { $0.id.hasPrefix("team:") } ?? [] : []
                var externalRows = odoo && self.odooEnabled ? stored?.contacts.filter { !$0.id.hasPrefix("team:") } ?? [] : []
                if fetchTeam {
                    self.progress = "Interne Durchwahlen werden geladen …"
                    internalRows = try await loadTeam()
                    try check()
                }
                let published = try Self.validateTeam(internalRows)
                if fetchOdoo {
                    for attempt in 0...1 {
                        var download = OdooDirectoryDownload(scope: scope)
                        do {
                            while true {
                                try check()
                                let page = try await load(download.request)
                                try check()
                                self.progress = "\(page.offset + page.contacts.count) von \(page.total) Odoo-Kontakten"
                                if let snapshot = try download.receive(page) {
                                    externalRows = snapshot.contacts
                                    break
                                }
                            }
                            break
                        } catch OdooExportError.changed where attempt == 0 { continue }
                    }
                }
                try check()
                let contacts = internalRows + externalRows
                self.progress = "An iOS übergeben …"
                if selectionChanged {
                    self.defaults.set(true, forKey: self.pendingKey)
                    changingConsent = true
                }
                if activating {
                    if !manager.isEnabled { try await manager.enable() }
                    try check()
                    guard manager.isEnabled else { throw ContactProviderError.deniedByUser }
                    try await manager.reset()
                    try check()
                }
                guard manager.isEnabled else { self.deactivate(); return false }
                // Use both datasets, not just the Odoo generation. No replacement
                // for identical content, preserving the previous change journal.
                if stored?.contacts != contacts {
                    let snapshot = OdooContactSnapshot(tenantID: scope.tenant, accountID: scope.account,
                                                       generation: UUID().uuidString, contacts: contacts, date: Date())
                    // Once the file is atomically replaced it is complete. If
                    // iOS suspends us before acknowledging it, keep the consent
                    // and re-signal on the next run, including identical data.
                    self.defaults.set(true, forKey: self.signalKey)
                    try OdooContactStore.replace(snapshot)
                }
                try check()
                try await manager.signalEnumerator()
                try check()
                guard manager.isEnabled else { self.deactivate(); return false }
                let checkedAt = Date()
                let record = BindingRecord(scope: scope, team: team, odoo: odoo, published: published,
                                           fullSync: full ? checkedAt : previousFullSync)
                self.defaults.set(try JSONEncoder().encode(record), forKey: self.bindingKey)
                self.defaults.removeObject(forKey: self.legacyKey)
                if fetchTeam || fetchOdoo {
                    self.defaults.set(checkedAt, forKey: self.lastSyncKey)
                    self.lastSync = checkedAt
                }
                if full { self.attemptedAt = checkedAt }
                self.defaults.removeObject(forKey: self.pendingKey)
                self.defaults.removeObject(forKey: self.signalKey)
                self.count = contacts.count
                self.teamEnabled = team
                self.odooEnabled = odoo
                self.onDailyScheduleChanged?()
                return true
            } catch {
                guard self.operation == id else { return false }
                let interrupted = Task.isCancelled || error is CancellationError
                if changingConsent || (error as? OdooExportError) == .denied || (error as? OdooExportError) == .invalid
                    || (error as? ContactProviderError) == .deniedByUser
                    || (error as? ContactProviderError) == .domainNotRegistered {
                    self.deactivate()
                }
                if interrupted { return false }
                switch error {
                case ContactProviderError.deniedByUser:
                    self.error = "iOS hat den Zugriff nicht freigegeben. Prüfe die Kontaktanbieter in den iPhone-Einstellungen."
                case OdooExportError.denied:
                    self.error = "Für dieses Konto ist der Kontaktanbieter nicht freigegeben."
                case OdooExportError.invalid:
                    self.error = "Der abgerufene Kontaktbestand konnte nicht bestätigt werden."
                default:
                    self.error = "Der Abgleich ist fehlgeschlagen. Prüfe die Verbindung und versuche es erneut."
                }
                return false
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
                Label("iPhone-Kontakte", systemImage: "person.crop.rectangle.stack")
            }
        }
    }
}

@available(iOS 18, *)
private struct OdooContactsSettings: View {
    @ObservedObject var provider: OdooContactsController
    @State private var removal: OdooContactsController.Source?

    private func toggle(_ source: OdooContactsController.Source, enabled: Bool, icon: String) -> some View {
        Toggle(isOn: Binding(get: { enabled }, set: { value in
            if value { provider.set(source, enabled: true) } else { removal = source }
        })) {
            Label(source.rawValue, systemImage: icon)
        }.disabled(provider.working || provider.cleanupPending || provider.company == nil)
    }

    var body: some View {
        Form {
            Section {
                if let company = provider.company { LabeledContent("Firma", value: company) }
                toggle(.team, enabled: provider.teamEnabled, icon: "person.2")
            } header: { SettingsHeader("Team") } footer: {
                Text("Rufe Durchwahlen über Fonado an. Beim Tippen in Kontakte kann das iPhone die kurze Nummer über Mobilfunk wählen. Ob iOS den Namen beim Klingeln und im Verlauf erkennt, entscheidet Apple.")
            }
            Section {
                toggle(.odoo, enabled: provider.odooEnabled, icon: "person.crop.rectangle.stack")
            } header: { SettingsHeader("Firmenadressbuch") } footer: {
                Text("Fonado stellt die gewählten Kontakte in einer schreibgeschützten Liste bereit. Telefon, Mail und andere Apps mit Kontaktzugriff können sie sehen. Deine privaten Kontakte bleiben unverändert.")
            }
            Section {
                if let count = provider.count { LabeledContent("An iOS übergeben", value: String(count)) }
                if provider.enabled {
                    LabeledContent("Letzter Vollabgleich", value: provider.lastFullSync?.formatted(date: .abbreviated, time: .shortened) ?? "Ausstehend")
                }
                if provider.working {
                    HStack { ProgressView(); Text(provider.progress ?? "Bitte warten …") }
                } else if provider.cleanupPending {
                    Button("Entfernen erneut versuchen") { provider.deactivate() }
                } else if provider.enabled {
                    Button("Jetzt aktualisieren") { provider.synchronize() }.disabled(provider.company == nil)
                }
                if let message = provider.error { Text(message).foregroundStyle(.secondary) }
            } footer: {
                Text("Fonado aktualisiert die gewählten Kontakte beim Öffnen und plant täglich einen Abgleich im Hintergrund. iOS entscheidet, wann der Abgleich ausgeführt wird. Beim Abmelden entfernt Fonado die gesamte Fonado-Liste von diesem iPhone.")
            }
        }
        .navigationTitle("iPhone-Kontakte")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("Kontakte vom iPhone entfernen?", isPresented: Binding(
            get: { removal != nil }, set: { if !$0 { removal = nil } }
        ), presenting: removal) { source in
            Button("\(source.rawValue) entfernen", role: .destructive) { provider.set(source, enabled: false) }
            Button("Abbrechen", role: .cancel) {}
        } message: { _ in
            Text("Die Originaldaten bleiben erhalten. Die andere Auswahl ändert sich nicht.")
        }
    }
}
#endif
