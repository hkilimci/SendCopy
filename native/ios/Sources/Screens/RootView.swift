#if os(iOS)
import Domain
import Platform
import Presentation
import Session
import SwiftUI
import UIKit

/// The whole app.
public struct RootView: View {
    private let host: Host
    public init(host: Host) { self.host = host }

    public var body: some View {
        content.tint(Color("Accent", bundle: .module))
    }

    @ViewBuilder
    private var content: some View {
        switch host.startup {
        case .running: ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity).background(Color(.systemGroupedBackground))
        case .failed(let problem): FailedView(problem: problem, retry: host.start)
        case .ready(let model): AppView(model: model).environment(host)
        }
    }
}

struct FailedView: View {
    let problem: String
    let retry: () -> Void

    var body: some View {
        Alone {
            Image(systemName: "exclamationmark.triangle").font(.system(size: 48)).foregroundStyle(.secondary).accessibilityHidden(true)
            Text("SendCopy cannot start").font(.title2.bold())
            Text("\(problem) Your saved data was not changed.").foregroundStyle(.secondary)
            MainButton("Try Again", id: "retryStart", action: retry).padding(.top, 12)
        }
    }
}

/// A page without the tabs. It is in the middle, and it scrolls when the text is large.
private struct Alone<Content: View>: View {
    @ViewBuilder let content: Content
    var body: some View {
        GeometryReader { place in
            ScrollView {
                VStack(spacing: 12) { content }
                    .multilineTextAlignment(.center).frame(maxWidth: 420).padding(24)
                    .frame(maxWidth: .infinity, minHeight: place.size.height)
            }
        }
        .background(Color(.systemGroupedBackground))
    }
}

struct AppView: View {
    @Bindable var model: AppModel

    /// iOS shows one sheet at a time. Content of another app comes before the others.
    private enum Sheet: Identifiable {
        case send, settings, scanner, code, known(KnownRow)

        var id: String {
            switch self {
            case .send: "send"
            case .settings: "settings"
            case .scanner: "scanner"
            case .code: "code"
            case .known(let device): "known-\(device.id)"
            }
        }
    }

    private var current: Sheet? {
        if model.send.state != nil { return .send }
        if model.isSettingsOpen { return .settings }
        if model.meetings.isScanning { return .scanner }
        if model.meetings.isShowingGroup { return .code }
        return model.known.opened.map(Sheet.known)
    }

    private func close() {
        switch current {
        case .send: model.send.cancel()
        case .settings: model.isSettingsOpen = false
        case .scanner: model.meetings.isScanning = false
        case .code: model.meetings.hideGroup()
        case .known: model.known.close()
        case nil: break
        }
    }

    /// The whole window, because an open sheet does not follow the page.
    private func show(_ appearance: Appearance) {
        let style: UIUserInterfaceStyle = switch appearance {
        case .system: .unspecified
        case .light: .light
        case .dark: .dark
        }
        for case let scene as UIWindowScene in UIApplication.shared.connectedScenes { for window in scene.windows { window.overrideUserInterfaceStyle = style } }
    }

    var body: some View {
        Group { if model.isNew { WelcomeView(model: model).transition(.opacity) } else { TabsView(model: model).transition(.opacity) } }
            .animation(.default, value: model.isNew)
            .sheet(item: Binding { current } set: { if $0 == nil { close() } }) {
                switch $0 {
                case .send: SendSheet(model: model)
                case .settings: SettingsView(model: model)
                case .scanner: ScanSheet(model: model.meetings)
                case .code: CodeSheet(model: model)
                case .known(let device): KnownSheet(model: model, device: device, known: model.known)
                }
            }
            // Settings are the only sheet that connects, and they ask themselves.
            .decision(model.devices, isOnTop: current == nil)
            .onChange(of: model.settings.appearance, initial: true) { show(model.settings.appearance) }
    }
}

/// The first thing that a person sees.
private struct WelcomeView: View {
    let model: AppModel
    @ScaledMetric(relativeTo: .largeTitle) private var markSize = 88

    var body: some View {
        Alone {
            Image("Mark", bundle: .module).resizable().scaledToFit().frame(height: min(markSize, 120)).padding(.bottom, 8).accessibilityHidden(true)
            Text("Copy here.\nPaste there.").font(.largeTitle.bold())
            let isOwn = model.devices.usesOwnRelay
            Text(isOwn ? "Your devices meet at your own relay. Enter its address." : "Your devices meet at the SendCopy relay.").foregroundStyle(.secondary).padding(.bottom, 20)
            if isOwn {
                ServerField(devices: model.devices).multilineTextAlignment(.leading)
                    .padding(.horizontal, 16).padding(.vertical, 4).background(Color(.secondarySystemGroupedBackground), in: .rect(cornerRadius: 14))
            }
            // The space stays, so that nothing jumps.
            Text(verbatim: model.activity.message?.text ?? " ").font(.footnote).foregroundStyle(.secondary).frame(maxWidth: .infinity)
            MainButton(model.activity.current ?? "Connect", id: "connect", action: model.devices.connect).disabled(model.activity.current != nil)
            Button(isOwn ? "Use the SendCopy Relay" : "Use My Own Relay") { model.devices.usesOwnRelay.toggle() }.frame(minHeight: 44).accessibilityIdentifier("changeRelay")
            Button("Not Now", action: model.skipWelcome).frame(minHeight: 44).accessibilityIdentifier("skipWelcome")
        }
    }
}

private struct TabsView: View {
    @Bindable var model: AppModel
    @Environment(Host.self) private var host

    private var needsNotifications: Bool {
        switch model.devices.group {
        case .member: true
        case .unknown, .none: model.meetings.current(.join) != nil
        }
    }

    var body: some View {
        TabView(selection: $model.section) {
            HistoryView(model: model).tabItem { Label("History", systemImage: "clock") }.tag(Presentation.Section.history)
            DevicesView(model: model).tabItem { Label("Devices", systemImage: "laptopcomputer.and.iphone") }.badge(model.meetings.requests.count + model.devices.newcomers.count).tag(Presentation.Section.devices)
            TransfersView(model: model).tabItem { Label("Transfers", systemImage: "arrow.up.arrow.down") }.badge(model.transfers.incomingCount).tag(Presentation.Section.transfers)
        }
        // Only a device of a group, or one that joins a group, gets something without the user.
        .onChange(of: needsNotifications, initial: true) { if needsNotifications { host.notifications.ask() } }
    }
}
#endif
