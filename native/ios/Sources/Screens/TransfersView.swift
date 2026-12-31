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
                if let meeting { SwiftUI.Section { MeetingCard(meeting: meeting, model: model.meetings) } }
                ForEach(transfers.textOffers) { textOffer($0) }
                ForEach(transfers.offers) { offer($0) }
                ForEach(model.known.suggestions) { Suggestion(contact: $0, known: model.known) }
                if let share = model.meetings.share { code(share) }
                if transfers.isPreparing { HStack(spacing: 12) { ProgressView(); Text("Preparing files…") } }
                if !transfers.rows.isEmpty { list }
                SwiftUI.Section { PickMenu(model: model) { WideLabel("Send Photos or Files") }.buttonStyle(.borderedProminent).tint(Color("Fill", bundle: .module)) }
                    .listRowBackground(Color.clear).listRowInsets(EdgeInsets())
                if meeting == nil { EnterCode(model: model.meetings) }
                // It can be long, so it is below everything that the user does here.
                if !transfers.recent.isEmpty { Recent(transfers: transfers) }
            }
            .readable().navigationTitle("Transfers").toolbar { PageTools(model: model) }.messages(model.activity)
        }
        .question($question)
    }

    private var meeting: MeetingUi? { model.meetings.current(.transfer) }

    private func textOffer(_ offer: TextOffer) -> some View {
        SwiftUI.Section {
            RowStack {
                VStack(alignment: .leading, spacing: 4) {
                    UserText("Text from \(offer.senderName)").font(.subheadline).foregroundStyle(.secondary)
                    UserText(offer.text, lines: 5).font(.title3.weight(.semibold))
                }
                Pair {
                    MainButton("Decline", id: "declineText", isQuiet: true) { model.transfers.answerText(offer.id, accept: false) }
                    MainButton("Accept", id: "acceptText") { model.transfers.answerText(offer.id, accept: true) }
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
            VStack(spacing: 12) {
                UserText(share.title).font(.subheadline).foregroundStyle(.secondary)
                QRCode(text: share.qr)
                Digits(share.code).accessibilityIdentifier("oneTimeCode")
                Text(share.countdown).font(.subheadline).foregroundStyle(.secondary).monospacedDigit()
            }
            .frame(maxWidth: .infinity).padding(.vertical, 8)
            Button("Cancel the Code", role: .destructive, action: model.meetings.cancelShare).accessibilityIdentifier("cancelCode")
        } header: { Text("One-Time Code") } footer: { Text("Scan this with SendCopy on the other device, or enter the code there and type its number here. Keep SendCopy open until then.") }
    }

    private var list: some View {
        SwiftUI.Section {
            ForEach(model.transfers.rows) { TransferItem(row: $0, transfers: model.transfers, question: $question) }
            let stopped = model.transfers.stopped
            if stopped.count > 1 {
                Button("Retry All") { model.transfers.retry() }.accessibilityIdentifier("retryAll")
                Button("Discard All", role: .destructive) {
                    question = Question(title: "Discard \(stopped.count) transfers?", text: "They also end on the other devices.", button: "Discard") { model.transfers.discard(stopped) }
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
    @Bindable var model: MeetingModel

    var body: some View {
        SwiftUI.Section {
            TextField("Six digits", text: $model.codeInput).keyboardType(.numberPad).textContentType(.oneTimeCode).monospacedDigit().frame(minHeight: 44).accessibilityIdentifier("codeInput")
            Button("Receive", action: model.receive).disabled(!model.canReceive).accessibilityIdentifier("receive")
            Button("Scan QR Code") { model.isScanning = true }.disabled(!model.canStart).accessibilityIdentifier("scanCode")
        } header: { Text("Received a Code?") } footer: { Text("For a device outside your group, on the same relay.") }
    }
}
#endif
