import Charts
import MonitorKit
import SwiftUI

/// When something was sent. Each column is one step of the period, divided by kind.
struct ActivityChart: View {
    let bars: [ActivityBar]
    let period: Period
    let measure: Measure
    @State private var pointer: Date?

    private var hovered: ActivityBar? { pointer.flatMap { at in bars.last { $0.start <= at } } }

    var body: some View {
        Chart {
            ForEach(bars) { bar in
                ForEach(Kind.known, id: \.self) { kind in
                    BarMark(x: .value("Time", bar.start, unit: period.step), y: .value(measure.label, Double(measure.value(bar[kind]))), width: .ratio(0.7))
                        .foregroundStyle(by: .value("Kind", kind.label))
                        .opacity(hovered == nil || hovered == bar ? 1 : 0.45)
                }
            }
            if let hovered {
                RuleMark(x: .value("Time", hovered.start, unit: period.step))
                    .foregroundStyle(.clear)
                    .annotation(position: .top, spacing: 0, overflowResolution: AnnotationOverflowResolution(x: .fit(to: .chart), y: .fit(to: .chart))) { tip(hovered) }
            }
        }
        .chartForegroundStyleScale(domain: Kind.known.map(\.label), range: Kind.known.map(\.color))
        .chartLegend(position: .top, alignment: .leading)
        .chartXAxis {
            AxisMarks(values: .automatic(desiredCount: 7)) { _ in AxisValueLabel(format: axisFormat, centered: true) }
        }
        .chartYAxis { measureAxis(measure) }
        .chartPointer($pointer)
    }

    private func tip(_ bar: ActivityBar) -> some View {
        Tip(title: title(of: bar)) {
            ForEach(Kind.known.filter { bar[$0].count > 0 }, id: \.self) { kind in
                HStack(spacing: 6) {
                    Capsule().fill(kind.color).frame(width: 10, height: 3)
                    Text(measure.text(measure.value(bar[kind]))).fontWeight(.semibold)
                    Text(kind.label).foregroundStyle(.secondary)
                }
            }
            if bar.total.count == 0 { Text("No transfers").foregroundStyle(.secondary) }
        }
    }

    private func title(of bar: ActivityBar) -> String {
        switch period {
        case .day: bar.start.formatted(.dateTime.weekday(.abbreviated).hour().minute())
        case .week, .month: bar.start.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated))
        case .quarter: "Week of \(bar.start.formatted(.dateTime.day().month(.abbreviated)))"
        case .year: bar.start.formatted(.dateTime.month(.wide).year())
        }
    }

    private var axisFormat: Date.FormatStyle {
        switch period {
        case .day: .dateTime.hour().minute()
        case .week: .dateTime.weekday(.abbreviated).day()
        case .month, .quarter: .dateTime.day().month(.abbreviated)
        case .year: .dateTime.month(.abbreviated)
        }
    }
}

/// At which hours of the day people send.
struct HourChart: View {
    let hours: [Share<Int>]
    let measure: Measure
    @State private var pointer: Double?

    private var hovered: Share<Int>? { pointer.flatMap { at in hours.first { $0.item == Int(at.rounded()) } } }

    var body: some View {
        Chart {
            ForEach(hours) { hour in
                BarMark(x: .value("Hour", Double(hour.item)), y: .value(measure.label, Double(measure.value(hour.tally))), width: .fixed(9))
                    .foregroundStyle(Color.seriesBlue)
                    .opacity(hovered == nil || hovered == hour ? 1 : 0.45)
            }
            if let hovered {
                RuleMark(x: .value("Hour", Double(hovered.item)))
                    .foregroundStyle(.clear)
                    .annotation(position: .top, spacing: 0, overflowResolution: AnnotationOverflowResolution(x: .fit(to: .chart), y: .fit(to: .chart))) {
                        Tip(title: "\(Texts.hour(hovered.item)) – \(Texts.hour((hovered.item + 1) % 24))") {
                            Text(measure.text(measure.value(hovered.tally))).fontWeight(.semibold)
                        }
                    }
            }
        }
        .chartXScale(domain: -0.7...23.7)
        .chartXAxis {
            AxisMarks(values: [0.0, 6.0, 12.0, 18.0, 23.0]) { value in
                AxisValueLabel { if let hour = value.as(Double.self) { Text(Texts.hour(Int(hour))) } }
            }
        }
        .chartYAxis { measureAxis(measure) }
        .chartPointer($pointer)
    }
}

@MainActor @AxisContentBuilder
private func measureAxis(_ measure: Measure) -> some AxisContent {
    AxisMarks(values: .automatic(desiredCount: 4)) { value in
        AxisGridLine()
        AxisValueLabel {
            // A chart with few transfers also has ticks between two whole numbers.
            if let number = value.as(Double.self), measure == .bytes || number == number.rounded() { Text(measure.text(Int64(number))) }
        }
    }
}

private struct Tip<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).foregroundStyle(.secondary)
            content
        }
        .font(.caption)
        .padding(8)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
        .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(.separator) }
    }
}

private extension View {
    /// Follows the pointer over the whole height of the chart, so nobody has to hit a small bar.
    func chartPointer<Value: Plottable>(_ value: Binding<Value?>) -> some View {
        chartOverlay { proxy in
            GeometryReader { geometry in
                Rectangle().fill(.clear).contentShape(Rectangle()).onContinuousHover { phase in
                    guard case .active(let point) = phase, let frame = proxy.plotFrame else {
                        value.wrappedValue = nil
                        return
                    }
                    let plot = geometry[frame]
                    value.wrappedValue = plot.minX...plot.maxX ~= point.x ? proxy.value(atX: point.x - plot.minX, as: Value.self) : nil
                }
            }
        }
    }
}

/// How a whole divides, or who is first. The numbers are always visible.
struct ShareList: View {
    struct Row: Identifiable {
        let id: String
        let label: String
        let value: Int64
        var color = Color.seriesBlue
    }

    let rows: [Row]
    let measure: Measure
    /// The length of a full bar. Without one the longest bar is full.
    var whole: Int64?

    var body: some View {
        if rows.isEmpty {
            Text("No transfers in this period").foregroundStyle(.secondary)
        } else {
            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 8) {
                ForEach(rows) { row in
                    GridRow {
                        Text(verbatim: row.label).lineLimit(1).truncationMode(.middle).help(Text(verbatim: row.label))
                        ProgressView(value: fraction(row)).tint(row.color).frame(minWidth: 50).accessibilityHidden(true)
                        Text(measure.text(row.value)).monospacedDigit().gridColumnAlignment(.trailing)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
        }
    }

    private func fraction(_ row: Row) -> Double {
        let full = max(1, whole ?? rows.map(\.value).max() ?? 1)
        return min(1, max(0, Double(row.value) / Double(full)))
    }
}

extension ShareList {
    init<Word: RelayWord>(_ shares: [Share<Word>], measure: Measure, color: (Word) -> Color = { _ in .seriesBlue }) {
        rows = shares.map { Row(id: $0.item.rawValue, label: $0.item.label, value: measure.value($0.tally), color: color($0.item)) }
        self.measure = measure
        whole = shares.reduce(0) { $0 + measure.value($1.tally) }
    }
}
