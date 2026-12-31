#if os(iOS)
import Domain
import PhotosUI
import Platform
import Presentation
import SwiftUI

enum PickTarget: Equatable {
    /// The user chooses afterwards.
    case any
    case device(String)
    /// A one-time code. It carries one item.
    case code
}

/// Lets the user choose photos or files to send. iOS has a separate picker for each, and none of them asks for a permission.
struct PickMenu<Title: View>: View {
    let model: AppModel
    var target = PickTarget.any
    @ViewBuilder let title: Title
    @Environment(Host.self) private var host
    @State private var isPickingPhotos = false
    @State private var isPickingFiles = false
    @State private var photos: [PhotosPickerItem] = []

    var body: some View {
        Menu {
            Button { isPickingPhotos = true } label: { Label("Photos", systemImage: "photo.on.rectangle") }.accessibilityIdentifier("pickPhotos")
            Button { isPickingFiles = true } label: { Label("Files", systemImage: "folder") }.accessibilityIdentifier("pickFiles")
        } label: { title }
        .accessibilityIdentifier(target == .any ? "pick" : target == .code ? "pickForCode" : "pickFor")
        // The originals, and not a smaller copy.
        .photosPicker(isPresented: $isPickingPhotos, selection: $photos, maxSelectionCount: target == .code ? 1 : 50, preferredItemEncoding: .current)
        .fileImporter(isPresented: $isPickingFiles, allowedContentTypes: [.item], allowsMultipleSelection: target != .code) { result in
            begin { try await host.intake.picked(result.get()) }
        }
        .onChange(of: photos) {
            let chosen = photos
            guard !chosen.isEmpty else { return }
            photos = []
            begin {
                var media: [PickedMedia] = []
                do {
                    for item in chosen { if let picked = try await item.loadTransferable(type: PickedMedia.self) { media.append(picked) } }
                } catch {
                    for item in media { item.discard() }
                    throw error
                }
                return try host.intake.picked(media)
            }
        }
    }

    private func begin(_ load: @escaping @MainActor () async throws -> SharedContent) {
        Task {
            do {
                let content = try await load()
                switch target {
                case .any: model.send.begin(content)
                case .device(let id): model.send.send(content, to: id)
                case .code:
                    model.section = .transfers
                    model.send.sendByCode(content)
                }
            } catch { model.activity.note("The files could not be read. \(error.localizedDescription)") }
        }
    }
}
#endif
