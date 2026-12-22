import SwiftUI

struct CallTeamsView: View {
    @EnvironmentObject private var customer: CustomerAccount

    enum Route: Hashable {
        case list
        case detail(TeamContext, String)
    }

    @ViewBuilder static func destination(_ route: Route, showAccount: @escaping () -> Void) -> some View {
        switch route {
        case .list: CallTeamsView()
        case .detail(let context, let teamID): CallTeamDetail(context: context, teamID: teamID, showAccount: showAccount)
        }
    }

    var body: some View {
        List {
            if let context = customer.teamContext {
                if customer.cloudMemberships.count > 1,
                   let firm = customer.cloudMemberships.first(where: { $0.id == context.tenantID }) {
                    Section {
                        Label(firm.name, systemImage: "building.2").font(FonadoStyle.font(.headline))
                    } footer: {
                        Text("Die Firma kannst du unter „Team“ wechseln.")
                    }
                }
                CallTeamRefreshNotice()
                if let snapshot = customer.availability {
                    if !snapshot.company.routingEnabled { RoutingNotice() }
                    let teams = snapshot.visibleCallTeams
                    if teams.isEmpty {
                        ContentUnavailableView("Keine Rufteams", systemImage: "person.2",
                            description: Text("Du gehörst zu keinem Rufteam und hast keine Berechtigung für die Besetzung."))
                            .listRowBackground(Color.clear)
                    } else {
                        section("Besetzung ändern", teams: teams.filter { $0.canEditStaffing == true }, context: context)
                        section("Meine Teilnahme", teams: teams.filter { $0.canEditStaffing != true }, context: context)
                    }
                } else if customer.availabilityMessage.isEmpty {
                    ProgressView("Rufteams laden …")
                }
            } else {
                Text("Wähle zuerst unter „Team“ deine Firma aus.")
            }
        }
        .listSectionSpacing(16)
        .scrollContentBackground(.hidden).background(FonadoStyle.background)
        .navigationTitle("Rufteams").navigationBarTitleDisplayMode(.large)
        .task(id: customer.teamContext) { await customer.refreshAvailability() }
        .refreshable { await customer.refreshAvailability() }
    }

    @ViewBuilder private func section(_ title: String, teams: [AvailabilitySnapshot.CallTeam], context: TeamContext) -> some View {
        if !teams.isEmpty {
            Section {
                ForEach(teams) { team in
                    NavigationLink(value: Route.detail(context, team.id)) {
                        Label {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(team.name).font(FonadoStyle.font(.headline))
                                Text("DW \(team.extension) · " + status(team, userID: context.accountID))
                                    .font(FonadoStyle.font(.footnote)).foregroundStyle(FonadoStyle.secondaryInk)
                            }
                        } icon: { Image(systemName: "person.2").foregroundStyle(FonadoStyle.accent) }
                    }
                }
            } header: { SettingsHeader(title) }
        }
    }

    private func status(_ team: AvailabilitySnapshot.CallTeam, userID: String) -> String {
        if team.canEditStaffing == true {
            let participants = team.visibleMembers(for: userID)
            let count = participants.filter { $0.isReachable(in: nil) }.count
            return "\(count) von \(participants.count) erreichbar"
        }
        return team.participant(userID)?.status(in: nil) ?? "Nicht eingeteilt"
    }
}

private struct RoutingNotice: View {
    var body: some View {
        Label("Die Anrufsteuerung ist noch inaktiv. Eure Administration kann sie im Kundenbereich aktivieren.",
              systemImage: "info.circle")
            .font(FonadoStyle.font(.footnote)).foregroundStyle(FonadoStyle.secondaryInk)
    }
}

private struct CallTeamRefreshNotice: View {
    @EnvironmentObject private var customer: CustomerAccount

    var body: some View {
        if !customer.availabilityMessage.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text(customer.availabilityMessage).foregroundStyle(.red)
                Button("Erneut laden") { Task { await customer.refreshAvailability() } }
                    .disabled(customer.availabilitySaving)
            }.font(FonadoStyle.font(.callout))
        }
    }
}

private struct CallTeamDetail: View {
    @EnvironmentObject private var customer: CustomerAccount
    @Environment(\.dismiss) private var dismiss
    let context: TeamContext
    let teamID: String
    let showAccount: () -> Void
    @State private var draft: CallTeamDraft?
    @State private var confirmDiscard = false
    @State private var confirmFallback: String?
    @State private var saving = false
    @State private var saved = false
    @State private var error: String?

    private var team: AvailabilitySnapshot.CallTeam? {
        guard customer.teamContext == context else { return nil }
        return customer.availability?.visibleCallTeams.first { $0.id == teamID }
    }

    private var conflict: Bool {
        guard let draft, !saving else { return false }
        guard let team else { return true }
        return !draft.isCurrent(for: team, context: context)
    }

