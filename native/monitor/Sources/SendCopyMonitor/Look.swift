import AppKit
import MonitorKit
import SwiftUI

extension Color {
    /// The three colors of the kinds are different for people with a color vision deficiency too, on both backgrounds.
    static let seriesBlue = Color(light: 0x257DE0, dark: 0x338CED)
    static let seriesOrange = Color(light: 0xF47230, dark: 0xE76624)
    static let seriesAqua = Color(light: 0x00B894, dark: 0x00A888)

    init(light: Int, dark: Int) {
        self.init(nsColor: NSColor(name: nil) { appearance in
            let hex = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
        })
    }
}

extension Kind {
    var color: Color {
        switch self {
        case .file: .seriesBlue
        case .text: .seriesOrange
        case .clipboard: .seriesAqua
        case .unknown: .secondary
        }
    }
}

extension MonitorSection {
    var symbol: String {
        switch self {
        case .overview: "chart.bar.xaxis"
        case .groups: "person.3"
        case .devices: "laptopcomputer.and.iphone"
        case .transfers: "arrow.up.arrow.down"
        }
    }
}

extension Party {
    var symbol: String {
        switch platform {
        case "macos": "laptopcomputer"
        case "ios": "iphone"
        case "android": "candybarphone"
        case "windows", "linux": "pc"
        default: "questionmark.circle"
        }
    }
}

extension Date {
    /// Short, because the tables have many columns.
    var moment: String { formatted(.dateTime.day().month(.abbreviated).hour().minute()) }
    var day: String { formatted(date: .abbreviated, time: .omitted) }
}

/// A titled box on a page.
struct Card<Content: View>: View {
    let title: String
    var note: String?
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text(title).font(.headline)
                Spacer()
                if let note { Text(note).font(.caption).foregroundStyle(.secondary) }
            }
            content
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
        .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(.separator) }
    }
}

/// One number with its name.
struct Tile: View {
    let title: String
    let value: String
    let detail: String
    var share: Double?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.callout).foregroundStyle(.secondary)
            Text(value).font(.title.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.6)
            if let share { ProgressView(value: share).tint(share < 0.8 ? .seriesBlue : .orange).accessibilityHidden(true) }
            Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(2)
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
        .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(.separator) }
        .accessibilityElement(children: .combine)
    }
}

struct DeviceName: View {
    let party: Party
    var isOnline: Bool?

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: party.symbol).foregroundStyle(.secondary).frame(width: 18).accessibilityHidden(true)
            Text(verbatim: party.name).lineLimit(1).truncationMode(.middle).help(Text(verbatim: "\(party.name) · \(party.platformLabel) · \(party.id)"))
            if let isOnline {
                Circle().fill(isOnline ? Color.green : Color.secondary.opacity(0.4)).frame(width: 7, height: 7)
                    .accessibilityLabel(isOnline ? "Online" : "Offline")
            }
        }
    }
}
