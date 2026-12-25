#if os(iOS)
import Domain
import Platform
import Presentation
import QuickLook
import SwiftUI

struct HistoryView: View {
    let model: AppModel
    @State private var path: [UUID] = []

    var body: some View {
        NavigationStack(path: $path) {
            HistoryList(model: model, history: model.history).navigationDestination(for: UUID.self) { DetailView(model: model, id: $0) }
        }
    }
}

private struct HistoryList: View {
    let model: AppModel
    @Bindable var history: HistoryModel
    @Environment(Host.self) private var host

    var body: some View {
        let rows = history.rows
        List { ForEach(rows) { Item(row: $0, history: history) } }
            .listStyle(.insetGrouped).readable()
            .animation(.default, value: rows.map(\.id))
            .overlay {
                if rows.isEmpty {
                    if history.canClear { ContentUnavailableView("No Matches", systemImage: "magnifyingglass", description: Text("Try another word or another kind.")) }
                    else { Nothing() }
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                VStack(spacing: 0) {
                    paste
                    MessageBar(activity: model.activity)
                }
            }
            .searchable(text: $history.search, prompt: "Search")
            .navigationTitle("History")
            .toolbar {
                // Without content there is nothing to find.
                if history.canClear { ToolbarItem(placement: .topBarTrailing) { filter } }
                PageTools(model: model)
            }
    }

    /// The one action of the page. The button of iOS may read the clipboard without a question.
    private var paste: some View {
        PasteButton(supportedContentTypes: Intake.pasteTypes) { providers in
            Task { history.add(await host.intake.pasted(providers)) }
        }
        .buttonBorderShape(.capsule).controlSize(.large).tint(Color("Fill", bundle: .module)).padding(.vertical, 10).accessibilityIdentifier("paste")
    }

    private var filter: some View {
        Menu {
            Picker("Show", selection: $history.filter) {
                Text("All").tag(ClipKind?.none)
                ForEach(ClipKind.allCases, id: \.self) { Text(Texts.kind($0)).tag(ClipKind?.some($0)) }
            }
        } label: {
            Label("Filter", systemImage: history.filter == nil ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill")
        }
        .accessibilityIdentifier("filter")
    }
}

private struct Nothing: View {
    var body: some View {
        ContentUnavailableView("Nothing Here Yet", systemImage: "doc.on.clipboard", description: Text("Tap Paste to keep what you copied, or share something to SendCopy."))
    }
}

private struct Item: View {
    let row: ClipRow
    let history: HistoryModel

    var body: some View {
        NavigationLink(value: row.id) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 4) {
                    if row.kind == .image { Picture(id: row.id, history: history, side: 640).frame(height: 132).frame(maxWidth: .infinity).clipShape(.rect(cornerRadius: 10)) }
                    else if row.kind == .file { Label { UserText(row.title) } icon: { Image(systemName: "doc").foregroundStyle(.secondary) } }
                    else { UserText(row.title, lines: 3) }
                    HStack(spacing: 4) {
                        if row.isPinned { Image(systemName: "pin.fill").imageScale(.small).accessibilityLabel("Pinned") }
                        UserText(row.detail)
                    }
                    .font(.footnote).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                SymbolButton(symbol: "doc.on.doc", label: "Copy", id: "copyItem") { history.copy(row.id) }
            }
        }
        .accessibilityIdentifier("item")
        .swipeActions(edge: .leading) { pin }
        .swipeActions(edge: .trailing) { delete }
        .contextMenu {
            pin
            delete
        }
    }

    private var pin: some View {
        Button { history.togglePin(row.id) } label: { Label(row.isPinned ? "Unpin" : "Pin", systemImage: row.isPinned ? "pin.slash" : "pin") }.tint(.orange).accessibilityIdentifier("pinItem")
    }

    private var delete: some View {
        Button(role: .destructive) { history.delete(row.id) } label: { Label("Delete", systemImage: "trash") }.accessibilityIdentifier("deleteItem")
    }
}

