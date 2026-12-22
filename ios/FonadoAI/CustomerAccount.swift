import SwiftUI
import Security
import AVFoundation
import CryptoKit
import Combine
import Contacts

private struct CustomerSummary: Decodable {
    let id: String
    let email: String
    let company: String
    let status: String
    let revision: Int
    let password_configured: Bool?
    let password_managed: Bool?
    let auth_method: String?
}

/// Stored only in the device's Keychain, never UserDefaults or an iCloud keychain.
struct RememberedCustomerSession: Codable {
    let token, refresh_token, device_id, user_id, email: String
    let expires_at, device_expires_at: Int
    var pending_request_id: String?
    func validated(deviceID: String, userID: String? = nil) throws -> Self {
        guard device_id == deviceID, UUID(uuidString: device_id) != nil,
              userID == nil || user_id == userID,
              (32...128).contains(token.count), (32...128).contains(refresh_token.count),
              !user_id.isEmpty, !email.isEmpty, expires_at <= device_expires_at else {
            throw PhoneError.message("Ungültige Geräteanmeldung vom Kontodienst.")
        }
        return self
    }
}
private struct CustomerConfiguration: Decodable {
    let revision: Int
    let configuration: Configuration
    struct Configuration: Decodable {
        let server, domain, username, authentication_name, password: String
        let port: Int
        let transport, stun_server, turn_server, turn_username, turn_password, turn_transport: String
        let stun_port, turn_port: Int
        let ice_enabled, turn_enabled, force_turn: Bool
        let media_encryption: String?
        let media_encryption_mandatory: Bool?
        func account() throws -> SIPAccount {
            var a = SIPAccount()
            a.server = server; a.domain = domain; a.username = username
            a.authenticationName = authentication_name; a.port = port
            guard let sipTransport = SIPTransport(rawValue: transport), let turnTransport = SIPTransport(rawValue: turn_transport) else {
                throw PhoneError.message("Die Konfiguration enthält einen unbekannten Transport.")
            }
            a.transport = sipTransport
            if let encryption = media_encryption {
                guard let media = SIPMediaEncryption(rawValue: encryption) else {
                    throw PhoneError.message("Unbekannte Medienverschlüsselung in der Konfiguration.")
                }
                a.mediaEncryption = media
            }
            if media_encryption_mandatory == true && a.mediaEncryption != .srtp {
                throw PhoneError.message("Diese Telefonie-Konfiguration erfordert SRTP.")
            }
            a.nat.iceEnabled = ice_enabled; a.nat.stunServer = stun_server; a.nat.stunPort = stun_port
            a.nat.turnEnabled = turn_enabled; a.nat.turnServer = turn_server; a.nat.turnPort = turn_port
            a.nat.turnUsername = turn_username; a.nat.turnTransport = turnTransport
            a.compatibility.forceTURN = force_turn
            return try a.validated()
        }
    }
}
private struct CloudDeviceConfiguration: Decodable {
    let status, tenant_id, device_id: String
    let schema_version: Int?
    let backend: String?
    let revision: Int?
    let configuration: CustomerConfiguration.Configuration?

    func validated(tenantID: String, deviceID: String) throws -> CustomerConfiguration.Configuration? {
        guard tenant_id == tenantID, device_id == deviceID else {
            throw PhoneError.message("Die Antwort gehört nicht zu deiner Firma oder diesem Gerät.")
        }
        if status == "provisioning" { return nil }
        guard status == "ready", schema_version == 1, backend == "asterisk",
              let revision, revision > 0, let configuration,
              configuration.transport == "TLS", configuration.port == 5061,
              configuration.server == configuration.domain,
              configuration.media_encryption == "SRTP", configuration.media_encryption_mandatory == true else {
            throw PhoneError.message("Die Cloud-Konfiguration konnte nicht sicher übernommen werden.")
        }
        _ = try configuration.account()
        return configuration
    }
}
struct CloudMembership: Decodable, Identifiable {
    let id, name, role: String
    let number: String?
    let trial: Trial
    let addressbook: AddressBook?
    enum CodingKeys: String, CodingKey { case id, name, role, trial, addressbook; case number = "extension" }
    struct Trial: Decodable {
        let expires_at: Int?
        let expired: Bool
        let telephony_status: String
    }
    struct AddressBook: Decodable {
        let enabled, configured: Bool
        let resolve_incoming: Bool?
        var odoo_contact_provider: Bool? = nil
    }
}
struct CallForwardingSettings: Decodable {
    let tenant_id: String
    let `extension`: String?
    let mode, target, status: String
    let revision: Int
    let external_available: Bool
}
private struct CloudSummary: Decodable {
    let tenants: [CloudMembership]
    let user: User?
    struct User: Decodable { let id: String; let picture: Picture? }
    struct Picture: Decodable { let thumbnail: String? }
}

/// Pure selection policy: never infer another person's account or silently pick a company.
enum CloudSetupDecision: Equatable {
    case waiting, chooseCompany, configure(String), keep(String)
}
enum CloudAutoSetup {
    static func decision(_ memberships: [CloudMembership], accountID: String,
                         selection: [String: String]?, endpoint: String, hasCredentials: Bool) -> CloudSetupDecision {
        guard !accountID.isEmpty else { return .waiting }
        let chosen: CloudMembership?
        if selection?["account_id"] == accountID,
           let previous = memberships.first(where: { $0.id == selection?["tenant_id"] }) {
            chosen = previous
        } else if memberships.count == 1 {
            chosen = memberships.first
        } else {
            return memberships.isEmpty ? .waiting : .chooseCompany
        }
        guard let chosen, let number = chosen.number, !number.isEmpty,
              !chosen.trial.expired, chosen.trial.telephony_status == "internal_ready" else { return .waiting }
        if selection?["account_id"] == accountID, selection?["tenant_id"] == chosen.id,
           selection?["extension"] == number, selection?["endpoint_id"] == endpoint,
           !endpoint.isEmpty, hasCredentials { return .keep(chosen.id) }
        return .configure(chosen.id)
    }
}


// Account deletion transport is independent of login renewal: the original bearer
// and request ID recover the receipt if the server accepted a request but its reply was lost.
struct CustomerAccountDeletionAttempt: Codable {
    let requestID, email, ownerID, token: String
    func validated() throws -> Self {
        guard UUID(uuidString: requestID) != nil, !email.isEmpty, !ownerID.isEmpty,
              (32...128).contains(token.count) else {
            throw PhoneError.message("Die gespeicherte Löschanfrage konnte nicht gelesen werden.")
        }
        return self
    }
}
struct CustomerAccountDeletionReceipt: Codable {
    let status, request_id, message: String
    let requested_at, complete_by: Int
    func validated(for attempt: CustomerAccountDeletionAttempt) throws -> Self {
        guard status == "deletion_requested", request_id == attempt.requestID,
              requested_at > 0, complete_by >= requested_at, !message.isEmpty else {
            throw PhoneError.message("Die Löschanfrage wurde noch nicht eindeutig bestätigt. Bitte erneut versuchen.")
        }
        return self
    }
}
enum CustomerAccountDeletionError: LocalizedError {
    case notAccepted(String)
    var errorDescription: String? {
        switch self { case .notAccepted(let message): message }
    }
}
enum CustomerAccountDeletionTransport {
    static func submit(_ attempt: CustomerAccountDeletionAttempt, endpoint: URL, session: URLSession) async throws -> CustomerAccountDeletionReceipt {
        _ = try attempt.validated()
        var request = URLRequest(url: endpoint.appendingPathComponent("deletion"))
        request.httpMethod = "POST"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("Bearer " + attempt.token, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(["request_id": attempt.requestID, "confirmation": attempt.email])
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw PhoneError.message("Keine Antwort vom Kontodienst.") }
        guard (200..<300).contains(http.statusCode) else {
            struct Failure: Decodable {
                let error: String
                let deletion_not_accepted: Bool?
                let request_id: String?
            }
            let failure = try? JSONDecoder().decode(Failure.self, from: data)
            if http.statusCode == 401, failure?.deletion_not_accepted == true, failure?.request_id == attempt.requestID {
                throw CustomerAccountDeletionError.notAccepted(failure!.error)
            }
            throw PhoneError.message(failure?.error ?? "Die Löschanfrage wurde noch nicht bestätigt. Bitte erneut versuchen.")
        }
        return try JSONDecoder().decode(CustomerAccountDeletionReceipt.self, from: data).validated(for: attempt)
    }
}
// End account deletion transport.

