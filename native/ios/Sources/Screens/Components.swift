#if os(iOS)
import Presentation
import SwiftUI

/// The rules of the look: native lists, large titles, and one blue. Blue means "you can act here".
/// A page has one main action, and explanations stand below an area and not inside it.
///
/// Tests find elements by their identifier. Text of the user or of another device has the identifier
/// `userText`: it has any length, so it may end with dots. Every other text must fit completely.
struct UserText: View {
    let text: String
    var lines = 2
    @Environment(\.dynamicTypeSize) private var textSize

    init(_ text: String, lines: Int = 2) {
        self.text = text
        self.lines = lines
    }

    /// Very large letters need more lines for the same words.
    var body: some View { Text(verbatim: text).lineLimit(textSize.isAccessibilitySize ? lines * 3 : lines).accessibilityIdentifier("userText") }
}

/// The one thing that a person most likely wants here.
struct MainButton: View {
    let title: String
    let id: String
    var isQuiet = false
    let action: () -> Void

    init(_ title: String, id: String, isQuiet: Bool = false, action: @escaping () -> Void) {
        self.title = title
        self.id = id
        self.isQuiet = isQuiet
        self.action = action
    }

    var body: some View {
        let button = Button(action: action) { WideLabel(title) }.accessibilityIdentifier(id)
        if isQuiet { button.buttonStyle(.bordered) } else { button.buttonStyle(.borderedProminent).tint(Color("Fill", bundle: .module)) }
    }
}

struct WideLabel: View {
    let title: String
    init(_ title: String) { self.title = title }
    var body: some View { Text(title).fontWeight(.semibold).multilineTextAlignment(.center).frame(maxWidth: .infinity, minHeight: 36) }
}

/// Side by side, and one below the other when the text is very large.
struct Pair<Content: View>: View {
    @Environment(\.dynamicTypeSize) private var size
    @ViewBuilder let content: Content
    var body: some View {
        let layout = size.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 12)) : AnyLayout(HStackLayout(spacing: 12))
        layout { content }
    }
}

/// A symbol as a button. It is large enough to touch.
struct SymbolButton: View {
    let symbol: String
    let label: String
    let id: String
    let action: () -> Void

    var body: some View {
        Button(action: action) { Image(systemName: symbol).imageScale(.large).frame(minWidth: 44, minHeight: 44).contentShape(.rect) }
            .buttonStyle(.borderless).accessibilityLabel(label).accessibilityIdentifier(id)
    }
}

/// The content of a list row that is a group of its own, such as an offer.
struct RowStack<Content: View>: View {
    @ViewBuilder let content: Content
    var body: some View { VStack(alignment: .leading, spacing: 12) { content }.padding(.vertical, 6).frame(maxWidth: .infinity, alignment: .leading) }
}

/// Settings are no place to work, so they have only a small button on each page.
struct PageTools: ToolbarContent {
    let model: AppModel
    var body: some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) {
            Button { model.isSettingsOpen = true } label: { Label("Settings", systemImage: "gearshape") }.accessibilityIdentifier("settings")
        }
    }
}

/// The last message. It has its own place above the tabs, because one that lies on the page would cover its buttons.
struct MessageBar: View {
    let activity: Activity

    var body: some View {
        if let message = activity.message {
            Text(verbatim: message.text)
                .font(.subheadline).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 18).padding(.vertical, 12)
                .frame(maxWidth: .infinity)
                .background(.bar)
                .overlay(alignment: .top) { Divider() }
                .accessibilityIdentifier("message")
                .transition(.opacity)
                .task(id: message.id) {
                    AccessibilityNotification.Announcement(message.text).post()
                    // Longer texts need more time.
                    try? await Task.sleep(for: .seconds(3 + Double(message.text.count) / 20))
                    if !Task.isCancelled { withAnimation { activity.shown(message) } }
                }
        }
    }
}

extension View {
    func messages(_ activity: Activity) -> some View { safeAreaInset(edge: .bottom, spacing: 0) { MessageBar(activity: activity) } }
}

/// Long lines are hard to read, and a button far from its text is hard to match. So on an iPad the content stays in the middle.
private struct Readable: ViewModifier {
    nonisolated static let width: CGFloat = 704
    @State private var margin: CGFloat?

    func body(content: Content) -> some View {
        // A narrow page keeps the margins of iOS.
        content.contentMargins(.horizontal, margin, for: .scrollContent)
            .onGeometryChange(for: CGFloat?.self) { $0.size.width > Self.width + 40 ? ($0.size.width - Self.width) / 2 : nil } action: { margin = $0 }
    }
}

extension View {
    /// For a list or another view that scrolls.
    func readable() -> some View { modifier(Readable()) }
    /// For a view that does not scroll.
    func readableWidth() -> some View { frame(maxWidth: Readable.width).frame(maxWidth: .infinity) }
}

/// Asks before something is lost.
struct Question: Identifiable {
    let id = UUID()
    let title: String
    let text: String
    let button: String
    let action: () -> Void
}

extension View {
    func question(_ question: Binding<Question?>) -> some View {
        alert(question.wrappedValue?.title ?? "", isPresented: Binding { question.wrappedValue != nil } set: { if !$0 { question.wrappedValue = nil } }, presenting: question.wrappedValue) { asked in
            Button(asked.button, role: .destructive, action: asked.action).accessibilityIdentifier("confirm")
            Button("Cancel", role: .cancel) {}.accessibilityIdentifier("dismiss")
        } message: { Text($0.text) }
    }
}

extension View {
    /// Asks what only the user can decide. iOS shows no question under an open sheet, so it waits until this view is on top.
    func decision(_ devices: DevicesModel, isOnTop: Bool = true) -> some View {
        let decision = isOnTop ? devices.decision : nil
        return alert(decision?.title ?? "", isPresented: Binding { decision != nil } set: { _ in }, presenting: decision) { asked in
            Button(asked.button, role: .destructive) { devices.decide(true) }
            Button("Cancel", role: .cancel) { devices.decide(false) }
        } message: { Text($0.text) }
    }
}

/// A device in a circle. A green dot means that it can receive now, and the text next to it says the same.
struct DeviceIcon: View {
    let peer: PeerRow
    let size: CGFloat

    var body: some View {
        Image(systemName: peer.isPhone ? "iphone" : "laptopcomputer")
            .font(.system(size: size * 0.42))
            .foregroundStyle(peer.isOnline ? .primary : .tertiary)
            .frame(width: size, height: size)
            .background(Color(.tertiarySystemFill), in: .circle)
            .overlay(alignment: .bottomTrailing) {
                if peer.isOnline { Circle().fill(.green).stroke(Color(.secondarySystemGroupedBackground), lineWidth: 2).frame(width: size * 0.26, height: size * 0.26) }
            }
            .accessibilityHidden(true)
    }
}

/// The address of the relay.
struct ServerField: View {
    @Bindable var devices: DevicesModel
    var body: some View {
        TextField("Relay address", text: $devices.serverInput, prompt: Text("https://relay.example"))
            .keyboardType(.URL).textContentType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled().submitLabel(.go)
            .onSubmit(devices.connect).frame(minHeight: 44).accessibilityIdentifier("server")
    }
}
#endif
