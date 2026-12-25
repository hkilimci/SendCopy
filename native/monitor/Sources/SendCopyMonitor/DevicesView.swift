import MonitorKit
import SwiftUI

struct DevicesView: View {
    let model: MonitorModel
    let snapshot: Snapshot
    @State private var order = [KeyPathComparator(\DeviceSummary.total.count, order: .reverse)]
    @State private var selection: String?
    @State private var search = ""

    private var rows: [DeviceSummary] {
        let words = search.trimmingCharacters(in: .whitespaces)
        return snapshot.deviceSummaries
            .filter { words.isEmpty || "\($0.party.name) \($0.party.platformLabel) \(Texts.group($0.groupId))".localizedStandardContains(words) }
            .sorted(using: order)
    }

    var body: some View {
        let rows = rows
        Table(rows, selection: $selection, sortOrder: $order) {
            TableColumn("Device", value: \.party.name) { DeviceName(party: $0.party, isOnline: $0.device?.isOnline) }.width(min: 160, ideal: 240)
            TableColumn("System", value: \.party.platformLabel) { Text(verbatim: $0.party.platformLabel) }.width(min: 60, ideal: 80)
            TableColumn("Group", value: \.groupId) { Text(Texts.group($0.groupId)) }.width(min: 60, ideal: 80)
            TableColumn("Sent", value: \.sent.count) { Text(Texts.number($0.sent.count)).monospacedDigit() }.width(min: 50, ideal: 70)
            TableColumn("Received", value: \.received.count) { Text(Texts.number($0.received.count)).monospacedDigit() }.width(min: 60, ideal: 70)
            TableColumn("Data sent", value: \.sent.bytes) { Text(Texts.size($0.sent.bytes)).monospacedDigit() }.width(min: 70, ideal: 90)
            TableColumn("Data received", value: \.received.bytes) { Text(Texts.size($0.received.bytes)).monospacedDigit() }.width(min: 80, ideal: 100)
            TableColumn("Last transfer", value: \.lastSort) { Text($0.lastAt?.moment ?? "–") }.width(min: 100, ideal: 120)
        }
        .contextMenu(forSelectionType: String.self) { ids in
            Button("Show transfers") { show(ids) }.disabled(ids.isEmpty)
        } primaryAction: { show($0) }
        .overlay { if rows.isEmpty { ContentUnavailableView(search.isEmpty ? "No devices" : "No matches", systemImage: "laptopcomputer.and.iphone") } }
        .searchable(text: $search, prompt: "Name, system or group")
        .safeAreaInset(edge: .bottom, spacing: 0) {
            Text("Devices without a group are listed when they sent or received something in this period. Double-click a device to see its transfers.")
                .font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading).padding(8).background(.bar)
        }
    }

    private func show(_ ids: Set<String>) {
        guard let device = snapshot.deviceSummaries.first(where: { ids.contains($0.id) }) else { return }
        model.showTransfers(TransferFilter(device: device.party))
    }
}