@MainActor
final class CustomerAccount: ObservableObject {
    @Published var email = ""
    @Published var code = ""
    @Published var password = ""
    @Published var passwordConfirmation = ""
    @Published private(set) var passwordConfigured = false
    @Published private(set) var passwordManaged = false
    @Published private(set) var accountLoaded = false
    @Published private(set) var rememberedDevice = false
    private var signedInWithMicrosoft = false
    var needsPasswordSetup: Bool {
        signedIn && accountLoaded && !signedInWithMicrosoft && !passwordConfigured && !passwordManaged
    }
    @Published private(set) var busy = false
    @Published private(set) var message = ""
    @Published private(set) var signedIn = false
    @Published private(set) var accountDeletionPending = false
    @Published private(set) var accountDeletionReceipt: CustomerAccountDeletionReceipt?
    private var pendingAccountDeletion: CustomerAccountDeletionAttempt?
    private let deletionReceiptKey = "fonado.accountDeletion.receipt.v1"
    @Published private(set) var status = ""
    @Published private(set) var company = ""
    @Published private(set) var pictureThumbnail: String?
    @Published private(set) var cloudMemberships: [CloudMembership] = []
    let teamDirectory = TeamDirectory()
    private var incomingNames: IncomingTeamNames?
    private var sessionLockedAtLaunch = false
    let addressBook = LDAPAddressBook()
    #if os(iOS) && !targetEnvironment(macCatalyst)
    let odooContacts = OdooContactsController()
    #endif
    private var addressBookResolvesIncoming = false
    private var addressBookFlagsRevision = UUID()
    private var addressBookPolling: Task<Void, Never>?
    @Published private(set) var teamContext: TeamContext?
    @Published private(set) var availability: AvailabilitySnapshot?
    @Published private(set) var availabilityMessage = ""
    @Published private(set) var availabilitySaving = false
    private var availabilityReadID = UUID()
    @Published private(set) var teamPresence: TeamPresenceSnapshot?
    @Published private(set) var presenceContactNames: [String:String] = [:]
    private var presenceForeground = false
    private var presencePolling: Task<Void,Never>?
    private var presenceExpiry: Task<Void,Never>?
    private var presenceGeneration = UUID()
    private let presenceContacts = ContactsDirectory()
    private var presenceContactsLoaded = false
    private var presenceContactChanges: AnyCancellable?
    private var teamTenantChoice: String?
    private var teamSessionID = UUID()
    @Published private(set) var cloudMessage = ""
    @Published private(set) var configuringTenantID: String?
    private var deferredCloudSetup = false
    private var phoneObservation: AnyCancellable?
    private var availabilityPolling: Task<Void,Never>?
    @Published private(set) var challenge = ""
    @Published private(set) var pushStatus = "Telefonie wird geprüft …"
    @Published private(set) var deviceLimitTenantID: String?
    var deviceLimitMembership: CloudMembership? {
        cloudMemberships.first { $0.id == deviceLimitTenantID }
    }
    private var token = ""
    private var rememberedSession: RememberedCustomerSession?
    private var loginGeneration = UUID()
    private var renewalTask: Task<Void, Error>?
    private var accountID = ""
    private var revision = 0
    private weak var phone: PhoneStore?
    private var favoritesSync: CloudFavoritesSync?
    private var historySync: CloudCallHistorySync?
    private var historyMemberships: Set<String>?
    private let cloudSelectionKey = "fonado.cloud.selected.v2"
    private var cloudEnrollmentInFlight = false
    private var pushToken: Data?
    private let deviceID: String = {
        let key = "fonado.push.deviceID"
        if let saved = UserDefaults.standard.string(forKey: key), UUID(uuidString: saved) != nil { return saved }
        let created = UUID().uuidString.lowercased()
        UserDefaults.standard.set(created, forKey: key)
        return created
    }()
    private let endpoint = URL(string: "https://api.fonado.ai/v1/account/")!
    private var session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 20
        config.urlCache = nil
        config.httpCookieStorage = nil
        return URLSession(configuration: config)
    }()
    private var keychain: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "FonadoAI") + ".customer",
         kSecAttrAccount as String: "session"]
    }
    private var deletionKeychain: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "FonadoAI") + ".account-deletion",
         kSecAttrAccount as String: "pending"]
    }
    #if DEBUG
    private var testCredentialSink: ((Data) throws -> Void)?
    init(authenticationTests session: URLSession, credentialSink: @escaping (Data) throws -> Void) {
        self.session = session; testCredentialSink = credentialSink
    }
    private var teamPreviewSnapshot: TeamSnapshot?
    init(teamPreview: Bool) {
        precondition(teamPreview)
        teamPreviewSnapshot = TeamPreview.snapshot
        signedIn = true; email = "alex@example.invalid"; accountID = TeamPreview.snapshot.selfUserID
        accountLoaded = true
        cloudMemberships = [TeamPreview.membership]
        updateTeamContext()
    }
    #endif
    init() { restoreCredentials() }

    // A background VoIP launch can read the SIP account before the customer
    // session becomes accessible. Retry only this case on the next foreground entry.
    private func restoreCredentials() {
        var q = keychain; q[kSecReturnData as String] = true
        var item: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &item)
        sessionLockedAtLaunch = status == errSecInteractionNotAllowed
        if status == errSecSuccess,
           let data = item as? Data {
            if let saved = try? JSONDecoder().decode(RememberedCustomerSession.self, from: data).validated(deviceID: deviceID) {
                rememberedSession = saved; token = saved.token; email = saved.email
                rememberedDevice = true; signedIn = true
            } else if let saved = String(data: data, encoding: .utf8), (32...128).contains(saved.count) {
                token = saved; signedIn = true
            }
        }
        var deletionQuery = deletionKeychain
        deletionQuery[kSecReturnData as String] = true
        var deletionItem: CFTypeRef?
        if SecItemCopyMatching(deletionQuery as CFDictionary, &deletionItem) == errSecSuccess,
           let data = deletionItem as? Data,
           let attempt = try? JSONDecoder().decode(CustomerAccountDeletionAttempt.self, from: data).validated() {
            pendingAccountDeletion = attempt; accountDeletionPending = true; email = attempt.email
        }
        if let data = UserDefaults.standard.data(forKey: deletionReceiptKey) {
            accountDeletionReceipt = try? JSONDecoder().decode(CustomerAccountDeletionReceipt.self, from: data)
        }
    }
    private var incomingScope: IncomingTeamNames.Scope? {
        guard !accountDeletionPending, configuringTenantID == nil, let phone, phone.hasSavedPassword,
              let scope = IncomingTeamNames.Scope(selection: cloudSelection, endpoint: phone.account.username, device: deviceID),
              accountID.isEmpty || scope.owner == accountID else { return nil }
        if let saved = rememberedSession {
            guard saved.user_id == scope.owner, saved.device_id == deviceID,
                  saved.device_expires_at > Int(Date().timeIntervalSince1970) else { return nil }
        }
        if phone.cloudPushActive && !scope.matches(phone.cloudPushBinding) { return nil }
        if accountLoaded, let memberships = historyMemberships {
            guard signedIn, memberships.contains(scope.tenant),
                  activeCloudMembership?.id == scope.tenant ||
                  (phone.cloudPushActive && incomingNames?.offlineScope == scope) else { return nil }
        } else {
            guard signedIn || sessionLockedAtLaunch, phone.cloudPushActive, scope.matches(phone.cloudPushBinding)
            else { return nil }
        }
        return scope
    }

    private func incomingTeamContact(_ number: String) -> Contact? {
        guard let scope = incomingScope else { return nil }
        if let context = teamContext, context.accountID == scope.owner, context.tenantID == scope.tenant,
           context.sessionID == teamSessionID, teamDirectory.context == context, let team = teamDirectory.snapshot {
            return team.resolvedContact(number: number)
        }
        guard phone?.cloudPushActive == true else { return nil }
        return incomingNames?.contact(number, scope: scope)
    }

    func attach(phone: PhoneStore) {
        self.phone = phone
        #if os(iOS) && !targetEnvironment(macCatalyst)
        if accountDeletionPending || (!signedIn && !sessionLockedAtLaunch) { odooContacts.revoke() }
        #endif
        incomingNames = IncomingTeamNames()
        if accountDeletionPending || (!signedIn && !sessionLockedAtLaunch) { incomingNames?.clear() }
        phone.manager.resolveIncomingTeam = { [weak self] in self?.incomingTeamContact($0) }
        #if os(iOS) && !targetEnvironment(macCatalyst)
        phone.isPublishedTeamMember = { [weak self] contact in
            guard let self, let active = self.incomingScope,
                  let member = self.incomingTeamContact(contact.number),
                  member.name == contact.name else { return false }
            return self.odooContacts.includesTeamNumber(contact.number,
                name: contact.name.trimmingCharacters(in: .whitespaces),
                scope: .init(tenant: active.tenant, account: active.owner))
        }
        phone.confirmNativeTeamMember = { [weak self] number in
            guard let self, let active = self.incomingScope else { return nil }
            let team = try await self.readPhoneTeam(tenant: active.tenant, user: active.owner)
            guard self.incomingScope == active else { return nil }
            return team.resolvedContact(number: number)
        }
        #endif
        teamDirectory.didLoadTeam = { [weak self] context, snapshot in
            guard let self, self.teamContext == context, let scope = self.incomingScope,
                  context.tenantID == scope.tenant, context.accountID == scope.owner,
                  context.sessionID == self.teamSessionID else { return }
            if let snapshot {
                self.incomingNames?.replace(with: snapshot, scope: scope)
                #if os(iOS) && !targetEnvironment(macCatalyst)
                self.odooContacts.refreshTeamIfEnabled()
                #endif
                self.phone?.manager.refreshIncomingTeam()
            } else {
                self.incomingNames?.clear()
            }
        }
        presenceContactChanges = NotificationCenter.default.publisher(for:.CNContactStoreDidChange).sink { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.presenceContactsLoaded = false; self.presenceContacts.clear(); self.presenceContactNames = [:]
            }
        }
        attachHistorySync(phone: phone)
        attachFavoritesSync(phone: phone)
        if let owner = rememberedSession?.user_id { phone.selectFavoriteOwner(owner) }
        else { phone.clearFavoriteContext() }
        phone.resolveTeamContact = { [weak self] number in
            guard let self, self.teamContext?.tenantID == self.activeCloudMembership?.id else { return nil }
            return self.teamDirectory.snapshot?.resolvedContact(number: number)
        }
        phone.resolveAddressBookContact = { [weak self] number in
            await self?.lookupAddressBook(number)
        }
        phoneObservation = phone.objectWillChange.sink { [weak self] in
            guard self?.deferredCloudSetup == true else { return }
            Task { @MainActor [weak self] in
                guard let self, !self.busy, !phone.busy, !phone.connectionRestarting else { return }
                self.deferredCloudSetup = false
                await self.refresh()
            }
        }
        phone.onVoIPTokenChanged = { [weak self] value in self?.pushTokenChanged(value) }
        phone.onPushPreferenceChanged = { [weak self] in Task { await self?.enrollDeviceIfReady() } }
        phone.startVoIPTokenRegistration()
        availabilityPolling?.cancel()
        availabilityPolling = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for:.seconds(15)) } catch { return }
                if let self, self.signedIn, self.accountLoaded, !self.availabilitySaving {
                    await self.refreshAvailability()
                    await self.syncActivePhoneAvailability()
                }
            }
        }
        #if os(iOS) && !targetEnvironment(macCatalyst)
        // A scheduled cold launch reads only the selected directory sources.
        // The regular account refresh (including provisioning) runs on activation.
        if odooContacts.backgroundScope != nil && UIApplication.shared.applicationState == .background { return }
        #endif
        if signedIn { Task { await refresh() } }
    }
    private func pushTokenChanged(_ value: Data?) {
        pushToken = value
        if value == nil {
            pushStatus = "VoIP-Gerätetoken ungültig · Hintergrundanrufe noch nicht aktiv"
            if signedIn { Task { await removeCloudPush() } }
        } else {
            Task { await enrollDeviceIfReady() }
        }
    }
    private func storeCredential(_ data: Data) throws {
        #if DEBUG
        if let testCredentialSink { try testCredentialSink(data); return }
        #endif
        let attributes: [String: Any] = [kSecValueData as String: data, kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
        var result = SecItemUpdate(keychain as CFDictionary, attributes as CFDictionary)
        if result == errSecItemNotFound { result = SecItemAdd(keychain.merging(attributes) { _, new in new } as CFDictionary, nil) }
        guard result == errSecSuccess else { throw PhoneError.message("Anmeldung konnte nicht im Schlüsselbund gespeichert werden.") }
    }
    private func beginLogin(_ value: String) {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        odooContacts.revoke()
        #endif
        sessionLockedAtLaunch = false
        incomingNames?.clear()
        phone?.cancelCloudRegistrationIntent()
        favoritesSync?.setContext(nil); phone?.clearFavoriteContext()
        loginGeneration = UUID(); renewalTask?.cancel(); renewalTask = nil
        clearPresence()
        teamDirectory.setContext(nil)
        clearAddressBook()
        teamContext = nil; availability = nil; availabilityMessage = ""; teamTenantChoice = nil; teamSessionID = UUID()
        token = value; signedIn = true
        accountLoaded = false
        deviceLimitTenantID = nil
        pushStatus = "Telefonie wird geprüft …"
    }
    private func saveToken(_ value: String) throws {
        try storeCredential(Data(value.utf8))
        rememberedSession = nil; rememberedDevice = false
        beginLogin(value)
    }
    private func saveDevice(_ value: RememberedCustomerSession, newLogin: Bool) throws {
        let checked = try value.validated(deviceID: deviceID, userID: newLogin ? nil : rememberedSession?.user_id)
        try storeCredential(JSONEncoder().encode(checked))
        rememberedSession = checked; rememberedDevice = true
        if newLogin { beginLogin(checked.token) } else { token = checked.token }
        email = checked.email
    }
    /// A rejected credential ends this login locally. Never retire a device on behalf
    /// of the user or interrupt a separately configured SIP account.
    private func expireLogin(_ reason: MicrosoftAccess? = nil) throws -> Never {
        let linkedPhone = cloudSelection.map { selection in
            selection["endpoint_id"] == phone?.account.username &&
                (accountID.isEmpty || selection["account_id"] == accountID)
        } ?? false
        clearSession()
        if linkedPhone { try? phone?.unregister() }
        message = reason?.errorDescription ?? "Deine Anmeldung ist nicht mehr gültig. Bitte melde dich erneut an."
        throw PhoneError.message(message)
    }
    private func renewDevice() async throws {
        if let renewalTask { try await renewalTask.value; return }
        guard var saved = rememberedSession else { throw PhoneError.message("Bitte erneut anmelden.") }
        let generation = loginGeneration
        if saved.pending_request_id == nil { saved.pending_request_id = UUID().uuidString.lowercased() }
        // Persist the request ID before sending: a lost response can be retried safely.
        try saveDevice(saved, newLogin: false)
        let task = Task { @MainActor in
            var request = URLRequest(url: self.endpoint.appendingPathComponent("device/refresh"))
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode([
                "device_id": saved.device_id, "refresh_token": saved.refresh_token,
                "request_id": saved.pending_request_id!])
            let (data, response) = try await self.session.data(for: request, delegate: NoSignInRedirects())
            guard self.loginGeneration == generation else { throw CancellationError() }
            guard let http = response as? HTTPURLResponse else { throw PhoneError.message("Keine Antwort vom Kontodienst.") }
            guard (200..<300).contains(http.statusCode) else {
                if let reason = MicrosoftAccess.rejection(status: http.statusCode, data: data) {
                    try self.expireLogin(reason)
                }
                if http.statusCode == 401 { try self.expireLogin() }
                throw PhoneError.message((try? JSONDecoder().decode(Failure.self, from: data).error) ?? "Kontodienst vorübergehend nicht erreichbar.")
            }
            let result = try JSONDecoder().decode(RememberedCustomerSession.self, from: data)
            try self.saveDevice(result, newLogin: false)
        }
        renewalTask = task
        defer { if loginGeneration == generation { renewalTask = nil } }
        try await task.value
    }
    private struct Failure: Decodable { let error: String; let code: String? }
    private enum ProvisioningError: Error { case deviceLimitReached }
    enum CallTeamWriteError: LocalizedError {
        case accessChanged, conflict

        var errorDescription: String? {
            switch self {
            case .accessChanged: return "Die Berechtigung für dieses Rufteam hat sich geändert. Es wurde nichts gespeichert."
            case .conflict: return "Das Rufteam wurde inzwischen geändert. Bitte prüfe die aktuelle Besetzung und wähle erneut."
            }
        }
    }
    private func request<T: Decodable>(_ path: String, body: [String: String]? = nil) async throws -> T {
        try await requestData(path, bodyData: body.map { try JSONEncoder().encode($0) })
    }
    private func requestData<T: Decodable>(_ path: String, bodyData: Data? = nil, cloud: Bool = false, retry: Bool = true, passive: Bool = false, dailyContacts: Bool = false) async throws -> T {
        let base = cloud ? URL(string: "https://api.fonado.ai/v1/cloud/")! : endpoint
        var request = URLRequest(url: base.appendingPathComponent(path))
        request.cachePolicy = .reloadIgnoringLocalCacheData
        if !token.isEmpty { request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
        if let bodyData {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = bodyData
        }
        let generation = loginGeneration, sentToken = token
        let (data, response) = try await session.data(for: request, delegate: NoSignInRedirects())
        // A delayed reply from an old login must neither overwrite nor sign out a new login.
        guard loginGeneration == generation else { throw CancellationError() }
        guard let http = response as? HTTPURLResponse else { throw PhoneError.message("Keine Antwort vom Kontodienst.") }
        #if os(iOS) && !targetEnvironment(macCatalyst)
        if dailyContacts {
            try Task.checkCancellation()
            guard cloud, !sentToken.isEmpty, sentToken == token else { throw CancellationError() }
            // Renewal is handled once, before the job. A background read must
            // not sign the customer out, open a browser, or change SIP settings.
            if http.statusCode == 409, path == "addressbook/odoo-export" { throw OdooExportError.changed }
            if http.statusCode == 403 || http.statusCode == 404 ||
                (http.statusCode == 401 && rememberedSession == nil) { throw OdooExportError.denied }
            guard (200..<300).contains(http.statusCode) else { throw URLError(.badServerResponse) }
        }
        #endif
        guard (200..<300).contains(http.statusCode) else {
            // A speculative caller lookup must never refresh, revoke or switch the login.
            guard !passive else { throw CancellationError() }
            let authenticated = cloud || !["verify", "device/verify", "password", "code"].contains(path)
            let reason = MicrosoftAccess.rejection(status: http.statusCode, data: data)
            if authenticated, http.statusCode == 401 || reason != nil {
                guard signedIn, !sentToken.isEmpty else { throw CancellationError() }
                if sentToken != token {
                    // A concurrent refresh already rotated this token. Never revoke the
                    // fresh login or repeat a rotation on a delayed rejection.
                    guard retry else { throw CancellationError() }
                    return try await requestData(path, bodyData: bodyData, cloud: cloud, retry: false)
                }
                if let reason {
                    if path == "me" { try expireLogin(reason) }
                    // A policy for one company does not invalidate other memberships.
                    message = reason.localizedDescription
                    throw reason
                }
                if retry && rememberedSession != nil {
                    try await renewDevice()
                    guard loginGeneration == generation else { throw CancellationError() }
                    return try await requestData(path, bodyData: bodyData, cloud: cloud, retry: false)
                }
                try expireLogin()
            }
            if let reason { throw reason }
            if cloud, path == "team/read", [403, 404].contains(http.statusCode) {
                throw TeamDirectoryError.invalidResponse
            }
            #if os(iOS) && !targetEnvironment(macCatalyst)
            if cloud, path == "addressbook/odoo-export" {
                if http.statusCode == 409 { throw OdooExportError.changed }
                if [403, 404].contains(http.statusCode) { throw OdooExportError.denied }
            }
            #endif
            let failure = try? JSONDecoder().decode(Failure.self, from: data)
            if cloud, path == "device-configuration", http.statusCode == 409, failure?.code == "device_limit_reached" {
                throw ProvisioningError.deviceLimitReached
            }
            let text = failure?.error ?? "Kontodienst vorübergehend nicht erreichbar."
            if cloud && path == "favorites" && http.statusCode == 409 { throw FavoriteError.serverConflict }
            if cloud && (path == "availability/staffing" || path == "availability/pause") {
                if http.statusCode == 403 { throw CallTeamWriteError.accessChanged }
                if http.statusCode == 409 { throw CallTeamWriteError.conflict }
            }
            if cloud && path == "addressbook/lookup" && http.statusCode == 429 {
                throw LDAPAddressBookError.rateLimited
            }
            if cloud && path.hasPrefix("addressbook/") && [403, 404].contains(http.statusCode) {
                throw LDAPAddressBookError.unavailable
            }
            throw PhoneError.message(text)
        }
        return try JSONDecoder().decode(T.self, from: data)
    }
    private func perform(_ work: () async throws -> Void) async {
        guard !busy else { return }
        busy = true; message = ""
        defer { busy = false }
        do { try await work() }
        catch is CancellationError { return }
        catch { message = error.localizedDescription }
    }
    private func performEmailLogin(_ work: () async throws -> Void) async {
        await perform {
            let generation = loginGeneration
            let explicitLogin = !signedIn && token.isEmpty && !accountDeletionPending && accountDeletionReceipt == nil
            do {
                try await work()
            } catch MicrosoftAccess.required {
                // In-session device confirmation and background refresh must never
                // launch a browser. A second rejection propagates to the UI.
                guard explicitLogin, generation == loginGeneration else { throw MicrosoftAccess.required }
                try await completeMicrosoftLogin()
            }
        }
    }
    func sendCode() async {
        await performEmailLogin {
            struct Result: Decodable { let challenge: String }
            let result: Result = try await request("code", body: ["email": email.trimmingCharacters(in: .whitespacesAndNewlines)])
            challenge = result.challenge; code = ""
            message = "Wir haben dir einen Code geschickt. Er gilt zehn Minuten."
        }
    }
    func verify() async {
        await performEmailLogin {
            #if os(macOS)
            let result: RememberedCustomerSession = try await request("device/verify", body: [
                "challenge": challenge, "code": code, "device_id": deviceID,
                "device_name": String(ProcessInfo.processInfo.hostName.prefix(80))])
            try saveDevice(result, newLogin: true)
            #else
            struct Result: Decodable { let token: String }
            let result: Result = try await request("verify", body: ["challenge": challenge, "code": code])
            try saveToken(result.token)
            #endif
            challenge = ""; code = ""
            try await loadSummary()
        }
    }
    func setOwnPassword() async {
        await perform {
            defer { password = ""; passwordConfirmation = "" }
            guard password == passwordConfirmation else { throw PhoneError.message("Die Kennwörter stimmen nicht überein.") }
            let result: CustomerSummary = try await request("password/set", body: ["password": password])
            passwordConfigured = result.password_configured == true
            message = "Dein Kennwort ist hinterlegt. Dieser Rechner bleibt angemeldet."
        }
    }
    func signInWithMicrosoft() async {
        await perform { try await completeMicrosoftLogin() }
    }
    private func completeMicrosoftLogin() async throws {
        guard !signedIn, token.isEmpty, !accountDeletionPending, accountDeletionReceipt == nil else { return }
        let generation = loginGeneration
        challenge = ""; code = ""; password = ""; passwordConfirmation = ""
        do {
            try Task.checkCancellation()
            let attempt = MicrosoftSignIn(platform: .ios)
            let callback = try await attempt.authorize()
            guard loginGeneration == generation, !signedIn, !accountDeletionPending else { throw CancellationError() }
            struct Result: Decodable { let token, user_id, email: String }
            let result: Result = try await attempt.exchange(callback, using: session)
            guard loginGeneration == generation, !signedIn, !accountDeletionPending else { throw CancellationError() }
            guard (32...128).contains(result.token.count), !result.user_id.isEmpty, !result.email.isEmpty else {
                throw PhoneError.message("Ungültige Anmeldung vom Kontodienst.")
            }
            try saveToken(result.token)
            email = result.email
        } catch is CancellationError {
            guard generation == loginGeneration, !Task.isCancelled else { throw CancellationError() }
            message = "Microsoft-Anmeldung abgebrochen. Du kannst dich erneut anmelden."
            return
        }
        try await loadSummary()
    }
    func signInWithPassword() async {
        await performEmailLogin {
            defer { password = "" }
            struct Result: Decodable { let token: String }
            let result: Result = try await request("password", body: [
                "email": email.trimmingCharacters(in: .whitespacesAndNewlines), "password": password])
            try saveToken(result.token); challenge = ""; code = ""
            try await loadSummary()
        }
    }
    private func loadSummary() async throws {
        defer { updateHistoryContext() }
        let result: CustomerSummary = try await request("me")
        email = result.email; company = result.company; status = result.status
        accountID = result.id; revision = result.revision
        passwordConfigured = result.password_configured == true
        passwordManaged = result.password_managed == true
        signedInWithMicrosoft = result.auth_method == "entra"
        accountLoaded = true
        let legacyOwner = (UserDefaults.standard.dictionary(forKey: cloudSelectionKey) as? [String: String])?["account_id"]
        phone?.selectFavoriteOwner(accountID, importLegacy: legacyOwner == accountID)
        favoritesSync?.setContext(phone?.favoriteSyncEnabled == true ? accountID : nil)
        cloudMessage = ""
        do {
            let cloud: CloudSummary = try await requestData("me", cloud: true)
            incomingNames?.offlineScope = nil
            pictureThumbnail = cloud.user?.id == accountID ? cloud.user?.picture?.thumbnail : nil
            cloudMemberships = cloud.tenants
            historyMemberships = Set(cloud.tenants.map(\.id))
            #if os(iOS) && !targetEnvironment(macCatalyst)
            if activeCloudMembership == nil { odooContacts.revoke() }
            #endif
            if activeCloudMembership == nil { incomingNames?.clear() }
            updateTeamContext()
            updateAddressBookContext()
            await synchronizeCloud()
            updateTeamContext()
            if let context = teamContext, context.tenantID == activeCloudMembership?.id,
               !teamDirectory.isLoading, !teamDirectory.isSavingName,
               teamDirectory.snapshot == nil || incomingScope.map({ incomingNames?.isFresh(for: $0) != true }) == true {
                // Also load without an open Team tab, including a background wake.
                await refreshTeam()
            } else {
                await refreshAvailability()
            }
        } catch is CancellationError {
            return
        } catch {
            // Keep only the previously verified display scope, never a callable team.
            if IncomingTeamNames.isTransportFailure(error) {
                incomingNames?.offlineScope = incomingScope
            } else {
                incomingNames?.clear()
                #if os(iOS) && !targetEnvironment(macCatalyst)
                odooContacts.revoke()
                #endif
            }
            cloudMemberships = []
            updateTeamContext()
            updateAddressBookContext()
            cloudMessage = "Cloud-Kundenbereich konnte nicht geladen werden. Bitte erneut aktualisieren."
            if signedIn { pushStatus = "Telefonie konnte nicht geprüft werden. Tippe auf „Status aktualisieren“." }
        }
    }
    func refresh() async {
        #if DEBUG
        if teamPreviewSnapshot != nil { await refreshTeam(); return }
        #endif
        if sessionLockedAtLaunch, !signedIn, token.isEmpty, !accountDeletionPending {
            restoreCredentials()
            if let owner = rememberedSession?.user_id { phone?.selectFavoriteOwner(owner) }
            if !sessionLockedAtLaunch && !signedIn {
                incomingNames?.clear()
                #if os(iOS) && !targetEnvironment(macCatalyst)
                odooContacts.revoke()
                #endif
            }
        }
        guard signedIn, !accountDeletionPending else { return }
        await perform { try await loadSummary() }
    }
    private func enrollDeviceIfReady() async {
        #if os(macOS)
        pushStatus = "Erreichbar, solange Fonado läuft und dein Mac wach ist."
        return
        #else
        // PushKit may deliver its token before either account summary or SIP
        // provisioning has completed. Those paths own the setup status and retry.
        guard signedIn, accountLoaded, !token.isEmpty, !accountDeletionPending,
              let phone, let selection = cloudSelection, let membership = activeCloudMembership,
              !membership.trial.expired, membership.trial.telephony_status == "internal_ready" else { return }
        guard pushToken != nil else {
            pushStatus = "VoIP-Gerätetoken ausstehend · Hintergrundanrufe noch nicht aktiv"
            return
        }
        await enrollCloudPush(selection, phone: phone)
        #endif
    }
    private func enrollCloudPush(_ selection: [String: String], phone: PhoneStore) async {
        guard !cloudEnrollmentInFlight, let pushToken, let tenant = selection["tenant_id"],
              let endpoint = selection["endpoint_id"], selection["account_id"] == accountID else { return }
        let enrollmentLogin = token
        let enabled = !phone.doNotDisturb && phone.cloudAutomaticRegistration
        func stillCurrent() -> Bool {
            signedIn && !accountDeletionPending && token == enrollmentLogin && self.pushToken == pushToken
                && cloudSelection == selection && phone.account.username == endpoint
                && enabled == (!phone.doNotDisturb && phone.cloudAutomaticRegistration)
        }
        cloudEnrollmentInFlight = true
        defer {
            cloudEnrollmentInFlight = false
            if signedIn, !stillCurrent() {
                Task { await self.enrollDeviceIfReady() }
            }
        }
        #if DEBUG
        let environment = "sandbox"
        #else
        let environment = "production"
        #endif
        struct Enrollment: Encodable {
            let tenant_id, device_id, endpoint_id, push_token, environment: String
            let app_bundle = Bundle.main.bundleIdentifier ?? "ai.fonado.ios"
            let capability = "fonoo.cloud.push.v2"
            let enabled: Bool
        }
        struct Result: Decodable { let status: String; let enabled: Bool }
        do {
            let data = try JSONEncoder().encode(Enrollment(tenant_id: tenant, device_id: deviceID,
                endpoint_id: endpoint, push_token: pushToken.map { String(format: "%02x", $0) }.joined(),
                environment: environment, enabled: enabled))
            let result: Result = try await requestData("push/device", bodyData: data, cloud: true)
            guard stillCurrent(), result.status == "registered" else { return }
            try phone.enableCloudPush(tenantID: tenant, deviceID: deviceID, endpointID: endpoint)
            pushStatus = result.enabled ? "Für Hintergrundanrufe angemeldet" : "Cloud-Push vorbereitet · Versand noch nicht aktiv"
        } catch {
            guard stillCurrent() else { return }
            pushStatus = "Cloud-Push noch nicht bereit: \(error.localizedDescription)"
        }
    }
    private func removeCloudPush() async {
        phone?.disableCloudPush()
        guard signedIn else { return }
        struct Result: Decodable { let status: String }
        _ = try? await requestData("push/remove", bodyData: JSONEncoder().encode(["device_id": deviceID]), cloud: true) as Result
    }
    private var cloudSelection: [String: String]? {
        UserDefaults.standard.dictionary(forKey: cloudSelectionKey) as? [String: String]
    }
    var activeCloudMembership: CloudMembership? {
        guard let phone, signedIn else { return nil }
        return cloudMemberships.first { isCloudConfigured($0, phone: phone) }
    }
    func selectTeamTenant(_ id: String?) {
        guard id == nil || cloudMemberships.contains(where: { $0.id == id }) else { return }
        teamTenantChoice = id
        updateTeamContext()
    }
    private func updateTeamContext() {
        let chosen = teamTenantChoice.flatMap { choice in cloudMemberships.first { $0.id == choice } }
            ?? activeCloudMembership
            ?? (cloudMemberships.count == 1 ? cloudMemberships.first : nil)
        let context = signedIn && !accountID.isEmpty ? chosen.map {
            TeamContext(tenantID: $0.id, accountID: accountID, sessionID: teamSessionID)
        } : nil
        teamDirectory.setContext(context)
        if teamContext != context { availability = nil; availabilityMessage = ""; clearPresence() }
        teamContext = context
    }

    private var addressBookTenant: CloudMembership? {
        guard signedIn, !accountDeletionPending, !accountID.isEmpty else { return nil }
        return activeCloudMembership ?? (cloudMemberships.count == 1 ? cloudMemberships.first : nil)
    }

    private func clearAddressBook() {
        addressBookResolvesIncoming = false
        addressBook.setContext(nil, enabled: false, configured: false)
    }

    private func updateAddressBookContext() {
        guard let tenant = addressBookTenant else { clearAddressBook(); return }
        let context = addressBook.context.flatMap {
            $0.tenantID == tenant.id && $0.accountID == accountID ? $0 : nil
        } ?? TeamContext(tenantID: tenant.id, accountID: accountID, sessionID: UUID())
        applyAddressBookFlags(tenant.addressbook, context: context)
    }

    #if os(iOS) && !targetEnvironment(macCatalyst)
    // The team tab can be displaying a different company. Always fetch the
    // active line's team and check the same login on both sides of the await.
    private func readPhoneTeam(tenant: String, user: String) async throws -> TeamSnapshot {
        let session = loginGeneration
        let context = TeamContext(tenantID: tenant, accountID: user, sessionID: teamSessionID)
        func check() throws {
            guard !Task.isCancelled, signedIn, !accountDeletionPending, session == loginGeneration,
                  teamSessionID == context.sessionID, accountID == user,
                  let firm = activeCloudMembership, firm.id == tenant, !firm.trial.expired,
                  configuringTenantID == nil || configuringTenantID == tenant else { throw CancellationError() }
        }
        try check()
        let result: TeamSnapshot
        do {
            result = try await requestData("team/read",
                bodyData: JSONEncoder().encode(["tenant_id": tenant]), cloud: true)
        } catch {
            try check()
            if error is MicrosoftAccess || error is TeamDirectoryError || error is DecodingError {
                throw OdooExportError.denied
            }
            throw error
        }
        try check()
        do { return try result.validated(for: context) }
        catch { throw OdooExportError.denied }
    }
    #endif

    private func applyAddressBookFlags(_ flags: CloudMembership.AddressBook?, context: TeamContext) {
        addressBookFlagsRevision = UUID()
        let enabled = flags?.enabled == true
        let configured = flags?.configured == true
        addressBookResolvesIncoming = enabled && configured && flags?.resolve_incoming == true
        addressBook.setContext(context, enabled: enabled, configured: configured)
        #if os(iOS) && !targetEnvironment(macCatalyst)
        guard addressBookResolvesIncoming, flags?.odoo_contact_provider == true,
              let firm = activeCloudMembership, !firm.trial.expired,
              firm.id == context.tenantID, accountID == context.accountID, !accountDeletionPending else {
            odooContacts.revoke()
            return
        }
        let session = loginGeneration
        let owner = OdooProviderScope(tenant: firm.id, account: accountID)
        odooContacts.bind(owner, company: firm.name, team: { [weak self] in
            guard let self, self.loginGeneration == session, self.addressBookResolvesIncoming else {
                throw CancellationError()
            }
            let team = try await self.readPhoneTeam(tenant: owner.tenant, user: owner.account)
            guard self.loginGeneration == session, self.addressBookResolvesIncoming else { throw CancellationError() }
            return OdooProviderContact.teamCards(team.members.map { ($0.id, $0.name, $0.number) },
                selfID: owner.account, company: team.tenantName)
        }) { [weak self] page in
            guard let self else { throw CancellationError() }
            @MainActor func current() -> Bool {
                self.loginGeneration == session && self.signedIn && !self.accountDeletionPending &&
                    self.accountID == owner.account && self.activeCloudMembership?.id == owner.tenant &&
                    self.addressBookResolvesIncoming && page.tenant_id == owner.tenant
            }
            guard current() else { throw CancellationError() }
            let result: OdooDirectoryDownload.Page
            do {
                result = try await self.requestData("addressbook/odoo-export",
                    bodyData: JSONEncoder().encode(page), cloud: true)
            } catch is MicrosoftAccess {
                guard !Task.isCancelled, current() else { throw CancellationError() }
                throw OdooExportError.denied
            }
            guard current() else { throw CancellationError() }
            return result
        }
        #endif
    }

    private func refreshAddressBookStatus() async {
        guard let context = addressBook.context, addressBookTenant?.id == context.tenantID else { return }
        let flagsRevision = addressBookFlagsRevision
        struct Status: Decodable {
            let tenant_id: String
            let enabled, configured, resolve_incoming: Bool
            let odoo_contact_provider: Bool?
        }
        do {
            let result: Status = try await requestData("addressbook/status",
                bodyData: JSONEncoder().encode(["tenant_id": context.tenantID]), cloud: true)
            guard !Task.isCancelled, addressBook.context == context, addressBookFlagsRevision == flagsRevision,
                  addressBookTenant?.id == context.tenantID,
                  result.tenant_id == context.tenantID else { return }
            applyAddressBookFlags(.init(enabled: result.enabled, configured: result.configured,
                                        resolve_incoming: result.resolve_incoming,
                                        odoo_contact_provider: result.odoo_contact_provider), context: context)
        } catch LDAPAddressBookError.unavailable, is MicrosoftAccess {
            guard !Task.isCancelled, addressBook.context == context, addressBookFlagsRevision == flagsRevision,
                  addressBookTenant?.id == context.tenantID else { return }
            applyAddressBookFlags(nil, context: context)
        } catch { /* A temporary connection failure does not invalidate membership. */ }
    }

    func searchAddressBook(_ query: String) async {
        guard let context = addressBook.context, addressBookTenant?.id == context.tenantID else { return }
        await addressBook.search(query: query) { term in
            let body = try JSONEncoder().encode(["tenant_id": context.tenantID, "query": term])
            let result: LDAPSearchResult = try await requestData("addressbook/search", bodyData: body, cloud: true)
            guard addressBook.context == context, addressBookTenant?.id == context.tenantID else {
                throw CancellationError()
            }
            return result
        }
    }

    var recentAddressBookScope: RecentCallAddressBook.Scope? {
        guard signedIn, addressBook.enabled, addressBook.configured,
              let context = addressBook.context, context.accountID == accountID,
              addressBookTenant?.id == context.tenantID, activeCloudMembership?.id == context.tenantID,
              let historyGeneration = historySync?.generationForHistory(user: context.accountID, tenant: context.tenantID)
        else { return nil }
        return .init(team: context, historyGeneration: historyGeneration)
    }

    func lookupRecentAddressBook(_ number: String, scope: RecentCallAddressBook.Scope) async throws -> Contact? {
        guard recentAddressBookScope == scope else { throw CancellationError() }
        let contact = try await fetchAddressBookContact(number, tenant: scope.team.tenantID)
        try Task.checkCancellation()
        guard recentAddressBookScope == scope else { throw CancellationError() }
        guard let contact,
              !contact.displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                  || !contact.company.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }
        return Contact(id: "ldap:" + contact.id, name: contact.cardName,
                       role: contact.cardCompany ?? "Adressbuch", number: number)
    }

    private func fetchAddressBookContact(_ number: String, tenant: String, passive: Bool = false) async throws -> LDAPContact? {
        struct Result: Decodable { let tenant_id: String; let contact: LDAPContact? }
        let body = try JSONEncoder().encode(["tenant_id": tenant, "number": number])
        let result: Result = try await requestData("addressbook/lookup", bodyData: body, cloud: true, passive: passive)
        guard result.tenant_id == tenant else { throw CocoaError(.fileReadCorruptFile) }
        return result.contact
    }

    private func incomingDirectoryContact(_ match: LDAPContact?, number: String) -> Contact? {
        guard let contact = match,
              !contact.displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || !contact.company.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return Contact(id: "ldap:" + contact.id, name: contact.cardName,
                       role: contact.cardCompany ?? "Adressbuch", number: number)
    }

    #if os(iOS)
    /// PushKit can arrive before either account summary. Never select a tenant or
    /// alter directory state here. Only the already bound phone may request a name.
    private func lookupWatchDirectory(_ number: String) async -> Contact? {
        guard SIPConnectedLine.validNumber(number), (7...20).contains(number.drop(while: { $0 == "+" }).count),
              let phone, let saved = rememberedSession,
              let selected = cloudSelection, let bound = phone.cloudPushBinding,
              let tenant = selected["tenant_id"], !tenant.isEmpty, bound["tenant_id"] == tenant,
              let endpoint = selected["endpoint_id"], !endpoint.isEmpty, bound["endpoint_id"] == endpoint,
              bound["device_id"] == deviceID, saved.device_id == deviceID,
              !saved.user_id.isEmpty, selected["account_id"] == saved.user_id else { return nil }
        let generation = loginGeneration
        func current() -> Bool {
            guard !Task.isCancelled, signedIn, !accountDeletionPending, configuringTenantID == nil,
                  UserDefaults.standard.bool(forKey: WatchCallNotifications.enabledKey),
                  loginGeneration == generation, !token.isEmpty, token == saved.token,
                  rememberedSession?.user_id == saved.user_id, rememberedSession?.device_id == deviceID,
                  rememberedSession?.token == token, rememberedSession?.expires_at == saved.expires_at,
                  saved.expires_at > Int(Date().timeIntervalSince1970),
                  accountID.isEmpty || accountID == saved.user_id,
                  self.phone === phone, phone.hasSavedPassword, phone.cloudPushActive,
                  phone.account.username == endpoint, cloudSelection == selected, phone.cloudPushBinding == bound
            else { return false }
            // If loading completed during the request, its permissions also apply.
            if let context = addressBook.context {
                return addressBookResolvesIncoming && context.accountID == saved.user_id &&
                    context.tenantID == tenant && activeCloudMembership?.id == tenant
            }
            return !accountLoaded || (busy && historyMemberships == nil)
        }
        struct Status: Decodable {
            let tenant_id: String
            let enabled, configured, resolve_incoming: Bool
        }
        guard current() else { return nil }
        do {
            let status: Status = try await requestData("addressbook/status",
                bodyData: JSONEncoder().encode(["tenant_id": tenant]), cloud: true, passive: true)
            guard current(), status.tenant_id == tenant, status.enabled, status.configured,
                  status.resolve_incoming else { return nil }
            let match = try await fetchAddressBookContact(number, tenant: tenant, passive: true)
            guard current() else { return nil }
            return incomingDirectoryContact(match, number: number)
        } catch { return nil }
    }
    #endif

    private func lookupAddressBook(_ number: String) async -> Contact? {
        #if os(iOS)
        if addressBook.context == nil { return await lookupWatchDirectory(number) }
        #endif
        guard !Task.isCancelled, addressBookResolvesIncoming, let context = addressBook.context,
              addressBookTenant?.id == context.tenantID, activeCloudMembership?.id == context.tenantID else { return nil }
        do {
            let match = try await fetchAddressBookContact(number, tenant: context.tenantID)
            guard !Task.isCancelled, addressBookResolvesIncoming, addressBook.context == context,
                  addressBookTenant?.id == context.tenantID, activeCloudMembership?.id == context.tenantID else { return nil }
            return incomingDirectoryContact(match, number: number)
        } catch { return nil }
    }

    func setPresenceForeground(_ active: Bool) {
        if active { phone?.onFavoritesRefresh?() }
        guard presenceForeground != active else { return }
        presenceForeground = active
        presencePolling?.cancel(); presencePolling = nil
        addressBookPolling?.cancel(); addressBookPolling = nil
        clearPresence()
        guard active else { return }
        addressBookPolling = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                await self?.refreshAddressBookStatus()
                do { try await Task.sleep(for: .seconds(30)) } catch { return }
            }
        }
        presencePolling = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                if let self, self.signedIn, self.accountLoaded, self.presenceForeground {
                    if self.teamDirectory.snapshot == nil && !self.teamDirectory.isLoading { await self.refreshTeam() }
                    await self.refreshPresence()
                }
                do { try await Task.sleep(for:.seconds(3)) } catch { return }
            }
        }
    }

    private func clearPresence() {
        presenceGeneration = UUID(); presenceExpiry?.cancel(); presenceExpiry = nil
        teamPresence = nil; presenceContactNames = [:]
        presenceContactsLoaded = false; presenceContacts.clear()
    }

    func telephonePresence(for userID: String) -> CallPresence {
        guard let context = teamContext, teamPresence?.tenantID == context.tenantID,
              teamPresence?.selfUserID == context.accountID else { return .unknown(userID) }
        return teamPresence?.presence(for:userID) ?? .unknown(userID)
    }

    func presenceMember(for contact: Contact) -> TeamMember? {
        guard teamContext?.tenantID == activeCloudMembership?.id,
              teamDirectory.snapshot?.tenantID == teamContext?.tenantID else { return nil }
        return teamDirectory.snapshot?.presenceMember(for:contact)
    }

    func presencePeerName(_ presence: CallPresence) -> String? {
        guard let number = presence.peerNumber else { return nil }
        if let id = presence.peerUserID, let member = teamDirectory.snapshot?.members.first(where:{$0.id == id}) {
            return member.name
        }
        return presenceContactNames[number] ?? number
    }

    private func refreshPresence() async {
        guard presenceForeground, let context = teamContext else { return }
        let generation = presenceGeneration
        #if DEBUG
        if teamPreviewSnapshot != nil { teamPresence = TeamPreview.presence; return }
        #endif
        do {
            let result: TeamPresenceSnapshot = try await requestData("team/presence",
                bodyData:JSONEncoder().encode(["tenant_id":context.tenantID]), cloud:true)
            let validated = try result.validated(for:context)
            guard !Task.isCancelled, presenceForeground, teamContext == context, presenceGeneration == generation else { return }
            if let old = teamPresence?.observedAt, let fresh = validated.observedAt, fresh < old { return }
            teamPresence = validated
            if let revision = validated.teamRevision, revision > 0,
               teamDirectory.snapshot?.revision != revision, !teamDirectory.isLoading {
                await refreshTeam()
                guard !Task.isCancelled, presenceForeground, teamContext == context, presenceGeneration == generation else { return }
            }
            presenceExpiry?.cancel()
            if let expiry = validated.expiresAt {
                presenceExpiry = Task { @MainActor [weak self] in
                    do { try await Task.sleep(for:.seconds(max(0,expiry-Date().timeIntervalSince1970))) } catch { return }
                    guard let self, self.teamContext == context, self.presenceGeneration == generation,
                          self.teamPresence?.observedAt == validated.observedAt else { return }
                    self.teamPresence = nil; self.presenceContactNames = [:]
                }
            }
            let numbers = Set(validated.members.compactMap(\.peerNumber))
            if presenceContacts.access != ContactsDirectory.currentAccess() {
                presenceContactsLoaded = false; presenceContacts.clear(); presenceContactNames = [:]
            }
            if !numbers.isEmpty && !presenceContactsLoaded {
                await presenceContacts.refresh() // Existing permission only; no prompt or upload.
                guard !Task.isCancelled, presenceForeground, teamContext == context, presenceGeneration == generation else { return }
                presenceContactsLoaded = true
            }
            var names: [String:String] = [:]
            let contactMatches = DeviceContact.resolvedContacts(in: presenceContacts.contacts, numbers: numbers)
            for number in numbers {
                if let match = contactMatches[number] {
                    names[number] = match.name
                } else if let favorites = phone?.favorites {
                    let matches = favorites.filter { DeviceContact(id:$0.id,name:$0.name,numbers:[.init(id:$0.id,label:$0.role,value:$0.number)]).containsPhoneNumber(number) }
                    if matches.count == 1 { names[number] = matches[0].name }
                }
            }
            guard teamPresence?.observedAt == validated.observedAt,
                  validated.expiresAt.map({Date().timeIntervalSince1970 < $0}) ?? false else { return }
            presenceContactNames = names
        } catch {
            guard !Task.isCancelled, teamContext == context, presenceGeneration == generation else { return }
            teamPresence = nil; presenceContactNames = [:]
        }
    }
    // Team access is independent of the optional external address book. Never
    // resolve phone history with a different company selected in the Team tab.
    var recentTeamContext: TeamContext? {
        guard signedIn, !accountDeletionPending, let context = teamContext,
              context.accountID == accountID, context.sessionID == teamSessionID,
              activeCloudMembership?.id == context.tenantID,
              historySync?.generationForHistory(user: accountID, tenant: context.tenantID) != nil
        else { return nil }
        return context
    }

    func refreshRecentTeam(force: Bool = false) async {
        guard recentTeamContext != nil, !teamDirectory.isLoading, !teamDirectory.isSavingName,
              force || teamDirectory.snapshot == nil else { return }
        await refreshTeam()
    }

    func refreshTeam() async {
        #if DEBUG
        if let teamPreviewSnapshot {
            await teamDirectory.refresh { teamPreviewSnapshot }
            return
        }
        #endif
        updateTeamContext()
        guard let context = teamContext else { return }
        await teamDirectory.refresh {
            let result: TeamSnapshot = try await requestData("team/read",
                bodyData: JSONEncoder().encode(["tenant_id": context.tenantID]), cloud: true)
            guard teamContext == context else { throw CancellationError() }
            return result
        }
        if teamContext == context, let snapshot = teamDirectory.snapshot {
            pictureThumbnail = snapshot.members.first(where: { $0.id == context.accountID })?.picture
        }
        await refreshAvailability()
    }

    func refreshAvailability() async {
        guard let context = teamContext else { availability = nil; return }
        // Never let an earlier background poll overwrite a post-save refresh.
        let readID = UUID()
        availabilityReadID = readID
        do {
            let result: AvailabilitySnapshot = try await requestData("availability/read",
                bodyData: JSONEncoder().encode(["tenant_id":context.tenantID]), cloud:true)
            guard teamContext == context, readID == availabilityReadID else { return }
            guard result.schemaVersion == 1, result.tenantID == context.tenantID,
                  result.userID == context.accountID, result.selfUserID == context.accountID, result.profilesValid else { throw TeamDirectoryError.invalidResponse }
            availability = result; availabilityMessage = ""
            applyPhoneAvailability(result)
        } catch {
            guard teamContext == context, readID == availabilityReadID else { return }
            availabilityMessage = error.localizedDescription
        }
    }

    private func applyPhoneAvailability(_ result: AvailabilitySnapshot) {
        guard result.company.routingEnabled, activeCloudMembership?.id == result.tenantID,
              result.schemaVersion == 1, result.userID == accountID, result.selfUserID == accountID else { return }
        let dnd = result.effective.presence?.state == "do_not_disturb"
        if phone?.doNotDisturb != dnd { phone?.doNotDisturb = dnd }
    }

    private func syncActivePhoneAvailability() async {
        guard let active = activeCloudMembership, active.id != teamContext?.tenantID else { return }
        let session = teamSessionID, account = accountID
        do {
            let result: AvailabilitySnapshot = try await requestData("availability/read",
                bodyData: JSONEncoder().encode(["tenant_id":active.id]), cloud:true)
            guard signedIn, teamSessionID == session, accountID == account,
                  activeCloudMembership?.id == active.id, result.tenantID == active.id else { return }
            applyPhoneAvailability(result)
        } catch { /* Preserve the last confirmed phone preference during network failures. */ }
    }

    @discardableResult
    func saveAvailability(_ changes: [String:Any], expectedRevision: Int? = nil) async -> Bool {
        guard let context = teamContext, let current = availability, !availabilitySaving else { return false }
        availabilitySaving = true
        defer { availabilitySaving = false }
        do {
            struct Result: Decodable { let revision: Int }
            let body = try JSONSerialization.data(withJSONObject:["tenant_id":context.tenantID,"expected_revision":expectedRevision ?? current.revision,"changes":changes])
            let _: Result = try await requestData("availability/user",bodyData:body,cloud:true)
            guard teamContext == context else { return false }
            await refreshAvailability()
            await refreshTeam()
            return true
        } catch {
            guard teamContext == context else { return false }
            availabilityMessage = error.localizedDescription
            return false
        }
    }

    func saveCallTeamStaffing(_ draft: CallTeamDraft, confirmEmpty: Bool) async throws -> CallTeamSaveResult {
        guard let context = teamContext, context == draft.context else { throw CancellationError() }
        guard !availabilitySaving, draft.hasChanges, let current = availability,
              current.tenantID == context.tenantID, current.selfUserID == context.accountID,
              let team = current.callTeams.first(where: { $0.id == draft.teamID }),
              draft.isCurrent(for: team, context: context) else {
            throw CallTeamWriteError.conflict
        }
        availabilitySaving = true
        availabilityReadID = UUID()
        defer { availabilitySaving = false }
        do {
            let body = try JSONEncoder().encode(draft.request(confirmEmpty: confirmEmpty))
            let result: CallTeamSaveResult = try await requestData("availability/staffing", bodyData: body, cloud: true)
            guard teamContext == context else { throw CancellationError() }
            if result == .saved { await refreshAvailability() }
            guard teamContext == context else { throw CancellationError() }
            return result
        } catch let error as CallTeamWriteError {
            guard teamContext == context else { throw CancellationError() }
            if case .accessChanged = error { availability = nil }
            await refreshAvailability()
            throw error
        }
    }

    func pauseCallTeam(_ team: AvailabilitySnapshot.CallTeam, until: Date?) async {
        guard let context = teamContext, let current = availability, !availabilitySaving,
              team.enabled != false, team.allowSelfPause,
              let member = team.members.first(where: { $0.targetType == "user" && $0.targetID == current.selfUserID }) else { return }
        availabilitySaving = true
        defer { availabilitySaving = false }
        do {
            struct Result: Decodable { let revision: Int }
            let body = try JSONSerialization.data(withJSONObject:["tenant_id":context.tenantID,"team_id":team.id,
                "expected_revision":member.revision,"until":until.map { Int($0.timeIntervalSince1970) } as Any? ?? NSNull()])
            let _: Result = try await requestData("availability/pause",bodyData:body,cloud:true)
            guard teamContext == context else { return }
            await refreshAvailability()
        } catch {
            guard teamContext == context else { return }
            if error is CallTeamWriteError {
                await refreshAvailability()
                guard teamContext == context else { return }
            }
            availabilityMessage = error.localizedDescription
        }
    }
    func saveTeamName(_ name: String) async {
        guard let context = teamContext, let snapshot = teamDirectory.snapshot else { return }
        #if DEBUG
        if let preview = teamPreviewSnapshot {
            let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
            let members = preview.members.map { member in
                member.id == preview.selfUserID ? TeamMember(id: member.id, name: name, email: member.email,
                    number: member.number, personalDeviceCount: member.personalDeviceCount, personalDevices: member.personalDevices) : member
            }
            let updated = TeamSnapshot(schemaVersion: 1, tenantID: preview.tenantID, tenantName: preview.tenantName,
                revision: preview.revision + 1, selfUserID: preview.selfUserID, members: members)
            await teamDirectory.saveName { updated }
            teamPreviewSnapshot = updated
            return
        }
        #endif
        struct Change: Encodable {
            let tenant_id, name: String
            let expected_revision: Int
        }
        await teamDirectory.saveName {
            let result: TeamSnapshot = try await requestData("team/name", bodyData: JSONEncoder().encode(
                Change(tenant_id: context.tenantID, name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                       expected_revision: snapshot.revision)), cloud: true)
            guard teamContext == context else { throw CancellationError() }
            return result
        }
    }
    func canCallTeamMember(_ member: TeamMember) -> Bool {
        guard let context = teamContext, activeCloudMembership?.id == context.tenantID,
              teamDirectory.snapshot?.members.contains(member) == true,
              member.id != context.accountID, member.callContact(tenantID: context.tenantID) != nil,
              !teamDirectory.isLoading, teamDirectory.errorMessage == nil,
              configuringTenantID == nil, let phone else { return false }
        return !phone.busy && phone.registration == .registered
    }
    func callTeamMember(_ member: TeamMember) {
        guard canCallTeamMember(member), let tenantID = teamContext?.tenantID,
              let contact = member.callContact(tenantID: tenantID) else { return }
        phone?.start(contact)
    }

    func forwardingSettings(tenantID: String) async throws -> CallForwardingSettings {
        let result: CallForwardingSettings = try await requestData("call-forwarding/read",
            bodyData: JSONEncoder().encode(["tenant_id": tenantID]), cloud: true)
        guard activeCloudMembership?.id == tenantID, result.tenant_id == tenantID,
              result.extension == activeCloudMembership?.number else { throw CancellationError() }
        return result
    }
    func saveForwarding(tenantID: String, mode: String, target: String, revision: Int) async throws -> CallForwardingSettings {
        guard activeCloudMembership?.id == tenantID else { throw CancellationError() }
        struct Change: Encodable {
            let tenant_id, mode, target: String
            let expected_revision: Int
        }
        let result: CallForwardingSettings = try await requestData("call-forwarding",
            bodyData: JSONEncoder().encode(Change(tenant_id: tenantID, mode: mode, target: target, expected_revision: revision)), cloud: true)
        guard activeCloudMembership?.id == tenantID, result.tenant_id == tenantID,
              result.extension == activeCloudMembership?.number else { throw CancellationError() }
        return result
    }
    func isCloudConfigured(_ membership: CloudMembership, phone: PhoneStore) -> Bool {
        signedIn && cloudSelection?["account_id"] == accountID &&
        cloudSelection?["tenant_id"] == membership.id && cloudSelection?["extension"] == membership.number &&
        cloudSelection?["endpoint_id"] == phone.account.username && phone.hasSavedPassword
    }
    private func synchronizeCloud() async {
        guard let phone, signedIn else { return }
        switch CloudAutoSetup.decision(cloudMemberships, accountID: accountID, selection: cloudSelection,
                                       endpoint: phone.account.username, hasCredentials: phone.hasSavedPassword) {
        case .configure(let tenant):
            guard let membership = cloudMemberships.first(where: { $0.id == tenant }) else { return }
            if phone.busy {
                deferredCloudSetup = true
                cloudMessage = "Deine Nebenstelle wird nach dem laufenden Gespräch eingerichtet."
                pushStatus = cloudMessage
                return
            }
            do { try await configureCloud(membership, phone: phone) }
            catch is CancellationError { return }
            catch { cloudMessage = error.localizedDescription }
        case .keep:
            // Foreground recovery owns SIP reconnection; refreshing the account never resets it.
            await enrollDeviceIfReady()
        case .chooseCompany:
            cloudMessage = "Wähle einmal, mit welcher Firma du auf diesem Gerät telefonieren möchtest."
            pushStatus = "Wähle deine Firma im Cloud-Kundenbereich."
        case .waiting:
            deviceLimitTenantID = nil
            pushStatus = "Die Telefonie ist noch nicht eingerichtet. Prüfe den Status im Cloud-Kundenbereich."
        }
    }
    func applyCloud(_ membership: CloudMembership, to phone: PhoneStore) async {
        await perform {
            cloudMessage = ""
            try await phone.prepareExplicitCloudReconnect()
            try await configureCloud(membership, phone: phone)
        }
    }
    private func configureCloud(_ membership: CloudMembership, phone: PhoneStore) async throws {
        guard signedIn, !accountID.isEmpty,
              cloudMemberships.contains(where: { $0.id == membership.id && $0.number == membership.number }),
              !membership.trial.expired, let number = membership.number, !number.isEmpty,
              membership.trial.telephony_status == "internal_ready" else {
            throw PhoneError.message("Deine Firma und Nebenstelle müssen zuerst freigeschaltet sein.")
        }
        guard !phone.busy else { throw PhoneError.message("Bitte zuerst das Gespräch beenden.") }
        let owner = accountID, login = token
        #if os(iOS) && !targetEnvironment(macCatalyst)
        odooContacts.willSelect(.init(tenant: membership.id, account: owner))
        #endif
        configuringTenantID = membership.id
        deviceLimitTenantID = nil
        pushStatus = "Deine Nebenstelle wird eingerichtet …"
        defer {
            configuringTenantID = nil
            if signedIn, accountID == owner, activeCloudMembership == nil, deviceLimitTenantID == nil {
                pushStatus = "Die Einrichtung ist noch nicht abgeschlossen. Prüfe den Status im Cloud-Kundenbereich."
            }
        }
        struct Request: Encodable {
            let tenant_id, device_id: String
            let capabilities = ["fonoo.cloud.v1", "srtp.required"]
            #if os(macOS)
            let device_name = "Fonado auf dem Mac"
            let device_type = "desktop_app"
            #else
            let device_name = "Fonado auf dem iPhone"
            let device_type = "mobile_app"
            #endif
        }
        let body = try JSONEncoder().encode(Request(tenant_id: membership.id, device_id: deviceID))
        for attempt in 0..<10 {
            try Task.checkCancellation()
            guard signedIn, accountID == owner, token == login else { throw CancellationError() }
            let result: CloudDeviceConfiguration
            do {
                result = try await requestData("device-configuration", bodyData: body, cloud: true)
            } catch ProvisioningError.deviceLimitReached {
                guard signedIn, accountID == owner, token == login else { throw CancellationError() }
                deviceLimitTenantID = membership.id
                throw PhoneError.message("Gerätelimit erreicht. Unter „Erreichbarkeit“ kannst du die Einrichtung erneut versuchen.")
            }
            guard signedIn, accountID == owner, token == login else { throw CancellationError() }
            if let configuration = try result.validated(tenantID: membership.id, deviceID: deviceID) {
                guard !phone.busy else {
                    deferredCloudSetup = true
                    throw PhoneError.message("Deine Nebenstelle wird nach dem laufenden Gespräch eingerichtet.")
                }
                var cloudAccount = try configuration.account()
                cloudAccount.usesTLSClientCertificate = false
                guard !phone.busy, !phone.connectionRestarting else {
                    deferredCloudSetup = true
                    throw PhoneError.message("Deine Nebenstelle wird nach dem laufenden Gespräch eingerichtet.")
                }
                try phone.saveAndRegister(cloudAccount, password: configuration.password, turnPassword: configuration.turn_password)
                pushStatus = "Hintergrundanrufe werden eingerichtet …"
                UserDefaults.standard.set(["tenant_id": membership.id, "endpoint_id": configuration.username,
                                           "account_id": owner, "extension": number], forKey: cloudSelectionKey)
                updateHistoryContext()
                deferredCloudSetup = false
                // Company changes invalidate every old row/detail before another call can start.
                teamTenantChoice = membership.id
                updateTeamContext()
                updateAddressBookContext()
                await enrollDeviceIfReady()
                guard signedIn, accountID == owner, token == login else { throw CancellationError() }
                cloudMessage = ""
                message = "Nebenstelle \(number) eingerichtet."
                return
            }
            cloudMessage = "Deine Nebenstelle wird eingerichtet …"
            if attempt < 9 { try await Task.sleep(nanoseconds: 3_000_000_000) }
        }
        throw PhoneError.message("Die Einrichtung dauert noch etwas. Bitte erneut versuchen.")
    }
    private func clearSession() {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        odooContacts.revoke()
        #endif
        sessionLockedAtLaunch = false
        incomingNames?.clear()
        phone?.cancelCloudRegistrationIntent()
        historySync?.setContext(nil)
        favoritesSync?.setContext(nil); phone?.clearFavoriteContext()
        historyMemberships = nil
        loginGeneration = UUID(); renewalTask?.cancel(); renewalTask = nil
        rememberedSession = nil; rememberedDevice = false; accountLoaded = false
        signedInWithMicrosoft = false
        passwordConfigured = false; passwordManaged = false; password = ""; passwordConfirmation = ""
        clearPresence()
        teamDirectory.setContext(nil)
        clearAddressBook()
        teamContext = nil; availability = nil; availabilityMessage = ""; teamTenantChoice = nil; teamSessionID = UUID()
        deferredCloudSetup = false
        configuringTenantID = nil
        phone?.disableCloudPush()
        #if DEBUG
        if testCredentialSink == nil {
            UserDefaults.standard.removeObject(forKey: cloudSelectionKey)
            SecItemDelete(keychain as CFDictionary)
        }
        #else
        UserDefaults.standard.removeObject(forKey: cloudSelectionKey)
        SecItemDelete(keychain as CFDictionary)
        #endif
        token = ""; signedIn = false; status = ""; company = ""; challenge = ""; code = ""
        accountID = ""; revision = 0
        cloudMemberships = []; pictureThumbnail = nil; cloudMessage = ""
        deviceLimitTenantID = nil
        pushStatus = "Telefonie wird geprüft …"
    }
    func signOut() async {
        await perform {
            guard signedIn, !accountDeletionPending else { return }
            guard phone?.busy != true else { throw PhoneError.message("Bitte zuerst das Gespräch beenden.") }
            // Only explicit sign-out retires a device. Stop SIP, push and automatic
            // reconnect before the server revokes this installation's credentials.
            #if os(iOS) && !targetEnvironment(macCatalyst)
            clearAddressBook()
            odooContacts.revoke()
            #endif
            var localCleanupFailed = false
            do { try phone?.forgetAccount() } catch { localCleanupFailed = true }
            do {
                guard !token.isEmpty, UUID(uuidString: deviceID) != nil,
                      rememberedSession.map({ $0.device_id == deviceID }) ?? true else {
                    throw CancellationError()
                }
                let reply: [String: String] = try await request("logout", body: ["device_id": deviceID])
                switch reply["device"] {
                case "unverified":
                    message = "Abgemeldet. Dieses Gerät konnte nicht eindeutig zugeordnet werden. Bitte prüfe deine Geräte im Kundenbereich."
                case "pending":
                    message = "Abgemeldet. Dieses Gerät wird nach Ende des laufenden Gesprächs aus deinem Profil entfernt."
                default: break // Removed, or a server without a device result.
                }
            } catch {
                message = "Lokal abgemeldet. Die Entfernung dieses Geräts wurde nicht bestätigt. Bitte prüfe deine Geräte im Kundenbereich."
            }
            // End the session even if Contacts is still waiting for a system prompt.
            clearSession()
            #if os(iOS) && !targetEnvironment(macCatalyst)
            if !(await odooContacts.revokeAndWait()) {
                message += (message.isEmpty ? "Abgemeldet. " : " ") + "Die Entfernung der Odoo-Kontakte ist noch nicht bestätigt. Bitte schalte den Anbieter in den iPhone-Einstellungen aus."
            }
            #endif
            if localCleanupFailed {
                message += (message.isEmpty ? "Abgemeldet. " : " ") + "Die lokalen Telefoniedaten konnten nicht vollständig bereinigt werden."
            }
        }
    }
    func requestAccountDeletion(confirmation: String) async {
        await perform {
            guard phone?.busy != true else { throw PhoneError.message("Bitte zuerst das Gespräch beenden.") }
            let attempt: CustomerAccountDeletionAttempt
            if let saved = pendingAccountDeletion {
                attempt = saved
            } else {
                guard signedIn, accountLoaded, !accountID.isEmpty,
                      confirmation.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == email.lowercased() else {
                    throw PhoneError.message("Bitte bestätige die E-Mail-Adresse deines angemeldeten Kontos.")
                }
                attempt = try CustomerAccountDeletionAttempt(requestID: UUID().uuidString.lowercased(),
                    email: email.lowercased(), ownerID: accountID, token: token).validated()
                let attributes: [String: Any] = [kSecValueData as String: try JSONEncoder().encode(attempt),
                    kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
                var result = SecItemUpdate(deletionKeychain as CFDictionary, attributes as CFDictionary)
                if result == errSecItemNotFound {
                    result = SecItemAdd(deletionKeychain.merging(attributes) { _, new in new } as CFDictionary, nil)
                }
                guard result == errSecSuccess else { throw PhoneError.message("Die Löschanfrage konnte nicht sicher gespeichert werden. Bitte das iPhone entsperren und erneut versuchen.") }
                pendingAccountDeletion = attempt; accountDeletionPending = true
                #if os(iOS) && !targetEnvironment(macCatalyst)
                odooContacts.revoke()
                #endif
                incomingNames?.clear()
                clearAddressBook()
            }
            phone?.cancelCloudRegistrationIntent()
            try? phone?.unregister()
            let receipt: CustomerAccountDeletionReceipt
            do {
                receipt = try await CustomerAccountDeletionTransport.submit(attempt, endpoint: endpoint, session: session)
            } catch CustomerAccountDeletionError.notAccepted(let reason) {
                // Only the server's ID-bound proof of no accepted request permits
                // discarding the retry credential and asking for a fresh login.
                let result = SecItemDelete(deletionKeychain as CFDictionary)
                guard result == errSecSuccess || result == errSecItemNotFound else {
                    throw PhoneError.message("Bitte das iPhone entsperren und die Löschanfrage erneut prüfen.")
                }
                pendingAccountDeletion = nil; accountDeletionPending = false
                clearSession()
                do { try phone?.forgetAccount() }
                catch { throw PhoneError.message(reason + " Lokale Anmeldung konnte noch nicht vollständig entfernt werden: " + error.localizedDescription) }
                throw PhoneError.message("Deine Löschanfrage wurde nicht angenommen. " + reason + " Bitte melde dich erneut an und bestätige die Löschung noch einmal.")
            }
            // Persist the receipt before removing the retry credential. A crash at
            // either side of this point can recover the same accepted request.
            UserDefaults.standard.set(try JSONEncoder().encode(receipt), forKey: deletionReceiptKey)
            accountDeletionReceipt = receipt
            clearSession()
            var cleanupError: Error?
            do { try phone?.removeDeletedCustomerData(owner: attempt.ownerID) } catch { cleanupError = error }
            let sessionResult = SecItemDelete(keychain as CFDictionary)
            if sessionResult != errSecSuccess && sessionResult != errSecItemNotFound {
                cleanupError = PhoneError.message("Die lokale Anmeldung konnte noch nicht aus dem Schlüsselbund entfernt werden.")
            }
            if cleanupError == nil {
                let result = SecItemDelete(deletionKeychain as CFDictionary)
                if result == errSecSuccess || result == errSecItemNotFound {
                    pendingAccountDeletion = nil; accountDeletionPending = false
                } else {
                    cleanupError = PhoneError.message("Die lokale Löschbestätigung konnte noch nicht bereinigt werden.")
                }
            }
            if let cleanupError {
                message = "Deine Löschanfrage ist eingegangen. Lokale Bereinigung erneut versuchen: " + cleanupError.localizedDescription
            }
        }
    }
    func dismissAccountDeletionReceipt() {
        guard !accountDeletionPending else { return }
        accountDeletionReceipt = nil
        UserDefaults.standard.removeObject(forKey: deletionReceiptKey)
    }
}

