import MonitorKit
import SwiftUI

struct OverviewView: View {
    let model: MonitorModel
    let snapshot: Snapshot
    let activity: Activity

    private var measure: Measure { model.measure }

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                tiles
                if !snapshot.running.isEmpty { running }
                Card(title: "\(measure.label) by \(model.shownPeriod.stepLabel)", note: logNote) {
                    ActivityChart(bars: activity.bars(model.shownPeriod, now: snapshot.now), period: model.shownPeriod, measure: measure).frame(height: 230)
                }
                HStack(spacing: 14) {
                    Card(title: "What") { ShareList(activity.shares(by: \.kind), measure: measure, color: \.color) }
                    Card(title: "Who may send") { ShareList(activity.shares(by: \.route), measure: measure) }
                    Card(title: "Way") { ShareList(activity.shares(by: \.transport), measure: measure) }
                    // Transfers that ended early have few bytes or none, so only their number says something.
                    Card(title: "Result") { ShareList(activity.outcomes, measure: .count) }
                }
                .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 14) {
                    Card(title: "Time of day") { HourChart(hours: activity.hoursOfDay, measure: measure).frame(height: 170) }
                    Card(title: "Most active groups") { ShareList(rows: topGroups, measure: measure) }
                    Card(title: "Most active devices") { ShareList(rows: topDevices, measure: measure) }
                }
                .fixedSize(horizontal: false, vertical: true)
                Text("A text to a group counts once for each device that gets it.").font(.caption).foregroundStyle(.secondary)
            }
            .padding(16)
        }
    }

    private var tiles: some View {
        HStack(spacing: 14) {
            Tile(title: "Groups", value: Texts.number(Int64(snapshot.groups.count)), detail: "exist now")
            Tile(title: "Devices in groups", value: Texts.number(Int64(snapshot.devices.count)), detail: "\(Texts.count(Int64(snapshot.connected), "device")) connected now")
            Tile(title: "Transfers", value: Texts.number(activity.total.count), detail: "\(Texts.number(activity.unfinished)) not completed")
            Tile(title: "Data", value: Texts.size(activity.total.bytes), detail: "in completed transfers")
            Tile(title: "Relay traffic", value: Texts.size(snapshot.traffic.bytes), detail: trafficDetail, share: snapshot.traffic.share)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var trafficDetail: String {
        let reset = "until \(snapshot.traffic.resetsAt.formatted(.dateTime.day().month(.abbreviated)))"
        return snapshot.traffic.limit.map { "of \(Texts.size($0)) \(reset)" } ?? "files \(reset), no limit"
    }

    private var logNote: String? {
        guard let since = snapshot.loggedSince else { return "The relay has logged no transfer yet" }
        return model.isLogShort ? "Logged since \(since.moment)" : nil
    }

    private var running: some View {
        Card(title: "Open now") {
            ForEach(Array(snapshot.running.enumerated()), id: \.offset) { _, transfer in
                HStack(spacing: 8) {
                    DeviceName(party: transfer.sender)
                    Image(systemName: "arrow.right").foregroundStyle(.secondary).accessibilityLabel("to")
                    DeviceName(party: transfer.receiver)
                    Spacer()
                    Text(transfer.outcome.label).foregroundStyle(.secondary)
                    ProgressView(value: transfer.progress).tint(.seriesBlue).frame(width: 120)
                    Text("\(Texts.size(transfer.moved)) of \(Texts.size(transfer.size))").monospacedDigit().frame(width: 150, alignment: .trailing)
                }
            }
        }
    }

    private var topGroups: [ShareList.Row] {
        top(snapshot.groupSummaries.map { ShareList.Row(id: "\($0.id)", label: "\($0.name): \($0.memberNames)", value: measure.value($0.total)) })
    }

    private var topDevices: [ShareList.Row] {
        top(snapshot.deviceSummaries.map { ShareList.Row(id: $0.id, label: $0.party.name, value: measure.value($0.total)) })
    }

    private func top(_ rows: [ShareList.Row]) -> [ShareList.Row] {
        Array(rows.filter { $0.value > 0 }.sorted { ($0.value, $1.id) > ($1.value, $0.id) }.prefix(6))
    }
}
