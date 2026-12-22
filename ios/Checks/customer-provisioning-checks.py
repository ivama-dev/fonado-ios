"""Compile actual account decoding code without SwiftUI macro/plugin execution."""
from pathlib import Path
import subprocess, os
root=Path(__file__).resolve().parents[1]
source=(root/'FonadoAI/CustomerAccount.swift').read_text()
configuration=source[source.index('private struct CustomerConfiguration:'):source.index('struct CloudMembership:')]
memberships=source[source.index('struct CloudMembership:'):source.index('@MainActor\nfinal class CustomerAccount:')]

# Run the real sign-out logic without a keychain, network or SIP account.
def fragment(start, end):
    a=source.index(start)
    return source[a:source.index(end,a)]

fixture=r'''
@MainActor private final class LogoutFixture {
    final class Phone {
        var busy = false, didForget = false, fail = false
        func forgetAccount() throws {
            didForget = true
            if fail { throw URLError(.cannotWriteToFile) }
        }
    }
    struct Binding { let device_id: String }
    var rememberedSession: Binding?
    var phone: Phone? = Phone()
    var deviceID = UUID().uuidString.lowercased(), token = "fixture"
    var signedIn = true, accountDeletionPending = false, busy = false, offline = false
    var requests = 0, message = ""
    var deviceResult: String?
    func clearSession() { signedIn = false }
    func request(_ path: String, body: [String:String]) async throws -> [String:String] {
        precondition(phone?.didForget == true && signedIn)
        precondition(path == "logout" && body == ["device_id":deviceID])
        requests += 1
        if offline { throw URLError(.notConnectedToInternet) }
        var reply = ["status":"signed_out"]
        reply["device"] = deviceResult
        return reply
    }
''' + fragment('    private func perform(', '    private func performEmailLogin(') + fragment('    func signOut() async {', '\n    }') + r'''
    }
    static func check() async {
        let c = LogoutFixture()
        c.phone?.busy = true
        await c.signOut()
        precondition(c.signedIn && c.phone?.didForget == false && c.requests == 0)
        c.phone?.busy = false
        await c.signOut()
        await c.signOut()
        precondition(!c.signedIn && c.requests == 1 && c.message.isEmpty)
        for (result, hint) in [("removed", ""), ("unverified", "Kundenbereich"), ("pending", "nach Ende des laufenden Gesprächs")] {
            let client = LogoutFixture()
            client.deviceResult = result
            await client.signOut()
            precondition(!client.signedIn && client.requests == 1)
            precondition(hint.isEmpty ? client.message.isEmpty : client.message.contains(hint))
        }
        let offline = LogoutFixture()
        offline.offline = true
        await offline.signOut()
        precondition(!offline.signedIn && offline.message.contains("nicht bestätigt") && offline.requests == 1)
        let mismatch = LogoutFixture()
        mismatch.rememberedSession = Binding(device_id: UUID().uuidString)
        await mismatch.signOut()
        precondition(!mismatch.signedIn && mismatch.requests == 0 && !mismatch.message.isEmpty)
        let missing = LogoutFixture()
        missing.deviceID = ""
        await missing.signOut()
        precondition(missing.requests == 0 && !missing.signedIn)
        let partial = LogoutFixture()
        partial.phone?.fail = true
        partial.deviceResult = "pending"
        partial.rememberedSession = Binding(device_id: partial.deviceID)
        await partial.signOut()
        precondition(!partial.signedIn && partial.requests == 1)
        precondition(partial.message.contains("Gesprächs") && partial.message.contains("lokalen Telefoniedaten"))
        print("PASS: logout device results removed, missing, unverified and pending, including simultaneous local cleanup failure")
        print("PASS: logout stops local SIP first, targets only the current installation, protects calls and reports incomplete cleanup")
    }
}
'''

