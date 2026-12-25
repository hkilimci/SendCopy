#if os(iOS)
import Domain
import Presentation
import SwiftUI

/// What happens when a known device sends something, and its tag.
struct KnownSheet: View {
    let model: AppModel
    let device: KnownRow
    @Bindable var known: KnownModel
    @State private var question: Question?

    var body: some View {
        NavigationStack {
            Form {
                SwiftUI.Section("When It Sends to This Device") {
                    Picker("Rule", selection: Binding { device.rule } set: { known.setRule($0) }) {
                        ForEach(DeviceRule.allCases, id: \.self) { Text(KnownModel.label($0)).tag($0).accessibilityIdentifier("rule.\($0.rawValue)") }
                    }
                    .pickerStyle(.inline).labelsHidden()
                }
                SwiftUI.Section("Tag") {
                    HStack {
                        TextField("No tag", text: $known.tagInput).submitLabel(.done).onSubmit { known.saveTag() }.frame(minHeight: 44).accessibilityIdentifier("tagInput")
                        Menu {
                            ForEach(known.tags, id: \.self) { tag in Button { known.saveTag(tag) } label: { Text(verbatim: tag) } }
                        } label: { Image(systemName: "tag").imageScale(.large).frame(minWidth: 44, minHeight: 44).contentShape(.rect) }
                            .accessibilityLabel("Choose a tag").accessibilityIdentifier("tags")
                    }
                    if known.tagInput.trimmingCharacters(in: .whitespacesAndNewlines) != device.tag { Button("Save Tag") { known.saveTag() }.accessibilityIdentifier("saveTag") }
                }
                SwiftUI.Section {
                    Button("Delete This Device", role: .destructive) {
                        question = Question(title: "Delete \(device.peer.name)?", text: "It can then send to this device only with a new one-time code.", button: "Delete", action: known.forget)
                    }
                    .accessibilityIdentifier("deleteKnown")
                }
            }
            .navigationTitle(Text(verbatim: device.peer.name)).navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done", action: known.close).accessibilityIdentifier("closeKnown") } }
            .messages(model.activity)
        }
        .question($question)
    }
}
#endif
