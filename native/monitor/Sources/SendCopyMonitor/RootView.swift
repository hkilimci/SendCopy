import AppKit
import MonitorKit
import SwiftUI

struct RootView: View {
    @Bindable var model: MonitorModel

    var body: some View {
        if model.isConnected { pages } else { ConnectView(model: model) }
    }

    private var pages: some View {
        NavigationSplitView {
            List(MonitorSection.allCases, selection: Binding<MonitorSection?>(get: { model.section }, set: { if let next = $0 { model.section = next } })) { section in
                // The symbols have different widths, so each gets the same space.
                Label { Text(section.label) } icon: { Image(systemName: section.symbol).imageScale(.medium).frame(width: 22) }
            }
            .navigationSplitViewColumnWidth(min: 150, ideal: 170, max: 220)
        } detail: {
            VStack(spacing: 0) {
                if let problem = model.problem { ProblemBar(text: problem) }
                if let snapshot = model.snapshot, let activity = model.activity {
                    page(snapshot, activity)
                } else {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .navigationTitle(model.section.label)
            .navigationSubtitle(model.snapshot.map { "Updated at \($0.now.formatted(date: .omitted, time: .standard))" } ?? "")
            .toolbar { controls }
        }
        .task(id: model.query) { await watch() }
    }

    @ViewBuilder
    private func page(_ snapshot: Snapshot, _ activity: Activity) -> some View {
        switch model.section {
        case .overview: OverviewView(model: model, snapshot: snapshot, activity: activity)
        case .groups: GroupsView(model: model, snapshot: snapshot)
        case .devices: DevicesView(model: model, snapshot: snapshot)
        case .transfers: TransfersView(model: model, list: model.transfers)
        }
    }

    @ToolbarContentBuilder
    private var controls: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            if model.section == .overview || model.section == .groups {
                Picker("Charts show", selection: $model.measure) {
                    ForEach(Measure.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
            }
            Picker("Period", selection: $model.period) {
                ForEach(Period.allCases) { Text($0.label).tag($0) }
            }
            Button { Task { await model.refresh() } } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                .keyboardShortcut("r").help("Refresh now")
            Menu {
                Text(verbatim: model.address)
                Button("Disconnect") { model.disconnect() }
            } label: {
                Label("Relay", systemImage: "server.rack")
            }
        }
    }

    /// Reads the relay again and again, but not while nobody sees the window.
    private func watch() async {
        while !Task.isCancelled {
            if model.snapshot == nil || NSApp.occlusionState.contains(.visible) { await model.refresh() }
            try? await Task.sleep(for: model.period.refreshInterval)
        }
    }
}

struct ProblemBar: View {
    let text: String

    var body: some View {
        Label { Text(verbatim: text) } icon: { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
            .font(.callout)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16).padding(.vertical, 8)
            .background(.orange.opacity(0.12))
    }
}

struct ConnectView: View {
    let model: MonitorModel
    @State private var address = ""
    @State private var token = ""

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    TextField("Relay", text: $address, prompt: Text(verbatim: "https://relay.example"))
                    SecureField("Admin token", text: $token).onSubmit(connect)
                } header: {
                    Text("Connect to your relay")
                } footer: {
                    Text("The admin token is the value of ADMIN_TOKEN on the relay. This Mac keeps it in the Keychain. The app only reads: it cannot change anything on the relay.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            .frame(maxWidth: 560)
            if let problem = model.problem { ProblemBar(text: problem).frame(maxWidth: 520) }
            HStack {
                if model.isConnecting { ProgressView().controlSize(.small) }
                Button("Connect", action: connect).keyboardShortcut(.defaultAction).disabled(model.isConnecting || address.isEmpty || token.isEmpty)
            }
            .padding()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear { address = model.address }
    }

    private func connect() {
        guard !model.isConnecting else { return }
        Task { await model.connect(address: address, token: token) }
    }
}
