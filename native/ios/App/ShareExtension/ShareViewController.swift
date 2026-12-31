import Handover
import Sharing
import SwiftUI
import UIKit
import UserNotifications

/// Puts what another app shares into the inbox of SendCopy. It transfers nothing itself, because iOS
/// gives an extension little memory and no time in the background.
@objc(ShareViewController)
final class ShareViewController: UIViewController {
    private let state = ShareState()

    override func viewDidLoad() {
        super.viewDidLoad()
        let page = UIHostingController(rootView: ShareView(state: state) { [weak self] in self?.extensionContext?.completeRequest(returningItems: nil) })
        addChild(page)
        page.view.frame = view.bounds
        page.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(page.view)
        page.didMove(toParent: self)
        Task {
            let providers = (extensionContext?.inputItems ?? []).compactMap { $0 as? NSExtensionItem }.flatMap { $0.attachments ?? [] }
            // Nothing of it is read.
            state.phase = if SharedItems.isPrivate(providers) { .refused } else { await save(providers) ? .ready : .failed }
        }
    }

    private func save(_ providers: [NSItemProvider]) async -> Bool {
        guard let draft = try? SharedItems.inbox().draft() else { return false }
        // All or nothing, so that no file is missing without a word.
        guard await SharedItems.add(providers, to: draft), !draft.isEmpty, (try? draft.finish()) != nil else {
            draft.discard()
            return false
        }
        let content = UNMutableNotificationContent()
        content.title = "Ready to send"
        content.body = "Tap to choose a device."
        // iOS does not let an extension open its app. Without the permission nothing appears, and the page says what to do.
        try? await UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "shared", content: content, trigger: nil))
        return true
    }
}

@MainActor
@Observable
final class ShareState {
    enum Phase { case saving, ready, refused, failed }
    var phase = Phase.saving
}

private struct ShareView: View {
    let state: ShareState
    let close: () -> Void

    var body: some View {
        NavigationStack {
            GeometryReader { place in
                ScrollView { content.multilineTextAlignment(.center).padding(24).frame(maxWidth: .infinity, minHeight: place.size.height) }
            }
            .navigationTitle("SendCopy").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done", action: close).disabled(state.phase == .saving).accessibilityIdentifier("shareDone") } }
        }
    }

    @ViewBuilder
    private var content: some View {
        switch state.phase {
        case .saving: ProgressView()
        case .ready:
            VStack(spacing: 12) {
                Image(systemName: "checkmark.circle.fill").font(.system(size: 56)).foregroundStyle(.green).accessibilityHidden(true)
                Text("Ready to Send").font(.title2.bold()).accessibilityIdentifier("shareReady")
                Text("Open SendCopy to choose a device.").foregroundStyle(.secondary)
            }
        case .refused:
            VStack(spacing: 12) {
                Image(systemName: "lock").font(.system(size: 48)).foregroundStyle(.secondary).accessibilityHidden(true)
                Text("This Is Private").font(.title2.bold())
                Text("The other app has marked its content as private, so SendCopy does not take it.").foregroundStyle(.secondary)
            }
        case .failed:
            VStack(spacing: 12) {
                Image(systemName: "exclamationmark.triangle").font(.system(size: 48)).foregroundStyle(.secondary).accessibilityHidden(true)
                Text("This Cannot Be Sent").font(.title2.bold())
                Text("The other app did not give its content. Save it to Files, and send it from there.").foregroundStyle(.secondary)
            }
        }
    }
}
