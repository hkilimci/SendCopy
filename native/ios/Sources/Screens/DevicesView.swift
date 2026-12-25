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
                    }
                    // Very large text is higher than the page, and everything must be reachable.
                    .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, minHeight: place.size.height * 0.8)
                }
            }
            .background(Color(.systemGroupedBackground))
        } else {
            List {
                ForEach(model.devices.requests) { JoinRequestRow(request: $0, devices: model.devices) }
                ForEach(model.known.suggestions) { Suggestion(contact: $0, known: model.known) }
                switch model.devices.group {
                case .unknown: EmptyView()
                case .none: Pairing(devices: model.devices, isBusy: isBusy)
                case .waiting: waiting
                case .member(let peers): members(peers)
                }
                if !model.known.rows.isEmpty { known }
            }
            .readable()
        }
    }

    private var isBusy: Bool { model.activity.current != nil }

    private var waiting: some View {
        SwiftUI.Section {
            HStack(spacing: 12) {
                ProgressView()
                Text("Waiting for the group").accessibilityIdentifier("waiting")
            }
            .frame(minHeight: 44)
            Button("Cancel the Request", role: .destructive, action: model.devices.cancelJoin).disabled(isBusy).accessibilityIdentifier("cancelJoin")
        } footer: { Text("Accept this device on another device of the group. It then joins by itself. If you leave SendCopy before that, open it again afterwards.") }
    }

    @ViewBuilder
    private func members(_ peers: [PeerRow]) -> some View {
        SwiftUI.Section {
            if peers.isEmpty { Text("Only this device so far.").foregroundStyle(.secondary) }
            ForEach(peers) { peer in
                let remove = {
                    question = Question(title: "Remove \(peer.name)?", text: "It can ask to join again with the pairing code.", button: "Remove") { model.devices.remove(peer.id) }
                }
                DeviceRow(model: model, peer: peer, canReceive: true)
                    // Without the role, because iOS would take the row away before the user has confirmed.
                    .swipeActions { Button("Remove", action: remove).tint(.red).accessibilityIdentifier("removeDevice") }
                    .contextMenu { Button("Remove from Group…", role: .destructive, action: remove) }
            }
        }
        SwiftUI.Section {
            Button("Show QR Code", action: model.devices.showCode).accessibilityIdentifier("showCode")
        } header: { Text("Pairing Code") } footer: { Text("A device that scans or enters it asks to join. Any device of the group can accept it.") }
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
                DeviceRow(model: model, peer: row.peer, tag: row.tag, canReceive: row.canReceive) {
                    SymbolButton(symbol: "info.circle", label: "Settings of \(row.peer.name)", id: "knownSettings") { model.known.open(row.id) }
                }
            }
        } header: { Text("Known Devices") } footer: { Text("They are outside your group. Each device decides for itself how it receives.") }
    }
}

/// A device that entered the pairing code.
private struct JoinRequestRow: View {
    let request: JoinRow
    let devices: DevicesModel

    var body: some View {
        SwiftUI.Section {
            RowStack {
                VStack(alignment: .leading, spacing: 4) {
                    UserText(request.detail).font(.subheadline).foregroundStyle(.secondary)
                    UserText("\(request.name) wants to join your group", lines: 4).font(.title3.weight(.semibold))
                }
                Pair {
                    MainButton("Decline", id: "declineJoin", isQuiet: true) { devices.answer(request.id, accept: false) }
                    MainButton("Accept", id: "acceptJoin") { devices.answer(request.id, accept: true) }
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
                    Text("You can then send to each other without a code. It asks before it receives.").font(.footnote).foregroundStyle(.secondary)
                }
                Pair {
                    MainButton("Not Now", id: "dismissContact", isQuiet: true) { known.dismiss(contact.id) }
                    MainButton("Save", id: "saveContact") { known.save(contact.id) }
                }
            }
        }
    }
}

private struct Pairing: View {
    let devices: DevicesModel
    let isBusy: Bool

    var body: some View {
        SwiftUI.Section {
            WordBoxes(devices: devices)
            MainButton("Pair", id: "join", action: devices.joinGroup).disabled(!devices.canJoin)
            Button { devices.isScanning = true } label: {
                HStack(spacing: 10) {
                    Image(systemName: "qrcode.viewfinder").imageScale(.large).accessibilityHidden(true)
                    Text("Scan QR Code")
                }
            }
            .disabled(isBusy).accessibilityIdentifier("scan")
        } header: { Text("Code of Your Other Device") } footer: { Text("A device of the group then has to accept this device.") }
        SwiftUI.Section {
            Button("This Is My First Device", action: devices.createGroup).disabled(isBusy).accessibilityIdentifier("createGroup")
        } footer: { Text("This device then has a code for your other devices.") }
    }
}

private struct DeviceRow<Tools: View>: View {
    let model: AppModel
    let peer: PeerRow
    var tag = ""
    let canReceive: Bool
    @ViewBuilder let tools: Tools
    @Environment(\.dynamicTypeSize) private var size

    var body: some View {
        HStack(spacing: 12) {
            DeviceIcon(peer: peer, size: 44)
            let layout = size.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8)) : AnyLayout(HStackLayout(spacing: 12))
            layout {
                VStack(alignment: .leading, spacing: 2) {
                    UserText(peer.name)
                    if !tag.isEmpty { UserText(tag, lines: 1).font(.footnote.weight(.semibold)).foregroundStyle(.tint) }
                    UserText(peer.detail, lines: 4).font(.footnote).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if canReceive, peer.isOnline {
                    PickMenu(model: model, peerId: peer.id) { Text("Send").fontWeight(.semibold).frame(minWidth: 44, minHeight: 30) }.buttonStyle(.bordered).buttonBorderShape(.capsule)
                }
            }
            tools
        }
        .padding(.vertical, 4)
    }
}

extension DeviceRow where Tools == EmptyView {
    init(model: AppModel, peer: PeerRow, canReceive: Bool) { self.init(model: model, peer: peer, canReceive: canReceive) { EmptyView() } }
}
#endif