#if os(iOS) && !targetEnvironment(macCatalyst)
extension CustomerAccount {
    /// Also works before the first scene. A stored opt-in never substitutes for
    /// a live membership check, and the Contacts extension receives no credentials.
    func refreshContactsInBackground() async -> Bool {
        guard #available(iOS 18, *), !Task.isCancelled, !presenceForeground,
              !busy, !accountDeletionPending, !odooContacts.working,
              let expected = odooContacts.backgroundScope, let phone, !phone.busy else { return false }
        if sessionLockedAtLaunch && !signedIn && token.isEmpty {
            guard UIApplication.shared.isProtectedDataAvailable else { return false }
            restoreCredentials()
        }
        guard !sessionLockedAtLaunch, !accountDeletionPending, configuringTenantID == nil else { return false }
        guard signedIn, !token.isEmpty, accountID.isEmpty || accountID == expected.account,
              let line = cloudSelection, line["account_id"] == expected.account,
              line["tenant_id"] == expected.tenant else {
            _ = await odooContacts.revokeAndWait()
            return false
        }
        let sessionID = loginGeneration, teamID = teamSessionID, device = deviceID
        func check() throws {
            try Task.checkCancellation()
            guard !presenceForeground, !phone.busy, !busy, !accountDeletionPending,
                  signedIn, !token.isEmpty, loginGeneration == sessionID, teamSessionID == teamID,
                  deviceID == device, self.phone === phone, phone.hasSavedPassword,
                  line["endpoint_id"] == phone.account.username, cloudSelection == line,
                  configuringTenantID == nil, accountID.isEmpty || accountID == expected.account,
                  odooContacts.backgroundScope == expected else { throw CancellationError() }
        }
        do {
            try check()
            let now = Int(Date().timeIntervalSince1970)
            if let saved = rememberedSession {
                guard saved.user_id == expected.account, saved.device_id == device,
                      saved.device_expires_at > now else { throw OdooExportError.denied }
                if saved.expires_at <= now + 90 || saved.pending_request_id != nil {
                    // This session is protected by WhenUnlockedThisDeviceOnly.
                    // No copy of the account token is placed in the app group.
                    guard UIApplication.shared.isProtectedDataAvailable else { return false }
                    try await renewDevice()
                    try check()
                }
            }
            let access = token
            let cloud: CloudSummary = try await requestData("me", cloud: true, dailyContacts: true)
            try check()
            guard access == token else { throw CancellationError() }
            let companies = cloud.tenants.filter { $0.id == expected.tenant }
            guard cloud.user?.id == expected.account, companies.count == 1, let company = companies.first,
                  !company.trial.expired, let number = company.number, !number.isEmpty,
                  line["extension"] == number, let flags = company.addressbook,
                  flags.enabled, flags.configured, flags.resolve_incoming == true,
                  flags.odoo_contact_provider == true else { throw OdooExportError.denied }

            let teamContext = TeamContext(tenantID: expected.tenant, accountID: expected.account, sessionID: teamID)
            return await odooContacts.refreshInBackground(scope: expected, team: {
                try check()
                guard self.token == access else { throw CancellationError() }
                let result: TeamSnapshot = try await self.requestData("team/read",
                    bodyData: JSONEncoder().encode(["tenant_id": expected.tenant]),
                    cloud: true, dailyContacts: true)
                try check()
                guard self.token == access else { throw CancellationError() }
                guard let team = try? result.validated(for: teamContext) else { throw OdooExportError.denied }
                return OdooProviderContact.teamCards(team.members.map { ($0.id, $0.name, $0.number) },
                    selfID: expected.account, company: team.tenantName)
            }, load: { page in
                try check()
                guard self.token == access, page.tenant_id == expected.tenant else { throw CancellationError() }
                let result: OdooDirectoryDownload.Page = try await self.requestData("addressbook/odoo-export",
                    bodyData: JSONEncoder().encode(page), cloud: true, dailyContacts: true)
                try check()
                guard self.token == access else { throw CancellationError() }
                return result
            })
        } catch OdooExportError.denied {
            if !Task.isCancelled, loginGeneration == sessionID, odooContacts.backgroundScope == expected {
                _ = await odooContacts.revokeAndWait()
            }
            return false
        } catch {
            // Offline, locked or interrupted. Keep the last complete generation.
            return false
        }
    }
}
#endif

