#if os(iOS)
import Domain
import Presentation
import SwiftUI

struct DevicesView: View {
    let model: AppModel
    @State private var question: Question?

    var body: some View {
        NavigationStack {
            content.navigationTitle("Devices").toolbar { PageTools(model: model) }.messages(model.activity)
        }
        .question($question)
    }

    @ViewBuilder
    private var content: some View {
        let connection = model.devices.connection
        if model.devices.group == .unknown {
            GeometryReader { place in
                ScrollView {
                    ContentUnavailableView {
                        Label(connection.text, systemImage: "laptopcomputer.and.iphone")
                    } description: {
                        Text(connection.isWanted ? "Your devices appear when SendCopy is connected." : "Connect to a relay to reach your other devices.")
                    } actions: {
                        if !connection.isWanted { MainButton("Set Up", id: "setUp") { model.isSettingsOpen = true } }
                        if model.devices.canForgetGroup {
                            Button(action: model.devices.forgetGroup) { Text("Forget the Group on This Device…").frame(minHeight: 44).contentShape(.rect) }
                                .accessibilityIdentifier("forgetGroup")
                        }
                    }
                    // Very large text is higher than the page, and everything must be reachable.
                    .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, minHeight: place.size.height * 0.8)
                }
            }
            .background(Color(.systemGroupedBackground))
        } else {
            List {
                if let meeting { SwiftUI.Section { MeetingCard(meeting: meeting, model: model.meetings) } }
                ForEach(requests) { request in SwiftUI.Section { RequestCard(request: request, model: model.meetings) } }
                ForEach(model.devices.newcomers) { NewcomerCard(device: $0, devices: model.devices) }
                ForEach(model.known.suggestions) { Suggestion(contact: $0, known: model.known) }
                switch model.devices.group {
                case .unknown: EmptyView()
                case .none: if meeting == nil { Joining(model: model, isBusy: isBusy) }
                case .member(let peers): members(peers)
                }
                if !model.known.rows.isEmpty { known }
            }
            .readable()
        }
    }

    private var isBusy: Bool { model.activity.current != nil }
    // The window with the code shows both itself.
    private var meeting: MeetingUi? { model.meetings.isShowingGroup ? nil : model.meetings.current(.join) }
    private var requests: [JoinRequest] { model.meetings.isShowingGroup ? [] : model.meetings.requests }

    @ViewBuilder
    private func members(_ peers: [PeerRow]) -> some View {
        if let problem = model.devices.groupProblem {
            SwiftUI.Section {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange).accessibilityHidden(true)
                    Text(verbatim: problem).fixedSize(horizontal: false, vertical: true).accessibilityIdentifier("groupProblem")
                }
            }
        }
        if model.devices.isCheckingGroup { HStack(spacing: 12) { ProgressView(); Text("Checking the group…") } }
        SwiftUI.Section {
            if peers.isEmpty { Text("Only this device so far.").foregroundStyle(.secondary) }
            ForEach(peers) { peer in
                let remove = {
                    question = Question(
                        title: "Remove \(peer.name)?", text: "It can then no longer send to your devices or receive from them. To come back, it has to join again.", button: "Remove"
                    ) { model.devices.remove(peer.id) }
                }
                DeviceRow(model: model, peer: peer)
                    // Without the role, because iOS would take the row away before the user has confirmed.
                    .swipeActions { Button("Remove", action: remove).tint(.red).accessibilityIdentifier("removeDevice") }
                    .contextMenu { Button("Remove from Group…", role: .destructive, action: remove) }
            }
        }
        SwiftUI.Section {
            Button("Add a Device", action: model.meetings.showGroup).disabled(!model.devices.canAddDevice).accessibilityIdentifier("addDevice")
        } footer: { Text("The new device scans a QR code, or you type four words there.") }
        SwiftUI.Section {
            Button("Leave This Group", role: .destructive) {
                question = Question(
                    title: "Leave this group?", text: "This device can then no longer send to these devices or receive from them.", button: "Leave", action: model.devices.leaveGroup
                )
            }
            .disabled(isBusy).accessibilityIdentifier("leaveGroup")
        }
    }

    private var known: some View {
        SwiftUI.Section {
            ForEach(model.known.rows) { row in
                DeviceRow(model: model, peer: row.peer, tag: row.tag, takesCodes: true) {
                    SymbolButton(symbol: "info.circle", label: "Settings of \(row.peer.name)", id: "knownSettings") { model.known.open(row.id) }
                }
            }
        } header: { Text("Saved Devices") } footer: { Text("They are outside your group. To send in both directions, each device has to save the other one.") }
    }
}

