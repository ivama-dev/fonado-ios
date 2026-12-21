import AVFoundation
import SwiftUI
import WatchKit

@main
struct FonadoWatchApp: App {
    // Set the notification delegate at launch, before the notification response.
    @StateObject private var calls = WristCalls.shared
    @Environment(\.scenePhase) private var scene

    init() { _ = WristCalls.shared }

    var body: some Scene {
        WindowGroup {
            WristView(calls: calls)
                .onChange(of: scene) { _, value in
                    if value == .active, !calls.busy { calls.check() }
                }
        }
    }
}

private struct WristView: View {
    @ObservedObject var calls: WristCalls
    private let lime = Color(red: 0.74, green: 0.86, blue: 0.24)

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 8) {
                    if calls.phase == .checking || calls.phase == .starting {
                        ProgressView().tint(lime)
                    } else {
                        Image(systemName: icon)
                            .font(.system(size: 26, weight: .semibold))
                            .foregroundStyle(lime)
                            .accessibilityHidden(true)
                    }
                    if !calls.caller.isEmpty {
                        Text(calls.caller).font(.headline).lineLimit(2).minimumScaleFactor(0.75)
                    }
                    if calls.permission == .denied && !calls.busy {
                        Text("Erlaube Fonado in den Watch-Einstellungen den Zugriff aufs Mikrofon.")
                            .font(.footnote)
                    } else {
                        Text(calls.muted ? "Stummgeschaltet" : calls.message)
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                    if calls.busy {
                        Button(role: .destructive) { calls.hangUp() } label: {
                            Label(calls.phase == .speaking ? "Auflegen" : "Abbrechen", systemImage: "phone.down.fill")
                        }
                    } else if calls.permission == .undetermined {
                        Button("Mikrofon erlauben") { Task { await calls.requestPermission() } }
                            .tint(lime).foregroundStyle(.black).buttonStyle(.borderedProminent)
                    } else if calls.phase == .ringing && calls.permission == .granted {
                        Button { calls.answer() } label: { Label("Annehmen", systemImage: "phone.fill") }
                            .tint(lime).foregroundStyle(.black).buttonStyle(.borderedProminent)
                    } else if calls.phase != .checking {
                        Button("Anruf prüfen") { calls.check() }
                    }
                }
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 3)
            }
            .navigationTitle("Fonado")
            .containerBackground(Color(red: 0.13, green: 0.15, blue: 0.10).gradient, for: .navigation)
        }
    }
    private var icon: String {
        if calls.permission == .denied { return "mic.slash" }
        switch calls.phase {
        case .speaking: return calls.muted ? "mic.slash.fill" : "waveform"
        case .ringing: return "phone.arrow.down.left.fill"
        case .stopped: return "phone.down"
        default: return "applewatch"
        }
    }
}