#if os(iOS)
struct CustomerEntryView: View {
    @EnvironmentObject private var phone: PhoneStore
    @EnvironmentObject private var customer: CustomerAccount
    var body: some View {
        if customer.accountDeletionPending { NavigationStack { CustomerAccountView() } }
        else if phone.hasSavedPassword || customer.signedIn && !customer.cloudMemberships.isEmpty { RootView() }
        else { NavigationStack { CustomerAccountView() } }
    }
}

struct AccountIdentity<Content: View>: View {
    @EnvironmentObject private var customer: CustomerAccount
    @Environment(\.dynamicTypeSize) private var typeSize
    @ViewBuilder let content: () -> Content

    var body: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
            : AnyLayout(HStackLayout(spacing: 14))
        layout {
            if customer.email.isEmpty {
                Image(systemName: "person.crop.circle").font(.largeTitle).foregroundStyle(FonadoStyle.accent)
                    .accessibilityHidden(true)
            } else {
                ProfilePortrait(thumbnail: customer.pictureThumbnail,
                                initials: String(customer.email.prefix(1)).uppercased(), size: 52)
            }
            VStack(alignment: .leading, spacing: 4, content: content)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 6)
    }
}

struct CustomerAccountView: View {
    @EnvironmentObject private var phone: PhoneStore
    @EnvironmentObject private var customer: CustomerAccount
    @Environment(\.scenePhase) private var scenePhase
    @State private var passwordSignIn = false
    var body: some View {
        Form {
            if !customer.signedIn || customer.accountDeletionPending || customer.accountDeletionReceipt != nil {
                Section {
                    FonadoWordmark()
                    Text(customer.accountDeletionPending || customer.accountDeletionReceipt != nil ? "Deine Kontolöschung" : "Willkommen bei Fonado")
                        .font(FonadoStyle.font(.title2, weight: .bold))
                    if customer.accountDeletionPending || customer.signedIn {
                        Text(customer.email).foregroundStyle(.secondary)
                    } else if customer.accountDeletionReceipt == nil {
                        Text("Melde dich mit deiner E-Mail-Adresse oder deinem verknüpften Microsoft-Firmenkonto an.").foregroundStyle(.secondary)
                    }
                }
            } else {
                FonadoWordmark(width: 128)
                    .frame(maxWidth: .infinity)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets())
            }
            if let receipt = customer.accountDeletionReceipt {
                AccountDeletionReceiptSection(receipt: receipt)
                if !customer.accountDeletionPending {
                    Section { Button("Bestätigung schließen") { customer.dismissAccountDeletionReceipt() } }
                }
            }
            if customer.accountDeletionPending {
                Section("Löschanfrage bestätigen") {
                    Text(customer.accountDeletionReceipt == nil
                         ? "Deine Anfrage wurde noch nicht eindeutig bestätigt. Prüfe den Eingang erneut. Dabei wird dieselbe Anfrage verwendet."
                         : "Die Anfrage ist eingegangen. Die lokale Bereinigung muss noch abgeschlossen werden.")
                    Button("Erneut versuchen") { Task { await customer.requestAccountDeletion(confirmation: "") } }
                }
            } else if !customer.signedIn && customer.accountDeletionReceipt == nil {
                Section {
                    Button("Mit Microsoft anmelden") { Task { await customer.signInWithMicrosoft() } }
                }
                Section("E-Mail-Adresse") {
                    TextField("name@firma.at", text: $customer.email).keyboardType(.emailAddress).textContentType(.emailAddress).textInputAutocapitalization(.never).autocorrectionDisabled()
                    Button(customer.challenge.isEmpty ? "Bestätigungscode senden" : "Neuen Code senden") { Task { await customer.sendCode() } }.disabled(customer.email.isEmpty)
                }
                if !customer.challenge.isEmpty {
                    Section("E-Mail bestätigen") {
                        TextField("Sechsstelliger Code", text: $customer.code).keyboardType(.numberPad).textContentType(.oneTimeCode)
                        Button("Bestätigen und anmelden") { Task { await customer.verify() } }.disabled(customer.code.count != 6)
                    }
                }
                Section {
                    DisclosureGroup("Mit Zugangsdaten anmelden", isExpanded: $passwordSignIn) {
                        SecureField("Passwort", text: $customer.password).textContentType(.password)
                        Button("Mit Passwort anmelden") { Task { await customer.signInWithPassword() } }
                            .disabled(customer.email.isEmpty || customer.password.isEmpty)
                        Text("Für Konten, zu denen du ein Passwort erhalten hast.").font(FonadoStyle.font(.footnote))
                    }
                }
            } else if customer.signedIn {
                signedInSections
            }
            if !customer.signedIn || customer.accountDeletionPending {
                if customer.busy { ProgressView("Bitte warten …") }
                if !customer.message.isEmpty { Section { Text(customer.message).font(FonadoStyle.font(.callout)) } }
                Section { PrivacyPolicyLink() }
            }
        }
        .disabled(customer.busy)
        .listSectionSpacing(16)
        .contentMargins(.top, 8, for: .scrollContent)
        .scrollContentBackground(.hidden).background(FonadoStyle.background)
        .navigationTitle("Fonado-Konto").navigationBarTitleDisplayMode(.inline)
        .task { await customer.refresh() }
        .onChange(of: scenePhase) { _, phase in if phase == .active { Task { await customer.refresh() } } }
        .onDisappear { customer.password = "" }
    }

    private var displayedMemberships: [CloudMembership] {
        let memberships = customer.cloudMemberships
        guard memberships.count > 1, let active = customer.activeCloudMembership else { return memberships }
        return [active] + memberships.filter { $0.id != active.id }
    }

    @ViewBuilder private var signedInSections: some View {
        Section {
            AccountIdentity {
                Text(customer.email.isEmpty ? "Dein Konto" : customer.email).font(FonadoStyle.font(.headline))
                Link(destination: URL(string: "https://app.fonado.ai/kunden/?section=profile")!) {
                    HStack(spacing: 4) {
                        Text("Profilbild ändern")
                        Image(systemName: "arrow.up.right").imageScale(.small).accessibilityHidden(true)
                    }
                    .font(FonadoStyle.font(.subheadline)).foregroundStyle(FonadoStyle.accent)
                }
                .accessibilityHint("Öffnet den Fonado-Kundenbereich")
            }
        }

        Section {
            if customer.busy && customer.configuringTenantID == nil {
                ProgressView("Bitte warten …")
            }
            if !customer.message.isEmpty {
                Text(customer.message).font(FonadoStyle.font(.callout))
            }
            if !customer.cloudMessage.isEmpty && customer.cloudMessage != customer.message {
                Text(customer.cloudMessage).font(FonadoStyle.font(.subheadline))
            }
            if customer.cloudMemberships.isEmpty && customer.accountLoaded && !customer.busy && customer.cloudMessage.isEmpty {
                Text("Lege im Kundenbereich eine Firma an oder nimm dort eine Einladung an. Verwende dafür dieselbe E-Mail-Adresse wie hier.")
                    .font(FonadoStyle.font(.subheadline))
            }
            ForEach(displayedMemberships) { membership in
                membershipRow(membership)
            }
            Link(destination: URL(string: "https://app.fonado.ai/kunden/")!) {
                Label("Firma und Benutzer verwalten", systemImage: "arrow.up.right.square")
                    .foregroundStyle(FonadoStyle.accent)
            }
        } header: {
            SettingsHeader(customer.cloudMemberships.count > 1 ? "Firmen & Nebenstellen" : "Firma & Nebenstelle")
        }

        Section {
            if let membership = customer.deviceLimitMembership {
                Label("Gerätelimit erreicht", systemImage: "exclamationmark.triangle")
                Text("Für dein Konto sind bereits fünf App-Geräte aktiv. Melde dich auf einem anderen Gerät ab oder entferne es im Kundenbereich. Versuche danach die Einrichtung für \(membership.name) erneut.")
                    .font(FonadoStyle.font(.subheadline))
                Link("Kundenbereich öffnen", destination: URL(string: "https://app.fonado.ai/kunden/")!)
                    .foregroundStyle(FonadoStyle.accent)
                connectButton("Einrichtung erneut versuchen", membership)
                    .disabled(phone.connectionRestarting)
            } else if !customer.pushStatus.isEmpty && customer.pushStatus != customer.cloudMessage {
                Label(customer.pushStatus, systemImage: "bell")
                    .font(FonadoStyle.font(.subheadline))
            }
            Button { Task { await customer.refresh() } } label: {
                Label("Status aktualisieren", systemImage: "arrow.clockwise").foregroundStyle(FonadoStyle.accent)
            }
            NavigationLink { DiagnosticsView(diagnostics: phone.diagnostics) } label: {
                Label("Diagnose und SIP-Protokolle", systemImage: "waveform.path.ecg")
            }
        } header: { SettingsHeader("Erreichbarkeit") }

        Section {
            Button { Task { await customer.signOut() } } label: {
                Label("Auf diesem iPhone abmelden", systemImage: "rectangle.portrait.and.arrow.right")
            }.disabled(phone.busy)
        } footer: {
            Text("Bei erfolgreicher Abmeldung wird dieses iPhone aus deinem Profil entfernt. Deine anderen Geräte bleiben angemeldet.")
                .font(FonadoStyle.font(.footnote)).foregroundStyle(FonadoStyle.secondaryInk)
        }

        Section {
            PrivacyPolicyLink()
            NavigationLink { CustomerAccountDeletionView() } label: {
                Label("Konto löschen", systemImage: "person.crop.circle.badge.minus").foregroundStyle(.red)
            }
        } header: { SettingsHeader("Datenschutz") }
    }

    private func connectButton(_ title: String, _ membership: CloudMembership) -> some View {
        Button(title) { Task { await customer.applyCloud(membership, to: phone) } }
            .foregroundStyle(FonadoStyle.accent)
            .disabled(phone.busy)
    }

    private func membershipRow(_ membership: CloudMembership) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(membership.name).font(FonadoStyle.font(.headline))
            if let number = membership.number {
                Text("Nebenstelle \(number)").font(FonadoStyle.font(.subheadline)).foregroundStyle(FonadoStyle.secondaryInk)
            }
            if customer.configuringTenantID == membership.id {
                ProgressView("Nebenstelle wird eingerichtet …")
            } else if customer.isCloudConfigured(membership, phone: phone) {
                Label(phone.registration.displayLabel, systemImage: phone.registration.displaySymbol)
                    .font(FonadoStyle.font(.subheadline, weight: .semibold))
                    .foregroundStyle(phone.registration == .registered ? FonadoStyle.accent : FonadoStyle.secondaryInk)
                if phone.registration.canReconnect {
                    connectButton("Verbindung erneut herstellen", membership).disabled(phone.connectionRestarting)
                } else if !phone.cloudAutomaticRegistration {
                    connectButton("Telefonie verbinden", membership)
                }
            } else if membership.trial.expired {
                Text("Deine Testzeit ist beendet.").foregroundStyle(FonadoStyle.secondaryInk)
            } else if membership.number == nil {
                Text("Dein Team-Admin muss dir noch eine Nebenstelle zuweisen.").foregroundStyle(FonadoStyle.secondaryInk)
            } else if membership.trial.telephony_status != "internal_ready" {
                Text("Die Einrichtung erfolgt automatisch, sobald die Telefonie bereit ist.")
                    .font(FonadoStyle.font(.footnote)).foregroundStyle(FonadoStyle.secondaryInk)
            } else if customer.deviceLimitTenantID != membership.id {
                if customer.cloudMemberships.count > 1 {
                    connectButton("Mit dieser Firma telefonieren", membership)
                } else if !customer.cloudMessage.isEmpty || !customer.message.isEmpty {
                    connectButton("Einrichtung erneut versuchen", membership)
                } else {
                    Text("Deine Nebenstelle wird automatisch eingerichtet.").font(FonadoStyle.font(.footnote)).foregroundStyle(FonadoStyle.secondaryInk)
                }
            }
        }
        .padding(.vertical, 4)
    }
}