/// Decodes an image in the background, and not larger than needed.
private struct Picture: View {
    let id: UUID
    let history: HistoryModel
    let side: Int
    var fills = true
    @State private var image: CGImage?

    var body: some View {
        // A ratio of nil would make it a square, so the view that fills its place has none.
        Group { if fills { area } else { area.aspectRatio(image.map { CGFloat($0.width) / CGFloat($0.height) } ?? 1, contentMode: .fit) } }
            .accessibilityElement().accessibilityLabel("Copied image").accessibilityAddTraits(.isImage)
            .task(id: id) {
                guard let png = history.entry(id)?.data(.png) else { return }
                let side = side
                image = await Task.detached { PhoneStorage.image(png, side: side) }.value
            }
    }

    private var area: some View {
        Color(.tertiarySystemFill)
            .overlay { if let image { Image(decorative: image, scale: 1).resizable().aspectRatio(contentMode: fills ? .fill : .fit) } }
            .clipped()
    }
}

private struct DetailView: View {
    let model: AppModel
    let id: UUID
    @Environment(\.dismiss) private var dismiss
    @Environment(Host.self) private var host
    /// The file that Quick Look shows.
    @State private var opened: URL?

    var body: some View {
        let history = model.history
        let detail = history.detail(id)
        Group { if let detail { content(detail) } else { Color.clear } }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(.systemGroupedBackground))
            .navigationTitle(detail?.origin ?? "").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if let detail { ToolbarItem(placement: .topBarTrailing) { menu(detail) } }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                VStack(spacing: 0) {
                    Pair {
                        MainButton("Send", id: "send", isQuiet: true) { if let entry = history.entry(id) { model.send.begin(entry) } }
                        MainButton("Copy", id: "copy") { history.copy(id) }
                    }
                    .readableWidth().padding(.horizontal, 20).padding(.vertical, 12).background(.bar)
                    MessageBar(activity: model.activity)
                }
            }
            .quickLookPreview($opened)
            .onChange(of: detail == nil) { if detail == nil { dismiss() } }
    }

    private func menu(_ detail: ClipDetail) -> some View {
        Menu {
            Button { model.history.togglePin(id) } label: { Label(detail.row.isPinned ? "Unpin" : "Pin", systemImage: detail.row.isPinned ? "pin.slash" : "pin") }
            if detail.hasFormatting { Button { model.history.copy(id, asPlainText: true) } label: { Label("Copy as Plain Text", systemImage: "textformat") } }
            Button(role: .destructive) { model.history.delete(id) } label: { Label("Delete", systemImage: "trash") }.accessibilityIdentifier("delete")
        } label: { Label("More", systemImage: "ellipsis.circle") }.accessibilityIdentifier("more")
    }

    @ViewBuilder
    private func content(_ detail: ClipDetail) -> some View {
        switch detail.preview {
        case .files(let files):
            List(files, id: \.self) { file in
                Button { open(file) } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "doc").foregroundStyle(.secondary)
                        UserText(file.name, lines: 6).foregroundStyle(Color.primary).frame(maxWidth: .infinity, alignment: .leading)
                        Text("Open")
                    }
                    .frame(minHeight: 44)
                }
                .accessibilityIdentifier("openFile")
            }
            .readable()
        case .text(let text, let isCut):
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text(verbatim: text).font(.title3).textSelection(.enabled).accessibilityIdentifier("userText")
                    if isCut { Text("The preview ends here. Copy and Send use the complete text.").font(.footnote).foregroundStyle(.secondary) }
                }
                .frame(maxWidth: .infinity, alignment: .leading).padding(24)
            }
            .readable()
        case .image: ScrollView { Picture(id: id, history: model.history, side: 2400, fills: false).clipShape(.rect(cornerRadius: 14)).padding(24) }.readable()
        case .nothing(let reason): ContentUnavailableView("No Preview", systemImage: "eye.slash", description: Text(reason))
        }
    }

    private func open(_ file: StoredFile) {
        let url = host.files.url(of: file)
        if FileManager.default.fileExists(atPath: url.path) { opened = url } else { model.activity.note("\(file.name) is no longer in Files.") }
    }
}
#endif
