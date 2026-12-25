#if os(iOS)
import Domain
import PhotosUI
import Platform
import Presentation
import SwiftUI

/// Lets the user choose photos or files to send. iOS has a separate picker for each, and none of them asks for a permission.
struct PickMenu<Title: View>: View {
    let model: AppModel
    /// The device that gets them. Nil asks the user afterwards.
    var peerId: String?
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
        .accessibilityIdentifier(peerId == nil ? "pick" : "pickFor")
        // The originals, and not a smaller copy.
        .photosPicker(isPresented: $isPickingPhotos, selection: $photos, maxSelectionCount: 50, preferredItemEncoding: .current)
        .fileImporter(isPresented: $isPickingFiles, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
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
                model.send.begin(try await load())
                if let peerId { model.send.send(to: peerId) }
            } catch { model.activity.note("The files could not be read. \(error.localizedDescription)") }
        }
    }
}
#endif
