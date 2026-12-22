"""Compile the account login and renewal paths with an offline browser, keychain and HTTP fixture."""
from pathlib import Path
import os
import subprocess

root = Path(__file__).resolve().parents[1]
ios = (root / 'FonadoAI').is_dir()
source = root / ('FonadoAI' if ios else 'Shared')
account = (source / 'CustomerAccount.swift').read_text()
flow = (source / 'MicrosoftSignIn.swift').read_text()
work = Path(os.environ.get('FONADO_CHECK_BUILD_DIR', str(root / 'build/checks')))
work.mkdir(parents=True, exist_ok=True)


def fragment(start, end):
    pos = account.index(start)
    return account[pos:account.index(end, pos)]


# The system browser is the only substituted method on MicrosoftSignIn.
flow = flow[:flow.index('    @MainActor\n    func authorize()')] + r'''
    @MainActor func authorize() async throws -> URL {
        Account.launches += 1
        let result = Account.browserError.map { "error=" + $0 } ?? ("code=" + String(repeating: "a", count: 43))
        return URL(string: "\(scheme)://entra/callback?state=\(state)&" + result)!
    }
''' + flow[flow.index('    func exchangeRequest('):]
login = fragment('    private func saveToken(', '    private func loadSummary(')
if ios:
    login = login.replace('#if os(macOS)', '#if os(iOS)')