/// A device that has just come into the group.
private struct NewcomerCard: View {
    let device: NewcomerRow
    let devices: DevicesModel

    var body: some View {
        SwiftUI.Section {
            RowStack {
                VStack(alignment: .leading, spacing: 4) {
                    UserText(device.title, lines: 4).font(.headline)
                    if let detail = device.detail { UserText(detail, lines: 4).font(.subheadline).foregroundStyle(.secondary) }
                }
                Pair {
                    if device.canUndo { MainButton("Undo", id: "undoJoin", isQuiet: true) { devices.undoJoin(device.id) } }
                    MainButton("OK", id: "dismissJoin") { devices.dismiss(device.id) }
                }
            }
        }
    }
}

/// After a one-time code the user can save the other device.
struct Suggestion: View {
    let contact: ContactRow
    let known: KnownModel

    var body: some View {
        SwiftUI.Section {
            RowStack {
                VStack(alignment: .leading, spacing: 4) {
                    UserText("Save \(contact.name)?", lines: 4).font(.headline)
                    Text("It can then send to this device without a code, and SendCopy asks you first. To send there, save this device on it too.").font(.footnote).foregroundStyle(.secondary)
                }
                Pair {
                    MainButton("Not Now", id: "dismissContact", isQuiet: true) { known.dismiss(contact.id) }
                    MainButton("Save", id: "saveContact") { known.save(contact.id) }
                }
            }
        }
    }
}

/// For a device without a group. The camera comes first, because it needs no number.
private struct Joining: View {
    let model: AppModel
    let isBusy: Bool

    var body: some View {
        SwiftUI.Section {
            MainButton("Scan QR Code", id: "scan") { model.meetings.isScanning = true }.disabled(isBusy)
        } header: { Text("Join Your Other Devices") } footer: { Text("On a device of your group, open Devices and choose Add a Device.") }
        SwiftUI.Section {
            WordBoxes(model: model.meetings)
            Button("Join", action: model.meetings.join).disabled(!model.meetings.canJoin).accessibilityIdentifier("join")
        } header: { Text("Without a Camera") } footer: { Text("Enter the four words of the group. Then you compare a number.") }
        SwiftUI.Section {
            Button("This Is My First Device", action: model.devices.createGroup).disabled(isBusy).accessibilityIdentifier("createGroup")
        } footer: { Text("You can then add your other devices.") }
    }
}

private struct DeviceRow<Tools: View>: View {
    let model: AppModel
    let peer: PeerRow
    var tag = ""
    /// Without a connection, a one-time code still reaches it.
    var takesCodes = false
    @ViewBuilder let tools: Tools
    @Environment(\.dynamicTypeSize) private var size
    private var needsCode: Bool { takesCodes && !peer.isOnline }

    var body: some View {
        HStack(spacing: 12) {
            DeviceIcon(peer: peer, size: 44)
            let layout = size.isAccessibilitySize || needsCode ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8)) : AnyLayout(HStackLayout(spacing: 12))
            layout {
                VStack(alignment: .leading, spacing: 2) {
                    UserText(peer.name)
                    if !tag.isEmpty { UserText(tag, lines: 1).font(.footnote.weight(.semibold)).foregroundStyle(.tint) }
                    UserText(peer.detail, lines: 4).font(.footnote).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if needsCode {
                    PickMenu(model: model, target: .code) { Text("Send with Code").fontWeight(.semibold).frame(minHeight: 30) }.buttonStyle(.bordered).buttonBorderShape(.capsule)
                } else if peer.isOnline {
                    PickMenu(model: model, target: .device(peer.id)) { Text("Send").fontWeight(.semibold).frame(minWidth: 44, minHeight: 30) }.buttonStyle(.bordered).buttonBorderShape(.capsule)
                }
            }
            tools
        }
        .padding(.vertical, 4)
    }
}

extension DeviceRow where Tools == EmptyView {
    init(model: AppModel, peer: PeerRow) { self.init(model: model, peer: peer) { EmptyView() } }
}
#endif
