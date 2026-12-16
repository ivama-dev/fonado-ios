import Foundation
@main struct DeviceProfileChecks {
    static func main() throws {
        let standard=AvailabilitySnapshot.DeviceProfile.standard
        let data=try JSONEncoder().encode(standard)
        let fields=try JSONSerialization.jsonObject(with:data) as! [String:Any]
        precondition(fields["device_ids"] is NSNull)
        let decoded=try JSONDecoder().decode(AvailabilitySnapshot.DeviceProfile.self,from:data)
        precondition(decoded == standard)
        let json = #"{"schema_version":1,"device_profiles_version":1,"profiles_available":true,"tenant_id":"alpha","user_id":"owner","self_user_id":"owner","revision":7,"settings":{"presence":null,"work_mode":"custom","mode_devices":{},"schedule_id":null,"device_profiles":[{"id":"standard","name":"Standard","device_ids":null},{"id":"work","name":"Büro","device_ids":["mac"]}],"active_profile_id":"work"},"effective":{"eligible":true,"reason_text":"Verfügbar","next_available_at":null,"effective_devices":[],"presence":null},"call_teams":[],"personal_devices":[{"id":"mac","name":"Mac","user_id":"owner","enabled":true},{"id":"foreign","name":"Fremd","user_id":"other","enabled":true}],"standalone_devices":[],"schedules":[],"company":{"routing_enabled":false}}"#
        let valid=try JSONDecoder().decode(AvailabilitySnapshot.self,from:Data(json.utf8))
        precondition(valid.profilesValid && valid.settings.activeProfile.name == "Büro")
        for bad in [json.replacingOccurrences(of:"[\"mac\"]",with:"[\"foreign\"]"),json.replacingOccurrences(of:"\"active_profile_id\":\"work\"",with:"\"active_profile_id\":\"absent\"")] {
            let decoded=try JSONDecoder().decode(AvailabilitySnapshot.self,from:Data(bad.utf8))
            precondition(!decoded.profilesValid)
        }
        print("PASS: profile contract, explicit Standard null, selected profile and foreign-device/unknown-profile rejection")

        let payload = json.replacingOccurrences(of: #""standalone_devices":[]"#, with: """
        "standalone_devices":[
          {"id":"desk","name":"Empfang","extension":"220","enabled":true,"registered":true,"registration_current":true},
          {"id":"offline","name":"Lager","enabled":true,"registered":false,"technical_status":"unknown"},
          {"id":"disabled","name":"Flur","enabled":false,"registered":true,"registration_current":false},
          {"id":"expired","name":"Büro","enabled":true,"registered":true,"registration_current":false},
          {"id":"old","name":"Halle","enabled":true,"technical_status":"registered"},
          {"id":"old-offline","name":"Lift","enabled":true,"technical_status":"unregistered"},
          {"id":"unknown","name":"Pforte","extension":" ","enabled":true,"technical_status":"unknown"},
          {"id":"incomplete","name":"Werkstatt","registered":true}
        ]
        """)
        let team = try JSONDecoder().decode(AvailabilitySnapshot.self, from: Data(payload.utf8))
        let devices = team.standaloneDevices
        precondition(team.profilesValid && team.ownDevices.map(\.id) == ["mac"])
        precondition(devices[0].name == "Empfang" && devices[0].extensionLabel == "DW 220")
        precondition(devices[1].extensionLabel == "Keine DW" && devices[6].extensionLabel == "Keine DW")
        precondition(devices.map { $0.reachability(current: true).rawValue } == [
            "Erreichbar", "Nicht erreichbar", "Deaktiviert", "Status unbekannt",
            "Erreichbar", "Nicht erreichbar", "Status unbekannt", "Status unbekannt"
        ])
        precondition(devices[0].reachability(current: false) == .unknown)
        precondition(devices[2].reachability(current: false) == .disabled)
        for value in ["1", "012", "1234567", "220X", "١٢"] {
            let invalid = payload.replacingOccurrences(of: #""extension":"220""#, with: #""extension":"\#(value)""#)
            let decoded = try JSONDecoder().decode(AvailabilitySnapshot.self, from: Data(invalid.utf8))
            precondition(decoded.standaloneDevices[0].extensionLabel == "Keine DW")
        }
        let timed = payload.replacingOccurrences(of: #""schema_version":1"#, with: #""schema_version":1,"observed_at":1000"#)
        let old = try JSONDecoder().decode(AvailabilitySnapshot.self, from: Data(timed.utf8))
        precondition(old.deviceStatusWindow.end.timeIntervalSince1970 == 1020)
        precondition(team.deviceStatusWindow.duration == 20 && team.deviceStatusWindow.end > Date())
        print("PASS: standalone device extension validation, registration, disabled, stale, legacy, expiry and failed refresh states")
    }
}
