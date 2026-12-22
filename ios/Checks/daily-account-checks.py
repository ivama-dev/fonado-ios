#!/usr/bin/env python3
"""Exercise the actual iOS account preflight and daily HTTP handling on macOS, fully offline."""
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
account = (root / "FonadoAI/CustomerAccount.swift").read_text()
provider = (root / "FonadoAI/OdooContactsController.swift").read_text()
snapshot = (root / "OdooContacts/OdooContactSnapshot.swift").read_text()
team = (root / "FonadoAI/TeamMember.swift").read_text()


def section(source, first, after):
    start = source.index(first)
    return source[start:source.index(after, start)]


def method(marker):
    start = account.index(marker)
    return account[start:account.index("\n    }\n", start) + len("\n    }")]


# Compile request construction, login checks and the iOS-only daily branch unchanged.
# Do not link the interactive sign-in, Keychain, provider or URLSession implementations.
request = method("    private func requestData<T: Decodable>")
start = request.index("        #if os(iOS) && !targetEnvironment(macCatalyst)")
daily = section(request, "        if dailyContacts {", "        #endif")
request = (request[:start] + "        precondition(dailyContacts)\n" + daily
           + request[request.rindex("        return try JSONDecoder().decode(T.self, from: data)"):])
request = request.replace("https://api.fonado.ai/", "https://fixture.invalid/")
refresh = method("    func refreshContactsInBackground() async -> Bool")
models = "\n".join([
    section(account, "struct RememberedCustomerSession:", "private struct CustomerConfiguration:"),
    section(account, "struct CloudMembership:", "struct CallForwardingSettings:"),
    section(account, "private struct CloudSummary:", "/// Pure selection policy"),
    section(team, "struct TeamMember:", "/// Telephone activity"),
    section(snapshot, "struct OdooProviderContact:", "struct OdooContactSnapshot:"),
    section(provider, "struct OdooProviderScope:", "#if os(iOS)"),
])

