#if os(iOS)
import Domain
import Presentation
import SwiftUI
import UIKit

/// One box for each word of a pairing code.
struct WordBoxes: View {
    let devices: DevicesModel
    @State private var fields = WordFields()
    @Environment(\.dynamicTypeSize) private var size

    var body: some View {
        LazyVGrid(columns: Array(repeating: GridItem(spacing: 10), count: size.isAccessibilitySize ? 1 : 2), spacing: 10) {
            ForEach(0..<PairingWords.count, id: \.self) { box in
                WordBox(box: box, word: devices.pairingInput.words[box], devices: devices, fields: fields)
                    .padding(.horizontal, 12).background(Color(.tertiarySystemFill), in: .rect(cornerRadius: 10))
            }
        }
        .padding(.vertical, 6)
    }
}

/// The boxes know each other, because the next letter can come before SwiftUI updates the page.
@MainActor
private final class WordFields {
    private var fields: [Int: () -> WordField?] = [:]
    func add(_ field: WordField, _ box: Int) { fields[box] = { [weak field] in field } }
    func open(_ box: Int) { fields[box]?()?.becomeFirstResponder() }
}

/// SwiftUI does not tell about the delete key in an empty field.
private final class WordField: UITextField {
    var onBack: () -> Void = {}

    override func deleteBackward() {
        let wasEmpty = !hasText
        super.deleteBackward()
        if wasEmpty { onBack() }
    }
}

private struct WordBox: UIViewRepresentable {
    let box: Int
    let word: String
    let devices: DevicesModel
    let fields: WordFields

    func makeCoordinator() -> Coordinator { Coordinator(box: box, devices: devices, fields: fields) }

    func makeUIView(context: Context) -> WordField {
        let field = WordField()
        field.font = .preferredFont(forTextStyle: .body)
        field.adjustsFontForContentSizeCategory = true
        field.placeholder = "Word \(box + 1)"
        field.autocapitalizationType = .none
        field.autocorrectionType = .no
        field.spellCheckingType = .no
        field.keyboardType = .asciiCapable
        field.returnKeyType = box == PairingWords.count - 1 ? .go : .next
        field.accessibilityLabel = "Word \(box + 1)"
        field.accessibilityIdentifier = "word\(box + 1)"
        field.delegate = context.coordinator
        field.addTarget(context.coordinator, action: #selector(Coordinator.changed), for: .editingChanged)
        field.onBack = { [fields, box] in if box > 0 { fields.open(box - 1) } }
        fields.add(field, box)
        return field
    }

    func updateUIView(_ field: WordField, context: Context) { if field.text != word { field.text = word } }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: WordField, context: Context) -> CGSize? {
        CGSize(width: proposal.replacingUnspecifiedDimensions().width, height: max(44, uiView.intrinsicContentSize.height))
    }

    @MainActor
    final class Coordinator: NSObject, UITextFieldDelegate {
        private let box: Int
        private let devices: DevicesModel
        private let fields: WordFields

        init(box: Int, devices: DevicesModel, fields: WordFields) {
            self.box = box
            self.devices = devices
            self.fields = fields
        }

        @objc func changed(_ field: UITextField) {
            let next = devices.typeWord(field.text ?? "", in: box)
            field.text = devices.pairingInput.words[box]
            if let next { fields.open(next) }
        }

        func textFieldShouldReturn(_ field: UITextField) -> Bool {
            if let empty = devices.pairingInput.words.firstIndex(of: "") { fields.open(empty) } else {
                field.resignFirstResponder()
                devices.joinGroup()
            }
            return false
        }
    }
}
#endif