private struct AccountDeletionReceiptSection: View {
    let receipt: CustomerAccountDeletionReceipt
    var body: some View {
        Section("Löschanfrage eingegangen") {
            Label("Deine Anfrage ist gespeichert", systemImage: "checkmark.circle")
            Text(receipt.message)
            LabeledContent("Bearbeitung bis", value: Date(timeIntervalSince1970: TimeInterval(receipt.complete_by)).formatted(date: .abbreviated, time: .omitted))
            Text("Anfragenummer: \(receipt.request_id)").font(FonadoStyle.font(.footnote)).textSelection(.enabled)
        }
    }
}

struct CustomerAccountDeletionView: View {
    @EnvironmentObject private var phone: PhoneStore
    @EnvironmentObject private var customer: CustomerAccount
    @State private var confirmation = ""
    @State private var showConfirmation = false
    private var canSubmit: Bool {
        !customer.busy && !phone.busy && !customer.accountDeletionPending
            && confirmation.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == customer.email.lowercased()
            && !customer.email.isEmpty
    }
    var body: some View {
        Form {
            if let receipt = customer.accountDeletionReceipt {
                AccountDeletionReceiptSection(receipt: receipt)
            } else {
                Section("Dein persönliches Fonado-Konto") {
                    Text(customer.email)
                    Text("Mit deiner Anfrage werden dein persönliches Konto und die zugehörigen personenbezogenen Daten zur Löschung vorgemerkt. Dein Zugang wird nach Eingang gesperrt und du wirst abgemeldet.")
                    Text("Wir bearbeiten die Löschung innerhalb von 30 Tagen. Du erhältst eine Bestätigung an deine E-Mail-Adresse, sobald die Bearbeitung abgeschlossen ist.")
                }
                Section("Firmendaten und Verträge") {
                    Text("Gemeinsam genutzte Firmendaten und Verträge werden durch diese Anfrage nicht gelöscht oder gekündigt. Daten, die wir aufgrund gesetzlicher Pflichten aufbewahren müssen, bleiben nur für diesen Zweck erhalten.")
                    Text("Wenn du eine Firma verwaltest, stimmen wir die Übergabe oder Schließung mit dir ab. Die Anfrage betrifft dein persönliches Konto und löscht keine Konten anderer Personen.")
                }
                Section("Löschung bestätigen") {
                    Text("Gib zur Bestätigung die E-Mail-Adresse deines angemeldeten Kontos ein.")
                    TextField("E-Mail-Adresse", text: $confirmation)
                        .keyboardType(.emailAddress).textInputAutocapitalization(.never).autocorrectionDisabled()
                    if phone.busy { Text("Bitte zuerst das Gespräch beenden.").foregroundStyle(.secondary) }
                    Button("Kontolöschung beantragen", role: .destructive) { showConfirmation = true }
                        .disabled(!canSubmit)
                }
            }
            if customer.busy { Section { ProgressView("Anfrage wird übermittelt …") } }
            if !customer.message.isEmpty { Section { Text(customer.message) } }
            Section { Link("Datenschutzerklärung", destination: URL(string: "https://fonado.ai/datenschutz/")!) }
        }
        .disabled(customer.busy)
        .scrollContentBackground(.hidden).background(FonadoStyle.background)
        .navigationTitle("Konto löschen").navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("Löschung deines Fonado-Kontos beantragen?", isPresented: $showConfirmation, titleVisibility: .visible) {
            Button("Kontolöschung verbindlich beantragen", role: .destructive) {
                Task { await customer.requestAccountDeletion(confirmation: confirmation) }
            }
            Button("Abbrechen", role: .cancel) {}
        } message: {
            Text("Dein Zugang wird gesperrt. Die Anfrage betrifft \(customer.email). Firmenverträge bleiben bestehen.")
        }
    }
}

