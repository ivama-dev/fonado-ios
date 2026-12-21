import AVFoundation
import SwiftUI
import UserNotifications

struct WatchCallSettings: View {
    @EnvironmentObject private var phone: PhoneStore
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    @AppStorage(WatchCallNotifications.enabledKey) private var enabled = false
    @AppStorage(WristPhone.setting) private var wristAudio = false
    @State private var alertsAllowed: Bool?
    @State private var microphone = AVAudioApplication.shared.recordPermission
    @State private var busy = false
    @State private var testing = false
    @State private var errorMessage: String?

    var body: some View {
        Form {
            Section {
                Toggle(isOn: Binding(get: { enabled }, set: setEnabled)) {
                    Label("Eingehende Anrufe", systemImage: "phone.arrow.down.left")
                }
                .disabled(busy || phone.manager.call != nil)
                if alertsAllowed == false, let url = URL(string: UIApplication.openNotificationSettingsURLString) {
                    Button("Mitteilungen in iOS erlauben") { openURL(url) }
                }
                if let errorMessage {
                    Text(errorMessage).font(FonadoStyle.font(.footnote)).foregroundStyle(.secondary)
                }
            } header: { SettingsHeader("Anrufhinweise") } footer: {
                Text("Mit „Am iPhone annehmen“ sprichst du über dein iPhone oder Headset. Mit „Ablehnen“ beendest du das Klingeln.")
                    .font(FonadoStyle.font(.footnote)).foregroundStyle(FonadoStyle.secondaryInk)
            }
            if enabled {
                Section {
                    Toggle(isOn: $wristAudio) {
                        Label("Auf der Watch sprechen", systemImage: "applewatch")
                    }
                    .onChange(of: wristAudio) { _, value in
                        if value { WristPhone.shared.refreshCard() }
                        else { WristPhone.shared.disabled() }
                    }
                    .disabled(phone.manager.call != nil)
                } header: { SettingsHeader("Gesprächston · Beta") } footer: {
                    Text("Öffne Fonado einmal auf der gekoppelten Watch und erlaube dort das Mikrofon. Wähle bei einem Anruf auf der Uhr „Auf Watch annehmen“. Lass das iPhone in Reichweite. Bei Verbindungsverlust endet das Gespräch.")
                        .font(FonadoStyle.font(.footnote)).foregroundStyle(FonadoStyle.secondaryInk)
                }
            }
            if enabled && microphone != .granted {
                Section {
                    Button("Mikrofonzugriff erlauben") {
                        if microphone == .undetermined {
                            Task {
                                _ = await AVAudioApplication.requestRecordPermission()
                                microphone = AVAudioApplication.shared.recordPermission
                            }
                        } else if let url = URL(string: UIApplication.openSettingsURLString) {
                            openURL(url)
                        }
                    }
                } footer: {
                    Text("Ohne Mikrofonzugriff kannst du Anrufe auf der Watch nur ablehnen.")
                        .font(FonadoStyle.font(.footnote)).foregroundStyle(FonadoStyle.secondaryInk)
                }
            }
            Section {
                Text("Aktiviere auf dem iPhone in der Watch-App unter „Mitteilungen“ die Spiegelung für Fonado. Bei aktivierter Anruferkennung zeigt die Uhr auch Namen aus dem Firmenadressbuch, etwa aus Odoo.")
                    .font(FonadoStyle.font(.subheadline))
                if enabled && alertsAllowed == true {
                    Button { scheduleTest() } label: {
                        Label("Testmitteilung senden", systemImage: "bell")
                    }
                    .disabled(busy || testing)
                    if testing {
                        Text("Sperre jetzt dein iPhone. Die Testmitteilung folgt nach 10 Sekunden.")
                            .font(FonadoStyle.font(.subheadline))
                    }
                }
            } header: { SettingsHeader("Auf der Watch anzeigen") } footer: {
                Text("Trage die entsperrte Watch und sperre dein iPhone. Je nach Gerätestatus kann der Hinweis auch auf dem iPhone zusätzlich zum Anruf erscheinen.")
                    .font(FonadoStyle.font(.footnote)).foregroundStyle(FonadoStyle.secondaryInk)
            }
        }
        .listSectionSpacing(16)
        .scrollContentBackground(.hidden).background(FonadoStyle.background)
        .navigationTitle("Apple Watch").navigationBarTitleDisplayMode(.inline)
        .task(id: scenePhase) { if scenePhase == .active { await refreshPermissions() } }
        .task(id: testing) {
            guard testing else { return }
            try? await Task.sleep(for: .seconds(10))
            if !Task.isCancelled { testing = false }
        }
    }

    private func refreshPermissions() async {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        guard !Task.isCancelled else { return }
        alertsAllowed = settings.authorizationStatus == .notDetermined ? nil
            : settings.authorizationStatus == .authorized && settings.alertSetting == .enabled
        microphone = AVAudioApplication.shared.recordPermission
    }

    private func setEnabled(_ newValue: Bool) {
        errorMessage = nil
        guard newValue else {
            enabled = false
            testing = false
            phone.watchCallNotifications.disable()
            return
        }
        busy = true
        Task {
            defer { busy = false }
            do {
                _ = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert])
                await refreshPermissions()
                enabled = alertsAllowed == true
                WristPhone.shared.refreshCard()
            } catch {
                errorMessage = "Fonado konnte die Berechtigung für Mitteilungen nicht abfragen."
            }
        }
    }

    private func scheduleTest() {
        busy = true
        errorMessage = nil
        Task {
            defer { busy = false }
            do {
                try await WatchCallNotifications.scheduleTest()
                testing = true
            } catch {
                errorMessage = "Die Testmitteilung konnte nicht geplant werden."
                await refreshPermissions()
            }
        }
    }
}