    private var controlsDisabled: Bool {
        saving || customer.availabilitySaving || !customer.availabilityMessage.isEmpty || conflict
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                CallTeamRefreshNotice()
                if let team {
                    detail(team)
                } else if customer.availabilityMessage.isEmpty {
                    ContentUnavailableView("Rufteam nicht verfügbar", systemImage: "person.2.slash",
                        description: Text("Die Teilnahme oder deine Berechtigung hat sich geändert."))
                }
            }
            .padding(.horizontal, 20).padding(.bottom, 24)
            .frame(maxWidth: 640, alignment: .leading).frame(maxWidth: .infinity)
        }
        .background(FonadoStyle.background)
        .navigationTitle(team?.name ?? "Rufteam").navigationBarTitleDisplayMode(.large)
        .navigationBarBackButtonHidden(draft != nil || saving)
        .interactiveDismissDisabled(draft != nil || saving)
        .toolbar {
            if draft != nil && !saving {
                ToolbarItem(placement: .topBarLeading) {
                    Button { confirmDiscard = true } label: { Label("Rufteams", systemImage: "chevron.left") }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Verwerfen") { resetDraft() }
                }
            } else if !saving {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Konto", action: showAccount)
                }
            }
        }
        .alert("Besetzung prüfen", isPresented: Binding(get: { error != nil }, set: {
            if !$0 { error = nil }
        }), presenting: error) { _ in
            Button("OK", role: .cancel) {}
        } message: { message in
            Text(message)
        }
        .alert("Ungespeicherte Einteilung verwerfen?", isPresented: $confirmDiscard) {
            Button("Weiter bearbeiten", role: .cancel) {}
            Button("Änderungen verwerfen", role: .destructive) { resetDraft(); dismiss() }
        }
        .alert("Niemand erreichbar", isPresented: Binding(get: { confirmFallback != nil }, set: {
            if !$0 { confirmFallback = nil }
        }), presenting: confirmFallback) { _ in
            Button("Zurück zur Auswahl", role: .cancel) {}
            Button("Trotzdem speichern", role: .destructive) { save(confirmEmpty: true) }
        } message: { fallback in
            Text("Kein Ziel ist erreichbar. Für neue Anrufe gilt dann das Ausweichziel „\(fallback)“. Möchtest du die Besetzung trotzdem speichern?")
        }
        .onChange(of: conflict) { _, changed in
            guard changed else { return }
            resetDraft()
            error = CustomerAccount.CallTeamWriteError.conflict.localizedDescription
        }
        .refreshable { if !saving { await customer.refreshAvailability() } }
    }

    @ViewBuilder private func detail(_ team: AvailabilitySnapshot.CallTeam) -> some View {
        let userID = context.accountID
        let people = team.visibleMembers(for: userID)
        let editor = draft ?? CallTeamDraft(team: team, context: context)
        let canEdit = team.canEditStaffing == true
        let routing = customer.availability?.company.routingEnabled == true
        VStack(alignment: .leading, spacing: 4) {
            if customer.cloudMemberships.count > 1,
               let firm = customer.cloudMemberships.first(where: { $0.id == context.tenantID }) {
                Text(firm.name).font(FonadoStyle.font(.headline))
            }
            Text(team.description).font(FonadoStyle.font(.subheadline)).foregroundStyle(FonadoStyle.secondaryInk)
        }
        if !routing { RoutingNotice() }
        if canEdit {
            preview(team, people: people, routing: routing)
            if let note = team.staffingNote, !note.isEmpty {
                Text(note).font(FonadoStyle.font(.footnote)).foregroundStyle(FonadoStyle.secondaryInk)
            }
        }
        VStack(spacing: 6) {
            HStack {
                Text(canEdit ? "Teilnehmer" : "Meine Teilnahme")
                Spacer()
                if canEdit {
                    let assigned = people.filter { $0.isAssigned(in: draft) }.count
                    Text("\(assigned) von \(people.count) eingeteilt")
                }
            }
            .font(FonadoStyle.font(.footnote, weight: .semibold)).foregroundStyle(FonadoStyle.secondaryInk)
            .padding(.horizontal, 8)
            VStack(spacing: 0) {
                ForEach(people) { member in
                    if member.id != people.first?.id { Divider() }
                    if canEdit, member.targetType == "user", member.canAssign == true,
                       let editor, let assigned = editor.selection[member.targetID] {
                        Toggle(isOn: Binding(get: { assigned }, set: { value in
                            var changes = draft ?? editor
                            changes.setAssigned(value, for: member.targetID)
                            draft = changes.hasChanges ? changes : nil
                            saved = false
                            error = nil
                        })) { participant(member) }
                        .tint(FonadoStyle.green).disabled(controlsDisabled)
                    } else {
                        participant(member)
                    }
                }
                if people.isEmpty {
                    Text("Für dieses Rufteam wurden noch keine Klingelziele freigegeben.")
                        .font(FonadoStyle.font(.callout)).padding(.vertical, 16)
                }
            }
            .padding(.horizontal, 16)
            .background(FonadoStyle.surface, in: RoundedRectangle(cornerRadius: 16))
        }
        if let me = team.participant(userID) {
            if team.allowSelfPause {
                let paused = (me.temporaryPauseUntil ?? 0) > Date().timeIntervalSince1970
                Button {
                    saved = false
                    error = nil
                    Task {
                        guard customer.teamContext == context else { return }
                        await customer.pauseCallTeam(team, until: paused ? nil : Date().addingTimeInterval(3600))
                    }
                } label: {
                    Label(paused ? "Meine Pause beenden" : "Selbst 1 Stunde pausieren",
                          systemImage: paused ? "play.circle" : "pause.circle")
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .font(FonadoStyle.font(.subheadline, weight: .semibold)).tint(FonadoStyle.accent)
                .disabled(controlsDisabled || draft != nil)
                .accessibilityHint(draft == nil ? "" : "Speichere oder verwirf zuerst deine Änderungen.")
            }
            if !canEdit {
                Text("Die Besetzung ändern die dafür berechtigten Personen.")
                    .font(FonadoStyle.font(.footnote)).foregroundStyle(FonadoStyle.secondaryInk)
            }
        } else if canEdit {
            Text("Du verwaltest die Besetzung, ohne selbst Anrufe zu erhalten.")
                .font(FonadoStyle.font(.footnote)).foregroundStyle(FonadoStyle.secondaryInk)
        }
        if canEdit, let editor, !editor.selection.isEmpty {
            Button { save(confirmEmpty: false) } label: {
                Text(saving ? "Wird gespeichert …" : saved ? "Besetzung gespeichert" : "Besetzung speichern")
                    .font(FonadoStyle.font(.headline)).frame(maxWidth: .infinity, minHeight: 50)
            }
            .buttonStyle(FonadoCallButtonStyle()).disabled(controlsDisabled || draft == nil)
        }
    }

    private func participant(_ member: AvailabilitySnapshot.Member) -> some View {
        let me = member.targetType == "user" && member.targetID == context.accountID
        let suffix = member.targetType == "standalone_device" ? " · Gerät" : (me ? " (ich)" : "")
        let name = me && member.displayName == nil ? "Ich" : member.name + suffix
        return VStack(alignment: .leading, spacing: 3) {
            Text(name).font(FonadoStyle.font(.body, weight: .semibold))
            Text(member.status(in: draft)).font(FonadoStyle.font(.footnote))
                .foregroundStyle(member.isReachable(in: draft) ? FonadoStyle.accent : FonadoStyle.secondaryInk)
        }
        .padding(.vertical, 9).frame(maxWidth: .infinity, minHeight: 54, alignment: .leading)
    }

    private func preview(_ team: AvailabilitySnapshot.CallTeam, people: [AvailabilitySnapshot.Member], routing: Bool) -> some View {
        let names = people.filter { $0.isReachable(in: draft) }.map(\.name)
        let empty = names.isEmpty
        let ringing = routing && team.strategy == "simultaneous"
        let title = ringing
            ? (draft == nil ? "Jetzt klingelt es bei" : "Nach dem Speichern klingelt es bei")
            : (draft == nil ? "Für Anrufe vorgesehen" : "Nach dem Speichern vorgesehen")
        let label = team.fallbackLabel.map { "Ausweichziel „\($0)“" } ?? "Kein erreichbares Klingelziel"
        let color = empty ? Color.orange : FonadoStyle.accent
        return HStack(spacing: 12) {
            Image(systemName: empty ? "exclamationmark.triangle" : "phone.arrow.down.left")
                .font(.title3).foregroundStyle(color)
            VStack(alignment: .leading, spacing: 3) {
                Text(customer.availabilityMessage.isEmpty ? (empty ? "Niemand erreichbar" : title) : "Letzter bekannter Stand")
                    .font(FonadoStyle.font(.footnote)).foregroundStyle(empty ? FonadoStyle.ink : color)
                Text(empty ? label : names.formatted(.list(type: .and).locale(Locale(identifier: "de"))))
                    .font(FonadoStyle.font(.callout, weight: .semibold)).foregroundStyle(FonadoStyle.ink)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading).padding(14)
        .background(color.opacity(0.10), in: RoundedRectangle(cornerRadius: 14))
        .accessibilityElement(children: .combine)
    }

    private func resetDraft() {
        draft = nil
        confirmFallback = nil
        confirmDiscard = false
        error = nil
    }

    private func save(confirmEmpty: Bool) {
        guard !controlsDisabled, let draft else { return }
        saving = true
        error = nil
        Task {
            defer { saving = false }
            do {
                let result = try await customer.saveCallTeamStaffing(draft, confirmEmpty: confirmEmpty)
                switch result {
                case .saved:
                    resetDraft()
                    saved = true
                case .confirmationRequired(let fallback):
                    confirmFallback = fallback
                }
            } catch is CancellationError {
                return
            } catch {
                if error is CustomerAccount.CallTeamWriteError { resetDraft() }
                self.error = error.localizedDescription
            }
        }
    }
}