#endif

#if DEBUG && os(macOS)
/// Real URLSession requests against an in-process transport; no production API or Keychain access.
private final class CustomerAuthFixtureProtocol: URLProtocol, @unchecked Sendable {
    static var respond: ((URLRequest) -> (Int, Data, TimeInterval, Error?))?
    private let lock = NSLock()
    private var stopped = false
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let result = Self.respond!(request)
        DispatchQueue.global().asyncAfter(deadline: .now() + result.2) { [self] in
            lock.lock(); defer { lock.unlock() }; guard !stopped else { return }
            if let error = result.3 { client?.urlProtocol(self, didFailWithError: error); return }
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: result.0,
                httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: result.1)
            client?.urlProtocolDidFinishLoading(self)
        }
    }
    override func stopLoading() { lock.lock(); stopped = true; lock.unlock() }
}

extension CustomerAccount {
    static func runAuthenticationChecks() async throws {
        func check(_ condition: @autoclosure () -> Bool, _ label: String) throws {
            guard condition() else { throw PhoneError.message("FAIL: " + label) }
            print("PASS: " + label)
        }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CustomerAuthFixtureProtocol.self]
        let testSession = URLSession(configuration: config)
        defer { testSession.invalidateAndCancel(); CustomerAuthFixtureProtocol.respond = nil }
        var stored: [Data] = []
        let account = CustomerAccount(authenticationTests: testSession) { stored.append($0) }
        let first = RememberedCustomerSession(token: String(repeating: "a", count: 43), refresh_token: String(repeating: "b", count: 64),
            device_id: account.deviceID, user_id: "fixture-user", email: "test@example.invalid",
            expires_at: 100, device_expires_at: Int(Date().timeIntervalSince1970) + 10000)
        let renewed = RememberedCustomerSession(token: String(repeating: "c", count: 43), refresh_token: String(repeating: "d", count: 64),
            device_id: first.device_id, user_id: first.user_id, email: first.email,
            expires_at: Int(Date().timeIntervalSince1970) + 1000, device_expires_at: first.device_expires_at)
        try account.saveDevice(first, newLogin: true)
        let decoded = try JSONDecoder().decode(RememberedCustomerSession.self, from: stored.last!)
        try check(decoded.refresh_token == first.refresh_token, "device credential survives encoded storage")
        do { _ = try decoded.validated(deviceID: UUID().uuidString); throw PhoneError.message("Cross-device credential accepted") }
        catch { try check(error.localizedDescription.contains("Ungültige"), "cross-device credential rejected") }
        let fixtureLock = NSLock()
        var refreshes = 0
        let ok = Data("{\"ok\":true}".utf8), rejected = Data("{\"error\":\"expired\"}".utf8)
        CustomerAuthFixtureProtocol.respond = { request in
            if request.url!.path.hasSuffix("/device/refresh") {
                fixtureLock.lock(); refreshes += 1; fixtureLock.unlock()
                return (200, try! JSONEncoder().encode(renewed), 0.1, nil)
            }
            return request.value(forHTTPHeaderField: "Authorization") == "Bearer " + renewed.token
                ? (200, ok, 0, nil) : (401, rejected, 0, nil)
        }
        async let a: [String:Bool] = account.requestData("me")
        async let b: [String:Bool] = account.requestData("me")
        let results = try await (a,b)
        try check(results.0["ok"] == true && results.1["ok"] == true && refreshes == 1,
                  "parallel expired access requests renew once and both retry")
        try check(account.signedIn && account.token == renewed.token, "successful renewal preserves login")
        let pendingStored = try JSONDecoder().decode(RememberedCustomerSession.self, from: stored[stored.count-2])
        try check(pendingStored.pending_request_id != nil,
                  "retry request ID is saved before renewal")