# Exercise the iOS callback, HTTP error mapping and retry path on the Mac.
# Keep the selected endpoint in memory and inject responses instead of using URLSession.
fixture+=r'''
private enum FavoriteError: Error { case serverConflict }
private enum LDAPAddressBookError: Error { case unavailable, rateLimited }
private enum TeamDirectoryError: Error { case invalidResponse }
@MainActor private final class SetupFixture {
    final class PhoneStore {
        var busy = false, connectionRestarting = false, doNotDisturb = false, cloudAutomaticRegistration = true
        var account = SIPAccount(), hasSavedPassword = false, enabled = false
        func enableCloudPush(tenantID: String, deviceID: String, endpointID: String) throws { enabled = true }
        func saveAndRegister(_ a: SIPAccount, password: String, turnPassword: String) throws {
            account = a; hasSavedPassword = true
        }
        func unregister() throws {}
    }
    final class Session {
        var status = 409, count = 0
        var data = Data(#"{"error":"limit","code":"device_limit_reached"}"#.utf8)
        func data(for request: URLRequest, delegate: URLSessionTaskDelegate?) async throws -> (Data, URLResponse) {
            count += 1
            precondition(request.httpMethod == "POST" && request.value(forHTTPHeaderField:"Authorization") == "Bearer fixture")
            let url = request.url!
            if url.path.hasSuffix("/push/device") {
                return (Data(#"{"status":"registered","enabled":true}"#.utf8), HTTPURLResponse(url:url,statusCode:200,httpVersion:nil,headerFields:nil)!)
            }
            precondition(url.path.hasSuffix("/device-configuration"))
            return (data, HTTPURLResponse(url:url,statusCode:status,httpVersion:nil,headerFields:nil)!)
        }
    }
    let endpoint = URL(string:"https://example.invalid/")!, session = Session()
    var signedIn = true, accountLoaded = false, accountDeletionPending = false, cloudEnrollmentInFlight = false
    var token = "fixture", accountID = "owner", deviceID = "iphone-a", loginGeneration = UUID()
    var phone: PhoneStore? = PhoneStore(), rememberedSession: String?, pushToken: Data? = Data([1,2])
    var deviceLimitTenantID: String?, configuringTenantID: String?, teamTenantChoice: String?
    var cloudMemberships: [CloudMembership] = [], cloudSelection: [String:String]?
    var pushStatus = "checking", message = "", cloudMessage = "", cloudSelectionKey = "fixture"
    var deferredCloudSetup = false
    func clearSession() { signedIn = false }
    func renewDevice() async throws { preconditionFailure("Unexpected renewal") }
    func saveSelection(_ value: [String:String], forKey: String) { cloudSelection = value }
    func updateHistoryContext() {}
    func updateTeamContext() {}
    func updateAddressBookContext() {}
''' + fragment('    private func expireLogin(', '    private func renewDevice(') + fragment('    private struct Failure: Decodable', '    private func perform(') + \
    fragment('    private func enrollDeviceIfReady()', '    private func removeCloudPush()').replace('#if os(macOS)', '#if false') + \
    fragment('    var activeCloudMembership:', '    func selectTeamTenant') + \
    fragment('    func isCloudConfigured(', '    private func synchronizeCloud()') + \
    fragment('    private func configureCloud(', '    private func clearSession()').replace('UserDefaults.standard.set(', 'saveSelection(') + r'''
    static func check(_ member: CloudMembership, ready: Data) async throws {
        let c = SetupFixture()
        await c.enrollDeviceIfReady()
        c.accountLoaded = true
        await c.enrollDeviceIfReady()
        precondition(c.pushStatus == "checking" && c.session.count == 0)
        c.cloudMemberships = [member]
        do { try await c.configureCloud(member, phone: c.phone!); preconditionFailure("Device limit ignored") }
        catch { precondition(c.deviceLimitTenantID == member.id && error.localizedDescription.contains("Gerätelimit")) }
        await c.enrollDeviceIfReady()
        precondition(c.deviceLimitTenantID == member.id && c.session.count == 1)
        c.session.status = 200
        c.session.data = ready
        try await c.configureCloud(member, phone:c.phone!)
        precondition(c.deviceLimitTenantID == nil && c.phone?.enabled == true && c.pushStatus.contains("angemeldet"))
        let other = SetupFixture()
        other.cloudMemberships = [member]
        other.session.data = Data(#"{"error":"conflict","code":"other"}"#.utf8)
        do { try await other.configureCloud(member, phone:other.phone!); preconditionFailure("Conflict ignored") }
        catch { precondition(other.deviceLimitTenantID == nil) }
        print("PASS: early PushKit callback stays neutral, only device_limit_reached selects the affected company, retry provisions and enrolls")
    }
}
'''
checks=r'''
@main struct ProvisioningChecks {
 static func main() async throws {
  await LogoutFixture.check()
  let base: [String: Any] = ["server":"pbx.example.test", "domain":"pbx.example.test", "username":"phone1", "authentication_name":"phone1", "password":"fixture-only", "port":5061, "transport":"TLS", "stun_server":"", "turn_server":"", "turn_username":"", "turn_password":"", "turn_transport":"TCP", "stun_port":3478, "turn_port":443, "ice_enabled":false, "turn_enabled":false, "force_turn":false]
  func decode(_ fields: [String: Any]) throws -> SIPAccount {
   let payload=try JSONSerialization.data(withJSONObject:["revision":1,"configuration":fields])
   return try JSONDecoder().decode(CustomerConfiguration.self,from:payload).configuration.account()
  }
  precondition(try decode(base).mediaEncryption == .none)
  let secure=base.merging(["media_encryption":"SRTP","media_encryption_mandatory":true]){_,v in v}
  precondition(try decode(secure).mediaEncryption == .srtp)
  for invalid: [String:Any] in [["media_encryption":"RTP","media_encryption_mandatory":true],["media_encryption_mandatory":true],["media_encryption":"unexpected"]] {
   do { _ = try decode(base.merging(invalid){_,v in v}); fatalError("Invalid encryption downgrade accepted") } catch {}
  }
  let cloud=Data(#"{"tenants":[{"id":"test-company","name":"Testfirma","role":"member","extension":"101","trial":{"expires_at":1793000000,"expired":false,"telephony_status":"awaiting_pbx"}}]}"#.utf8)
  let result=try JSONDecoder().decode(CloudSummary.self,from:cloud)
  precondition(result.tenants[0].number == "101" && result.tenants[0].trial.telephony_status == "awaiting_pbx")
  let cloudFields: [String:Any] = ["status":"ready","tenant_id":"test-company","device_id":"iphone-a","schema_version":1,"backend":"asterisk","revision":4,"configuration":secure]
  func cloudReply(_ fields: [String:Any], tenant: String = "test-company", device: String = "iphone-a") throws -> CustomerConfiguration.Configuration? {
   let reply=try JSONDecoder().decode(CloudDeviceConfiguration.self,from:JSONSerialization.data(withJSONObject:fields))
   return try reply.validated(tenantID:tenant,deviceID:device)
  }
  let accepted=try cloudReply(cloudFields); precondition(accepted != nil)
  let pending=try cloudReply(["status":"provisioning","tenant_id":"test-company","device_id":"iphone-a"]); precondition(pending == nil)
  for invalid: [String:Any] in [["tenant_id":"other"],["device_id":"other"],["backend":"other"],["schema_version":2],["status":"unexpected"],["configuration":base],["configuration":secure.merging(["transport":"UDP"]){_,v in v}]] {
   do { _ = try cloudReply(cloudFields.merging(invalid){_,v in v}); fatalError("Unsafe cloud configuration accepted") } catch {}
  }
  func membership(_ id: String, number: String? = "500", expired: Bool = false, ready: Bool = true) throws -> CloudMembership {
   var fields: [String:Any] = ["id":id,"name":id,"role":"member","trial":["expired":expired,"telephony_status":ready ? "internal_ready" : "awaiting_pbx"]]
   if let number { fields["extension"] = number }
   return try JSONDecoder().decode(CloudMembership.self,from:JSONSerialization.data(withJSONObject:fields))
  }
  let first = try membership("company-a"), second = try membership("company-b",number:"100")
  let selected = ["account_id":"user-a","tenant_id":"company-a","endpoint_id":"phone500","extension":"500"]
  func decision(_ teams:[CloudMembership], selection:[String:String]? = nil, owner:String = "user-a", endpoint:String = "phone500", credentials:Bool = true) -> CloudSetupDecision {
   CloudAutoSetup.decision(teams,accountID:owner,selection:selection,endpoint:endpoint,hasCredentials:credentials)
  }
  precondition(decision([first]) == .configure("company-a"))
  precondition(decision([first],selection:selected) == .keep("company-a"))
  precondition(decision([first,second]) == .chooseCompany)
  precondition(decision([first,second],selection:selected) == .keep("company-a"))
  precondition(decision([first,second],selection:selected,owner:"user-b") == .chooseCompany)
  precondition(decision([first],selection:selected,owner:"user-b") == .configure("company-a"))
  precondition(decision([first],selection:selected,endpoint:"old-phone") == .configure("company-a"))
  precondition(decision([first],selection:selected,credentials:false) == .configure("company-a"))
  var legacySelection=selected;legacySelection.removeValue(forKey:"extension")
  precondition(decision([first],selection:legacySelection) == .configure("company-a"))
  let reassigned = try membership("company-a",number:"510")
  precondition(decision([reassigned],selection:selected) == .configure("company-a"))
  for blocked in [try membership("company-a",expired:true),try membership("company-a",number:nil),try membership("company-a",ready:false)] {
   precondition(decision([blocked],selection:selected) == .waiting)
  }
  let ready = try JSONSerialization.data(withJSONObject:cloudFields.merging(["tenant_id":first.id]){_,v in v})
  try await SetupFixture.check(first, ready: ready)
  precondition(decision([]) == .waiting)
  precondition(decision([first],owner:"") == .waiting)
  print("PASS: automatic single-company setup, explicit multi-company selection, identity binding, unchanged-profile reuse, trial guards and TLS/SRTP")
 }
}
'''
# throwing expressions cannot be evaluated by precondition's nonthrowing autoclosure.
checks=checks.replace('precondition(try decode(base).mediaEncryption == .none)','let legacy = try decode(base); precondition(legacy.mediaEncryption == .none)')
checks=checks.replace('precondition(try decode(secure).mediaEncryption == .srtp)','let cloudAccount = try decode(secure); precondition(cloudAccount.mediaEncryption == .srtp)')
build=Path(os.environ.get('FONADO_CHECK_BUILD_DIR',root/'build/checks'));build.mkdir(parents=True,exist_ok=True)
file=build/'CustomerProvisioningChecks.swift';file.write_text('import Foundation\n'+configuration+memberships+fixture+checks)
subprocess.run(['swiftc','-parse-as-library','-module-cache-path',str(build/'module-cache'),str(root/'FonadoAI/SIPAccount.swift'),str(root/'FonadoAI/MicrosoftSignIn.swift'),str(file),'-o',str(build/'CustomerProvisioningChecks')],check=True)
subprocess.run([str(build/'CustomerProvisioningChecks')],check=True)
