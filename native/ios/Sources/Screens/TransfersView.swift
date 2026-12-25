#if os(iOS)
import Domain
import Presentation
import Session
import SwiftUI

struct TransfersView: View {
    let model: AppModel
    @State private var question: Question?

    var body: some View {
        let transfers = model.transfers
        NavigationStack {
            List {
                if let offer = transfers.textOffer { textOffer(offer) }
                ForEach(transfers.offers) { offer($0) }
                ForEach(model.known.suggestions) { Suggestion(contact: $0, known: model.known) }
                if let share = transfers.share { code(share) }
                if transfers.isPreparing { HStack(spacing: 12) { ProgressView(); Text("Preparing files…") } }
                if !transfers.rows.isEmpty { list }
                SwiftUI.Section { PickMenu(model: model) { WideLabel("Send Photos or Files") }.buttonStyle(.borderedProminent).tint(Color("Fill", bundle: .module)) }
                    .listRowBackground(Color.clear).listRowInsets(EdgeInsets())
                EnterCode(transfers: transfers)
                // It can be long, so it is below everything that the user does here.
                if !transfers.recent.isEmpty { Recent(transfers: transfers) }
            }
            .readable().navigationTitle("Transfers").toolbar { PageTools(model: model) }.messages(model.activity)
        }
        .question($question)
    }

    private func textOffer(_ offer: TextOffer) -> some View {
        SwiftUI.Section {
            RowStack {
                VStack(alignment: .leading, spacing: 4) {
                    UserText("Text from \(offer.senderName)").font(.subheadline).foregroundStyle(.secondary)
                    UserText(offer.text, lines: 5).font(.title3.weight(.semibold))
                }
                Pair {
                    MainButton("Decline", id: "declineText", isQuiet: true) { model.transfers.answerText(accept: false) }
                    MainButton("Accept", id: "acceptText") { model.transfers.answerText(accept: true) }
                }
            }
        }
    }

    private func offer(_ offer: OfferRow) -> some View {
        SwiftUI.Section {
            RowStack {
                VStack(alignment: .leading, spacing: 4) {
                    UserText(offer.detail).font(.subheadline).foregroundStyle(.secondary)
                    UserText(offer.title, lines: 4).font(.title3.weight(.semibold))
                }
                Pair {
                    MainButton("Decline", id: "decline", isQuiet: true) { model.transfers.decline(offer.id) }
                    MainButton("Accept", id: "accept") { model.transfers.accept(offer.id) }
                }
            }
            if offer.canReceiveAll { Button("Accept All") { model.transfers.accept(offer.id, all: true) }.frame(maxWidth: .infinity).accessibilityIdentifier("acceptAll") }
        } footer: {
            if offer.canReceiveAll { Text("“Accept All” also takes the next files, until none arrive for two minutes.") }
        }
    }

    private func code(_ share: ShareUi) -> some View {
        SwiftUI.Section {
            VStack(spacing: 4) {
                UserText(share.title).font(.subheadline).foregroundStyle(.secondary)
                Text(verbatim: share.code).font(.largeTitle.weight(.light)).monospacedDigit().textSelection(.enabled).minimumScaleFactor(0.5).lineLimit(1).accessibilityIdentifier("oneTimeCode")
                Text(share.countdown).font(.subheadline).foregroundStyle(.secondary).monospacedDigit()
            }
            .frame(maxWidth: .infinity).padding(.vertical, 8)
            Button("Cancel the Code", role: .destructive, action: model.transfers.cancelShare).accessibilityIdentifier("cancelCode")
        } header: { Text("One-Time Code") } footer: { Text("Enter it on the other device. Keep SendCopy open until then.") }
    }

    private var list: some View {
        SwiftUI.Section {
            ForEach(model.transfers.rows) { TransferItem(row: $0, transfers: model.transfers, question: $question) }
            if model.transfers.stoppedCount > 1 {
                Button("Retry All") { model.transfers.retry() }.accessibilityIdentifier("retryAll")
                Button("Discard All", role: .destructive) {
                    question = Question(
                        title: "Discard \(model.transfers.stoppedCount) transfers?", text: "They also end on the other devices.", button: "Discard", action: model.transfers.discardStopped
                    )
                }
                .accessibilityIdentifier("discardAll")
            }
        }
    }
}

private struct TransferItem: View {
    let row: TransferRow
    let transfers: TransfersModel
    @Binding var question: Question?

    var body: some View {
        HStack(spacing: 4) {
            VStack(alignment: .leading, spacing: 4) {
                UserText(row.title)
                if let percent = row.percent { ProgressView(value: Double(percent), total: 100).accessibilityHidden(true) }
                UserText(row.detail, lines: 4).font(.footnote).foregroundStyle(row.phase == .stopped ? Color(.systemRed) : .secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if row.phase == .stopped {
                SymbolButton(symbol: "arrow.clockwise", label: "Retry", id: "retry") { transfers.retry(row.id) }
                SymbolButton(symbol: "xmark", label: "Discard", id: "discard") {
                    question = Question(title: "Discard this transfer?", text: row.discardText, button: "Discard") { transfers.discard(row.id) }
                }
            } else { SymbolButton(symbol: "xmark", label: "Cancel", id: "cancel") { transfers.cancel(row.id) } }
        }
    }
}

/// What happened to the transfers that are over.
private struct Recent: View {
    let transfers: TransfersModel

    var body: some View {
        SwiftUI.Section {
            ForEach(transfers.recent) { row in
                HStack(spacing: 12) {
                    // The text below says the same.
                    Image(systemName: row.isSending ? "arrow.up" : "arrow.down").foregroundStyle(.secondary).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        UserText(row.title)
                        UserText(row.detail, lines: 4).font(.footnote).foregroundStyle(row.isFailed ? Color(.systemRed) : .secondary)
                        if let note = row.note { UserText(note, lines: 4).font(.footnote).foregroundStyle(.secondary) }
                    }
                }
            }
        } header: {
            // One below the other when the text is very large.
            ViewThatFits(in: .horizontal) {
                HStack { title; Spacer(); clear }
                VStack(alignment: .leading) { title; clear }
            }
        }
    }

    private var title: some View { Text("Recent Transfers") }
    private var clear: some View {
        Button(action: transfers.clearRecent) { Text("Clear").font(.subheadline).textCase(nil).frame(minWidth: 44, minHeight: 44).contentShape(.rect) }
            .buttonStyle(.borderless).accessibilityIdentifier("clearRecent")
    }
}

private struct EnterCode: View {
    @Bindable var transfers: TransfersModel

    var body: some View {
        SwiftUI.Section {
            TextField("Six digits", text: $transfers.codeInput).keyboardType(.numberPad).textContentType(.oneTimeCode).monospacedDigit().frame(minHeight: 44).accessibilityIdentifier("codeInput")
            Button("Receive", action: transfers.claim).disabled(!transfers.canClaim).accessibilityIdentifier("claim")
        } header: { Text("Received a Code?") } footer: { Text("For a device outside your group, on the same relay.") }
    }
}
#endif
