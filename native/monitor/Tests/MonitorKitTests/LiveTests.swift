import Foundation
import Testing
@testable import MonitorKit

private let relayProgram = ProcessInfo.processInfo.environment["SENDCOPY_TEST_BACKEND"]
private let token = String(repeating: "k", count: 32)

/// The answers of a real relay. `test.sh` builds it.
@Suite(.enabled(if: relayProgram != nil, "SENDCOPY_TEST_BACKEND is not set."), .serialized)
struct LiveTests {
    private func withRelay(token: String?, _ body: (URL) async throws -> Void) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let port = Int.random(in: 20_000..<60_000)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: relayProgram!)
        process.environment = ["HOST": "127.0.0.1", "PORT": "\(port)", "DB_PATH": folder.appendingPathComponent("relay.db").path].merging(token.map { ["ADMIN_TOKEN": $0] } ?? [:]) { $1 }
        process.currentDirectoryURL = folder
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        defer {
            process.terminate()
            process.waitUntilExit()
            try? FileManager.default.removeItem(at: folder)
        }
        let address = URL(string: "http://127.0.0.1:\(port)")!
        for _ in 0..<100 {
            do {
                _ = try await RelaySource(address: address, token: "wrong").snapshot(since: .now, groupId: 0, zone: .current)
            } catch StatisticsError.unreachable {
                try await Task.sleep(for: .milliseconds(100))
            } catch { break }
        }
        try await body(address)
    }

    @Test func relayAnswersTheRightToken() async throws {
        try await withRelay(token: token) { address in
            let source = RelaySource(address: address, token: token)
            let found = try await source.snapshot(since: Period.year.start(at: .now, in: .current), groupId: 0, zone: .current)
            #expect(found.groups.isEmpty && found.connected == 0 && found.loggedSince == nil && abs(found.now.timeIntervalSinceNow) < 10 && found.traffic.resetsAt > .now)
            var filter = TransferFilter(groupId: 1, device: Party(id: "çift & tek?", name: "", platform: ""))
            (filter.kind, filter.route, filter.transport, filter.outcome) = (.file, .oneTime, .lan, .completed)
            let page = try await source.transfers(filter, since: .now, before: 5)
            #expect(page.transfers.isEmpty && !page.more)
            await #expect(throws: StatisticsError.wrongToken) { try await RelaySource(address: address, token: "wrong").snapshot(since: .now, groupId: 0, zone: .current) }
        }
    }

    @Test func relayWithoutATokenHasNoStatistics() async throws {
        try await withRelay(token: nil) { address in
            await #expect(throws: StatisticsError.off) { try await RelaySource(address: address, token: token).snapshot(since: .now, groupId: 0, zone: .current) }
        }
    }
}