fixture = r'''
import Foundation

enum PhoneError: Error { case message(String) }
struct NoSignInRedirects {}
struct Contact { let id, name, role, number: String }
struct PersonalAvailability: Decodable, Equatable, Sendable {}
struct OdooContactSnapshot {
    let tenantID, accountID, generation: String
    let contacts: [OdooProviderContact]
    let date: Date
}
@MainActor final class UIApplication {
    static let shared = UIApplication()
    var isProtectedDataAvailable = true
}
@MainActor final class Phone {
    struct Line { var username = "line" }
    var busy = false, hasSavedPassword = true
    var account = Line()
}

let owner = OdooProviderScope(tenant: "office", account: "user")
let exportPath = "addressbook/odoo-export"
let routes = ["me", "team/read", exportPath]
let device = "10000000-0000-4000-A000-000000000001"
let oldToken = String(repeating: "a", count: 40)
let newToken = String(repeating: "b", count: 40)

@MainActor final class FixtureSession {
    var paths = [String](), sent = [String]()
    var status = [String:Int]()
    var user = "user", tenant = "office", number = "501", teamTenant = "office", pageUser = "user"
    var flags = ["enabled":true, "configured":true, "resolve_incoming":true, "odoo_contact_provider":true]
    var expired = false, duplicate = false
    var onResponse: ((String) -> Void)?
    func data(for request: URLRequest, delegate: NoSignInRedirects) async throws -> (Data, URLResponse) {
        let url = request.url!
        precondition(url.host == "fixture.invalid" && url.path.hasPrefix("/v1/cloud/"))
        let path = String(url.path.dropFirst("/v1/cloud/".count))
        precondition(routes.contains(path))
        paths.append(path)
        sent.append(request.value(forHTTPHeaderField: "Authorization")!)
        if path == "me" {
            precondition(request.httpBody == nil && request.httpMethod == "GET")
        } else {
            let body = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String:Any]
            precondition(request.httpMethod == "POST" && body["tenant_id"] as? String == owner.tenant)
            if path == exportPath { precondition(body["offset"] as? Int == 0) }
        }
        let json: [String:Any]
        switch path {
        case "me":
            let trial: [String:Any] = ["expired": expired, "telephony_status": "internal_ready"]
            let firm: [String:Any] = ["id":tenant, "name":"Test", "role":"member", "extension":number,
                                      "trial":trial, "addressbook":flags]
            json = ["user":["id":user], "tenants":duplicate ? [firm,firm] : [firm]]
        case "team/read":
            let member: [String:Any] = ["id":"actor", "name":"Demo Example", "email":"demo@example.invalid",
                                        "extension":"525", "personal_device_count":0, "personal_devices":[]]
            json = ["schema_version":1, "tenant_id":teamTenant, "tenant_name":"Test",
                    "revision":1, "self_user_id":"user", "members":[member]]
        default:
            json = ["schema_version":1, "tenant_id":"office", "self_user_id":pageUser,
                    "generation":String(repeating:"c", count:64), "total":0, "offset":0, "contacts":[]]
        }
        await Task.yield()
        onResponse?(path)
        let code = status[path] ?? 200
        let payload = code == 200 ? try JSONSerialization.data(withJSONObject: json) : Data()
        return (payload, HTTPURLResponse(url:url, statusCode:code, httpVersion:nil, headerFields:nil)!)
    }
}

// Storage, app-group permissions and system signaling have their own controller tests.
@MainActor final class FixtureProvider {
    var backgroundScope: OdooProviderScope? = owner
    var working = false, revoked = false, published = false
    var failure: OdooExportError?
    func revokeAndWait() async -> Bool {
        revoked = true
        backgroundScope = nil
        return true
    }
    func refreshInBackground(scope: OdooProviderScope,
         team: @escaping @MainActor () async throws -> [OdooProviderContact],
         load: @escaping (OdooDirectoryDownload.Request) async throws -> OdooDirectoryDownload.Page) async -> Bool {
        precondition(scope == owner && backgroundScope == scope && !working)
        do {
            let cards = try await team()
            precondition(cards.count == 1 && cards.first?.phones.first?.value == "525")
            var reader = OdooDirectoryDownload(scope: scope)
            let result = try reader.receive(try await load(reader.request))
            precondition(result?.contacts.isEmpty == true)
            published = true
            return true
        } catch {
            failure = error as? OdooExportError
            if failure == .denied || failure == .invalid { _ = await revokeAndWait() }
            return false
        }
    }
}

@MainActor final class CustomerAccount {
    let session = FixtureSession()
    let odooContacts = FixtureProvider()
    let endpoint = URL(string:"https://fixture.invalid/")!
    var phone: Phone? = Phone()
    var token = oldToken, accountID = "", deviceID = device
    var signedIn = true, busy = false, presenceForeground = false, accountDeletionPending = false
    var sessionLockedAtLaunch = false, configuringTenantID: String?
    var loginGeneration = UUID(), teamSessionID = UUID()
    var rememberedSession: RememberedCustomerSession?
    var cloudSelection: [String:String]? = ["account_id":"user", "tenant_id":"office",
                                            "endpoint_id":"line", "extension":"501"]
    var renewals = 0, restores = 0
    var renewalHook: (() -> Void)?
    func remember(user: String = "user", id: String = device, ttl: Int = 1800,
                  deviceTTL: Int = 7200, pending: Bool = false) {
        let now = Int(Date().timeIntervalSince1970)
        rememberedSession = .init(token:token, refresh_token:String(repeating:"r", count:40),
            device_id:id, user_id:user, email:"fixture@example.invalid", expires_at:now+ttl,
            device_expires_at:now+deviceTTL, pending_request_id:pending ? "retry" : nil)
    }
    func restoreCredentials() {
        precondition(UIApplication.shared.isProtectedDataAvailable)
        restores += 1
        signedIn = true
        token = oldToken
        sessionLockedAtLaunch = false
    }
    func renewDevice() async throws {
        precondition(UIApplication.shared.isProtectedDataAvailable && rememberedSession != nil)
        renewals += 1
        token = newToken
        remember()
        renewalHook?()
    }
'''

