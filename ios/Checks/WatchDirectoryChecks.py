"""Run the iPhone's directory code with synthetic sessions and an in-memory service."""
import subprocess
import tempfile
from pathlib import Path

source = Path(__file__).resolve().parents[1] / 'FonadoAI'

def fragment(file, start, end):
    text = (source / file).read_text()
    pos = text.index(start)
    return text[pos:text.index(end, pos)]

lookup = fragment('CustomerAccount.swift', '    private func fetchAddressBookContact(', '    func setPresenceForeground(')
lookup = lookup.replace('#if os(iOS)', '#if WATCH_TEST')
lookup = lookup.replace('UserDefaults.standard.bool(forKey: WatchCallNotifications.enabledKey)', 'watchEnabled')
tests = 'import Foundation\n' + fragment('CallSession.swift', 'struct Contact:', 'enum CallPhase:') + fragment(
    'LDAPAddressBook.swift', 'struct LDAPContact:', 'struct LDAPSearchResult:') + 'enum SIPConnectedLine {\n' + fragment(
    'SIPCore.swift', '    static func validNumber(', '    static func parse(') + r'''
}
@main @MainActor final class Fixture {
    struct Session {
        var user_id = "user", device_id = "device", token = "session", expires_at = Int.max
    }
    final class Phone {
        var account = (username:"ext", other:false)
        var hasSavedPassword = true, cloudPushActive = true
        var cloudPushBinding: [String:String]? = ["tenant_id":"org", "device_id":"device", "endpoint_id":"ext"]
    }
    struct Context: Equatable { var accountID = "user", tenantID = "org" }
    struct Book { var context: Context? }
    struct Tenant { var id = "org" }
    var phone: Phone? = Phone(), rememberedSession: Session? = Session()
    var cloudSelection: [String:String]? = ["tenant_id":"org", "account_id":"user", "endpoint_id":"ext"]
    var addressBook = Book(), addressBookResolvesIncoming = false
    var activeCloudMembership: Tenant?, addressBookTenant: Tenant?, historyMemberships: Set<String>?
    var token = "session", accountID = "", deviceID = "device", loginGeneration = UUID()
    var watchEnabled = true, signedIn = true, accountDeletionPending = false, accountLoaded = false, busy = false
    var configuringTenantID: String?, requests = [String](), during: (Fixture,Int)->Void = {_,_ in}
    var flags: [String:Any] = ["tenant_id":"org","enabled":true,"configured":true,"resolve_incoming":true]
    var returnedTenant = "org", organization = "Acme", person = ""
    var mustBePassive = true
    func requestData<T: Decodable>(_ path: String, bodyData: Data, cloud: Bool, passive: Bool) async throws -> T {
        let body = try JSONDecoder().decode([String:String].self, from: bodyData)
        precondition(cloud && body["tenant_id"] == "org" && passive == mustBePassive)
        requests.append(path)
        await Task.yield()
        during(self, requests.count)
        var payload = flags
        if path == "addressbook/status" {
            precondition(body.count == 1)
        } else {
            precondition(path == "addressbook/lookup" && body["number"] == "+43123456")
            payload = ["tenant_id":returnedTenant, "contact":["id":"test","name":person,"company":organization,"email":"","phones":[]] as [String:Any]]
        }
        return try JSONDecoder().decode(T.self, from: JSONSerialization.data(withJSONObject:payload))
    }
    func loaded() {
        accountLoaded = true; accountID = "user"; addressBook.context = Context()
        addressBookResolvesIncoming = true; activeCloudMembership = Tenant(); addressBookTenant = Tenant()
    }
''' + lookup + r'''
    func check(_ count: Int, _ name: String? = nil, number: String = "+43123456", line: Int = #line) async {
        let found = await lookupAddressBook(number)
        precondition(found?.name == name && requests.count == count, "line \(line) expected \(count) \(String(describing:name)), got \(requests) \(String(describing:found?.name))")
    }
    static func main() async {
        let valid = Fixture()
        await valid.check(2, "Acme")
        precondition(valid.addressBook.context == nil && valid.requests == ["addressbook/status","addressbook/lookup"])
        await Fixture().check(0, number:"anonymous")
        await Fixture().check(0, number:"501")
        await Fixture().check(0, number:"+123456789012345678901")
        for key in ["enabled","configured","resolve_incoming","tenant_id"] {
            let item = Fixture()
            if key == "tenant_id" { item.flags[key] = "other" } else { item.flags[key] = false }
            await item.check(1)
        }
        let invalid = Fixture(); invalid.returnedTenant = "other"; await invalid.check(2)
        let empty = Fixture(); empty.organization = " "; await empty.check(2)
        print("PASS: no number before opt-in and all three company permissions, matching tenant, organization-only names")
        let mutations: [(Fixture)->Void] = [
            {$0.watchEnabled = false}, {$0.signedIn = false}, {$0.accountDeletionPending = true},
            {$0.phone?.cloudPushActive = false}, {$0.phone?.hasSavedPassword = false}, {$0.phone?.account.username = "other"},
            {$0.rememberedSession = nil}, {$0.rememberedSession?.expires_at = 0}, {$0.rememberedSession?.user_id = "other"},
            {$0.rememberedSession?.device_id = "other"}, {$0.phone?.cloudPushBinding?["tenant_id"] = "other"},
            {$0.phone?.cloudPushBinding?["device_id"] = "other"}, {$0.phone?.cloudPushBinding?["endpoint_id"] = "other"},
            {$0.cloudSelection?["tenant_id"] = "other"}, {$0.cloudSelection?["account_id"] = "other"},
            {$0.accountID = "other"}, {$0.token = "other"}, {$0.configuringTenantID = "other"}
        ]
        for change in mutations { let item = Fixture(); change(item); await item.check(0) }
        for change in mutations + [{ $0.loginGeneration = UUID() }, {$0.loaded(); $0.addressBookResolvesIncoming = false},
                                    {$0.loaded(); $0.activeCloudMembership?.id = "other"}] {
            for stage in [1,2] {
                let item = Fixture(); item.during = { if $1 == stage { change($0) } }
                await item.check(stage)
            }
        }
        print("PASS: reject stale credentials, company/device/endpoint switches, logout, disabled Watch and revoked permissions after either reply")
        let concurrent = Fixture(); concurrent.during = { if $1 == 1 { $0.loaded() } }; await concurrent.check(2, "Acme")
        let normal = Fixture(); normal.loaded(); normal.mustBePassive = false; normal.watchEnabled = false
        await normal.check(1, "Acme")
        let disabled = Fixture(); disabled.loaded(); disabled.addressBookResolvesIncoming = false
        await disabled.check(0)
        let names = Fixture(); names.person = "Acme, Alice"; await names.check(2, "Alice")
        print("PASS: concurrent company loading and existing normal directory path remain scoped")
    }
}
'''
with tempfile.TemporaryDirectory(prefix='watch-directory-') as folder:
    file = Path(folder) / 'Fixture.swift'
    file.write_text(tests)
    binary = Path(folder) / 'check'
    subprocess.run(['swiftc','-parse-as-library','-D','WATCH_TEST','-module-cache-path',str(Path(folder)/'modules'),str(file),'-o',str(binary)],check=True)
    subprocess.run([str(binary)],check=True)