tests = flow + fragment('private struct CustomerSummary:', 'private struct CustomerConfiguration:') + r'''
private final class Fixture: URLProtocol, @unchecked Sendable {
    static var reply: (URLRequest) -> (Int, Data, TimeInterval) = { _ in fatalError("Unexpected HTTP") }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let (status, data, delay) = Self.reply(request)
        if delay > 0 { Thread.sleep(forTimeInterval: delay) }
        if status == 0 { client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet)); return }
        let http = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
enum FavoriteError: Error { case serverConflict }
enum LDAPAddressBookError: Error { case rateLimited, unavailable }
enum TeamDirectoryError: Error { case invalidResponse }
enum CallPullError: Error { case unavailable, invalidGrant }
@MainActor private final class Account {
    static var launches = 0
    static var browserError: String?
    let session: URLSession
    let endpoint = URL(string:"https://fixture.invalid/v1/account/")!
    let deviceID = "77777777-7777-7777-7777-777777777777"
    var token = "", accountID = "", email = "test@example.invalid", password = "test", passwordConfirmation = "test"
    var challenge = "challenge", code = "123456", message = ""
    var accountLoaded = false, rememberedDevice = false, busy = false, signedIn = false
    var passwordConfigured = false, passwordManaged = false, accountDeletionPending = false, accountDeletionReceipt: Int?
    var rememberedSession: RememberedCustomerSession?, renewalTask: Task<Void, Error>?, loginGeneration = UUID()
    var cloudSelection: [String:String]?
    final class Phone {
        var account: (username:String, hidden:Bool) = ("ext", false)
        var stops = 0
        func unregister() throws { stops += 1 }
    }
    var phone: Phone? = Phone()
    init(_ session: URLSession) { self.session = session }
    func beginLogin(_ value: String) { loginGeneration = UUID(); token = value; signedIn = true }
    func clearSession() {
        loginGeneration = UUID(); renewalTask?.cancel(); renewalTask = nil
        rememberedSession = nil; rememberedDevice = false; signedIn = false; token = ""
    }
    func storeCredential(_ data: Data) throws {}
    func loadSummary() async throws {
        let result: CustomerSummary = try await request("me")
        accountID = result.id
        signedInWithMicrosoft = result.auth_method == "entra"
        accountLoaded = true
    }
    func probe(_ path: String = "me", cloud: Bool = false) async throws -> [String:Bool] {
        try await requestData(path, cloud: cloud)
    }
    func rotate(_ grant: RememberedCustomerSession) throws { try saveDevice(grant, newLogin:false) }
''' + fragment('    private var signedInWithMicrosoft', '    @Published private(set) var busy') + login + r'''
}
@main private struct Verify {
    @MainActor static func main() async throws {
        let conf = URLSessionConfiguration.ephemeral
        conf.protocolClasses = [Fixture.self]
        let session = URLSession(configuration:conf)
        defer { session.invalidateAndCancel() }
        let required = Data(#"{"code":"entra_required","error":"test"}"#.utf8)
        let suspended = Data(#"{"code":"entra_suspended","error":"test"}"#.utf8)
        let ok = Data(#"{"ok":true}"#.utf8)
        let me = Data(#"{"id":"u","email":"a@example.invalid","company":"example","status":"active","revision":1,"auth_method":"entra"}"#.utf8)
        func grant(_ letter: String) -> RememberedCustomerSession {
            RememberedCustomerSession(token:String(repeating:letter,count:43), refresh_token:String(repeating:letter,count:64),
                device_id:"77777777-7777-7777-7777-777777777777",user_id:"u",email:"a@example.invalid",
                expires_at:100,device_expires_at:1000)
        }
        let device = try JSONEncoder().encode(grant("b"))
        func success(_ req: URLRequest) -> (Int,Data,TimeInterval) {
            switch req.url!.lastPathComponent {
            case "code","verify","password": return (403,required,0)
            case "exchange":
                precondition(req.value(forHTTPHeaderField:"Authorization") == nil)
                return (200,device,0)
            case "me": return (200,me,0)
            default: fatalError("Unexpected endpoint")
            }
        }
        Fixture.reply = success
        for action in 0...2 {
            let customer = Account(session)
            let before = Account.launches
            if action == 0 { await customer.sendCode() }
            else if action == 1 { await customer.verify() }
            else { await customer.signInWithPassword() }
            precondition(Account.launches == before + 1 && customer.signedIn && !customer.needsPasswordSetup)
            precondition(customer.code.isEmpty && customer.challenge.isEmpty && customer.password.isEmpty)
            precondition(customer.rememberedDevice == REMEMBER)
        }
        print("PASS: explicit code request, verification and password each hand off once with platform-specific persistence")
        let customer = Account(session)
        var before = Account.launches
        Fixture.reply = { _ in (403,required,0) }
        await customer.signInWithPassword()
        precondition(Account.launches == before + 1 && !customer.signedIn && customer.message.contains("Microsoft"))
        before = Account.launches
        for error in ["cancelled","unlinked","entra_suspended"] {
            Account.browserError = error
            await customer.sendCode()
            precondition(!customer.signedIn && !customer.message.isEmpty && !customer.busy)
        }
        Account.browserError = nil
        precondition(Account.launches == before + 3)
        print("PASS: repeated requirement, cancellation, unlinked or suspended response never reopen the browser")
        before = Account.launches
        for (status,data) in [(401,required),(503,required),(403,suspended),(403,ok),(0,ok)] {
            Fixture.reply = { _ in (status,data,0) }
            await customer.signInWithPassword()
            precondition(!customer.signedIn)
        }
        customer.accountDeletionPending = true
        await customer.signInWithMicrosoft()
        customer.accountDeletionPending = false
        precondition(Account.launches == before)
        print("PASS: unrelated status codes, suspended user, network and deletion guard never open a browser")
        Fixture.reply = success
        await customer.signInWithMicrosoft()
        try customer.rotate(grant("a"))
        Fixture.reply = { _ in (403,required,0) }
        before = Account.launches
        await customer.sendCode()
        precondition(Account.launches == before && customer.signedIn)
        Fixture.reply = { _ in (403,suspended,0) }
        _ = try? await customer.probe("team/read",cloud:true)
        precondition(customer.signedIn && customer.message.contains("gesperrt"))
        Fixture.reply = { _ in (403,ok,0) }
        _ = try? await customer.probe()
        precondition(customer.signedIn)
        print("PASS: device confirmation and tenant policy retain the existing login, generic 403 does not revoke it")
        Fixture.reply = { _ in (401,ok,0.12) }
        let late = Task { try? await customer.probe() }
        try await Task.sleep(for:.milliseconds(45))
        try customer.rotate(grant("b"))
        Fixture.reply = { req in
            precondition(req.url!.lastPathComponent == "me")
            precondition(req.value(forHTTPHeaderField:"Authorization") == "Bearer " + grant("b").token)
            return (200,ok,0)
        }
        let recovered = await late.value
        precondition(recovered?["ok"] == true && customer.signedIn)
        print("PASS: delayed pre-rotation rejection retries the current token without a second rotation")
        Fixture.reply = { req in req.url!.lastPathComponent == "refresh" ? (0,ok,0) : (401,ok,0) }
        _ = try? await customer.probe()
        let pending = customer.rememberedSession?.pending_request_id
        precondition(pending != nil && customer.signedIn)
        Fixture.reply = { req in
            if req.url!.lastPathComponent == "refresh" { return (200,device,0) }
            return req.value(forHTTPHeaderField:"Authorization") == "Bearer " + grant("b").token ? (200,ok,0) : (401,ok,0)
        }
        try customer.rotate(grant("a"))
        let rotated = try await customer.probe()
        precondition(rotated["ok"] == true && customer.rememberedSession?.refresh_token == grant("b").refresh_token)
        print("PASS: offline renewal preserves the pending request, successful refresh replaces the device grant")
        customer.cloudSelection = ["endpoint_id":"other","account_id":"u"]
        Fixture.reply = { _ in (401,ok,0) }
        _ = try? await customer.probe()
        precondition(!customer.signedIn && customer.rememberedSession == nil && customer.phone?.stops == 0)
        precondition(!customer.message.isEmpty && !customer.message.contains("gesperrt"))
        for (status,reason) in [(403,suspended),(403,required)] {
            customer.beginLogin(grant("a").token)
            customer.cloudSelection = ["endpoint_id":"ext","account_id":"u"]
            Fixture.reply = { _ in (status,reason,0) }
            _ = try? await customer.probe()
            precondition(!customer.signedIn && customer.message.contains(reason == suspended ? "gesperrt" : "Microsoft"))
        }
        precondition(customer.phone?.stops == 2 && Account.launches == before)
        print("PASS: definitive session rejection clears only this login, preserves another phone, and explains suspension only with a signal")
    }
}
'''.replace('REMEMBER','false' if ios else 'true')
swift = work / 'MicrosoftAccountFixture.swift'
swift.write_text(tests)
output = work / 'MicrosoftAccountFixture'
subprocess.run(['swiftc','-parse-as-library','-module-cache-path',str(work/'module-cache'),
                str(source / 'SIPAccount.swift'),str(swift),'-o',str(output)],check=True)
subprocess.run([str(output)],check=True)