tests = r'''
}

@main @MainActor struct AccountChecks {
    enum Outcome { case success, retry, revoked }
    static func check(_ a: CustomerAccount, _ outcome: Outcome, _ paths: [String],
                      line: UInt = #line) async {
        let ok = await a.refreshContactsInBackground()
        precondition(ok == (outcome == .success) && a.odooContacts.published == ok,
                     "Unexpected publication on test line \(line)")
        precondition(a.odooContacts.revoked == (outcome == .revoked),
                     "Unexpected opt-in change on test line \(line)")
        precondition(a.session.paths == paths, "Unexpected requests on test line \(line): \(a.session.paths)")
    }

    static func main() async {
        let cold = CustomerAccount()
        await check(cold, .success, routes)
        precondition(cold.accountID.isEmpty && cold.session.sent == Array(repeating:"Bearer " + oldToken, count:3))
        let locked = CustomerAccount()
        locked.sessionLockedAtLaunch = true
        locked.signedIn = false
        locked.token = ""
        UIApplication.shared.isProtectedDataAvailable = false
        await check(locked, .retry, [])
        precondition(locked.restores == 0)
        let renewal = CustomerAccount()
        renewal.remember(ttl:15)
        await check(renewal, .retry, [])
        precondition(renewal.renewals == 0)
        UIApplication.shared.isProtectedDataAvailable = true
        await check(locked, .success, routes)
        precondition(locked.restores == 1)
        print("PASS: cold start, locked credentials and deferred restore after unlock")

        for setup: (CustomerAccount) -> Void in [
            { $0.phone?.busy = true }, { $0.phone = nil }, { $0.busy = true },
            { $0.presenceForeground = true }, { $0.odooContacts.working = true },
            { $0.accountDeletionPending = true }, { $0.configuringTenantID = "office" },
            { $0.odooContacts.backgroundScope = nil }, { $0.phone?.hasSavedPassword = false },
            { $0.phone?.account.username = "other" }
        ] {
            let a = CustomerAccount()
            setup(a)
            await check(a, .retry, [])
        }
        print("PASS: active call, foreground, missing credentials, account changes and absent consent block requests")

        for pending in [false, true] {
            let a = CustomerAccount()
            a.remember(ttl:pending ? 1800 : 1, pending:pending)
            await check(a, .success, routes)
            precondition(a.renewals == 1 && a.session.sent == Array(repeating:"Bearer " + newToken, count:3))
        }
        let changed = CustomerAccount()
        changed.remember(ttl:5)
        changed.renewalHook = { [weak changed] in changed?.loginGeneration = UUID() }
        await check(changed, .retry, [])
        for setup: (CustomerAccount) -> Void in [
            { $0.remember(user:"other") }, { $0.remember(id:"other") },
            { $0.remember(ttl:-120, deviceTTL:-60) }, { $0.accountID = "other" },
            { $0.cloudSelection?["tenant_id"] = "other" }, { $0.cloudSelection?["account_id"] = "other" }
        ] {
            let a = CustomerAccount()
            setup(a)
            await check(a, .revoked, [])
        }
        print("PASS: session rotation uses only the new token, rejects stale sessions and invalid device or owner")

        for setup: (FixtureSession) -> Void in [
            { $0.tenant = "other" }, { $0.user = "other" }, { $0.duplicate = true },
            { $0.expired = true }, { $0.number = "502" }
        ] {
            let a = CustomerAccount()
            setup(a.session)
            await check(a, .revoked, ["me"])
        }
        for key in ["enabled","configured","resolve_incoming","odoo_contact_provider"] {
            let a = CustomerAccount()
            a.session.flags[key] = false
            await check(a, .revoked, ["me"])
        }
        let wrongTeam = CustomerAccount()
        wrongTeam.session.teamTenant = "other"
        await check(wrongTeam, .revoked, ["me", "team/read"])
        let wrongPage = CustomerAccount()
        wrongPage.session.pageUser = "other"
        await check(wrongPage, .revoked, routes)
        print("PASS: live company, extension, trial and permissions required, mismatched team or export rejected")

        for (index, route) in routes.enumerated() {
            for code in [401,403,404,503] {
                let a = CustomerAccount()
                a.session.status[route] = code
                await check(a, code == 503 ? .retry : .revoked, Array(routes.prefix(index+1)))
                precondition(a.renewals == 0 && a.signedIn && a.token == oldToken)
            }
        }
        let saved = CustomerAccount()
        saved.remember()
        saved.session.status["me"] = 401
        await check(saved, .retry, ["me"])
        precondition(saved.renewals == 0 && saved.signedIn)
        let conflict = CustomerAccount()
        conflict.session.status[exportPath] = 409
        await check(conflict, .retry, routes)
        precondition(conflict.odooContacts.failure == .changed)
        print("PASS: daily HTTP 401, 403, 404, 409 and 503 classified without interactive sign-in or silent retry")

        for (index, route) in routes.enumerated() {
            for switchSession: (CustomerAccount) -> Void in [
                { $0.loginGeneration = UUID() }, { $0.teamSessionID = UUID() },
                { $0.token = newToken }, { $0.phone?.busy = true }, { $0.phone = Phone() },
                { $0.cloudSelection?["tenant_id"] = "other" }, { $0.accountID = "other" },
                { $0.odooContacts.backgroundScope = nil }
            ] {
                let a = CustomerAccount()
                a.session.onResponse = { [weak a] path in
                    if path == route, let a { switchSession(a) }
                }
                await check(a, .retry, Array(routes.prefix(index+1)))
            }
            let stale = CustomerAccount()
            stale.session.status[route] = 403
            stale.session.onResponse = { [weak stale] path in
                if path == route { stale?.loginGeneration = UUID() }
            }
            await check(stale, .retry, Array(routes.prefix(index+1)))
        }
        print("PASS: late replies during call, logout, token, phone or membership change cannot publish or revoke a new login")
    }
}
'''

program = "\n".join([models, fixture, request, refresh, tests])
for forbidden in ["URLSession", "UserDefaults", "SecItem", "api.fonado.ai", "FileManager", "CNContactStore"]:
    if forbidden in program:
        raise RuntimeError(f"Unexpected production dependency in offline fixture: {forbidden}")
with tempfile.TemporaryDirectory(prefix="fonado-daily-account-") as directory:
    work = Path(directory)
    source = work / "DailyAccount.swift"
    source.write_text(program)
    binary = work / "checks"
    subprocess.run(["xcrun", "swiftc", "-swift-version", "5", "-parse-as-library",
                    "-module-cache-path", work / "modules", source, "-o", binary], check=True)
    subprocess.run([binary], check=True, cwd=work, timeout=30)