        try account.saveDevice(first, newLogin: true)
        CustomerAuthFixtureProtocol.respond = { request in
            request.url!.path.hasSuffix("/device/refresh") ? (0, Data(), 0, URLError(.notConnectedToInternet)) : (401, rejected, 0, nil)
        }
        do { let _: [String:Bool] = try await account.requestData("me"); throw PhoneError.message("Offline refresh succeeded") }
        catch { try check(account.signedIn && account.rememberedSession?.pending_request_id != nil, "offline renewal keeps credential and pending retry") }
        let pending = account.rememberedSession!.pending_request_id!
        CustomerAuthFixtureProtocol.respond = { request in
            if request.url!.path.hasSuffix("/device/refresh") {
                // URLProtocol may put the HTTP body in a stream rather than httpBody.
                var body = request.httpBody ?? Data()
                if body.isEmpty, let stream = request.httpBodyStream {
                    stream.open(); defer { stream.close() }; var buffer = [UInt8](repeating: 0, count: 4096)
                    while stream.hasBytesAvailable { let count = stream.read(&buffer, maxLength: buffer.count); if count <= 0 { break }; body.append(contentsOf: buffer.prefix(count)) }
                }
                let payload = try! JSONSerialization.jsonObject(with: body) as! [String:String]
                guard payload["request_id"] == pending && payload["refresh_token"] == first.refresh_token else { return (401, rejected, 0, nil) }
                return (200, try! JSONEncoder().encode(renewed), 0, nil)
            }
            return request.value(forHTTPHeaderField: "Authorization") == "Bearer " + renewed.token ? (200, ok, 0, nil) : (401, rejected, 0, nil)
        }
        let recovered: [String:Bool] = try await account.requestData("me")
        try check(recovered["ok"] == true, "interrupted renewal retries the same persisted request")

