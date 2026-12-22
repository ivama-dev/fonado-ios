"""Exercise the actual account boundary, TeamSnapshot validator and card mapping without a server."""
from pathlib import Path
import tempfile
import subprocess

root = Path(__file__).resolve().parents[1]
src = root / 'FonadoAI'
account = (src / 'CustomerAccount.swift').read_text()
start = account.index('    private func readPhoneTeam(')
method = account[start:account.index('\n    #endif', start)]
fixture = r'''
import Foundation
enum MicrosoftAccess: Error { case suspended }
enum OdooExportError: Error { case denied }
@MainActor final class Account {
    struct Trial { var expired = false }
    struct Firm { var id: String; var trial = Trial() }
    var loginGeneration = UUID(), teamSessionID = UUID(), accountID = "self"
    var signedIn = true, accountDeletionPending = false, configuringTenantID: String?
    var activeCloudMembership: Firm? = Firm(id:"active")
    var whenReading: () -> Void = {}
    var tenant = "active", owner = "self", requests = 0, failure: Error?
    func requestData(_ path: String, bodyData: Data, cloud: Bool) async throws -> TeamSnapshot {
        let params = try JSONDecoder().decode([String:String].self, from: bodyData)
        precondition(cloud && path == "team/read" && params == ["tenant_id":"active"])
        requests += 1
        await Task.yield()
        whenReading()
        if let failure { throw failure }
        let rows = [("self","Eigene Person","500"),("alpha","Beispiel A","525"),("beta","Beispiel B","550")]
        let people = rows.map { TeamMember(id:$0.0, name:$0.1, email:"private@example.invalid",
            number:$0.2, personalDeviceCount:0, personalDevices:[], mobileNumber:"+12025550180") }
        return TeamSnapshot(schemaVersion:1, tenantID:tenant, tenantName:"Firma", revision:5, selfUserID:owner, members:people)
    }
''' + method + r'''
    func read() async throws -> [OdooProviderContact] {
        let result = try await readPhoneTeam(tenant:"active",user:"self")
        return OdooProviderContact.teamCards(result.members.map { ($0.id,$0.name,$0.number) },
            selfID: result.selfUserID, company: result.tenantName)
    }
}
@main struct Test {
    @MainActor static func main() async throws {
        let a = Account()
        let cards = try await a.read()
        precondition(cards.map(\.name) == ["Beispiel A","Beispiel B"])
        precondition(cards.flatMap(\.phones).map(\.value) == ["525","550"])
        precondition(cards.allSatisfy { $0.email.isEmpty && $0.company == "Firma" })
        print("PASS: active phone team to provider, 525 and 550, no own entry, email or mobile")
        for change in 0..<8 {
            let b = Account()
            b.whenReading = { [unowned b] in
                switch change {
                case 0: b.loginGeneration = UUID()
                case 1: b.teamSessionID = UUID()
                case 2: b.accountID = "changed"
                case 3: b.activeCloudMembership?.id = "foreign"
                case 4: b.signedIn = false
                case 5: b.accountDeletionPending = true
                case 6: b.configuringTenantID = "foreign"
                default: b.activeCloudMembership?.trial.expired = true
                }
            }
            do { _ = try await b.read(); fatalError("accepted stale response") }
            catch is CancellationError {}
            precondition(b.requests == 1)
        }
        print("PASS: in-flight response discarded after login, team, user, tenant, logout, deletion, switch or expiry")
        for change in 0..<4 {
            let b = Account()
            switch change {
            case 0: b.tenant = "other"
            case 1: b.owner = "other"
            case 2: b.failure = MicrosoftAccess.suspended
            default: b.failure = TeamDirectoryError.invalidResponse
            }
            do { _ = try await b.read(); fatalError("invalid scope accepted") }
            catch OdooExportError.denied {}
        }
        let c = Account()
        c.failure = URLError(.notConnectedToInternet)
        do { _ = try await c.read(); fatalError("offline response") }
        catch is URLError {}
        print("PASS: foreign responses, permission denial and transport error handled separately")
    }
}
'''
with tempfile.TemporaryDirectory() as work:
    f = Path(work)/'Test.swift'
    f.write_text(fixture)
    out = Path(work)/'Check'
    subprocess.run(['swiftc','-parse-as-library','-module-cache-path',Path(work)/'modules',
                    src/'CallSession.swift',src/'TeamMember.swift',root/'OdooContacts/OdooContactSnapshot.swift',
                    f,'-o',out],check=True)
    subprocess.run([out],check=True)
