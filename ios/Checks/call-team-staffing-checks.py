"""Run the real Swift account transport against scripted in-memory responses."""
from pathlib import Path
import os
import subprocess

root = Path(__file__).resolve().parents[1]
src = (root / 'FonadoAI/CustomerAccount.swift').read_text()
build = Path(os.environ.get('FONADO_CHECK_BUILD_DIR', root / 'build/checks'))
build.mkdir(exist_ok=True, parents=True)


def fragment(start, end):
    pos = src.index(start)
    return src[pos:src.index(end, pos)]


fixture = r'''
import Foundation

private enum FavoriteError: Error { case serverConflict }
private enum LDAPAddressBookError: Error { case unavailable, rateLimited }

@MainActor final class StaffingTransportFixture {
    final class Session {
        var requests: [URLRequest] = []
        var responses: [(Int, String)] = []
        var beforeResponse: (() -> Void)?
        func data(for request: URLRequest, delegate: NoSignInRedirects) async throws -> (Data, URLResponse) {
            precondition(request.httpMethod == "POST")
            precondition(request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture")
            requests.append(request)
            let (code, payload) = responses.removeFirst()
            beforeResponse?()
            return (Data(payload.utf8), HTTPURLResponse(url: request.url!, statusCode: code,
                                                      httpVersion: nil, headerFields: nil)!)
        }
    }

    let endpoint = URL(string: "https://example.invalid/")!, session = Session()
    let token = "fixture", loginGeneration = UUID()
    var rememberedSession: String?
    var signedIn = true, message = ""
    func expireLogin(_ reason: MicrosoftAccess? = nil) throws -> Never { preconditionFailure("Unexpected sign-out") }
    var teamContext: TeamContext? = CallTeamStaffingChecks.editor
    var availability: AvailabilitySnapshot?
    var availabilityReadID = UUID()
    var availabilitySaving = false, availabilityMessage = ""
    var phone: Phone?
    struct Phone { func unregister() throws {} }
    func clearSession() { preconditionFailure("Unexpected sign-out") }
    func renewDevice() async throws { preconditionFailure("Unexpected renewal") }
    func applyPhoneAvailability(_ result: AvailabilitySnapshot) {}
''' + fragment('    private struct Failure: Decodable', '    private func perform(') + \
    fragment('    func refreshAvailability()', '    private func applyPhoneAvailability(') + \
    fragment('    func saveCallTeamStaffing(', '    func saveTeamName(') + r'''
    static func check() async throws {
        let user = StaffingTransportFixture()
        let data = CallTeamStaffingChecks.data
        let changed = data.replacingOccurrences(of: #""revision":21"#, with: #""revision":25"#)
        let revoked = data.replacingOccurrences(of: #""can_edit_staffing":true"#, with: #""can_edit_staffing":false"#)
        user.availability = try CallTeamStaffingChecks.snapshot()
        var draft = CallTeamDraft(team: user.availability!.callTeams[0], context: user.teamContext!)!
        draft.setAssigned(false, for: "z")
        user.session.responses = [(200, #"{"status":"confirmation_required","fallback_label":"Besetztzeichen"}"#),
                                  (200, #"{"status":"saved"}"#), (200, changed)]
        let warning = try await user.saveCallTeamStaffing(draft, confirmEmpty: false)
        precondition(warning == .confirmationRequired("Besetztzeichen") && user.session.requests.count == 1)
        let saved = try await user.saveCallTeamStaffing(draft, confirmEmpty: true)
        precondition(saved == .saved && user.session.responses.isEmpty && !user.availabilitySaving)
        precondition(user.session.requests.map { $0.url!.lastPathComponent } == ["staffing", "staffing", "read"])
        for (i, request) in user.session.requests.prefix(2).enumerated() {
            let fields = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
            precondition(fields["confirm_empty"] as? Bool == (i == 1))
        }
        do {
            _ = try await user.saveCallTeamStaffing(draft, confirmEmpty: true)
            preconditionFailure("stale draft accepted")
        } catch CallTeamWriteError.conflict {}
        precondition(user.session.requests.count == 3)
        for status in [409, 403] {
            user.availability = try CallTeamStaffingChecks.snapshot()
            user.session.responses = [(status, "{}"), (200, status == 409 ? changed : revoked)]
            do {
                _ = try await user.saveCallTeamStaffing(draft, confirmEmpty: false)
                preconditionFailure("failed save reported as successful")
            } catch CallTeamWriteError.conflict { precondition(status == 409) }
              catch CallTeamWriteError.accessChanged { precondition(status == 403) }
            precondition(!user.availabilitySaving && user.session.responses.isEmpty)
            precondition(user.session.requests.suffix(2).map { $0.url!.lastPathComponent } == ["staffing", "read"])
        }
        precondition(user.availability?.visibleCallTeams.map(\.id) == ["old"])
        user.session.responses = [(200, #"{"revision":8}"#), (200, revoked)]
        await user.pauseCallTeam(user.availability!.callTeams[2], until: nil)
        precondition(user.session.requests.suffix(2).map { $0.url!.lastPathComponent } == ["pause", "read"])
        let switched = TeamContext(tenantID: "different", accountID: draft.context.accountID,
                                   sessionID: draft.context.sessionID)
        for context in [switched, nil] {
            user.teamContext = context
            do {
                _ = try await user.saveCallTeamStaffing(draft, confirmEmpty: false)
                preconditionFailure("wrong context accepted")
            } catch is CancellationError {}
        }
        user.teamContext = draft.context
        user.availability = try CallTeamStaffingChecks.snapshot()
        user.session.responses = [(200, #"{"status":"saved"}"#)]
        user.session.beforeResponse = { [weak user] in
            user?.teamContext = switched
            user?.availability = nil
        }
        do {
            _ = try await user.saveCallTeamStaffing(draft, confirmEmpty: false)
            preconditionFailure("delayed reply applied to a different tenant")
        } catch is CancellationError {}
        precondition(user.teamContext == switched && user.availability == nil && !user.availabilitySaving)
        print("PASS: server confirmation, one write per attempt, stale revisions, tenant change, access revocation, reload and self-pause")
    }
}
'''

path = build / 'StaffingTransportFixture.swift'
path.write_text(fixture)
executable = build / 'CallTeamStaffingChecks'
subprocess.run(['swiftc', '-parse-as-library', '-module-cache-path', str(build / 'module-cache'),
                *(str(root / 'FonadoAI' / name) for name in
                  ['CallSession.swift', 'SIPAccount.swift', 'MicrosoftSignIn.swift', 'TeamMember.swift', 'CallTeamStaffing.swift']),
                str(root / 'Checks/CallTeamStaffingChecks.swift'), str(path), '-o', str(executable)], check=True)
subprocess.run([str(executable)], check=True)
