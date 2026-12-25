import MonitorKit
import SwiftUI

struct TransfersView: View {
    let model: MonitorModel
    @Bindable var list: TransferList

    var body: some View {
        VStack(spacing: 0) {
            filters
            Divider()
            table
            Divider()
            HStack {
                Text("\(Texts.count(Int64(list.items.count), "transfer"))\(list.hasMore ? ", and there are more" : "")").foregroundStyle(.secondary)
                Spacer()
                if list.isLoadingMore { ProgressView().controlSize(.small) }
                Button("Load more") { Task { await model.loadMore() } }.disabled(!list.hasMore || list.isLoadingMore)
            }
            .font(.callout).padding(8)
        }
    }

    private var filters: some View {
        HStack(spacing: 12) {
            choice("What", $list.filter.kind, Kind.known)
            choice("Who may send", $list.filter.route, Route.known)
            choice("Way", $list.filter.transport, Transport.known)
            choice("Result", $list.filter.outcome, Outcome.closed)
            if list.filter.groupId != 0 { chip(Texts.group(list.filter.groupId)) { list.filter.groupId = 0 } }
            if let device = list.filter.device { chip(device.name) { list.filter.device = nil } }
            Spacer(minLength: 0)
            Button("Show all") { list.filter = TransferFilter() }.disabled(list.filter.isEmpty)
        }
        .padding(10)
    }

    private func choice<Word: RelayWord>(_ title: String, _ selection: Binding<Word?>, _ words: [Word]) -> some View {
        Picker(title, selection: selection) {
            Text("All").tag(Word?.none)
            Divider()
            ForEach(words, id: \.self) { Text($0.label).tag(Word?.some($0)) }
        }
        .fixedSize()
    }

    private func chip(_ text: String, remove: @escaping @MainActor () -> Void) -> some View {
        Button(action: remove) {
            HStack(spacing: 4) {
                Text(verbatim: text).lineLimit(1)
                Image(systemName: "xmark.circle.fill")
            }
        }
        .accessibilityLabel(Text(verbatim: "Remove the filter \(text)"))
    }

    private var table: some View {
        Table(list.items) {
            TableColumn("Ended") { Text($0.endedAt.moment).monospacedDigit() }.width(min: 100, ideal: 120)
            TableColumn("What") { Text($0.kind.label) }.width(min: 60, ideal: 110)
            TableColumn("From") { DeviceName(party: $0.sender) }.width(min: 110, ideal: 160)
            TableColumn("To") { DeviceName(party: $0.receiver) }.width(min: 110, ideal: 160)
            TableColumn("Group") { Text(Texts.group($0.groupId)) }.width(min: 60, ideal: 70)
            TableColumn("Who may send") { Text($0.route.label) }.width(min: 80, ideal: 105)
            TableColumn("Way") { Text($0.transport.label) }.width(min: 50, ideal: 60)
            TableColumn("Size") { SizeCell(transfer: $0) }.width(min: 70, ideal: 90)
            TableColumn("Took") { Text(Texts.duration($0.duration)).monospacedDigit().help("From the offer to the end") }.width(min: 60, ideal: 80)
            TableColumn("Result") { OutcomeCell(outcome: $0.outcome) }.width(min: 80, ideal: 100)
        }
        .overlay {
            if !list.isLoaded {
                ProgressView()
            } else if list.items.isEmpty {
                ContentUnavailableView("No transfers", systemImage: "arrow.up.arrow.down", description: Text(list.filter.isEmpty ? "The relay has logged nothing in this period." : "No transfer of this period fits the filter."))
            }
        }
    }
}

private struct SizeCell: View {
    let transfer: Transfer

    var body: some View {
        Text(Texts.size(transfer.size)).monospacedDigit()
            .help(transfer.moved < transfer.size ? "\(Texts.size(transfer.moved)) arrived" : "Everything arrived")
    }
}

private struct OutcomeCell: View {
    let outcome: Outcome

    var body: some View {
        Label { Text(outcome.label) } icon: {
            Image(systemName: outcome == .completed ? "checkmark.circle.fill" : outcome == .expired ? "clock" : "xmark.circle")
                .foregroundStyle(outcome == .completed ? Color.green : Color.secondary)
        }
    }
}
