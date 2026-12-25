import MonitorKit
import SwiftUI

struct GroupsView: View {
    let model: MonitorModel
    let snapshot: Snapshot
    @State private var order = [KeyPathComparator(\GroupSummary.total.count, order: .reverse)]

    private var selection: Binding<Int64?> { Binding(get: { model.selectedGroup == 0 ? nil : model.selectedGroup }, set: { model.selectedGroup = $0 ?? 0 }) }
    private var isOpen: Binding<Bool> { Binding(get: { model.selectedGroup != 0 }, set: { if !$0 { model.selectedGroup = 0 } }) }

    var body: some View {
        let groups = snapshot.groupSummaries
        Table(groups.sorted(using: order), selection: selection, sortOrder: $order) {
            TableColumn("Group", value: \.id) { Text($0.name) }.width(min: 70, ideal: 80)
            TableColumn("Devices", value: \.memberNames) { Text(verbatim: $0.memberNames).lineLimit(1).help(Text(verbatim: $0.memberNames)) }.width(min: 160, ideal: 300)
            TableColumn("Online", value: \.online) { Text("\($0.online) of \($0.members.count)").monospacedDigit() }.width(min: 60, ideal: 70)
            TableColumn("Transfers", value: \.total.count) { Text(Texts.number($0.total.count)).monospacedDigit() }.width(min: 70, ideal: 80)
            TableColumn("Data", value: \.total.bytes) { Text(Texts.size($0.total.bytes)).monospacedDigit() }.width(min: 70, ideal: 90)
            TableColumn("Last transfer", value: \.lastSort) { Text($0.lastAt?.moment ?? "–") }.width(min: 100, ideal: 120)
            TableColumn("Created", value: \.createdSort) { Text($0.createdAt?.day ?? "–") }.width(min: 90, ideal: 100)
        }
        .overlay { if groups.isEmpty { ContentUnavailableView("No groups", systemImage: "person.3", description: Text("Groups appear here as soon as devices pair on this relay.")) } }
        .inspector(isPresented: isOpen) {
            if let group = groups.first(where: { $0.id == model.selectedGroup }) {
                GroupDetail(model: model, snapshot: snapshot, group: group).inspectorColumnWidth(min: 300, ideal: 360, max: 520)
            }
        }
    }
}

private struct GroupDetail: View {
    let model: MonitorModel
    let snapshot: Snapshot
    let group: GroupSummary

    private var links: [DeviceLink] { snapshot.links.filter { $0.groupId == group.id }.sorted { model.measure.value($0.tally) > model.measure.value($1.tally) } }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(group.name).font(.title2.weight(.semibold))
                    Text(group.createdAt.map { "Created on \($0.day)" } ?? "This group has ended").foregroundStyle(.secondary)
                }
                if !group.members.isEmpty {
                    Card(title: "Devices") {
                        ForEach(group.members) { device in
                            HStack {
                                DeviceName(party: device.party, isOnline: device.isOnline)
                                Spacer()
                                Text("since \(device.pairedAt.day)").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                Card(title: "\(model.measure.label) by \(model.shownPeriod.stepLabel)") {
                    if let activity = model.groupActivity {
                        ActivityChart(bars: activity.bars(model.shownPeriod, now: snapshot.now), period: model.shownPeriod, measure: model.measure).frame(height: 180)
                    } else {
                        ProgressView().frame(maxWidth: .infinity, minHeight: 180)
                    }
                }
                Card(title: "Who sends to whom") {
                    ShareList(rows: links.map { ShareList.Row(id: "\($0.sender.id) \($0.receiver.id)", label: "\($0.sender.name) → \($0.receiver.name)", value: model.measure.value($0.tally)) }, measure: model.measure)
                }
                Button("Show transfers") { model.showTransfers(TransferFilter(groupId: group.id)) }
            }
            .padding(14)
        }
    }
}
