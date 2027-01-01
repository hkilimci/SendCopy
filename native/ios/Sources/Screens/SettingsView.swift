#if os(iOS)
import Platform
import Presentation
import Session
import SwiftUI
import UIKit

struct SettingsView: View {
    let model: AppModel
    @Environment(\.dismiss) private var dismiss
    @Environment(Host.self) private var host
    @State private var question: Question?

    var body: some View {
        NavigationStack {
            Form {
                relay
                if let traffic = model.settings.traffic { TrafficSection(traffic: traffic) }
                NameSection(settings: model.settings)
                if host.notifications.isDenied { notifications }
                ClipboardSection(settings: model.settings)
                SwiftUI.Section {
                    NavigationLink {
                        VerificationCodesView(settings: model.settings)
                            .messages(model.activity)
                    } label: {
                        LabeledContent("Send Verification Codes", value: model.settings.codeReceivers.isEmpty ? "Off" : "On")
                    }
                    .accessibilityIdentifier("verificationCodes")
                }
                AppearanceSection(settings: model.settings)
                HistorySection(model: model, settings: model.settings, question: $question)
                SwiftUI.Section {} footer: {
                    Text("\(SettingsModel.privacy)\n\nReceived files are in the Files app, in the folder SendCopy.\n\nVersion \(version)")
                }
            }
            .navigationTitle("Settings").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() }.accessibilityIdentifier("closeSettings") } }
            .messages(model.activity)
        }
        .question($question)
        .decision(model.devices)
        .onChange(of: model.devices.connection.isOnline, initial: true) { _, isOnline in if isOnline { model.settings.refreshTraffic() } }
        .onDisappear(perform: model.settings.rename)
    }

    private var version: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "" }

    @ViewBuilder
    private var relay: some View {
        let connection = model.devices.connection
        SwiftUI.Section {
            if connection.isWanted {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        UserText(model.devices.relayName)
                        Text(connection.text).font(.footnote).foregroundStyle(.secondary).accessibilityIdentifier("connection")
                    }
                    Spacer()
                    if connection.isOnline { Image(systemName: "checkmark").foregroundStyle(.green).accessibilityHidden(true) }
                }
                Button("Disconnect", role: .destructive, action: model.devices.disconnect).disabled(model.activity.current != nil).accessibilityIdentifier("disconnect")
            } else {
                @Bindable var devices = model.devices
                Picker("Relay", selection: $devices.usesOwnRelay) {
                    Text("SendCopy Relay").tag(false).accessibilityIdentifier("relay.sendCopy")
                    Text("My Own Relay").tag(true).accessibilityIdentifier("relay.own")
                }
                .pickerStyle(.inline).labelsHidden()
                if devices.usesOwnRelay { ServerField(devices: devices) }
                MainButton(model.activity.current ?? "Connect", id: "connect", action: model.devices.connect).disabled(model.activity.current != nil)
            }
        } header: { Text("Relay") } footer: {
            let hint = connection.isWanted ? "Disconnect to choose another relay." : "Your devices must use the same relay."
            Text("\(hint) Keep SendCopy open to receive. iOS pauses it soon after you leave.")
        }
    }

    private var notifications: some View {
        SwiftUI.Section {
            Button("Turn On Notifications") { UIApplication.shared.open(URL(string: UIApplication.openNotificationSettingsURLString)!) }.accessibilityIdentifier("notifications")
        } footer: { Text("Without them you do not see when a transfer pauses.") }
    }
}

private struct TrafficSection: View {
    let traffic: TrafficText

    var body: some View {
        SwiftUI.Section {
            VStack(alignment: .leading, spacing: 6) {
                LabeledContent("Your Group", value: traffic.group)
                ProgressView(value: traffic.share).tint(traffic.share < 0.8 ? nil : .orange).accessibilityHidden(true)
            }
            .accessibilityIdentifier("traffic.group")
        } header: { Text("Relay Traffic This Month") } footer: { Text(traffic.help) }
    }
}

