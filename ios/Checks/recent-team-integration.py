"""Exercise the real account, team and history selection paths with an isolated account."""
from pathlib import Path
import tempfile, subprocess
source = Path(__file__).resolve().parents[1] / 'FonadoAI'
account = (source / 'CustomerAccount.swift').read_text()
def extract(start, end):
    pos = account.index(start)
    return account[pos:account.index(end, pos)]
fixture = r'''
import Foundation
import CryptoKit
@MainActor final class CallManager {
    var recents: [RecentCall] = []
    var onHistoryRefresh: (() -> Void)?
    var onHistoryDelete: ((Set<UUID>) -> Void)?
    func setCloudHistoryContext(_ enabled: Bool) { recents = [] }
    func applyCloudHistory(_ entries: [RecentCall], status: String) { recents = entries }
    func setCloudHistoryStatus(_ status: String) {}
    func show(_ message: String) { preconditionFailure(message) }
}
@MainActor private final class Account {
    struct Member { let id: String; var number: String? }
    struct PhoneStore {
        var account = (username: "phone", other: false)
        var hasSavedPassword = true
    }
    var phone: PhoneStore? = PhoneStore()
    var signedIn = true, accountDeletionPending = false, accountID = "u"
    let teamSessionID = UUID()
    var teamContext: TeamContext?
    var teamDirectory = TeamDirectory()
    var historySync: CloudCallHistorySync?
    var historyMemberships: Set<String>? = ["a","b"]
    var cloudMemberships = [Member(id:"a", number:"500"),Member(id:"b",number:"500")]
    typealias CloudMembership = Member
    var cloudSelection = ["tenant_id":"a", "account_id":"u", "extension":"500", "endpoint_id":"phone"] as [String:String]?
    var loads = 0
    func refreshTeam() async {
        loads += 1
        await teamDirectory.refresh {
            TeamSnapshot(schemaVersion:1,tenantID:"a",tenantName:"Firma",revision:1,selfUserID:"u",
                         members:[TeamMember(id:"v",name:"Anna Test",email:"a@example.invalid",number:"530",
                         personalDeviceCount:2,personalDevices:[])])
        }
    }
''' + extract('    var activeCloudMembership:', '    func selectTeamTenant') + extract('    func isCloudConfigured(', '    private func synchronizeCloud()') + extract('    var recentTeamContext:', '    func refreshTeam()') + extract('    func updateHistoryContext()', '\n}').replace('UserDefaults.standard.dictionary(forKey: cloudSelectionKey) as? [String: String]', 'cloudSelection') + '\n}\n' + account[account.index('@MainActor\nprivate final class CloudCallHistorySync'):] + r'''
private extension CloudCallHistorySync {
    func run() async {
        polling?.cancel(); polling = nil
        await refresh()
    }
}
@main struct RecentCallIntegration {
    @MainActor static func main() async throws {
        let c = Account(), manager = CallManager()
        c.historySync = CloudCallHistorySync(manager: manager, cacheDirectory: URL(fileURLWithPath: CommandLine.arguments[1]), read: { tenant, _ in
            CloudHistoryPayload(schema_version:1,tenant_id:tenant,self_user_id:"u",revision:1,not_modified:false,
                collector_available:true,last_collected_at:1700000000,entries:[.init(id:UUID().uuidString,
                    number:"530",incoming:true,started_at:1700000000,duration_seconds:0,outcome:"missed")])
        }, delete:{_,_ in preconditionFailure() })
        let ctx = TeamContext(tenantID:"a",accountID:"u",sessionID:c.teamSessionID)
        c.teamContext = ctx; c.teamDirectory.setContext(ctx)
        precondition(c.recentTeamContext == nil)
        c.updateHistoryContext()
        await c.historySync?.run()
        let raw = manager.recents[0].contact
        func shown() -> String { c.teamDirectory.recentContact(raw, context:c.recentTeamContext).name }
        precondition(shown() == "530")
        await c.refreshRecentTeam()
        precondition(shown() == "Anna Test" && c.loads == 1 && manager.recents[0].contact == raw)
        await c.refreshRecentTeam()
        precondition(c.loads == 1)
        await c.refreshRecentTeam(force:true)
        precondition(c.loads == 2 && shown() == "Anna Test")
        c.cloudSelection?["endpoint_id"] = "other"
        precondition(shown() == "530")
        c.cloudSelection?["endpoint_id"] = "phone"
        c.accountDeletionPending = true
        precondition(shown() == "530")
        c.accountDeletionPending = false
        c.cloudSelection?["tenant_id"] = "b"
        precondition(shown() == "530")
        c.updateHistoryContext()
        c.cloudSelection?["tenant_id"] = "a"
        precondition(shown() == "530")
        c.updateHistoryContext()
        precondition(shown() == "Anna Test" && manager.recents.first?.id.uuidString == raw.id)
        c.signedIn = false
        c.updateHistoryContext()
        precondition(shown() == "530" && manager.recents.isEmpty)
        print("PASS: 500/530 scoped history and team integration, initial sync, delayed name, explicit reload, offline cache, endpoint and tenant changes, logout")
    }
}
'''
with tempfile.TemporaryDirectory() as work:
    harness = Path(work) / 'Recent.swift'
    harness.write_text(fixture)
    binary = Path(work) / 'run'
    subprocess.run(['swiftc','-parse-as-library','-module-cache-path',work+'/modules',source/'CallSession.swift',source/'TeamMember.swift',source/'TeamDirectory.swift',harness,'-o',binary],check=True)
    subprocess.run([binary,work+'/cache'],check=True,timeout=20)
