import Foundation

@main
struct CallTeamStaffingChecks {
    static let editor = TeamContext(tenantID: "tenant", accountID: "office", sessionID: UUID())
    static let data = """
    {
      "schema_version":1,"tenant_id":"tenant","user_id":"office","self_user_id":"office","revision":11,
      "company":{"routing_enabled":true},"schedules":[],"standalone_devices":[],"personal_devices":[],
      "settings":{"work_mode":"custom","mode_devices":{}},
      "effective":{"eligible":true,"reason_text":"Verfügbar"},
      "call_teams":[
        {
          "id":"a","name":"Zentrale","extension":"200","allow_self_pause":true,"strategy":"sequential",
          "enabled":true,"can_edit_staffing":true,"revision":58,"fallback_label":"Mailbox von A",
          "staffing_note":"Anzeige für die Hauptnummer",
          "members":[
            {"target_type":"user","target_id":"z","display_name":"Z","enabled":true,"can_assign":true,
             "assigned":true,"revision":21,"effective":{"eligible":true,"reason_text":"Verfügbar"}},
            {"target_type":"user","target_id":"a","display_name":"A","enabled":true,"can_assign":true,
             "assigned":false,"revision":22,"effective":{"eligible":false,"reason_text":"Nicht eingeteilt"},
             "eligible_if_assigned":true,"reason_if_assigned":"Verfügbar"},
            {"target_type":"user","target_id":"b","display_name":"B","enabled":true,"can_assign":true,
             "assigned":false,"revision":23,"effective":{"eligible":false,"reason_text":"Nicht eingeteilt"},
             "eligible_if_assigned":false,"reason_if_assigned":"Nicht stören"},
            {"target_type":"user","target_id":"c","display_name":"C","enabled":true,"can_assign":true,
             "assigned":true,"revision":24,"temporary_pause_until":20000,
             "effective":{"eligible":false,"reason_text":"Pausiert"}},
            {"target_type":"user","target_id":"former","display_name":"Ehemalig","enabled":false,
             "can_assign":false,"assigned":true,"revision":2,"effective":{"eligible":false,"reason_text":"Entfernt"}},
            {"target_type":"standalone_device","target_id":"a","display_name":"Empfang","enabled":true,
             "can_assign":false,"assigned":true,"revision":3,"effective":{"eligible":true,"reason_text":"Verfügbar"}}
          ]
        },
        {"id":"off","name":"Geschlossen","extension":"201","allow_self_pause":true,
         "enabled":false,"can_edit_staffing":true,"revision":9,"members":[]},
        {"id":"old","name":"Support","extension":"202","allow_self_pause":true,"can_manage":true,
         "members":[{"target_type":"user","target_id":"office","revision":7,
            "effective":{"eligible":true,"reason_text":"Verfügbar"}}]}
      ]
    }
    """

    static func snapshot(_ data: String = data) throws -> AvailabilitySnapshot {
        try JSONDecoder().decode(AvailabilitySnapshot.self, from: Data(data.utf8))
    }

    static func main() async throws {
        let response = try snapshot()
        let team = response.callTeams[0]
        precondition(team.staffingNote == "Anzeige für die Hauptnummer")
        precondition(Set(response.visibleCallTeams.map(\.id)) == ["a", "old"])
        precondition(team.participant("office") == nil && team.participant("former") == nil)
        let people = team.visibleMembers(for: "office")
        precondition(people.map(\.name) == ["Z", "A", "B", "C", "Empfang"])
        precondition(people[4].id != people[1].id)
        precondition(people[3].status(in: nil, now: Date(timeIntervalSince1970: 19000)).hasPrefix("Pause bis "))
        let old = response.callTeams[2]
        precondition(old.staffingNote == nil && old.participant("office")?.revision == 7 && old.allowSelfPause)
        precondition(CallTeamDraft(team: old, context: editor) == nil)
        let revoked = try snapshot(data.replacingOccurrences(of: #""can_edit_staffing":true"#,
                                                             with: #""can_edit_staffing":false"#))
        precondition(revoked.visibleCallTeams.map(\.id) == ["old"])
        let restricted = revoked.callTeams[0]
        precondition(restricted.visibleMembers(for: "a").map(\.name) == ["A"])
        precondition(restricted.visibleMembers(for: "office").isEmpty)
        precondition(CallTeamDraft(team: restricted, context: editor) == nil)
        print("PASS: delegated non-member, membership-only scope, hidden targets, routing order and legacy self-pause")

        var draft = CallTeamDraft(team: team, context: editor)!
        precondition(!draft.hasChanges)
        draft.setAssigned(false, for: "z")
        draft.setAssigned(true, for: "a")
        draft.setAssigned(true, for: "b")
        draft.setAssigned(true, for: "former")
        precondition(draft.hasChanges && draft.selection.count == 4)
        precondition(people.filter { $0.isReachable(in: draft) }.map(\.name) == ["A", "Empfang"])
        precondition(people[0].status(in: draft) == "Nicht eingeteilt")
        precondition(people[1].status(in: draft) == "Erreichbar")
        precondition(people[2].status(in: draft) == "Nicht stören")
        draft.setAssigned(false, for: "a")
        precondition(!people[1].isReachable(in: draft) && people[4].isReachable(in: draft))
        precondition(draft.isCurrent(for: team, context: editor))
        precondition(!draft.isCurrent(for: team, context: TeamContext(tenantID: "tenant", accountID: "office", sessionID: UUID())))
        precondition(!draft.isCurrent(for: restricted, context: editor))
        for (old, new) in [(#""revision":58"#, #""revision":59"#), (#""revision":21"#, #""revision":22"#),
                           (#""can_assign":true"#, #""can_assign":false"#), (#""target_id":"z""#, #""target_id":"other""#)] {
            let other = try snapshot(data.replacingOccurrences(of: old, with: new))
            precondition(!draft.isCurrent(for: other.callTeams[0], context: editor))
        }
        let presence = try snapshot(data.replacingOccurrences(of: #""eligible":true"#, with: #""eligible":false"#))
        precondition(draft.isCurrent(for: presence.callTeams[0], context: editor))
        print("PASS: availability-aware preview, read-only independent devices and no silent rebase on conflicting revisions")

        for confirmed in [false, true] {
            let json = try JSONEncoder().encode(draft.request(confirmEmpty: confirmed))
            let body = try JSONSerialization.jsonObject(with: json) as! [String: Any]
            precondition(Set(body.keys) == ["tenant_id", "team_id", "expected_revision", "members", "confirm_empty"])
            precondition(body["tenant_id"] as? String == "tenant" && body["team_id"] as? String == "a")
            precondition(body["expected_revision"] as? Int == 58 && body["confirm_empty"] as? Bool == confirmed)
            let members = body["members"] as! [[String: Any]]
            precondition(members.compactMap { $0["target_id"] as? String } == ["a", "b", "c", "z"])
            precondition(members.compactMap { $0["expected_revision"] as? Int } == [22, 23, 24, 21])
            precondition(members.compactMap { $0["assigned"] as? Bool } == [false, true, true, false])
            precondition(members.allSatisfy { Set($0.keys) == ["target_id", "expected_revision", "assigned"] })
        }
        for invalid in [#"{"status":"confirmation_required"}"#, #"{"status":"unknown"}"#] {
            precondition((try? JSONDecoder().decode(CallTeamSaveResult.self, from: Data(invalid.utf8))) == nil)
        }
        print("PASS: complete revision-bound payload contains only editable people and rejects invalid confirmation responses")
        try await StaffingTransportFixture.check()
    }
}