private struct NameSection: View {
    @Bindable var settings: SettingsModel
    var body: some View {
        SwiftUI.Section {
            TextField("Name", text: $settings.nameInput).submitLabel(.done).onSubmit(settings.rename).frame(minHeight: 44).accessibilityIdentifier("name")
        } header: { Text("Name of This Device") } footer: { Text("Your other devices show this name.") }
    }
}

private struct ClipboardSection: View {
    @Bindable var settings: SettingsModel
    var body: some View {
        SwiftUI.Section {
            Toggle("Send Copied Text to My Group", isOn: $settings.sharesCopies).accessibilityIdentifier("shareCopies")
            Toggle("Copy Received Items", isOn: $settings.copiesReceived).accessibilityIdentifier("copyReceived")
        } header: { Text("Clipboard") } footer: { Text(SettingsModel.shareHelp) }
    }
}

private struct VerificationCodesView: View {
    let settings: SettingsModel

    var body: some View {
        Form {
            SwiftUI.Section {
                ForEach(settings.computers) { computer in
                    Toggle(isOn: Binding(
                        get: { settings.codeReceivers.contains(computer.id) },
                        set: { settings.allowCodes($0, to: computer) }
                    )) {
                        Text(verbatim: computer.name)
                        Text(computer.isOnline ? "Online" : "Offline")
                    }
                    .accessibilityIdentifier("codeReceiver-\(computer.id)")
                }
                if settings.computers.isEmpty {
                    Text("Connect to a group with a Mac or Windows PC to choose a computer.").foregroundStyle(.secondary)
                }
                if !settings.codeReceivers.isEmpty {
                    Button("Stop Sending Codes", role: .destructive) { settings.stopSendingCodes() }
                }
            } header: { Text("Computers") } footer: {
                Text("Shortcuts passes a message to SendCopy on this device. Only its verification code goes to the selected online computers. Anyone with access to their clipboard could use it.")
            }
            SwiftUI.Section {
                Text("On each computer, open Devices in SendCopy and allow verification codes from this device.")
                Button(settings.testingCodes ? "Sending a Test Code…" : "Send a Test Code") { settings.testCodes() }
                    .disabled(settings.testingCodes || settings.codeReceivers.isEmpty).accessibilityIdentifier("testCode")
                ForEach(settings.codeTestResults) { result in
                    VStack(alignment: .leading, spacing: 4) {
                        UserText(result.name)
                        Text(result.status.rawValue).font(.subheadline).foregroundStyle(.secondary)
                            .accessibilityIdentifier("codeResult-\(result.id)")
                    }
                }
            } header: { Text("Check the connection") }
            SwiftUI.Section {
                Text("1. In Shortcuts, open Automation, tap + and choose Message.")
                Text("2. Choose a sender or enter a phrase your messages contain. Choose Run Immediately.")
                Text("3. Add the SendCopy action Send Verification Code. Set Message to the content of Shortcut Input and save.")
            } header: { Text("Set up Shortcuts") } footer: {
                Text("SendCopy ignores messages without a recognized code. It does not save messages or codes in your history.")
            }
        }
        .navigationTitle("Send Verification Codes").navigationBarTitleDisplayMode(.inline)
    }
}

private struct AppearanceSection: View {
    @Bindable var settings: SettingsModel
    var body: some View {
        SwiftUI.Section {
            Picker("Appearance", selection: $settings.appearance) { ForEach(Appearance.allCases, id: \.self) { Text($0.rawValue.capitalized).tag($0) } }.accessibilityIdentifier("appearance")
        }
    }
}

private struct HistorySection: View {
    let model: AppModel
    @Bindable var settings: SettingsModel
    @Binding var question: Question?

    var body: some View {
        SwiftUI.Section {
            Picker("Keep For", selection: $settings.keepDays) { ForEach(SettingsModel.keepChoices, id: \.self) { Text(Texts.keepDays($0)).tag($0) } }.accessibilityIdentifier("keep")
            Button("Clear History", role: .destructive) {
                question = Question(title: "Clear the history?", text: "Pinned items and files in the Files app stay.", button: "Clear", action: model.history.clear)
            }
            .disabled(!model.history.canClear).accessibilityIdentifier("clearHistory")
        } header: { Text("History") } footer: { Text("Up to 500 items or 32 MB. Pinned items stay.") }
    }
}
#endif