        try account.saveDevice(first, newLogin: true)
        CustomerAuthFixtureProtocol.respond = { _ in (401, rejected, 0, nil) }
        do { let _: [String:Bool] = try await account.requestData("me"); throw PhoneError.message("Revoked refresh succeeded") }
        catch { try check(!account.signedIn && account.rememberedSession == nil, "confirmed revocation removes login") }

        try account.saveDevice(first, newLogin: true)
        CustomerAuthFixtureProtocol.respond = { request in
            request.url!.path.hasSuffix("/device/refresh") ? (200, try! JSONEncoder().encode(renewed), 0.2, nil) : (401, rejected, 0, nil)
        }
        let pendingRequest = Task { let _: [String:Bool] = try await account.requestData("me") }
        try await Task.sleep(for: .milliseconds(40))
        account.clearSession()
        _ = try? await pendingRequest.value
        try check(!account.signedIn && account.rememberedSession == nil, "late renewal cannot restore a logged-out account")
        print("Authentication checks passed; no production requests or credentials used.")
    }
}
#endif

private extension CustomerAccount {
    func attachFavoritesSync(phone: PhoneStore) {
        favoritesSync?.setContext(nil)
        favoritesSync = CloudFavoritesSync(phone: phone, read: { [weak self] owner in
            guard let self, self.signedIn, self.accountID == owner else { throw CancellationError() }
            return try await self.requestData("favorites", cloud: true)
        }, write: { [weak self] owner, revision, library in
            guard let self, self.signedIn, self.accountID == owner else { throw CancellationError() }
            struct Change: Encodable { let expected_revision: Int64; let library: FavoriteLibrary }
            return try await self.requestData("favorites", bodyData: JSONEncoder().encode(Change(expected_revision: revision, library: library)), cloud: true)
        })
    }
    func attachHistorySync(phone: PhoneStore) {
        historySync?.setContext(nil)
        historySync = CloudCallHistorySync(manager: phone.manager, read: { [weak self] tenant, revision in
            guard let self, self.signedIn else { throw CancellationError() }
            var body: [String: Any] = ["tenant_id": tenant]
            if let revision { body["revision"] = revision }
            return try await self.requestData("call-history/read", bodyData: JSONSerialization.data(withJSONObject: body), cloud: true)
        }, delete: { [weak self] tenant, ids in
            guard let self, self.signedIn else { throw CancellationError() }
            return try await self.requestData("call-history/delete", bodyData: JSONSerialization.data(withJSONObject:
                ["tenant_id": tenant, "ids": ids.map { $0.uuidString.lowercased() }]), cloud: true)
        })
        updateHistoryContext()
    }
    func updateHistoryContext() {
        guard signedIn, !accountID.isEmpty,
              let selection = UserDefaults.standard.dictionary(forKey: cloudSelectionKey) as? [String: String],
              selection["account_id"] == accountID, selection["endpoint_id"] == phone?.account.username,
              let tenant = selection["tenant_id"], historyMemberships?.contains(tenant) == true else {
            historySync?.setContext(nil); return
        }
        historySync?.setContext(.init(user: accountID, tenant: tenant))
    }
}

/// Serialized personal favorites sync; old-login callbacks never reach a new user's library.
@MainActor
private final class CloudFavoritesSync {
    private weak var phone: PhoneStore?
    private let read: (String) async throws -> CloudFavoriteSnapshot
    private let write: (String, Int64, FavoriteLibrary) async throws -> CloudFavoriteSnapshot
    private var owner: String?
    private var generation = UUID()
    private var working: UUID?
    private var resync = false
    private var scheduled: Task<Void, Never>?
    private var polling: Task<Void, Never>?
    init(phone: PhoneStore, read: @escaping (String) async throws -> CloudFavoriteSnapshot,
         write: @escaping (String, Int64, FavoriteLibrary) async throws -> CloudFavoriteSnapshot) {
        self.phone = phone; self.read = read; self.write = write
        phone.onFavoritesChanged = { [weak self] in self?.schedule() }
        phone.onFavoritesRefresh = { [weak self] in self?.schedule() }
    }
    deinit { scheduled?.cancel(); polling?.cancel() }
    func setContext(_ value: String?) {
        guard owner != value else { return }
        scheduled?.cancel(); polling?.cancel(); generation = UUID(); owner = value
        working = nil; resync = false
        guard value != nil else { return }
        schedule()
        polling = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
                await self?.refresh()
            }
        }
    }
    private func schedule() {
        guard owner != nil else { return }
        if working != nil { resync = true; return }
        scheduled?.cancel()
        scheduled = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            await self?.refresh()
        }
    }
    private func refresh() async {
        guard let owner, let phone else { return }
        guard working == nil else { resync = true; return }
        let ticket = UUID(), token = generation
        working = ticket; resync = false
        defer {
            if working == ticket {
                working = nil
                if resync && token == generation { schedule() }
            }
        }
        do {
            for attempt in 0..<3 {
                let snapshot = try await read(owner)
                guard token == generation, !Task.isCancelled else { return }
                _ = try snapshot.checked(owner: owner)
                try phone.observeCloudFavorites(snapshot)
                guard let change = try phone.favoriteUpload(owner: owner) else { return }
                do {
                    let saved = try await write(owner, change.revision, change.library)
                    guard token == generation, !Task.isCancelled else { return }
                    try phone.acknowledgeFavorites(saved, sent: change.library)
                    return
                } catch FavoriteError.serverConflict {
                    if attempt == 2 {
                        phone.setFavoriteSyncStatus("Lokal gespeichert · automatischer Abgleich ausstehend", owner: owner)
                    }
                }
            }
        } catch is CancellationError { return }
        catch {
            guard token == generation, !Task.isCancelled else { return }
            phone.setFavoriteSyncStatus("Lokal gespeichert · Synchronisierung fehlgeschlagen: " + error.localizedDescription, owner: owner)
        }
    }
}

/// Shared by the iPhone and Mac targets through CustomerAccount.swift.
@MainActor
private final class CloudCallHistorySync {
    struct Context: Equatable { let user, tenant: String }
    private weak var manager: CallManager?
    private let read: (String, Int64?) async throws -> CloudHistoryPayload
    private let delete: (String, Set<UUID>) async throws -> CloudHistoryPayload
    private let cacheDirectory: URL
    private var context: Context?
    private var generation = UUID()
    private var snapshot: CloudHistoryPayload?
    private var working = false
    private var polling: Task<Void, Never>?
    init(manager: CallManager, cacheDirectory: URL? = nil,
         read: @escaping (String, Int64?) async throws -> CloudHistoryPayload,
         delete: @escaping (String, Set<UUID>) async throws -> CloudHistoryPayload) {
        self.manager = manager; self.read = read; self.delete = delete
        self.cacheDirectory = cacheDirectory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("FonadoAI", isDirectory: true).appendingPathComponent("cloud-history-v1", isDirectory: true)
        manager.onHistoryRefresh = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let generation = self.generation
                try? await Task.sleep(for: .seconds(2))
                if self.generation == generation { await self.refresh() }
            }
        }
        manager.onHistoryDelete = { [weak self] ids in Task { await self?.remove(ids) } }
    }
    deinit { polling?.cancel() }
    func generationForHistory(user: String, tenant: String) -> UUID? {
        guard context == Context(user: user, tenant: tenant) else { return nil }
        return generation
    }
    private func cacheURL(_ context: Context) -> URL {
        let key = SHA256.hash(data: Data((context.user + "\n" + context.tenant).utf8)).map { String(format: "%02x", $0) }.joined()
        return cacheDirectory.appendingPathComponent("\(key).json")
    }
    func setContext(_ next: Context?) {
        guard context != next else { return }
        generation = UUID(); polling?.cancel(); polling = nil
        context = next; snapshot = nil
        manager?.setCloudHistoryContext(next != nil)
        guard let next else { return }
        if let cached = try? JSONDecoder().decode(CloudHistoryPayload.self, from: Data(contentsOf: cacheURL(next))),
           !cached.not_modified, let rows = try? cached.validated(tenant: next.tenant, user: next.user) {
            snapshot = cached
            manager?.applyCloudHistory(rows, status: "Fonado-Konto · gespeicherter Stand, wird aktualisiert")
        }
        let generation = self.generation
        polling = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard self?.generation == generation else { return }
                await self?.refresh()
                do { try await Task.sleep(for: .seconds(15)) } catch { return }
            }
        }
    }
    private func accept(_ response: CloudHistoryPayload, context: Context) throws {
        let rows = try response.validated(tenant: context.tenant, user: context.user)
        if let snapshot, response.revision < snapshot.revision { return }
        if !response.not_modified {
            let url = cacheURL(context)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            let data = try JSONEncoder().encode(response)
            #if os(iOS)
            try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            #else
            try data.write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            #endif
            snapshot = response
            manager?.applyCloudHistory(rows, status: response.collector_available
                ? "Mit deinem Fonado-Konto synchronisiert" : "Fonado-Konto · Telefonieserver-Abgleich ausstehend")
        } else {
            guard snapshot?.revision == response.revision else { throw CocoaError(.fileReadCorruptFile) }
            manager?.setCloudHistoryStatus(response.collector_available
                ? "Mit deinem Fonado-Konto synchronisiert" : "Fonado-Konto · Telefonieserver-Abgleich ausstehend")
        }
    }
    private func refresh() async {
        guard !working, let context else { return }
        working = true; defer { working = false }
        let generation = self.generation
        do {
            let response = try await read(context.tenant, snapshot?.revision)
            guard !Task.isCancelled, self.generation == generation else { return }
            try accept(response, context: context)
        } catch {
            if self.generation == generation {
                manager?.setCloudHistoryStatus(snapshot == nil ? "Gemeinsame Anrufliste momentan nicht erreichbar"
                    : "Fonado-Konto · gespeicherter Stand, Verbindung wird wiederholt")
            }
        }
    }
    private func remove(_ ids: Set<UUID>) async {
        guard !working, let context, !ids.isEmpty else { manager?.show("Die Anrufliste wird gerade aktualisiert. Bitte kurz warten."); return }
        working = true; defer { working = false }
        let generation = self.generation
        do {
            let response = try await delete(context.tenant, ids)
            guard self.generation == generation else { return }
            guard !response.not_modified else { throw CocoaError(.fileReadCorruptFile) }
            try accept(response, context: context)
        } catch {
            if self.generation == generation { manager?.show("Die gemeinsame Anrufliste konnte nicht gelöscht werden. Bitte erneut versuchen.") }
        }
    }
}
